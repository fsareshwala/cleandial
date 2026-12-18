# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** paths are under `cleandial/` (except repo-root
`GoogleService-Info.plist`; targets and tests in `AGENTS.md §2`).

## Implemented Features

### 1. Contacts Permission Flow & Authorization States

- `MainView` switches on `CNContactStore.authorizationStatus(for: .contacts)`
  (`NSContactsUsageDescription` discloses on-device formatting, country-code inference, and
  duplicate merging): `.authorized` / `.limited` → `ContactListView`; `.notDetermined` →
  `LandingView` (`LogoHeaderView`, three `FeatureView` callouts, **Continue** to request access and
  refresh `authorizationStatus`); `.denied` / `@unknown default` → `DeniedView` (`ActionView`,
  **Open Settings** via `UIApplication.openSettingsURLString`); `.restricted` → `RestrictedView`
  (`MessageView`).
- **Rationale:** Explains Contacts scope and on-device privacy before the OS prompt.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`,
  `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Dynamic Actionable Smart Tiles, Search & International Standard

- Header renders optional `AccountFilterBar` (`§13`), `HealthSummaryCard` (circular
  `AddressBookHealth` ring over `max(totalContacts, totalContactCards, issueCount)`, capped at 99%
  while unignored issues remain, initial-scan spinner, monospaced summary), post-action **Undo**
  banner (`§13`), and a dynamic `SmartTileGrid` showing only `actionableCategories` (`count > 0`
  among `Format Numbers` [**Default**], `Country Codes`, `Duplicates`, `Invalid`, `Card Polish`,
  `Incomplete`; single remaining tile spans full width, and 0-issue tiles hide completely).
- When the active category reaches 0 items, `selectedCategory` auto-advances to the next actionable
  tile (clearing stale search text), or hides the grid entirely to display a unified `"All Clean"`
  state when zero issues remain (also clearing stale search text). `.searchable` filters active rows by name, raw or
  punctuation-stripped digits, label, country/calling code, diagnosis, or badge (`"No Matching
  Results"` when empty), scoping **Select All** / **Deselect All**, selected counts, floating CTAs,
  and batch cleanup actions strictly to visible matching rows (and hiding the floating CTA when
  search matches 0 rows). Tile taps swap sections and floating `safeAreaInset` CTAs in-place
  (`.selection` haptics). `Format Numbers` formats explicit-`+` numbers to
  `PhoneNumberFormat.international` (preserving extensions); E.164 is internal-only for canonical
  comparison, and bare numbers route only to `Country Codes` (`§9`).
- **Rationale:** Hiding 0-count tiles eliminates dashboard clutter and auto-guides users through
  only the categories needing attention; `International`-only output stays readable, extension-safe,
  and roaming-dialable.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords(inContainer:)` streams `.phoneEntry(Contact)` per phone
  and `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  optionally scoped by `CNContact.predicateForContactsInContainer(withIdentifier:)` with
  `unifyResults = false` (isolating single-account scans and edits from linked cards in unselected
  containers), fetching name, work, phonetic, email, postal, URL, social, IM, relation, birthday,
  date, and thumbnail keys alongside `AGENTS.md §3` keys. `Contact` / `CountryCodeResolver` call
  `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)` after normalizing directional scalars,
  Unicode `.decimal` digits, post-`+` spacing/calling-code parentheses, and 1–7 digit extensions
  (`ext.`, `extn.`, `x`, `#`, `, ext.`, `;ext=`, `(ext. ...)`), rejecting `+0...`, non-calling-code
  `+(areaCode)` prefixes, unsplit `~` line-range suffixes, domestic-only `"NA"` international
  formats, multi-leading-zero truncations, and DTMF/vanity/non-decimal text.
- `ContactListViewModel.getContacts()` ingests 50-item batches (`AGENTS.md §3`), queues mid-scan
  follow-up reloads, builds `AddressBookCountryProfile`, resolves `countryCodeItems` /
  `invalidContacts`, and computes `InvalidNumberAnalyzer` (`§5`), `duplicateGroups` (`§10`),
  `cardPolishItems` (`§11`), and `incompleteCardItems` (`§12`) off-thread—filtering SHA-256-ignored
  items (`§13`), preserving selections/overrides/customizations, and reloading on appearance,
  `.active` `scenePhase`, `.refreshable`, container switch, detail dismiss, and save/undo.
- **Rationale:** Reflects external Contacts edits immediately while keeping 6-category resolution
  off the main thread.
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`, `CardHygieneEngine.swift`,
  `InvalidNumberRepairEngine.swift`, `ContactListView.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` lists `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`) via
  `ContactView` (`ContactAvatarView`, name + label pill, `ViewThatFits` proposed + strikethrough raw
  number, `SelectionIndicatorView`, **default: checked**, full-row tap), **Select All** /
  **Deselect All**, or green `checkmark.circle.fill` `EmptyStateRowView` ("All Numbers Formatted").
- Bottom CTA (`.glassProminent` on iOS 26+, `.borderedProminent` capsule on iOS 17–25) reads
  `"Format N Numbers"`; tapping logs `.formatContacts`, batches per `CNContact.identifier` via
  `ContactStoreService.makeUpdatedContacts(from:)` (`CNLabeledValue.settingValue(_:)`), collapses
  same-card explicit-`+` E.164+extension duplicates created against existing sibling numbers
  (preserving richer labels), logs `.formatTypeSaved` when `SaveOperationResult.succeededCount > 0`,
  alerts on read-only errors, and records undo (`§13`).
- **Rationale:** Per-`CNContact` batching prevents sibling overwrites, and same-card collapse stops
  `Format Numbers` / `Country Codes` from creating twin `+1 415-555-0142` entries on one card.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` maps unparseable numbers via `InvalidNumberAnalyzer` into `InvalidNumberItem` rows
  (`SmartInvalidContactRowView`: amber monogram, diff preview, diagnostic subtitle, 1-tap repair +
  **Edit** + **Keep As-Is**):
  - **Multi-number fields** (`/`, `,`, `;` non-extension, `\n`, `|`, `or`, `&`; 2–5 high-confidence
    valid numbers, skipping `,,` / `;;` DTMF pause strings): **Split into N** updates the primary
    `CNLabeledValue` in-place and inserts formatted siblings.
  - **Vanity numbers** (`>= 2` leading prefix digits before ITU E.161 letters validated with high
    confidence by `PhoneNumberKit`, e.g. `1-800-MY-APPLE`, rejecting plain words and text notes like
    `"Receptionist"` or `"Call 9am-5pm"`): **Use +1 800-692-7753**.
  - **Misplaced emails** (`user@domain.tld`, normalizing optional `mailto:` and excluding `sip:`
    VoIP URIs): **Move to Email** shifts entry into `emailAddresses`.
  - **Short / service codes** (`*86`, `#646#`, 3–6 digit `611`): **Keep Code** (`§13`).
  - **Other typos**: specific diagnostics (`Invalid +0 country prefix`, `Too short`, `Too long`,
    `Contains non-phone text`, `Unrecognized number format`) + **Edit** via
    `fetchContactForDetailView(from:)` → `ContactDetailView`.
- **Rationale:** Fixes common real-world invalid patterns in one reversible tap without forcing
  `CNContactViewController` round-trips.
- **Files:** `InvalidNumberRepairEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactListViewModel.swift`, `ContactListView.swift`, `ContactDetailView.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `ellipsis.rectangle` menu (**About Clean Dial**) presents `AboutView` (`Sheet.about`)
  in one `Form`: hero card
  (`AppIconInApp`, `Clean Dial`, `Util.appVersion()` + `100% On-Device` badges); `About` rows
  (**Privacy Policy** → `PrivacyPolicyView` covering non-note contact/container scope, in-memory
  contact/undo state, local country preferences, SHA-256 ignore hashes, user-initiated `.vcf`
  exports, non-IDFA Firebase telemetry, and `AppLinks`; **Share Clean Dial** `ShareLink`; **Bugs or
  Feature Requests**; **Source Code**); and `Other Apps from the Developer` (`OtherAppsView`,
  listing `Forecash` and logging `.tapOtherApp(name: app.appName)`).
- **Rationale:** Scales with Dynamic Type while keeping privacy disclosures aligned with storage.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `ContactListView.swift`, `Util.swift`,
  `Sheet.swift`, `ios-shared` (`OtherApps`).

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `AppDelegate` keeps telemetry disabled in `DEBUG` (never starting during
  `FirebaseApp.configure()`) and enables Analytics/Crashlytics only in Release (`AGENTS.md §2`–`§3`).
  `FirebaseAnalyticsLogger` logs 21 typed `AnalyticsEvent` cases: `format_contacts`, `AnalyticsEventSelectItem` (`select_item`), country-code save/default/override,
  `merge_duplicates`, `view_duplicate_preview`, invalid detail, `repair_invalid_contact`,
  `polish_cards`, `remove_incomplete_cards`, `ignore_suggestion`, `undo_cleanup`,
  `export_vcard_backup`, `filter_container`, refresh, About/Privacy/Other Apps, authorization, and
  settings.
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`,
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences` and
  `IgnoredSuggestionsStore`), and unlinked non-tracking `ProductInteraction`, `CrashData`,
  `OtherDiagnosticData`, `DeviceID`, `CoarseLocation`.
- **Rationale:** Measures adoption and crashes without PII or IDFA.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`, `PrivacyInfo.xcprivacy`,
  `GoogleService-Info.plist`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` (`AGENTS.md §2`) accepts `patch` / `minor` / `major` / `resubmit` plus
  optional `whats_new`, `custom_version`, `dry_run`: validates ASC secrets, bumps `MARKETING_VERSION`,
  tags `ios/vX.Y.Z`, creates GitHub Release + ASC version/What's New, awaits Xcode Cloud `VALID`
  build, attaches, and submits (`resubmit` recreates tag/Release, clears rejections, and resubmits).
- **Rationale:** Shares one immutable-tag pipeline across Clean Dial, Montage, and ForeCash,
  avoiding `ITMS-90186` / `ITMS-90062` closed-train errors via Xcode Cloud build numbers.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` (and the top-trailing `ellipsis.rectangle` menu when the tile is hidden at 0
  items) pairs **Default Country** (`CountryCodePreferences`) and **Active Countries**
  (auto-detected + pinned `CountryCatalog` regions across ~240 ISO territories; swipe-unpin; search
  by name, ISO, or `+callingCode` including bare `+`) above resolved rows.
- Using `§3` parsing, `CountryCodeResolver` evaluates the candidate pool (default + address-book
  `+CC`/postal + pinned + contact hints), `00` / `011` IDD prefixes, and embedded calling codes,
  rejecting area-code-less local numbers before foreign matching, enforcing territory ownership,
  deduplicating by E.164, and scoring sibling `+CC` phones, postal addresses, Unicode scripts,
  non-generic email ccTLDs (`.uk` → `GB`), `libphonenumber` grouping, label alignment, and
  prefix/org/surname affinity:
  - **Needs Review (unchecked):** `< 25`-point margin overlaps render
    `NeedsReviewCountryCodeRowView` (`<flag> +<CC>` / `Other…` pills).
  - **Ready to Add (checked):** Unique or `>= 25`-margin matches render `ReadyCountryCodeRowView`
    (**Select All** / **Deselect All**, reason tags, `<flag> +<CC> ▾` `CountryPickerSheet` override).
- Teal CTA (`"Add Country Code to N Numbers"`) saves `.international` via
  `ContactStoreService.savePhoneNumberUpdates(_:)`, logging `.addCountryCodes`.
- **Rationale:** Personal candidate pools avoid 240-territory false collisions while keeping true
  overlaps opt-in.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `ContactStoreService.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- `Duplicates` clusters unique `CNContact.identifier`s (including 0-phone cards; honors
  `CNContactFetchRequest.unifyResults = true`, never matches distinct `+CC`s by national digits, and
  blocks `.needsReview` edges from absorbing `.high` clusters) via `DuplicateDetector` (`O(n)` hash
  buckets + two-phase Union-Find): **Ready to Merge** (checked; shared canonical phone+ext/email with
  compatible names and no honorific prefix, nickname, middle-name, `Jr.`/`Sr.`, or birthday
  conflict) vs. **Needs Review** (unchecked; name-only, ambiguous bare digits, main vs. extension,
  org+person, or name/prefix/nickname/middle/suffix/birthday conflicts).
- `DuplicateGroupRowView` opens `DuplicateGroupDetailSheet` (`DuplicateMergeCustomization`): users
  can tap **Make Primary** on any card, choose **Winning Name** (among cards with distinct person or
  organization names, preserving person name fields when an organization title is selected) /
  **Winning Photo**, toggle individual phones/emails/addresses (using canonical address keys across
  primary-card switches and keeping `>= 1` contact point), or **Reset**, persisted across refreshes.
- Purple CTA (`"Merge N Duplicate Groups"`) confirms via `.confirmationDialog` and runs
  `ContactStoreService.mergeDuplicateGroups(_:)` (`MergeGroupUndoSnapshot` undo, `§13`):
  `ContactMerger` updates the survivor in-place (`settingLabel`/`settingValue`, preserving notes,
  extensions, vanity/SIP strings, yearless-birthday/postal enrichment, `.organization` → `.person`
  normalization, distinct field unions, lazy `CNContactImageDataKey` per `AGENTS.md §3`), deletes
  absorbed cards atomically in one `CNSaveRequest`, and preserves `CNGroup` memberships best-effort.
- **Rationale:** Linear-time transitive clustering protects shared landlines and homonyms while
  giving users field-level merge control without restricted notes entitlements.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` (`CleanupCategory.cardPolish`, indigo `sparkles`) runs `CardPolishEngine`
  (`CardPolishRowView`):
  - **Same-card duplicates:** Collapses identical unambiguous E.164+extension phones (preferring `+`
    international strings and richer labels) and case-insensitive duplicate, whitespace-padded, or
    `ALL CAPS` emails.
  - **Phone labels:** Normalizes raw vCard tokens (`CELL`, `MOBILE`, `IPHONE`, `VOICE`, `TEL`,
    `HOME`, `WORK`, `MAIN`, `FAX`) to `CNLabel` constants and upgrades blank/`other` labels on
    unambiguous `.mobile` / `.pager` ranges (including explicit-`+` numbers via typed parsing, or
    `.fixedLine`/`.tollFree` → `main` on `.organization` cards), never guessing on NANP
    `.fixedLineOrMobile`.
  - **Name/org hygiene:** Trims whitespace, fixes `ALL CAPS` (normalizing 2-letter names/particles
    in ALL-CAPS full names while preserving standalone initials and `AJ`, `DJ`, `MD`, `III`), fixes
    `all lowercase` (preserving `de`, `van`, `von` including middle-name particles, `Marie-Claire`,
    `O'Connor`, and possessive `'s`), and splits single-field `givenName` person names when
    `middleName`/`familyName` are empty (2-word `Ready to Polish` checked; 3-word `Needs Review`
    unchecked; org keywords, matching `organizationName`, honorific prefixes, and name suffixes
    skipped).
- Indigo CTA (`"Polish N Contacts"`) saves via `ContactStoreService.saveModifiedContacts(_:)`,
  logging `.polishCards`.
- **Rationale:** Cleans intra-card sync clutter without churning CamelCase emails, NANP labels, or
  2-letter initials.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 12. Empty, Ghost & Incomplete Contact Cleanup

- `Incomplete` (`CleanupCategory.incompleteCards`, pink `person.crop.circle.badge.exclamationmark`)
  runs `IncompleteCardsEngine` (`IncompleteCardRowView`):
  - **Empty Ghost Cards (`Ready`, checked):** Zero name/org (including phonetic/Furigana and
    prefix/suffix identity), contact points, or birthday/date/relation/photo metadata.
  - **Needs Review (unchecked):** **Missing Name** (contact points without person/org name) and **No
    Phone or Email** (name/org without phones/emails/addresses/URLs/social/IM, excluding cards with
    birthdays/dates/relations/photos), each offering inline **Edit Contact** (`ContactDetailView`).
- Pink CTA (`"Remove N Contacts"`) confirms via `.confirmationDialog` (disclosing iOS note limits)
  and deletes via `ContactStoreService.deleteContacts(_:)` (`DeletedContactUndoSnapshot` undo,
  `§13`), logging `.removeIncompleteCards`.
- **Rationale:** Removes blank sync ghosts while protecting Calendar birthday cards and requiring
  opt-in before deleting partial cards.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 13. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Swipe-to-Ignore:** All six categories support swipe-to-ignore, stored in
  `IgnoredSuggestionsStore` as 64-hex-char `CryptoKit.SHA256` digests
  (`"cleandial.ignore.v1|category|id|sig"`), excluded from `AddressBookHealth` (making `100%`
  reachable), and restorable via `IgnoredItemsSheet` (toolbar menu or `"N ignored • Manage"`
  footer).
- **Session Undo (`UndoJournal`):** Every succeeded save, repair, polish, merge, and deletion pushes
  an in-memory `CleanupUndoEntry` (`ContactUndoOperation`: `.restoreModifiedContacts`,
  `.recreateDeletedContacts` via fresh per-constituent `CNMutableContact` copies into original
  containers/groups, or `.revertDuplicateMerges` restoring overwritten survivor photos and
  recreating absorbed cards before reverting survivor fields, scoped strictly to succeeded IDs on
  partial batch failures), accessible via top-leading **Undo**, post-action banner, and
  `UndoHistorySheet`.
- **`.vcf` Backup:** Toolbar **Export Contacts Backup (.vcf)** (enabled once the initial scan
  populates contacts) runs `VCardBackupExporter.makeVCardData(from:chunkSize: 50)` off-thread
  (`AGENTS.md §3`) into `.fileExporter` (`VCardBackupDocument`, `UTType.vCard`).
- **Account (`CNContainer`) Filter:** `ContactStoreService.fetchContainers()` lists containers
  (`iCloud`, `CardDAV`, `Exchange`, `On My Device`) with non-unified per-container counts for
  `AccountFilterBar` and the toolbar menu, queuing mid-scan container switches and automatically
  falling back to **All Accounts** with an immediate reload if a selected container disappears.
- **Rationale:** Eliminates bulk-edit risk with instant undo and `.vcf` exports while keeping zero
  contact PII at rest in app preferences.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`, `ContactStoreService.swift`, `ContactListViewModel.swift`,
  `ContactListView.swift`.
