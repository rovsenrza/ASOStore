<?php

use App\Enums\AppleDeviceStatus;
use App\Enums\AppleTeamStatus;
use App\Enums\ArtifactStatus;
use App\Enums\DeviceFamily;
use App\Enums\DeviceRegistrationStatus as Status;
use App\Jobs\SyncDeviceRegistrationsJob;
use App\Models\AppArtifact;
use App\Models\AppleTeam;
use App\Models\CatalogApp;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Models\MembershipYear;
use App\Models\TeamQuota;
use App\Notifications\DeviceReadyNotification;
use App\Services\Apple\AppleDevice;
use App\Services\Devices\DeviceRegistrationService;
use App\Services\Quotas\TeamSelector;
use Illuminate\Support\Facades\Notification;
use Tests\Support\ScriptedApple;

// Every new device goes to the team with the fewest devices this membership year.
beforeEach(function () {
    $this->apple = ScriptedApple::install();
    $this->primary = connectFakeAppleTeam();
    variantTeam($this->primary, 'com.bundle.app');
    $this->second = variantTeam(null, 'com.bundle2.app');

    $this->enrol = function (string $udid): DeviceRegistration {
        $device = Device::factory()->make(['device_family' => DeviceFamily::Iphone]);
        $device->setUdid($udid);
        $device->enrolled_at = now();
        $device->save();
        $registration = app(DeviceRegistrationService::class)->request($device);
        app(DeviceRegistrationService::class)->register($registration);

        return $registration->refresh();
    };
});

/** Binds a published Ru App Store variant to the team, creating a second team when none is given. */
function variantTeam(?AppleTeam $team, string $bundle): AppleTeam
{
    if ($team === null) {
        $team = AppleTeam::create(['apple_team_id' => 'TEAM000002', 'name' => 'Second', 'status' => AppleTeamStatus::Active, 'membership_expires_at' => now()->addYear()]);
        MembershipYear::create(['apple_team_id' => $team->id, 'starts_at' => now()->subDay(), 'ends_at' => now()->addYear()]);
    }
    $app = CatalogApp::factory()->create(['is_storefront' => true]);
    AppArtifact::factory()->for($app, 'app')->create(['status' => ArtifactStatus::Published, 'bundle_identifier' => $bundle]);
    $team->forceFill(['storefront_app_id' => $app->id])->save();
    approveTeamFor($bundle, $team);

    return $team;
}

it('sends each new device to the team with the fewest devices, the primary first on a tie', function () {
    $teams = array_map(fn (int $n) => ($this->enrol)('00008030-000000000000000'.$n)->apple_team_id, range(1, 4));

    expect($teams)->toBe([$this->primary->id, $this->second->id, $this->primary->id, $this->second->id]);

    $placed = DeviceRegistration::where('apple_team_id', $this->second->id)->latest('id')->first();
    // The scheduled sync must not add a primary registration for a device on another team.
    app()->call([new SyncDeviceRegistrationsJob, 'handle']);
    expect(DeviceRegistration::where('device_id', $placed->device_id)->count())->toBe(1)
        // Enrolling again keeps the device where it is.
        ->and(app(DeviceRegistrationService::class)->request($placed->device)->id)->toBe($placed->id);
});

it('counts devices Apple lists outside the Storefront', function () {
    TeamQuota::create([
        'apple_team_id' => $this->primary->id, 'membership_year_id' => $this->primary->currentMembershipYear()->id,
        'device_family' => 'IPAD', 'limit_count' => 100, 'apple_registered_count' => 2,
    ]);

    expect(($this->enrol)('00008030-0000000000000001')->apple_team_id)->toBe($this->second->id);
});

it('picks the least-loaded team among all teams', function () {
    $team = function (string $id, int $onApple): AppleTeam {
        $team = AppleTeam::create(['apple_team_id' => $id, 'name' => $id, 'status' => AppleTeamStatus::Active, 'membership_expires_at' => now()->addYear()]);
        $year = MembershipYear::create(['apple_team_id' => $team->id, 'starts_at' => now()->subDay(), 'ends_at' => now()->addYear()]);
        TeamQuota::create(['apple_team_id' => $team->id, 'membership_year_id' => $year->id, 'device_family' => 'IPHONE', 'limit_count' => 100, 'apple_registered_count' => $onApple]);

        return variantTeam($team, "com.{$id}.app");
    };
    foreach ([$this->primary, $this->second] as $busy) {
        TeamQuota::create(['apple_team_id' => $busy->id, 'membership_year_id' => $busy->currentMembershipYear()->id, 'device_family' => 'IPHONE', 'limit_count' => 100, 'apple_registered_count' => 60]);
    }
    $team('TEAM000003', 50);
    $lightest = $team('TEAM000004', 46);
    $team('TEAM000005', 55);

    expect(($this->enrol)('00008030-0000000000000001')->apple_team_id)->toBe($lightest->id);
});

it('skips a lighter team without free slots and honours the excluded team', function () {
    $selector = app(TeamSelector::class);
    $year = fn (AppleTeam $team) => $team->currentMembershipYear()->id;
    TeamQuota::create(['apple_team_id' => $this->primary->id, 'membership_year_id' => $year($this->primary), 'device_family' => 'IPHONE', 'limit_count' => 100, 'apple_registered_count' => 40]);
    $second = TeamQuota::create(['apple_team_id' => $this->second->id, 'membership_year_id' => $year($this->second), 'device_family' => 'IPHONE', 'limit_count' => 100, 'apple_registered_count' => 5]);

    expect($selector->instantTeam('IPHONE')?->id)->toBe($this->second->id)
        ->and($selector->instantTeam('IPHONE', exclude: $this->second->id)?->id)->toBe($this->primary->id);

    // The lighter team is now full: the busier one with room wins; with that excluded too, none.
    $second->forceFill(['limit_count' => 0])->save(); // how ops pause a team (quota=full)
    expect($selector->instantTeam('IPHONE')?->id)->toBe($this->primary->id)
        ->and($selector->instantTeam('IPHONE', exclude: $this->primary->id))->toBeNull();
});

it('keeps a device Apple is processing on its team, however long it waits', function () {
    Notification::fake();
    config(['storefront.apple.instant_device_limit' => 0]);
    $this->apple->onRegister = fn ($udid) => new AppleDevice('APPLE-SLOW', $udid, AppleDeviceStatus::Processing);
    $waiting = ($this->enrol)(TEST_UDID);
    $this->apple->onGet = fn ($id) => new AppleDevice($id, TEST_UDID, AppleDeviceStatus::Processing);

    // A team with instant slots is free, but moving there would take a second paid slot.
    config(['storefront.apple.instant_device_limit' => 10]);
    $this->travel(3)->days();
    app()->call([new SyncDeviceRegistrationsJob, 'handle']);
    expect($waiting->device->registrations()->count())->toBe(1)
        ->and(array_filter($this->apple->calls, fn (string $call) => str_starts_with($call, 'register:')))->toHaveCount(1);

    $this->apple->onGet = fn ($id) => new AppleDevice($id, TEST_UDID, AppleDeviceStatus::Enabled);
    $this->travel(2)->minutes();
    app()->call([new SyncDeviceRegistrationsJob, 'handle']);
    expect($waiting->fresh()->status)->toBe(Status::Eligible);
    Notification::assertSentToTimes($waiting->device->user, DeviceReadyNotification::class, 1);
});

it('never registers a device with a second team in the same membership year', function () {
    $held = ($this->enrol)(TEST_UDID);
    expect($held)->status->toBe(Status::Eligible)->apple_team_id->toBe($this->primary->id);

    $second = DeviceRegistration::create([
        'device_id' => $held->device_id, 'apple_team_id' => $this->second->id, 'udid_hash' => $held->udid_hash,
        'membership_year_id' => $this->second->currentMembershipYear()->id, 'device_family' => DeviceFamily::Iphone, 'status' => Status::Enrolled,
    ]);
    $this->apple->calls = [];
    app(DeviceRegistrationService::class)->register($second);

    expect($second->fresh())->status->toBe(Status::AppleFailed)->status_reason->toBe('DEVICE_ON_OTHER_TEAM')
        ->and($this->apple->calls)->toBe([])
        ->and(TeamQuota::where('apple_team_id', $this->second->id)->get()->sum(fn (TeamQuota $quota) => $quota->registeredCount()))->toBe(0);
});

it('moves a device onto another team on purpose, only once Apple has enabled it there', function () {
    $held = ($this->enrol)(TEST_UDID);
    $device = $held->device;
    $device->forceFill(['registration_method' => 'INSTANT'])->save();
    $alerts = [];
    $messenger = Mockery::mock(\App\Services\TelegramStore\Bot\Messenger::class);
    $messenger->shouldReceive('notifyAdmins')->andReturnUsing(function ($screen) use (&$alerts) {
        $alerts[] = $screen->text;
    });
    $messenger->shouldReceive('notify')->andReturn(true);
    app()->instance(\App\Services\TelegramStore\Bot\Messenger::class, $messenger);

    $this->apple->onRegister = fn ($udid) => new AppleDevice('APPLE-SECOND', $udid, AppleDeviceStatus::Processing);
    $this->apple->known = [];
    $this->artisan('devices:move-to-team', ['action' => 'add', 'device' => $device->id, 'team' => $this->second->id, '--chat' => 555])->assertSuccessful();

    // Still processing at Apple: nothing changes, the device keeps installing where it is.
    $this->artisan('devices:move-to-team', ['action' => 'run'])->assertSuccessful();
    expect($device->fresh()->latestRegistration->id)->toBe($held->id)
        ->and($device->fresh()->registration_method)->toBe('INSTANT')
        ->and(App\Console\Commands\DeviceTeamMoveCommand::pending())->toHaveCount(1);

    $this->apple->known[TEST_UDID] = new AppleDevice('APPLE-SECOND', TEST_UDID, AppleDeviceStatus::Enabled);
    $this->artisan('devices:move-to-team', ['action' => 'run'])->assertSuccessful();

    $moved = $device->fresh()->latestRegistration;
    expect($moved)->apple_team_id->toBe($this->second->id)->status->toBe(Status::Eligible)->apple_device_id->toBe('APPLE-SECOND')
        ->and($device->fresh()->registration_method)->toBeNull()
        ->and($held->fresh()->status)->toBe(Status::Eligible)
        ->and(App\Console\Commands\DeviceTeamMoveCommand::pending())->toBe([])
        ->and($alerts)->toHaveCount(1);
});
