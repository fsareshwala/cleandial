# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** paths are under `cleandial/` (except repo-root
`GoogleService-Info.plist`; targets and tests in `AGENTS.md §2`).

## Implemented Features (v1.1.4 Baseline)

### 1. Contacts Permission Flow & Authorization States

- `MainView` switches on `CNContactStore.authorizationStatus(for: .contacts)`
  (`NSContactsUsageDescription` discloses on-device formatting, country-code inference, and
  duplicate merging):
  - `.authorized` / `.limited` → `ContactListView`.
  - `.notDetermined` → `LandingView` (`LogoHeaderView`, three `FeatureView` callouts covering
    formatting, country codes/duplicates, and on-device privacy, plus **Continue** to request access
    and refresh `authorizationStatus`).
  - `.denied` / `@unknown default` → `DeniedView` (`ActionView`, **Open Settings** via
    `UIApplication.openSettingsURLString`).
  - `.restricted` → `RestrictedView` (`MessageView` for parental/device restrictions).
- **Rationale:** Pre-explains Contacts scope and on-device privacy before the OS prompt.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`,
  `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Inline Smart Tiles, Search & International Standard

- Header renders optional `AccountFilterBar` (when multiple `CNContainer`s exist or an account
  filter is active), `HealthSummaryCard` (circular `AddressBookHealth` ring over
  `max(totalContacts, totalContactCards, issueCount)`, capped at 99% while issues remain,
  initial-scan spinner, monospaced summary) above a 2×2 `SmartTileGrid` for `CleanupCategory`
  (`Format Numbers` [**Default**], `Country Codes`, `Duplicates`, `Invalid`), plus `.searchable`
  filtering across active-category rows by name, raw or punctuation-stripped digits, label, country,
  or reason.
- Tile taps swap the active section and floating `safeAreaInset` CTA in-place (`.selection` haptics,
  no push navigation). `Format Numbers` formats explicit-`+` numbers to
  `PhoneNumberFormat.international` (preserving extensions); ITU E.164 is internal-only for
  canonical comparison/deduplication, and non-`+` numbers route only to `Country Codes` (`§9`).
- **Rationale:** Avoids tab-bar crowding and drill-downs; `International`-only output (omitting
  country-stripping `National` and machine-wire `e.164`) stays readable, extension-safe, and
  roaming-dialable under one Health Score, and excluding bare numbers avoids stamping the device
  region onto foreign contacts.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords()` streams `.phoneEntry(Contact)` per phone and
  `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  fetching name, work, phonetic, email, postal, URL, social, IM, relation, birthday, date, and
  thumbnail descriptors alongside `AGENTS.md §3` keys. Shared `Contact` / `CountryCodeResolver`
  parsing calls `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)` after normalizing
  directional scalars, Unicode `.decimal` digits, post-`+` spacing/parentheses, and 1–7 digit
  extensions (`ext.`, `x`, `;ext=`, `(ext. ...)`), rejecting `+0...` prefixes, domestic-only `"NA"`
  international formats (e.g. Australian `13 xx xx`), multi-leading-zero truncations, and
  DTMF/vanity/non-decimal text.
- `ContactListViewModel.getContacts()` ingests 50-item batches (`AGENTS.md §3`), queues a follow-up
  pass when edits/saves finish mid-scan, builds `AddressBookCountryProfile` across all cards,
  resolves non-`+` numbers into `countryCodeItems` or `invalidContacts` (re-evaluating if active
  regions changed mid-scan and re-applying live toggles and out-of-pool overrides), detects
  `duplicateGroups` across unique `CNContact` cards (`§10`) off-thread, preserves selections and
  overrides via raw-phone-validated `Contact.id` (retaining failed items on partial save; clearing
  cache on permission revocation), sorts via `localizedCaseInsensitiveCompare` (fallback
  `"Unknown name"`), and reloads on initial appearance, `.active` `scenePhase`, `.refreshable`,
  detail dismissal, and post-save.
- **Rationale:** Auto-refreshing reflects external Contacts edits immediately; streaming 0-phone
  cards enables phone-only + email-only duplicate matching without altering per-number views.
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`, `ContactListView.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` lists `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`) via
  `ContactView` (`ContactAvatarView`, name + label pill, `ViewThatFits` monospaced proposed +
  strikethrough raw number, `SelectionIndicatorView`, **default: checked**, full-row tap toggle),
  header **Select All** / **Deselect All**, and green `checkmark.circle.fill` `EmptyStateRowView`
  ("All Numbers Formatted").
- Bottom CTA (`.glassProminent` on iOS 26+, `.borderedProminent` capsule on iOS 17–25) reads
  `"Format N Numbers"` (disabled at 0 or while saving); tapping logs `.formatContacts`, shows a
  scrim + `"Formatting..."` `ProgressView`, batches updates per `CNContact.identifier` via
  `ContactStoreService.makeUpdatedContacts(from:)` (`CNLabeledValue.settingValue(_:)`)—automatically
  collapsing same-card explicit-`+` canonical E.164+extension duplicates created when formatting or
  adding a country code matches an existing sibling phone on the same card while preserving richer
  labels—logs `.formatTypeSaved` when `SaveOperationResult.succeededCount > 0` (alerting on
  read-only failures), and reloads.
- **Rationale:** Flat rows avoid per-row blur/shadow cost; per-`CNContact` batching prevents sibling
  phone edits from clobbering each other, and same-card deduplication prevents `Country Codes` /
  `Format Numbers` from leaving twin `+1 415-555-0142` entries on one contact.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` analyzes unparseable numbers off-thread via `InvalidNumberAnalyzer` into
  `InvalidNumberItem` rows rendered with `SmartInvalidContactRowView` (amber monogram, proposed
  before/after preview when repairable, specific diagnostic subtitle, and 1-tap inline repair pills
  alongside **Edit** and **Keep As-Is** / swipe-to-ignore):
  - **Multi-number strings** (`/`, `,`, `;` non-extension, `\n`, `|`, `or`, `&`, 2–5 valid
    numbers): 1-tap **Split into N** updates the first `CNLabeledValue` in-place and inserts
    formatted sibling phone entries.
  - **Alphanumeric vanity numbers** (`>= 2` prefix digits + ITU E.161 keypad letters validated by
    `PhoneNumberKit`, e.g. `1-800-MY-APPLE`): 1-tap **Use +1 800-692-7753**.
  - **Misplaced email addresses** (`user@domain.tld` in a phone field): 1-tap **Move to Email**
    removes the broken phone entry and appends to `emailAddresses`.
  - **Carrier / service / star-hash short codes** (`*86`, `#646#`, 3–6 digit codes like `611`):
    1-tap **Keep Code** dismisses via `IgnoredSuggestionsStore`.
  - **Arbitrary typos**: diagnostics + **Edit** via `ContactDetailView`.
- **Rationale:** Resolves common real-world invalid patterns in one tap (with session undo) without
  forcing round-trips through `CNContactViewController`.
- **Files:** `InvalidNumberRepairEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactListViewModel.swift`, `ContactListView.swift`, `ContactDetailView.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `info.circle` presents `AboutView` (`Sheet.about`) in one `Form`: hero card
  (`AppIconInApp`, `Clean Dial`, `ViewThatFits` `Util.appVersion()` + green `100% On-Device`
  badges); `About` rows (**Privacy Policy** → `PrivacyPolicyView` covering non-note contact scope,
  local country preferences, non-IDFA Firebase telemetry, and GitHub/Google/Firebase `AppLinks`;
  **Share Clean Dial** `ShareLink`; **Report a Bug** and **Source Code** via `AppLinks`, styled with
  `Color.primary` titles, accent icons, `Color.secondary` subtitle); and `Other Apps from the
  Developer` (`OtherAppsView`, listing `Forecash` and logging `.tapOtherApp(name: app.appName)`).
- **Rationale:** Single `Form` scales with Dynamic Type; explicit `Color.primary` /
  `Color.secondary` suppresses default blue `Link` / `ShareLink` text tint.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `Util.swift`, `Sheet.swift`, `ios-shared`
  (`OtherApps`).

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `AppDelegate` disables `Info.plist` collection and ad-network registration by default so `DEBUG`
  never starts telemetry during `FirebaseApp.configure()`, enabling Analytics and Crashlytics only
  in Release (`AGENTS.md §2`–`§3`).
- `FirebaseAnalyticsLogger` logs 20 typed `AnalyticsEvent` cases across formatting
  (`format_contacts`, `AnalyticsEventSelectItem` / `select_item`), country-code
  save/default/override, duplicate merge/preview (`merge_duplicates`, `view_duplicate_preview`),
  invalid detail and smart repair (`repair_invalid_contact`), card polish (`polish_cards`),
  dismissed suggestions (`ignore_suggestion`), session undo (`undo_cleanup`), vCard backup
  (`export_vcard_backup`), account filtering (`filter_container`), refresh, About/Privacy/Other
  Apps, authorization, and settings.
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`,
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences`), and unlinked
  non-tracking `ProductInteraction`, `CrashData`, `OtherDiagnosticData`, `DeviceID`,
  `CoarseLocation`.
- **Rationale:** Tracks feature adoption and crashes without PII or IDFA while keeping manifest
  disclosures aligned with runtime behavior.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`, `PrivacyInfo.xcprivacy`,
  `GoogleService-Info.plist`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` (`AGENTS.md §2`) takes `patch` / `minor` / `major` / `resubmit` plus
  optional `whats_new`, `custom_version`, `dry_run`: validates ASC secrets, bumps `cleandial`
  `MARKETING_VERSION`, commits if changed, tags `ios/vX.Y.Z`, creates GitHub Release + ASC
  version/What's New, waits for Xcode Cloud `VALID` build, attaches it, and submits. `resubmit`
  verifies an editable/rejected ASC version, recreates Release + remote tag to retrigger Xcode
  Cloud, clears rejected items, and resubmits.
- **Rationale:** Reuses one immutable-tag pipeline across Clean Dial, Montage, and ForeCash,
  avoiding closed-train errors (`ITMS-90186` / `ITMS-90062`) via native Xcode Cloud build numbers.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` shows a region card (**Default Country** in `CountryCodePreferences`; **Active
  Countries** sheet of auto-detected + user-pinned `CountryCatalog` regions across ~240 ISO
  territories with swipe-left unpin and search by name, ISO code, or `+callingCode`, including bare
  `+`) above resolved rows or "All Country Codes Present" `EmptyStateRowView`.
- Using `§3` sanitization/extension rules, `CountryCodeResolver` builds a candidate pool (default +
  address-book `+CC`/postal + pinned + contact-hint regions), handles `00` and grouped/ungrouped
  `011` IDD prefixes (non-zero ITU calling code) plus non-colliding embedded calling codes, rejects
  area-code-less local numbers before foreign-pool matching, enforces strict territory ownership,
  deduplicates by E.164, and scores sibling `+CC` phones, postal addresses, Unicode scripts,
  non-generic email ccTLDs (`.uk` → `GB`), `libphonenumber` grouping templates, type/label
  alignment, and prefix/org/surname affinity:
  - **Needs Review (unchecked):** Multi-country matches with `< 25`-point margin (e.g. `US`/`IN`
    10-digit overlap without metadata) render `NeedsReviewCountryCodeRowView` with 1-tap `<flag>
    +<CC>` / `Other…` pills (uncheckable until picked).
  - **Ready to Add (checked):** Unique or `>= 25`-margin matches render `ReadyCountryCodeRowView`
    with **Select All** / **Deselect All**, reason tags, and `<flag> +<CC> ▾` override pill
    (`CountryPickerSheet` filtered to territories accepting the number, including shared toll-free
    ranges in `CA`, `JE`, `GG`, `IM`, `KZ`).
- Teal CTA (`"Add Country Code to N Numbers"`) saves `.international` output via
  `ContactStoreService.savePhoneNumberUpdates(_:)`, logging `.addCountryCodes`.
- **Rationale:** Personal candidate pools prevent 240-territory false collisions while leaving true
  overlaps unchecked until confirmed.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `ContactStoreService.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- `Duplicates` lists multi-card clusters (or "No Duplicate Contacts" `EmptyStateRowView`) found by
  `DuplicateDetector` via `O(n)` hash buckets + two-phase Union-Find over unique
  `CNContact.identifier`s (including 0-phone cards; honors
  `CNContactFetchRequest.unifyResults = true`, never matches distinct explicit `+CC`s by national
  digits, and prevents `.needsReview` edges from absorbing `.high` clusters):
  - **Ready to Merge (checked):** Exact non-empty phone/email duplicates, or shared canonical
    phone+extension/email with identical, compatible (subset, 1-letter initial, missing middle), or
    one-side-blank person names and no suffix (`Jr.`/`Sr.`) or birthday conflict (**Select All** /
    **Deselect All**).
  - **Needs Review (unchecked):** Same full/org name without shared phone/email (0-phone/0-email or
    phone-only + email-only splits), ambiguous bare national-digit matches, main-line vs. extension
    pairs, org-only + person pairs, or shared phone/email with name/suffix/birthday conflicts.
- `DuplicateGroupRowView` renders monograms, card-count badge, reason, and **Preview** /
  **Customized** → `DuplicateGroupDetailSheet` bound by `group.id` (logs `.viewDuplicatePreview`;
  supports `DuplicateMergeCustomization` so users can tap **Make Primary** on any source card, pick
  a **Winning Name** or **Winning Photo** when cards differ, toggle individual phones, emails, and
  postal addresses on/off while safeguarding at least one contact point, or **Reset** to automatic
  defaults). Customizations persist across refreshes in `ContactListViewModel`.
- Purple CTA (`"Merge N Duplicate Groups"`) confirms via `.confirmationDialog` then runs
  `ContactStoreService.mergeDuplicateGroups(_:)` (logging `.mergeDuplicates(groupCount:)` for
  succeeded groups): `ContactMerger` mutates the richest survivor `CNContact` in-place—retaining
  unentitled survivor notes (UI discloses iOS blocks copying removed-card notes) and survivor
  `CNLabeledValue` IDs (`settingLabel`/`settingValue`), preserving distinct extensions and
  vanity/SIP strings while collapsing duplicate phones to valid explicit-`+` forms, structuring
  single-field names and expanding 1-letter initials without middle/family duplication, enriching
  yearless birthdays and compatible same-state/country postal addresses, normalizing `.organization`
  → `.person` when person names exist, unioning distinct emails/URLs/social/IM/relations/dates, and
  lazy-fetching `CNContactImageDataKey` (`AGENTS.md §3`)—deletes absorbed cards in one
  `CNSaveRequest` per group, and preserves same-container `CNGroup` memberships best-effort.
- **Rationale:** Two-phase Union-Find resolves 3+ card transitive clusters in linear average time
  while protecting shared landlines and homonyms; in-place survivor `CNSaveRequest`s stay atomic
  without Apple's restricted notes entitlement.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` (`CleanupCategory.cardPolish`, indigo `sparkles`) runs `CardPolishEngine` across
  unique `CNContact` cards to propose non-destructive in-place card cleanups (`CardPolishRowView`):
  collapsing same-card duplicate phones and duplicate/whitespace/`ALL CAPS` emails, normalizing raw
  vCard labels (`CELL`, `VOICE`, `TEL`, `IPHONE`, etc.) and upgrading blank/`other` labels on
  unambiguous `.mobile`/`.pager` ranges (never guessing on NANP `.fixedLineOrMobile`), and fixing
  `ALL CAPS` (`>= 3` letters, preserving 2-letter initials/acronyms), `all lowercase`, excess
  whitespace, and single-field person names stuffed into `givenName`.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 12. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Keep As-Is / Swipe-to-Ignore:** Every row supports swipe-to-ignore, persisted in
  `IgnoredSuggestionsStore` strictly as 64-hex-char `CryptoKit.SHA256` digests. Ignored suggestions
  no longer count against `AddressBookHealth` (making `100%` reachable with intentional short codes
  or separate homonyms) and can be restored individually or all at once via `IgnoredItemsSheet`.
- **In-Memory Session Undo (`UndoJournal`):** Every save and duplicate merge pushes a
  `CleanupUndoEntry` (`ContactUndoOperation`: `.restoreModifiedContacts`,
  `.recreateDeletedContacts` via fresh `CNMutableContact` copies into original containers/groups, or
  `.revertDuplicateMerges`) held strictly in memory while Clean Dial is open, surfaced via a
  top-leading **Undo** toolbar button, dismissible post-action Undo banner, and `UndoHistorySheet`.
- **1-Tap `.vcf` Backup Snapshot:** Toolbar menu **Export Contacts Backup (.vcf)** runs
  `VCardBackupExporter.makeVCardData(from:chunkSize: 50)` off-thread using freshly initialized
  `CNMutableContact` copies (avoiding `CNContactNoteKey` access, `CNPropertyNotFetchedException`,
  and bulk full-res image OOM by embedding compact thumbnails) and presents SwiftUI `.fileExporter`
  (`VCardBackupDocument`, `UTType.vCard`).
- **Account (`CNContainer`) Filter:** `ContactStoreService.fetchContainers()` enumerates device
  containers (`iCloud`, `CardDAV`, `Exchange`, `On My Device`) with contact counts; selecting an
  account via `AccountFilterBar` or the toolbar menu scopes scanning and health metrics to that
  container.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`, `ContactStoreService.swift`, `ContactListViewModel.swift`,
  `ContactListView.swift`.
