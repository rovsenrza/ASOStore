<?php

use App\Enums\AppleDeviceStatus;
use App\Services\Apple\AppleDevice;
use App\Enums\ArtifactStatus;
use App\Enums\DeviceRegistrationStatus;
use App\Enums\PipelineJobStatus;
use App\Enums\SignedBuildStatus;
use App\Models\AppArtifact;
use App\Models\AppClone;
use App\Models\AppleTeam;
use App\Models\CatalogApp;
use App\Models\Certificate;
use App\Models\Device;
use App\Models\DeviceRegistration;
use App\Models\MembershipYear;
use App\Models\PipelineJob;
use App\Models\Runner;
use App\Models\SignedBuild;
use App\Models\SigningProfile;
use App\Services\Signing\CompatShim;
use App\Services\Signing\SignatureVerifier;
use App\Services\Signing\SigningService;
use Illuminate\Support\Facades\Queue;
use Illuminate\Support\Facades\Storage;
use Tests\Support\IpaBuilder;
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

    // keychain-access-groups makes the original need the compat shim (CompatShim::needsShim).
    $entitlements = ['aps-environment' => 'production', 'keychain-access-groups' => ['$(AppIdentifierPrefix)com.ruappstore.vk']];
    $this->catalogApp = CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.vk']);
    $this->artifact = AppArtifact::factory()->for($this->catalogApp, 'app')->create([
        'status' => ArtifactStatus::Published,
        'bundle_identifier' => 'com.ruappstore.vk',
        'version' => '1.0.0',
        'build_number' => '42',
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

    // Apple lists this device, so the profiles the scripted Apple makes carry its UDID (the verifier checks it).
    $udid = (string) $this->device->udid_encrypted;
    $this->apple->known[$udid] = new AppleDevice('APPLE-DEV1', $udid, AppleDeviceStatus::Enabled);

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
    $this->runner->forceFill(['identities' => [['sha1' => $this->cert->sha1_fingerprint]], 'version' => SigningService::MIN_RUNNER_VERSION_FOR_CLONES])->save();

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
    $sha = str_repeat('b', 64);
    foreach (SigningService::CLONE_ICON_NAMES as $i => $name) {
        $icons[$name] = "PNG-{$i}";
        $disk->put("clones/{$this->clone->public_id}/{$sha}/{$name}", $icons[$name]);
    }
    $this->clone->forceFill(['display_name' => 'Work', 'icon_path' => "clones/{$this->clone->public_id}/{$sha}", 'icon_sha256' => $sha])->save();

    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    $lease = ($this->leaseOf)($build);

    $teamId = $this->team->apple_team_id;
    expect($lease['bundle_identifier'])->toBe('com.ruappstore.vk.c2')
        ->and($lease['keychain_group'])->toBe($teamId.'.com.ruappstore.vk.c2')
        ->and($lease['rebrand']['display_name'])->toBe('Work')
        ->and(array_column($lease['rebrand']['icons'], 'name'))->toBe(SigningService::CLONE_ICON_NAMES)
        ->and(array_map(fn ($icon) => base64_decode($icon['content']), $lease['rebrand']['icons']))->toBe(array_values($icons))
        // The shim only: the TG relay the original carries is not injected into a clone.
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
        ->and(array_column($lease['inject_dylibs'], 'name'))->toBe([CompatShim::NAME, CompatShim::TG_RELAY_NAME]);
});

it('keeps the icon a build was keyed on when the clone\'s icon changes before the lease', function () {
    $disk = Storage::disk('artifacts');
    $old = str_repeat('1', 64);
    $new = str_repeat('2', 64);
    foreach (SigningService::CLONE_ICON_NAMES as $name) {
        $disk->put("clones/{$this->clone->public_id}/{$old}/{$name}", 'OLD');
        $disk->put("clones/{$this->clone->public_id}/{$new}/{$name}", 'NEW');
    }
    $this->clone->forceFill(['icon_path' => "clones/{$this->clone->public_id}/{$old}", 'icon_sha256' => $old])->save();
    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    $this->clone->forceFill(['icon_path' => "clones/{$this->clone->public_id}/{$new}", 'icon_sha256' => $new])->save();

    $icons = ($this->leaseOf)($build)['rebrand']['icons'];
    expect(array_unique(array_map(fn ($icon) => base64_decode($icon['content']), $icons)))->toBe(['OLD']);
});

/** A bare artifact for the original's dylib set (CompatShim only reads its bundle ID and inspection). */
function shimArtifact(string $bundle, array $entitlements = ['keychain-access-groups' => ['x']], array $nested = []): AppArtifact
{
    return AppArtifact::factory()->make(['bundle_identifier' => $bundle, 'inspection' => ['entitlements' => $entitlements, 'nested_bundles' => $nested]]);
}

function dylibFile(string $bytes): string
{
    $path = tempnam(sys_get_temp_dir(), 'dy');
    file_put_contents($path, $bytes);

    return $path;
}

it('gives a clone the original\'s dylibs minus the push relays', function () {
    $shim = app(CompatShim::class);

    // Telegram: shim + TG relay -> shim only.
    $tg = shimArtifact('com.ruappstore.vk');
    expect(array_column($shim->dylibsFor($tg), 'name'))->toBe([CompatShim::NAME, CompatShim::TG_RELAY_NAME])
        ->and(array_column($shim->dylibsFor($tg, null, true), 'name'))->toBe([CompatShim::NAME]);

    // Yaqin and Avito relays are dropped too.
    $yaqinFile = dylibFile('YAQIN');
    $avitoFile = dylibFile('AVITO');
    config([
        'storefront.signing.relay_hook.yaqin_bundle_ids' => ['uz.yaqin.app'], 'storefront.signing.relay_hook.yaqin_path' => $yaqinFile,
        'storefront.signing.relay_hook.avito_bundle_ids' => ['ru.patrolkit'], 'storefront.signing.relay_hook.avito_path' => $avitoFile,
        'storefront.signing.relay_hook.avito_relay_udids' => ['UDID-AVITO'],
    ]);
    $yaqin = shimArtifact('uz.yaqin.app');
    $avito = shimArtifact('ru.patrolkit');
    expect(array_column($shim->dylibsFor($yaqin), 'name'))->toContain(CompatShim::YAQIN_RELAY_NAME)
        ->and(array_column($shim->dylibsFor($yaqin, null, true), 'name'))->toBe([CompatShim::NAME])
        ->and(array_column($shim->dylibsFor($avito, 'UDID-AVITO'), 'name'))->toContain(CompatShim::AVITO_RELAY_NAME)
        ->and(array_column($shim->dylibsFor($avito, 'UDID-AVITO', true), 'name'))->toBe([CompatShim::NAME]);
    @unlink($yaqinFile);
    @unlink($avitoFile);

    // No shim, no clone: it would share the original's keychain.
    config(['storefront.signing.compat_shim.enabled' => false]);
    expect(fn () => $shim->dylibsFor($tg, null, true))->toThrow(LogicException::class, 'compat shim');
});

it('gives a clone the shim even when the original gets no dylib at all', function () {
    $shim = app(CompatShim::class);
    $plain = shimArtifact('com.plain.app', ['aps-environment' => 'production']);

    expect($shim->dylibsFor($plain))->toBe([])
        ->and(array_column($shim->dylibsFor($plain, null, true), 'name'))->toBe([CompatShim::NAME])
        ->and(base64_decode($shim->dylibsFor($plain, null, true)[0]['content']))->toBe('SHIM-BYTES');
});

it('refuses a clone of an app on the shim skip list', function () {
    config(['storefront.signing.compat_shim.skip_bundle_ids' => ['com.skipped.*']]);
    $skipped = shimArtifact('com.skipped.app');

    expect(fn () => app(CompatShim::class)->dylibsFor($skipped, null, true))->toThrow(LogicException::class, 'Clones are not supported for com.skipped.app')
        ->and(fn () => app(CompatShim::class)->injectsIntoExtensions($skipped, true))->toThrow(LogicException::class)
        // The original is unchanged: no shim, no error.
        ->and(app(CompatShim::class)->dylibsFor($skipped))->toBe([]);
});

it('refuses a clone of a build published plainly as is, but not of one as is with the shim', function () {
    $shim = app(CompatShim::class);
    $plain = AppArtifact::factory()->make(['bundle_identifier' => 'com.asis.app', 'sha256' => str_repeat('a', 64), 'inspection' => ['entitlements' => []]]);
    $withShim = AppArtifact::factory()->make(['bundle_identifier' => 'com.asis.shim', 'sha256' => str_repeat('b', 64), 'inspection' => ['entitlements' => []]]);
    $asIs = tempnam(sys_get_temp_dir(), 'asis');
    $asIsShim = tempnam(sys_get_temp_dir(), 'asisshim');
    file_put_contents($asIs, str_repeat('a', 64).PHP_EOL);
    file_put_contents($asIsShim, str_repeat('b', 64).PHP_EOL);
    config(['storefront.signing.as_is_file' => $asIs, 'storefront.signing.as_is_shim_file' => $asIsShim]);

    expect($shim->cloneUnsupportedReason($plain))->toContain('published as is')
        ->and(fn () => $shim->dylibsFor($plain, null, true))->toThrow(LogicException::class)
        ->and($shim->dylibsFor($plain))->toBe([])
        ->and($shim->cloneUnsupportedReason($withShim))->toBeNull();
    @unlink($asIs);
    @unlink($asIsShim);
});

it('refuses a clone when the shim file vanishes after the check', function () {
    $shim = app(CompatShim::class);
    $plain = shimArtifact('com.plain.app', ['aps-environment' => 'production']);
    expect($shim->cloneUnsupportedReason($plain))->toBeNull();
    // A fresh instance has not read the file yet; it is gone by the time the dylibs are read.
    $fresh = new class extends CompatShim
    {
        public function enabled(): bool
        {
            return true;
        }
    };
    @unlink($this->shimFile);
    expect(fn () => $fresh->dylibsFor($plain, null, true))->toThrow(LogicException::class, 'compat shim');
});

it('injects the shim into the extensions of every clone that has one', function () {
    $shim = app(CompatShim::class);
    $extension = ['type' => 'extension', 'path' => 'Payload/A.app/PlugIns/W.appex', 'bundle_identifier' => 'com.plain.app.w', 'entitlements' => []];

    // No App Group, no shim for the original: the clone's extension still gets it (keychain pin).
    $withExtension = shimArtifact('com.plain.app', ['aps-environment' => 'production'], [$extension]);
    $without = shimArtifact('com.plain.app', ['aps-environment' => 'production'], [['type' => 'framework', 'path' => 'Payload/A.app/Frameworks/F.framework']]);
    expect($shim->injectsIntoExtensions($withExtension))->toBeFalse()
        ->and($shim->injectsIntoExtensions($withExtension, true))->toBeTrue()
        ->and($shim->injectsIntoExtensions($without, true))->toBeFalse();

    // Also with other non-relay dylibs on board (MAX features/glass).
    $files = ['relay' => dylibFile('MAX'), 'features' => dylibFile('FEAT'), 'glass' => dylibFile('GLASS')];
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'], 'storefront.signing.relay_hook.path' => $files['relay'],
        'storefront.signing.relay_hook.features_path' => $files['features'], 'storefront.signing.relay_hook.glass_path' => $files['glass'],
    ]);
    $max = shimArtifact('ru.oneme.app', ['keychain-access-groups' => ['x']], [$extension]);
    expect($shim->injectsIntoExtensions($max))->toBeFalse()
        ->and($shim->injectsIntoExtensions($max, true))->toBeTrue();
    array_map('unlink', $files);
});

it('gives a VK clone the Face-ID-only dylib, never the full relay', function () {
    $full = dylibFile('VK-FULL');
    $faceId = dylibFile('VK-FACEID');
    config([
        'storefront.signing.relay_hook.vk_bundle_ids' => ['com.vk.vkclient'],
        'storefront.signing.relay_hook.vk_path' => $full,
        'storefront.signing.relay_hook.vk_faceid_path' => $faceId,
        'storefront.signing.relay_hook.vk_full_relay_udids' => ['UDID-VK'],
    ]);
    $shim = app(CompatShim::class);
    $vk = shimArtifact('com.vk.vkclient');
    $content = fn (array $dylibs) => array_column($dylibs, 'content', 'name');

    // The original on a full-relay device carries the full relay; its clone the Face-ID-only build under the same name.
    expect(base64_decode($content($shim->dylibsFor($vk, 'UDID-VK'))[CompatShim::VK_RELAY_NAME]))->toBe('VK-FULL')
        ->and(array_column($shim->dylibsFor($vk, 'UDID-VK', true), 'name'))->toBe([CompatShim::NAME, CompatShim::VK_RELAY_NAME])
        ->and(base64_decode($content($shim->dylibsFor($vk, 'UDID-VK', true))[CompatShim::VK_RELAY_NAME]))->toBe('VK-FACEID');

    // Even with the relay switched on for everyone.
    config(['storefront.signing.relay_hook.vk_relay_all' => true]);
    expect(base64_decode($content($shim->dylibsFor($vk, 'UDID-VK', true))[CompatShim::VK_RELAY_NAME]))->toBe('VK-FACEID');
    @unlink($full);
    @unlink($faceId);
});

it('keeps the non-relay fixes in a clone: VTBUnmask, MAX features and glass; refuses a sideload-bypass clone', function () {
    $shim = app(CompatShim::class);
    $dir = sys_get_temp_dir().'/vtb-'.uniqid();
    mkdir($dir);
    file_put_contents($dir.'/VTBUnmask-com.vtb.app.dylib', 'VTB');
    $files = ['relay' => dylibFile('MAX'), 'features' => dylibFile('FEAT'), 'glass' => dylibFile('GLASS')];
    config([
        'storefront.signing.deceptium_unmask.bundle_ids' => ['com.vtb.app'], 'storefront.signing.deceptium_unmask.dir' => $dir,
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'], 'storefront.signing.relay_hook.path' => $files['relay'],
        'storefront.signing.relay_hook.features_path' => $files['features'], 'storefront.signing.relay_hook.glass_path' => $files['glass'],
    ]);

    $vtb = shimArtifact('com.vtb.app');
    expect(array_column($shim->dylibsFor($vtb, null, true), 'name'))->toBe([CompatShim::NAME, CompatShim::VTB_UNMASK_NAME])
        ->and(array_column($shim->dylibsFor($vtb, null, true), 'name'))->toBe(array_column($shim->dylibsFor($vtb), 'name'));

    $max = shimArtifact('ru.oneme.app');
    expect(array_column($shim->dylibsFor($max), 'name'))->toBe([CompatShim::NAME, CompatShim::RELAY_NAME, CompatShim::FEATURES_NAME, CompatShim::GLASS_NAME])
        ->and(array_column($shim->dylibsFor($max, null, true), 'name'))->toBe([CompatShim::NAME, CompatShim::FEATURES_NAME, CompatShim::GLASS_NAME]);

    config(['storefront.signing.sideload_bypass.bundle_ids' => ['com.bypass.app'], 'storefront.signing.sideload_bypass.dir' => $dir]);
    foreach (CompatShim::SIDELOAD_BYPASS_NAMES as $name) {
        file_put_contents($dir.'/'.$name, 'BYPASS');
    }
    $bypass = shimArtifact('com.bypass.app');
    expect(array_column($shim->dylibsFor($bypass), 'name'))->toBe(CompatShim::SIDELOAD_BYPASS_NAMES)
        // Not device-tested as a clone yet: refused, the original unchanged.
        ->and($shim->cloneUnsupportedReason($bypass))->toContain('sideload bypass')
        ->and(fn () => $shim->dylibsFor($bypass, null, true))->toThrow(LogicException::class, 'Clones are not supported for com.bypass.app');

    array_map('unlink', glob($dir.'/*'));
    rmdir($dir);
    array_map('unlink', $files);
});

it('injects the shim into a clone\'s extensions when only a push relay kept the original out', function () {
    $relay = dylibFile('MAX');
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'], 'storefront.signing.relay_hook.path' => $relay,
        // No MAX features/glass dylibs here, so the relay is the only extra dylib.
        'storefront.signing.relay_hook.features_path' => '/nonexistent/f.dylib', 'storefront.signing.relay_hook.glass_path' => '/nonexistent/g.dylib',
    ]);
    $shim = app(CompatShim::class);
    $max = shimArtifact('ru.oneme.app', ['keychain-access-groups' => ['x']], [
        ['type' => 'extension', 'path' => 'Payload/M.app/PlugIns/Share.appex', 'bundle_identifier' => 'ru.oneme.app.share', 'entitlements' => ['com.apple.security.application-groups' => ['group.ru.oneme']]],
    ]);

    expect($shim->injectsIntoExtensions($max))->toBeFalse()
        ->and($shim->injectsIntoExtensions($max, true))->toBeTrue();
    @unlink($relay);
});

it('puts the clone flag into the lease\'s inject_into_extensions', function () {
    $relay = dylibFile('MAX');
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['com.ruappstore.vk'], 'storefront.signing.relay_hook.path' => $relay,
        'storefront.signing.relay_hook.tg_bundle_ids' => [],
        'storefront.signing.relay_hook.features_path' => '/nonexistent/f.dylib', 'storefront.signing.relay_hook.glass_path' => '/nonexistent/g.dylib',
    ]);
    $inspection = $this->artifact->inspection;
    $inspection['nested_bundles'][0]['entitlements'] = ['com.apple.security.application-groups' => ['group.com.ruappstore.vk']];
    $this->artifact->forceFill(['inspection' => $inspection])->save();
    config(['storefront.signing.shared_builds' => false]);

    $signing = app(SigningService::class);
    $clone = ($this->leaseOf)($signing->requestBuild($this->artifact, $this->device, clone: $this->clone));
    expect($clone['inject_into_extensions'])->toBeTrue()
        ->and(array_column($clone['inject_dylibs'], 'name'))->toBe([CompatShim::NAME]);
    @unlink($relay);
});

it('verifies a clone build signed under the clone\'s IDs', function () {
    $lease = ($this->leaseOf)(app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone));
    $team = $this->team->apple_team_id;
    $main = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2')->firstOrFail();
    $share = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2.share')->firstOrFail();
    $widget = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2.widget')->firstOrFail();
    $build = SignedBuild::query()->where('public_id', $lease['signed_build_id'])->firstOrFail();

    $ipa = IpaBuilder::app('com.ruappstore.vk.c2')
        ->withAppFile('embedded.mobileprovision', base64_decode($main->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => "{$team}.com.ruappstore.vk.c2", 'keychain-access-groups' => ["{$team}.com.ruappstore.vk.c2"]]))
        ->withExtension('Share', 'com.ruappstore.vk.c2.share', profile: base64_decode($share->content_encrypted))
        ->withExtension('Widget', 'com.ruappstore.vk.c2.widget', profile: base64_decode($widget->content_encrypted))
        ->build();

    expect(verifyCloneBuild($build, $ipa))->toBe('DELIVERABLE');
});

it('rejects a clone build that shares the team keychain or was signed by a runner from before clones', function () {
    $team = $this->team->apple_team_id;
    $main = fn () => SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2')->firstOrFail();
    $profile = fn (string $bundle) => base64_decode(SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', $bundle)->firstOrFail()->content_encrypted);
    $ipa = fn (array $groups) => IpaBuilder::app('com.ruappstore.vk.c2')
        ->withAppFile('embedded.mobileprovision', base64_decode($main()->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => "{$team}.com.ruappstore.vk.c2"] + ($groups === [] ? [] : ['keychain-access-groups' => $groups])))
        ->withExtension('Share', 'com.ruappstore.vk.c2.share', profile: $profile('com.ruappstore.vk.c2.share'))
        ->withExtension('Widget', 'com.ruappstore.vk.c2.widget', profile: $profile('com.ruappstore.vk.c2.widget'))
        ->build();
    $fresh = function (): SignedBuild {
        SignedBuild::query()->whereNotNull('app_clone_id')->update(['rebrand_name' => 'stale']);
        $lease = ($this->leaseOf)(app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone));

        return SignedBuild::query()->where('public_id', $lease['signed_build_id'])->firstOrFail();
    };

    // The profile's shared group, as an old runner (which ignores keychain_group) would sign it.
    expect(verifyCloneBuild($fresh(), $ipa(["{$team}.*"])))->toBe('KEYCHAIN_GROUP_MISMATCH')
        ->and(verifyCloneBuild($fresh(), $ipa(["{$team}.com.ruappstore.vk.c2", "{$team}.*"])))->toBe('KEYCHAIN_GROUP_MISMATCH')
        ->and(verifyCloneBuild($fresh(), $ipa([])))->toBe('KEYCHAIN_GROUP_MISMATCH')
        // The right group, but the runner did not say it narrowed it.
        ->and(verifyCloneBuild($fresh(), $ipa(["{$team}.com.ruappstore.vk.c2"]), []))->toBe('KEYCHAIN_GROUP_MISMATCH');
});

it('leaves clone jobs to runners that sign clones', function () {
    config(['storefront.signing.shared_builds' => false]);
    $signing = app(SigningService::class);
    $cloneBuild = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone);
    expect($signing->prepare($cloneBuild))->toBe('QUEUED_FOR_RUNNER');
    $original = $signing->requestBuild($this->artifact, $this->device);
    expect($signing->prepare($original))->toBe('QUEUED_FOR_RUNNER');

    foreach ([null, '', '2.4.0', '2.4.9'] as $old) {
        expect(SigningService::runnerSignsClones(new Runner(['version' => $old])))->toBeFalse();
    }
    expect(SigningService::runnerSignsClones(new Runner(['version' => '2.5.0'])))->toBeTrue()
        ->and(SigningService::runnerSignsClones(new Runner(['version' => '2.10.1'])))->toBeTrue();

    // An old runner skips the clone (first in line) and takes the original; the clone stays queued.
    $this->runner->forceFill(['version' => '2.4.0'])->save();
    $lease = $signing->lease($this->runner->fresh());
    expect($lease['signed_build_id'])->toBe($original->public_id)
        ->and($signing->lease($this->runner->fresh()))->toBeNull()
        ->and($cloneBuild->fresh()->status)->toBe(SignedBuildStatus::SigningPending);

    // A current runner then takes it.
    $this->runner->forceFill(['version' => SigningService::MIN_RUNNER_VERSION_FOR_CLONES])->save();
    expect($signing->lease($this->runner->fresh())['signed_build_id'])->toBe($cloneBuild->public_id);
});

it('rejects a clone build that kept the original\'s IDs', function () {
    $lease = ($this->leaseOf)(app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone));
    $team = $this->team->apple_team_id;
    $main = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2')->firstOrFail();
    $build = SignedBuild::query()->where('public_id', $lease['signed_build_id'])->firstOrFail();

    // The app re-identified to the clone but an extension left on the original's ID.
    $ipa = IpaBuilder::app('com.ruappstore.vk.c2')
        ->withAppFile('embedded.mobileprovision', base64_decode($main->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => "{$team}.com.ruappstore.vk.c2"]))
        ->withExtension('Share', 'com.ruappstore.vk.share')
        ->withExtension('Widget', 'com.ruappstore.vk.widget')
        ->build();
    expect(verifyCloneBuild($build, $ipa))->toBe('EXTENSION_ID_CHANGED');
});

it('rejects a clone build whose app carries the original\'s bundle ID', function () {
    $lease = ($this->leaseOf)(app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone));
    $build = SignedBuild::query()->where('public_id', $lease['signed_build_id'])->firstOrFail();

    $ipa = IpaBuilder::app('com.ruappstore.vk')->build();
    expect(verifyCloneBuild($build, $ipa))->toBe('BUNDLE_ID_CHANGED');
});

it('rejects a clone build whose application-identifier is not the clone\'s', function () {
    $lease = ($this->leaseOf)(app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone));
    $team = $this->team->apple_team_id;
    $main = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2')->firstOrFail();
    $share = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2.share')->firstOrFail();
    $widget = SigningProfile::query()->where('device_id', $this->device->id)->where('bundle_identifier', 'com.ruappstore.vk.c2.widget')->firstOrFail();
    $build = SignedBuild::query()->where('public_id', $lease['signed_build_id'])->firstOrFail();

    $ipa = IpaBuilder::app('com.ruappstore.vk.c2')
        ->withAppFile('embedded.mobileprovision', base64_decode($main->content_encrypted))
        ->executable(IpaBuilder::machO(entitlements: ['application-identifier' => "{$team}.com.ruappstore.vk"]))
        ->withExtension('Share', 'com.ruappstore.vk.c2.share', profile: base64_decode($share->content_encrypted))
        ->withExtension('Widget', 'com.ruappstore.vk.c2.widget', profile: base64_decode($widget->content_encrypted))
        ->build();
    expect(verifyCloneBuild($build, $ipa))->toBe('ENTITLEMENTS_MISMATCH');
});

/** Hands a signed IPA to the verifier as the runner would have, and returns its verdict. */
function verifyCloneBuild(SignedBuild $build, string $ipa, array $report = ['keychain_group' => 'yes']): string
{
    $path = 'builds/'.$build->public_id.'.ipa';
    Storage::disk('signed')->put($path, $ipa);
    $build->forceFill(['status' => SignedBuildStatus::Signed, 'storage_path' => $path, 'sha256' => hash('sha256', $ipa), 'size_bytes' => strlen($ipa), 'signing_report' => $report])->save();

    return app(SignatureVerifier::class)->verify($build->fresh());
}

it('fails a clone of an app that went on the shim skip list after it was requested, at prepare', function () {
    $signing = app(SigningService::class);
    $build = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone);
    config(['storefront.signing.compat_shim.skip_bundle_ids' => ['com.ruappstore.vk']]);

    expect($signing->prepare($build))->toBe('CLONE_UNSUPPORTED');

    $build->refresh();
    expect($build->status)->toBe(SignedBuildStatus::SigningFailed)
        ->and($build->status_reason)->toBe('CLONE_UNSUPPORTED')
        // Nothing was provisioned and nothing was queued for a runner.
        ->and(SigningProfile::query()->count())->toBe(0)
        ->and($build->signing_profile_id)->toBeNull()
        ->and(PipelineJob::query()->where('type', SigningService::RUNNER_JOB_TYPE)->count())->toBe(0);
});

it('fails an unsupported queued clone in lease and leases the next job in the same call', function () {
    config(['storefront.signing.shared_builds' => false]);
    $signing = app(SigningService::class);
    $cloneBuild = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone);
    expect($signing->prepare($cloneBuild))->toBe('QUEUED_FOR_RUNNER');
    $original = $signing->requestBuild($this->artifact, $this->device);
    expect($signing->prepare($original))->toBe('QUEUED_FOR_RUNNER');

    // The app goes on the skip list while both are queued; the clone job is first in line.
    config(['storefront.signing.compat_shim.skip_bundle_ids' => ['com.ruappstore.vk']]);
    $cloneJob = PipelineJob::query()->where('subject_type', $cloneBuild->getMorphClass())->where('subject_id', $cloneBuild->id)->where('type', SigningService::RUNNER_JOB_TYPE)->firstOrFail();

    $lease = $signing->lease($this->runner->fresh());

    expect($lease)->not->toBeNull()
        ->and($lease['signed_build_id'])->toBe($original->public_id)
        ->and($lease['bundle_identifier'])->toBe('com.ruappstore.vk');
    $cloneBuild->refresh();
    expect($cloneBuild->status)->toBe(SignedBuildStatus::SigningFailed)
        ->and($cloneBuild->status_reason)->toBe('CLONE_UNSUPPORTED')
        ->and($cloneJob->fresh()->status)->toBe(PipelineJobStatus::Cancelled)
        // Later polls are not stuck on it.
        ->and($signing->lease($this->runner->fresh()))->toBeNull();
});

it('holds back only the clone job whose lease cannot be read, and fails its build after three tries', function () {
    config(['storefront.signing.shared_builds' => false]);
    $sha = str_repeat('c', 64);
    $this->clone->forceFill(['icon_path' => "clones/{$this->clone->public_id}/{$sha}", 'icon_sha256' => $sha])->save();
    $signing = app(SigningService::class);
    $cloneBuild = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    expect($signing->prepare($cloneBuild))->toBe('QUEUED_FOR_RUNNER');
    $original = $signing->requestBuild($this->artifact, $this->device);
    expect($signing->prepare($original))->toBe('QUEUED_FOR_RUNNER');
    $cloneJob = PipelineJob::query()->where('subject_type', $cloneBuild->getMorphClass())->where('subject_id', $cloneBuild->id)->where('type', SigningService::RUNNER_JOB_TYPE)->firstOrFail();

    // Object storage that throws (an S3 disk with 'throw' => true) when the clone's icons are read.
    $real = Storage::disk('artifacts');
    $throwing = Mockery::mock($real)->makePartial();
    $throwing->shouldReceive('exists')->andReturnUsing(fn (string $path) => str_starts_with($path, 'clones/') ? throw new RuntimeException('S3 unavailable') : $real->exists($path));
    $throwing->shouldReceive('get')->andReturnUsing(fn (string $path) => str_starts_with($path, 'clones/') ? throw new RuntimeException('S3 unavailable') : $real->get($path));
    Storage::set('artifacts', $throwing);

    // The clone is first in line; the poll still leases the original.
    $lease = $signing->lease($this->runner->fresh());
    expect($lease['signed_build_id'])->toBe($original->public_id);
    $cloneJob->refresh();
    expect($cloneJob->status)->toBe(PipelineJobStatus::Queued)
        ->and($cloneJob->payload['clone_lease_failures'])->toBe(1)
        ->and($cloneJob->available_at->isFuture())->toBeTrue()
        ->and($cloneJob->lease_owner)->toBeNull()
        ->and($cloneBuild->fresh()->status)->toBe(SignedBuildStatus::SigningPending)
        // Waiting: not offered again before its minute is up.
        ->and($signing->lease($this->runner->fresh()))->toBeNull()
        ->and($cloneJob->fresh()->payload['clone_lease_failures'])->toBe(1);

    $this->travel(61)->seconds();
    expect($signing->lease($this->runner->fresh()))->toBeNull()
        ->and($cloneJob->fresh()->payload['clone_lease_failures'])->toBe(2);
    $this->travel(61)->seconds();
    expect($signing->lease($this->runner->fresh()))->toBeNull();

    $cloneBuild->refresh();
    expect($cloneBuild->status)->toBe(SignedBuildStatus::SigningFailed)
        ->and($cloneBuild->status_reason)->toBe('CLONE_SIGNING_UNAVAILABLE')
        ->and($cloneJob->fresh()->status)->toBe(PipelineJobStatus::Cancelled);

    // Once the disk answers, a new clone build leases normally.
    Storage::set('artifacts', $real);
    $this->travel(61)->seconds();
    $retry = $signing->requestBuild($this->artifact, $this->device, clone: $this->clone->fresh());
    expect($retry->id)->not->toBe($cloneBuild->id)
        ->and(($this->leaseOf)($retry)['signed_build_id'])->toBe($retry->public_id);
});

it('gives a clone the vendor bundle ID when the original is signed under it', function () {
    // The primary team signs com.ruappstore.vk under its own ID, so the original sees the vendor ID.
    $build = app(SigningService::class)->requestBuild($this->artifact, $this->device, clone: $this->clone);
    $lease = ($this->leaseOf)($build);

    expect($lease['bundle_identifier'])->toBe('com.ruappstore.vk.c2')
        ->and($lease['original_bundle_identifier'])->toBe('com.ruappstore.vk');
});

it('gives a clone the vendor bundle ID of a kept app exactly as the original gets it', function () {
    $shim = app(CompatShim::class);
    $listed = AppArtifact::factory()->for(CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.game']), 'app')->create([
        'bundle_identifier' => 'com.vendor.game',
        'inspection' => ['entitlements' => ['keychain-access-groups' => ['x']]],
    ]);
    $plain = AppArtifact::factory()->for(CatalogApp::factory()->create(['bundle_identifier' => 'com.ruappstore.other']), 'app')->create([
        'bundle_identifier' => 'com.vendor.other',
        'inspection' => ['entitlements' => ['keychain-access-groups' => ['x']]],
    ]);
    $clone = new AppClone(['number' => 4]);
    config(['storefront.signing.compat_shim.keep_bundle_ids' => ['com.vendor.game']]);

    // Kept: the original sees the vendor ID, and so does the clone (never its .c4 ID).
    expect($shim->originalBundleFor($listed))->toBe('com.vendor.game')
        ->and($shim->originalBundleFor($listed, $clone))->toBe('com.vendor.game')
        // Neither signed under the vendor ID nor kept: the original sees none, and so the clone sees none.
        ->and($shim->originalBundleFor($plain))->toBeNull()
        ->and($shim->originalBundleFor($plain, $clone))->toBeNull();
});
