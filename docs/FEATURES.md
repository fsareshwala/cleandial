# Clean Dial — Feature Ledger & Provenance

Sync per `AGENTS.md §4`. Unprefixed **Files** are under `cleandial/` (except root
`GoogleService-Info.plist`, `PRIVACY.md`; targets/tests in `AGENTS.md §2`). Hub sections
(`§2`–`§5`, `§9`–`§13`) share `ContactListView.swift`, `ContactListViewModel.swift`, and
`ContactStoreService.swift`; section **Files** list additions.

## Implemented Features

### 1. Contacts Permission Flow & Authorization States

- `MainView` switches on `CNContactStore.authorizationStatus(for: .contacts)`
  (`NSContactsUsageDescription` discloses all 6 on-device cleanup tools + user-requested backups per
  `AGENTS.md §1, §3`): `.authorized` / `.limited` → `ContactListView`; `.notDetermined` →
  `LandingView` (3 `FeatureView` callouts; **Continue** requests access and refreshes
  `authorizationStatus`); `.denied` / `@unknown default` → `DeniedView` (**Open Settings** via
  `UIApplication.openSettingsURLString`); `.restricted` → `RestrictedView`.
- **Rationale:** Explains Contacts scope and on-device privacy before the OS prompt.
- **Files:** `MainView.swift`, `LandingView.swift`, `ActionView.swift`, `MessageView.swift`,
  `LogoHeaderView.swift`, `IconHeaderView.swift`, `ContactStoreService.swift`,
  `cleandial.xcodeproj/project.xcproj`.

### 2. Contacts Health Hub, Dynamic Actionable Smart Tiles, Search & International Standard

- Header renders `AccountFilterBar` (`§13`), `HealthSummaryCard` (`AddressBookHealth` ring over
  `max(totalContacts, totalContactCards, issueCount)`, capped at 99% while unignored issues remain,
  scan spinner, monospaced exact-card-count summary), **Undo** banner (`§13`), dismissible
  `ios-shared` `AppRating.RatingPromptCardView` (`1.2.1+`) once
  `RatingPromptStore.isEligible(where:)` passes (`minimumEventCount: 1` +
  `addressBookHealth.percentage >= 95`, preserving `"cleandial.rating.hasCompletedCleanup"` and
  `"cleandial.rating.hasDismissedBanner"`: **Rate on App Store** opens `AppLinks.appStoreWriteReview`
  and logs `.tapRateApp(source: "banner")`; **Not Now** / `xmark` logs `.dismissRatingBanner` and
  persists dismissal), and `SmartTileGrid` over `actionableCategories` (`CleanupCategory`
  `count > 0`: `Format Numbers` [**Default**], `Country Codes`, `Duplicates`, `Invalid`,
  `Card Polish`, `Incomplete`; 1-tile full-width span, 0-count hidden). `DashboardCardStyle` aligns
  `HealthSummaryCard`, the **Undo** banner (`minHeight: 52` on iOS 26+), `RatingPromptCardView`,
  and `SmartTileGrid` tiles (`26pt` continuous corners on iOS 26+, `16pt` / `14pt` on iOS 17–25)
  plus `AccountFilterBar` top inset clearance (`10pt` on iOS 26+) so `.insetGrouped` `26pt`
  section masks never clip card corners, borders, or filter pills.
- At 0 items, `selectedCategory` auto-advances (or hides grid for `"All Clean"`) and clears search.
  `.searchable` filters across all 6 categories by name, email (ignoring invisible
  directional/zero-width marks),
  raw/stripped digits (including phone extensions and `ext`/`x`
  queries across single and extension-preserving multi-number fields/previews, including `, ext.`,
  `, (ext. ...)`, ASCII/fullwidth `, [ext. ...]`, and `;ext=`), label, country/calling code,
  diagnosis, or badge (`"No Matching Results"`), scoping **Select All** / **Deselect All**, counts,
  batch actions,
  and floating `safeAreaInset` CTAs (`.glassProminent` iOS 26+, `.borderedProminent` capsule iOS
  17–25; hidden at 0 matches; `.selection` tile-swap haptics) to visible matches. `Format Numbers`
  outputs `PhoneNumberFormat.international` (preserving extensions); E.164 is internal-only; bare
  numbers route to `Country Codes` (`§9`).
- **Rationale:** Eliminates 0-count tile clutter while keeping `International` output readable,
  extension-safe, and roaming-dialable; using an app-controlled inline rating card avoids
  OS-suppressed `AppStore.requestReview` prompts while staying non-blocking.
- **Files:** `DashboardHeaderView.swift`, `CleanupCategory.swift`, `AddressBookHealth.swift`,
  `Contact.swift`, `CountryCodeInference.swift`, `Util.swift`.

### 3. Streaming Contact Enumeration, Precomputation & Auto-Refresh

- `ContactStoreService.fetchContactRecords(inContainer:)` streams `.phoneEntry(Contact)` per phone
  and `.phonelessContact(CNContact)` for 0-phone cards (`fetchContacts()` projects `.phoneEntry`),
  container-scoped via `CNContact.predicateForContactsInContainer(withIdentifier:)` with name, work,
  phonetic, email, postal, URL, social, IM, relation, birthday, date, thumbnail, and `AGENTS.md §3`
  keys/flags. `Contact` / `CountryCodeResolver` call
  `PhoneNumberUtility.parse(_:withRegion:ignoreType: true)` after normalizing directional scalars,
  Unicode `.decimal` digits, fullwidth `+`/parens/brackets, post-`+` spacing and
  `+(CC)` / `(+CC)` / `+[CC]` / `[+CC]` parens/brackets, and 1–7 digit extensions (`ext.`,
  `extn.`, `x`, `#`, `, ext.`, `;ext=`, `(ext. ...)`, `[ext. ...]`), rejecting
  `+0...` / `(+0)...` / `[+0]...`, non-CC `+(areaCode)` / `(+areaCode)` / `+[areaCode]` /
  `[+areaCode]` or cross-mismatched prefixes, unsplit ASCII/Unicode tilde (`~`, `⁓`, `∼`, `～`,
  `˜`, `〜`, `〰`) line or extension ranges, domestic-only `"NA"`
  international formats, `nationalPrefixTransformRule` area-code fabrications that lengthen
  post-prefix or bare subscriber digits (`adjustedNationalNumber().count > postPrefixDigits.count`
  across `+CC`, `00`/`011` IDD, embedded-CC, and bare local numbers while preserving non-lengthening
  trunk/carrier normalizations), multi-leading-zero truncations (stripping
  unparenthesized/unbracketed dialed IDD exit prefixes, calling codes, and optional territory trunk
  prefixes across both explicit-`+` and non-`+` parses before checking leading national zeros,
  while rejecting IDD-stripped non-`+` parses on parenthesized or square-bracketed leading groups),
  and DTMF/vanity/non-decimal text.
- `ContactListViewModel.getContacts()` ingests batches (`AGENTS.md §3`), queues mid-scan reloads,
  builds `AddressBookCountryProfile`, and resolves `countryCodeItems` (`§9`), `invalidContacts`
  (`§5`), `duplicateGroups` (`§10`), `cardPolishItems` (`§11`), and `incompleteCardItems` (`§12`)
  off-thread—tracking observable `isReevaluating` (`isBusy = isLoading || isReevaluating`) during
  country-triggered `reevaluationTask` passes (synchronously bumping `reevaluationGeneration`,
  cancelling any in-flight `reevaluationTask`, and registering an active fetch session with
  `isLoading = true` across container switches, ignored-suggestion restores, missing-contact detail
  refreshes, detail dismiss, and foreground refreshes so no stale old-container re-evaluation can
  publish and `isBusy` / `awaitPendingEvaluations()` gate immediately without a deferred-`Task`
  window, while seamlessly resuming cached country re-evaluation
  whenever a cancelled scan exits after interrupting an in-flight `reevaluationTask` or deferring a
  mid-scan default/pinned country change, keeping `isBusy` active until published results match
  `defaultCountryRegionCode` and `pinnedCountryRegionCodes`) so UI
  execution/confirmation/undo/export CTAs and
  confirmation-preparation snapshots stay gated while every async save, repair, merge, removal,
  undo, and `.vcf` export entry point awaits in-flight scans and re-evaluations and aborts cleanly
  on `Task` cancellation before reading ViewModel arrays or mutating `CNContactStore`, filtering
  ignored digests (`§13`), preserving selections/overrides/customizations (and mid-scan
  customization resets) across container/region changes, and reloading on appear, `.active`
  `scenePhase`, `.refreshable`, container switch, detail dismiss, and save/undo.
- **Rationale:** Reflects external edits immediately while keeping 6-category resolution off-thread.
- **Files:** `Contact.swift`, `CountryCodeInference.swift`, `DuplicateContactsEngine.swift`,
  `CardHygieneEngine.swift`, `InvalidNumberRepairEngine.swift`.

### 4. Monogram Preview Rows, Bulk Selection, Floating CTA & Same-Card Deduplication on Save

- `.formatNumbers` renders `contactsNeedingFormatting` (`formattedPhoneNumberIfNeeded()`):
  `ContactAvatarView`, name + sanitized label pill (omitting whitespace- or invisible-only custom
  labels across all row views and Merge Editor previews/summaries), `ViewThatFits` proposed +
  strikethrough raw number,
  **default: checked** toggle, or `checkmark.circle.fill` `EmptyStateRowView`
  ("All Numbers Formatted"). `"Format N Numbers"` CTA logs `.formatContacts`, batches per
  `CNContact.identifier` via `ContactStoreService.makeUpdatedContacts(from:)`
  (`CNLabeledValue.settingValue(_:)`), collapses same-card `+` E.164+ext duplicates (keeping richer
  labels), logs `.formatTypeSaved` when `SaveOperationResult.succeededCount > 0`, alerts on
  read-only errors, and records undo (`§13`).
- **Rationale:** Per-card batching prevents sibling overwrites; same-card collapse prevents twin
  E.164 entries across `Format Numbers` and `Country Codes`.
- **Files:** `ContactView.swift`, `SelectionIndicatorView.swift`, `Contact.swift`.

### 5. Invalid Contacts Tile, Inline Smart Repair & In-App Editing

- `Invalid` maps unparseable numbers via `InvalidNumberAnalyzer` → `InvalidNumberItem`
  (`SmartInvalidContactRowView`: amber monogram, diff preview, diagnosis, 1-tap repair + **Edit** +
  **Keep As-Is**; phone repairs require stack-balanced ASCII/fullwidth `()` / `[]` grouping
  delimiters plus high-confidence or strict `+CC`-typed `PhoneNumberKit` parses and collapse
  same-card `+` duplicates matching only repaired entries):
  - **Multi-number** (`/`, `,`, `;`, `\n`, `|`, `•`, `&`, `or`, `and` on sanitized input; 2–5
    numbers, preserving per-segment `, ext.` / `, (ext. ...)` / `, [ext. ...]` and `;ext=`
    extensions while skipping `,,` / `;;` DTMF pauses): **Split into N** updates primary
    `CNLabeledValue` + inserts formatted siblings.
  - **Label annotations** (unparenthesized leading/trailing single- or multi-word phone labels such
    as `Fax`, `Work`, `Home`, `Mobile`, `Apple Watch`, `Company Main`, `Tel:` on complete valid
    numbers): **Use `<International>`** strips the label without translating label letters into
    keypad digits.
  - **Vanity** (`>= 2` leading digits + ITU E.161 letters, including parenthesized or
    square-bracketed numeric country/area prefixes; rejects plain words, phone label annotations,
    parenthetical or square-bracketed letter notes, unbalanced/cross-mismatched brackets, and
    time-range notes): **Use `<International>`**.
  - **Misplaced email** (strips non-joiner invisible format scalars and `mailto:`, rejects `sip:`,
    malformed leading/trailing dots, and ASCII/fullwidth bracket delimiters, and deduplicates
    against existing invisible-cleaned `emailAddresses`):
    **Move to Email** → `emailAddresses`.
  - **Short / service codes** (non-`+` `*`/`#` with 1–8 digits, or 3–6 digits): **Keep Code**
    (`§13`).
  - **Other typos**: `Empty phone number`, `Invalid +0 country prefix`, `Phone number range`,
    `Too short`, `Too long`, `Contains non-phone text`, `Unrecognized number format` + **Edit**
    (`AGENTS.md §3`).
- **Rationale:** Repairs common invalid patterns in one reversible tap without
  `CNContactViewController` round-trips.
- **Files:** `InvalidNumberRepairEngine.swift`, `CountryCodeInference.swift`,
  `CardHygieneSectionViews.swift`, `ContactDetailView.swift`.

### 6. Modernized About Sheet, Privacy Policy & Other Apps

- Top-trailing `ellipsis.rectangle` (**About Clean Dial**) presents `Sheet.about` `Form`: hero
  (`AppIconInApp`, `Clean Dial`, `Util.appVersion()` + `100% On-Device` badges); `About` (**Privacy
  Policy**—mirrored verbatim in `PRIVACY.md` and enforced by `SupportingTypesTests`, covering `§7`,
  `§9`, `§13`, and `AGENTS.md §3` processing/storage/telemetry, Limited Contacts Access, non-note
  scope and `.vcf`/deletion-undo note exclusions, user-chosen `.vcf` destinations, IDFV +
  aggregate-count-only events, bundled `OtherApps` metadata, and user controls; **Rate on the App
  Store** opening `AppLinks.appStoreWriteReview` via `DeveloperAppInfo.writeReviewURL`, marking
  `RatingPromptStore` dismissed, and logging `.tapRateApp(source: "about")`; **Share Clean Dial**
  `ShareLink` via `DeveloperAppsCatalog`; **Bugs or Feature Requests**; **Source Code** via
  `AppLinks`); and `Other Apps from the Developer` (`OtherAppsView`: `Forecash`, `Montage` since
  `ios-shared` `1.1.1`, logging `.tapOtherApp(name: app.appName)`).
- **Rationale:** Scales with Dynamic Type while keeping in-app and web privacy disclosures aligned
  with storage.
- **Files:** `AboutView.swift`, `PrivacyPolicyView.swift`, `PRIVACY.md`, `Util.swift`,
  `Sheet.swift`.

### 7. De-Identified Usage Analytics, Crash Reporting & Privacy Manifest

- `AppDelegate` skips `FirebaseApp.configure()` in `DEBUG` (Release-only telemetry per
  `AGENTS.md §2`–`§3`); `FirebaseAnalyticsLogger` dispatches the 23 `AnalyticsEvent` cases
  (including `AnalyticsEventSelectItem`, invalid-only `.viewInvalidContactDetail`, `.tapRateApp`,
  and `.dismissRatingBanner`).
- `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking = false`,
  `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1` for `CountryCodePreferences`,
  `IgnoredSuggestionsStore`, and `RatingPromptStore`), and unlinked non-tracking
  `ProductInteraction`, `CrashData`, `OtherDiagnosticData`, `DeviceID`, `CoarseLocation`.
- **Rationale:** Measures adoption and crashes without PII or IDFA.
- **Files:** `cleandialApp.swift`, `AnalyticsService.swift`, `Info.plist`, `PrivacyInfo.xcprivacy`,
  `GoogleService-Info.plist`.

### 8. Automated Release Versioning & App Store Connect Submission

- Manual `workflow_dispatch` (`AGENTS.md §2`) accepts `patch` / `minor` / `major` / `resubmit` plus
  optional `whats_new`, `custom_version`, `dry_run`: validates ASC secrets, bumps
  `MARKETING_VERSION`, tags `ios/vX.Y.Z`, creates GitHub Release + ASC version/What's New, awaits
  Xcode Cloud `VALID` build, attaches, and submits (`resubmit` recreates tag/Release and clears
  rejections).
- **Rationale:** Shares one immutable-tag pipeline across Clean Dial, Montage, and ForeCash,
  avoiding `ITMS-90186` / `ITMS-90062` closed-train errors via Xcode Cloud build numbers.
- **Files:** `.github/workflows/release.yml`, `fsareshwala/ios-shared`
  (`.github/actions/ios-release/action.yml`, `.github/actions/ios-release/asc_release.py`),
  `cleandial.xcodeproj/project.xcproj`, `cleandial.xcodeproj/xcshareddata/xcodecloud/manifest.json`.

### 9. Global Country Code Detection, Heuristics & Inline Review

- `Country Codes` (and 0-item `ellipsis.rectangle` menu) pairs **Default Country**
  (`CountryCodePreferences`) + **Active Countries** (auto-detected + pinned ~240 ISO territories;
  swipe-unpin; search by name, ISO, or `+callingCode` including bare `+`).
- Using `§3` parsing, `CountryCodeResolver` evaluates the candidate pool (default + address-book
  `+CC`/postal + pinned + contact hints), `00` / `00X` / `00XX` / `011` IDD prefixes
  (unparenthesized/unbracketed group-aligned territory `internationalPrefix` patterns + post-IDD
  calling-code group alignment + metadata-backed foreign `00...` carrier-IDD groups with ITU `00`
  fallback and grouped/ungrouped or competing out-of-pool mobile overlap review, never treating
  parenthesized or square-bracketed leading `0...` / area-code groups without `+` as dialed IDD
  prefixes),
  and embedded calling codes (including embedded `CC + trunkPrefix + national` forms across
  metadata-backed `"0"`, `"1"`, `"06"`, `"8"`, `"80"`, and carrier trunk prefixes, rejecting
  mid-group area-code splits across post-IDD and embedded-CC digit groups and area-code-less local
  numbers—exempting inputs that strictly validate as complete, unfabricated, internationally
  formattable national numbers in `defaultRegionCode` itself such as nationwide `tollFree`,
  `sharedCost`, `uan`, or `pager` ranges sharing the `.fixedLine` `localOnly` length, while keeping
  `isLocalOnlyLengthMissingAreaCode` active on genuine area-code-less local landlines across
  same-country or non-matching card hints and honoring valid foreign card-hinted candidates without
  letting unhinted third countries piggyback at `.high` confidence), enforces territory ownership,
  deduplicates by E.164, and scores sibling `+CC` phones, postal addresses, Unicode scripts
  (phonetic Furigana/Kana, `JP` in Han hints), non-generic email ccTLDs (strips non-joiner
  invisible format scalars, `.uk` → `GB`, displaying the matched `.uk` TLD in reason tags),
  `libphonenumber` grouping, label alignment, and prefix/org/surname affinity: **Needs Review**
  (unchecked, `< 25`-pt margin, `NeedsReviewCountryCodeRowView`: `<flag> +<CC>` / `Other…` pills)
  vs. **Ready to Add** (checked, unique or `>= 25` margin, `ReadyCountryCodeRowView`: reason tags,
  `<flag> +<CC> ▾` override validating explicit `+` / `(+CC)` / `+(CC)` / `[+CC]` / `+[CC]`
  prefixes without raw-digit fallback and restricting group-aligned `00` / `00CC` / `00X` /
  `00XX` / `011` IDD overrides—including genuine leading-zero international numbers—to territories
  sharing the dialed calling code without mid-group area-code slicing);
  `"Add Country Code to N Numbers"` CTA saves `.international` via
  `ContactStoreService.savePhoneNumberUpdates(_:)` (`.addCountryCodes`).
- **Rationale:** Personal candidate pools avoid 240-territory false collisions while keeping true
  overlaps opt-in.
- **Files:** `CountryCatalog.swift`, `CountryCodeInference.swift`, `CountryCodesSectionView.swift`,
  `CountryPickerSheet.swift`.

### 10. Duplicate Contact Detection, Interactive Merge Customization & Non-Destructive Merging

- `Duplicates` clusters unique `CNContact.identifier`s (including 0-phone cards; honors
  `CNContactFetchRequest.unifyResults = true`, ignores non-phone placeholders/all-zero strings/short
  codes during phone matching, never matches distinct `+CC`s by national digits, preserves emoji,
  symbol, and punctuation-only visible tokens across `foldToken` and `foldPhoneticToken`
  [normalizing `U+FE0E`/`U+FE0F` presentation variation selectors so `"❤"` and `"❤️"` match while
  keeping distinct emoji/symbols/punctuation non-empty across name identity, donor backfill, and
  postal `selectionKey`s], normalizes
  phonetic/Furigana person and organization fingerprints across Hiragana, fullwidth/halfwidth
  Katakana, and non-Kana diacritics on mixed Latin+Kana strings while preserving voiced Kana
  dakuten/handakuten distinctions, buckets and compares
  organization-primary `.organization` cards and `organizationName`-formatted `.person` cards
  lacking structured person or `nickname` fields (including those carrying `previousFamilyName` or
  pure phonetic-only organization names) by their organization/phonetic-organization identity
  even when contact-person `givenName`/`familyName`/`previousFamilyName` fields are populated,
  buckets multi-token unstructured `givenName` or `familyName` full names [including Kana
  middle-dot segments] alongside structured `(givenName, familyName)` cards while isolating
  single-token `given:` and `family:` role buckets, and
  blocks
  `.needsReview` edges from absorbing `.high` clusters) via `DuplicateDetector` (`O(n)` hash
  buckets + two-phase Union-Find): **Ready to Merge** (checked; shared canonical phone+ext/email,
  compatible primary or phonetic-only names—including matching `previousFamilyName`-only `.person`
  cards carrying the same `phoneticOrganizationName` with empty `organizationName`, as well as
  phonetic-only or `.organization`-with-rep
  cards paired with truly nameless
  cards—and no identity or phonetic-reading conflicts) vs. **Needs Review** (unchecked; name-only
  including decomposed multi-word unstructured `givenName`/`familyName` cards and matching
  phonetic-only or `previousFamilyName`+`phoneticOrganizationName` `.person`
  names, ambiguous
  bare digits, main vs. extension, org+person across primary or phonetic-only cards [including
  `.organization` cards with contact-person fields paired with `.person` cards, as well as
  `nickname`-, `middleName`-, `previousFamilyName`-, `namePrefix`-, or `nameSuffix`-only person
  cards paired with
  organization cards], given-only vs.
  surname-only role mismatches, unverified primary-named vs. phonetic-only pairs lacking matching
  phonetic readings on the primary card [including `previousFamilyName`-only cards paired with
  phonetic-only cards], or
  name/phonetic-reading/prefix/nickname/middle/`previousFamilyName`/`Jr.`/`Sr.`-suffix/Gregorian-or-non-Gregorian-birthday
  conflicts—including standalone or partial `middleName`, `previousFamilyName`, `namePrefix`,
  `nameSuffix`, and
  `nickname` conflicts—across calendar, `isLeapMonth`, era, year, month, and day).
- `DuplicateGroupRowView` opens `DuplicateGroupDetailSheet` (`DuplicateMergeCustomization`, `§3`):
  **Make Primary**, **Winning Name** (1:1 `CNContactFormatter` / `Contact.resolvedIdentityName`
  parity across distinct person,
  `previousFamilyName`-only,
  nickname-only, person-typed nickname+org, `.organization`, or phonetic/Furigana-only person and
  organization names—preserving retained core and non-core [`nickname`, `previousFamilyName`,
  `namePrefix`, `nameSuffix`] person fields and Furigana when
  an `.organization` or nickname-less org-only title wins without overwriting a populated
  `nickname`, re-grafting subsumed `phoneticMiddleName` readings when `didSubsumeMiddleName` holds
  on a retained person identity, or grafting conflicting contact-person Furigana/nicknames from
  incompatible
  organization cards [switching `winningPersonNameCard` only when `merged` has no retained primary
  person identity and backfilling `sourceNickname` only when `merged.nickname` is empty and
  `nameSource` has no conflicting contact-person identity], clearing structured/phonetic person
  fields and keeping `contactType = .person` plus company metadata when a nickname-led `.person`
  card wins, populating or backfilling `organizationName` and `phoneticOrganizationName` from the
  winning card first or group donors when a structured-person or `nickname` `.person` **Winning
  Name** overrides an automatic survivor that had suppressed organization backfill, clearing
  conflicting primary structured person/nickname/organization and phonetic
  fields when a `previousFamilyName`-only or
  phonetic-only person or organization card wins, resetting `nickname`/`previousFamilyName` to the
  winning person card before
  compatible-donor backfill, anchoring `winningPersonNameCard` and `winningOrgNameCard` to the
  absorbed primary-person or primary/phonetic `.organization`
  donor when a nameless survivor absorbs an identity (or when a phonetic-only `.person` survivor
  absorbs a verified same-reading primary `.person` donor) and preserving or
  backfilling `phoneticOrganizationName`, compatible phonetic contact-person readings, and
  empty-component phonetic readings across primary and `phoneticOrganizationName`-identified
  `.organization` cards (including those with empty `organizationName` and structured, `nickname`,
  `previousFamilyName`, or pure phonetic contact-person reps—preserving `contactType =
  .organization`, clearing overridden `organizationName`, keeping `phoneticOrganizationName`, and
  backfilling compatible sibling phonetic-rep readings across both **Winning Name** and **Make
  Primary**), single-component `.person`, and `previousFamilyName`-, `nickname`-, and
  affix-only person merges (including `.person` cards that carry `phoneticOrganizationName` with an
  empty `organizationName` across exact-duplicate, nameless-card, survivorship, **Make Primary**,
  and **Winning Name** merges, while clearing orphan pure phonetic-only organization or
  incompatible organization/person `phoneticOrganizationName` values)
  across both survivorship orders and **Winning Name** while clearing overridden phonetic
  survivor fields when **Winning Name** selects a different identity, capturing
  `automaticDisplayName` after default
  phonetic and `contactType`
  reconciliation, and reconciling phonetic/Furigana fields per matching name component from
  person- or organization-compatible donors only—or
  backfilling compatible phonetic-only person/organization donors when the merged card has no
  primary identity, including **Make Primary** on a nameless card—so
  stale or conflicting Furigana attributes never carry across different names),
  **Winning Photo** (source-card-indexed
  labels +
  checkmarks), phone/email/address toggles (canonical invisible-cleaned email and address keys
  across primary switches, saving clean invisible-stripped survivor emails/URLs, keeping `>= 1`
  contact point, and reconciling `DuplicateMergeCustomization` winner IDs and exclusion sets with
  the effective `MergedContactPreview` state across external contact edits, safeguard restores, and
  refreshes),
  and **Reset**. Both `"Merge N Duplicate Groups"` and single-group
  `"Merge These N Cards"` CTAs (disabled during active scans and country re-evaluations) snapshot
  confirmed target IDs and `confirmationSignature`s (deterministically serializing
  `ignoreSignature`, confidence, reason, survivor/absorbed/photo-donor IDs, country-dependent
  `mergedPreview`, and complete field fingerprints across all scalar/phonetic/work attributes,
  Gregorian/non-Gregorian birthdays, dates, phones, emails, 8-subfield postal addresses, URLs,
  social/IM profiles, contact relations, `contactType`, and photo SHA-256 digests on both
  `survivorMutableContact` and every source card without altering country-independent
  `ignoreSignature` digests in `IgnoredSuggestionsStore`) at confirmation-dialog presentation time
  (reconciling or auto-dismissing immediately across selection toggles, bulk select/deselect,
  merge customizations/resets, search filters, account-container switches, background refreshes,
  and country changes if `confirmationSignature` changes, items are unchecked/hidden, or groups
  disappear, without merging mutated or newly arrived
  groups) and run
  `ContactStoreService.mergeDuplicateGroups(_:)`
  (`MergeGroupUndoSnapshot` undo, `§13`): `ContactMerger` updates survivor in-place
  (`settingLabel`/`settingValue`; guards every `CNContact` and `CNMutableContact` property read and
  write—including deferred `CNContactImageDataKey` writes, partial structured/phonetic name-key
  backfills/upgrades, **Winning Name** destination-key availability checks [requiring writability
  for every non-empty structured or phonetic person component on the chosen card plus
  `CNContactTypeKey` or an existing `.organization` type whenever retained or adopted
  person/nickname/phonetic-person fields would shadow an organization or phonetic-only-organization
  override] so partial-key survivors never fall through into lower-priority phonetic branches, drop
  winning name components, write shadowed organization titles, or wipe fetched survivor name fields
  to empty, and `.organization` → `.person` checks—with
  `isKeyAvailable(_:)` across
  `ContactMerger`, `CardPolishEngine`, `InvalidNumberAnalyzer`, and `ContactStoreService` so
  mixed-key or partial-key records never throw `CNPropertyNotFetchedException` while still
  recording `photoDonorIdentifier` for save-time full-resolution re-fetch; scores
  survivorship—including `previousFamilyName` and populated phonetic/Furigana person and
  organization name components so
  `previousFamilyName`-only and phonetic-named cards outscore otherwise equivalent nameless
  cards—and builds titles, source
  summaries/URL
  badges, and merged social/IM/relation/URL/postal/date unions from non-blank, non-invisible-only,
  non-slash-only entries only, treats
  component-empty `birthday`/`nonGregorianBirthday` `DateComponents` as `nil` across survivorship,
  badges, and donor backfill, gates
  person-name attribute backfilling to compatible non-conflicting donors [seeding initial person
  identity from the highest-ranked primary or phonetic-only person-identity card when the primary
  survivor lacks primary person/organization fields—treating `previousFamilyName`-only and
  phonetic-only `.person` survivors, **Make Primary** cards, and `AbsorbedRank1` anchors behind
  truly nameless survivors as genuine person anchors that block organization anchoring and suppress
  `organizationName`/`phoneticOrganizationName` backfill while primary structured person/nickname
  fields remain unpopulated—so lower-ranked conflicting cards in
  3+-card groups never usurp higher-ranked absorbed cards, clearing invisible-only
  survivor name/scalar slots so they never block donor backfill, aligning partial-person
  `previousFamilyName`/`nickname`/affix/middle-name-only initial-or-prefix/employer-`organizationName`
  donor compatibility (expanding non-core initial/prefix `middleName` values and preserving
  `phoneticMiddleName` across expansions),
  phonetic-reading and unverified-orphan-phonetic conflict guards (seeding survivor/anchor
  phonetic person and contact-person readings even when primary person fields are empty—rejecting
  unverified or conflicting primary/phonetic/organization donors while accepting verified
  same-reading primary `.person` donors—and requiring
  matching organization and non-conflicting phonetic-organization identity before organization
  survivors absorb contact-person or company fields), one-sided generational suffix
  guards, single-component prefix/nickname guards, detachable-word-boundary unstructured
  `givenName`/`familyName` decomposition and restructuring (never slicing internal apostrophes,
  hyphens, or non-Kana middle dots such as `"O'Neill"`, `"Jean-Luc"`, or `"Col·legi"`, or treating
  single-segment hyphenated `givenName` values as two detachable given+middle words, while clearing
  subsumed `middleName` and empty-donor `phoneticMiddleName` slots when upgrading/backfilling
  compound `givenName` values like `"Jean-Luc"` or multi-token/hyphenated `familyName` values like
  `"Smith-Jones"` / `"Smith Jones"`), period-delimited initial/surname
  deduplication on dotted single-segment `givenName`/`middleName` values (`"J.R."`, `"J.Ewing"`),
  and
  punctuation-folded dakuten-preserving Kana component matching and middle-dot/cross-script token
  deduplication 1:1 with
  `DuplicateDetector.compareNames`, and requiring prefix/suffix corroboration on compound
  affix-only survivors], preserves notes,
  extensions, vanity/SIP strings, unresolved/area-code-less local landlines alongside foreign `+CC`
  numbers, yearless-birthday/postal enrichment [matching `nil` and `false` `isLeapMonth` and
  missing lunar/imperial eras on `nonGregorianBirthday` enrichment, normalizing `nil`
  `CNContact.dates` calendars to `.gregorian` and undefined Gregorian/ISO8601 eras to CE era `1`
  across vCard round-trips while preserving BCE era `0` and non-Gregorian eras, recognizing official
  ISO 3166-1 / CLDR postal
  territories outside `PhoneNumberKit`, normalizing `"UK"` → `"GB"`, falling back to `country` on
  unrecognized placeholder codes like `"ZZ"`, deduplicating identical partial postal addresses
  while rejecting `subAdministrativeArea` conflicts so preview rows keep unique `selectionKey`s, and
  treating whitespace- or invisible-format-only
  postal subfields as empty during subfield backfill and `isoCountryCode` preview fallback],
  symmetric `.organization` ↔ `.person`
  `contactType` normalization [normalizing nameless survivors to match absorbed
  person or organization identities in 1:1 parity with **Winning Name** while keeping
  phonetic-only `.person` survivors and `AbsorbedRank1` phonetic-only `.person` anchors as
  `.person`, normalizing org-only (including `previousFamilyName`+`organizationName` `.person`
  cards lacking structured person/`nickname` fields) and phonetic-only-organization
  `.person`-typed survivors (and `AbsorbedRank1` anchors behind nameless survivors) to
  `.organization` while anchoring `organizationIdentityAnchorCard` so incompatible `.person` or
  `.organization` donors never erase `phoneticOrganizationName` and backfilled contact-person
  fields never hijack
  the organization title, and preserving `contactType == .organization` on primary and
  phonetic-only `.organization` survivors—including those with contact-person or phonetic
  contact-person fields—across nameless, duplicate, and `.person`-donor merges], distinct field
  unions, and `AGENTS.md §3` lazy full-res photos), atomically
  deletes absorbed cards in one `CNSaveRequest`, and best-effort preserves `CNGroup` memberships.
- **Rationale:** Linear-time transitive clustering protects shared landlines and homonyms while
  giving field-level merge control without restricted notes entitlements.
- **Files:** `DuplicateContactsEngine.swift`, `DuplicatesSectionView.swift`.

### 11. Card Polish (Same-Card Duplicates, Smart Label Upgrades & Name/Email Hygiene)

- `Card Polish` runs `CardPolishEngine` (`CardPolishRowView`), saving via `"Polish N Contacts"` CTA
  → `ContactStoreService.saveModifiedContacts(_:)` (`.polishCards`):
  - **Same-card duplicates & blank slots:** Collapses identical unambiguous E.164+ext phones
    (preferring `+` international strings + richer labels, skipping blank or directional-mark-only
    phone/email/name slots during label upgrades, count summaries, and shared cleaned
    `CNContactFormatter(.fullName)` + `previousFamilyName`/phonetic/`departmentName`/`jobTitle`
    fallback row titles across `CardPolishEngine`, `IncompleteCardsEngine`, `ContactMerger`,
    `InvalidNumberAnalyzer`, and `Contact`—formatting `.organization` cards as `.person` when
    cleaned `organizationName` is empty so structured person names or nicknames still render and
    preserving Unicode script cues across all identity fields) and case-insensitive duplicate,
    blank/whitespace/invisible-format-only,
    whitespace- or internal/edge invisible-bidi-polluted, or `ALL CAPS` emails (preserving
    `U+200C`/`U+200D` joiners while tracking blank email removal
    separately from duplicate collapsing with singular/plural count summaries).
  - **Phone & email labels:** Normalizes raw vCard/CardDAV tokens (including non-canonical
    `"IPHONE"` / `"iphone"`, `"APPLE WATCH"`, and `"OTHER"` / `"other"` → `CNLabel` constants while
    preserving canonical `CNLabelPhoneNumberiPhone` / `CNLabelPhoneNumberAppleWatch` as rich native
    labels), upgrades blank/`other`/`"OTHER"` labels on unambiguous `.mobile` / `.pager` ranges
    (including typed `+` parses, or `.fixedLine`/`.tollFree` → `main` on `.organization` cards;
    never NANP `.fixedLineOrMobile`), and clears whitespace- or invisible-format-only custom
    phone/email labels (or trims edge whitespace and non-joiner invisible format scalars from custom
    labels).
  - **Name/org hygiene:** Trims whitespace and strips non-joiner invisible directional/zero-width
    format scalars while preserving internal `U+200C`/`U+200D` joiners (clearing whitespace- or
    invisible-only name/company fields cleanly);
    title-cases `ALL CAPS` (normalizing 2-letter
    words/particles across whole-name or per-field all-caps strings while keeping standalone
    initials + dotted/undotted `preservedUppercaseShortTokens` `*J`/suffix/credential/org/title
    acronyms including `"IBM"` and org-matching titles) and
    `all lowercase` (keeping `lowercaseNobiliaryParticles` including middle particles, title-cased
    `compoundSurnamePrefixes` such as `Mac` and `St.`/`St`, `Mc` surnames >= 4 letters,
    hyphenated/apostrophe tokens, possessive `'s`, and dotted credentials like `Ph.D.`/`M.D.`);
    splits single-field `givenName` person names
    when `middleName`/`familyName` are empty (2-word `Ready to Polish` checked; 3-word
    `Needs Review` unchecked, grouping nobiliary/compound surname prefixes into `familyName`; skips
    CJK/Kana/Bopomofo/Hangul family-first scripts, dotted/undotted org designators such as
    `L.L.C.`/`P.L.L.C.`/`L.L.P.`/`P.C.`, matching `organizationName`, honorific prefixes, and
    space- or comma-separated credentials/suffixes such as `M.D.`/`Ph.D.`/`D.D.S.` without
    collapsing hyphenated surnames).
- **Rationale:** Cleans intra-card sync clutter without churning CamelCase emails, NANP labels, or
  initials.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`.

### 12. Empty, Ghost & Incomplete Contact Cleanup

- `Incomplete` runs `IncompleteCardsEngine` (`IncompleteCardRowView`), snapshotting confirmed target
  IDs/signatures on `"Remove N Contacts"` CTA via `.confirmationDialog` (disclosing iOS note limits,
  reconciling or auto-dismissing immediately across selection toggles, bulk select/deselect, search
  filters, account-container switches, and background refreshes, and never deleting newly arrived
  auto-checked cards) →
  `ContactStoreService.deleteContacts(_:)` (`DeletedContactUndoSnapshot` undo `§13`,
  `.removeIncompleteCards`):
  - **Empty Ghost Cards (`Ready`, checked):** Zero non-blank name/org (including phonetic/Furigana,
    prefix/suffix, nickname, department/job title), contact points (phones/emails/postal/non-slash
    URLs or social/IM handles/URLs/IDs after stripping invisible format scalars), or rich metadata
    (birthday/date/non-blank relation/photo).
  - **Needs Review (unchecked, inline Edit Contact):** **Missing Name** (contact points without
    name/org, building a deterministic per-field `stateSignature` across all non-empty phones,
    emails, 8-subfield postal addresses, URLs, social/IM profiles, Gregorian/non-Gregorian
    birthdays, dates, contact relations, labels, `contactType`, and photo availability/SHA-256
    digests so external edits reset saved deletion checks, prune pending batch-removal
    confirmations, and un-hide ignored cards) and **No Phone or Email** (name/org—including
    `previousFamilyName`, phonetic/Furigana person or org names, `departmentName`, `jobTitle`, and
    standalone affixes, each with a distinct per-field `stateSignature`—without non-blank
    phones/emails/addresses/URLs/social/IM or those rich metadata fields).
- **Rationale:** Removes blank sync ghosts while protecting birthday cards and requiring opt-in on
  partial cards.
- **Files:** `CardHygieneEngine.swift`, `CardHygieneSectionViews.swift`.

### 13. Dismissed Suggestions (SHA-256), Session Undo, `.vcf` Backup & Account Filter

- **Swipe-to-Ignore:** All 6 categories idempotently store 64-hex-char `CryptoKit.SHA256` digests
  (`"cleandial.ignore.v1|category|id|sig"`, deduplicating `activeIgnoredItems` and telemetry across
  repeated invocations while clearing active rows and selection state) in `IgnoredSuggestionsStore`,
  excluded from `AddressBookHealth` (`100%` reachable) and restorable via `IgnoredItemsSheet`
  (toolbar menu or `"N ignored • Manage"` footer).
- **Session Undo (`UndoJournal`):** Succeeded actions push `<= 20` in-memory `CleanupUndoEntry`
  items (`ContactUndoOperation`: `.restoreModifiedContacts`; `.recreateDeletedContacts` via
  per-constituent `CNMutableContact` copies from one ID-only constituent scan + targeted photo fetch
  into original containers/groups; `.revertDuplicateMerges` attempting atomic per-group revert with
  per-contact container-fallback recreation before reverting survivor fields/photo and stripping
  newly donated `CNGroup` memberships—immediately remapping recreated or already-existing
  `activeContactIdentifier`s, unified `sourceTargetIdentifier`s, and target IDs across both atomic
  and fallback paths on retained and queued entries, pruning completed items on partial undo
  failures so retries never duplicate recreated cards or re-run finished groups, popping
  already-existing recreated or externally deleted targets so satisfied entries never wedge older
  LIFO undo items, and scoping pushes to non-empty succeeded IDs), surfaced via top-leading
  **Undo**, banner, and `UndoHistorySheet` (runs post-dismiss so alerts present cleanly).
- **`.vcf` Backup:** Toolbar **Export Contacts Backup (.vcf)** (enabled post-initial load) runs
  `VCardBackupExporter.makeVCardData(from:chunkSize: 50)` off-thread (`AGENTS.md §3`) into
  `.fileExporter` (`VCardBackupDocument`, `UTType.vCard`).
- **Account (`CNContainer`) Filter:** `ContactStoreService.fetchContainers()` lists containers
  (`iCloud`, `CardDAV`, `Exchange`, `On My Device`) with non-unified counts (`AGENTS.md §3`) for
  `AccountFilterBar` and the toolbar menu, queuing mid-scan switches and falling back to
  **All Accounts** if a selected container disappears.
- **Rationale:** Eliminates bulk-edit risk with instant undo and `.vcf` exports while keeping zero
  contact PII at rest.
- **Files:** `IgnoredSuggestionsStore.swift`, `UndoAndBackupService.swift`,
  `DashboardHeaderView.swift`.
