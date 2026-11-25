<?php

use App\Models\AppArtifact;
use App\Services\Signing\CompatShim;
use App\Services\Signing\KeptBundleIds;
use Illuminate\Foundation\Testing\RefreshDatabase;

// The artifact factory creates its app and version rows, so this needs a migrated database.
uses(RefreshDatabase::class);

beforeEach(function () {
    $this->dylib = tempnam(sys_get_temp_dir(), 'shim').'.dylib';
    file_put_contents($this->dylib, "\xCF\xFA\xED\xFE fake macho");
    config(['storefront.signing.compat_shim.enabled' => true, 'storefront.signing.compat_shim.path' => $this->dylib]);
});

afterEach(fn () => @unlink($this->dylib));

function artifactWith(?array $entitlements): AppArtifact
{
    return AppArtifact::factory()->make(['inspection' => $entitlements === null ? [] : ['entitlements' => $entitlements]]);
}

it('injects the shim only for apps that share through an App Group or keychain', function () {
    $shim = app(CompatShim::class);

    expect($shim->needsShim(artifactWith(['com.apple.security.application-groups' => ['group.x']])))->toBeTrue()
        ->and($shim->needsShim(artifactWith(['keychain-access-groups' => ['TEAM.*']])))->toBeTrue()
        ->and($shim->needsShim(artifactWith(['application-identifier' => 'TEAM.app', 'get-task-allow' => false])))->toBeFalse()
        ->and($shim->needsShim(artifactWith(null)))->toBeFalse();
});

it('injects the shim into extensions only for a shim-only app whose extension shares an App Group', function () {
    $shim = app(CompatShim::class);
    $withTunnel = fn (array $ext) => AppArtifact::factory()->make(['bundle_identifier' => 'llc.itdev.incy', 'inspection' => [
        'entitlements' => ['com.apple.security.application-groups' => ['group.llc.itdev.incy']],
        'nested_bundles' => [$ext],
    ]]);

    // VPN: packet-tunnel extension shares the App Group → inject into extensions.
    expect($shim->injectsIntoExtensions($withTunnel([
        'type' => 'extension', 'bundle_identifier' => 'llc.itdev.incy.PacketTunnelProvider',
        'entitlements' => ['com.apple.security.application-groups' => ['group.llc.itdev.incy']],
    ])))->toBeTrue();

    // An extension without an App Group does not need the remap.
    expect($shim->injectsIntoExtensions($withTunnel([
        'type' => 'extension', 'bundle_identifier' => 'llc.itdev.incy.Widget', 'entitlements' => [],
    ])))->toBeFalse();

    // No extensions at all.
    expect($shim->injectsIntoExtensions(artifactWith(['com.apple.security.application-groups' => ['group.x']])))->toBeFalse();

    // A VK-relay app: VKRelay rides alongside the shim but no-ops in an extension, so the shim is
    // still injected there to remap group.com.vk.* and keep the media handoff container shared.
    $vkRelay = tempnam(sys_get_temp_dir(), 'vkrelay').'.dylib';
    file_put_contents($vkRelay, "\xCF\xFA\xED\xFE vkrelay");
    config([
        'storefront.signing.relay_hook.vk_bundle_ids' => ['com.vk.vkclient'],
        'storefront.signing.relay_hook.vk_path' => $vkRelay,
        'storefront.signing.relay_hook.vk_faceid_path' => $vkRelay,
    ]);
    expect($shim->injectsIntoExtensions(AppArtifact::factory()->make(['bundle_identifier' => 'com.vk.vkclient', 'inspection' => [
        'entitlements' => ['com.apple.security.application-groups' => ['group.com.vk.vkclient']],
        'nested_bundles' => [['type' => 'extension', 'bundle_identifier' => 'com.vk.vkclient.Share', 'entitlements' => ['com.apple.security.application-groups' => ['group.com.vk.vkclient']]]],
    ]])))->toBeTrue();
    @unlink($vkRelay);

    // A MAX-relay app (its hook does not guard itself) must never push hooks into extensions.
    $relay = tempnam(sys_get_temp_dir(), 'relay').'.dylib';
    file_put_contents($relay, "\xCF\xFA\xED\xFE relay");
    config(['storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'], 'storefront.signing.relay_hook.path' => $relay]);
    expect($shim->injectsIntoExtensions(AppArtifact::factory()->make(['bundle_identifier' => 'ru.oneme.app', 'inspection' => [
        'entitlements' => ['com.apple.security.application-groups' => ['group.ru.oneme.app']],
        'nested_bundles' => [['type' => 'extension', 'bundle_identifier' => 'ru.oneme.app.Share', 'entitlements' => ['com.apple.security.application-groups' => ['group.ru.oneme.app']]]],
    ]])))->toBeFalse();
    @unlink($relay);
});

it('recognises relay-hook apps by the configured bundle-id patterns', function () {
    config(['storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app', 'com.vk.*']]);
    $shim = app(CompatShim::class);

    expect($shim->isRelayHook(AppArtifact::factory()->make(['bundle_identifier' => 'ru.oneme.app'])))->toBeTrue()
        ->and($shim->isRelayHook(AppArtifact::factory()->make(['bundle_identifier' => 'com.vk.messenger'])))->toBeTrue()
        ->and($shim->isRelayHook(AppArtifact::factory()->make(['bundle_identifier' => 'com.yandex.pay'])))->toBeFalse();
});

it('injects the relay + features hooks for a relay-hook app, neither for others', function () {
    $relay = tempnam(sys_get_temp_dir(), 'relay').'.dylib';
    $features = tempnam(sys_get_temp_dir(), 'feat').'.dylib';
    file_put_contents($relay, "\xCF\xFA\xED\xFE relay");
    file_put_contents($features, "\xCF\xFA\xED\xFE features");
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'],
        'storefront.signing.relay_hook.path' => $relay,
        'storefront.signing.relay_hook.features_path' => $features,
    ]);

    $names = fn (string $bundle) => array_column(
        app(CompatShim::class)->dylibsFor(AppArtifact::factory()->make(['bundle_identifier' => $bundle, 'inspection' => []])),
        'name'
    );

    expect($names('ru.oneme.app'))->toContain('MAXRelay.dylib')->toContain('MAXFeatures.dylib')
        ->and($names('com.yandex.pay'))->not->toContain('MAXRelay.dylib')->not->toContain('MAXFeatures.dylib');

    @unlink($relay);
    @unlink($features);
});

it('injects VKRelay (and no MAX features/glass) for a VK relay-hook app', function () {
    $vk = tempnam(sys_get_temp_dir(), 'vkrelay').'.dylib';
    $faceid = tempnam(sys_get_temp_dir(), 'vkface').'.dylib';
    $features = tempnam(sys_get_temp_dir(), 'feat').'.dylib';
    $glass = tempnam(sys_get_temp_dir(), 'glass').'.dylib';
    file_put_contents($vk, "\xCF\xFA\xED\xFE vk-full");
    file_put_contents($faceid, "\xCF\xFA\xED\xFE vk-faceid");
    file_put_contents($features, "\xCF\xFA\xED\xFE features");
    file_put_contents($glass, "\xCF\xFA\xED\xFE glass");
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'],
        'storefront.signing.relay_hook.vk_bundle_ids' => ['com.vk.vkclient', 'com.vk.vkclient1'],
        'storefront.signing.relay_hook.vk_path' => $vk,
        'storefront.signing.relay_hook.vk_faceid_path' => $faceid,
        'storefront.signing.relay_hook.vk_full_relay_udids' => ['00008140-00145D163C69801C'],
        'storefront.signing.relay_hook.features_path' => $features,
        'storefront.signing.relay_hook.glass_path' => $glass,
    ]);

    $dylibs = fn (string $bundle, ?string $udid = null) => app(CompatShim::class)->dylibsFor(
        AppArtifact::factory()->make(['bundle_identifier' => $bundle, 'inspection' => []]),
        $udid
    );
    $names = fn (string $bundle, ?string $udid = null) => array_column($dylibs($bundle, $udid), 'name');
    $vkContent = fn (string $bundle, ?string $udid = null) => base64_decode(
        collect($dylibs($bundle, $udid))->firstWhere('name', 'VKRelay.dylib')['content']
    );

    expect($names('com.vk.vkclient'))->toContain('VKRelay.dylib')
        ->not->toContain('MAXRelay.dylib')->not->toContain('MAXFeatures.dylib')->not->toContain('MAXGlass.dylib')
        ->and($names('com.vk.vkclient1'))->toContain('VKRelay.dylib');

    // Default (no device / ordinary customer) gets the Face-ID-only build; a configured test
    // device (and only it) gets the full notification/call relay build.
    expect($vkContent('com.vk.vkclient'))->toBe("\xCF\xFA\xED\xFE vk-faceid")
        ->and($vkContent('com.vk.vkclient', '00008130-00125D492130001C'))->toBe("\xCF\xFA\xED\xFE vk-faceid")
        ->and($vkContent('com.vk.vkclient', '00008140-00145d163c69801c'))->toBe("\xCF\xFA\xED\xFE vk-full")
        ->and($vkContent('com.vk.vkclient', '00008140-00145D163C69801C'))->toBe("\xCF\xFA\xED\xFE vk-full");

    @unlink($vk);
    @unlink($faceid);
    @unlink($features);
    @unlink($glass);
});

it('injects TGRelay (and no MAX/VK dylibs) for a Telegram relay-hook app', function () {
    $tg = tempnam(sys_get_temp_dir(), 'tgrelay').'.dylib';
    $relay = tempnam(sys_get_temp_dir(), 'relay').'.dylib';
    file_put_contents($tg, "\xCF\xFA\xED\xFE tg");
    file_put_contents($relay, "\xCF\xFA\xED\xFE relay");
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'],
        'storefront.signing.relay_hook.path' => $relay,
        'storefront.signing.relay_hook.tg_bundle_ids' => ['ph.telegra.Telegraph'],
        'storefront.signing.relay_hook.tg_path' => $tg,
    ]);
    $shim = app(CompatShim::class);
    // Telegram uses app groups, so it also gets the compat shim; it must NOT get MAX/VK dylibs.
    $tgArtifact = AppArtifact::factory()->make([
        'bundle_identifier' => 'ph.telegra.Telegraph',
        'inspection' => ['entitlements' => ['com.apple.security.application-groups' => ['group.ph.telegra.Telegraph']]],
    ]);
    $dylibs = $shim->dylibsFor($tgArtifact);
    $names = array_column($dylibs, 'name');

    expect($shim->isTgRelayHook($tgArtifact))->toBeTrue()
        ->and($names)->toContain('TGRelay.dylib')->toContain('RuStoreCompat.dylib')
        ->not->toContain('MAXRelay.dylib')->not->toContain('VKRelay.dylib')->not->toContain('MAXFeatures.dylib')
        ->and(base64_decode(collect($dylibs)->firstWhere('name', 'TGRelay.dylib')['content']))->toBe("\xCF\xFA\xED\xFE tg");

    // A non-Telegram app gets no TGRelay.
    $other = AppArtifact::factory()->make(['bundle_identifier' => 'ru.oneme.app', 'inspection' => []]);
    expect(array_column($shim->dylibsFor($other), 'name'))->not->toContain('TGRelay.dylib');

    @unlink($tg);
    @unlink($relay);
});

it('injects the cert-less Yaqin relay into Yaqin (incl. as-is builds), never the MAX-only dylibs', function () {
    $yaqin = tempnam(sys_get_temp_dir(), 'yq').'.dylib';
    $relay = tempnam(sys_get_temp_dir(), 'relay').'.dylib';
    $features = tempnam(sys_get_temp_dir(), 'feat').'.dylib';
    $shimList = tempnam(sys_get_temp_dir(), 'asis-shim');
    file_put_contents($yaqin, "\xCF\xFA\xED\xFE yaqin");
    file_put_contents($relay, "\xCF\xFA\xED\xFE relay");
    file_put_contents($features, "\xCF\xFA\xED\xFE feat");
    // Yaqin ships «as is + shim» in prod, so it hits the early as-is return — the relay must be
    // added there too, not only on the full re-sign path.
    $yaqinArtifact = AppArtifact::factory()->make(['bundle_identifier' => 'uz.yaqin.app', 'sha256' => str_repeat('c', 64), 'inspection' => []]);
    file_put_contents($shimList, $yaqinArtifact->sha256.PHP_EOL);
    config([
        'storefront.signing.as_is_shim_file' => $shimList,
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'],
        'storefront.signing.relay_hook.path' => $relay,
        'storefront.signing.relay_hook.features_path' => $features,
        'storefront.signing.relay_hook.yaqin_bundle_ids' => ['uz.yaqin.app'],
        'storefront.signing.relay_hook.yaqin_path' => $yaqin,
    ]);
    $shim = app(CompatShim::class);
    $names = array_column($shim->dylibsFor($yaqinArtifact), 'name');

    expect($shim->isYaqinRelayHook($yaqinArtifact))->toBeTrue()
        ->and($shim->asIs($yaqinArtifact))->toBeTrue()
        ->and($shim->isRelayHook($yaqinArtifact))->toBeFalse()   // not folded into the MAX set
        ->and($names)->toBe([CompatShim::NAME, 'YaqinRelay.dylib'])  // shim + relay, no MAX dylibs
        ->and(base64_decode(collect($shim->dylibsFor($yaqinArtifact))->firstWhere('name', 'YaqinRelay.dylib')['content']))->toBe("\xCF\xFA\xED\xFE yaqin");

    // A non-Yaqin as-is + shim build (e.g. MAX bundle) must NOT get the Yaqin dylib.
    $max = AppArtifact::factory()->make(['bundle_identifier' => 'ru.oneme.app', 'sha256' => str_repeat('d', 64), 'inspection' => []]);
    file_put_contents($shimList, $yaqinArtifact->sha256.PHP_EOL.$max->sha256.PHP_EOL);
    expect(array_column($shim->dylibsFor($max), 'name'))->not->toContain('YaqinRelay.dylib');

    @unlink($yaqin);
    @unlink($relay);
    @unlink($features);
    @unlink($shimList);
});

it('ships a real fat arm64/arm64e TGRelay dylib at the configured default path', function () {
    config(['storefront.signing.relay_hook.tg_bundle_ids' => ['ph.telegra.Telegraph'],
        'storefront.signing.relay_hook.tg_path' => base_path('../ios/tg-relay/TGRelay.dylib')]);
    $shim = app(CompatShim::class);
    $tgArtifact = AppArtifact::factory()->make(['bundle_identifier' => 'ph.telegra.Telegraph', 'inspection' => []]);
    $bytes = base64_decode(collect($shim->dylibsFor($tgArtifact))->firstWhere('name', 'TGRelay.dylib')['content']);
    expect(bin2hex(substr($bytes, 0, 4)))->toBe('cafebabe')
        ->and(strlen($bytes))->toBeGreaterThan(10000);
});

it('returns the dylib bytes in the lease shape, or nothing when not needed', function () {
    $shim = app(CompatShim::class);
    $dylibs = $shim->dylibsFor(artifactWith(['com.apple.security.application-groups' => ['group.x']]));

    expect($dylibs)->toHaveCount(1)
        ->and($dylibs[0]['name'])->toBe('RuStoreCompat.dylib')
        ->and(base64_decode($dylibs[0]['content']))->toBe(file_get_contents($this->dylib))
        ->and($shim->dylibsFor(artifactWith(['application-identifier' => 'TEAM.app'])))->toBe([]);
});

it('injects nothing when the shim is disabled or its file is missing', function () {
    $groups = ['com.apple.security.application-groups' => ['group.x']];

    config(['storefront.signing.compat_shim.enabled' => false]);
    expect(app(CompatShim::class)->dylibsFor(artifactWith($groups)))->toBe([]);

    config(['storefront.signing.compat_shim.enabled' => true, 'storefront.signing.compat_shim.path' => '/no/such/shim.dylib']);
    expect(app(CompatShim::class)->enabled())->toBeFalse()
        ->and(app(CompatShim::class)->dylibsFor(artifactWith($groups)))->toBe([]);
});

it('ships a real fat arm64/arm64e dylib at the configured default path', function () {
    // The committed binary the runner injects in production.
    config(['storefront.signing.compat_shim.path' => base_path('../ios/compat-shim/RuStoreCompat.dylib')]);
    $shim = app(CompatShim::class);
    expect($shim->enabled())->toBeTrue();
    $bytes = base64_decode($shim->dylibsFor(artifactWith(['com.apple.security.application-groups' => ['group.x']]))[0]['content']);
    // Mach-O fat magic (0xCAFEBABE) big-endian.
    expect(bin2hex(substr($bytes, 0, 4)))->toBe('cafebabe')
        ->and(strlen($bytes))->toBeGreaterThan(10000);
});

it('signs listed apps exactly as supplied, without the shim', function () {
    $groups = ['com.apple.security.application-groups' => ['group.x']];
    config(['storefront.signing.compat_shim.skip_bundle_ids' => ['com.yandex.fintech.*']]);
    $shim = app(CompatShim::class);
    $skipped = AppArtifact::factory()->make(['bundle_identifier' => 'com.yandex.fintech.bank-app', 'inspection' => ['entitlements' => $groups]]);
    $other = AppArtifact::factory()->make(['bundle_identifier' => 'ru.vk.app', 'inspection' => ['entitlements' => $groups]]);

    expect($shim->skipped($skipped))->toBeTrue()
        ->and($shim->dylibsFor($skipped))->toBe([])
        ->and($shim->dylibsFor($other))->toHaveCount(1);
});

it('keeps the vendor bundle ID only for listed apps that are signed under another one', function () {
    config(['storefront.signing.compat_shim.keep_bundle_ids' => ['ru.yandex.mobile.music', 'ru.kinopoisk.*']]);
    $shim = app(CompatShim::class);
    $listed = AppArtifact::factory()->create(['bundle_identifier' => 'ru.yandex.mobile.music', 'inspection' => []]);
    $listed->app->forceFill(['bundle_identifier' => 'com.ruappstore.tgmusic'])->save();
    $wildcard = AppArtifact::factory()->create(['bundle_identifier' => 'ru.kinopoisk.tv', 'inspection' => []]);
    $wildcard->app->forceFill(['bundle_identifier' => 'com.ruappstore.tgkino'])->save();
    $other = AppArtifact::factory()->create(['bundle_identifier' => 'ru.vk.app', 'inspection' => []]);
    $other->app->forceFill(['bundle_identifier' => 'com.ruappstore.tgvk'])->save();

    expect($shim->originalBundleFor($listed->refresh()))->toBe('ru.yandex.mobile.music')
        ->and($shim->originalBundleFor($wildcard->refresh()))->toBe('ru.kinopoisk.tv')
        ->and($shim->originalBundleFor($other->refresh()))->toBeNull()
        // A listed app gets the shim even without App Groups, so its lookups can be answered.
        ->and($shim->dylibsFor($listed))->toHaveCount(1)
        ->and($shim->dylibsFor($other))->toBe([]);

    config(['storefront.signing.compat_shim.keep_bundle_ids' => []]);
    expect(app(CompatShim::class)->originalBundleFor($listed))->toBeNull();
});

it('names the vendor team only when it is not the signing team, and can be switched off', function () {
    $shim = app(CompatShim::class);
    $claude = AppArtifact::factory()->make(['inspection' => ['entitlements' => ['application-identifier' => 'Q6L2SF6YDW.com.anthropic.claude']]]);

    expect($shim->originalTeamFor($claude, '5CV985HSCG'))->toBe('Q6L2SF6YDW')
        // Already ours: nothing to re-prefix.
        ->and($shim->originalTeamFor($claude, 'Q6L2SF6YDW'))->toBeNull()
        // No usable original identifier: no claim about a team.
        ->and($shim->originalTeamFor(artifactWith(null), '5CV985HSCG'))->toBeNull()
        ->and($shim->originalTeamFor(artifactWith(['application-identifier' => 'not-a-team.app']), '5CV985HSCG'))->toBeNull()
        ->and($shim->originalTeamFor(artifactWith(['application-identifier' => 'q6l2sf6ydw.app']), '5CV985HSCG'))->toBeNull();

    config(['storefront.signing.rewrite_team_prefix' => false]);
    expect(app(CompatShim::class)->originalTeamFor($claude, '5CV985HSCG'))->toBeNull();
});

it('also keeps the vendor bundle ID for apps in the tool-managed list file', function () {
    $file = sys_get_temp_dir().'/keep-'.bin2hex(random_bytes(4)).'.txt';
    config(['storefront.signing.compat_shim.keep_bundle_ids' => [], 'storefront.signing.compat_shim.keep_bundle_ids_file' => $file]);
    $artifact = AppArtifact::factory()->create(['bundle_identifier' => 'com.vendor.game', 'inspection' => []]);
    $artifact->app->forceFill(['bundle_identifier' => 'com.ruappstore.tggame'])->save();
    $shim = app(CompatShim::class);

    expect($shim->originalBundleFor($artifact->refresh()))->toBeNull();
    app(KeptBundleIds::class)->add('com.vendor.game');
    expect($shim->originalBundleFor($artifact))->toBe('com.vendor.game');
    @unlink($file);
});

it('keeps the vendor bundle ID for a listed «as is + shim» build, but not for a plain «as is» one', function () {
    $withShim = str_repeat('a', 64);
    $plain = str_repeat('b', 64);
    $withShimFile = sys_get_temp_dir().'/as-is-shim-'.bin2hex(random_bytes(4)).'.txt';
    $plainFile = sys_get_temp_dir().'/as-is-'.bin2hex(random_bytes(4)).'.txt';
    file_put_contents($withShimFile, $withShim."\n");
    file_put_contents($plainFile, $plain."\n");
    config([
        'storefront.signing.compat_shim.keep_bundle_ids' => ['com.vendor.mod'],
        'storefront.signing.as_is_shim_file' => $withShimFile,
        'storefront.signing.as_is_file' => $plainFile,
    ]);
    $shim = app(CompatShim::class);
    $shimmed = AppArtifact::factory()->create(['bundle_identifier' => 'com.vendor.mod', 'sha256' => $withShim, 'inspection' => []]);
    $shimmed->app->forceFill(['bundle_identifier' => 'com.ruappstore.tgmoda'])->save();
    $untouched = AppArtifact::factory()->create(['bundle_identifier' => 'com.vendor.mod', 'sha256' => $plain, 'inspection' => []]);
    $untouched->app->forceFill(['bundle_identifier' => 'com.ruappstore.tgmodb'])->save();

    expect($shim->asIs($shimmed->refresh()))->toBeTrue()
        ->and($shim->originalBundleFor($shimmed))->toBe('com.vendor.mod')
        // Nothing of ours goes into a plain «as is» build, so nothing could answer the lookups.
        ->and($shim->asIs($untouched->refresh()))->toBeTrue()
        ->and($shim->originalBundleFor($untouched))->toBeNull();

    @unlink($withShimFile);
    @unlink($plainFile);
});

it('injects the matching VTBUnmask variant for a deceptium mask, and nothing for other apps', function () {
    $dir = sys_get_temp_dir().'/vtb-'.bin2hex(random_bytes(4));
    @mkdir($dir);
    file_put_contents($dir.'/VTBUnmask-com.matila.EventPulse.dylib', "\xCF\xFA\xED\xFE new");
    file_put_contents($dir.'/VTBUnmask-com.sm.FlowTime.dylib', "\xCF\xFA\xED\xFE old");
    config([
        'storefront.signing.deceptium_unmask.dir' => $dir,
        'storefront.signing.deceptium_unmask.bundle_ids' => ['com.matila.EventPulse', 'com.sm.FlowTime'],
    ]);
    $shim = app(CompatShim::class);

    // VTB New carries the EventPulse id; it must get the EventPulse variant under the shared name.
    $new = AppArtifact::factory()->make(['bundle_identifier' => 'com.matila.EventPulse', 'inspection' => []]);
    $newDylibs = $shim->dylibsFor($new);
    expect($shim->isDeceptiumMask($new))->toBeTrue()
        ->and(array_column($newDylibs, 'name'))->toContain('VTBUnmask.dylib')
        ->and(base64_decode(collect($newDylibs)->firstWhere('name', 'VTBUnmask.dylib')['content']))->toBe("\xCF\xFA\xED\xFE new");

    // VTB Old carries a different original id and must get its own variant.
    $old = AppArtifact::factory()->make(['bundle_identifier' => 'com.sm.FlowTime', 'inspection' => []]);
    expect(base64_decode(collect($shim->dylibsFor($old))->firstWhere('name', 'VTBUnmask.dylib')['content']))->toBe("\xCF\xFA\xED\xFE old");

    // An unlisted app never gets it.
    $other = AppArtifact::factory()->make(['bundle_identifier' => 'com.yandex.pay', 'inspection' => []]);
    expect($shim->isDeceptiumMask($other))->toBeFalse()
        ->and(array_column($shim->dylibsFor($other), 'name'))->not->toContain('VTBUnmask.dylib');

    array_map('unlink', glob($dir.'/*'));
    @rmdir($dir);
});

it('ships real fat arm64/arm64e VTBUnmask variants at the configured default dir', function () {
    config([
        'storefront.signing.deceptium_unmask.dir' => base_path('../ios/vtb-unmask'),
        'storefront.signing.deceptium_unmask.bundle_ids' => ['com.matila.EventPulse', 'com.sm.FlowTime'],
    ]);
    $shim = app(CompatShim::class);
    foreach (['com.matila.EventPulse', 'com.sm.FlowTime'] as $bundle) {
        $artifact = AppArtifact::factory()->make(['bundle_identifier' => $bundle, 'inspection' => []]);
        $bytes = base64_decode(collect($shim->dylibsFor($artifact))->firstWhere('name', 'VTBUnmask.dylib')['content']);
        expect(bin2hex(substr($bytes, 0, 4)))->toBe('cafebabe')
            ->and(strlen($bytes))->toBeGreaterThan(10000);
    }
});

it('gives an «as is + shim» build only the App-Group shim, and a plain «as is» build nothing', function () {
    $list = tempnam(sys_get_temp_dir(), 'asis');
    $shimList = tempnam(sys_get_temp_dir(), 'asisshim');
    config([
        'storefront.signing.as_is_file' => $list,
        'storefront.signing.as_is_shim_file' => $shimList,
        'storefront.signing.relay_hook.vk_bundle_ids' => ['com.vk.vkclient'],
    ]);
    // A non-VK bundle, so this exercises the generic shim-only path (VK adds a relay — see below).
    $vk = fn (string $sha) => AppArtifact::factory()->make(['sha256' => $sha, 'bundle_identifier' => 'com.sound.power',
        'inspection' => ['entitlements' => ['com.apple.security.application-groups' => ['group.vk']]]]);
    file_put_contents($list, str_repeat('a', 64).PHP_EOL);
    file_put_contents($shimList, str_repeat('b', 64).PHP_EOL);
    $shim = app(CompatShim::class);

    expect($shim->dylibsFor($vk(str_repeat('a', 64))))->toBe([])
        ->and(array_column($shim->dylibsFor($vk(str_repeat('b', 64))), 'name'))->toBe([CompatShim::NAME])
        ->and($shim->asIs($vk(str_repeat('b', 64))))->toBeTrue()
        ->and($shim->originalTeamFor($vk(str_repeat('b', 64)), 'TEAM'))->toBeNull();

    // Listed on purpose: a stripped binary without entitlements still gets the shim.
    $bare = AppArtifact::factory()->make(['sha256' => str_repeat('b', 64), 'bundle_identifier' => 'com.sound.power', 'inspection' => []]);
    expect(array_column($shim->dylibsFor($bare), 'name'))->toBe([CompatShim::NAME]);

    @unlink($list);
    @unlink($shimList);
});

it('ships the full VK relay on an as-is build only for the listed device, the Face-ID build otherwise', function () {
    $relay = tempnam(sys_get_temp_dir(), 'vkrelay').'.dylib';
    file_put_contents($relay, "\xCF\xFA\xED\xFE full relay");
    $faceid = tempnam(sys_get_temp_dir(), 'vkfaceid').'.dylib';
    file_put_contents($faceid, "\xCF\xFA\xED\xFE faceid only");
    $list = tempnam(sys_get_temp_dir(), 'asis-shim');
    $vk = AppArtifact::factory()->make(['bundle_identifier' => 'com.vk.vkclient', 'sha256' => str_repeat('a', 64), 'inspection' => []]);
    $other = AppArtifact::factory()->make(['bundle_identifier' => 'com.vk.vkme', 'sha256' => str_repeat('b', 64), 'inspection' => []]);
    file_put_contents($list, $vk->sha256.PHP_EOL.$other->sha256.PHP_EOL);
    config([
        'storefront.signing.as_is_shim_file' => $list,
        'storefront.signing.relay_hook.vk_bundle_ids' => ['com.vk.vkclient'],
        'storefront.signing.relay_hook.vk_path' => $relay,
        'storefront.signing.relay_hook.vk_faceid_path' => $faceid,
        'storefront.signing.relay_hook.vk_as_is_relay_udids' => ['OWNER-UDID'],
        // Being a full-relay test device is not enough on an as-is build.
        'storefront.signing.relay_hook.vk_full_relay_udids' => ['OWNER-UDID', 'TESTER-UDID'],
    ]);
    $shim = app(CompatShim::class);
    // Both variants ship under the same injected name; tell them apart by the dylib's bytes.
    $relayBytes = base64_encode(file_get_contents($relay));
    $faceidBytes = base64_encode(file_get_contents($faceid));
    $vkRelay = fn (AppArtifact $artifact, ?string $udid) => collect($shim->dylibsFor($artifact, $udid))->firstWhere('name', CompatShim::VK_RELAY_NAME)['content'] ?? null;
    $names = fn (AppArtifact $artifact, ?string $udid) => array_column($shim->dylibsFor($artifact, $udid), 'name');

    // Every VK device gets the shim + a VKRelay variant; a non-VK as-is + shim build gets the shim alone.
    expect($names($vk, 'OWNER-UDID'))->toBe([CompatShim::NAME, CompatShim::VK_RELAY_NAME])
        ->and($names($vk, 'TESTER-UDID'))->toBe([CompatShim::NAME, CompatShim::VK_RELAY_NAME])
        ->and($names($vk, null))->toBe([CompatShim::NAME, CompatShim::VK_RELAY_NAME])
        ->and($names($other, 'OWNER-UDID'))->toBe([CompatShim::NAME]);

    // The listed device gets the full relay; every other device and a team build get the Face-ID build.
    expect($vkRelay($vk, 'owner-udid'))->toBe($relayBytes)
        ->and($vkRelay($vk, 'TESTER-UDID'))->toBe($faceidBytes)
        ->and($vkRelay($vk, null))->toBe($faceidBytes);

    @unlink($relay);
    @unlink($faceid);
    @unlink($list);
});

it('ships a candidate MAX relay only to the listed test devices, the released one to everyone else', function () {
    $released = tempnam(sys_get_temp_dir(), 'mxrel').'.dylib';
    $candidate = tempnam(sys_get_temp_dir(), 'mxcand').'.dylib';
    file_put_contents($released, "\xCF\xFA\xED\xFE released");
    file_put_contents($candidate, "\xCF\xFA\xED\xFE candidate");
    config([
        'storefront.signing.relay_hook.bundle_ids' => ['ru.oneme.app'],
        'storefront.signing.relay_hook.path' => $released,
        'storefront.signing.relay_hook.max_test_path' => $candidate,
        'storefront.signing.relay_hook.max_test_udids' => ['00008140-00145D163C69801C'],
    ]);
    $relay = fn (?string $udid) => base64_decode(collect(app(CompatShim::class)->dylibsFor(
        AppArtifact::factory()->make(['bundle_identifier' => 'ru.oneme.app', 'inspection' => []]), $udid
    ))->firstWhere('name', 'MAXRelay.dylib')['content']);

    expect($relay(null))->toBe("\xCF\xFA\xED\xFE released")
        ->and($relay('00008130-00125D492130001C'))->toBe("\xCF\xFA\xED\xFE released")
        ->and($relay('00008140-00145d163c69801c'))->toBe("\xCF\xFA\xED\xFE candidate");

    // No candidate configured: the listed device gets the released build too.
    config(['storefront.signing.relay_hook.max_test_path' => '']);
    expect($relay('00008140-00145D163C69801C'))->toBe("\xCF\xFA\xED\xFE released");

    @unlink($released);
    @unlink($candidate);
});

it('ships the Avito relay to external devices only when the feature is on, and never on our teams', function () {
    $avitoDylib = tempnam(sys_get_temp_dir(), 'avito').'.dylib';
    file_put_contents($avitoDylib, "\xCF\xFA\xED\xFE fake avito");
    config([
        'storefront.signing.relay_hook.avito_bundle_ids' => ['ru.patrolkit'],
        'storefront.signing.relay_hook.avito_relay_udids' => [],
        'storefront.signing.relay_hook.avito_path' => $avitoDylib,
    ]);
    $shim = app(CompatShim::class);
    $artifact = AppArtifact::factory()->make(['bundle_identifier' => 'ru.patrolkit', 'inspection' => []]);

    $instant = \App\Models\Device::factory()->create(['registration_method' => 'INSTANT']);
    $instant->setUdid('00008130-00125D492130001C');
    $instant->save();
    $ours = \App\Models\Device::factory()->create(['registration_method' => null]);
    $ours->setUdid('00008140-00145D163C69801C');
    $ours->save();

    // Off: nobody but the test UDIDs (none here).
    config(['storefront.signing.relay_hook.avito_relay_external' => false]);
    expect($shim->isAvitoRelayHook($artifact, '00008130-00125D492130001C'))->toBeFalse();

    // On: the external device gets it, a device on our team never does.
    config(['storefront.signing.relay_hook.avito_relay_external' => true]);
    expect($shim->isAvitoRelayHook($artifact, '00008130-00125D492130001C'))->toBeTrue()
        ->and($shim->isAvitoRelayHook($artifact, '00008140-00145D163C69801C'))->toBeFalse()
        ->and($shim->isAvitoRelayHook($artifact, null))->toBeFalse();

    @unlink($avitoDylib);
});

it('still injects the shim into extensions of an Avito per-device build that also carries the relay', function () {
    $avitoDylib = tempnam(sys_get_temp_dir(), 'avito').'.dylib';
    file_put_contents($avitoDylib, "\xCF\xFA\xED\xFE fake avito");
    config([
        'storefront.signing.relay_hook.avito_bundle_ids' => ['ru.patrolkit'],
        'storefront.signing.relay_hook.avito_relay_udids' => ['00008130-00125D492130001C'],
        'storefront.signing.relay_hook.avito_path' => $avitoDylib,
    ]);
    $shim = app(CompatShim::class);
    $artifact = AppArtifact::factory()->make([
        'bundle_identifier' => 'ru.patrolkit',
        'inspection' => [
            'entitlements' => ['com.apple.security.application-groups' => ['group.ru.patrolkit']],
            'nested_bundles' => [[
                'type' => 'extension', 'bundle_identifier' => 'ru.patrolkit.ext-widget',
                'entitlements' => ['com.apple.security.application-groups' => ['group.ru.patrolkit']],
            ]],
        ],
    ]);

    $names = array_column($shim->dylibsFor($artifact, '00008130-00125D492130001C'), 'name');
    expect($names)->toContain(CompatShim::NAME)->toContain(CompatShim::AVITO_RELAY_NAME)
        ->and($shim->injectsIntoExtensions($artifact))->toBeTrue();

    @unlink($avitoDylib);
});
