# Clean Dial — Agent & Architecture Guide

## 1. Product Vision & User Intent

**Clean Dial** (`cleandial`) is a privacy-first, open-source iOS utility (inspired by Android's
Twitch 2) for batch-formatting iOS Contacts into **International**, **National**, or **e.164**
entirely on-device via an extensible Contacts Health Hub with before/after previews, selective
checkboxes, and in-app repair for unparseable ("invalid") numbers.

## 2. Project Identifiers, Targets & Dependencies

- **App & Project:** Clean Dial; Xcode project/scheme `cleandial` (`cleandial.xcodeproj/project.xcproj`,
  folder-synced `cleandial/`, `cleandialTests/`, `cleandialUITests/`).
- **App Target:** `cleandial` (`com.fsareshwala.contactformatter`, iOS 17.6+, iPhone & iPad).
- **Test Targets:** `cleandialTests` (`com.fsareshwala.contactformatterTests`, Swift Testing via
  `import Testing`) and `cleandialUITests` (`com.fsareshwala.contactformatterUITests`,
  XCTest/XCUIAutomation). Always run tests on an iOS Simulator (no device signing team configured).
- **Swift Packages:** `PhoneNumberKit` (`PhoneNumberKit-Static`: `PhoneNumberUtility`,
  `PhoneNumberFormat`, `PhoneNumber`), `firebase-ios-sdk` (`FirebaseAnalyticsWithoutAdIdSupport`,
  `FirebaseCrashlytics`; imports `FirebaseCore`, `FirebaseAnalytics`), and `ios-shared`
  (`OtherApps`: `OtherAppsView`, `DeveloperAppsCatalog`).
- **CI/CD:** `.github/workflows/release.yml` delegates to
  `fsareshwala/ios-shared/.github/actions/ios-release@master` (needs `ASC_ISSUER_ID`, `ASC_KEY_ID`,
  `ASC_PRIVATE_KEY` GitHub Secrets; flow in `docs/FEATURES.md §8`).

## 3. Core Architectural Invariants

- **Strict On-Device Privacy:** Read, parse, format, and save contacts exclusively on-device via
  `Contacts.framework`. Never upload, persist externally, or attach contact data (names, numbers,
  labels) to analytics or crash logs. Keep analytics disabled under `#if DEBUG` in
  `cleandial/cleandialApp.swift` and `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED = false`
  in `cleandial/Info.plist`.
- **Required `Contacts` Key Descriptors:** `ContactStoreService.fetchContacts()` MUST always fetch
  `CNContactTypeKey`, `CNContactPhoneNumbersKey`,
  `CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`, and
  `CNContactViewController.descriptorForRequiredKeys()`—manual lists caused
  `CNPropertyNotFetchedException` crashes when formatting or opening `ContactDetailView`.
- **Streaming Enumeration & Re-entrancy Guard:** `ContactStoreService.fetchContacts()` streams via
  `AsyncStream<Contact>` on a detached `.userInitiated` task; `ContactListViewModel` ingests in
  batches of 50 guarded by `isFetchingContacts`. Never replace with a monolithic fetch (stalled on
  large address books) or drop the guard (overlapping `init`, `scenePhase`, and `.refreshable` calls
  duplicated rows).
- **Shared `PhoneNumberUtility` & Precomputed Value-Type `Contact`:** `Contact` is a `struct` per
  `(CNContact, CNLabeledValue<CNPhoneNumber>)` pair so multi-number contacts toggle independently.
  Always reuse `Contact.sharedPhoneNumberUtility` (thread-safe `RegexManager`; never allocate
  `PhoneNumberUtility()` per contact) and precompute display name, label, monogram metadata, and all
  3 formatted strings once in `Contact.init` off the main thread for fast scrolling and format
  switching.
- **Testable Service Boundaries:** Keep `CNContactStore` behind `ContactStoreProviding`
  (`ContactStoreService`, pure `ContactStoreService.makeUpdatedContact(from:replacing:with:)`) and
  analytics behind typed `AnalyticsEvent` + `AnalyticsLogging` (`FirebaseAnalyticsLogger.shared`, no
  raw `Analytics.logEvent` in views). Add/update Swift Testing tests in
  `cleandialTests/cleandialTests.swift` using mocks for both protocols.

## 4. Feature Provenance & Living Documentation Rule (MANDATORY)

Feature behavior, rationale, and file maps live in `docs/FEATURES.md`.

- **Before changing behavior or adding features:** Read `docs/FEATURES.md` for existing constraints
  and defaults.
- **After modifying any user-facing feature:** Update `docs/FEATURES.md` in the same task/commit
  with what changed, provenance/rationale, and files touched.

## 5. Coding Style Guide (MANDATORY)

Read and follow `docs/CODING_STYLE.md` for all Swift edits (production and tests)—especially:

- **Explicit `return` on `Bool`:** Never omit `return` for boolean functions, methods, or computed
  properties.
- **No `!` on boolean returns:** Use multi-line `if` / `else` returning `true` / `false`.
- **No single-line `if` or `guard`:** Put bodies and closing `}` on separate lines.
- **Blank line after control blocks:** Leave one blank line after closing `}` of `if`, `guard`,
  `for`, `while`, `repeat`/`while`, `switch`, `do`/`catch`, `defer`, and `#if`/`#endif` unless
  followed by `}`, `else`, `catch`, or `case`.
- **No ternary operator (`? :`):** Prefer explicit `if` / `else`.
