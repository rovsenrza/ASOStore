<?php

use App\Enums\AppleDeviceStatus;
use App\Enums\ArtifactStatus;
use App\Enums\DeviceRegistrationStatus;
use App\Enums\InstallationStatus;
use App\Enums\InstallStateStatus;
use App\Enums\SignedBuildStatus;
use App\Enums\SubscriptionStatus;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\CatalogApp;
use App\Models\Certificate;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Models\Installation;
use App\Models\MembershipYear;
use App\Models\Runner;
use App\Models\SignedBuild;
use App\Models\Subscription;
use App\Services\Apple\AppleDevice;
use App\Services\Catalog\InstallStateResolver;
use App\Services\Devices\CurrentDevice;
use App\Services\Installations\InstallationService;
use App\Services\Signing\SigningService;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Queue;
use Illuminate\Support\Facades\Storage;
use Laravel\Sanctum\Sanctum;
use Tests\Support\ScriptedApple;

beforeEach(function () {
    Queue::fake();
    Storage::fake('artifacts');
    $this->apple = ScriptedApple::install();
    $this->team = connectFakeAppleTeam();
    approveTeamFor('com.ruappstore.vk', $this->team);

    $this->shimFile = tempnam(sys_get_temp_dir(), 'shim');
    file_put_contents($this->shimFile, 'SHIM-BYTES');
    config(['storefront.signing.compat_shim.enabled' => true, 'storefront.signing.compat_shim.path' => $this->shimFile]);

    $this->catalogApp = CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.vk', 'name' => 'VK', 'visibility' => 'PUBLISHED']);
    $this->artifact = AppArtifact::factory()->for($this->catalogApp, 'app')->create([
        'status' => ArtifactStatus::Published,
        'bundle_identifier' => 'com.ruappstore.vk',
        'version' => '1.0.0',
        'build_number' => '42',
        'inspection' => ['entitlements' => [], 'bundle' => ['path' => 'Payload/VK.app'], 'nested_bundles' => []],
    ]);

    $this->user = subscribedCustomer();
    $this->device = Device::factory()->create(['user_id' => $this->user->id]);
    Subscription::create([
        'user_id' => $this->user->id, 'device_id' => $this->device->id, 'plan' => 'standard',
        'status' => SubscriptionStatus::Active, 'starts_at' => now()->subMinute(), 'ends_at' => now()->addYear(),
    ]);
    $year = MembershipYear::query()->firstOrCreate(['apple_team_id' => $this->team->id], ['starts_at' => now()->subDay(), 'ends_at' => now()->addYear()]);
    DeviceRegistration::create([
        'device_id' => $this->device->id, 'apple_team_id' => $this->team->id, 'membership_year_id' => $year->id, 'udid_hash' => $this->device->udid_hash,
        'device_family' => 'IPHONE', 'status' => DeviceRegistrationStatus::Eligible,
    ])->forceFill(['apple_device_id' => 'APPLE-DEV1'])->save();
    $udid = (string) $this->device->udid_encrypted;
    $this->apple->known[$udid] = new AppleDevice('APPLE-DEV1', $udid, AppleDeviceStatus::Enabled);

    $this->clone = AppClone::factory()->create([
        'user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id,
        'number' => 2, 'display_name' => 'VK Work', 'icon_path' => null, 'icon_sha256' => null,
    ]);

    $this->cert = Certificate::create([
        'apple_team_id' => $this->team->id, 'sha1_fingerprint' => sha1((string) $this->team->id), 'serial_number' => '7A1B2C3D',
        'common_name' => 'Apple Distribution: Test', 'status' => 'ACTIVE', 'expires_at' => now()->addMonths(6),
        'runner_id' => Runner::create(['key_id' => 'rk_clone', 'name' => 'mac-1', 'secret_encrypted' => 'secret'])->id, 'last_seen_at' => now(),
    ]);

    // Makes the build deliverable the way a finished signing run leaves it: it gets its profiles, then the runner's result.
    $this->finish = function (Installation $installation): SignedBuild {
        $build = $installation->signedBuild;
        app(SigningService::class)->prepare($build);
        $build->refresh()->forceFill(['status' => SignedBuildStatus::Deliverable, 'certificate_id' => $this->cert->id, 'storage_path' => 'x.ipa'])->save();
        app(InstallationService::class)->buildReady($build);

        return $build->refresh();
    };
    $this->service = fn (): InstallationService => app(InstallationService::class);
});

afterEach(fn () => @unlink($this->shimFile));

it('preparing a clone does not touch the original\'s installation', function () {
    $original = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp);
    $clone = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);

    expect($clone->id)->not->toBe($original->id)
        ->and($clone->app_clone_id)->toBe($this->clone->id)
        ->and($clone->signedBuild->app_clone_id)->toBe($this->clone->id)
        ->and($original->refresh()->app_clone_id)->toBeNull()
        ->and($original->status)->toBe(InstallationStatus::Preparing)
        ->and($original->signed_build_id)->not->toBe($clone->signed_build_id);

    // Asking again resumes each one's own installation instead of replacing the other.
    expect(($this->service)()->prepare($this->user, $this->device, $this->catalogApp)->id)->toBe($original->id)
        ->and(($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone)->id)->toBe($clone->id)
        ->and(Installation::query()->count())->toBe(2)
        ->and(Installation::query()->where('status', InstallationStatus::Failed->value)->count())->toBe(0);
});

it('supersedes a clone\'s old attempt without touching the original or another clone', function () {
    $other = AppClone::factory()->create([
        'user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id,
        'number' => 3, 'display_name' => 'VK Two', 'icon_path' => null, 'icon_sha256' => null,
    ]);
    $original = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp);
    $second = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $other);
    $first = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);

    $newer = AppArtifact::factory()->for($this->catalogApp, 'app')->create([
        'status' => ArtifactStatus::Published, 'bundle_identifier' => 'com.ruappstore.vk', 'version' => '2.0.0', 'build_number' => '43',
        'inspection' => ['entitlements' => [], 'bundle' => ['path' => 'Payload/VK.app'], 'nested_bundles' => []],
    ]);

    $fresh = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp->fresh(), $this->clone);

    expect($fresh->id)->not->toBe($first->id)
        ->and($first->refresh()->status)->toBe(InstallationStatus::Failed)
        ->and($original->refresh()->status)->toBe(InstallationStatus::Preparing)
        ->and($second->refresh()->status)->toBe(InstallationStatus::Preparing);
});

it('manifest names the clone and its bundle id', function () {
    $installation = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);
    ($this->finish)($installation);

    $link = ($this->service)()->authorize($installation->refresh(), $this->device, '127.0.0.1');
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();

    expect($manifest)->toContain('<string>com.ruappstore.vk.c2</string>')
        ->and($manifest)->toContain('<key>title</key>')
        ->and($manifest)->toContain('<string>VK Work</string>')
        ->and($manifest)->not->toContain('<string>VK</string>');
});

it('manifest shows the icon the clone\'s build was signed with, or the app\'s when it had none', function () {
    Storage::fake('public');
    $this->catalogApp->forceFill(['icon_path' => 'catalog/vk/icon.webp'])->save();
    $installation = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);
    ($this->finish)($installation);

    // The build had no icon: a new icon given afterwards does not show until the clone is signed again.
    $a = str_repeat('a', 64);
    $this->clone->forceFill(['icon_path' => "clones/{$this->clone->public_id}/{$a}", 'icon_sha256' => $a])->save();
    $link = ($this->service)()->authorize($installation->refresh(), $this->device, '127.0.0.1');
    expect($this->get($link['manifest_url'])->assertOk()->getContent())->toContain('catalog/vk/icon.webp')->not->toContain('/clones/');

    // A build keyed on icon a, after the clone moved on to icon b (whose change removed a's public copy).
    $b = str_repeat('b', 64);
    Storage::disk('artifacts')->put("clones/{$this->clone->public_id}/{$a}/RuStoreIcon60x60@3x.png", 'PNG-A');
    $installation->signedBuild->forceFill(['rebrand_icon_sha256' => $a])->save();
    $this->clone->forceFill(['icon_path' => "clones/{$this->clone->public_id}/{$b}", 'icon_sha256' => $b])->save();
    $link = ($this->service)()->authorize($installation->refresh(), $this->device, '127.0.0.1');
    $manifest = html_entity_decode($this->get($link['manifest_url'])->assertOk()->getContent());

    expect($manifest)->toContain("/clones/{$this->clone->public_id}/{$a}.png")->not->toContain($b)->not->toContain('catalog/vk/icon.webp')
        ->and($manifest)->toContain('<string>display-image</string>')->toContain('<string>full-size-image</string>')
        ->and(Storage::disk('public')->get("clones/{$this->clone->public_id}/{$a}.png"))->toBe('PNG-A');

    // The build's icon is the clone's current one: its public copy, as the app shows it.
    $this->clone->forceFill(['icon_path' => "clones/{$this->clone->public_id}/{$a}", 'icon_sha256' => $a])->save();
    $link = ($this->service)()->authorize($installation->refresh(), $this->device, '127.0.0.1');
    expect(html_entity_decode($this->get($link['manifest_url'])->assertOk()->getContent()))->toContain("/clones/{$this->clone->public_id}/{$a}.png");
});

it('manifest of the original is unchanged', function () {
    $installation = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp);
    ($this->finish)($installation);

    $link = ($this->service)()->authorize($installation->refresh(), $this->device, '127.0.0.1');
    $manifest = $this->get($link['manifest_url'])->assertOk()->getContent();

    expect($manifest)->toContain('<string>com.ruappstore.vk</string>')->and($manifest)->toContain('<string>VK</string>')
        ->and($manifest)->not->toContain('.c2');
});

it('titles the manifest with the name the build carries when the clone was renamed since', function () {
    $installation = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);
    ($this->finish)($installation);
    $this->clone->forceFill(['display_name' => 'Renamed'])->save();

    $link = ($this->service)()->authorize($installation->refresh(), $this->device, '127.0.0.1');

    expect($this->get($link['manifest_url'])->assertOk()->getContent())->toContain('<string>VK Work</string>');
});

it('refuses clones of the storefront app and clones that belong elsewhere', function () {
    $storefront = CatalogApp::factory()->create(['is_storefront' => true]);
    $clone = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $this->device->id, 'app_id' => $storefront->id, 'number' => 2]);
    expect(fn () => ($this->service)()->prepare($this->user, $this->device, $storefront, $clone))->toThrow(InvalidArgumentException::class);

    $otherDevice = Device::factory()->create(['user_id' => $this->user->id]);
    $foreign = AppClone::factory()->create(['user_id' => $this->user->id, 'device_id' => $otherDevice->id, 'app_id' => $this->catalogApp->id, 'number' => 2]);
    expect(fn () => ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $foreign))->toThrow(InvalidArgumentException::class);

    $otherApp = CatalogApp::factory()->create();
    expect(fn () => ($this->service)()->prepare($this->user, $this->device, $otherApp, $this->clone))->toThrow(InvalidArgumentException::class);

    $this->clone->delete();
    expect(fn () => ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone))->toThrow(InvalidArgumentException::class);
    expect(Installation::query()->count())->toBe(0);
});

it('clone install_state follows its own installation', function () {
    app()->instance(CurrentDevice::class, new class($this->device) extends CurrentDevice
    {
        public function __construct(private readonly Device $device) {}

        public function resolve(Request $request): ?Device
        {
            return $this->device;
        }
    });
    $resolver = fn () => app(InstallStateResolver::class);
    $original = fn () => $resolver()->resolve($this->catalogApp->fresh()->load('publishedArtifact'), $this->user);
    $clone = fn () => $resolver()->resolveClone($this->clone->fresh(), $this->user);

    expect($clone())->toMatchArray(['status' => InstallStateStatus::Get->value, 'installation_id' => null])
        ->and($clone())->toHaveKeys(['status', 'reason', 'progress', 'installation_id']);

    // The original's installation is not the clone's state, and the clone's is not the original's.
    $originalInstall = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp);
    ($this->finish)($originalInstall);
    expect($original())->toMatchArray(['status' => InstallStateStatus::ReadyToInstall->value, 'installation_id' => $originalInstall->public_id])
        ->and($clone())->toMatchArray(['status' => InstallStateStatus::Get->value, 'installation_id' => null]);

    $cloneInstall = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);
    expect($clone())->toMatchArray(['status' => InstallStateStatus::Preparing->value, 'installation_id' => $cloneInstall->public_id])
        ->and($original())->toMatchArray(['status' => InstallStateStatus::ReadyToInstall->value, 'installation_id' => $originalInstall->public_id]);

    ($this->finish)($cloneInstall);
    expect($clone())->toMatchArray(['status' => InstallStateStatus::ReadyToInstall->value, 'installation_id' => $cloneInstall->public_id]);

    $cloneInstall->forceFill(['status' => InstallationStatus::Delivered])->save();
    expect($clone())->toMatchArray(['status' => InstallStateStatus::Get->value, 'installation_id' => $cloneInstall->public_id]);
});

it('clone install_state is not eligible on another device or for another user', function () {
    app()->instance(CurrentDevice::class, new class(Device::factory()->create(['user_id' => $this->user->id])) extends CurrentDevice
    {
        public function __construct(private readonly Device $device) {}

        public function resolve(Request $request): ?Device
        {
            return $this->device;
        }
    });

    expect(app(InstallStateResolver::class)->resolveClone($this->clone, $this->user)['status'])->toBe(InstallStateStatus::NotEligible->value);
});

it('keeps clones out of the library, so they never replace the original\'s entry', function () {
    $original = ($this->service)()->prepare($this->user, $this->device, $this->catalogApp);
    ($this->service)()->prepare($this->user, $this->device, $this->catalogApp, $this->clone);

    Sanctum::actingAs($this->user);
    $this->getJson('/api/v1/library')->assertOk()->assertJsonCount(1, 'data')->assertJsonPath('data.0.id', $original->public_id);
});
