# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** are under `cleandial/` (except root `PRIVACY.md`;
targets/tests in `AGENTS.md §2`). Hub sections
(`§2`–`§6`, `§9`–`§13`) share `ContactListView.swift`, `ContactListViewModel.swift`,
`ContactStoreService.swift`, `Contact.swift`, `ContactView.swift`, `SelectionIndicatorView.swift`,
and `CountryCatalog.swift`; section **Files** list additions.

## Implemented Features

### 1. Contacts Permission Flow & Authorization States

- `MainView` polls `ContactStoreService.shared.authorizationStatus()`
  (`CNContactStore.authorizationStatus(for: .contacts)`) into `authorizationStatus` at init and
  `.active` `scenePhase` (`NSContactsUsageDescription`: 6 tools + backups, `AGENTS.md §1, §3`):
  `.authorized`/`.limited` → `ContactListView`; `.notDetermined` → `LandingView` (3 `FeatureView`s;
  **Continue** guards re-entrancy via `isRequestingAccess`, requests access, refreshes status);
  `.denied`/`@unknown default` → `DeniedView` (**Open Settings** →
  `UIApplication.openSettingsURLString`); `.restricted` → `RestrictedView`.
- **Rationale:** Clarifies on-device scope pre-prompt; tracks Settings changes.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`,
  `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Dynamic Actionable Smart Tiles, Search & International Standard

- Header: `AccountFilterBar` (`§13`), `HealthSummaryCard` (`AddressBookHealth` ring over
  `max(totalContacts, totalContactCards, issueCount)`, 99% cap with issues; `100%` +
  `"No phone numbers found"` if empty; green `isAllClean || percentage >= 80`, orange `<` `80%`;
  `"Scanning Contacts..."` spinner during `!hasCompletedInitialLoad` + monospaced summary), **Undo**
  banner (`§13`), dismissible `AppRating.RatingPromptCardView` (`1.2.1+`) when
  `hasCompletedInitialLoad`, `!isBusy`, `totalContacts > 0 || totalContactCards > 0`, and
  `RatingPromptStore.isEligible(where:)` (`minimumEventCount: 1` +
  `addressBookHealth.percentage >= 95`, keys `"cleandial.rating.hasCompletedCleanup"` /
  `"cleandial.rating.hasDismissedBanner"`): **Rate on App Store** opens
  `AppLinks.appStoreWriteReview`, calls `markDismissed()`;
  **Not Now** / `xmark` persists dismissal; 2-column `SmartTileGrid`
  over `actionableCategories` (`CleanupCategory` `count > 0`: `Format Numbers` [**Default**],
  `Country Codes`, `Duplicates`, `Invalid`, `Card Polish`, `Incomplete`; 1-tile span, 0-count
  hidden; `.selection` haptics on `selectedCategory` change).
- `DashboardCardStyle` aligns `HealthSummaryCard`, `AccountFilterBar` (`10pt` top inset iOS 26+),
  **Undo** banner (`minHeight: 52` iOS 26+), and tiles (`26pt` continuous corners iOS 26+,
  `16pt`/`14pt` iOS 17–25; matches `RatingPromptCardView`) against `.insetGrouped` `26pt` masks.
- Empty `actionableCategories` post-load shows `"No Contacts Found"`
  (`totalContacts == 0 && totalContactCards == 0`), else `"All Clean"`; 0-item `selectedCategory`
  auto-advances and clears search. `.searchable` filters all 6 categories by name, cleaned email,
  raw/stripped digits (`>= 3` digits; non-`#` explicit `ext`/`x` queries short-circuit on
  `>= 3`-digit bodies across `, ext.`, `, (ext. ...)`, `, [ext. ...]`, `;ext=`), label,
  country/calling code, diagnosis, badge, or `Duplicates` `organizationSummary`/addresses
  (`"No Matching Results"`).
- **Select All** checks visible **Ready** rows; **Deselect All** unchecks all visible rows.
  `safeAreaInset` CTAs (`.glassProminent` iOS 26+, `.borderedProminent` capsule iOS 17–25) cover the
  5 batch categories (not `.invalidContacts`), hidden at 0 matches, disabled (`"Select ..."`) at 0
  checked; `isOperationInProgress` overlay locks UI. `Format Numbers` outputs
  `PhoneNumberFormat.international` (keeping extensions); E.164 is internal; bare numbers route to
  `Country Codes` (`§9`) if resolvable, else `Invalid` (`§5`).
- **Rationale:** Hides 0-count clutter, keeps `International` dialable, avoids suppressed
  `AppStore.requestReview`.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `CountryCodeInference.swift`, `Util.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords(inContainer:)` streams `.phoneEntry(Contact)` and
  `.phonelessContact(CNContact)` (`fetchContacts()` projects `.phoneEntry`), container-scoped via
  `CNContact.predicateForContactsInContainer(withIdentifier:)` (`AGENTS.md §3`).
  `Contact.resolvedIdentityName(for:)` / `Contact.resolvedCardDisplayTitle(for:)` share cleaned
  `CNContactFormatter(.fullName)` (`CNContactFormatter` + `organizationName`/`nickname`;
  `.organization` as `.person` if org empty) → space-joined name/affixes → phonetics
  (`phoneticOrganizationName`, `.phoneticFullName`) → `jobTitle`/`departmentName` (`" • "` joined) →
  email/sanitized phone/`"Unknown name"` (`CardPolishEngine`, `IncompleteCardsEngine`,
  `ContactMerger`; `makeInitials` `"#"` + 8-color DJB2 `makeAvatarColorIndex`).
- `Contact.init`/explicit-`+` paths call `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)`
  while `CountryCodeResolver` (`§9`) and `InvalidNumberAnalyzer` (`§5`) validate with
  `ignoreType: false` (`ignoreType: true` only for override IDD probing). Phone sanitization strips
  17 invisibles and maps `U+00A0`/`U+202F` → `" "` (text/email/URL/label keeps internal
  `U+200C`/`U+200D`), normalizes `.decimal` digits, fullwidth `+`/`#`/parens/brackets, post-`+`
  separators, `+(CC)`/`(+CC)`/`+[CC]`/`[+CC]`, and 1–7 digit extensions (`ext.`, `extn.`,
  `extension`, `int.`, `anexo`, `x`/`x.`, `:`, `#`, `, ext.`, `;ext=`, `(ext. ...)`, `[ext. ...]`).
  Rejects `+0...`/`(+0)...`/`[+0]...`, non-CC `+(areaCode)`/`(+areaCode)`/`+[areaCode]`/
  `[+areaCode]`, mismatched prefixes, 7 tilde scalars (`~`, `⁓`, `∼`, `～`, `˜`, `〜`, `〰`), `"NA"`
  formats, lengthening `nationalPrefixTransformRule`
  (`adjustedNationalNumber().count > postPrefixDigits.count`), multi-leading-zero truncations
  (stripping unparenthesized/unbracketed `00`/`00X`–`00XXX`/`011`/`010`/`810`/`119`/
  `99[01469]`/`995XX`/default-region IDDs/CC first, and stripping domestic trunk prefixes strictly
  via `stripNationalPrefixForParsing` with `PhoneNumberKit`'s `generalDesc.nationalNumberPattern`
  guard—never falling back naively to `territory.nationalPrefix`, so `00...`-prefixed national/ITFS
  numbers in `ID`/`TH`/`BG`/`JP`/`KR`/`IN`/`UY` never drop leading zeros while `RW`/`GB`/`HU`/`BY`/
  `LT` trunk prefixes still strip cleanly; enforcing the 15-digit E.164 international cap on
  `countryCode` + `adjustedNationalNumber`; rejecting swallowed explicit IDDs and IDD-stripped
  non-`+` on parenthesized/bracketed leading groups), and DTMF/vanity/text.
- `ContactListViewModel.getContacts()` uses `.task` (`loadInitialContactsIfNeeded()`) for
  progressive 50-item initial streaming and atomic swaps via `FetchLoopSession` on reloads
  (`fetchContainers()`, `AddressBookCountryProfile`, ephemeral scan-scoped `ContactScanCache`
  sharing per-card display names/hints and per-phone region-matched explicit-`+` parses
  (`Contact.parseRegionCode` must match normalized `defaultRegionCode`) and
  `CountryCodeResolution` results across `countryCodeItems` `§9`, `duplicateGroups` `§10`, and
  `cardPolishItems` `§11`, `invalidContacts` `§5`, `incompleteCardItems` `§12` off-thread;
  `fetchContactRecords(inContainer:defaultRegionCode:)` threads the active
  `defaultCountryRegionCode`, reuses per-card identity, and passes
  `parseNonExplicitNumbers: false` so explicit-`+` parses hit `ContactScanCache` on the first
  scan/reload and non-`+` numbers skip eager `Locale.current` parsing).
  Tracks `isReevaluating` and `isApplyingUndo` (`isBusy = isLoading || isReevaluating ||
  isApplyingUndo`; `undoLastAction()` and mutating entry points guard `!isApplyingUndo` before
  and after `awaitPendingEvaluations()`, while confirmation handlers guard
  `!isOperationInProgress && !viewModel.isBusy`), bumps
  `reevaluationGeneration`, cancels `reevaluationTask`, sets `isLoading = true` on container
  switches, restores, detail dismiss/missing-detail, and foreground (`scenePhase == .active`,
  `queueReloadIfRunning: false`) refreshes; resumes cached re-evaluation until
  `defaultCountryRegionCode`/`pinnedCountryRegionCodes` match; gates `awaitPendingEvaluations()`;
  auto-unchecks downgraded `Ready` (`wasNeedsReview`); aborts on `Task` cancellation; filters
  ignored digests (`§13`); keeps container-filtered selections; reloads via `.refreshable`,
  container switch, detail dismiss, save/undo.
- **Rationale:** Syncs external edits with race-free 6-category resolution.
- **Files:** `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`,
  `CardHygieneEngine.swift`, `InvalidNumberRepairEngine.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` renders `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`):
  `ContactAvatarView`, name + sanitized label pill (omitting blank/invisible custom labels across
  rows and `"Merge Preview"`), `ViewThatFits` proposed + strikethrough raw number, **default:
  checked**, or `checkmark.circle.fill` `EmptyStateRowView` ("All Numbers Formatted").
  `"Format N Numbers"` batches per `CNContact.identifier` via
  `ContactStoreService.makeUpdatedContacts(from:defaultRegionCode:)` (`CNLabeledValue.settingValue(_:)` on
  `CNLabeledValue`), collapses same-card `+` E.164+ext duplicates under the active
  `defaultRegionCode` (richer labels kept), alerts
  `"Notice"` on read-only errors, records undo (`§13`).
- **Rationale:** Per-card batching prevents sibling overwrites/twin E.164s.
- **Files:** `CountryCodeInference.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` maps unparseable numbers via `InvalidNumberAnalyzer` → `InvalidNumberItem`
  (`SmartInvalidContactRowView`: amber monogram, diff, diagnosis, 1-tap repair + **Edit** + **Keep
  As-Is**) in 6-stage precedence (phone repairs require balanced `()`/`[]` +
  high-confidence/`ignoreType: false` `+CC` parses, collapse matching same-card `+` duplicates `§4`):
  1. **Misplaced email** (`"Email address in phone field"`, `"move_to_email"`): lowercases, strips
     invisibles/`mailto:`, rejects `sip:`, spaces, `..`, edge/domain errors, 22 delimiters; dedupes
     cleaned `emailAddresses`, keeps `CNLabelHome`/`CNLabelWork`/`CNLabelOther` (default
     `CNLabelOther`), removes phone → **Move to Email**.
  2. **Multi-number** (`"<N> numbers in one field"`, `"split_numbers"`): `/`, `,`, `;`, `\n`, `|`,
     `•`, `&`, bounded `or`/`and`; 2–5 segments (`>= 2` unique formatted numbers), keeping `§3`
     extensions, skipping `,,`/`;;` DTMF, clearing blank labels → **Split into N**.
  3. **Label annotations** (`"Phone label in number field"`, `"strip_label_annotation"`): two-pass
     strip (`<= 3` leading/trailing allowlisted labels: `Fax`, `Work`, `Home`, `Mobile`,
     `Apple Watch`, `Company Main`, `Tel:`, etc. before extensions) without keypad mapping → **Use
     `<International>`**.
  4. **Vanity** (`"Vanity phone number"`, `"convert_vanity"`): `>= 2` digits + ASCII `A–Z` E.161
     letters post-extension strip (`>= 1` digit, 0 letters in `()`/`[]`); rejects words, labels,
     unbalanced brackets, time ranges → **Use `<International>`**.
  5. **Short / service codes** (`"Carrier or service short code"`): non-`+` `*`/`#` (1–8 digits) or
     3–6 digits (`0–9`, `*`, `#`, space, `-`; hides inline `"Keep As-Is"`) → **Keep Code** (`§13`).
  6. **Other typos** (in order): `Empty phone number`, `Invalid +0 country prefix`,
     `Phone number range` (`~` with digits both sides, no letters/`:`), `Contains non-phone text`,
     `Too short (<N> digit[s])` (`< 7`), `Too long (<N> digits)` (`> 15` post-IDD or unprefixed;
     reuses `defaultRegionCode`-owned `"000"`/carrier/`6–8`-digit IDDs and `>= 3`-group fallback
     IDDs), `Unrecognized number format` + row/**Edit** (`ContactDetailView` with KVO `.done`;
     `"Notice"` alert + refresh if deleted; `AGENTS.md §3`).
- **Rationale:** Reversible 1-tap fixes avoid `CNContactViewController` churn.
- **Files:** `InvalidNumberRepairEngine.swift`, `CountryCodeInference.swift`,
  `CardHygieneSectionViews.swift`, `ContactDetailView.swift`.

### 6. Toolbar Menu, Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `ellipsis.rectangle` (**More options**) exposes `.vcf` backup (`§13`),
  `Session Undo (N)`, `Ignored Suggestions (N)`, `Filter by Account` (`>= 1` container),
  `Default Country (XX)`, `Active Countries`, **About Clean Dial** (`Sheet.about` `Form`): hero
  (`AppIconInApp`, `Clean Dial`, `Util.appVersion()` + compact `HStack` `100% On-Device`
  badges—avoiding `Form` row-column `Label` gutter); `About` (**Privacy Policy**—matches
  `PRIVACY.md` verbatim via `SupportingTypesTests`, covering `§7`, `§9`, `§13`, `AGENTS.md §3`;
  **Rate on the App Store** opening `AppLinks.appStoreWriteReview` via
  `DeveloperAppInfo.writeReviewURL`, marks `RatingPromptStore` dismissed, refreshes banner on
  dismiss; **Share Clean Dial** `ShareLink` via `DeveloperAppsCatalog`; **Bugs or Feature
  Requests**; **Source Code** via `AppLinks`); `Other Apps from the Developer` (`OtherAppsView`:
  `Forecash`, `Montage` since `ios-shared` `1.1.1`).
- **Rationale:** Scales with Dynamic Type; aligns privacy disclosures with storage.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `PRIVACY.md`, `Util.swift`,
  `Sheet.swift`.

### 7. Zero-Telemetry On-Device Privacy & Privacy Manifest

- Collects zero personal, usage, or diagnostic data; makes no background network requests; integrates
  no third-party analytics, crash-reporting, or advertising SDKs (`cleandialApp.swift` runs pure
  SwiftUI with no `AppDelegate` or SDK initialization).
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`, `NSPrivacyTrackingDomains = []`,
  `NSPrivacyCollectedDataTypes = []`, and `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for
  `CountryCodePreferences`, `IgnoredSuggestionsStore`, `RatingPromptStore`).
- **Rationale:** Strict on-device privacy with zero external data egress or third-party SDK surface.
- **Files:** `cleandialApp.swift`, `PrivacyInfo.xcprivacy`, `PrivacyPolicyView.swift`,
  `PRIVACY.md`, `cleandial.xcodeproj/project.xcproj`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` (`AGENTS.md §2`; `concurrency: release`, `timeout-minutes: 60`) accepts
  `patch`/`minor`/`major`/`resubmit` + `whats_new`, `custom_version`, `dry_run`: enforces default
  branch, bumps `MARKETING_VERSION` locally, runs `preflight` (ASC secrets/editable train),
  commits/tags `ios/vX.Y.Z`, creates GitHub Release + ASC version/What's New, awaits Xcode Cloud
  `VALID` build, attaches, submits (`resubmit` recreates tag/Release, clears rejections).
- **Rationale:** Immutable-tag flow avoids `ITMS-90186`/`ITMS-90062` via Xcode Cloud builds.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` (and toolbar `ellipsis.rectangle`) pairs **Default Country**
  (`CountryCodePreferences`: `"cleandial.countryCode.defaultRegionCode"`,
  `"cleandial.countryCode.pinnedRegionCodes"`) + **Active Countries** (auto-detected + pinned across
  245 ISO territories, ~240+; 38 aliases; swipe `"Remove"` or `"Pin Additional Countries"`; search
  name, ISO, `+callingCode`/bare `+`, or unprefixed `callingCode`).
- `CountryCodeResolver` (`ignoreType: false`, `§3`, `CountryCodeInference.swift`) evaluates `5`–`23`
  raw digits by stripping unparenthesized/unbracketed aligned `00`/`00X`–`00XXX`/`011` and non-`00`
  IDDs (`internationalPrefix` patterns on `defaultRegionCode` such as `RU`/`BY`/`KZ`/`TJ`/`TM`
  `810`, `FI`/`AX` `99[01469]`/`995XX`, `JP` `010`, `CU` `119`, `TW` `019`, `IL` `012`–`019`, `AU`
  `0011`/`14XX0011`, plus recognized fallback `010`/`810`/`119`/`99[01469]`/`995XX` gated to
  `>= 3`-group aligned-CC inputs in non-owning regions without auto-checking swallowed domestic
  strings or colliding with unformatted/2-group domestic `010`/`011`/`119`/`810`/`990` numbers;
  foreign `00...` carrier-IDD vs. ITU `00`, `"US"`/`"CA"` `011` out-of-pool `.mobile` overlap; never
  parenthesized/bracketed `0...` or 1-digit `0`) up to 15 post-IDD E.164 digits (`17`–`23` total
  digits rejected before domestic/out-of-pool matching when no valid `<= 15`-digit IDD strip
  applies), while gating unstripped non-IDD numbers at `5`–`16` digits vs. pool (default, pinned,
  hints, `+CC`/postal) and embedded `CC + trunkPrefix + national` (`"0"`, `"1"`, `"06"`, `"8"`,
  `"80"`, carrier trunks). Rejects mid-group splits and `<= 7`-digit unhinted area-code-less locals
  unless valid (`ignoreType: false`, unfabricated, international-formattable) across
  `defaultRegionCode` (`tollFree`, `sharedCost`, `uan`, `pager`, etc.); keeps
  `isLocalOnlyLengthMissingAreaCode` on
  landlines (`.fixedLine` `localOnly` length), while `> 7`-digit locals retain strict `.mobile`
  pool/foreign-hinted matches in `Needs Review` (no unhinted third-country `.high`). If
  `poolCandidates.isEmpty`, scans out-of-pool strict `.mobile` (`>= 9` leading-`0` or `>= 10`
  digits) and aligned `+CC` (`>= 10` non-`0` digits) into `Needs Review` (top 3).
- Enforces ownership, dedups E.164, scores 9 signals (sibling `+CC`, postal,
  `AddressBookCountryProfile.extractScriptRegions` [`KR`, `JP`, `!hasKana && !hasHangul` Han
  `CN`/`TW`/`HK`/`SG`/`JP`, Devanagari `IN`/`NP`, Bengali `IN`/`BD`, Tamil `IN`/`LK`/`SG`/`MY`,
  other Indic `IN`, `TH`, `GR`, `IL`, `RO` excluding `Ş`/`ş` and `Ă`/`ă`], ccTLDs [20 excluded; `.uk` → `GB`
  showing `.uk`], `libphonenumber` grouping, prefix, embedded CC, `>= 75%` org/surname, label/type,
  pool tie-breaker): **Needs Review** (unchecked, `< 25`-pt margin, `NeedsReviewCountryCodeRowView`:
  `<flag> +<CC>` / `Other…`) vs. **Ready to Add** (checked, unique/`>= 25` margin,
  `ReadyCountryCodeRowView`: single `reason`, `<flag> +<CC> ▾` override via filtered
  `CountryPickerSheet` (threading `defaultRegionCode` into `makeOverrideCandidate` /
  `compatibleOverrideRegionCodes` / `isSwallowedExplicitRecognizedIDD` for all default-region IDDs
  such as `"000"`, `"018"`, `"019"`, `"012"`–`"017"`, `"14110011"`, `"1230"`, and `"00456"`), Italy
  `+39` `0`-retention, promoting to `Ready to Add`, validating
  `+`/`(+CC)`/`+(CC)`/`[+CC]`/`+[CC]` and aligned `00`–`00XXX`/`00CC`/`011`/non-`00` IDDs without
  mid-group slicing; `"Notice"` alert if invalid). `"Add Country Code to N Numbers"` saves
  `.international` via `ContactStoreService.savePhoneNumberUpdates(_:)`, collapsing same-card `+`
  duplicates (`§4`; `savePhoneNumberUpdates(_:)`, `saveModifiedContacts(_:)`, and
  `deleteContacts(_:)` batch unique-ID writes in chunks of `50` per `CNSaveRequest` with
  per-contact fallback on failure using fresh mutable copies).
- **Rationale:** Personal pools avoid ~240-territory collisions while keeping overlaps opt-in.
- **Files:** `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- **Clustering (`DuplicateDetector`):** `O(n)` buckets (`maxBucketSize = 80`, `>= 2`-char keys) +
  2-phase Union-Find (blocking `.needsReview` from absorbing `.high` clusters; `classifyComponent`
  downgrades conflicted `.high`-bridge clusters as `"Conflicting details — verify same person"`)
  over unique `CNContact.identifier`s incl. 0-phone cards
  (`CNContactFetchRequest.unifyResults = true` in **All Accounts**, `false` if filtered,
  `AGENTS.md §3`). Ignores placeholders/all-zeros/short codes, requires `>= 8` national digits for
  `nat:` vs. `>= 7` unparsed `raw:`, never matches distinct `+CC`s by national digits, disjoint
  `nat:` candidate sets, or distinct non-empty extensions (`ext. 101` vs. `ext. 202`). `foldToken`/`foldPhoneticToken` strip
  non-joiners and `U+FE0E`/`U+FE0F` while keeping emoji/symbol/punctuation tokens;
  `foldPhoneticToken` (and `ContactMerger` on Kana) folds Hiragana, full/halfwidth Katakana, and
  non-Kana diacritics on mixed Latin+Kana while keeping Kana dakuten/handakuten (`foldToken` uses
  `en_US_POSIX`). Buckets org-primary `.organization` cards (even with reps) and
  `organizationName`-formatted `.person` cards lacking structured person/`nickname` (incl.
  `previousFamilyName`/phonetic-only orgs) by org/phonetic-org; decomposes multi-token unstructured
  `givenName`/`familyName` (incl. Kana middle dots) with `(givenName, familyName)` cards while
  isolating single-token `given:`/`family:`/`prevfamily:` role buckets.
  - **Ready to Merge (checked):** shared canonical phone+ext/email, compatible primary/phonetic-only
    names (matching `previousFamilyName`-only `.person`, verified primary+phonetic pairs,
    phonetic-only or `.organization`-with-rep + nameless cards), no conflicts.
  - **Needs Review (unchecked):** name-only (decomposed unstructured, phonetic-only, or
    `previousFamilyName`+`phoneticOrganizationName` `.person`), ambiguous bare digits (incl.
    matching `isLocalMissingAreaCode` and multi-candidate `nat:` records matching `ContactMerger`),
    main vs.
    extension (precedes shared email), org+person (primary/phonetic/nameless `.organization`,
    org-with-rep vs. `.person`, and `nickname`/`middleName`/`previousFamilyName`/`namePrefix`/
    `nameSuffix`-only person cards), given vs. surname mismatches, unverified primary vs.
    phonetic-only pairs (incl. `previousFamilyName`-only), or name/phonetic/prefix/nickname/middle/
    `previousFamilyName`/any differing or one-sided `nameSuffix` (`Jr.`/`Sr.`, etc.)/birthday
    conflicts (Gregorian/non-Gregorian across calendar, `isLeapMonth`, era [undefined
    Gregorian/ISO8601 → CE `1`], year, month, day).
- **Customization & confirmation (`DuplicateGroupRowView` → `DuplicateGroupDetailSheet`
  `"Merge Preview"`, `DuplicateMergeCustomization`, `§3`):**
  - **Make Primary**, **Winning Photo** (source-indexed + checkmarks), phone/email/address toggles
    (cleaned, length-prefixed `selectionKey`s with `#dup:<n>` disambiguation for colliding phone
    `dedupKey`s, UI + backend `>= 1` contact point safeguard, clean emails/URLs,
    winner/exclusion reconciliation via `MergedContactPreview`), **Reset** (`"Customized"` if
    `!isDefault`).
  - **Winning Name** (`selectableIdentityName(for:)`, `Contact.resolvedIdentityName` sans
    `jobTitle`/`departmentName`): keeps retained `nickname`/`previousFamilyName`/`namePrefix`/
    `nameSuffix`/person/Furigana (preserving populated `nickname`), re-grafts `phoneticMiddleName`
    unless `didSubsumeMiddleName` (`!didSubsumeMiddleName`), never grafts incompatible org
    Furigana/`nickname` (`winningPersonNameCard` switches only if `merged` lacks primary person
    identity; `sourceNickname` backfills if `merged.nickname` empty and `nameSource` has no
    conflicting rep); `isKeyAvailable(_:)` checks non-empty component keys + `CNContactTypeKey` or
    `.organization` so partial overrides never drop/shadow/wipe fields. Nickname `.person`
    overrides clear structured person + stale Furigana, keeping `contactType = .person`, empty-slot
    Furigana, and org fields (adopts non-empty `nameSource` `organizationName`, else backfills
    org-compatible `topOrgDonor`); structured `.person` overrides backfill empty org-compatible
    `organizationName`/`phoneticOrganizationName` (winner→donors). `previousFamilyName`-only/phonetic-only winners clear conflicting fields;
    `nickname`/`previousFamilyName` reset pre-backfill; nameless (or verified phonetic `.person`)
    survivors anchor `winningPersonNameCard`/`winningOrgNameCard`; primary/
    `phoneticOrganizationName` `.organization` cards keep/backfill `phoneticOrganizationName` + rep
    phonetics (`contactType = .organization` if rep-bearing/empty-org), while `.person` keeps
    empty-org `phoneticOrganizationName`, clearing orphan/incompatible values; captures
    `automaticDisplayName` post-reconciliation.
  - `"Merge N Duplicate Groups"` / `"Merge These N Cards"` CTAs (disabled when busy) snapshot
    `confirmationSignature`s (precomputed once at `DuplicateGroup.init` off `@MainActor` alongside
    country-independent `ignoreSignature`; covers confidence, reason, survivor/absorbed/photo IDs,
    `mergedPreview`, field + 8-subfield postal + photo SHA-256 digests on `survivorMutableContact`
    and source cards; thumbnails lazily hydrated for `imageDataAvailable` cards via
    `fetchThumbnailDigests(forContactIdentifiers:)` (hashing per bounded `autoreleasepool` chunk;
    raw `fetchThumbnailImageData(forContactIdentifiers:)` remains for `.vcf` exports) and preserved across
    `rebuildDuplicateGroup`), auto-reconciling/dismissing on edits/filter/refresh/country changes.
- **Lossless merge (`ContactMerger`, `ContactStoreService.mergeDuplicateGroups(_:)`):**
  - Updates survivor (`settingLabel`/`settingValue`, `isKeyAvailable(_:)` `AGENTS.md §3`), deletes
    absorbed cards (`CNSaveRequest`), keeps `CNGroup`s best-effort, prefetches
    `photoDonorIdentifier` full-resolution photos in bounded chunks inside `autoreleasepool`
    (releasing consumed donors, skipping inline/unavailable donors, avoiding double-queries for
    missing donors), records `MergeGroupUndoSnapshot` (`§13`).
  - Scores survivorship (`previousFamilyName` + phonetics weighted; `namePrefix`/`middleName`/
    `nameSuffix`/`nickname` = 0); unions non-blank/slash phones (upgrades bare matching phones to
    `+` + labels), emails, `CNContact.dates` (`dates`: `nil` calendar → `.gregorian`, undefined
    Gregorian/ISO8601 era → CE `1`, preserving BCE `0`/non-Gregorian), `urlAddresses`,
    `socialProfiles`, `instantMessageAddresses`, `contactRelations`, 8-subfield postal (ISO
    3166-1/CLDR outside `PhoneNumberKit`, `"UK"` → `"GB"`, `country` fallback, `countrySlot`
    conflicts on unrecognized ISO codes, dedups sans
    `subAdministrativeArea` conflict per `selectionKey`; blank subfields empty on backfill/
    `isoCountryCode`); enriches yearless `birthday` (`nil`/`false` `isLeapMonth`/eras on
    `nonGregorianBirthday`; empty `DateComponents` → `nil`); keeps notes, extensions, vanity/SIP,
    landlines.
  - Seeds nameless survivors from top donor (`topIdentityDonor` / `primaryPersonAnchorCard` /
    `phoneticPersonAnchorCard` / `organizationIdentityAnchorCard`; **Make Primary**,
    `topIdentityDonor`, `previousFamilyName`-only/phonetic-only `.person` block org backfill while
    primary person/`nickname` empty), clears invisible-only slots, upgrades 1-field unstructured
    names, gates backfill via `isDonorPersonNameCompatible` (`DuplicateDetector.compareNames` +
    2-word `givenName` ↔ `(givenName, middleName)`, middle initial/prefix expansion keeping
    `phoneticMiddleName`, phonetic/orphan-phonetic guards accepting same-reading `.person`,
    org+phonetic-org checks for org reps, suffix/prefix/nickname/affix guards, word-boundary split
    preserving apostrophes/hyphens/non-Kana middle dots & hyphenated `givenName`, clearing subsumed
    `middleName`/empty-donor `phoneticMiddleName`, dotted initial/surname + Kana
    cross-script/middle-dot dedup). Symmetric `.organization` ↔ `.person` `contactType`
    normalization (matches nameless survivors; keeps `.person` on phonetic `.person`
    survivors/anchors, `.organization` on org-only/phonetic-org `.person` and
    `contactType == .organization` rep-bearing orgs).
- **Rationale:** Linear clustering protects landlines/homonyms with field control, no notes API.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` runs `CardPolishEngine` (`CardPolishRowView`, `Ready to Polish` vs. `Needs Review`
  `"Verify multi-word name split"`, `<= 3` pills, length-prefixed `changeSignature` framing
  `confidence`, all `changes`, and full before/after lists for changed phones/emails/names/orgs),
  saving via `"Polish N Contacts"` →
  `ContactStoreService.saveModifiedContacts(_:)`:
  - **Duplicates & blank slots:** Collapses unambiguous E.164+ext phones (explicit-`+` or `.high`;
    keeps bare strings if both bare, upgrades to `.international` + richer label with `+`; skips
    blank slots via `Contact.resolvedCardDisplayTitle(for:)` `§3`) and case-insensitive duplicate,
    blank/invisible, whitespace-/bidi-polluted, or `ALL CAPS` (`>= 3` uppercase) emails
    (`U+200C`/`U+200D` kept; blanks counted separately).
  - **Phone & email labels:** Phone labels map raw tokens (`"IPHONE"`/`"iphone"`, `"APPLE WATCH"`,
    `"OTHER"`/`"other"`, etc. → `CNLabel`; keeps `CNLabelPhoneNumberiPhone`/
    `CNLabelPhoneNumberAppleWatch`), upgrade blank/`other`/`"OTHER"` on `.mobile`/`.pager` (never
    NANP `.fixedLineOrMobile`), upgrade blank on `.organization` `.fixedLine`/`.tollFree` → `main`,
    upgrade `"VOICE"`/`"TEL"`/`"PREF"` (`mobile`/`pager`, `main` on `.organization`, else `home`).
    Custom phone/email labels clear/trim whitespace or non-joiner invisibles.
  - **Name/org hygiene:** Collapses whitespace and strips non-joiner invisibles (`U+200C`/`U+200D`
    kept) across `givenName`/`middleName`/`familyName`/`organizationName` (`organizationName` casing
    untouched; person casing skipped on `.organization` or org-matching `givenName`). Title-cases
    `ALL CAPS` person fields (2-letter words only if whole name `ALL CAPS`, keeping initials,
    `preservedUppercaseShortTokens` `*J`/acronyms like `"IBM"`, `preservedUppercaseDottedTokens`
    like `"LL.M"`—also uppercased from `all lowercase`) and `all lowercase` (keeping
    non-`givenName`/non-standalone `lowercaseNobiliaryParticles`, `Mc` >= 4 letters, hyphen/
    hyphen/apostrophe/comma subtokens, `'s`, dotted credentials like `Ph.D.`/`M.D.`). Splits 1-field
    `givenName` when `middleName`/`familyName` empty (standard 2-word `Ready to Polish` checked;
    2-word leading `lowercaseNobiliaryParticles` or `compoundSurnamePrefixes` and 3-word
    double-particle surnames (`isCompoundSurnameOrParticlePrefix(words[0]) &&`
    `isLowercaseNobiliaryParticle(words[1])`, e.g. `"van der Berg"`, `"de los Santos"`) move
    together into `familyName` under `Needs Review` unchecked with badge `"Move to last name"`,
    keeping particle casing; 3-word `Needs Review` unchecked otherwise grouping
    `lowercaseNobiliaryParticles` (`las`/`los` added) + `compoundSurnamePrefixes`
    [`Mac`, `Mc`, `Saint`, `San`, `Santa`, `St.`/`St`] into `familyName`;
    skips `,`/`/`/`@`/`(`/`)`/`[`/`]`, digits, CJK/Kana/Bopomofo/Hangul, org terms/`L.L.C.`/`P.L.L.C.`/`L.L.P.`/
    `P.C.`, matching `organizationName`, honorifics, `M.D.`/`Ph.D.`/`D.D.S.`, hyphenated
    surnames).
- **Rationale:** Cleans card clutter without churning CamelCase emails, NANP labels, initials.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`.

### 12. Empty, Ghost & Incomplete Contact Cleanup

- `Incomplete` runs `IncompleteCardsEngine` (`IncompleteCardRowView`), snapshotting targets on
  `"Remove N Contacts"` via `.confirmationDialog` (discloses iOS note limits; auto-dismisses on
  selection/search/container/refresh changes) → `ContactStoreService.deleteContacts(_:)`
  (`DeletedContactUndoSnapshot` undo `§13`):
  - **Empty Ghost Cards (`Ready`, checked, `stateSignature` `"ghost"`):** Zero 14-field identity
    (incl. `previousFamilyName`, phonetics, affixes, nickname, `departmentName`/`jobTitle`), contact
    points (phones, emails, postal, non-slash URLs, `CNSocialProfile` handle/URL/ID,
    `CNInstantMessageAddress` handle), or metadata (birthday, date, non-blank relation, photo).
  - **Needs Review (unchecked, inline Edit Contact → `ContactDetailView` `§5`):** **Missing
    Name** (`"nameless|..."` `stateSignature` over phones,
    emails, 8-subfield postal, URLs, social/IM, Gregorian/non-Gregorian birthdays, dates, relations,
    labels, `contactType`, photo availability/SHA-256; flagged even with metadata) and **No Phone or
    Email** (`"unreachable|..."` length-prefixed `stateSignature` over `displayTitle`, 14 cleaned
    identity fields + `contactType`;
    excludes birthday/date/non-blank relation/photo cards and nameless metadata-only cards),
    resetting checks, pruning confirmations, un-hiding ignored cards on edits.
- **Rationale:** Removes blank ghosts; protects birthday/photo/partial cards.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`, `ContactDetailView.swift`.

### 13. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Swipe-to-Ignore:** All 6 categories (`"Keep As-Is"`, `"Keep Separate"` in `Duplicates`,
  `"Keep Card"` in `Incomplete`) idempotently store 64-hex-char `CryptoKit.SHA256` digests
  (`"cleandial.ignore.v1|category|id|sig"`, deduping `activeIgnoredItems`) under
  `"cleandial.cleanup.ignoredSuggestionDigests"` in `IgnoredSuggestionsStore`, excluded from
  `AddressBookHealth` (`100%` reachable) and restorable via `IgnoredItemsSheet` (toolbar shows
  total count; footer shows active-view `"N ignored in <Category>"` /
  `"N ignored suggestion[s]"` + `"Manage"`).
- **Session Undo (`undoStack` / `ContactUndoOperation`):** Succeeded actions push `<= 20` in-memory
  `CleanupUndoEntry` items (`.restoreModifiedContacts`; `.recreateDeletedContacts` via
  per-constituent `CNMutableContact` copies from ID-only scan + photo fetch to original
  containers/groups; `.revertDuplicateMerges` with atomic revert + container-fallback recreation
  before reverting survivor/photo and stripping donated `CNGroup`s—remapping
  `activeContactIdentifier`, `sourceTargetIdentifier`, and targets on retained/queued entries,
  pruning completed items on partial failure, popping satisfied/deleted entries so LIFO never
  wedges, pushing succeeded IDs only, alerting `"Notice"` if deleted externally). Surfaced via
  **Undo** (clears banner; `xmark` hides banner only; `undoStack` survives container switches,
  clears on auth loss), banner, and `UndoHistorySheet` (post-dismiss).
- **`.vcf` Backup:** Toolbar **Export Contacts Backup (.vcf)** (loaded, non-busy,
  `totalContactCards > 0`) runs `VCardBackupExporter.makeVCardData(from:chunkSize: 50)` over
  active/container scope (lazily fetching `CNContactThumbnailImageDataKey` per 50-contact chunk
  when absent, batching up to 50 sanitized contacts per `CNContactVCardSerialization` call and
  splicing RFC 2426 folded vCard 3.0 `PHOTO` properties before line-anchored `END:VCARD` boundaries
  (falling back to per-contact serialization on boundary count mismatch) since
  `CNContactVCardSerialization.data(with:)` drops `PHOTO` on iOS 26.5, `AGENTS.md §3`) into
  `.fileExporter` (`VCardBackupDocument`, `UTType.vCard`, `VCardBackupExporter.defaultFilename()`
  `"CleanDial-Contacts-Backup-yyyy-MM-dd.vcf"`).
- **Account (`CNContainer`) Filter:** `ContactStoreService.fetchContainers()` lists containers
  (`iCloud`, `CardDAV`, `Exchange`, `On My Device`) by descending non-unified `contactCount` then
  name (`AGENTS.md §3`) for `AccountFilterBar` (`> 1` container or active filter) and toolbar menu
  (`>= 1` container), queuing mid-scan switches and resetting to **All Accounts** if missing.
- **Rationale:** Mitigates bulk edits via undo/`.vcf` with zero PII at rest.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`.
