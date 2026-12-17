# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** paths are under `cleandial/` (except repo-root
`GoogleService-Info.plist`; targets and tests in `AGENTS.md §2`).

## Implemented Features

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

### 2. Contacts Health Hub, 3×2 Smart Tiles, Search & International Standard

- Header renders optional `AccountFilterBar` (when multiple `CNContainer`s exist or an account
  filter is active), `HealthSummaryCard` (circular `AddressBookHealth` ring over
  `max(totalContacts, totalContactCards, issueCount)`, capped at 99% while unignored issues remain,
  initial-scan spinner, monospaced summary), optional post-action **Undo** confirmation banner, and
  a 3×2 `SmartTileGrid` for `CleanupCategory` (`Format Numbers` [**Default**], `Country Codes`,
  `Duplicates`, `Invalid`, `Card Polish`, `Incomplete`).
- Native `.searchable` filters active-category rows live by name, raw or punctuation-stripped
  digits, label, country/calling code, diagnosis, or reason badge (`"No Matching Results"` empty
  state when filtered to zero). Tile taps swap the active section and floating `safeAreaInset` CTA
  in-place (`.selection` haptics, no push navigation). `Format Numbers` formats explicit-`+` numbers
  to `PhoneNumberFormat.international` (preserving extensions); ITU E.164 is internal-only for
  canonical comparison/deduplication, and non-`+` numbers route only to `Country Codes` (`§9`).
- **Rationale:** Symmetric 3×2 tiles separate non-destructive phone/card edits from destructive
  duplicate merges and incomplete-card removals without drill-downs; `International`-only output
  stays readable, extension-safe, and roaming-dialable under one Health Score.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords(inContainer:)` streams `.phoneEntry(Contact)` per phone
  and `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  optionally scoped via `CNContact.predicateForContactsInContainer(withIdentifier:)`, fetching name,
  work, phonetic, email, postal, URL, social, IM, relation, birthday, date, and thumbnail
  descriptors alongside `AGENTS.md §3` keys. Shared `Contact` / `CountryCodeResolver` parsing calls
  `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)` after normalizing directional scalars,
  Unicode `.decimal` digits, post-`+` spacing/parentheses, and 1–7 digit extensions (`ext.`, `x`,
  `;ext=`, `(ext. ...)`), rejecting `+0...` prefixes, domestic-only `"NA"` international formats,
  multi-leading-zero truncations, and DTMF/vanity/non-decimal text.
- `ContactListViewModel.getContacts()` ingests 50-item batches (`AGENTS.md §3`), queues a follow-up
  pass when edits/saves finish mid-scan, builds `AddressBookCountryProfile` across all cards,
  resolves non-`+` numbers into `countryCodeItems` or `invalidContacts`, analyzes smart invalid
  repairs (`§5`), detects `duplicateGroups` (`§10`), `cardPolishItems` (`§11`), and
  `incompleteCardItems` (`§12`) off-thread, filters SHA-256-ignored suggestions (`§13`), preserves
  selections, country overrides, and merge customizations across refreshes, and reloads on initial
  appearance, `.active` `scenePhase`, `.refreshable`, container change, detail dismissal, and
  post-save/undo.
- **Rationale:** Auto-refreshing reflects external Contacts edits immediately; background off-thread
  resolution keeps scrolling smooth across all six categories.
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`, `CardHygieneEngine.swift`,
  `InvalidNumberRepairEngine.swift`, `ContactListView.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` lists `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`) via
  `ContactView` (`ContactAvatarView`, name + label pill, `ViewThatFits` monospaced proposed +
  strikethrough raw number, `SelectionIndicatorView`, **default: checked**, full-row tap toggle,
  swipe-to-ignore), header **Select All** / **Deselect All**, and green `checkmark.circle.fill`
  `EmptyStateRowView` ("All Numbers Formatted").
- Bottom CTA (`.glassProminent` on iOS 26+, `.borderedProminent` capsule on iOS 17–25) reads
  `"Format N Numbers"` (disabled at 0 or while saving); tapping logs `.formatContacts`, captures
  pre-edit session undo snapshots, batches updates per `CNContact.identifier` via
  `ContactStoreService.makeUpdatedContacts(from:)` (`CNLabeledValue.settingValue(_:)`)—automatically
  collapsing same-card explicit-`+` canonical E.164+extension duplicates created when formatting or
  adding a country code matches an existing sibling phone on the same card while preserving richer
  labels—logs `.formatTypeSaved` when `SaveOperationResult.succeededCount > 0`, alerts on read-only
  failures, and reloads.
- **Rationale:** Per-`CNContact` batching prevents sibling phone edits from clobbering each other,
  and same-card deduplication prevents `Country Codes` / `Format Numbers` from leaving twin
  `+1 415-555-0142` entries on one contact.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` analyzes unparseable numbers off-thread via `InvalidNumberAnalyzer` into
  `InvalidNumberItem` rows rendered with `SmartInvalidContactRowView` (amber monogram, proposed
  before/after preview when repairable, specific diagnostic subtitle, and 1-tap inline repair pills
  alongside **Edit** and **Keep As-Is** / swipe-to-ignore):
  - **Multi-number strings** (`/` , `,`, `;` non-extension, `\n`, `|`, `or`, `&`, 2–5 valid
    numbers): 1-tap **Split into N** updates the first `CNLabeledValue` in-place (preserving its ID
    and label) and inserts formatted sibling phone entries.
  - **Alphanumeric vanity numbers** (`>= 2` prefix digits + ITU E.161 keypad letters validated by
    `PhoneNumberKit`, e.g. `1-800-MY-APPLE`): 1-tap **Use +1 800-692-7753** (rejects plain words
    like `"Receptionist"`).
  - **Misplaced email addresses** (`user@domain.tld` in a phone field): 1-tap **Move to Email**
    removes the broken phone entry and appends to `emailAddresses` if not already present.
  - **Carrier / service / star-hash short codes** (`*86`, `#646#`, 3–6 digit codes like `611`):
    1-tap **Keep Code** dismisses via `IgnoredSuggestionsStore`.
  - **Arbitrary typos**: diagnostics (`Invalid +0 country prefix`, `Too short`, `Too long`,
    `Contains non-phone text`, `Unrecognized number format`) + **Edit** to hydrate
    `fetchContactForDetailView(from:)` and present `ContactDetailView`.
- **Rationale:** Resolves common real-world invalid patterns in one tap (with session undo) without
  forcing round-trips through `CNContactViewController`.
- **Files:** `InvalidNumberRepairEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactListViewModel.swift`, `ContactListView.swift`, `ContactDetailView.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `info.circle` presents `AboutView` (`Sheet.about`) in one `Form`: hero card
  (`AppIconInApp`, `Clean Dial`, `ViewThatFits` `Util.appVersion()` + green `100% On-Device`
  badges); `About` rows (**Privacy Policy** → `PrivacyPolicyView` covering non-note contact and
  container scope, in-memory contact/undo storage, local country preferences and SHA-256 dismissed
  suggestion hashes, user-initiated `.vcf` backups, non-IDFA Firebase telemetry, and
  GitHub/Google/Firebase `AppLinks`; **Share Clean Dial** `ShareLink`; **Report a Bug** and
  **Source Code** via `AppLinks`); and `Other Apps from the Developer` (`OtherAppsView`, listing
  `Forecash` and logging `.tapOtherApp(name: app.appName)`).
- **Rationale:** Single `Form` scales with Dynamic Type while keeping privacy disclosures aligned
  with local storage behavior.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `Util.swift`, `Sheet.swift`, `ios-shared`
  (`OtherApps`).

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `AppDelegate` disables `Info.plist` collection and ad-network registration by default so `DEBUG`
  never starts telemetry during `FirebaseApp.configure()`, enabling Analytics and Crashlytics only
  in Release (`AGENTS.md §2`–`§3`).
- `FirebaseAnalyticsLogger` logs 21 typed `AnalyticsEvent` cases across formatting, country-code
  save/default/override, duplicate merge/preview, invalid detail and smart repair
  (`repair_invalid_contact`), card polish (`polish_cards`), incomplete card removal
  (`remove_incomplete_cards`), dismissed suggestions (`ignore_suggestion`), session undo
  (`undo_cleanup`), vCard backup (`export_vcard_backup`), account filtering (`filter_container`),
  refresh, About/Privacy/Other Apps, authorization, and settings.
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`,
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences` and SHA-256
  `IgnoredSuggestionsStore` digests), and unlinked non-tracking `ProductInteraction`, `CrashData`,
  `OtherDiagnosticData`, `DeviceID`, `CoarseLocation`.
- **Rationale:** Tracks feature adoption and crashes without PII or IDFA.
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
  - **Needs Review (unchecked):** Multi-country matches with `< 25`-point margin render
    `NeedsReviewCountryCodeRowView` with 1-tap `<flag> +<CC>` / `Other…` pills.
  - **Ready to Add (checked):** Unique or `>= 25`-margin matches render `ReadyCountryCodeRowView`
    with **Select All** / **Deselect All**, reason tags, and `<flag> +<CC> ▾` override pill.
- Teal CTA (`"Add Country Code to N Numbers"`) records undo snapshots and saves `.international`
  output via `ContactStoreService.savePhoneNumberUpdates(_:)`, logging `.addCountryCodes`.
- **Rationale:** Personal candidate pools prevent 240-territory false collisions while leaving true
  overlaps unchecked until confirmed.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `ContactStoreService.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- `Duplicates` lists multi-card clusters (or "No Duplicate Contacts" `EmptyStateRowView`) found by
  `DuplicateDetector` via `O(n)` hash buckets + two-phase Union-Find over unique
  `CNContact.identifier`s (`Ready to Merge` checked vs. `Needs Review` unchecked).
- `DuplicateGroupRowView` renders monograms, card-count badge, reason, and **Preview** /
  **Customized** → `DuplicateGroupDetailSheet` (`DuplicateMergeCustomization`):
  - Users can tap **Make Primary** on any source card to preserve that card's identifier and notes,
    pick a **Winning Name** or **Winning Photo** when multiple source cards differ, toggle
    individual phones, emails, and postal addresses on/off (guarded so at least one phone/email
    remains when contact points exist), or tap **Reset** to restore automatic defaults.
  - Customizations persist across refreshes in `ContactListViewModel` and apply to both single-group
    and batch merges.
- Purple CTA (`"Merge N Duplicate Groups"`) confirms via `.confirmationDialog`, captures pre-merge
  survivor + absorbed card undo snapshots (`MergeGroupUndoSnapshot`), and executes
  `ContactStoreService.mergeDuplicateGroups(_:)` atomically per group, preserving `CNGroup`
  memberships best-effort.
- **Rationale:** Gives power users full control over primary survivorship, names, photos, and stale
  work/address fields while keeping automatic defaults one-tap simple.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` (`CleanupCategory.cardPolish`, indigo `sparkles`) runs `CardPolishEngine` across
  unique `CNContact` cards to propose non-destructive in-place card cleanups (`CardPolishRowView`):
  - **Same-card duplicate phones & emails:** Collapses phone entries resolving to identical
    unambiguous canonical E.164+extension (preferring explicit-`+` international strings and richer
    labels) and case-insensitive duplicate, whitespace-padded, or `ALL CAPS` email addresses.
  - **Smart phone label upgrades:** Normalizes raw vCard/CardDAV uppercase tokens (`CELL`, `MOBILE`,
    `IPHONE`, `VOICE`, `TEL`, `HOME`, `WORK`, `MAIN`, `FAX`) to native `CNLabel` constants and
    upgrades blank/`other` labels when `PhoneNumberKit` reports unambiguous `.mobile` or `.pager`
    ranges (or `.fixedLine`/`.tollFree` → `main` on `.organization` cards), never guessing on NANP
    `.fixedLineOrMobile` numbers.
  - **Conservative name & company hygiene:** Trims leading/trailing/repeated whitespace, fixes
    `ALL CAPS` (`>= 3` letters, preserving 2-letter initials/acronyms/Roman numerals like `AJ`,
    `DJ`, `MD`, `III`) and `all lowercase` names (preserving nobiliary particles like `de`, `van`,
    `von` and hyphen/apostrophe boundaries like `Marie-Claire`, `O'Connor`), and splits single-field
    person names stuffed into `givenName` when `middleName`/`familyName` are empty (2-word splits
    `Ready to Polish` checked; 3-word splits `Needs Review` unchecked; company indicators skipped).
- Indigo CTA (`"Polish N Contacts"`) captures undo snapshots and saves via
  `ContactStoreService.saveModifiedContacts(_:)`, logging `.polishCards`.
- **Rationale:** Fixes intra-card sync clutter without churning valid CamelCase emails, NANP labels,
  or two-letter initials.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 12. Empty, Ghost & Incomplete Contact Cleanup

- `Incomplete` (`CleanupCategory.incompleteCards`, pink
  `person.crop.circle.badge.exclamationmark`) runs `IncompleteCardsEngine` across unique `CNContact`
  cards (`IncompleteCardRowView`):
  - **Empty Ghost Cards (`Ready`, checked by default):** Zero person/company name, zero phones,
    emails, addresses, URLs, social/IM profiles, and zero birthdays/dates/relations/photos.
  - **Needs Review (unchecked by default):** **Missing Name** cards (phone/email/address present
    with no person or organization name) and **No Phone or Email** name-only cards (excluding cards
    carrying birthdays, dates, relations, or photos kept intentionally for Calendar reminders),
    each offering an inline **Edit Contact** pill (`ContactDetailView`) alongside selection
    checkboxes and swipe-to-ignore.
- Pink CTA (`"Remove N Contacts"`) confirms via `.confirmationDialog` (noting iOS's contact-notes
  restriction), captures pre-delete `DeletedContactUndoSnapshot`s (with container, group, and lazy
  photo data), and deletes via `ContactStoreService.deleteContacts(_:)`, logging
  `.removeIncompleteCards`.
- **Rationale:** Safely clears blank sync artifacts while protecting birthday-only family cards and
  requiring explicit opt-in before deleting partial contacts.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 13. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Keep As-Is / Swipe-to-Ignore:** Every row across all six categories supports swipe-to-ignore
  (plus inline **Keep Code** / **Keep As-Is** on `Invalid`), persisted in `IgnoredSuggestionsStore`
  strictly as 64-hex-char `CryptoKit.SHA256` digests (`"cleandial.ignore.v1|category|id|sig"`).
  Ignored suggestions no longer count against `AddressBookHealth` (making `100%` reachable with
  intentional short codes or homonyms) and can be restored individually or all at once via
  `IgnoredItemsSheet` (toolbar menu or per-category `"N ignored • Manage"` footer).
- **In-Memory Session Undo (`UndoJournal`):** Every save, repair, polish, merge, and removal pushes
  a `CleanupUndoEntry` (`ContactUndoOperation`: `.restoreModifiedContacts`,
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
- **Rationale:** Removes bulk-editing anxiety with instant undo and portable `.vcf` backups while
  preserving strict zero-PII-at-rest privacy guarantees.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`, `ContactStoreService.swift`, `ContactListViewModel.swift`,
  `ContactListView.swift`.
