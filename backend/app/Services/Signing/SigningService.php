<?php

namespace App\Services\Signing;

use App\Enums\DeviceRegistrationStatus;
use App\Enums\ErrorCode;
use App\Enums\PipelineJobStatus;
use App\Enums\SignedBuildStatus;
use App\Exceptions\ApiException;
use App\Jobs\PrepareSigningJob;
use App\Jobs\VerifySignatureJob;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\AppleTeam;
use App\Models\Certificate;
use App\Models\DeltaCore;
use App\Models\Device;
use App\Models\PipelineJob;
use App\Models\Runner;
use App\Models\SignedBuild;
use App\Models\User;
use App\Services\Artifacts\ArtifactFileCache;
use App\Services\Artifacts\LocalArtifactFile;
use App\Services\Audit\Actor;
use App\Services\Installations\InstallationService;
use App\Services\Pipeline\PipelineJobService;
use App\Services\Storefront\ClaimService;
use App\StateMachines\StateMachine;
use Illuminate\Filesystem\AwsS3V3Adapter;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Facades\Storage;
use League\Flysystem\Local\LocalFilesystemAdapter;
use RuntimeException;

/**
 * Signing (IMPLEMENTATION_PLAN §5.6, P6-BE-02/03): PrepareSigningJob provisions the
 * profile, a runner leases SignArtifactJob and re-signs, VerifySignatureJob checks the
 * result before it becomes DELIVERABLE.
 *
 * Builds are shared by an Apple team (storefront.signing.shared_builds): one build of an
 * artifact, signed with a profile listing the team's devices, serves each of them, so a
 * later install of the same app starts at once. The storefront app stays per device: it
 * carries the customer's one-time login code.
 */
class SigningService
{
    public const RUNNER_JOB_TYPE = 'SignArtifactJob';

    public const LEASE_SECONDS = 600;

    /** A base this large (or larger) needs zip64, which delta builds do not handle. */
    public const DELTA_MAX_BASE_BYTES = 0xF0000000;

    /** Pack format of delta v3: shared core + team patch (docs/adr/DELTA_V3.md). */
    public const FORMAT_DELTA_V2 = SignedBuild::FORMAT_DELTA_V2;

    /** Where a delta pack keeps its manifest (docs/adr/DELTA_BUILDS.md, DELTA_V3.md). */
    private const PACK_MANIFEST = 'Payload/.delta-manifest.json';

    /**
     * The first runner version that signs clones (rebrand, keychain_group): an older runner ignores
     * those lease fields and would sign a clone that shares the original's keychain, so it never leases one.
     * Keep in step with RunnerConfig.currentVersion.
     */
    public const MIN_RUNNER_VERSION_FOR_CLONES = '2.5.0';

    /** A clone job whose lease cannot be described waits this long before it is offered again… */
    private const CLONE_RETRY_SECONDS = 60;

    /** …and its build fails (CLONE_SIGNING_UNAVAILABLE) after this many such failures. */
    private const CLONE_LEASE_ATTEMPTS = 3;

    /** The icon files a clone's lease carries (scripts/rebrand-ipa.py ICON_FILES), under clones/<public_id>/<icon sha256>/ on the artifacts disk. */
    public const CLONE_ICON_NAMES = [
        'RuStoreIcon60x60@2x.png', 'RuStoreIcon60x60@3x.png', 'RuStoreIcon76x76@2x~ipad.png', 'RuStoreIcon83.5x83.5@2x~ipad.png',
    ];

    /** Builds that are either usable or on their way to being usable. */
    private const LIVE = [
        SignedBuildStatus::SigningPending, SignedBuildStatus::Signing, SignedBuildStatus::Signed,
        SignedBuildStatus::SignatureVerified, SignedBuildStatus::Deliverable,
    ];

    public function __construct(
        private readonly StateMachine $states,
        private readonly PipelineJobService $jobs,
        private readonly ProfileProvisioner $profiles,
    ) {}

    /**
     * Reuses a live build that serves the device (its own, or one its team shares), preferring
     * one that is ready; otherwise starts a new one, shared by the device's team. With
     * $sharedOnly the device's own builds do not count (team pre-signing: a build for one
     * device does not serve the rest of the team). With $deltaV2Only only a `delta-v2` build (or one not yet
     * uploaded) counts: the delta v3 migration replaces a team's older whole and `delta-v1` builds.
     * A clone has builds of its own, always per device, and a build counts for it only while it
     * carries the clone's current name and icon; the original never reuses a clone's build.
     */
    public function requestBuild(AppArtifact $artifact, Device $device, int $priority = 0, ?User $bootstrapUser = null, bool $sharedOnly = false, bool $deltaV2Only = false, ?AppClone $clone = null): SignedBuild
    {
        return DB::transaction(function () use ($artifact, $device, $priority, $bootstrapUser, $sharedOnly, $deltaV2Only, $clone) {
            // The storefront app embeds a one-time login code per build, so it is always signed
            // fresh (never a reused build with a code already redeemed on an earlier install).
            $bootstrap = $bootstrapUser !== null && $artifact->app->is_storefront;

            // Also locks the first build: locking an empty build query cannot prevent duplicate inserts.
            Device::query()->whereKey($device->id)->lockForUpdate()->firstOrFail();
            $teamId = $this->sharedTeamFor($artifact, $device, $bootstrap, $clone);
            if ($teamId !== null) {
                // Devices of one team ask for the same shared build: one maker per team.
                AppleTeam::query()->whereKey($teamId)->lockForUpdate()->firstOrFail();
            }
            if (! $bootstrap) {
                $candidates = SignedBuild::query()
                    ->where('artifact_id', $artifact->id)
                    ->when($clone === null, fn ($query) => $query->whereNull('app_clone_id'), fn ($query) => $query->where('app_clone_id', $clone->id))
                    ->where(fn ($query) => $query
                        ->when(! $sharedOnly || $teamId === null, fn ($query) => $query->orWhere('device_id', $device->id))
                        ->when($teamId !== null, fn ($query) => $query->orWhere(fn ($query) => $query->whereNull('device_id')->where('apple_team_id', $teamId))))
                    ->whereIn('status', array_map(fn (SignedBuildStatus $status) => $status->value, self::LIVE))
                    ->with(['profile', 'certificate'])
                    ->latest('id')
                    ->lockForUpdate()
                    ->get()
                    ->filter(fn (SignedBuild $build) => ($build->status !== SignedBuildStatus::Deliverable || $build->isDeliverable()) && $build->serves($device)
                        && ($clone === null || ($build->rebrand_name === $clone->display_name && $build->rebrand_icon_sha256 === $clone->icon_sha256))
                        && (! $deltaV2Only || $build->format === self::FORMAT_DELTA_V2
                            || in_array($build->status, [SignedBuildStatus::SigningPending, SignedBuildStatus::Signing], true)));
                $existing = $candidates->first(fn (SignedBuild $build) => $build->status === SignedBuildStatus::Deliverable) ?? $candidates->first();
                if ($existing !== null) {
                    if ($priority === 0) {
                        $this->promote($existing);
                    }
                    // Keeps a build that is still wanted from being reclaimed as idle (StorageJanitor).
                    $existing->forceFill(['last_used_at' => now()])->save();

                    return $existing;
                }
            }

            $attributes = ['artifact_id' => $artifact->id, 'last_used_at' => now()]
                + ($teamId !== null ? ['device_id' => null, 'apple_team_id' => $teamId] : ['device_id' => $device->id]);
            if ($clone !== null) {
                $attributes += ['app_clone_id' => $clone->id, 'rebrand_name' => $clone->display_name, 'rebrand_icon_sha256' => $clone->icon_sha256];
            }
            if ($bootstrap) {
                $attributes['bootstrap_claim_encrypted'] = app(ClaimService::class)
                    ->mint($bootstrapUser, $device, (int) config('storefront.claims.bootstrap_ttl_minutes', 60));
            }
            $build = SignedBuild::create($attributes);
            $job = $this->jobs->create(PrepareSigningJob::TYPE, 'prepare-signing:'.$build->public_id, $build, [
                'signed_build_id' => $build->public_id,
                'artifact_id' => $artifact->public_id,
                'device_id' => $device->public_id,
                'shared' => $teamId !== null,
                'priority' => $priority,
            ], Actor::system('signing'));
            PrepareSigningJob::dispatch($job->id)->onQueue($priority > 0 ? 'background' : PrepareSigningJob::QUEUE)->afterCommit();

            return $build;
        });
    }

    /**
     * The team whose shared build this device should use, or null for a build of its own:
     * the storefront app (one-time login code), or sharing switched off, or no eligible team
     * (preparation then fails with DEVICE_NOT_ELIGIBLE, as before).
     */
    private function sharedTeamFor(AppArtifact $artifact, Device $device, bool $bootstrap, ?AppClone $clone = null): ?int
    {
        // A clone has its own bundle ID, name and icon on one device: never a team's shared build.
        if ($clone !== null) {
            return null;
        }
        // Relay-hook apps (MAX, Yaqin) are signed per device: their build carries the device's UDID
        // in the profile, which the notification relay reads to tie the install to a subscription. A
        // shared (team) build has no single UDID, so its relay can register but the server cannot
        // match it to a subscription or queue its pending notifications — it must be per device.
        // isAvitoRelayHook is device-gated: only the Avito test UDID(s) get a per-device build (which
        // carries AvitoRelay.dylib); every other device keeps the normal shared Avito build.
        if ($bootstrap || $artifact->app?->is_storefront || ! config('storefront.signing.shared_builds', true)
            || app(CompatShim::class)->isRelayHook($artifact)
            || app(CompatShim::class)->isYaqinRelayHook($artifact)
            || app(CompatShim::class)->isAvitoRelayHook($artifact, $device->udid_encrypted)) {
            return null;
        }
        $registration = $device->latestRegistration()->first();
        // Instant-certificate devices: one profile per device (each may hold its own certificate).
        if ($registration?->team?->isExternal()) {
            return null;
        }

        return $registration?->status === DeviceRegistrationStatus::Eligible && $registration->apple_device_id !== null
            ? $registration->apple_team_id
            : null;
    }

    /**
     * A customer now wants a build that started as a speculative one: it goes to the front
     * of the runner queue, and a preparation still waiting on the slow background queue is
     * also put on the customer queue (whichever worker starts it first does the work).
     */
    private function promote(SignedBuild $build): void
    {
        $jobs = PipelineJob::query()->where('subject_type', $build->getMorphClass())->where('subject_id', $build->id)
            ->whereIn('type', [PrepareSigningJob::TYPE, self::RUNNER_JOB_TYPE])
            ->whereIn('status', [PipelineJobStatus::Queued->value, PipelineJobStatus::Running->value, PipelineJobStatus::FailedRetryable->value])->get();
        foreach ($jobs as $job) {
            if (($job->payload['priority'] ?? 0) === 0) {
                continue;
            }
            $job->forceFill(['payload' => array_replace($job->payload, ['priority' => 0])])->save();
            if ($job->type === PrepareSigningJob::TYPE && $job->status !== PipelineJobStatus::Running) {
                PrepareSigningJob::dispatch($job->id)->onQueue(PrepareSigningJob::QUEUE)->afterCommit();
            }
        }
    }

    /**
     * Step 1 (in the queue): make sure a profile exists, then hand the build to a runner.
     */
    public function prepare(SignedBuild $build): string
    {
        if ($build->status !== SignedBuildStatus::SigningPending) {
            return 'SKIPPED_'.$build->status->value;
        }
        // A cold original comes back now, so the runner's source download finds it local.
        // An app that cannot carry a clone (the shim skip list changed after the build was requested)
        // fails this build now, before a profile is made for it.
        if ($build->clone !== null && ($unsupported = app(CompatShim::class)->cloneUnsupportedReason($build->artifact)) !== null) {
            $this->failBuild($build, 'CLONE_UNSUPPORTED', $unsupported);

            return 'CLONE_UNSUPPORTED';
        }
        app(\App\Services\Artifacts\ColdStorage::class)->prefetch($build->artifact);

        try {
            $profile = $build->isShared()
                ? $this->profiles->ensureShared($build->artifact, $build->team)
                : $this->profiles->ensure($build->artifact, $build->device, $build->clone);
        } catch (SigningUnavailable $unavailable) {
            $this->failBuild($build, $unavailable->reason, $unavailable->getMessage());

            return $unavailable->reason;
        }

        DB::transaction(function () use ($build, $profile) {
            $build->isShared()
                ? AppleTeam::query()->whereKey($build->apple_team_id)->lockForUpdate()->firstOrFail()
                : Device::query()->whereKey($build->device_id)->lockForUpdate()->firstOrFail();
            $priority = PipelineJob::query()->where('subject_type', $build->getMorphClass())->where('subject_id', $build->id)
                ->where('type', PrepareSigningJob::TYPE)->value('payload')['priority'] ?? 0;
            $build->forceFill(['signing_profile_id' => $profile->id, 'certificate_id' => $profile->certificate_id])->save();
            $this->jobs->create(
                self::RUNNER_JOB_TYPE,
                'sign:'.$build->public_id,
                $build,
                ['signed_build_id' => $build->public_id, 'priority' => $priority],
                Actor::system('signing'),
            );
        });

        return 'QUEUED_FOR_RUNNER';
    }

    /**
     * Leases the oldest queued signing job this runner can sign. Returns the
     * job description the runner needs, or null when there is no work.
     *
     * @return array<string, mixed>|null
     */
    public function lease(Runner $runner): ?array
    {
        $identities = array_map('strtoupper', array_column($runner->identities ?? [], 'sha1'));

        // Runners poll several times a second and nearly every poll finds nothing. Answer those
        // from one index lookup, without the transaction and the runner row lock below.
        $waiting = PipelineJob::query()
            ->where('type', self::RUNNER_JOB_TYPE)
            ->where('status', PipelineJobStatus::Queued->value)
            ->where('available_at', '<=', now())
            ->exists();
        if (! $waiting) {
            return null;
        }

        return DB::transaction(function () use ($runner, $identities) {
            // The runner's parallel lease loops share this row. A speculative job only starts
            // on an idle runner, so a customer's install always finds a free slot.
            Runner::query()->whereKey($runner->id)->lockForUpdate()->firstOrFail();
            $candidates = PipelineJob::query()
                ->where('type', self::RUNNER_JOB_TYPE)
                ->where('status', PipelineJobStatus::Queued->value)
                ->where('available_at', '<=', now())
                ->orderByRaw("COALESCE(JSON_EXTRACT(payload, '$.priority'), 0)")
                ->orderBy('id')
                ->limit(10)
                ->pluck('id');

            foreach ($candidates as $id) {
                // Lock only the job being considered, so another worker can lease the next one.
                $job = PipelineJob::query()
                    ->with(['subject.certificate', 'subject.artifact.app', 'subject.profile.team'])
                    ->whereKey($id)
                    ->where('status', PipelineJobStatus::Queued->value)
                    ->lock('for update skip locked')
                    ->first();
                if ($job === null) {
                    continue;
                }
                $build = $job->subject;
                // Compared raw: a status written outside the enum (by hand) must cancel this one job,
                // not throw on the cast and fail every runner's poll.
                if (! $build instanceof SignedBuild || $build->getRawOriginal('status') !== SignedBuildStatus::SigningPending->value) {
                    $this->states->transition($job, PipelineJobStatus::Cancelled, 'Build is no longer waiting for signing.', Actor::worker($runner->key_id));

                    continue;
                }

                $certificate = $build->certificate;
                if ($certificate === null || ! in_array(strtoupper($certificate->sha1_fingerprint), $identities, true)) {
                    continue; // Another runner holds this certificate.
                }

                // Nor while the disk is filling: a runner unpacks multi-gigabyte apps next to the originals.
                if (($job->payload['priority'] ?? 0) > 0 && ! ArtifactFileCache::diskHasRoom(storage_path('app'), 0)) {
                    continue;
                }
                // Speculative work starts only while the runner has a free slot beyond the few it may use
                // (speculative_concurrency running jobs in all), so a customer's install always finds one.
                if (($job->payload['priority'] ?? 0) > 0 && PipelineJob::query()
                    ->where('type', self::RUNNER_JOB_TYPE)->where('lease_owner', $runner->key_id)
                    ->where('status', PipelineJobStatus::Running->value)->where('lease_expires_at', '>', now())
                    ->count() >= max(1, (int) config('storefront.signing.speculative_concurrency', 1))) {
                    continue;
                }

                // A runner from before clones leaves a clone job for a newer runner.
                if ($build->app_clone_id !== null && ! self::runnerSignsClones($runner)) {
                    continue;
                }

                // A clone queued before its app went on the shim skip list can never be described: fail
                // this one build and job here, so it never blocks the queue (describe() would throw and
                // roll the transaction back, leaving it first in line for every poll).
                if ($build->clone !== null && ($unsupported = app(CompatShim::class)->cloneUnsupportedReason($build->artifact)) !== null) {
                    $this->states->transition($job, PipelineJobStatus::Cancelled, $unsupported, Actor::system('signing'));
                    $this->failBuild($build, 'CLONE_UNSUPPORTED', $unsupported);

                    continue;
                }

                // A clone's lease reads more than an original's (its icons, the shim file): when that fails,
                // only this job waits, and the poll goes on to the next one (see leaseClone).
                if ($build->app_clone_id !== null) {
                    $lease = $this->leaseClone($job, $build, $certificate, $runner);
                    if ($lease === null) {
                        continue;
                    }

                    return $lease;
                }

                $this->jobs->lease($job, $runner->key_id, self::LEASE_SECONDS);
                $this->states->transition($build, SignedBuildStatus::Signing, actor: Actor::worker($runner->key_id));

                return $this->describe($job, $build, $certificate);
            }

            return null;
        });
    }

    /**
     * Leases a clone job inside a savepoint. describe() can throw for a clone (an icon read from a disk
     * that throws, the shim file gone since cloneUnsupportedReason), which would otherwise roll back the
     * whole lease and leave the job first in line for every runner's poll. On an error the lease is undone,
     * the job waits CLONE_RETRY_SECONDS, and after CLONE_LEASE_ATTEMPTS failures its build fails with
     * CLONE_SIGNING_UNAVAILABLE. Null: nothing leased, try the next candidate.
     *
     * @return array<string, mixed>|null
     */
    private function leaseClone(PipelineJob $job, SignedBuild $build, Certificate $certificate, Runner $runner): ?array
    {
        try {
            return DB::transaction(function () use ($job, $build, $certificate, $runner) {
                $this->jobs->lease($job, $runner->key_id, self::LEASE_SECONDS);
                $this->states->transition($build, SignedBuildStatus::Signing, actor: Actor::worker($runner->key_id));

                return $this->describe($job, $build, $certificate);
            });
        } catch (\Throwable $exception) {
            report($exception);
            // The savepoint is rolled back: read the job and build as they are again.
            $job->refresh();
            $build->refresh();
            $payload = $job->payload ?? [];
            $failures = (int) ($payload['clone_lease_failures'] ?? 0) + 1;
            if ($failures >= self::CLONE_LEASE_ATTEMPTS) {
                $this->states->transition($job, PipelineJobStatus::Cancelled, 'Clone lease failed: '.$exception->getMessage(), Actor::system('signing'));
                $this->failBuild($build, 'CLONE_SIGNING_UNAVAILABLE', 'The clone could not be prepared for signing: '.$exception->getMessage());

                return null;
            }
            $payload['clone_lease_failures'] = $failures;
            $job->forceFill(['payload' => $payload, 'available_at' => now()->addSeconds(self::CLONE_RETRY_SECONDS)])->save();

            return null;
        }
    }

    public static function runnerSignsClones(Runner $runner): bool
    {
        $version = trim((string) $runner->version);

        return $version !== '' && version_compare($version, self::MIN_RUNNER_VERSION_FOR_CLONES, '>=');
    }

    /**
     * @return array<string, mixed>
     */
    private function describe(PipelineJob $job, SignedBuild $build, Certificate $certificate): array
    {
        $artifact = $build->artifact;
        $profile = $build->profile ?? throw new RuntimeException('Leased build has no profile.');
        $clone = $build->clone;
        $source = [
            'sha256' => $artifact->sha256,
            'size_bytes' => $artifact->size_bytes,
            'path' => "/api/worker/v1/jobs/{$job->public_id}/source",
        ];
        $disk = Storage::disk($artifact->storage_disk);
        if ($disk instanceof AwsS3V3Adapter) {
            $source['download_url'] = $disk->temporaryUrl($artifact->storage_path, now()->addMinutes(10));
        }

        $lease = [
            'job_id' => $job->public_id,
            'lease_expires_at' => $job->lease_expires_at?->toIso8601ZuluString(),
            'signed_build_id' => $build->public_id,
            // The runner re-identifies the IPA to these IDs before signing.
            'bundle_identifier' => $artifact->signingBundleIdentifier($profile->team, $clone),
            'team_identifier' => $profile->team->apple_team_id,
            'certificate_sha1' => strtoupper($certificate->sha1_fingerprint),
            'profile' => ['uuid' => $profile->uuid, 'content' => $profile->content_encrypted],
            'nested' => array_map(fn (array $extension) => [
                'path' => $extension['path'],
                'bundle_identifier' => $extension['bundle_identifier'],
                'profile' => ['uuid' => $extension['profile']->uuid, 'content' => $extension['profile']->content_encrypted],
            ], $this->profiles->extensionProfiles($artifact, $profile, $clone)),
            // Launch-compatibility shim for apps that share through an App Group / keychain. The
            // device UDID selects the VK dylib variant (full relay for test devices, Face-ID-only
            // otherwise); a shared/team build has no single device, so it gets the Face-ID-only one.
            'inject_dylibs' => app(CompatShim::class)->dylibsFor($artifact, $build->device?->udid_encrypted, $clone !== null),
            // Also inject the (shim-only) dylib into app extensions, e.g. a VPN packet-tunnel that
            // shares its config with the app through an App Group (CompatShim::injectsIntoExtensions).
            'inject_into_extensions' => app(CompatShim::class)->injectsIntoExtensions($artifact, $clone !== null),
            // Instant certificate: one reseller profile for every bundle (only the external runner leases these).
            'single_profile' => $profile->team->isExternal(),
            'source' => $source,
            // The runner may upload a pack of the changed entries instead of the whole IPA (docs/adr/DELTA_BUILDS.md,
            // and with delta v3 a team patch against the artifact's shared core, docs/adr/DELTA_V3.md).
            'delta' => $this->deltaLease($job, $build, $artifact),
            'upload_path' => "/api/worker/v1/jobs/{$job->public_id}/artifact",
            'result_path' => "/api/worker/v1/jobs/{$job->public_id}/result",
        ];
        // A clone: its own name and icon, and a keychain group no other app holds.
        if ($clone !== null) {
            $lease['rebrand'] = ['display_name' => (string) $build->rebrand_name, 'icons' => $this->cloneIcons($build, $clone)];
            $lease['keychain_group'] = $profile->team->apple_team_id.'.'.$lease['bundle_identifier'];
        }
        // One-time storefront login code to embed in Info.plist (storefront builds only).
        if ($build->bootstrap_claim_encrypted !== null) {
            $lease['bootstrap_claim'] = $build->bootstrap_claim_encrypted;
        }
        // The vendor's bundle ID, for apps whose servers check it (CompatShim::originalBundleFor).
        if (($original = app(CompatShim::class)->originalBundleFor($artifact, $clone)) !== null) {
            $lease['original_bundle_identifier'] = $original;
        }
        // The vendor's team ID, so Info.plist values built from it are re-prefixed with ours.
        if (($team = app(CompatShim::class)->originalTeamFor($artifact, (string) $profile->team->apple_team_id)) !== null) {
            $lease['original_team_identifier'] = $team;
        }

        return $lease;
    }

    /**
     * The clone's four home-screen icons for the lease. Icons are content-addressed: the build's own
     * rebrand_icon_sha256 names the directory `clones/<public_id>/<sha256>/` on the artifacts disk
     * (CloneIcons writes the four files before it sets the clone's icon_sha256), so a build always
     * carries the icon it was keyed on. None (the original icon stays) when the build has no icon or a
     * file is missing.
     *
     * @return list<array{name: string, content: string}>
     */
    private function cloneIcons(SignedBuild $build, AppClone $clone): array
    {
        if ($build->rebrand_icon_sha256 === null || $build->rebrand_icon_sha256 === '') {
            return [];
        }
        $disk = Storage::disk('artifacts');
        $icons = [];
        foreach (self::CLONE_ICON_NAMES as $name) {
            $path = "clones/{$clone->public_id}/{$build->rebrand_icon_sha256}/{$name}";
            $bytes = $disk->exists($path) ? $disk->get($path) : null;
            if (! is_string($bytes) || $bytes === '') {
                Log::warning('signing.clone_icon_missing', ['clone' => $clone->public_id, 'path' => $path]);

                return [];
            }
            $icons[] = ['name' => $name, 'content' => base64_encode($bytes)];
        }

        return $icons;
    }

    /**
     * The lease's `delta`: `{enabled}` as for delta v1; with the v3 switch on and delta allowed,
     * `{enabled: true, version: 2, core: null|{sha256, manifest}, core_path}` offering the artifact's newest core.
     *
     * @return array<string, mixed>
     */
    private function deltaLease(PipelineJob $job, SignedBuild $build, AppArtifact $artifact): array
    {
        $enabled = $this->deltaAllowed($build, $artifact);
        if (! $enabled || ! self::deltaV2()) {
            return ['enabled' => $enabled];
        }
        $core = DeltaCore::query()->where('artifact_id', $artifact->id)->latest('id')->first();

        return [
            'enabled' => true,
            'version' => 2,
            'core' => $core === null ? null : ['sha256' => $core->sha256, 'manifest' => $core->manifest],
            'core_path' => "/api/worker/v1/jobs/{$job->public_id}/core",
        ];
    }

    /** Delta v3 is switched on (it rides on delta builds being on). */
    public static function deltaV2(): bool
    {
        return (bool) config('storefront.signing.delta_builds.enabled') && (bool) config('storefront.signing.delta_builds.v2');
    }

    /** @return list<string> */
    public static function deltaFormats(): array
    {
        return [SignedBuild::FORMAT_DELTA, self::FORMAT_DELTA_V2];
    }

    /**
     * Whether this build may be delivered as a pack: shared team builds of artifacts that are big
     * enough to matter (with delta v3 on: any size), whose original sits on a local disk the composer can seek in.
     */
    public function deltaAllowed(SignedBuild $build, AppArtifact $artifact): bool
    {
        // Per-device builds of an instant-certificate team also go as packs: one small patch per device.
        $external = ! $build->isShared() && $build->profile?->team?->isExternal() === true;
        // Per-device builds of an app explicitly switched to delta (app.delta_builds_at set) also go
        // as packs: one small per-device patch over the shared core. The composed IPA is byte-for-byte
        // the full per-device sign (same profile/UDID, same injected dylibs), so relay-hook apps keep
        // working — only the storage/transfer shrinks. Opt-in per app so nothing else changes.
        $perDeviceOptIn = ! $build->isShared() && $artifact->app?->delta_builds_at !== null;
        if (! config('storefront.signing.delta_builds.enabled') || (! $build->isShared() && ! $external && ! $perDeviceOptIn) || $build->bootstrap_claim_encrypted !== null) {
            return false;
        }
        if (! (self::deltaV2() ? self::deltaFits($artifact) : self::deltaSized($artifact))) {
            return false;
        }
        // A pack that failed verification once will fail again: that app is signed whole from then on.
        if (Cache::has(self::deltaOffKey($artifact))) {
            return false;
        }

        return Storage::disk($artifact->storage_disk)->getAdapter() instanceof LocalFilesystemAdapter;
    }

    /**
     * Big enough for the size threshold, or its app was switched over to delta builds; and small
     * enough for a composed IPA without zip64.
     */
    public static function deltaSized(AppArtifact $artifact): bool
    {
        $size = (int) $artifact->size_bytes;
        if ($size <= 0 || $size >= self::DELTA_MAX_BASE_BYTES) {
            return false;
        }

        return $size >= (int) config('storefront.signing.delta_builds.min_bytes')
            || $artifact->app?->delta_builds_at !== null;
    }

    /** Small enough for a composed IPA without zip64 (the only size rule of delta v3). */
    public static function deltaFits(AppArtifact $artifact): bool
    {
        $size = (int) $artifact->size_bytes;

        return $size > 0 && $size < self::DELTA_MAX_BASE_BYTES;
    }

    public static function deltaOffKey(AppArtifact $artifact): string
    {
        return 'delta-off:'.$artifact->id;
    }

    public function assertOwner(PipelineJob $job, Runner $runner): SignedBuild
    {
        $build = $job->subject;
        if ($job->type !== self::RUNNER_JOB_TYPE || $job->lease_owner !== $runner->key_id
            || $job->status !== PipelineJobStatus::Running || ! $build instanceof SignedBuild) {
            throw new ApiException(ErrorCode::Conflict, 'This runner does not hold the lease.', ['job_id' => $job->public_id]);
        }

        return $build;
    }

    /**
     * Stores the re-signed IPA streamed by the runner and returns its hash.
     *
     * @param  resource  $body
     * @return array{sha256: string, size_bytes: int}
     */
    public function storeSignedFile(PipelineJob $job, Runner $runner, $body, string $format = SignedBuild::FORMAT_FULL): array
    {
        $upload = $this->receiveSignedFile($job, $runner, $body, $format);
        $upload->persist();

        return $upload->summary();
    }

    /**
     * Reads the runner's upload to a local file and hashes it; persist() then writes it to object
     * storage. The controller answers the runner in between: a large build took longer to reach the
     * bucket (Contabo, a few MB/s) than the runner waits for an answer (120 s), so it gave up and
     * uploaded the same build again, four times, and the customer's app was never signed.
     */
    public function receiveSignedFile(PipelineJob $job, Runner $runner, $body, string $format = SignedBuild::FORMAT_FULL): PendingSignedUpload
    {
        $build = $this->assertOwner($job, $runner);
        $delta = in_array($format, self::deltaFormats(), true);
        $path = 'signed/'.$build->public_id.($delta ? '.pack' : '.ipa');

        $context = hash_init('sha256');
        $size = 0;
        $temporaryPath = LocalArtifactFile::temporaryPath('signed');
        $temporary = fopen($temporaryPath, 'w+b') ?: throw new RuntimeException('No temporary file available.');
        try {
            while (! feof($body)) {
                $chunk = fread($body, 1024 * 1024);
                if ($chunk === false || $chunk === '') {
                    break;
                }
                hash_update($context, $chunk);
                $size += strlen($chunk);
                fwrite($temporary, $chunk);
            }
        } catch (\Throwable $exception) {
            fclose($temporary);
            @unlink($temporaryPath);
            throw $exception;
        }

        return new PendingSignedUpload($this, $job, $build, $path, $format, hash_final($context), $size, $temporary, $temporaryPath);
    }

    /**
     * Writes a received build to object storage and records it on the build. Called by
     * PendingSignedUpload::persist(), which owns the temporary file.
     *
     * @param  resource  $temporary
     */
    public function persistSignedFile(PipelineJob $job, SignedBuild $build, string $path, string $format, string $sha256, int $size, $temporary): void
    {
        $disk = Storage::disk('signed');
        // Object storage occasionally fails a large multipart write under load; one bad
        // part should not fail the whole sign (the runner would re-sign from scratch).
        for ($attempt = 1; ; $attempt++) {
            try {
                rewind($temporary);
                if ($disk->put($path, $temporary) === false) {
                    throw new RuntimeException("Unable to write file at location: {$path}.");
                }

                break;
            } catch (\Throwable $exception) {
                if ($attempt >= 3) {
                    throw $exception;
                }
                report($exception);
                usleep($attempt * 500_000);
            }
        }
        app(ArtifactFileCache::class)->store($disk, $path, $sha256, $size, $temporary);
        // A retried build may have had an earlier file reclaimed; this one is live again.
        $build->forceFill([
            'storage_path' => $path, 'format' => $format, 'delivered_size' => null, 'sha256' => $sha256, 'size_bytes' => $size,
            'delta_core_id' => null, 'purged_at' => null, 'last_used_at' => now(),
        ])->save();
        $this->jobs->extendLease($job, self::LEASE_SECONDS);
    }

    /** Where the state of a build's upload to object storage is kept while it runs. */
    public static function uploadStateKey(SignedBuild $build): string
    {
        return 'signing:upload:'.$build->id;
    }

    /**
     * Waits (bounded) for this build's upload to reach object storage. Returns the final state:
     * 'done', 'failed' or still 'pending'; null when no upload was in flight (stored synchronously).
     */
    private function awaitSignedUpload(SignedBuild $build): ?string
    {
        $key = self::uploadStateKey($build);
        $deadline = microtime(true) + (float) config('storefront.signing.upload_wait_seconds', 100);
        while (($state = Cache::get($key)) === 'pending' && microtime(true) < $deadline) {
            usleep(500_000);
        }

        return $state;
    }

    /**
     * @param  array{status: string, format?: string|null, sha256?: string|null, error_code?: string|null, error_message?: string|null, retryable?: bool|null, report?: array<string, mixed>|null}  $result
     */
    public function complete(PipelineJob $job, Runner $runner, array $result): SignedBuild
    {
        $build = $this->assertOwner($job, $runner);
        $attempt = $this->jobs->currentAttempt($job) ?? throw new RuntimeException('Leased job has no attempt.');
        $actor = Actor::worker($runner->key_id);

        if ($result['status'] === 'succeeded') {
            $upload = $this->awaitSignedUpload($build);
            if ($upload === 'pending') {
                // Still on its way to object storage: the runner retries its success report (never a 409,
                // which it would take for "already recorded").
                throw new ApiException(ErrorCode::ServiceUnavailable, 'The build is still being stored.');
            }
            if ($upload === 'failed') {
                // The build never reached object storage: sign it again rather than deliver nothing.
                $result = ['status' => 'failed', 'error_code' => 'UPLOAD_STORE_FAILED', 'error_message' => 'The signed build could not be stored.', 'retryable' => true];
                Cache::forget(self::uploadStateKey($build));
            } else {
                $build->refresh();
            }
        }
        if ($result['status'] === 'succeeded') {
            if ($build->storage_path === null || $build->sha256 === null || ! hash_equals($build->sha256, strtolower((string) ($result['sha256'] ?? '')))
                || $build->format !== ($result['format'] ?? SignedBuild::FORMAT_FULL)) {
                throw new ApiException(ErrorCode::UploadCorrupt, 'The uploaded build does not match the reported hash.');
            }
            // A delta v3 pack names the core its "c" segments point into; it must have been uploaded first.
            $coreId = $build->format === self::FORMAT_DELTA_V2 ? $this->packCoreId($build) : null;

            DB::transaction(function () use ($job, $attempt, $build, $result, $actor, $coreId) {
                $build->forceFill(['delta_core_id' => $coreId])->save();
                $this->states->transition($build, SignedBuildStatus::Signed, actor: $actor, extra: [
                    'signed_at' => now(),
                    'signing_report' => $result['report'] ?? null,
                ]);
                $this->jobs->succeed($job, $attempt, 'SIGNED');
                $verify = $this->jobs->create(VerifySignatureJob::TYPE, 'verify:'.$build->public_id.':'.$build->sha256, $build, [
                    'signed_build_id' => $build->public_id,
                ], $actor);
                VerifySignatureJob::dispatch($verify->id)->afterCommit();
            });

            return $build;
        }

        $code = mb_substr((string) ($result['error_code'] ?? 'SIGNING_FAILED'), 0, 64);
        DB::transaction(function () use ($job, $attempt, $build, $result, $code, $actor) {
            // The runner says retrying cannot help (e.g. NESTED_PROFILE_REQUIRED): spend the
            // remaining attempts. Older runners send no flag and keep the attempt budget.
            if (($result['retryable'] ?? null) === false) {
                $job->max_attempts = $job->attempt;
            }
            $retryable = $this->jobs->fail($job, $attempt, new RuntimeException($code.': '.($result['error_message'] ?? '')));
            if ($retryable) {
                $this->states->transition($job, PipelineJobStatus::Queued, 'Runner retry.', $actor, extra: [
                    'available_at' => now()->addMinutes(2 ** min($job->attempt, 4)),
                    'lease_owner' => null,
                    'lease_expires_at' => null,
                ]);
                $this->states->transition($build, SignedBuildStatus::SigningPending, $code, $actor);
            } else {
                $this->failBuild($build, $code, (string) ($result['error_message'] ?? 'Signing failed.'));
            }
        });

        return $build;
    }

    /**
     * The delta_cores row a `delta-v2` pack's manifest names in `core_sha256` (null when it names none).
     */
    private function packCoreId(SignedBuild $build): ?int
    {
        $disk = Storage::disk('signed');
        $path = app(ArtifactFileCache::class)->get($disk, (string) $build->storage_path, (string) $build->sha256, (int) $build->size_bytes);
        $copy = null;
        $manifest = null;
        try {
            if ($path === null) {
                $copy = LocalArtifactFile::open($disk, (string) $build->storage_path);
                $path = $copy->path;
            }
            $zip = new \ZipArchive;
            if ($zip->open($path, \ZipArchive::RDONLY) === true) {
                $json = $zip->getFromName(self::PACK_MANIFEST);
                $zip->close();
                $manifest = is_string($json) ? json_decode($json, true) : null;
            }
        } catch (\Throwable) {
            $manifest = null;
        } finally {
            $copy?->release();
        }
        if (! is_array($manifest) || ! array_key_exists('core_sha256', $manifest)) {
            throw new ApiException(ErrorCode::UploadCorrupt, 'The delta pack has no readable manifest.');
        }
        $sha256 = $manifest['core_sha256'];
        if ($sha256 === null) {
            return null;
        }
        $id = is_string($sha256) ? DeltaCore::query()->where('sha256', strtolower($sha256))->value('id') : null;

        return $id !== null ? (int) $id : throw new ApiException(ErrorCode::DeltaCoreMissing, details: ['core_sha256' => $sha256]);
    }

    /**
     * Returns expired runner leases to the queue and their builds to SIGNING_PENDING.
     */
    public function recoverExpiredLeases(): int
    {
        $recovered = $this->jobs->recoverExpiredLeases();
        foreach ($recovered as $job) {
            $build = $job->subject;
            if ($build instanceof SignedBuild && $build->status === SignedBuildStatus::Signing) {
                $this->states->transition($build, SignedBuildStatus::SigningPending, 'Runner lease expired.', Actor::system('signing'));
            }
        }

        return count($recovered);
    }

    public function failBuild(SignedBuild $build, string $reason, string $message): void
    {
        if (str_starts_with($reason, 'DELTA_')) {
            Cache::forever(self::deltaOffKey($build->artifact), true);
        }
        $to = in_array($build->status, [SignedBuildStatus::Signed], true) ? SignedBuildStatus::ValidationFailed : SignedBuildStatus::SigningFailed;
        $this->states->transition($build, $to, $message, Actor::system('signing'), extra: ['status_reason' => $reason]);
        app(InstallationService::class)->buildFailed($build, $reason);
    }
}
