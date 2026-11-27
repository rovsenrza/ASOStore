# iOS app redesign: design

Date: 2026-11-27. Status: direction accepted in principle by the owner; this document is the
build spec. Target release: iOS app 1.8 (same release as app clones,
`2026-11-27-app-clones-design.md`).

Scope: `ios/Storefront` (SwiftUI, deployment target iOS 16.0, Swift 6, default MainActor
isolation). No backend change is required to ship the redesign; three optional backend
additions are listed in §4.10.

How to read this: §2 and §3 are the contract every package builds against. §7 says who owns
which file. When this document and the current code disagree, this document wins. When this
document is silent, keep the current behaviour.

---

## 1. Direction

**A quiet shelf for other people's icons.** The app is a store: its visual material is the
catalog's own app icons and screenshots, and the one thing a customer came to do is press the
install button. So the interface steps back. Plain system background (white, true black in
dark mode), the system font at Dynamic Type sizes, one brand blue, opaque grey surfaces, system
navigation bars with large titles, the system tab bar. No gradient wash, no violet, no glass on
content, no decorative symbols, no scroll effects. One install button with one set of states
is used on every screen, so "what happens if I tap this" has the same answer everywhere.

Why this fits the product and audience:

- The customers are Russian-speaking iPhone owners who use the App Store daily and came here
  because some apps are missing from it. A store that behaves like the one they know needs no
  learning, and reads as trustworthy; a store that looks home-made, for a product that asks
  them to install a certificate and pay, reads as a risk.
- The catalog supplies colour. Thirteen icons on a blue-violet gradient compete with the
  gradient; on white they lead.
- The slow part of this product is real (signing takes from seconds to minutes). The design
  spends its attention there: honest progress, a clear "ready" moment, and a "Мои приложения"
  screen that answers "what is installed, what needs an update, what is waiting for me".
- 93% of active devices run iOS 26/27, where the system already draws Liquid Glass for bars
  and sheets. Using system chrome gives those devices the current platform look for free and
  gives iOS 16–18 the look that is native there, with no fallback of our own to maintain,
  except one (§2.8).

The lead engineer's diagnosis was checked against the code and screenshots. Confirmed, with
two corrections:

- "Three styles for the same action" is two different things. Green fill is a real state
  (`readyToInstall`), not a random style, but nothing tells the customer that, and white on
  system green fails contrast (2.2:1). «Установить» is used for both "never had it" and
  "ready, tap now", which is the actual ambiguity. Fixed by the state table in §3.1.
- "Обновить" can only ever appear in catalog lists. The Manager cannot show it at all: the
  library endpoint carries no update state (`InstallationDTOs.swift:34-42`). "Updates on top"
  therefore needs data work, specified in §4.4.

Everything else in the diagnosis holds: glass on every control (the four glass helpers have 24 call
sites), the 320 pt gradient behind every tab, the 86 pt custom header on all four tabs, two
import cards filling the Manager's first screen, the hero's 96 pt decorative symbol and
one-line subtitle, `lineLimit(1)` subtitles in every row.

---

## 2. Design system

All tokens live in `DesignSystem/`. No view may use a literal colour, radius, or font size
outside the tokens below. The reviewer greps for this (§7, package 6).

### 2.1 Colour

Namespace stays `AppPalette` (renaming it would touch every file for no gain).

| Token | Light | Dark | Source | Use |
|---|---|---|---|---|
| `canvas` | `#FFFFFF` | `#000000` | `Color(.systemBackground)` | Every screen background |
| `surface` | `#F2F2F7` | `#1C1C1E` | `Color(.secondarySystemBackground)` | Cards, banners, info blocks |
| `fill` | `#767680` at 12% (≈`#EEEEF0`) | `#767680` at 24% (≈`#1C1C1F`) | `Color(.tertiarySystemFill)` | Tinted buttons, chips, search field, skeletons, icon placeholder |
| `separator` | `#3C3C43` at 29% | `#545458` at 60% | `Color(.separator)` | Hairlines, icon border |
| `accent` | `#0A47E6` | `#4F8DFF` | `Color.accentColor` (existing `AccentColor` asset, unchanged) | Text and glyphs of actions, selection, links, progress |
| `accentFill` | `#0A47E6` | `#2A66E8` | dynamic `UIColor` in code | Background of filled buttons and selected chips |
| `onAccent` | `#FFFFFF` | `#FFFFFF` | `Color.white` | Text on `accentFill` |
| `positive` | `#1E7B34` | `#30D158` | dynamic `UIColor` in code | Status text «Готово к установке», check badge |
| `negative` | `#C9261B` | `#FF453A` | dynamic `UIColor` in code | Error text, destructive actions |
| `warning` | `#B25000` | `#FF9F0A` | dynamic `UIColor` in code | Expiry banner icon |

Text uses the system label styles: `.primary`, `.secondary`. `.tertiary` is allowed only for
placeholder text and disabled controls, never for information (it is below 3:1).

Rules:

- One accent. Green, red and orange are status colours for text and small glyphs only; they
  never fill a button. The only filled colour in the app is `accentFill`.
- `accentFill` is separate from `accent` because white text on the dark-mode accent
  (`#4F8DFF`) is 3.3:1. `#2A66E8` gives 5.0:1. All pairs in the table meet 4.5:1 for text.
- Delete: `headerGlow`, `brandDeep` and their colorsets, `BrandBackdrop`. Deprecated aliases
  kept until package 6: `elevated`, `card` (→ `surface`), `ctaFill` (→ `fill`), `success`
  (→ `positive`).
- Placeholder icon colours (`AppArtwork`) stay, flat, for listings with no icon. While a real
  icon is loading the placeholder is `fill`, not the coloured tile (no flash of wrong art).

### 2.2 Type

System font only (SF Pro). The bundled `Onest` and `Unbounded` fonts are unused and are
removed (§6, item 20). Every size is a text style, so Dynamic Type works everywhere.

| Token (`Font` static) | SwiftUI | Size at default | Use |
|---|---|---|---|
| screen title | `.navigationTitle` + `.large` display mode | 34 bold | One per tab root and per pushed list |
| `sectionTitle` | `.title2.bold()` | 22 | Section headers on every screen |
| `cardTitle` | `.title3.weight(.semibold)` | 20 | Featured card name, app page name uses `.title2.bold()` |
| `rowTitle` | `.headline` | 17 semibold | App name in rows and cards |
| `bodyText` | `.body` | 17 | Descriptions, release notes (line spacing 3) |
| `rowSubtitle` | `.subheadline` | 15 | Subtitles, info rows, status lines |
| `meta` | `.footnote` | 13 | Version/date line, footnotes, banner detail |
| `overline` | `.caption2.weight(.semibold)`, uppercased | 11 | Facts strip labels, featured card eyebrow |
| `buttonCompact` | `.subheadline.weight(.semibold)` | 15 | Compact capsule buttons, chips |
| `buttonLarge` | `.headline` | 17 | Full-width buttons |

Numbers that change (percent) use `.monospacedDigit()`.

### 2.3 Spacing

`AppSpacing`, existing names kept, two added:

| Token | pt | Use |
|---|---|---|
| `tight` (new) | 4 | Title to subtitle inside a row |
| `compact` | 8 | Row vertical padding, chip gap |
| `cozy` (new) | 12 | Icon to text, section header to content, card inner gaps |
| `standard` | 16 | Screen side margin, card padding |
| `section` | 24 | Between blocks inside a section |
| `generous` | 32 | Between sections, bottom of every scroll view |

Section rhythm on every screen: 32 between sections, 12 between a section header and its
content. No other vertical gaps between sections (today: 34, 30, 28, 20, 18, 14).

### 2.4 Radius

`AppRadius`:

| Token | pt | Use |
|---|---|---|
| `small` | 8 | Category glyph tile, small thumbnails |
| `control` | 12 | Search field, banners, text fields |
| `card` | 20 | Cards, info blocks, screenshots, featured card |
| capsule | — | Every button and chip |
| `icon(size)` | `size × 0.2237`, continuous | App icons, always through `AppIconView` |

All rounded rectangles use `style: .continuous`. Removed values: 11, 14, 16, 18, 22, 26, 28.

### 2.5 Icon sizes

`IconSize`: `inline` 28 (nav bar title, account avatar), `small` 44 (install bar, clone rows),
`row` 60 (every list row), `shelf` 76 (vertical shelf cards), `hero` 88 (featured card),
`page` 112 (app page header). `AppIconView` draws its own 0.5 pt `separator` inner border;
call sites stop adding overlays. No other sizes (today: 40, 50, 62, 84, 108).

### 2.6 Shadow

None on content. One token, `floating` (black 10%, radius 12, y 4), used only by the install
bar's fallback on iOS 16–25 (§2.8). The app page icon loses its shadow.

### 2.7 Motion and press

`Motion.press` and `Motion.state` stay. `Motion.select` stays for chip selection.
`Motion.reveal` stays only for content replacing a skeleton.

Removed as decoration: `scrollReveal()`, `scrollShrink()`, the hero `parallax()`, the progress
bar `Sheen`, `StretchyBanner` and its fade, the hero's black gradient, page-dot stretching.
Skeleton shimmer stays (it means "loading") and stays off under Reduce Motion.

Every tappable element answers the touch:

| Element | Pressed state |
|---|---|
| Capsule buttons, chips | scale 0.96, opacity 0.8 (`CapsuleButtonStyle`) |
| Rows that navigate | content opacity 0.55, no scale (`RowPressStyle`) |
| Cards (featured, shelf card, category tile) | scale 0.98, opacity 0.9 (`PressableStyle`) |
| System controls (toolbar, List rows, segmented) | system |

Haptics unchanged: selection on filter change, success/error when an installation finishes
(iOS 17+, silent on 16).

### 2.8 Glass

Rule: **glass belongs to the system's chrome, never to content.** The app draws glass itself
in exactly one place.

| Component | iOS 26+ | iOS 16–25 |
|---|---|---|
| Tab bar | System Liquid Glass. Keep `tabBarMinimizeBehavior(.onScrollDown)` | System translucent bar |
| Navigation bars, toolbar buttons (account, sort, share, back, sheet buttons) | System. Plain `Button`/`Menu`/`ShareLink` with a symbol or text; no background of ours | System |
| Sheets | System | System |
| Segmented control | System `Picker(.segmented)` | Same |
| **Install bar** (app page, floats over scrolling content) | `glassEffect(.regular, in: .capsule)`, no stroke, no shadow | `.regularMaterial` in `Capsule()` + 0.5 pt `separator` stroke + `floating` shadow |
| Install button, chips, search field, cards, banners, progress, rows, category tiles, import rows, clone rows | Opaque tokens (`fill`, `surface`, `accentFill`). **No glass.** | Same |

Implementation: one helper, `View.floatingBarBackground()` in `DesignSystem/Chrome.swift`,
holds the only `glassEffect` call in the app. `glassCapsule()`, `glassCapsule(tint:)`,
`glassCircle()`, `glassCard()` are deleted (package 1 keeps them as deprecated shims that draw
the opaque equivalent so untouched screens keep compiling; package 6 removes them).

`.interactive()` glass stays banned (it made the feed judder; see the comment being deleted
from `BrandBackdrop.swift`).

To let the reviewer see the fallback on the only installed simulator runtime (iOS 27.2):
`Chrome.usesGlass` is `true` on iOS 26+ unless the DEBUG launch argument `-legacyChrome` is
present. `floatingBarBackground()` branches on it inside `if #available(iOS 26, *)`.

### 2.9 Accessibility baseline

- Hit targets are at least 44×44 pt. A compact capsule is 32 pt tall visually; its button
  label carries `.frame(minHeight: 44)` with `.contentShape(.rect)` around the visual capsule.
- Dynamic Type: no fixed heights on anything containing text. Fixed widths only via
  `@ScaledMetric`. From `extra-extra-extra-large` up (`dynamicTypeSize >= .xxxLarge`,
  `DynamicTypeSize.stacksRows`) rows stack (§3.2) and their line limits are lifted; at
  XXXL a 92 pt button next to a 60 pt icon leaves too little text width for two lines.
- Nothing that matters is truncated: app names up to 2 lines (no limit on the app page and at
  accessibility sizes), subtitles up to 2 lines. `minimumScaleFactor` is not used.
- Every icon-only control has an `accessibilityLabel`. Section titles have `.isHeader`.
  Decorative images are hidden. Status is never conveyed by colour alone (always text).
- Existing accessibility identifiers are kept verbatim, because `StorefrontUITests` uses them:
  `account-button`, `account-details`, `sign-out`, `search-field`, `kind-all|apps|games`,
  `category-all`, `category-<id>`, `stale-banner`, `state-sign-in`, `subscription-renew`,
  `notifications-permission`, `update-sheet-update`, `detail-*`, `fact-*`, `shelf-card-<id>`.
  `detail-back` goes away with the custom back button; no test uses it.

---

## 3. Components

Package 1 builds all of these. Signatures are the contract for packages 2–6; do not change
them without updating this section.

### 3.1 Install button

Files: `Components/InstallButton.swift` (new, presentational), `Components/AppActionButton.swift`
(rewritten, binds an app to the coordinator), `Components/InstallProgress.swift` (trimmed).
Replaces: the three `Style` cases of `AppActionButton`, `Face`, the copy of the capsule in
`ManagerImportsSection.swift` (`InstallFace`, lines 183-232, 284-294) and in `UploadRow`.

```swift
struct InstallButton: View {
    enum Size { case compact, large }
    init(state: InstallState,
         size: Size = .compact,
         isBusy: Bool = false,
         subject: String,            // app or clone name, for VoiceOver
         canOpen: Bool = false,      // true only when the caller can launch the app
         action: @escaping () -> Void)
}

struct AppActionButton: View {
    enum Style { case compact, large }   // .standard/.overImage → .compact, .prominent → .large (deprecated aliases until package 6)
    init(app: StoreApp, style: Style = .compact)
}
```

`AppActionButton` keeps today's behaviour exactly (state from
`InstallationCoordinator.state(for:)`, `isBusy`, sign-in / renew / explanation alert routing,
outcome haptics) and renders an `InstallButton`. Clone rows render `InstallButton` directly.

Two looks, one shape (capsule):

- **tinted**: `fill` background, `accent` text.
- **filled**: `accentFill` background, `onAccent` text.

Compact: visual height 32 (`@ScaledMetric(relativeTo: .subheadline)`), horizontal padding 16,
min width 92 (`@ScaledMetric`), font `buttonCompact`, 44 pt hit height. Large: full width,
min height 50, font `buttonLarge`, optional leading symbol.

| `InstallState` | Compact label | Compact look | Large label (symbol) | Large look | Tap |
|---|---|---|---|---|---|
| `.get` | Получить | tinted | Получить (`arrow.down`) | filled | prepare |
| `.updateAvailable` | Обновить | tinted | Обновить (`arrow.triangle.2.circlepath`) | filled | prepare |
| `.preparing(p)` | progress ring, no text | no background, same slot | progress block (below) | — | none (restarts a stalled poll, as today) |
| `.readyToInstall` | Установить | **filled** | Установить (`arrow.down.circle.fill`) | filled | open install link |
| `.delivered`, `canOpen == false` | Заново | tinted | Установить снова (`arrow.down`) | tinted | prepare |
| `.delivered`, `canOpen == true` | Открыть | tinted | Открыть | filled | caller's open action |
| `.failed` | Повторить | tinted | Повторить (`arrow.clockwise`) | tinted | prepare |
| `.notEligible` → sign in | Войти | tinted | Войти | filled | account sheet |
| `.notEligible` → renew | Продлить | tinted | Продлить | filled | renew URL |
| `.notEligible` → waiting | Ожидание | tinted, `.secondary` text | Ожидание (`clock`) | tinted | explanation alert |
| `.notEligible` → blocked | Недоступно | tinted, `.secondary` text | Недоступно | tinted | explanation alert |
| `.unavailable` | Недоступно | tinted, `.tertiary` text, disabled | Недоступно | tinted, disabled | none |
| any, `isBusy` | spinner in place of the label, same width | unchanged | spinner + label | unchanged | none |

Why this table:

- «Получить» for a first install and «Установить» for "the build is ready, tap now" are
  different words for different moments. Today both say «Установить».
- In lists the button is tinted so the icons lead; it is filled only when the customer's tap is
  what the process is waiting for. On the app page the page is about one app, so the main
  action is filled.
- «Открыть» is designed in but not wired: the app cannot launch another app without a URL
  scheme, and iOS does not tell us whether the install finished (IMPLEMENTATION_PLAN G13).
  `AppActionButton` passes `canOpen: false` always in 1.8. See §4.10 for the backend field that
  would turn it on. Until then a delivered app offers «Заново», because reinstalling (deleted
  app, revoked certificate) is the real need.
- The large button under `.notEligible` / `.unavailable` keeps the one-line note below it
  (`.footnote`, `.secondary`, centred), as today.

Progress:

- Compact: `ProgressRing`, 24 pt, line 3, `accent`, centred in the same 92×32 slot so the row
  does not reflow. It is driven by `SmoothedProgress` (unchanged logic). No percent text; the
  row's status line says the stage (§3.2). VoiceOver: label «Подготовка <name>», value
  «<stage>, NN %».
- Large: the button is replaced by a block of the same minimum height (50): stage title
  (`rowSubtitle`, semibold) left, percent (`rowSubtitle`, `.secondary`, monospaced) right, a
  4 pt capsule track (`accent` at 16%, fill `accent`) below, «Шаг N из 4» (`meta`) under it.
  No background, no glass, no sheen.
- Swap between button and progress: `.opacity` combined with `.scale(0.92)` under
  `Motion.state`; `.blurReplace` on iOS 17+ may stay.

`CapsuleButtonStyle` (`DesignSystem/ButtonStyles.swift`) is the same two looks for every other
custom button in the app («Продлить», «Повторить», «Войти», «Открыть каталог», «Создать клон»,
«Установить» in sheets):

```swift
struct CapsuleButtonStyle: ButtonStyle {
    enum Kind { case tinted, filled, destructive }   // destructive: fill bg, negative text
    enum Size { case compact, large }
}
extension ButtonStyle where Self == CapsuleButtonStyle {
    static func capsule(_ kind: CapsuleButtonStyle.Kind = .tinted, size: CapsuleButtonStyle.Size = .compact) -> Self
}
```

Disabled: opacity 0.45. `.borderedProminent` / `.bordered` are no longer used outside system
alerts.

### 3.2 App row

File: `Components/StoreAppRow.swift` (rewritten) and `Components/AppRowLayout.swift` (new).
Replaces: `StoreAppRow`, `ManagerRow` (`ManagerView.swift:175-252`), `UploadRow`, `ImportRow`
layouts, the notification row.

```swift
enum AppRowMeta { case none, updated, added, text(String) }

struct StoreAppRow: View {
    init(app: StoreApp, source: String = "list", meta: AppRowMeta = .none)
}

struct RowStatus: Equatable {
    enum Tone { case neutral, positive, negative }
    let text: String; let tone: Tone
}

/// The scaffold every row in the app uses.
struct AppRowLayout<Icon: View, Trailing: View>: View {
    init(title: String,
         subtitle: String? = nil,
         status: RowStatus? = nil,     // replaces the subtitle when set
         meta: String? = nil,
         iconSize: Double = IconSize.row,
         @ViewBuilder icon: () -> Icon,
         @ViewBuilder trailing: () -> Trailing)
}
```

Layout (default sizes):

```
|16| [icon 60] |12| Name, rowTitle, ≤2 lines            |12| [ Получить ] |16|
                    Subtitle, rowSubtitle secondary, ≤2 lines
                    Meta, meta secondary, ≤2 lines (optional)
```

- Minimum height 76. Text column gap `tight` (4). Vertical padding `compact` (8).
- Divider between rows: `separator`, inset to the text column (leading 72 inside the 16 pt
  margin). No divider after the last row.
- The icon and text column are one `NavigationLink(value: AppRoute)` with `RowPressStyle`; the
  button is a separate element. Accessibility: `.accessibilityElement(children: .contain)` on
  the row; the link reads "name, subtitle or status, meta"; the button reads its own label
  with the app name.
- Subtitle is `app.subtitle`, or the category when empty.
- **Live status replaces the subtitle** while the coordinator's state for the app is one of:
  `.preparing` → the `InstallStage` title with an ellipsis («Подписываем…»), neutral;
  `.readyToInstall` → «Готово к установке», positive; `.failed` → «Не удалось подготовить»,
  negative. The status sits in the text column, where there is room, and the button stays calm.
- Meta, from `RelativeDate` (§3.11):
  - `.updated` → «Версия 3.4.0 · обновлено 2 дн. назад»; without a date «Версия 3.4.0»;
    without a version «Обновлено 2 дн. назад»; neither → no meta line.
  - `.added` → «Добавлено 5 дн. назад»; no date → no meta line.
- From XXXL up (`dynamicTypeSize >= .xxxLarge`, `DynamicTypeSize.stacksRows`; earlier than
  the accessibility sizes, because at XXXL the side-by-side text column is too narrow): icon
  stays 60, the button moves under the text column, left-aligned; no line limits.

Width check, iPhone 393 pt: 393 − 32 − 60 − 12 − 12 − 92 = 185 pt of text, about 24 characters
per line at 15 pt, two lines. The longest mock subtitle («Маленькие привычки каждый день», 30)
fits. On 320 pt (iPhone SE 1st gen is iOS 15, not supported; smallest is 375) there are 167 pt.

### 3.3 Shelf of rows, and the vertical shelf card

`Components/AppRowsSection.swift` (rewritten, name kept):
`AppRowsSection(title: String, apps: [StoreApp], meta: AppRowMeta = .none)`. Columns of three
`StoreAppRow`s paging sideways. Column width = container − 24 when there is more than one
column (the next column's icons peek), full width otherwise. Snaps by column on iOS 17+, scrolls
freely on iOS 16. Header: `SectionHeader` with «Все» → `AppListRoute`. `AppListView` stays in
this file: large title, plain rows, same `meta`.

`Features/AppDetail/AppShelf.swift` / `AppShelfCard.swift` (package 5 restyles): vertical card,
icon `shelf` (76), name `rowSubtitle` semibold ≤2 lines (3 at accessibility sizes), subtitle
`.caption` secondary ≤2 lines, compact install button. Card width 132 scaled, gap 16. No
border overlay at the call site.

### 3.4 Featured (editorial) card

File: `Components/FeaturedCarousel.swift` (new). Replaces `Components/HeroCarousel.swift`
(deleted), including its iOS 16 `TabView` branch.

```swift
struct FeaturedCarousel: View { init(title: String, apps: [StoreApp]) }   // title = the feed section's title, e.g. «Выбор редакции»
struct FeaturedCard: View { init(app: StoreApp, eyebrow: String) }
```

The card is content, not a banner: what the app is, in full, plus the real thing to look at.

```
┌─ surface, radius 20, padding 16 ─────────────────────────┐
│ ВЫБОР РЕДАКЦИИ            overline, secondary  ┌────────┐ │
│ [icon 88]                                      │ screen │ │
│                                                │ shot   │ │
│ Focus Notes               cardTitle, ≤2 lines  │ 116 w  │ │
│ Спокойное пространство    rowSubtitle,         │ top-   │ │
│ для идей                  secondary, ≤3 lines  │ aligned│ │
│ [ Получить ]              compact button       │ clipped│ │
└────────────────────────────────────────────────┴────────┴─┘
```

- Left column takes the remaining width. Right: `app.featureImageURL` (the listing's first
  screenshot, portrait) at 116 pt wide, aspect-fill, top-aligned, radius 12 on its top corners,
  running to the card's bottom edge and clipped by the card. No gradient over it, no text over
  it.
- No `featureImageURL`: no right column; the text gets the full width. Never a placeholder
  picture, never an oversized symbol.
- Accessibility sizes: the screenshot is hidden; the text gets the full width.
- Card height: all cards in the carousel are as tall as the tallest (`HStack`, not lazy; the
  server sends at most 7), minimum 208.
- Carousel: horizontal scroll, card width = container − 24 with more than one card (the next
  card peeks 8 pt past the 16 pt gap), full width with one. Snaps per card on iOS 17+
  (`viewAlignedScrolling()`), free scroll on iOS 16. **No page dots** (the peek says there is
  more). No scale or parallax while paging.
- The whole card except the button is a `NavigationLink(value: AppRoute(app, from: "hero"))`
  with `PressableStyle(scale: 0.98)`. The icon is the zoom source.
- VoiceOver: one element for the link, «<eyebrow>. <name>. <subtitle>», trait button; the
  install button is its own element.

### 3.5 Section header

File: `Components/SectionHeader.swift` (new). Replaces the five hand-built title rows
(`AppRowsSection.swift:12-25`, `FeedScreen.swift:85-110, 166-168`,
`ManagerImportsSection.swift:10-18`, `ManagerView.swift:127-135`) and `detailSectionTitle()`.

```swift
struct SectionHeader<Destination: Hashable>: View {
    init(_ title: String, count: Int? = nil) where Destination == Never
    init(_ title: String, count: Int? = nil, seeAll value: Destination)   // «Все» pushes `value`
}
```

Title `sectionTitle`, wraps, `.isHeader`. Optional count after the title in `sectionTitle`
weight regular, `.secondary` (not right-aligned across the screen). «Все» on the right:
`buttonCompact`, `accent`, 44 pt hit area, accessibility label «Все: <title>». No chevron next
to the title. Side padding `standard` is the caller's.

### 3.6 Screen title and account button

File: `Components/StoreToolbar.swift` (new). Replaces `Components/StoreHeader.swift` (deleted
in package 6 once no tab uses it) and removes the need for `navigationBarHiddenCompat()` and
`swipeBackEnabled()` on tab roots.

```swift
extension View {
    /// On each tab's root: large title, canvas background, the account button.
    func storeScreen(_ title: String) -> some View
}
struct AccountToolbarButton: View   // identifier "account-button", label «Аккаунт»
```

`storeScreen` applies `.navigationTitle(title)`, `.navigationBarTitleDisplayMode(.large)`,
`.background(AppPalette.canvas)`, and one `ToolbarItem(placement: .topBarTrailing)` with
`AccountToolbarButton`. The button is a plain toolbar `Button` whose label is
`Image(systemName: "person.crop.circle")`; signed in with a known name it is
`person.crop.circle.fill`. No background of ours: iOS 26+ draws its glass circle, iOS 16–25
draws a plain tinted glyph. It opens `router.sheet = .account`.

Titles: «Главная», «Каталог», «Мои приложения», «Поиск». Pushed lists use the section or
category title, large. The app page is inline (§4.5).

The logo leaves the tabs. It appears in the account sheet footer and the update sheet.

The bell leaves the header. Ready-to-install builds are shown where the customer acts on them:
a badge on the «Мои» tab and the first section of that screen (§4.4, §4.7).

### 3.7 Empty, error, loading

Files: `Components/StateContainerView.swift` (kept API, restyled),
`DesignSystem/Compat.swift` `UnavailableView` (kept), `Components/SkeletonRows.swift`
(reshaped).

- `UnavailableView` keeps using `ContentUnavailableView` on iOS 17+. The iOS 16 fallback
  matches it: symbol 48 pt `.secondary`, title `.title3.bold()`, description `rowSubtitle`
  `.secondary`, 12 pt gaps, 32 pt side padding.
- Buttons inside use `.buttonStyle(.capsule(.filled))` for the way forward and
  `.capsule(.tinted)` for the other one.
- Copy (plain, says what to do):

| State | Title | Description | Buttons |
|---|---|---|---|
| `.empty` (generic) | Здесь пока пусто | — | — |
| `.offline` | Нет сети | Проверьте интернет и попробуйте ещё раз. | Повторить (filled) |
| `.unauthorized` | Нужен вход | Войдите, чтобы продолжить. | Войти (filled, `state-sign-in`), Повторить (tinted) |
| `.expired` | Сеанс истёк | Войдите снова, чтобы продолжить. | Войти (filled, `state-sign-in`), Повторить (tinted) |
| `.failed` | Не получилось загрузить | Попробуйте позже. Код запроса: <id> (when known) | Повторить (filled) |
| Search, no results | system `ContentUnavailableView.search` / the existing iOS 16 text | | |

- Loading: skeletons shaped like what replaces them. `SkeletonRows`: icon 60, two lines,
  a 92×32 capsule, row height 76, colour `fill`. `FeedSkeleton`: a 208 pt `card`-radius block,
  a 180×20 title bar, three skeleton rows. Shimmer highlight white at 35%, off under Reduce
  Motion. `ProgressView("Загрузка…")` remains only where no shape is known.
- Paging footer in lists: two skeleton rows while loading; on failure a tinted capsule
  «Не удалось загрузить. Повторить»; at the end «Это все: 223 приложения» in `meta`,
  `.secondary` (not tertiary).

### 3.8 Banners

File: `Components/InlineBanner.swift` (new). Replaces the bodies of `StaleDataBanner`,
`SubscriptionExpiryBanner` and `AppDetailErrorNotice` (the three types stay as thin wrappers
so call sites and identifiers do not move).

```swift
struct InlineBanner<Action: View>: View {
    enum Tone { case neutral, warning, critical }
    init(tone: Tone = .neutral, systemImage: String, title: String, message: String? = nil,
         onDismiss: (() -> Void)? = nil, @ViewBuilder action: () -> Action)
}
```

`surface` background, radius `control` (12), padding 12, no border. Glyph in `.secondary`
(neutral), `warning`, or `negative`. Title `rowSubtitle` semibold, message `meta` secondary,
both wrap. Action (a compact capsule) sits to the right when it fits (`ViewThatFits`), under
the text otherwise. Dismiss: `xmark`, 44×44 hit area, label «Скрыть до завтра».

- Stale data: neutral, `wifi.slash`, «Нет сети. Показываем сохранённое.»
- Subscription: warning (`clock.badge.exclamationmark`) or critical
  (`exclamationmark.circle.fill`), existing titles, action «Продлить» (`.capsule(.filled)`,
  `subscription-renew`).
- App page load error: neutral, action «Повторить» (`.capsule(.tinted)`).

### 3.9 Chips and segmented choice

File: `Components/FilterChip.swift` (new). Replaces `chip(...)` and `ChipFace` in
`CatalogView.swift`, and the two hand-built capsule pickers (`CatalogView.swift:144-172`,
`ManagerView.swift:85-113`, `SearchView.swift:107-140`).

- `FilterChip(title:systemImage:isSelected:action:)`: capsule, visual height 34, padding 14,
  font `buttonCompact`. Unselected: `fill` background, `.primary` text. Selected: `accentFill`
  background, `onAccent` text. 44 pt hit height. `.isSelected` trait.
- Two- or three-way exclusive choices use the system `Picker` with `.pickerStyle(.segmented)`:
  catalog kind (Все / Приложения / Игры) and search listing (Обновлено / Новое). To keep the
  UI-test identifiers, each segment's `Text` carries `.accessibilityIdentifier("kind-…")`;
  if XCUITest cannot find them on the segmented control, package 3 updates the two tests to
  `app.segmentedControls.buttons["Игры"]` instead of dropping the system control.

### 3.10 Search field

File: `Components/SearchField.swift` (new). Replaces `searchField` in `SearchView.swift:82-104`.

`SearchField(text: Binding<String>, prompt: String, isFocused: FocusState<Bool>.Binding)`:
height 44 (scaled), `fill` background, radius `control`, `magnifyingglass` in `.secondary`,
clear button `xmark.circle.fill` with a 44 pt hit area and label «Очистить», identifier
`search-field` on the `TextField`. While focused, a text button «Отмена» (`accent`) appears to
its right and clears and unfocuses. `.submitLabel(.search)` with `.onSubmit` that drops focus.

### 3.11 Formatting helpers

File: `DesignSystem/Formatters.swift` (new).

```swift
enum RelativeDate {
    /// «сегодня», «вчера», «2 дн. назад», «3 нед. назад», «5 мес. назад», «больше года назад».
    static func short(_ date: Date, now: Date = .now, calendar: Calendar = AppDetailFormat.russianCalendar) -> String
}
enum Plural {
    static func apps(_ count: Int) -> String      // «223 приложения» (moves from CatalogView.count)
}
```

Day difference by calendar days, like `AppDetailFormat.age`: ≤0 сегодня, 1 вчера, 2–6 «N дн.
назад», 7–29 «N нед. назад» (N = days / 7), 30–364 «N мес. назад» (N = min(11, days / 30)),
≥365 «больше года назад». Unit-tested in `StorefrontTests/RelativeDateTests.swift`.

### 3.12 Inventory: old → new

| Existing file | Fate | Owner |
|---|---|---|
| `DesignSystem/AppPalette.swift`, `AppSpacing.swift` | Rewritten per §2 | P1 |
| `DesignSystem/BrandBackdrop.swift` | P1: backdrop draws nothing, glass helpers become opaque shims. P6: file deleted | P1, P6 |
| `DesignSystem/Motion.swift` | `scrollReveal` removed (P1 makes it a no-op, P6 deletes), `RowPressStyle` added | P1, P6 |
| `DesignSystem/Compat.swift` | `scrollShrink` removed (same two steps); iOS 16 `UnavailableView` restyled | P1, P6 |
| `DesignSystem/SwipeBackEnabler.swift` | Deleted in P6 (no screen hides the navigation bar any more) | P6 |
| `DesignSystem/ZoomTransition.swift`, `Compat+Detail.swift` | Kept; `detailSectionTitle` removed in P5 | P5 |
| new `DesignSystem/Theme.swift` (`AppRadius`, `IconSize`, `Font` tokens), `ButtonStyles.swift`, `Chrome.swift`, `Formatters.swift` | New | P1 |
| `Components/AppActionButton.swift` | Rewritten on `InstallButton` | P1 |
| `Components/AppIconView.swift` | Border built in, neutral loading placeholder, radius token | P1 |
| `Components/StoreAppRow.swift`, `AppRowsSection.swift`, `SkeletonRows.swift`, `StateContainerView.swift`, `StaleDataBanner.swift`, `SubscriptionExpiryBanner.swift`, `InstallProgress.swift` | Rewritten per §3 | P1 |
| `Components/HeroCarousel.swift` | Deleted; `FeaturedCarousel.swift` replaces it | P1 |
| `Components/StoreHeader.swift` | Kept working until tabs migrate; deleted in P6 | P6 |
| `Components/BrandMark.swift`, `CachedImage.swift` | Unchanged | — |
| `Components/ScreenshotMockView.swift` | Restyled to tokens (radius 20, flat colour) | P5 |
| new `Components/InstallButton.swift`, `AppRowLayout.swift`, `SectionHeader.swift`, `StoreToolbar.swift`, `InlineBanner.swift`, `FilterChip.swift`, `SearchField.swift`, `StoreDestinations.swift` (moved out of `FeedScreen.swift`) | New | P1 |

---

## 4. Screens

Common to every tab root: `NavigationStack { ScrollView { … } .storeScreen("…") … }`.
`ScrollView` content is a `LazyVStack(alignment: .leading, spacing: AppSpacing.generous)` with
bottom padding `generous`. No `BrandBackdrop`, no `StoreHeader`, no hidden navigation bar.

### 4.1 Tab bar (`App/StorefrontTabView.swift`, `App/StorefrontTab.swift`)

| Tab | Label | Symbol | Was |
|---|---|---|---|
| `.home` | Главная | `house.fill` | `sparkles.rectangle.stack.fill` |
| `.catalog` | Каталог | `square.grid.2x2.fill` | same |
| `.manager` | Мои | `arrow.down.app.fill` | «Менеджер» |
| `.search` | Поиск | `magnifyingglass` (role `.search` on iOS 18+) | same |

The «Мои» tab carries `.badge(n)`, n = `installations.pendingNotifications.count` (ready to
install and not yet seen); 0 shows no badge. The enum case stays `.manager` (deep links,
`-demoTab manager`).

`StoreSheet.notifications` stays as a case so `-demoTab notifications` and old call sites
resolve, but presenting it sets `router.selectedTab = .manager` and clears the sheet.
`Features/Account/NotificationsSheet.swift` is deleted.

### 4.2 Главная (`Features/Feed/FeedScreen.swift`)

Top to bottom:

```
Главная                                         (account)
[ subscription banner ]            only when the notice applies
[ stale banner ]                   only offline with cached data
◀ Featured cards ▶                 feed section kind "featured"; title becomes the eyebrow
Недавно обновлённые           Все  section id "recently_updated" → AppRowsSection(meta: .updated)
  row · row · row │ peek
Новые                         Все  section id "new" → AppRowsSection(meta: .added)
  row · row · row │ peek
(any other "carousel" section)     AppRowsSection(meta: .none), server's title
Категории                          section kind "categories"
  tiles, two rows, sideways
Весь каталог                    ›  one row, switches to the Каталог tab
```

Changes and why:

- Large title and account button replace the 86 pt header. The first content starts about
  60 pt higher.
- The hero becomes `FeaturedCarousel` (§3.4): full subtitle, real screenshot, no decorative
  symbol, no gradient.
- Shelves say when: «Версия 3.4.0 · обновлено 2 дн. назад» under recently updated apps,
  «Добавлено 5 дн. назад» under new ones. The dates exist since `3ae5a56`.
- «Все приложения» with its own sort menu, «Фильтры» button and endless list
  (`FeedScreen.swift:83-117`) is removed. It duplicated the Каталог tab inside Главная, loaded
  a second paged list on every launch, and its «Фильтры» button jumped tabs. In its place, the
  last element is one row: title «Весь каталог» (`rowTitle`), subtitle `Plural.apps(total)`
  when a feed section or cached count gives it, chevron, 60 pt min height, `surface` card
  radius 20. Tap: `router.selectedTab = .catalog`. `allApps` and its `.task` are deleted.
- Category tile: `surface`, radius `control`, height by content (min 60), width 200 scaled.
  Glyph in `accent` (no coloured square, no gradient), title `rowSubtitle` semibold ≤2 lines,
  count `meta` secondary. Two rows in a `LazyHGrid`, gap 8.
- Section titles come from the server and are shown as sent.
- Loading: `FeedSkeleton`. Empty feed (`sections` empty): generic empty state plus the
  «Весь каталог» row. Errors: `StateContainerView`.
- Pull to refresh reloads the feed.

`Features/Feed/CategoryAppsView.swift`: large title = category title, subtitle line under it
when present (`rowSubtitle`, secondary), `CatalogAppList`, `SortMenu(inToolbar: true)` in the
toolbar. Only token changes.

### 4.3 Каталог (`Features/Catalog/CatalogView.swift`) and Поиск (`Features/Search/SearchView.swift`)

**Каталог**

```
Каталог                                  (sort) (account)
223 приложения                     meta, secondary, under the title, scrolls away
┌ pinned ──────────────────────────────────────────────┐
│ [ Все | Приложения | Игры ]        system segmented   │
│ (Все категории)(Продуктивность)(Фото и видео) →  chips│
└───────────────────────────────── hairline ────────────┘
row
row
…                                  paged, skeleton footer
```

- Sort moves into the navigation bar: `SortMenu(inToolbar: true)` as a second
  `topBarTrailing` item, left of the account button. Label stays
  «Сортировка: <current>» for VoiceOver.
- The filter bar stays a pinned section header. Its background is opaque `canvas` at all
  times, with a `separator` hairline along its bottom edge. The gradient fade
  (`CatalogView.swift:131`) and the `filtersPinned` geometry tracking are deleted.
- Chips use `FilterChip`. «Все категории» first.
- Rows: `StoreAppRow(meta: .none)` for sort Популярные and По алфавиту, `.updated` for
  Обновлённые, `.added` for Новые. `CatalogAppList` gains `meta: AppRowMeta = .none`; its
  existing initialiser keeps working.
- Category load failure is no longer silent: categories reload on pull-to-refresh (§6, item 11).
- The count line is `Plural.apps(total)`; while unknown the line keeps its height (a space).

**Поиск**

```
Поиск                                           (account)
[ 🔍 Приложения, игры, издатели        ] Отмена
[ Обновлено | Новое ]              system segmented, hidden while a query is typed
row with meta                      «Версия 3.4.0 · обновлено 2 дн. назад» / «Добавлено 5 дн. назад»
row with meta
…
```

- Title «Поиск» (the screen had none). `SearchField` (§3.10) directly under it.
- The count pills in the picker («13», «13») are removed: both lists are the whole catalog, so
  both numbers are always the catalog total.
- «Обновлено» → `CatalogAppList(model: updated, meta: .updated)`; «Новое» →
  `CatalogAppList(model: newest, meta: .added)`.
- While a query is typed: results as `StoreAppRow(meta: .none)`; skeleton rows during the
  debounce; `SearchUnavailableView(text:)` with the trimmed term when nothing is found.
- Fixes folded in: lists reload when the signed-in user changes, `resumeIfStuck` on
  re-appearance, the keyboard's «Найти» drops focus (§6, items 1, 13).

### 4.4 Мои приложения (`Features/Manager/*`)

The screen answers, in order: what needs me now, what can be updated, what I have, and how do
I add my own file.

```
Мои приложения                                  (account)

В процессе  2                      only when not empty
  [icon] Заметки Про                         (ring)
         Подписываем…
  [icon] Tempo                          [ Установить ]   filled
         Готово к установке
  [icon] Orbit Mail                     [ Повторить ]
         Не удалось подготовить

Обновления  1                      only when not empty
  [icon] Habit Garden                   [ Обновить ]
         Версия 2.1 · обновлено 2 дн. назад

На этом iPhone  5
  [icon] Focus Notes                    [ Заново ]
         Версия 1.0.0 · загружено 30 сент.
  …

Импорт IPA
  (uploads and imports, when there are any, as rows)
  ┌ surface card ──────────────────────────────────────┐
  │ [folder]  Файл с iPhone                          › │
  │           Из Файлов или через «Поделиться»         │
  │ ───────────────────────────────────────────────── │
  │ [link]    По ссылке                              › │
  │           Прямая ссылка, Dropbox или Google Диск   │
  └────────────────────────────────────────────────────┘
  Импортируя файл, вы подтверждаете, что вправе его
  устанавливать. Импорт видите только вы.          meta, secondary
```

Changes and why:

- The customer's own apps come first. The two 190 pt import cards with their decorative icon
  pipelines (`ManagerImportCard.swift`) become two rows in one card at the bottom:
  `AppRowLayout`-like rows with a 28 pt `accent` glyph (no tile), title `rowTitle`, one-line
  description `rowSubtitle` secondary (wraps), chevron. `ManagerImportCard.swift` is deleted.
  The legal sentence is kept once, under the card.
- The filter capsule (Все / В процессе / Загружено) is replaced by sections. A section with no
  items is not drawn.
- Section membership, from the live installation
  (`installations.installations[appID] ?? libraryItem`), one row per app ID (dedupe, §6 item 3):
  - **В процессе**: status `preparing`, `readyToInstall`, `authorized`, `manifestFetched`,
    `failed`, `expired`. Order: ready first, then preparing, then failed.
  - **Обновления**: delivered, and the catalog says `updateAvailable` for that app (below).
  - **На этом iPhone**: delivered, no update. Newest `deliveredAt` first.
- Rows are `AppRowLayout` with `AppIconView`, and `AppActionButton(app:)` as trailing. The
  status line follows §3.2. Meta: «Версия <v> · загружено <d MMM>» (date from `deliveredAt`,
  `ImportDates.parse`, `ru_RU`), or for updates the `.updated` meta of the catalog app.
  The green check badge on the icon is removed (the section title says it).
- Rows open the app page: `NavigationLink(value: AppRoute(app, from: "library"))` with the
  catalog's `StoreApp` when known, else `StoreApp.loading(id:)`.
- Wording stays honest: the section is «На этом iPhone» and the date says «загружено», because
  the server only knows the file was delivered.
- Arriving on this tab marks the ready items as seen
  (`installations.clearNotifications(readyIDs)`), which clears the tab badge. The rows stay.

**Where update state comes from.** New `Features/Manager/LibraryModel.swift`
(`ObservableObject`):

1. `GET /library` (as today).
2. Update state: page through `catalog.list(kind: .all, category: nil, sort: .updated,
   page: n, perPage: 50)` until every delivered library app ID has been seen, the list ends,
   or 6 pages. An app with a pending update was by definition updated recently, so it is on
   the first pages. Keep the matched `StoreApp`s by ID: they supply `installState`
   (`updateAvailable`), `iconURL`, `version`, `updatedAt`.
3. A library app not found in the catalog (unlisted, or an import) is shown from the library
   data alone, in «На этом iPhone».
4. Reload on: first appearance, signed-in user change, pull to refresh, return to the tab
   when the last load is older than 5 minutes.

The catalog pass failing does not fail the screen: the library shows without «Обновления».
When the backend adds update state to `/library` (§4.10), step 2 is skipped.

**Imports.** `ManagerImportsSection` keeps its logic. Rows use `AppRowLayout`: icon is a 60 pt
`fill` tile with an `accent` glyph (`shippingbox.fill`, `arrow.up.doc.fill`; failed:
`exclamationmark.triangle.fill` in `warning`), no gradient. Trailing: `InstallButton` for
installable imports and preparing ones; `ProgressRing` 24 pt for uploads with the percent in
the status line («Загрузка на сервер · 42 %»); «Повторить» as `.capsule(.tinted)`; delete as
a 44 pt `trash` button in `negative`. Status texts are unchanged except colour tokens.
Context menus and confirmation dialogs stay.

**States.**

- Signed out / expired: `StateContainerView` (`Войти`). The import section is hidden.
- Signed in, nothing at all: no sections; a block with title «Пока ничего не установлено»,
  text «Найдите приложение в каталоге. Оно появится здесь вместе с обновлениями.», button
  «Открыть каталог» (`.capsule(.filled)`, switches tab). The import section follows.
- Loading: `SkeletonRows(count: 4)` under a skeleton title bar.
- Offline with nothing cached: `StateContainerView` offline state.

The two import alerts (`ManagerView.swift:65-81`) stay.

### 4.5 App page (`Features/AppDetail/*`)

```
‹ Назад          [icon 28] Focus Notes            (share)     inline bar; the title shows only
                                                              after the header has scrolled away
[icon 112]  Focus Notes               title2 bold, wraps
            Спокойное пространство    rowSubtitle secondary, wraps
            для идей
            North Studio              rowSubtitle secondary (a link only when publisherURL exists)

[              ↓  Получить               ]                    large install button
  one-line note when not eligible

Клоны                                                         §4.6, only when installed

ПОПУЛЯРНОСТЬ │ ВОЗРАСТ │ КАТЕГОРИЯ │ РАЗМЕР │ …               facts strip, hairlines above/below
Предпросмотр                                                  screenshots, radius 20
Об этом приложении
Что нового
  История версий                                              surface card, radius 20
Информация                                                    surface card, radius 20
Похожие приложения
Ещё от издателя
```

Changes and why:

- **System navigation bar.** The hidden bar, the custom glass back button, the root
  `GeometryReader`, `StretchyBanner`, the banner's fade into the canvas, and
  `swipeBackEnabled()` are removed. The page uses `.navigationBarTitleDisplayMode(.inline)`
  with an empty title until the header's bottom edge passes the bar (`onScrolledPast`, kept),
  then a `ToolbarItem(placement: .principal)` fades in: `AppIconView` 28 + name (`rowSubtitle`
  semibold, 1 line; hidden from VoiceOver since the header already has the name). Swipe-back,
  the back button's glass on iOS 26, and its plain chevron on iOS 16–25 all come from the
  system.
- **No banner.** The banner was a cropped screenshot fading into white; the same screenshots
  are shown whole one screen lower. The header starts with the icon.
- **Share** moves to the toolbar (`ShareLink` with `square.and.arrow.up`, label «Поделиться»,
  identifier `detail-share`). The install button gets the full width.
- **Developer line** is `.secondary`. It is `accent` and tappable only when
  `app.publisherURL != nil` (opens the site). Today it is accent-coloured and does nothing.
- **Icon** 112, no shadow. Header layout at accessibility sizes: icon above titles (as today).
- **Install bar** (`InstallBar.swift`): unchanged behaviour (appears when the header's button
  scrolls away), restyled: capsule, `floatingBarBackground()`, icon 44, name `rowSubtitle`
  semibold, compact `AppActionButton`. This is the one custom glass surface (§2.8).
- **Facts strip**: labels `overline` in `.secondary` (not tertiary), values `.title3.bold()`
  `.secondary`, captions `.caption2` `.secondary`.
- **Screenshots**: radius `card` (20), no shrink while scrolling, snap on iOS 17+. Viewer
  unchanged except the close button: 44 pt circle, `.ultraThinMaterial` in a dark scheme on
  all versions (it is over content in a full-screen cover; system chrome is not available
  there).
- **Text sections**: titles via `SectionHeader`. «Ещё» / «Свернуть» get a 44 pt hit height.
  «Без описания изменений» is `.secondary`.
- **Info card / version history**: `surface`, radius `card`. Link rows: 44 pt min height,
  trailing glyph in `.secondary`.
- **Skeletons** follow the new shapes (no banner block, 112 icon, 50 pt button capsule,
  radius 20 screenshots).
- The page reloads on appearance only when it has no detail yet (§6, item 15).

### 4.6 App clones (`Features/Clones/*`, `Core/Clones/*`, all new)

Built against a protocol and a mock; the backend does not exist yet
(`2026-11-27-app-clones-design.md`). In Release builds the section is off
(`CloneFeature.isEnabled == false`) until the backend ships. In DEBUG the launch argument
`-clonesMock` turns it on with `MockCloneService`.

**Model and service** (`Core/Clones/`):

```swift
struct AppClone: Identifiable, Hashable, Sendable {
    let id: String
    let appID: String
    let number: Int
    var name: String
    var iconURL: URL?            // nil = the original icon
    var installState: InstallState
    var version: String?
    var installedAt: Date?
}

struct CloneList: Sendable {
    var clones: [AppClone]
    var nextNumber: Int          // server-owned; numbers are never reused
    var canCreate: Bool
    var blockedReason: String?   // shown instead of the hint when canCreate is false
}

enum CloneIcon: Sendable { case original, picture(Data) }   // 1024×1024 PNG

protocol CloneService: Sendable {
    func list(appID: String) async throws -> CloneList
    func create(appID: String, name: String, icon: CloneIcon) async throws -> AppClone   // also starts preparing
    func update(cloneID: String, name: String, icon: CloneIcon?) async throws -> AppClone
    func delete(cloneID: String) async throws
    func prepare(cloneID: String) async throws -> AppClone      // install, reinstall, update
    func refresh(cloneID: String) async throws -> AppClone      // poll while preparing
    func installLink(cloneID: String) async throws -> URL       // readyToInstall → itms-services
}
```

`MockCloneService` (actor, DEBUG only): in-memory; a created or prepared clone moves
`preparing(0.05)` → `preparing(…)` → `readyToInstall` over about 6 seconds of `refresh` calls;
`installLink` flips it to `delivered`. Seeded for app `focus-notes` when `-clonesMockSeeded`
is passed: «Focus Notes 2» (`delivered`), «Работа» (`updateAvailable`, custom icon colour),
`nextNumber` 4.

`CloneStore` (`ObservableObject`, one per app page): holds `LoadState<CloneList>`, polls
`refresh` every 2 s for clones in `.preparing`, opens the install link when a clone the
customer just started becomes ready (same rule as `autoInstall`), exposes
`act(on: AppClone)` with the same state → action mapping as
`InstallationCoordinator.act(on:)`. It does not touch `InstallationCoordinator`: the live
install path is not changed until the backend lands; folding clones into the coordinator's
"install target" is the follow-up named in the clones spec.

**Section on the app page** (`Features/Clones/ClonesSection.swift`). Shown when
`CloneFeature.isEnabled`, the user is signed in, and the coordinator's state for the app is
`.delivered` or `.updateAvailable` (the app is on this device). Placed directly under the
install button.

```
Клоны
┌ surface, radius 20 ─────────────────────────────────────┐
│ [icon 44] Focus Notes 2                     [ Заново ]  │
│           Версия 3.4.0 · установлен 3 дн. назад          │
│ ─────────────────────────────────────────────────────── │
│ [icon 44] Работа                            [ Обновить ]│
│           Доступно обновление                            │
│ ─────────────────────────────────────────────────────── │
│ [icon 44] Focus Notes 4                        (ring)    │
│           Подписываем…                                   │
│ ─────────────────────────────────────────────────────── │
│  ＋  Создать клон                                        │
└──────────────────────────────────────────────────────────┘
Отдельные копии со своими аккаунтами. Уведомления в клонах
не приходят.                                    meta, secondary
```

- Rows: `AppRowLayout(iconSize: IconSize.small)`; icon is the clone's picture or the app's
  icon; trailing `InstallButton(state: clone.installState, subject: clone.name)`. Status line
  per §3.2, plus «Доступно обновление» (neutral) for `updateAvailable`.
- Tapping a row (not its button) opens the sheet in edit mode.
- Last row «Создать клон»: `plus` glyph in `accent`, title in `accent`, 44 pt min height,
  `RowPressStyle`. When `canCreate` is false it is disabled and the footnote shows
  `blockedReason` (for example «Сначала обновите приложение — после этого можно создавать
  клоны.»).
- No clones yet: the card has only the «Создать клон» row; the footnote stays.
- Loading: two 44 pt skeleton rows. Load error: `InlineBanner` neutral with «Повторить».
  A failed list never hides the rest of the page.

**Sheet** (`Features/Clones/CloneSheet.swift`), `.presentationDetents([.large])`, in a
`NavigationStack`:

```
Отмена                 Новый клон
                    ┌───────────┐
                    │ icon 96   │        tap → photo picker
                    └───────────┘
                   Сменить значок        text button, accent, 44 pt
                Вернуть оригинальную     only when a picture is chosen
┌ surface, radius 12 ──────────────────────────────────┐
│ Название     Focus Notes 2                        ⓧ │
└───────────────────────────────────────────────────────┘
Отдельное приложение со своим аккаунтом. Уведомления в
клонах не приходят.                       meta, secondary
(error line, negative, when the request failed)

[                  Установить                  ]        large filled, pinned above the keyboard
```

- Name prefilled «<App name> <nextNumber>», selected-all on first focus is not required; the
  field is not auto-focused (the default name is usually right). Limit 30 characters after
  trimming; over the limit input is cut and a counter «30/30» shows in `meta`. Empty after
  trimming disables the button.
- Icon: `PhotosPicker(selection:matching: .images)` (PhotosUI, iOS 16+, no photo-library
  permission prompt). After a pick, push `SquareCropView`: the picture aspect-filled in a
  square viewport as wide as the screen minus 32, pinch and drag to place (clamped so the
  square is always covered), buttons «Отмена» / «Готово». Output is rendered with
  `UIGraphicsImageRenderer` at 1024×1024, PNG; if the PNG exceeds 5 MB, JPEG at 0.9.
  A source smaller than 180 px on its short side is refused with
  «Картинка слишком маленькая. Нужна от 180 × 180.»
- «Установить»: shows a spinner, calls `create`, on success dismisses; the new row shows the
  ring and the system install prompt comes when the build is ready. On failure the sheet stays
  and the error line says why (`InstallationCoordinator.message(for:)` wording for known
  codes, else «Не получилось создать клон. Попробуйте ещё раз.»).
- Edit mode (opened from a row): title «Клон», same fields, button «Сохранить», hint
  «Новое название и значок появятся после переустановки клона.», and at the bottom a
  destructive text button «Убрать из списка» with a confirmation dialog: «Убрать «<name>» из
  списка?» / «Значок останется на экране «Домой». Удалите его там, как обычное приложение.»
- VoiceOver: the icon is a button «Значок клона. Сменить»; the crop view offers
  adjustable-free defaults (centre crop) so «Готово» works without gestures.

### 4.7 Notifications

The sheet is removed (§3.6, §4.1). Its three jobs move:

| Job | New home |
|---|---|
| "Something is ready" signal on every tab | Badge on the «Мои» tab |
| List of ready builds, tap to install | «В процессе» section, filled «Установить» |
| Clear | Visiting the tab clears the badge; rows leave when installed |

The local notification's tap already opens this tab (`StorefrontApp.swift:45-48`). The
permission row stays in the account sheet.

### 4.8 Account sheet (`Features/Account/*`)

System grouped `List` (native on every iOS version; no custom chrome). Changes are structure
and copy.

```
                 Аккаунт                         Готово
[ subscription banner ]                    when the notice applies
┌─────────────────────────────────────────────────────┐
│ (А)  Анна Смирнова                                › │   avatar 56: initial on accentFill
│      anna@example.com                               │
└─────────────────────────────────────────────────────┘
┌─────────────────────────────────────────────────────┐
│ Подписка                       Активна до 12 дек. › │   value in negative when expired
└─────────────────────────────────────────────────────┘
┌─────────────────────────────────────────────────────┐
│ Уведомления                              Включены   │
│ Открывать установку сразу                    (  •)  │
└─────────────────────────────────────────────────────┘
  Готовое приложение ждёт в «Моих приложениях», если выключено.
┌─────────────────────────────────────────────────────┐
│ Данные и хранилище                                › │
│ Настройки iOS                                     ↗ │
└─────────────────────────────────────────────────────┘
Помощь
┌─────────────────────────────────────────────────────┐
│ Поддержка                                         ↗ │
│ Восстановление Ru App Store                       ↗ │
│ Конфиденциальность                                ↗ │
└─────────────────────────────────────────────────────┘
              [logo 28]  Ru App Store 1.8 (42)
```

- Close is a text button «Готово» in `.confirmationAction` (was an `xmark` glyph).
- Rows have no leading icons (today some have, some do not). Titles are `.primary`. Rows that
  leave the app end in `arrow.up.right` in `.secondary`; rows that push end in the system
  chevron. No full-row blue text.
- Profile row: second line is the e-mail (was the filler «Информация об аккаунте и настройки»).
- «Подписки» → «Подписка» with its state as the value.
- `StoreSettingsView` is removed: its one toggle and one button move into the sheet. The
  DEBUG `DiagnosticsSection` moves to the bottom of `DataStorageView`.
- Footer shows version and build.
- `AccountDetailView`, `SubscriptionView`, `DataStorageView`: same content; destructive and
  link colours from tokens; «Код скопирован» resets after 2 seconds.

**Signed out** (`SignInSection.swift`): the site hand-off is the main path (one tap, no
password), so it leads.

```
Вход
┌─────────────────────────────────────────────────────┐
│ [            Войти через сайт             ]         │   large filled
│ Откроется Safari. Пароль вводить не нужно, если вы   │   meta, secondary
│ уже вошли на сайте.                                  │
└─────────────────────────────────────────────────────┘
или по почте и паролю
┌─────────────────────────────────────────────────────┐
│ Эл. почта                                            │
│ Пароль                                               │
│ [                 Войти                  ]           │   large tinted
└─────────────────────────────────────────────────────┘
Нет аккаунта? Создайте его на сайте.
```

Error text in `negative`; the expired-session label in `warning`. When `portalURL` is nil the
first block is absent and «Войти» is filled.

### 4.9 Update sheet and first-run states

`UpdateAvailableSheet.swift`: `BrandMark(size: 64)` instead of the SF Symbol; title
«Доступно обновление» (`sectionTitle`); the existing sentence; «Обновить» as
`.capsule(.filled, size: .large)` (`update-sheet-update`); the second button reads «Не сейчас»
(was «Спасибо») as `.capsule(.tinted, size: .large)`. Medium detent.

There is no onboarding flow and none is added: a fresh install signs in by the embedded claim
or the Safari hand-off (`StorefrontApp.signInAutomaticallyOnce`). The states a new or
signed-out customer meets are all covered above: catalog browsing works signed out with «Войти»
on install buttons; «Мои приложения» shows the sign-in state; the «Сеанс истёк» and «Вход по
ссылке» alerts stay system alerts.

### 4.10 Optional backend additions (not blocking)

1. `GET /library` items gain `update_available: bool` and `latest_version: string|null`. The
   app then skips the catalog pass in §4.4. Decode as optionals.
2. `AppSummary` / `AppDetail` gain `open_url: string|null` (a URL scheme that launches the
   app). The app then shows «Открыть» for delivered apps (`canOpen`).
3. `docs/api/examples/apps-list.json` and `storefront-feed.json` gain
   `latest_version.published_at` and `added_at` so mock screenshots show the meta lines
   (package 3 does this to the fixtures; it is data the newer server already sends).

---

## 5. iOS 16–18 rules

The deployment target is 16.0, so the compiler rejects any unguarded newer API: **a clean
build is the availability check.** Never raise the target, never silence it with
`@available` on a whole view to avoid writing a fallback. Every newer API goes through a
wrapper in `DesignSystem/Compat.swift` or `Chrome.swift` with the fallback beside it.

| API | Since | Where | Required fallback |
|---|---|---|---|
| `glassEffect(_:in:)` | 26 | `Chrome.floatingBarBackground()` only | `.regularMaterial` capsule + hairline + `floating` shadow |
| `tabBarMinimizeBehavior` | 26 | `StorefrontTabView` (`MinimizingTabBar`) | none (bar stays) |
| `GlassButtonStyle` (`.glass`, `.glassProminent`), `safeAreaBar`, `scrollEdgeEffectStyle`, `backgroundExtensionEffect`, `ToolbarSpacer`, `sharedBackgroundVisibility`, `tabViewBottomAccessory`, `searchToolbarBehavior` | 26 | **not used** | — |
| `Tab(_:systemImage:value:role:)` | 18 | `StorefrontTabView` | `.tabItem` + `.tag` branch (exists); the badge is applied in both branches |
| `toolbarVisibility(_:for:)` | 18 | no longer needed (no hidden bars) | delete `navigationBarHiddenCompat` in P6 |
| `matchedTransitionSource`, `navigationTransition(.zoom)` | 18 | `ZoomTransition.swift`, screenshot viewer | plain push / cover |
| `onScrollGeometryChange` | 18 | `Compat.onScrolledPast` | preference-key offset (exists) |
| `onGeometryChange(for:of:action:)` with `(old, new)` | 18 | **not used**; the one-value form is back-deployed to 16 and is the only one allowed | — |
| `presentationSizing`, `MeshGradient` | 18 | not used | — |
| `ContentUnavailableView` | 17 | `Compat.UnavailableView`, `SearchUnavailableView` | hand-built stack (§3.7) |
| `onChange(of:initial:_:)` two-value | 17 | `Compat.onChangeCompat` | `onChange(of:perform:)` + `onAppear` |
| `sensoryFeedback` | 17 | `Compat.selectionFeedback`, `OutcomeFeedback` | silent |
| `contentTransition(.numericText(value:))` | 17 | `Compat.numericTransition` | `.numericText()` |
| `contentMargins`, `containerRelativeFrame`, `scrollTargetBehavior`, `scrollTargetLayout` | 17 | `Compat.horizontalContentMargins`, `horizontalContainerWidth`, `viewAlignedScrolling`, `scrollTargetLayoutCompat` | safe-area insets, screen width, free scrolling |
| `scrollPosition(id:)`, `visualEffect`, `scrollTransition` | 17 | **removed** with the hero carousel, parallax and scroll reveals | — |
| `symbolEffect`, `.blurReplace`, `withAnimation(_:completionCriteria:_:completion:)`, `Animation.smooth` | 17 | `AppActionButton`, `InstallProgress` | static symbol, opacity+scale, `Task.sleep` then creep (exists) |
| `CoordinateSpace.scrollView` | 17 | removed with parallax | named coordinate space |
| `scrollClipDisabled`, `listSectionSpacing`, `toolbarTitleDisplayMode`, `searchable(text:isPresented:)` | 17 | not used | — |
| `presentationBackground`, `presentationCornerRadius`, `scrollBounceBehavior` | 16.4 | **not used** (16.0–16.3 devices exist) | — |
| `PhotosPicker`, `Transferable.loadTransferable`, `ViewThatFits`, `AnyLayout`, `Grid`, `NavigationStack`, `presentationDetents`, `ShareLink`, `PasteButton`, `LabeledContent`, `scrollDismissesKeyboard`, `scrollIndicators`, `lineLimit(_:reservesSpace:)`, `Color.gradient` | 16 | free to use | — |

Look-and-feel rules for iOS 16–18 (they are 5.5% of devices, and they are paying customers):

- Large titles collapse into an opaque bar; the pinned catalog filter bar sits directly under
  it with its hairline. Nothing of ours is translucent, so there is nothing to mis-render.
- Horizontal shelves scroll freely on iOS 16 (no snapping). Card and column widths come from
  `horizontalContainerWidth`, never from a hard-coded screen width.
- No zoom transition before iOS 18: the default push.
- The reviewer checks the fallback visuals with `-legacyChrome` (§2.8) on the iOS 27
  simulator, and by reading each `#available` branch. If an iOS 17 or 18 simulator runtime is
  installed later, repeat the package screenshots there; it is not a gate.

---

## 6. Bugs and UX defects found

Ranked by customer impact. Line numbers are as of commit `3ae5a56`.

| # | Where | What is wrong | Fix | Pkg |
|---|---|---|---|---|
| 1 | `Features/Search/SearchView.swift:70-71` | «Обновлено»/«Новое» load once and are not keyed on the signed-in user (Главная and Каталог are: `FeedScreen.swift:71-72`). After signing in on the Search tab every button still says «Войти». Also no `resumeIfStuck`, so the gap documented at `CatalogListModel.swift:35-40` leaves this tab on its skeleton after opening an app mid-load. | `.task(id: session.user?.id)` for the lists; `resumeIfStuck` for all three models on re-appearance. | 3 |
| 2 | `Core/Models/API/InstallationDTOs.swift:34-42`, `ManagerView.swift:222-228` | A library row can never show «Обновить»: its state comes from the installation status only. A customer with a delivered app and a newer version sees «Установить» and no sign of the update. | §4.4 `LibraryModel`. | 4 |
| 3 | `Features/Manager/ManagerView.swift:117, 146` | The library can list one app twice (the comment at `NotificationsSheet.swift:93-97` says so and dedupes); both entries map to the same followed installation, so `ForEach(shown)` gets duplicate IDs: duplicated or frozen rows. | One row per app ID, newest installation wins. | 4 |
| 4 | `Features/Manager/ManagerImportsSection.swift:73-78` | «Повторить» on a failed upload: padding, frame and capsule are applied to the `Button`, not its label, so only the 70×18 pt text is tappable; the capsule around it is dead. | Capsule via `.buttonStyle(.capsule())`. | 4 |
| 5 | `Components/AppActionButton.swift:138, 185` | White «Установить» on system green: 2.2:1. `AppPalette.success` as 13 pt status text (`ManagerView.swift:247`, `ManagerImportsSection.swift:279`): 2.2:1 on white. `.red` text: 3.5:1. | Tokens `accentFill`, `positive`, `negative` (§2.1). | 1, 4 |
| 6 | `Features/Manager/ManagerView.swift:218`, `ManagerImportsSection.swift:100, 177` | `.accessibilityElement(children: .combine)` on rows that contain buttons: VoiceOver reads one blob, and the delete and install buttons of an import cannot be reached separately. | `.contain` on the row; label the text group. | 4 |
| 7 | `Components/StoreAppRow.swift:33`, `Components/HeroCarousel.swift:93, 98` | Subtitles cut at about 18 characters everywhere; the hero reserves 104 pt of empty width for the button and still limits the subtitle to one line. | §3.2, §3.4. | 1 |
| 8 | `Core/Catalog/CatalogMapping.swift:44` vs `:71` | A list row dates an app by `publishedAt ?? releasedAt`, the app page by `releasedAt` only. The same app says «обновлено 2 дн. назад» in the list and another date on its page. | The detail mapping uses `latestVersion?.publishedAt ?? latestVersion?.releasedAt ?? versions?.first?.releasedAt`. Add a case to `AppDetailMappingTests`. | 5 |
| 9 | `Features/AppDetail/AppDetailHeader.swift:60` | The developer name is accent-coloured (reads as a link) and is not tappable. | §4.5. | 5 |
| 10 | Touch targets under 44 pt: `AppActionButton.swift:136` (34), `SubscriptionExpiryBanner.swift:46` (32×32), `ExpandableText.swift:50` (32), `AppDetailErrorNotice.swift:40` (text only), `SearchView.swift:91-96` (glyph only), `CatalogView.swift:155, 209` and `ManagerView.swift:95` (36) | Hard to hit; fails the 44 pt rule. | §2.9; each component carries its own hit area. | 1, 3, 4, 5 |
| 11 | `Features/Catalog/CatalogView.swift:85-88` | Category chips load with `try?` once; if that request fails the chips never appear and pull-to-refresh does not retry them. | Reload categories in `.refreshable` and when empty on re-appearance. | 3 |
| 12 | `Features/Account/NotificationsSheet.swift:53` | `try?` turns an offline library request into «Уведомлений нет». | The sheet is removed; `LibraryModel` shows a real offline state. | 2, 4 |
| 13 | `Features/Search/SearchView.swift:85-88` | `.submitLabel(.search)` without `.onSubmit`: the keyboard's «Найти» does nothing. No way to cancel a search except clearing by hand. | `SearchField` (§3.10). | 1, 3 |
| 14 | Low-contrast information text in `.tertiary`: `AppDetailFacts.swift:40, 54`, `CatalogView.swift:329`, `VersionHistory.swift:58` | About 2.5:1. | `.secondary`. | 3, 5 |
| 15 | `Features/AppDetail/AppDetailView.swift:87` | `.task { await load() }` refetches and re-animates the whole page every time the customer comes back from a related app. | Skip when `hasDetail` and not stale; pull-to-refresh still reloads. | 5 |
| 16 | `Features/Feed/FeedScreen.swift:203, 213` | Category tile is a fixed 210×64 with `lineLimit(1)` and `minimumScaleFactor(0.75)`: text shrinks and clips at large text sizes. `HeroCard.height` 224 fixed. | §4.2, §3.4. | 1, 2 |
| 17 | `Features/Manager/ManagerView.swift:175-218` | Rows in «Мои приложения» do not open the app's page. | §4.4. | 4 |
| 18 | `Features/Account/AccountSheet.swift:185-191` | `AccountDetailView.load` maps `CancellationError` to `.failed`: leaving and returning quickly shows «Не удалось загрузить · повторить». `:150` «Код скопирован» never resets. | Ignore cancellation; reset after 2 s. | 6 |
| 19 | Decorative motion to remove: `Motion.swift:28-43` (`scrollReveal`, used at `CatalogView.swift:293`, `AppRowsSection.swift:68`), `Compat.swift:70-82` (`scrollShrink`), `HeroCarousel.swift:145-161` (parallax), `InstallProgress.swift:141-157` (`Sheen`), `StretchyBanner.swift:21` (fade) | Rows fade and scale in while scrolling a list; against the owner's principles and a per-frame cost on long lists. | §2.7. | 1, 5 |
| 20 | `Resources/Fonts/Onest-Variable.ttf`, `Unbounded-Variable.ttf` | 971 KB of fonts shipped in the bundle and never referenced (no `.custom` font, not registered). | Delete the two `.ttf` and two licence files. | 1 |
| 21 | Copy: «Установить» for both get and ready; «Подписки» (there is one); «Настройки приложения магазина»; «Информация об аккаунте и настройки»; «Спасибо» as a dismiss button; tab «Менеджер» | Vague or filler wording. | §3.1, §4.1, §4.8, §4.9. | 1, 2, 6 |

---

## 7. Work packages

Six packages. **Package 1 lands first.** Packages 2, 3, 4, 5 and the first half of 6 then run
in parallel on separate branches or worktrees; they do not share files. Package 6's cleanup
half runs last, after the others are merged.

The project uses file-system synchronized groups: adding or deleting files under
`ios/Storefront` needs no `project.pbxproj` edit. No package edits `project.pbxproj`.

Rules for every package:

- Only edit the files you own (listed below). If you need a change in someone else's file,
  stop and report it; do not make it.
- Strings stay inline Russian literals, as today.
- No new dependencies.
- Keep the accessibility identifiers listed in §2.9.
- After the change: `detect_changes` and a full `index_repository` for codebase-memory
  (AGENTS.md), then `index_status`.

Reviewer's common checks (every package):

```
SIM=$(cat <scratchpad>/simid)
xcodebuild -project ios/Storefront.xcodeproj -scheme Storefront -configuration Debug \
  -destination id=$SIM -derivedDataPath <scratchpad>/dd-<pkg> build          # 0 errors, no new warnings
xcodebuild … test -only-testing:StorefrontTests                               # all pass
xcrun simctl ui $SIM appearance light|dark
xcrun simctl ui $SIM content_size large | extra-extra-extra-large | accessibility-large
xcrun simctl launch $SIM com.ruappstore.app -apiMode mock -mockSignedIn -demoTab <tab> [-legacyChrome]
```

"Screenshots" below means: the named state in light and dark at the default size, plus light
at `extra-extra-extra-large` ("XXXL"), checked for: no truncated name or subtitle, no
overlap, no clipped control, 16 pt side margins, tokens only.

### Package 1: design system and shared components

Owns: `DesignSystem/*` (all files, new and old), `Components/*` (all files, new and old),
`Resources/Fonts/*` (delete), `Core/Networking/MockTransport.swift` (DEBUG mock, see below),
`docs/api/examples/library-demo.json` (new), `StorefrontTests/RelativeDateTests.swift` (new),
`StorefrontTests/InstallButtonTests.swift` (new). One-time edits outside its folders, allowed
because it runs alone: move `storeDestinations()` and `AppPage` from
`Features/Feed/FeedScreen.swift` into `Components/StoreDestinations.swift`; make
`CatalogView.count` forward to `Plural.apps`.

Delivers: everything in §2 and §3 with the exact signatures given. Compatibility so the app
keeps building before the screens migrate: deprecated `AppActionButton.Style` aliases,
deprecated palette aliases, glass helpers as opaque shims, `BrandBackdrop` drawing nothing,
`scrollReveal`/`scrollShrink` as no-ops, `StoreHeader` untouched, `HeroCarousel` replaced at
its one call site by `FeaturedCarousel(title: section.title, apps:)`.

Mock support the other packages' acceptance checks need (DEBUG only, `MockTransport`):

- `GET /apps/{id}`: today every ID returns the Focus Notes fixture in state `get`. When the
  requested ID or slug matches an item of `apps-list.json`, overwrite the detail fixture's
  `id`, `slug`, `name`, `subtitle` and `install_state` with that item's, so
  `-demoApp tempo`, `-demoApp pixel-weather`, `-demoApp frame`, `-demoApp atlas` open the page
  in that app's state.
- `-mockLibrary demo`: `GET /library` serves the new `library-demo.json` instead of
  `library.json` (which unit tests pin and which uses app IDs that are not in the catalog
  fixture). Its items use the catalog fixture's app IDs: Tempo `READY_TO_INSTALL`,
  Pixel Weather `PREPARING` (0.4), Orbit Mail `FAILED`, Habit Garden `DELIVERED`, Frame
  `DELIVERED`, and a second, older `DELIVERED` installation of Frame (the duplicate of bug 3).

`InstallButton`'s label/look mapping is a pure function
(`InstallButton.Presentation(state:size:canOpen:prompt:)`) so it can be unit-tested.

Acceptance:

- Build and tests pass. `InstallButtonTests` covers every row of the §3.1 table (label, look,
  enabled). `RelativeDateTests` covers 0, 1, 2, 6, 7, 29, 30, 364, 365 days and a future date.
- `grep -rn "glassEffect" ios/Storefront` → exactly one hit, in `DesignSystem/Chrome.swift`.
- `grep -rn "LinearGradient" ios/Storefront/Components ios/Storefront/DesignSystem` → only
  the skeleton shimmer.
- `grep -rn "headerGlow\|brandDeep" ios/Storefront --include=*.swift` → no hits; fonts gone.
- Screenshots (existing screens, already calmer through the shims): home, catalog, search,
  manager. In the catalog list all of these states are visible in one screen of the mock data
  and match §3.1: Получить (Focus Notes), ring (Pixel Weather), filled Установить (Tempo),
  Обновить (Habit Garden), Заново (Frame), Войти or Продлить (Atlas), Повторить (Orbit Mail),
  disabled Недоступно (Paper Scan).
- Home shows the featured card with the full subtitle «Спокойное пространство для идей» and
  no decorative symbol.
- XXXL and `accessibility-large`: rows stack, the button sits under the text, nothing clips.
- VoiceOver labels read from the accessibility inspector or the view code: button
  «Получить Focus Notes»; ring «Подготовка Pixel Weather», value with stage and percent.

### Package 2: shell and Главная

Owns: `App/StorefrontTabView.swift`, `App/StorefrontTab.swift`, `Core/Routing/AppRouter.swift`,
`Features/Feed/FeedScreen.swift`, `Features/Feed/CategoryAppsView.swift`,
`Features/Account/NotificationsSheet.swift` (delete).

Delivers: §4.1, §4.2, §4.7 (badge and routing half).

Acceptance:

- Build and tests pass; `StorefrontUITests` that open the account sheet still find
  `account-button` on Главная.
- Screenshots: Главная top, Главная scrolled to the categories and «Весь каталог» row, a
  category page, an «Все» list page; `-mockScenario offline`, `empty`, `error`,
  `unauthorized`; `-mockSubscriptionDaysLeft 3` (banner above the featured card).
- Tab bar reads Главная / Каталог / Мои / Поиск. `-demoTab notifications` lands on the «Мои»
  tab with no sheet. Badge: the count is `installations.pendingNotifications.count` in both
  the iOS 18 `Tab` branch and the `.tabItem` branch (code check); in the mock, tapping
  «Получить» on Focus Notes and waiting for the build to become ready puts «1» on the tab.
- No «Все приложения» list on Главная; the only network calls on launch are the feed (and the
  session), checked in the code.
- `grep -n "StoreHeader\|BrandBackdrop\|navigationBarHiddenCompat\|swipeBackEnabled" Features/Feed` → no hits.

### Package 3: Каталог and Поиск

Owns: `Features/Catalog/CatalogView.swift`, `Features/Catalog/CatalogListModel.swift`,
`Features/Search/SearchView.swift`, `docs/api/examples/apps-list.json`,
`docs/api/examples/storefront-feed.json` (add `published_at` / `added_at` only),
`StorefrontUITests/CatalogUITests.swift` (only the segmented-control lookup, if needed).

Frozen signatures other packages call: `CatalogAppList(model:source:retry:)` (may gain
`meta:` with a default), `SortMenu(sort:inToolbar:)`, `CatalogReloadKey`, `CatalogListModel`.

Delivers: §4.3 and bugs 1, 11, 13, 14 (catalog footer).

Acceptance:

- Build, unit tests (`FixtureDecodingTests` still pass with the edited fixtures) and UI tests
  pass (`kind-games`, `category-productivity`, `search-field` flows).
- Screenshots: Каталог top; Каталог scrolled with the filter bar pinned (opaque, hairline, rows
  do not show through); Каталог with sort «Обновлённые» showing meta lines; Поиск with
  «Обновлено» and with «Новое» (each row shows the version/date or added line); Поиск with a
  query and results; with a query and no results; each with `-legacyChrome` once.
- Behaviour: typing shows skeleton then results; «Отмена» clears and hides the keyboard; the
  keyboard's «Найти» hides the keyboard; signing in from the Search tab's «Войти» button and
  returning shows «Получить» without a manual refresh.
- No count pills in the search picker. Sort is in the navigation bar.

### Package 4: Мои приложения

Owns: `Features/Manager/*` (rewrite `ManagerView.swift`, `ManagerImportCards.swift`,
`ManagerImportsSection.swift`; delete `ManagerImportCard.swift`; new `LibraryModel.swift`),
`StorefrontTests/LibraryModelTests.swift` (new). Does not touch `Core/Imports/*` or
`Core/Installations/*`.

Delivers: §4.4 and bugs 2, 3, 4, 6, 17.

Acceptance:

- Build and tests pass. `LibraryModelTests`: sectioning by status; one row per app when the
  library lists an app twice; update detection from a catalog page; catalog failure leaves the
  library visible; paging stops when all IDs are found.
- Screenshots (`-demoTab manager -mockLibrary demo`): top of the screen with the sections
  В процессе (Tempo filled «Установить», Pixel Weather ring, Orbit Mail «Повторить»),
  Обновления (Habit Garden «Обновить» with its meta line), На этом iPhone (Frame once, not
  twice); scrolled to
  «Импорт IPA» with the three mock imports as rows and the two entry rows;
  `-mockScenario empty` (the «Пока ничего не установлено» block and the import card);
  `-mockScenario unauthorized`; `-mockScenario offline`.
- The first screenful contains the customer's apps, not import cards.
- Tapping a row opens the app page; tapping its button acts without navigating.
- Failed-upload «Повторить»: the whole capsule is the hit area (code check: the style is on
  the button via `.buttonStyle`).
- Visiting the tab clears the tab badge; the ready row remains until installed.
- `ImportLinkSheet` and the file importer still open from the two rows; both alerts still fire.

### Package 5: app page and clones

Owns: `Features/AppDetail/*` (delete `StretchyBanner.swift`), `Features/Clones/*` (new),
`Core/Clones/*` (new), `Components/ScreenshotMockView.swift`, `DesignSystem/Compat+Detail.swift`,
`Core/Catalog/CatalogMapping.swift` (bug 8 only), `StorefrontTests/AppDetailMappingTests.swift`
(one added case), `StorefrontTests/CloneStoreTests.swift` (new).

Delivers: §4.5, §4.6 and bugs 8, 9, 14 (detail), 15.

Acceptance:

- Build and tests pass. `CloneStoreTests` (against `MockCloneService` with injected delays):
  create → preparing → ready → delivered; update of a clone; delete; a failed create leaves
  the list unchanged and surfaces the error; default name uses `nextNumber`.
- Screenshots (`-demoApp focus-notes`): top of the page; scrolled so the inline title and the
  install bar show, once normal and once with `-legacyChrome` (material capsule, hairline,
  shadow); screenshots section; info card; `-demoApp pixel-weather` (large progress block);
  `-demoApp tempo` (filled Установить); a not-eligible app (note under the button); a page
  opened by link while loading (header skeleton); `-mockScenario offline` (error banner).
- No custom back button; swipe-back works; `grep -n "toolbar(.hidden\|swipeBackEnabled\|StretchyBanner\|glassCircle\|glassCard" Features/AppDetail` → no hits.
- Clones, with `-clonesMock -clonesMockSeeded -demoApp frame` (Frame is `delivered` in the
  mock): the section under the install button with three rows and «Создать клон»; the create
  sheet with the prefilled name; the sheet with a chosen picture and «Вернуть оригинальную»;
  the crop view; a clone row mid-progress (ring, «Подписываем…»); edit mode with the
  «Убрать из списка» dialog. Without `-clonesMock`, and in a Release configuration build, no
  clones section exists.
- Sheet behaviour: empty name disables «Установить»; 31st character is not accepted;
  «Установить» dismisses and the new row shows the ring, then filled «Установить», then
  «Заново»; the button stays above the keyboard.
- The clone rows and the app's own button are the same component (code check:
  `InstallButton`).
- XXXL: header stacks at accessibility sizes, sheet scrolls, nothing clips.

### Package 6: account, sheets, cleanup

Part A (parallel with 2–5). Owns: `Features/Account/AccountSheet.swift`, `SignInSection.swift`,
`NotificationPermissionRow.swift`, `UpdateAvailableSheet.swift`, `DiagnosticsSection.swift`.
Delivers §4.8, §4.9, bug 18.

Part B (after 2–5 are merged). Owns for deletion: `Components/StoreHeader.swift`,
`DesignSystem/BrandBackdrop.swift`, `DesignSystem/SwipeBackEnabler.swift`,
`Resources/Assets.xcassets/HeaderGlow.colorset`, `BrandDeep.colorset`, and every deprecated
alias and shim from package 1 (`glassCapsule*`, `glassCircle`, `glassCard`, `scrollReveal`,
`scrollShrink`, `navigationBarHiddenCompat`, palette aliases, `AppActionButton.Style`
aliases, `CatalogView.count`). Fixes any remaining call site by replacing it with the token or
component this spec names; it does not redesign.

Acceptance:

- Build, unit tests and UI tests pass (account flow: `account-button` → `account-details` →
  `sign-out`; `notifications-permission`; `subscription-renew`; `state-sign-in`).
- Screenshots: account sheet signed in; signed out (hand-off button leading); expired
  subscription (`-mockSubscriptionDaysLeft -1`); account detail; subscription; data and
  storage; update sheet.
- Repo-wide greps, all with no hits under `ios/Storefront`:
  `glassCapsule|glassCircle|glassCard|BrandBackdrop|StoreHeader|scrollReveal|scrollShrink|swipeBackEnabled|navigationBarHiddenCompat|headerGlow|brandDeep|ctaFill|AppPalette.elevated|AppPalette.card|AppPalette.success|\.overImage|\.prominent|minimumScaleFactor`.
  `glassEffect` → one hit. `Color\.(green|red|orange|blue|indigo|purple)` → only in
  `Core/Models/AppArtwork.swift`. `cornerRadius: [0-9]` → no hits outside
  `DesignSystem/Theme.swift`. `\.font\(\.system\(size:` → only `AppIconView` placeholder and
  the iOS 16 `UnavailableView` symbol.
- Final pass over all four tabs, the app page and the account sheet in light, dark, XXXL and
  `-legacyChrome`: one button system, one card style, one radius scale, no gradient, no
  violet, no truncated subtitle, every control at least 44 pt.

---

## Decided here (open to the owner's veto)

- The bell and the notifications sheet are removed in favour of a tab badge and the
  «В процессе» section. If the owner wants the bell back, it returns as a second toolbar item
  beside the account button; nothing else in this spec depends on its absence.
- The tab is labelled «Мои» (the screen is «Мои приложения»); two words do not fit a tab on a
  375 pt phone.
- «Получить» replaces «Установить» for a first install; «Установить» is reserved for "ready".
- «Открыть» is specified but off until the backend can say how to launch an app; delivered
  apps offer «Заново».
- The app page has no banner image and uses the system navigation bar.
- Главная no longer contains the whole catalog list.
- System font only; the two bundled fonts are deleted.
- Clones ship behind `CloneFeature.isEnabled`, off in Release until the backend exists.
