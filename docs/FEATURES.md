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

- Scrollable top header in `ContactListView` shows `HealthSummaryCard` (animated circular
  `AddressBookHealth` ring capped at 99% while issues remain, initial-scan spinner, monospaced
  summary) above a 2-column `SmartTileGrid` driven by `CleanupCategory` (`Format Numbers` [Default]
  and `Invalid`, expanding in-place for future Country Codes and Duplicate Merge tools).
- Tapping a tile swaps the lower section and bottom CTA in-place (`.selection` haptics, zero push
  navigation). Under `Format Numbers`, segmented `FormatTypePicker` selects `PhoneNumberFormat`
  (`International` [**Default**], `National`, `e.164`), updating previews immediately and logging
  `.formatTypeSelected`.
- **Rationale:** Surfaces glanceable progress and scales to a multi-tool suite without tab-bar
  crowding or navigation depth; replacing the 3-row radio list with a segmented picker reclaims
  vertical space for contact previews.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `FormatTypeView.swift`, `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `cleandialTests/cleandialTests.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContacts()` streams one `Contact` per phone number (`AGENTS.md §3`),
  parsing via `PhoneNumberUtility.parse(_:ignoreType: true)` and precomputing name, label,
  deterministic monogram `initials` / `avatarColorIndex`, and all 3 formatted strings off the main
  thread (`AGENTS.md §3`).
- `ContactListViewModel.getContacts()` ingests in guarded 50-item batches (`AGENTS.md §3`),
  partitions into `validContacts` / `invalidContacts`, sorts alphabetically by `CNContactFormatter`
  full name (fallback `"Unknown name"`), and auto-reloads on launch (`init`), `.active`
  `scenePhase`, `.refreshable`, and post-save.
- **Rationale:** Foreground and pull-to-refresh syncing immediately reflects edits made in Contacts
  or in-app; streaming, precomputation, and guards keep large address books fast and crash-free
  (`AGENTS.md §3`).
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `ContactListView.swift`, `cleandialTests/cleandialTests.swift`.

### 4. Monogram Preview Rows, Bulk Selection & Floating Format CTA

- `Format Numbers` lists only `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded(for:)`) via
  `ContactView`: colored `ContactAvatarView`, name + optional capsule phone label on line 1,
  `ViewThatFits` monospaced-digit proposed + strikethrough original number on line 2, and trailing
  `SelectionIndicatorView` (**default: checked**; full-row tap toggles selection).
- Header offers **Select All** / **Deselect All**; empty state renders `EmptyStateRowView` with a
  green `checkmark.circle.fill` icon ("All Numbers Formatted").
- When `.formatNumbers` has pending numbers, a `safeAreaInset` CTA pill (`.glassProminent` on iOS
  26+, `.borderedProminent` capsule on iOS 17–25) shows `"Format N Numbers"` (disabled when 0
  selected). Tapping logs `.formatContacts`, disables UI with a `"Formatting..."` `ProgressView`
  overlay, batches checked numbers per `CNContact.identifier` via
  `ContactStoreService.makeUpdatedContacts(from:toFormat:)` (using `CNLabeledValue.settingValue(_:)`
  so multi-number contacts never overwrite sibling edits and labels/identifiers stay intact), logs
  `.formatTypeSaved`, and reloads.
- **Rationale:** Pre-filtered flat monogram rows scan faster with zero per-row blur/shadow cost;
  full-row taps and bulk selection reduce friction; the contextual pill stays thumb-reachable while
  preventing no-op writes; grouping edits per `CNContact` prevents stale-snapshot overwrites when a
  single contact has multiple phone numbers.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`,
  `cleandialTests/cleandialTests.swift`.

### 5. Invalid Contacts Tile, Info Sheet & In-App Editing

- Selecting `Invalid` displays an amber notice banner and unparseable rows via
  `InvalidContactRowView` (amber monogram avatar, name + label pill, monospaced raw number, `Edit`
  capsule) or `EmptyStateRowView` with a green `checkmark.circle.fill` icon ("No Invalid Contacts").
- Section `info.circle` opens `InvalidContactsInfoView` (`.medium`-detent
  `Sheet.invalidContactsInfo`, yellow `WarningHeaderView`); row taps open `ContactDetailView`
  (`UIViewControllerRepresentable` wrapping `CNContactViewController`, `allowsEditing = true`).
- **Rationale:** Keeps unparseable short codes, extensions, and typos accessible as a first-class
  cleanup tile without corrupting them or crowding the main formatter list; using a shared explicit
  `EmptyStateRowView` with distinct section `.id(...)` avoids `ContentUnavailableView` dropping its
  icon during `List` section transitions.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `InvalidContactsInfoView.swift`,
  `WarningHeaderView.swift`, `ContactDetailView.swift`, `Sheet.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `info.circle` opens `AboutView` (`Sheet.about`) as one scrollable `Form`: hero card
  (`AppIconInApp`, `Clean Dial`, `ViewThatFits` `Util.appVersion()` + green `100% On-Device`
  badges); `About` links (**Privacy Policy** → `PrivacyPolicyView`, **Share Clean Dial**
  `ShareLink`, **Report a Bug**, **Source Code** via `AppLinks`, styled with `Color.primary` titles,
  accent icons, and `Color.secondary` subtitle); and `Other Apps from the Developer` via
  `ios-shared`'s `OtherAppsView` (auto-excluding Clean Dial, listing `Forecash`; logs
  `.tapOtherApp(name: app.appName)`).
- **Rationale:** Unified `Form` scrolling prevents cramped layouts on small screens and large
  Dynamic Type; explicit `Color.primary` / `Color.secondary` stops `Link` / `ShareLink` from tinting
  row text blue.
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
