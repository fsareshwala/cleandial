# Clean Dial — Agent & Architecture Guide

## 1. Product Vision & User Intent

**Clean Dial** (`cleandial`): privacy-first iOS Contacts Health Hub (Twitch 2-inspired) for
`International` formatting, country-code inference, lossless duplicate merging, invalid-number
repair, card polish, and ghost/incomplete cleanup (previews, checkboxes, undo, `.vcf`).

## 2. Project Identifiers, Targets & Dependencies

- **App & Tests:** Project/scheme `cleandial` (`cleandial.xcodeproj/project.xcproj`, folder-synced
  `cleandial/`, `com.fsareshwala.contactformatter`, iOS 17.6+, iPhone/iPad); Simulator targets
  `cleandialTests` (`cleandialTests/`, `com.fsareshwala.contactformatterTests`, `import Testing`)
  and `cleandialUITests` (`cleandialUITests/`, `com.fsareshwala.contactformatterUITests`,
  XCTest/XCUIAutomation).
- **Packages & CI:** `PhoneNumberKit` (`PhoneNumberKit-Static`: `PhoneNumberUtility`,
  `PhoneNumberFormat`, `PhoneNumber`), `firebase-ios-sdk` (`FirebaseAnalyticsWithoutAdIdSupport`,
  `FirebaseCrashlytics`; `FirebaseCore`, `FirebaseAnalytics`), `ios-shared` `1.2.1+` (`AppRating`:
  `RatingPromptCardView`, `RatingPromptStore`; `OtherApps`: `OtherAppsView`,
  `DeveloperAppsCatalog`, `DeveloperAppInfo`); `.github/workflows/release.yml` →
  `fsareshwala/ios-shared/.github/actions/ios-release@master` (`ASC_ISSUER_ID`, `ASC_KEY_ID`,
  `ASC_PRIVATE_KEY`; `docs/FEATURES.md §8`).

## 3. Core Architectural Invariants

- **On-Device Privacy:** Process/save locally (`Contacts.framework`); zero PII logs/egress;
  in-memory undo; `UserDefaults` stores only `CountryCodePreferences`, `RatingPromptStore`, and
  `IgnoredSuggestionsStore` (`CryptoKit` SHA-256 digests). Default
  `FIREBASE_ANALYTICS_COLLECTION_ENABLED`, `FirebaseCrashlyticsCollectionEnabled`, and
  `GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED` to `false` (`cleandial/Info.plist`);
  post-`FirebaseApp.configure()`, disable `Analytics`/`Crashlytics` in `#if DEBUG`, enable only in
  `#else` Release (`cleandial/cleandialApp.swift`).
- **Contacts Keys & Isolation:** `ContactStoreService.fetchContactRecords()` /
  `ContactStoreService.fetchContacts()` MUST fetch `CNContactTypeKey`, `CNContactPhoneNumbersKey`,
  and `CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`, deferring
  `CNContactViewController.descriptorForRequiredKeys()` to `fetchContactForDetailView(from:)` and
  `CNContactImageDataKey` to `mergeDuplicateGroups(_:)` / `captureDeletedSnapshots(for:)` /
  `fetchFullResolutionImageData(for:)` / `applyUndoOperation(_:)` (`revertMerges(_:in:)` if
  `photoWasDonated`). Guard `CNContact`/`CNMutableContact` reads/writes via `isKeyAvailable(_:)`
  against `CNPropertyNotFetchedException`. Chunk `.vcf` exports via fresh `CNMutableContact` copies
  (image OOM). Never fetch `CNContactNoteKey`; set `unifyResults = false` on container
  fetches/counts/constituents.
- **Streaming & Precomputation:** Stream `AsyncStream<StreamedContactRecord>` /
  `AsyncStream<Contact>` on `.userInitiated` tasks (`ContactListViewModel` `FetchLoopSession` /
  `isFetchingContacts`-coalesced 50-item batches: progressive initially, atomic on reloads).
  `Contact` (`struct` per `(CNContact, CNLabeledValue<CNPhoneNumber>)`, `id`
  `"\(deviceContact.identifier):\(devicePhoneNumber.identifier)"`) shares
  `Contact.sharedPhoneNumberUtility` (`RegexManager`; never per-row `PhoneNumberUtility()`),
  precomputing name, label, monogram, `hasExplicitCountryCode`, and explicit-`+`,
  extension-preserving `International` (`ignoreType: true`) off-thread in `Contact.init` (non-`+`
  defers to `CountryCodeResolver`).
- **Service Boundaries:** Isolate `CNContactStore` behind `ContactStoreProviding`
  (`ContactStoreService`, `ContactStoreService.makeUpdatedContact(from:replacing:with:)` /
  `makeUpdatedContacts(from:)`; `ContactsUI` exception: `ContactDetailView` sets
  `CNContactViewController.contactStore = CNContactStore()`) and analytics behind `AnalyticsEvent`
  + `AnalyticsLogging` (`FirebaseAnalyticsLogger.shared`; no `Analytics.logEvent` in views), mocked
  in `cleandialTests/cleandialTests.swift` + `cleandialTests/CleanupEnhancementsTests.swift`.

## 4. Feature Provenance & Living Documentation Rule (MANDATORY)

Read `docs/FEATURES.md` before behavior/feature changes; update it in the same commit with
changes, rationale, and files.

## 5. Coding Style Guide (MANDATORY)

Follow `docs/CODING_STYLE.md` (app + tests): explicit `Bool` `return`; no `!` or `!=` on `Bool`
returns (multi-line `if`/`else` with `true`/`false`); no single-line
`if`/`else`/`guard`/`for`/`while`/`switch`; blank line after closing `}` of `if`, `guard`, `for`,
`while`, `repeat`/`while`, `switch`, `do`/`catch`, `defer`, `#if`/`#endif` (except before `}`,
`else`, `catch`, `case`, or `while` in `repeat`/`while`); no ternary (`? :`).
