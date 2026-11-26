<?php

use App\Enums\AppleTeamStatus;
use App\Enums\ArtifactStatus;
use App\Enums\DeviceRegistrationStatus;
use App\Enums\SignedBuildStatus;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\AppleTeam;
use App\Models\CatalogApp;
use App\Models\Certificate;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Models\MembershipYear;
use App\Models\Runner;
use App\Models\SignedBuild;
use App\Models\SigningProfile;
use App\Services\Signing\CompatShim;
use App\Services\Signing\SigningService;
use Illuminate\Support\Facades\Queue;
use Illuminate\Support\Facades\Storage;
use Tests\Support\ScriptedApple;

beforeEach(function () {
    Queue::fake();
    Storage::fake('artifacts');
    $this->apple = ScriptedApple::install();
    $this->team = connectFakeAppleTeam();
    approveTeamFor('com.ruappstore.vk', $this->team);

    $this->shimFile = tempnam(sys_get_temp_dir(), 'shim');
    file_put_contents($this->shimFile, 'SHIM-BYTES');
    $this->tgFile = tempnam(sys_get_temp_dir(), 'tg');
    file_put_contents($this->tgFile, 'TG-BYTES');
    config([
        'storefront.signing.compat_shim.enabled' => true,
        'storefront.signing.compat_shim.path' => $this->shimFile,
        'storefront.signing.relay_hook.tg_bundle_ids' => ['com.ruappstore.vk'],
        'storefront.signing.relay_hook.tg_path' => $this->tgFile,
    ]);

    $entitlements = ['aps-environment' => 'production'];
    $this->catalogApp = CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.vk']);
    $this->artifact = AppArtifact::factory()->for($this->catalogApp, 'app')->create([
        'status' => ArtifactStatus::Published,
        'bundle_identifier' => 'com.ruappstore.vk',
        'inspection' => [
            'entitlements' => $entitlements,
            'bundle' => ['path' => 'Payload/VK.app'],
            'nested_bundles' => [
                ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Share.appex', 'bundle_identifier' => 'com.ruappstore.vk.share', 'entitlements' => $entitlements],
                ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Widget.appex', 'bundle_identifier' => 'com.ruappstore.vk.widget', 'entitlements' => []],
            ],
        ],
    ]);

    $this->device = Device::factory()->create();
    $year = MembershipYear::query()->firstOrCreate(['apple_team_id' => $this->team->id], ['starts_at' => now()->subDay(), 'ends_at' => now()->addYear()]);
    DeviceRegistration::create([
        'device_id' => $this->device->id, 'apple_team_id' => $this->team->id, 'membership_year_id' => $year->id, 'udid_hash' => $this->device->udid_hash,
        'device_family' => 'IPHONE', 'status' => DeviceRegistrationStatus::Eligible,
    ])->forceFill(['apple_device_id' => 'APPLE-DEV1'])->save();

    $this->makeClone = fn (int $number, string $name = 'VK 2'): AppClone => AppClone::factory()->create([
        'user_id' => $this->device->user_id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id,
        'number' => $number, 'display_name' => $name, 'icon_path' => null, 'icon_sha256' => null,
    ]);
    $this->clone = ($this->makeClone)(2);

    $this->cert = Certificate::create([
        'apple_team_id' => $this->team->id, 'sha1_fingerprint' => sha1((string) $this->team->id), 'serial_number' => '7A1B2C3D',
        'common_name' => 'Apple Distribution: Test', 'status' => 'ACTIVE', 'expires_at' => now()->addMonths(6),
        'runner_id' => Runner::create(['key_id' => 'rk_clone', 'name' => 'mac-1', 'secret_encrypted' => 'secret'])->id, 'last_seen_at' => now(),
    ]);
    $this->runner = Runner::query()->where('key_id', 'rk_clone')->firstOrFail();
    $this->runner->forceFill(['identities' => [['sha1' => $this->cert->sha1_fingerprint]]])->save();

    // Prepares the build (profiles from the scripted Apple) and leases it, as the runner would.
    $this->leaseOf = function (SignedBuild $build): array {
        $signing = app(SigningService::class);
        expect($signing->prepare($build))->toBe('QUEUED_FOR_RUNNER');

        return $signing->lease($this->runner->fresh());
    };
});

afterEach(function () {
    @unlink($this->shimFile);
    @unlink($this->tgFile);
});

it('matches builds by clone', function () {
    $signing = app(SigningService::class);
    $second = ($this->makeClone)(3, 'VK 3');

    $original = $signing->requestBuild($this->artifact, $this->device);
    $clone2 = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone);
    $clone3 = $signing->requestBuild($this->artifact, $this->device, clone: $second);

    expect($original->app_clone_id)->toBeNull()
        ->and($clone2->id)->not->toBe($original->id)
        ->and($clone2->app_clone_id)->toBe($this->clone->id)
        ->and($clone3->id)->not->toBe($clone2->id)
        ->and($clone3->app_clone_id)->toBe($second->id)
        // A clone's build is per device even though the original's is shared by the team.
        ->and($clone2->device_id)->toBe($this->device->id)
        ->and($clone2->apple_team_id)->toBeNull();

    // Asking again finds each one's own build.
    expect($signing->requestBuild($this->artifact, $this->device)->id)->toBe($original->id)
        ->and($signing->requestBuild($this->artifact, $this->device, clone: $this->clone)->id)->toBe($clone2->id)
        ->and($signing->requestBuild($this->artifact, $this->device, clone: $second)->id)->toBe($clone3->id)
        ->and(SignedBuild::query()->count())->toBe(3);
});

it('never hands the original a clone\'s build, even when the clone\'s is the only one', function () {
    $signing = app(SigningService::class);
    $clone = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone);
    $original = $signing->requestBuild($this->artifact, $this->device);

    expect($original->id)->not->toBe($clone->id)->and($original->app_clone_id)->toBeNull();
});

it('makes a new build when the clone is renamed or gets a new icon', function () {
    $signing = app(SigningService::class);
    $first = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone);
    expect($first->rebrand_name)->toBe('VK 2')->and($first->rebrand_icon_sha256)->toBeNull();

    $this->clone->forceFill(['display_name' => 'Work'])->save();
    $renamed = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    expect($renamed->id)->not->toBe($first->id)->and($renamed->rebrand_name)->toBe('Work');

    $this->clone->forceFill(['icon_path' => 'clones/x', 'icon_sha256' => str_repeat('a', 64)])->save();
    $reicon = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    expect($reicon->id)->not->toBe($renamed->id)->and($reicon->rebrand_icon_sha256)->toBe(str_repeat('a', 64));

    // Unchanged since: reused.
    expect($signing->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh())->id)->toBe($reicon->id);
});

it('leases a clone with its rebrand, keychain group, no relay and the clone\'s own profiles', function () {
    $disk = Storage::disk('artifacts');
    $icons = [];
    foreach (SigningService::CLONE_ICON_NAMES as $i => $name) {
        $icons[$name] = "PNG-{$i}";
        $disk->put('clones/'.$this->clone->public_id.'/'.$name, $icons[$name]);
    }
    $this->clone->forceFill(['display_name' => 'Work', 'icon_path' => 'clones/'.$this->clone->public_id, 'icon_sha256' => str_repeat('b', 64)])->save();

    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    $lease = ($this->leaseOf)($build);

    $teamId = $this->team->apple_team_id;
    expect($lease['bundle_identifier'])->toBe('com.ruappstore.vk.c2')
        ->and($lease['keychain_group'])->toBe($teamId.'.com.ruappstore.vk.c2')
        ->and($lease['rebrand']['display_name'])->toBe('Work')
        ->and(array_column($lease['rebrand']['icons'], 'name'))->toBe(SigningService::CLONE_ICON_NAMES)
        ->and(array_map(fn ($icon) => base64_decode($icon['content']), $lease['rebrand']['icons']))->toBe(array_values($icons))
        // Only the shim: the TG relay the original carries is not injected into a clone.
        ->and(array_column($lease['inject_dylibs'], 'name'))->toBe([CompatShim::NAME])
        ->and(base64_decode($lease['inject_dylibs'][0]['content']))->toBe('SHIM-BYTES');

    // The profiles and extension IDs are the clone's, not the original's.
    $main = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2')->firstOrFail();
    $share = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2.share')->firstOrFail();
    $widget = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2.widget')->firstOrFail();
    expect($lease['profile']['uuid'])->toBe($main->uuid)
        ->and(array_column($lease['nested'], 'bundle_identifier'))->toBe(['com.ruappstore.vk.c2.share', 'com.ruappstore.vk.c2.widget'])
        ->and(array_map(fn ($nested) => $nested['profile']['uuid'], $lease['nested']))->toBe([$share->uuid, $widget->uuid])
        ->and(SigningProfile::query()->where('bundle_identifier', 'com.ruappstore.vk')->exists())->toBeFalse();
});

it('leases a clone without an icon as a rename only', function () {
    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone);
    $lease = ($this->leaseOf)($build);

    expect($lease['rebrand'])->toBe(['display_name' => 'VK 2', 'icons' => []]);
});

it('keeps the original icon when a clone\'s icon files are missing', function () {
    $this->clone->forceFill(['icon_path' => 'clones/gone', 'icon_sha256' => str_repeat('c', 64)])->save();
    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());

    expect(($this->leaseOf)($build)['rebrand']['icons'])->toBe([]);
});

it('leaves the lease of the original unchanged', function () {
    config(['storefront.signing.shared_builds' => false]);
    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device);
    $lease = ($this->leaseOf)($build);

    expect(array_keys($lease))->toBe([
        'job_id', 'lease_expires_at', 'signed_build_id', 'bundle_identifier', 'team_identifier', 'certificate_sha1', 'profile', 'nested',
        'inject_dylibs', 'inject_into_extensions', 'single_profile', 'source', 'delta', 'upload_path', 'result_path',
    ])
        ->and($lease)->not->toHaveKeys(['rebrand', 'keychain_group'])
        ->and($lease['bundle_identifier'])->toBe('com.ruappstore.vk')
        ->and(array_column($lease['nested'], 'bundle_identifier'))->toBe(['com.ruappstore.vk.share', 'com.ruappstore.vk.widget'])
        // The original still carries its relay.
        ->and(array_column($lease['inject_dylibs'], 'name'))->toBe([CompatShim::TG_RELAY_NAME]);
});

it('gives a clone only the shim from CompatShim::dylibsFor', function () {
    $shim = app(CompatShim::class);

    expect(array_column($shim->dylibsFor($this->artifact, null, true), 'name'))->toBe([CompatShim::NAME])
        ->and(array_column($shim->dylibsFor($this->artifact), 'name'))->toBe([CompatShim::TG_RELAY_NAME]);

    config(['storefront.signing.compat_shim.enabled' => false]);
    expect($shim->dylibsFor($this->artifact, null, true))->toBe([]);
});
