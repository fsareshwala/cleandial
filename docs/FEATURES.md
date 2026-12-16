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

### 2. Standard Phone Number Format Selection

- Top `Format Type` section (`FormatTypeList`) lists `PhoneNumberFormat` options in order:
  `International` (**Default**), `National`, `e.164`.
- Selection updates `ContactListViewModel.selectedFormatType`, recalculates pending contacts and
  previews immediately, and logs `.formatTypeSelected`.
- **Rationale:** Covers all three `PhoneNumberKit` standard formats; omits static examples in picker
  rows to stay compact while the live list below previews actual formatted numbers.
- **Files:** `FormatTypeView.swift`, `Contact.swift`, `SelectionIndicatorView.swift`,
  `ContactListViewModel.swift`, `cleandialTests/cleandialTests.swift`.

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

### 4. Contact Preview, Selective Checkboxes & Batch Formatting Save

- `Contacts` section renders only valid contacts differing from the target format
  (`formattedPhoneNumberIfNeeded(for:)`): checkbox (`SelectionIndicatorView`, **default: checked**),
  name + proposed number on line 1, localized label (e.g., `mobile`, `home`) + strikethrough
  original number on line 2.
- Empty state shows `ContentUnavailableView` ("No Contacts" — "All contact phone numbers are
  formatted correctly") and hides the bottom-bar format button
  (`person.crop.circle.badge.checkmark`).
- Format tap logs `.formatContacts`, disables UI with a translucent `"Formatting..."` `ProgressView`
  overlay, saves checked contacts via `ContactStoreService.makeUpdatedContact(from:replacing:with:)`
  (preserving `CNLabeledValue` label and sibling numbers), logs `.formatTypeSaved`, and reloads.
- **Rationale:** Before/after previews and labels build confidence before mutating Contacts;
  per-number rows allow selective skips; hiding the button and skipping empty batches prevents no-op
  writes; the overlay signals progress during large saves.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`,
  `cleandialTests/cleandialTests.swift`.

### 5. Invalid Contacts Section, Info Sheet & In-App Editing

- Unparseable numbers appear under `Invalid Contacts` (hidden when empty) via
  `InvalidContactRowView` (name, raw number, localized label).
- Section `info.circle` opens `InvalidContactsInfoView` as a `.medium`-detent sheet
  (`Sheet.invalidContactsInfo`) with yellow `WarningHeaderView`; tapping a row opens
  `ContactDetailView` (`UIViewControllerRepresentable` wrapping `CNContactViewController`,
  `allowsEditing = true`).
- **Rationale:** Prevents corrupting short codes, extensions, or typos while enabling direct in-app
  repair instead of a dead-end warning.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `InvalidContactsInfoView.swift`,
  `WarningHeaderView.swift`, `ContactDetailView.swift`, `Sheet.swift`.

### 6. About Sheet, Privacy Policy & Other Apps

- Top-trailing `info.circle` opens `AboutView` (`Sheet.about`): `AppIconInApp`, title
  (`Clean Dial`), version (`Util.appVersion()`), **Privacy Policy** (`NavigationLink` →
  `PrivacyPolicyView`), **Share Clean Dial** (`ShareLink`), **Report a Bug**, **Source Code** (URLs
  from `AppLinks`; all link titles styled with `Color.primary`, accent-tinted icons, and
  `Color.secondary` subtitle for Source Code), and **Other Apps from the Developer** via
  `ios-shared`'s `OtherAppsView` (auto-excluding Clean Dial, listing `Forecash`; logs
  `.tapOtherApp(name: app.appName)`).
- **Rationale:** Unifies metadata, open-source/privacy transparency, sharing, issue reporting, and
  cross-promotion in one `Sheet` flow while sharing app-catalog assets across apps via `ios-shared`;
  explicit `Color.primary` / `Color.secondary` avoids SwiftUI `Link` / `ShareLink` tinting row
  titles and subtitles blue inside `Form`.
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
