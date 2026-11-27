<?php

namespace App\Services\Signing;

use App\Models\AppArtifact;
use App\Models\AppClone;
use Illuminate\Support\Facades\Log;
use LogicException;

/**
 * The launch-compatibility shim (ios/compat-shim/RuStoreCompat.dylib) the runner injects
 * into an app at signing time. Re-signing gives the app a new bundle ID, one App Group and
 * keychain groups under our team; the app's own code still asks for the vendor's original
 * App Group and team-prefixed keychain groups, gets nothing, and quits after its launch
 * screen. The shim redirects those lookups to what the signature actually grants.
 *
 * It is injected only for apps whose entitlements declare App Groups or keychain sharing —
 * the ones that break — so apps that need neither keep the warm signing-tree cache.
 */
class CompatShim
{
    public const NAME = 'RuStoreCompat.dylib';

    public const RELAY_NAME = 'MAXRelay.dylib';

    public const VK_RELAY_NAME = 'VKRelay.dylib';

    public const AVITO_RELAY_NAME = 'AvitoRelay.dylib';

    public const YAQIN_RELAY_NAME = 'YaqinRelay.dylib';

    public const FEATURES_NAME = 'MAXFeatures.dylib';

    public const GLASS_NAME = 'MAXGlass.dylib';

    public const TG_RELAY_NAME = 'TGRelay.dylib';

    public const VTB_UNMASK_NAME = 'VTBUnmask.dylib';

    public const AE_ANTIBOT_NAME = 'AEAntibot.dylib';

    /**
     * Diyorde's generic sideload/integrity/attest bypass set, in load order. An app on the
     * sideload_bypass list gets these four (ios/sideload-bypass) instead of RuStoreCompat; the
     * last two (keychain/app-group fixers) stand in for the shim. See ios/sideload-bypass/README.
     */
    public const SIDELOAD_BYPASS_NAMES = [
        'Sideloadbypass1.dylib',
        'Sideloadbypass2.dylib',
        'sideloadKeychainFix.dylib',
        'sideloadFixerLol.dylib',
    ];

    /** The push-notification relays: not injected into a clone (it has no push). VKRelay is not here: a clone keeps its Face-ID-only variant. */
    public const PUSH_RELAY_NAMES = [self::RELAY_NAME, self::AVITO_RELAY_NAME, self::YAQIN_RELAY_NAME, self::TG_RELAY_NAME];

    private ?string $encoded = null;

    public function enabled(): bool
    {
        return (bool) config('storefront.signing.compat_shim.enabled', true) && is_file($this->path());
    }

    /**
     * The dylibs to inject for one artifact, in the runner's lease shape. A clone gets the
     * original's set minus the push relays (PUSH_RELAY_NAMES), and always the shim (see cloneDylibsFor);
     * VK's relay-named dylib stays, as the Face-ID-only variant.
     *
     * @return list<array{name: string, content: string}>
     */
    public function dylibsFor(AppArtifact $artifact, ?string $deviceUdid = null, bool $clone = false): array
    {
        if ($clone) {
            return $this->cloneDylibsFor($artifact);
        }
        // A build published «as is» is only re-signed: nothing of ours goes into it — except the
        // plain App-Group/keychain shim for the builds listed «as is + shim». Listed on purpose, so
        // they get it even when the IPA carries no entitlements (a stripped, unsigned binary).
        // A VK build listed that way also carries VKRelay, in the same two variants as a normal VK
        // sign: the full relay (notifications + calls + Face-ID fix) only for the devices in
        // vk_as_is_relay_udids, and the Face-ID-only build (crash + Face-ID fixes, no relay/call
        // code) for every other device. So the relay stays hidden from other customers while they
        // still get the launch-crash and Face-ID fixes.
        if ($this->asIs($artifact)) {
            $content = $this->asIsWithShim($artifact) && $this->enabled() && ! $this->skipped($artifact)
                ? $this->encoded() : null;
            $dylibs = $content !== null ? [['name' => self::NAME, 'content' => $content]] : [];
            if ($this->asIsWithShim($artifact) && $this->isVkRelayHook($artifact)) {
                $relay = $this->isVkAsIsRelayDevice($deviceUdid)
                    ? $this->readRelayDylib(self::VK_RELAY_NAME, (string) config('storefront.signing.relay_hook.vk_path', base_path('../ios/vk-relay/'.self::VK_RELAY_NAME)))
                    : $this->readRelayDylib(self::VK_RELAY_NAME, (string) config('storefront.signing.relay_hook.vk_faceid_path', base_path('../ios/vk-relay/VKRelay-faceid.dylib')));
                if ($relay !== null) {
                    $dylibs[] = $relay;
                }
            }
            // Yaqin (uz.yaqin.app) is published «as is» (only re-signed), so its relay must be added
            // here too — the non-as-is path below never runs for it. Cert-less, per device, same as
            // a normal Yaqin sign.
            if ($this->isYaqinRelayHook($artifact)) {
                $relay = $this->yaqinRelayDylibFor($artifact);
                if ($relay !== null) {
                    $dylibs[] = $relay;
                }
            }

            return $dylibs;
        }
        $dylibs = [];
        // Apps on the sideload_bypass list carry diyorde's four bypass dylibs instead of our shim:
        // their own keychain/app-group fixers replace RuStoreCompat, so the plain shim is withheld.
        $sideloadBypass = $this->sideloadBypassDylibsFor($artifact);
        if ($sideloadBypass === []
            && $this->enabled() && ! $this->skipped($artifact)
            && ($this->needsShim($artifact) || $this->originalBundleFor($artifact) !== null)) {
            $content = $this->encoded();
            if ($content !== null) {
                $dylibs[] = ['name' => self::NAME, 'content' => $content];
            }
        }
        foreach ($sideloadBypass as $dylib) {
            $dylibs[] = $dylib;
        }

        // The MAX notification-relay hook: ships the session to our server-side mirror, for the
        // listed apps only (storefront.signing.relay_hook.bundle_ids matched against the IPA's id).
        // For VK the variant depends on the device (full relay vs Face-ID-only) — see relayDylibFor.
        $relay = $this->relayDylibFor($artifact, $deviceUdid);
        if ($relay !== null) {
            $dylibs[] = $relay;
        }

        // AvitoRelay: Avito notification mirror hook (notifications only, no calls). Unlike MAX/VK,
        // Avito stays a SHARED build for everyone; only the test UDID(s) get a per-device build that
        // carries this dylib (gated by device in avitoRelayDylibFor), so a one-device test never
        // re-signs every Avito install.
        $avito = $this->avitoRelayDylibFor($artifact, $deviceUdid);
        if ($avito !== null) {
            $dylibs[] = $avito;
        }

        // YaqinRelay: the MAX white-label «Yaqin» (uz.yaqin.app) gets its own relay hook. It is
        // cert-less — the dylib keeps the app alive in the background and polls the relay for pending
        // messages, raising them as local notifications (no APNs push certificate). Separate from the
        // MAX relay set so the MAX-only glass/features dylibs are never injected into Yaqin.
        $yaqin = $this->yaqinRelayDylibFor($artifact);
        if ($yaqin !== null) {
            $dylibs[] = $yaqin;
        }

        // MAXFeatures: forces on MAX's native-but-server-gated reactions / stories feature flags.
        $features = $this->featuresDylibFor($artifact);
        if ($features !== null) {
            $dylibs[] = $features;
        }

        // MAXGlass: on iOS 26+ gives MAX's custom OMUIKit.TabBar the Liquid Glass look (cosmetic).
        $glass = $this->glassDylibFor($artifact);
        if ($glass !== null) {
            $dylibs[] = $glass;
        }

        // TGRelay: forces re-signed Telegram through our fake-TLS MTProxy so it works on Russian
        // internet without a VPN, and writes a diagnostics log. Telegram-only; not a per-device or
        // per-subscription hook (the proxy is the same for everyone), so no UDID routing.
        $tg = $this->tgRelayDylibFor($artifact);
        if ($tg !== null) {
            $dylibs[] = $tg;
        }

        // VTBUnmask: appbankRU "deceptium" masks (ВТБ Онлайн New/Old) hide the real bank UI behind
        // an "Altai" cover. The cover↔real switch is a GET to open-api.deceptium.ru carrying a
        // BundleId header read from Bundle.main; the gate 403s our re-signed id, so the cover never
        // lifts. The dylib rewrites that header to the app's original vendor id on *.deceptium.ru
        // requests, so the gate returns 200 and the real app shows. Device-confirmed 2026-10-30.
        $unmask = $this->deceptiumUnmaskDylibFor($artifact);
        if ($unmask !== null) {
            $dylibs[] = $unmask;
        }

        // AEAntibot: AliExpress RU loops a captcha because its Alibaba Baxia antibot sees a FAILED
        // App Attest on a re-signed app. This dylib makes DCAppAttestService report App Attest
        // unsupported, so the antibot stops punishing. Injected for storefront.signing.ae_antibot.
        $aeAntibot = $this->aeAntibotDylibFor($artifact);
        if ($aeAntibot !== null) {
            $dylibs[] = $aeAntibot;
        }

        return $dylibs;
    }

    /**
     * Why a clone of this app cannot be signed, or null when it can: the app is on the shim skip list,
     * gets the sideload-bypass set or is published plainly «as is» (neither is device-tested as a clone),
     * or the shim itself is unavailable. Checked before a clone build is provisioned and before it is
     * leased, so an unsupported clone fails its own build and never the runner's queue. Cheap: it only
     * checks that the shim file exists (the app page asks for every app), never reads it.
     */
    public function cloneUnsupportedReason(AppArtifact $artifact): ?string
    {
        if ($this->skipped($artifact)) {
            return "Clones are not supported for {$artifact->bundle_identifier}.";
        }
        if ($this->hasSideloadBypass($artifact)) {
            return "Clones are not supported for {$artifact->bundle_identifier} (sideload bypass).";
        }
        if ($this->asIs($artifact) && ! $this->asIsWithShim($artifact)) {
            return "Clones are not supported for {$artifact->bundle_identifier} (published as is).";
        }
        if (! $this->enabled()) {
            return "Clones need the compat shim, which is unavailable (clone of {$artifact->bundle_identifier}).";
        }

        return null;
    }

    /**
     * A clone's dylibs: the original's set minus the push relays (it has no push), with the shim always
     * first. The shim carries the clone's keychain isolation (RuStoreKeychainGroup): without it the clone
     * would share the original's login, so a clone with no shim is refused, never signed.
     * The original's set is computed without a device: VK then gets its Face-ID-only variant (same name,
     * no relay/call code), never the full relay, and Avito's per-device relay drops out.
     *
     * @return list<array{name: string, content: string}>
     */
    private function cloneDylibsFor(AppArtifact $artifact): array
    {
        if (($reason = $this->cloneUnsupportedReason($artifact)) !== null) {
            throw new LogicException($reason);
        }
        // The file can vanish (a deploy) after the check above: still no clone without the shim.
        $content = $this->encoded() ?? throw new LogicException("Clones need the compat shim, which is unavailable (clone of {$artifact->bundle_identifier}).");
        $others = array_filter(
            $this->dylibsFor($artifact),
            fn (array $dylib) => $dylib['name'] !== self::NAME && ! in_array($dylib['name'], self::PUSH_RELAY_NAMES, true),
        );

        return [['name' => self::NAME, 'content' => $content], ...array_values($others)];
    }

    /**
     * Whether this app gets diyorde's sideload/integrity bypass set: its original vendor bundle id
     * (the artifact's stored bundle_identifier) matches storefront.signing.sideload_bypass.bundle_ids.
     */
    public function hasSideloadBypass(AppArtifact $artifact): bool
    {
        if ($this->asIs($artifact)) {
            return false;
        }
        $bundle = $artifact->bundle_identifier;
        if (! is_string($bundle) || $bundle === '') {
            return false;
        }
        foreach ((array) config('storefront.signing.sideload_bypass.bundle_ids', []) as $pattern) {
            if (is_string($pattern) && $pattern !== '' && fnmatch($pattern, $bundle)) {
                return true;
            }
        }

        return false;
    }

    /**
     * The four diyorde bypass dylibs (ios/sideload-bypass) for a listed app, in load order, in the
     * runner's lease shape. Empty when the app is not listed or a dylib file is missing.
     *
     * @return list<array{name: string, content: string}>
     */
    private function sideloadBypassDylibsFor(AppArtifact $artifact): array
    {
        if (! $this->hasSideloadBypass($artifact)) {
            return [];
        }
        $dir = (string) config('storefront.signing.sideload_bypass.dir', base_path('../ios/sideload-bypass'));
        $dylibs = [];
        foreach (self::SIDELOAD_BYPASS_NAMES as $name) {
            $bytes = @file_get_contents($dir.'/'.$name);
            if ($bytes === false || $bytes === '') {
                Log::warning('signing.sideload_bypass_missing', ['path' => $dir.'/'.$name, 'bundle' => $artifact->bundle_identifier]);

                continue;
            }
            $dylibs[] = ['name' => $name, 'content' => base64_encode($bytes)];
        }

        return $dylibs;
    }

    /**
     * Whether this app is an appbankRU deceptium-gated mask: its IPA bundle id is listed in
     * storefront.signing.deceptium_unmask.bundle_ids (each entry is also the original vendor id the
     * gate whitelists, so it names the variant dylib to inject).
     */
    public function isDeceptiumMask(AppArtifact $artifact): bool
    {
        return $this->deceptiumOriginalFor($artifact) !== null;
    }

    /** The listed original vendor bundle id matching this artifact, or null. */
    private function deceptiumOriginalFor(AppArtifact $artifact): ?string
    {
        $bundle = $artifact->bundle_identifier;
        if (! is_string($bundle) || $bundle === '') {
            return null;
        }
        foreach ((array) config('storefront.signing.deceptium_unmask.bundle_ids', []) as $pattern) {
            if (is_string($pattern) && $pattern !== '' && fnmatch($pattern, $bundle)) {
                return $bundle;
            }
        }

        return null;
    }

    /** @return array{name: string, content: string}|null */
    private function deceptiumUnmaskDylibFor(AppArtifact $artifact): ?array
    {
        $original = $this->deceptiumOriginalFor($artifact);
        if ($original === null) {
            return null;
        }
        // One prebuilt variant per original vendor id (the gate whitelists the app's own id), named
        // VTBUnmask-<original>.dylib; injected under the shared name VTBUnmask.dylib.
        $dir = (string) config('storefront.signing.deceptium_unmask.dir', base_path('../ios/vtb-unmask'));
        $path = $dir.'/VTBUnmask-'.$original.'.dylib';
        $bytes = @file_get_contents($path);
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.deceptium_unmask_missing', ['path' => $path, 'bundle' => $original]);

            return null;
        }

        return ['name' => self::VTB_UNMASK_NAME, 'content' => base64_encode($bytes)];
    }

    /**
     * Whether this app gets AEAntibot (AliExpress RU captcha-loop fix): its vendor bundle id matches
     * storefront.signing.ae_antibot.bundle_ids.
     */
    public function hasAeAntibot(AppArtifact $artifact): bool
    {
        $bundle = $artifact->bundle_identifier;
        if (! is_string($bundle) || $bundle === '') {
            return false;
        }
        foreach ((array) config('storefront.signing.ae_antibot.bundle_ids', []) as $pattern) {
            if (is_string($pattern) && $pattern !== '' && fnmatch($pattern, $bundle)) {
                return true;
            }
        }

        return false;
    }

    private function aeAntibotDylibFor(AppArtifact $artifact): ?array
    {
        if (! $this->hasAeAntibot($artifact)) {
            return null;
        }
        $dir = (string) config('storefront.signing.ae_antibot.dir', base_path('../ios/ae-antibot'));
        $path = $dir.'/'.self::AE_ANTIBOT_NAME;
        $bytes = @file_get_contents($path);
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.ae_antibot_missing', ['path' => $path]);

            return null;
        }

        return ['name' => self::AE_ANTIBOT_NAME, 'content' => base64_encode($bytes)];
    }

    /**
     * Whether this app gets the Telegram proxy hook (TGRelay.dylib): its IPA bundle id matches
     * storefront.signing.relay_hook.tg_bundle_ids (default ph.telegra.Telegraph). Independent of
     * the MAX/VK relay set.
     */
    public function isTgRelayHook(AppArtifact $artifact): bool
    {
        return $this->matchesRelayBundles($artifact, (array) config('storefront.signing.relay_hook.tg_bundle_ids', []));
    }

    /**
     * Whether this app gets the Yaqin notification-relay hook (YaqinRelay.dylib): its IPA bundle id
     * matches storefront.signing.relay_hook.yaqin_bundle_ids (default uz.yaqin.app). Like MAX it is
     * signed per device (the relay ties each install to a subscription by the single profile UDID),
     * but it is cert-less, so it carries only this dylib — none of the MAX-only feature/glass dylibs.
     */
    public function isYaqinRelayHook(AppArtifact $artifact): bool
    {
        return $this->matchesRelayBundles($artifact, (array) config('storefront.signing.relay_hook.yaqin_bundle_ids', []));
    }

    /** @return array{name: string, content: string}|null */
    private function yaqinRelayDylibFor(AppArtifact $artifact): ?array
    {
        if (! $this->isYaqinRelayHook($artifact)) {
            return null;
        }
        $path = (string) config('storefront.signing.relay_hook.yaqin_path', base_path('../ios/yaqin-relay/'.self::YAQIN_RELAY_NAME));

        return $this->readRelayDylib(self::YAQIN_RELAY_NAME, $path);
    }

    /** @return array{name: string, content: string}|null */
    private function tgRelayDylibFor(AppArtifact $artifact): ?array
    {
        if (! $this->isTgRelayHook($artifact)) {
            return null;
        }
        $path = (string) config('storefront.signing.relay_hook.tg_path', base_path('../ios/tg-relay/'.self::TG_RELAY_NAME));
        $bytes = @file_get_contents($path);
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.tg_hook_missing', ['path' => $path]);

            return null;
        }

        return ['name' => self::TG_RELAY_NAME, 'content' => base64_encode($bytes)];
    }

    /** @return array{name: string, content: string}|null */
    private function glassDylibFor(AppArtifact $artifact): ?array
    {
        // MAX-only (OMUIKit tab bar); never injected into VK.
        if (! $this->isRelayHook($artifact) || $this->isVkRelayHook($artifact)) {
            return null;
        }
        $path = (string) config('storefront.signing.relay_hook.glass_path', base_path('../ios/max-glass/'.self::GLASS_NAME));
        $bytes = @file_get_contents($path);
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.glass_hook_missing', ['path' => $path]);

            return null;
        }

        return ['name' => self::GLASS_NAME, 'content' => base64_encode($bytes)];
    }

    /** @return array{name: string, content: string}|null */
    private function featuresDylibFor(AppArtifact $artifact): ?array
    {
        // MAX-only (reactions / stories feature flags); never injected into VK.
        if (! $this->isRelayHook($artifact) || $this->isVkRelayHook($artifact)) {
            return null;
        }
        $path = (string) config('storefront.signing.relay_hook.features_path', base_path('../ios/max-features/'.self::FEATURES_NAME));
        $bytes = @file_get_contents($path);
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.features_hook_missing', ['path' => $path]);

            return null;
        }

        return ['name' => self::FEATURES_NAME, 'content' => base64_encode($bytes)];
    }

    /**
     * Whether this app gets the MAX notification-relay hook (its IPA bundle id matches
     * storefront.signing.relay_hook.bundle_ids). Such apps are signed per device, not shared
     * across a team: the relay ties each install to a subscription by the single device UDID
     * in its provisioning profile, which a team-shared build could not carry.
     */
    public function isRelayHook(AppArtifact $artifact): bool
    {
        return $this->matchesRelayBundles($artifact, (array) config('storefront.signing.relay_hook.bundle_ids', []))
            || $this->isVkRelayHook($artifact);
    }

    /**
     * Whether this app gets the VK notification-relay hook (VKRelay.dylib) instead of MAX's. VK
     * uses the same per-device server-side mirror, but its session lives in the keychain (not in
     * OKMessenger frames), so it ships a different dylib and none of the MAX-only feature/glass
     * dylibs. Matched against storefront.signing.relay_hook.vk_bundle_ids.
     */
    public function isVkRelayHook(AppArtifact $artifact): bool
    {
        return $this->matchesRelayBundles($artifact, (array) config('storefront.signing.relay_hook.vk_bundle_ids', []));
    }

    /**
     * Whether this device is one of the VK test devices that gets the full notification/call relay
     * build (storefront.signing.relay_hook.vk_full_relay_udids). Every other device — and any sign
     * without a single device UDID — gets the Face-ID-only build. The UDID is normalised the same
     * way UdidHasher does (upper-cased, trimmed) so it matches the stored device value.
     */
    /** @param  array<int, string>  $udids */
    private function isListedDevice(?string $deviceUdid, array $udids): bool
    {
        if ($deviceUdid === null || $deviceUdid === '') {
            return false;
        }

        return in_array(strtoupper(trim($deviceUdid)), array_map(fn ($u) => strtoupper(trim((string) $u)), $udids), true);
    }

    private function isVkFullRelayDevice(?string $deviceUdid): bool
    {
        if ($deviceUdid === null || $deviceUdid === '') {
            return false;
        }
        if ((bool) config('storefront.signing.relay_hook.vk_relay_all', false)) {
            return true;
        }
        $full = (array) config('storefront.signing.relay_hook.vk_full_relay_udids', []);

        return in_array(strtoupper(trim($deviceUdid)), $full, true);
    }

    /** Whether this device gets VKRelay on a VK «as is + shim» build (relay_hook.vk_as_is_relay_udids). */
    private function isVkAsIsRelayDevice(?string $deviceUdid): bool
    {
        if ($deviceUdid === null || $deviceUdid === '') {
            return false;
        }
        if ((bool) config('storefront.signing.relay_hook.vk_relay_all', false)) {
            return true;
        }
        // External/instant devices need the FULL relay (its notification mirror + silent-audio keepalive)
        // because they get no APNs; our-team devices stay on the Face-ID-only build (they keep APNs).
        try {
            $hash = app(\App\Services\Devices\UdidHasher::class)->hash($deviceUdid);
            $dev = \App\Models\Device::query()->where('udid_hash', $hash)->first();
            if ($dev !== null && (string) $dev->registration_method === 'INSTANT') {
                return true;
            }
        } catch (\Throwable $e) {
            // fall through to the UDID list
        }

        return in_array(strtoupper(trim($deviceUdid)), (array) config('storefront.signing.relay_hook.vk_as_is_relay_udids', []), true);
    }

    /** @param array<int, mixed> $patterns */
    private function matchesRelayBundles(AppArtifact $artifact, array $patterns): bool
    {
        $bundle = $artifact->bundle_identifier;
        if (! is_string($bundle)) {
            return false;
        }

        return (bool) array_filter($patterns, fn ($p) => is_string($p) && $p !== '' && fnmatch($p, $bundle));
    }

    /** @return array{name: string, content: string}|null */
    private function relayDylibFor(AppArtifact $artifact, ?string $deviceUdid = null): ?array
    {
        if (! $this->isRelayHook($artifact)) {
            return null;
        }
        if ($this->isVkRelayHook($artifact)) {
            // VK: the full relay (notifications + calls) ships only to the configured test UDIDs;
            // every other device gets the Face-ID-only build (no relay/call code at all). The dylib
            // keeps the same injected name either way, so the runner handles both unchanged.
            $name = self::VK_RELAY_NAME;
            if ($this->isVkFullRelayDevice($deviceUdid)) {
                $path = (string) config('storefront.signing.relay_hook.vk_path', base_path('../ios/vk-relay/'.self::VK_RELAY_NAME));
            } else {
                $path = (string) config('storefront.signing.relay_hook.vk_faceid_path', base_path('../ios/vk-relay/VKRelay-faceid.dylib'));
            }
        } else {
            $name = self::RELAY_NAME;
            $path = (string) config('storefront.signing.relay_hook.path', base_path('../ios/max-relay/'.self::RELAY_NAME));
            // A new MAX relay build is tried on the configured test devices first; everyone else
            // keeps the released one. Same injected name, so the runner handles both unchanged.
            $testPath = (string) config('storefront.signing.relay_hook.max_test_path', '');
            if ($testPath !== '' && $this->isListedDevice($deviceUdid, (array) config('storefront.signing.relay_hook.max_test_udids', []))) {
                $path = $testPath;
            }
        }

        return $this->readRelayDylib($name, $path);
    }

    /**
     * Whether this device gets the Avito notification-relay hook (AvitoRelay.dylib, notifications
     * only, no calls). Avito stays a SHARED build on our Apple teams — those devices keep APNs, so
     * they need no relay. External (instant-certificate) devices get NO APNs at all, so they get a
     * per-device build carrying the relay, the same way VK's full relay is gated (isVkAsIsRelayDevice):
     * the relay keeps Avito alive in the background and mirrors its notifications. The test UDIDs in
     * relay_hook.avito_relay_udids still get it too (for a device on our teams to try the relay).
     * Gated here and in SigningService::sharedTeamFor so a device on our teams never re-signs.
     */
    public function isAvitoRelayHook(AppArtifact $artifact, ?string $deviceUdid): bool
    {
        if ($deviceUdid === null || $deviceUdid === '') {
            return false;
        }
        if (! $this->matchesRelayBundles($artifact, (array) config('storefront.signing.relay_hook.avito_bundle_ids', []))) {
            return false;
        }
        if (in_array(strtoupper(trim($deviceUdid)), (array) config('storefront.signing.relay_hook.avito_relay_udids', []), true)) {
            return true;
        }

        // Every external/instant device, once the feature is turned on (avito_relay_external). They
        // have no APNs; the relay is their only way to get Avito notifications.
        if (! (bool) config('storefront.signing.relay_hook.avito_relay_external', false)) {
            return false;
        }
        try {
            $hash = app(\App\Services\Devices\UdidHasher::class)->hash($deviceUdid);
            $device = \App\Models\Device::query()->where('udid_hash', $hash)->first();

            return $device !== null && (string) $device->registration_method === 'INSTANT';
        } catch (\Throwable $e) {
            return false;
        }
    }

    /** @return array{name: string, content: string}|null */
    private function avitoRelayDylibFor(AppArtifact $artifact, ?string $deviceUdid): ?array
    {
        if (! $this->isAvitoRelayHook($artifact, $deviceUdid)) {
            return null;
        }

        return $this->readRelayDylib(self::AVITO_RELAY_NAME, (string) config('storefront.signing.relay_hook.avito_path', base_path('../ios/avito-relay/'.self::AVITO_RELAY_NAME)));
    }

    /** @return array{name: string, content: string}|null */
    private function readRelayDylib(string $name, string $path): ?array
    {
        $bytes = @file_get_contents($path);
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.relay_hook_missing', ['path' => $path, 'name' => $name]);

            return null;
        }

        return ['name' => $name, 'content' => base64_encode($bytes)];
    }

    /**
     * The team ID the vendor built the app with (the prefix of its original application-identifier),
     * when it differs from the signing team. The runner re-prefixes Info.plist values that start with
     * it, so a keychain group the app reads from its own Info.plist falls under our `<TEAM>.*` access.
     */
    public function originalTeamFor(AppArtifact $artifact, string $signingTeam): ?string
    {
        if ($this->asIs($artifact) || ! (bool) config('storefront.signing.rewrite_team_prefix', true)) {
            return null;
        }
        $applicationIdentifier = $artifact->inspection['entitlements']['application-identifier'] ?? null;
        if (! is_string($applicationIdentifier) || preg_match('/^([A-Z0-9]{10})\./', $applicationIdentifier, $match) !== 1) {
            return null;
        }

        return $match[1] === $signingTeam ? null : $match[1];
    }

    /**
     * Apps signed exactly as supplied, without the shim (storefront.signing.compat_shim
     * .skip_bundle_ids), e.g. a package that already carries its own sideload fix.
     */
    public function skipped(AppArtifact $artifact): bool
    {
        $bundle = $artifact->bundle_identifier;
        if (! is_string($bundle)) {
            return false;
        }
        foreach ((array) config('storefront.signing.compat_shim.skip_bundle_ids', []) as $pattern) {
            if (is_string($pattern) && $pattern !== '' && fnmatch($pattern, $bundle)) {
                return true;
            }
        }

        return false;
    }

    /**
     * Builds published «as is» (quick publish option keep_as_is): listed by SHA-256 in
     * storefront.signing.as_is_file. They get no dylibs and no Info.plist rewrites, only the
     * re-signing itself. Keyed by build, not bundle ID, so other builds of the same app keep theirs.
     */
    public function asIs(AppArtifact $artifact): bool
    {
        return in_array(strtolower((string) $artifact->sha256), self::asIsHashes(), true)
            || $this->asIsWithShim($artifact);
    }

    /**
     * «As is» builds that still get the App-Group/keychain shim (and nothing else of ours):
     * listed by SHA-256 in storefront.signing.as_is_shim_file.
     */
    public function asIsWithShim(AppArtifact $artifact): bool
    {
        return in_array(strtolower((string) $artifact->sha256), self::hashesIn((string) config('storefront.signing.as_is_shim_file')), true);
    }

    /** @return list<string> */
    public static function asIsHashes(): array
    {
        return self::hashesIn((string) config('storefront.signing.as_is_file'));
    }

    /** @return list<string> */
    private static function hashesIn(string $file): array
    {
        if ($file === '' || ! is_file($file)) {
            return [];
        }

        return array_values(array_filter(array_map(fn ($line) => strtolower(trim($line)), file($file) ?: []), fn ($line) => preg_match('/^[a-f0-9]{64}$/', $line) === 1));
    }

    public static function markAsIs(string $sha256): void
    {
        $file = (string) config('storefront.signing.as_is_file');
        if (! in_array(strtolower($sha256), self::asIsHashes(), true)) {
            file_put_contents($file, strtolower($sha256).PHP_EOL, FILE_APPEND | LOCK_EX);
        }
    }

    /**
     * Whether the compat shim must also be injected into the app's extensions (zsign -P). The App-Group
     * remap has to run in every process that opens the shared container, or the app and its extensions
     * land in different containers and never share: a VPN's packet-tunnel reads the config the app wrote,
     * and VK hands voice/photo/video/music attachments between the app and its Share/Broadcast extensions
     * through `group.com.vk.*`. So this is true when the plain shim is injected AND an extension shares an
     * App Group. The only other dylibs allowed alongside it are relays that no-op in an extension
     * (VKRelay, AvitoRelay and TGRelay return early when the bundle is an .appex); the MAX/VTB hooks
     * do not guard themselves yet, so an app carrying one of them is still kept out of its extensions.
     */
    public function injectsIntoExtensions(AppArtifact $artifact, bool $clone = false): bool
    {
        if ($clone) {
            // The shim also pins the keychain of the clone's extensions to the clone's group, so it runs
            // in every extension, whatever else the clone carries (cloneDylibsFor throws without a shim).
            $this->cloneDylibsFor($artifact);

            return collect($artifact->inspection['nested_bundles'] ?? [])->contains(fn ($nested) => ($nested['type'] ?? null) === 'extension');
        }
        $names = array_column($this->dylibsFor($artifact, clone: $clone), 'name');
        // The shim must reach the extensions so their App-Group lookups are mapped the same way the
        // main app's are. The listed relay dylibs ride on the main binary only and no-op in an
        // extension (so zsign -P injecting them there is harmless), so they do not disqualify it.
        if (! in_array(self::NAME, $names, true)
            || array_diff($names, [self::NAME, self::VK_RELAY_NAME, self::AVITO_RELAY_NAME, self::TG_RELAY_NAME]) !== []) {
            return false;
        }
        foreach ($artifact->inspection['nested_bundles'] ?? [] as $nested) {
            if (($nested['type'] ?? null) === 'extension'
                && array_key_exists('com.apple.security.application-groups', (array) ($nested['entitlements'] ?? []))) {
                return true;
            }
        }

        return false;
    }

    /** An app sharing through an App Group or a keychain group loses it on re-sign. */
    public function needsShim(AppArtifact $artifact): bool
    {
        $entitlements = $artifact->inspection['entitlements'] ?? null;
        if (! is_array($entitlements)) {
            return false;
        }

        return array_key_exists('com.apple.security.application-groups', $entitlements)
            || array_key_exists('keychain-access-groups', $entitlements);
    }

    /**
     * The IPA's own bundle ID, when the app must keep seeing it (KeptBundleIds) and signing
     * gives it another one. The runner records it in Info.plist and the shim answers the
     * app's bundle-ID lookups with it. A clone (its `.cN` ID is never shown to a vendor) gets the vendor ID
     * whenever the original sees it: signed under it, or kept.
     */
    public function originalBundleFor(AppArtifact $artifact, ?AppClone $clone = null): ?string
    {
        $original = $artifact->bundle_identifier;
        if (! $this->enabled() || ! is_string($original)) {
            return null;
        }
        $kept = app(KeptBundleIds::class)->matches($original);
        if ($clone !== null) {
            // A clone always carries the shim, so it can always answer. What a vendor server saw from the
            // original it must see from the clone: the vendor's ID when the original is signed under it
            // (nothing else would be told) or already gets it as a kept ID; never the clone's `.cN` ID.
            return $original === $artifact->signingBundleIdentifier() || $kept ? $original : null;
        }
        // A plain «as is» build carries nothing of ours, so nothing could answer the lookups; an
        // «as is + shim» build has the shim, so a listed one can still see its vendor bundle ID.
        $untouched = $this->asIs($artifact) && ! $this->asIsWithShim($artifact);
        if ($untouched || $original === $artifact->signingBundleIdentifier()) {
            return null;
        }

        return $kept ? $original : null;
    }

    private function encoded(): ?string
    {
        if ($this->encoded !== null) {
            return $this->encoded;
        }
        $bytes = @file_get_contents($this->path());
        if ($bytes === false || $bytes === '') {
            Log::warning('signing.compat_shim_missing', ['path' => $this->path()]);

            return null;
        }

        return $this->encoded = base64_encode($bytes);
    }

    private function path(): string
    {
        return (string) config('storefront.signing.compat_shim.path', base_path('../ios/compat-shim/'.self::NAME));
    }
}
