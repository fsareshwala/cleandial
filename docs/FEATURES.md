# Clean Dial — Feature Ledger & Provenance

Tracks every implemented feature in **Clean Dial** (`com.fsareshwala.contactformatter`), defaults,
rationale, and files. Keep synchronized with code changes (`AGENTS.md §4`). Unprefixed paths in
**Files** are relative to `cleandial/` (except repo-root `GoogleService-Info.plist`).

---

## Implemented Features (v1.1.4 Baseline)

### 1. Contacts Permission Flow & Authorization States

- `MainView` routes on `CNContactStore.authorizationStatus(for: .contacts)`:
  - `.authorized` / `.limited` → `ContactListView`.
  - `.notDetermined` → `LandingView` (`LogoHeaderView`, three `FeatureView` callouts for formatting,
    switching formats, and on-device privacy, plus a **Continue** button requesting access
    asynchronously and refreshing `authorizationStatus`).
  - `.denied` / `@unknown default` → `DeniedView` (`ActionView` with **Open Settings** via
    `UIApplication.openSettingsURLString`).
  - `.restricted` → `RestrictedView` (`MessageView` explaining parental/device restrictions).
- **Rationale:** Clarifies why Contacts access is needed and guarantees on-device privacy before the
  system prompt; **Continue** follows iOS onboarding conventions.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`.

### 2. Contacts Health Hub, Inline Smart Tiles & Format Selection

- Top scrollable dashboard header inside `ContactListView` shows `HealthSummaryCard` (animated
  circular `AddressBookHealth` percentage ring capped at 99% while issues remain, initial-scan
  spinner, and monospaced summary text) above a 2-column `SmartTileGrid` driven by
  `CleanupCategory` (`Format Numbers` [Default] and `Invalid`; designed to expand in-place for
  future Country Codes and Duplicate Merge tools).
- Tapping a smart tile swaps the lower list section and bottom action bar in-place with `.selection`
  haptic feedback and zero navigation push/pop.
- Under `Format Numbers`, `FormatTypePicker` presents a compact segmented control for
  `PhoneNumberFormat` (`International` [**Default**], `National`, `e.164`), updating pending
  contacts immediately and logging `.formatTypeSelected`.
- **Rationale:** Gives immediate glanceable cleanup progress and scales effortlessly into a
  multi-tool Contacts cleanup suite without tab-bar crowding or nested navigation, while replacing
  the old 3-row radio section with a segmented picker reclaims vertical space for contact previews.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `FormatTypeView.swift`, `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `cleandialTests/cleandialTests.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContacts()` streams one `Contact` per phone number (`AGENTS.md §3`),
  parsing once via `PhoneNumberUtility.parse(_:ignoreType: true)` on
  `Contact.sharedPhoneNumberUtility` and precomputing display name, localized label, deterministic
  monogram `initials` / `avatarColorIndex`, and all 3 formatted strings on the background task.
- `ContactListViewModel.getContacts()` ingests in guarded 50-item batches (`AGENTS.md §3`), splits
  into `validContacts` and `invalidContacts`, and sorts both alphabetically by `CNContactFormatter`
  full name (fallback `"Unknown name"`).
- Auto-reloads on launch (`init`), foreground (`scenePhase` `.active`), pull-to-refresh
  (`.refreshable`), and post-save.
- **Rationale:** Streaming avoids large-address-book stalls, precomputing formatted strings and
  monogram metadata off the main thread keeps format switching and 5,000+ contact scrolling smooth,
  required descriptors prevent crashes, `isFetchingContacts` prevents duplicate rows, and
  foreground/manual refreshes surface edits made in Contacts or in-app.
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `ContactListView.swift`, `cleandialTests/cleandialTests.swift`.

### 4. Monogram Preview Rows, Bulk Selection & Floating Format CTA

- `Format Numbers` renders only `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded(for:)`)
  using Option B monogram rows (`ContactView`): deterministic colored initials circle
  (`ContactAvatarView`), name + optional capsule phone label on line 1, `ViewThatFits`
  monospaced-digit proposed number + strikethrough original on line 2, and trailing
  `SelectionIndicatorView` (**default: checked**; tapping anywhere on the row toggles selection).
- Section header includes **Select All** / **Deselect All**; empty state shows green
  `ContentUnavailableView` ("All Numbers Formatted").
- When `.formatNumbers` is active and numbers need formatting, a floating bottom `safeAreaInset`
  CTA pill (`.glassProminent` on iOS 26+, `.borderedProminent` capsule on iOS 17–25) shows `"Format
  N Numbers"` (disabled when 0 selected). Tapping logs `.formatContacts`, disables UI with a
  translucent `"Formatting..."` `ProgressView` overlay, writes checked contacts via
  `ContactStoreService.makeUpdatedContact(from:replacing:with:)` (preserving `CNLabeledValue` label
  and sibling numbers), logs `.formatTypeSaved`, and reloads.
- **Rationale:** Pre-filtered monogram rows make scanning large address books faster and more
  legible with zero per-row blur/shadow overhead; full-row tap targets and Select All / Deselect All
  reduce friction; the contextual floating pill keeps the primary action thumb-reachable while
  preventing no-op writes.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`,
  `cleandialTests/cleandialTests.swift`.

### 5. Invalid Contacts Tile, Info Sheet & In-App Editing

- Selecting the `Invalid` smart tile displays an amber explanation banner and unparseable numbers
  via `InvalidContactRowView` (amber monogram avatar, name + label pill, monospaced raw number, and
  `Edit` capsule) or a green empty state ("No Invalid Contacts").
- Section `info.circle` opens `InvalidContactsInfoView` as a `.medium`-detent sheet
  (`Sheet.invalidContactsInfo`) with yellow `WarningHeaderView`; tapping a row opens
  `ContactDetailView` (`UIViewControllerRepresentable` wrapping `CNContactViewController`,
  `allowsEditing = true`).
- **Rationale:** Surfaces unparseable short codes, extensions, and typos as a first-class cleanup
  tile without corrupting them or burying the main formatter list, while enabling direct in-app
  repair.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `InvalidContactsInfoView.swift`,
  `WarningHeaderView.swift`, `ContactDetailView.swift`, `Sheet.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `info.circle` opens `AboutView` (`Sheet.about`) as a single unified scrollable
  `Form`:
  - Top hero card with `AppIconInApp`, `Clean Dial` title, and `ViewThatFits` badges for
    `Util.appVersion()` and green `100% On-Device` privacy indicator.
  - `About` links section: **Privacy Policy** (`NavigationLink` → `PrivacyPolicyView`), **Share
    Clean Dial** (`ShareLink`), **Report a Bug**, and **Source Code** (URLs from `AppLinks`; all
    link titles styled with `Color.primary`, accent-tinted icons, and `Color.secondary` subtitle for
    Source Code).
  - `Other Apps from the Developer` section via `ios-shared`'s `OtherAppsView` (auto-excluding Clean
    Dial, listing `Forecash`; logs `.tapOtherApp(name: app.appName)`).
- **Rationale:** Moving the hero into the scrollable `Form` eliminates cramped half-screen scrolling
  on smaller displays and large Dynamic Type sizes; explicit `Color.primary` / `Color.secondary`
  avoids SwiftUI `Link` / `ShareLink` tinting row titles and subtitles blue inside `Form`.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `Util.swift`, `Sheet.swift`,
  `ios-shared` (`OtherApps`), `cleandialTests/cleandialTests.swift`.

### 7. Anonymous Usage Analytics & Crash Reporting

- `AppDelegate` configures `FirebaseCore`, `FirebaseAnalyticsWithoutAdIdSupport`, and
  `FirebaseCrashlytics` with `DEBUG` collection and ad-network registration disabled (`AGENTS.md §3`).
- Emits 11 typed `AnalyticsEvent` cases via `FirebaseAnalyticsLogger` (canonical names/parameters in
  `AnalyticsService.swift`), covering formatting (`format_contacts`, `AnalyticsEventSelectItem` /
  `select_item` for saved format), format selection, invalid-contact info/detail, refresh,
  About/Privacy/Other Apps taps, authorization, and settings.
- **Rationale:** Tracks feature usage and crashes without contact data or ad IDs; `DEBUG` opt-out
  keeps dev traffic out of metrics, and typed events prevent schema drift and support unit tests.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`,
  `GoogleService-Info.plist`, `cleandialTests/cleandialTests.swift`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` on default branch (`AGENTS.md §2`): inputs `patch` / `minor` /
  `major` / `resubmit`, plus optional `whats_new`, `custom_version`, `dry_run`.
- Validates ASC secrets (`AGENTS.md §2`), bumps `MARKETING_VERSION` for `cleandial` in
  `cleandial.xcodeproj/project.xcproj`, commits if changed, tags `ios/vX.Y.Z`, creates GitHub
  Release + ASC version/What's New, polls Xcode Cloud build until `VALID`, attaches, and submits.
- `resubmit` verifies an editable/rejected matching ASC version, recreates the GitHub Release and
  remote annotated tag to retrigger Xcode Cloud, resolves rejected submission items, and resubmits.
- **Rationale:** Shares one pipeline across Clean Dial, Montage, and ForeCash with immutable
  shipped-version tags, no closed-train rejections (`ITMS-90186` / `ITMS-90062`), and native Xcode
  Cloud build numbering.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.
