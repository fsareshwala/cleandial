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
  summary) above a 2×2 `SmartTileGrid` driven by `CleanupCategory` (`Format Numbers` [**Default**],
  `Country Codes`, `Duplicates`, and `Invalid`).
- Tapping a tile swaps the lower section and bottom CTA in-place (`.selection` haptics, zero push
  navigation). Under `Format Numbers`, segmented `FormatTypePicker` selects `PhoneNumberFormat`
  (`International` [**Default**], `National`, `e.164`), updating previews immediately and logging
  `.formatTypeSelected`. Numbers with an explicit `+` country code are formatted in `Format Numbers`;
  numbers missing `+` are handled exclusively in `Country Codes` (`§9`).
- **Rationale:** Surfaces glanceable progress and scales to a multi-tool suite without tab-bar
  crowding or navigation depth; replacing the 3-row radio list with a segmented picker reclaims
  vertical space, and isolating country-code-less numbers in `Country Codes` prevents `Format
  Numbers` from silently stamping the device region onto foreign contacts.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `FormatTypeView.swift`, `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `cleandialTests/cleandialTests.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords()` streams `.phoneEntry(Contact)` per phone number and
  `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`,
  preserving `AGENTS.md §3`), fetching name, work, phonetic, email, postal, URL, social, IM,
  relation, birthday, date, and thumbnail descriptors alongside required keys (never
  `CNContactNoteKey`, deferring full-res `CNContactImageDataKey` until merge execution), parsing via
  `PhoneNumberUtility.parse(_:ignoreType: true)` (stripping invisible directional Unicode marks), and
  precomputing `hasExplicitCountryCode`, name, label, monogram `initials` / `avatarColorIndex`, and
  all 3 formatted strings off the main thread (`AGENTS.md §3`).
- `ContactListViewModel.getContacts()` ingests in guarded 50-item batches (`AGENTS.md §3`), builds an
  on-device `AddressBookCountryProfile`, resolves non-`+` numbers into `countryCodeItems` or
  `invalidContacts`, detects `duplicateGroups` across all unique `CNContact` cards (`§10`) off-thread,
  sorts lists alphabetically by `CNContactFormatter` full name (fallback `"Unknown name"`), and
  auto-reloads on launch (`init`), `.active` `scenePhase`, `.refreshable`, and post-save.
- **Rationale:** Foreground and pull-to-refresh syncing immediately reflects edits made in Contacts
  or in-app; streaming 0-phone cards enables phone-only + email-only duplicate detection without
  altering per-number rows, while background country-code/duplicate analysis and guards keep large
  address books fast and crash-free (`AGENTS.md §3`).
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`, `ContactListView.swift`,
  `cleandialTests/cleandialTests.swift`.

### 4. Monogram Preview Rows, Bulk Selection & Floating Format CTA

- `Format Numbers` lists only `contactsNeedingFormatting` (explicit-`+` contacts via
  `formattedPhoneNumberIfNeeded(for:)`) using `ContactView`: colored `ContactAvatarView`, name +
  optional capsule phone label on line 1, `ViewThatFits` monospaced-digit proposed + strikethrough
  original number on line 2, and trailing `SelectionIndicatorView` (**default: checked**; full-row
  tap toggles selection).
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

### 5. Invalid Contacts Tile & In-App Editing

- Selecting `Invalid` displays unparseable rows via `InvalidContactRowView` (amber monogram avatar,
  name + label pill, monospaced raw number, `Edit` capsule) or `EmptyStateRowView` with a green
  `checkmark.circle.fill` icon ("No Invalid Contacts"), with an inline section footer explaining
  that unparseable numbers are never formatted automatically and can be tapped to update.
- Row taps open `ContactDetailView` (`UIViewControllerRepresentable` wrapping
  `CNContactViewController`, `allowsEditing = true`).
- **Rationale:** Keeps unparseable short codes, extensions, and typos accessible as a first-class
  cleanup tile without corrupting them or crowding the main formatter list; placing the warning in
  the section footer avoids a separate modal detent sheet while keeping the explanation visible in
  context; using `EmptyStateRowView` with a distinct section `.id(...)` avoids
  `ContentUnavailableView` dropping its icon during `List` section transitions.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `ContactDetailView.swift`.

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
- Emits 15 typed `AnalyticsEvent` cases via `FirebaseAnalyticsLogger` (canonical names/parameters in
  `AnalyticsService.swift`), covering formatting (`format_contacts`, `AnalyticsEventSelectItem` /
  `select_item` for saved format), format selection, country-code addition/default/override,
  duplicate merging (`merge_duplicates`) and previewing (`view_duplicate_preview`),
  invalid-contact detail, refresh, About/Privacy/Other Apps taps, authorization, and settings.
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

### 9. Global Country Code Detection, Heuristics & Inline Review

- Selecting `Country Codes` shows a region config card (**Default Country** searchable picker
  persisted via `CountryCodePreferences` and **Active Countries** pool sheet showing auto-detected +
  user-pinned countries from `CountryCatalog` across all ~240 ISO territories, with swipe-left
  removal on pinned entries) above resolved contacts (`EmptyStateRowView` "All Country Codes
  Present" when empty).
- `CountryCodeResolver` builds a personal candidate pool (default country + address-book `+CC` and
  postal regions + user-pinned countries + per-contact hints), handles `00`/`011` IDD prefixes and
  embedded calling codes missing `+`, rejects local numbers missing area codes and DTMF dial strings,
  validates candidates strictly (`ignoreType: false`), deduplicates by resulting E.164, and scores
  across sibling `+CC` phones, postal addresses, Unicode scripts, non-generic email ccTLDs,
  `libphonenumber` national digit-grouping templates, number-type/label alignment, and address-book
  prefix/org/surname affinity.
- **Confidence tiers:**
  - **Needs Review (unchecked by default):** Overlapping multi-country matches with `< 25`-point
    score margin (e.g., bare `9727072587` valid in both US and India with no contact metadata) render
    in `NeedsReviewCountryCodeRowView` with inline 1-tap candidate pills (`🇺🇸 +1`, `🇮🇳 +91`,
    `Other…`).
  - **Ready to Add (checked by default):** Unique or high-margin matches render in
    `ReadyCountryCodeRowView` with **Select All** / **Deselect All**, human-readable reason tags, and
    a tappable country pill (`🇮🇳 +91 ▾`) for manual override (`CountryPickerSheet`).
- Floating teal CTA (`"Add Country Code to N Numbers"`) saves checked updates via
  `ContactStoreService.savePhoneNumberUpdates(_:)` using `.e164` when selected (and no extension is
  present) or `.international` otherwise (never stripping the newly added `+CC`), and logs
  `.addCountryCodes`.
- **Rationale:** Testing only the user's on-device candidate pool avoids 240-country false
  collisions while working globally (`US`, `IN`, `SG`, `AU`, `BR`, `CN`, `KR`, `RO`, etc.); keeping
  genuinely ambiguous overlaps unchecked with 1-tap candidate pills prevents silent country-code
  corruption.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `ContactStoreService.swift`, `cleandialTests/cleandialTests.swift`.

### 10. Duplicate Contact Detection, Preview & Non-Destructive Merging

- Selecting `Duplicates` displays detected multi-card clusters (`EmptyStateRowView` "No Duplicate
  Contacts" when empty) built by `DuplicateDetector` using `O(n)` inverted-index hash buckets
  (canonical E.164 / resolved country-code phone keys, case-folded emails, diacritic-folded full
  names, and org-only names) and Union-Find connected components across all unique `CNContact`
  records (deduplicated by `identifier`, including 0-phone cards, while respecting iOS unified
  contacts via `CNContactFetchRequest.unifyResults = true`).
- **Confidence tiers:**
  - **Ready to Merge (checked by default):** Exact duplicate cards, or cards sharing a canonical
    phone number or email address with identical, compatible (single-name subset, 1-letter initial,
    or missing middle name), or one-side-blank names, with **Select All** / **Deselect All**.
  - **Needs Review (unchecked by default):** Exact same full name (or org-only name) with **no**
    shared phone or email (surfacing phone-only + email-only cards for the same person without
    auto-merging common-name collisions), or shared phone/email with **distinct conflicting given
    names** (preventing spouses or family members sharing a landline from being auto-merged).
- `DuplicateGroupRowView` renders an overlapping monogram avatar stack, card-count badge, reason
  pill, combined summary, and a **Preview** capsule opening `DuplicateGroupDetailSheet` (logs
  `.viewDuplicatePreview`), which shows the synthesized merged contact with `+ Added` badges above
  each source card (`Kept as Primary` vs `Merged & Removed`) and a single-group merge CTA.
- Floating purple CTA (`"Merge N Duplicate Groups"`) presents a `.confirmationDialog` before calling
  `ContactStoreService.mergeDuplicateGroups(_:)` (logs `.mergeDuplicates(groupCount:)`):
  `ContactMerger` updates the richest primary survivor `CNContact` in-place (preserving unentitled
  notes and survivor `CNLabeledValue` identifiers, collapsing duplicate phones while upgrading to
  explicit `+`, combining distinct emails/URLs/social profiles/IMs/relations/dates, enriching
  matching street+city postal addresses with missing subfields, filling empty scalar/work/phonetic
  fields and birthdays, and lazy-fetching full-resolution `CNContactImageDataKey` only when an
  absorbed card donates a photo), deletes absorbed cards atomically in one `CNSaveRequest` per group,
  and preserves same-container `CNGroup` memberships best-effort.
- **Rationale:** Hash-bucketed Union-Find clustering keeps large address books fast while handling
  3+ card transitive duplicates cleanly; confidence tiers protect shared family landlines and common
  names from accidental merges; updating the primary survivor in-place inside a per-group
  `CNSaveRequest` guarantees lossless, atomic merges without requesting Apple's restricted notes
  entitlement.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `CleanupCategory.swift`, `AddressBookHealth.swift`, `DashboardHeaderView.swift`,
  `AnalyticsService.swift`, `cleandialTests/cleandialTests.swift`.
