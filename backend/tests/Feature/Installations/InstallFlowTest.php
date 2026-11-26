<?php

use App\Enums\ArtifactStatus;
use App\Enums\DeviceFamily;
use App\Enums\InstallationStatus;
use App\Enums\PipelineJobStatus;
use App\Enums\RoleSlug;
use App\Enums\SignedBuildStatus;
use App\Http\Middleware\VerifyWorkerSignature;
use App\Jobs\InspectArtifactJob;
use App\Jobs\PrepareSigningJob;
use App\Jobs\VerifySignatureJob;
use App\Jobs\WarmBuildJob;
use App\Models\AppArtifact;
use App\Models\AppleTeam;
use App\Models\AuditLog;
use App\Models\CatalogApp;
use App\Models\Certificate;
use App\Models\DeltaCore;
use App\Models\Device;
use App\Models\Installation;
use App\Models\PipelineJob;
use App\Models\RefreshToken;
use App\Models\Runner;
use App\Models\SignedBuild;
use App\Models\SigningProfile;
use App\Models\StorefrontClaim;
use App\Services\Apple\AppGroupProvisioner;
use App\Services\Apple\AppGroupUnavailable;
use App\Services\Artifacts\ArtifactFileCache;
use App\Services\Artifacts\StorageJanitor;
use App\Services\Audit\Actor;
use App\Services\Devices\DeviceRegistrationService;
use App\Services\Imports\LinkFetcher;
use App\Services\Inspection\MalwareScanner;
use App\Services\Installations\InstallationService;
use App\Services\Pipeline\PipelineJobService;
use App\Services\Signing\BuildWarmup;
use App\Services\Signing\Delta\DeltaCoreLocator;
use App\Services\Signing\Delta\ZipDirectory;
use App\Services\Signing\SigningService;
use App\StateMachines\StateMachine;
use Aws\CommandInterface;
use Aws\MockHandler;
use Aws\Result;
use GuzzleHttp\Psr7\Utils;
use Illuminate\Database\Events\QueryExecuted;
use Illuminate\Filesystem\FilesystemAdapter;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Queue;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Storage;
use Illuminate\Support\Facades\URL;
use Illuminate\Support\Str;
use Illuminate\Testing\TestResponse;
use Laravel\Sanctum\Sanctum;
use League\Flysystem\UnableToWriteFile;
use Tests\Support\FakeLinkFetcher;
use Tests\Support\IpaBuilder;
use Tests\Support\OpenApiContract;
use Tests\Support\RecordingAppGroups;
use Tests\Support\ScriptedApple;

const RUNNER_SECRET = 'test-runner-secret-0123456789abcdef';
const CERT_SHA1 = 'A1B2C3D4E5F60718293A4B5C6D7E8F9012345678';

beforeEach(function () {
    Storage::fake('artifacts');
    $this->team = connectFakeAppleTeam();
    approveTeamFor('com.example.demo', $this->team);

    // A published app with an inspected, approved and published artifact.
    $manager = userWithRoles(RoleSlug::CatalogManager);
    $this->catalogApp = CatalogApp::factory()->create(['visibility' => 'PUBLISHED']);
    $this->artifact = inspected(uploadIpa($manager, $this->catalogApp, IpaBuilder::app()->build()));
    test()->postJson("/api/v1/admin/artifacts/{$this->artifact->public_id}/review", [
        'decision' => 'approve',
        'checklist' => ['source_verified' => true, 'distribution_rights_confirmed' => true, 'inspection_report_reviewed' => true],
        'acknowledge_scan_result' => true,
    ])->assertOk();
    test()->postJson("/api/v1/admin/artifacts/{$this->artifact->public_id}/publish")->assertOk();
    forgetGuards();

    // A customer whose iPhone is registered with the (fake) Apple team.
    $this->customer = subscribedCustomer();
    postEnrollment(enrollmentChallenge($this->customer), ['UDID' => TEST_UDID, 'PRODUCT' => 'iPhone15,2', 'VERSION' => '18.6']);
    forgetGuards();
    $this->device = Device::sole();

    $this->runner = Runner::create(['key_id' => 'rk_test', 'name' => 'mac-1', 'secret_encrypted' => RUNNER_SECRET]);
});

/**
 * A request from the runner, signed as runner/Sources/Runner/WorkerClient.swift signs it.
 */
function worker(string $method, string $path, string $body = '', string $secret = RUNNER_SECRET, ?string $nonce = null, array $headers = []): TestResponse
{
    $timestamp = (string) time();
    $nonce ??= Str::random(24);
    $hash = hash('sha256', $body);

    return test()->call($method, $path, [], [], [], [
        'HTTP_X_RUNNER_KEY' => 'rk_test',
        'HTTP_X_TIMESTAMP' => $timestamp,
        'HTTP_X_NONCE' => $nonce,
        'HTTP_X_CONTENT_SHA256' => $hash,
        'HTTP_X_SIGNATURE' => VerifyWorkerSignature::sign($secret, $method, $path, $timestamp, $nonce, $hash),
        'CONTENT_TYPE' => $method === 'PUT' ? 'application/octet-stream' : 'application/json',
        'HTTP_ACCEPT' => 'application/json',
    ] + $headers, $body);
}

function runnerHeartbeat(): TestResponse
{
    return worker('POST', '/api/worker/v1/heartbeat', json_encode([
        'version' => '1.0.0',
        'identities' => [[
            'sha1' => CERT_SHA1,
            'serial_number' => '7A1B2C3D',
            'team_identifier' => AppleTeamIdFixture::id(),
            'common_name' => 'Apple Distribution: Example (TEAMID)',
            'expires_at' => now()->addMonths(6)->toIso8601ZuluString(),
        ]],
    ]));
}

/**
 * What a well-behaved runner produces: the same app, with the device profile embedded.
 */
function signedIpa(SigningProfile $profile, ?string $bundle = null): string
{
    return IpaBuilder::app($bundle ?? 'com.example.demo')
        ->withAppFile('embedded.mobileprovision', base64_decode($profile->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => $profile->team->apple_team_id.'.com.example.demo', 'get-task-allow' => false]))
        ->build();
}

final class AppleTeamIdFixture
{
    public static function id(): string
    {
        return AppleTeam::primary()->apple_team_id;
    }
}

function runnerSigns(object $test): array
{
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease)->not->toBeNull();

    $source = worker('GET', $lease['source']['path'])->assertOk();
    expect(hash('sha256', $source->streamedContent()))->toBe($lease['source']['sha256']);

    $profile = SigningProfile::sole();
    $signed = signedIpa($profile);
    worker('PUT', $lease['upload_path'], $signed)->assertCreated()->assertJsonPath('data.sha256', hash('sha256', $signed));
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => ['codesign' => 'valid']]))
        ->assertOk();

    return $lease;
}

it('retries a flaky object-storage write of the signed build', function () {
    runnerHeartbeat()->assertOk();
    $token = $this->customer->createToken('ios')->plainTextToken;
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    forgetGuards();

    // The next write of the signed build to object storage fails once, as a broken multipart upload would.
    $real = Storage::disk('signed');
    $flaky = new class($real->getDriver(), $real->getAdapter(), $real->getConfig()) extends FilesystemAdapter
    {
        public int $failures = 1;

        public function put($path, $contents, $options = [])
        {
            if (str_starts_with($path, 'signed/') && $this->failures > 0) {
                $this->failures--;
                throw UnableToWriteFile::atLocation($path, 'An exception occurred while uploading parts to a multipart upload.');
            }

            return parent::put($path, $contents, $options);
        }
    };
    Storage::set('signed', $flaky);

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    $profile = SigningProfile::sole();
    $signed = signedIpa($profile);
    worker('PUT', $lease['upload_path'], $signed)->assertCreated()->assertJsonPath('data.sha256', hash('sha256', $signed));

    expect($flaky->failures)->toBe(0)
        ->and(Storage::disk('signed')->exists('signed/'.SignedBuild::sole()->public_id.'.ipa'))->toBeTrue();
});

it('signs again when the build never reached object storage, instead of delivering nothing', function () {
    runnerHeartbeat()->assertOk();
    $token = $this->customer->createToken('ios')->plainTextToken;
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    forgetGuards();

    $real = Storage::disk('signed');
    Storage::set('signed', new class($real->getDriver(), $real->getAdapter(), $real->getConfig()) extends FilesystemAdapter
    {
        public function put($path, $contents, $options = [])
        {
            if (str_starts_with($path, 'signed/')) {
                throw UnableToWriteFile::atLocation($path, 'SlowDown');
            }

            return parent::put($path, $contents, $options);
        }
    });

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    $signed = signedIpa(SigningProfile::sole());
    // The runner gets its answer before the write to object storage, which then fails every time.
    worker('PUT', $lease['upload_path'], $signed)->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => []]))->assertOk();

    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::SigningPending)
        ->and(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole()->status)->toBe(PipelineJobStatus::Queued);
});

it('asks the runner to report again while its build is still on the way to object storage', function () {
    runnerHeartbeat()->assertOk();
    $token = $this->customer->createToken('ios')->plainTextToken;
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    forgetGuards();
    config(['storefront.signing.upload_wait_seconds' => 0]);

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    $signed = signedIpa(SigningProfile::sole());
    $build = SignedBuild::sole();
    Cache::put(SigningService::uploadStateKey($build), 'pending', 60);

    // 503, never 409: the runner takes a 409 for "already recorded" and stops reporting.
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => []]))
        ->assertStatus(503)->assertJsonPath('error.code', 'SERVICE_UNAVAILABLE');
    expect($build->refresh()->status)->toBe(SignedBuildStatus::Signing);
});

it('installs a published app on a registered iPhone through the whole flow', function () {
    runnerHeartbeat()->assertOk();
    expect(Certificate::sole()->runner_id)->toBe($this->runner->id);

    // The app asks to prepare; with no deliverable build yet it starts signing.
    $token = $this->customer->createToken('ios')->plainTextToken;
    RefreshToken::create([
        'user_id' => $this->customer->id, 'device_id' => $this->device->id, 'family_id' => 'f1',
        'token_hash' => hash('sha256', 'r'), 'access_token_id' => $this->customer->tokens()->latest('id')->value('id'),
        'expires_at' => now()->addDay(),
    ]);
    $prepared = $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertStatus(202)
        ->assertJsonPath('data.status', 'PREPARING');
    expect(OpenApiContract::errors($prepared->getContent(), 'InstallationResponse'))->toBe([]);
    $installation = $prepared->json('data');

    $this->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertJsonPath('data.install_state.status', 'preparing');

    // PrepareSigningJob provisioned an ad hoc profile for (team, bundle) listing the team's devices
    // and queued the runner job; the build is the team's, not this device's alone.
    $profile = SigningProfile::sole();
    expect($profile->bundle_identifier)->toBe('com.example.demo')
        ->and($profile->isShared())->toBeTrue()
        ->and($profile->covers($this->device))->toBeTrue()
        ->and(SignedBuild::sole()->isShared())->toBeTrue()
        // Unique per creation: Apple refuses a duplicate name, even one this database never saw.
        ->and($profile->name)->toMatch('/ \d{12} com\.example\.demo$/')
        ->and(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole()->status)->toBe(PipelineJobStatus::Queued);

    runnerSigns($this);

    $build = SignedBuild::sole();
    expect($build->status)->toBe(SignedBuildStatus::Deliverable)
        ->and($build->sha256)->not->toBe($this->artifact->sha256);
    $this->getJson("/api/v1/installations/{$installation['id']}")->assertJsonPath('data.status', 'READY_TO_INSTALL');

    // Authorize → itms-services link → manifest → IPA.
    $authorized = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk();
    expect(OpenApiContract::errors($authorized->getContent(), 'InstallLinkResponse'))->toBe([]);
    $link = $authorized->json('data');
    expect($link['install_url'])->toStartWith('itms-services://?action=download-manifest&url=');

    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk()->assertHeader('Content-Type', 'application/xml; charset=UTF-8');
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest->getContent(), $match);
    $downloadUrl = html_entity_decode($match[1]);
    expect($manifest->getContent())->toContain('<string>com.example.demo</string>');

    // The manifest token is single-use.
    $this->get($link['manifest_url'])->assertStatus(410)->assertJsonPath('error.code', 'INSTALL_TOKEN_EXPIRED');

    $download = $this->get($downloadUrl)->assertOk();
    expect(file_get_contents($download->baseResponse->getFile()->getPathname()))->toBe(Storage::disk('signed')->get($build->storage_path));
    app()->terminate();

    $model = Installation::sole();
    expect($model->status)->toBe(InstallationStatus::Delivered)
        ->and($model->events()->pluck('type')->all())->toBe(['PREPARE_REQUESTED', 'READY', 'AUTHORIZED', 'MANIFEST_FETCHED', 'DOWNLOAD_STARTED', 'DOWNLOAD_COMPLETED']);

    $library = $this->withToken($token)->getJson('/api/v1/library')->assertOk()->assertJsonPath('data.0.status', 'DELIVERED');
    expect(OpenApiContract::errors($library->getContent(), 'LibraryResponse'))->toBe([]);

    // The customer may have deleted the app since: it can be installed again, from the same
    // signed build, so it is ready at once with no second signing.
    $this->withToken($token)->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertJsonPath('data.install_state.status', 'get');
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertOk()
        ->assertJsonPath('data.status', 'READY_TO_INSTALL');
    expect(SignedBuild::count())->toBe(1)
        ->and(Installation::count())->toBe(2);
});

it('signs for a team other than the primary under that team\'s own bundle ID', function () {
    // Apple keeps one App ID per identifier across all teams; the primary team holds the base ones.
    runnerHeartbeat()->assertOk();
    $this->team->forceFill(['is_primary' => false])->save();
    $bundle = 'com.example.demo.'.strtolower($this->team->apple_team_id);

    $installation = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $profile = SigningProfile::sole();
    expect($profile->bundle_identifier)->toBe($bundle);

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease['bundle_identifier'])->toBe($bundle);
    $signed = IpaBuilder::app($bundle)
        ->withAppFile('embedded.mobileprovision', base64_decode($profile->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => $this->team->apple_team_id.'.'.$bundle, 'get-task-allow' => false]))
        ->build();
    worker('PUT', $lease['upload_path'], $signed)->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => ['codesign' => 'valid']]))->assertOk();
    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::Deliverable);

    Sanctum::actingAs($this->customer);
    $link = $this->postJson("/api/v1/installations/{$installation->public_id}/authorize")->assertOk()->json('data');
    forgetGuards();
    expect($this->get($link['manifest_url'])->assertOk()->getContent())->toContain("<string>{$bundle}</string>");
});

it('delivers object storage IPAs with range support, with and without a cached upload', function (bool $cached) {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202)->json('data');
    runnerSigns($this);
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');
    forgetGuards();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $this->get($link['manifest_url'])->getContent(), $match);
    $downloadUrl = html_entity_decode($match[1]);
    $path = SignedBuild::sole()->storage_path;
    $bytes = Storage::disk('signed')->get($path);

    // The same file, now served by an S3 bucket (the AWS SDK's mock handler plays the bucket).
    $requests = [];
    $bucket = function (CommandInterface $command) use ($bytes, $path, &$requests) {
        $requests[] = [$command->getName(), $command['Key'] ?? null, $command['Range'] ?? null];
        if ($command['Key'] !== $path) {
            throw new RuntimeException('Unexpected key '.$command['Key']);
        }
        if ($command->getName() === 'HeadObject') {
            return new Result(['ContentLength' => strlen($bytes), 'ETag' => '"object-version-1"']);
        }
        preg_match('/^bytes=(\d+)-(\d+)$/', (string) $command['Range'], $range);

        return new Result(['Body' => Utils::streamFor(substr($bytes, (int) $range[1], (int) $range[2] - (int) $range[1] + 1))]);
    };
    $mock = new MockHandler;
    foreach (range(1, 12) as $ignored) {
        $mock->append($bucket);
    }
    Storage::set('signed', Storage::build([
        'driver' => 's3', 'key' => 'key', 'secret' => 'secret', 'region' => 'default', 'bucket' => 'ruappstore-artifacts',
        'endpoint' => 'https://storage.test', 'use_path_style_endpoint' => true, 'throw' => true, 'handler' => $mock,
    ]));

    if ($cached) {
        $this->artifactCacheRoot = sys_get_temp_dir().'/delivery-cache-'.bin2hex(random_bytes(8));
        config(['storefront.artifacts.file_cache_path' => $this->artifactCacheRoot]);
        $source = fopen('php://temp', 'w+b');
        fwrite($source, $bytes);
        app(ArtifactFileCache::class)->store(Storage::disk('signed'), $path, hash('sha256', $bytes), strlen($bytes), $source);
        fclose($source);
    }
    $content = function ($response) use ($cached) {
        if (! $cached) {
            return $response->streamedContent();
        }
        ob_start();
        $response->baseResponse->sendContent();

        return ob_get_clean();
    };
    $full = $this->get($downloadUrl)->assertOk()->assertHeader('Accept-Ranges', 'bytes')->assertHeader('Content-Length', (string) strlen($bytes));
    expect($content($full))->toBe($bytes);
    app()->terminate();
    expect(Installation::sole()->status)->toBe(InstallationStatus::Delivered);

    $part = $this->withHeader('Range', 'bytes=10-19')->get($downloadUrl)
        ->assertStatus(206)
        ->assertHeader('Content-Range', 'bytes 10-19/'.strlen($bytes));
    expect($content($part))->toBe(substr($bytes, 10, 10));
    if ($cached) {
        expect(array_column($requests, 0))->not->toContain('GetObject');
    } else {
        expect($requests)->toContain(['GetObject', $path, 'bytes=10-19']);
    }

    $this->withHeader('Range', 'bytes='.(strlen($bytes) + 5).'-')->get($downloadUrl)
        ->assertStatus(416)
        ->assertHeader('Content-Range', 'bytes */'.strlen($bytes));
})->with([false, true]);

afterEach(function () {
    if (isset($this->artifactCacheRoot)) {
        app('files')->deleteDirectory($this->artifactCacheRoot);
    }
});

it('leases a ten minute source URL for object storage without exposing runner credentials', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    Storage::set('artifacts', Storage::build([
        'driver' => 's3', 'key' => 'object-key', 'secret' => 'object-secret', 'region' => 'default',
        'bucket' => 'artifacts', 'endpoint' => 'https://storage.test', 'use_path_style_endpoint' => true,
    ]));
    $source = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data.source');
    parse_str(parse_url($source['download_url'], PHP_URL_QUERY), $query);
    expect(parse_url($source['download_url'], PHP_URL_SCHEME))->toBe('https')
        ->and($query['X-Amz-Expires'])->toBe('600')
        ->and($source['download_url'])->not->toContain(RUNNER_SECRET)
        ->and($source['sha256'])->toBe($this->artifact->sha256);
});

it('adds the compatibility shim to the lease only for apps that share through groups', function () {
    runnerHeartbeat();
    $shim = tempnam(sys_get_temp_dir(), 'shim').'.dylib';
    file_put_contents($shim, "\xCA\xFE\xBA\xBE fake");
    config(['storefront.signing.compat_shim.enabled' => true, 'storefront.signing.compat_shim.path' => $shim]);

    // The fixture app declares no App Group: no shim.
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    expect(worker('POST', '/api/worker/v1/leases', '{}')->json('data.inject_dylibs'))->toBe([]);
    forgetGuards();

    // An app that shares through an App Group gets the shim injected.
    $manager = userWithRoles(RoleSlug::CatalogManager);
    $grouped = CatalogApp::factory()->create(['visibility' => 'PUBLISHED']);
    approveTeamFor('com.example.grouped');
    $ipa = IpaBuilder::app('com.example.grouped')
        ->executable(IpaBuilder::machO(entitlements: [
            'application-identifier' => 'ABCDE12345.com.example.grouped',
            'com.apple.security.application-groups' => ['group.com.example.grouped'],
        ]))->build();
    $artifact = inspected(uploadIpa($manager, $grouped, $ipa));
    test()->postJson("/api/v1/admin/artifacts/{$artifact->public_id}/review", [
        'decision' => 'approve',
        'checklist' => ['source_verified' => true, 'distribution_rights_confirmed' => true, 'inspection_report_reviewed' => true],
        'acknowledge_scan_result' => true,
    ])->assertOk();
    test()->postJson("/api/v1/admin/artifacts/{$artifact->public_id}/publish")->assertOk();
    forgetGuards();
    approveTeamFor('com.example.grouped');

    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$grouped->public_id}/prepare")->assertStatus(202);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->json('data');
    expect($lease['inject_dylibs'])->toHaveCount(1)
        ->and($lease['inject_dylibs'][0]['name'])->toBe('RuStoreCompat.dylib')
        ->and(base64_decode($lease['inject_dylibs'][0]['content']))->toBe(file_get_contents($shim))
        // The vendor's team ID rides along, so the runner can re-prefix Info.plist values built from it.
        ->and($lease['original_team_identifier'])->toBe('ABCDE12345');
    @unlink($shim);
});

it('leases separate jobs to concurrent workers sharing one runner identity', function () {
    runnerHeartbeat();
    foreach (range(1, 2) as $ignored) {
        $build = SignedBuild::create(['artifact_id' => $this->artifact->id, 'device_id' => $this->device->id]);
        app(SigningService::class)->prepare($build);
    }
    $first = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    $second = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($first['job_id'])->not->toBe($second['job_id'])
        ->and($first['signed_build_id'])->not->toBe($second['signed_build_id']);
    worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->assertJsonPath('data', null);
});

it('removes a deleted website listing from the customer catalog and library', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    runnerSigns($this);
    $this->getJson('/api/v1/library')->assertOk()->assertJsonCount(1, 'data');

    forgetGuards();
    asStaff(userWithRoles(RoleSlug::CatalogManager))
        ->deleteJson("/api/v1/admin/apps/{$this->catalogApp->public_id}", ['reason' => 'Removed from website'])
        ->assertOk();

    forgetGuards();
    Sanctum::actingAs($this->customer);
    $this->getJson('/api/v1/library')->assertOk()->assertJsonCount(0, 'data');
    $this->getJson('/api/v1/apps')->assertOk()->assertJsonCount(0, 'data');
});

it('never hands out a manifest or IPA for tampered links, other devices or withdrawn artifacts', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->json('data');
    runnerSigns($this);
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');

    // Another customer cannot see or authorize this installation.
    Sanctum::actingAs(subscribedCustomer());
    $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertStatus(403);

    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest, $match);
    $url = html_entity_decode($match[1]);

    $this->get($url.'x')->assertForbidden();
    $this->travel(InstallationService::DOWNLOAD_MINUTES + 1)->minutes();
    $this->get($url)->assertForbidden();
    $this->travelBack();
    expect(AuditLog::where('action', 'installation.download_rejected')->count())->toBe(2);

    // Revoking the artifact stops delivery at once.
    $admin = userWithRoles(RoleSlug::Admin);
    forgetGuards();
    asStaff($admin)->postJson("/api/v1/admin/artifacts/{$this->artifact->public_id}/revoke", ['reason' => 'Withdrawn'])->assertOk();
    forgetGuards();
    $this->get($url)->assertStatus(409)->assertJsonPath('error.code', 'ARTIFACT_NOT_INSTALLABLE');
    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::Revoked)
        ->and(Installation::sole()->status)->toBe(InstallationStatus::Failed);
});

it('stops installs, links and downloads once the subscription has ended, except for staff', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->json('data');
    runnerSigns($this);
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');

    // The subscription ends (its row stays ACTIVE: only ends_at has passed).
    $this->customer->subscriptions()->update(['ends_at' => now()->subMinute()]);

    // A link handed out before the end yields no manifest...
    forgetGuards();
    $this->get($link['manifest_url'])->assertForbidden()->assertJsonPath('error.code', 'SUBSCRIPTION_REQUIRED');

    // ...and no new link, no new install and no reinstall of the same build.
    Sanctum::actingAs($this->customer->fresh());
    $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertForbidden()->assertJsonPath('error.code', 'SUBSCRIPTION_REQUIRED');
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertForbidden()->assertJsonPath('error.code', 'SUBSCRIPTION_REQUIRED');

    // An IPA URL obtained while subscribed stops working too.
    $this->customer->subscriptions()->update(['ends_at' => now()->addDay()]);
    forgetGuards();
    Sanctum::actingAs($this->customer->fresh());
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');
    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest, $match);
    $this->customer->subscriptions()->update(['ends_at' => now()->subMinute()]);
    $this->get(html_entity_decode($match[1]))->assertForbidden()->assertJsonPath('error.code', 'SUBSCRIPTION_REQUIRED');

    // Staff test installs without a subscription of their own.
    $this->customer->roles()->attach(\App\Models\Role::where('slug', RoleSlug::Support->value)->sole());
    forgetGuards();
    Sanctum::actingAs($this->customer->fresh());
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertSuccessful();
});

it('refuses preparation for devices that are not eligible or not compatible', function () {
    $other = subscribedCustomer();
    Sanctum::actingAs($other);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertJsonPath('error.code', 'DEVICE_NOT_ELIGIBLE');

    $this->device->forceFill(['os_version' => '17.4'])->save();
    forgetGuards();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertForbidden()
        ->assertJsonPath('error.code', 'INCOMPATIBLE_DEVICE');

    // The same iOS 17.4 as an older enrollment stored it: the build number.
    $this->device->forceFill(['os_version' => '21E219'])->save();
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertForbidden()
        ->assertJsonPath('error.code', 'INCOMPATIBLE_DEVICE')
        ->assertJsonPath('error.details.device_os_version', '17.4');
    expect(Installation::count())->toBe(0);
});

it('refuses preparation for devices on iOS above the artifact ceiling', function () {
    // The legacy build supports up to iOS 25; a device on 26 must be turned away.
    $this->artifact->forceFill(['max_ios_version' => '25.99'])->save();
    $this->device->forceFill(['os_version' => '26.2'])->save();
    forgetGuards();
    Sanctum::actingAs($this->customer);

    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertForbidden()
        ->assertJsonPath('error.code', 'INCOMPATIBLE_DEVICE')
        ->assertJsonPath('error.details.max_ios_version', '25.99')
        ->assertJsonPath('error.details.device_os_version', '26.2');
    expect(Installation::count())->toBe(0);

    // A device within the supported range is still accepted.
    $this->device->forceFill(['os_version' => '18.6'])->save();
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertOk();
});

it('lets the customer start over when the signed build of a ready installation is gone', function () {
    runnerHeartbeat();
    $token = $this->customer->createToken('ios')->plainTextToken;
    RefreshToken::create([
        'user_id' => $this->customer->id, 'device_id' => $this->device->id, 'family_id' => 'f1',
        'token_hash' => hash('sha256', 'r'), 'access_token_id' => $this->customer->tokens()->latest('id')->value('id'),
        'expires_at' => now()->addDay(),
    ]);
    $installation = $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202)->json('data');
    runnerSigns($this);
    // Expired on its own, as the launch-shim re-sign did, while the installation still says ready.
    app(StateMachine::class)->transition(SignedBuild::sole(), SignedBuildStatus::Expired, 'Re-signed', Actor::system('test'), extra: ['status_reason' => 'COMPAT_RESIGN']);

    $this->withToken($token)->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertJsonPath('data.install_state.status', 'get');
    $this->withToken($token)->postJson("/api/v1/installations/{$installation['id']}/authorize")
        ->assertStatus(409)
        ->assertJsonPath('error.code', 'ARTIFACT_NOT_INSTALLABLE');
    expect(Installation::sole()->status)->toBe(InstallationStatus::Expired)
        ->and(Installation::sole()->status_reason)->toBe('BUILD_EXPIRED');

    // The next tap signs a new build.
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertStatus(202)
        ->assertJsonPath('data.status', 'PREPARING');
    expect(SignedBuild::count())->toBe(2)
        ->and(Installation::count())->toBe(2);
});

it('keeps the IPA link valid while iOS retries a download it paused behind another app', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->json('data');
    runnerSigns($this);
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');
    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest, $match);

    // iOS downloads one app at a time and retries the queued ones about once a minute.
    $this->travel(30)->minutes();
    $this->get(html_entity_decode($match[1]))->assertOk();
});

it('does not count the HEAD iOS sends before a download as a delivery', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->json('data');
    runnerSigns($this);
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');
    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest, $match);

    $this->call('HEAD', html_entity_decode($match[1]))->assertOk()->assertHeader('Accept-Ranges', 'bytes');
    app()->terminate();

    // The IPA has not been sent: the customer can still ask for a new link.
    expect(Installation::sole()->status)->toBe(InstallationStatus::ManifestFetched);
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk();
});

it('finishes a running download after the app asked for a new install link', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->json('data');
    runnerSigns($this);
    $link = $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk()->json('data');
    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest, $match);

    // The app re-authorizes (a second tap, a refresh) while iOS is still fetching the IPA.
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/installations/{$installation['id']}/authorize")->assertOk();
    forgetGuards();

    $this->get(html_entity_decode($match[1]))->assertOk();
    expect(Installation::sole()->status)->toBe(InstallationStatus::Delivered);
});

it('keeps jobs queued while no runner is online and finishes after restart without signing twice', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    $job = PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole();

    // The runner leases the job, then dies.
    worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->assertJsonPath('data.job_id', $job->public_id);
    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::Signing);

    $this->travel(11)->minutes();
    expect(app(SigningService::class)->recoverExpiredLeases())->toBe(1)
        ->and($job->refresh()->status)->toBe(PipelineJobStatus::Queued)
        ->and(SignedBuild::sole()->status)->toBe(SignedBuildStatus::SigningPending);

    // A second prepare does not create a second build or job.
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    expect(SignedBuild::count())->toBe(1)->and(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->count())->toBe(1);

    runnerHeartbeat();
    runnerSigns($this);
    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::Deliverable)
        ->and($job->refresh()->attempt)->toBe(2);
});

it('queues a fresh runner job when an installation is retried after signing failed', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);

    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    $failedBuild = SignedBuild::sole();
    app(SigningService::class)->failBuild($failedBuild, 'SIGNING_FAILED', 'First signing attempt failed.');

    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    $jobs = PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->orderBy('id')->get();
    $newBuild = SignedBuild::latest('id')->firstOrFail();

    expect($jobs)->toHaveCount(2)
        ->and($jobs[0]->subject_id)->toBe($failedBuild->id)
        ->and($jobs[1]->subject_id)->toBe($newBuild->id)
        ->and($jobs[1]->status)->toBe(PipelineJobStatus::Queued);
});

it('fails a build at once when the runner reports a permanent error', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    forgetGuards();
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    worker('POST', $lease['result_path'], json_encode([
        'status' => 'failed', 'error_code' => 'NESTED_PROFILE_REQUIRED', 'error_message' => 'Watch/ bundles are not supported', 'retryable' => false,
    ]))->assertOk();

    $job = PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole();
    expect($job->status)->toBe(PipelineJobStatus::FailedPermanent)
        ->and($job->attempt)->toBe(1)
        ->and(SignedBuild::sole()->status)->toBe(SignedBuildStatus::SigningFailed)
        ->and(SignedBuild::sole()->status_reason)->toBe('NESTED_PROFILE_REQUIRED');
});

it('requeues a failed signing when the runner does not say it is permanent', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    forgetGuards();
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    worker('POST', $lease['result_path'], json_encode(['status' => 'failed', 'error_code' => 'TIMEOUT', 'error_message' => 'zsign timed out']))->assertOk();

    expect(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole()->status)->toBe(PipelineJobStatus::Queued)
        ->and(SignedBuild::sole()->status)->toBe(SignedBuildStatus::SigningPending);
});

it('rejects a signed build whose profile does not cover the device', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare");
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->json('data');

    $wrong = IpaBuilder::app()->withAppFile('embedded.mobileprovision', ScriptedApple::mobileprovision(
        SigningProfile::sole()->uuid, AppleTeamIdFixture::id(), 'com.example.demo', ['00000000-0000000000000000'],
    ))->build();
    worker('PUT', $lease['upload_path'], $wrong)->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $wrong)]))->assertOk();

    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::ValidationFailed)
        ->and(SignedBuild::sole()->status_reason)->toBe('DEVICE_NOT_IN_PROFILE')
        ->and(Installation::sole()->status)->toBe(InstallationStatus::Failed);
});

it('authenticates the runner with a fresh HMAC signature and a single-use nonce', function () {
    worker('POST', '/api/worker/v1/heartbeat', '{}', secret: 'wrong')->assertUnauthorized();
    worker('POST', '/api/worker/v1/heartbeat', '{}', nonce: 'nonce-used-once-0001')->assertOk();
    worker('POST', '/api/worker/v1/heartbeat', '{}', nonce: 'nonce-used-once-0001')->assertUnauthorized();

    $this->runner->forceFill(['status' => 'DISABLED'])->save();
    worker('POST', '/api/worker/v1/heartbeat', '{}')->assertUnauthorized();
});

it('fails preparation clearly when no runner holds a signing certificate', function () {
    Sanctum::actingAs($this->customer);
    // Provisioning runs at once in the sync test queue, so the answer already shows the failure.
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertOk()->assertJsonPath('data.status', 'FAILED');

    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::SigningFailed)
        ->and(SignedBuild::sole()->status_reason)->toBe('NO_SIGNING_CERTIFICATE')
        ->and(Installation::sole()->status)->toBe(InstallationStatus::Failed);
    $this->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertJsonPath('data.install_state.status', 'failed');
    expect(AppArtifact::sole()->status)->toBe(ArtifactStatus::Published);
});

it('signs a fresh build after the certificate of the old one is revoked', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $this->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare");
    runnerSigns($this);
    $old = SignedBuild::sole();
    expect($old->isDeliverable())->toBeTrue();

    $this->artisan('certificate:revoke', ['sha1' => CERT_SHA1])->assertFailed();
    $this->artisan('certificate:revoke', ['sha1' => CERT_SHA1, '--reason' => 'Key leaked'])->assertSuccessful();

    expect($old->refresh()->status)->toBe(SignedBuildStatus::Revoked)
        ->and($old->status_reason)->toBe('CERTIFICATE_REVOKED');
});

/**
 * A published VPN-style app whose own bundle ID belongs to another team: the listing
 * signs it as com.ruappstore.vpn, and its packet-tunnel extension goes along.
 */
function preparedVpnApp(object $test, bool $widget = false): CatalogApp
{
    runnerHeartbeat()->assertOk();
    approveTeamFor('com.ruappstore.vpn', $test->team);

    $manager = userWithRoles(RoleSlug::CatalogManager);
    $listing = CatalogApp::factory()->create(['visibility' => 'PUBLISHED', 'bundle_identifier' => 'com.ruappstore.vpn']);
    $tunnel = ['application-identifier' => 'OTHERTEAM1.org.example.vpn.tunnel', 'com.apple.developer.networking.networkextension' => ['packet-tunnel-provider']];
    $ipa = IpaBuilder::app('org.example.vpn')
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => 'OTHERTEAM1.org.example.vpn', 'com.apple.security.application-groups' => ['group.org.example.vpn']]))
        ->withExtension('Tunnel', 'org.example.vpn.tunnel', entitlements: $tunnel);
    if ($widget) {
        $ipa->withExtension('Widget', 'org.example.vpn.widget', entitlements: ['application-identifier' => 'OTHERTEAM1.org.example.vpn.widget']);
    }
    $artifact = inspected(uploadIpa($manager, $listing, $ipa->build()));
    test()->postJson("/api/v1/admin/artifacts/{$artifact->public_id}/review", [
        'decision' => 'approve',
        'checklist' => ['source_verified' => true, 'distribution_rights_confirmed' => true, 'inspection_report_reviewed' => true],
        'acknowledge_scan_result' => true,
    ])->assertOk();
    test()->postJson("/api/v1/admin/artifacts/{$artifact->public_id}/publish")->assertOk();
    forgetGuards();

    expect($artifact->refresh()->signingExtensions()[0])->toBe([
        'path' => 'PlugIns/Tunnel.appex',
        'source_bundle_identifier' => 'org.example.vpn.tunnel',
        'bundle_identifier' => 'com.ruappstore.vpn.tunnel',
        'entitlements' => $tunnel,
    ]);

    $token = $test->customer->createToken('ios')->plainTextToken;
    RefreshToken::create([
        'user_id' => $test->customer->id, 'device_id' => $test->device->id, 'family_id' => 'f-vpn',
        'token_hash' => hash('sha256', 'r-vpn'), 'access_token_id' => $test->customer->tokens()->latest('id')->value('id'),
        'expires_at' => now()->addDay(),
    ]);
    $test->withToken($token)->postJson("/api/v1/apps/{$listing->public_id}/prepare")->assertStatus(202);
    $test->vpnToken = $token;

    return $listing;
}

/**
 * Uploads what the runner produced for the leased VPN build and reports success.
 *
 * @param  array<string, mixed>  $lease
 */
function runnerReturns(array $lease, string $signed): void
{
    worker('PUT', $lease['upload_path'], $signed)->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => ['codesign' => 'valid']]))->assertOk();
}

it('signs an app extension with its own profile under the listing bundle ID', function () {
    $listing = preparedVpnApp($this);

    // One profile per bundle ID, both under the listing's ID.
    expect(SigningProfile::orderBy('id')->pluck('bundle_identifier')->all())->toBe(['com.ruappstore.vpn', 'com.ruappstore.vpn.tunnel']);
    $main = SigningProfile::where('bundle_identifier', 'com.ruappstore.vpn')->sole();
    $extension = SigningProfile::where('bundle_identifier', 'com.ruappstore.vpn.tunnel')->sole();

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease['bundle_identifier'])->toBe('com.ruappstore.vpn')
        ->and($lease['profile']['uuid'])->toBe($main->uuid)
        ->and($lease['nested'])->toBe([[
            'path' => 'PlugIns/Tunnel.appex',
            'bundle_identifier' => 'com.ruappstore.vpn.tunnel',
            'profile' => ['uuid' => $extension->uuid, 'content' => $extension->content_encrypted],
        ]]);

    // A well-behaved runner: the app and its extension re-identified, each with its own profile.
    $team = $main->team->apple_team_id;
    runnerReturns($lease, IpaBuilder::app('com.ruappstore.vpn')
        ->withAppFile('embedded.mobileprovision', base64_decode($main->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => "{$team}.com.ruappstore.vpn"]))
        ->withExtension('Tunnel', 'com.ruappstore.vpn.tunnel', entitlements: ['application-identifier' => "{$team}.com.ruappstore.vpn.tunnel"],
            profile: base64_decode($extension->content_encrypted))
        ->build());

    $build = SignedBuild::sole();
    expect($build->status)->toBe(SignedBuildStatus::Deliverable);

    // The install manifest names the ID the signed app carries.
    $installation = Installation::where('app_id', $listing->id)->sole();
    $link = $this->withToken($this->vpnToken)->postJson("/api/v1/installations/{$installation->public_id}/authorize")->assertOk()->json('data');
    forgetGuards();
    expect($this->get($link['manifest_url'])->assertOk()->getContent())->toContain('<string>com.ruappstore.vpn</string>');
});

it('gives extensions another team\'s ID under the app\'s', function () {
    $artifact = preparedVpnApp($this)->publishedArtifact;
    $other = new AppleTeam(['apple_team_id' => 'WU5Y6G68J9']);

    expect($artifact->signingBundleIdentifier($other))->toBe('com.ruappstore.vpn.wu5y6g68j9')
        ->and(array_column($artifact->signingExtensions($other), 'bundle_identifier'))->toBe(['com.ruappstore.vpn.wu5y6g68j9.tunnel'])
        // The primary team keeps the base IDs it already holds at Apple.
        ->and($artifact->signingBundleIdentifier($this->team))->toBe('com.ruappstore.vpn');
});

it('makes the profiles of several extensions side by side, and reuses them next time', function () {
    preparedVpnApp($this, widget: true);

    expect(SigningProfile::orderBy('bundle_identifier')->pluck('bundle_identifier')->all())
        ->toBe(['com.ruappstore.vpn', 'com.ruappstore.vpn.tunnel', 'com.ruappstore.vpn.widget']);
    $uuids = SigningProfile::orderBy('id')->pluck('uuid')->all();

    $build = SignedBuild::sole();
    expect(app(SigningService::class)->prepare($build->fresh()))->toBe('QUEUED_FOR_RUNNER')
        ->and(SigningProfile::orderBy('id')->pluck('uuid')->all())->toBe($uuids);
});

it('routes Apple work and file work to separate queues', function () {
    expect((new PrepareSigningJob(1))->queue)->toBe('apple')
        ->and((new VerifySignatureJob(1))->queue)->toBe('files')
        ->and((new InspectArtifactJob(1))->queue)->toBe('files');
});

it('rejects a signed build whose extension kept its original bundle ID', function () {
    preparedVpnApp($this);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    $main = SigningProfile::where('bundle_identifier', 'com.ruappstore.vpn')->sole();
    $team = $main->team->apple_team_id;

    runnerReturns($lease, IpaBuilder::app('com.ruappstore.vpn')
        ->withAppFile('embedded.mobileprovision', base64_decode($main->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => "{$team}.com.ruappstore.vpn"]))
        ->withExtension('Tunnel', 'org.example.vpn.tunnel')
        ->build());

    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::ValidationFailed)
        ->and(SignedBuild::sole()->status_reason)->toBe('EXTENSION_ID_CHANGED');
});

it('assigns the app its own App Group before its profiles are made', function () {
    $portal = new RecordingAppGroups;
    app()->instance(AppGroupProvisioner::class, $portal);

    preparedVpnApp($this);

    // The app asks for an App Group (its tunnel extension does not): one group, named after the signing ID.
    expect($portal->calls)->toBe([['group.com.ruappstore.vpn', 'com.ruappstore.vpn']])
        ->and(SigningProfile::count())->toBe(2);

    // The group belongs to the App ID: a new profile for it (another device, a renewal) skips the portal.
    SigningProfile::query()->delete();
    app(SigningService::class)->prepare(SignedBuild::sole());
    expect($portal->calls)->toHaveCount(1)
        ->and(SigningProfile::count())->toBe(2);
});

it('still signs when the Apple ID session for App Groups has expired, and tells the operator', function () {
    $portal = new RecordingAppGroups;
    $portal->failure = new AppGroupUnavailable('SESSION_EXPIRED', 'Two-factor code required');
    app()->instance(AppGroupProvisioner::class, $portal);

    preparedVpnApp($this);

    expect(SigningProfile::count())->toBe(2)
        ->and(AuditLog::where('action', 'signing.app_group_unavailable')->sole()->reason)->toContain('apple:portal-login');
});

it('runs a preparation again after its queue worker was killed mid-attempt', function () {
    $jobs = app(PipelineJobService::class);
    $job = $jobs->create(PrepareSigningJob::TYPE, 'stale-prepare', $this->customer);
    $jobs->start($job, 'queue:old');

    // Still running within the job timeout: another worker has it.
    (new PrepareSigningJob($job->id))->handle($jobs);
    expect($job->fresh()->status)->toBe(PipelineJobStatus::Running);

    // The queue redelivers it after the worker died; the dead attempt is closed and the job runs.
    $this->travel(6)->minutes();
    (new PrepareSigningJob($job->id))->handle($jobs);

    $job->refresh();
    expect($job->status)->toBe(PipelineJobStatus::Succeeded)
        ->and($job->attempt)->toBe(2)
        ->and($job->attempts()->orderBy('id')->pluck('result_code')->all())->toBe(['ERROR', 'SUBJECT_MISSING']);
});

it('fails a preparation for good when the queue stops retrying it, instead of leaving it queued', function () {
    $jobs = app(PipelineJobService::class);
    $job = $jobs->create(PrepareSigningJob::TYPE, 'postponed-prepare', $this->customer);
    // Postponed (Apple 5xx) as often as the queue allows: QUEUED, with retries left on paper.
    $attempt = $jobs->start($job, 'queue:a');
    $jobs->postpone($job, $attempt, new \App\Services\Pipeline\RetryLater('App Store Connect error', 60));
    expect($job->fresh()->status)->toBe(PipelineJobStatus::Queued);

    (new PrepareSigningJob($job->id))->failed(new \Illuminate\Queue\MaxAttemptsExceededException('attempted too many times'));

    $job->refresh();
    expect($job->status)->toBe(PipelineJobStatus::FailedPermanent)
        ->and($job->attempts()->latest('id')->first()->result_code)->toBe('ERROR');

    // A job that already finished is left as it is.
    $done = $jobs->create(PrepareSigningJob::TYPE, 'finished-prepare', $this->customer);
    $jobs->succeed($done, $jobs->start($done, 'queue:a'), 'QUEUED_FOR_RUNNER');
    (new PrepareSigningJob($done->id))->failed(null);
    expect($done->fresh()->status)->toBe(PipelineJobStatus::Succeeded);
});

it('prepares a complete build from the app page and reuses it when the customer installs', function () {
    runnerHeartbeat()->assertOk();
    $token = $this->customer->createToken('ios')->plainTextToken;
    RefreshToken::create([
        'user_id' => $this->customer->id, 'device_id' => $this->device->id, 'family_id' => 'f-warm',
        'token_hash' => hash('sha256', 'r-warm'), 'access_token_id' => $this->customer->tokens()->latest('id')->value('id'),
        'expires_at' => now()->addDay(),
    ]);

    $this->withToken($token)->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertOk();
    // A complete background build, without a customer installation or authorization.
    expect(SigningProfile::sole()->bundle_identifier)->toBe('com.example.demo')
        ->and(SignedBuild::count())->toBe(1)
        ->and(Installation::count())->toBe(0)
        ->and(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole()->payload['priority'])->toBe(10);

    runnerSigns($this);
    $build = SignedBuild::sole();
    expect($build->status)->toBe(SignedBuildStatus::Deliverable);

    Queue::fake();
    $this->withToken($token)->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertOk();
    Queue::assertNotPushed(WarmBuildJob::class);

    // The install finds the profile made: no second one.
    Queue::fake([]);
    $uuid = SigningProfile::sole()->uuid;
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")
        ->assertOk()->assertJsonPath('data.status', 'READY_TO_INSTALL');
    expect(SigningProfile::sole()->uuid)->toBe($uuid)
        ->and(SignedBuild::count())->toBe(1)
        ->and(Installation::sole()->signed_build_id)->toBe($build->id);
});

it('does not warm anything for visitors or devices Apple has not registered yet', function () {
    Queue::fake();
    $this->getJson("/api/v1/apps/{$this->catalogApp->public_id}")->assertOk();
    Queue::assertNotPushed(WarmBuildJob::class);
});

it('rebuilds a warmed app when its embedded profile is no longer valid', function (string $invalidity) {
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prewarm($this->device, $this->catalogApp);
    runnerSigns($this);
    $build = SignedBuild::sole();
    $build->profile->forceFill($invalidity === 'revoked'
        ? ['status' => 'REVOKED']
        : ['expires_at' => now()->subMinute()])->save();

    expect($build->fresh()->isDeliverable())->toBeFalse();
    $installation = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    expect(SignedBuild::count())->toBe(2)
        ->and($installation->signed_build_id)->not->toBe($build->id);
})->with(['revoked', 'expired']);

it('promotes an unfinished background build when the customer asks to install it', function () {
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prewarm($this->device, $this->catalogApp);
    $build = SignedBuild::sole();
    expect(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole()->payload['priority'])->toBe(10);

    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    expect(SignedBuild::count())->toBe(1)
        ->and(Installation::sole()->signed_build_id)->toBe($build->id)
        ->and(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->sole()->payload['priority'])->toBe(0);
});

it('moves a promoted build\'s waiting preparation from the background queue to the customer queue', function () {
    runnerHeartbeat()->assertOk();
    Queue::fake([PrepareSigningJob::class]);
    app(InstallationService::class)->prewarm($this->device, $this->catalogApp);
    Queue::assertPushedOn('background', PrepareSigningJob::class);

    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    Queue::assertPushedOn(PrepareSigningJob::QUEUE, PrepareSigningJob::class);
    expect(PipelineJob::where('type', PrepareSigningJob::TYPE)->sole()->payload['priority'])->toBe(0);

    // Whichever copy runs second finds the job taken and does nothing.
    $job = PipelineJob::where('type', PrepareSigningJob::TYPE)->sole();
    (new PrepareSigningJob($job->id))->onQueue(PrepareSigningJob::QUEUE)->handle(app(PipelineJobService::class));
    (new PrepareSigningJob($job->id))->onQueue('background')->handle(app(PipelineJobService::class));
    expect($job->fresh()->attempt)->toBe(1)
        ->and(PipelineJob::where('type', SigningService::RUNNER_JOB_TYPE)->count())->toBe(1);
});

it('warms only a bounded selection and skips incompatible or withdrawn apps', function () {
    runnerHeartbeat()->assertOk();
    config(['storefront.signing.warmup_popular_limit' => 1]);
    foreach (range(1, 2) as $n) {
        $other = CatalogApp::factory()->create(['visibility' => 'PUBLISHED']);
        $artifact = $this->artifact->replicate(['public_id']);
        $artifact->app_id = $other->id;
        $artifact->save();
    }
    Queue::fake();
    app(BuildWarmup::class)->forDevice($this->device);
    Queue::assertPushed(WarmBuildJob::class, 1);
    Queue::assertPushed(WarmBuildJob::class, fn ($job) => $job->queue === 'background');

    // A changed publication cannot be warmed by a stale queued job.
    $job = new WarmBuildJob($this->catalogApp->id, $this->artifact->id, $this->device->id);
    $this->artifact->forceFill(['status' => ArtifactStatus::Revoked])->save();
    $job->handle(app(InstallationService::class));
    expect(SignedBuild::count())->toBe(0);
});

it('starts popular builds when Apple registration completes, only once', function () {
    runnerHeartbeat()->assertOk();
    Queue::fake([WarmBuildJob::class]);
    $device = Device::factory()->make(['user_id' => $this->customer->id, 'device_family' => DeviceFamily::Iphone]);
    $device->setUdid('00008140-000000000000002D');
    $device->save();
    $service = app(DeviceRegistrationService::class);
    $registration = $service->request($device);
    $service->register($registration);
    $service->register($registration);
    Queue::assertPushed(WarmBuildJob::class, 1);
    Queue::assertPushed(WarmBuildJob::class, fn ($job) => $job->deviceId === $device->id && $job->artifactId === $this->artifact->id);
});

it('prioritizes customer signing and starts speculative jobs only on an idle runner', function () {
    // Per-device builds, so each device has a build of its own to lease.
    config(['storefront.signing.shared_builds' => false]);
    runnerHeartbeat()->assertOk();
    config(['storefront.signing.warmup_popular_limit' => 0]);
    $installations = app(InstallationService::class);
    $background = $installations->prewarm($this->device, $this->catalogApp);
    $builds = [];
    foreach (['00008140-000000000000002D', '00008140-000000000000003E'] as $udid) {
        $device = Device::factory()->make(['user_id' => $this->customer->id, 'device_family' => DeviceFamily::Iphone]);
        $device->setUdid($udid);
        $device->save();
        // Each iPhone is paid for on its own.
        \App\Models\Subscription::create(['user_id' => $this->customer->id, 'device_id' => $device->id, 'plan' => 'standard',
            'status' => 'ACTIVE', 'starts_at' => now()->subMinute(), 'ends_at' => now()->addMonth()]);
        $service = app(DeviceRegistrationService::class);
        $service->register($service->request($device));
        $builds[] = $installations->prewarm($device->fresh(), $this->catalogApp);
    }
    $signing = app(SigningService::class);
    $signing->requestBuild($this->artifact, $builds[0]->device);
    $runner = $this->runner->fresh();
    expect($signing->lease($runner)['signed_build_id'])->toBe($builds[0]->public_id)
        // A customer build is signing: the second slot stays free for the next install.
        ->and($signing->lease($runner))->toBeNull();

    // Once that lease has ended, the runner is idle and takes one speculative build.
    $this->travel(SigningService::LEASE_SECONDS + 1)->seconds();
    expect($signing->lease($runner)['signed_build_id'])->toBe($background->public_id)
        ->and($signing->lease($runner))->toBeNull();
});

it('does not prewarm an incompatible app or a device that lost eligibility', function () {
    runnerHeartbeat()->assertOk();
    $this->device->forceFill(['os_version' => '1.0'])->save();
    (new WarmBuildJob($this->catalogApp->id, $this->artifact->id, $this->device->id))
        ->handle(app(InstallationService::class));
    expect(SignedBuild::count())->toBe(0);

    $this->device->latestRegistration->forceFill(['status' => 'APPLE_PENDING'])->save();
    Queue::fake();
    app(BuildWarmup::class)->forDevice($this->device->fresh());
    Queue::assertNotPushed(WarmBuildJob::class);
});

it('embeds a one-time login code in the storefront build and signs the customer in with it', function () {
    runnerHeartbeat();
    $this->catalogApp->forceFill(['is_storefront' => true])->save();

    // Preparing the storefront app mints a device-bound claim and stores it (encrypted) on the build.
    $installation = app(InstallationService::class)
        ->prepare($this->customer, $this->device, $this->catalogApp->refresh());
    $build = $installation->signedBuild;

    expect(StorefrontClaim::where('user_id', $this->customer->id)->where('device_id', $this->device->id)->count())->toBe(1)
        ->and($build->refresh()->bootstrap_claim_encrypted)->not->toBeNull();

    // The runner's lease carries that code, so the signed IPA embeds it in Info.plist.
    Sanctum::actingAs($this->customer);
    $lease = runnerSigns($this);
    expect($lease['bootstrap_claim'] ?? null)->toBe($build->refresh()->bootstrap_claim_encrypted);

    // Redeeming that embedded code signs in this customer, with no password — the zero-tap first launch.
    forgetGuards();
    $this->postJson('/api/v1/storefront/claims/redeem', ['code' => $lease['bootstrap_claim']])
        ->assertStatus(201)
        ->assertJsonPath('data.user.email', $this->customer->email);
});

it('reuses a young storefront installation instead of tearing it down, but not an old one', function () {
    runnerHeartbeat();
    $this->catalogApp->forceFill(['is_storefront' => true])->save();
    $service = app(InstallationService::class);

    // A customer who revisits the install page minutes later (closed Safari, retapped after
    // itms-services showed nothing) resumes the same installation and build — the one-time
    // code is still well inside its TTL, and re-fetching the manifest/IPA does not consume it.
    $first = $service->prepare($this->customer, $this->device, $this->catalogApp->refresh());
    $this->travel(5)->minutes();
    $again = $service->prepare($this->customer, $this->device, $this->catalogApp->refresh());
    expect($again->id)->toBe($first->id)
        ->and($again->signed_build_id)->toBe($first->signed_build_id)
        ->and($again->status)->not->toBe(InstallationStatus::Expired);

    // Once the code could plausibly have expired (default TTL 60 min, 5-minute safety margin),
    // the installation is retired and prepare() mints a fresh one with a fresh code, same as before.
    $this->travel(56)->minutes();
    $stale = $service->prepare($this->customer, $this->device, $this->catalogApp->refresh());
    expect($stale->id)->not->toBe($first->id)
        ->and($stale->signed_build_id)->not->toBe($first->signed_build_id)
        // Preparing vs. already ready picks Failed vs. Expired (InstallationService::prepare);
        // either way the old attempt is retired with the same reason.
        ->and($first->refresh()->status)->toBeIn([InstallationStatus::Expired, InstallationStatus::Failed])
        ->and($first->status_reason)->toBe('BUILD_EXPIRED');
});

it('does not embed a login code for an ordinary app', function () {
    runnerHeartbeat();
    Sanctum::actingAs($this->customer);
    $installation = app(InstallationService::class)
        ->prepare($this->customer, $this->device, $this->catalogApp);

    expect($installation->signedBuild->refresh()->bootstrap_claim_encrypted)->toBeNull();
    $lease = runnerSigns($this);
    expect($lease)->not->toHaveKey('bootstrap_claim');
});

it('imports an IPA from Files, keeps it private to its owner, and makes it installable', function () {
    runnerHeartbeat();
    $bytes = IpaBuilder::app('com.vendor.importme')->info(['CFBundleDisplayName' => 'Imported One'])->build();
    Sanctum::actingAs($this->customer);

    $start = $this->postJson('/api/v1/imports', [
        'filename' => 'My Cool App.ipa', 'size_bytes' => strlen($bytes), 'declaration_accepted' => true,
    ])->assertCreated()->json('data');
    $this->call('PUT', "/api/v1/imports/{$start['id']}/chunks/0", [], [], [], [
        'CONTENT_TYPE' => 'application/octet-stream', 'HTTP_ACCEPT' => 'application/json',
    ], $bytes)->assertOk();
    $complete = $this->postJson("/api/v1/imports/{$start['id']}/complete")->assertCreated()->json('data');
    expect($complete['status'])->toBe('PROVENANCE_REVIEW');

    $importId = $start['import_id'];
    $app = CatalogApp::where('public_id', $importId)->sole();
    expect($app->imported_by_user_id)->toBe($this->customer->id)
        ->and($app->visibility->value)->toBe('HIDDEN')
        ->and($app->bundle_identifier)->toStartWith('com.ruappstore.');

    // Listed for its owner, with the name read from the bundle...
    $this->getJson('/api/v1/imports')->assertOk()
        ->assertJsonPath('data.0.id', $importId)
        ->assertJsonPath('data.0.name', 'Imported One');
    // ...never in the public catalog.
    $catalog = collect($this->getJson('/api/v1/apps')->assertOk()->json('data'));
    expect($catalog->pluck('id'))->not->toContain($importId);

    // Install: approve + publish + prepare a signed build for this device.
    $this->postJson("/api/v1/imports/{$importId}/install")->assertStatus(202)->assertJsonPath('data.status', 'PREPARING');
    $app->refresh();
    expect($app->publishedArtifact()->exists())->toBeTrue()
        ->and(SignedBuild::whereHas('artifact', fn ($q) => $q->where('app_id', $app->id))->exists())->toBeTrue();
});

it("does not let another customer see or install someone else's import", function () {
    $bytes = IpaBuilder::app()->build();
    Sanctum::actingAs($this->customer);
    $importId = $this->postJson('/api/v1/imports', ['filename' => 'A.ipa', 'size_bytes' => strlen($bytes), 'declaration_accepted' => true])
        ->assertCreated()->json('data.import_id');

    Sanctum::actingAs(subscribedCustomer());
    $this->postJson("/api/v1/imports/{$importId}/install")->assertNotFound();
    $this->getJson('/api/v1/imports')->assertOk()->assertJsonCount(0, 'data');
});

it('caps how many imports a customer can start', function () {
    config(['storefront.imports.daily_limit' => 1]);
    $bytes = IpaBuilder::app()->build();
    Sanctum::actingAs($this->customer);
    $this->postJson('/api/v1/imports', ['filename' => 'A.ipa', 'size_bytes' => strlen($bytes), 'declaration_accepted' => true])->assertCreated();
    $this->postJson('/api/v1/imports', ['filename' => 'B.ipa', 'size_bytes' => strlen($bytes), 'declaration_accepted' => true])
        ->assertStatus(409)->assertJsonPath('error.code', 'QUOTA_EXHAUSTED');
});

it('imports an IPA from a link: the server downloads it, inspects it, and the owner can install it', function () {
    runnerHeartbeat();
    $bytes = IpaBuilder::app('com.vendor.linked')->info(['CFBundleDisplayName' => 'Linked App'])->build();
    $fetcher = new FakeLinkFetcher([
        ['location' => 'https://cdn.files.example/blob/123'],
        ['body' => $bytes, 'disposition' => 'attachment; filename="Linked.ipa"'],
    ]);
    app()->instance(LinkFetcher::class, $fetcher);
    Sanctum::actingAs($this->customer);

    $importId = $this->postJson('/api/v1/imports/link', ['url' => 'https://files.example/s/Linked.ipa', 'declaration_accepted' => true])
        ->assertStatus(202)->json('data.id');

    // The queue runs synchronously in tests: downloaded, uploaded and inspected already.
    $list = $this->getJson('/api/v1/imports');
    expect(OpenApiContract::errors($list->getContent(), 'ImportListResponse'))->toBe([]);
    $list->assertOk()
        ->assertJsonPath('data.0.id', $importId)
        ->assertJsonPath('data.0.name', 'Linked App')
        ->assertJsonPath('data.0.status', 'PROVENANCE_REVIEW')
        ->assertJsonPath('data.0.installable', true);
    expect($fetcher->requested)->toBe(['https://files.example/s/Linked.ipa', 'https://cdn.files.example/blob/123']);

    $this->postJson("/api/v1/imports/{$importId}/install")->assertStatus(202)->assertJsonPath('data.status', 'PREPARING');
});

it('shows why a link import failed and does not retry a link that can never work', function () {
    app()->instance(LinkFetcher::class, new FakeLinkFetcher([['body' => '<html>login</html>']]));
    Sanctum::actingAs($this->customer);

    $this->postJson('/api/v1/imports/link', ['url' => 'https://files.example/page', 'declaration_accepted' => true])->assertStatus(202);

    $this->getJson('/api/v1/imports')->assertOk()
        ->assertJsonPath('data.0.status', 'DOWNLOAD_FAILED')
        ->assertJsonPath('data.0.installable', false)
        ->assertJsonPath('data.0.failure_reason', 'По ссылке не файл IPA. Нужна прямая ссылка на скачивание.');
    expect(PipelineJob::where('type', 'FetchImportJob')->sole()->attempt)->toBe(1);
});

it('refuses a link to a private address before starting an import', function () {
    app()->instance(LinkFetcher::class, new FakeLinkFetcher([]));
    Sanctum::actingAs($this->customer);

    $this->postJson('/api/v1/imports/link', ['url' => 'http://169.254.169.254/latest/meta-data', 'declaration_accepted' => true])
        ->assertStatus(422)->assertJsonPath('error.code', 'VALIDATION_FAILED');
    expect(CatalogApp::where('imported_by_user_id', $this->customer->id)->count())->toBe(0);
});

it('lets two customers import the same file', function () {
    $bytes = IpaBuilder::app('com.vendor.shared')->build();
    foreach ([$this->customer, subscribedCustomer()] as $customer) {
        Sanctum::actingAs($customer);
        $start = $this->postJson('/api/v1/imports', ['filename' => 'Shared.ipa', 'size_bytes' => strlen($bytes), 'declaration_accepted' => true])
            ->assertCreated()->json('data');
        $this->call('PUT', "/api/v1/imports/{$start['id']}/chunks/0", [], [], [], [
            'CONTENT_TYPE' => 'application/octet-stream', 'HTTP_ACCEPT' => 'application/json',
        ], $bytes)->assertOk();
        $this->postJson("/api/v1/imports/{$start['id']}/complete")->assertCreated()->assertJsonPath('data.status', 'PROVENANCE_REVIEW');
    }
});

it('deletes an import, frees its file and its slot, but still counts it toward today', function () {
    config(['storefront.imports.total_limit' => 1, 'storefront.imports.daily_limit' => 2]);
    $bytes = IpaBuilder::app('com.vendor.deleteme')->build();
    Sanctum::actingAs($this->customer);
    $start = $this->postJson('/api/v1/imports', ['filename' => 'Del.ipa', 'size_bytes' => strlen($bytes), 'declaration_accepted' => true])
        ->assertCreated()->json('data');
    $this->call('PUT', "/api/v1/imports/{$start['id']}/chunks/0", [], [], [], [
        'CONTENT_TYPE' => 'application/octet-stream', 'HTTP_ACCEPT' => 'application/json',
    ], $bytes)->assertOk();
    $this->postJson("/api/v1/imports/{$start['id']}/complete")->assertCreated();
    $artifact = AppArtifact::whereHas('app', fn ($q) => $q->where('public_id', $start['import_id']))->sole();
    Storage::disk('artifacts')->assertExists($artifact->storage_path);

    // Another customer cannot delete it.
    Sanctum::actingAs(subscribedCustomer());
    $this->deleteJson("/api/v1/imports/{$start['import_id']}")->assertNotFound();

    Sanctum::actingAs($this->customer);
    $this->deleteJson("/api/v1/imports/{$start['import_id']}")->assertOk();
    $this->getJson('/api/v1/imports')->assertOk()->assertJsonCount(0, 'data');
    Storage::disk('artifacts')->assertMissing($artifact->storage_path);
    expect($artifact->refresh()->purged_at)->not->toBeNull();

    // The total slot is free again; the daily cap (2) still counts deleted imports whose file arrived.
    $second = IpaBuilder::app('com.vendor.deleteme2')->build();
    $start = $this->postJson('/api/v1/imports', ['filename' => 'B.ipa', 'size_bytes' => strlen($second), 'declaration_accepted' => true])
        ->assertCreated()->json('data');
    $this->call('PUT', "/api/v1/imports/{$start['id']}/chunks/0", [], [], [], [
        'CONTENT_TYPE' => 'application/octet-stream', 'HTTP_ACCEPT' => 'application/json',
    ], $second)->assertOk();
    $this->postJson("/api/v1/imports/{$start['id']}/complete")->assertCreated();
    $this->deleteJson("/api/v1/imports/{$start['import_id']}")->assertOk();
    $this->postJson('/api/v1/imports', ['filename' => 'C.ipa', 'size_bytes' => 10, 'declaration_accepted' => true])
        ->assertStatus(409)->assertJsonPath('error.code', 'QUOTA_EXHAUSTED');
});

it('frees the daily slot of an upload that never reached the server once it is deleted', function () {
    config(['storefront.imports.daily_limit' => 1]);
    Sanctum::actingAs($this->customer);

    // The connection drops mid-upload: the import is open but its file never arrives.
    $first = $this->postJson('/api/v1/imports', ['filename' => 'Big.ipa', 'size_bytes' => 10, 'declaration_accepted' => true])
        ->assertCreated()->json('data');
    // While it is still in progress it holds the day's slot...
    $this->postJson('/api/v1/imports', ['filename' => 'Big.ipa', 'size_bytes' => 10, 'declaration_accepted' => true])
        ->assertStatus(409)->assertJsonPath('error.code', 'QUOTA_EXHAUSTED');

    // ...but once the customer deletes it, trying again is allowed.
    $this->deleteJson("/api/v1/imports/{$first['import_id']}")->assertOk();
    $this->postJson('/api/v1/imports', ['filename' => 'Big.ipa', 'size_bytes' => 10, 'declaration_accepted' => true])->assertCreated();
});

describe('builds shared by the Apple team', function () {
    /** Another iPhone of the customer, registered with the team. */
    function teamDevice(object $test, string $udid): Device
    {
        $device = Device::factory()->make(['user_id' => $test->customer->id, 'device_family' => DeviceFamily::Iphone]);
        $device->setUdid($udid);
        $device->save();
        // Each iPhone is paid for on its own.
        \App\Models\Subscription::create(['user_id' => $test->customer->id, 'device_id' => $device->id, 'plan' => 'standard',
            'status' => 'ACTIVE', 'starts_at' => now()->subMinute(), 'ends_at' => now()->addMonth()]);
        $service = app(DeviceRegistrationService::class);
        $service->register($service->request($device));

        return $device->fresh();
    }

    /** The runner signs whatever it leases next, embedding that build's own profile. */
    function signNextLease(): SignedBuild
    {
        $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
        expect($lease)->not->toBeNull();
        $build = SignedBuild::where('public_id', $lease['signed_build_id'])->sole();
        $signed = signedIpa($build->profile);
        worker('PUT', $lease['upload_path'], $signed)->assertCreated();
        worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => ['codesign' => 'valid']]))->assertOk();

        return $build->fresh();
    }

    it('serves a second device of the team at once from the build signed for the first', function () {
        runnerHeartbeat()->assertOk();
        $second = teamDevice($this, '00008140-000000000000002D');
        $installations = app(InstallationService::class);

        $first = $installations->prepare($this->customer, $this->device, $this->catalogApp);
        $build = signNextLease();
        expect($first->fresh()->status)->toBe(InstallationStatus::ReadyToInstall)
            ->and($build->isShared())->toBeTrue()
            ->and($build->profile->covers($second))->toBeTrue();

        // No new profile, no new signing: the second iPhone is ready immediately.
        $again = $installations->prepare($this->customer, $second, $this->catalogApp);
        expect($again->status)->toBe(InstallationStatus::ReadyToInstall)
            ->and($again->signed_build_id)->toBe($build->id)
            ->and(SignedBuild::count())->toBe(1)
            ->and(SigningProfile::count())->toBe(1)
            ->and($installations->authorize($again, $second, null)['install_url'])->toStartWith('itms-services://');
    });

    it('signs a Yaqin relay-hook app per device, never shared, so its relay can match a subscription', function () {
        // The test artifact's bundle is com.example.demo; treat it as the Yaqin relay hook.
        config(['storefront.signing.relay_hook.yaqin_bundle_ids' => ['com.example.demo']]);
        runnerHeartbeat()->assertOk();
        $second = teamDevice($this, '00008140-0000000000000A10');
        $installations = app(InstallationService::class);

        $installations->prepare($this->customer, $this->device, $this->catalogApp);
        $build = signNextLease();
        // Per device: this build carries only this device's UDID, so the relay can read it and tie
        // the install to a subscription; a second device needs its own build, not this one.
        expect($build->isShared())->toBeFalse()
            ->and($build->device_id)->toBe($this->device->id)
            ->and($build->profile->covers($second))->toBeFalse();

        $again = $installations->prepare($this->customer, $second, $this->catalogApp);
        expect($again->signed_build_id)->not->toBe($build->id);
    });

    it('signs again for a device that joined later, and the older build keeps serving its devices', function () {
        runnerHeartbeat()->assertOk();
        $installations = app(InstallationService::class);
        $installations->prepare($this->customer, $this->device, $this->catalogApp);
        $older = signNextLease();

        $late = teamDevice($this, '00008140-000000000000003E');
        expect($older->serves($late))->toBeFalse();
        $installation = $installations->prepare($this->customer, $late, $this->catalogApp);
        expect($installation->status)->toBe(InstallationStatus::Preparing);
        $newer = signNextLease();

        expect($installation->fresh()->status)->toBe(InstallationStatus::ReadyToInstall)
            ->and($newer->id)->not->toBe($older->id)
            ->and($newer->profile->covers($late))->toBeTrue()
            ->and($newer->profile->covers($this->device))->toBeTrue()
            // Both device sets keep their profile; the older build is still installable.
            ->and(SigningProfile::count())->toBe(2)
            ->and($older->fresh()->isDeliverable())->toBeTrue()
            ->and($older->fresh()->serves($this->device))->toBeTrue();
    });

    it('rejects a shared build whose profile does not list every device it was made for', function () {
        runnerHeartbeat()->assertOk();
        $other = teamDevice($this, '00008140-000000000000004F');
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
        $build = SignedBuild::where('public_id', $lease['signed_build_id'])->sole();
        $signed = signedIpa($build->profile);
        // The profile row now claims a device the embedded profile does not list.
        $stranger = teamDevice($this, '00008140-000000000000005A');
        $build->profile->forceFill(['device_ids' => [...$build->profile->device_ids, $stranger->id]])->save();
        worker('PUT', $lease['upload_path'], $signed)->assertCreated();
        worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'sha256' => hash('sha256', $signed), 'report' => ['codesign' => 'valid']]))->assertOk();

        expect($build->fresh()->status)->toBe(SignedBuildStatus::ValidationFailed)
            ->and($build->fresh()->status_reason)->toBe('DEVICE_NOT_IN_PROFILE')
            ->and($build->profile->covers($other))->toBeTrue();
    });

    it('keeps the most installed apps signed for every current device of the team', function () {
        runnerHeartbeat()->assertOk();
        $warmup = app(BuildWarmup::class);
        // A ready build of the device's own (signed before sharing) does not serve the team.
        config(['storefront.signing.shared_builds' => false]);
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        expect(signNextLease()->isShared())->toBeFalse();
        config(['storefront.signing.shared_builds' => true]);

        expect($warmup->forTeams())->toBe(1)
            // Already on its way for this device set: nothing new.
            ->and($warmup->forTeams())->toBe(0);
        $build = signNextLease();
        expect($build->isShared())->toBeTrue()
            ->and($build->installations()->exists())->toBeFalse()
            ->and($warmup->forTeams())->toBe(0);

        // A device joins (its own registration warm-up held back): the build does not list it,
        // so the app is signed again for the new device set.
        Queue::fake([WarmBuildJob::class]);
        teamDevice($this, '00008140-000000000000006B');
        expect($warmup->forTeams())->toBe(1);

        config(['storefront.signing.team_presign_limit' => 0]);
        expect($warmup->forTeams())->toBe(0);
    });

    it('signs for each device alone when sharing is switched off', function () {
        config(['storefront.signing.shared_builds' => false]);
        runnerHeartbeat()->assertOk();
        $installation = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);

        expect($installation->signedBuild->device_id)->toBe($this->device->id)
            ->and(SigningProfile::sole()->device_id)->toBe($this->device->id);
    });
});

it('locks the device before the installations on prepare and reuses the active one', function () {
    runnerHeartbeat()->assertOk();
    $queries = [];
    DB::listen(function (QueryExecuted $query) use (&$queries) {
        $queries[] = $query->sql;
    });

    $first = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $second = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);

    $deviceLock = collect($queries)->search(fn (string $sql) => str_contains($sql, 'from `devices`') && str_contains($sql, 'for update'));
    $installations = collect($queries)->search(fn (string $sql) => str_contains($sql, 'from `installations`') && str_contains($sql, 'for update'));
    expect($deviceLock)->not->toBeFalse()
        ->and($deviceLock)->toBeLessThan($installations)
        ->and($second->id)->toBe($first->id)
        ->and(Installation::count())->toBe(1);
});

it('answers 503 with Retry-After when object storage cannot report the IPA size', function () {
    runnerHeartbeat()->assertOk();
    $installation = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    Storage::fake('signed');
    $this->mock(InstallationService::class)->shouldReceive('downloadPath')->andReturn('builds/missing.ipa');

    $url = URL::temporarySignedRoute('api.downloads.installation', now()->addMinutes(5), ['installation' => $installation->public_id]);
    $this->get($url)->assertStatus(503)->assertHeader('Retry-After', '30');
});

/**
 * What a delta-aware runner uploads in place of the whole signed IPA: the entries that differ from the
 * original (and the ones every pack carries) plus the manifest of the final IPA (docs/adr/DELTA_BUILDS.md).
 */
function deltaPackFor(string $baseIpa, string $signedIpa, string $baseSha256): string
{
    $files = [];
    foreach (['base' => $baseIpa, 'signed' => $signedIpa, 'pack' => ''] as $name => $bytes) {
        $files[$name] = tempnam(sys_get_temp_dir(), "delta-{$name}");
        file_put_contents($files[$name], $bytes);
    }
    $base = new ZipArchive;
    $base->open($files['base']);
    $signed = new ZipArchive;
    $signed->open($files['signed']);
    $known = [];
    for ($i = 0; $i < $base->numFiles; $i++) {
        $stat = $base->statIndex($i);
        $known[$stat['name']] = [$stat['crc'], $stat['size']];
    }

    $pack = new ZipArchive;
    $pack->open($files['pack'], ZipArchive::OVERWRITE);
    $entries = [];
    for ($i = 0; $i < $signed->numFiles; $i++) {
        $stat = $signed->statIndex($i);
        $name = $stat['name'];
        $mandatory = preg_match('#/(Info\.plist|embedded\.mobileprovision)$|/_CodeSignature/CodeResources$#', $name) === 1;
        $same = ! $mandatory && ($known[$name] ?? null) === [$stat['crc'], $stat['size']];
        $entries[] = [$name, $same ? 0 : 1];
        if (! $same) {
            str_ends_with($name, '/') ? $pack->addEmptyDir($name) : $pack->addFromString($name, (string) $signed->getFromIndex($i));
        }
    }
    // The record pair every base entry is written with: the signed IPA's first non-directory record.
    $pair = ['made_by' => 0, 'external' => 0];
    foreach (ZipDirectory::read($files['signed'])['records'] as $record) {
        if (! str_ends_with($record->name, '/')) {
            $pair = ['made_by' => unpack('v', substr($record->raw, 4, 2))[1], 'external' => $record->externalAttributes];
            break;
        }
    }
    $manifest = 'Payload/.delta-manifest.json';
    $pack->addFromString($manifest, json_encode(['version' => 1, 'base_sha256' => $baseSha256] + $pair + ['entries' => $entries]));
    $pack->setCompressionName($manifest, ZipArchive::CM_STORE);
    $pack->close();
    $base->close();
    $signed->close();
    $bytes = (string) file_get_contents($files['pack']);
    array_map('unlink', $files);

    return $bytes;
}

it('keeps a delta build as a pack and delivers the composed IPA, with ranges', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    runnerHeartbeat()->assertOk();
    $installation = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease['delta'])->toBe(['enabled' => true]);

    $signed = signedIpa(SigningProfile::sole());
    $pack = deltaPackFor(Storage::disk('artifacts')->get($this->artifact->storage_path), $signed, $this->artifact->sha256);
    worker('PUT', $lease['upload_path'], $pack, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v1'])->assertCreated()->assertJsonPath('data.sha256', hash('sha256', $pack));
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v1', 'sha256' => hash('sha256', $pack), 'report' => ['codesign' => 'valid']]))->assertOk();

    $build = SignedBuild::sole();
    expect($build->status)->toBe(SignedBuildStatus::Deliverable)
        ->and($build->format)->toBe('delta-v1')
        ->and($build->storage_path)->toEndWith('.pack')
        ->and($build->size_bytes)->toBe(strlen($pack))
        ->and($build->delivered_size)->toBeGreaterThan(0);

    Sanctum::actingAs($this->customer);
    $link = $this->postJson("/api/v1/installations/{$installation->public_id}/authorize")->assertOk()->json('data');
    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest->getContent(), $match);
    $downloadUrl = html_entity_decode($match[1]);

    $whole = $this->get($downloadUrl)->assertOk()->assertHeader('Accept-Ranges', 'bytes')->assertHeader('Content-Length', (string) $build->delivered_size);
    $ipa = $whole->streamedContent();
    expect(strlen($ipa))->toBe($build->delivered_size);

    // The composed file is the signed IPA, entry for entry.
    $path = tempnam(sys_get_temp_dir(), 'composed');
    file_put_contents($path, $ipa);
    $expected = tempnam(sys_get_temp_dir(), 'signed');
    file_put_contents($expected, $signed);
    $composed = new ZipArchive;
    $reference = new ZipArchive;
    expect($composed->open($path, ZipArchive::CHECKCONS))->toBeTrue()->and($reference->open($expected))->toBeTrue()
        ->and($composed->numFiles)->toBe($reference->numFiles);
    for ($i = 0; $i < $reference->numFiles; $i++) {
        expect($composed->getNameIndex($i))->toBe($reference->getNameIndex($i))
            ->and($composed->getFromIndex($i))->toBe($reference->getFromIndex($i));
    }
    exec('unzip -tq '.escapeshellarg($path).' 2>&1', $lines, $status);
    expect($status)->toBe(0, implode("\n", $lines));
    @unlink($path);
    @unlink($expected);

    $size = strlen($ipa);
    $this->get($downloadUrl, ['Range' => 'bytes=10-99'])->assertStatus(206)->assertHeader('Content-Range', "bytes 10-99/{$size}")->assertHeader('Content-Length', '90');
    expect($this->get($downloadUrl, ['Range' => 'bytes=10-99'])->streamedContent())->toBe(substr($ipa, 10, 90));
    expect($this->get($downloadUrl, ['Range' => 'bytes=-40'])->streamedContent())->toBe(substr($ipa, -40));
    $this->get($downloadUrl, ['Range' => "bytes={$size}-"])->assertStatus(416);

    // HEAD answers from the recorded size alone: iOS gives up on a HEAD that waits for the original to be
    // fetched and the IPA planned, and then never starts the download.
    Storage::disk('artifacts')->delete($this->artifact->storage_path);
    $this->call('HEAD', $downloadUrl)->assertOk()->assertHeader('Content-Length', (string) $size)->assertHeader('Accept-Ranges', 'bytes');
    $this->call('HEAD', $downloadUrl, server: ['HTTP_RANGE' => 'bytes=10-99'])->assertStatus(206)->assertHeader('Content-Range', "bytes 10-99/{$size}");
    app()->terminate();
});

it('does not offer delta builds below the size threshold or with the switch off', function (bool $enabled, int $minBytes) {
    config(['storefront.signing.delta_builds.enabled' => $enabled, 'storefront.signing.delta_builds.min_bytes' => $minBytes]);
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease['delta'])->toBe(['enabled' => false]);
})->with([
    'switched off' => [false, 0],
    'artifact smaller than the threshold' => [true, 1 << 40],
]);

it('refuses a pack that does not belong to the artifact and signs that app whole from then on', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    $pack = deltaPackFor(Storage::disk('artifacts')->get($this->artifact->storage_path), signedIpa(SigningProfile::sole()), str_repeat('f', 64));
    worker('PUT', $lease['upload_path'], $pack, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v1'])->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v1', 'sha256' => hash('sha256', $pack), 'report' => []]))->assertOk();

    $build = SignedBuild::sole();
    expect($build->status)->toBe(SignedBuildStatus::ValidationFailed)
        ->and($build->status_reason)->toBe('DELTA_BASE_MISMATCH')
        ->and(app(SigningService::class)->deltaAllowed($build, $this->artifact))->toBeFalse();
});

it('rejects a result whose format differs from what was uploaded, and an unknown format', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    worker('PUT', $lease['upload_path'], 'x', headers: ['HTTP_X_BUILD_FORMAT' => 'surprise'])->assertStatus(422);

    $signed = signedIpa(SigningProfile::sole());
    worker('PUT', $lease['upload_path'], $signed)->assertCreated();
    // Uploaded whole, reported as a pack.
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v1', 'sha256' => hash('sha256', $signed), 'report' => []]))->assertStatus(409)->assertJsonPath('error.code', 'UPLOAD_CORRUPT');
});

it('keeps apps that go out as delta builds signed for every team, popular or not', function () {
    runnerHeartbeat()->assertOk();
    $warmup = app(BuildWarmup::class);
    // No popularity-based pre-signing at all: only the delta rule can start a build here.
    config(['storefront.signing.team_presign_limit' => 0, 'storefront.signing.delta_builds.min_bytes' => 0]);

    config(['storefront.signing.delta_builds.enabled' => false]);
    expect($warmup->forTeams())->toBe(0);

    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 1 << 40]);
    expect($warmup->forTeams())->toBe(0);

    config(['storefront.signing.delta_builds.min_bytes' => 0]);
    expect($warmup->forTeams())->toBe(1)
        ->and($warmup->forTeams())->toBe(0);
    $build = signNextLease();
    expect($build->isShared())->toBeTrue()->and($build->installations()->exists())->toBeFalse();
});

it('verifies a delta pack without running the malware scanner', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    $scanner = Mockery::mock(MalwareScanner::class);
    $scanner->shouldReceive('scan')->never();
    $this->app->instance(MalwareScanner::class, $scanner);
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    $pack = deltaPackFor(Storage::disk('artifacts')->get($this->artifact->storage_path), signedIpa(SigningProfile::sole()), $this->artifact->sha256);
    worker('PUT', $lease['upload_path'], $pack, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v1'])->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v1', 'sha256' => hash('sha256', $pack), 'report' => []]))->assertOk();

    expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::Deliverable);
});

/**
 * A delta-v2 pack (docs/adr/DELTA_V3.md) of a signed IPA: like deltaPackFor, but every changed Mach-O is a
 * segmented entry (team, core, team) and its core chunks are written to $corePath.
 *
 * @param  null|callable(array): array  $tamper  changes the manifest before it is written
 */
function deltaV2PackFor(string $baseIpa, string $signedIpa, string $baseSha256, string $corePath, ?callable $tamper = null): string
{
    $files = [];
    foreach (['base' => $baseIpa, 'signed' => $signedIpa, 'pack' => ''] as $name => $bytes) {
        $files[$name] = tempnam(sys_get_temp_dir(), "delta2-{$name}");
        file_put_contents($files[$name], $bytes);
    }
    $chunk = fn (string $data, bool $final) => deflate_add(deflate_init(ZLIB_ENCODING_RAW, ['level' => 6]), $data, $final ? ZLIB_FINISH : ZLIB_FULL_FLUSH);
    $base = new ZipArchive;
    $base->open($files['base']);
    $signed = new ZipArchive;
    $signed->open($files['signed']);
    $known = [];
    for ($i = 0; $i < $base->numFiles; $i++) {
        $stat = $base->statIndex($i);
        $known[$stat['name']] = [$stat['crc'], $stat['size']];
    }

    $pack = new ZipArchive;
    $pack->open($files['pack'], ZipArchive::OVERWRITE);
    $entries = [];
    $team = '';
    $core = '';
    for ($i = 0; $i < $signed->numFiles; $i++) {
        $stat = $signed->statIndex($i);
        $name = $stat['name'];
        $data = (string) $signed->getFromIndex($i);
        $mandatory = preg_match('#/(Info\.plist|embedded\.mobileprovision)$|/_CodeSignature/CodeResources$#', $name) === 1;
        if (! $mandatory && ($known[$name] ?? null) === [$stat['crc'], $stat['size']]) {
            $entries[] = [$name, 0];
        } elseif (str_starts_with($data, "\xCF\xFA\xED\xFE") && strlen($data) >= 3) {
            $cuts = [0, intdiv(strlen($data), 3), intdiv(2 * strlen($data), 3), strlen($data)];
            $segments = [];
            foreach (['t', 'c', 't'] as $index => $kind) {
                $bytes = $chunk(substr($data, $cuts[$index], $cuts[$index + 1] - $cuts[$index]), $index === 2);
                $segments[] = [$kind, strlen($kind === 't' ? $team : $core), strlen($bytes)];
                $kind === 't' ? $team .= $bytes : $core .= $bytes;
            }
            $entries[] = [$name, 2, ['crc' => crc32($data), 'size' => strlen($data), 'segments' => $segments]];
        } else {
            $entries[] = [$name, 1];
            str_ends_with($name, '/') ? $pack->addEmptyDir($name) : $pack->addFromString($name, $data);
        }
    }
    $pair = ['made_by' => 0, 'external' => 0];
    foreach (ZipDirectory::read($files['signed'])['records'] as $record) {
        if (! str_ends_with($record->name, '/')) {
            $pair = ['made_by' => unpack('v', substr($record->raw, 4, 2))[1], 'external' => $record->externalAttributes];
            break;
        }
    }
    file_put_contents($corePath, $core);
    $pack->addFromString('Payload/.delta-team.bin', $team);
    $pack->setCompressionName('Payload/.delta-team.bin', ZipArchive::CM_STORE);
    $manifest = ['version' => 2, 'base_sha256' => $baseSha256, 'core_sha256' => hash('sha256', $core)] + $pair + ['entries' => $entries];
    $pack->addFromString('Payload/.delta-manifest.json', json_encode($tamper ? $tamper($manifest) : $manifest));
    $pack->setCompressionName('Payload/.delta-manifest.json', ZipArchive::CM_STORE);
    $pack->close();
    $base->close();
    $signed->close();
    $bytes = (string) file_get_contents($files['pack']);
    array_map('unlink', $files);

    return $bytes;
}

function deltaCoreAt(?string $path): void
{
    app()->instance(DeltaCoreLocator::class, new class($path) implements DeltaCoreLocator
    {
        public function __construct(private readonly ?string $path) {}

        public function localPath(string $sha256): ?string
        {
            return $this->path;
        }
    });
}

it('verifies a delta-v2 pack by inflating its segmented entries and delivers the composed IPA', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    runnerHeartbeat()->assertOk();
    $installation = app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    $core = tempnam(sys_get_temp_dir(), 'core');
    $signed = signedIpa(SigningProfile::sole());
    $pack = deltaV2PackFor(Storage::disk('artifacts')->get($this->artifact->storage_path), $signed, $this->artifact->sha256, $core);
    expect($pack)->toContain('"segments"');
    deltaCoreAt($core);
    // Uploaded under the v1 label: the worker endpoints for delta-v2 come with the core storage.
    worker('PUT', $lease['upload_path'], $pack, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v1'])->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v1', 'sha256' => hash('sha256', $pack), 'report' => []]))->assertOk();

    $build = SignedBuild::sole();
    expect($build->status)->toBe(SignedBuildStatus::Deliverable, (string) $build->status_reason)->and($build->delivered_size)->toBeGreaterThan(0);

    Sanctum::actingAs($this->customer);
    $link = $this->postJson("/api/v1/installations/{$installation->public_id}/authorize")->assertOk()->json('data');
    forgetGuards();
    $manifest = $this->get($link['manifest_url'])->assertOk();
    preg_match('#<string>(http[^<]+/downloads/installations/[^<]+)</string>#', $manifest->getContent(), $match);
    $downloadUrl = html_entity_decode($match[1]);

    $ipa = $this->get($downloadUrl)->assertOk()->assertHeader('Content-Length', (string) $build->delivered_size)->streamedContent();
    $path = tempnam(sys_get_temp_dir(), 'composed');
    file_put_contents($path, $ipa);
    $expected = tempnam(sys_get_temp_dir(), 'signed');
    file_put_contents($expected, $signed);
    $composed = new ZipArchive;
    $reference = new ZipArchive;
    expect($composed->open($path, ZipArchive::CHECKCONS))->toBeTrue()->and($reference->open($expected))->toBeTrue()
        ->and($composed->numFiles)->toBe($reference->numFiles);
    for ($i = 0; $i < $reference->numFiles; $i++) {
        expect($composed->getNameIndex($i))->toBe($reference->getNameIndex($i))
            ->and($composed->getFromIndex($i))->toBe($reference->getFromIndex($i));
    }
    @unlink($path);
    @unlink($expected);
    expect($this->get($downloadUrl, ['Range' => 'bytes=10-99'])->assertStatus(206)->streamedContent())->toBe(substr($ipa, 10, 90));

    // Without its core the build cannot be composed: a temporary failure, as for a missing base.
    deltaCoreAt(null);
    $this->get($downloadUrl)->assertStatus(503)->assertHeader('Retry-After', '30');
    @unlink($core);
    app()->terminate();
});

it('fails a delta-v2 pack whose segmented entry does not match its CRC-32, or whose core is missing', function (bool $tamper, ?bool $withCore, string $reason) {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');

    $core = tempnam(sys_get_temp_dir(), 'core');
    $pack = deltaV2PackFor(Storage::disk('artifacts')->get($this->artifact->storage_path), signedIpa(SigningProfile::sole()), $this->artifact->sha256, $core,
        $tamper ? function (array $manifest) {
            foreach ($manifest['entries'] as &$entry) {
                if ($entry[1] === 2) {
                    $entry[2]['crc'] ^= 1;
                }
            }

            return $manifest;
        } : null);
    deltaCoreAt($withCore ? $core : null);
    worker('PUT', $lease['upload_path'], $pack, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v1'])->assertCreated();
    worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v1', 'sha256' => hash('sha256', $pack), 'report' => []]))->assertOk();
    @unlink($core);

    expect(SignedBuild::sole())->status->toBe(SignedBuildStatus::ValidationFailed)->status_reason->toBe($reason);
})->with([
    'a wrong CRC-32' => [true, true, 'DELTA_INVALID'],
    'no core' => [false, false, 'DELTA_CORE_MISSING'],
]);

it('starts delta builds for a team even when the signed-build budget is used up', function () {
    runnerHeartbeat()->assertOk();
    $warmup = app(BuildWarmup::class);
    config(['storefront.signing.team_presign_limit' => 10, 'storefront.build_storage.budget_bytes' => 0]);

    // Whole builds: the budget is full, nothing starts.
    config(['storefront.signing.delta_builds.enabled' => false]);
    expect($warmup->forTeams())->toBe(0);

    // The same app as a delta build only needs the disk rule.
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 0]);
    expect($warmup->forTeams())->toBe(1);

    // And not when the disk is filling.
    config(['storefront.build_storage.min_free_disk_ratio' => 1.0]);
    expect($warmup->forTeams())->toBe(0);
});

it('offers delta builds for an app switched over to them, whatever its size', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 1 << 40]);
    $this->catalogApp->forceFill(['delta_builds_at' => now()])->save();
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);

    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease['delta'])->toBe(['enabled' => true]);
});

it('replaces a team\'s whole build with a delta build, least installed apps first', function () {
    config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.min_bytes' => 1 << 40]);
    runnerHeartbeat()->assertOk();
    app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
    $whole = signNextLease();
    expect($whole->status)->toBe(SignedBuildStatus::Deliverable)->and($whole->isShared())->toBeTrue()->and($whole->format)->toBe('full');

    // Just signed for an install in progress: left alone.
    $this->artisan('signing:convert-delta', ['--least-popular' => 5])->assertSuccessful();
    expect($whole->fresh()->status)->toBe(SignedBuildStatus::Deliverable);

    $this->travel(2)->hours();
    $this->artisan('signing:convert-delta', ['--least-popular' => 5, '--dry-run' => true])->assertSuccessful();
    expect($whole->fresh()->status)->toBe(SignedBuildStatus::Deliverable);

    $this->artisan('signing:convert-delta', ['--least-popular' => 5])->assertSuccessful();
    expect($whole->fresh()->status)->toBe(SignedBuildStatus::Expired)
        ->and($whole->fresh()->purged_at)->not->toBeNull()
        ->and($this->catalogApp->fresh()->delta_builds_at)->not->toBeNull();

    // The team's replacement goes out as a delta build.
    $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    expect($lease['delta'])->toBe(['enabled' => true])
        ->and(SignedBuild::where('public_id', $lease['signed_build_id'])->sole()->isShared())->toBeTrue();

    // Nothing whole is left to replace.
    $this->artisan('signing:convert-delta', ['--least-popular' => 5])->expectsOutput('No app to convert.')->assertSuccessful();
});

describe('delta v3: shared core + team patch', function () {
    beforeEach(function () {
        config(['storefront.signing.delta_builds.enabled' => true, 'storefront.signing.delta_builds.v2' => true,
            // Below the size threshold: with v3 on it no longer applies.
            'storefront.signing.delta_builds.min_bytes' => 1 << 40]);
    });

    /** A core manifest (docs/adr/DELTA_V3.md) for a blob of $blobSize bytes. */
    function coreManifest(string $artifactSha256, int $blobSize): array
    {
        return ['version' => 1, 'artifact_sha256' => $artifactSha256, 'entries' => [
            'Payload/Demo.app/Demo' => [[4096, 8192, str_repeat('ab', 32), 0, $blobSize - 10, false], [9000, 9100, str_repeat('cd', 32), $blobSize - 10, 10, true]],
        ]];
    }

    function base64url(string $bytes): string
    {
        return rtrim(strtr(base64_encode($bytes), '+/', '-_'), '=');
    }

    /** PUT core with a query string: the runner signs the path without it (as the middleware checks). */
    function workerCorePart(string $path, string $query, string $body, array $headers = []): TestResponse
    {
        $timestamp = (string) time();
        $nonce = Str::random(24);
        $hash = hash('sha256', $body);

        return test()->call('PUT', $path.'?'.$query, [], [], [], [
            'HTTP_X_RUNNER_KEY' => 'rk_test', 'HTTP_X_TIMESTAMP' => $timestamp, 'HTTP_X_NONCE' => $nonce, 'HTTP_X_CONTENT_SHA256' => $hash,
            'HTTP_X_SIGNATURE' => VerifyWorkerSignature::sign(RUNNER_SECRET, 'PUT', $path, $timestamp, $nonce, $hash),
            'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json',
        ] + $headers, $body);
    }

    /** A `delta-v2` pack naming $coreSha256 (only what the backend reads of it here). */
    function deltaV2Pack(string $baseSha256, ?string $coreSha256): string
    {
        $path = tempnam(sys_get_temp_dir(), 'pack-v2');
        $zip = new ZipArchive;
        $zip->open($path, ZipArchive::OVERWRITE);
        $zip->addFromString('Payload/.delta-team.bin', random_bytes(32));
        $zip->setCompressionName('Payload/.delta-team.bin', ZipArchive::CM_STORE);
        $zip->addFromString('Payload/.delta-manifest.json', json_encode(['version' => 2, 'base_sha256' => $baseSha256, 'core_sha256' => $coreSha256,
            'made_by' => 0, 'external' => 0, 'entries' => []]));
        $zip->setCompressionName('Payload/.delta-manifest.json', ZipArchive::CM_STORE);
        $zip->close();
        $bytes = (string) file_get_contents($path);
        unlink($path);

        return $bytes;
    }

    function v2Lease(object $test): array
    {
        runnerHeartbeat()->assertOk();
        app(InstallationService::class)->prepare($test->customer, $test->device, $test->catalogApp);

        return worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
    }

    it('offers delta v2 for any size, without a core until one is uploaded', function () {
        $lease = v2Lease($this);

        expect($lease['delta'])->toBe(['enabled' => true, 'version' => 2, 'core' => null, 'core_path' => "/api/worker/v1/jobs/{$lease['job_id']}/core"]);
    });

    it('offers the artifact\'s newest core in the lease', function () {
        $manifest = coreManifest($this->artifact->sha256, 100);
        DeltaCore::create(['artifact_id' => $this->artifact->id, 'sha256' => str_repeat('1', 64), 'size_bytes' => 100, 'manifest' => $manifest, 'storage_path' => 'cores/old.bin']);
        DeltaCore::create(['artifact_id' => $this->artifact->id, 'sha256' => str_repeat('2', 64), 'size_bytes' => 100, 'manifest' => $manifest, 'storage_path' => 'cores/new.bin']);

        $lease = v2Lease($this);
        // (MySQL keeps JSON object keys in its own order.)
        expect($lease['delta']['core'])->toEqual(['sha256' => str_repeat('2', 64), 'manifest' => $manifest]);
    });

    it('keeps the delta v1 lease when v3 is off', function () {
        config(['storefront.signing.delta_builds.v2' => false, 'storefront.signing.delta_builds.min_bytes' => 0]);

        expect(v2Lease($this)['delta'])->toBe(['enabled' => true]);
    });

    it('stores an uploaded core once, by its hash', function () {
        $lease = v2Lease($this);
        $blob = random_bytes(200);
        $sha = hash('sha256', $blob);
        $headers = ['HTTP_X_CORE_SHA256' => $sha, 'HTTP_X_CORE_MANIFEST' => base64url(json_encode(coreManifest($this->artifact->sha256, 200)))];

        worker('PUT', $lease['delta']['core_path'], $blob, headers: $headers)->assertCreated()
            ->assertJsonPath('data', ['sha256' => $sha, 'size_bytes' => 200, 'created' => true]);
        $core = DeltaCore::sole();
        expect($core->artifact_id)->toBe($this->artifact->id)
            ->and($core->storage_path)->toBe("cores/{$sha}.bin")
            ->and(Storage::disk('signed')->get("cores/{$sha}.bin"))->toBe($blob)
            ->and($core->manifest['entries'])->toHaveKey('Payload/Demo.app/Demo');

        // The same core again (another team's first build): nothing rewritten.
        Storage::disk('signed')->put("cores/{$sha}.bin", 'kept');
        worker('PUT', $lease['delta']['core_path'], $blob, headers: $headers)->assertOk()->assertJsonPath('data.created', false);
        expect(DeltaCore::count())->toBe(1)->and(Storage::disk('signed')->get("cores/{$sha}.bin"))->toBe('kept');
    });

    it('takes the manifest in a request of its own after the blob, as the runner sends it', function () {
        $lease = v2Lease($this);
        $blob = random_bytes(150);
        $sha = hash('sha256', $blob);
        $manifest = json_encode(coreManifest($this->artifact->sha256, 150));

        // The blob alone: kept, but no core yet.
        worker('PUT', $lease['delta']['core_path'], $blob, headers: ['HTTP_X_CORE_SHA256' => $sha])
            ->assertStatus(202)->assertJsonPath('data.pending', true);
        expect(DeltaCore::count())->toBe(0)->and(Storage::disk('signed')->get("cores/{$sha}.bin"))->toBe($blob);
        // Production's Redis store hands the remembered size back as a string.
        Cache::put("delta-core-blob:{$sha}", '150', 3600);

        // A manifest whose ranges do not fit the blob that came: refused.
        workerCorePart($lease['delta']['core_path'], 'part=manifest', json_encode(coreManifest($this->artifact->sha256, 300)), ['HTTP_X_CORE_SHA256' => $sha])
            ->assertStatus(422);
        workerCorePart($lease['delta']['core_path'], 'part=manifest', $manifest, ['HTTP_X_CORE_SHA256' => $sha])
            ->assertCreated()->assertJsonPath('data', ['sha256' => $sha, 'size_bytes' => 150, 'created' => true]);
        expect(DeltaCore::sole()->size_bytes)->toBe(150);

        // Already stored: either part says so.
        workerCorePart($lease['delta']['core_path'], 'part=manifest', $manifest, ['HTTP_X_CORE_SHA256' => $sha])
            ->assertOk()->assertJsonPath('data.created', false);
        worker('PUT', $lease['delta']['core_path'], $blob, headers: ['HTTP_X_CORE_SHA256' => $sha])->assertOk()->assertJsonPath('data.created', false);
    });

    it('also takes the manifest before the blob, and sweeps a blob whose manifest never came', function () {
        $lease = v2Lease($this);
        $blob = random_bytes(150);
        $sha = hash('sha256', $blob);

        workerCorePart($lease['delta']['core_path'], 'part=manifest', json_encode(coreManifest($this->artifact->sha256, 150)), ['HTTP_X_CORE_SHA256' => $sha])
            ->assertStatus(202)->assertJsonPath('data.pending', true);
        expect(DeltaCore::count())->toBe(0);
        worker('PUT', $lease['delta']['core_path'], $blob, headers: ['HTTP_X_CORE_SHA256' => $sha])->assertCreated();
        expect(DeltaCore::sole()->size_bytes)->toBe(150);

        $lone = random_bytes(80);
        worker('PUT', $lease['delta']['core_path'], $lone, headers: ['HTTP_X_CORE_SHA256' => hash('sha256', $lone)])->assertStatus(202);
        $this->travel(2)->days();
        app(StorageJanitor::class)->run(sweepObjects: true);
        expect(Storage::disk('signed')->exists('cores/'.hash('sha256', $lone).'.bin'))->toBeFalse()
            ->and(Storage::disk('signed')->exists("cores/{$sha}.bin"))->toBeTrue();
    });

    it('refuses a core whose hash, size or manifest is wrong', function (Closure $case) {
        $lease = v2Lease($this);
        $blob = random_bytes(200);
        [$body, $sha, $manifest] = $case($blob, hash('sha256', $blob), coreManifest($this->artifact->sha256, 200), $this->artifact);

        worker('PUT', $lease['delta']['core_path'], $body, headers: ['HTTP_X_CORE_SHA256' => $sha, 'HTTP_X_CORE_MANIFEST' => base64url(json_encode($manifest))])
            ->assertStatus(422)->assertJsonPath('error.code', 'VALIDATION_FAILED');
        expect(DeltaCore::count())->toBe(0)
            ->and(Storage::disk('signed')->allFiles('cores'))->toBe([]);
    })->with([
        'hash of another body' => [fn ($blob, $sha, $manifest) => [$blob, hash('sha256', 'other'), $manifest]],
        'not a hash' => [fn ($blob, $sha, $manifest) => [$blob, 'nope', $manifest]],
        'larger than the source IPA' => [fn ($blob, $sha, $manifest, $artifact) => [$big = random_bytes($artifact->size_bytes + 1), hash('sha256', $big), $manifest]],
        'manifest of another artifact' => [fn ($blob, $sha, $manifest) => [$blob, $sha, ['artifact_sha256' => str_repeat('f', 64)] + $manifest]],
        'manifest version' => [fn ($blob, $sha, $manifest) => [$blob, $sha, ['version' => 2] + $manifest]],
        'range outside the blob' => [fn ($blob, $sha, $manifest) => [$blob, $sha, coreManifest($manifest['artifact_sha256'], 300)]],
        'items out of order' => [fn ($blob, $sha, $manifest) => [$blob, $sha, ['entries' => ['Payload/Demo.app/Demo' => array_reverse($manifest['entries']['Payload/Demo.app/Demo'])]] + $manifest]],
        'entry outside Payload' => [fn ($blob, $sha, $manifest) => [$blob, $sha, ['entries' => ['etc/passwd' => $manifest['entries']['Payload/Demo.app/Demo']]] + $manifest]],
    ]);

    it('only lets the lease holder upload a core', function () {
        $lease = v2Lease($this);
        $blob = random_bytes(100);
        worker('POST', $lease['result_path'], json_encode(['status' => 'failed', 'error_code' => 'X', 'retryable' => false]))->assertOk();

        worker('PUT', $lease['delta']['core_path'], $blob, headers: ['HTTP_X_CORE_SHA256' => hash('sha256', $blob),
            'HTTP_X_CORE_MANIFEST' => base64url(json_encode(coreManifest($this->artifact->sha256, 100)))])->assertStatus(409);
        expect(DeltaCore::count())->toBe(0);
    });

    it('links a delta-v2 build to the core its pack names, and refuses an unknown core', function () {
        $lease = v2Lease($this);
        $blob = random_bytes(120);
        $sha = hash('sha256', $blob);
        worker('PUT', $lease['delta']['core_path'], $blob, headers: ['HTTP_X_CORE_SHA256' => $sha,
            'HTTP_X_CORE_MANIFEST' => base64url(json_encode(coreManifest($this->artifact->sha256, 120)))])->assertCreated();

        // A pack pointing at a core that was never uploaded.
        $orphan = deltaV2Pack($this->artifact->sha256, str_repeat('e', 64));
        worker('PUT', $lease['upload_path'], $orphan, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v2'])->assertCreated();
        worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v2', 'sha256' => hash('sha256', $orphan), 'report' => []]))
            ->assertStatus(422)->assertJsonPath('error.code', 'DELTA_CORE_MISSING');
        expect(SignedBuild::sole()->status)->toBe(SignedBuildStatus::Signing);

        $pack = deltaV2Pack($this->artifact->sha256, $sha);
        worker('PUT', $lease['upload_path'], $pack, headers: ['HTTP_X_BUILD_FORMAT' => 'delta-v2'])->assertCreated();
        worker('POST', $lease['result_path'], json_encode(['status' => 'succeeded', 'format' => 'delta-v2', 'sha256' => hash('sha256', $pack), 'report' => []]))->assertOk();

        $build = SignedBuild::sole();
        expect($build->format)->toBe('delta-v2')
            ->and($build->storage_path)->toEndWith('.pack')
            ->and($build->delta_core_id)->toBe(DeltaCore::sole()->id);
    });

    it('finds a core\'s local file for the composer', function () {
        $blob = random_bytes(64);
        $sha = hash('sha256', $blob);
        Storage::disk('signed')->put("cores/{$sha}.bin", $blob);
        DeltaCore::create(['artifact_id' => $this->artifact->id, 'sha256' => $sha, 'size_bytes' => 64, 'manifest' => coreManifest($this->artifact->sha256, 64), 'storage_path' => "cores/{$sha}.bin"]);
        $locator = app(DeltaCoreLocator::class);

        expect($locator)->toBeInstanceOf(App\Services\Signing\Delta\StoredDeltaCoreLocator::class)
            ->and(file_get_contents($locator->localPath($sha)))->toBe($blob)
            ->and($locator->localPath(str_repeat('0', 64)))->toBeNull();
    });

    it('ends a team\'s older whole build once a delta-v2 build serving the same devices is deliverable', function () {
        config(['storefront.signing.delta_builds.enabled' => false]);
        runnerHeartbeat()->assertOk();
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        $whole = signNextLease();
        expect($whole->status)->toBe(SignedBuildStatus::Deliverable)->and($whole->format)->toBe('full');

        // A v2 build whose profile lists fewer devices than the whole one: the whole one still serves someone.
        $narrow = $whole->profile->replicate();
        $narrow->forceFill(['device_ids' => [], 'uuid' => (string) Str::uuid(), 'apple_profile_id' => 'narrow-profile', 'cohort' => 'narrow'])->save();
        $v2 = fn (int $profileId) => SignedBuild::forceCreate([
            'artifact_id' => $whole->artifact_id, 'apple_team_id' => $whole->apple_team_id, 'device_id' => null,
            'signing_profile_id' => $profileId, 'certificate_id' => $whole->certificate_id, 'status' => 'DELIVERABLE', 'format' => 'delta-v2',
            'storage_path' => 'signed/'.Str::random(8).'.pack', 'sha256' => hash('sha256', Str::random()), 'size_bytes' => 10, 'last_used_at' => now(),
        ]);
        $v2($narrow->id);
        $this->travel(2)->hours();
        app(StorageJanitor::class)->run();
        expect($whole->fresh()->status)->toBe(SignedBuildStatus::Deliverable);

        // Covering the same devices, but the whole build was just used: left alone.
        $replacement = $v2($whole->signing_profile_id);
        $whole->forceFill(['last_used_at' => now()])->save();
        app(StorageJanitor::class)->run();
        expect($whole->fresh()->status)->toBe(SignedBuildStatus::Deliverable);

        $this->travel(2)->hours();
        $replacement->forceFill(['last_used_at' => now()])->save();
        $summary = app(StorageJanitor::class)->run();
        expect($whole->fresh()->status)->toBe(SignedBuildStatus::Expired)
            ->and($whole->fresh()->status_reason)->toBe('DELTA_V2_SUPERSEDED')
            ->and($whole->fresh()->purged_at)->not->toBeNull()
            ->and($summary['superseded_builds'])->toBe(1)
            ->and($replacement->fresh()->status)->toBe(SignedBuildStatus::Deliverable);
    });

    it('deletes a core no build uses once its artifact is no longer published', function () {
        $make = function (string $blob) {
            $sha = hash('sha256', $blob);
            Storage::disk('signed')->put("cores/{$sha}.bin", $blob);

            return DeltaCore::create(['artifact_id' => $this->artifact->id, 'sha256' => $sha, 'size_bytes' => strlen($blob),
                'manifest' => coreManifest($this->artifact->sha256, strlen($blob)), 'storage_path' => "cores/{$sha}.bin"]);
        };
        $unused = $make('unused core');
        $used = $make('used core');
        $build = SignedBuild::forceCreate(['artifact_id' => $this->artifact->id, 'apple_team_id' => $this->team->id, 'status' => 'DELIVERABLE',
            'format' => 'delta-v2', 'storage_path' => 'signed/x.pack', 'sha256' => str_repeat('9', 64), 'size_bytes' => 1, 'delta_core_id' => $used->id]);
        $this->travel(2)->hours();

        // Still published: both stay.
        app(StorageJanitor::class)->run();
        expect(DeltaCore::count())->toBe(2);

        $this->artifact->forceFill(['status' => ArtifactStatus::Expired])->save();
        $build->forceFill(['last_used_at' => now()])->save();
        $summary = app(StorageJanitor::class)->run();
        expect(DeltaCore::pluck('id')->all())->toBe([$used->id])
            ->and(Storage::disk('signed')->exists($unused->storage_path))->toBeFalse()
            ->and(Storage::disk('signed')->exists($used->storage_path))->toBeTrue()
            ->and($summary['cores_purged'])->toBe(1);
    });

    it('pre-signs every app for every team with v3 on, a bounded number per run', function () {
        runnerHeartbeat()->assertOk();
        $warmup = app(BuildWarmup::class);
        config(['storefront.signing.team_presign_limit' => 0, 'storefront.build_storage.budget_bytes' => 0]);

        config(['storefront.signing.delta_builds.v2_presign_per_run' => 0]);
        expect($warmup->forTeams())->toBe(0);

        config(['storefront.signing.delta_builds.v2_presign_per_run' => 200]);
        expect($warmup->forTeams())->toBe(1)
            ->and($warmup->forTeams())->toBe(0);
        expect(SignedBuild::sole()->isShared())->toBeTrue();
    });

    it('queues delta-v2 team builds of the catalog, least installed first, once', function () {
        config(['storefront.signing.delta_builds.enabled' => false]);
        runnerHeartbeat()->assertOk();
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        $whole = signNextLease();

        // Refused while v3 is off.
        $this->artisan('signing:migrate-delta-v2')->assertFailed();

        config(['storefront.signing.delta_builds.enabled' => true]);
        $this->artisan('signing:migrate-delta-v2', ['--dry-run' => true])->expectsOutputToContain('Dry run')->assertSuccessful();
        expect(SignedBuild::count())->toBe(1);

        $this->artisan('signing:migrate-delta-v2', ['--limit' => 0])->assertSuccessful();
        expect(SignedBuild::count())->toBe(1);

        // The team's whole build does not count: a new team build is queued in the background.
        $this->artisan('signing:migrate-delta-v2', ['--apps' => 'all'])->expectsOutputToContain('1 builds queued')->assertSuccessful();
        $queued = SignedBuild::latest('id')->first();
        expect(SignedBuild::count())->toBe(2)
            ->and($queued->id)->not->toBe($whole->id)
            ->and($queued->isShared())->toBeTrue()
            ->and($whole->fresh()->status)->toBe(SignedBuildStatus::Deliverable);
        $lease = worker('POST', '/api/worker/v1/leases', '{}')->assertOk()->json('data');
        expect($lease['signed_build_id'])->toBe($queued->public_id)->and($lease['delta']['version'])->toBe(2);

        // Already on its way: not queued twice.
        $this->artisan('signing:migrate-delta-v2')->expectsOutputToContain('0 builds queued')->assertSuccessful();
        expect(SignedBuild::count())->toBe(2);
    });

    it('waits for the builds in progress before queueing more of the catalog', function () {
        config(['storefront.signing.delta_builds.enabled' => false]);
        runnerHeartbeat()->assertOk();
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        $inProgress = SignedBuild::sole();
        config(['storefront.signing.delta_builds.enabled' => true]);

        $this->artisan('signing:migrate-delta-v2', ['--max-pending' => 1])->expectsOutputToContain('Paused')->assertSuccessful();
        expect(SignedBuild::count())->toBe(1);

        $inProgress->forceFill(['status' => SignedBuildStatus::SigningFailed])->save();
        $inProgress->forceFill(['updated_at' => now()->subDays(2)])->saveQuietly();
        $this->artisan('signing:migrate-delta-v2', ['--max-pending' => 1])->expectsOutputToContain('1 builds queued')->assertSuccessful();
        expect(SignedBuild::count())->toBe(2);
    });

    it('stops queueing the catalog while signing keeps failing', function () {
        config(['storefront.signing.delta_builds.enabled' => false]);
        runnerHeartbeat()->assertOk();
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        $failed = SignedBuild::sole();
        $failed->forceFill(['status' => SignedBuildStatus::SigningFailed])->save();
        config(['storefront.signing.delta_builds.enabled' => true]);

        $this->artisan('signing:migrate-delta-v2', ['--pause-after-failures' => 1])->expectsOutputToContain('Paused')->assertSuccessful();
        expect(SignedBuild::count())->toBe(1);

        $failed->forceFill(['updated_at' => now()->subHour()])->saveQuietly();
        $this->artisan('signing:migrate-delta-v2', ['--pause-after-failures' => 1])->expectsOutputToContain('0 builds queued')->assertSuccessful();
    });

    it('leaves a team and app whose build failed for a day, so it does not use up the limit', function () {
        config(['storefront.signing.delta_builds.enabled' => false]);
        runnerHeartbeat()->assertOk();
        app(InstallationService::class)->prepare($this->customer, $this->device, $this->catalogApp);
        $failed = SignedBuild::sole();
        $failed->forceFill(['status' => SignedBuildStatus::SigningFailed])->save();
        config(['storefront.signing.delta_builds.enabled' => true]);

        $this->artisan('signing:migrate-delta-v2')->expectsOutputToContain('0 builds queued')->assertSuccessful();
        expect(SignedBuild::count())->toBe(1);

        $failed->forceFill(['updated_at' => now()->subDays(2)])->saveQuietly();
        $this->artisan('signing:migrate-delta-v2')->expectsOutputToContain('1 builds queued')->assertSuccessful();
        expect(SignedBuild::count())->toBe(2);
    });
});

it('cancels a job whose build holds a status outside the enum instead of failing every lease', function () {
    runnerHeartbeat()->assertOk();
    $token = $this->customer->createToken('ios')->plainTextToken;
    $this->withToken($token)->postJson("/api/v1/apps/{$this->catalogApp->public_id}/prepare")->assertStatus(202);
    forgetGuards();
    \Illuminate\Support\Facades\DB::table('signed_builds')->update(['status' => 'FAILED_PERMANENT']);

    $response = worker('POST', '/api/worker/v1/leases', '{}');

    expect($response->status())->toBeLessThan(500)
        ->and(\App\Models\PipelineJob::query()->where('type', \App\Services\Signing\SigningService::RUNNER_JOB_TYPE)->value('status'))
        ->toBe(\App\Enums\PipelineJobStatus::Cancelled);
});
