# Clean Dial — Feature Ledger & Provenance

Implemented features, defaults, rationale, and file map for **Clean Dial**
(`com.fsareshwala.contactformatter`; keep synchronized per `AGENTS.md §4`). Unprefixed paths in
**Files** are relative to `cleandial/` (except repo-root `GoogleService-Info.plist`); unit tests live
in `cleandialTests/cleandialTests.swift`.

---

## Implemented Features (v1.1.4 Baseline)

### 1. Contacts Permission Flow & Authorization States

- `MainView` routes on `CNContactStore.authorizationStatus(for: .contacts)` (with
  `NSContactsUsageDescription` disclosing on-device phone formatting, country-code inference, and
  duplicate detection/merging):
  - `.authorized` / `.limited` → `ContactListView`.
  - `.notDetermined` → `LandingView` (`LogoHeaderView`, three `FeatureView` callouts on
    international formatting, country-code repair & duplicate merging, and on-device privacy, plus
    **Continue** requesting access asynchronously and refreshing `authorizationStatus`).
  - `.denied` / `@unknown default` → `DeniedView` (`ActionView` with **Open Settings** via
    `UIApplication.openSettingsURLString`).
  - `.restricted` → `RestrictedView` (`MessageView` explaining parental/device restrictions).
- **Rationale:** Explains Contacts access and on-device privacy before triggering the system prompt.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`,
  `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Inline Smart Tiles & International Standard

- Top `ContactListView` header renders `HealthSummaryCard` (circular `AddressBookHealth` ring
  evaluated over `max(totalContacts, totalContactCards, issueCount)` and capped at 99% while issues
  remain, initial-scan spinner, monospaced summary) above a 2×2 `SmartTileGrid` driven by
  `CleanupCategory` (`Format Numbers` [**Default**], `Country Codes`, `Duplicates`, `Invalid`).
- Tile taps swap the active section and floating `safeAreaInset` CTA in-place (`.selection` haptics,
  zero push navigation). `Format Numbers` standardizes explicit-`+` phone numbers into readable
  `PhoneNumberFormat.international` (preserving phone extensions), while ITU E.164 is used strictly
  internally for canonical phone comparison and deduplication. Numbers missing `+` route exclusively
  to `Country Codes` (`§9`).
- **Rationale:** Scales to four tools without tab-bar crowding or drill-down screens; standardizing
  user-facing output on `International` (omitting country-code-stripping `National` and compact
  machine-wire `e.164`) keeps numbers human-readable, extension-safe, and dialable when roaming with
  one unambiguous Health Score definition, while excluding bare numbers prevents silently stamping
  the device region onto foreign contacts.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords()` streams `.phoneEntry(Contact)` per phone number and
  `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  fetching name, work, phonetic, email, postal, URL, social, IM, relation, birthday, date, and
  thumbnail descriptors alongside mandatory keys (`AGENTS.md §3`) and parsing via
  `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)` after normalizing directional scalars,
  Unicode `.decimal` digits, post-`+` spacing/parentheses, and 1–7 digit extensions (including
  `(ext. 123)`) and rejecting malformed `+0...` prefixes, domestic-only `"NA"` international
  formats, multi-leading-zero truncations, and DTMF/vanity text (`AGENTS.md §3`).
- `ContactListViewModel.getContacts()` ingests in cancellation-safe, coalesced 50-item batches
  (`AGENTS.md §3`), queues follow-up passes when edits or saves complete during an active scan,
  builds `AddressBookCountryProfile` across both phone-bearing and 0-phone contact cards, resolves
  non-`+` numbers into `countryCodeItems` or `invalidContacts` (re-evaluating if active regions
  changed mid-scan and re-applying live user toggles and out-of-pool overrides before publishing),
  detects `duplicateGroups` across unique `CNContact` cards (`§10`)
  off-thread, preserves user selections/overrides across refreshes via deterministic `Contact.id`
  validated against the raw phone string (retaining failed items' selections on partial saves and
  clearing all cached state on permission revocation), sorts via `localizedCaseInsensitiveCompare`
  (fallback `"Unknown name"`), and reloads on initial appearance, `.active` `scenePhase`,
  `.refreshable`, detail-sheet dismissal, and post-save.
- **Rationale:** Auto-refreshing reflects external Contacts edits immediately; streaming 0-phone
  cards enables phone-only + email-only duplicate matching without altering per-number views.
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`, `ContactListView.swift`.

### 4. Monogram Preview Rows, Bulk Selection & Floating Format CTA

- `Format Numbers` (`.formatNumbers`) lists `contactsNeedingFormatting` (via
  `formattedPhoneNumberIfNeeded()`) in `ContactView`: `ContactAvatarView`, name + capsule phone
  label, `ViewThatFits` monospaced-digit proposed + strikethrough original number, and
  `SelectionIndicatorView` (**default: checked**; full-row tap toggles). Header provides **Select
  All** / **Deselect All**; empty state shows green `checkmark.circle.fill` `EmptyStateRowView`
  ("All Numbers Formatted").
- Bottom CTA (`.glassProminent` on iOS 26+, `.borderedProminent` capsule on iOS 17–25) shows
  `"Format N Numbers"` (disabled at 0 or while saving). Tapping logs `.formatContacts`, blocks input
  with a full-screen scrim + `"Formatting..."` `ProgressView` overlay, batches edits per
  `CNContact.identifier` via `ContactStoreService.makeUpdatedContacts(from:)` using
  `CNLabeledValue.settingValue(_:)`, logs `.formatTypeSaved` when `SaveOperationResult.succeededCount
  > 0` (presenting an error alert if any read-only records fail), and reloads.
- **Rationale:** Flat pre-filtered rows avoid per-row blur/shadow overhead; batching per `CNContact`
  prevents sibling phone edits on multi-number contacts from overwriting each other.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`.

### 5. Invalid Contacts Tile & In-App Editing

- `Invalid` renders unparseable rows via `InvalidContactRowView` (amber monogram avatar, name + label
  pill, monospaced raw number, `Edit` capsule) or green `EmptyStateRowView` ("No Invalid Contacts"),
  with a section footer noting unparseable numbers are never auto-formatted and can be tapped to
  edit. Row taps hydrate `CNContactViewController.descriptorForRequiredKeys()` via
  `fetchContactForDetailView(from:)` before presenting `ContactDetailView` (surfacing an alert and
  reloading instead of crashing if the card was deleted or unlinked externally), and reload contacts
  on sheet dismissal.
- **Rationale:** Surfaces short codes, extensions, and typos safely without a separate warning modal;
  explicit `EmptyStateRowView` with distinct section `.id(...)` prevents `ContentUnavailableView`
  from dropping its icon during `List` transitions.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `ContactDetailView.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `info.circle` opens `AboutView` (`Sheet.about`) as a single `Form`: hero card
  (`AppIconInApp`, `Clean Dial`, `ViewThatFits` `Util.appVersion()` + green `100% On-Device` badges);
  `About` links (**Privacy Policy** → `PrivacyPolicyView` disclosing full on-device contact field
  scope excluding notes, local-only country preferences, de-identified non-IDFA Firebase telemetry,
  and clickable GitHub/Google/Firebase links via `AppLinks`, **Share Clean Dial** `ShareLink`,
  **Report a Bug**, **Source Code** via `AppLinks`, using `Color.primary` titles, accent icons, and
  `Color.secondary` subtitle); and `Other Apps from the Developer` via `ios-shared` `OtherAppsView`
  (excluding Clean Dial, listing `Forecash`; logs `.tapOtherApp(name: app.appName)`).
- **Rationale:** Single `Form` scrolls cleanly at large Dynamic Type sizes; explicit
  `Color.primary` / `Color.secondary` overrides default blue `Link` / `ShareLink` text tinting.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `Util.swift`, `Sheet.swift`, `ios-shared`
  (`OtherApps`).

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `AppDelegate` configures `FirebaseCore`, `FirebaseAnalyticsWithoutAdIdSupport`, and
  `FirebaseCrashlytics` with `Info.plist` collection and ad-network registration disabled by default
  so `DEBUG` launches never start telemetry during `FirebaseApp.configure()`, while Release builds
  explicitly enable Analytics and Crashlytics (`AGENTS.md §3`).
- `FirebaseAnalyticsLogger` emits 14 typed `AnalyticsEvent` cases (`AnalyticsService.swift`):
  formatting (`format_contacts`, `AnalyticsEventSelectItem` / `select_item`),
  country-code addition/default/override, duplicate merge (`merge_duplicates`) and preview
  (`view_duplicate_preview`), invalid-contact detail, refresh, About/Privacy/Other Apps taps,
  authorization, and settings.
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`, Required Reason API
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences`), and unlinked,
  non-tracking Firebase Analytics and Crashlytics data categories (`ProductInteraction`,
  `CrashData`, `OtherDiagnosticData`, `DeviceID`, `CoarseLocation`).
- **Rationale:** Measures feature adoption and crashes with zero contact PII or ad IDs; typed events
  and an explicit app-level privacy manifest keep disclosures aligned with runtime behavior.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`, `PrivacyInfo.xcprivacy`,
  `GoogleService-Info.plist`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` on default branch (`AGENTS.md §2`) accepts `patch` / `minor` / `major` /
  `resubmit` plus optional `whats_new`, `custom_version`, and `dry_run`.
- Validates ASC secrets (`AGENTS.md §2`), bumps `MARKETING_VERSION` for `cleandial` in
  `cleandial.xcodeproj/project.xcproj`, commits if changed, tags `ios/vX.Y.Z`, creates GitHub Release
  + ASC version/What's New, polls Xcode Cloud until `VALID`, attaches build, and submits. `resubmit`
  verifies an editable/rejected ASC version, recreates the GitHub Release and remote tag to retrigger
  Xcode Cloud, clears rejected items, and resubmits.
- **Rationale:** Shares one immutable-tag pipeline across Clean Dial, Montage, and ForeCash, avoiding
  closed-train errors (`ITMS-90186` / `ITMS-90062`) with native Xcode Cloud build numbers.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` renders a region config card (**Default Country** picker persisted in
  `CountryCodePreferences` and **Active Countries** sheet listing auto-detected + user-pinned
  `CountryCatalog` regions across ~240 ISO territories with swipe-left unpinning, searchable by
  country name, ISO code, or `+callingCode` prefix) above resolved rows
  (or "All Country Codes Present" `EmptyStateRowView`).
- `CountryCodeResolver` forms a personal candidate pool (default + address-book `+CC`/postal +
  user-pinned + contact-hint regions), preserves extensions (`ext.`, `x`, `;ext=`, `(ext. ...)`),
  handles `00` and grouped/ungrouped `011` IDD prefixes (requiring a non-zero ITU calling code)
  plus non-colliding embedded calling codes,
  rejects local numbers missing area codes before foreign-pool matching, domestic-only `"NA"`
  international formats (e.g., Australian `13 xx xx`), multi-leading-zero truncations, and
  DTMF/non-decimal symbols, validates territory ownership strictly, deduplicates by E.164, and
  scores sibling `+CC` phones, postal addresses, Unicode scripts, non-generic email ccTLDs
  (including `.uk` → `GB`), `libphonenumber` national grouping templates, type/label alignment, and
  prefix/org/surname affinity:
  - **Needs Review (unchecked):** Multi-country overlaps with `< 25`-point margin (e.g., bare
    `9727072587` valid in `US` and `IN` without metadata) use `NeedsReviewCountryCodeRowView` with
    1-tap candidate pills (`🇺🇸 +1`, `🇮🇳 +91`, `Other…`; cannot be checked without picking a
    country).
  - **Ready to Add (checked):** Unique or `>= 25`-margin matches use `ReadyCountryCodeRowView` with
    **Select All** / **Deselect All**, reason tags, and tappable override pill (`🇮🇳 +91 ▾` →
    `CountryPickerSheet` filtered to territories whose numbering plan accepts the number, including
    shared toll-free ranges in non-primary territories such as `CA`, `JE`, `GG`, `IM`, and `KZ`).
- Teal CTA (`"Add Country Code to N Numbers"`) saves via
  `ContactStoreService.savePhoneNumberUpdates(_:)` in `.international` format (preserving `+CC` and
  extensions), logging `.addCountryCodes`.
- **Rationale:** Scoping candidates to the user's country pool prevents 240-country false collisions
  globally (`US`, `IN`, `SG`, `AU`, `BR`, `CN`, `KR`, `RO`, etc.) while keeping true ambiguities
  unchecked until confirmed.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `ContactStoreService.swift`.

### 10. Duplicate Contact Detection, Preview & Non-Destructive Merging

- `Duplicates` lists multi-card clusters (or "No Duplicate Contacts" `EmptyStateRowView`) detected by
  `DuplicateDetector` via `O(n)` hash buckets and two-phase Union-Find components across unique
  `CNContact.identifier`s (including 0-phone cards; respects iOS-linked cards via
  `CNContactFetchRequest.unifyResults = true`, never matching explicit distinct `+CC`s via national
  digits or letting `.needsReview` edges absorb established `.high` clusters):
  - **Ready to Merge (checked):** Non-empty phone/email exact duplicates, or shared canonical
    phone+extension/email with identical, compatible (subset, 1-letter initial, missing middle name),
    or one-side-blank person names and no suffix (`Jr.`/`Sr.`) or birthday conflict, with **Select
    All** / **Deselect All**.
  - **Needs Review (unchecked):** Exact same full/org name with **no** shared phone or email
    (including 0-phone/0-email pairs and phone-only + email-only splits), ambiguous missing-`+`
    national-digit matches, main-line vs. extension pairs, organization-only + person pairs, or
    shared phone/email with conflicting names, suffixes, or birthdays.
- `DuplicateGroupRowView` shows overlapping monogram avatars, card-count badge, reason pill, summary,
  and a **Preview** capsule opening `DuplicateGroupDetailSheet` dynamically bound by `group.id` (logs
  `.viewDuplicatePreview`; shows merged result with `+ Added` badges above `Kept as Primary` /
  `Merged & Removed` source cards and single-group merge CTA).
- Purple CTA (`"Merge N Duplicate Groups"`) presents `.confirmationDialog` then runs
  `ContactStoreService.mergeDuplicateGroups(_:)` (logs `.mergeDuplicates(groupCount:)` for succeeded
  groups): `ContactMerger` updates the richest survivor `CNContact` in-place (preserving unentitled
  survivor notes while disclosing in UI copy that iOS restricts transferring notes from removed
  cards, preserving survivor `CNLabeledValue` IDs via `settingLabel`/`settingValue`, keeping
  distinct phone extensions and vanity/SIP strings while collapsing duplicate phones only to valid
  parsed explicit `+` numbers, structuring single-field full names and upgrading 1-letter initial
  names without duplicating middle or family tokens, enriching yearless birthdays, normalizing
  `.organization` → `.person` when person names are present,
  combining distinct emails/URLs/social/IM/relations/dates, enriching compatible postal addresses
  without colliding cross-state/country entries, and lazy-fetching donor + survivor
  `CNContactImageDataKey` per `AGENTS.md §3`), deletes absorbed cards in one `CNSaveRequest` per
  group, and preserves same-container `CNGroup` memberships best-effort.
- **Rationale:** Hash-bucketed Union-Find handles 3+ card transitive clusters in linear average time;
  review tiers protect shared family landlines and common names; in-place survivor `CNSaveRequest`s
  keep merges atomic and lossless without Apple's restricted notes entitlement.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `CleanupCategory.swift`, `AddressBookHealth.swift`, `DashboardHeaderView.swift`,
  `AnalyticsService.swift`.
