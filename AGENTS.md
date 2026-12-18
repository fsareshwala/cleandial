# Clean Dial — Agent & Architecture Guide

## 1. Product Vision & User Intent

**Clean Dial** (`cleandial`): privacy-first, open-source iOS Contacts Health Hub (inspired by
Android's Twitch 2) for `International` formatting, country-code inference, lossless duplicate
merging, inline invalid-number repair, card polishing, and ghost/incomplete cleanup with previews,
checkboxes, session undo, and `.vcf` backups.

## 2. Project Identifiers, Targets & Dependencies

- **App & Tests:** Xcode project/scheme/target `cleandial` (`cleandial.xcodeproj/project.xcproj`;
  folder-synced `cleandial/`, `cleandialTests/`, `cleandialUITests/`;
  `com.fsareshwala.contactformatter`, iOS 17.6+, iPhone & iPad); `cleandialTests`
  (`com.fsareshwala.contactformatterTests`, Swift Testing via `import Testing`) and
  `cleandialUITests` (`com.fsareshwala.contactformatterUITests`, XCTest/XCUIAutomation) on iOS
  Simulator (unsigned).
- **Packages & CI:** `PhoneNumberKit` (`PhoneNumberKit-Static`: `PhoneNumberUtility`,
  `PhoneNumberFormat`, `PhoneNumber`), `firebase-ios-sdk` (`FirebaseAnalyticsWithoutAdIdSupport`,
  `FirebaseCrashlytics`; `FirebaseCore`, `FirebaseAnalytics`), `ios-shared` (`OtherApps`:
  `OtherAppsView`, `DeveloperAppsCatalog`); `.github/workflows/release.yml` →
  `fsareshwala/ios-shared/.github/actions/ios-release@master` (`ASC_ISSUER_ID`, `ASC_KEY_ID`,
  `ASC_PRIVATE_KEY`; `docs/FEATURES.md §8`).

## 3. Core Architectural Invariants

- **On-Device Privacy:** Process/save strictly on-device (`Contacts.framework`); never transmit/log
  contact PII, keep undo snapshots in memory only, and store dismissed suggestions only as
  `CryptoKit` SHA-256 digests. Disable `Analytics`/`Crashlytics` under `#if DEBUG`
  (`cleandial/cleandialApp.swift`) and keep
  `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED = false` (`cleandial/Info.plist`).
- **Contacts Keys & Isolation:** `ContactStoreService.fetchContactRecords()` /
  `ContactStoreService.fetchContacts()` MUST fetch `CNContactTypeKey`, `CNContactPhoneNumbersKey`,
  and `CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`, deferring
  `CNContactViewController.descriptorForRequiredKeys()` to `fetchContactForDetailView(from:)`,
  full-res `CNContactImageDataKey` to `mergeDuplicateGroups(_:)` / `captureDeletedSnapshots(for:)` /
  `fetchFullResolutionImageData(for:)`, and chunking `.vcf` exports via fresh `CNMutableContact`
  copies (avoiding bulk image OOM and `CNPropertyNotFetchedException`). Never fetch restricted
  `CNContactNoteKey`; set `unifyResults = false` on container-scoped fetches/counts.
- **Streaming & Precomputation:** Stream `AsyncStream<StreamedContactRecord>` /
  `AsyncStream<Contact>` on a cancellation-aware detached `.userInitiated` task
  (`ContactListViewModel` 50-item batches coalesced via `isFetchingContacts`; no monolithic
  fetches). `Contact` (`struct` per `(CNContact, CNLabeledValue<CNPhoneNumber>)`, `id`
  `"\(deviceContact.identifier):\(devicePhoneNumber.identifier)"`) reuses thread-safe
  `Contact.sharedPhoneNumberUtility` (`RegexManager`; never instantiate `PhoneNumberUtility()` per
  row) and precomputes name, label, monogram, `hasExplicitCountryCode`, and extension-preserving
  `International` output in `Contact.init` off-thread.
- **Service Boundaries:** Isolate `CNContactStore` behind `ContactStoreProviding`
  (`ContactStoreService`, pure `ContactStoreService.makeUpdatedContact(from:replacing:with:)` /
  `makeUpdatedContacts(from:)`) and analytics behind typed `AnalyticsEvent` + `AnalyticsLogging`
  (`FirebaseAnalyticsLogger.shared`; no raw `Analytics.logEvent` in views), mocked in
  `cleandialTests/cleandialTests.swift` and `cleandialTests/CleanupEnhancementsTests.swift`.

## 4. Feature Provenance & Living Documentation Rule (MANDATORY)

Read `docs/FEATURES.md` before changing behavior or adding features; update it in the same
task/commit with changes, rationale, and touched files.

## 5. Coding Style Guide (MANDATORY)

Follow `docs/CODING_STYLE.md` across production and test Swift: explicit `Bool` `return` in
functions/methods/computed properties; no `!` on `Bool` returns (use multi-line `if`/`else`
returning `true`/`false`); no single-line `if`/`guard`; blank line after closing `}` of `if`,
`guard`, `for`, `while`, `repeat`/`while`, `switch`, `do`/`catch`, `defer`, and `#if`/`#endif`
(except before `}`, `else`, `catch`, `case`); no ternary (`? :`).
