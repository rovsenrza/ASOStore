<?php

return [

    /*
    | Visible product brand (PRODUCT.md).
    */
    'brand' => env('APP_NAME', 'Ru App Store'),

    /*
    | API version reported by /api/v1/health.
    */
    'api_version' => '1.0.0-dev',

    /*
    | Key for the UDID blind index (HMAC-SHA256). Kept separate from APP_KEY so
    | rotating the encryption key does not break uniqueness lookups.
    */
    'udid_hmac_key' => env('STOREFRONT_UDID_HMAC_KEY'),

    /*
    | Create MySQL triggers that make audit_logs append-only and protect the
    | immutable columns of app_artifacts. Disable only on hosts that forbid
    | triggers, and then apply the fallback in IMPLEMENTATION_PLAN §5.3.
    */
    'db_immutability_triggers' => (bool) env('STOREFRONT_DB_IMMUTABILITY_TRIGGERS', true),

    /*
    | Password for the seeded admin account (AdminUserSeeder). A random one is
    | generated and printed when empty.
    */
    'seed_admin_password' => env('SEED_ADMIN_PASSWORD'),

    'scheduled_queue_worker' => (bool) env('STOREFRONT_SCHEDULED_QUEUE_WORKER', true),

    'security' => [
        'csp_report_only' => (bool) env('STOREFRONT_CSP_REPORT_ONLY', false),
        'hsts_max_age' => (int) env('STOREFRONT_HSTS_MAX_AGE', 31536000),
    ],

    'auth' => [
        // Native app tokens (IMPLEMENTATION_PLAN D3).
        'access_token_minutes' => 15,
        'refresh_token_days' => 30,
        // Time allowed between the password and TOTP steps of staff sign-in.
        'admin_totp_pending_minutes' => 5,
    ],

    'activation' => [
        'max_batch' => 500,
    ],

    'apple' => [
        // disabled (no account yet) | fake (local development) | appstoreconnect
        'driver' => env('STOREFRONT_APPLE_DRIVER', 'disabled'),
        'api_base_url' => env('STOREFRONT_APPLE_API_URL', 'https://api.appstoreconnect.apple.com/v1'),
        // How long the fake driver keeps a new device PROCESSING, to exercise the pending UI.
        'fake_processing_seconds' => (int) env('STOREFRONT_APPLE_FAKE_PROCESSING_SECONDS', 20),
        // Apple's limit per product family per membership year (FULL_PLAN §1.3).
        'device_limit_per_family' => (int) env('STOREFRONT_APPLE_DEVICE_LIMIT', 100),
        // A new or recently renewed membership has Apple enable only its first 10 iOS devices at
        // registration; the rest wait 24–72 hours (developer.apple.com/help/account/reference/device-registration-updates).
        // Shown on the admin teams card (ready vs. waiting); routing always picks the least-loaded team.
        'instant_device_limit' => (int) env('STOREFRONT_APPLE_INSTANT_DEVICE_LIMIT', 10),
        // Ruby with fastlane, for App Groups through the developer portal (AppGroupProvisioner).
        'portal_ruby' => env('STOREFRONT_APPLE_PORTAL_RUBY', 'ruby'),
    ],

    'devices' => [
        // iPhones one account may hold, each paid for on its own (decided 2026-11-13), pending ones included.
        'max_per_account' => (int) env('STOREFRONT_MAX_DEVICES_PER_ACCOUNT', 5),
    ],

    'enrollment' => [
        // Time between the profile download and Install in Settings; users on slow
        // networks took 14 minutes, so 15 left no margin.
        'challenge_minutes' => 60,
        // Reverse-DNS identifier of the enrollment profile; placeholder until the bundle ID prefix is chosen (P0-04).
        'profile_identifier' => env('STOREFRONT_PROFILE_IDENTIFIER', 'invalid.storefront.enrollment'),
        // Sign the .mobileconfig with the site's TLS certificate so iOS shows it as verified (PEM paths).
        'signing_certificate' => env('STOREFRONT_PROFILE_SIGNING_CERT'),
        'signing_key' => env('STOREFRONT_PROFILE_SIGNING_KEY'),
        'signing_chain' => env('STOREFRONT_PROFILE_SIGNING_CHAIN'),
        // PEM file with Apple's device CA chain. When set, enrollment answers must be
        // signed by a genuine Apple device; otherwise only the signature itself is checked.
        'device_ca_file' => env('STOREFRONT_ENROLLMENT_DEVICE_CA'),
    ],

    // Chunked IPA uploads (admin, quick publish, customer imports). Clients use the size each session
    // reports, so this only affects new sessions. 2 MB: customers upload at ~0.3-0.8 MB/s over VPNs
    // that drop and change IP mid-upload, and iOS stops a backgrounded app after ~30 s; an 8 MB chunk
    // often never got through, a 2 MB one finishes in a few seconds and a drop costs little.
    'uploads' => [
        'chunk_bytes' => (int) env('STOREFRONT_UPLOAD_CHUNK_BYTES', 2 * 1024 * 1024),
        // A customer import bigger than this is assembled by a queued job instead of inside the request
        // (the app waits 30 seconds for `complete`; a multi-gigabyte IPA takes minutes).
        'background_assembly_bytes' => (int) env('STOREFRONT_UPLOAD_BACKGROUND_ASSEMBLY_BYTES', 100 * 1024 * 1024),
        // Lifetime of a customer import's upload_token (never past the session's own expires_at).
        'token_ttl_minutes' => (int) env('STOREFRONT_UPLOAD_TOKEN_TTL_MINUTES', 1440),
    ],

    // Customer self-import of IPAs (from Files or a link). Signed on the Apple certificate for one
    // device, so imports are capped per customer to protect the cert.
    'imports' => [
        'daily_limit' => (int) env('STOREFRONT_IMPORT_DAILY_LIMIT', 15),
        'total_limit' => (int) env('STOREFRONT_IMPORT_TOTAL_LIMIT', 30),
        // Customers without an active subscription: at most this many imports at once and this
        // many bytes in total (registration needs no verification, so free accounts are cheap).
        'unpaid_max_active' => (int) env('STOREFRONT_IMPORT_UNPAID_MAX_ACTIVE', 3),
        'unpaid_max_bytes' => (int) env('STOREFRONT_IMPORT_UNPAID_MAX_BYTES', 2 * 1024 ** 3),
    ],

    // Sign-up caps on top of the per-IP 10/hour (AppServiceProvider auth-register limiter).
    'registration' => [
        'per_subnet_hourly' => (int) env('STOREFRONT_REGISTER_PER_SUBNET_HOURLY', 30),
        'global_hourly' => (int) env('STOREFRONT_REGISTER_GLOBAL_HOURLY', 300),
    ],

    'claims' => [
        'ttl_minutes' => 10,
        // The code embedded in the storefront build lives longer, to cover download and install
        // before the customer first opens the app.
        'bootstrap_ttl_minutes' => (int) env('STOREFRONT_BOOTSTRAP_TTL_MINUTES', 60),
        'url_scheme' => 'storefront',
    ],

    'clones' => [
        // Per-device app clones (own bundle ID, name, icon). Off until the feature is proven on real
        // devices; `devices` lists the device public IDs that may use it while it is off.
        'enabled' => (bool) env('STOREFRONT_CLONES_ENABLED', false),
        'devices' => array_values(array_filter(array_map('trim', explode(',', (string) env('STOREFRONT_CLONES_DEVICES', ''))))),
    ],

    'catalog' => [
        // Stored media sizes (px). Icons and banners are small WebP files; screenshots are JPEG.
        // An icon shows at up to about 110 pt (330 px at 3x), a banner at one phone width.
        'icon_size' => 384,
        'icon_quality' => 88,
        'banner_max_width' => 1280,
        'banner_quality' => 80,
        'screenshot_max_width' => 1290,
        'screenshot_max_count' => 10,
        'per_page_default' => 20,
        'per_page_max' => 50,
        // Apps per feed list; «Показать все» on a list opens exactly these.
        'feed_section_limit' => 30,
        // The category shown as its own «Русские приложения» list on Home and the Apps tab.
        'feed_russian_category' => env('STOREFRONT_FEED_RUSSIAN_CATEGORY', 'russkie-prilozheniya'),
    ],

    /*
    | A customer whose device registration takes longer than `threshold_minutes` (Apple holds new
    | memberships' devices back, or no team has a free slot) gets the time they waited added to
    | their subscription, plus `gift_days` of free time. Run by subscriptions:compensate-delays.
    */
    'delay_compensation' => [
        'enabled' => (bool) env('STOREFRONT_DELAY_COMPENSATION_ENABLED', true),
        'threshold_minutes' => (int) env('STOREFRONT_DELAY_COMPENSATION_THRESHOLD_MINUTES', 30),
        'gift_days' => (int) env('STOREFRONT_DELAY_COMPENSATION_GIFT_DAYS', 3),
    ],

    // Telegram message to the admins when Apple finally enables a device that waited this long
    // (the normal 24–72 h wait stays quiet). 0 turns it off.
    'long_wait_alert_days' => (float) env('STOREFRONT_LONG_WAIT_ALERT_DAYS', 4),

    'artifacts' => [
        'file_cache_enabled' => (bool) env('STOREFRONT_ARTIFACT_CACHE_ENABLED', true),
        'file_cache_path' => storage_path('app/private/artifact-cache'),
        'file_cache_max_bytes' => (int) env('STOREFRONT_ARTIFACT_CACHE_MAX_BYTES', 8 * 1024 ** 3),
        'file_cache_ttl_seconds' => (int) env('STOREFRONT_ARTIFACT_CACHE_TTL_SECONDS', 86400),
        // Source types that may be published (FULL_PLAN §5.1). Narrow this to match the
        // P0-01 distribution-channel determination, e.g. "OWN_BUILD" for the pilot.
        'publishable_source_types' => array_values(array_filter(explode(',', (string) env(
            'STOREFRONT_PUBLISHABLE_SOURCE_TYPES',
            'OWN_BUILD,PARTNER_BUILD,OPEN_SOURCE_BUILD,ALTERNATIVE_MARKETPLACE_PACKAGE,USER_IMPORT,CUSTOMER_PROVIDED',
        )))),
        // Require an approved team_app_eligibilities row for the bundle ID before an
        // artifact can pass COMPATIBILITY_CHECK or be signed (IMPLEMENTATION_PLAN P7-BE-03).
        'require_team_eligibility' => (bool) env('STOREFRONT_REQUIRE_TEAM_ELIGIBILITY', true),
        // Signing bundle IDs under this prefix are ours: a listing that carries one is
        // approved for the primary team automatically (TeamEligibilityGranter).
        'own_bundle_prefix' => env('STOREFRONT_OWN_BUNDLE_PREFIX', 'com.ruappstore.'),
        // When true, the uploader of an artifact cannot approve it (four-eyes review).
        'independent_review' => (bool) env('STOREFRONT_INDEPENDENT_REVIEW', false),
        // Provenance review checklist (P0-02). Every item must be confirmed to approve;
        // bump the version whenever the wording the reviewer sees changes.
        'review_checklist_version' => '2026-09-v1',
        'review_checklist' => ['source_verified', 'distribution_rights_confirmed', 'inspection_report_reviewed'],
        'document_max_kilobytes' => 20 * 1024,
        'document_mimes' => ['pdf', 'png', 'jpg', 'jpeg', 'txt'],
    ],

    // One-step admin publishing (admin «Быстрая публикация»): an uploaded IPA is inspected, cleaned of
    // injected libraries, matched to (or turned into) a catalog listing, approved and published.
    // It uses the normal review service, so STOREFRONT_INDEPENDENT_REVIEW still makes it stop and wait.
    'quick_publish' => [
        'enabled' => (bool) env('STOREFRONT_QUICK_PUBLISH_ENABLED', true),
        'declaration_version' => '2026-10-quick-publish-v1',
        // Name, developer, category and icon from Apple's public lookup for a new listing.
        'lookup_enabled' => (bool) env('STOREFRONT_QUICK_PUBLISH_LOOKUP', true),
        'lookup_country' => env('STOREFRONT_QUICK_PUBLISH_LOOKUP_COUNTRY', 'ru'),
        'lookup_timeout' => (int) env('STOREFRONT_QUICK_PUBLISH_LOOKUP_TIMEOUT', 8),
        'max_bytes' => 5 * 1024 ** 3,
    ],

    'signing' => [
        // SHA-256 list of builds published «as is»: re-signed only (CompatShim::asIs).
        'as_is_file' => env('STOREFRONT_SIGNING_AS_IS_FILE', storage_path('app/private/signing-as-is.txt')),
        // SHA-256 list of «as is» builds that still get the App-Group/keychain shim (CompatShim::asIsWithShim).
        'as_is_shim_file' => env('STOREFRONT_SIGNING_AS_IS_SHIM_FILE', storage_path('app/private/signing-as-is-shim.txt')),
        // Re-prefix Info.plist values built from the vendor's team ID (e.g. a KeychainAccessGroup the app
        // uses as-is) with the signing team's, so they fall under its `<TEAM>.*` keychain access.
        'rewrite_team_prefix' => (bool) env('STOREFRONT_SIGNING_REWRITE_TEAM_PREFIX', true),
        // One build per app and Apple team, signed with a profile listing all of the team's eligible
        // devices, serves each of them: a later install of the same app starts at once. Every such IPA
        // lists the team's device UDIDs. Off: each device gets its own build (the storefront app always does).
        'shared_builds' => (bool) env('STOREFRONT_SIGNING_SHARED_BUILDS', true),
        // Delta builds (docs/adr/DELTA_BUILDS.md): a shared build of an app at least `min_bytes` big stores only
        // the entries re-signing changed; the IPA is composed from them and the original when it is delivered.
        'delta_builds' => [
            'enabled' => (bool) env('STOREFRONT_SIGNING_DELTA_BUILDS', false),
            'min_bytes' => (int) env('STOREFRONT_SIGNING_DELTA_MIN_BYTES', 64 * 1024 * 1024),
            // Delta v3 (docs/adr/DELTA_V3.md, pack `delta-v2`: shared core + team patch). Needs `enabled` too.
            // With it on every shared build of a catalog app is offered delta, whatever its size.
            'v2' => (bool) env('STOREFRONT_SIGNING_DELTA_V2', false),
            // BuildWarmup::forTeams with v2 on: at most this many new team builds per run (all apps × all teams).
            'v2_presign_per_run' => (int) env('STOREFRONT_SIGNING_DELTA_V2_PRESIGN_PER_RUN', 200),
            // Scheduled `signing:migrate-delta-v2`, every 10 minutes: at most this many new team builds per run. 0 = off.
            'v2_migrate_per_run' => (int) env('STOREFRONT_SIGNING_DELTA_V2_MIGRATE_PER_RUN', 0),
        ],
        // How many jobs a runner may have running when it takes a speculative (pre-signing) one; a customer's
        // install is never held back by this. 1 keeps pre-signing strictly to an idle runner.
        'speculative_concurrency' => (int) env('STOREFRONT_SIGNING_SPECULATIVE_CONCURRENCY', 1),
        'warmup_enabled' => (bool) env('STOREFRONT_SIGNING_WARMUP_ENABLED', true),
        // Popularity is measured from actual install requests over the last 30 days.
        'warmup_popular_limit' => (int) env('STOREFRONT_SIGNING_WARMUP_POPULAR_LIMIT', 3),
        // Shared builds: this many of the most installed apps are kept signed for each team's current
        // devices (BuildWarmup::forTeams, every 15 minutes, on idle runners). 0 turns it off.
        'team_presign_limit' => (int) env('STOREFRONT_SIGNING_TEAM_PRESIGN_LIMIT', 10),

        // Launch-compatibility shim injected into re-signed apps that share through an
        // App Group or keychain group (ios/compat-shim). Without it such apps quit on
        // launch because the vendor's original groups are not ours after re-signing.
        // The MAX notification-relay hook (ios/max-relay/MAXRelay.dylib) is injected into the
        // listed apps at signing: it registers the session with the server-side mirror.
        'relay_hook' => [
            'path' => env('STOREFRONT_RELAY_HOOK_PATH', base_path('../ios/max-relay/MAXRelay.dylib')),
            'bundle_ids' => array_filter(explode(',', (string) env('STOREFRONT_RELAY_HOOK_BUNDLE_IDS', 'ru.oneme.app'))),
            // Forces on MAX's native reactions / stories, which are gated behind server feature flags.
            'features_path' => env('STOREFRONT_RELAY_FEATURES_PATH', base_path('../ios/max-features/MAXFeatures.dylib')),
            // A candidate MAXRelay.dylib tried on these devices before it replaces `path` for everyone.
            // Empty path = no test build in flight.
            'max_test_path' => env('STOREFRONT_MAX_RELAY_TEST_PATH', ''),
            'max_test_udids' => array_values(array_filter(array_map(
                fn ($u) => strtoupper(trim($u)),
                explode(',', (string) env('STOREFRONT_MAX_RELAY_TEST_UDIDS', ''))
            ))),
            // VK (ВКонтакте) clients use the same per-device mirror but ship VKRelay.dylib instead of
            // the MAX dylib set (no features/glass): their session lives in the keychain, not frames.
            'vk_path' => env('STOREFRONT_VK_RELAY_HOOK_PATH', base_path('../ios/vk-relay/VKRelay.dylib')),
            'vk_bundle_ids' => array_filter(explode(',', (string) env('STOREFRONT_VK_RELAY_HOOK_BUNDLE_IDS', 'com.vk.vkclient,com.vk.vkclient1'))),
            // VK is not in full production, so the notification/call relay ships to the test devices
            // ONLY. Everyone else gets VKRelay-faceid.dylib: the launch-crash and Face-ID-loop fixes
            // with none of the relay/call code compiled in (-DVK_FACEID_ONLY). Routed by device UDID
            // at signing; the two full-relay UDIDs match the relay's own TEST_ONLY_UDIDS allowlist.
            'vk_faceid_path' => env('STOREFRONT_VK_RELAY_FACEID_PATH', base_path('../ios/vk-relay/VKRelay-faceid.dylib')),
            'vk_full_relay_udids' => array_values(array_filter(array_map(
                fn ($u) => strtoupper(trim($u)),
                explode(',', (string) env('STOREFRONT_VK_FULL_RELAY_UDIDS', '00008140-00145D163C69801C,00008130-00125D492130001C'))
            ))),
            // VK «as is + shim» builds carry only the shim, except on these devices, which also get the
            // full VKRelay.dylib (its relay plus the Face-ID fix). Default: rovsen.rzayev.2009@gmail.com.
            'vk_relay_all' => (bool) env('STOREFRONT_VK_RELAY_ALL', false),
            'vk_as_is_relay_udids' => array_values(array_filter(array_map(
                fn ($u) => strtoupper(trim($u)),
                explode(',', (string) env('STOREFRONT_VK_AS_IS_RELAY_UDIDS', '00008140-00145D163C69801C'))
            ))),
            // Avito (listing 67, masked runtime bundle ru.patrolkit): AvitoRelay.dylib captures the
            // user's Avito session + APNs token for the server-side notification mirror (notifications
            // only, no calls). NOT in production: Avito stays a normal shared build for everyone, and
            // ONLY the UDIDs in avito_relay_udids get a per-device build that carries the dylib — so a
            // one-device test never re-signs every Avito install. Default UDID = dmitriy@mail.ru.
            'avito_path' => env('STOREFRONT_AVITO_RELAY_HOOK_PATH', base_path('../ios/avito-relay/AvitoRelay.dylib')),
            'avito_bundle_ids' => array_filter(explode(',', (string) env('STOREFRONT_AVITO_RELAY_HOOK_BUNDLE_IDS', 'ru.patrolkit'))),
            'avito_relay_udids' => array_values(array_filter(array_map(
                fn ($u) => strtoupper(trim($u)),
                explode(',', (string) env('STOREFRONT_AVITO_RELAY_UDIDS', '00008130-00125D492130001C'))
            ))),
            // Turn the Avito relay on for EVERY external/instant-certificate device (they have no APNs,
            // so the relay is their only way to get Avito notifications). Off = test UDIDs only.
            'avito_relay_external' => (bool) env('STOREFRONT_AVITO_RELAY_EXTERNAL', false),

            // Telegram (ph.telegra.Telegraph): TGRelay.dylib forces every MTProto connection through
            // our fake-TLS MTProxy (mtg on www.ruappstore.com:443) so the app works on Russian
            // internet without a VPN, no setting to touch. Same dylib for every device/subscription.
            'tg_path' => env('STOREFRONT_TG_RELAY_HOOK_PATH', base_path('../ios/tg-relay/TGRelay.dylib')),
            'tg_bundle_ids' => array_filter(explode(',', (string) env('STOREFRONT_TG_RELAY_HOOK_BUNDLE_IDS', 'ph.telegra.Telegraph'))),

            // Yaqin (MAX white-label, uz.yaqin.app): its own relay hook. Cert-less — the dylib keeps
            // the app alive in the background and polls /pending, raising local notifications, so no
            // APNs push certificate is needed. Signed per device like MAX.
            'yaqin_path' => env('STOREFRONT_YAQIN_RELAY_HOOK_PATH', base_path('../ios/yaqin-relay/YaqinRelay.dylib')),
            'yaqin_bundle_ids' => array_filter(explode(',', (string) env('STOREFRONT_YAQIN_RELAY_HOOK_BUNDLE_IDS', 'uz.yaqin.app'))),
        ],

        // appbankRU "deceptium" masks (ВТБ Онлайн New/Old): the real bank UI is hidden behind an
        // "Altai" cover until a GET to open-api.deceptium.ru answers 200, which it only does for the
        // app's original vendor bundle id. Re-signing changes that id, so the gate 403s and the cover
        // sticks. VTBUnmask.dylib (ios/vtb-unmask) rewrites the BundleId header back to the original on
        // *.deceptium.ru requests. Each listed id IS the original vendor id (it also names its variant
        // dylib VTBUnmask-<id>.dylib). Add a new mask here after building its variant (make -C
        // ios/vtb-unmask, with the id added to the Makefile VARIANTS list).
        'ae_antibot' => [
            'dir' => env('STOREFRONT_AE_ANTIBOT_DIR', base_path('../ios/ae-antibot')),
            'bundle_ids' => array_values(array_filter(array_map('trim', explode(',', (string) env('STOREFRONT_AE_ANTIBOT_BUNDLE_IDS', ''))))),
        ],

        'deceptium_unmask' => [
            'dir' => env('STOREFRONT_DECEPTIUM_UNMASK_DIR', base_path('../ios/vtb-unmask')),
            'bundle_ids' => array_values(array_filter(array_map('trim', explode(',', (string) env(
                'STOREFRONT_DECEPTIUM_UNMASK_BUNDLE_IDS',
                'com.matila.EventPulse,com.sm.FlowTime'
            ))))),
        ],

        // Diyorde-style sideload / integrity bypass: some apps (bank / gov) enforce a native
        // sideload / integrity / App-Attest gate that fails after re-signing — the app installs and
        // launches, but login or a feature is blocked because the vendor's RASP sees the re-sign.
        // Diyorde defeats this WITHOUT patching app code by injecting four generic bypass dylibs
        // (ios/sideload-bypass) and keeping the real bundle id. We inject the same four for the
        // listed vendor bundle ids; such an app gets these INSTEAD of RuStoreCompat (their own
        // keychain/app-group fixers stand in for the shim). Proven on Амина (ru.mos.amina.app);
        // extended per app here. Match is against the artifact's original vendor bundle id.
        'sideload_bypass' => [
            'dir' => env('STOREFRONT_SIDELOAD_BYPASS_DIR', base_path('../ios/sideload-bypass')),
            'bundle_ids' => array_values(array_filter(array_map('trim', explode(',', (string) env(
                'STOREFRONT_SIDELOAD_BYPASS_BUNDLE_IDS',
                'ru.halvacard'
            ))))),
        ],

        'compat_shim' => [
            'enabled' => (bool) env('STOREFRONT_SIGNING_COMPAT_SHIM', true),
            'path' => env('STOREFRONT_SIGNING_COMPAT_SHIM_PATH', base_path('../ios/compat-shim/RuStoreCompat.dylib')),
            // Apps (by the IPA's own bundle ID, `*` wildcards) whose servers check who is calling,
            // e.g. Yandex sign-in, which sends no SMS to an unknown app. They keep seeing their
            // original bundle ID inside the app (the shim answers with it); comma-separated.
            'keep_bundle_ids' => array_values(array_filter(array_map('trim', explode(',', (string) env('STOREFRONT_SIGNING_KEEP_BUNDLE_IDS', ''))))),
            // More of the same, one per line, managed by tools (catalog:device-test keep) instead of .env.
            'keep_bundle_ids_file' => env('STOREFRONT_SIGNING_KEEP_BUNDLE_IDS_FILE', storage_path('app/private/signing-keep-bundle-ids.txt')),
            // Apps (same matching) signed exactly as supplied, with no shim; comma-separated.
            'skip_bundle_ids' => array_values(array_filter(array_map('trim', explode(',', (string) env('STOREFRONT_SIGNING_COMPAT_SHIM_SKIP', ''))))),
        ],
    ],

    /*
    | A signed build is a per-device delivery copy of a published IPA: it can always be
    | signed again from the original. StorageJanitor removes idle ones so object storage
    | and the local disk do not fill up as devices × apps grow.
    */
    // Cold originals (ColdStorage): IPAs idle for `days` live only in the object bucket and come back on demand.
    'cold_storage' => [
        'enabled' => (bool) env('ARTIFACTS_COLD_ENABLED', false),
        'days' => (int) env('ARTIFACTS_COLD_DAYS', 14),
    ],

    'build_storage' => [
        // Kill switch for the scheduled run; `artisan storage:janitor --dry-run` works either way.
        'janitor_enabled' => (bool) env('STOREFRONT_STORAGE_JANITOR_ENABLED', true),
        // Hard ceiling for all signed builds together; the least recently used go first.
        'budget_bytes' => (int) ((float) env('STOREFRONT_SIGNED_BUILD_BUDGET_GB', 30) * 1024 ** 3),
        // Idle time before removal: prepared ahead and never asked for / installed / waiting for the tap.
        'warm_idle_hours' => (int) env('STOREFRONT_WARM_BUILD_IDLE_HOURS', 12),
        'delivered_idle_hours' => (int) env('STOREFRONT_DELIVERED_BUILD_IDLE_HOURS', 24),
        'ready_idle_hours' => (int) env('STOREFRONT_READY_BUILD_IDLE_HOURS', 72),
        // A build used this recently is never removed, not even over budget (a download may be running).
        'in_use_minutes' => 30,
        // Speculative builds stop above this share of the budget, or past this many per device.
        'warmup_budget_ratio' => 0.7,
        'warm_builds_per_device' => (int) env('STOREFRONT_WARM_BUILDS_PER_DEVICE', 5),
        // Shared team builds: unused (warm) ones a team may hold, and how long an installed one is
        // kept idle (it serves every device of the team, so it is worth more than a per-device one).
        'warm_builds_per_team' => (int) env('STOREFRONT_WARM_BUILDS_PER_TEAM', 40),
        'shared_idle_hours' => (int) env('STOREFRONT_SHARED_BUILD_IDLE_HOURS', 168),
        // Originals of superseded versions go after this many days; a re-upload simply creates a new temporary copy.
        'superseded_original_days' => (int) env('STOREFRONT_SUPERSEDED_ORIGINAL_DAYS', 1),
        // Local caches and speculative builds stop below this share of free disk space.
        'min_free_disk_ratio' => (float) env('STOREFRONT_MIN_FREE_DISK_RATIO', 0.15),
        // Private temporary copies of IPAs; anything older than the stale age was left by a killed worker.
        'temp_path' => storage_path('app/private/tmp'),
        'temp_stale_hours' => 6,
    ],

    /*
    | catalog:clean-batch: which injected modules the unattended batch removes. A module goes
    | only when the analysis marks it removable, its file name matches `remove` and not `keep`.
    | `runtime` (a bundled Substrate) goes only when nothing else that could use it stays.
    | Names are fnmatch patterns, case-insensitive.
    */
    'catalog_clean' => [
        // Mod menus, cheat libraries and their sign-in/licence pop-ups: everything injected except `keep`.
        'remove' => ['*'],
        // Sideload fixes the game itself may need (checked on a device), and Roblox's Delta runtime.
        // SatellaJailed is NOT a sideload fix: reverse engineering (2026-10-27) showed it is a
        // CydiaSubstrate cheat loader (KineMasterCheat, hooks every loaded image), a crash cause on
        // signed non-jailbroken builds and it pins the hook runtime in place. Where an app genuinely
        // links it, it stays removable=false (symbols referenced) and is kept anyway; where it is
        // injected (unused) it must go, so it is no longer whitelisted.
        'keep' => ['masterSideloadFix*', 'dark.dylib', 'Sideloadbypass*', 'FixCrash*', 'Fixipa*', 'libgloop*'],
        'runtime' => ['libsubstrate*'],
    ],

    /*
    | tools/ipa-cleaner: finds modules injected into supplied IPAs (promotional pop-ups,
    | channel gates, tweaks) during inspection, and makes cleaned copies on request.
    */
    'ipa_cleaner' => [
        'enabled' => (bool) env('STOREFRONT_IPA_CLEANER_ENABLED', true),
        'python' => env('STOREFRONT_IPA_CLEANER_PYTHON', 'python3'),
        'script' => env('STOREFRONT_IPA_CLEANER_SCRIPT', base_path('../tools/ipa-cleaner/ipa_clean.py')),
        'timeout' => (int) env('STOREFRONT_IPA_CLEANER_TIMEOUT', 900),
    ],

    // Defaults until the retention decision (IMPLEMENTATION_PLAN §10 Q8).
    'retention' => [
        'upload_session_hours' => (int) env('STOREFRONT_RETENTION_UPLOAD_HOURS', 24),
        'rejected_artifact_days' => (int) env('STOREFRONT_RETENTION_REJECTED_ARTIFACT_DAYS', 1),
        // Signed builds that can no longer be installed lose their file within the hour
        // (StorageJanitor); this is the fallback for a build it could not reach.
        'signed_build_days' => (int) env('STOREFRONT_RETENTION_SIGNED_BUILD_DAYS', 30),
        'installation_event_days' => (int) env('STOREFRONT_RETENTION_INSTALLATION_EVENT_DAYS', 365),
    ],

    // Alert thresholds (FULL_PLAN §14, IMPLEMENTATION_PLAN P8-OPS-02).
    'alerts' => [
        // Launch crash/quit reports are always stored (php artisan apps:launch-reports); a Telegram
        // DM to the bot admins per app/kind/hour was too noisy, so it is off unless turned on here.
        'launch_reports_telegram' => (bool) env('STOREFRONT_LAUNCH_ALERTS_TELEGRAM', false),
        'quota_remaining_ratio' => 0.1,
        'signing_failures_per_hour' => 3,
        'queue_backlog' => (int) env('STOREFRONT_ALERT_QUEUE_BACKLOG', 50),
        'storage_free_ratio' => 0.1,
        'downloads_per_user_per_hour' => 30,
        'enrollments_per_ip_per_hour' => 10,
        'runner_offline_minutes' => 5,
        // Off on prod since 2026-11-01: backups were removed, the hourly alert was noise.
        'backup_enabled' => (bool) env('STOREFRONT_ALERT_BACKUP', true),
        'backup_max_age_hours' => 26,
        // Where scripts/backup.sh writes its result (storage/app/backup-status.json).
        'backup_status_file' => env('STOREFRONT_BACKUP_STATUS_FILE', storage_path('app/backup-status.json')),
    ],

    // IPA inspection limits (IMPLEMENTATION_PLAN §5.7). Archives are untrusted.
    'inspection' => [
        'max_entries' => (int) env('STOREFRONT_IPA_MAX_ENTRIES', 100000),
        'max_uncompressed_bytes' => (int) env('STOREFRONT_IPA_MAX_UNCOMPRESSED_BYTES', 16 * 1024 ** 3),
        // Zip-bomb guard: entries (and the archive) above ratio_min_bytes may not expand more than this.
        'max_compression_ratio' => (int) env('STOREFRONT_IPA_MAX_COMPRESSION_RATIO', 200),
        'ratio_min_bytes' => 16 * 1024 ** 2,
        'max_binary_bytes' => (int) env('STOREFRONT_IPA_MAX_BINARY_BYTES', 2 * 1024 ** 3),
        'max_plist_bytes' => 4 * 1024 ** 2,
        // Absolute path to clamdscan; without it scans are reported as SCAN_UNAVAILABLE.
        'clamdscan_path' => env('STOREFRONT_CLAMDSCAN_PATH'),
        'clamdscan_timeout' => 900,
    ],

    // MAX notification relay / server-side session mirror (ios/max-relay). The relay calls back
    // here to check whether a device's subscription is still valid before mirroring/pushing.
    'mx_relay' => [
        // Shared secret the relay sends in X-MX-Relay-Secret; when empty the entitlement
        // endpoint is disabled (returns 404) so it is never open without a secret set.
        'secret' => env('STOREFRONT_MX_RELAY_SECRET'),
    ],

];
