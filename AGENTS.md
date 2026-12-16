# Clean Dial — Agent & Architecture Guide

## 1. Product Vision & User Intent

**Clean Dial** (`cleandial`) is a privacy-first, open-source iOS Contacts cleanup utility (inspired
by Android's Twitch 2). Its on-device Contacts Health Hub formats numbers (**International** and
**e.164**), infers missing country codes, merges duplicates losslessly, and repairs unparseable
("invalid") numbers with before/after previews and selective checkboxes.

## 2. Project Identifiers, Targets & Dependencies

- **App & Project:** Clean Dial; Xcode project/scheme `cleandial` (`cleandial.xcodeproj/project.xcproj`,
  folder-synced `cleandial/`, `cleandialTests/`, `cleandialUITests/`).
- **App Target:** `cleandial` (`com.fsareshwala.contactformatter`, iOS 17.6+, iPhone & iPad).
- **Test Targets:** `cleandialTests` (`com.fsareshwala.contactformatterTests`, Swift Testing via
  `import Testing`) and `cleandialUITests` (`com.fsareshwala.contactformatterUITests`,
  XCTest/XCUIAutomation). Run tests on an iOS Simulator (no device signing team configured).
- **Swift Packages:** `PhoneNumberKit` (`PhoneNumberKit-Static`: `PhoneNumberUtility`,
  `PhoneNumberFormat`, `PhoneNumber`), `firebase-ios-sdk` (`FirebaseAnalyticsWithoutAdIdSupport`,
  `FirebaseCrashlytics`; imports `FirebaseCore`, `FirebaseAnalytics`), and `ios-shared`
  (`OtherApps`: `OtherAppsView`, `DeveloperAppsCatalog`).
- **CI/CD:** `.github/workflows/release.yml` →
  `fsareshwala/ios-shared/.github/actions/ios-release@master` (secrets: `ASC_ISSUER_ID`,
  `ASC_KEY_ID`, `ASC_PRIVATE_KEY`; see `docs/FEATURES.md §8`).

## 3. Core Architectural Invariants

- **Strict On-Device Privacy:** Process and save contacts strictly on-device via
  `Contacts.framework`; never transmit or log contact PII (names, numbers, emails, addresses,
  labels). Keep both `Analytics` and `Crashlytics` disabled under `#if DEBUG` in
  `cleandial/cleandialApp.swift` and `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED = false`
  in `cleandial/Info.plist`.
- **Required & Restricted `Contacts` Keys:** `ContactStoreService.fetchContactRecords()` and
  `ContactStoreService.fetchContacts()` MUST fetch `CNContactTypeKey`, `CNContactPhoneNumbersKey`,
  and `CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`, while deferring
  `CNContactViewController.descriptorForRequiredKeys()` to `fetchContactForDetailView(from:)` and
  full-res `CNContactImageDataKey` to `mergeDuplicateGroups(_:)` (avoids bulk full-image OOM and
  `CNPropertyNotFetchedException`). Never fetch `CNContactNoteKey` (restricted entitlement).
- **Streaming Enumeration & Re-entrancy Guard:** `ContactStoreService.fetchContactRecords()` /
  `fetchContacts()` stream via `AsyncStream<StreamedContactRecord>` / `AsyncStream<Contact>` on a
  cancellation-aware detached `.userInitiated` task; `ContactListViewModel` ingests in 50-item
  batches with coalesced reloads (`isFetchingContacts`). Never use a monolithic fetch or drop reload
  coalescing.
- **Shared `PhoneNumberUtility` & Precomputed `Contact`:** `Contact` is a `struct` per
  `(CNContact, CNLabeledValue<CNPhoneNumber>)` pair with deterministic `id`
  (`"\(deviceContact.identifier):\(devicePhoneNumber.identifier)"`). Reuse
  `Contact.sharedPhoneNumberUtility` (thread-safe `RegexManager`; never instantiate
  `PhoneNumberUtility()` per row) and precompute display name, label, monogram metadata,
  `hasExplicitCountryCode`, and `International` / `e.164` strings once in `Contact.init` off the
  main thread (preserving extensions via `International`).
- **Testable Service Boundaries:** Isolate `CNContactStore` behind `ContactStoreProviding`
  (`ContactStoreService`, pure `ContactStoreService.makeUpdatedContact(from:replacing:with:)` /
  `makeUpdatedContacts(from:toFormat:)`) and analytics behind typed `AnalyticsEvent` +
  `AnalyticsLogging` (`FirebaseAnalyticsLogger.shared`; no raw `Analytics.logEvent` in views). Cover
  changes in `cleandialTests/cleandialTests.swift` via protocol mocks.

## 4. Feature Provenance & Living Documentation Rule (MANDATORY)

Feature specs, rationale, and file maps live in `docs/FEATURES.md`.

- **Before changing behavior or adding features:** Read `docs/FEATURES.md` for constraints/defaults.
- **After modifying user-facing behavior:** Update `docs/FEATURES.md` in the same task/commit with
  changes, rationale, and files touched.

## 5. Coding Style Guide (MANDATORY)

Follow `docs/CODING_STYLE.md` for all production and test Swift files:

- **Explicit `return` on `Bool`:** Required for boolean functions, methods, and computed properties.
- **No `!` on boolean returns:** Use multi-line `if` / `else` returning `true` / `false`.
- **No single-line `if` or `guard`:** Put bodies and closing `}` on separate lines.
- **Blank line after control blocks:** Leave one blank line after closing `}` of `if`, `guard`,
  `for`, `while`, `repeat`/`while`, `switch`, `do`/`catch`, `defer`, and `#if`/`#endif` unless
  followed by `}`, `else`, `catch`, or `case`.
- **No ternary operator (`? :`):** Use explicit `if` / `else`.
