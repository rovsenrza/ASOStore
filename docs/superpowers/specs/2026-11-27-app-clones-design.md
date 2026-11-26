# App clones: design

Date: 2026-11-27. Status: approved direction, pending spikes. Target release: iOS app 1.8.

> **Revised 2026-11-27 after the device spike: approach 1 (wildcard) is replaced.** A clone
> signed under a wildcard App ID lacks every capability the app expects. VK aborted at launch
> on `+[INPreferences siriAuthorizationStatus]` (no `com.apple.developer.siri`) and logged
> HealthKit entitlement errors. The owner's requirement is that a clone works exactly like the
> original. So on our own teams **every clone gets its own explicit App ID with the original's
> capabilities**, made the same way the original's is (`ProfileProvisioner::makeProfiles`
> with the clone's bundle ID). Measured on team 5CV985HSCG: App ID + 13 capabilities + ad-hoc
> profile in 10.3 s, zsign 3 s. On instant teams the reseller's wildcard profile is still the
> only option, so the shim covers missing entitlements there (Siri is done, see
> `RuStoreCompat.m` "Siri without a Siri entitlement"). The wildcard sections below are kept
> for history. Where they disagree with this note, this note wins.
>
> Spike result on device 1 (VK, clone `com.ruappstore.tge7c5f45f42a430d859e4.c2`, explicit
> profile, keychain narrowed to `[TEAM.<clone>]`, CompatShim only, no relay):
> - The clone opened logged out and the owner logged in with a second account.
> - Reels, messages and photos work.
> - The original VK stayed in its own account.
> - The reverse keychain leak did not show.
> - A crash after login came from the spike itself, which had deleted `PlugIns/`. VK keeps
>   its resource bundles there. The real runner keeps them and signs the extensions.
>
> Consequences for the build:
> - Each clone extension also needs its own App ID and profile. The runner's
>   per-bundle profile path covers this.
> - `ensureBundleId`'s prefix lookup grows with clones. Store the App ID resource ID per
>   clone and look it up directly.
> - Clones are not team-shared (the profile lists one device).
> - Keep `keychain-access-groups = [TEAM.<clone bundle>]`. The runner must pass `-e` per
>   bundle even with extensions present.

## Intent

A customer installs an app (e.g. VK) and then wants a second, third, … copy of it on the
same iPhone, each logged in to a **different account**: "VK", then "VK 2" with another icon,
then "ЯМ VK", and so on, with no limit. Each copy is a separate app on the home screen with
its own data. The customer may rename it and change its icon.

Copies must arrive **fast**: the original's build already went through the slow path (Apple
App ID, capabilities, profiles), so a clone must not wait for that again.

## Goals

- A "Клонировать" button on the app's detail page, shown once the app itself is installed
  on this device. It opens a sheet: name (prefilled "VK 2", "VK 3", …), icon (keep the
  original or pick a picture), Install.
- Every clone gets its own bundle ID, so iOS gives it its own data container **and** its own
  keychain: a clone never starts logged in to the original's (or another clone's) account.
- Unlimited clones per app per device.
- Works on **both** our own developer teams and instant-certificate (external) teams, through
  one code path.
- Fast: no Apple API calls per clone, no App Group portal step, the artifact's delta core
  reused, so a clone costs one zsign and a small pack.
- Clones follow the original's updates (a new artifact for the app → clones show "Обновить"
  like the app itself does).

## Non-goals

- Push notifications in clones. No relay dylibs (VK/TG/Avito/MAX/Yaqin relay), no
  `aps-environment`.
- Associated domains (universal links into the clone), Siri, any capability that needs an
  explicit App ID.
- Cloning the storefront app itself.
- Removing a clone from the phone from our app (iOS doesn't allow it). "Delete" in our list
  only forgets the record; the customer removes the icon on the home screen.
- Web/admin UI for clones beyond what support needs to see them (admin read-only list is
  enough, can come later).

## Anti-goals (would be a failure even if it "works")

- A clone that opens already logged in to the original account (keychain leak).
- The original app losing its login, or any change to how existing installs behave, because
  of this feature (no change to non-clone signing paths, entitlements or shim behaviour that
  existing installs depend on).
- Clones that create explicit App IDs or profiles per clone at Apple (App ID growth hits the
  bundle lookup cap `APPLE_BUNDLE_LOOKUP_INCOMPLETE`, and it is slow).
- Clones blocking customers' normal installs on the runners (clones are normal-priority user
  work, but must not starve the queue).

## How it works today (what this touches)

- Bundle ID: `AppArtifact::signingBundleIdentifier($team)` — base ID (primary team),
  `base.<teamid>` (other own teams), `external_bundle_base.a<appId>` (instant teams).
  Extensions derive from it (`signingExtensions`).
- Own teams: `ProfileProvisioner::ensureOne` creates an explicit App ID + capabilities +
  ad-hoc profile per bundle per device (or per team cohort). App Groups are not provisioned
  on prod (portal disabled); `RuStoreCompat` redirects group containers to a private folder.
- Instant teams: the reseller gives one wildcard profile; the lease sets `single_profile` and
  the runner signs every bundle with it, without `-e`.
- Keychain: the runner signs with the profile's entitlements, so `keychain-access-groups` is
  `TEAM.*` on both team kinds. **A new bundle ID alone does not isolate the keychain**: an
  app querying without an access group sees every item of every app of that team
  (`Signer.swift:599-602` documents VK doing exactly this).
- Builds: `signed_builds` and `installations` have no bundle/clone column; `requestBuild`
  and `InstallationService::prepare` match on (artifact, device|team) and (device, app), so
  today a clone would be handed the original's build/installation.
- Delta v2: one shared core per artifact; a pack per build stores only the variable ranges
  and changed small files. A clone differs from the original only in Info.plist, icon files
  and signatures, so its pack is small.
- iOS: `AppDetailView` → `InstallBar`/`AppActionButton` → `InstallationCoordinator.act(on:)`,
  keyed by `app.id`; API `POST /apps/{id}/prepare`, `GET /installations/{id}`,
  `POST /installations/{id}/authorize` → `itms-services` manifest from
  `InstallationService` / `InstallDeliveryController`.

## Approaches considered

1. **One wildcard profile per device on our teams, the reseller wildcard on instant teams
   (chosen).** Own teams: register `TEAM.*`-style wildcard App ID once per team and one
   wildcard ad-hoc profile per device (made once, on the first clone, re-made only when the
   device's registration changes). Instant teams: reuse the reseller profile already stored.
   Every clone of every app on that device signs with it. No Apple calls per clone.
2. **Explicit App ID per clone** (today's path). Slow (the full prepare path every time),
   App IDs grow without bound and hit the bundle lookup cap. Rejected: defeats "fast" and
   "unlimited".
3. **Clones only on instant teams.** Wildcard is already there, but those accounts are
   high-risk (one was closed by Apple on 2026-11-26), need the device registered there and
   use the reseller's rate limit. Rejected: the feature must work on both team kinds.

User decision: clones must work on both dev and instant teams, one feature.

## Design

### Bundle ID of a clone

`clone bundle = signingBundleIdentifier(team) + ".c" + clone.number`, where `number` is a
per-(device, app) counter starting at 2 (so it matches the default name "VK 2"). Extensions:
same derivation as today with the clone bundle as target. Examples:
`com.ruappstore.vk.wu5y6g68j9.c2`, `app.instant.abc.a17.c3`.

The number is never reused for the same (device, app), even after "delete", so a re-created
clone can't land in an old container with someone else's data unexpectedly. (Builder: if
the customer explicitly wants to "reinstall clone 3", that's the existing clone record, not
a new one.)

### Data model

New table `app_clones`: `id`, `public_id`, `user_id`, `device_id`, `app_id`, `number`,
`display_name`, `icon_path` (nullable: null = original icon), `icon_sha256`, timestamps,
soft delete. Unique (`device_id`, `app_id`, `number`).

`installations.app_clone_id` and `signed_builds.app_clone_id` (nullable FK). Every query that
today matches an installation by (device, app) or a build by (artifact, device|team) also
matches `app_clone_id` (null for the original). Clone builds are always per device
(`device_id` set, never team-shared), because the wildcard profile on own teams is per device
and the icon/name are per clone.

`signing_profiles`: a wildcard profile row per (team, device) with a marker (e.g.
`kind = wildcard`, bundle `*`). Reuse the existing table; the unique key on
(team, bundle, device) already fits with bundle `*`.

### Signing

- `SigningService::requestBuild(artifact, device, clone)`: clone builds look up/insert by
  (artifact, device, clone). Priority 0 (user-initiated).
- `prepare`: for a clone, `ProfileProvisioner::ensureWildcard(device)`:
  - instant team → the stored reseller profile (as today);
  - own team → ensure the team's wildcard App ID (once, cached on `apple_teams`), then a
    wildcard ad-hoc profile listing this device (once per device+registration). No
    capabilities, no App Group.
- Lease for a clone build:
  - `bundle_identifier` = clone bundle; `nested` derived from it, every nested bundle uses the
    same wildcard profile (`single_profile = true` for clones on both team kinds);
  - `inject_dylibs` = CompatShim only, **no relay dylibs**; no `aps-environment`;
  - `entitlements_override` (new): `application-identifier = TEAM.<bundle>` per bundle and
    `keychain-access-groups = [TEAM.<clone bundle>]` for the app and all its extensions, so
    the clone and its extensions share one keychain group that no other app has;
  - `rebrand` (new): `display_name` and, if set, icon PNGs (rendered by the backend, see
    below) plus their sha256.
- Runner: when `rebrand` is present, write `CFBundleDisplayName` (+ localized
  `InfoPlist.strings`), drop `CFBundleIconName`/alternate icons, add the icon files and
  `CFBundleIconFiles`/`CFBundleIcons~ipad` (same as `scripts/rebrand-ipa.py`). When
  `entitlements_override` is present, sign each bundle with its own entitlements file even
  with extensions present (today the runner passes no `-e` when there are extensions;
  per-bundle signing order: nested first, then the app).
- Verification (`SignatureVerifier`) checks the clone bundle IDs and the narrowed
  `keychain-access-groups`. Keep verification; it is cheap.
- Delta v2: clone packs are built against the artifact's existing core like any device pack.

### Icons

The customer picks a picture from the photo library (square crop in the sheet) or keeps the
original icon. The app uploads one 1024×1024 PNG; the backend renders the four sizes
(GD/Imagick), stores them on the artifacts disk under the clone, and sends them in the lease.
(Builder: preset icon variants are out of scope for the first version.)

### Keychain isolation (needs a device spike before building on it)

With `keychain-access-groups = [TEAM.<clone>]`, the clone can only see its own items. The
shim's existing filter (drop access groups the signature doesn't hold) makes vendor code
that names its own group fall back to the default group, which is the clone's. Two things
to confirm on a real iPhone with VK first:

1. The clone starts logged out and logs in to a second account; both stay logged in.
2. **The other direction: the original VK, still signed with `TEAM.*`, can read the
   clone's items**, because a query without an access group searches every group the app
   holds. If the original then picks up the clone's token, its login could flip.
   - No entitlement change can hide the clone's items from a `TEAM.*` app.
   - If the spike shows the problem, the fix goes into the shim: in the original (and any
     non-clone app), results whose `kSecAttrAccessGroup` ends in a clone suffix (`.cN`) are
     filtered out. This reaches an original only when it is next installed or updated, so
     until then the clone sheet warns that the original should be updated first. The
     builder could also make "original has the new shim" a precondition for cloning.
   - Decide after the spike. Do not change non-clone entitlements.

### Backend API

- `GET /apps/{id}/clones` — this device's clones of the app (id, number, name, icon URL,
  install state like an app card).
- `POST /apps/{id}/clones` — `{display_name, icon (optional multipart PNG)}` → creates the
  clone record and starts `prepare` for it; returns the clone + installation (same shape as
  `POST /apps/{id}/prepare`). Requires the app itself to be installable for this device and
  the device eligible (same checks as prepare).
- `PATCH /clones/{id}` — rename / change icon (next install of that clone picks it up; a
  rename after install needs a reinstall, the sheet says so).
- `DELETE /clones/{id}` — soft delete the record.
- `POST /clones/{id}/prepare` — (re)install or update a clone.
- Installation polling/authorize/manifest/IPA delivery are unchanged; the manifest uses the
  clone's bundle ID and display name.

Validation: name 1–30 chars after trim; icon PNG/JPEG ≤ 5 MB, square after crop, ≥ 180 px.

### iOS app (1.8)

- `AppDetailView`: under the install button, when the app is installed on this device, a
  "Клоны" section: list of this device's clones (icon, name, state/action button reusing
  `AppActionButton` semantics: Установить / Обновить / progress), and a "Создать клон" button.
- Sheet: icon preview (tap → PhotosPicker, square crop; "Вернуть оригинальную"), name field
  prefilled "<App> N", short line "Отдельное приложение со своим аккаунтом. Уведомления в
  клонах не приходят.", Install button. On install the sheet closes and progress shows in the
  clone row; the system install prompt comes as for apps.
- `InstallationCoordinator` keys installs by an install target (app or clone), not by
  `app.id` alone, so a clone and the original can be in flight at once.
- Strings in ru (and the existing locales the app ships).

## Constraints

- Apple: wildcard App IDs cannot carry push, App Groups, associated domains, etc. Fine here.
  Whether the App Store Connect API can create a wildcard bundle ID must be confirmed (spike);
  if not, it is created once per team by hand / via the portal script and stored.
- Wildcard ad-hoc profiles still list devices: one per device keeps it simple and stable
  (per-team would need re-making whenever the team's device set changes).
- Runner is Linux (zsign); icon rendering stays in the backend.
- Prod is hot-deployed; migrations must be additive and safe on a live DB.
- Unknown risk: apps that check their own bundle ID server-side (VK is on the
  `RuStoreOriginalBundleIdentifier` keep list; the shim reports the vendor ID) — clones keep
  that behaviour because the shim is still injected.

## Spikes before implementation (in order)

1. Create a wildcard App ID + ad-hoc profile on one own team via the API (or by hand), sign a
   VK clone with it by hand on the runner (new bundle ID, name, icon, narrowed keychain
   group, no relay), install on a test iPhone that already has VK.
2. On that phone: clone starts logged out, logs in to a second account; original stays in its
   account across launches of both; extensions (share, notification service) don't crash.
3. Same on an instant-team device.

Results go into this doc; the keychain section is finalised from spike 2.

## Left to the builder

Table/column names, endpoint shapes beyond the above, how the wildcard App ID id is stored on
`apple_teams`, Swift view structure, exact copy.

## Decided by the user (2026-11-27)

- Clones are for customers with an active subscription only, at no extra cost, unlimited.
- Clones belong to the device (a clone made on one iPhone exists only there).
- One feature for both own developer teams and instant-certificate teams.
- Approach 1 (wildcard profile per device on own teams, the reseller wildcard on instant teams).

## Calls made by Claude (open to correction)

- A clone is signed on the device's current team, the same one as its original.
- Clone numbering starts at 2 and a number is never reused. Default name "<App> N".
- v1 takes the icon from the photo library only (no presets). The backend renders the sizes.
- Renaming an installed clone needs a reinstall of that clone.
- Clone builds are made only when the customer taps install or update, never re-signed in the
  background when a new artifact arrives (N clones × updates would crowd the runners).
- Keychain reverse leak: if spike 2 shows it, the shim filter for `.cN` access groups goes into
  all apps. This is safe for existing installs because no `.cN` items exist before clones do.
  "Create clone" is then enabled only when the original's build carries that shim version,
  stamped on the signed build. The original updates in place, so its login is kept.
