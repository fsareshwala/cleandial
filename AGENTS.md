# Clean Dial — Agent & Architecture Guide

## 1. Product Vision & User Intent

**Clean Dial** (`cleandial`): privacy-first, open-source iOS Contacts Health Hub (Android Twitch
2-inspired) for `International` formatting, country-code inference, lossless duplicate merging,
inline invalid-number repair, card polishing, and ghost/incomplete cleanup with previews,
checkboxes, session undo, and `.vcf` backups.

## 2. Project Identifiers, Targets & Dependencies

- **App & Tests:** Project/scheme/target `cleandial` (`cleandial.xcodeproj/project.xcproj`,
  folder-synced `cleandial/`, `com.fsareshwala.contactformatter`, iOS 17.6+, iPhone/iPad); unsigned
  Simulator targets `cleandialTests` (`cleandialTests/`, `com.fsareshwala.contactformatterTests`,
  `import Testing`) and `cleandialUITests` (`cleandialUITests/`,
  `com.fsareshwala.contactformatterUITests`, XCTest/XCUIAutomation).
- **Packages & CI:** `PhoneNumberKit` (`PhoneNumberKit-Static`: `PhoneNumberUtility`,
  `PhoneNumberFormat`, `PhoneNumber`), `firebase-ios-sdk` (`FirebaseAnalyticsWithoutAdIdSupport`,
  `FirebaseCrashlytics`; `FirebaseCore`, `FirebaseAnalytics`), `ios-shared` `1.2.1+` (`AppRating`:
  `RatingPromptCardView`, `RatingPromptStore`; `OtherApps`: `OtherAppsView`,
  `DeveloperAppsCatalog`, `DeveloperAppInfo`); `.github/workflows/release.yml` →
  `fsareshwala/ios-shared/.github/actions/ios-release@master` (`ASC_ISSUER_ID`, `ASC_KEY_ID`,
  `ASC_PRIVATE_KEY`; `docs/FEATURES.md §8`).

## 3. Core Architectural Invariants

- **On-Device Privacy:** Process/save strictly on-device (`Contacts.framework`); never transmit/log
  PII; keep undo in memory and persist only ISO country prefs, rating-banner milestone/dismissal
  state, and dismissed `CryptoKit` SHA-256 digests in `UserDefaults`. Default
  `FIREBASE_ANALYTICS_COLLECTION_ENABLED`, `FirebaseCrashlyticsCollectionEnabled`, and
  `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED` to `false` (`cleandial/Info.plist`);
  after `FirebaseApp.configure()`, disable `Analytics`/`Crashlytics` under `#if DEBUG` and enable
  only in `#else` Release (`cleandial/cleandialApp.swift`).
- **Contacts Keys & Isolation:** `ContactStoreService.fetchContactRecords()` /
  `ContactStoreService.fetchContacts()` MUST fetch `CNContactTypeKey`, `CNContactPhoneNumbersKey`,
  and `CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`, deferring
  `CNContactViewController.descriptorForRequiredKeys()` to `fetchContactForDetailView(from:)` and
  full-res `CNContactImageDataKey` to `mergeDuplicateGroups(_:)` / `captureDeletedSnapshots(for:)` /
  `fetchFullResolutionImageData(for:)`. Guard every `CNContact`/`CNMutableContact` property read
  and write with `isKeyAvailable(_:)` so partial-key contacts never throw
  `CNPropertyNotFetchedException`. Chunk `.vcf` exports via fresh `CNMutableContact` copies (avoids
  image OOM). Never fetch restricted `CNContactNoteKey`; set `unifyResults = false` on
  container-scoped fetches/counts and exact constituent lookups.
- **Streaming & Precomputation:** Stream `AsyncStream<StreamedContactRecord>` /
  `AsyncStream<Contact>` via detached cancellation-aware `.userInitiated` tasks
  (`ContactListViewModel` 50-item batches, `isFetchingContacts`-coalesced; no monolithic fetches).
  `Contact` (`struct` per `(CNContact, CNLabeledValue<CNPhoneNumber>)`, `id`
  `"\(deviceContact.identifier):\(devicePhoneNumber.identifier)"`) reuses thread-safe
  `Contact.sharedPhoneNumberUtility` (`RegexManager`; never instantiate `PhoneNumberUtility()` per
  row), precomputing name, label, monogram, `hasExplicitCountryCode`, and extension-preserving
  `International` output in `Contact.init` off-thread.
- **Service Boundaries:** Isolate `CNContactStore` behind `ContactStoreProviding`
  (`ContactStoreService`, pure `ContactStoreService.makeUpdatedContact(from:replacing:with:)` /
  `makeUpdatedContacts(from:)`) and analytics behind typed `AnalyticsEvent` + `AnalyticsLogging`
  (`FirebaseAnalyticsLogger.shared`; no raw `Analytics.logEvent` in views), mocked in
  `cleandialTests/cleandialTests.swift` and `cleandialTests/CleanupEnhancementsTests.swift`.

## 4. Feature Provenance & Living Documentation Rule (MANDATORY)

Read `docs/FEATURES.md` before behavioral/feature changes; update it in the same task/commit with
changes, rationale, and files.

## 5. Coding Style Guide (MANDATORY)

Follow `docs/CODING_STYLE.md` across production and test Swift: explicit `Bool` `return` in
functions/methods/computed properties; no `!` on `Bool` returns (use multi-line `if`/`else`
returning `true`/`false`); no single-line `if`/`guard`; blank line after closing `}` of `if`,
`guard`, `for`, `while`, `repeat`/`while`, `switch`, `do`/`catch`, `defer`, `#if`/`#endif` (except
before `}`, `else`, `catch`, `case`, or `while` in `repeat`/`while`); no ternary (`? :`).
