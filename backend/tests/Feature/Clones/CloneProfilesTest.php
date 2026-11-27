<?php

use App\Enums\AppleTeamStatus;
use App\Enums\ArtifactStatus;
use App\Enums\DeviceRegistrationStatus;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\AppleBundleId;
use App\Models\AppleTeam;
use App\Models\CatalogApp;
use App\Models\Certificate;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Models\ExternalCertificate;
use App\Models\MembershipYear;
use App\Models\Runner;
use App\Models\SigningProfile;
use App\Models\TeamAppEligibility;
use App\Services\Signing\Capabilities;
use App\Services\Signing\ProfileProvisioner;
use Illuminate\Support\Facades\Cache;
use Tests\Support\ScriptedApple;

beforeEach(function () {
    $this->apple = ScriptedApple::install();
    $this->team = connectFakeAppleTeam();
    approveTeamFor('com.ruappstore.vk', $this->team);

    $this->entitlements = ['aps-environment' => 'production'];
    $this->catalogApp = CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.vk']);
    $this->artifact = AppArtifact::factory()->for($this->catalogApp, 'app')->create([
        'status' => ArtifactStatus::Published,
        'bundle_identifier' => 'com.ruappstore.vk',
        'inspection' => [
            'entitlements' => $this->entitlements,
            'bundle' => ['path' => 'Payload/VK.app'],
            'nested_bundles' => [
                ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Share.appex', 'bundle_identifier' => 'com.ruappstore.vk.share', 'entitlements' => $this->entitlements],
                ['type' => 'extension', 'path' => 'Payload/VK.app/PlugIns/Widget.appex', 'bundle_identifier' => 'com.ruappstore.vk.widget', 'entitlements' => []],
            ],
        ],
    ]);

    $this->enrolOn = function (AppleTeam $team): Device {
        $device = Device::factory()->create();
        $year = MembershipYear::query()->firstOrCreate(['apple_team_id' => $team->id], ['starts_at' => now()->subDay(), 'ends_at' => now()->addYear()]);
        DeviceRegistration::create([
            'device_id' => $device->id, 'apple_team_id' => $team->id, 'membership_year_id' => $year->id, 'udid_hash' => $device->udid_hash,
            'device_family' => 'IPHONE', 'status' => DeviceRegistrationStatus::Eligible,
        ])->forceFill(['apple_device_id' => 'APPLE-DEV1'])->save();

        return $device;
    };
    $this->device = ($this->enrolOn)($this->team);
    $this->clone = AppClone::factory()->create(['user_id' => $this->device->user_id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 2]);

    $runner = Runner::create(['key_id' => 'rk_clone', 'name' => 'mac-1', 'secret_encrypted' => 'secret']);
    $this->cert = fn (AppleTeam $team) => Certificate::create([
        'apple_team_id' => $team->id, 'sha1_fingerprint' => sha1((string) $team->id), 'serial_number' => '7A1B2C3D',
        'common_name' => 'Apple Distribution: Test', 'status' => 'ACTIVE', 'expires_at' => now()->addMonths(6),
        'runner_id' => $runner->id, 'last_seen_at' => now(),
    ]);
    ($this->cert)($this->team);
});

it('makes an explicit App ID with the original\'s capabilities for a clone', function () {
    $main = app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone);

    $capabilities = Capabilities::fromEntitlements($this->entitlements);
    expect($capabilities)->toBe(['PUSH_NOTIFICATIONS'])
        ->and($main->bundle_identifier)->toBe('com.ruappstore.vk.c2')
        ->and($this->apple->calls)->toContain('bundle:com.ruappstore.vk.c2')
        ->toContain('bundle:com.ruappstore.vk.c2.share')
        ->toContain('bundle:com.ruappstore.vk.c2.widget')
        ->toContain('capabilities:'.array_search('com.ruappstore.vk.c2', $this->apple->bundles, true).':PUSH_NOTIFICATIONS')
        ->and(array_filter($this->apple->calls, fn (string $call) => str_starts_with($call, 'profile:')))->toHaveCount(3)
        ->and(SigningProfile::query()->where('device_id', $this->device->id)->pluck('bundle_identifier')->sort()->values()->all())
        ->toBe(['com.ruappstore.vk.c2', 'com.ruappstore.vk.c2.share', 'com.ruappstore.vk.c2.widget']);

    $extensions = app(ProfileProvisioner::class)->extensionProfiles($this->artifact, $main, $this->clone);
    expect(array_column($extensions, 'bundle_identifier'))->toBe(['com.ruappstore.vk.c2.share', 'com.ruappstore.vk.c2.widget']);
});

it('keeps the original and the clone side by side, each with its own profiles', function () {
    $original = app(ProfileProvisioner::class)->ensure($this->artifact, $this->device);
    $clone = app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone);
    $second = AppClone::factory()->create(['user_id' => $this->device->user_id, 'device_id' => $this->device->id, 'app_id' => $this->catalogApp->id, 'number' => 3]);
    $third = app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $second);

    expect($original->bundle_identifier)->toBe('com.ruappstore.vk')
        ->and($clone->bundle_identifier)->toBe('com.ruappstore.vk.c2')
        ->and($third->bundle_identifier)->toBe('com.ruappstore.vk.c3')
        ->and(SigningProfile::query()->count())->toBe(9);

    // A second call reuses the clone's profiles: no new Apple profile.
    $before = count($this->apple->calls);
    expect(app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone)->id)->toBe($clone->id)
        ->and(count($this->apple->calls))->toBe($before);
});

it('checks eligibility on the base ID and keeps the lock per clone bundle', function () {
    // Approval is for com.ruappstore.vk only; a clone of it needs no approval of its own.
    expect(TeamAppEligibilityCount())->toBe(1);
    app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone);

    $keys = [];
    Cache::spy();
    Cache::shouldReceive('lock')->andReturnUsing(function (string $key) use (&$keys) {
        $keys[] = $key;

        return new class
        {
            public function block($seconds, $callback)
            {
                return $callback();
            }
        };
    });
    app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone);

    expect($keys)->toBe(["signing-profiles:{$this->device->id}:com.ruappstore.vk.c2"]);
});

it('signs a clone on the instant team the device follows with the reseller profile', function () {
    $external = AppleTeam::create(['apple_team_id' => 'EXTTEAM001', 'name' => 'Ext', 'status' => AppleTeamStatus::External, 'membership_expires_at' => now()->addYear(), 'external_bundle_base' => 'com.reseller.base']);
    $device = ($this->enrolOn)($external);
    $clone = AppClone::factory()->create(['user_id' => $device->user_id, 'device_id' => $device->id, 'app_id' => $this->catalogApp->id, 'number' => 2]);
    $certificate = ($this->cert)($external);
    ExternalCertificate::create([
        'apple_team_id' => $external->id, 'device_id' => $device->id, 'certificate_id' => $certificate->id, 'udid_hash' => $device->udid_hash,
        'provider' => 'nekoo', 'provider_certificate_id' => 'C1', 'plan' => 'super0', 'common_name' => 'iPhone Distribution: Test',
        'sha1_fingerprint' => str_repeat('b', 40), 'profile_uuid' => 'P1', 'profile_encrypted' => 'x', 'profile_expires_at' => now()->addYear(), 'status' => 'ACTIVE',
    ]);

    $main = app(ProfileProvisioner::class)->ensure($this->artifact, $device, $clone);

    $base = 'com.reseller.base.a'.$this->catalogApp->id;
    expect($main->bundle_identifier)->toBe($base.'.c2')
        ->and($main->uuid)->toBe('P1')
        ->and(SigningProfile::query()->where('device_id', $device->id)->pluck('bundle_identifier')->sort()->values()->all())
        ->toBe([$base.'.c2', $base.'.c2.share', $base.'.c2.widget'])
        // No Apple calls for an instant team.
        ->and($this->apple->calls)->toBe([]);

    $extensions = app(ProfileProvisioner::class)->extensionProfiles($this->artifact, $main, $clone);
    expect(array_column($extensions, 'bundle_identifier'))->toBe([$base.'.c2.share', $base.'.c2.widget']);
});

it('leaves the team build clone-free', function () {
    $shared = app(ProfileProvisioner::class)->ensureShared($this->artifact, $this->team);

    expect($shared->bundle_identifier)->toBe('com.ruappstore.vk');
});

function TeamAppEligibilityCount(): int
{
    return TeamAppEligibility::query()->count();
}

it('records each App ID\'s resource ID and does not ask Apple for it again', function () {
    $bundleCalls = fn (string $identifier) => count(array_filter($this->apple->calls, fn (string $call) => $call === "bundle:{$identifier}"));
    app(ProfileProvisioner::class)->ensure($this->artifact, $this->device);
    $resource = AppleBundleId::query()->where(['apple_team_id' => $this->team->id, 'identifier' => 'com.ruappstore.vk'])->value('resource_id');
    expect($bundleCalls('com.ruappstore.vk'))->toBe(1)
        ->and($resource)->toBe(array_search('com.ruappstore.vk', $this->apple->bundles, true))
        ->and(AppleBundleId::query()->where('apple_team_id', $this->team->id)->pluck('identifier')->sort()->values()->all())
        ->toBe(['com.ruappstore.vk', 'com.ruappstore.vk.share', 'com.ruappstore.vk.widget']);

    // A new profile (the old one expired) for the same IDs: no Apple bundle lookup at all.
    SigningProfile::query()->update(['expires_at' => now()->subDay()]);
    app(ProfileProvisioner::class)->ensure($this->artifact, $this->device);
    expect($bundleCalls('com.ruappstore.vk'))->toBe(1)
        ->and($bundleCalls('com.ruappstore.vk.share'))->toBe(1)
        ->and(array_filter($this->apple->calls, fn (string $call) => str_starts_with($call, 'profile:')))->toHaveCount(6);

    // Clones are recorded too, each under its own ID.
    app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone);
    SigningProfile::query()->update(['expires_at' => now()->subDay()]);
    app(ProfileProvisioner::class)->ensure($this->artifact, $this->device, $this->clone);
    expect($bundleCalls('com.ruappstore.vk.c2'))->toBe(1)
        ->and(AppleBundleId::query()->where('identifier', 'like', 'com.ruappstore.vk.c2%')->count())->toBe(3);
});

it('searches Apple again for a recorded App ID that Apple refuses', function () {
    AppleBundleId::create(['apple_team_id' => $this->team->id, 'identifier' => 'com.ruappstore.vk', 'resource_id' => 'GONE']);
    $this->apple->onCreateProfile = fn ($team, string $resource) => $resource === 'GONE'
        ? throw new App\Services\Apple\AppleException('No such bundle ID.', 'NOT_FOUND')
        : null;

    expect(fn () => app(ProfileProvisioner::class)->ensure($this->artifact, $this->device))->toThrow(App\Services\Signing\SigningUnavailable::class);
    expect(AppleBundleId::query()->where('identifier', 'com.ruappstore.vk')->exists())->toBeFalse();
});
