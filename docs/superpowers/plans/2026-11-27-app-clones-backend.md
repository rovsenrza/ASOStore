# App clones (backend, runner, shim) implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A subscriber can create unlimited per-device clones of an installed app (own bundle ID, name, icon, separate keychain) that install and work exactly like the original.

**Architecture:**
- A clone is an `app_clones` row. It changes only the signing bundle ID (`<signing id>.c<number>`), the display name and the icon.
- Everything else reuses the existing path:
  - `ProfileProvisioner::makeProfiles` creates an explicit App ID and the original's capabilities for the clone ID on our own teams. The reseller wildcard is used on instant teams.
  - `SigningService` builds a per-device build that carries `app_clone_id`.
  - The runner rebrands Info.plist and the icons and writes `RuStoreKeychainGroup` into every bundle.
  - `RuStoreCompat` pins every keychain call to that group.
- iOS UI is redesign Package 5, built against `CloneService`. Task 10 wires it to this API.

**Tech Stack:** Laravel 12 / PHP 8.3 / Pest, MySQL; Swift runner (Linux, zsign 1.1.2); Objective‑C shim (fishhook).

**Spec:** docs/superpowers/specs/2026-11-27-app-clones-design.md (read the "Revised 2026-11-27" note first; it overrides the wildcard sections).

## Global Constraints

- Clone bundle ID = `AppArtifact::signingBundleIdentifier($team) . '.c' . $clone->number`, with `number` ≥ 2 and never reused per (device, app). Extensions derive from it exactly as `signingExtensions` does today.
- Own teams: explicit App ID + the original's capabilities per clone. No wildcard. Instant teams: the stored reseller wildcard profile (`single_profile`).
- Clones: subscribers only (same access check as `prepare`), no extra charge, unlimited, per device, never team-shared builds.
- Inject only `RuStoreCompat.dylib` into clones; never a relay dylib (`CompatShim::RELAY_NAME`, `VK_RELAY_NAME`, `AVITO_RELAY_NAME`, `YAQIN_RELAY_NAME`, TG relay). Keep `original_bundle_identifier` and `original_team_identifier` lease fields as for the original.
- Never delete or skip `PlugIns/*.bundle` (VK keeps resources there).
- Display name: 1–30 chars after trim. Icon: PNG/JPEG ≤ 5 MB, square, ≥ 180 px; rendered to 120, 180, 152, 167 px like `scripts/rebrand-ipa.py` (`RuStoreIcon60x60@2x.png`, `RuStoreIcon60x60@3x.png`, `RuStoreIcon76x76@2x~ipad.png`, `RuStoreIcon83.5x83.5@2x~ipad.png`).
- Migrations additive and safe on the live DB; prod is hot-deployed by scp.
- Non-clone builds must be byte-for-byte unaffected (same lease JSON as before when `app_clone_id` is null).

## Review Focus

1. Two clone installs started at once on one device get numbers 2 and 3, never two 2s. Covered by Task 1's test `numbers clones under a lock`.
2. Re-preparing an installed clone after a new artifact is published re-signs that clone, not the original and not another clone. Covered by Task 4's test `matches builds by clone`.
3. A customer whose subscription lapsed cannot create or install a clone. They get the same error code as `prepare`. Covered by Task 8's test `refuses clones without access`.
4. Renaming a clone changes the name only at its next install. A build already made keeps its old name. Covered by Task 4's test `rename makes a new build`.
5. A device moved to another team (or to an instant team) gets clone builds for the new team's bundle IDs. Covered by Task 3's test `clone follows the device team`.

---

### Task 1: `app_clones` model and numbering

**Files:**
- Create: `backend/database/migrations/2026_11_27_100000_create_app_clones.php`, `backend/app/Models/AppClone.php`, `backend/database/factories/AppCloneFactory.php`
- Test: `backend/tests/Feature/Clones/AppCloneTest.php`

**Interfaces:**
- Produces:
  - Table `app_clones`: `id`, `public_id` char(26) unique, `user_id`, `device_id`, `app_id`, `number` unsigned smallint, `display_name` varchar(30), `icon_path` nullable, `icon_sha256` nullable char(64), timestamps, `deleted_at`; unique (`device_id`, `app_id`, `number`).
  - Nullable FK `app_clone_id` on `installations` and `signed_builds` (index).
  - `AppClone::nextFor(Device $device, CatalogApp $app, User $user, string $name): AppClone` (locks the device row and takes `max(number) withTrashed + 1`, min 2).
  - Relations: `Installation::clone()`, `SignedBuild::clone()`.

- [ ] **Step 1:** Write the tests:
  - `numbers clones from 2 and never reuses a number` asserts numbers 2, 3, then 4 after soft-deleting 3.
  - `numbers clones under a lock` makes two `nextFor` calls inside `DB::transaction` and asserts their numbers differ.
- [ ] **Step 2:** Run `php artisan test tests/Feature/Clones/AppCloneTest.php`. Expected: FAIL, the class is missing.
- [ ] **Step 3:** Write the migration, the model with `HasPublicId` (the same trait other models use), `SoftDeletes` and the factory.
- [ ] **Step 4:** Run the tests again. Expected: PASS.
- [ ] **Step 5:** Commit `feat(clones): app_clones table and numbering`.

### Task 2: Clone bundle IDs

**Files:**
- Modify: `backend/app/Models/AppArtifact.php:150-197`
- Test: `backend/tests/Unit/CloneBundleIdTest.php`

**Interfaces:**
- Produces:
  - `AppArtifact::signingBundleIdentifier(?AppleTeam $team = null, ?AppClone $clone = null): string` appends `'.c'.$clone->number` when a clone is given.
  - `signingExtensions(?AppleTeam $team = null, ?AppClone $clone = null): array` derives extension IDs from the clone ID.

- [ ] **Step 1:** Write the tests:
  - Primary team: `com.ruappstore.vk` becomes `com.ruappstore.vk.c2`.
  - Other team: `com.ruappstore.vk.wu5y6g68j9.c2`.
  - Instant team: `app.instant.x.a17.c2`.
  - Extension `org.vk.app.share`, with original `org.vk.app`, becomes `com.ruappstore.vk.c2.share`.
  - A null clone leaves every existing ID unchanged.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Implement. The default `null` keeps every current caller unchanged.
- [ ] **Step 4:** Run them, plus `tests/Unit` for `AppArtifact`. Expected: PASS.
- [ ] **Step 5:** Commit.

### Task 3: Profiles for a clone

**Files:**
- Modify: `backend/app/Services/Signing/ProfileProvisioner.php` (`ensure`, `extensionProfiles`, `makeProfiles`), `backend/app/Services/InstantCerts/ExternalSigning.php` (`profileFor`)
- Test: `backend/tests/Feature/Clones/CloneProfilesTest.php` (uses `FakeAppleIntegration`)

**Interfaces:**
- Consumes: Task 2.
- Produces:
  - `ProfileProvisioner::ensure(AppArtifact $artifact, Device $device, ?AppClone $clone = null): SigningProfile`
  - `extensionProfiles(AppArtifact $artifact, SigningProfile $main, ?AppClone $clone = null): array`
  - Eligibility (`assertEligible`) stays on the base ID.
  - The lock key includes the clone bundle.

- [ ] **Step 1:** Write the tests:
  - `makes an explicit App ID with the original's capabilities for a clone`: the fake records `ensureBundleId('com.ruappstore.vk.c2')`, `ensureCapabilities` called with `Capabilities::fromEntitlements(inspection)`, and one profile for the main app plus one per extension.
  - `clone follows the device team`: a device moved to an instant team gets the reseller profile and bundle `…a<app>.c2`.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Thread `$clone` through to `signingBundleIdentifier` and `signingExtensions`. The App Group name stays `group.<clone bundle>` (portal off on prod; the shim covers it).
- [ ] **Step 4:** Run them, plus `tests/Feature/Signing`. Expected: PASS.
- [ ] **Step 5:** Commit.

### Task 4: Clone builds and lease

**Files:**
- Modify: `backend/app/Services/Signing/SigningService.php` (`requestBuild`, `sharedTeamFor`, `prepare`, `describe`), `backend/app/Services/Signing/CompatShim.php` (`dylibsFor`)
- Test: `backend/tests/Feature/Clones/CloneSigningTest.php`

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces:
  - `requestBuild(AppArtifact $artifact, Device $device, int $priority = 0, ?User $bootstrapUser = null, bool $sharedOnly = false, bool $deltaV2Only = false, ?AppClone $clone = null): SignedBuild`. Candidates match `app_clone_id` (`null` for the original). A clone is never shared.
  - A build stores `app_clone_id`, plus `rebrand_name` and `rebrand_icon_sha256`. Add these two nullable columns in this task's migration `2026_11_27_100100_signed_builds_rebrand.php`.
  - A live build counts as reusable only if its `rebrand_*` values match the clone's current ones.
  - `CompatShim::dylibsFor(AppArtifact $artifact, ?string $udid, bool $clone = false): array` returns only `RuStoreCompat.dylib` when `$clone` is true.
  - New lease keys, present only for clone builds:
    - `"rebrand": {"display_name": string, "icons": [{"name": "RuStoreIcon60x60@2x.png", "content": base64}, …] | []}`
    - `"keychain_group": "<TEAMID>.<clone bundle>"`

- [ ] **Step 1:** Write the tests:
  - `matches builds by clone`: the original's build is not reused for a clone, and clone 2's build is not reused for clone 3.
  - `rename makes a new build`.
  - `lease for a clone carries rebrand, keychain_group and no relay`.
  - `lease for the original is unchanged`: snapshot the `describe` keys for a non-clone build and assert no `rebrand` or `keychain_group` key.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Implement. Icon PNGs are read from `icon_path`, which Task 6 writes.
- [ ] **Step 4:** Run them, plus `tests/Feature/Signing tests/Feature/Installations`. Expected: PASS.
- [ ] **Step 5:** Commit.

### Task 5: Installations and delivery for clones

**Files:**
- Modify: `backend/app/Services/Installations/InstallationService.php` (`prepare`, manifest at :206-249), `backend/app/Services/Catalog/InstallStateResolver.php`
- Test: `backend/tests/Feature/Clones/CloneInstallTest.php`

**Interfaces:**
- Consumes: Task 4.
- Produces:
  - `InstallationService::prepare(User $user, Device $device, CatalogApp $app, ?AppClone $clone = null): Installation`. The active-install lookup adds `app_clone_id`. The manifest takes `title` from the clone's `display_name` and `bundle-identifier` from the clone ID.
  - `InstallStateResolver::resolveClone(AppClone $clone, User $user): array`, in the same shape as `install_state`.

- [ ] **Step 1:** Write the tests:
  - `preparing a clone does not touch the original's installation`.
  - `manifest names the clone and its bundle id`.
  - `clone install_state follows its own installation`.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run them, plus `tests/Feature/Installations`. Expected: PASS.
- [ ] **Step 5:** Commit.

### Task 6: Clone API

**Files:**
- Create: `backend/app/Http/Controllers/Api/V1/Customer/CloneController.php`, `backend/app/Http/Resources/CloneResource.php`, `backend/app/Services/Clones/CloneIcons.php`
- Modify: `backend/routes/api.php` (in the authenticated customer group next to `/apps/{app}/prepare`)
- Test: `backend/tests/Feature/Clones/CloneApiTest.php`

**Interfaces:**
- Consumes: Tasks 1, 5.
- Produces:
  - `GET /apps/{app}/clones` returns this device's clones.
  - `POST /apps/{app}/clones` takes multipart `display_name`, `icon?` and returns `{clone, installation}`.
  - `PATCH /clones/{clone}` takes `display_name?`, `icon?`, `reset_icon?`.
  - `DELETE /clones/{clone}` soft-deletes and returns 204.
  - `POST /clones/{clone}/prepare` returns `installation`.
  - Throttle and idempotency are the same as `prepare`.
  - `CloneResource`: `{id, number, display_name, icon_url|null, install_state}`.
  - `CloneIcons::store(AppClone $clone, UploadedFile $file): void` renders the four PNGs with GD onto the artifacts disk at `clones/<public_id>/`.

- [ ] **Step 1:** Write the tests:
  - `refuses clones without access`: an expired subscription gets the same error code as `POST /apps/{id}/prepare`.
  - `creates clone 2 named "<App> 2" and starts an installation`.
  - `rejects a non-square or tiny icon` returns 422.
  - `lists only this device's clones`.
  - `requires the app to be installed on this device first`: no delivered installation of the app on the device returns 409 `APP_NOT_INSTALLED`. Add that code to `ErrorCode`.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Implement. Device resolution goes through `CurrentDevice`, as `InstallationController::prepare` does.
- [ ] **Step 4:** Run them. Expected: PASS. Add the endpoints to `docs/api/openapi.yaml` and the examples `docs/api/examples/clones-list.json` and `clone-created.json`.
- [ ] **Step 5:** Commit.

### Task 7: Runner rebrand and keychain group

**Files:**
- Modify: `runner/Sources/RunnerCore/WorkerClient.swift` (`SigningJob`: `rebrand: Rebrand?`, `keychainGroup: String?`), `runner/Sources/RunnerCore/Signer.swift`
- Test: `runner/Tests/RunnerCoreTests/RebrandTests.swift`

**Interfaces:**
- Consumes: Task 4's lease keys.
- Produces:
  - `Signer.applyRebrand(_ rebrand: SigningJob.Rebrand, app: URL) throws` applies to the main app only. It writes `CFBundleDisplayName` and `CFBundleName`, plus `CFBundleDisplayName` in every `*.lproj/InfoPlist.strings` that has one. With icons, it removes `CFBundleIconName` and `CFBundleIcons~ipad`'s alternates, writes the PNGs and sets `CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconFiles = ["RuStoreIcon60x60"]` and `CFBundleIcons~ipad … = ["RuStoreIcon60x60","RuStoreIcon76x76","RuStoreIcon83.5x83.5"]`.
  - `Signer.setKeychainGroup(_ group: String, bundles: [URL]) throws` writes `RuStoreKeychainGroup` into the Info.plist of the app and every nested `.appex`.
  - Both run before zsign. A job with either key forces a cold tree (the cache key includes the rebrand sha and the group).
  - With `keychainGroup` set, `injectIntoExtensions` is forced to true.

- [ ] **Step 1:** Write the tests on a fixture `.app` tree in a temp dir:
  - `applyRebrand writes name, strings and icon keys`.
  - `applyRebrand leaves PlugIns/*.bundle untouched`.
  - `setKeychainGroup writes every appex`.
- [ ] **Step 2:** Run `swift test --filter RebrandTests` in `runner/`. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift test`. Expected: all PASS.
- [ ] **Step 5:** Commit.

### Task 8: Shim keychain pinning

**Files:**
- Modify: `ios/compat-shim/RuStoreCompat.m` (keychain section near :188-205, init near :769), then rebuild `ios/compat-shim/RuStoreCompat.dylib` with `make`.

**Interfaces:**
- Consumes: the Info.plist key `RuStoreKeychainGroup` from Task 7.
- Produces: when the key is present, every `SecItemAdd`, `SecItemCopyMatching`, `SecItemUpdate` and `SecItemDelete` gets `kSecAttrAccessGroup` set to that group. A group the app passes is overridden, a missing one is added. The existing hooks apply. With no key, behaviour is unchanged.

- [ ] **Step 1:** Implement inside the existing fishhook rebinding. Read the group once at init from `NSBundle.mainBundle` (the extension's own bundle in an appex).
- [ ] **Step 2:** Run `make`. Expected: `built RuStoreCompat.dylib: arm64 arm64e`.
- [ ] **Step 3:** Verify by hand on device 1, signing as in Task 9.
- [ ] **Step 4:** Commit the source and the dylib.

### Task 9: End-to-end on device 1

- [ ] **Step 1:** Deploy Tasks 1–8 to a staging copy, or behind `STOREFRONT_CLONES_ENABLED=false` (new `config('storefront.clones.enabled')`, checked in `CloneController`) on prod. Ask the owner before any prod deploy.
- [ ] **Step 2:** Enable the flag for device 1 only (config list `storefront.clones.devices`). Create VK clone 3 through `POST /apps/102/clones` with a test icon.
- [ ] **Step 3:** Check on the phone:
  - It installs with the new name and icon.
  - It opens logged out; the owner logs in with another account.
  - The original VK and clone 2 keep their accounts.
  - The share extension and widget open without a crash.
  - No crash appears in `app_launch_reports`.
- [ ] **Step 4:** Record the result in the spec.

### Task 10: iOS live CloneService

**Files:**
- Modify: the `CloneService` live implementation created by redesign Package 5 (path from that package), `ios/Storefront/Core/Models/API/` (new `CloneDTO`).

- [ ] **Step 1:** Write a unit test that decodes `docs/api/examples/clones-list.json` and `clone-created.json` into `CloneDTO`.
- [ ] **Step 2:** Implement the live service on `APIClient`: multipart upload for the icon (1024×1024 PNG from the crop view), with the install polling reusing `InstallationCoordinator` keyed by clone ID.
- [ ] **Step 3:** Enable the clones section in Release only when `/storefront/status` (or the app detail) says clones are enabled for the device. Add `clones_enabled` to the app detail resource in Task 6.
- [ ] **Step 4:** Build and run the tests. Commit.
