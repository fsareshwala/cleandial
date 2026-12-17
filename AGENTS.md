# Clean Dial — Agent & Architecture Guide

## 1. Product Vision & User Intent

**Clean Dial** (`cleandial`) is a privacy-first, open-source iOS Contacts Health Hub (inspired by
Android's Twitch 2) that formats numbers to `International` standard, infers missing country codes,
merges duplicates losslessly, repairs invalid numbers inline, polishes card fields/labels/casing,
and cleans ghost/incomplete cards with reversible session undo, `.vcf` backups, previews, and
selective checkboxes.

## 2. Project Identifiers, Targets & Dependencies

- **Project & App Target:** Xcode project/scheme/target `cleandial`
  (`cleandial.xcodeproj/project.xcproj`; folder-synced `cleandial/`, `cleandialTests/`,
  `cleandialUITests/`; `com.fsareshwala.contactformatter`, iOS 17.6+, iPhone & iPad).
- **Test Targets:** `cleandialTests` (`com.fsareshwala.contactformatterTests`, Swift Testing via
  `import Testing`) and `cleandialUITests` (`com.fsareshwala.contactformatterUITests`,
  XCTest/XCUIAutomation); run on iOS Simulator (no device signing team).
- **Packages:** `PhoneNumberKit` (`PhoneNumberKit-Static`: `PhoneNumberUtility`,
  `PhoneNumberFormat`, `PhoneNumber`), `firebase-ios-sdk` (`FirebaseAnalyticsWithoutAdIdSupport`,
  `FirebaseCrashlytics`; imports `FirebaseCore`, `FirebaseAnalytics`), `ios-shared` (`OtherApps`:
  `OtherAppsView`, `DeveloperAppsCatalog`).
- **CI/CD:** `.github/workflows/release.yml` →
  `fsareshwala/ios-shared/.github/actions/ios-release@master` (`ASC_ISSUER_ID`, `ASC_KEY_ID`,
  `ASC_PRIVATE_KEY`; `docs/FEATURES.md §8`).

## 3. Core Architectural Invariants

- **Strict On-Device Privacy:** Process/save contacts strictly on-device via `Contacts.framework`;
  never transmit or log contact PII (names, numbers, emails, addresses, labels), keep undo
  snapshots strictly in memory, and persist dismissed suggestions only as non-reversible SHA-256
  digests (`CryptoKit`). Keep `Analytics` and `Crashlytics` disabled under `#if DEBUG` in
  `cleandial/cleandialApp.swift` and
  `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED = false` in `cleandial/Info.plist`.
- **Required & Restricted `Contacts` Keys:** `ContactStoreService.fetchContactRecords()` and
  `ContactStoreService.fetchContacts()` MUST fetch `CNContactTypeKey`, `CNContactPhoneNumbersKey`,
  and `CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`, deferring
  `CNContactViewController.descriptorForRequiredKeys()` to `fetchContactForDetailView(from:)`,
  full-res `CNContactImageDataKey` to `mergeDuplicateGroups(_:)` / `captureDeletedSnapshots(for:)`,
  and serializing `.vcf` backups via freshly initialized `CNMutableContact` chunks (avoids bulk
  image OOM and `CNPropertyNotFetchedException`). Never fetch restricted `CNContactNoteKey`.
- **Streaming & Re-entrancy Guard:** `fetchContactRecords()` / `fetchContacts()` stream
  `AsyncStream<StreamedContactRecord>` / `AsyncStream<Contact>` on a cancellation-aware detached
  `.userInitiated` task; `ContactListViewModel` ingests 50-item batches with coalesced reloads
  (`isFetchingContacts`). Never use monolithic fetches or drop reload coalescing.
- **Shared `PhoneNumberUtility` & Precomputed `Contact`:** `Contact` (`struct` per
  `(CNContact, CNLabeledValue<CNPhoneNumber>)`, deterministic `id`
  `"\(deviceContact.identifier):\(devicePhoneNumber.identifier)"`) reuses thread-safe
  `Contact.sharedPhoneNumberUtility` (`RegexManager`; never instantiate `PhoneNumberUtility()` per
  row) and precomputes display name, label, monogram, `hasExplicitCountryCode`, and
  extension-preserving `International` output once in `Contact.init` off the main thread.
- **Testable Service Boundaries:** Isolate `CNContactStore` behind `ContactStoreProviding`
  (`ContactStoreService`, pure `ContactStoreService.makeUpdatedContact(from:replacing:with:)` /
  `makeUpdatedContacts(from:)`) and analytics behind typed `AnalyticsEvent` + `AnalyticsLogging`
  (`FirebaseAnalyticsLogger.shared`; no raw `Analytics.logEvent` in views), tested via mocks in
  `cleandialTests/cleandialTests.swift` and `cleandialTests/CleanupEnhancementsTests.swift`.

## 4. Feature Provenance & Living Documentation Rule (MANDATORY)

Read `docs/FEATURES.md` for constraints/defaults before changing behavior or adding features;
update it in the same task/commit with changes, rationale, and touched files after user-facing
edits.

## 5. Coding Style Guide (MANDATORY)

Follow `docs/CODING_STYLE.md` across production and test Swift:

- **Explicit `Bool` `return`:** Required in boolean functions, methods, and computed properties.
- **No `!` on `Bool` returns:** Use multi-line `if` / `else` returning `true` / `false`.
- **No single-line `if` / `guard`:** Place bodies and closing `}` on separate lines.
- **Blank line after control blocks:** Required after closing `}` of `if`, `guard`, `for`, `while`,
  `repeat`/`while`, `switch`, `do`/`catch`, `defer`, and `#if`/`#endif`, except before `}`, `else`,
  `catch`, or `case`.
- **No ternary (`? :`):** Use multi-line `if` / `else`.
