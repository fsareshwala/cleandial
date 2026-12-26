# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** are under `cleandial/` (except root
`GoogleService-Info.plist`, `PRIVACY.md`; targets/tests in `AGENTS.md §2`). Hub sections
(`§2`–`§5`, `§9`–`§13`) share `ContactListView.swift`, `ContactListViewModel.swift`, and
`ContactStoreService.swift`; section **Files** list additions.

## Implemented Features

### 1. Contacts Permission Flow & Authorization States

- `MainView` switches on `CNContactStore.authorizationStatus(for: .contacts)`
  (`NSContactsUsageDescription` discloses all 6 on-device cleanup tools + backups per
  `AGENTS.md §1, §3`): `.authorized`/`.limited` → `ContactListView`; `.notDetermined` →
  `LandingView` (3 `FeatureView` callouts; **Continue** logs `.requestAuthorization`, requests
  access, refreshes `authorizationStatus`); `.denied`/`@unknown default` → `DeniedView` (**Open
  Settings** logs `.openSettings`, opens `UIApplication.openSettingsURLString`); `.restricted` →
  `RestrictedView`. Also refreshes `authorizationStatus` whenever `scenePhase` becomes `.active`.
- **Rationale:** Explains on-device scope before the OS prompt and tracks external Settings changes.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Dynamic Actionable Smart Tiles, Search & International Standard

- Header: `AccountFilterBar` (`§13`), `HealthSummaryCard` (`AddressBookHealth` ring over
  `max(totalContacts, totalContactCards, issueCount)`, capped at 99% while unignored issues remain;
  green at `isAllClean || percentage >= 80`, orange below `80%`; scan spinner + monospaced summary),
  **Undo** banner (`§13`), dismissible `AppRating.RatingPromptCardView` (`1.2.1+`) when
  `RatingPromptStore.isEligible(where:)` passes (`minimumEventCount: 1` +
  `addressBookHealth.percentage >= 95`, keys `"cleandial.rating.hasCompletedCleanup"` /
  `"cleandial.rating.hasDismissedBanner"`: **Rate on App Store** opens `AppLinks.appStoreWriteReview`,
  logs `.tapRateApp(source: "banner")`; **Not Now** / `xmark` logs `.dismissRatingBanner`, persists
  dismissal), and `SmartTileGrid` over `actionableCategories` (`CleanupCategory` `count > 0`:
  `Format Numbers` [**Default**], `Country Codes`, `Duplicates`, `Invalid`, `Card Polish`,
  `Incomplete`; 1-tile full-width span, 0-count hidden).
- `DashboardCardStyle` aligns `HealthSummaryCard`, **Undo** banner (`minHeight: 52` on iOS 26+),
  `RatingPromptCardView`, and tiles (`26pt` continuous corners iOS 26+, `16pt`/`14pt` iOS 17–25)
  plus `AccountFilterBar` top inset (`10pt` iOS 26+) so `.insetGrouped` `26pt` masks never clip.
- Empty `actionableCategories` post-load renders `"No Contacts Found"` when
  `totalContacts == 0 && totalContactCards == 0`, else `"All Clean"`; 0-item `selectedCategory`
  auto-advances and clears search. `.searchable` filters all 6 categories by name, email (ignoring
  invisible marks), raw/stripped digits (including extensions and `ext`/`x` across single and
  multi-number fields/previews: `, ext.`, `, (ext. ...)`, `, [ext. ...]`, `;ext=`), label,
  country/calling code, diagnosis, or badge (`"No Matching Results"`), scoping **Select All** /
  **Deselect All**, counts, batch actions, and floating `safeAreaInset` CTAs (`.glassProminent`
  iOS 26+, `.borderedProminent` capsule iOS 17–25; hidden at 0 matches; `.selection` haptics) to
  visible matches. `Format Numbers` outputs `PhoneNumberFormat.international` (preserving
  extensions); E.164 is internal-only; bare numbers route to `Country Codes` (`§9`).
- **Rationale:** Hides 0-count clutter, keeps `International` output roaming-dialable, and avoids
  OS-suppressed `AppStore.requestReview` prompts.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `CountryCodeInference.swift`, `Util.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords(inContainer:)` streams `.phoneEntry(Contact)` per phone
  and `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  container-scoped via `CNContact.predicateForContactsInContainer(withIdentifier:)` with name, work,
  phonetic, email, postal, URL, social, IM, relation, birthday, date, thumbnail, and `AGENTS.md §3`
  keys/flags. `Contact.resolvedIdentityName(for:)` and `Contact.resolvedCardDisplayTitle(for:)`
  provide shared cleaned `CNContactFormatter(.fullName)` → `previousFamilyName`/affix →
  phonetic/Furigana (`.phoneticFullName`) → `jobTitle`/`departmentName` (plus email/phone for cards)
  titles across `Contact`, `CardPolishEngine`, `IncompleteCardsEngine`, `ContactMerger`, and
  `InvalidNumberAnalyzer`, formatting `.organization` cards as `.person` when cleaned
  `organizationName` is empty and preserving Unicode script cues across all identity fields.
- `Contact` / `CountryCodeResolver` invoke `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)`
  after normalizing directional scalars, Unicode `.decimal` digits, fullwidth `+`/parens/brackets,
  post-`+` spacing, `+(CC)` / `(+CC)` / `+[CC]` / `[+CC]`, and 1–7 digit extensions (`ext.`,
  `extn.`, `x`, `#`, `, ext.`, `;ext=`, `(ext. ...)`, `[ext. ...]`). Rejects: `+0...` / `(+0)...` /
  `[+0]...`, non-CC `+(areaCode)` / `(+areaCode)` / `+[areaCode]` / `[+areaCode]` or mismatched
  prefixes, unsplit ASCII/Unicode tilde (`~`, `⁓`, `∼`, `～`, `˜`, `〜`, `〰`) ranges, domestic `"NA"`
  international formats, `nationalPrefixTransformRule` fabrications that lengthen digits
  (`adjustedNationalNumber().count > postPrefixDigits.count` across `+CC`, `00`/`011` IDD,
  embedded-CC, and bare local inputs while keeping non-lengthening trunk/carrier rules),
  multi-leading-zero truncations (stripping unparenthesized/unbracketed IDD, CC, and trunk prefixes
  first; rejecting IDD-stripped non-`+` parses on parenthesized/bracketed leading groups), and
  DTMF/vanity/non-decimal text.
- `ContactListViewModel.getContacts()` ingests batches (`AGENTS.md §3`), queues mid-scan reloads,
  builds `AddressBookCountryProfile`, and resolves `countryCodeItems` (`§9`), `invalidContacts`
  (`§5`), `duplicateGroups` (`§10`), `cardPolishItems` (`§11`), and `incompleteCardItems` (`§12`)
  off-thread. Tracks `isReevaluating` (`isBusy = isLoading || isReevaluating`), synchronously bumping
  `reevaluationGeneration`, cancelling `reevaluationTask`, and setting `isLoading = true` across
  container switches, ignored restores, missing-contact detail refreshes, detail dismiss, and
  foreground refreshes so stale results never publish and `isBusy` / `awaitPendingEvaluations()`
  gate immediately. Resumes cached country re-evaluation after cancelled scans until published
  results match `defaultCountryRegionCode` and `pinnedCountryRegionCodes`; async saves, repairs,
  merges, removals, undo, and `.vcf` export abort cleanly on `Task` cancellation before mutating
  `CNContactStore`. Filters ignored digests (`§13`), preserves selections/overrides/customizations
  across container/region changes, and reloads on appear, `.active` `scenePhase`, `.refreshable`,
  container switch, detail dismiss, and save/undo.
- **Rationale:** Reflects external edits immediately with race-free off-thread 6-category resolution.
- **Files:** `Contact.swift`, `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`,
  `CardHygieneEngine.swift`, `InvalidNumberRepairEngine.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` renders `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`):
  `ContactAvatarView`, name + sanitized label pill (omitting whitespace-/invisible-only custom
  labels across rows and Merge Editor previews/summaries), `ViewThatFits` proposed + strikethrough
  raw number, **default: checked** toggle, or `checkmark.circle.fill` `EmptyStateRowView`
  ("All Numbers Formatted"). `"Format N Numbers"` logs `.formatContacts`, batches per
  `CNContact.identifier` via `ContactStoreService.makeUpdatedContacts(from:)`
  (`CNLabeledValue.settingValue(_:)`), collapses same-card `+` E.164+ext duplicates (keeping richer
  labels), logs `.formatTypeSaved` when `SaveOperationResult.succeededCount > 0`, alerts on
  read-only errors, and records undo (`§13`).
- **Rationale:** Per-card batching prevents sibling overwrites and twin E.164 entries.
- **Files:** `ContactView.swift`, `SelectionIndicatorView.swift`, `Contact.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` maps unparseable numbers via `InvalidNumberAnalyzer` → `InvalidNumberItem`
  (`SmartInvalidContactRowView`: amber monogram, diff, diagnosis, 1-tap repair + **Edit** +
  **Keep As-Is**; phone repairs require stack-balanced ASCII/fullwidth `()`/`[]` delimiters plus
  high-confidence or strict `+CC`-typed `PhoneNumberKit` parses and collapse same-card `+`
  duplicates matching repaired entries):
  - **Multi-number** (`/`, `,`, `;`, `\n`, `|`, `•`, `&`, `or`, `and`; 2–5 numbers, preserving
    per-segment `, ext.` / `, (ext. ...)` / `, [ext. ...]` and `;ext=`; skips `,,`/`;;` DTMF):
    **Split into N** updates primary `CNLabeledValue` + inserts siblings.
  - **Label annotations** (unparenthesized leading/trailing single- or multi-word labels such as
    `Fax`, `Work`, `Home`, `Mobile`, `Apple Watch`, `Company Main`, `Tel:` on valid numbers):
    **Use `<International>`** strips the label without keypad translation.
  - **Vanity** (`>= 2` leading digits + ITU E.161 letters, including parenthesized/bracketed
    numeric prefixes; rejects plain words, labels, bracketed notes, unbalanced/mismatched brackets,
    and time ranges): **Use `<International>`**.
  - **Misplaced email** (strips non-joiner invisibles and `mailto:`, rejects `sip:`, edge dots, and
    ASCII/fullwidth brackets; dedupes invisible-cleaned `emailAddresses`, preserves
    `CNLabelHome`/`CNLabelWork`/`CNLabelOther` or defaults to `CNLabelOther`): **Move to Email**.
  - **Short / service codes** (non-`+` `*`/`#` with 1–8 digits, or 3–6 digits): **Keep Code** (or
    swipe **Keep As-Is**) stores the SHA-256 digest (`§13`) and logs
    `.repairInvalidContact(kind: "keep_short_code")`.
  - **Other typos:** `Empty phone number`, `Invalid +0 country prefix`, `Phone number range`,
    `Too short`, `Too long`, `Contains non-phone text`, `Unrecognized number format` + row tap /
    **Edit** (logs `.viewInvalidContactDetail`, opens `ContactDetailView`; alerts and auto-refreshes
    if externally deleted; `AGENTS.md §3`).
- **Rationale:** Repairs common errors in one reversible tap without `CNContactViewController` churn.
- **Files:** `InvalidNumberRepairEngine.swift`, `CountryCodeInference.swift`,
  `CardHygieneSectionViews.swift`, `ContactDetailView.swift`.

### 6. Toolbar Menu, Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `ellipsis.rectangle` (**More options** menu) exposes `.vcf` backup (`§13`),
  `Session Undo (N)`, `Ignored Suggestions (N)`, `Filter by Account`, `Default Country (XX)`,
  `Active Countries`, and **About Clean Dial** (logs `.viewAbout`, presents `Sheet.about` `Form`):
  hero (`AppIconInApp`, `Clean Dial`, `Util.appVersion()` + `100% On-Device` badges); `About`
  (**Privacy Policy**—logs `.viewPrivacyPolicy`, mirrored verbatim in `PRIVACY.md`, enforced by
  `SupportingTypesTests`, covering `§7`, `§9`, `§13`, and `AGENTS.md §3`; **Rate on the App Store**
  opening `AppLinks.appStoreWriteReview` via `DeveloperAppInfo.writeReviewURL`, marking
  `RatingPromptStore` dismissed, logging `.tapRateApp(source: "about")`; **Share Clean Dial**
  `ShareLink` via `DeveloperAppsCatalog`; **Bugs or Feature Requests**; **Source Code** via
  `AppLinks`); and `Other Apps from the Developer` (`OtherAppsView`: `Forecash`, `Montage` since
  `ios-shared` `1.1.1`, logging `.tapOtherApp(name: app.appName)`).
- **Rationale:** Keeps Dynamic Type layouts and in-app/web privacy disclosures aligned with storage.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `PRIVACY.md`, `Util.swift`,
  `Sheet.swift`.

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `Info.plist` defaults `FIREBASE_ANALYTICS_COLLECTION_ENABLED`,
  `FirebaseCrashlyticsCollectionEnabled`, and
  `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED` to `false`; `AppDelegate` calls
  `FirebaseApp.configure()` and keeps `Analytics`/`Crashlytics` disabled under `#if DEBUG`, enabling
  collection only in `#else` Release (`AGENTS.md §2`–`§3`). `FirebaseAnalyticsLogger` dispatches
  all 23 `AnalyticsEvent` cases (including `AnalyticsEventSelectItem`, `.viewAbout`,
  `.viewPrivacyPolicy`, `.viewInvalidContactDetail`, `.tapRateApp`, `.dismissRatingBanner`).
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`,
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences`,
  `IgnoredSuggestionsStore`, `RatingPromptStore`), and unlinked non-tracking `ProductInteraction`,
  `CrashData`, `OtherDiagnosticData`, `DeviceID`, `CoarseLocation`.
- **Rationale:** Measures adoption and crashes without PII or IDFA.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`, `PrivacyInfo.xcprivacy`,
  `GoogleService-Info.plist`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` (`AGENTS.md §2`) accepts `patch` / `minor` / `major` / `resubmit` plus
  optional `whats_new`, `custom_version`, `dry_run`: validates ASC secrets, bumps
  `MARKETING_VERSION`, tags `ios/vX.Y.Z`, creates GitHub Release + ASC version/What's New, awaits
  Xcode Cloud `VALID` build, attaches, and submits (`resubmit` recreates tag/Release and clears
  rejections).
- **Rationale:** One immutable-tag pipeline avoids `ITMS-90186`/`ITMS-90062` closed-train errors
  using Xcode Cloud build numbers.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` (and toolbar `ellipsis.rectangle` menu) pairs **Default Country**
  (`CountryCodePreferences`) + **Active Countries** (auto-detected + pinned ~240 ISO territories;
  swipe-unpin; search by name, ISO, or `+callingCode` including bare `+`).
- Using `§3` parsing, `CountryCodeResolver` builds a candidate pool (default + address-book
  `+CC`/postal + pinned + contact hints) and evaluates unparenthesized/unbracketed group-aligned
  `00` / `00X` / `00XX` / `011` IDD prefixes (`internationalPrefix` patterns, foreign `00...`
  carrier-IDD with ITU `00` fallback, competing out-of-pool mobile overlap review; never treating
  parenthesized/bracketed leading `0...` groups without `+` as IDD) and embedded
  `CC + trunkPrefix + national` calling codes (metadata-backed `"0"`, `"1"`, `"06"`, `"8"`, `"80"`,
  and carrier trunk prefixes; rejects mid-group area-code splits and area-code-less local numbers unless strictly valid
  internationally formattable nationwide `tollFree`/`sharedCost`/`uan`/`pager` ranges in
  `defaultRegionCode` itself sharing `.fixedLine` `localOnly` length, keeping
  `isLocalOnlyLengthMissingAreaCode` active on local landlines and honoring valid foreign
  card-hinted candidates without unhinted third-country `.high` piggybacking).
- Enforces territory ownership, deduplicates by E.164, and scores sibling `+CC` phones, postal
  addresses, Unicode scripts (`AddressBookCountryProfile.extractScriptRegions`: Hangul → `KR`,
  Furigana/Kana → `JP`, Han → `CN`/`TW`/`HK`/`SG`/`JP`, Indic, Thai, Greek, Hebrew, Romanian
  diacritics), non-generic email ccTLDs (strips non-joiner invisibles, `.uk` → `GB`, displays `.uk`
  tag), `libphonenumber` grouping, label alignment, and prefix/org/surname affinity:
  **Needs Review** (unchecked, `< 25`-pt margin, `NeedsReviewCountryCodeRowView`: `<flag> +<CC>` /
  `Other…`) vs. **Ready to Add** (checked, unique or `>= 25` margin, `ReadyCountryCodeRowView`:
  reason tags, `<flag> +<CC> ▾` override validating explicit `+`/`(+CC)`/`+(CC)`/`[+CC]`/`+[CC]`
  prefixes and restricting group-aligned `00`/`00CC`/`00X`/`00XX`/`011` IDD overrides to matching
  calling codes without mid-group slicing). `"Add Country Code to N Numbers"` saves `.international`
  via `ContactStoreService.savePhoneNumberUpdates(_:)` (`.addCountryCodes`).
- **Rationale:** Personal candidate pools avoid 240-territory false collisions while keeping true
  overlaps opt-in.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- **Clustering & classification (`DuplicateDetector`):** `O(n)` hash buckets + two-phase Union-Find
  (blocking `.needsReview` edges from absorbing `.high` clusters) over unique
  `CNContact.identifier`s including 0-phone cards (`CNContactFetchRequest.unifyResults = true`).
  Ignores placeholders/all-zero strings/short codes during phone matching and never matches distinct
  `+CC`s by national digits. `foldToken`/`foldPhoneticToken` preserve emoji, symbol, and
  punctuation-only visible tokens (normalizing `U+FE0E`/`U+FE0F` presentation variation selectors),
  fold Hiragana, fullwidth/halfwidth Katakana, and non-Kana diacritics on mixed Latin+Kana strings,
  and preserve voiced Kana dakuten/handakuten distinctions. Buckets organization-primary
  `.organization` cards (even with contact-person fields) and `organizationName`-formatted `.person`
  cards lacking structured person/`nickname` fields (including `previousFamilyName`- or pure
  phonetic-only org names) by organization/phonetic-organization identity; decomposes multi-token
  unstructured `givenName`/`familyName` full names (including Kana middle-dot segments) alongside
  structured `(givenName, familyName)` cards while isolating single-token `given:`/`family:` role
  buckets.
  - **Ready to Merge (checked):** shared canonical phone+ext/email, compatible primary or
    phonetic-only names (including matching `previousFamilyName`-only `.person` cards sharing
    `phoneticOrganizationName` with empty `organizationName`, and phonetic-only or
    `.organization`-with-rep cards paired with nameless cards), no identity/phonetic conflicts.
  - **Needs Review (unchecked):** name-only (including decomposed multi-word unstructured
    `givenName`/`familyName` and matching phonetic-only or `previousFamilyName` +
    `phoneticOrganizationName` `.person` names), ambiguous bare digits, main vs. extension,
    org+person across primary/phonetic cards (including `.organization` with contact-person fields,
    and `nickname`-/`middleName`-/`previousFamilyName`-/`namePrefix`-/`nameSuffix`-only person
    cards), given-only vs. surname-only mismatches, unverified primary-named vs. phonetic-only
    pairs (including `previousFamilyName`-only), or
    name/phonetic-reading/prefix/nickname/middle/`previousFamilyName`/`Jr.`/`Sr.`-suffix/birthday
    conflicts (standalone or partial, Gregorian/non-Gregorian across calendar, `isLeapMonth`, era,
    year, month, day).
- **Interactive customization & confirmation (`DuplicateGroupRowView` → `DuplicateGroupDetailSheet`,
  `DuplicateMergeCustomization`, `§3`):**
  - **Make Primary**, **Winning Photo** (source-card-indexed labels + checkmarks), phone/email/
    address toggles (canonical invisible-cleaned `selectionKey`s, `>= 1` contact point, clean
    invisible-stripped survivor emails/URLs, reconciling winner IDs/exclusions with
    `MergedContactPreview` across edits/restores/refreshes), and **Reset**.
  - **Winning Name** (1:1 `CNContactFormatter` / `Contact.resolvedIdentityName` parity across
    person, `previousFamilyName`-only, nickname-only, person-typed nickname+org, `.organization`,
    and phonetic/Furigana-only names; `isKeyAvailable(_:)` per `AGENTS.md §3` requires all
    non-empty component keys plus `CNContactTypeKey` or existing `.organization` type so
    partial-key overrides never shadow, drop components, or wipe fetched survivor fields). Preserves
    retained core/non-core (`nickname`, `previousFamilyName`, `namePrefix`, `nameSuffix`) fields and
    Furigana without overwriting populated `nickname`, re-grafts `phoneticMiddleName` when
    `didSubsumeMiddleName` holds on a retained person identity, and grafts conflicting contact-person
    Furigana/`nickname` from incompatible org cards (`winningPersonNameCard` switches only when
    `merged` lacks retained primary person identity; `sourceNickname` backfills only when
    `merged.nickname` is empty and `nameSource` lacks conflicting rep identity). Clears
    structured/phonetic person fields while keeping `contactType = .person` + company metadata for
    nickname-led `.person` winners; restores/backfills `organizationName` and
    `phoneticOrganizationName` (winning card first, then donors) on structured-person/`nickname`
    `.person` overrides; clears conflicting primary/phonetic fields on `previousFamilyName`-only or
    phonetic-only winners; resets `nickname`/`previousFamilyName` before donor backfill; anchors
    `winningPersonNameCard`/`winningOrgNameCard` to absorbed donors behind nameless (or verified
    same-reading phonetic-only `.person`) survivors; preserves/backfills `phoneticOrganizationName`
    and sibling phonetic-rep readings on primary and `phoneticOrganizationName`-identified
    `.organization` cards (keeping `contactType = .organization` for empty-`organizationName` org
    cards with structured/`nickname`/`previousFamilyName`/phonetic reps) and keeps `.person`-owned
    `phoneticOrganizationName` when `organizationName` is empty while clearing orphan/incompatible
    values. Captures `automaticDisplayName` after default phonetic/`contactType` reconciliation.
  - Both `"Merge N Duplicate Groups"` and `"Merge These N Cards"` CTAs (disabled during scans/
    re-evaluations) snapshot `confirmationSignature`s (serializing `ignoreSignature`, confidence,
    reason, survivor/absorbed/photo-donor IDs, `mergedPreview`, and full field + 8-subfield postal +
    photo SHA-256 fingerprints on `survivorMutableContact` and all source cards without altering
    country-independent `ignoreSignature` digests in `IgnoredSuggestionsStore`), auto-reconciling/
    dismissing on selection, customization/reset, search, container, refresh, or country changes.
- **Lossless merge & persistence (`ContactMerger`, `ContactStoreService.mergeDuplicateGroups(_:)`):**
  - Guards every read/write with `isKeyAvailable(_:)` (`AGENTS.md §3`); updates survivor in-place
    (`settingLabel`/`settingValue`), atomically deletes absorbed cards in one `CNSaveRequest`,
    best-effort preserves `CNGroup` memberships, lazily fetches full-res photos via
    `photoDonorIdentifier`, and records `MergeGroupUndoSnapshot` (`§13`).
  - Scores survivorship (including `previousFamilyName` + phonetic components); builds titles,
    badges, and unions from non-blank/non-invisible/non-slash entries only; treats empty
    `birthday`/`nonGregorianBirthday` `DateComponents` as `nil`.
  - Seeds initial person/org identity from highest-ranked absorbed donor (`AbsorbedRank1` /
    `organizationIdentityAnchorCard`) behind nameless survivors (treating `previousFamilyName`-only
    and phonetic-only `.person` survivors, **Make Primary** cards, and `AbsorbedRank1` anchors as
    person anchors that block org anchoring and suppress org backfill while primary person/`nickname`
    fields stay empty), clears invisible-only survivor slots, gates donor backfill via
    `DuplicateDetector.compareNames` compatibility (middle-name initial/prefix expansion keeping
    `phoneticMiddleName`; phonetic/orphan-phonetic conflict guards accepting verified same-reading
    primary `.person` donors; org + phonetic-org identity checks before org survivors absorb reps;
    one-sided generational suffix, single-component prefix/nickname, and compound affix-only
    corroboration guards; detachable-word-boundary `givenName`/`familyName` decomposition without
    slicing internal apostrophes, hyphens, non-Kana middle dots, or single-segment hyphenated
    `givenName`; clearing subsumed `middleName`/empty-donor `phoneticMiddleName` on compound
    backfills; dotted initial/surname and cross-script/middle-dot Kana dedup).
  - Symmetric `.organization` ↔ `.person` `contactType` normalization (matching nameless survivors
    to absorbed identities, preserving `.person` on phonetic-only `.person` survivors/anchors,
    normalizing org-only/phonetic-only-org `.person` cards to `.organization`, and preserving
    `contactType == .organization` on rep-bearing org cards). Preserves notes, extensions, vanity/SIP, and
    unresolved local landlines alongside foreign `+CC` numbers. Enriches yearless birthdays
    (matching `nil`/`false` `isLeapMonth` and missing lunar/imperial eras on
    `nonGregorianBirthday`), `CNContact.dates` (normalizing `nil` calendars to `.gregorian` and
    undefined Gregorian/ISO8601 eras to CE era `1`, keeping BCE era `0` and non-Gregorian eras), and
    8-subfield postal addresses (official ISO 3166-1/CLDR territories outside `PhoneNumberKit`,
    `"UK"` → `"GB"`, placeholder fallback to `country`, deduplicating partial matches while
    rejecting `subAdministrativeArea` conflicts for unique `selectionKey`s, treating blank/invisible
    subfields as empty during backfill and `isoCountryCode` fallback).
- **Rationale:** Linear-time clustering protects shared landlines/homonyms with reversible
  field-level merge control and no restricted notes entitlement.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` runs `CardPolishEngine` (`CardPolishRowView`), saving via `"Polish N Contacts"` →
  `ContactStoreService.saveModifiedContacts(_:)` (`.polishCards`):
  - **Duplicates & blank slots:** Collapses identical unambiguous E.164+ext phones (preferring `+` +
    richer labels; skips blank/invisible slots using shared `Contact.resolvedCardDisplayTitle(for:)`
    from `§3`) and case-insensitive duplicate, blank/whitespace/invisible-only, whitespace-/
    bidi-polluted, or `ALL CAPS` emails (preserving `U+200C`/`U+200D` joiners; counts blank removals
    separately with singular/plural summaries).
  - **Phone & email labels:** Normalizes raw vCard/CardDAV tokens (`"IPHONE"`/`"iphone"`,
    `"APPLE WATCH"`, `"OTHER"`/`"other"` → `CNLabel` constants while keeping native
    `CNLabelPhoneNumberiPhone`/`CNLabelPhoneNumberAppleWatch`), upgrades blank/`other`/`"OTHER"` on
    unambiguous `.mobile`/`.pager` (or `.fixedLine`/`.tollFree` → `main` on `.organization` cards;
    never NANP `.fixedLineOrMobile`), and clears/trims whitespace or non-joiner invisibles on custom
    labels.
  - **Name/org hygiene:** Trims whitespace and strips non-joiner invisibles (preserving
    `U+200C`/`U+200D`); title-cases `ALL CAPS` (normalizing 2-letter words/particles while keeping
    initials, `preservedUppercaseShortTokens` `*J`/suffix/credential/org/title acronyms like
    `"IBM"`, and `preservedUppercaseDottedTokens`) and `all lowercase` (keeping
    `lowercaseNobiliaryParticles`, `compoundSurnamePrefixes` like `Mac`/`St.`/`St`, `Mc` >= 4
    letters, hyphenated/apostrophe tokens, `'s`, dotted credentials like `Ph.D.`/`M.D.`); splits
    single-field `givenName` person names when `middleName`/`familyName` are empty (2-word
    `Ready to Polish` checked; 3-word `Needs Review` unchecked, grouping nobiliary/compound
    prefixes into `familyName`; skips CJK/Kana/Bopomofo/Hangul, dotted/undotted org designators like
    `L.L.C.`/`P.L.L.C.`/`L.L.P.`/`P.C.`, matching `organizationName`, honorifics, and
    credentials/suffixes like `M.D.`/`Ph.D.`/`D.D.S.` without splitting hyphenated surnames).
- **Rationale:** Removes intra-card sync clutter without churning CamelCase emails, NANP labels, or
  initials.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`.

### 12. Empty, Ghost & Incomplete Contact Cleanup

- `Incomplete` runs `IncompleteCardsEngine` (`IncompleteCardRowView`), snapshotting confirmed target
  IDs/signatures on `"Remove N Contacts"` via `.confirmationDialog` (discloses iOS note limits;
  reconciles/auto-dismisses across selection, search, container, and refresh changes) →
  `ContactStoreService.deleteContacts(_:)` (`DeletedContactUndoSnapshot` undo `§13`,
  `.removeIncompleteCards`):
  - **Empty Ghost Cards (`Ready`, checked):** Zero non-blank name/org (incl. phonetic/Furigana,
    prefix/suffix, nickname, department/job title), contact points (phones/emails/postal/non-slash
    URLs or social/IM handles/URLs/IDs after stripping invisibles), or metadata (birthday/date/
    non-blank relation/photo).
  - **Needs Review (unchecked, inline Edit Contact):** **Missing Name** (contact points without
    name/org) and **No Phone or Email** (name/org incl. `previousFamilyName`, phonetic/Furigana,
    `departmentName`, `jobTitle`, standalone affixes, without contact points/metadata), each with a
    deterministic per-field `stateSignature` (phones, emails, 8-subfield postal, URLs, social/IM,
    Gregorian/non-Gregorian birthdays, dates, relations, labels, `contactType`, photo availability/
    SHA-256) so external edits reset checks, prune pending confirmations, and un-hide ignored cards.
- **Rationale:** Removes blank sync ghosts while protecting birthday cards and requiring opt-in on
  partial cards.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`.

### 13. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Swipe-to-Ignore:** All 6 categories (`"Keep As-Is"`, `"Keep Separate"` in `Duplicates`,
  `"Keep Card"` in `Incomplete`) idempotently store 64-hex-char `CryptoKit.SHA256` digests
  (`"cleandial.ignore.v1|category|id|sig"`, deduping `activeIgnoredItems` + telemetry) in
  `IgnoredSuggestionsStore`, excluded from `AddressBookHealth` (`100%` reachable) and restorable via
  `IgnoredItemsSheet` (toolbar menu or `"N ignored in <Category> • Manage"` /
  `"N ignored suggestion[s] • Manage"` footer).
- **Session Undo (`undoStack` / `ContactUndoOperation`):** Succeeded actions push `<= 20` in-memory
  `CleanupUndoEntry` items (`.restoreModifiedContacts`; `.recreateDeletedContacts` via
  per-constituent `CNMutableContact` copies from one ID-only constituent scan + targeted photo fetch
  into original containers/groups; `.revertDuplicateMerges` attempting atomic per-group revert with
  per-contact container-fallback recreation before reverting survivor fields/photo and stripping
  donated `CNGroup` memberships—remapping `activeContactIdentifier`, unified
  `sourceTargetIdentifier`, and target IDs across atomic/fallback paths on retained and queued
  entries, pruning completed items on partial failures, popping already-existing or externally
  deleted targets so satisfied entries never wedge LIFO undo, scoping pushes to succeeded IDs).
  Surfaced via top-leading **Undo**, banner, and `UndoHistorySheet` (runs post-dismiss).
- **`.vcf` Backup:** Toolbar **Export Contacts Backup (.vcf)** (enabled post-initial load when
  non-busy and `totalContactCards > 0`) runs `VCardBackupExporter.makeVCardData(from:chunkSize: 50)`
  off-thread (`AGENTS.md §3`) into `.fileExporter` (`VCardBackupDocument`, `UTType.vCard`,
  `VCardBackupExporter.defaultFilename()`).
- **Account (`CNContainer`) Filter:** `ContactStoreService.fetchContainers()` lists containers
  (`iCloud`, `CardDAV`, `Exchange`, `On My Device`) with non-unified counts (`AGENTS.md §3`) for
  `AccountFilterBar` and toolbar menu, queuing mid-scan switches and falling back to **All Accounts**
  if a selected container disappears.
- **Rationale:** Eliminates bulk-edit risk with instant undo and `.vcf` exports while keeping zero
  contact PII at rest.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`.
