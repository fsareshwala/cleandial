# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** paths are under `cleandial/` (except repo-root
`GoogleService-Info.plist` and `PRIVACY.md`; targets and tests in `AGENTS.md §2`).

## Implemented Features

### 1. Contacts Permission Flow & Authorization States

- `MainView` switches on `CNContactStore.authorizationStatus(for: .contacts)`
  (`NSContactsUsageDescription` discloses on-device formatting, country-code inference, invalid
  repair, card polishing/cleanup, duplicate merging, and user-requested backup exports):
  `.authorized` / `.limited` → `ContactListView`; `.notDetermined` →
  `LandingView` (three `FeatureView` callouts, **Continue** requesting access and refreshing
  `authorizationStatus`); `.denied` / `@unknown default` → `DeniedView` (**Open Settings** via
  `UIApplication.openSettingsURLString`); `.restricted` → `RestrictedView`.
- **Rationale:** Explains Contacts scope and on-device privacy before the OS prompt.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`,
  `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Dynamic Actionable Smart Tiles, Search & International Standard

- Header renders `AccountFilterBar` (`§13`), `HealthSummaryCard` (`AddressBookHealth` ring over
  `max(totalContacts, totalContactCards, issueCount)`, capped at 99% while unignored issues remain,
  scan spinner, monospaced exact-card-count summary), **Undo** banner (`§13`), and `SmartTileGrid`
  over
  `actionableCategories` (`count > 0` among `Format Numbers` [**Default**], `Country Codes`,
  `Duplicates`, `Invalid`, `Card Polish`, `Incomplete`; 1-tile full-width span, 0-count hidden).
- At 0 items, `selectedCategory` auto-advances—or hides the grid for `"All Clean"`—clearing stale
  search text. `.searchable` filters by name, raw/stripped digits, label, country/calling code,
  diagnosis, or badge (`"No Matching Results"`), scoping **Select All** / **Deselect All**, selected
  counts, floating `safeAreaInset` CTAs, and batch actions strictly to visible matches (hiding CTA
  at 0 matches; `.selection` haptics on tile swap). `Format Numbers` outputs
  `PhoneNumberFormat.international` (preserving extensions); E.164 is internal-only, and bare
  numbers route to `Country Codes` (`§9`).
- **Rationale:** Eliminates 0-count tile clutter while keeping `International` output readable,
  extension-safe, and roaming-dialable.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords(inContainer:)` streams `.phoneEntry(Contact)` per phone
  and `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  scoping containers via `CNContact.predicateForContactsInContainer(withIdentifier:)` with
  `unifyResults = false` and fetching name, work, phonetic, email, postal, URL, social, IM,
  relation, birthday, date, and thumbnail keys plus `AGENTS.md §3` keys. `Contact` /
  `CountryCodeResolver` call `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)` after
  normalizing directional scalars, Unicode `.decimal` digits, post-`+` spacing/calling-code
  parentheses, and 1–7 digit extensions (`ext.`, `extn.`, `x`, `#`, `, ext.`, `;ext=`,
  `(ext. ...)`), rejecting `+0...`, non-CC `+(areaCode)` prefixes, unsplit `~` ranges, domestic-only
  `"NA"` international formats, multi-leading-zero truncations, and DTMF/vanity/non-decimal text.
- `ContactListViewModel.getContacts()` ingests batches (`AGENTS.md §3`), queues mid-scan reloads,
  builds `AddressBookCountryProfile`, and resolves `countryCodeItems`, `invalidContacts` /
  `InvalidNumberAnalyzer` (`§5`), `duplicateGroups` (`§10`), `cardPolishItems` (`§11`), and
  `incompleteCardItems` (`§12`) off-thread—filtering ignored digests (`§13`), preserving
  selections/overrides/customizations (and mid-scan customization resets) across container switches
  and region changes, and reloading on
  appearance, `.active` `scenePhase`, `.refreshable`, container switch, detail dismiss, and
  save/undo.
- **Rationale:** Reflects external edits immediately while keeping 6-category resolution off-thread.
- **Files:** `ContactStoreService.swift`, `ContactListViewModel.swift`, `Contact.swift`,
  `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`, `CardHygieneEngine.swift`,
  `InvalidNumberRepairEngine.swift`, `ContactListView.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` renders `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`):
  `ContactAvatarView`, name + label pill, `ViewThatFits` proposed + strikethrough raw number,
  **default: checked** full-row toggle, **Select All** / **Deselect All**, or green
  `checkmark.circle.fill` `EmptyStateRowView` ("All Numbers Formatted").
- Bottom CTA (`.glassProminent` on iOS 26+, `.borderedProminent` capsule on iOS 17–25,
  `"Format N Numbers"`) logs `.formatContacts`, batches per `CNContact.identifier` via
  `ContactStoreService.makeUpdatedContacts(from:)` (`CNLabeledValue.settingValue(_:)`), collapses
  same-card `+` E.164+extension duplicates (keeping richer labels), logs `.formatTypeSaved` when
  `SaveOperationResult.succeededCount > 0`, alerts on read-only errors, and records undo (`§13`).
- **Rationale:** Per-card batching prevents sibling overwrites; same-card collapse prevents twin
  E.164 entries across `Format Numbers` and `Country Codes`.
- **Files:** `ContactListView.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
  `Contact.swift`, `ContactListViewModel.swift`, `ContactStoreService.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` maps unparseable numbers via `InvalidNumberAnalyzer` → `InvalidNumberItem`
  (`SmartInvalidContactRowView`: amber monogram, diff preview, diagnosis, 1-tap repair + **Edit** +
  **Keep As-Is**):
  - **Multi-number** (`/`, `,`, `;` non-ext, `\n`, `|`, `or`, `&`; 2–5 high-confidence or strictly
    typed `+CC` numbers, skipping `,,` / `;;` DTMF pauses): **Split into N** updates primary
    `CNLabeledValue`, inserts formatted siblings, and collapses only duplicates matching the newly
    repaired entries.
  - **Vanity** (`>= 2` leading digits + ITU E.161 letters validated at high confidence or strict
    `+CC` type by `PhoneNumberKit` → **Use `<International>`**, collapsing only matching `+`
    duplicates; rejects plain words, parenthetical letter notes, and time-range notes).
  - **Misplaced email** (`user@domain.tld`, stripping `mailto:`, rejecting `sip:` URIs): **Move to
    Email** shifts into `emailAddresses`.
  - **Short / service codes** (`*86`, `#646#`, 3–6 digit `611`): **Keep Code** (`§13`).
  - **Other typos**: diagnostics (`Invalid +0 country prefix`, `Too short`, `Too long`,
    `Contains non-phone text`, `Unrecognized number format`) + **Edit**
    (`fetchContactForDetailView(from:)`).
- **Rationale:** Repairs common invalid patterns in one reversible tap without
  `CNContactViewController` round-trips.
- **Files:** `InvalidNumberRepairEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactListViewModel.swift`, `ContactListView.swift`, `ContactDetailView.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `ellipsis.rectangle` menu (**About Clean Dial**) presents `Sheet.about` in one `Form`:
  hero (`AppIconInApp`, `Clean Dial`, `Util.appVersion()` + `100% On-Device` badges); `About` rows
  (**Privacy Policy** mirrored verbatim in root `PRIVACY.md` and enforced by `SupportingTypesTests`,
  covering all 6 cleanup tools, offline `PhoneNumberKit`, Limited Contacts Access, non-note
  contact/container/group scope and note exclusions for `.vcf` exports and deletion undo, 20-entry
  in-memory undo state, `UserDefaults` country codes and SHA-256 ignore digests, user-chosen `.vcf`
  export destinations, non-IDFA/non-SKAdNetwork Firebase telemetry including IDFV and exact
  aggregate-count events, bundled `OtherApps` metadata, user controls, and `AppLinks`; **Share Clean
  Dial** `ShareLink`; **Bugs or Feature Requests**; **Source Code**); and `Other Apps from the
  Developer` (`OtherAppsView`, listing `Forecash` and logging `.tapOtherApp(name: app.appName)`).
- **Rationale:** Scales with Dynamic Type while keeping in-app and web privacy disclosures aligned
  with storage.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `PRIVACY.md`, `ContactListView.swift`,
  `Util.swift`, `Sheet.swift`, `ios-shared` (`OtherApps`).

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `AppDelegate` disables telemetry in `DEBUG` (never starting during `FirebaseApp.configure()`) and
  enables Analytics/Crashlytics only in Release (`AGENTS.md §2`–`§3`); `FirebaseAnalyticsLogger`
  dispatches the 21 typed `AnalyticsEvent` cases in `AnalyticsService.swift` (including
  `AnalyticsEventSelectItem` and invalid-only `.viewInvalidContactDetail`).
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`,
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences` and
  `IgnoredSuggestionsStore`), and unlinked non-tracking `ProductInteraction`, `CrashData`,
  `OtherDiagnosticData`, `DeviceID`, `CoarseLocation`.
- **Rationale:** Measures adoption and crashes without PII or IDFA.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`, `PrivacyInfo.xcprivacy`,
  `GoogleService-Info.plist`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` (`AGENTS.md §2`) accepts `patch` / `minor` / `major` / `resubmit` plus
  optional `whats_new`, `custom_version`, `dry_run`: validates ASC secrets, bumps
  `MARKETING_VERSION`, tags `ios/vX.Y.Z`, creates GitHub Release + ASC version/What's New, awaits
  Xcode Cloud `VALID` build, attaches, and submits (`resubmit` recreates tag/Release, clears
  rejections, and resubmits).
- **Rationale:** Shares one immutable-tag pipeline across Clean Dial, Montage, and ForeCash,
  avoiding `ITMS-90186` / `ITMS-90062` closed-train errors via Xcode Cloud build numbers.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` (and `ellipsis.rectangle` menu at 0 items) pairs **Default Country**
  (`CountryCodePreferences`) and **Active Countries** (auto-detected + pinned ~240 ISO territories;
  swipe-unpin; search by name, ISO, or `+callingCode` including bare `+`).
- Using `§3` parsing, `CountryCodeResolver` evaluates the candidate pool (default + address-book
  `+CC`/postal + pinned + contact hints), `00` / `00X` / `00XX` / `011` IDD prefixes (honoring
  territory `internationalPrefix` patterns and leading IDD groups), and embedded calling codes
  (rejecting mid-group area-code splits and area-code-less local numbers), enforces territory
  ownership, deduplicates by E.164, and scores sibling `+CC` phones, postal addresses, Unicode
  scripts (including phonetic Furigana/Kana and `JP` in Han hints), non-generic email ccTLDs
  (`.uk` → `GB`), `libphonenumber` grouping, label alignment, and prefix/org/surname affinity:
  **Needs Review** (unchecked, `< 25`-point margin, `NeedsReviewCountryCodeRowView`:
  `<flag> +<CC>` / `Other…` pills) vs. **Ready to Add** (checked, unique or `>= 25` margin, `ReadyCountryCodeRowView`: **Select All** / **Deselect All**, reason
  tags, `<flag> +<CC> ▾` override); teal `"Add Country Code to N Numbers"` CTA saves `.international`
  via `ContactStoreService.savePhoneNumberUpdates(_:)` (`.addCountryCodes`).
- **Rationale:** Personal candidate pools avoid 240-territory false collisions while keeping true
  overlaps opt-in.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`, `ContactListViewModel.swift`, `ContactListView.swift`,
  `ContactStoreService.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- `Duplicates` clusters unique `CNContact.identifier`s (including 0-phone cards; honors
  `CNContactFetchRequest.unifyResults = true`, ignores non-phone placeholders/all-zero strings/short
  codes during phone matching, never matches distinct `+CC`s by national digits, and blocks
  `.needsReview` edges from absorbing `.high` clusters) via `DuplicateDetector` (`O(n)` hash
  buckets + two-phase Union-Find): **Ready to Merge** (checked; shared canonical phone+ext/email
  with compatible names and no prefix, nickname, middle-name, `Jr.`/`Sr.`, or birthday conflict) vs.
  **Needs Review** (unchecked; name-only, ambiguous bare digits, main vs. extension, org+person, or
  name/prefix/nickname/middle/suffix/birthday conflicts).
- `DuplicateGroupRowView` opens `DuplicateGroupDetailSheet` (`DuplicateMergeCustomization`):
  **Make Primary**, **Winning Name** (distinct person or org names, preserving person fields when an
  org title wins), **Winning Photo** (source-card-indexed labels + checkmarks), phone/email/address
  toggles (canonical address keys across primary switches, keeping `>= 1` contact point), and
  **Reset**, persisted across refreshes. Purple `"Merge N Duplicate Groups"` CTA confirms via `.confirmationDialog` and runs
  `ContactStoreService.mergeDuplicateGroups(_:)` (`MergeGroupUndoSnapshot` undo, `§13`):
  `ContactMerger` updates the survivor in-place (`settingLabel`/`settingValue`, preserving notes,
  extensions, vanity/SIP strings, unresolved/area-code-less local landlines alongside foreign `+CC`
  numbers, yearless-birthday/postal enrichment, `.organization` → `.person` normalization, distinct
  field unions, lazy `CNContactImageDataKey` per `AGENTS.md §3`), deletes absorbed cards atomically
  in one `CNSaveRequest`, and preserves `CNGroup` memberships best-effort.
- **Rationale:** Linear-time transitive clustering protects shared landlines and homonyms while
  giving field-level merge control without restricted notes entitlements.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` (`CleanupCategory.cardPolish`, indigo `sparkles`) runs `CardPolishEngine`
  (`CardPolishRowView`), saving via `"Polish N Contacts"` CTA →
  `ContactStoreService.saveModifiedContacts(_:)` (`.polishCards`):
  - **Same-card duplicates:** Collapses identical unambiguous E.164+extension phones (preferring `+`
    international strings and richer labels) and case-insensitive duplicate, whitespace-padded, or
    `ALL CAPS` emails.
  - **Phone labels:** Normalizes raw vCard tokens (`CELL`, `MOBILE`, `IPHONE`, `VOICE`, `TEL`,
    `HOME`, `WORK`, `MAIN`, `FAX`) to `CNLabel` constants and upgrades blank/`other` labels on
    unambiguous `.mobile` / `.pager` ranges (including typed explicit-`+` parses, or
    `.fixedLine`/`.tollFree` → `main` on `.organization` cards), never guessing on NANP
    `.fixedLineOrMobile`.
  - **Name/org hygiene:** Trims whitespace, fixes `ALL CAPS` (normalizing 2-letter words/particles
    in ALL-CAPS full names while keeping standalone initials and `AJ`, `DJ`, `MD`, `III`), fixes
    `all lowercase` (keeping `de`, `van`, `von` including middle particles, hyphenated/apostrophe
    tokens, possessive `'s`), and splits single-field `givenName` person names when
    `middleName`/`familyName` are empty (2-word `Ready to Polish` checked; 3-word `Needs Review`
    unchecked; CJK/Kana/Bopomofo/Hangul family-first scripts, org keywords, matching
    `organizationName`, prefixes, and suffixes skipped).
- **Rationale:** Cleans intra-card sync clutter without churning CamelCase emails, NANP labels, or
  initials.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 12. Empty, Ghost & Incomplete Contact Cleanup

- `Incomplete` (`CleanupCategory.incompleteCards`, pink `person.crop.circle.badge.exclamationmark`)
  runs `IncompleteCardsEngine` (`IncompleteCardRowView`), confirming `"Remove N Contacts"` CTA via
  `.confirmationDialog` (disclosing iOS note limits) → `ContactStoreService.deleteContacts(_:)`
  (`DeletedContactUndoSnapshot` undo `§13`, `.removeIncompleteCards`):
  - **Empty Ghost Cards (`Ready`, checked):** Zero name/org (including phonetic/Furigana and
    prefix/suffix), contact points, or birthday/date/relation/photo metadata.
  - **Needs Review (unchecked):** **Missing Name** (contact points without name/org) and **No Phone
    or Email** (name/org without phones/emails/addresses/URLs/social/IM, excluding
    birthday/date/relation/photo cards), each offering inline **Edit Contact**.
- **Rationale:** Removes blank sync ghosts while protecting birthday cards and requiring opt-in on
  partial cards.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`,
  `ContactStoreService.swift`, `ContactListViewModel.swift`, `ContactListView.swift`.

### 13. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Swipe-to-Ignore:** All six categories store dismissed items in `IgnoredSuggestionsStore` as
  64-hex-char `CryptoKit.SHA256` digests (`"cleandial.ignore.v1|category|id|sig"`), excluded from
  `AddressBookHealth` (`100%` reachable) and restorable via `IgnoredItemsSheet` (toolbar menu or
  `"N ignored • Manage"` footer).
- **Session Undo (`UndoJournal`):** Succeeded saves, repairs, polishes, merges, and deletions push
  an in-memory `CleanupUndoEntry` (`ContactUndoOperation`: `.restoreModifiedContacts`,
  `.recreateDeletedContacts` via per-constituent `CNMutableContact` copies resolved through a single
  ID-only constituent scan + targeted photo fetch into original containers/groups, or
  `.revertDuplicateMerges` restoring survivor photos, recreating absorbed cards before reverting
  survivor fields, and removing newly donated `CNGroup` memberships from the survivor, remapping
  newly minted recreated IDs across queued undo entries, popping externally deleted targets, and
  scoping to succeeded IDs on partial failures), accessible via top-leading **Undo**, banner, and
  `UndoHistorySheet` (executing undo on sheet dismiss so alerts present cleanly).
- **`.vcf` Backup:** Toolbar **Export Contacts Backup (.vcf)** (enabled once initial load populates
  contacts) runs `VCardBackupExporter.makeVCardData(from:chunkSize: 50)` off-thread (`AGENTS.md §3`)
  into `.fileExporter` (`VCardBackupDocument`, `UTType.vCard`).
- **Account (`CNContainer`) Filter:** `ContactStoreService.fetchContainers()` lists containers
  (`iCloud`, `CardDAV`, `Exchange`, `On My Device`) with non-unified counts for `AccountFilterBar`
  and the toolbar menu, queuing mid-scan switches and reloading **All Accounts** if a selected
  container disappears.
- **Rationale:** Eliminates bulk-edit risk with instant undo and `.vcf` exports while keeping zero
  contact PII at rest.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`, `ContactStoreService.swift`, `ContactListViewModel.swift`,
  `ContactListView.swift`.
