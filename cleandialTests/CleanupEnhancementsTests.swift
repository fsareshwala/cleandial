import Contacts
import Foundation
import PhoneNumberKit
import Testing
import UIKit

@testable import cleandial

// MARK: - Isolated Test Helpers

private final class EnhancementDefaultsCleanup: @unchecked Sendable {
  static let shared = EnhancementDefaultsCleanup()
  private let lock = NSLock()
  private var suiteNames: [String] = []

  func register(_ name: String) {
    lock.withLock {
      suiteNames.append(name)
    }
  }

  deinit {
    for name in suiteNames {
      UserDefaults.standard.removePersistentDomain(forName: name)
    }
  }
}

private func makeIsolatedDefaults() -> UserDefaults {
  let suiteName = "cleandial.enhancements.\(UUID().uuidString)"
  UserDefaults.standard.removePersistentDomain(forName: suiteName)
  EnhancementDefaultsCleanup.shared.register(suiteName)
  return UserDefaults(suiteName: suiteName)!
}

private func makeTestCNContact(
  givenName: String = "",
  middleName: String = "",
  familyName: String = "",
  organizationName: String = "",
  contactType: CNContactType = .person,
  phones: [(label: String?, value: String)] = [],
  emails: [(label: String?, value: String)] = [],
  streets: [String] = [],
  hasPhoto: Bool = false,
  birthdayMonthDay: (Int, Int)? = nil
) -> CNContact {
  let mutable = CNMutableContact()
  mutable.contactType = contactType
  mutable.givenName = givenName
  mutable.middleName = middleName
  mutable.familyName = familyName
  mutable.organizationName = organizationName
  mutable.phoneNumbers = phones.map { item in
    CNLabeledValue(label: item.label, value: CNPhoneNumber(stringValue: item.value))
  }
  mutable.emailAddresses = emails.map { item in
    CNLabeledValue(label: item.label, value: item.value as NSString)
  }
  mutable.postalAddresses = streets.map { street in
    let addr = CNMutablePostalAddress()
    addr.street = street
    addr.city = "San Francisco"
    addr.state = "CA"
    addr.isoCountryCode = "US"
    return CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
  }
  if hasPhoto {
    mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
  }

  if let (month, day) = birthdayMonthDay {
    mutable.birthday = DateComponents(month: month, day: day)
  }

  return mutable.copy() as! CNContact
}

private func makePhoneContacts(from cnContact: CNContact) -> [Contact] {
  return cnContact.phoneNumbers.map { labeled in
    Contact(deviceContact: cnContact, devicePhoneNumber: labeled)
  }
}

private final class EnhancementMockStore: ContactStoreProviding, @unchecked Sendable {
  private let lock = NSLock()
  var containers: [ContactAccountContainer] = []
  var allRecords: [StreamedContactRecord] = []
  var recordsByContainer: [String: [StreamedContactRecord]] = [:]
  var streamDelayNanoseconds: UInt64 = 0
  var simulateMissingDetailContact = false
  var simulatedDeleteResult: SaveOperationResult?
  var simulatedMergeResult: SaveOperationResult?
  var simulatedUndoResult: SaveOperationResult?
  var customUndoHandler: ((ContactUndoOperation) -> SaveOperationResult)?
  var customDeletedSnapshotsByID: [String: (containerID: String?, groupIDs: [String])] = [:]
  private(set) var savedModifiedBatches: [[CNMutableContact]] = []
  private(set) var deletedBatches: [[CNContact]] = []
  private(set) var savedFormattedBatches: [[Contact]] = []
  private(set) var savedPhoneUpdateBatches: [[PhoneNumberUpdate]] = []
  private(set) var mergedBatches: [[DuplicateMergeOperation]] = []
  private(set) var undoOperations: [ContactUndoOperation] = []

  func authorizationStatus() -> CNAuthorizationStatus {
    return .authorized
  }

  func requestAccess() async throws -> Bool {
    return true
  }

  func fetchContainers() -> [ContactAccountContainer] {
    return lock.withLock { containers }
  }

  func fetchContacts() -> AsyncStream<Contact> {
    let records = lock.withLock { allRecords }
    return AsyncStream { continuation in
      for record in records {
        if case .phoneEntry(let contact) = record {
          continuation.yield(contact)
        }
      }

      continuation.finish()
    }
  }

  func fetchContactRecords() -> AsyncStream<StreamedContactRecord> {
    return fetchContactRecords(inContainer: nil)
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?
  ) -> AsyncStream<StreamedContactRecord> {
    let (records, delay): ([StreamedContactRecord], UInt64) = lock.withLock {
      if let containerIdentifier {
        return (recordsByContainer[containerIdentifier] ?? [], streamDelayNanoseconds)
      }

      return (allRecords, streamDelayNanoseconds)
    }

    return AsyncStream { continuation in
      let worker = Task {
        if delay > 0 {
          try? await Task.sleep(nanoseconds: delay)
        }

        for record in records {
          if Task.isCancelled {
            break
          }

          continuation.yield(record)
        }

        continuation.finish()
      }

      continuation.onTermination = { _ in
        worker.cancel()
      }
    }
  }

  func fetchContactForDetailView(from fallback: CNContact) -> CNContact? {
    let missing = lock.withLock { simulateMissingDetailContact }
    if missing {
      return nil
    }

    return fallback
  }

  func saveFormattedContacts(_ contacts: [Contact]) async -> SaveOperationResult {
    return lock.withLock {
      savedFormattedBatches.append(contacts)
      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    }
  }

  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult {
    return lock.withLock {
      savedPhoneUpdateBatches.append(updates)
      return SaveOperationResult(succeededCount: updates.count, failedCount: 0)
    }
  }

  func saveModifiedContacts(_ contacts: [CNMutableContact]) async -> SaveOperationResult {
    return lock.withLock {
      savedModifiedBatches.append(contacts)
      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    }
  }

  func deleteContacts(_ contacts: [CNContact]) async -> SaveOperationResult {
    return lock.withLock {
      deletedBatches.append(contacts)
      if let simulatedDeleteResult {
        return simulatedDeleteResult
      }

      return SaveOperationResult(
        succeededCount: contacts.count,
        failedCount: 0,
        succeededIdentifiers: Set(contacts.map(\.identifier))
      )
    }
  }

  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async -> SaveOperationResult {
    return lock.withLock {
      mergedBatches.append(operations)
      if let simulatedMergeResult {
        return simulatedMergeResult
      }

      return SaveOperationResult(
        succeededCount: operations.count,
        failedCount: 0,
        succeededIdentifiers: Set(operations.map(\.survivorIdentifier))
      )
    }
  }

  func captureDeletedSnapshots(for contacts: [CNContact]) async -> [DeletedContactUndoSnapshot] {
    return lock.withLock {
      return contacts.map { contact in
        let custom = customDeletedSnapshotsByID[contact.identifier]
        let imageData: Data?
        if contact.isKeyAvailable(CNContactImageDataKey) {
          imageData = contact.imageData
        } else {
          imageData = nil
        }

        return DeletedContactUndoSnapshot(
          contact: contact,
          imageData: imageData,
          containerIdentifier: custom?.containerID,
          groupIdentifiers: custom?.groupIDs ?? []
        )
      }
    }
  }

  func applyUndoOperation(_ operation: ContactUndoOperation) async -> SaveOperationResult {
    return lock.withLock {
      undoOperations.append(operation)
      if let customUndoHandler {
        return customUndoHandler(operation)
      }

      if let simulatedUndoResult {
        return simulatedUndoResult
      }

      switch operation {
      case .restoreModifiedContacts(let list):
        return SaveOperationResult(succeededCount: list.count, failedCount: 0)
      case .recreateDeletedContacts(let list):
        return SaveOperationResult(succeededCount: list.count, failedCount: 0)
      case .revertDuplicateMerges(let list):
        return SaveOperationResult(succeededCount: list.count, failedCount: 0)
      }
    }
  }
}

private final class EnhancementMockAnalytics: AnalyticsLogging, @unchecked Sendable {
  private let lock = NSLock()
  private(set) var events: [AnalyticsEvent] = []

  func log(_ event: AnalyticsEvent) {
    lock.withLock {
      events.append(event)
    }
  }
}

// MARK: - Feature Enhancement Suites

@Suite("Cleanup Enhancements Tests")
struct CleanupEnhancementsTests {
  @Test func ignoredSuggestionsStorePersistsOnlySHA256HashesWithoutPII() {
    let defaults = makeIsolatedDefaults()
    let store = IgnoredSuggestionsStore(userDefaults: defaults)
    let rawSecretPhone = "+1 415-555-0199"
    let digest = IgnoredSuggestionsStore.makeDigest(
      category: .invalidContacts,
      targetID: "contact-123:phone-456",
      signature: rawSecretPhone
    )

    #expect(digest.count == 64)
    #expect(!digest.contains("415"))
    store.addDigest(digest)

    let rawStored = defaults.stringArray(forKey: "cleandial.cleanup.ignoredSuggestionDigests") ?? []
    #expect(rawStored == [digest])
    for entry in rawStored {
      #expect(!entry.contains("415"))
      #expect(!entry.contains("contact-123"))
    }

    store.removeDigest(digest)
    #expect(store.loadDigests().isEmpty)
  }

  @Test func sameCardPhoneSaveCollapsesNewlyCreatedDuplicateAndKeepsRicherLabel() {
    let card = makeTestCNContact(
      givenName: "Liam",
      familyName: "Chen",
      phones: [
        (label: CNLabelOther, value: "+1 415-555-0142"),
        (label: CNLabelPhoneNumberMobile, value: "415-555-0142"),
        (label: CNLabelWork, value: "+1 415-555-0142 ext. 204"),
      ]
    )
    let firstEntryID = card.phoneNumbers[0].identifier
    let bareContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[1])
    let update = PhoneNumberUpdate(
      contact: bareContact,
      replacementPhoneNumber: "+1 415-555-0142"
    )

    let updated = ContactStoreService.makeUpdatedContacts(from: [update])
    #expect(updated.count == 1)
    let resultingPhones = updated[0].mutableContact.phoneNumbers
    #expect(resultingPhones.count == 2)
    #expect(resultingPhones[0].identifier == firstEntryID)
    #expect(resultingPhones[0].value.stringValue == "+1 415-555-0142")
    #expect(resultingPhones[0].label == CNLabelPhoneNumberMobile)
    #expect(resultingPhones[1].value.stringValue == "+1 415-555-0142 ext. 204")
  }

  @Test func invalidNumberAnalyzerSplitsMultiNumbersConvertsVanityMovesEmailAndFlagsShortCodes() {
    let multiCard = makeTestCNContact(
      givenName: "Front",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0100 / 415-555-0101")]
    )
    let multiContact = Contact(deviceContact: multiCard, devicePhoneNumber: multiCard.phoneNumbers[0])
    let multiItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: multiContact,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(
      multiItem.repairAction == .splitNumbers(["+1 415-555-0100", "+1 415-555-0101"])
    )
    let splitMutable = InvalidNumberAnalyzer.makeRepairedContact(for: multiItem)
    #expect(splitMutable?.phoneNumbers.map(\.value.stringValue) == [
      "+1 415-555-0100",
      "+1 415-555-0101",
    ])
    #expect(splitMutable?.phoneNumbers[0].identifier == multiCard.phoneNumbers[0].identifier)

    let vanityCard = makeTestCNContact(
      givenName: "Apple",
      familyName: "Store",
      phones: [(label: CNLabelPhoneNumberMain, value: "1-800-MY-APPLE")]
    )
    let vanityContact = Contact(
      deviceContact: vanityCard,
      devicePhoneNumber: vanityCard.phoneNumbers[0]
    )
    let vanityItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: vanityContact,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(vanityItem.repairAction == .convertVanity(formatted: "+1 800-692-7753"))
    let vanityMutable = InvalidNumberAnalyzer.makeRepairedContact(for: vanityItem)
    #expect(vanityMutable?.phoneNumbers.first?.value.stringValue == "+1 800-692-7753")

    // Plain words without a numeric prefix are never converted into bogus vanity numbers.
    let plainWordCard = makeTestCNContact(
      givenName: "Call",
      familyName: "Office",
      phones: [(label: CNLabelWork, value: "Receptionist")]
    )
    let plainWordItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: plainWordCard, devicePhoneNumber: plainWordCard.phoneNumbers[0]),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(plainWordItem.repairAction == nil)

    // Misplaced email in phone field moves to emailAddresses.
    let emailInPhoneCard = makeTestCNContact(
      givenName: "Dana",
      familyName: "Lee",
      phones: [(label: CNLabelWork, value: "Dana@Studio.io")]
    )
    let emailInPhoneItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(
        deviceContact: emailInPhoneCard,
        devicePhoneNumber: emailInPhoneCard.phoneNumbers[0]
      ),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(emailInPhoneItem.repairAction == .moveToEmail(email: "dana@studio.io"))
    let movedEmailMutable = InvalidNumberAnalyzer.makeRepairedContact(for: emailInPhoneItem)
    #expect(movedEmailMutable?.phoneNumbers.isEmpty == true)
    #expect(
      movedEmailMutable?.emailAddresses.map { String($0.value) } == ["dana@studio.io"]
    )

    // Carrier short codes are classified for 1-tap Keep Code.
    let voicemailCard = makeTestCNContact(
      givenName: "Voicemail",
      phones: [(label: CNLabelPhoneNumberMain, value: "*86")]
    )
    let voicemailItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: voicemailCard, devicePhoneNumber: voicemailCard.phoneNumbers[0]),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(voicemailItem.repairAction == .keepShortCode)

    // Leading-word notes ("Call 9am-5pm", "Acct 123456"), out-of-pool guesses, DTMF double-pause
    // conference strings, and SIP URIs are never offered as false-positive repairs, while mailto:
    // strips its scheme and clean split repairs are never deleted by invalid annotated '+' siblings.
    for nonRepairable in [
      "Call 9am-5pm",
      "Acct 123456",
      "436-934-5678 / 415-555-0100",
      "+16699006833,,8582345678",
      "sip:alice@company.com",
    ] {
      let card = makeTestCNContact(
        givenName: "Edge",
        phones: [(label: CNLabelWork, value: nonRepairable)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
    }

    let mailtoCard = makeTestCNContact(
      givenName: "Mail",
      phones: [(label: CNLabelWork, value: "mailto:Alice@Company.com")]
    )
    let mailtoItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: mailtoCard, devicePhoneNumber: mailtoCard.phoneNumbers[0]),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(mailtoItem.repairAction == .moveToEmail(email: "alice@company.com"))

    let annotatedSiblingCard = makeTestCNContact(
      givenName: "Annotated",
      phones: [
        (label: CNLabelOther, value: "+1 415-555-0100 (WhatsApp)"),
        (label: CNLabelWork, value: "415-555-0100 / 415-555-0101"),
      ]
    )
    let splitAgainstAnnotated = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(
        deviceContact: annotatedSiblingCard,
        devicePhoneNumber: annotatedSiblingCard.phoneNumbers[1]
      ),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    let repairedAnnotated = InvalidNumberAnalyzer.makeRepairedContact(for: splitAgainstAnnotated)
    #expect(repairedAnnotated?.phoneNumbers.map(\.value.stringValue) == [
      "+1 415-555-0100 (WhatsApp)",
      "+1 415-555-0100",
      "+1 415-555-0101",
    ])
  }

  @Test func cardPolishCollapsesSameCardDuplicatesUpgradesLabelsAndNormalizesNamesSafely() {
    // 1. Same-card duplicate phones + UK mobile label upgrade + duplicate/ALL-CAPS emails + ALL-CAPS name
    let messyCard = makeTestCNContact(
      givenName: "MARIE-CLAIRE",
      familyName: "O'CONNOR",
      phones: [
        (label: nil, value: "+44 7911 123456"),
        (label: "CELL", value: "+447911123456"),
      ],
      emails: [
        (label: nil, value: "  MARIE@EXAMPLE.CO.UK "),
        (label: CNLabelWork, value: "marie@example.co.uk"),
      ]
    )

    // 2. Two-letter initials like "DJ" and US NANP .fixedLineOrMobile "other" label must NOT churn!
    let cleanInitialsCard = makeTestCNContact(
      givenName: "DJ",
      familyName: "Smith",
      phones: [(label: CNLabelOther, value: "+1 415-555-0199")]
    )

    // 3. Two-word single-field person name splits automatically; 3-word requires review.
    let twoWordSingleField = makeTestCNContact(
      givenName: "julian alvarez",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0122")]
    )
    let threeWordSingleField = makeTestCNContact(
      givenName: "John Paul Jones",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0123")]
    )

    let items = CardPolishEngine.detectItems(
      from: [messyCard, cleanInitialsCard, twoWordSingleField, threeWordSingleField],
      defaultRegionCode: "US"
    )

    #expect(items.count == 3)
    #expect(!items.contains(where: { $0.id == cleanInitialsCard.identifier }))

    let marie = try! #require(items.first(where: { $0.id == messyCard.identifier }))
    #expect(marie.isChecked)
    #expect(marie.updatedMutableContact.givenName == "Marie-Claire")
    #expect(marie.updatedMutableContact.familyName == "O'Connor")
    #expect(marie.updatedMutableContact.phoneNumbers.count == 1)
    #expect(marie.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberMobile)
    #expect(marie.updatedMutableContact.emailAddresses.count == 1)
    #expect(String(marie.updatedMutableContact.emailAddresses[0].value) == "marie@example.co.uk")
    #expect(marie.updatedMutableContact.emailAddresses[0].label == CNLabelWork)

    let julian = try! #require(items.first(where: { $0.id == twoWordSingleField.identifier }))
    #expect(julian.isReadyToApply)
    #expect(julian.isChecked)
    #expect(julian.updatedMutableContact.givenName == "Julian")
    #expect(julian.updatedMutableContact.familyName == "Alvarez")

    let jpj = try! #require(items.first(where: { $0.id == threeWordSingleField.identifier }))
    #expect(jpj.needsReview)
    #expect(!jpj.isChecked)
    #expect(jpj.updatedMutableContact.givenName == "John")
    #expect(jpj.updatedMutableContact.middleName == "Paul")
    #expect(jpj.updatedMutableContact.familyName == "Jones")

    // 4. Explicit '+' numbers classify PhoneNumberType so blank/other/VOICE UK mobile numbers
    // upgrade to mobile (never mislabeling VOICE as home) and org toll-free upgrades to main.
    let singlePlusUKMobile = makeTestCNContact(
      givenName: "Oliver",
      familyName: "Grant",
      phones: [
        (label: nil, value: "+44 7400 123456"),
        (label: "VOICE", value: "+44 7400 654321"),
      ]
    )
    let orgTollFree = makeTestCNContact(
      organizationName: "AppleCare",
      contactType: .organization,
      phones: [(label: nil, value: "+1 800-275-2273")]
    )
    // 5. Honorific/suffix single-field names ("Dr. Smith", "John Jr.") and org-matching person cards
    // are not split, while ALL-CAPS 2-letter names/particles, middle particles ("van"), and "'s"
    // normalize cleanly.
    let drSmith = makeTestCNContact(
      givenName: "Dr. Smith",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0140")]
    )
    let johnJr = makeTestCNContact(
      givenName: "John Jr.",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0141")]
    )
    let amexCard = makeTestCNContact(
      givenName: "American Express",
      organizationName: "American Express",
      phones: [(label: CNLabelWork, value: "+1 800-528-4800")]
    )
    let allCapsShort = makeTestCNContact(
      givenName: "ED",
      familyName: "DE CRUZ",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0142")]
    )
    let dutchParticle = makeTestCNContact(
      givenName: "ludwig",
      middleName: "van",
      familyName: "beethoven",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0143")]
    )
    let possessiveName = makeTestCNContact(
      givenName: "JOE'S",
      familyName: "DINER",
      phones: [(label: CNLabelWork, value: "+1 415-555-0144")]
    )

    let extraPolish = CardPolishEngine.detectItems(
      from: [
        singlePlusUKMobile,
        orgTollFree,
        drSmith,
        johnJr,
        amexCard,
        allCapsShort,
        dutchParticle,
        possessiveName,
      ],
      defaultRegionCode: "US"
    )
    #expect(!extraPolish.contains(where: { $0.id == drSmith.identifier }))
    #expect(!extraPolish.contains(where: { $0.id == johnJr.identifier }))
    #expect(!extraPolish.contains(where: { $0.id == amexCard.identifier }))

    let oliverPolished = try! #require(
      extraPolish.first(where: { $0.id == singlePlusUKMobile.identifier })
    )
    #expect(
      oliverPolished.updatedMutableContact.phoneNumbers.map(\.label) == [
        CNLabelPhoneNumberMobile,
        CNLabelPhoneNumberMobile,
      ]
    )

    let orgPolished = try! #require(extraPolish.first(where: { $0.id == orgTollFree.identifier }))
    #expect(orgPolished.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberMain)

    let edPolished = try! #require(extraPolish.first(where: { $0.id == allCapsShort.identifier }))
    #expect(edPolished.updatedMutableContact.givenName == "Ed")
    #expect(edPolished.updatedMutableContact.familyName == "de Cruz")

    let ludwigPolished = try! #require(
      extraPolish.first(where: { $0.id == dutchParticle.identifier })
    )
    #expect(ludwigPolished.updatedMutableContact.givenName == "Ludwig")
    #expect(ludwigPolished.updatedMutableContact.middleName == "van")
    #expect(ludwigPolished.updatedMutableContact.familyName == "Beethoven")

    let joesPolished = try! #require(
      extraPolish.first(where: { $0.id == possessiveName.identifier })
    )
    #expect(joesPolished.updatedMutableContact.givenName == "Joe's")
    #expect(joesPolished.updatedMutableContact.familyName == "Diner")
  }

  @Test func incompleteCardsEngineFlagsGhostsAndPlaceholdersWhileProtectingBirthdayCards() {
    let blankGhost = makeTestCNContact()
    let namelessPhone = makeTestCNContact(
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0177")]
    )
    let unreachableNameOnly = makeTestCNContact(givenName: "Old", familyName: "Acquaintance")
    let toddlerBirthdayCard = makeTestCNContact(
      givenName: "Leo",
      familyName: "Sareshwala",
      birthdayMonthDay: (8, 14)
    )
    let completeCard = makeTestCNContact(
      givenName: "Nora",
      familyName: "Lin",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0188")]
    )

    let detected = IncompleteCardsEngine.detectItems(
      from: [blankGhost, namelessPhone, unreachableNameOnly, toddlerBirthdayCard, completeCard]
    )

    #expect(detected.count == 3)
    #expect(!detected.contains(where: { $0.id == toddlerBirthdayCard.identifier }))
    #expect(!detected.contains(where: { $0.id == completeCard.identifier }))

    let ghostItem = try! #require(detected.first(where: { $0.id == blankGhost.identifier }))
    #expect(ghostItem.kind == .blankGhost)
    #expect(ghostItem.isChecked)

    let namelessItem = try! #require(detected.first(where: { $0.id == namelessPhone.identifier }))
    #expect(namelessItem.kind == .namelessContact)
    #expect(!namelessItem.isChecked)

    let unreachableItem = try! #require(
      detected.first(where: { $0.id == unreachableNameOnly.identifier })
    )
    #expect(unreachableItem.kind == .unreachableNameOnly)
    #expect(!unreachableItem.isChecked)

    // Phonetic/Furigana-only cards and imageData-only cards are never auto-checked as blank ghosts.
    let phoneticMutable = CNMutableContact()
    phoneticMutable.phoneticFamilyName = "ヤマダ"
    let phoneticCard = phoneticMutable.copy() as! CNContact
    let photoOnly = makeTestCNContact(hasPhoto: true)
    let protectedDetected = IncompleteCardsEngine.detectItems(from: [phoneticCard, photoOnly])
    #expect(!protectedDetected.contains(where: { $0.kind == .blankGhost }))
  }

  @Test func interactiveMergeCustomizationSelectsPrimaryNamePhotoAndExcludesFieldsSafely() {
    let cardA = makeTestCNContact(
      givenName: "Robert",
      middleName: "J.",
      familyName: "Smith",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0100")],
      emails: [
        (label: CNLabelHome, value: "rob@home.io"),
        (label: CNLabelWork, value: "old-job@legacy.com"),
      ],
      streets: ["100 Old St"],
      hasPhoto: true
    )
    let cardB = makeTestCNContact(
      givenName: "Bob",
      familyName: "Smith",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0100")],
      emails: [(label: CNLabelHome, value: "bob@current.io")],
      hasPhoto: true
    )

    let initialGroup = try! #require(
      DuplicateDetector.detectGroups(from: [cardA, cardB], defaultRegionCode: "US").first
    )
    #expect(initialGroup.mergeOperation.survivorIdentifier == cardA.identifier)

    let staleEmailKey = try! #require(
      initialGroup.mergedPreview.emails.first(where: { $0.value == "old-job@legacy.com" })?
        .selectionKey
    )
    let oldAddressKey = try! #require(initialGroup.mergedPreview.addresses.first?.selectionKey)

    var custom = DuplicateMergeCustomization()
    custom.preferredSurvivorID = cardB.identifier
    custom.preferredNameSourceID = cardB.identifier
    custom.preferredPhotoSourceID = cardA.identifier
    custom.excludedEmailKeys = [staleEmailKey]
    custom.excludedAddressKeys = [oldAddressKey]

    let customized = ContactMerger.rebuildDuplicateGroup(
      initialGroup,
      with: custom,
      defaultRegionCode: "US"
    )
    #expect(customized.mergeOperation.survivorIdentifier == cardB.identifier)
    #expect(customized.mergeOperation.photoDonorIdentifier == cardA.identifier)
    #expect(customized.mergedPreview.displayName == "Bob Smith")
    #expect(
      customized.mergeOperation.survivorMutableContact.emailAddresses.map { String($0.value) }
        .sorted() == ["bob@current.io", "rob@home.io"]
    )
    #expect(customized.mergeOperation.survivorMutableContact.postalAddresses.isEmpty)

    // Guardrail: excluding EVERY phone and email keeps at least one contact point on the survivor.
    var overExcluded = DuplicateMergeCustomization()
    overExcluded.excludedPhoneKeys = Set(initialGroup.mergedPreview.phones.map(\.selectionKey))
    overExcluded.excludedEmailKeys = Set(initialGroup.mergedPreview.emails.map(\.selectionKey))
    let safeguarded = ContactMerger.rebuildDuplicateGroup(
      initialGroup,
      with: overExcluded,
      defaultRegionCode: "US"
    )
    let remainingPoints =
      safeguarded.mergeOperation.survivorMutableContact.phoneNumbers.count
      + safeguarded.mergeOperation.survivorMutableContact.emailAddresses.count
    #expect(remainingPoints >= 1)

    // Nameless phone/email cards expose selectableName == nil and never erase person names, while
    // organization Winning Name selections update organizationName and contactType without wiping
    // person name fields.
    let namedCard = makeTestCNContact(
      givenName: "Aria",
      familyName: "Lin",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0190")]
    )
    let namelessDuplicate = makeTestCNContact(
      phones: [(label: CNLabelHome, value: "(415) 555-0190")],
      emails: [(label: CNLabelWork, value: "aria@work.io")]
    )
    let namelessGroup = try! #require(
      DuplicateDetector.detectGroups(from: [namedCard, namelessDuplicate], defaultRegionCode: "US")
        .first
    )
    let namelessSummary = try! #require(
      namelessGroup.sourceSummaries.first(where: { $0.id == namelessDuplicate.identifier })
    )
    #expect(namelessSummary.selectableName == nil)

    var bogusNamelessChoice = DuplicateMergeCustomization()
    bogusNamelessChoice.preferredNameSourceID = namelessDuplicate.identifier
    let preservedNamed = ContactMerger.rebuildDuplicateGroup(
      namelessGroup,
      with: bogusNamelessChoice,
      defaultRegionCode: "US"
    )
    #expect(preservedNamed.mergedPreview.displayName == "Aria Lin")

    let orgA = makeTestCNContact(
      organizationName: "Apple",
      contactType: .organization,
      phones: [(label: CNLabelPhoneNumberMain, value: "+1 800-275-2273")]
    )
    let orgB = makeTestCNContact(
      organizationName: "Apple Support",
      contactType: .organization,
      phones: [(label: CNLabelPhoneNumberMain, value: "+1 800-275-2273")]
    )
    let orgGroup = try! #require(
      DuplicateDetector.detectGroups(from: [orgA, orgB], defaultRegionCode: "US").first
    )
    var pickOrgB = DuplicateMergeCustomization()
    pickOrgB.preferredNameSourceID = orgB.identifier
    let rebuiltOrg = ContactMerger.rebuildDuplicateGroup(
      orgGroup,
      with: pickOrgB,
      defaultRegionCode: "US"
    )
    #expect(rebuiltOrg.mergedPreview.displayName == "Apple Support")
    #expect(rebuiltOrg.mergeOperation.survivorMutableContact.organizationName == "Apple Support")

    let plumberOrg = makeTestCNContact(
      organizationName: "Acme Plumbing",
      contactType: .organization,
      phones: [(label: CNLabelPhoneNumberMain, value: "+1 415-555-0150")]
    )
    let plumberPerson = makeTestCNContact(
      givenName: "Bob",
      familyName: "Builder",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0150")]
    )
    let orgPersonGroup = try! #require(
      DuplicateDetector.detectGroups(from: [plumberOrg, plumberPerson], defaultRegionCode: "US")
        .first
    )
    #expect(orgPersonGroup.mergedPreview.automaticDisplayName == "Bob Builder")
    var pickOrgTitle = DuplicateMergeCustomization()
    pickOrgTitle.preferredNameSourceID = plumberOrg.identifier
    let rebuiltOrgTitle = ContactMerger.rebuildDuplicateGroup(
      orgPersonGroup,
      with: pickOrgTitle,
      defaultRegionCode: "US"
    )
    #expect(rebuiltOrgTitle.mergedPreview.displayName == "Acme Plumbing")
    #expect(rebuiltOrgTitle.mergeOperation.survivorMutableContact.contactType == .organization)
    #expect(rebuiltOrgTitle.mergeOperation.survivorMutableContact.givenName == "Bob")
    #expect(rebuiltOrgTitle.mergeOperation.survivorMutableContact.familyName == "Builder")
  }

  @Test func vCardBackupExporterSerializesSanitizedChunksWithoutNoteKeyExceptions() throws {
    let contact1 = makeTestCNContact(
      givenName: "Priya",
      familyName: "Patel",
      organizationName: "Clean Dial Labs",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0155")],
      emails: [(label: CNLabelWork, value: "priya@cleandial.dev")],
      hasPhoto: true
    )
    let contact2 = makeTestCNContact(
      givenName: "Mateo",
      familyName: "Silva",
      phones: [(label: CNLabelHome, value: "+44 20 7946 0958")]
    )

    let data = try VCardBackupExporter.makeVCardData(from: [contact1, contact2], chunkSize: 1)
    #expect(!data.isEmpty)
    let parsedBack = try CNContactVCardSerialization.contacts(with: data)
    #expect(parsedBack.count == 2)
    #expect(parsedBack.map(\.givenName).sorted() == ["Mateo", "Priya"])
    #expect(VCardBackupExporter.defaultFilename().hasSuffix(".vcf"))
  }

  @MainActor
  @Test func viewModelEndToEndIgnoreReaches100PercentSearchContainerUndoAndBackupWork() async {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let icloudCard = makeTestCNContact(
      givenName: "JOHN",
      familyName: "DOE",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550111")]
    )
    let shortCodeCard = makeTestCNContact(
      givenName: "Carrier",
      familyName: "Care",
      phones: [(label: CNLabelPhoneNumberMain, value: "611")]
    )
    let workCard = makeTestCNContact(
      givenName: "Work",
      familyName: "Colleague",
      phones: [(label: CNLabelWork, value: "+1 650-555-0199")]
    )
    let ghostCard = makeTestCNContact()

    let icloudRecords: [StreamedContactRecord] =
      makePhoneContacts(from: icloudCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: shortCodeCard).map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(ghostCard)]
    let workRecords: [StreamedContactRecord] =
      makePhoneContacts(from: workCard).map(StreamedContactRecord.phoneEntry)

    store.containers = [
      ContactAccountContainer(id: "icloud", name: "iCloud", type: .cardDAV, contactCount: 3),
      ContactAccountContainer(id: "work", name: "Exchange", type: .exchange, contactCount: 1),
    ]
    store.allRecords = icloudRecords + workRecords
    store.recordsByContainer = [
      "icloud": icloudRecords,
      "work": workRecords,
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(viewModel.availableContainers.count == 2)
    #expect(viewModel.count(for: .formatNumbers) == 1)
    #expect(viewModel.count(for: .invalidContacts) == 1)
    #expect(viewModel.count(for: .cardPolish) == 1)
    #expect(viewModel.count(for: .incompleteCards) == 1)
    #expect(viewModel.addressBookHealth.percentage < 100)

    // Digit-only search query matches formatted/unformatted numbers cleanly.
    viewModel.searchText = "415-555"
    #expect(viewModel.filteredContactsNeedingFormatting.count == 1)
    viewModel.searchText = "nonexistent-query"
    #expect(viewModel.filteredContactsNeedingFormatting.isEmpty)
    viewModel.searchText = ""

    // 1-tap Keep Short Code on "611" ignores it and logs .repairInvalidContact("keep_short_code").
    let shortCodeItem = try! #require(viewModel.invalidNumberItems.first)
    await viewModel.applyInvalidRepair(for: shortCodeItem.id)
    #expect(viewModel.count(for: .invalidContacts) == 0)
    #expect(
      analytics.events.contains(
        .repairInvalidContact(kind: InvalidRepairAction.keepShortCode.analyticsKind)
      )
    )

    // Format, Polish, and Remove Ghost Card -> records 3 session undo steps!
    await viewModel.saveContacts()
    await viewModel.saveCardPolish()
    await viewModel.removeSelectedIncompleteCards()

    #expect(store.savedFormattedBatches.count == 1)
    #expect(store.savedModifiedBatches.count == 1)
    #expect(store.deletedBatches.count == 1)
    #expect(viewModel.undoStack.count == 3)
    #expect(viewModel.canUndo)

    // Undo most recent action -> executes .recreateDeletedContacts and logs .undoCleanup.
    await viewModel.undoLastAction()
    #expect(store.undoOperations.count == 1)
    #expect(viewModel.undoStack.count == 2)
    #expect(analytics.events.contains(.undoCleanup))

    // Export vCard backup -> builds non-empty VCardBackupDocument and logs .exportVCardBackup.
    let backupDoc = await viewModel.prepareVCardBackupDocument()
    #expect(backupDoc != nil)
    #expect(backupDoc?.data.isEmpty == false)
    #expect(analytics.events.contains(.exportVCardBackup))

    // Filter to "work" container -> only the clean work colleague card is visible -> 100% Health!
    viewModel.setSelectedContainerID("work")
    try? await Task.sleep(nanoseconds: 50_000_000)
    await viewModel.getContacts()
    #expect(viewModel.addressBookHealth.isAllClean)
    #expect(viewModel.addressBookHealth.percentage == 100)
    #expect(analytics.events.contains(.filterContainer(isFiltered: true)))

    // Restore all ignored suggestions clears the SHA-256 ignore store.
    viewModel.restoreAllIgnoredSuggestions()
    #expect(viewModel.totalStoredIgnoredCount == 0)

    // Partial delete failure records only succeeded IDs in undoStack, and a failed undo keeps its entry.
    viewModel.setSelectedContainerID(nil)
    try? await Task.sleep(nanoseconds: 50_000_000)
    let writableGhost = makeTestCNContact()
    let readOnlyGhost = makeTestCNContact()
    store.allRecords = [
      .phonelessContact(writableGhost),
      .phonelessContact(readOnlyGhost),
    ]
    await viewModel.getContacts()
    #expect(viewModel.incompleteCardItems.count == 2)

    store.simulatedDeleteResult = SaveOperationResult(
      succeededCount: 1,
      failedCount: 1,
      succeededIdentifiers: [writableGhost.identifier]
    )
    await viewModel.removeSelectedIncompleteCards()
    let latestDeleteUndo = try! #require(viewModel.undoStack.first)
    if case .recreateDeletedContacts(let snapshots) = latestDeleteUndo.operation {
      #expect(snapshots.map(\.contact.identifier) == [writableGhost.identifier])
    } else {
      Issue.record("Expected recreateDeletedContacts undo entry")
    }

    let stackDepthBeforeFailedUndo = viewModel.undoStack.count
    store.simulatedUndoResult = SaveOperationResult(succeededCount: 0, failedCount: 1)
    await viewModel.undoLastAction()
    #expect(viewModel.undoStack.count == stackDepthBeforeFailedUndo)

    // Duplicate merge undo captures the primary survivor's original photo before a donor photo overwrites it.
    let cardAMutable = CNMutableContact()
    cardAMutable.givenName = "Photo"
    cardAMutable.familyName = "Primary"
    cardAMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0180")
      )
    ]
    let originalPhotoA = Data([0xAA, 0xBB, 0xCC])
    cardAMutable.imageData = originalPhotoA
    let photoCardA = cardAMutable.copy() as! CNContact

    let cardBMutable = CNMutableContact()
    cardBMutable.givenName = "Photo"
    cardBMutable.familyName = "Primary"
    cardBMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0180")
      )
    ]
    cardBMutable.imageData = Data([0xDD, 0xEE, 0xFF])
    let photoCardB = cardBMutable.copy() as! CNContact

    store.simulatedDeleteResult = nil
    store.simulatedUndoResult = nil
    store.allRecords =
      makePhoneContacts(from: photoCardA).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: photoCardB).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    let mergeGroup = try! #require(viewModel.duplicateGroups.first)
    var pickDonorPhoto = DuplicateMergeCustomization()
    pickDonorPhoto.preferredSurvivorID = photoCardA.identifier
    pickDonorPhoto.preferredPhotoSourceID = photoCardB.identifier
    viewModel.updateDuplicateGroupCustomization(pickDonorPhoto, for: mergeGroup.id)
    await viewModel.mergeSelectedDuplicates()

    let mergeUndo = try! #require(viewModel.undoStack.first)
    if case .revertDuplicateMerges(let snapshots) = mergeUndo.operation {
      #expect(snapshots.first?.originalSurvivorImageData == originalPhotoA)
    } else {
      Issue.record("Expected revertDuplicateMerges undo entry")
    }
  }

  @Test func newAnalyticsEventsMatchExpectedSchema() {
    #expect(AnalyticsEvent.undoCleanup.name == "undo_cleanup")
    #expect(AnalyticsEvent.undoCleanup.parameters == nil)
    #expect(AnalyticsEvent.exportVCardBackup.name == "export_vcard_backup")
    #expect(AnalyticsEvent.exportVCardBackup.parameters == nil)
    #expect(AnalyticsEvent.polishCards(count: 4).name == "polish_cards")
    #expect(AnalyticsEvent.polishCards(count: 4).parameters?["count"] as? Int == 4)
    #expect(AnalyticsEvent.removeIncompleteCards(count: 2).name == "remove_incomplete_cards")
    #expect(AnalyticsEvent.removeIncompleteCards(count: 2).parameters?["count"] as? Int == 2)
    #expect(AnalyticsEvent.ignoreSuggestion(category: "invalidContacts").name == "ignore_suggestion")
    #expect(
      AnalyticsEvent.repairInvalidContact(kind: "split_numbers").parameters?["repair_kind"]
        as? String == "split_numbers"
    )
    #expect(
      AnalyticsEvent.filterContainer(isFiltered: true).parameters?["filtered"] as? Bool == true
    )
    #expect(UIImage(systemName: "ellipsis.rectangle") != nil)
  }

  @MainActor
  @Test func zeroCountTilesAreHiddenAndSelectedCategoryAutoAdvancesToActionableTiles() async {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()

    // Format Numbers = 0 (already formatted), Invalid = 1 ("611"), Incomplete = 1 (blank ghost).
    let alreadyCleanCard = makeTestCNContact(
      givenName: "Clean",
      familyName: "Contact",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0199")]
    )
    let shortCodeCard = makeTestCNContact(
      givenName: "Carrier",
      familyName: "Help",
      phones: [(label: CNLabelPhoneNumberMain, value: "611")]
    )
    let ghostCard = makeTestCNContact()

    store.allRecords =
      makePhoneContacts(from: alreadyCleanCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: shortCodeCard).map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(ghostCard)]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )

    #expect(viewModel.selectedCategory == .formatNumbers)
    await viewModel.getContacts()

    // Only categories with > 0 actionable items appear, and selectedCategory auto-advances from 0-count .formatNumbers.
    #expect(viewModel.actionableCategories == [.invalidContacts, .incompleteCards])
    #expect(viewModel.selectedCategory == .invalidContacts)

    viewModel.searchText = "611"
    let invalidItem = try! #require(viewModel.invalidNumberItems.first)
    viewModel.ignoreInvalidItem(invalidItem)

    // Ignoring the last invalid item hides .invalidContacts, clears stale search text, and advances to .incompleteCards.
    #expect(viewModel.actionableCategories == [.incompleteCards])
    #expect(viewModel.selectedCategory == .incompleteCards)
    #expect(!viewModel.isSearchActive)

    let ghostItem = try! #require(viewModel.incompleteCardItems.first)
    viewModel.ignoreIncompleteCardItem(ghostItem)

    // Once all categories reach 0, no tiles remain visible and AddressBookHealth reaches 100%.
    #expect(viewModel.actionableCategories.isEmpty)
    #expect(viewModel.addressBookHealth.isAllClean)
    #expect(viewModel.addressBookHealth.percentage == 100)
  }

  @MainActor
  @Test func activeSearchScopesBulkSelectionsCountsAndBatchActions() async {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()

    let aliceCard = makeTestCNContact(
      givenName: "ALICE",
      familyName: "SMITH",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550101")]
    )
    let bobCard = makeTestCNContact(
      givenName: "BOB",
      familyName: "JONES",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550102")]
    )

    store.allRecords =
      makePhoneContacts(from: aliceCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: bobCard).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    #expect(viewModel.selectedFormatCount == 2)
    #expect(viewModel.selectedCardPolishCount == 2)

    // No-match search hides visible items and drops selected counts to 0 without unchecking rows.
    viewModel.searchText = "ZzzzzNoMatch"
    #expect(!viewModel.hasVisibleItems(in: .formatNumbers))
    #expect(!viewModel.hasVisibleItems(in: .cardPolish))
    #expect(viewModel.selectedFormatCount == 0)
    #expect(viewModel.selectedCardPolishCount == 0)

    // Deselecting all under active search only unchecks matching rows, preserving off-screen rows.
    viewModel.searchText = "Alice"
    #expect(viewModel.hasVisibleItems(in: .formatNumbers))
    #expect(viewModel.selectedFormatCount == 1)
    #expect(viewModel.allPendingContactsSelected)
    viewModel.setAllPendingContactsChecked(false)
    #expect(viewModel.selectedFormatCount == 0)
    #expect(!viewModel.allPendingContactsSelected)

    viewModel.searchText = ""
    #expect(viewModel.selectedFormatCount == 1)

    // Batch save under active search saves only matching checked rows and leaves off-screen checked rows untouched.
    viewModel.setAllPendingContactsChecked(true)
    #expect(viewModel.selectedFormatCount == 2)
    viewModel.searchText = "Bob"
    #expect(viewModel.selectedFormatCount == 1)
    await viewModel.saveContacts()
    let savedFormatBatch = try! #require(store.savedFormattedBatches.last)
    #expect(savedFormatBatch.map(\.deviceContact.identifier) == [bobCard.identifier])

    viewModel.searchText = "Alice"
    #expect(viewModel.selectedCardPolishCount == 1)
    await viewModel.saveCardPolish()
    let savedPolishBatch = try! #require(store.savedModifiedBatches.last)
    #expect(savedPolishBatch.map(\.identifier) == [aliceCard.identifier])
  }

  @MainActor
  @Test func containerSwitchesRegionReevaluationAndDetailAnalyticsPreserveUIState() async {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let icloudCard = makeTestCNContact(
      givenName: "Cloud",
      familyName: "User",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550111")]
    )
    let gmailCard = makeTestCNContact(
      givenName: "Mail",
      familyName: "User",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550122")]
    )
    let localBareCard = makeTestCNContact(
      givenName: "Local",
      familyName: "Dial",
      phones: [(label: CNLabelPhoneNumberMobile, value: "415-555-0133")]
    )
    let incompleteOnlyCard = makeTestCNContact(givenName: "OnlyName", familyName: "Card")

    let icloudContainer = ContactAccountContainer(
      id: "container-icloud",
      name: "iCloud",
      type: .cardDAV,
      contactCount: 1
    )
    let gmailContainer = ContactAccountContainer(
      id: "container-gmail",
      name: "Google",
      type: .cardDAV,
      contactCount: 1
    )

    store.containers = [icloudContainer, gmailContainer]
    store.recordsByContainer = [
      icloudContainer.id: makePhoneContacts(from: icloudCard).map(StreamedContactRecord.phoneEntry),
      gmailContainer.id: makePhoneContacts(from: gmailCard).map(StreamedContactRecord.phoneEntry),
    ]
    store.allRecords =
      makePhoneContacts(from: icloudCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: gmailCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: localBareCard).map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(incompleteOnlyCard)]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )

    // 1. Switching container mid-fetch queues a follow-up reload for the newly selected container.
    store.streamDelayNanoseconds = 40_000_000
    let initialLoadTask = Task {
      await viewModel.getContacts()
    }
    try? await Task.sleep(nanoseconds: 10_000_000)
    viewModel.setSelectedContainerID(gmailContainer.id)
    await initialLoadTask.value
    while viewModel.isLoading {
      try? await Task.sleep(nanoseconds: 5_000_000)
    }

    store.streamDelayNanoseconds = 0
    #expect(viewModel.selectedContainerID == gmailContainer.id)
    #expect(viewModel.validContacts.map(\.deviceContact.identifier) == [gmailCard.identifier])

    // 2. If the selected container disappears externally, reload falls back to All Accounts immediately.
    store.containers = [icloudContainer]
    store.recordsByContainer.removeValue(forKey: gmailContainer.id)
    await viewModel.getContacts()
    #expect(viewModel.selectedContainerID == nil)
    #expect(viewModel.validContacts.count == 2)

    // 3. Unchecking a Format Numbers row survives Default Country re-evaluation.
    let icloudPhoneEntry = try! #require(
      viewModel.validContacts.first { contact in
        return contact.deviceContact.identifier == icloudCard.identifier
      }
    )
    viewModel.toggleSelection(for: icloudPhoneEntry.id)
    #expect(viewModel.selectedFormatCount == 1)

    viewModel.setDefaultCountryRegionCode("GB")
    try? await Task.sleep(nanoseconds: 40_000_000)
    let afterRegionChange = try! #require(
      viewModel.validContacts.first { contact in
        return contact.id == icloudPhoneEntry.id
      }
    )
    #expect(!afterRegionChange.isChecked)
    #expect(viewModel.selectedFormatCount == 1)

    // 4. Opening detail view on an Incomplete card does not log .viewInvalidContactDetail.
    let eventsBeforeIncompleteDetail = analytics.events.filter { event in
      return event == .viewInvalidContactDetail
    }.count
    let hydratedIncomplete = viewModel.prepareCNContactForDetailView(incompleteOnlyCard)
    #expect(hydratedIncomplete?.identifier == incompleteOnlyCard.identifier)
    let eventsAfterIncompleteDetail = analytics.events.filter { event in
      return event == .viewInvalidContactDetail
    }.count
    #expect(eventsAfterIncompleteDetail == eventsBeforeIncompleteDetail)

    // 5. Reaching All Clean clears any active search query so later items are not hidden by stale search text.
    store.allRecords = [.phonelessContact(makeTestCNContact())]
    await viewModel.getContacts()
    #expect(viewModel.actionableCategories == [.incompleteCards])
    viewModel.searchText = "Empty"
    #expect(viewModel.isSearchActive)
    let lastGhost = try! #require(viewModel.incompleteCardItems.first)
    viewModel.ignoreIncompleteCardItem(lastGhost)
    #expect(viewModel.actionableCategories.isEmpty)
    #expect(!viewModel.isSearchActive)
  }

  @Test func unifiedConstituentResolutionScansIdentifiersOnceAndFetchesImagesOnlyForMatches() {
    let unifiedA = makeTestCNContact(givenName: "Unified", familyName: "One")
    let unifiedB = makeTestCNContact(givenName: "Unified", familyName: "Two")
    let constituentA1 = makeTestCNContact(givenName: "Unified", familyName: "One", hasPhoto: true)
    let constituentA2 = makeTestCNContact(givenName: "Unified", familyName: "One")
    let constituentB1 = makeTestCNContact(givenName: "Unified", familyName: "Two", hasPhoto: true)
    let unrelated = makeTestCNContact(givenName: "Other", familyName: "Person", hasPhoto: true)

    let links: [String: Set<String>] = [
      unifiedA.identifier: [constituentA1.identifier, constituentA2.identifier],
      unifiedB.identifier: [constituentB1.identifier],
    ]
    let allRecordsByID: [String: CNContact] = [
      constituentA1.identifier: constituentA1,
      constituentA2.identifier: constituentA2,
      constituentB1.identifier: constituentB1,
      unrelated.identifier: unrelated,
    ]

    var idScanCallCount = 0
    var requestedFullFetchIDs: [[String]] = []
    let keys = ContactStoreService.bulkEnumerationKeys() + [
      CNContactImageDataKey as any CNKeyDescriptor
    ]

    let resolved = ContactStoreService.resolveConstituentsByUnifiedID(
      forUnifiedContacts: [unifiedA, unifiedB],
      keysToFetch: keys,
      isUnifiedMatch: { unified, candidateID in
        if links[unified.identifier]?.contains(candidateID) == true {
          return true
        } else {
          return false
        }
      },
      enumerateAllConstituentIDs: {
        idScanCallCount += 1
        return [
          constituentA1.identifier,
          unrelated.identifier,
          constituentA2.identifier,
          constituentB1.identifier,
        ]
      },
      fetchConstituentsMatchingIDs: { matchedIDs, _ in
        requestedFullFetchIDs.append(matchedIDs)
        return matchedIDs.compactMap { allRecordsByID[$0] }
      }
    )

    #expect(idScanCallCount == 1)
    #expect(requestedFullFetchIDs.count == 1)
    #expect(
      requestedFullFetchIDs[0] == [
        constituentA1.identifier,
        constituentA2.identifier,
        constituentB1.identifier,
      ]
    )
    #expect(!requestedFullFetchIDs[0].contains(unrelated.identifier))
    #expect(resolved[unifiedA.identifier]?.count == 2)
    #expect(resolved[unifiedB.identifier]?.count == 1)
  }

  @MainActor
  @Test func sessionUndoRemapsRecreatedContactIDsAndPopsExternallyDeletedTargets() async {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    // Step 1: Format a nameless phone card ("+14155550100" -> "+1 415-555-0100").
    let namelessOriginal = makeTestCNContact(
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550100")]
    )
    store.allRecords = makePhoneContacts(from: namelessOriginal).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    await viewModel.saveContacts()
    #expect(viewModel.undoStack.count == 1)

    // Step 2: Remove that same card from Incomplete (after checking Needs Review).
    let namelessFormatted = (namelessOriginal.mutableCopy() as! CNMutableContact)
    namelessFormatted.phoneNumbers = [
      namelessOriginal.phoneNumbers[0].settingValue(
        CNPhoneNumber(stringValue: "+1 415-555-0100")
      )
    ]
    store.allRecords = makePhoneContacts(from: namelessFormatted.copy() as! CNContact)
      .map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()
    let incompleteID = try! #require(viewModel.incompleteCardItems.first?.id)
    viewModel.toggleIncompleteCardSelection(for: incompleteID)
    await viewModel.removeSelectedIncompleteCards()
    #expect(viewModel.undoStack.count == 2)

    // Undo #1 recreates the deleted card with a brand-new CNContact.identifier -> remaps Entry 1!
    let newlyMintedID = "recreated-\(UUID().uuidString)"
    store.simulatedUndoResult = SaveOperationResult(
      succeededCount: 1,
      failedCount: 0,
      recreatedIdentifierMap: [namelessOriginal.identifier: newlyMintedID]
    )
    await viewModel.undoLastAction()
    #expect(viewModel.undoStack.count == 1)

    if case .restoreModifiedContacts(let remainingSnapshots) = viewModel.undoStack[0].operation {
      #expect(remainingSnapshots.map(\.targetIdentifier) == [newlyMintedID])
      #expect(remainingSnapshots[0].snapshot.phoneNumbers[0].value.stringValue == "+14155550100")
    } else {
      Issue.record("Expected remapped restoreModifiedContacts entry")
    }

    // If that contact is later deleted externally in iOS Contacts (missingTargetCount == 1, failedCount == 0),
    // Undo pops the unrecoverable entry and alerts the user instead of deadlocking undoStack.
    store.simulatedUndoResult = SaveOperationResult(
      succeededCount: 0,
      failedCount: 0,
      missingTargetCount: 1
    )
    await viewModel.undoLastAction()
    #expect(viewModel.undoStack.isEmpty)
    #expect(viewModel.operationErrorMessage?.contains("deleted outside Clean Dial") == true)
  }

  @Test func mergeUndoComputesOnlyNewlyDonatedGroupIdentifiersForRemoval() {
    let survivor = makeTestCNContact(givenName: "Survivor", familyName: "Card")
    let absorbed1 = makeTestCNContact(givenName: "Absorbed", familyName: "One")
    let absorbed2 = makeTestCNContact(givenName: "Absorbed", familyName: "Two")

    let mergeSnapshot = MergeGroupUndoSnapshot(
      originalSurvivor: survivor,
      survivorOriginallyHadPhoto: false,
      photoWasDonated: false,
      originalSurvivorGroupIdentifiers: ["group-family", "group-vip"],
      absorbedSnapshots: [
        DeletedContactUndoSnapshot(
          contact: absorbed1,
          imageData: nil,
          containerIdentifier: "icloud",
          groupIdentifiers: ["group-family", "group-work"]
        ),
        DeletedContactUndoSnapshot(
          contact: absorbed2,
          imageData: nil,
          containerIdentifier: "icloud",
          groupIdentifiers: ["group-work", "group-soccer"]
        ),
      ]
    )

    let groupsToRemove = ContactStoreService.donatedGroupIdentifiersToRemove(for: mergeSnapshot)
    #expect(groupsToRemove == ["group-work", "group-soccer"])
  }

  @Test func duplicateDetectorDoesNotMatchPlaceholdersZeroStringsOrShortCodesAsSharedPhones() {
    for placeholder in ["-", "N/A", "None", "000-000-0000", "*86", "611"] {
      let alice = makeTestCNContact(
        givenName: "Alice",
        familyName: "Chen",
        phones: [(label: CNLabelWork, value: placeholder)],
        emails: [(label: CNLabelWork, value: "alice@company-a.com")]
      )
      let unnamedImport = makeTestCNContact(
        phones: [(label: CNLabelWork, value: placeholder)],
        emails: [(label: CNLabelWork, value: "other@company-b.org")]
      )
      let groups = DuplicateDetector.detectGroups(
        from: [alice, unnamedImport],
        defaultRegionCode: "US"
      )
      #expect(groups.isEmpty)
    }

    // Two same-name cards that share a real email and also carry identical SIP/short-code entries
    // still deduplicate the verbatim phone entry cleanly onto the merged survivor.
    let card1 = makeTestCNContact(
      givenName: "Elena",
      familyName: "Rostova",
      phones: [(label: CNLabelWork, value: "sip:elena@rostova.org")],
      emails: [(label: CNLabelWork, value: "elena@rostova.org")]
    )
    let card2 = makeTestCNContact(
      givenName: "Elena",
      familyName: "Rostova",
      phones: [(label: CNLabelWork, value: "SIP:ELENA@ROSTOVA.ORG")],
      emails: [(label: CNLabelWork, value: "elena@rostova.org")]
    )
    let merged = try! #require(
      DuplicateDetector.detectGroups(from: [card1, card2], defaultRegionCode: "US").first
    )
    #expect(merged.confidence == .high)
    #expect(merged.mergeOperation.survivorMutableContact.phoneNumbers.count == 1)
  }

  @Test func conflictingNicknamesOnNamedPersonCardsRequireReviewInsteadOfAutoMerging() {
    let robertSenior = CNMutableContact()
    robertSenior.givenName = "Robert"
    robertSenior.familyName = "Smith"
    robertSenior.nickname = "Senior"
    robertSenior.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]

    let robertJunior = CNMutableContact()
    robertJunior.givenName = "Robert"
    robertJunior.familyName = "Smith"
    robertJunior.nickname = "Junior"
    robertJunior.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]

    let fullNamedGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [robertSenior.copy() as! CNContact, robertJunior.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(fullNamedGroup.confidence == .needsReview)
    #expect(!fullNamedGroup.isChecked)

    let surnameMom = CNMutableContact()
    surnameMom.familyName = "Smith"
    surnameMom.nickname = "Mom"
    surnameMom.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]

    let johnSon = makeTestCNContact(
      givenName: "John",
      familyName: "Smith",
      phones: [(label: CNLabelHome, value: "+1 415-555-0100")]
    )

    let surnameNicknameGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [surnameMom.copy() as! CNContact, johnSon],
        defaultRegionCode: "US"
      ).first
    )
    #expect(surnameNicknameGroup.confidence == .needsReview)
    #expect(!surnameNicknameGroup.isChecked)
  }

  @Test func winningNameOnPersonTypedBusinessCardWithNicknameMatchesSelectableIdentityAndOrgCardPreservesPersonFields() {
    let personSurvivor = makeTestCNContact(
      givenName: "Sarah",
      familyName: "Connor",
      organizationName: "Legacy Co",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0150")]
    )
    let nicknamedBusinessMutable = CNMutableContact()
    nicknamedBusinessMutable.contactType = .person
    nicknamedBusinessMutable.nickname = "Plumber"
    nicknamedBusinessMutable.organizationName = "Acme Plumbing"
    nicknamedBusinessMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0150")
      )
    ]
    let nicknamedBusinessCard = nicknamedBusinessMutable.copy() as! CNContact
    #expect(ContactMerger.selectableIdentityName(for: nicknamedBusinessCard) == "Plumber")

    let group = try! #require(
      DuplicateDetector.detectGroups(
        from: [personSurvivor, nicknamedBusinessCard],
        defaultRegionCode: "US"
      ).first
    )
    var custom = DuplicateMergeCustomization()
    custom.preferredNameSourceID = nicknamedBusinessCard.identifier
    let customized = ContactMerger.rebuildDuplicateGroup(
      group,
      with: custom,
      defaultRegionCode: "US"
    )

    #expect(customized.mergedPreview.displayName == "Plumber")
    #expect(customized.mergeOperation.survivorMutableContact.contactType == .person)
    #expect(customized.mergeOperation.survivorMutableContact.organizationName == "Acme Plumbing")
    #expect(customized.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(customized.mergeOperation.survivorMutableContact.familyName.isEmpty)
    #expect(customized.mergeOperation.survivorMutableContact.nickname == "Plumber")

    // Conversely, an .organization card with both nickname and organizationName formats as
    // "Acme Plumbing" and preserves person fields when chosen as Winning Name.
    let orgTypedBusinessMutable = nicknamedBusinessMutable.mutableCopy() as! CNMutableContact
    orgTypedBusinessMutable.contactType = .organization
    let orgTypedBusinessCard = orgTypedBusinessMutable.copy() as! CNContact
    #expect(ContactMerger.selectableIdentityName(for: orgTypedBusinessCard) == "Acme Plumbing")

    let orgGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [personSurvivor, orgTypedBusinessCard],
        defaultRegionCode: "US"
      ).first
    )
    var orgCustom = DuplicateMergeCustomization()
    orgCustom.preferredNameSourceID = orgTypedBusinessCard.identifier
    let orgCustomized = ContactMerger.rebuildDuplicateGroup(
      orgGroup,
      with: orgCustom,
      defaultRegionCode: "US"
    )

    #expect(orgCustomized.mergedPreview.displayName == "Acme Plumbing")
    #expect(orgCustomized.mergeOperation.survivorMutableContact.contactType == .organization)
    #expect(
      orgCustomized.mergeOperation.survivorMutableContact.organizationName == "Acme Plumbing"
    )
    #expect(orgCustomized.mergeOperation.survivorMutableContact.givenName == "Sarah")
    #expect(orgCustomized.mergeOperation.survivorMutableContact.familyName == "Connor")
    #expect(orgCustomized.mergeOperation.survivorMutableContact.nickname == "Plumber")
  }

  @Test func contactMergerPreservesUnresolvedLocalLandlinesBesideForeignNumbersSharingDigits() {
    // 1. Unresolved 8-digit Sydney landline ("6123 4567", candidateE164s == []) + Singapore "+65 6123 4567"
    let auCard = makeTestCNContact(
      givenName: "Alex",
      familyName: "Wong",
      phones: [(label: CNLabelHome, value: "6123 4567")],
      emails: [(label: CNLabelWork, value: "alex@wong.io")]
    )
    let sgCard = makeTestCNContact(
      givenName: "Alex",
      familyName: "Wong",
      phones: [(label: CNLabelWork, value: "+65 6123 4567")],
      emails: [(label: CNLabelWork, value: "alex@wong.io")]
    )
    let group1 = try! #require(
      DuplicateDetector.detectGroups(from: [auCard, sgCard], defaultRegionCode: "AU").first
    )
    #expect(group1.confidence == .high)
    #expect(group1.mergeOperation.survivorMutableContact.phoneNumbers.count == 2)

    // 2. 8-digit Melbourne landline ("9123 4567", local-only missing area code in AU) + "+65 9123 4567"
    // when SG is pinned (single forced-review candidate).
    let melbourneCard = makeTestCNContact(
      givenName: "Alex",
      familyName: "Wong",
      phones: [(label: CNLabelHome, value: "9123 4567")],
      emails: [(label: CNLabelWork, value: "alex@wong.io")]
    )
    let sgMobileCard = makeTestCNContact(
      givenName: "Alex",
      familyName: "Wong",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+65 9123 4567")],
      emails: [(label: CNLabelWork, value: "alex@wong.io")]
    )
    let group2 = try! #require(
      DuplicateDetector.detectGroups(
        from: [melbourneCard, sgMobileCard],
        defaultRegionCode: "AU",
        pinnedRegionCodes: ["SG"]
      ).first
    )
    #expect(group2.mergeOperation.survivorMutableContact.phoneNumbers.count == 2)
  }

  @Test func winningPhotoPickerPreservesSourceCardNumbersAndDisambiguatesSameNameCards() {
    let summaries = [
      DuplicateSourceCardSummary(
        id: "card-1",
        displayName: "John Smith",
        selectableName: "John Smith",
        organizationSummary: nil,
        phoneSummaries: ["+1 415-555-0100"],
        emailSummaries: [],
        addressSummaries: [],
        metadataBadges: ["Photo"],
        hasPhoto: true,
        isPrimarySurvivor: true
      ),
      DuplicateSourceCardSummary(
        id: "card-2",
        displayName: "John Smith",
        selectableName: "John Smith",
        organizationSummary: nil,
        phoneSummaries: ["+1 415-555-0100"],
        emailSummaries: ["john@work.io"],
        addressSummaries: [],
        metadataBadges: [],
        hasPhoto: false,
        isPrimarySurvivor: false
      ),
      DuplicateSourceCardSummary(
        id: "card-3",
        displayName: "John Smith",
        selectableName: "John Smith",
        organizationSummary: nil,
        phoneSummaries: ["+1 415-555-0100"],
        emailSummaries: [],
        addressSummaries: [],
        metadataBadges: ["Photo"],
        hasPhoto: true,
        isPrimarySurvivor: false
      ),
    ]

    let photoCards = DuplicateGroupDetailSheet.makePhotoBearingSourceCards(from: summaries)
    #expect(photoCards.map(\.cardNumber) == [1, 3])
    #expect(photoCards.map(\.menuTitle) == ["Card 1: John Smith", "Card 3: John Smith"])
    #expect(
      DuplicateGroupDetailSheet.activePhotoLabel(from: summaries, preferredPhotoSourceID: nil)
        == "Card 1: John Smith"
    )
    #expect(
      DuplicateGroupDetailSheet.activePhotoLabel(from: summaries, preferredPhotoSourceID: "card-3")
        == "Card 3: John Smith"
    )
  }

  @Test func threeAndFourDigitZeroZeroIDDPrefixesAreNotSlicedIntoWrongCountryCodes() {
    let dummyCard = makeTestCNContact(
      givenName: "Travel",
      familyName: "Desk",
      phones: [
        (label: CNLabelWork, value: "001 65 9234 5678"),
        (label: CNLabelWork, value: "002 66 2 212 3456"),
        (label: CNLabelWork, value: "0011 65 9234 5678"),
        (label: CNLabelWork, value: "001 415 555 0100"),
      ]
    )
    let sgIDDContact = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[0])
    let twIDDContact = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[1])
    let auIDDContact = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[2])
    let ukToUSContact = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[3])

    // Singapore "001" IDD -> +6592345678 (never sliced into NANP +1 659-234-5678!)
    let sgResolved = try! #require(
      CountryCodeResolver.resolve(for: sgIDDContact, defaultRegionCode: "SG")
    )
    #expect(sgResolved.confidence == .high)
    #expect(sgResolved.selectedCandidate.e164 == "+6592345678")

    // Even under US or HK default region, "001 65 9234 5678" is never auto-checked as US +1 at .high!
    let hkResolved = try! #require(
      CountryCodeResolver.resolve(for: sgIDDContact, defaultRegionCode: "HK")
    )
    #expect(hkResolved.confidence == .needsReview)
    #expect(hkResolved.selectedCandidate.e164 == "+6592345678")

    // Taiwan "002" IDD -> +6622123456 (never sliced into Lesotho +266!)
    let twResolved = try! #require(
      CountryCodeResolver.resolve(for: twIDDContact, defaultRegionCode: "TW")
    )
    #expect(twResolved.confidence == .high)
    #expect(twResolved.selectedCandidate.e164 == "+6622123456")

    // Australia "0011" IDD -> +6592345678
    let auResolved = try! #require(
      CountryCodeResolver.resolve(for: auIDDContact, defaultRegionCode: "AU")
    )
    #expect(auResolved.confidence == .high)
    #expect(auResolved.selectedCandidate.e164 == "+6592345678")

    // UK "001 415 555 0100" ("00" + "+1") still resolves cleanly to +14155550100 at .high!
    let ukResolved = try! #require(
      CountryCodeResolver.resolve(for: ukToUSContact, defaultRegionCode: "GB")
    )
    #expect(ukResolved.confidence == .high)
    #expect(ukResolved.selectedCandidate.e164 == "+14155550100")
  }

  @Test func japaneseKanjiAndFuriganaContactsDoNotAutoResolveToTaiwanInJapan() {
    // 1. Kanji name with Katakana Furigana resolves unambiguously to JP (+81) in Japan.
    let furiganaMutable = CNMutableContact()
    furiganaMutable.familyName = "山田"
    furiganaMutable.givenName = "太郎"
    furiganaMutable.phoneticFamilyName = "ヤマダ"
    furiganaMutable.phoneticGivenName = "タロウ"
    furiganaMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "04-2345-6789"))
    ]
    let furiganaCard = furiganaMutable.copy() as! CNContact
    let furiganaContact = Contact(
      deviceContact: furiganaCard,
      devicePhoneNumber: furiganaCard.phoneNumbers[0]
    )
    #expect(
      AddressBookCountryProfile.extractScriptRegions(
        from: furiganaContact.name,
        deviceContact: furiganaCard
      ) == ["JP"]
    )
    let furiganaRes = try! #require(
      CountryCodeResolver.resolve(for: furiganaContact, defaultRegionCode: "JP")
    )
    #expect(furiganaRes.confidence == .high)
    #expect(furiganaRes.selectedCandidate.regionCode == "JP")

    // 2. Pure-Kanji name without Furigana includes JP alongside Han regions so overlapping numbers
    // never auto-check Taiwan (+886) at .high confidence for a Japanese user.
    let kanjiOnlyCard = makeTestCNContact(
      givenName: "太郎",
      familyName: "山田",
      phones: [(label: CNLabelPhoneNumberMobile, value: "0922345678")]
    )
    let kanjiContact = Contact(
      deviceContact: kanjiOnlyCard,
      devicePhoneNumber: kanjiOnlyCard.phoneNumbers[0]
    )
    let kanjiRes = try! #require(
      CountryCodeResolver.resolve(for: kanjiContact, defaultRegionCode: "JP")
    )
    #expect(kanjiRes.confidence == .needsReview)
    #expect(kanjiRes.selectedCandidate.regionCode != "TW" || kanjiRes.needsReview)
  }

  @Test func cardPolishSkipsSingleFieldSplittingForFamilyFirstEastAsianNames() throws {
    let japanese = makeTestCNContact(
      givenName: "山田 太郎",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+81 90-1234-5678")]
    )
    let korean = makeTestCNContact(
      givenName: "김 민수",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+82 10-1234-5678")]
    )
    let chinese = makeTestCNContact(
      givenName: "王 小明",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+86 138 0013 8000")]
    )
    let paddedJapanese = makeTestCNContact(
      givenName: "  山田   太郎  ",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+81 90-1234-5679")]
    )

    let suggestions = CardPolishEngine.detectItems(
      from: [japanese, korean, chinese, paddedJapanese],
      defaultRegionCode: "US"
    )

    #expect(suggestions.count == 1)
    let trimmed = try #require(suggestions.first)
    #expect(trimmed.id == paddedJapanese.identifier)
    #expect(trimmed.changes.map(\.id) == ["name-space"])
    #expect(trimmed.updatedMutableContact.givenName == "山田 太郎")
    #expect(trimmed.updatedMutableContact.familyName.isEmpty)
  }

  @Test func invalidNumberAnalyzerRejectsParentheticalNotesAndUnassignedPlusCandidates() {
    for validVanity in ["(800) FLOWERS", "+1 (800) MY-APPLE"] {
      let card = makeTestCNContact(
        givenName: "Valid",
        familyName: "Vanity",
        phones: [(label: CNLabelPhoneNumberMain, value: validVanity)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      if case .convertVanity = analyzed.repairAction {
        // Expected valid vanity conversion
      } else {
        Issue.record("Expected vanity repair for \(validVanity), got \(String(describing: analyzed.repairAction))")
      }
    }

    for invalidCandidate in [
      "415-2345 (Fax)",
      "+49 30 123456 (Work)",
      "+1 200-FLOWERS",
      "+44 7911 1234 / +44 7911 123456",
    ] {
      let card = makeTestCNContact(
        givenName: "Not",
        familyName: "Vanity",
        phones: [(label: CNLabelWork, value: invalidCandidate)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
    }
  }

  @Test func invalidNumberRepairDeduplicationLeavesUntouchedSiblingDuplicatesIntact() throws {
    let card = makeTestCNContact(
      givenName: "Scoped",
      familyName: "Repair",
      phones: [
        (label: CNLabelHome, value: "+14155550199"),
        (label: CNLabelWork, value: "+14155550199"),
        (label: CNLabelOther, value: "+14155550100"),
        (label: CNLabelPhoneNumberMain, value: "415-555-0100 / 415-555-0101"),
      ]
    )

    let splitItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[3]),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    let repaired = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: splitItem))

    // Unrelated unformatted sibling duplicates (+14155550199) remain untouched, while the sibling
    // matching the newly split +1 415-555-0100 collapses cleanly with the richer Main label.
    #expect(
      repaired.phoneNumbers.map(\.value.stringValue) == [
        "+14155550199",
        "+14155550199",
        "+1 415-555-0100",
        "+1 415-555-0101",
      ]
    )
    #expect(repaired.phoneNumbers[2].label == CNLabelPhoneNumberMain)
  }

  @MainActor
  @Test func resettingDuplicateCustomizationDuringInFlightReevaluationDoesNotRestoreStaleOverride()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let richerPrimary = makeTestCNContact(
      givenName: "Jordan",
      familyName: "Taylor",
      organizationName: "Acme Labs",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0144")],
      emails: [(label: CNLabelWork, value: "jordan@acmelabs.com")]
    )
    let sparserSecondary = makeTestCNContact(
      givenName: "Jordan",
      familyName: "Taylor",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0144")]
    )

    store.allRecords =
      makePhoneContacts(from: richerPrimary).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: sparserSecondary).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    let initialGroup = try #require(viewModel.duplicateGroups.first)
    #expect(initialGroup.mergeOperation.survivorIdentifier == richerPrimary.identifier)

    var customPrimary = DuplicateMergeCustomization()
    customPrimary.preferredSurvivorID = sparserSecondary.identifier
    viewModel.updateDuplicateGroupCustomization(customPrimary, for: initialGroup.id)
    #expect(viewModel.duplicateGroups.first?.mergeOperation.survivorIdentifier == sparserSecondary.identifier)

    // Trigger an off-thread re-evaluation while customPrimary is active, then immediately reset the
    // customization on MainActor before the detached worker publishes its snapshot.
    viewModel.togglePinnedCountryRegionCode("GB")
    viewModel.updateDuplicateGroupCustomization(DuplicateMergeCustomization(), for: initialGroup.id)
    await viewModel.reevaluationTask?.value

    let settledGroup = try #require(viewModel.duplicateGroups.first)
    #expect(settledGroup.customization.isDefault)
    #expect(settledGroup.mergeOperation.survivorIdentifier == richerPrimary.identifier)
  }

  @Test func addressBookHealthSummaryUsesExactContactCardCountAndSingularGrammar() {
    let singleCardMultipleCardIssues = AddressBookHealth(
      totalContacts: 1,
      totalContactCards: 1,
      pendingFormatCount: 0,
      invalidCount: 0,
      cardPolishCount: 1,
      incompleteCardCount: 1
    )
    #expect(singleCardMultipleCardIssues.summaryText == "1 number, 1 contact • 2 items to review")

    let singleCardMultiPhones = AddressBookHealth(
      totalContacts: 2,
      totalContactCards: 1,
      pendingFormatCount: 2,
      invalidCount: 0,
      cardPolishCount: 1
    )
    #expect(singleCardMultiPhones.summaryText == "2 numbers, 1 contact • 3 items to review")
  }

  @Test func zeroZeroIDDRespectsGroupBoundariesFallsBackToPlain00AndFlagsUngroupedOverlaps() throws {
    let dummyCard = makeTestCNContact(
      givenName: "Global",
      familyName: "Traveler",
      phones: [
        (label: CNLabelWork, value: "00 44 1223 456789"),
        (label: CNLabelWork, value: "00 1 659-234-5678"),
        (label: CNLabelWork, value: "0044 1223 456789"),
        (label: CNLabelWork, value: "00 41 22 345 67 89"),
        (label: CNLabelWork, value: "00442079460958"),
        (label: CNLabelWork, value: "001442079460958"),
        (label: CNLabelWork, value: "00441223456789"),
        (label: CNLabelWork, value: "0016592345678"),
      ]
    )

    // 1. Explicit "00" group boundary must not be sliced across by SG's 3-digit "0[0-3]\d" pattern
    // ("00 44 1223 456789" -> UK +44, never Switzerland +41; "00 1 659-234-5678" -> US +1, never SG +65).
    let groupedUK = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[0])
    let sgGroupedUK = try #require(
      CountryCodeResolver.resolve(for: groupedUK, defaultRegionCode: "SG")
    )
    #expect(sgGroupedUK.confidence == .high)
    #expect(sgGroupedUK.selectedCandidate.e164 == "+441223456789")

    let groupedUS = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[1])
    let sgGroupedUS = try #require(
      CountryCodeResolver.resolve(for: groupedUS, defaultRegionCode: "SG")
    )
    #expect(sgGroupedUS.confidence == .high)
    #expect(sgGroupedUS.selectedCandidate.e164 == "+16592345678")

    // 2. "0044 1223 456789" (first group length 4) and Brazil "00 41 22 345 67 89" (0041 carrier code)
    // respect their explicit group boundaries and resolve cleanly via plain ITU "00".
    let fused0044UK = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[2])
    let sgFused0044UK = try #require(
      CountryCodeResolver.resolve(for: fused0044UK, defaultRegionCode: "SG")
    )
    #expect(sgFused0044UK.confidence == .high)
    #expect(sgFused0044UK.selectedCandidate.e164 == "+441223456789")

    let groupedSwiss = Contact(deviceContact: dummyCard, devicePhoneNumber: dummyCard.phoneNumbers[3])
    let brGroupedSwiss = try #require(
      CountryCodeResolver.resolve(for: groupedSwiss, defaultRegionCode: "BR")
    )
    #expect(brGroupedSwiss.confidence == .high)
    #expect(brGroupedSwiss.selectedCandidate.e164 == "+41223456789")

    // 3. Ungrouped ITU "00" numbers in !defaultAllowsPlain00 regions fall back to plain "00" when
    // the 3-digit carrier IDD slice fails validation ("004" -> "+42079460958" is invalid), while
    // unambiguous ungrouped carrier IDD numbers ("001" -> "+442079460958") resolve at .high.
    let ungroupedPlainUK = Contact(
      deviceContact: dummyCard,
      devicePhoneNumber: dummyCard.phoneNumbers[4]
    )
    let sgUngroupedPlainUK = try #require(
      CountryCodeResolver.resolve(for: ungroupedPlainUK, defaultRegionCode: "SG")
    )
    #expect(sgUngroupedPlainUK.confidence == .high)
    #expect(sgUngroupedPlainUK.selectedCandidate.e164 == "+442079460958")

    let ungroupedCarrierUK = Contact(
      deviceContact: dummyCard,
      devicePhoneNumber: dummyCard.phoneNumbers[5]
    )
    let sgUngroupedCarrierUK = try #require(
      CountryCodeResolver.resolve(for: ungroupedCarrierUK, defaultRegionCode: "SG")
    )
    #expect(sgUngroupedCarrierUK.confidence == .high)
    #expect(sgUngroupedCarrierUK.selectedCandidate.e164 == "+442079460958")

    // 4. Ungrouped numbers in !defaultAllowsPlain00 regions that parse validly under BOTH the
    // carrier IDD prefix and plain ITU "00" for different countries route to .needsReview.
    let ungroupedAmbiguousUKOrCH = Contact(
      deviceContact: dummyCard,
      devicePhoneNumber: dummyCard.phoneNumbers[6]
    )
    let sgAmbiguousUKOrCH = try #require(
      CountryCodeResolver.resolve(for: ungroupedAmbiguousUKOrCH, defaultRegionCode: "SG")
    )
    #expect(sgAmbiguousUKOrCH.confidence == .needsReview)
    #expect(
      Set(sgAmbiguousUKOrCH.candidates.map(\.e164)) == ["+41223456789", "+441223456789"]
    )

    let ungroupedAmbiguousSGOrUS = Contact(
      deviceContact: dummyCard,
      devicePhoneNumber: dummyCard.phoneNumbers[7]
    )
    let sgAmbiguousSGOrUS = try #require(
      CountryCodeResolver.resolve(for: ungroupedAmbiguousSGOrUS, defaultRegionCode: "SG")
    )
    #expect(sgAmbiguousSGOrUS.confidence == .needsReview)
    #expect(
      Set(sgAmbiguousSGOrUS.candidates.map(\.e164)) == ["+6592345678", "+16592345678"]
    )
  }

  @Test func cardPolishCapitalizesCompoundMacStPrefixesAndMcSurnamesSafely() throws {
    let macArthurCaps = makeTestCNContact(
      givenName: "DOUGLAS",
      familyName: "MAC ARTHUR",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0150")]
    )
    let stClairCaps = makeTestCNContact(
      givenName: "CAMILLE",
      familyName: "ST. CLAIR",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0151")]
    )
    let stClairLowerSingleField = makeTestCNContact(
      givenName: "camille st. clair",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0152")]
    )
    let stClairMixedGiven = makeTestCNContact(
      givenName: "Camille",
      familyName: "ST. CLAIR",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0153")]
    )
    let mcDonaldCaps = makeTestCNContact(
      givenName: "RONALD",
      familyName: "MCDONALD",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0154")]
    )
    let mcCarthyLower = makeTestCNContact(
      givenName: "cormac",
      familyName: "mccarthy",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0155")]
    )
    let hyphenAndApostropheMc = makeTestCNContact(
      givenName: "SEAN",
      familyName: "SMITH-MCDONALD",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0156")]
    )
    let apostropheMcPossessive = makeTestCNContact(
      givenName: "O'MCDONALD",
      familyName: "MCDONALD'S",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0157")]
    )
    let shortMcAndInitials = makeTestCNContact(
      givenName: "MC",
      familyName: "Hammer",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0158")]
    )
    let threeLetterMca = makeTestCNContact(
      givenName: "ADAM",
      familyName: "MCA",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0159")]
    )

    let items = CardPolishEngine.detectItems(
      from: [
        macArthurCaps,
        stClairCaps,
        stClairLowerSingleField,
        stClairMixedGiven,
        mcDonaldCaps,
        mcCarthyLower,
        hyphenAndApostropheMc,
        apostropheMcPossessive,
        shortMcAndInitials,
        threeLetterMca,
      ],
      defaultRegionCode: "US"
    )

    #expect(!items.contains(where: { return $0.id == shortMcAndInitials.identifier }))

    let douglas = try #require(items.first(where: { return $0.id == macArthurCaps.identifier }))
    #expect(douglas.updatedMutableContact.givenName == "Douglas")
    #expect(douglas.updatedMutableContact.familyName == "Mac Arthur")

    let camilleCaps = try #require(items.first(where: { return $0.id == stClairCaps.identifier }))
    #expect(camilleCaps.updatedMutableContact.givenName == "Camille")
    #expect(camilleCaps.updatedMutableContact.familyName == "St. Clair")

    let camilleSplit = try #require(
      items.first(where: { return $0.id == stClairLowerSingleField.identifier })
    )
    #expect(camilleSplit.needsReview)
    #expect(camilleSplit.updatedMutableContact.givenName == "Camille")
    #expect(camilleSplit.updatedMutableContact.middleName.isEmpty)
    #expect(camilleSplit.updatedMutableContact.familyName == "St. Clair")

    let camilleMixed = try #require(
      items.first(where: { return $0.id == stClairMixedGiven.identifier })
    )
    #expect(camilleMixed.updatedMutableContact.givenName == "Camille")
    #expect(camilleMixed.updatedMutableContact.familyName == "St. Clair")

    let ronald = try #require(items.first(where: { return $0.id == mcDonaldCaps.identifier }))
    #expect(ronald.updatedMutableContact.givenName == "Ronald")
    #expect(ronald.updatedMutableContact.familyName == "McDonald")

    let cormac = try #require(items.first(where: { return $0.id == mcCarthyLower.identifier }))
    #expect(cormac.updatedMutableContact.givenName == "Cormac")
    #expect(cormac.updatedMutableContact.familyName == "McCarthy")

    let sean = try #require(items.first(where: { return $0.id == hyphenAndApostropheMc.identifier }))
    #expect(sean.updatedMutableContact.givenName == "Sean")
    #expect(sean.updatedMutableContact.familyName == "Smith-McDonald")

    let oMcDonald = try #require(
      items.first(where: { return $0.id == apostropheMcPossessive.identifier })
    )
    #expect(oMcDonald.updatedMutableContact.givenName == "O'McDonald")
    #expect(oMcDonald.updatedMutableContact.familyName == "McDonald's")

    let adamMca = try #require(items.first(where: { return $0.id == threeLetterMca.identifier }))
    #expect(adamMca.updatedMutableContact.givenName == "Adam")
    #expect(adamMca.updatedMutableContact.familyName == "Mca")
  }

  @Test func duplicateMergeReconcilesPhoneticPersonNamesWithWinningAndMatchingComponents() throws {
    let sharedHomePhone = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+81 3-1234-5678"))
    ]

    // Card A (richer survivor with email): 山田 太郎 (ヤマダ タロウ), middle 健 (ケン)
    let taroMutable = CNMutableContact()
    taroMutable.familyName = "山田"
    taroMutable.middleName = "健"
    taroMutable.givenName = "太郎"
    taroMutable.phoneticFamilyName = "ヤマダ"
    taroMutable.phoneticMiddleName = "ケン"
    taroMutable.phoneticGivenName = "タロウ"
    taroMutable.phoneNumbers = sharedHomePhone
    taroMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "taro@example.jp" as NSString)
    ]
    let taroCard = taroMutable.copy() as! CNContact

    // Card B (absorbed): 山田 花子 (no phoneticFamilyName, phoneticGivenName ハナコ, no middle)
    let hanakoNoFamilyFuriganaMutable = CNMutableContact()
    hanakoNoFamilyFuriganaMutable.familyName = "山田"
    hanakoNoFamilyFuriganaMutable.givenName = "花子"
    hanakoNoFamilyFuriganaMutable.phoneticGivenName = "ハナコ"
    hanakoNoFamilyFuriganaMutable.phoneNumbers = sharedHomePhone
    let hanakoCard = hanakoNoFamilyFuriganaMutable.copy() as! CNContact

    let group = try #require(
      DuplicateDetector.detectGroups(
        from: [taroCard, hanakoCard],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(group.mergeOperation.survivorIdentifier == taroCard.identifier)
    #expect(group.mergeOperation.survivorMutableContact.givenName == "太郎")
    #expect(group.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ")

    // 1. Selecting Hanako as Winning Name uses Hanako's phoneticGivenName ("ハナコ"), clears Taro's
    // stale phoneticMiddleName ("ケン"), and does not graft phoneticFamilyName from conflicting
    // person Taro—while backfilling "ヤマダ" when a compatible surname-only "山田 [ヤマダ]" donor is
    // present.
    var hanakoWinsName = DuplicateMergeCustomization()
    hanakoWinsName.preferredNameSourceID = hanakoCard.identifier
    let customizedHanako = ContactMerger.rebuildDuplicateGroup(
      group,
      with: hanakoWinsName,
      defaultRegionCode: "JP"
    )
    #expect(customizedHanako.mergeOperation.survivorMutableContact.givenName == "花子")
    #expect(customizedHanako.mergeOperation.survivorMutableContact.middleName.isEmpty)
    #expect(customizedHanako.mergeOperation.survivorMutableContact.familyName == "山田")
    #expect(customizedHanako.mergeOperation.survivorMutableContact.phoneticGivenName == "ハナコ")
    #expect(customizedHanako.mergeOperation.survivorMutableContact.phoneticMiddleName.isEmpty)
    #expect(customizedHanako.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty)

    let compatibleSurnameFuriganaMutable = CNMutableContact()
    compatibleSurnameFuriganaMutable.familyName = "山田"
    compatibleSurnameFuriganaMutable.phoneticFamilyName = "ヤマダ"
    compatibleSurnameFuriganaMutable.phoneNumbers = sharedHomePhone
    let compatibleSurnameFuriganaCard = compatibleSurnameFuriganaMutable.copy() as! CNContact

    let threeCardFamilyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroCard, hanakoCard, compatibleSurnameFuriganaCard],
        defaultRegionCode: "JP"
      ).first
    )
    let customizedHanakoWithCompatibleDonor = ContactMerger.rebuildDuplicateGroup(
      threeCardFamilyGroup,
      with: hanakoWinsName,
      defaultRegionCode: "JP"
    )
    #expect(
      customizedHanakoWithCompatibleDonor.mergeOperation.survivorMutableContact.phoneticGivenName
        == "ハナコ"
    )
    #expect(
      customizedHanakoWithCompatibleDonor.mergeOperation.survivorMutableContact.phoneticFamilyName
        == "ヤマダ"
    )

    // 2. Selecting a Winning Name card that has NO phoneticGivenName must clear Taro's stale
    // "タロウ" rather than retaining Furigana for a different person's given name.
    let satoJiroMutable = CNMutableContact()
    satoJiroMutable.familyName = "佐藤"
    satoJiroMutable.givenName = "次郎"
    satoJiroMutable.phoneNumbers = sharedHomePhone
    let satoJiroCard = satoJiroMutable.copy() as! CNContact

    let satoGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroCard, satoJiroCard],
        defaultRegionCode: "JP"
      ).first
    )
    var jiroWinsName = DuplicateMergeCustomization()
    jiroWinsName.preferredNameSourceID = satoJiroCard.identifier
    let customizedJiro = ContactMerger.rebuildDuplicateGroup(
      satoGroup,
      with: jiroWinsName,
      defaultRegionCode: "JP"
    )
    #expect(customizedJiro.mergeOperation.survivorMutableContact.givenName == "次郎")
    #expect(customizedJiro.mergeOperation.survivorMutableContact.familyName == "佐藤")
    #expect(customizedJiro.mergeOperation.survivorMutableContact.phoneticGivenName.isEmpty)
    #expect(customizedJiro.mergeOperation.survivorMutableContact.phoneticMiddleName.isEmpty)
    #expect(customizedJiro.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty)

    // 3. Default primary-survivor merge never grafts Furigana from a conflicting person card
    // ("山田 花子 [ヤマダ ハナコ]") onto "山田 太郎" when Taro lacks Furigana, while still
    // backfilling matching familyName Furigana ("ヤマダ") from a compatible donor.
    let taroNoFuriganaMutable = CNMutableContact()
    taroNoFuriganaMutable.familyName = "山田"
    taroNoFuriganaMutable.givenName = "太郎"
    taroNoFuriganaMutable.phoneNumbers = sharedHomePhone
    taroNoFuriganaMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "taro@example.jp" as NSString)
    ]
    let taroNoFuriganaCard = taroNoFuriganaMutable.copy() as! CNContact

    let hanakoFullFuriganaMutable = CNMutableContact()
    hanakoFullFuriganaMutable.familyName = "山田"
    hanakoFullFuriganaMutable.givenName = "花子"
    hanakoFullFuriganaMutable.phoneticFamilyName = "ヤマダ"
    hanakoFullFuriganaMutable.phoneticGivenName = "ハナコ"
    hanakoFullFuriganaMutable.phoneNumbers = sharedHomePhone
    let hanakoFullFuriganaCard = hanakoFullFuriganaMutable.copy() as! CNContact

    let defaultDifferentGivenGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroNoFuriganaCard, hanakoFullFuriganaCard],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(
      defaultDifferentGivenGroup.mergeOperation.survivorIdentifier == taroNoFuriganaCard.identifier
    )
    #expect(defaultDifferentGivenGroup.mergeOperation.survivorMutableContact.givenName == "太郎")
    #expect(
      defaultDifferentGivenGroup.mergeOperation.survivorMutableContact.phoneticGivenName.isEmpty
    )
    #expect(defaultDifferentGivenGroup.mergeOperation.survivorMutableContact.familyName == "山田")
    #expect(
      defaultDifferentGivenGroup.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty
    )

    let defaultCompatibleSurnameGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroNoFuriganaCard, compatibleSurnameFuriganaCard],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(defaultCompatibleSurnameGroup.confidence == .high)
    #expect(
      defaultCompatibleSurnameGroup.mergeOperation.survivorMutableContact.phoneticFamilyName
        == "ヤマダ"
    )
  }

  @MainActor
  @Test func parenthesizedExplicitPlusNumbersParseFormatDeduplicateAndContributeToCountryProfile()
    async throws
  {
    // 1. Direct Contact.init & CountryCodeResolver explicit-plus handling across ASCII, spaced,
    // extension, and fullwidth parenthesized (+CC) inputs.
    let card = makeTestCNContact(
      givenName: "Parenthesized",
      familyName: "Plus",
      phones: [
        (label: CNLabelPhoneNumberMobile, value: "(+1) 415-555-0100"),
        (label: CNLabelWork, value: "( +44 ) 20 7946 0958 ext. 123"),
        (label: CNLabelHome, value: "(+49) 30 12345"),
        (label: CNLabelWork, value: "（＋４４） ７４００ １２３４５６"),
      ]
    )

    let usContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
    #expect(usContact.hasExplicitCountryCode)
    #expect(usContact.hasValidPhoneNumber)
    #expect(usContact.formattedPhoneNumberIfNeeded() == "+1 415-555-0100")
    #expect(CountryCodeResolver.resolve(for: usContact, defaultRegionCode: "US") == nil)

    let ukExtContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[1])
    #expect(ukExtContact.hasExplicitCountryCode)
    #expect(ukExtContact.hasValidPhoneNumber)
    #expect(ukExtContact.formattedPhoneNumberIfNeeded() == "+44 20 7946 0958 x123")

    let deContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[2])
    #expect(deContact.hasExplicitCountryCode)
    #expect(deContact.hasValidPhoneNumber)
    #expect(deContact.formattedPhoneNumberIfNeeded() == "+49 30 12345")

    let fullwidthUKContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[3])
    #expect(fullwidthUKContact.hasExplicitCountryCode)
    #expect(fullwidthUKContact.hasValidPhoneNumber)
    #expect(fullwidthUKContact.formattedPhoneNumberIfNeeded() == "+44 7400 123456")

    // 2. AddressBookCountryProfile counts regions from (+CC) numbers.
    let profile = AddressBookCountryProfile.build(
      from: [usContact, ukExtContact, deContact, fullwidthUKContact]
    )
    #expect(profile.regionCounts["US"] == 1)
    #expect(profile.regionCounts["GB"] == 2)
    #expect(profile.regionCounts["DE"] == 1)

    // 3. CardPolishEngine deduplicates (+44) against bare/plus siblings and DuplicateDetector
    // clusters (+1) against bare US numbers.
    let dupPolishCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Bennett",
      phones: [
        (label: nil, value: "(+44) 7400 123456"),
        (label: CNLabelPhoneNumberMobile, value: "07400 123456"),
      ]
    )
    let polishItems = CardPolishEngine.detectItems(
      from: [dupPolishCard],
      defaultRegionCode: "GB"
    )
    let polished = try #require(polishItems.first)
    #expect(polished.updatedMutableContact.phoneNumbers.count == 1)
    #expect(polished.updatedMutableContact.phoneNumbers[0].value.stringValue == "+44 7400 123456")
    #expect(polished.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberMobile)

    let barePeer = makeTestCNContact(
      givenName: "Parenthesized",
      familyName: "Plus",
      phones: [(label: CNLabelPhoneNumberMobile, value: "415-555-0100")]
    )
    let dupGroups = DuplicateDetector.detectGroups(
      from: [
        makeTestCNContact(
          givenName: "Parenthesized",
          familyName: "Plus",
          phones: [(label: CNLabelPhoneNumberMobile, value: "(+1) 415-555-0100")]
        ),
        barePeer,
      ],
      defaultRegionCode: "US"
    )
    #expect(dupGroups.count == 1)
    #expect(dupGroups.first?.confidence == .high)

    // 4. Malformed (+0) and (+areaCode) strings stay explicit-plus invalid (never misrouted into
    // Country Codes or domestic fallback), while (+1) vanity/multi-number repairs succeed.
    let invalidPlusCard = makeTestCNContact(
      givenName: "Malformed",
      familyName: "Plus",
      phones: [
        (label: CNLabelWork, value: "(+0) 20 7946 0958"),
        (label: CNLabelWork, value: "(+415) 555-0100"),
        (label: CNLabelWork, value: "(+1) 800-FLOWERS"),
      ]
    )
    let zeroPlus = Contact(deviceContact: invalidPlusCard, devicePhoneNumber: invalidPlusCard.phoneNumbers[0])
    #expect(zeroPlus.hasExplicitCountryCode)
    #expect(!zeroPlus.hasValidPhoneNumber)
    let zeroItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: zeroPlus,
      defaultRegionCode: "GB",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(zeroItem.diagnosis == "Invalid +0 country prefix")

    let areaPlus = Contact(deviceContact: invalidPlusCard, devicePhoneNumber: invalidPlusCard.phoneNumbers[1])
    #expect(areaPlus.hasExplicitCountryCode)
    #expect(!areaPlus.hasValidPhoneNumber)
    #expect(CountryCodeResolver.resolve(for: areaPlus, defaultRegionCode: "US") == nil)

    let vanityPlus = Contact(deviceContact: invalidPlusCard, devicePhoneNumber: invalidPlusCard.phoneNumbers[2])
    let vanityItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: vanityPlus,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(vanityItem.repairAction == .convertVanity(formatted: "+1 800-356-9377"))

    // 5. End-to-end ViewModel routing: (+CC) numbers route strictly to Format Numbers, never
    // Country Codes or Invalid Contacts.
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.allRecords = makePhoneContacts(from: card).map(StreamedContactRecord.phoneEntry)
    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.contactsNeedingFormatting.count == 4)
    #expect(viewModel.countryCodeItems.isEmpty)
    #expect(viewModel.invalidContacts.isEmpty)
  }

  @MainActor
  @Test func retryingPartiallyFailedMergeUndoIsIdempotentWithoutDuplicatingAbsorbedContacts()
    async throws
  {
    enum TestUndoError: Error {
      case containerRejected
      case survivorUpdateFailed
    }

    final class InMemoryUndoTestBackend: UndoStoreBackend {
      var storedContactsByID: [String: CNContact] = [:]
      var validContainers: Set<String> = ["icloud", "readonly-exchange"]
      var rejectedAddContainers: Set<String> = []
      var failingDefaultContainerGivenNames: Set<String> = []
      var failingSurvivorIDs: Set<String> = []
      var atomicAlwaysThrows = false
      var mintedCounter = 0
      var addedContactHistory: [(mintedID: String, department: String, containerID: String?)] = []
      var removedDonatedGroupsBySurvivor: [String: [String]] = [:]

      func fetchStoredContact(
        withIdentifier identifier: String,
        keysToFetch: [any CNKeyDescriptor]
      ) -> CNContact? {
        return storedContactsByID[identifier]
      }

      func validContainerIdentifiers() -> Set<String> {
        return validContainers
      }

      func addContact(
        _ mutable: CNMutableContact,
        toContainerWithIdentifier containerIdentifier: String?
      ) throws -> String {
        if let containerIdentifier, rejectedAddContainers.contains(containerIdentifier) {
          throw TestUndoError.containerRejected
        }

        if containerIdentifier == nil
          && failingDefaultContainerGivenNames.contains(mutable.departmentName)
        {
          throw TestUndoError.containerRejected
        }

        mintedCounter += 1
        let newID = "minted-\(mintedCounter)-\(mutable.departmentName)"
        storedContactsByID[newID] = (mutable.copy() as? CNContact) ?? mutable
        addedContactHistory.append(
          (mintedID: newID, department: mutable.departmentName, containerID: containerIdentifier)
        )
        return newID
      }

      func updateContact(_ mutable: CNMutableContact) throws {
        if failingSurvivorIDs.contains(mutable.identifier) {
          throw TestUndoError.survivorUpdateFailed
        }

        storedContactsByID[mutable.identifier] = (mutable.copy() as? CNContact) ?? mutable
      }

      func executeAtomicMergeRevert(
        adding additions: [(mutable: CNMutableContact, containerIdentifier: String?)],
        updating survivorMutable: CNMutableContact
      ) throws -> [String] {
        if atomicAlwaysThrows || failingSurvivorIDs.contains(survivorMutable.identifier) {
          throw TestUndoError.survivorUpdateFailed
        }

        for addition in additions {
          if let cid = addition.containerIdentifier, rejectedAddContainers.contains(cid) {
            throw TestUndoError.containerRejected
          }
        }

        var mintedIDs: [String] = []
        for addition in additions {
          mintedCounter += 1
          let newID = "minted-\(mintedCounter)-\(addition.mutable.departmentName)"
          storedContactsByID[newID] =
            (addition.mutable.copy() as? CNContact) ?? addition.mutable
          addedContactHistory.append(
            (
              mintedID: newID,
              department: addition.mutable.departmentName,
              containerID: addition.containerIdentifier
            )
          )
          mintedIDs.append(newID)
        }

        storedContactsByID[survivorMutable.identifier] =
          (survivorMutable.copy() as? CNContact) ?? survivorMutable
        return mintedIDs
      }

      func restoreGroupMemberships(
        _ groupIdentifiers: [String],
        forAddedContact mutable: CNMutableContact
      ) {}

      func resolveUnifiedIdentifier(forNewIdentifier firstNewID: String) -> String {
        return firstNewID
      }

      func removeDonatedGroupMemberships(
        _ groupIdentifiers: [String],
        fromSurvivor liveSurvivor: CNContact,
        survivorIdentifier: String
      ) {
        removedDonatedGroupsBySurvivor[survivorIdentifier] = groupIdentifiers
      }
    }

    func makeCardWithDepartment(
      given: String,
      family: String,
      phone: String,
      emails: [String],
      org: String = "",
      jobTitle: String = "",
      department: String
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.givenName = given
      mutable.familyName = family
      mutable.organizationName = org
      mutable.jobTitle = jobTitle
      mutable.departmentName = department
      mutable.phoneNumbers = [
        CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))
      ]
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      return mutable.copy() as! CNContact
    }

    // Group 1: Survivor S1 + absorbed A1; Group 2: Survivor S2 + absorbed B1 & B2.
    let s1Orig = makeCardWithDepartment(
      given: "Alice",
      family: "One",
      phone: "+1 415-555-0101",
      emails: ["alice@primary.com"],
      org: "Acme",
      jobTitle: "Lead",
      department: "PrimaryS1"
    )
    let a1Orig = makeCardWithDepartment(
      given: "Alice",
      family: "One",
      phone: "+1 415-555-0101",
      emails: ["alice1@work.com"],
      department: "AbsorbedA1"
    )
    let s2Orig = makeCardWithDepartment(
      given: "Bob",
      family: "Two",
      phone: "+1 415-555-0102",
      emails: ["bob@primary.com"],
      org: "Acme",
      jobTitle: "Lead",
      department: "PrimaryS2"
    )
    let b1Orig = makeCardWithDepartment(
      given: "Bob",
      family: "Two",
      phone: "+1 415-555-0102",
      emails: ["bob1@work.com"],
      department: "AbsorbedB1"
    )
    let b2Orig = makeCardWithDepartment(
      given: "Bob",
      family: "Two",
      phone: "+1 415-555-0102",
      emails: ["bob2@home.com"],
      department: "AbsorbedB2"
    )

    let backend = InMemoryUndoTestBackend()
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.customUndoHandler = { operation in
      return ContactStoreService.executeUndoOperation(operation, in: backend)
    }

    store.customDeletedSnapshotsByID = [
      b1Orig.identifier: (containerID: "readonly-exchange", groupIDs: ["donated-group-b1"]),
      b2Orig.identifier: (containerID: "readonly-exchange", groupIDs: ["donated-group-b2"]),
    ]

    store.allRecords =
      [s1Orig, a1Orig, s2Orig, b1Orig, b2Orig]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.duplicateGroups.count == 2)

    // Merge both duplicate groups in one batch.
    await viewModel.mergeSelectedDuplicates()
    #expect(viewModel.undoStack.count == 1)

    // Populate backend with post-merge live survivors S1 and S2 (absorbed cards were deleted).
    for op in store.mergedBatches.last ?? [] {
      backend.storedContactsByID[op.survivorIdentifier] =
        (op.survivorMutableContact.copy() as? CNContact) ?? op.survivorMutableContact
    }

    // Attempt #1: Group 1 succeeds atomically; Group 2's container "readonly-exchange" rejects
    // atomic add, B1 succeeds via default-container fallback (minting a brand-new ID), while S2's
    // survivor update fails!
    backend.rejectedAddContainers = ["readonly-exchange"]
    backend.failingSurvivorIDs = [s2Orig.identifier]

    await viewModel.undoLastAction()

    // Group 1 was pruned from undoStack[0], leaving ONLY Group 2 with B1's newly minted active ID!
    #expect(viewModel.operationErrorMessage != nil)
    let retainedEntry = try #require(viewModel.undoStack.first)
    if case .revertDuplicateMerges(let remainingMerges) = retainedEntry.operation {
      #expect(remainingMerges.count == 1)
      #expect(remainingMerges[0].survivorTargetIdentifier == s2Orig.identifier)
      let remappedB1 = try #require(
        remainingMerges[0].absorbedSnapshots.first(where: {
          return $0.contact.identifier == b1Orig.identifier
        })
      )
      #expect(remappedB1.activeContactIdentifier != b1Orig.identifier)
      #expect(remappedB1.activeContactIdentifier.hasSuffix("-AbsorbedB1"))
      let remappedB2 = try #require(
        remainingMerges[0].absorbedSnapshots.first(where: {
          return $0.contact.identifier == b2Orig.identifier
        })
      )
      #expect(remappedB2.activeContactIdentifier != b2Orig.identifier)
      #expect(remappedB2.activeContactIdentifier.hasSuffix("-AbsorbedB2"))
    } else {
      Issue.record("Expected retained revertDuplicateMerges entry for failed Group 2")
    }

    // Attempt #2: S2 becomes writable and user retries Undo. Group 1 is NEVER re-run, B1 and B2
    // are NEVER duplicated, S2 is reverted, donated groups from B1 & B2 are stripped, and
    // undoStack[0] pops cleanly!
    backend.failingSurvivorIDs = []
    viewModel.operationErrorMessage = nil

    await viewModel.undoLastAction()

    #expect(viewModel.operationErrorMessage == nil)
    #expect(viewModel.undoStack.isEmpty)
    #expect(backend.addedContactHistory.count == 3)
    #expect(
      Set(backend.addedContactHistory.map(\.department)) == [
        "AbsorbedA1",
        "AbsorbedB1",
        "AbsorbedB2",
      ]
    )
    #expect(
      Set(backend.removedDonatedGroupsBySurvivor[s2Orig.identifier] ?? []) == [
        "donated-group-b1",
        "donated-group-b2",
      ]
    )
    #expect(
      backend.storedContactsByID[s2Orig.identifier]?.emailAddresses.map { String($0.value) } == [
        "bob@primary.com"
      ]
    )
  }

  @Test func givenOnlyAndSurnameOnlyOrPrefixedSingleTokenContactsRequireReviewWhenSharingPhone()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0188"))
    ]

    // 1. "Dr. Thomas" (surname-only with honorific prefix) + "Thomas" (given-name-only) sharing a
    // phone routes to Needs Review (unchecked) rather than auto-checked Ready to Merge.
    let drThomasMutable = CNMutableContact()
    drThomasMutable.namePrefix = "Dr."
    drThomasMutable.familyName = "Thomas"
    drThomasMutable.phoneNumbers = sharedPhone
    let drThomasCard = drThomasMutable.copy() as! CNContact

    let givenThomasCard = makeTestCNContact(
      givenName: "Thomas",
      familyName: "",
      phones: [(label: CNLabelHome, value: "+1 415-555-0188")]
    )

    let drVsGivenGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drThomasCard, givenThomasCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(drVsGivenGroup.confidence == .needsReview)
    #expect(!drVsGivenGroup.isChecked)

    // 2. Unprefixed given-name-only ("Thomas", "") vs surname-only ("", "Thomas") sharing a phone
    // or email also routes to Needs Review, and does NOT falsely cluster when contact points differ.
    let surnameOnlyThomas = makeTestCNContact(
      givenName: "",
      familyName: "Thomas",
      phones: [(label: CNLabelHome, value: "+1 415-555-0188")]
    )
    let swappedRoleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [givenThomasCard, surnameOnlyThomas],
        defaultRegionCode: "US"
      ).first
    )
    #expect(swappedRoleGroup.confidence == .needsReview)
    #expect(!swappedRoleGroup.isChecked)

    let unrelatedGivenThomas = makeTestCNContact(
      givenName: "Thomas",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0101")]
    )
    let unrelatedSurnameThomas = makeTestCNContact(
      givenName: "",
      familyName: "Thomas",
      phones: [(label: CNLabelWork, value: "+1 650-555-0199")]
    )
    #expect(
      DuplicateDetector.detectGroups(
        from: [unrelatedGivenThomas, unrelatedSurnameThomas],
        defaultRegionCode: "US"
      ).isEmpty
    )

    // 3. Two surname-only cards where one carries an honorific prefix ("Dr. Thomas" vs
    // surname-only "Thomas") or two given-only cards where one carries "Dr." also require review.
    let drVsSurnameGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drThomasCard, surnameOnlyThomas],
        defaultRegionCode: "US"
      ).first
    )
    #expect(drVsSurnameGroup.confidence == .needsReview)
    #expect(!drVsSurnameGroup.isChecked)

    let drGivenThomasMutable = CNMutableContact()
    drGivenThomasMutable.namePrefix = "Dr."
    drGivenThomasMutable.givenName = "Thomas"
    drGivenThomasMutable.phoneNumbers = sharedPhone
    let drGivenThomasCard = drGivenThomasMutable.copy() as! CNContact

    let drGivenGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drGivenThomasCard, givenThomasCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(drGivenGroup.confidence == .needsReview)
    #expect(!drGivenGroup.isChecked)
  }

  @MainActor
  @Test func liveSearchMatchesPhoneExtensionsAcrossFormatCountryCodesDuplicatesAndInvalid()
    async throws
  {
    let usExtensionFormatCard = makeTestCNContact(
      givenName: "Support",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "+1 (800) 555-0199 ext. 1234")]
    )
    let ukExtensionFormatCard = makeTestCNContact(
      givenName: "London",
      familyName: "Office",
      phones: [(label: CNLabelWork, value: "+44 (20) 7946 0958 x42")]
    )
    let nonExtension1234Card = makeTestCNContact(
      givenName: "Subscriber",
      familyName: "Overlap",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 (415) 512-3400")]
    )
    let bareExtensionCard = makeTestCNContact(
      givenName: "Local",
      familyName: "Branch",
      phones: [(label: CNLabelWork, value: "415-555-0177 ext. 5678")]
    )

    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.allRecords =
      [usExtensionFormatCard, ukExtensionFormatCard, nonExtension1234Card, bareExtensionCard]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()

    #expect(viewModel.contactsNeedingFormatting.count == 3)
    #expect(viewModel.countryCodeItems.count == 1)

    // 1. "ext 1234" and "x 1234" match "+1 (800) 555-0199 ext. 1234" without matching
    // "+1 (415) 512-3400" (whose subscriber digits happen to contain "1234" without an extension).
    viewModel.searchText = "ext 1234"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["Support Desk"])

    viewModel.searchText = "x 1234"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["Support Desk"])

    // 2. Combined phone + extension digit query matches only the exact phone+extension pair.
    viewModel.searchText = "800-555-0199 ext 1234"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["Support Desk"])

    viewModel.searchText = "800-555-0199 ext 9999"
    #expect(viewModel.filteredContactsNeedingFormatting.isEmpty)

    // 3. Short 2-digit explicit extension queries ("ext 42", "x 42") match "+44 (20) 7946 0958 x42".
    viewModel.searchText = "ext 42"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["London Office"])

    // 4. Plain digit query ("1234") matches both extension digits and subscriber digits, and
    // Country Codes items also match "ext 5678" / "x 5678".
    viewModel.searchText = "1234"
    #expect(viewModel.filteredContactsNeedingFormatting.count == 2)

    viewModel.searchText = "x 5678"
    #expect(viewModel.filteredReadyCountryCodeItems.map(\.contact.name) == ["Local Branch"])
  }

  @Test func ukEmailDomainsRenderDotUKReasonTagWhileResolvingToGBDeterministically() throws {
    // 1. .co.uk and .uk emails resolve to ISO region "GB" (+44) and display ".uk email domain"
    // rather than a nonexistent ".gb email domain" tag.
    let coUkCard = makeTestCNContact(
      givenName: "Oliver",
      familyName: " Bennett",
      phones: [(label: CNLabelPhoneNumberMobile, value: "07400123456")],
      emails: [(label: CNLabelWork, value: "oliver@agency.co.uk")]
    )
    let coUkContact = Contact(deviceContact: coUkCard, devicePhoneNumber: coUkCard.phoneNumbers[0])
    let coUkResolved = try #require(
      CountryCodeResolver.resolve(for: coUkContact, defaultRegionCode: "US")
    )
    #expect(coUkResolved.confidence == .high)
    #expect(coUkResolved.selectedCandidate.regionCode == "GB")
    #expect(coUkResolved.selectedCandidate.e164 == "+447400123456")
    #expect(coUkResolved.selectedCandidate.reason == ".uk email domain")

    // 2. When a card carries both a legacy .gb email and a .uk email in either order, ".uk" is
    // chosen deterministically; a card with only .gb renders ".gb email domain".
    let gbThenUkCard = makeTestCNContact(
      givenName: "Harriet",
      familyName: "Jones",
      phones: [(label: CNLabelPhoneNumberMobile, value: "07400654321")],
      emails: [
        (label: CNLabelOther, value: "harriet@archive.gov.gb"),
        (label: CNLabelWork, value: "harriet@nhs.uk"),
      ]
    )
    let ukThenGbCard = makeTestCNContact(
      givenName: "Harriet",
      familyName: "Jones",
      phones: [(label: CNLabelPhoneNumberMobile, value: "07400654321")],
      emails: [
        (label: CNLabelWork, value: "harriet@nhs.uk"),
        (label: CNLabelOther, value: "harriet@archive.gov.gb"),
      ]
    )
    let gbOnlyCard = makeTestCNContact(
      givenName: "Archive",
      familyName: "Desk",
      phones: [(label: CNLabelPhoneNumberMobile, value: "07400654322")],
      emails: [(label: CNLabelWork, value: "desk@archive.gov.gb")]
    )

    let gbThenUkRes = try #require(
      CountryCodeResolver.resolve(
        for: Contact(deviceContact: gbThenUkCard, devicePhoneNumber: gbThenUkCard.phoneNumbers[0]),
        defaultRegionCode: "US"
      )
    )
    let ukThenGbRes = try #require(
      CountryCodeResolver.resolve(
        for: Contact(deviceContact: ukThenGbCard, devicePhoneNumber: ukThenGbCard.phoneNumbers[0]),
        defaultRegionCode: "US"
      )
    )
    let gbOnlyRes = try #require(
      CountryCodeResolver.resolve(
        for: Contact(deviceContact: gbOnlyCard, devicePhoneNumber: gbOnlyCard.phoneNumbers[0]),
        defaultRegionCode: "US"
      )
    )

    #expect(gbThenUkRes.selectedCandidate.reason == ".uk email domain")
    #expect(ukThenGbRes.selectedCandidate.reason == ".uk email domain")
    #expect(gbOnlyRes.selectedCandidate.reason == ".gb email domain")
  }

  @Test
  func groupedCarrierIDDDoesNotSliceCallingCodeMidGroupAndFlagsAlignedPlain00Ambiguity() throws {
    let card = makeTestCNContact(
      givenName: "Carrier",
      familyName: "IDD",
      phones: [
        (label: CNLabelWork, value: "001 (646) 556-7890"),
        (label: CNLabelWork, value: "001 (659) 234-5678"),
        (label: CNLabelWork, value: "007 495 123-45-67"),
        (label: CNLabelWork, value: "001 507 234 5678"),
        (label: CNLabelWork, value: "0011 (646) 556-7890"),
      ]
    )

    // 1. Grouped carrier-IDD candidates in SG/KR ("001") and CO ("007") must not slice +64, +65,
    // or +49 mid-group out of "(646)", "(659)", or "495"—allowing aligned plain ITU "00" (+1 / +7)
    // to resolve cleanly at .high confidence.
    let nyContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
    for region in ["SG", "KR"] {
      let resolved = try #require(
        CountryCodeResolver.resolve(for: nyContact, defaultRegionCode: region)
      )
      #expect(resolved.confidence == .high)
      #expect(resolved.selectedCandidate.e164 == "+16465567890")
    }

    let alContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[1])
    for region in ["SG", "KR"] {
      let resolved = try #require(
        CountryCodeResolver.resolve(for: alContact, defaultRegionCode: region)
      )
      #expect(resolved.confidence == .high)
      #expect(resolved.selectedCandidate.e164 == "+16592345678")
    }

    let moscowContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[2])
    let coResolved = try #require(
      CountryCodeResolver.resolve(for: moscowContact, defaultRegionCode: "CO")
    )
    #expect(coResolved.confidence == .high)
    #expect(coResolved.selectedCandidate.e164 == "+74951234567")

    // 2. When a grouped input in a !defaultAllowsPlain00 region is group-aligned and valid under
    // BOTH the carrier IDD ("001" + Panama +507) and plain ITU "00" ("00" + US +1 507), route the
    // genuine ambiguity to .needsReview instead of silently auto-checking Panama at .high.
    let panamaOrUSContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[3])
    for region in ["SG", "KR"] {
      let resolved = try #require(
        CountryCodeResolver.resolve(for: panamaOrUSContact, defaultRegionCode: region)
      )
      #expect(resolved.confidence == .needsReview)
      #expect(Set(resolved.candidates.map(\.e164)) == ["+5072345678", "+15072345678"])
    }

    // 3. 4-digit carrier IDD ("0011" in AU) also refuses to slice +64 mid-group out of "(646)".
    let auMidGroupContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[4])
    let auMidGroupResolved = CountryCodeResolver.resolve(
      for: auMidGroupContact,
      defaultRegionCode: "AU"
    )
    #expect(auMidGroupResolved?.selectedCandidate.e164 != "+6465567890")
  }

  @Test
  func invalidNumberAnalyzerStripsUnparenthesizedLabelsWithoutVanityDigitCorruption() throws {
    // 1. Incomplete numbers with unparenthesized label notes ("415-2345 Fax", "415-234 Work", etc.)
    // must never translate label letters into bogus keypad digits.
    for incompleteLabeled in [
      "415-2345 Fax",
      "415-234 Work",
      "415-234 Home",
      "415-234 Cell",
      "415-234 Main",
      "415-2345 Tel",
      "415-23 Office",
      "415-23 Mobile",
      "415-23 Direct",
      "415-234 Pager",
      "415-234 Phone",
    ] {
      let card = makeTestCNContact(
        givenName: "Incomplete",
        familyName: "Labeled",
        phones: [(label: CNLabelWork, value: incompleteLabeled)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.proposedPreview == nil)
    }

    // 2. Complete valid numbers with unparenthesized trailing or leading label annotations strip
    // the label cleanly ("Use +49 30 123456", "Use +49 30 12345") instead of appending keypad digits.
    let deAnnotatedCard = makeTestCNContact(
      givenName: "Berlin",
      familyName: "Office",
      phones: [
        (label: CNLabelPhoneNumberWorkFax, value: "+49 30 123456 Fax"),
        (label: CNLabelWork, value: "+49 30 12345 Work"),
        (label: CNLabelWork, value: "Tel: +49 30 123456"),
        (label: CNLabelWork, value: "Work Fax: 030 123456"),
      ]
    )

    let deFaxItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: deAnnotatedCard, devicePhoneNumber: deAnnotatedCard.phoneNumbers[0]),
      defaultRegionCode: "DE",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(deFaxItem.proposedPreview == "+49 30 123456")
    #expect(deFaxItem.repairAction == .stripLabelAnnotation(formatted: "+49 30 123456"))
    #expect(deFaxItem.repairAction?.actionButtonTitle == "Use +49 30 123456")
    let repairedDeFax = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: deFaxItem))
    #expect(repairedDeFax.phoneNumbers[0].value.stringValue == "+49 30 123456")

    let deWorkItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: deAnnotatedCard, devicePhoneNumber: deAnnotatedCard.phoneNumbers[1]),
      defaultRegionCode: "DE",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(deWorkItem.proposedPreview == "+49 30 12345")
    #expect(deWorkItem.repairAction == .stripLabelAnnotation(formatted: "+49 30 12345"))
    #expect(deWorkItem.repairAction?.actionButtonTitle == "Use +49 30 12345")

    let deLeadingTelItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: deAnnotatedCard, devicePhoneNumber: deAnnotatedCard.phoneNumbers[2]),
      defaultRegionCode: "DE",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(deLeadingTelItem.repairAction == .stripLabelAnnotation(formatted: "+49 30 123456"))

    let deDomesticLabeledItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: deAnnotatedCard, devicePhoneNumber: deAnnotatedCard.phoneNumbers[3]),
      defaultRegionCode: "DE",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(deDomesticLabeledItem.repairAction == .stripLabelAnnotation(formatted: "+49 30 123456"))

    // 3. Genuine vanity numbers continue to detect and repair properly.
    let vanityCases: [(raw: String, expected: String)] = [
      ("1-800-FLOWERS", "+1 800-356-9377"),
      ("(800) 555-CARS", "+1 800-555-2277"),
      ("1-888-NEW-CARS", "+1 888-639-2277"),
    ]
    for vanityCase in vanityCases {
      let card = makeTestCNContact(
        givenName: "Genuine",
        familyName: "Vanity",
        phones: [(label: CNLabelPhoneNumberMain, value: vanityCase.raw)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == .convertVanity(formatted: vanityCase.expected))
    }
  }

  @Test
  func contactMergerBlocksConflictingPersonNameGraftingAndResetsWinningNameMetadata() throws {
    let sharedPhone = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]

    // 1. Survivor "Robert Smith" + absorbed "Dr. Sarah Marie Smith Jr." (nickname "Sally",
    // previousFamilyName "Jones") never grafts Sarah's prefix, middle, suffix, nickname, or
    // previousFamilyName onto Robert.
    let robertMutable = CNMutableContact()
    robertMutable.givenName = "Robert"
    robertMutable.familyName = "Smith"
    robertMutable.phoneNumbers = sharedPhone
    robertMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "robert@smith.io" as NSString),
      CNLabeledValue(label: CNLabelWork, value: "rsmith@corp.io" as NSString),
    ]
    let robertCard = robertMutable.copy() as! CNContact

    let sarahMutable = CNMutableContact()
    sarahMutable.namePrefix = "Dr."
    sarahMutable.givenName = "Sarah"
    sarahMutable.middleName = "Marie"
    sarahMutable.familyName = "Smith"
    sarahMutable.nameSuffix = "Jr."
    sarahMutable.nickname = "Sally"
    sarahMutable.previousFamilyName = "Jones"
    sarahMutable.phoneNumbers = sharedPhone
    let sarahCard = sarahMutable.copy() as! CNContact

    let robertSarahGroup = try #require(
      DuplicateDetector.detectGroups(from: [robertCard, sarahCard], defaultRegionCode: "US").first
    )
    #expect(robertSarahGroup.confidence == .needsReview)
    #expect(robertSarahGroup.mergeOperation.survivorIdentifier == robertCard.identifier)
    let mergedRobert = robertSarahGroup.mergeOperation.survivorMutableContact
    #expect(mergedRobert.namePrefix.isEmpty)
    #expect(mergedRobert.givenName == "Robert")
    #expect(mergedRobert.middleName.isEmpty)
    #expect(mergedRobert.familyName == "Smith")
    #expect(mergedRobert.nameSuffix.isEmpty)
    #expect(mergedRobert.nickname.isEmpty)
    #expect(mergedRobert.previousFamilyName.isEmpty)

    // 2. When Sarah is the richer primary survivor and the user selects Robert as Winning Name,
    // Sarah's stale nickname ("Sally") and previousFamilyName ("Jones") are cleared, while any
    // compatible same-person donor ("R. Smith" with nickname "Rob", previousFamilyName "Miller")
    // still backfills cleanly.
    let richSarahMutable = sarahMutable.mutableCopy() as! CNMutableContact
    richSarahMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "sarah@smith.io" as NSString),
      CNLabeledValue(label: CNLabelWork, value: "dr.sarah@hospital.org" as NSString),
    ]
    richSarahMutable.imageData = Data([0x89, 0x50])
    let richSarahCard = richSarahMutable.copy() as! CNContact

    let plainRobertCard = makeTestCNContact(
      givenName: "Robert",
      familyName: "Smith",
      phones: [(label: CNLabelHome, value: "+1 415-555-0100")]
    )

    let sarahSurvivorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [richSarahCard, plainRobertCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(sarahSurvivorGroup.mergeOperation.survivorIdentifier == richSarahCard.identifier)

    var robertWinsName = DuplicateMergeCustomization()
    robertWinsName.preferredNameSourceID = plainRobertCard.identifier
    let customizedRobertOnly = ContactMerger.rebuildDuplicateGroup(
      sarahSurvivorGroup,
      with: robertWinsName,
      defaultRegionCode: "US"
    )
    let robertFromSarah = customizedRobertOnly.mergeOperation.survivorMutableContact
    #expect(robertFromSarah.namePrefix.isEmpty)
    #expect(robertFromSarah.givenName == "Robert")
    #expect(robertFromSarah.middleName.isEmpty)
    #expect(robertFromSarah.familyName == "Smith")
    #expect(robertFromSarah.nameSuffix.isEmpty)
    #expect(robertFromSarah.nickname.isEmpty)
    #expect(robertFromSarah.previousFamilyName.isEmpty)

    let initialRobertDonorMutable = CNMutableContact()
    initialRobertDonorMutable.givenName = "R."
    initialRobertDonorMutable.familyName = "Smith"
    initialRobertDonorMutable.nickname = "Rob"
    initialRobertDonorMutable.previousFamilyName = "Miller"
    initialRobertDonorMutable.phoneNumbers = sharedPhone
    let initialRobertDonor = initialRobertDonorMutable.copy() as! CNContact

    let threeCardGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [richSarahCard, plainRobertCard, initialRobertDonor],
        defaultRegionCode: "US"
      ).first
    )
    let customizedWithCompatibleDonor = ContactMerger.rebuildDuplicateGroup(
      threeCardGroup,
      with: robertWinsName,
      defaultRegionCode: "US"
    )
    let robertWithCompatible = customizedWithCompatibleDonor.mergeOperation.survivorMutableContact
    #expect(robertWithCompatible.givenName == "Robert")
    #expect(robertWithCompatible.familyName == "Smith")
    #expect(robertWithCompatible.nickname == "Rob")
    #expect(robertWithCompatible.previousFamilyName == "Miller")

    // 3. Given-only "Alice" + "Bob Jones" never fabricates "Alice Jones", and given-only "Thomas"
    // + surname-only "Dr. Thomas" never fabricates "Dr. Thomas Thomas" in either survivor order.
    let aliceRich = makeTestCNContact(
      givenName: "Alice",
      familyName: "",
      phones: [(label: CNLabelHome, value: "+1 415-555-0100")],
      emails: [
        (label: CNLabelHome, value: "alice@home.io"),
        (label: CNLabelWork, value: "alice@work.io"),
      ],
      hasPhoto: true
    )
    let bobJones = makeTestCNContact(
      givenName: "Bob",
      familyName: "Jones",
      phones: [(label: CNLabelHome, value: "+1 415-555-0100")]
    )
    let aliceBobGroup = try #require(
      DuplicateDetector.detectGroups(from: [aliceRich, bobJones], defaultRegionCode: "US").first
    )
    #expect(aliceBobGroup.mergeOperation.survivorIdentifier == aliceRich.identifier)
    #expect(aliceBobGroup.mergeOperation.survivorMutableContact.givenName == "Alice")
    #expect(aliceBobGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)

    let thomasGivenRich = makeTestCNContact(
      givenName: "Thomas",
      familyName: "",
      phones: [(label: CNLabelHome, value: "+1 415-555-0100")],
      emails: [(label: CNLabelHome, value: "thomas@home.io")]
    )
    let drThomasSurnameMutable = CNMutableContact()
    drThomasSurnameMutable.namePrefix = "Dr."
    drThomasSurnameMutable.familyName = "Thomas"
    drThomasSurnameMutable.phoneNumbers = sharedPhone
    let drThomasSurname = drThomasSurnameMutable.copy() as! CNContact

    let thomasFirstGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [thomasGivenRich, drThomasSurname],
        defaultRegionCode: "US"
      ).first
    )
    #expect(thomasFirstGroup.mergeOperation.survivorMutableContact.namePrefix.isEmpty)
    #expect(thomasFirstGroup.mergeOperation.survivorMutableContact.givenName == "Thomas")
    #expect(thomasFirstGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)

    var drThomasSurvivor = DuplicateMergeCustomization()
    drThomasSurvivor.preferredSurvivorID = drThomasSurname.identifier
    let drThomasFirstGroup = ContactMerger.rebuildDuplicateGroup(
      thomasFirstGroup,
      with: drThomasSurvivor,
      defaultRegionCode: "US"
    )
    #expect(drThomasFirstGroup.mergeOperation.survivorMutableContact.namePrefix == "Dr.")
    #expect(drThomasFirstGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(drThomasFirstGroup.mergeOperation.survivorMutableContact.familyName == "Thomas")

    // 4. Genuine same-person cards ("John" + "John Doe", "J. Doe" + "John M. Doe Jr.") enrich
    // losslessly across all compatible person-name fields.
    let johnGivenRich = makeTestCNContact(
      givenName: "John",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0170")],
      emails: [(label: CNLabelWork, value: "john@doe.io")]
    )
    let johnDoe = makeTestCNContact(
      givenName: "John",
      familyName: "Doe",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0170")]
    )
    let johnEnriched = try #require(
      DuplicateDetector.detectGroups(from: [johnGivenRich, johnDoe], defaultRegionCode: "US").first
    ).mergeOperation.survivorMutableContact
    #expect(johnEnriched.givenName == "John")
    #expect(johnEnriched.familyName == "Doe")

    let jDoeJrRichMutable = CNMutableContact()
    jDoeJrRichMutable.givenName = "J."
    jDoeJrRichMutable.familyName = "Doe"
    jDoeJrRichMutable.nameSuffix = "Jr."
    jDoeJrRichMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0171")
      )
    ]
    jDoeJrRichMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "jdoe@home.io" as NSString),
      CNLabeledValue(label: CNLabelWork, value: "jdoe@work.io" as NSString),
    ]
    let jDoeJrRich = jDoeJrRichMutable.copy() as! CNContact

    let johnMDoeJrMutable = CNMutableContact()
    johnMDoeJrMutable.namePrefix = "Dr."
    johnMDoeJrMutable.givenName = "John"
    johnMDoeJrMutable.middleName = "M."
    johnMDoeJrMutable.familyName = "Doe"
    johnMDoeJrMutable.nameSuffix = "Jr."
    johnMDoeJrMutable.nickname = "Johnny"
    johnMDoeJrMutable.previousFamilyName = "Smith"
    johnMDoeJrMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0171")
      )
    ]
    let johnMDoeJr = johnMDoeJrMutable.copy() as! CNContact

    let jDoeEnrichedGroup = try #require(
      DuplicateDetector.detectGroups(from: [jDoeJrRich, johnMDoeJr], defaultRegionCode: "US").first
    )
    #expect(jDoeEnrichedGroup.confidence == .high)
    let jDoeEnriched = jDoeEnrichedGroup.mergeOperation.survivorMutableContact
    #expect(jDoeEnriched.namePrefix == "Dr.")
    #expect(jDoeEnriched.givenName == "John")
    #expect(jDoeEnriched.middleName == "M.")
    #expect(jDoeEnriched.familyName == "Doe")
    #expect(jDoeEnriched.nameSuffix == "Jr.")
    #expect(jDoeEnriched.nickname == "Johnny")
    #expect(jDoeEnriched.previousFamilyName == "Smith")
  }

  @Test
  func zeroZeroIDDDoesNotFabricateNonexistent00CCCarrierPrefixesAcrossDefaultRegions() throws {
    // 1. Standard ITU "00CC ..." numbers ("0044 20 3456 7890", "0049 1512 3456789",
    // "0033 2 99 52 34 56") must never treat "0044", "0049", or "0033" as 4-digit carrier IDD
    // prefixes (which previously sliced Egypt +20, US +1 512, and Greenland +299), resolving at
    // .high confidence across all default countries.
    let ituCases: [(raw: String, expectedRegion: String, expectedE164: String)] = [
      ("0044 20 3456 7890", "GB", "+442034567890"),
      ("0049 1512 3456789", "DE", "+4915123456789"),
      ("0033 2 99 52 34 56", "FR", "+33299523456"),
    ]
    for ituCase in ituCases {
      let card = makeTestCNContact(
        givenName: "ITU",
        familyName: "Standard",
        phones: [(label: CNLabelWork, value: ituCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      for defaultRegion in ["US", "GB", "DE", "SG", "AU", "BR"] {
        let resolved = try #require(
          CountryCodeResolver.resolve(for: contact, defaultRegionCode: defaultRegion)
        )
        #expect(resolved.confidence == .high)
        #expect(resolved.selectedCandidate.regionCode == ituCase.expectedRegion)
        #expect(resolved.selectedCandidate.e164 == ituCase.expectedE164)
      }
    }

    // 2. Downstream .high-confidence consumers (CardPolishEngine, DuplicateDetector,
    // InvalidNumberAnalyzer) normalize "0044 ..." / "0049 ..." / "0033 ..." cleanly.
    let polishCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Dupont",
      phones: [
        (label: CNLabelWork, value: "+44 20 3456 7890"),
        (label: CNLabelOther, value: "0044 20 3456 7890"),
      ]
    )
    let polishItems = CardPolishEngine.detectItems(from: [polishCard], defaultRegionCode: "US")
    let polished = try #require(polishItems.first)
    #expect(polished.updatedMutableContact.phoneNumbers.count == 1)
    #expect(polished.updatedMutableContact.phoneNumbers[0].value.stringValue == "+44 20 3456 7890")

    let dupCardA = makeTestCNContact(
      givenName: "Lukas",
      familyName: "Weber",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+49 1512 3456789")]
    )
    let dupCardB = makeTestCNContact(
      givenName: "Lukas",
      familyName: "Weber",
      phones: [(label: CNLabelPhoneNumberMobile, value: "0049 1512 3456789")]
    )
    let dupGroup = try #require(
      DuplicateDetector.detectGroups(from: [dupCardA, dupCardB], defaultRegionCode: "US").first
    )
    #expect(dupGroup.confidence == .high)

    let multiInvalidCard = makeTestCNContact(
      givenName: "Euro",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "0033 2 99 52 34 56 / 0044 20 3456 7890")]
    )
    let multiInvalidItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(
        deviceContact: multiInvalidCard,
        devicePhoneNumber: multiInvalidCard.phoneNumbers[0]
      ),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(
      multiInvalidItem.repairAction
        == .splitNumbers(["+33 2 99 52 34 56", "+44 20 3456 7890"])
    )

    // 3. Genuine foreign carrier-IDD numbers (Australia "0011 44 ...", Singapore "001 44 ...")
    // continue to resolve properly, while foreign "001 (646) ..." refuses mid-group slicing and
    // foreign "001 507 234 5678" orders aligned plain-00 ahead of the foreign carrier candidate.
    let foreignCarrierCard = makeTestCNContact(
      givenName: "Foreign",
      familyName: "Carrier",
      phones: [
        (label: CNLabelWork, value: "0011 44 20 7946 0958"),
        (label: CNLabelWork, value: "001 44 20 7946 0958"),
        (label: CNLabelWork, value: "001 (646) 556-7890"),
        (label: CNLabelWork, value: "001 507 234 5678"),
      ]
    )
    let auInUS = try #require(
      CountryCodeResolver.resolve(
        for: Contact(
          deviceContact: foreignCarrierCard,
          devicePhoneNumber: foreignCarrierCard.phoneNumbers[0]
        ),
        defaultRegionCode: "US"
      )
    )
    #expect(auInUS.selectedCandidate.e164 == "+442079460958")

    let sgInUS = try #require(
      CountryCodeResolver.resolve(
        for: Contact(
          deviceContact: foreignCarrierCard,
          devicePhoneNumber: foreignCarrierCard.phoneNumbers[1]
        ),
        defaultRegionCode: "US"
      )
    )
    #expect(sgInUS.selectedCandidate.e164 == "+442079460958")

    let midGroupInUS = try #require(
      CountryCodeResolver.resolve(
        for: Contact(
          deviceContact: foreignCarrierCard,
          devicePhoneNumber: foreignCarrierCard.phoneNumbers[2]
        ),
        defaultRegionCode: "US"
      )
    )
    #expect(midGroupInUS.confidence == .high)
    #expect(midGroupInUS.selectedCandidate.e164 == "+16465567890")

    let overlapInUS = try #require(
      CountryCodeResolver.resolve(
        for: Contact(
          deviceContact: foreignCarrierCard,
          devicePhoneNumber: foreignCarrierCard.phoneNumbers[3]
        ),
        defaultRegionCode: "US"
      )
    )
    #expect(overlapInUS.confidence == .needsReview)
    #expect(overlapInUS.selectedCandidate.e164 == "+15072345678")
    #expect(overlapInUS.candidates.map(\.e164) == ["+15072345678", "+5072345678"])
  }

  @MainActor
  @Test
  func makeOverrideCandidateStripsRecognizedCarrierIDDPrefixesForSharedCallingCodes() async throws {
    let defaults = makeIsolatedDefaults()

    let card = makeTestCNContact(
      givenName: "Shared",
      familyName: "Override",
      phones: [
        (label: CNLabelWork, value: "001 1 800 555 0199"),
        (label: CNLabelWork, value: "0011 1 800 555 0199"),
        (label: CNLabelWork, value: "0011 44 800 735 1234"),
        (label: CNLabelWork, value: "0011 44 808 162 1234"),
        (label: CNLabelWork, value: "007 7 800 123 45 67"),
        (label: CNLabelWork, value: "001 1 415 555 0100"),
      ]
    )

    let sgTollFree = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
    let auNanpTollFree = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[1])
    let auUkTollFree = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[2])
    let auImTollFree = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[3])
    let coRuTollFree = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[4])
    let sgUsGeographical = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[5])

    // 1. Direct makeOverrideCandidate & compatibleOverrideRegionCodes succeed for shared calling
    // codes (CA on +1 800, JE/GG on +44 800 735, IM on +44 808 162, KZ on +7 800) while rejecting
    // territory-exclusive geographical numbers ("001 1 415 555 0100" -> CA == nil).
    let caFrom001 = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: sgTollFree, regionCode: "CA")
    )
    #expect(caFrom001.regionCode == "CA")
    #expect(caFrom001.e164 == "+18005550199")
    #expect(CountryCodeResolver.compatibleOverrideRegionCodes(for: sgTollFree).contains("CA"))

    let caFrom0011 = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: auNanpTollFree, regionCode: "CA")
    )
    #expect(caFrom0011.regionCode == "CA")
    #expect(caFrom0011.e164 == "+18005550199")
    #expect(CountryCodeResolver.compatibleOverrideRegionCodes(for: auNanpTollFree).contains("CA"))

    for crownDependency in ["JE", "GG"] {
      let candidate = try #require(
        CountryCodeResolver.makeOverrideCandidate(
          for: auUkTollFree,
          regionCode: crownDependency
        )
      )
      #expect(candidate.regionCode == crownDependency)
      #expect(candidate.e164 == "+448007351234")
    }

    let compatibleUK = CountryCodeResolver.compatibleOverrideRegionCodes(for: auUkTollFree)
    #expect(compatibleUK.isSuperset(of: ["GB", "JE", "GG"]))

    let imCandidate = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: auImTollFree, regionCode: "IM")
    )
    #expect(imCandidate.regionCode == "IM")
    #expect(imCandidate.e164 == "+448081621234")

    let kzFrom007 = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: coRuTollFree, regionCode: "KZ")
    )
    #expect(kzFrom007.regionCode == "KZ")
    #expect(kzFrom007.e164 == "+78001234567")

    #expect(
      CountryCodeResolver.makeOverrideCandidate(for: sgUsGeographical, regionCode: "CA") == nil
    )

    // 2. End-to-end ContactListViewModel.selectCountryCode applies shared-calling-code manual
    // overrides without error on 00X and 00XX carrier-IDD numbers.
    let store = EnhancementMockStore()
    store.allRecords = [
      .phoneEntry(sgTollFree),
      .phoneEntry(auUkTollFree),
    ]
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("AU")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    let nanpItem = try #require(
      viewModel.countryCodeItems.first(where: { $0.contact.phoneNumber == "001 1 800 555 0199" })
    )
    viewModel.selectCountryCode("CA", for: nanpItem.id)
    #expect(viewModel.operationErrorMessage == nil)
    let updatedNanp = try #require(
      viewModel.countryCodeItems.first(where: { $0.id == nanpItem.id })
    )
    #expect(updatedNanp.selectedCandidate.regionCode == "CA")
    #expect(updatedNanp.selectedCandidate.e164 == "+18005550199")
    #expect(updatedNanp.isUserOverridden)

    let ukItem = try #require(
      viewModel.countryCodeItems.first(where: { $0.contact.phoneNumber == "0011 44 800 735 1234" })
    )
    viewModel.selectCountryCode("JE", for: ukItem.id)
    #expect(viewModel.operationErrorMessage == nil)
    let updatedUK = try #require(
      viewModel.countryCodeItems.first(where: { $0.id == ukItem.id })
    )
    #expect(updatedUK.selectedCandidate.regionCode == "JE")
    #expect(updatedUK.selectedCandidate.e164 == "+448007351234")
    #expect(updatedUK.isUserOverridden)
  }

  @Test
  func cardPolishPreservesNativeIPhoneAndAppleWatchLabelsAndNormalizesRawOther() throws {
    // 1. Canonical CNLabelPhoneNumberiPhone ("iPhone") and CNLabelPhoneNumberAppleWatch
    // ("Apple Watch") are rich native Apple labels: neither triggers false polish churn on a clean
    // card, neither is overwritten by CNLabelHome/CNLabelWork during same-card deduplication, and
    // both replace generic CNLabelOther.
    let cleanAppleLabelsCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Lin",
      phones: [
        (label: CNLabelPhoneNumberiPhone, value: "+1 415-555-0101"),
        (label: CNLabelPhoneNumberAppleWatch, value: "+1 415-555-0102"),
      ]
    )
    #expect(
      CardPolishEngine.detectItems(from: [cleanAppleLabelsCard], defaultRegionCode: "US").isEmpty
    )

    let iphoneFirstDupCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Lin",
      phones: [
        (label: CNLabelPhoneNumberiPhone, value: "+1 415-555-0110"),
        (label: CNLabelHome, value: "(415) 555-0110"),
      ]
    )
    let iphoneFirstPolished = try #require(
      CardPolishEngine.detectItems(from: [iphoneFirstDupCard], defaultRegionCode: "US").first
    )
    #expect(iphoneFirstPolished.updatedMutableContact.phoneNumbers.count == 1)
    #expect(iphoneFirstPolished.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberiPhone)

    let otherThenIphoneDupCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Lin",
      phones: [
        (label: CNLabelOther, value: "+1 415-555-0111"),
        (label: CNLabelPhoneNumberiPhone, value: "(415) 555-0111"),
      ]
    )
    let otherThenIphonePolished = try #require(
      CardPolishEngine.detectItems(from: [otherThenIphoneDupCard], defaultRegionCode: "US").first
    )
    #expect(otherThenIphonePolished.updatedMutableContact.phoneNumbers.count == 1)
    #expect(
      otherThenIphonePolished.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberiPhone
    )

    let watchFirstDupCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Lin",
      phones: [
        (label: CNLabelPhoneNumberAppleWatch, value: "+1 415-555-0112"),
        (label: CNLabelWork, value: "(415) 555-0112"),
      ]
    )
    let watchFirstPolished = try #require(
      CardPolishEngine.detectItems(from: [watchFirstDupCard], defaultRegionCode: "US").first
    )
    #expect(
      watchFirstPolished.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberAppleWatch
    )

    // 2. Non-canonical casing ("IPHONE", "iphone", "APPLE WATCH") normalizes to native CNLabel
    // constants, and raw "OTHER" / "other" normalizes to CNLabelOther on NANP/landlines while
    // upgrading to CNLabelPhoneNumberMobile on unambiguous mobile numbers.
    let rawCasingCard = makeTestCNContact(
      givenName: "Noah",
      familyName: "Grant",
      phones: [
        (label: "IPHONE", value: "+1 415-555-0120"),
        (label: "iphone", value: "+1 415-555-0121"),
        (label: "APPLE WATCH", value: "+1 415-555-0122"),
        (label: "OTHER", value: "+1 415-555-0123"),
        (label: "other", value: "+44 20 7946 0958"),
        (label: "OTHER", value: "+44 7400 123456"),
      ]
    )
    let rawCasingPolished = try #require(
      CardPolishEngine.detectItems(from: [rawCasingCard], defaultRegionCode: "US").first
    )
    let updatedLabels = rawCasingPolished.updatedMutableContact.phoneNumbers.map(\.label)
    #expect(
      updatedLabels == [
        CNLabelPhoneNumberiPhone,
        CNLabelPhoneNumberiPhone,
        CNLabelPhoneNumberAppleWatch,
        CNLabelOther,
        CNLabelOther,
        CNLabelPhoneNumberMobile,
      ]
    )
  }

  @MainActor
  @Test
  func batchMergeAndIncompleteConfirmationSnapshotsIgnoreNewArrivalsAndReconcileAcrossRefreshes()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    // 1. Incomplete cards: snapshot 2 ghost cards, then simulate a foreground refresh where
    // ghost1 was filled in externally (no longer incomplete), ghost2 remained untouched, and
    // ghost3 newly synced in (auto-checked). Confirming must delete ONLY ghost2, never ghost3.
    let ghost1 = makeTestCNContact()
    let ghost2 = makeTestCNContact()
    let ghost3 = makeTestCNContact()
    store.allRecords = [
      .phonelessContact(ghost1),
      .phonelessContact(ghost2),
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.selectedIncompleteCardCount == 2)

    let initialIncompleteSnapshot = viewModel.prepareBatchIncompleteRemovalConfirmation()
    #expect(initialIncompleteSnapshot.count == 2)
    #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 2)

    // Mid-confirmation refresh: ghost1 disappears (filled in externally), ghost3 arrives auto-checked.
    store.allRecords = [
      .phonelessContact(ghost2),
      .phonelessContact(ghost3),
    ]
    await viewModel.getContacts()

    #expect(viewModel.selectedIncompleteCardCount == 2)
    #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 1)
    #expect(viewModel.pendingBatchIncompleteTargets.map(\.id) == [ghost2.identifier])

    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(store.deletedBatches.count == 1)
    #expect(store.deletedBatches[0].map(\.identifier) == [ghost2.identifier])

    // If ALL snapshotted incomplete cards change or disappear externally during a mid-confirmation
    // refresh, the pending confirmation auto-clears to 0 and confirming is a safe no-op even when
    // another auto-checked ghost card arrived.
    let ghost4 = makeTestCNContact()
    store.allRecords = [.phonelessContact(ghost3)]
    await viewModel.getContacts()

    viewModel.prepareBatchIncompleteRemovalConfirmation()
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 1)

    let editedGhost3Mutable = ghost3.mutableCopy() as! CNMutableContact
    editedGhost3Mutable.givenName = "Filled In Externally"
    let editedGhost3 = editedGhost3Mutable.copy() as! CNContact
    store.allRecords = [
      .phonelessContact(editedGhost3),
      .phonelessContact(ghost4),
    ]
    await viewModel.getContacts()

    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 0)

    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(store.deletedBatches.count == 1)

    // 2. Duplicate groups: snapshot 1 checked duplicate group (dupA1 + dupA2), then simulate a
    // foreground refresh that brings in a newly synced auto-checked duplicate group (dupB1 + dupB2).
    // Confirming must merge ONLY group A and leave group B unmerged.
    let dupA1 = makeTestCNContact(
      givenName: "Alice",
      familyName: "Walker",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0101")]
    )
    let dupA2 = makeTestCNContact(
      givenName: "Alice",
      familyName: "Walker",
      phones: [(label: CNLabelHome, value: "(415) 555-0101")]
    )
    let dupB1 = makeTestCNContact(
      givenName: "Brian",
      familyName: "Adams",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0102")]
    )
    let dupB2 = makeTestCNContact(
      givenName: "Brian",
      familyName: "Adams",
      phones: [(label: CNLabelHome, value: "(415) 555-0102")]
    )

    store.allRecords =
      makePhoneContacts(from: dupA1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupA2).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()
    #expect(viewModel.selectedDuplicateGroupCount == 1)
    let groupAID = try #require(viewModel.duplicateGroups.first?.id)

    let mergeSnapshot = viewModel.prepareBatchDuplicateMergeConfirmation()
    #expect(mergeSnapshot.map(\.id) == [groupAID])
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 1)

    // Mid-confirmation refresh adds auto-checked duplicate group B.
    store.allRecords =
      makePhoneContacts(from: dupA1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupA2).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupB1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupB2).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    #expect(viewModel.selectedDuplicateGroupCount == 2)
    #expect(viewModel.pendingMergeConfirmationCount == 1)
    #expect(viewModel.pendingBatchMergeTargets.map(\.id) == [groupAID])

    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(store.mergedBatches.count == 1)
    #expect(store.mergedBatches[0].count == 1)
    let mergedInvolvedIDs = Set(
      [store.mergedBatches[0][0].survivorIdentifier]
        + store.mergedBatches[0][0].absorbedIdentifiers
    )
    #expect(mergedInvolvedIDs == [dupA1.identifier, dupA2.identifier])

    // If a snapshotted duplicate group changes externally (e.g. one card's phone/email changes),
    // the confirmation reconciles to 0 and never merges remaining unconfirmed groups.
    store.allRecords =
      makePhoneContacts(from: dupB1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupB2).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    viewModel.prepareBatchDuplicateMergeConfirmation()
    #expect(viewModel.pendingMergeConfirmationCount == 1)

    let editedDupB2Mutable = dupB2.mutableCopy() as! CNMutableContact
    editedDupB2Mutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "brian.new@corp.io" as NSString)
    ]
    let editedDupB2 = editedDupB2Mutable.copy() as! CNContact
    store.allRecords =
      makePhoneContacts(from: dupB1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: editedDupB2).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 0)

    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(store.mergedBatches.count == 1)
  }

  @MainActor
  @Test
  func liveSearchExtensionQueriesMatchNonTrailingExtensionsInMultiNumberInvalidItems() async {
    let commaMultiCard = makeTestCNContact(
      givenName: "Comma",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0100 x1234, 415-555-0101")]
    )
    let commaExtMultiCard = makeTestCNContact(
      givenName: "CommaExt",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0102, ext. 2345, 415-555-0103")]
    )
    let semicolonMultiCard = makeTestCNContact(
      givenName: "Semicolon",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0104 ext. 3456; 415-555-0105")]
    )
    let rfcSemicolonMultiCard = makeTestCNContact(
      givenName: "RFCExt",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0106;ext=4567, 415-555-0107")]
    )
    let orWordMultiCard = makeTestCNContact(
      givenName: "OrBranch",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0108 x5678 or 415-555-0109")]
    )
    let ampersandMultiCard = makeTestCNContact(
      givenName: "Ampersand",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0110 ext 6789 & 415-555-0111")]
    )
    let andWordUnparseableCard = makeTestCNContact(
      givenName: "AndNote",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0112 x7890 and 555-0199")]
    )
    let bulletUnparseableCard = makeTestCNContact(
      givenName: "BulletNote",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "415-555-0113 ext. 8901 • 555-0199")]
    )
    // Decoys whose numbers/names contain "1234" or trailing "Model X 9999" without a phone extension.
    let subscriberDecoyCard = makeTestCNContact(
      givenName: "Plain",
      familyName: "Numbers",
      phones: [(label: CNLabelWork, value: "415-512-3400, 415-555-0199")]
    )
    let proseDecoyCard = makeTestCNContact(
      givenName: "Tesla",
      familyName: "Model X 9999",
      phones: [(label: CNLabelWork, value: "415-555-0150, 415-555-0151")]
    )

    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.allRecords =
      [
        commaMultiCard,
        commaExtMultiCard,
        semicolonMultiCard,
        rfcSemicolonMultiCard,
        orWordMultiCard,
        ampersandMultiCard,
        andWordUnparseableCard,
        bulletUnparseableCard,
        subscriberDecoyCard,
        proseDecoyCard,
      ]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.invalidNumberItems.count == 10)

    let expectedMatches: [(query: String, expectedName: String)] = [
      ("ext 1234", "Comma Desk"),
      ("x 1234", "Comma Desk"),
      ("x 2345", "CommaExt Desk"),
      ("ext 2345", "CommaExt Desk"),
      ("x 3456", "Semicolon Desk"),
      ("ext 3456", "Semicolon Desk"),
      ("x 4567", "RFCExt Desk"),
      ("ext 4567", "RFCExt Desk"),
      ("ext 5678", "OrBranch Desk"),
      ("x 5678", "OrBranch Desk"),
      ("x 6789", "Ampersand Desk"),
      ("ext 6789", "Ampersand Desk"),
      ("ext 7890", "AndNote Desk"),
      ("x 7890", "AndNote Desk"),
      ("x 8901", "BulletNote Desk"),
      ("ext 8901", "BulletNote Desk"),
    ]

    for testCase in expectedMatches {
      viewModel.searchText = testCase.query
      #expect(
        viewModel.filteredInvalidNumberItems.map(\.contact.name) == [testCase.expectedName]
      )
    }

    viewModel.searchText = "ext 9999"
    #expect(viewModel.filteredInvalidNumberItems.isEmpty)
  }

  @Test
  func cardPolishPreservesDottedCredentialsAndBusinessDesignatorsWithoutMisSplitting() throws {
    // 1. Clean single-field names with dotted or undotted credentials and business designators
    // (space- or comma-separated) must never split into familyName or trigger false casing churn.
    let cleanSingleFieldNames = [
      "John M.D.",
      "John Smith M.D.",
      "John Smith, M.D.",
      "John Ph.D.",
      "John, Ph.D.",
      "John Smith, Ph.D.",
      "John D.D.S.",
      "John D.M.D.",
      "John D.O.",
      "John J.D.",
      "John R.N.",
      "John C.P.A.",
      "John Smith, LL.M.",
      "Acme L.L.C.",
      "Acme LLC",
      "Acme, L.L.C.",
      "Smith Law P.L.L.C.",
      "Smith PLLC",
      "Smith Law L.L.P.",
      "Smith LLP",
      "Smith LL.P.",
      "Smith Medical P.C.",
      "Smith P.C.",
      "Smith PC",
      "Acme Inc.",
      "Acme Corp.",
      "Toyota U.S.A.",
      "Toyota USA",
      "GM L.L.C.",
    ]

    let cleanCards = cleanSingleFieldNames.enumerated().map { idx, name in
      return makeTestCNContact(
        givenName: name,
        phones: [
          (
            label: CNLabelPhoneNumberMobile,
            value: String(format: "+1 415-555-%04d", 200 + idx)
          )
        ]
      )
    }

    let cleanSuggestions = CardPolishEngine.detectItems(from: cleanCards, defaultRegionCode: "US")
    #expect(cleanSuggestions.isEmpty)

    // 2. ALL-CAPS and all-lowercase cards with dotted/undotted credentials or business designators
    // normalize casing cleanly without splitting credentials/designators into familyName.
    let casingCases: [(input: String, expectedGiven: String)] = [
      ("JOHN SMITH, M.D.", "John Smith, M.D."),
      ("JOHN, PH.D.", "John, Ph.D."),
      ("john smith, ph.d.", "John Smith, Ph.D."),
      ("JOHN,PH.D.", "John,Ph.D."),
      ("john m.d.", "John M.D."),
      ("JOHN D.D.S.", "John D.D.S."),
      ("ACME L.L.C.", "Acme L.L.C."),
      ("ACME LLC", "Acme LLC"),
      ("SMITH P.L.L.C.", "Smith P.L.L.C."),
      ("SMITH P.C.", "Smith P.C."),
      ("SMITH PC", "Smith PC"),
      ("john smith, ll.m.", "John Smith, LL.M."),
    ]

    var casingCardsByExpected: [(card: CNContact, expectedGiven: String)] = []
    for (idx, testCase) in casingCases.enumerated() {
      let card = makeTestCNContact(
        givenName: testCase.input,
        phones: [
          (
            label: CNLabelPhoneNumberMobile,
            value: String(format: "+1 415-555-%04d", 300 + idx)
          )
        ]
      )
      casingCardsByExpected.append((card: card, expectedGiven: testCase.expectedGiven))
    }

    let casedSuggestions = CardPolishEngine.detectItems(
      from: casingCardsByExpected.map(\.card),
      defaultRegionCode: "US"
    )
    #expect(casedSuggestions.count == casingCases.count)

    for entry in casingCardsByExpected {
      let polished = try #require(
        casedSuggestions.first { item in
          return item.id == entry.card.identifier
        }
      )
      #expect(polished.updatedMutableContact.givenName == entry.expectedGiven)
      #expect(polished.updatedMutableContact.middleName.isEmpty)
      #expect(polished.updatedMutableContact.familyName.isEmpty)
      #expect(polished.changes.map(\.id) == ["name-case"])
    }

    // 3. Hyphenated surnames (including "D-O", which would collide with "do" if hyphens were
    // collapsed) and leading dotted initials ("J.D. Salinger") still split cleanly.
    let hyphenDoCard = makeTestCNContact(
      givenName: "Kim D-O",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0350")]
    )
    let hyphenSurnameCard = makeTestCNContact(
      givenName: "Sarah Smith-Jones",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0351")]
    )
    let leadingInitialsCard = makeTestCNContact(
      givenName: "J.D. Salinger",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0352")]
    )

    let splitSuggestions = CardPolishEngine.detectItems(
      from: [hyphenDoCard, hyphenSurnameCard, leadingInitialsCard],
      defaultRegionCode: "US"
    )
    #expect(splitSuggestions.count == 3)

    let kimSplit = try #require(
      splitSuggestions.first { item in
        return item.id == hyphenDoCard.identifier
      }
    )
    #expect(kimSplit.updatedMutableContact.givenName == "Kim")
    #expect(kimSplit.updatedMutableContact.familyName == "D-O")

    let sarahSplit = try #require(
      splitSuggestions.first { item in
        return item.id == hyphenSurnameCard.identifier
      }
    )
    #expect(sarahSplit.updatedMutableContact.givenName == "Sarah")
    #expect(sarahSplit.updatedMutableContact.familyName == "Smith-Jones")

    let salingerSplit = try #require(
      splitSuggestions.first { item in
        return item.id == leadingInitialsCard.identifier
      }
    )
    #expect(salingerSplit.updatedMutableContact.givenName == "J.D.")
    #expect(salingerSplit.updatedMutableContact.familyName == "Salinger")
  }

  @Test
  func invalidNumberAnalyzerStripsMultiWordPhoneLabelsWithoutBlockingStandaloneAppleOrWatchVanity()
    throws
  {
    // 1. Valid numbers with leading or trailing multi-word label annotations ("Apple Watch",
    // "Company Main", "Home Fax", "Work Fax", "Other Fax", "Google Voice", "Voice Mail",
    // "Front Desk", plus native "School") repair via .stripLabelAnnotation.
    let annotatedCases: [(raw: String, region: String, expected: String)] = [
      ("+1 415-555-0100 Apple Watch", "US", "+1 415-555-0100"),
      ("Apple Watch: 415-555-0100", "US", "+1 415-555-0100"),
      ("415-555-0100 - Apple Watch.", "US", "+1 415-555-0100"),
      ("Apple-Watch: +1 415-555-0100", "US", "+1 415-555-0100"),
      ("+1 415-555-0100 ext. 42 Apple Watch", "US", "+1 415-555-0100 ext. 42"),
      ("+1 415-555-0100 Apple Watch ext. 42", "US", "+1 415-555-0100 ext. 42"),
      ("+49 30 123456 Apple Watch", "DE", "+49 30 123456"),
      ("+49 30 123 Apple Watch", "DE", "+49 30 123"),
      ("Company Main: 415-555-0100", "US", "+1 415-555-0100"),
      ("+1 415-555-0100 Company Main", "US", "+1 415-555-0100"),
      ("Home Fax: 415-555-0100", "US", "+1 415-555-0100"),
      ("+1 415-555-0100 Other Fax", "US", "+1 415-555-0100"),
      ("+1 415-555-0100 Google Voice", "US", "+1 415-555-0100"),
      ("Voice Mail: 415-555-0100", "US", "+1 415-555-0100"),
      ("Front Desk: 415-555-0100", "US", "+1 415-555-0100"),
      ("School: 415-555-0100", "US", "+1 415-555-0100"),
    ]

    for testCase in annotatedCases {
      let card = makeTestCNContact(
        givenName: "Annotated",
        familyName: "Contact",
        phones: [(label: CNLabelPhoneNumberAppleWatch, value: testCase.raw)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: testCase.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.diagnosis == "Phone label in number field")
      #expect(analyzed.proposedPreview == testCase.expected)
      #expect(analyzed.repairAction == .stripLabelAnnotation(formatted: testCase.expected))

      let repaired = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: analyzed))
      #expect(repaired.phoneNumbers[0].value.stringValue == testCase.expected)
    }

    // 2. Incomplete numbers with multi-word label annotations (including "+49 30 12 Apple Watch",
    // "+49 30 1 Apple Watch", and "+49 30 Apple Watch", where translating "Apple Watch" to
    // "2775392824" would otherwise synthesize a dialable German fixed-line length) never convert
    // to vanity keypad digits.
    let incompleteMultiWordCases: [(raw: String, region: String)] = [
      ("+49 30 12 Apple Watch", "DE"),
      ("+49 30 1 Apple Watch", "DE"),
      ("+49 30 Apple Watch", "DE"),
      ("030 Apple Watch", "DE"),
      ("415-2345 Apple Watch", "US"),
      ("415-23 Apple-Watch", "US"),
      ("415-2345 Company Main", "US"),
      ("+49 30 Google Voice", "DE"),
      ("+49 30 Voice Mail", "DE"),
      ("+49 30 Front Desk", "DE"),
      ("415-2345 School", "US"),
    ]

    for testCase in incompleteMultiWordCases {
      let card = makeTestCNContact(
        givenName: "Incomplete",
        familyName: "Watch",
        phones: [(label: CNLabelPhoneNumberAppleWatch, value: testCase.raw)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: testCase.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.proposedPreview == nil)
      #expect(analyzed.diagnosis == "Contains non-phone text")
    }

    // 3. Legitimate vanity phone numbers containing standalone "APPLE" or "WATCH" continue to
    // repair via .convertVanity.
    let vanityCases: [(raw: String, expected: String)] = [
      ("1-800-MY-APPLE", "+1 800-692-7753"),
      ("+1 (800) MY-APPLE", "+1 800-692-7753"),
      ("1-800-MY-WATCH", "+1 800-699-2824"),
    ]

    for vanityCase in vanityCases {
      let card = makeTestCNContact(
        givenName: "Apple",
        familyName: "Store",
        phones: [(label: CNLabelPhoneNumberMain, value: vanityCase.raw)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.diagnosis == "Vanity phone number")
      #expect(analyzed.proposedPreview == vanityCase.expected)
      #expect(analyzed.repairAction == .convertVanity(formatted: vanityCase.expected))
    }
  }

  @MainActor
  @Test
  func singleGroupMergeConfirmationSnapshotsSignatureAtPresentationAndRejectsMidDialogMutations()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    // 1. Start with a duplicate group (alice1 + alice2). Snapshot the single-group merge target
    // when the confirmation dialog opens, then simulate an external edit + foreground refresh that
    // mutates alice2 (changing group.ignoreSignature while keeping group.id identical!).
    let alice1 = makeTestCNContact(
      givenName: "Alice",
      familyName: "Walker",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0101")]
    )
    let alice2 = makeTestCNContact(
      givenName: "Alice",
      familyName: "Walker",
      phones: [(label: CNLabelHome, value: "(415) 555-0101")]
    )

    store.allRecords =
      makePhoneContacts(from: alice1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: alice2).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    let initialGroup = try #require(viewModel.duplicateGroups.first)
    let snapshot = try #require(
      viewModel.prepareSingleDuplicateMergeConfirmation(for: initialGroup.id)
    )
    #expect(snapshot.id == initialGroup.id)
    #expect(snapshot.signature == initialGroup.confirmationSignature)
    #expect(viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.pendingSingleMergeTarget == snapshot)

    // External edit adds a work email to alice2 while the confirmation dialog is open, keeping
    // group.id identical while changing group.ignoreSignature and group.confirmationSignature.
    let editedAlice2Mutable = alice2.mutableCopy() as! CNMutableContact
    editedAlice2Mutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "alice.new@company.com" as NSString)
    ]
    let editedAlice2 = editedAlice2Mutable.copy() as! CNContact
    store.allRecords =
      makePhoneContacts(from: alice1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: editedAlice2).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    let refreshedGroup = try #require(viewModel.duplicateGroups.first)
    #expect(refreshedGroup.id == initialGroup.id)
    #expect(refreshedGroup.ignoreSignature != initialGroup.ignoreSignature)
    #expect(refreshedGroup.confirmationSignature != snapshot.signature)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.pendingSingleMergeTarget == nil)

    // Confirming after the stale snapshot was invalidated must NOT merge the mutated group.
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // 2. Opening a single-group confirmation while a scan is actively in flight (isLoading == true)
    // is rejected, preventing mid-scan races.
    store.streamDelayNanoseconds = 60_000_000
    let inFlightFetch = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    let midScanSnapshot = viewModel.prepareSingleDuplicateMergeConfirmation(
      for: refreshedGroup.id
    )
    #expect(midScanSnapshot == nil)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)

    await inFlightFetch.value
    store.streamDelayNanoseconds = 0

    // 2b. If the snapshotted duplicate group disappears completely during a mid-confirmation
    // refresh (e.g. one duplicate card deleted externally), pendingSingleMergeTarget clears to nil.
    let disappearingSnapshot = viewModel.prepareSingleDuplicateMergeConfirmation(
      for: refreshedGroup.id
    )
    #expect(disappearingSnapshot != nil)
    #expect(viewModel.hasPendingSingleMergeConfirmation)

    store.allRecords = makePhoneContacts(from: alice1).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()
    #expect(viewModel.duplicateGroups.isEmpty)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.pendingSingleMergeTarget == nil)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // Restore refreshed 2-card group for cancellation check.
    store.allRecords =
      makePhoneContacts(from: alice1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: editedAlice2).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    // 3. Cancelling a single-group confirmation clears the snapshot so confirming is a no-op.
    let cancelledSnapshot = viewModel.prepareSingleDuplicateMergeConfirmation(
      for: refreshedGroup.id
    )
    #expect(cancelledSnapshot != nil)
    viewModel.cancelSingleDuplicateMergeConfirmation()
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // 4. An unchecked Needs Review group opened in DuplicateGroupDetailSheet retains its single-
    // group confirmation snapshot across an unrelated foreground refresh and merges cleanly on
    // confirm without merging any other groups.
    let reviewCard1 = makeTestCNContact(
      givenName: "Robert",
      familyName: "Miller",
      phones: []
    )
    let reviewCard2 = makeTestCNContact(
      givenName: "Robert",
      familyName: "Miller",
      phones: []
    )
    let unrelatedCard = makeTestCNContact(
      givenName: "Zoe",
      familyName: "Clark",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0199")]
    )

    store.allRecords = [
      .phonelessContact(reviewCard1),
      .phonelessContact(reviewCard2),
    ]
    await viewModel.getContacts()

    let reviewGroup = try #require(viewModel.duplicateGroups.first)
    #expect(reviewGroup.needsReview)
    #expect(!reviewGroup.isChecked)

    let reviewSnapshot = try #require(
      viewModel.prepareSingleDuplicateMergeConfirmation(for: reviewGroup.id)
    )
    #expect(viewModel.hasPendingSingleMergeConfirmation)

    // Unrelated contact arrives during foreground refresh while confirmation dialog is open.
    store.allRecords =
      [
        .phonelessContact(reviewCard1),
        .phonelessContact(reviewCard2),
      ]
      + makePhoneContacts(from: unrelatedCard).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    #expect(viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.pendingSingleMergeTarget == reviewSnapshot)

    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(store.mergedBatches.count == 1)
    #expect(store.mergedBatches[0].count == 1)
    let mergedIDs = Set(
      [store.mergedBatches[0][0].survivorIdentifier]
        + store.mergedBatches[0][0].absorbedIdentifiers
    )
    #expect(mergedIDs == [reviewCard1.identifier, reviewCard2.identifier])
  }

  @Test
  func invalidNumberAnalyzerHandlesSquareBracketsAndBalancedDelimitersConsistently() throws {
    // 1. ASCII and fullwidth square-bracketed notes on variable-length, complete, or partial
    // numbers never translate bracketed letters into keypad digits and match parenthesized-note
    // rejection behavior.
    let bracketedAndParenthesizedNotePairs:
      [(bracketed: String, parenthesized: String, region: String)] = [
        ("+49 30 12345 [Mom]", "+49 30 12345 (Mom)", "DE"),
        ("+49 30 12345 [Old]", "+49 30 12345 (Old)", "DE"),
        ("+49 30 12345 ［VIP］", "+49 30 12345 （VIP）", "DE"),
        ("415-555-0 [Dad]", "415-555-0 (Dad)", "US"),
        ("+1 (415) 555-0100 [Work]", "+1 (415) 555-0100 (Work)", "US"),
        ("+49 [DE] 30 12345", "+49 (DE) 30 12345", "DE"),
        ("[Mom] +49 30 12345", "(Mom) +49 30 12345", "DE"),
        ("+1 800-FLOWERS [Mom]", "+1 800-FLOWERS (Mom)", "US"),
        ("+1 800-FLOWERS ［VIP］", "+1 800-FLOWERS （VIP）", "US"),
        ("alice@example.com［Work］", "alice@example.com（Work）", "US"),
      ]

    for pair in bracketedAndParenthesizedNotePairs {
      let card = makeTestCNContact(
        givenName: "Annotated",
        familyName: "Notes",
        phones: [
          (label: CNLabelWork, value: pair.bracketed),
          (label: CNLabelWork, value: pair.parenthesized),
        ]
      )
      let bracketContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      let parenContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[1])
      #expect(!bracketContact.hasValidPhoneNumber)
      #expect(!parenContact.hasValidPhoneNumber)

      let bracketAnalyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: bracketContact,
        defaultRegionCode: pair.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      let parenAnalyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: parenContact,
        defaultRegionCode: pair.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )

      #expect(bracketAnalyzed.repairAction == nil)
      #expect(bracketAnalyzed.proposedPreview == nil)
      #expect(bracketAnalyzed.diagnosis == "Contains non-phone text")
      #expect(bracketAnalyzed.repairAction == parenAnalyzed.repairAction)
      #expect(bracketAnalyzed.proposedPreview == parenAnalyzed.proposedPreview)
      #expect(bracketAnalyzed.diagnosis == parenAnalyzed.diagnosis)
    }

    // 2. Unbalanced, cross-mismatched, or empty brackets/parentheses are rejected across vanity,
    // label-stripping, and multi-number splitting rules.
    let malformedDelimiterCases: [(raw: String, region: String)] = [
      ("+1 [800 FLOWERS", "US"),
      ("+1 (800] FLOWERS", "US"),
      ("+1 [800) FLOWERS", "US"),
      ("+1 ［800 FLOWERS", "US"),
      ("+1 （800］ FLOWERS", "US"),
      ("+1 800] FLOWERS", "US"),
      ("+1 ([800)] FLOWERS", "US"),
      ("+1 [] 800-FLOWERS", "US"),
      ("+1 [415 555-0100 Fax", "US"),
      ("+1 (415] 555-0100 Fax", "US"),
      ("+1 ［415 555-0100 Work", "US"),
      ("+1 [415 555-0100 / +1 415-555-0101", "US"),
      ("+1 (415] 555-0100 / +1 415-555-0101", "US"),
      ("+49 30 123 [45 / +49 30 54321]", "DE"),
      ("+1 415-555-0100 (ext. 123]", "US"),
      ("+1 415-555-0100 [ext. 123)", "US"),
    ]

    for testCase in malformedDelimiterCases {
      let card = makeTestCNContact(
        givenName: "Malformed",
        familyName: "Brackets",
        phones: [(label: CNLabelWork, value: testCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(!contact.hasValidPhoneNumber)

      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: testCase.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.proposedPreview == nil)
    }

    // 3. Malformed square-bracketed explicit-plus prefixes stay explicit-plus invalid (diagnosing
    // "+0" prefixes accurately and never misrouting into Country Codes).
    for zeroBracketPlus in ["[+0] 20 7946 0958", "+[0] 20 7946 0958", "［＋０］ 20 7946 0958"] {
      let card = makeTestCNContact(
        givenName: "Zero",
        familyName: "Bracket",
        phones: [(label: CNLabelWork, value: zeroBracketPlus)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(contact.hasExplicitCountryCode)
      #expect(!contact.hasValidPhoneNumber)
      #expect(CountryCodeResolver.resolve(for: contact, defaultRegionCode: "GB") == nil)

      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: "GB",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.diagnosis == "Invalid +0 country prefix")
    }

    for malformedPlusGroup in [
      "[+415] 555-0100",
      "+[323] 555-0199",
      "+[491] 234567",
      "(+1] 415-555-0100",
      "+(1] 415-555-0100",
      "+[1 415-555-0100",
    ] {
      let card = makeTestCNContact(
        givenName: "Malformed",
        familyName: "PlusBracket",
        phones: [(label: CNLabelWork, value: malformedPlusGroup)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(contact.hasExplicitCountryCode)
      #expect(!contact.hasValidPhoneNumber)
      #expect(CountryCodeResolver.resolve(for: contact, defaultRegionCode: "US") == nil)
      #expect(CountryCodeResolver.resolve(for: contact, defaultRegionCode: "DE") == nil)
    }

    // 4. Legitimate bracketed numeric area/country codes and extensions work cleanly across vanity
    // repairs, unparenthesized label stripping, multi-number splitting, and Contact formatting.
    let validBracketVanityCases: [(raw: String, region: String, expected: String)] = [
      ("+1 [800] FLOWERS", "US", "+1 800-356-9377"),
      ("+1 ［800］ FLOWERS", "US", "+1 800-356-9377"),
      ("[800] 555-CARS", "US", "+1 800-555-2277"),
      ("［800］ 555-CARS", "US", "+1 800-555-2277"),
      ("[+1] 800-FLOWERS", "DE", "+1 800-356-9377"),
      ("+[1] [800] MY-APPLE", "DE", "+1 800-692-7753"),
      ("+1 [800] FLOWERS [ext. 123]", "US", "+1 800-356-9377 ext. 123"),
    ]

    for vanityCase in validBracketVanityCases {
      let card = makeTestCNContact(
        givenName: "Bracket",
        familyName: "Vanity",
        phones: [(label: CNLabelPhoneNumberMain, value: vanityCase.raw)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: vanityCase.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.diagnosis == "Vanity phone number")
      #expect(analyzed.proposedPreview == vanityCase.expected)
      #expect(analyzed.repairAction == .convertVanity(formatted: vanityCase.expected))

      let repaired = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: analyzed))
      #expect(repaired.phoneNumbers[0].value.stringValue == vanityCase.expected)
    }

    for labeledBracketRaw in [
      "+1 [415] 555-0100 Fax",
      "+1 ［415］ 555-0100 Apple Watch",
      "Tel: [415] 555-0100",
    ] {
      let card = makeTestCNContact(
        givenName: "Bracket",
        familyName: "Label",
        phones: [(label: CNLabelWork, value: labeledBracketRaw)]
      )
      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == .stripLabelAnnotation(formatted: "+1 415-555-0100"))
    }

    let splitBracketCard = makeTestCNContact(
      givenName: "Split",
      familyName: "Bracket",
      phones: [(label: CNLabelWork, value: "[415] 555-0100 / [415] 555-0101")]
    )
    let splitBracketItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(
        deviceContact: splitBracketCard,
        devicePhoneNumber: splitBracketCard.phoneNumbers[0]
      ),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(
      splitBracketItem.repairAction == .splitNumbers(["+1 415-555-0100", "+1 415-555-0101"])
    )

    let formatBracketCard = makeTestCNContact(
      givenName: "Format",
      familyName: "Bracket",
      phones: [
        (label: CNLabelWork, value: "[+44] 20 7946 0958 [ext. 123]"),
        (label: CNLabelPhoneNumberMobile, value: "［＋４４］ ７４００ １２３４５６"),
      ]
    )
    let ukBracketExt = Contact(
      deviceContact: formatBracketCard,
      devicePhoneNumber: formatBracketCard.phoneNumbers[0]
    )
    #expect(ukBracketExt.hasExplicitCountryCode)
    #expect(ukBracketExt.hasValidPhoneNumber)
    #expect(ukBracketExt.formattedPhoneNumberIfNeeded() == "+44 20 7946 0958 x123")

    let ukFullwidthBracket = Contact(
      deviceContact: formatBracketCard,
      devicePhoneNumber: formatBracketCard.phoneNumbers[1]
    )
    #expect(ukFullwidthBracket.hasExplicitCountryCode)
    #expect(ukFullwidthBracket.hasValidPhoneNumber)
    #expect(ukFullwidthBracket.formattedPhoneNumberIfNeeded() == "+44 7400 123456")
  }

  @Test
  func invalidNumberAnalyzerSplitsMultiNumbersPreservingExtensionsAndRejectsDTMFStrings() throws {
    // 1. Comma-prefixed extensions (", ext.", ", x", ", (ext. ...)", ", [ext. ...]", fullwidth
    // ", ［ext. ...］") and RFC 3966 ";ext=" combined with ";", ",", "/", "or", "and", "&", NBSP,
    // and "•" separators split cleanly while preserving every segment's extension.
    let multiCases: [(raw: String, expected: [String])] = [
      (
        "415-555-0102, ext. 2345, 415-555-0103",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103"]
      ),
      (
        "415-555-0102, x2345, 415-555-0103, extn. 6789",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103 ext. 6789"]
      ),
      (
        "415-555-0102, (ext. 2345), 415-555-0103",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103"]
      ),
      (
        "415-555-0102, [ext. 2345] / 415-555-0103",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103"]
      ),
      (
        "415-555-0102, [ext. 2345], 415-555-0103",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103"]
      ),
      (
        "415-555-0102, ［ext. ２３４５］, 415-555-0103",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103"]
      ),
      (
        "415-555-0102, （ext. 2345） / 415-555-0103",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103"]
      ),
      (
        "415-555-0102, (#2345), 415-555-0103, [#6789]",
        ["+1 415-555-0102 ext. 2345", "+1 415-555-0103 ext. 6789"]
      ),
      (
        "415-555-0106;ext=4567; 415-555-0107",
        ["+1 415-555-0106 ext. 4567", "+1 415-555-0107"]
      ),
      (
        "415-555-0106;EXT=4567;415-555-0107;ext=8901",
        ["+1 415-555-0106 ext. 4567", "+1 415-555-0107 ext. 8901"]
      ),
      (
        "+44 20 7946 0958;ext=101; +1 415-555-0107, [ext. 202]",
        ["+44 20 7946 0958 x101", "+1 415-555-0107 ext. 202"]
      ),
      (
        "415-555-0108\u{00A0}Or\u{00A0}415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
      (
        "415-555-0108 and 415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
      (
        "415-555-0108\u{00A0}AND\u{00A0}415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
      (
        "415-555-0108\u{202F}&\u{202F}415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
      (
        "415-555-0108&415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
      (
        "415-555-0108\nor 415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
      (
        "415-555-0108 • 415-555-0109",
        ["+1 415-555-0108", "+1 415-555-0109"]
      ),
    ]

    for multiCase in multiCases {
      let card = makeTestCNContact(
        givenName: "Multi",
        familyName: "Extension",
        phones: [(label: CNLabelWork, value: multiCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(!contact.hasValidPhoneNumber)

      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.diagnosis == "\(multiCase.expected.count) numbers in one field")
      #expect(analyzed.proposedPreview == multiCase.expected.joined(separator: " • "))
      #expect(analyzed.repairAction == .splitNumbers(multiCase.expected))

      let repaired = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: analyzed))
      #expect(repaired.phoneNumbers.map(\.value.stringValue) == multiCase.expected)
    }

    // 2. DTMF pause/wait dial strings (single and multi-pause, with or without ";ext=" or "#")
    // remain unsplit with nil repairAction and unchanged diagnostics.
    let dtmfCases: [(raw: String, expectedDiagnosis: String)] = [
      ("415-555-0100,1234", "Unrecognized number format"),
      ("415-555-0100;1234", "Unrecognized number format"),
      ("+1 415-555-0100,1234", "Unrecognized number format"),
      ("+1 415-555-0100;1234", "Unrecognized number format"),
      ("(800) 555-0199,1234#", "Unrecognized number format"),
      ("+16699006833,,8582345678", "Too long (21 digits)"),
      ("+16699006833;;8582345678", "Too long (21 digits)"),
      ("415-555-0100;ext=1234,,8582345678", "Contains non-phone text"),
      ("415-555-0100;ext=1234;5678", "Contains non-phone text"),
      ("415-555-0100,1234;ext=5678", "Unrecognized number format"),
    ]

    for dtmfCase in dtmfCases {
      let card = makeTestCNContact(
        givenName: "Conference",
        familyName: "Bridge",
        phones: [(label: CNLabelWork, value: dtmfCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(!contact.hasValidPhoneNumber)
      #expect(CountryCodeResolver.resolve(for: contact, defaultRegionCode: "US") == nil)

      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.proposedPreview == nil)
      #expect(analyzed.diagnosis == dtmfCase.expectedDiagnosis)
    }
  }

  @MainActor
  @Test
  func liveSearchMatchesCommaPrefixedBracketedExtensionsOnNonTrailingMultiNumberSegments() async {
    // 1. Direct segment-splitting assertions confirm ASCII and fullwidth square-bracketed,
    // parenthesized, bare comma-prefixed, and ";ext=" extensions remain attached to their owning
    // phone body across multi-number delimiters.
    #expect(
      CountryCodeResolver.splitMultiNumberSegments("415-555-0102, [ext. 2345], 415-555-0103")
        == ["415-555-0102, [ext. 2345]", "415-555-0103"]
    )
    #expect(
      CountryCodeResolver.splitMultiNumberSegments("415-555-0102, ［ext. ２３４５］, 415-555-0103")
        == ["415-555-0102, [ext. 2345]", "415-555-0103"]
    )
    #expect(
      CountryCodeResolver.splitMultiNumberSegments("415-555-0102, (ext. 2345), 415-555-0103")
        == ["415-555-0102, (ext. 2345)", "415-555-0103"]
    )
    #expect(
      CountryCodeResolver.splitMultiNumberSegments("415-555-0102, ext. 2345, 415-555-0103")
        == ["415-555-0102, ext. 2345", "415-555-0103"]
    )
    #expect(
      CountryCodeResolver.splitMultiNumberSegments("415-555-0102;ext=2345; 415-555-0103")
        == ["415-555-0102;ext=2345", "415-555-0103"]
    )

    // 2. Include unrepairable second segments ("555-0199") so proposedPreview is nil and live
    // search must match directly through raw multi-number segment splitting rather than preview
    // bullets, alongside repairable multi-number items and decoys.
    let asciiSquareUnrepairableCard = makeTestCNContact(
      givenName: "AsciiSquare",
      familyName: "Unrepairable",
      phones: [(label: CNLabelWork, value: "415-555-0102, [ext. 2345], 555-0199")]
    )
    let fullwidthSquareUnrepairableCard = makeTestCNContact(
      givenName: "FullwidthSquare",
      familyName: "Unrepairable",
      phones: [(label: CNLabelWork, value: "415-555-0103, ［ext. ３４５６］, 555-0199")]
    )
    let bracketHashUnrepairableCard = makeTestCNContact(
      givenName: "BracketHash",
      familyName: "Unrepairable",
      phones: [(label: CNLabelWork, value: "415-555-0104, ［#4567］ / 555-0199")]
    )
    let roundParenUnrepairableCard = makeTestCNContact(
      givenName: "RoundParen",
      familyName: "Unrepairable",
      phones: [(label: CNLabelWork, value: "415-555-0105, （ext. 5678）, 555-0199")]
    )
    let commaBareExtUnrepairableCard = makeTestCNContact(
      givenName: "CommaBare",
      familyName: "Unrepairable",
      phones: [(label: CNLabelWork, value: "415-555-0106, ext. 6789, 555-0199")]
    )
    let semicolonExtUnrepairableCard = makeTestCNContact(
      givenName: "SemicolonRFC",
      familyName: "Unrepairable",
      phones: [(label: CNLabelWork, value: "415-555-0107;ext=7890; 555-0199")]
    )
    let asciiSquareRepairableCard = makeTestCNContact(
      givenName: "AsciiSquare",
      familyName: "Repairable",
      phones: [(label: CNLabelWork, value: "415-555-0108, [ext. 8901], 415-555-0109")]
    )
    let subscriberDecoyCard = makeTestCNContact(
      givenName: "Subscriber",
      familyName: "Decoy",
      phones: [(label: CNLabelWork, value: "415-523-4500, [Work], 555-0199")]
    )
    let proseBodyDecoyCard = makeTestCNContact(
      givenName: "ProseBody",
      familyName: "Decoy",
      phones: [(label: CNLabelWork, value: "Call, [ext. 9999], 415-555-0150")]
    )

    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.allRecords =
      [
        asciiSquareUnrepairableCard,
        fullwidthSquareUnrepairableCard,
        bracketHashUnrepairableCard,
        roundParenUnrepairableCard,
        commaBareExtUnrepairableCard,
        semicolonExtUnrepairableCard,
        asciiSquareRepairableCard,
        subscriberDecoyCard,
        proseBodyDecoyCard,
      ]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.invalidNumberItems.count == 9)

    let unrepairableItems = viewModel.invalidNumberItems.filter { item in
      if item.contact.name.hasSuffix("Unrepairable") {
        return true
      } else {
        return false
      }
    }
    #expect(unrepairableItems.count == 6)
    for item in unrepairableItems {
      #expect(item.proposedPreview == nil)
    }

    let expectedMatches: [(query: String, expectedName: String)] = [
      ("ext 2345", "AsciiSquare Unrepairable"),
      ("x 2345", "AsciiSquare Unrepairable"),
      ("ext 3456", "FullwidthSquare Unrepairable"),
      ("x 3456", "FullwidthSquare Unrepairable"),
      ("ext 4567", "BracketHash Unrepairable"),
      ("x 4567", "BracketHash Unrepairable"),
      ("ext 5678", "RoundParen Unrepairable"),
      ("x 5678", "RoundParen Unrepairable"),
      ("ext 6789", "CommaBare Unrepairable"),
      ("x 6789", "CommaBare Unrepairable"),
      ("ext 7890", "SemicolonRFC Unrepairable"),
      ("x 7890", "SemicolonRFC Unrepairable"),
      ("ext 8901", "AsciiSquare Repairable"),
      ("x 8901", "AsciiSquare Repairable"),
    ]

    for testCase in expectedMatches {
      viewModel.searchText = testCase.query
      #expect(
        viewModel.filteredInvalidNumberItems.map(\.contact.name) == [testCase.expectedName]
      )
    }

    for nonMatchingQuery in ["ext 9999", "x 9999"] {
      viewModel.searchText = nonMatchingQuery
      #expect(viewModel.filteredInvalidNumberItems.isEmpty)
    }
  }

  @Test
  func unsplitTildeLineRangesAreRejectedAcrossAllEnginesWithoutFusingEndpoints() throws {
    let rangeCases: [(raw: String, region: String)] = [
      ("+49 30 12-00~12-09", "DE"),
      ("030 12-00~12-09", "DE"),
      ("+49 30 12345~9 ext. 10", "DE"),
      ("030 12345~9 ext. 10", "DE"),
      ("+49 30 12345∼9", "DE"),
      ("030 12345⁓9", "DE"),
      ("+49 30 12345～9", "DE"),
      ("+49 30 12345˜9", "DE"),
      ("+81 3-1234-5670~9", "JP"),
      ("+81 3-1234-5670〜9", "JP"),
      ("03-1234-5670〰9", "JP"),
      ("+49 30 1234-0000~1234-0009", "DE"),
      ("+49 30 12345 ext. 10~19", "DE"),
      ("030 12345~9", "DE"),
    ]

    // 1. Contact.init, CountryCodeResolver, and InvalidNumberAnalyzer all reject unsplit tilde
    // ranges without fusing range endpoints into valid subscriber numbers, and diagnose them as
    // "Phone number range".
    for rangeCase in rangeCases {
      let card = makeTestCNContact(
        givenName: "Tilde",
        familyName: "Range",
        phones: [(label: CNLabelWork, value: rangeCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(!contact.hasValidPhoneNumber)
      #expect(!contact.needsFormatting())
      #expect(contact.formattedPhoneNumberIfNeeded() == nil)
      #expect(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: rangeCase.region
        ) == nil
      )
      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: rangeCase.region
        ) == nil
      )
      #expect(CountryCodeResolver.compatibleOverrideRegionCodes(for: contact).isEmpty)

      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: rangeCase.region,
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.proposedPreview == nil)
      #expect(analyzed.diagnosis == "Phone number range")
    }

    // 2. AddressBookCountryProfile never counts explicit-plus tilde ranges toward region frequency
    // or prefix statistics.
    let deTildeCard = makeTestCNContact(
      givenName: "Berlin",
      familyName: "Switchboard",
      phones: [
        (label: CNLabelWork, value: "+49 30 12-00~12-09"),
        (label: CNLabelWork, value: "+49 30 12345∼9"),
      ]
    )
    let builtProfile = AddressBookCountryProfile.build(
      from: makePhoneContacts(from: deTildeCard),
      additionalDeviceContacts: [deTildeCard]
    )
    #expect(builtProfile.regionCounts["DE"] == nil)
    #expect(builtProfile.siblingRegionsByContactID[deTildeCard.identifier] == nil)
    #expect(builtProfile.prefix3CountsByRegion["DE"] == nil)
    #expect(builtProfile.prefix4CountsByRegion["DE"] == nil)

    // 3. CardPolishEngine never collapses a tilde range into its fused-digit counterpart or
    // upgrades a blank label from a fused parse.
    let sameCardWithRangeAndFused = makeTestCNContact(
      givenName: "Office",
      familyName: "Lines",
      phones: [
        (label: "", value: "+49 30 12345~9"),
        (label: CNLabelWork, value: "+49 30 123459"),
        (label: CNLabelOther, value: "030 12-00~12-09"),
        (label: CNLabelWork, value: "+49 30 12001209"),
      ]
    )
    let polishItems = CardPolishEngine.detectItems(
      from: [sameCardWithRangeAndFused],
      defaultRegionCode: "DE",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(polishItems.isEmpty)

    // 4. DuplicateDetector never matches a tilde range card against a card holding the fused
    // subscriber digits, and ContactMerger preserves both phones verbatim when cards share an
    // email address.
    let rangeHotelCard = makeTestCNContact(
      givenName: "Tokyo",
      familyName: "Desk",
      phones: [(label: CNLabelWork, value: "+81 3-1234-5670~9")]
    )
    let fusedHotelCard = makeTestCNContact(
      givenName: "Osaka",
      familyName: "Branch",
      phones: [(label: CNLabelWork, value: "+81 3-1234-56709")]
    )
    let berlinRangeCard = makeTestCNContact(
      givenName: "Berlin",
      familyName: "HQ",
      phones: [(label: CNLabelWork, value: "030 12345⁓9")]
    )
    let berlinFusedCard = makeTestCNContact(
      givenName: "Munich",
      familyName: "Office",
      phones: [(label: CNLabelWork, value: "+49 30 123459")]
    )
    let noFalseDupGroups = DuplicateDetector.detectGroups(
      from: [rangeHotelCard, fusedHotelCard, berlinRangeCard, berlinFusedCard],
      defaultRegionCode: "DE"
    )
    #expect(noFalseDupGroups.isEmpty)

    let sharedEmailRangeCard = makeTestCNContact(
      givenName: "Clara",
      familyName: "Vogel",
      phones: [(label: CNLabelWork, value: "+49 30 12345~9")],
      emails: [(label: CNLabelWork, value: "clara@example.de")]
    )
    let sharedEmailFusedCard = makeTestCNContact(
      givenName: "Clara",
      familyName: "Vogel",
      phones: [(label: CNLabelWork, value: "+49 30 123459")],
      emails: [(label: CNLabelWork, value: "clara@example.de")]
    )
    let emailMergedGroups = DuplicateDetector.detectGroups(
      from: [sharedEmailRangeCard, sharedEmailFusedCard],
      defaultRegionCode: "DE"
    )
    let mergedCard = try #require(emailMergedGroups.first?.mergeOperation.survivorMutableContact)
    #expect(mergedCard.phoneNumbers.count == 2)
    #expect(
      Set(mergedCard.phoneNumbers.map(\.value.stringValue)) == [
        "+49 30 12345~9",
        "+49 30 123459",
      ]
    )

    // 5. InvalidNumberAnalyzer never repairs label-annotated, vanity, or multi-number strings
    // containing tilde ranges into fused subscriber numbers, while preserving non-range diagnoses.
    let nonRepairableWithTilde: [(raw: String, expectedDiagnosis: String)] = [
      ("+49 30 12345~9 Fax", "Contains non-phone text"),
      ("+49 30 123-ABCD~9", "Contains non-phone text"),
      ("+49 30 12345~9 / +49 30 987654", "Phone number range"),
      ("Call 9am~5pm", "Contains non-phone text"),
      ("10:00~18:00", "Unrecognized number format"),
      ("+049 30 12345~9", "Invalid +0 country prefix"),
    ]
    for testCase in nonRepairableWithTilde {
      let card = makeTestCNContact(
        givenName: "Edge",
        familyName: "Tilde",
        phones: [(label: CNLabelWork, value: testCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(!contact.hasValidPhoneNumber)

      let analyzed = InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: "DE",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(analyzed.repairAction == nil)
      #expect(analyzed.proposedPreview == nil)
      #expect(analyzed.diagnosis == testCase.expectedDiagnosis)
    }
  }

  @MainActor
  @Test
  func makeOverrideCandidateEnforcesZeroOneOneAndZeroZeroGroupBoundaries() async throws {
    // 1. UK 011X 4-digit area codes ("0114 312 3456", "(0114) 312-3456", "0113 ...", "0117 ...",
    // "0118 ...") must never slice "011" mid-group into bogus 8-digit/6-digit foreign numbers
    // (such as Austria +43 1 23456 or Denmark +45 43 12 34 56).
    let ukAreaCodeCases: [(raw: String, expectedGBE164: String)] = [
      ("0114 312 3456", "+441143123456"),
      ("(0114) 312-3456", "+441143123456"),
      ("0113 245 6789", "+441132456789"),
      ("0115 941 2345", "+441159412345"),
      ("0116 254 1234", "+441162541234"),
      ("0117 926 1234", "+441179261234"),
      ("0118 958 1234", "+441189581234"),
    ]
    for ukCase in ukAreaCodeCases {
      let card = makeTestCNContact(
        givenName: "Sheffield",
        familyName: "Office",
        phones: [(label: CNLabelWork, value: ukCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      let gbCandidate = try #require(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "GB")
      )
      #expect(gbCandidate.e164 == ukCase.expectedGBE164)

      for bogusRegion in ["AT", "DK", "NO", "SE", "JE", "GG", "IM"] {
        #expect(
          CountryCodeResolver.makeOverrideCandidate(
            for: contact,
            regionCode: bogusRegion
          ) == nil
        )
      }

      let compatible = CountryCodeResolver.compatibleOverrideRegionCodes(for: contact)
      #expect(compatible.contains("GB"))
      #expect(!compatible.contains("AT"))
      #expect(!compatible.contains("DK"))
      #expect(!compatible.contains("NO"))
    }

    // 2. Post-IDD calling-code mid-group splits ("011 4312 3456", "011 2345 6789",
    // "00 (646) 556-7890") and mid-group "00" splits ("004 312 3456") are also rejected.
    let delhiCard = makeTestCNContact(
      givenName: "Delhi",
      familyName: "Landline",
      phones: [(label: CNLabelWork, value: "011 4312 3456")]
    )
    let delhiContact = Contact(
      deviceContact: delhiCard,
      devicePhoneNumber: delhiCard.phoneNumbers[0]
    )
    let inCandidate = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: delhiContact, regionCode: "IN")
    )
    #expect(inCandidate.e164 == "+911143123456")
    #expect(CountryCodeResolver.makeOverrideCandidate(for: delhiContact, regionCode: "AT") == nil)
    #expect(CountryCodeResolver.makeOverrideCandidate(for: delhiContact, regionCode: "DK") == nil)

    let cairoCard = makeTestCNContact(
      givenName: "Cairo",
      familyName: "Mobile",
      phones: [(label: CNLabelPhoneNumberMobile, value: "011 2345 6789")]
    )
    let cairoContact = Contact(
      deviceContact: cairoCard,
      devicePhoneNumber: cairoCard.phoneNumbers[0]
    )
    let egCandidate = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: cairoContact, regionCode: "EG")
    )
    #expect(egCandidate.e164 == "+201123456789")
    #expect(CountryCodeResolver.makeOverrideCandidate(for: cairoContact, regionCode: "DK") == nil)
    #expect(CountryCodeResolver.makeOverrideCandidate(for: cairoContact, regionCode: "NO") == nil)

    let midGroup00Card = makeTestCNContact(
      givenName: "MidGroup",
      familyName: "ZeroZero",
      phones: [
        (label: CNLabelWork, value: "004 312 3456"),
        (label: CNLabelWork, value: "00 (646) 556-7890"),
      ]
    )
    let midGroup004 = Contact(
      deviceContact: midGroup00Card,
      devicePhoneNumber: midGroup00Card.phoneNumbers[0]
    )
    let midGroup00NZ = Contact(
      deviceContact: midGroup00Card,
      devicePhoneNumber: midGroup00Card.phoneNumbers[1]
    )
    #expect(CountryCodeResolver.makeOverrideCandidate(for: midGroup004, regionCode: "AT") == nil)
    #expect(CountryCodeResolver.makeOverrideCandidate(for: midGroup004, regionCode: "DK") == nil)
    #expect(CountryCodeResolver.makeOverrideCandidate(for: midGroup00NZ, regionCode: "NZ") == nil)

    // 3. Genuine grouped and ungrouped "011 ...", "00 ...", and "00CC ..." shared-calling-code
    // overrides continue to succeed cleanly.
    for nanpIDDRaw in [
      "011 1 800 555 0199",
      "01118005550199",
      "00 1 800 555 0199",
      "001 800 555 0199",
      "0018005550199",
    ] {
      let card = makeTestCNContact(
        givenName: "NorthAmerica",
        familyName: "TollFree",
        phones: [(label: CNLabelWork, value: nanpIDDRaw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      let caCandidate = try #require(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "CA")
      )
      #expect(caCandidate.regionCode == "CA")
      #expect(caCandidate.e164 == "+18005550199")

      let compatible = CountryCodeResolver.compatibleOverrideRegionCodes(for: contact)
      #expect(compatible.isSuperset(of: ["US", "CA"]))
    }

    // Verify "011 1 805 555 0199" never appends un-stripped without011 ("18055550199"), which
    // would fabricate an 11-digit Chinese mobile number (+86 180 5555 0199), and mid-group
    // "0111 415 555 0100" rejects NANP strictParsed mid-group slicing.
    let santaBarbara011Card = makeTestCNContact(
      givenName: "SantaBarbara",
      familyName: "Direct",
      phones: [
        (label: CNLabelWork, value: "011 1 805 555 0199"),
        (label: CNLabelWork, value: "0111 415 555 0100"),
      ]
    )
    let santaBarbara011 = Contact(
      deviceContact: santaBarbara011Card,
      devicePhoneNumber: santaBarbara011Card.phoneNumbers[0]
    )
    let midGroup0111 = Contact(
      deviceContact: santaBarbara011Card,
      devicePhoneNumber: santaBarbara011Card.phoneNumbers[1]
    )
    #expect(!CountryCodeResolver.compatibleOverrideRegionCodes(for: santaBarbara011).contains("CN"))
    #expect(CountryCodeResolver.makeOverrideCandidate(for: midGroup0111, regionCode: "US") == nil)
    #expect(CountryCodeResolver.makeOverrideCandidate(for: midGroup0111, regionCode: "CA") == nil)

    for ukIDDRaw in [
      "011 44 800 735 1234",
      "011448007351234",
      "00 44 800 735 1234",
      "0044 800 735 1234",
      "00448007351234",
    ] {
      let card = makeTestCNContact(
        givenName: "Channel",
        familyName: "Islands",
        phones: [(label: CNLabelWork, value: ukIDDRaw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      for region in ["JE", "GG"] {
        let candidate = try #require(
          CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: region)
        )
        #expect(candidate.regionCode == region)
        #expect(candidate.e164 == "+448007351234")
      }

      let compatible = CountryCodeResolver.compatibleOverrideRegionCodes(for: contact)
      #expect(compatible.isSuperset(of: ["GB", "JE", "GG"]))
    }

    // 4. End-to-end ContactListViewModel.selectCountryCode rejects Sheffield -> AT/DK while
    // allowing valid shared-calling-code overrides on "011 ..." and "0044 ...".
    let vmCard = makeTestCNContact(
      givenName: "Override",
      familyName: "Flow",
      phones: [
        (label: CNLabelWork, value: "0114 312 3456"),
        (label: CNLabelWork, value: "011 1 800 555 0199"),
        (label: CNLabelWork, value: "0044 800 735 1234"),
      ]
    )
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    prefs.savePinnedRegionCodes(["GB"])
    let store = EnhancementMockStore()
    store.allRecords = makePhoneContacts(from: vmCard).map(StreamedContactRecord.phoneEntry)
    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()

    let sheffieldItem = try #require(
      viewModel.countryCodeItems.first(where: { $0.contact.phoneNumber == "0114 312 3456" })
    )
    viewModel.selectCountryCode("AT", for: sheffieldItem.id)
    #expect(viewModel.operationErrorMessage != nil)
    viewModel.operationErrorMessage = nil
    viewModel.selectCountryCode("DK", for: sheffieldItem.id)
    #expect(viewModel.operationErrorMessage != nil)
    viewModel.operationErrorMessage = nil
    let unchangedSheffield = try #require(
      viewModel.countryCodeItems.first(where: { $0.id == sheffieldItem.id })
    )
    #expect(unchangedSheffield.selectedCandidate.regionCode == "GB")
    #expect(unchangedSheffield.selectedCandidate.e164 == "+441143123456")

    let nanp011Item = try #require(
      viewModel.countryCodeItems.first(where: { $0.contact.phoneNumber == "011 1 800 555 0199" })
    )
    viewModel.selectCountryCode("CA", for: nanp011Item.id)
    #expect(viewModel.operationErrorMessage == nil)
    let updatedNanp011 = try #require(
      viewModel.countryCodeItems.first(where: { $0.id == nanp011Item.id })
    )
    #expect(updatedNanp011.selectedCandidate.regionCode == "CA")
    #expect(updatedNanp011.selectedCandidate.e164 == "+18005550199")

    let uk0044Item = try #require(
      viewModel.countryCodeItems.first(where: { $0.contact.phoneNumber == "0044 800 735 1234" })
    )
    viewModel.selectCountryCode("JE", for: uk0044Item.id)
    #expect(viewModel.operationErrorMessage == nil)
    let updatedUK0044 = try #require(
      viewModel.countryCodeItems.first(where: { $0.id == uk0044Item.id })
    )
    #expect(updatedUK0044.selectedCandidate.regionCode == "JE")
    #expect(updatedUK0044.selectedCandidate.e164 == "+448007351234")
  }

  @Test
  func cardPolishDistinguishesBlankEntriesFromDuplicatesWithAccurateSingularPluralCopy() throws {
    // 1. Single blank or whitespace-only email entry emits "Remove 1 blank email" with
    // "1 email → 0 emails" (never "Remove 1 duplicate email" or "1 emails → 0 unique").
    for singleBlankValue in ["", "   \t\n "] {
      let card = makeTestCNContact(
        givenName: "Alice",
        familyName: "Mercer",
        phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0101")],
        emails: [(label: CNLabelWork, value: singleBlankValue)]
      )
      let item = try #require(
        CardPolishEngine.detectItems(from: [card], defaultRegionCode: "US").first
      )
      #expect(item.updatedMutableContact.emailAddresses.isEmpty)
      #expect(
        item.changes == [
          CardPolishChange(
            id: "blank-emails",
            badge: "Remove 1 blank email",
            beforeSummary: "1 email",
            afterSummary: "0 emails"
          )
        ]
      )
    }

    // 2. Multiple blank email entries pluralize cleanly ("Remove 2 blank emails", "2 emails → 0 emails").
    let twoBlanksCard = makeTestCNContact(
      givenName: "Brian",
      familyName: "Cole",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0102")],
      emails: [
        (label: CNLabelHome, value: ""),
        (label: CNLabelWork, value: "   "),
      ]
    )
    let twoBlanksItem = try #require(
      CardPolishEngine.detectItems(from: [twoBlanksCard], defaultRegionCode: "US").first
    )
    #expect(twoBlanksItem.updatedMutableContact.emailAddresses.isEmpty)
    #expect(
      twoBlanksItem.changes == [
        CardPolishChange(
          id: "blank-emails",
          badge: "Remove 2 blank emails",
          beforeSummary: "2 emails",
          afterSummary: "0 emails"
        )
      ]
    )

    // 3. Valid email preceded by a blank email on a nameless card uses the non-empty email as its
    // displayName and emits singular "1 email" in afterSummary ("2 emails → 1 email").
    let leadingBlankEmailCard = makeTestCNContact(
      emails: [
        (label: CNLabelOther, value: "  "),
        (label: CNLabelWork, value: "alice@example.com"),
      ]
    )
    let leadingBlankItem = try #require(
      CardPolishEngine.detectItems(from: [leadingBlankEmailCard], defaultRegionCode: "US").first
    )
    #expect(leadingBlankItem.displayName == "alice@example.com")
    #expect(leadingBlankItem.proposedDisplayName == "alice@example.com")
    #expect(
      leadingBlankItem.updatedMutableContact.emailAddresses.map { String($0.value) } == [
        "alice@example.com"
      ]
    )
    #expect(
      leadingBlankItem.changes == [
        CardPolishChange(
          id: "blank-emails",
          badge: "Remove 1 blank email",
          beforeSummary: "2 emails",
          afterSummary: "1 email"
        )
      ]
    )

    // 4. Duplicate emails without blanks emit accurate singular/plural duplicate copy.
    let twoDupEmailsCard = makeTestCNContact(
      givenName: "Clara",
      familyName: "Diaz",
      emails: [
        (label: CNLabelWork, value: "clara@example.com"),
        (label: CNLabelHome, value: "clara@example.com"),
      ]
    )
    let twoDupItem = try #require(
      CardPolishEngine.detectItems(from: [twoDupEmailsCard], defaultRegionCode: "US").first
    )
    #expect(
      twoDupItem.changes == [
        CardPolishChange(
          id: "dup-emails",
          badge: "Remove 1 duplicate email",
          beforeSummary: "2 emails",
          afterSummary: "1 unique"
        )
      ]
    )

    let threeDupEmailsCard = makeTestCNContact(
      givenName: "Clara",
      familyName: "Diaz",
      emails: [
        (label: CNLabelWork, value: "clara@example.com"),
        (label: CNLabelHome, value: "clara@example.com"),
        (label: CNLabelOther, value: "clara@example.com"),
      ]
    )
    let threeDupItem = try #require(
      CardPolishEngine.detectItems(from: [threeDupEmailsCard], defaultRegionCode: "US").first
    )
    #expect(
      threeDupItem.changes == [
        CardPolishChange(
          id: "dup-emails",
          badge: "Remove 2 duplicate emails",
          beforeSummary: "3 emails",
          afterSummary: "1 unique"
        )
      ]
    )

    // 5. Combined blank, duplicate, and padded ALL-CAPS emails on one card chain cleanly
    // ("4 emails → 2 emails" then "2 emails → 1 unique").
    let combinedEmailCard = makeTestCNContact(
      givenName: "Derek",
      familyName: "Lin",
      emails: [
        (label: CNLabelOther, value: ""),
        (label: CNLabelWork, value: "  DEREK@EXAMPLE.COM  "),
        (label: CNLabelHome, value: "derek@example.com"),
        (label: CNLabelOther, value: "   "),
      ]
    )
    let combinedItem = try #require(
      CardPolishEngine.detectItems(from: [combinedEmailCard], defaultRegionCode: "US").first
    )
    #expect(
      combinedItem.updatedMutableContact.emailAddresses.map { String($0.value) } == [
        "derek@example.com"
      ]
    )
    #expect(
      combinedItem.changes == [
        CardPolishChange(
          id: "blank-emails",
          badge: "Remove 2 blank emails",
          beforeSummary: "4 emails",
          afterSummary: "2 emails"
        ),
        CardPolishChange(
          id: "dup-emails",
          badge: "Remove 1 duplicate email",
          beforeSummary: "2 emails",
          afterSummary: "1 unique"
        ),
        CardPolishChange(
          id: "clean-email",
          badge: "Clean email format",
          beforeSummary: "  DEREK@EXAMPLE.COM  ",
          afterSummary: "derek@example.com"
        ),
      ]
    )

    // 6. Sibling phone, name, company, and incomplete-card summaries handle blank slots and
    // singular/plural copy cleanly.
    let blankRawLabelPhoneOnly = makeTestCNContact(
      givenName: "Eva",
      familyName: "Stone",
      phones: [(label: "CELL", value: "   ")]
    )
    #expect(
      CardPolishEngine.detectItems(from: [blankRawLabelPhoneOnly], defaultRegionCode: "US").isEmpty
    )

    let dupPhonesPlusBlankSlot = makeTestCNContact(
      givenName: "Frank",
      familyName: "West",
      phones: [
        (label: "VOICE", value: ""),
        (label: CNLabelHome, value: "+1 415-555-0109"),
        (label: CNLabelWork, value: "+1 415-555-0109"),
      ]
    )
    let phoneItem = try #require(
      CardPolishEngine.detectItems(from: [dupPhonesPlusBlankSlot], defaultRegionCode: "US").first
    )
    #expect(
      phoneItem.changes == [
        CardPolishChange(
          id: "dup-phones",
          badge: "Remove 1 duplicate number",
          beforeSummary: "2 phone entries",
          afterSummary: "+1 415-555-0109"
        )
      ]
    )
    #expect(phoneItem.updatedMutableContact.phoneNumbers.count == 2)
    #expect(phoneItem.updatedMutableContact.phoneNumbers[0].label == "VOICE")

    let blankNameAndCompanyCard = makeTestCNContact(
      givenName: "   ",
      organizationName: "  ",
      phones: [(label: CNLabelWork, value: "+1 415-555-0110")]
    )
    let blankNameOrgItem = try #require(
      CardPolishEngine.detectItems(from: [blankNameAndCompanyCard], defaultRegionCode: "US").first
    )
    #expect(blankNameOrgItem.updatedMutableContact.givenName.isEmpty)
    #expect(blankNameOrgItem.updatedMutableContact.organizationName.isEmpty)
    #expect(
      blankNameOrgItem.changes == [
        CardPolishChange(
          id: "name-space",
          badge: "Remove blank name",
          beforeSummary: "whitespace",
          afterSummary: "cleared"
        ),
        CardPolishChange(
          id: "org-space",
          badge: "Remove blank company",
          beforeSummary: "whitespace",
          afterSummary: "cleared"
        ),
      ]
    )

    let namelessTwoPoints = makeTestCNContact(
      phones: [
        (label: CNLabelHome, value: "+1 415-555-0111"),
        (label: CNLabelWork, value: "+1 415-555-0112"),
      ]
    )
    let namelessThreePoints = makeTestCNContact(
      phones: [
        (label: CNLabelHome, value: "+1 415-555-0113"),
        (label: CNLabelWork, value: "+1 415-555-0114"),
      ],
      emails: [(label: CNLabelWork, value: "anon@example.com")]
    )
    let incompleteItems = IncompleteCardsEngine.detectItems(
      from: [namelessTwoPoints, namelessThreePoints]
    )
    let twoPointsItem = try #require(
      incompleteItems.first(where: { item in
        return item.id == namelessTwoPoints.identifier
      })
    )
    let threePointsItem = try #require(
      incompleteItems.first(where: { item in
        return item.id == namelessThreePoints.identifier
      })
    )
    #expect(twoPointsItem.detailSummary == "No name • +1 more field")
    #expect(threePointsItem.detailSummary == "No name • +2 more fields")
  }

  @Test
  func makeOverrideCandidatePreservesExplicitPlusAndDialedIDDCallingCodes() throws {
    // 1. Explicit '+' / '(+CC)' / '+(CC)' / '[+CC]' / '+[CC]' inputs validate territory and
    // calling code without falling through to rawDigits prepending.
    let usPlusVariants = [
      "+1 805-555-0199",
      "[+1] 805-555-0199",
      "(+1) 805-555-0199",
      "+(1) 805-555-0199",
      "+[1] 805-555-0199",
    ]
    for raw in usPlusVariants {
      let card = makeTestCNContact(
        givenName: "Santa",
        familyName: "Barbara",
        phones: [(label: CNLabelPhoneNumberMobile, value: raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      let usCandidate = try #require(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "US")
      )
      #expect(usCandidate.regionCode == "US")
      #expect(usCandidate.e164 == "+18055550199")
      #expect(CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "CN") == nil)
      #expect(CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "CA") == nil)
      #expect(CountryCodeResolver.compatibleOverrideRegionCodes(for: contact) == ["US"])
    }

    let sharedNanpPlusVariants = [
      "+1 800-555-0199",
      "(+1) 800-555-0199",
      "+(1) 800-555-0199",
      "[+1] 800-555-0199",
      "+[1] 800-555-0199",
    ]
    for raw in sharedNanpPlusVariants {
      let card = makeTestCNContact(
        givenName: "Shared",
        familyName: "TollFree",
        phones: [(label: CNLabelWork, value: raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      let caCandidate = try #require(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "CA")
      )
      #expect(caCandidate.regionCode == "CA")
      #expect(caCandidate.e164 == "+18005550199")
      #expect(CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "RU") == nil)
      #expect(CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "CN") == nil)
    }

    let sgPlusCard = makeTestCNContact(
      givenName: "Singapore",
      familyName: "Direct",
      phones: [
        (label: CNLabelPhoneNumberMobile, value: "+65 9234 3456"),
        (label: CNLabelWork, value: "[+1] 800-555-0199 ext. 42"),
      ]
    )
    let sgPlusContact = Contact(
      deviceContact: sgPlusCard,
      devicePhoneNumber: sgPlusCard.phoneNumbers[0]
    )
    let sgCandidate = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: sgPlusContact, regionCode: "SG")
    )
    #expect(sgCandidate.e164 == "+6592343456")
    #expect(CountryCodeResolver.makeOverrideCandidate(for: sgPlusContact, regionCode: "US") == nil)
    #expect(CountryCodeResolver.compatibleOverrideRegionCodes(for: sgPlusContact) == ["SG"])

    let bracketedExtContact = Contact(
      deviceContact: sgPlusCard,
      devicePhoneNumber: sgPlusCard.phoneNumbers[1]
    )
    let caExtCandidate = try #require(
      CountryCodeResolver.makeOverrideCandidate(for: bracketedExtContact, regionCode: "CA")
    )
    #expect(caExtCandidate.e164 == "+18005550199")
    #expect(caExtCandidate.parsedPhoneNumber.numberExtension == "42")

    // 2. Malformed explicit '+' / '(+...)' / '[+...]' inputs are strictly rejected across all
    // regions without falling back to rawDigits.
    let malformedPlusInputs = [
      "+07400 123456",
      "(+0) 7400 123456",
      "[+0] 7400 123456",
      "+(0) 7400 123456",
      "(+415) 555-0100",
      "[+415] 555-0100",
      "+(415) 555-0100",
      "+[415] 555-0100",
      "(+1 800) 555-0199",
      "+(1 800) 555-0199",
      "[+1 800] 555-0199",
    ]
    for malformed in malformedPlusInputs {
      let card = makeTestCNContact(
        givenName: "Malformed",
        familyName: "Plus",
        phones: [(label: CNLabelWork, value: malformed)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      #expect(CountryCodeResolver.compatibleOverrideRegionCodes(for: contact).isEmpty)
    }

    // 3. Explicit IDD international dial strings ("00", "00CC", "011", "0011") never replace their
    // dialed calling code with unrelated calling codes (+44 -> +1/+91 or +1 -> +7/+86).
    let ukLondonIDDInputs = [
      "00 44 20 7946 0958",
      "0044 20 7946 0958",
      "011 44 20 7946 0958",
      "0011 44 20 7946 0958",
      "00 44 7400 123456",
    ]
    for raw in ukLondonIDDInputs {
      let card = makeTestCNContact(
        givenName: "London",
        familyName: "IDD",
        phones: [(label: CNLabelWork, value: raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      let gb = try #require(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "GB")
      )
      #expect(gb.callingCode == 44)
      #expect(CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "US") == nil)
      #expect(CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "IN") == nil)

      let compatible = CountryCodeResolver.compatibleOverrideRegionCodes(for: contact)
      #expect(compatible == ["GB"])
    }

    let nanp011Card = makeTestCNContact(
      givenName: "TollFree",
      familyName: "IDD",
      phones: [(label: CNLabelWork, value: "011 1 800 555 0199")]
    )
    let nanp011Contact = Contact(
      deviceContact: nanp011Card,
      devicePhoneNumber: nanp011Card.phoneNumbers[0]
    )
    let compatibleNanp = CountryCodeResolver.compatibleOverrideRegionCodes(for: nanp011Contact)
    #expect(compatibleNanp.isSuperset(of: ["US", "CA"]))
    #expect(!compatibleNanp.contains("RU"))
    #expect(!compatibleNanp.contains("KZ"))
    #expect(!compatibleNanp.contains("CN"))
    for matchedRegion in compatibleNanp {
      let option = try #require(CountryCatalog.option(for: matchedRegion))
      #expect(option.callingCode == 1)
    }

    // 4. Genuine national numbers (with or without leading trunk '0') still allow valid overrides.
    let nationalCard = makeTestCNContact(
      givenName: "National",
      familyName: "Numbers",
      phones: [
        (label: CNLabelWork, value: "0114 312 3456"),
        (label: CNLabelPhoneNumberMobile, value: "7400 123456"),
        (label: CNLabelWork, value: "800 555 0199"),
      ]
    )
    let sheffieldNational = Contact(
      deviceContact: nationalCard,
      devicePhoneNumber: nationalCard.phoneNumbers[0]
    )
    let bare7400 = Contact(
      deviceContact: nationalCard,
      devicePhoneNumber: nationalCard.phoneNumbers[1]
    )
    let bare800 = Contact(
      deviceContact: nationalCard,
      devicePhoneNumber: nationalCard.phoneNumbers[2]
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(for: sheffieldNational, regionCode: "GB")?.e164
        == "+441143123456"
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(for: bare7400, regionCode: "GB")?.e164
        == "+447400123456"
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(for: bare7400, regionCode: "IN")?.e164
        == "+917400123456"
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(for: bare800, regionCode: "CA")?.e164
        == "+18005550199"
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(for: bare800, regionCode: "RU")?.e164
        == "+78005550199"
    )
  }

  @Test
  func resolverAndOverridesRejectMidGroupPostIDDAndEmbeddedTrunkZeroCallingCodeSlices() throws {
    // 1. Post-IDD calling-code mid-group splits ("00 (646) 556-7890", "011 (646) 556-7890") and
    // active-pool territory internationalPrefix mid-group splits ("0111 415 555 0100" under US,
    // "004 312 3456" under AT, "004 4020 7946 0958" and "0114 4020 7946 0958" under GB) are
    // rejected across both automatic inference and manual overrides.
    let rejectedIDDSlices: [(raw: String, defaults: [String], pinned: [String], overrideRegion: String)] =
      [
        ("00 (646) 556-7890", ["US", "NZ"], ["NZ"], "NZ"),
        ("011 (646) 556-7890", ["US", "CA", "NZ"], ["NZ"], "NZ"),
        ("0111 415 555 0100", ["US", "CA"], ["US", "CA"], "US"),
        ("004 312 3456", ["AT", "US"], ["AT"], "AT"),
        ("004 4020 7946 0958", ["GB", "US"], ["GB"], "GB"),
        ("0114 4020 7946 0958", ["GB", "US"], ["GB"], "GB"),
      ]

    for sliceCase in rejectedIDDSlices {
      let card = makeTestCNContact(
        givenName: "MidGroup",
        familyName: "IDDSlice",
        phones: [(label: CNLabelWork, value: sliceCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      for defaultRegion in sliceCase.defaults {
        #expect(
          CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: defaultRegion,
            pinnedRegionCodes: sliceCase.pinned
          ) == nil
        )
      }

      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: sliceCase.overrideRegion
        ) == nil
      )
    }

    // 2. Embedded calling code + trunk '0' mid-group area-code splits ("(860) 201-0012" -> CN,
    // "(530) 234-5678" -> CU, "(440) 800-1111" -> GB, "(310) 800-1111" -> NL) never slice 2-digit
    // calling codes + '0' out of 3-digit NANP area codes.
    let nanpVsForeignTrunkZeroCases: [(raw: String, expectedUSE164: String, foreignRegion: String)] =
      [
        ("(860) 201-0012", "+18602010012", "CN"),
        ("(530) 234-5678", "+15302345678", "CU"),
        ("(440) 800-1111", "+14408001111", "GB"),
        ("(310) 800-1111", "+13108001111", "NL"),
      ]

    for testCase in nanpVsForeignTrunkZeroCases {
      let card = makeTestCNContact(
        givenName: "AreaCode",
        familyName: "Guard",
        phones: [(label: CNLabelWork, value: testCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])

      // Rejected for the mid-group foreign country even when it is the sole default country
      // (only unrelated 10-digit out-of-pool mobile candidates, if any, may appear in Needs Review).
      if let foreignDefaultResolution = CountryCodeResolver.resolve(
        for: contact,
        defaultRegionCode: testCase.foreignRegion
      ) {
        #expect(foreignDefaultResolution.selectedCandidate.regionCode != testCase.foreignRegion)
        #expect(
          !foreignDefaultResolution.candidates.contains(where: { candidate in
            return candidate.regionCode == testCase.foreignRegion
          })
        )
      }

      // When US is default and the foreign country is pinned, resolves cleanly to US without
      // polluting candidates with a mid-group foreign slice.
      let usResolution = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US",
          pinnedRegionCodes: [testCase.foreignRegion]
        )
      )
      #expect(usResolution.confidence == .high)
      #expect(usResolution.selectedCandidate.regionCode == "US")
      #expect(usResolution.selectedCandidate.e164 == testCase.expectedUSE164)
      #expect(
        !usResolution.candidates.contains(where: { candidate in
          return candidate.regionCode == testCase.foreignRegion
        })
      )

      // Manual override to the foreign country is also rejected.
      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: testCase.foreignRegion
        ) == nil
      )
    }

    // 3. Cleanly group-aligned embedded calling code + trunk '0' numbers ("44 (0) 20 7946 0958"
    // and "44 020 7946 0958") where ccDigits ("44") ends on a group boundary still align and
    // resolve cleanly across active-pool, out-of-pool, and manual override paths.
    for alignedUKRaw in ["44 (0) 20 7946 0958", "44 020 7946 0958"] {
      let card = makeTestCNContact(
        givenName: "Aligned",
        familyName: "TrunkZero",
        phones: [(label: CNLabelWork, value: alignedUKRaw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])

      let inPool = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US",
          pinnedRegionCodes: ["GB"]
        )
      )
      #expect(inPool.confidence == .high)
      #expect(inPool.selectedCandidate.regionCode == "GB")
      #expect(inPool.selectedCandidate.e164 == "+442079460958")

      let outOfPool = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US"
        )
      )
      #expect(outOfPool.selectedCandidate.regionCode == "GB")
      #expect(outOfPool.selectedCandidate.e164 == "+442079460958")

      let overrideGB = try #require(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "GB")
      )
      #expect(overrideGB.regionCode == "GB")
      #expect(overrideGB.e164 == "+442079460958")
    }
  }

  @Test
  func contactMergerBackfillsWhitespaceOnlyPostalSubfieldsAndRendersISOCountryFallback() throws {
    // 1. Primary survivor with whitespace-only postal subfields backfills real donor values across
    // all 8 CNPostalAddress subfields, normalizes remaining whitespace-only subfields to "", and
    // never overwrites empty survivor subfields with whitespace-only donor subfields.
    let survivorMutable = CNMutableContact()
    survivorMutable.givenName = "Maya"
    survivorMutable.familyName = "Patel"
    survivorMutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
    survivorMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+1 415-555-0144"))
    ]
    let survivorAddr = CNMutablePostalAddress()
    survivorAddr.street = "  123 Market St  "
    survivorAddr.subLocality = "  "
    survivorAddr.city = "San Francisco"
    survivorAddr.subAdministrativeArea = "   "
    survivorAddr.state = "  "
    survivorAddr.postalCode = " \t "
    survivorAddr.country = "   "
    survivorAddr.isoCountryCode = " "
    let survivorLabeledAddr = CNLabeledValue(
      label: CNLabelHome,
      value: survivorAddr.copy() as! CNPostalAddress
    )
    survivorMutable.postalAddresses = [survivorLabeledAddr]
    let survivorCard = survivorMutable.copy() as! CNContact

    let donorMutable = CNMutableContact()
    donorMutable.givenName = "Maya"
    donorMutable.familyName = "Patel"
    donorMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+1 415-555-0144"))
    ]
    let donorAddr = CNMutablePostalAddress()
    donorAddr.street = "123 Market St"
    donorAddr.subLocality = "SoMa"
    donorAddr.city = "San Francisco"
    donorAddr.subAdministrativeArea = "   "
    donorAddr.state = "CA"
    donorAddr.postalCode = "94105"
    donorAddr.country = "USA"
    donorAddr.isoCountryCode = "US"
    donorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: donorAddr.copy() as! CNPostalAddress)
    ]
    let donorCard = donorMutable.copy() as! CNContact

    let group = try #require(
      DuplicateDetector.detectGroups(from: [survivorCard, donorCard], defaultRegionCode: "US").first
    )
    #expect(group.mergeOperation.survivorIdentifier == survivorCard.identifier)
    let mergedAddresses = group.mergeOperation.survivorMutableContact.postalAddresses
    #expect(mergedAddresses.count == 1)
    #expect(mergedAddresses[0].identifier == survivorLabeledAddr.identifier)

    let mergedPostal = mergedAddresses[0].value
    #expect(mergedPostal.street == "123 Market St")
    #expect(mergedPostal.subLocality == "SoMa")
    #expect(mergedPostal.city == "San Francisco")
    #expect(mergedPostal.subAdministrativeArea == "")
    #expect(mergedPostal.state == "CA")
    #expect(mergedPostal.postalCode == "94105")
    #expect(mergedPostal.country == "USA")
    #expect(mergedPostal.isoCountryCode == "US")

    // 2. Also verify city/subAdministrativeArea backfill when survivor has street + postalCode +
    // whitespace-only city/subAdministrativeArea/country, and isoCountryCode fallback rendering
    // in one-line address previews and source summaries when country is whitespace-only.
    let partialSurvivor = CNMutableContact()
    partialSurvivor.givenName = "Liam"
    partialSurvivor.familyName = "Chen"
    partialSurvivor.imageData = Data([0x89, 0x50, 0x4E, 0x47])
    partialSurvivor.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0145"))
    ]
    let partialSurvivorAddr = CNMutablePostalAddress()
    partialSurvivorAddr.street = "  500 Howard St\n   "
    partialSurvivorAddr.city = "  "
    partialSurvivorAddr.subAdministrativeArea = "  "
    partialSurvivorAddr.postalCode = "94105"
    partialSurvivorAddr.country = "   "
    partialSurvivorAddr.isoCountryCode = "US"
    partialSurvivor.postalAddresses = [
      CNLabeledValue(label: CNLabelWork, value: partialSurvivorAddr.copy() as! CNPostalAddress)
    ]
    let partialSurvivorCard = partialSurvivor.copy() as! CNContact

    let streetDonor = CNMutableContact()
    streetDonor.givenName = "Liam"
    streetDonor.familyName = "Chen"
    streetDonor.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0145"))
    ]
    let streetDonorAddr = CNMutablePostalAddress()
    streetDonorAddr.street = "500 Howard St"
    streetDonorAddr.city = "San Francisco"
    streetDonorAddr.subAdministrativeArea = "San Francisco County"
    streetDonorAddr.state = "   "
    streetDonorAddr.postalCode = "94105"
    streetDonorAddr.country = "  "
    streetDonorAddr.isoCountryCode = "   "
    streetDonor.postalAddresses = [
      CNLabeledValue(label: CNLabelWork, value: streetDonorAddr.copy() as! CNPostalAddress)
    ]
    let streetDonorCard = streetDonor.copy() as! CNContact

    let group2 = try #require(
      DuplicateDetector.detectGroups(
        from: [partialSurvivorCard, streetDonorCard],
        defaultRegionCode: "US"
      ).first
    )
    let survivorSummary = try #require(
      group2.sourceSummaries.first(where: { summary in
        return summary.id == partialSurvivorCard.identifier
      })
    )
    #expect(survivorSummary.addressSummaries == ["500 Howard St, 94105, US"])

    let mergedPostal2 = group2.mergeOperation.survivorMutableContact.postalAddresses[0].value
    #expect(mergedPostal2.street == "500 Howard St")
    #expect(mergedPostal2.city == "San Francisco")
    #expect(mergedPostal2.subAdministrativeArea == "San Francisco County")
    #expect(mergedPostal2.state == "")
    #expect(mergedPostal2.postalCode == "94105")
    #expect(mergedPostal2.country == "")
    #expect(mergedPostal2.isoCountryCode == "US")
    #expect(
      group2.mergedPreview.addresses.map(\.value) == [
        "500 Howard St, San Francisco, San Francisco County, 94105, US"
      ]
    )

    // 3. Streetless matching pair normalizes whitespace-only street to "" while backfilling state,
    // postalCode, and country.
    let streetlessSurvivor = CNMutableContact()
    streetlessSurvivor.givenName = "Elena"
    streetlessSurvivor.familyName = "Rossi"
    streetlessSurvivor.imageData = Data([0x89, 0x50, 0x4E, 0x47])
    streetlessSurvivor.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0146"))
    ]
    let streetlessSurvivorAddr = CNMutablePostalAddress()
    streetlessSurvivorAddr.street = "   \n  "
    streetlessSurvivorAddr.city = "San Francisco"
    streetlessSurvivorAddr.state = "  "
    streetlessSurvivorAddr.postalCode = "   "
    streetlessSurvivorAddr.country = "   "
    streetlessSurvivorAddr.isoCountryCode = "US"
    streetlessSurvivor.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: streetlessSurvivorAddr.copy() as! CNPostalAddress)
    ]
    let streetlessSurvivorCard = streetlessSurvivor.copy() as! CNContact

    let streetlessDonor = CNMutableContact()
    streetlessDonor.givenName = "Elena"
    streetlessDonor.familyName = "Rossi"
    streetlessDonor.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0146"))
    ]
    let streetlessDonorAddr = CNMutablePostalAddress()
    streetlessDonorAddr.street = "  "
    streetlessDonorAddr.city = "San Francisco"
    streetlessDonorAddr.state = "CA"
    streetlessDonorAddr.postalCode = "94105"
    streetlessDonorAddr.country = "United States"
    streetlessDonorAddr.isoCountryCode = "US"
    streetlessDonor.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: streetlessDonorAddr.copy() as! CNPostalAddress)
    ]
    let streetlessDonorCard = streetlessDonor.copy() as! CNContact

    let group3 = try #require(
      DuplicateDetector.detectGroups(
        from: [streetlessSurvivorCard, streetlessDonorCard],
        defaultRegionCode: "US"
      ).first
    )
    let mergedPostal3 = group3.mergeOperation.survivorMutableContact.postalAddresses[0].value
    #expect(mergedPostal3.street == "")
    #expect(mergedPostal3.city == "San Francisco")
    #expect(mergedPostal3.state == "CA")
    #expect(mergedPostal3.postalCode == "94105")
    #expect(mergedPostal3.country == "United States")
    #expect(mergedPostal3.isoCountryCode == "US")
  }

  @Test
  func incompleteCardsEngineIgnoresBlankOrWhitespaceOnlySocialIMAndRelationSlots() throws {
    // 1. Empty vCard/CardDAV ghost carrying blank/whitespace-only social, IM, relation, URL,
    // postal, and identity slots classifies as an auto-checked .blankGhost.
    let ghostMutable = CNMutableContact()
    ghostMutable.givenName = "  "
    ghostMutable.familyName = " \t "
    ghostMutable.nickname = "  "
    ghostMutable.organizationName = "   "
    ghostMutable.departmentName = "  "
    ghostMutable.jobTitle = "   "
    ghostMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "  \u{200E} "))
    ]
    ghostMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "   " as NSString)
    ]
    ghostMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelURLAddressHomePage, value: "  \n " as NSString)
    ]
    let blankAddr = CNMutablePostalAddress()
    blankAddr.street = "  "
    blankAddr.city = "   "
    blankAddr.country = " "
    ghostMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: blankAddr.copy() as! CNPostalAddress)
    ]
    ghostMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: "  ",
          username: " \t ",
          userIdentifier: "",
          service: CNSocialProfileServiceTwitter
        )
      )
    ]
    ghostMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: nil,
        value: CNInstantMessageAddress(username: "   ", service: CNInstantMessageServiceSkype)
      )
    ]
    ghostMutable.contactRelations = [
      CNLabeledValue(label: CNLabelContactRelationSpouse, value: CNContactRelation(name: "   "))
    ]
    let pollutedGhost = ghostMutable.copy() as! CNContact

    // 2. Name-only unreachable card carrying blank/whitespace-only social, IM, and relation slots
    // surfaces as .unreachableNameOnly (unchecked).
    let nameOnlyMutable = CNMutableContact()
    nameOnlyMutable.givenName = "Jordan"
    nameOnlyMutable.familyName = "Lee"
    nameOnlyMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: "",
          username: "  ",
          userIdentifier: "   ",
          service: CNSocialProfileServiceLinkedIn
        )
      )
    ]
    nameOnlyMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: nil,
        value: CNInstantMessageAddress(username: "", service: CNInstantMessageServiceJabber)
      )
    ]
    nameOnlyMutable.contactRelations = [
      CNLabeledValue(label: CNLabelContactRelationManager, value: CNContactRelation(name: "\t\n"))
    ]
    let pollutedNameOnly = nameOnlyMutable.copy() as! CNContact

    // 3. Genuinely populated social (by username, urlString, or userIdentifier), IM, or relation
    // cards remain protected and are excluded from Incomplete.
    let socialURLCardMutable = CNMutableContact()
    socialURLCardMutable.givenName = " Casey "
    socialURLCardMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: "https://linkedin.com/in/casey",
          username: "",
          userIdentifier: "",
          service: CNSocialProfileServiceLinkedIn
        )
      )
    ]
    let socialURLCard = socialURLCardMutable.copy() as! CNContact

    let socialIDCardMutable = CNMutableContact()
    socialIDCardMutable.givenName = "Morgan"
    socialIDCardMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: " ",
          username: " ",
          userIdentifier: "id-9942",
          service: CNSocialProfileServiceGameCenter
        )
      )
    ]
    let socialIDCard = socialIDCardMutable.copy() as! CNContact

    let imCardMutable = CNMutableContact()
    imCardMutable.givenName = "Riley"
    imCardMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: nil,
        value: CNInstantMessageAddress(username: "riley.dev", service: CNInstantMessageServiceJabber)
      )
    ]
    let imCard = imCardMutable.copy() as! CNContact

    let relationCardMutable = CNMutableContact()
    relationCardMutable.givenName = "Taylor"
    relationCardMutable.contactRelations = [
      CNLabeledValue(
        label: CNLabelContactRelationSister,
        value: CNContactRelation(name: "Sam")
      )
    ]
    let relationCard = relationCardMutable.copy() as! CNContact

    let detected = IncompleteCardsEngine.detectItems(
      from: [
        pollutedGhost,
        pollutedNameOnly,
        socialURLCard,
        socialIDCard,
        imCard,
        relationCard,
      ]
    )
    #expect(detected.count == 2)

    let ghostItem = try #require(
      detected.first(where: { item in
        return item.id == pollutedGhost.identifier
      })
    )
    #expect(ghostItem.kind == .blankGhost)
    #expect(ghostItem.isChecked)

    let nameOnlyItem = try #require(
      detected.first(where: { item in
        return item.id == pollutedNameOnly.identifier
      })
    )
    #expect(nameOnlyItem.kind == .unreachableNameOnly)
    #expect(!nameOnlyItem.isChecked)
    #expect(nameOnlyItem.displayTitle == "Jordan Lee")
  }

  @Test
  func contactMergerIgnoresBlankSlotsAcrossSurvivorshipScoringMergedFieldsTitlesAndSummaries()
    throws
  {
    // 1. Survivorship scoring & merged synthesis: a duplicate card polluted with blank/whitespace
    // phones, emails, addresses, URLs, social profiles, IMs, and relations never outscores a
    // cleaner card, and blank slots are dropped from merged survivor fields, extraFieldsCount,
    // newlyAddedFieldCount (conciseSummary), and source card summaries / badges.
    let cleanPrimaryMutable = CNMutableContact()
    cleanPrimaryMutable.givenName = "Nadia"
    cleanPrimaryMutable.familyName = "Kaur"
    cleanPrimaryMutable.jobTitle = "Architect"
    cleanPrimaryMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0181")
      )
    ]
    cleanPrimaryMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "nadia@studio.io" as NSString)
    ]
    let cleanPrimary = cleanPrimaryMutable.copy() as! CNContact

    let pollutedDonorMutable = CNMutableContact()
    pollutedDonorMutable.givenName = "Nadia"
    pollutedDonorMutable.familyName = "Kaur"
    pollutedDonorMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "   ")),
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "")),
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0181")
      ),
      CNLabeledValue(label: CNLabelOther, value: CNPhoneNumber(stringValue: " \u{200E} ")),
    ]
    pollutedDonorMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "   " as NSString),
      CNLabeledValue(label: CNLabelOther, value: "" as NSString),
      CNLabeledValue(label: CNLabelWork, value: "nadia@studio.io" as NSString),
    ]
    let emptyAddr = CNMutablePostalAddress()
    emptyAddr.street = "  "
    emptyAddr.city = "   "
    pollutedDonorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: emptyAddr.copy() as! CNPostalAddress),
      CNLabeledValue(label: CNLabelWork, value: emptyAddr.copy() as! CNPostalAddress),
    ]
    pollutedDonorMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelURLAddressHomePage, value: "   " as NSString),
      CNLabeledValue(label: CNLabelWork, value: " / " as NSString),
    ]
    pollutedDonorMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: "  ",
          username: " ",
          userIdentifier: "",
          service: CNSocialProfileServiceTwitter
        )
      )
    ]
    pollutedDonorMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: nil,
        value: CNInstantMessageAddress(username: "   ", service: CNInstantMessageServiceSkype)
      )
    ]
    pollutedDonorMutable.contactRelations = [
      CNLabeledValue(label: CNLabelContactRelationSpouse, value: CNContactRelation(name: "   "))
    ]
    let pollutedDonor = pollutedDonorMutable.copy() as! CNContact

    let group = try #require(
      DuplicateDetector.detectGroups(
        from: [pollutedDonor, cleanPrimary],
        defaultRegionCode: "US"
      ).first
    )
    #expect(group.mergeOperation.survivorIdentifier == cleanPrimary.identifier)
    #expect(group.mergedPreview.extraFieldsCount == 0)
    #expect(group.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    let mergedContact = group.mergeOperation.survivorMutableContact
    #expect(mergedContact.phoneNumbers.count == 1)
    #expect(mergedContact.emailAddresses.count == 1)
    #expect(mergedContact.postalAddresses.isEmpty)
    #expect(mergedContact.urlAddresses.isEmpty)
    #expect(mergedContact.socialProfiles.isEmpty)
    #expect(mergedContact.instantMessageAddresses.isEmpty)
    #expect(mergedContact.contactRelations.isEmpty)

    let donorSummary = try #require(
      group.sourceSummaries.first(where: { summary in
        return summary.id == pollutedDonor.identifier
      })
    )
    #expect(donorSummary.phoneSummaries == ["+1 415-555-0181 (mobile)"])
    #expect(donorSummary.emailSummaries == ["nadia@studio.io"])
    #expect(donorSummary.addressSummaries.isEmpty)
    #expect(donorSummary.metadataBadges.isEmpty)

    // 2. Nameless duplicate cards with leading blank email/phone slots resolve displayTitle from
    // the first non-blank email/phone rather than falling back to "Unknown name", and count only
    // non-blank URLs in metadataBadges.
    let namelessEmailCardMutable = CNMutableContact()
    namelessEmailCardMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "   " as NSString),
      CNLabeledValue(label: CNLabelWork, value: "support@cleandial.app" as NSString),
    ]
    namelessEmailCardMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelURLAddressHomePage, value: "  " as NSString),
      CNLabeledValue(label: CNLabelWork, value: "https://cleandial.app" as NSString),
    ]
    let namelessEmailCardA = namelessEmailCardMutable.copy() as! CNContact

    let namelessEmailCardBMutable = CNMutableContact()
    namelessEmailCardBMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "support@cleandial.app" as NSString)
    ]
    let namelessEmailCardB = namelessEmailCardBMutable.copy() as! CNContact

    let emailGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessEmailCardA, namelessEmailCardB],
        defaultRegionCode: "US"
      ).first
    )
    #expect(emailGroup.mergedPreview.displayName == "support@cleandial.app")
    let cardASummary = try #require(
      emailGroup.sourceSummaries.first(where: { summary in
        return summary.id == namelessEmailCardA.identifier
      })
    )
    #expect(cardASummary.displayName == "support@cleandial.app")
    #expect(cardASummary.emailSummaries == ["support@cleandial.app"])
    #expect(cardASummary.metadataBadges == ["1 URL"])

    let namelessPhoneCardAMutable = CNMutableContact()
    namelessPhoneCardAMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "   ")),
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0182")
      ),
    ]
    let namelessPhoneCardA = namelessPhoneCardAMutable.copy() as! CNContact

    let namelessPhoneCardBMutable = CNMutableContact()
    namelessPhoneCardBMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0182")
      )
    ]
    let namelessPhoneCardB = namelessPhoneCardBMutable.copy() as! CNContact

    let phoneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPhoneCardA, namelessPhoneCardB],
        defaultRegionCode: "US"
      ).first
    )
    #expect(phoneGroup.mergedPreview.displayName == "+1 415-555-0182")
    let phoneCardASummary = try #require(
      phoneGroup.sourceSummaries.first(where: { summary in
        return summary.id == namelessPhoneCardA.identifier
      })
    )
    #expect(phoneCardASummary.displayName == "+1 415-555-0182")
    #expect(phoneCardASummary.phoneSummaries == ["+1 415-555-0182 (mobile)"])

    // 3. Genuinely populated social, IM, and relation entries still contribute to survivorship
    // richness and merge cleanly alongside skipped blank slots.
    let populatedSocialCardMutable = CNMutableContact()
    populatedSocialCardMutable.givenName = "Devon"
    populatedSocialCardMutable.familyName = "Brooks"
    populatedSocialCardMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0183")
      )
    ]
    populatedSocialCardMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: "",
          username: "devonb",
          userIdentifier: "",
          service: CNSocialProfileServiceTwitter
        )
      )
    ]
    let populatedSocialCard = populatedSocialCardMutable.copy() as! CNContact

    let donorIMRelationMutable = CNMutableContact()
    donorIMRelationMutable.givenName = "Devon"
    donorIMRelationMutable.familyName = "Brooks"
    donorIMRelationMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0183")
      )
    ]
    donorIMRelationMutable.socialProfiles = [
      CNLabeledValue(
        label: nil,
        value: CNSocialProfile(
          urlString: " ",
          username: " ",
          userIdentifier: " ",
          service: CNSocialProfileServiceTwitter
        )
      )
    ]
    donorIMRelationMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: nil,
        value: CNInstantMessageAddress(username: "devon.im", service: CNInstantMessageServiceJabber)
      ),
      CNLabeledValue(
        label: nil,
        value: CNInstantMessageAddress(username: "  ", service: CNInstantMessageServiceSkype)
      ),
    ]
    donorIMRelationMutable.contactRelations = [
      CNLabeledValue(label: CNLabelContactRelationBrother, value: CNContactRelation(name: "Alex")),
      CNLabeledValue(label: CNLabelContactRelationSister, value: CNContactRelation(name: "  ")),
    ]
    let donorIMRelationCard = donorIMRelationMutable.copy() as! CNContact

    let richGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [populatedSocialCard, donorIMRelationCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(richGroup.mergeOperation.survivorIdentifier == donorIMRelationCard.identifier)
    #expect(richGroup.mergedPreview.extraFieldsCount == 1)
    let richMerged = richGroup.mergeOperation.survivorMutableContact
    #expect(richMerged.socialProfiles.count == 1)
    #expect(richMerged.socialProfiles[0].value.username == "devonb")
    #expect(richMerged.instantMessageAddresses.count == 1)
    #expect(richMerged.instantMessageAddresses[0].value.username == "devon.im")
    #expect(richMerged.contactRelations.count == 1)
    #expect(richMerged.contactRelations[0].value.name == "Alex")
  }

  @Test
  func resolverAndOverridesEnforceNonZeroAndMultiDigitTrunkPrefixGroupBoundaries() throws {
    // 1. Mid-group post-IDD calling-code + non-'0' / multi-digit trunk-prefix slices are rejected
    // across automatic inference (in-pool and out-of-pool mobile fallback) and manual overrides.
    let rejectedPostIDDSlices:
      [(raw: String, defaults: [String], pinned: [String], overrideRegion: String)] = [
        ("011 (114) 155-550100", ["US", "CA"], ["US", "CA"], "US"),
        ("00 (360) 620-123-4567", ["US", "HU"], ["HU"], "HU"),
        ("00 37 086 1234567", ["US", "LT"], ["LT"], "LT"),
        ("011 69 212 351234", ["US", "MH"], ["MH"], "MH"),
        ("00 37 580 29 123 4567", ["US", "BY"], ["BY"], "BY"),
        ("810 37 58 29 123 4567", ["US", "BY"], ["BY"], "BY"),
        ("810 37 580 29 123 4567", ["US", "BY"], ["BY"], "BY"),
        ("810 (789) 161-23-4567", ["US", "RU"], ["RU"], "RU"),
      ]

    for sliceCase in rejectedPostIDDSlices {
      let card = makeTestCNContact(
        givenName: "MidGroup",
        familyName: "TrunkIDDSlice",
        phones: [(label: CNLabelWork, value: sliceCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])
      for defaultRegion in sliceCase.defaults {
        #expect(
          CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: defaultRegion
          ) == nil
        )
        #expect(
          CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: defaultRegion,
            pinnedRegionCodes: sliceCase.pinned
          ) == nil
        )
      }

      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: sliceCase.overrideRegion
        ) == nil
      )
    }

    // 2. Mid-group embedded calling-code + non-'0' / multi-digit trunk-prefix slices without IDD
    // are also rejected for the sliced territory in both automatic inference and manual overrides.
    let rejectedEmbeddedSlices: [(raw: String, region: String)] = [
      ("(114) 155-550100", "US"),
      ("(360) 620-123-4567", "HU"),
      ("(3708) 612-34567", "LT"),
      ("(3758) 029-123-4567", "BY"),
      ("(6921) 235-1234", "MH"),
      ("(789) 161-23-4567", "RU"),
    ]

    for sliceCase in rejectedEmbeddedSlices {
      let card = makeTestCNContact(
        givenName: "MidGroup",
        familyName: "EmbeddedTrunkSlice",
        phones: [(label: CNLabelWork, value: sliceCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])

      for defaultRegion in ["US", sliceCase.region] {
        if let resolution = CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: [sliceCase.region]
        ) {
          #expect(resolution.selectedCandidate.regionCode != sliceCase.region)
          #expect(
            !resolution.candidates.contains(where: { candidate in
              return candidate.regionCode == sliceCase.region
            })
          )
        }
      }

      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: sliceCase.region
        ) == nil
      )
    }

    // 3. Valid group-aligned embedded calling-code + trunk-prefix inputs resolve cleanly across
    // active-pool inference, out-of-pool detection (mobile and landline), and manual overrides.
    let alignedEmbeddedTrunkCases: [(raw: String, region: String, expectedE164: String)] = [
      ("36 (06) 20 123 4567", "HU", "+36201234567"),
      ("36 (06) 1 234 5678", "HU", "+3612345678"),
      ("370 (8) 612 34567", "LT", "+37061234567"),
      ("375 (80) 29 123 4567", "BY", "+375291234567"),
      ("7 (8) 916 123-45-67", "RU", "+79161234567"),
      ("44 (0) 20 7946 0958", "GB", "+442079460958"),
    ]

    for alignedCase in alignedEmbeddedTrunkCases {
      let card = makeTestCNContact(
        givenName: "Aligned",
        familyName: "TrunkPrefix",
        phones: [(label: CNLabelWork, value: alignedCase.raw)]
      )
      let contact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[0])

      let inPool = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US",
          pinnedRegionCodes: [alignedCase.region]
        )
      )
      #expect(inPool.confidence == .high)
      #expect(inPool.selectedCandidate.regionCode == alignedCase.region)
      #expect(inPool.selectedCandidate.e164 == alignedCase.expectedE164)

      let outOfPool = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US"
        )
      )
      #expect(outOfPool.selectedCandidate.regionCode == alignedCase.region)
      #expect(outOfPool.selectedCandidate.e164 == alignedCase.expectedE164)

      let overrideCandidate = try #require(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: alignedCase.region
        )
      )
      #expect(overrideCandidate.regionCode == alignedCase.region)
      #expect(overrideCandidate.e164 == alignedCase.expectedE164)
    }
  }

  @Test
  func contactMergerTreatsComponentEmptyBirthdaysAsNilDuringBackfillAndClearsSurvivorJunk() throws {
    // 1. Winning survivor carrying component-empty DateComponents() on birthday and
    // nonGregorianBirthday backfills real donor birthdays (and omits spurious "Birthday" badge on
    // the empty-component survivor).
    let survivorWithEmptyBday = CNMutableContact()
    survivorWithEmptyBday.givenName = "Claire"
    survivorWithEmptyBday.familyName = "Moreau"
    survivorWithEmptyBday.organizationName = "Atelier Moreau"
    survivorWithEmptyBday.jobTitle = "Director"
    survivorWithEmptyBday.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0191")
      )
    ]
    survivorWithEmptyBday.birthday = DateComponents()
    survivorWithEmptyBday.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .chinese)
    )
    let survivorCard1 = survivorWithEmptyBday.copy() as! CNContact

    let realBdayDonor = CNMutableContact()
    realBdayDonor.givenName = "Claire"
    realBdayDonor.familyName = "Moreau"
    realBdayDonor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0191")
      )
    ]
    realBdayDonor.birthday = DateComponents(year: 1991, month: 4, day: 19)
    var donorLunar = DateComponents(
      calendar: Calendar(identifier: .chinese),
      year: 8,
      month: 3,
      day: 5
    )
    donorLunar.era = 78
    donorLunar.isLeapMonth = false
    realBdayDonor.nonGregorianBirthday = donorLunar
    let donorCard1 = realBdayDonor.copy() as! CNContact

    let backfillGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [survivorCard1, donorCard1],
        defaultRegionCode: "US"
      ).first
    )
    #expect(backfillGroup.mergeOperation.survivorIdentifier == survivorCard1.identifier)
    let merged1 = backfillGroup.mergeOperation.survivorMutableContact
    #expect(merged1.birthday?.year == 1991)
    #expect(merged1.birthday?.month == 4)
    #expect(merged1.birthday?.day == 19)
    #expect(merged1.nonGregorianBirthday?.year == 8)
    #expect(merged1.nonGregorianBirthday?.month == 3)
    #expect(merged1.nonGregorianBirthday?.day == 5)
    #expect(backfillGroup.mergedPreview.birthdaySummary != nil)
    #expect(backfillGroup.mergedPreview.extraFieldsCount == 0)
    #expect(backfillGroup.mergedPreview.conciseSummary == "Keeps 1 number")

    let survivorSummary1 = try #require(
      backfillGroup.sourceSummaries.first(where: { summary in
        return summary.id == survivorCard1.identifier
      })
    )
    #expect(!survivorSummary1.metadataBadges.contains("Birthday"))
    let donorSummary1 = try #require(
      backfillGroup.sourceSummaries.first(where: { summary in
        return summary.id == donorCard1.identifier
      })
    )
    #expect(donorSummary1.metadataBadges.contains("Birthday"))

    // 2. When no donor has a real birthday (donor is nil or also component-empty), survivor's
    // component-empty DateComponents() is cleared to nil without inflating newlyAddedFieldCount
    // or extraFieldsCount, and a nil survivor never absorbs a donor's empty DateComponents().
    let nilSurvivor = CNMutableContact()
    nilSurvivor.givenName = "Henrik"
    nilSurvivor.familyName = "Lindqvist"
    nilSurvivor.jobTitle = "Engineer"
    nilSurvivor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0192")
      )
    ]
    let nilSurvivorCard = nilSurvivor.copy() as! CNContact

    let emptyDonor = CNMutableContact()
    emptyDonor.givenName = "Henrik"
    emptyDonor.familyName = "Lindqvist"
    emptyDonor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0192")
      )
    ]
    emptyDonor.birthday = DateComponents()
    emptyDonor.nonGregorianBirthday = DateComponents(calendar: Calendar(identifier: .hebrew))
    emptyDonor.dates = [
      CNLabeledValue(label: CNLabelDateAnniversary, value: NSDateComponents())
    ]
    let emptyDonorCard = emptyDonor.copy() as! CNContact

    let nilVsEmptyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [emptyDonorCard, nilSurvivorCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(nilVsEmptyGroup.mergeOperation.survivorIdentifier == nilSurvivorCard.identifier)
    let mergedNilVsEmpty = nilVsEmptyGroup.mergeOperation.survivorMutableContact
    #expect(mergedNilVsEmpty.birthday == nil)
    #expect(mergedNilVsEmpty.nonGregorianBirthday == nil)
    #expect(mergedNilVsEmpty.dates.isEmpty)
    #expect(nilVsEmptyGroup.mergedPreview.birthdaySummary == nil)
    #expect(nilVsEmptyGroup.mergedPreview.extraFieldsCount == 0)
    #expect(nilVsEmptyGroup.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    // Reversing primary via customization so emptyDonorCard is survivor clears its empty birthdays
    // to nil when no donor has a real birthday.
    var emptyPrimaryCustom = DuplicateMergeCustomization()
    emptyPrimaryCustom.preferredSurvivorID = emptyDonorCard.identifier
    let customizedEmptySurvivorGroup = ContactMerger.rebuildDuplicateGroup(
      nilVsEmptyGroup,
      with: emptyPrimaryCustom,
      defaultRegionCode: "US"
    )
    #expect(
      customizedEmptySurvivorGroup.mergeOperation.survivorIdentifier == emptyDonorCard.identifier
    )
    #expect(customizedEmptySurvivorGroup.mergeOperation.survivorMutableContact.birthday == nil)
    #expect(
      customizedEmptySurvivorGroup.mergeOperation.survivorMutableContact.nonGregorianBirthday == nil
    )

    // 3. In a 3-card merge where an earlier donor has component-empty birthdays and a later donor
    // has real birthdays, the empty donor never blocks the later donor's real birthdays.
    let middleEmptyDonor = CNMutableContact()
    middleEmptyDonor.givenName = "Henrik"
    middleEmptyDonor.familyName = "Lindqvist"
    middleEmptyDonor.departmentName = "Platform"
    middleEmptyDonor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0192")
      )
    ]
    middleEmptyDonor.birthday = DateComponents()
    middleEmptyDonor.nonGregorianBirthday = DateComponents()
    let middleEmptyDonorCard = middleEmptyDonor.copy() as! CNContact

    let trailingRealDonor = CNMutableContact()
    trailingRealDonor.givenName = "Henrik"
    trailingRealDonor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0192")
      )
    ]
    trailingRealDonor.birthday = DateComponents(month: 11, day: 7)
    trailingRealDonor.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .hebrew),
      month: 2,
      day: 14
    )
    let trailingRealDonorCard = trailingRealDonor.copy() as! CNContact

    let threeCardGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [nilSurvivorCard, middleEmptyDonorCard, trailingRealDonorCard],
        defaultRegionCode: "US"
      ).first
    )
    let mergedThree = threeCardGroup.mergeOperation.survivorMutableContact
    #expect(mergedThree.birthday?.month == 11)
    #expect(mergedThree.birthday?.day == 7)
    #expect(mergedThree.nonGregorianBirthday?.month == 2)
    #expect(mergedThree.nonGregorianBirthday?.day == 14)
  }

  @Test
  func fallbackDisplayTitlesSkipDirectionalAndZeroWidthOnlySlotsAcrossAllEngines() throws {
    // 1. CardPolishEngine: nameless card with leading directional-mark-only phone/email/name/org
    // slots ("  \u{200E} ", "\u{200B}", "\u{FEFF}") skips invisible slots and renders the clean
    // visible phone ("+44 7400 123456") as both displayName and proposedDisplayName.
    let polishNamelessMutable = CNMutableContact()
    polishNamelessMutable.givenName = "  \u{200B} "
    polishNamelessMutable.organizationName = "\u{FEFF}"
    polishNamelessMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "  \u{200E} " as NSString)
    ]
    polishNamelessMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "  \u{200E} ")),
      CNLabeledValue(
        label: nil,
        value: CNPhoneNumber(stringValue: "\u{202A}+44 7400 123456\u{202C}")
      ),
    ]
    let polishNamelessCard = polishNamelessMutable.copy() as! CNContact

    let polishItem = try #require(
      CardPolishEngine.detectItems(from: [polishNamelessCard], defaultRegionCode: "GB").first
    )
    #expect(polishItem.displayName == "+44 7400 123456")
    #expect(polishItem.proposedDisplayName == "+44 7400 123456")
    #expect(polishItem.initials == "41")
    #expect(polishItem.updatedMutableContact.emailAddresses.isEmpty)

    // 2. IncompleteCardsEngine: nameless card with leading invisible phone/email slots falls back
    // to sanitized visible phone; card with only directional/zero-width marks across all fields
    // classifies as .blankGhost rather than an invisible-titled card.
    let incompleteNamelessMutable = CNMutableContact()
    incompleteNamelessMutable.givenName = "\u{200E}"
    incompleteNamelessMutable.organizationName = " \u{2060} "
    incompleteNamelessMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "  \u{200E} ")),
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "\u{200E}+44 7400 123456\u{200F}")
      ),
    ]
    incompleteNamelessMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: " \u{200B} " as NSString)
    ]
    let incompleteNamelessCard = incompleteNamelessMutable.copy() as! CNContact

    let invisibleGhostMutable = CNMutableContact()
    invisibleGhostMutable.givenName = " \u{200E} "
    invisibleGhostMutable.familyName = "\u{200B}"
    invisibleGhostMutable.organizationName = "\u{FEFF}"
    invisibleGhostMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: " \u{061C} " as NSString)
    ]
    invisibleGhostMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: " \u{200E} "))
    ]
    let invisibleGhostCard = invisibleGhostMutable.copy() as! CNContact

    let incompleteItems = IncompleteCardsEngine.detectItems(
      from: [incompleteNamelessCard, invisibleGhostCard]
    )
    #expect(incompleteItems.count == 2)

    let namelessIncompleteItem = try #require(
      incompleteItems.first(where: { item in
        return item.id == incompleteNamelessCard.identifier
      })
    )
    #expect(namelessIncompleteItem.kind == .namelessContact)
    #expect(namelessIncompleteItem.displayTitle == "+44 7400 123456")

    let ghostIncompleteItem = try #require(
      incompleteItems.first(where: { item in
        return item.id == invisibleGhostCard.identifier
      })
    )
    #expect(ghostIncompleteItem.kind == .blankGhost)
    #expect(ghostIncompleteItem.displayTitle == "Empty Contact Card")

    // 3. ContactMerger: duplicate nameless cards with directional/zero-width-only name/org/email
    // and leading phone slot render sanitized visible phone titles in mergedPreview and summaries.
    let dupCardAMutable = CNMutableContact()
    dupCardAMutable.givenName = "\u{200E}"
    dupCardAMutable.organizationName = "\u{200B}"
    dupCardAMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: " \u{200E} " as NSString)
    ]
    dupCardAMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "  \u{200E} ")),
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "\u{202A}+44 7400 123456\u{202C}")
      ),
    ]
    let dupCardA = dupCardAMutable.copy() as! CNContact

    let dupCardBMutable = CNMutableContact()
    dupCardBMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+44 7400 123456")
      )
    ]
    let dupCardB = dupCardBMutable.copy() as! CNContact

    let dupGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [dupCardA, dupCardB],
        defaultRegionCode: "GB"
      ).first
    )
    #expect(dupGroup.mergedPreview.displayName == "+44 7400 123456")
    #expect(dupGroup.mergedPreview.emails.isEmpty)
    for summary in dupGroup.sourceSummaries {
      #expect(summary.displayName == "+44 7400 123456")
      #expect(summary.selectableName == nil)
      #expect(summary.emailSummaries.isEmpty)
    }

    // 4. Contact.init & InvalidNumberAnalyzer: directional/zero-width-only person name falls back
    // to visible organizationName or "Unknown name" while preserving internal ZWJ in emoji names,
    // and misplaced email repair strips bidi wrappers cleanly.
    let bidiNameWithOrgMutable = CNMutableContact()
    bidiNameWithOrgMutable.givenName = " \u{200E} "
    bidiNameWithOrgMutable.organizationName = "\u{202A}Clean Dial Ops\u{202C}"
    bidiNameWithOrgMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelWork,
        value: CNPhoneNumber(stringValue: "\u{200E}ops@cleandial.app\u{202C}")
      )
    ]
    let bidiNameWithOrgCard = bidiNameWithOrgMutable.copy() as! CNContact
    let bidiOrgContact = Contact(
      deviceContact: bidiNameWithOrgCard,
      devicePhoneNumber: bidiNameWithOrgCard.phoneNumbers[0]
    )
    #expect(bidiOrgContact.name == "Clean Dial Ops")
    #expect(bidiOrgContact.initials == "CO")

    let invalidItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: bidiOrgContact,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(invalidItem.repairAction == .moveToEmail(email: "ops@cleandial.app"))

    let bidiUnknownMutable = CNMutableContact()
    bidiUnknownMutable.givenName = "\u{200B}"
    bidiUnknownMutable.organizationName = "\u{FEFF}"
    bidiUnknownMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "12"))
    ]
    let bidiUnknownCard = bidiUnknownMutable.copy() as! CNContact
    let bidiUnknownContact = Contact(
      deviceContact: bidiUnknownCard,
      devicePhoneNumber: bidiUnknownCard.phoneNumbers[0]
    )
    #expect(bidiUnknownContact.name == "Unknown name")
    #expect(bidiUnknownContact.initials == "#")

    let zwjEmojiMutable = CNMutableContact()
    zwjEmojiMutable.givenName = "👩🏽‍💻 Maya"
    zwjEmojiMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+14155550195"))
    ]
    let zwjEmojiCard = zwjEmojiMutable.copy() as! CNContact
    let zwjEmojiContact = Contact(
      deviceContact: zwjEmojiCard,
      devicePhoneNumber: zwjEmojiCard.phoneNumbers[0]
    )
    #expect(zwjEmojiContact.name == "👩🏽‍💻 Maya")
  }

  @Test
  func contactMergerNormalizesUKAndNonCatalogISOCountryCodesDuringAddressDeduplication() throws {
    // 1. Identical UK addresses with isoCountryCode = "UK" on primary survivor and "GB" on donor
    // deduplicate into one address, normalize merged isoCountryCode to canonical "GB" in both
    // primary directions, and share a stable address selectionKey across primary switches.
    let ukSurvivorMutable = CNMutableContact()
    ukSurvivorMutable.givenName = "Oliver"
    ukSurvivorMutable.familyName = "Bennett"
    ukSurvivorMutable.jobTitle = "Partner"
    ukSurvivorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+44 7400 123456")
      )
    ]
    let ukAddr = CNMutablePostalAddress()
    ukAddr.street = "10 Downing St"
    ukAddr.city = "London"
    ukAddr.postalCode = "SW1A 2AA"
    ukAddr.country = "United Kingdom"
    ukAddr.isoCountryCode = "UK"
    let ukLabeledAddr = CNLabeledValue(
      label: CNLabelWork,
      value: ukAddr.copy() as! CNPostalAddress
    )
    ukSurvivorMutable.postalAddresses = [ukLabeledAddr]
    let ukSurvivorCard = ukSurvivorMutable.copy() as! CNContact

    let gbDonorMutable = CNMutableContact()
    gbDonorMutable.givenName = "Oliver"
    gbDonorMutable.familyName = "Bennett"
    gbDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+44 7400 123456")
      )
    ]
    let gbAddr = CNMutablePostalAddress()
    gbAddr.street = "10 Downing St"
    gbAddr.city = "London"
    gbAddr.postalCode = "SW1A 2AA"
    gbAddr.country = "United Kingdom"
    gbAddr.isoCountryCode = "GB"
    gbDonorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelWork, value: gbAddr.copy() as! CNPostalAddress)
    ]
    let gbDonorCard = gbDonorMutable.copy() as! CNContact

    let ukVsGBGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [ukSurvivorCard, gbDonorCard],
        defaultRegionCode: "GB"
      ).first
    )
    #expect(ukVsGBGroup.mergeOperation.survivorIdentifier == ukSurvivorCard.identifier)
    let mergedUKVsGB = ukVsGBGroup.mergeOperation.survivorMutableContact.postalAddresses
    #expect(mergedUKVsGB.count == 1)
    #expect(mergedUKVsGB[0].identifier == ukLabeledAddr.identifier)
    #expect(mergedUKVsGB[0].value.isoCountryCode == "GB")
    #expect(ukVsGBGroup.mergedPreview.addresses.count == 1)
    #expect(ukVsGBGroup.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    var reversedPrimary = DuplicateMergeCustomization()
    reversedPrimary.preferredSurvivorID = gbDonorCard.identifier
    let gbPrimaryGroup = ContactMerger.rebuildDuplicateGroup(
      ukVsGBGroup,
      with: reversedPrimary,
      defaultRegionCode: "GB"
    )
    #expect(gbPrimaryGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 1)
    #expect(
      gbPrimaryGroup.mergeOperation.survivorMutableContact.postalAddresses[0].value.isoCountryCode
        == "GB"
    )
    #expect(
      ukVsGBGroup.mergedPreview.addresses[0].selectionKey
        == gbPrimaryGroup.mergedPreview.addresses[0].selectionKey
    )

    // Also verify AddressBookCountryProfile.extractPostalRegions maps isoCountryCode = "UK"
    // (even with empty country) to canonical "GB".
    let ukISOOnlyMutable = CNMutableContact()
    let ukISOOnlyAddr = CNMutablePostalAddress()
    ukISOOnlyAddr.city = "London"
    ukISOOnlyAddr.isoCountryCode = "UK"
    ukISOOnlyMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: ukISOOnlyAddr.copy() as! CNPostalAddress)
    ]
    let ukISOOnlyCard = ukISOOnlyMutable.copy() as! CNContact
    #expect(AddressBookCountryProfile.extractPostalRegions(from: ukISOOnlyCard) == ["GB"])

    // 2. UK address with isoCountryCode = "UK" merges cleanly with isoCountryCode = "" +
    // country = "United Kingdom" or country = "UK", normalizing isoCountryCode to "GB".
    for countryLabel in ["United Kingdom", "UK"] {
      let blankISODonorMutable = CNMutableContact()
      blankISODonorMutable.givenName = "Oliver"
      blankISODonorMutable.familyName = "Bennett"
      blankISODonorMutable.phoneNumbers = [
        CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: "+44 7400 123456")
        )
      ]
      let blankISOAddr = CNMutablePostalAddress()
      blankISOAddr.street = "10 Downing St"
      blankISOAddr.city = "London"
      blankISOAddr.postalCode = "SW1A 2AA"
      blankISOAddr.country = countryLabel
      blankISOAddr.isoCountryCode = ""
      blankISODonorMutable.postalAddresses = [
        CNLabeledValue(label: CNLabelWork, value: blankISOAddr.copy() as! CNPostalAddress)
      ]
      let blankISODonorCard = blankISODonorMutable.copy() as! CNContact

      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [ukSurvivorCard, blankISODonorCard],
          defaultRegionCode: "GB"
        ).first
      )
      let mergedPostal = group.mergeOperation.survivorMutableContact.postalAddresses
      #expect(mergedPostal.count == 1)
      #expect(mergedPostal[0].value.isoCountryCode == "GB")
    }

    // 3. Unrecognized non-catalog 2-letter isoCountryCode ("ZZ") falls back to address.country
    // rather than conflicting with "GB", and prefers canonical "GB" on the merged address.
    let nonCatalogSurvivorMutable = CNMutableContact()
    nonCatalogSurvivorMutable.givenName = "Sophie"
    nonCatalogSurvivorMutable.familyName = "Clarke"
    nonCatalogSurvivorMutable.jobTitle = "Lead"
    nonCatalogSurvivorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+44 7400 654321")
      )
    ]
    let nonCatalogAddr = CNMutablePostalAddress()
    nonCatalogAddr.street = "221B Baker St"
    nonCatalogAddr.city = "London"
    nonCatalogAddr.postalCode = "NW1 6XE"
    nonCatalogAddr.country = "United Kingdom"
    nonCatalogAddr.isoCountryCode = "ZZ"
    nonCatalogSurvivorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: nonCatalogAddr.copy() as! CNPostalAddress)
    ]
    let nonCatalogSurvivorCard = nonCatalogSurvivorMutable.copy() as! CNContact

    let canonicalGBDonorMutable = CNMutableContact()
    canonicalGBDonorMutable.givenName = "Sophie"
    canonicalGBDonorMutable.familyName = "Clarke"
    canonicalGBDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+44 7400 654321")
      )
    ]
    let canonicalGBAddr = CNMutablePostalAddress()
    canonicalGBAddr.street = "221B Baker St"
    canonicalGBAddr.city = "London"
    canonicalGBAddr.postalCode = "NW1 6XE"
    canonicalGBAddr.country = "United Kingdom"
    canonicalGBAddr.isoCountryCode = "GB"
    canonicalGBDonorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: canonicalGBAddr.copy() as! CNPostalAddress)
    ]
    let canonicalGBDonorCard = canonicalGBDonorMutable.copy() as! CNContact

    let nonCatalogGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [nonCatalogSurvivorCard, canonicalGBDonorCard],
        defaultRegionCode: "GB"
      ).first
    )
    let mergedNonCatalog = nonCatalogGroup.mergeOperation.survivorMutableContact.postalAddresses
    #expect(mergedNonCatalog.count == 1)
    #expect(mergedNonCatalog[0].value.isoCountryCode == "GB")

    // 4. Genuinely distinct countries ("UK" vs "CA" in London) still remain separate addresses.
    let canadaDonorMutable = CNMutableContact()
    canadaDonorMutable.givenName = "Oliver"
    canadaDonorMutable.familyName = "Bennett"
    canadaDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+44 7400 123456")
      )
    ]
    let canadaAddr = CNMutablePostalAddress()
    canadaAddr.street = "10 Downing St"
    canadaAddr.city = "London"
    canadaAddr.country = "Canada"
    canadaAddr.isoCountryCode = "CA"
    canadaDonorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: canadaAddr.copy() as! CNPostalAddress)
    ]
    let canadaDonorCard = canadaDonorMutable.copy() as! CNContact

    let distinctCountriesGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [ukSurvivorCard, canadaDonorCard],
        defaultRegionCode: "GB"
      ).first
    )
    #expect(
      distinctCountriesGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 2
    )
  }

  @Test
  func extractSubscriberDigitsStripsDialedIDDPrefixesWhilePreservingLeadingZeroValidation() throws {
    let utility = Contact.sharedPhoneNumberUtility

    func makeContact(phone: String, defaultRegionCode: String = "GB") -> Contact {
      let mutable = CNMutableContact()
      mutable.givenName = "Marco"
      mutable.familyName = "Rossi"
      let labeled = CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: phone)
      )
      mutable.phoneNumbers = [labeled]
      let cnContact = mutable.copy() as! CNContact
      return Contact(
        deviceContact: cnContact,
        devicePhoneNumber: labeled,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: utility
      )
    }

    // 1. Valid "00"-IDD leading-zero international numbers across IT/VA/SM, CI, BJ, CG, GA, BF,
    // NO/SJ, and trunk-prefixed RW are accepted by extractSubscriberDigits,
    // isInternationallyFormattable, Contact.init (under "00"-IDD default regions), and
    // makeOverrideCandidate / compatibleOverrideRegionCodes.
    let validZeroZeroLeadingZeroCases:
      [(raw: String, expectedFormatted: String, expectedRegions: Set<String>)] = [
        ("00 39 02 1234 5678", "+39 02 1234 5678", ["IT"]),
        ("00 39 06 698 12345", "+39 06 6981 2345", ["VA"]),
        ("00 378 0549 886377", "+378 0549 886377", ["SM"]),
        ("00 225 01 23 45 67 89", "+225 01 23 45 6789", ["CI"]),
        ("00 229 01 95 12 34 56", "+229 01 95 12 34 56", ["BJ"]),
        ("00 242 06 123 4567", "+242 06 123 4567", ["CG"]),
        ("00 241 06 03 12 34", "+241 06 03 12 34", ["GA"]),
        ("00 226 01 23 45 67", "+226 01 23 45 67", ["BF"]),
        ("00 47 02000", "+47 02000", ["NO", "SJ"]),
      ]

    for testCase in validZeroZeroLeadingZeroCases {
      let gbContact = makeContact(phone: testCase.raw, defaultRegionCode: "GB")
      #expect(gbContact.hasValidPhoneNumber)
      #expect(gbContact.formatPhoneNumber() == testCase.expectedFormatted)

      let rawBodyDigits = CountryCodeResolver.extractASCIIPhoneDigits(from: testCase.raw)
      let subscriberDigits = CountryCodeResolver.extractSubscriberDigits(
        from: rawBodyDigits,
        for: gbContact.parsedPhoneNumber,
        parseRegionCode: "GB",
        phoneNumberUtility: utility
      )
      #expect(subscriberDigits.hasPrefix("0"))
      #expect(!subscriberDigits.hasPrefix("00"))
      #expect(
        CountryCodeResolver.isInternationallyFormattable(
          gbContact.parsedPhoneNumber,
          rawSubscriberDigits: subscriberDigits,
          phoneNumberUtility: utility
        )
      )

      let resolution = try #require(
        CountryCodeResolver.resolve(
          for: gbContact,
          defaultRegionCode: "GB",
          phoneNumberUtility: utility
        )
      )
      #expect(resolution.selectedCandidate.internationalPreview == testCase.expectedFormatted)

      let compatible = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: gbContact,
        phoneNumberUtility: utility
      )
      for expectedRegion in testCase.expectedRegions {
        #expect(compatible.contains(expectedRegion))
        let overrideCandidate = try #require(
          CountryCodeResolver.makeOverrideCandidate(
            for: gbContact,
            regionCode: expectedRegion,
            phoneNumberUtility: utility
          )
        )
        #expect(overrideCandidate.internationalPreview == testCase.expectedFormatted)
      }
    }

    // Trunk-zero + genuine leading-zero subscriber number ("00 250 0 06 123 456" for Rwanda +250).
    let rwandaContact = makeContact(phone: "00 250 0 06 123 456", defaultRegionCode: "GB")
    #expect(rwandaContact.hasValidPhoneNumber)
    let rwandaSubscriber = CountryCodeResolver.extractSubscriberDigits(
      from: "00250006123456",
      for: rwandaContact.parsedPhoneNumber,
      parseRegionCode: "GB",
      phoneNumberUtility: utility
    )
    #expect(rwandaSubscriber == "06123456")
    #expect(
      CountryCodeResolver.isInternationallyFormattable(
        rwandaContact.parsedPhoneNumber,
        rawSubscriberDigits: rwandaSubscriber,
        phoneNumberUtility: utility
      )
    )

    // 2. Malformed double-zero subscriber numbers after "00", non-"00" IDDs ("011", "010", "810",
    // "0011"), and explicit "+" are all consistently rejected so UInt64-truncated numbers are never
    // accepted.
    let malformedDoubleZeroCases: [(raw: String, parseRegion: String)] = [
      ("00 39 002 123 4567", "GB"),
      ("00 39 002 123 4567", "IT"),
      ("011 39 002 123 4567", "US"),
      ("011 39 002 123 4567", "CA"),
      ("010 39 002 123 4567", "JP"),
      ("810 39 002 123 4567", "RU"),
      ("0011 39 002 123 4567", "AU"),
    ]

    for malformed in malformedDoubleZeroCases {
      let rawParsed = try #require(
        try? utility.parse(
          malformed.raw,
          withRegion: malformed.parseRegion,
          ignoreType: true
        )
      )
      let rawDigits = CountryCodeResolver.extractASCIIPhoneDigits(from: malformed.raw)
      let extracted = CountryCodeResolver.extractSubscriberDigits(
        from: rawDigits,
        for: rawParsed,
        parseRegionCode: malformed.parseRegion,
        phoneNumberUtility: utility
      )
      #expect(extracted == "0021234567")
      #expect(
        !CountryCodeResolver.isInternationallyFormattable(
          rawParsed,
          rawSubscriberDigits: extracted,
          phoneNumberUtility: utility
        )
      )

      // Fallback IDD detection without parseRegionCode also extracts the true double-zero digits.
      let fallbackExtracted = CountryCodeResolver.extractSubscriberDigits(
        from: rawDigits,
        for: rawParsed,
        phoneNumberUtility: utility
      )
      #expect(fallbackExtracted == "0021234567")

      let contact = makeContact(phone: malformed.raw, defaultRegionCode: malformed.parseRegion)
      #expect(!contact.hasValidPhoneNumber)
      #expect(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: malformed.parseRegion,
          pinnedRegionCodes: ["IT"],
          phoneNumberUtility: utility
        ) == nil
      )
      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: "IT",
          phoneNumberUtility: utility
        ) == nil
      )
    }

    let explicitPlusMalformed = makeContact(phone: "+39 002 123 4567", defaultRegionCode: "IT")
    #expect(!explicitPlusMalformed.hasValidPhoneNumber)
    #expect(
      CountryCodeResolver.makeOverrideCandidate(
        for: explicitPlusMalformed,
        regionCode: "IT",
        phoneNumberUtility: utility
      ) == nil
    )
  }

  @Test
  func postalAddressMergingPreservesNonCatalogISORegionCodesWithoutPollutingDialingProfile() throws
  {
    let nonCatalogPostalCodes = ["PN", "AQ", "GS", "TF", "UM", "IC", "EA", "CQ", "BV", "HM"]
    for code in nonCatalogPostalCodes {
      #expect(CountryCatalog.resolvePostalRegionCode(fromCountryOrISOCode: code) == code)
      #expect(
        CountryCatalog.resolvePostalRegionCode(fromCountryOrISOCode: code.lowercased()) == code
      )
      // Phone country-code inference remains strictly restricted to E.164 dialing territories.
      #expect(CountryCatalog.resolveRegionCode(fromCountryName: code) == nil)
    }

    #expect(CountryCatalog.resolvePostalRegionCode(fromCountryOrISOCode: "UK") == "GB")
    #expect(CountryCatalog.resolvePostalRegionCode(fromCountryOrISOCode: "ZZ") == nil)
    #expect(CountryCatalog.resolvePostalRegionCode(fromCountryOrISOCode: "XX") == nil)

    // 1. An address with country = "" and a valid non-catalog ISO code ("PN", "AQ", "UM", "IC")
    // never merges with a matching street/city in "US" and never has its ISO code overwritten.
    for isoCode in ["PN", "AQ", "UM", "IC"] {
      let usCardMutable = CNMutableContact()
      usCardMutable.givenName = "Claire"
      usCardMutable.familyName = "Fletcher"
      usCardMutable.jobTitle = "Expedition Lead"
      usCardMutable.phoneNumbers = [
        CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: "+1 415 555 0144")
        )
      ]
      let usAddr = CNMutablePostalAddress()
      usAddr.street = "1 Station Rd"
      usAddr.city = "Outpost"
      usAddr.country = "United States"
      usAddr.isoCountryCode = "US"
      usCardMutable.postalAddresses = [
        CNLabeledValue(label: CNLabelHome, value: usAddr.copy() as! CNPostalAddress)
      ]
      let usCard = usCardMutable.copy() as! CNContact

      let isoOnlyMutable = CNMutableContact()
      isoOnlyMutable.givenName = "Claire"
      isoOnlyMutable.familyName = "Fletcher"
      isoOnlyMutable.phoneNumbers = [
        CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: "+1 415 555 0144")
        )
      ]
      let isoOnlyAddr = CNMutablePostalAddress()
      isoOnlyAddr.street = "1 Station Rd"
      isoOnlyAddr.city = "Outpost"
      isoOnlyAddr.country = ""
      isoOnlyAddr.isoCountryCode = isoCode.lowercased()
      isoOnlyMutable.postalAddresses = [
        CNLabeledValue(label: CNLabelWork, value: isoOnlyAddr.copy() as! CNPostalAddress)
      ]
      let isoOnlyCard = isoOnlyMutable.copy() as! CNContact

      #expect(AddressBookCountryProfile.extractPostalRegions(from: isoOnlyCard).isEmpty)

      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [usCard, isoOnlyCard],
          defaultRegionCode: "US"
        ).first
      )
      let mergedAddresses = group.mergeOperation.survivorMutableContact.postalAddresses
      #expect(mergedAddresses.count == 2)
      let mergedISOCodes = Set(mergedAddresses.map { $0.value.isoCountryCode.uppercased() })
      #expect(mergedISOCodes == ["US", isoCode])
    }

    // Also verify partial address enrichment preserves canonical uppercase "PN" when merging with
    // a countryless duplicate of the same street/city.
    let partialPrimaryMutable = CNMutableContact()
    partialPrimaryMutable.givenName = "Arthur"
    partialPrimaryMutable.familyName = "Christian"
    partialPrimaryMutable.jobTitle = "Postmaster"
    partialPrimaryMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+64 21 555 0199")
      )
    ]
    let partialAddr = CNMutablePostalAddress()
    partialAddr.street = "1 Hilltop Way"
    partialAddr.city = "Adamstown"
    partialPrimaryMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: partialAddr.copy() as! CNPostalAddress)
    ]
    let partialPrimary = partialPrimaryMutable.copy() as! CNContact

    let pnDonorMutable = CNMutableContact()
    pnDonorMutable.givenName = "Arthur"
    pnDonorMutable.familyName = "Christian"
    pnDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+64 21 555 0199")
      )
    ]
    let pnDonorAddr = CNMutablePostalAddress()
    pnDonorAddr.street = "1 Hilltop Way"
    pnDonorAddr.city = "Adamstown"
    pnDonorAddr.country = ""
    pnDonorAddr.isoCountryCode = "pn"
    pnDonorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: pnDonorAddr.copy() as! CNPostalAddress)
    ]
    let pnDonor = pnDonorMutable.copy() as! CNContact

    let enrichedGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [partialPrimary, pnDonor],
        defaultRegionCode: "NZ"
      ).first
    )
    let enrichedAddresses = enrichedGroup.mergeOperation.survivorMutableContact.postalAddresses
    #expect(enrichedAddresses.count == 1)
    #expect(enrichedAddresses[0].value.isoCountryCode == "PN")

    // 2. Two identical country-only addresses with country = "", isoCountryCode = "PN" deduplicate.
    let pnCountryOnlyAMutable = CNMutableContact()
    pnCountryOnlyAMutable.givenName = "Meralda"
    pnCountryOnlyAMutable.familyName = "Warren"
    pnCountryOnlyAMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+64 21 555 0123")
      )
    ]
    let pnOnlyAddrA = CNMutablePostalAddress()
    pnOnlyAddrA.country = ""
    pnOnlyAddrA.isoCountryCode = "PN"
    pnCountryOnlyAMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: pnOnlyAddrA.copy() as! CNPostalAddress)
    ]
    let pnCountryOnlyA = pnCountryOnlyAMutable.copy() as! CNContact

    let pnCountryOnlyBMutable = CNMutableContact()
    pnCountryOnlyBMutable.givenName = "Meralda"
    pnCountryOnlyBMutable.familyName = "Warren"
    pnCountryOnlyBMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+64 21 555 0123")
      )
    ]
    let pnOnlyAddrB = CNMutablePostalAddress()
    pnOnlyAddrB.country = ""
    pnOnlyAddrB.isoCountryCode = "pn"
    pnCountryOnlyBMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: pnOnlyAddrB.copy() as! CNPostalAddress)
    ]
    let pnCountryOnlyB = pnCountryOnlyBMutable.copy() as! CNContact

    let countryOnlyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [pnCountryOnlyA, pnCountryOnlyB],
        defaultRegionCode: "NZ"
      ).first
    )
    let deduplicatedPN = countryOnlyGroup.mergeOperation.survivorMutableContact.postalAddresses
    #expect(deduplicatedPN.count == 1)
    #expect(deduplicatedPN[0].value.isoCountryCode == "PN")

    // 3. Distinct non-catalog ISO addresses with empty country ("PN" vs "AQ") produce distinct
    // canonicalPostalAddressSelectionKey values, while "ZZ" + "United Kingdom" still resolves via
    // country to "GB".
    let aqOnlyAddr = CNMutablePostalAddress()
    aqOnlyAddr.country = ""
    aqOnlyAddr.isoCountryCode = "AQ"
    let pnSelectionKey = ContactMerger.canonicalPostalAddressSelectionKey(
      pnOnlyAddrA.copy() as! CNPostalAddress
    )
    let aqSelectionKey = ContactMerger.canonicalPostalAddressSelectionKey(
      aqOnlyAddr.copy() as! CNPostalAddress
    )
    #expect(pnSelectionKey != aqSelectionKey)
    #expect(pnSelectionKey.hasSuffix("|PN"))
    #expect(aqSelectionKey.hasSuffix("|AQ"))

    let zzUKAddr = CNMutablePostalAddress()
    zzUKAddr.street = "221B Baker St"
    zzUKAddr.city = "London"
    zzUKAddr.country = "United Kingdom"
    zzUKAddr.isoCountryCode = "ZZ"
    #expect(
      ContactMerger.canonicalPostalCountryKey(zzUKAddr.copy() as! CNPostalAddress) == "GB"
    )
    #expect(
      ContactMerger.canonicalPostalAddressSelectionKey(zzUKAddr.copy() as! CNPostalAddress)
        .hasSuffix("|GB")
    )
  }

  @Test
  @MainActor
  func unifiedInvisibleEmailTrimmingFixesDuplicatesMergeExclusionsRepairCcTLDPolishAndSearch()
    async throws
  {
    // 1. Shared-email duplicate detection matches "\u{200E}alice@example.com" against
    // "alice@example.com" as a high-confidence Ready-to-Merge group, while ignoring invisible-only
    // "\u{200E}" email slots so unrelated cards never falsely link.
    let cardAMutable = CNMutableContact()
    cardAMutable.givenName = "Alice"
    cardAMutable.familyName = "Carter"
    cardAMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0101")
      )
    ]
    cardAMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "alice@example.com" as NSString),
      CNLabeledValue(label: CNLabelHome, value: "secondary@example.com" as NSString),
    ]
    let cardA = cardAMutable.copy() as! CNContact

    let cardBMutable = CNMutableContact()
    cardBMutable.givenName = "Alice"
    cardBMutable.familyName = "Carter"
    cardBMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "\u{200E}alice@example.com\u{200F}" as NSString),
      CNLabeledValue(label: CNLabelHome, value: "\u{200E}secondary@example.com" as NSString),
    ]
    let cardB = cardBMutable.copy() as! CNContact

    let groups = DuplicateDetector.detectGroups(from: [cardA, cardB], defaultRegionCode: "US")
    let sharedEmailGroup = try #require(groups.first)
    #expect(groups.count == 1)
    #expect(sharedEmailGroup.confidence == .high)
    #expect(
      sharedEmailGroup.mergeOperation.survivorMutableContact.emailAddresses.map {
        String($0.value)
      } == ["alice@example.com", "secondary@example.com"]
    )

    let unrelatedGhostAMutable = CNMutableContact()
    unrelatedGhostAMutable.givenName = "Noah"
    unrelatedGhostAMutable.familyName = "Brooks"
    unrelatedGhostAMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "\u{200E}" as NSString)
    ]
    let unrelatedGhostA = unrelatedGhostAMutable.copy() as! CNContact

    let unrelatedGhostBMutable = CNMutableContact()
    unrelatedGhostBMutable.givenName = "Liam"
    unrelatedGhostBMutable.familyName = "Hayes"
    unrelatedGhostBMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "\u{200E}\u{200B}" as NSString)
    ]
    let unrelatedGhostB = unrelatedGhostBMutable.copy() as! CNContact
    #expect(
      DuplicateDetector.detectGroups(
        from: [unrelatedGhostA, unrelatedGhostB],
        defaultRegionCode: "US"
      ).isEmpty
    )

    // 2. Merge Editor email exclusion persists across primary-card switches even when the new
    // primary card carries leading/trailing invisible bidi marks, and merged survivors store clean
    // trimmed email strings.
    let secondaryPreview = try #require(
      sharedEmailGroup.mergedPreview.emails.first { $0.value == "secondary@example.com" }
    )
    #expect(secondaryPreview.selectionKey == "secondary@example.com")

    var customization = DuplicateMergeCustomization()
    customization.excludedEmailKeys.insert(secondaryPreview.selectionKey)
    customization.preferredSurvivorID = cardB.identifier

    let switchedGroup = ContactMerger.rebuildDuplicateGroup(
      sharedEmailGroup,
      with: customization,
      defaultRegionCode: "US"
    )
    #expect(switchedGroup.mergeOperation.survivorIdentifier == cardB.identifier)
    let switchedEmails = switchedGroup.mergeOperation.survivorMutableContact.emailAddresses.map {
      String($0.value)
    }
    #expect(switchedEmails == ["alice@example.com"])
    let switchedSecondaryPreview = try #require(
      switchedGroup.mergedPreview.emails.first { $0.selectionKey == "secondary@example.com" }
    )
    #expect(!switchedSecondaryPreview.isIncluded)
    #expect(switchedSecondaryPreview.value == "secondary@example.com")

    // 3. InvalidNumberAnalyzer.makeRepairedContact(.moveToEmail) deduplicates against an existing
    // "\u{200E}alice@example.com" on emailAddresses instead of appending a duplicate email.
    let misplacedPhoneLabeled = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "alice@example.com")
    )
    let misplacedMutable = CNMutableContact()
    misplacedMutable.givenName = "Alice"
    misplacedMutable.familyName = "Carter"
    misplacedMutable.phoneNumbers = [misplacedPhoneLabeled]
    misplacedMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "\u{200E}alice@example.com" as NSString)
    ]
    let misplacedCNContact = misplacedMutable.copy() as! CNContact
    let misplacedContact = Contact(
      deviceContact: misplacedCNContact,
      devicePhoneNumber: misplacedPhoneLabeled,
      defaultRegionCode: "US"
    )
    let invalidItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: misplacedContact,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(invalidItem.repairAction == InvalidRepairAction.moveToEmail(email: "alice@example.com"))
    let repairedMutable = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: invalidItem))
    #expect(repairedMutable.phoneNumbers.isEmpty)
    #expect(repairedMutable.emailAddresses.count == 1)

    // 4. AddressBookCountryProfile.extractEmailTLDByRegion / extractEmailRegions infer .uk -> "GB"
    // even when trailing invisible directional marks follow the TLD ("oliver@agency.co.uk\u{200E}").
    let ukPhoneLabeled = CNLabeledValue(
      label: CNLabelPhoneNumberMobile,
      value: CNPhoneNumber(stringValue: "07400 123456")
    )
    let ukEmailMutable = CNMutableContact()
    ukEmailMutable.givenName = "Oliver"
    ukEmailMutable.familyName = "Smith"
    ukEmailMutable.phoneNumbers = [ukPhoneLabeled]
    ukEmailMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "oliver@agency.co.uk\u{200E}" as NSString)
    ]
    let ukEmailCNContact = ukEmailMutable.copy() as! CNContact
    #expect(
      AddressBookCountryProfile.extractEmailTLDByRegion(from: ukEmailCNContact) == ["GB": "uk"]
    )
    #expect(AddressBookCountryProfile.extractEmailRegions(from: ukEmailCNContact) == ["GB"])

    let ukContact = Contact(
      deviceContact: ukEmailCNContact,
      devicePhoneNumber: ukPhoneLabeled,
      defaultRegionCode: "US"
    )
    let ukResolution = try #require(
      CountryCodeResolver.resolve(for: ukContact, defaultRegionCode: "US")
    )
    #expect(ukResolution.selectedCandidate.regionCode == "GB")
    #expect(ukResolution.selectedCandidate.reason == ".uk email domain")

    // 5. CardPolishEngine.polishEmails strips leading/trailing invisible bidi marks
    // ("\u{200E}alice@example.com" -> "alice@example.com").
    let polishItems = CardPolishEngine.detectItems(
      from: [misplacedCNContact],
      defaultRegionCode: "US"
    )
    let polishItem = try #require(polishItems.first)
    #expect(
      polishItem.updatedMutableContact.emailAddresses.map { String($0.value) }
        == ["alice@example.com"]
    )

    // 6. Live search ignores leading/trailing/internal invisible directional marks in queries and
    // fields and treats invisible-only queries as inactive.
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.allRecords = [
      .phoneEntry(
        Contact(
          deviceContact: cardA,
          devicePhoneNumber: cardA.phoneNumbers[0],
          defaultRegionCode: "US"
        )
      ),
      .phonelessContact(cardB),
    ]
    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()

    viewModel.searchText = "\u{200E}"
    #expect(!viewModel.isSearchActive)
    #expect(viewModel.filteredReadyDuplicateGroups.count == 1)

    viewModel.searchText = "\u{200E}alice@example.com\u{200F}"
    #expect(viewModel.isSearchActive)
    #expect(viewModel.filteredReadyDuplicateGroups.count == 1)
  }

  @Test
  func invisibleOnlyFieldsAndInvisibleSuffixedTokensNormalizeAcrossContactMergerAndCardPolish()
    throws
  {
    // 1a. ContactMerger: invisible-only survivor scalar fields, person name fields, postal
    // subfields, and URLs never block backfilling real donor values.
    let survivorMutable = CNMutableContact()
    survivorMutable.givenName = "Elena"
    survivorMutable.middleName = "\u{200B}"
    survivorMutable.familyName = "\u{200E}"
    survivorMutable.namePrefix = "\u{200E}"
    survivorMutable.nickname = "\u{200F}"
    survivorMutable.organizationName = "\u{200E}"
    survivorMutable.departmentName = "\u{200B}"
    survivorMutable.jobTitle = "\u{200E}"
    survivorMutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
    survivorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0171")
      )
    ]
    let survivorAddr = CNMutablePostalAddress()
    survivorAddr.street = "500 Market St"
    survivorAddr.city = "San Francisco"
    survivorAddr.state = "\u{200E}"
    survivorAddr.postalCode = "\u{200B}"
    survivorAddr.country = "\u{200E}"
    survivorAddr.isoCountryCode = "US"
    survivorMutable.postalAddresses = [
      CNLabeledValue(label: "\u{200E}", value: survivorAddr.copy() as! CNPostalAddress)
    ]
    survivorMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelURLAddressHomePage, value: "\u{200E}" as NSString)
    ]
    let survivorCard = survivorMutable.copy() as! CNContact

    let donorMutable = CNMutableContact()
    donorMutable.givenName = "Elena"
    donorMutable.middleName = "Marie"
    donorMutable.familyName = "Vance"
    donorMutable.namePrefix = "Dr."
    donorMutable.nickname = "Lena"
    donorMutable.organizationName = "Apex Bio"
    donorMutable.departmentName = "Research"
    donorMutable.jobTitle = "Principal Scientist"
    donorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0171")
      )
    ]
    let donorAddr = CNMutablePostalAddress()
    donorAddr.street = "500 Market St"
    donorAddr.city = "San Francisco"
    donorAddr.state = "CA"
    donorAddr.postalCode = "94105"
    donorAddr.country = ""
    donorAddr.isoCountryCode = "US"
    donorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelWork, value: donorAddr.copy() as! CNPostalAddress)
    ]
    donorMutable.urlAddresses = [
      CNLabeledValue(
        label: CNLabelURLAddressHomePage,
        value: "\u{200E}https://apexbio.example.com\u{200F}" as NSString
      )
    ]
    let donorCard = donorMutable.copy() as! CNContact

    let backfillGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [survivorCard, donorCard],
        defaultRegionCode: "US"
      ).first
    )
    let merged = backfillGroup.mergeOperation.survivorMutableContact
    #expect(merged.givenName == "Elena")
    #expect(merged.middleName == "Marie")
    #expect(merged.familyName == "Vance")
    #expect(merged.namePrefix == "Dr.")
    #expect(merged.nickname == "Lena")
    #expect(merged.organizationName == "Apex Bio")
    #expect(merged.departmentName == "Research")
    #expect(merged.jobTitle == "Principal Scientist")
    #expect(merged.postalAddresses.count == 1)
    #expect(merged.postalAddresses[0].label == CNLabelWork)
    #expect(merged.postalAddresses[0].value.state == "CA")
    #expect(merged.postalAddresses[0].value.postalCode == "94105")
    #expect(merged.postalAddresses[0].value.country.isEmpty)
    #expect(backfillGroup.mergedPreview.addresses.count == 1)
    #expect(backfillGroup.mergedPreview.addresses[0].value.hasSuffix("US"))
    #expect(merged.urlAddresses.map { String($0.value) } == ["https://apexbio.example.com"])

    // 1b. Invisible-only donor postal addresses, URLs, and scalars never inflate richnessScore,
    // newlyAddedFieldCount, extraFieldsCount, or MergedContactPreview.
    let cleanPrimaryMutable = CNMutableContact()
    cleanPrimaryMutable.givenName = "Marcus"
    cleanPrimaryMutable.familyName = "Cole"
    cleanPrimaryMutable.jobTitle = "Architect"
    cleanPrimaryMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0172")
      )
    ]
    cleanPrimaryMutable.urlAddresses = [
      CNLabeledValue(
        label: CNLabelURLAddressHomePage,
        value: "https://marcuscole.example.com" as NSString
      )
    ]
    let cleanPrimary = cleanPrimaryMutable.copy() as! CNContact

    let invisiblePaddedDonorMutable = CNMutableContact()
    invisiblePaddedDonorMutable.givenName = "Marcus"
    invisiblePaddedDonorMutable.familyName = "Cole"
    invisiblePaddedDonorMutable.organizationName = "\u{200E}"
    invisiblePaddedDonorMutable.departmentName = "\u{200F}"
    invisiblePaddedDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0172")
      )
    ]
    let blankInvisibleAddr = CNMutablePostalAddress()
    blankInvisibleAddr.street = "\u{200E}"
    blankInvisibleAddr.city = "\u{200B}"
    blankInvisibleAddr.country = "\u{200F}"
    invisiblePaddedDonorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: blankInvisibleAddr.copy() as! CNPostalAddress)
    ]
    invisiblePaddedDonorMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "\u{200E}" as NSString),
      CNLabeledValue(
        label: CNLabelURLAddressHomePage,
        value: "\u{200E}https://marcuscole.example.com/" as NSString
      ),
    ]
    let invisiblePaddedDonor = invisiblePaddedDonorMutable.copy() as! CNContact

    let noInflationGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [invisiblePaddedDonor, cleanPrimary],
        defaultRegionCode: "US"
      ).first
    )
    #expect(noInflationGroup.mergeOperation.survivorIdentifier == cleanPrimary.identifier)
    #expect(noInflationGroup.mergedPreview.addresses.isEmpty)
    #expect(noInflationGroup.mergedPreview.extraFieldsCount == 0)
    #expect(noInflationGroup.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    // 2. CardPolishEngine:
    // - invisible-only familyName = "\u{200E}" clears to "" and allows single-field splitting;
    // - "Acme LLC\u{200E}" and "\u{200E}Dr. John" strip invisible marks and match
    //   organizationIndicators / leadingHonorificPrefixes without splitting;
    // - "IBM\u{200E}" strips "\u{200E}" and preserves uppercase "IBM" (never "Ibm\u{200E}");
    // - internal U+200C ZWNJ joiners inside names are preserved.
    let splitBlockedByInvisibleFamily = makeTestCNContact(
      givenName: "John Smith",
      familyName: "\u{200E}",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0181")]
    )
    let acmeInvisibleSuffix = makeTestCNContact(
      givenName: "Acme LLC\u{200E}",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0182")]
    )
    let honorificInvisiblePrefix = makeTestCNContact(
      givenName: "\u{200E}Dr. John",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0183")]
    )
    let ibmInvisibleSuffix = makeTestCNContact(
      givenName: "IBM\u{200E}",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0184")]
    )
    let zwnjPreservedName = makeTestCNContact(
      givenName: "فاطمه\u{200C}زهرا\u{200E}",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0185")]
    )

    let polishItems = CardPolishEngine.detectItems(
      from: [
        splitBlockedByInvisibleFamily,
        acmeInvisibleSuffix,
        honorificInvisiblePrefix,
        ibmInvisibleSuffix,
        zwnjPreservedName,
      ],
      defaultRegionCode: "US"
    )
    #expect(polishItems.count == 5)

    let splitPolished = try #require(
      polishItems.first { $0.id == splitBlockedByInvisibleFamily.identifier }
    )
    #expect(splitPolished.updatedMutableContact.givenName == "John")
    #expect(splitPolished.updatedMutableContact.familyName == "Smith")
    #expect(splitPolished.changes.map(\.id) == ["split-name"])

    let acmePolished = try #require(
      polishItems.first { $0.id == acmeInvisibleSuffix.identifier }
    )
    #expect(acmePolished.updatedMutableContact.givenName == "Acme LLC")
    #expect(acmePolished.updatedMutableContact.familyName.isEmpty)

    let drJohnPolished = try #require(
      polishItems.first { $0.id == honorificInvisiblePrefix.identifier }
    )
    #expect(drJohnPolished.updatedMutableContact.givenName == "Dr. John")
    #expect(drJohnPolished.updatedMutableContact.familyName.isEmpty)

    let ibmPolished = try #require(
      polishItems.first { $0.id == ibmInvisibleSuffix.identifier }
    )
    #expect(ibmPolished.updatedMutableContact.givenName == "IBM")
    #expect(ibmPolished.updatedMutableContact.familyName.isEmpty)

    let zwnjPolished = try #require(
      polishItems.first { $0.id == zwnjPreservedName.identifier }
    )
    #expect(zwnjPolished.updatedMutableContact.givenName == "فاطمه\u{200C}زهرا")
  }

  @Test
  func contactMergerEnrichesNonGregorianLeapMonthDefaultsAndDeduplicatesVCardGregorianDates()
    throws
  {
    // 1. nonGregorianBirthday year/era enrichment treats nil and false isLeapMonth equivalently
    // (e.g. in-memory DateComponents vs CNContactVCardSerialization / NSDateComponents), while
    // keeping genuine leap months (isLeapMonth == true) distinct from non-leap months.
    let survivorNilLeapMutable = CNMutableContact()
    survivorNilLeapMutable.givenName = "Wei"
    survivorNilLeapMutable.familyName = "Zhang"
    survivorNilLeapMutable.jobTitle = "Director"
    survivorNilLeapMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0191")
      )
    ]
    let yearlessChineseNilLeap = DateComponents(
      calendar: Calendar(identifier: .chinese),
      month: 8,
      day: 15
    )
    #expect(yearlessChineseNilLeap.isLeapMonth == nil)
    survivorNilLeapMutable.nonGregorianBirthday = yearlessChineseNilLeap
    let survivorNilLeap = survivorNilLeapMutable.copy() as! CNContact

    let donorFalseLeapMutable = CNMutableContact()
    donorFalseLeapMutable.givenName = "Wei"
    donorFalseLeapMutable.familyName = "Zhang"
    donorFalseLeapMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0191")
      )
    ]
    var fullChineseFalseLeap = DateComponents(
      calendar: Calendar(identifier: .chinese),
      era: 78,
      year: 7,
      month: 8,
      day: 15
    )
    fullChineseFalseLeap.isLeapMonth = false
    donorFalseLeapMutable.nonGregorianBirthday = fullChineseFalseLeap
    let donorFalseLeap = donorFalseLeapMutable.copy() as! CNContact

    let enrichedGroup1 = try #require(
      DuplicateDetector.detectGroups(
        from: [survivorNilLeap, donorFalseLeap],
        defaultRegionCode: "US"
      ).first
    )
    let enrichedAlt1 = try #require(
      enrichedGroup1.mergeOperation.survivorMutableContact.nonGregorianBirthday
    )
    #expect(enrichedAlt1.era == 78)
    #expect(enrichedAlt1.year == 7)
    #expect(enrichedAlt1.month == 8)
    #expect(enrichedAlt1.day == 15)

    // Reverse direction: survivor has isLeapMonth == false (yearless via vCard round-trip) and
    // donor has isLeapMonth == nil with year & era.
    let vcardData = try CNContactVCardSerialization.data(with: [survivorNilLeap])
    let vcardRoundTrippedSurvivor = try #require(
      try CNContactVCardSerialization.contacts(with: vcardData).first
    )
    #expect(vcardRoundTrippedSurvivor.nonGregorianBirthday?.isLeapMonth == false)

    let donorNilLeapMutable = CNMutableContact()
    donorNilLeapMutable.givenName = "Wei"
    donorNilLeapMutable.familyName = "Zhang"
    donorNilLeapMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0191")
      )
    ]
    donorNilLeapMutable.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      era: 78,
      year: 7,
      month: 8,
      day: 15
    )
    let donorNilLeap = donorNilLeapMutable.copy() as! CNContact

    let enrichedGroup2 = try #require(
      DuplicateDetector.detectGroups(
        from: [vcardRoundTrippedSurvivor, donorNilLeap],
        defaultRegionCode: "US"
      ).first
    )
    let enrichedAlt2 = try #require(
      enrichedGroup2.mergeOperation.survivorMutableContact.nonGregorianBirthday
    )
    #expect(enrichedAlt2.era == 78)
    #expect(enrichedAlt2.year == 7)

    // Genuine leap month (isLeapMonth == true) must NOT enrich a non-leap month (nil or false).
    let donorTrueLeapMutable = CNMutableContact()
    donorTrueLeapMutable.givenName = "Wei"
    donorTrueLeapMutable.familyName = "Zhang"
    donorTrueLeapMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0191")
      )
    ]
    var fullChineseTrueLeap = DateComponents(
      calendar: Calendar(identifier: .chinese),
      era: 78,
      year: 12,
      month: 8,
      day: 15
    )
    fullChineseTrueLeap.isLeapMonth = true
    donorTrueLeapMutable.nonGregorianBirthday = fullChineseTrueLeap
    let donorTrueLeap = donorTrueLeapMutable.copy() as! CNContact

    let leapMismatchGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [survivorNilLeap, donorTrueLeap],
        defaultRegionCode: "US"
      ).first
    )
    #expect(leapMismatchGroup.mergeOperation.survivorMutableContact.nonGregorianBirthday?.year == nil)

    // 2. CNContact.dates deduplicates nil calendar (Contacts / in-memory NSDateComponents) against
    // explicit Gregorian calendar (CNContactVCardSerialization round-tripped duplicate) without
    // inflating merged.dates, extraFieldsCount, or newlyAddedFieldCount.
    let datesOriginalMutable = CNMutableContact()
    datesOriginalMutable.givenName = "Hannah"
    datesOriginalMutable.familyName = "Abbott"
    datesOriginalMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0192")
      )
    ]
    let anniversary = NSDateComponents()
    anniversary.year = 2019
    anniversary.month = 6
    anniversary.day = 21
    let yearlessMilestone = NSDateComponents()
    yearlessMilestone.month = 10
    yearlessMilestone.day = 4
    datesOriginalMutable.dates = [
      CNLabeledValue(label: CNLabelDateAnniversary, value: anniversary),
      CNLabeledValue(label: nil, value: yearlessMilestone),
    ]
    let datesOriginal = datesOriginalMutable.copy() as! CNContact
    #expect(datesOriginal.dates[0].value.calendar == nil)

    let datesVCard = try CNContactVCardSerialization.data(with: [datesOriginal])
    let datesRoundTripped = try #require(
      try CNContactVCardSerialization.contacts(with: datesVCard).first
    )
    #expect(datesRoundTripped.dates[0].value.calendar?.identifier == .gregorian)

    let vcardDupGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [datesOriginal, datesRoundTripped],
        defaultRegionCode: "US"
      ).first
    )
    #expect(vcardDupGroup.mergeOperation.survivorMutableContact.dates.count == 2)
    #expect(vcardDupGroup.mergedPreview.extraFieldsCount == 0)
    #expect(vcardDupGroup.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    // Distinct non-Gregorian calendar dates with the same numeric Y/M/D still stay separate.
    let hebrewDateDonorMutable = CNMutableContact()
    hebrewDateDonorMutable.givenName = "Hannah"
    hebrewDateDonorMutable.familyName = "Abbott"
    hebrewDateDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415 555 0192")
      )
    ]
    let hebrewDate = NSDateComponents()
    hebrewDate.calendar = Calendar(identifier: .hebrew)
    hebrewDate.year = 2019
    hebrewDate.month = 6
    hebrewDate.day = 21
    hebrewDateDonorMutable.dates = [
      CNLabeledValue(label: CNLabelDateAnniversary, value: hebrewDate)
    ]
    let hebrewDateDonor = hebrewDateDonorMutable.copy() as! CNContact

    let distinctCalendarGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [datesOriginal, hebrewDateDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(distinctCalendarGroup.mergeOperation.survivorMutableContact.dates.count == 3)
    #expect(distinctCalendarGroup.mergedPreview.extraFieldsCount == 1)
  }

  @Test
  func duplicateDetectorFlagsNonGregorianAndCalendarEraLeapBirthdayConflictsWhileMergingPartials()
    throws
  {
    // 1. Conflicting nonGregorianBirthday month/day values route shared-phone and shared-email
    // pairs to Needs Review (unchecked) instead of pre-checking as Ready to Merge.
    let lunarSisterAMutable = CNMutableContact()
    lunarSisterAMutable.givenName = "Mei"
    lunarSisterAMutable.familyName = "Lin"
    lunarSisterAMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0193")
      )
    ]
    lunarSisterAMutable.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      month: 3,
      day: 10
    )
    let lunarSisterA = lunarSisterAMutable.copy() as! CNContact

    let lunarSisterBMutable = CNMutableContact()
    lunarSisterBMutable.givenName = "Mei"
    lunarSisterBMutable.familyName = "Lin"
    lunarSisterBMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0193")
      )
    ]
    lunarSisterBMutable.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      month: 8,
      day: 15
    )
    let lunarSisterB = lunarSisterBMutable.copy() as! CNContact

    let lunarPhoneConflict = try #require(
      DuplicateDetector.detectGroups(
        from: [lunarSisterA, lunarSisterB],
        defaultRegionCode: "US"
      ).first
    )
    #expect(lunarPhoneConflict.confidence == .needsReview)
    #expect(!lunarPhoneConflict.isChecked)
    #expect(lunarPhoneConflict.reason == "Shared phone, different birthdays")

    let lunarEmailAMutable = CNMutableContact()
    lunarEmailAMutable.givenName = "Mei"
    lunarEmailAMutable.familyName = "Lin"
    lunarEmailAMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "family@lin.example.com" as NSString)
    ]
    lunarEmailAMutable.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      era: 77,
      year: 7,
      month: 8,
      day: 15
    )
    let lunarEmailA = lunarEmailAMutable.copy() as! CNContact

    let lunarEmailBMutable = CNMutableContact()
    lunarEmailBMutable.givenName = "Mei"
    lunarEmailBMutable.familyName = "Lin"
    lunarEmailBMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "family@lin.example.com" as NSString)
    ]
    lunarEmailBMutable.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      era: 78,
      year: 7,
      month: 8,
      day: 15
    )
    let lunarEmailB = lunarEmailBMutable.copy() as! CNContact

    let lunarEraEmailConflict = try #require(
      DuplicateDetector.detectGroups(
        from: [lunarEmailA, lunarEmailB],
        defaultRegionCode: "US"
      ).first
    )
    #expect(lunarEraEmailConflict.confidence == .needsReview)
    #expect(!lunarEraEmailConflict.isChecked)
    #expect(lunarEraEmailConflict.reason == "Shared email, different birthdays")

    // 2. Leap vs non-leap lunar month and differing lunar calendars (Chinese vs Hebrew) conflict.
    var leapMonthBday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      month: 8,
      day: 15
    )
    leapMonthBday.isLeapMonth = true
    let leapCardMutable = CNMutableContact()
    leapCardMutable.givenName = "Mei"
    leapCardMutable.familyName = "Lin"
    leapCardMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0193")
      )
    ]
    leapCardMutable.nonGregorianBirthday = leapMonthBday
    let leapCard = leapCardMutable.copy() as! CNContact

    let leapConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [lunarSisterB, leapCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(leapConflictGroup.confidence == .needsReview)
    #expect(!leapConflictGroup.isChecked)
    #expect(leapConflictGroup.reason == "Shared phone, different birthdays")

    let hebrewCardMutable = CNMutableContact()
    hebrewCardMutable.givenName = "Mei"
    hebrewCardMutable.familyName = "Lin"
    hebrewCardMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0193")
      )
    ]
    hebrewCardMutable.nonGregorianBirthday = DateComponents(
      calendar: Calendar(identifier: .hebrew),
      month: 8,
      day: 15
    )
    let hebrewCard = hebrewCardMutable.copy() as! CNContact

    let calendarConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [lunarSisterB, hebrewCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(calendarConflictGroup.confidence == .needsReview)
    #expect(!calendarConflictGroup.isChecked)
    #expect(calendarConflictGroup.reason == "Shared phone, different birthdays")

    // 3. Gregorian birthday calendar/era/leap-month differences conflict, while explicit era = 1
    // vs vCard-round-tripped era = nil and compatible partial lunar birthdays remain high-confidence
    // Ready to Merge and enrich cleanly.
    let gregorianBCECardMutable = CNMutableContact()
    gregorianBCECardMutable.givenName = "Julius"
    gregorianBCECardMutable.familyName = "Caesar"
    gregorianBCECardMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0194")
      )
    ]
    gregorianBCECardMutable.birthday = DateComponents(
      calendar: Calendar(identifier: .gregorian),
      era: 0,
      year: 100,
      month: 7,
      day: 12
    )
    let gregorianBCECard = gregorianBCECardMutable.copy() as! CNContact

    let gregorianCECardMutable = CNMutableContact()
    gregorianCECardMutable.givenName = "Julius"
    gregorianCECardMutable.familyName = "Caesar"
    gregorianCECardMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0194")
      )
    ]
    gregorianCECardMutable.birthday = DateComponents(year: 100, month: 7, day: 12)
    let gregorianCECard = gregorianCECardMutable.copy() as! CNContact

    let bceVsCEConflict = try #require(
      DuplicateDetector.detectGroups(
        from: [gregorianBCECard, gregorianCECard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(bceVsCEConflict.confidence == .needsReview)
    #expect(!bceVsCEConflict.isChecked)
    #expect(bceVsCEConflict.reason == "Shared phone, different birthdays")

    let explicitCECardMutable = CNMutableContact()
    explicitCECardMutable.givenName = "Clara"
    explicitCECardMutable.familyName = "Oswald"
    explicitCECardMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0195")
      )
    ]
    explicitCECardMutable.birthday = DateComponents(
      calendar: Calendar(identifier: .gregorian),
      era: 1,
      year: 1989,
      month: 11,
      day: 23
    )
    let explicitCECard = explicitCECardMutable.copy() as! CNContact
    let vcardBytes = try CNContactVCardSerialization.data(with: [explicitCECard])
    let roundTrippedCECard = try #require(
      try CNContactVCardSerialization.contacts(with: vcardBytes).first
    )

    let compatibleCEGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [explicitCECard, roundTrippedCECard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(compatibleCEGroup.confidence == .high)
    #expect(compatibleCEGroup.isChecked)

    let fullLunarDonorMutable = CNMutableContact()
    fullLunarDonorMutable.givenName = "Mei"
    fullLunarDonorMutable.familyName = "Lin"
    fullLunarDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0193")
      )
    ]
    var fullLunarBday = DateComponents(
      calendar: Calendar(identifier: .chinese),
      era: 78,
      year: 7,
      month: 8,
      day: 15
    )
    fullLunarBday.isLeapMonth = false
    fullLunarDonorMutable.nonGregorianBirthday = fullLunarBday
    let fullLunarDonor = fullLunarDonorMutable.copy() as! CNContact

    let compatibleLunarGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [lunarSisterB, fullLunarDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(compatibleLunarGroup.confidence == .high)
    #expect(compatibleLunarGroup.isChecked)
    #expect(compatibleLunarGroup.mergeOperation.survivorMutableContact.nonGregorianBirthday?.year == 7)
    #expect(compatibleLunarGroup.mergeOperation.survivorMutableContact.nonGregorianBirthday?.era == 78)
  }

  @Test
  func explicitPlusAndIDDLeadingZeroValidationStripsOptionalTerritoryTrunkPrefixesSafely() throws {
    // 1. Valid Rwanda (+250, trunk prefix "0") fixed-line numbers whose subscriber number starts
    // with "0" (06 12 34 56) remain valid when written with an optional trunk "0" across explicit
    // "+", "00", "011", "0011", and embedded-CC forms.
    for validPlusRwanda in ["+250 (0) 06 123 456", "+250 0 06 123 456"] {
      let card = makeTestCNContact(
        givenName: "Jean",
        familyName: "Habimana",
        phones: [(label: CNLabelWork, value: validPlusRwanda)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US"
      )
      #expect(contact.hasExplicitCountryCode)
      #expect(contact.hasValidPhoneNumber)
      #expect(contact.formatPhoneNumber() == "+250 06 12 34 56")
      #expect(contact.needsFormatting())
      #expect(
        CountryCodeResolver.compatibleOverrideRegionCodes(for: contact) == ["RW"]
      )
    }

    for (iddInput, defaultRegion, expectedConfidence) in [
      ("00 250 0 06 123 456", "US", CountryCodeConfidence.high),
      ("011 250 0 06 123 456", "US", CountryCodeConfidence.high),
      ("0011 250 0 06 123 456", "AU", CountryCodeConfidence.high),
      ("0011 250 0 06 123 456", "US", CountryCodeConfidence.needsReview),
      ("250 0 06 123 456", "US", CountryCodeConfidence.needsReview),
    ] {
      let card = makeTestCNContact(
        givenName: "Jean",
        familyName: "Habimana",
        phones: [(label: CNLabelWork, value: iddInput)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: defaultRegion
      )
      let resolution = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: defaultRegion
        )
      )
      #expect(resolution.selectedCandidate.regionCode == "RW")
      #expect(resolution.selectedCandidate.e164 == "+25006123456")
      #expect(resolution.selectedCandidate.internationalPreview == "+250 06 12 34 56")
      #expect(resolution.confidence == expectedConfidence)
      #expect(
        CountryCodeResolver.makeOverrideCandidate(for: contact, regionCode: "RW")?.e164
          == "+25006123456"
      )
    }

    // Parity across CardPolishEngine, DuplicateDetector, and InvalidNumberAnalyzer.
    let polishCard = makeTestCNContact(
      organizationName: "Kigali Clinic",
      contactType: .organization,
      phones: [
        (label: nil, value: "+250 (0) 06 123 456"),
        (label: nil, value: "+250 06 12 34 56"),
      ]
    )
    let polishItem = try #require(
      CardPolishEngine.detectItems(from: [polishCard], defaultRegionCode: "US").first
    )
    #expect(polishItem.updatedMutableContact.phoneNumbers.count == 1)
    #expect(polishItem.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberMain)

    let dupA = makeTestCNContact(
      givenName: "Jean",
      familyName: "Habimana",
      phones: [(label: CNLabelWork, value: "+250 (0) 06 123 456")]
    )
    let dupB = makeTestCNContact(
      givenName: "Jean",
      familyName: "Habimana",
      phones: [(label: CNLabelWork, value: "+250 06 12 34 56")]
    )
    let dupGroup = try #require(
      DuplicateDetector.detectGroups(from: [dupA, dupB], defaultRegionCode: "US").first
    )
    #expect(dupGroup.confidence == .high)
    #expect(dupGroup.mergeOperation.survivorMutableContact.phoneNumbers.count == 1)

    let labelAnnotatedCard = makeTestCNContact(
      givenName: "Jean",
      familyName: "Habimana",
      phones: [(label: CNLabelWork, value: "+250 (0) 06 123 456 Work")]
    )
    let labelAnnotatedContact = Contact(
      deviceContact: labelAnnotatedCard,
      devicePhoneNumber: labelAnnotatedCard.phoneNumbers[0],
      defaultRegionCode: "US"
    )
    let repairedItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: labelAnnotatedContact,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(repairedItem.repairAction == .stripLabelAnnotation(formatted: "+250 06 12 34 56"))

    // 2. Malformed double-zero numbers in territories WITHOUT a trunk prefix (Italy +39, Ivory
    // Coast +225) and triple-zero numbers in trunk-prefixed territories (Rwanda +250) remain
    // rejected rather than silently truncating leading zeros.
    for invalidPlus in [
      "+39 002 123 4567",
      "+225 00 12 34 56 78",
      "+250 0 006 123 456",
    ] {
      let card = makeTestCNContact(
        givenName: "Malformed",
        familyName: "Zero",
        phones: [(label: CNLabelWork, value: invalidPlus)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US"
      )
      #expect(!contact.hasValidPhoneNumber)
    }

    for invalidIDD in [
      "00 39 002 123 4567",
      "011 39 002 123 4567",
      "00 250 0 006 123 456",
      "011 250 0 006 123 456",
    ] {
      let card = makeTestCNContact(
        givenName: "Malformed",
        familyName: "IDD",
        phones: [(label: CNLabelWork, value: invalidIDD)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US"
      )
      #expect(
        CountryCodeResolver.resolve(for: contact, defaultRegionCode: "US") == nil
      )
    }
  }

  @Test
  func internalNonJoinerInvisibleFormatScalarsInEmailsAndURLsStripConsistentlyAcrossEngines()
    throws
  {
    // 1. CardPolishEngine strips internal bidi/zero-width marks from emails (and lowercases ALL
    // CAPS emails with internal marks) while preserving U+200C / U+200D joiners.
    let polishCard = makeTestCNContact(
      givenName: "Alice",
      familyName: "Mercer",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0151")],
      emails: [
        (label: CNLabelHome, value: "alice\u{200E}@example.com"),
        (label: CNLabelWork, value: "ALICE\u{200F}@WORK.\u{200B}EXAMPLE.COM"),
        (label: CNLabelOther, value: "فاطمه\u{200C}زهرا\u{200E}@example.ir"),
      ]
    )
    let polished = try #require(
      CardPolishEngine.detectItems(from: [polishCard], defaultRegionCode: "US").first
    )
    #expect(
      polished.updatedMutableContact.emailAddresses.map { String($0.value) } == [
        "alice@example.com",
        "alice@work.example.com",
        "فاطمه\u{200C}زهرا@example.ir",
      ]
    )

    // 2. InvalidNumberAnalyzer strips internal non-joiner invisible scalars before validating
    // mailto: and dot boundaries (repairing clean emails while rejecting hidden leading/trailing
    // dots) and deduplicates against existing invisible-polluted emailAddresses.
    let mailtoCard = makeTestCNContact(
      givenName: "Alice",
      familyName: "Mercer",
      phones: [
        (label: CNLabelWork, value: "mailto\u{200E}:Alice\u{200F}@Example.\u{2060}com")
      ],
      emails: [(label: CNLabelHome, value: "alice\u{200E}@example.com")]
    )
    let mailtoItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(deviceContact: mailtoCard, devicePhoneNumber: mailtoCard.phoneNumbers[0]),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(mailtoItem.repairAction == .moveToEmail(email: "alice@example.com"))
    let repairedMailto = try #require(InvalidNumberAnalyzer.makeRepairedContact(for: mailtoItem))
    #expect(repairedMailto.phoneNumbers.isEmpty)
    #expect(repairedMailto.emailAddresses.count == 1)

    let freshEmailCard = makeTestCNContact(
      givenName: "Bob",
      familyName: "Mercer",
      phones: [(label: CNLabelWork, value: "bob\u{200E}@example.com")]
    )
    let freshEmailItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: Contact(
        deviceContact: freshEmailCard,
        devicePhoneNumber: freshEmailCard.phoneNumbers[0]
      ),
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    #expect(freshEmailItem.repairAction == .moveToEmail(email: "bob@example.com"))
    let repairedFresh = try #require(
      InvalidNumberAnalyzer.makeRepairedContact(for: freshEmailItem)
    )
    #expect(repairedFresh.emailAddresses.map { String($0.value) } == ["bob@example.com"])

    for malformedEmail in [
      "alice@\u{200E}.com",
      "alice.\u{200E}@example.com",
      "\u{200E}.alice@example.com",
      "alice@example.com.\u{200F}",
    ] {
      let badCard = makeTestCNContact(
        givenName: "Bad",
        familyName: "Email",
        phones: [(label: CNLabelWork, value: malformedEmail)]
      )
      let badItem = InvalidNumberAnalyzer.analyzeSingle(
        contact: Contact(deviceContact: badCard, devicePhoneNumber: badCard.phoneNumbers[0]),
        defaultRegionCode: "US",
        pinnedRegionCodes: [],
        countryProfile: .empty
      )
      #expect(badItem.repairAction == nil)
    }

    // 3. DuplicateDetector and ContactMerger match, deduplicate, and clean emails & URLs with
    // internal invisible format scalars while ignoring slash-only "/\u{200E}/" URLs.
    let dupAMutable = CNMutableContact()
    dupAMutable.givenName = "Oliver"
    dupAMutable.familyName = "Grant"
    dupAMutable.jobTitle = "Director"
    dupAMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "oliver\u{200E}@agency.co.\u{200F}uk" as NSString)
    ]
    dupAMutable.urlAddresses = [
      CNLabeledValue(
        label: CNLabelURLAddressHomePage,
        value: "https://\u{200E}example.com" as NSString
      )
    ]
    let dupA = dupAMutable.copy() as! CNContact

    let dupBMutable = CNMutableContact()
    dupBMutable.givenName = "Oliver"
    dupBMutable.familyName = "Grant"
    dupBMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "oliver@agency.co.uk" as NSString)
    ]
    dupBMutable.urlAddresses = [
      CNLabeledValue(
        label: CNLabelURLAddressHomePage,
        value: "https://example.com/" as NSString
      ),
      CNLabeledValue(label: CNLabelWork, value: "/\u{200E}/\u{200F}/" as NSString),
    ]
    let dupB = dupBMutable.copy() as! CNContact

    let mergedGroup = try #require(
      DuplicateDetector.detectGroups(from: [dupA, dupB], defaultRegionCode: "US").first
    )
    #expect(mergedGroup.confidence == .high)
    #expect(mergedGroup.isChecked)
    #expect(
      mergedGroup.mergeOperation.survivorMutableContact.emailAddresses.map { String($0.value) }
        == ["oliver@agency.co.uk"]
    )
    #expect(
      mergedGroup.mergeOperation.survivorMutableContact.urlAddresses.map { String($0.value) }
        == ["https://example.com"]
    )
    #expect(mergedGroup.mergedPreview.emails.map(\.selectionKey) == ["oliver@agency.co.uk"])
    #expect(mergedGroup.mergedPreview.extraFieldsCount == 0)

    // 4. IncompleteCardsEngine treats "/\u{200E}/" and "/\u{200E}/\u{200E}/" URLs as empty ghosts,
    // and AddressBookCountryProfile extracts ".uk" -> "GB" from "oliver@agency.co.\u{200E}uk".
    let slashGhostMutable = CNMutableContact()
    slashGhostMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelURLAddressHomePage, value: "/\u{200E}/" as NSString),
      CNLabeledValue(label: CNLabelWork, value: "/\u{200E}/\u{200F}/" as NSString),
    ]
    let slashGhost = slashGhostMutable.copy() as! CNContact
    let incompleteItems = IncompleteCardsEngine.detectItems(from: [slashGhost])
    #expect(incompleteItems.count == 1)
    #expect(incompleteItems[0].kind == .blankGhost)

    let tldMap = AddressBookCountryProfile.extractEmailTLDByRegion(from: dupA)
    #expect(tldMap == ["GB": "uk"])
  }

  @Test
  func contactMergerDeduplicatesGregorianEraOneAgainstVCardUndefinedEraWhilePreservingDistinctEras()
    throws
  {
    // 1. Explicit Gregorian era = 1 (CE/AD) deduplicates cleanly against its vCard-round-tripped
    // duplicate (era = NSDateComponentUndefined) in both survivor/donor directions without
    // duplicating merged.dates or inflating extraFieldsCount / newlyAddedFieldCount.
    let explicitEraMutable = CNMutableContact()
    explicitEraMutable.givenName = "Evelyn"
    explicitEraMutable.familyName = "Harper"
    explicitEraMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0161")
      )
    ]
    let explicitCEAnniversary = NSDateComponents()
    explicitCEAnniversary.calendar = Calendar(identifier: .gregorian)
    explicitCEAnniversary.era = 1
    explicitCEAnniversary.year = 2018
    explicitCEAnniversary.month = 9
    explicitCEAnniversary.day = 14
    let explicitCEYearless = NSDateComponents()
    explicitCEYearless.era = 1
    explicitCEYearless.month = 4
    explicitCEYearless.day = 2
    explicitEraMutable.dates = [
      CNLabeledValue(label: CNLabelDateAnniversary, value: explicitCEAnniversary),
      CNLabeledValue(label: CNLabelOther, value: explicitCEYearless),
    ]
    let explicitEraCard = explicitEraMutable.copy() as! CNContact

    let vcardData = try CNContactVCardSerialization.data(with: [explicitEraCard])
    let vcardRoundTripped = try #require(
      try CNContactVCardSerialization.contacts(with: vcardData).first
    )
    #expect(vcardRoundTripped.dates[0].value.era == NSDateComponentUndefined)
    #expect(vcardRoundTripped.dates[1].value.era == NSDateComponentUndefined)

    let rawPairGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [explicitEraCard, vcardRoundTripped],
        defaultRegionCode: "US"
      ).first
    )
    var forwardCustomization = DuplicateMergeCustomization()
    forwardCustomization.preferredSurvivorID = explicitEraCard.identifier
    let groupForward = ContactMerger.rebuildDuplicateGroup(
      rawPairGroup,
      with: forwardCustomization,
      defaultRegionCode: "US"
    )
    #expect(groupForward.mergeOperation.survivorIdentifier == explicitEraCard.identifier)
    #expect(groupForward.mergeOperation.survivorMutableContact.dates.count == 2)
    #expect(groupForward.mergeOperation.survivorMutableContact.dates[0].value.era == 1)
    #expect(groupForward.mergeOperation.survivorMutableContact.dates[1].value.era == 1)
    #expect(groupForward.mergedPreview.extraFieldsCount == 0)
    #expect(groupForward.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    // Reverse survivorship (vCard card wins survivorship via jobTitle; donor carries era = 1).
    let richerVCardMutable = vcardRoundTripped.mutableCopy() as! CNMutableContact
    richerVCardMutable.organizationName = "Harper LLP"
    richerVCardMutable.departmentName = "Legal"
    richerVCardMutable.jobTitle = "Partner"
    let richerVCard = richerVCardMutable.copy() as! CNContact

    let groupReverse = try #require(
      DuplicateDetector.detectGroups(
        from: [richerVCard, explicitEraCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(groupReverse.mergeOperation.survivorIdentifier == richerVCard.identifier)
    #expect(groupReverse.mergeOperation.survivorMutableContact.dates.count == 2)
    #expect(groupReverse.mergeOperation.survivorMutableContact.dates[0].value.era == 1)
    #expect(groupReverse.mergeOperation.survivorMutableContact.dates[1].value.era == 1)
    #expect(groupReverse.mergedPreview.extraFieldsCount == 0)
    #expect(groupReverse.mergedPreview.conciseSummary == "Removes redundant duplicate card")

    // ISO8601 era = 1 vs undefined era also deduplicates cleanly.
    let isoExplicit = NSDateComponents()
    isoExplicit.calendar = Calendar(identifier: .iso8601)
    isoExplicit.era = 1
    isoExplicit.year = 2021
    isoExplicit.month = 5
    isoExplicit.day = 1
    let isoUndefined = NSDateComponents()
    isoUndefined.calendar = Calendar(identifier: .iso8601)
    isoUndefined.year = 2021
    isoUndefined.month = 5
    isoUndefined.day = 1

    let isoCardAMutable = CNMutableContact()
    isoCardAMutable.givenName = "Iso"
    isoCardAMutable.familyName = "Tester"
    isoCardAMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0162"))
    ]
    isoCardAMutable.dates = [CNLabeledValue(label: CNLabelOther, value: isoExplicit)]

    let isoCardBMutable = CNMutableContact()
    isoCardBMutable.givenName = "Iso"
    isoCardBMutable.familyName = "Tester"
    isoCardBMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0162"))
    ]
    isoCardBMutable.dates = [CNLabeledValue(label: CNLabelOther, value: isoUndefined)]

    let isoGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [isoCardAMutable.copy() as! CNContact, isoCardBMutable.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(isoGroup.mergeOperation.survivorMutableContact.dates.count == 1)
    #expect(isoGroup.mergedPreview.extraFieldsCount == 0)

    // 2. BCE (era = 0) vs CE (era = 1 / undefined) and distinct Japanese imperial eras (Heisei 235
    // vs Reiwa 236, and Japanese era = 1 vs undefined) remain separate entries.
    let bceDonorMutable = CNMutableContact()
    bceDonorMutable.givenName = "Evelyn"
    bceDonorMutable.familyName = "Harper"
    bceDonorMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0161")
      )
    ]
    let bceDate = NSDateComponents()
    bceDate.calendar = Calendar(identifier: .gregorian)
    bceDate.era = 0
    bceDate.year = 2018
    bceDate.month = 9
    bceDate.day = 14
    let heiseiDate = NSDateComponents()
    heiseiDate.calendar = Calendar(identifier: .japanese)
    heiseiDate.era = 235
    heiseiDate.year = 1
    heiseiDate.month = 5
    heiseiDate.day = 1
    let reiwaDate = NSDateComponents()
    reiwaDate.calendar = Calendar(identifier: .japanese)
    reiwaDate.era = 236
    reiwaDate.year = 1
    reiwaDate.month = 5
    reiwaDate.day = 1
    let japaneseEraOne = NSDateComponents()
    japaneseEraOne.calendar = Calendar(identifier: .japanese)
    japaneseEraOne.era = 1
    japaneseEraOne.year = 3
    japaneseEraOne.month = 2
    japaneseEraOne.day = 10
    let japaneseUndefinedEra = NSDateComponents()
    japaneseUndefinedEra.calendar = Calendar(identifier: .japanese)
    japaneseUndefinedEra.year = 3
    japaneseUndefinedEra.month = 2
    japaneseUndefinedEra.day = 10

    bceDonorMutable.dates = [
      CNLabeledValue(label: CNLabelDateAnniversary, value: bceDate),
      CNLabeledValue(label: CNLabelOther, value: heiseiDate),
      CNLabeledValue(label: CNLabelOther, value: reiwaDate),
      CNLabeledValue(label: CNLabelOther, value: japaneseEraOne),
      CNLabeledValue(label: CNLabelOther, value: japaneseUndefinedEra),
    ]
    let bceAndJapaneseDonor = bceDonorMutable.copy() as! CNContact

    let distinctErasGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [richerVCard, bceAndJapaneseDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(distinctErasGroup.mergeOperation.survivorIdentifier == richerVCard.identifier)
    #expect(distinctErasGroup.mergeOperation.survivorMutableContact.dates.count == 7)
    #expect(distinctErasGroup.mergedPreview.extraFieldsCount == 5)
  }

  @MainActor
  @Test
  func liveSearchMatchesContactEmailsAcrossFormatNumbersCountryCodesAndInvalidCategories() async {
    let formatCard = makeTestCNContact(
      givenName: "Nadia",
      familyName: "Vance",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550171")],
      emails: [(label: CNLabelWork, value: "nadia\u{200E}@orbit-labs.io")]
    )
    let countryCard = makeTestCNContact(
      givenName: "Tariq",
      familyName: "Malik",
      phones: [(label: CNLabelPhoneNumberMobile, value: "415-555-0172")],
      emails: [(label: CNLabelHome, value: "tariq@pinecrest.org")]
    )
    let invalidCard = makeTestCNContact(
      givenName: "Soren",
      familyName: "Lind",
      phones: [(label: CNLabelWork, value: "12345")],
      emails: [(label: CNLabelWork, value: "soren@nordic-design.se")]
    )

    let mockStore = EnhancementMockStore()
    mockStore.allRecords = [
      .phoneEntry(
        Contact(
          deviceContact: formatCard,
          devicePhoneNumber: formatCard.phoneNumbers[0],
          defaultRegionCode: "US"
        )
      ),
      .phoneEntry(
        Contact(
          deviceContact: countryCard,
          devicePhoneNumber: countryCard.phoneNumbers[0],
          defaultRegionCode: "US"
        )
      ),
      .phoneEntry(
        Contact(
          deviceContact: invalidCard,
          devicePhoneNumber: invalidCard.phoneNumbers[0],
          defaultRegionCode: "US"
        )
      ),
    ]

    let defaults = makeIsolatedDefaults()
    let preferences = CountryCodePreferences(userDefaults: defaults)
    preferences.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let viewModel = ContactListViewModel(
      contactStore: mockStore,
      analytics: EnhancementMockAnalytics(),
      preferences: preferences,
      ignoredStore: ignoredStore
    )
    await viewModel.getContacts()

    #expect(viewModel.contactsNeedingFormatting.count == 1)
    #expect(viewModel.countryCodeItems.count == 1)
    #expect(viewModel.invalidNumberItems.count == 1)

    viewModel.searchText = "nadia@orbit-labs.io"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["Nadia Vance"])
    #expect(viewModel.filteredReadyCountryCodeItems.isEmpty)
    #expect(viewModel.filteredInvalidNumberItems.isEmpty)

    viewModel.searchText = "pinecrest.org"
    #expect(viewModel.filteredContactsNeedingFormatting.isEmpty)
    #expect(viewModel.filteredReadyCountryCodeItems.map(\.contact.name) == ["Tariq Malik"])
    #expect(viewModel.filteredInvalidNumberItems.isEmpty)

    viewModel.searchText = "soren@nordic-design.se"
    #expect(viewModel.filteredContactsNeedingFormatting.isEmpty)
    #expect(viewModel.filteredReadyCountryCodeItems.isEmpty)
    #expect(viewModel.filteredInvalidNumberItems.map(\.contact.name) == ["Soren Lind"])
  }

  @Test
  func whitespaceAndInvisibleOnlyCustomLabelsCollapseToEmptyDisplayAndPolishCleanly() throws {
    // 1. Contact.phoneNumberLabel collapses whitespace-only and invisible-format-only custom labels
    // to "" (suppressing blank Capsule badges across Format Numbers, Country Codes, and Invalid)
    // while trimming edge whitespace and non-joiner invisible format scalars from custom labels.
    let labelTestCard = makeTestCNContact(
      givenName: "Chloe",
      familyName: "Bennett",
      phones: [
        (label: "   ", value: "+14155550181"),
        (label: "\u{200E}\u{200F}\u{200B}", value: "415-555-0182"),
        (label: "  \u{200E}Direct\u{200F} Line  ", value: "12345"),
        (label: CNLabelPhoneNumberiPhone, value: "+1 415-555-0183"),
      ]
    )
    let phoneContacts = makePhoneContacts(from: labelTestCard)
    #expect(phoneContacts[0].phoneNumberLabel == "")
    #expect(phoneContacts[1].phoneNumberLabel == "")
    #expect(phoneContacts[2].phoneNumberLabel == "Direct Line")
    #expect(phoneContacts[3].phoneNumberLabel == "iPhone")

    // 2. ContactMerger omits blank Merge Editor subtitle labels and empty "()" parentheses on
    // source summaries, and clears whitespace/invisible-only custom labels on merged entries.
    let mergeAMutable = CNMutableContact()
    mergeAMutable.givenName = "Chloe"
    mergeAMutable.familyName = "Bennett"
    mergeAMutable.jobTitle = "Principal"
    mergeAMutable.phoneNumbers = [
      CNLabeledValue(label: "   ", value: CNPhoneNumber(stringValue: "+1 415-555-0184"))
    ]
    mergeAMutable.emailAddresses = [
      CNLabeledValue(label: "\u{200E}", value: "chloe@example.com" as NSString)
    ]
    let mergeAddr = CNMutablePostalAddress()
    mergeAddr.street = "100 Main St"
    mergeAddr.city = "San Francisco"
    mergeAddr.state = "CA"
    mergeAddr.isoCountryCode = "US"
    mergeAMutable.postalAddresses = [
      CNLabeledValue(label: "  \u{200F} ", value: mergeAddr.copy() as! CNPostalAddress)
    ]
    let mergeA = mergeAMutable.copy() as! CNContact

    let mergeBMutable = CNMutableContact()
    mergeBMutable.givenName = "Chloe"
    mergeBMutable.familyName = "Bennett"
    mergeBMutable.phoneNumbers = [
      CNLabeledValue(label: "\u{200E}", value: CNPhoneNumber(stringValue: "(415) 555-0184"))
    ]
    let mergeB = mergeBMutable.copy() as! CNContact

    let mergeGroup = try #require(
      DuplicateDetector.detectGroups(from: [mergeA, mergeB], defaultRegionCode: "US").first
    )
    #expect(mergeGroup.mergedPreview.phones.map(\.label) == [""])
    #expect(mergeGroup.mergedPreview.emails.map(\.label) == [""])
    #expect(mergeGroup.mergedPreview.addresses.map(\.label) == [""])
    #expect(
      mergeGroup.sourceSummaries.map(\.phoneSummaries) == [
        ["+1 415-555-0184"],
        ["(415) 555-0184"],
      ]
    )

    #expect(mergeGroup.mergeOperation.survivorMutableContact.phoneNumbers[0].label == nil)
    #expect(mergeGroup.mergeOperation.survivorMutableContact.emailAddresses[0].label == nil)
    #expect(mergeGroup.mergeOperation.survivorMutableContact.postalAddresses[0].label == nil)

    // 3. CardPolishEngine clears whitespace- or invisible-only custom phone and email labels (and
    // trims padded custom labels) without flagging clean nil or "" unlabeled entries.
    let cleanEmptyStringLabelCard = makeTestCNContact(
      givenName: "Clean",
      familyName: "Label",
      phones: [(label: "", value: "+1 415-555-0185")],
      emails: [(label: "", value: "clean@example.com")]
    )
    #expect(
      CardPolishEngine.detectItems(
        from: [cleanEmptyStringLabelCard],
        defaultRegionCode: "US"
      ).isEmpty
    )

    let blankCustomLabelsCard = makeTestCNContact(
      givenName: "Chloe",
      familyName: "Bennett",
      phones: [
        (label: "   ", value: "+1 415-555-0186"),
        (label: "  \u{200E}Personal\u{200F}  ", value: "+1 415-555-0187"),
      ],
      emails: [
        (label: "\u{200E}  ", value: "chloe@example.com"),
        (label: " \u{200E}Billing\u{200F} ", value: "billing@example.com"),
      ]
    )
    let polished = try #require(
      CardPolishEngine.detectItems(from: [blankCustomLabelsCard], defaultRegionCode: "US").first
    )
    #expect(polished.updatedMutableContact.phoneNumbers[0].label == nil)
    #expect(polished.updatedMutableContact.phoneNumbers[1].label == "Personal")
    #expect(polished.updatedMutableContact.emailAddresses[0].label == nil)
    #expect(polished.updatedMutableContact.emailAddresses[1].label == "Billing")
  }

  @Test
  func zeroOneOneAndIDDResolverRejectsBracketedAreaCodesAndHonorsCompetingOutOfPoolMobiles()
    throws
  {
    let utility = Contact.sharedPhoneNumberUtility

    // 1. Parenthesized and square-bracketed "(011)" / "[011]" domestic area codes never strip
    // "011" as a NANP international exit prefix in resolve, makeOverrideCandidate, Contact.init,
    // or extractSubscriberDigits.
    for bracketed352 in [
      "(011) 352-2333",
      "[011] 352-2333",
      "\u{FF08}011\u{FF09} 352-2333",
      "\u{202A}[011] 352-2333\u{202C}",
    ] {
      let card = makeTestCNContact(
        givenName: "Kenji",
        familyName: "Sato",
        phones: [(label: CNLabelWork, value: bracketed352)]
      )
      let usContact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      )
      #expect(!usContact.hasValidPhoneNumber)

      if let usResolution = CountryCodeResolver.resolve(
        for: usContact,
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      ) {
        #expect(usResolution.confidence == .needsReview)
        #expect(usResolution.selectedCandidate.regionCode != "LU")
        #expect(
          !usResolution.candidates.contains(where: { candidate in
            return candidate.regionCode == "LU"
          })
        )
      }

      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: usContact,
          regionCode: "LU",
          phoneNumberUtility: utility
        ) == nil
      )
      #expect(
        !CountryCodeResolver.compatibleOverrideRegionCodes(
          for: usContact,
          phoneNumberUtility: utility
        ).contains("LU")
      )

      for (domesticRegion, expectedE164) in [
        ("ZA", "+27113522333"),
        ("JP", "+81113522333"),
        ("IT", "+390113522333"),
      ] {
        let domesticResolution = try #require(
          CountryCodeResolver.resolve(
            for: usContact,
            defaultRegionCode: "US",
            pinnedRegionCodes: [domesticRegion],
            phoneNumberUtility: utility
          )
        )
        #expect(domesticResolution.confidence == .high)
        #expect(domesticResolution.selectedCandidate.regionCode == domesticRegion)
        #expect(domesticResolution.selectedCandidate.e164 == expectedE164)

        let overrideCandidate = try #require(
          CountryCodeResolver.makeOverrideCandidate(
            for: usContact,
            regionCode: domesticRegion,
            phoneNumberUtility: utility
          )
        )
        #expect(overrideCandidate.e164 == expectedE164)
      }

      let jpContact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "JP",
        phoneNumberUtility: utility
      )
      #expect(jpContact.hasValidPhoneNumber)
      #expect(jpContact.formatPhoneNumber() == "+81 11-352-2333")
    }

    for bracketed358 in ["(011) 358-23333", "[011] 358-23333"] {
      let card = makeTestCNContact(
        givenName: "Tarek",
        familyName: "Mansour",
        phones: [(label: CNLabelPhoneNumberMobile, value: bracketed358)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      )
      #expect(!contact.hasValidPhoneNumber)

      let usResolution = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US",
          phoneNumberUtility: utility
        )
      )
      #expect(usResolution.confidence == .needsReview)
      #expect(
        !usResolution.candidates.contains(where: { candidate in
          return candidate.regionCode == "FI"
        })
      )
      #expect(
        usResolution.candidates.contains(where: { candidate in
          return candidate.regionCode == "EG" && candidate.e164 == "+201135823333"
        })
      )
      #expect(
        CountryCodeResolver.makeOverrideCandidate(
          for: contact,
          regionCode: "FI",
          phoneNumberUtility: utility
        ) == nil
      )

      for (domesticRegion, expectedE164) in [
        ("EG", "+201135823333"),
        ("IN", "+911135823333"),
        ("AR", "+541135823333"),
        ("BR", "+551135823333"),
      ] {
        let domesticResolution = try #require(
          CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: domesticRegion,
            phoneNumberUtility: utility
          )
        )
        #expect(domesticResolution.confidence == .high)
        #expect(domesticResolution.selectedCandidate.regionCode == domesticRegion)
        #expect(domesticResolution.selectedCandidate.e164 == expectedE164)

        let overrideCandidate = try #require(
          CountryCodeResolver.makeOverrideCandidate(
            for: contact,
            regionCode: domesticRegion,
            phoneNumberUtility: utility
          )
        )
        #expect(overrideCandidate.e164 == expectedE164)
      }
    }

    // 2. Parenthesized and square-bracketed "(00)", "(001)", "(0011)", "(011)", "(010)", and
    // "(810)" groups without '+' are never treated as dialed IDD exit prefixes across resolve,
    // evaluateRegions, makeOverrideCandidate, Contact.init, or extractSubscriberDigits.
    let bracketedIDDCases:
      [(raw: String, defaults: [String], pinned: [String], rejectedOverrideRegion: String)] = [
        ("(00) 44 20 7946 0958", ["US", "GB"], ["GB"], "GB"),
        ("[00] 44 20 7946 0958", ["US", "GB"], ["GB"], "GB"),
        ("(0044) 20 7946 0958", ["US", "GB"], ["GB"], "GB"),
        ("(00) 39 02 1234 5678", ["US", "GB", "IT"], ["IT"], "IT"),
        ("(001) 65 9234 5678", ["US", "SG"], ["SG"], "SG"),
        ("[001] 65 9234 5678", ["US", "SG"], ["SG"], "SG"),
        ("(0011) 65 9234 5678", ["US", "AU", "SG"], ["SG"], "SG"),
        ("(011) 1 800-555-0199", ["US", "CA"], ["US", "CA"], "US"),
        ("[011] 1 800-555-0199", ["US", "CA"], ["US", "CA"], "CA"),
        ("(010) 81 90-1234-5678", ["US", "JP"], ["JP"], "JP"),
        ("(810) 7 495 123-45-67", ["US", "RU"], ["RU"], "RU"),
      ]

    for iddCase in bracketedIDDCases {
      let card = makeTestCNContact(
        givenName: "Bracketed",
        familyName: "Prefix",
        phones: [(label: CNLabelWork, value: iddCase.raw)]
      )
      for defaultRegion in iddCase.defaults {
        let contact = Contact(
          deviceContact: card,
          devicePhoneNumber: card.phoneNumbers[0],
          defaultRegionCode: defaultRegion,
          phoneNumberUtility: utility
        )
        #expect(!contact.hasValidPhoneNumber)
        #expect(
          CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: defaultRegion,
            pinnedRegionCodes: iddCase.pinned,
            phoneNumberUtility: utility
          ) == nil
        )
        #expect(
          CountryCodeResolver.makeOverrideCandidate(
            for: contact,
            regionCode: iddCase.rejectedOverrideRegion,
            phoneNumberUtility: utility
          ) == nil
        )
      }
    }

    let milanParsed = try #require(
      try? utility.parse("+39 02 1234 5678", withRegion: "IT", ignoreType: false)
    )
    #expect(
      CountryCodeResolver.extractSubscriberDigits(
        from: "(00) 39 02 1234 5678",
        for: milanParsed,
        parseRegionCode: "GB",
        phoneNumberUtility: utility
      ) == "00390212345678"
    )
    #expect(
      CountryCodeResolver.extractSubscriberDigits(
        from: "011390212345678",
        for: milanParsed,
        parseRegionCode: "US",
        rawBody: "[011] 39 02 1234 5678",
        phoneNumberUtility: utility
      ) == "011390212345678"
    )

    // 3. Unparenthesized "011 358 23333" honors competing Step 3 out-of-pool mobile matches
    // (routing to .needsReview with both Finland +358 and Egypt +20 selectable), while unambiguous
    // NANP "011" international numbers continue to resolve at .high confidence.
    for ambiguous011 in ["011 358 23333", "01135823333"] {
      let card = makeTestCNContact(
        givenName: "Ambiguous",
        familyName: "ExitPrefix",
        phones: [(label: CNLabelPhoneNumberMobile, value: ambiguous011)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      )
      for nanpDefault in ["US", "CA"] {
        let resolution = try #require(
          CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: nanpDefault,
            phoneNumberUtility: utility
          )
        )
        #expect(resolution.confidence == .needsReview)
        #expect(resolution.selectedCandidate.regionCode == "FI")
        #expect(resolution.selectedCandidate.e164 == "+35823333")
        #expect(
          resolution.candidates.contains(where: { candidate in
            return candidate.regionCode == "FI" && candidate.e164 == "+35823333"
          })
        )
        #expect(
          resolution.candidates.contains(where: { candidate in
            return candidate.regionCode == "EG" && candidate.e164 == "+201135823333"
          })
        )
      }
    }

    let unambiguous011Cases: [(raw: String, expectedRegion: String, expectedE164: String)] = [
      ("011 44 20 7946 0958", "GB", "+442079460958"),
      ("011 81 3 1234 5678", "JP", "+81312345678"),
      ("011 65 9123 4567", "SG", "+6591234567"),
      ("011 680 775 1234", "PW", "+6807751234"),
    ]
    for unambiguous in unambiguous011Cases {
      let card = makeTestCNContact(
        givenName: "Direct",
        familyName: "International",
        phones: [(label: CNLabelWork, value: unambiguous.raw)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      )
      let resolution = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: "US",
          phoneNumberUtility: utility
        )
      )
      #expect(resolution.confidence == .high)
      #expect(resolution.selectedCandidate.regionCode == unambiguous.expectedRegion)
      #expect(resolution.selectedCandidate.e164 == unambiguous.expectedE164)
      #expect(resolution.candidates.count == 1)
    }
  }

  @MainActor
  @Test
  func undoLastActionPopsAlreadyExistingRecreatedContactsAndUnblocksOlderLIFOEntries()
    async throws
  {
    enum ExistingUndoTestError: Error {
      case addRejected
    }

    final class ExistingContactUndoBackend: UndoStoreBackend {
      var storedContactsByID: [String: CNContact] = [:]
      var failingAddPhones: Set<String> = []
      var addedContactCount = 0
      var updatedIdentifiers: [String] = []

      func fetchStoredContact(
        withIdentifier identifier: String,
        keysToFetch: [any CNKeyDescriptor]
      ) -> CNContact? {
        return storedContactsByID[identifier]
      }

      func validContainerIdentifiers() -> Set<String> {
        return ["icloud"]
      }

      func addContact(
        _ mutable: CNMutableContact,
        toContainerWithIdentifier containerIdentifier: String?
      ) throws -> String {
        let firstPhone = mutable.phoneNumbers.first?.value.stringValue ?? ""
        if failingAddPhones.contains(firstPhone) {
          throw ExistingUndoTestError.addRejected
        }

        let newID = "minted-\(UUID().uuidString)"
        storedContactsByID[newID] = (mutable.copy() as? CNContact) ?? mutable
        addedContactCount += 1
        return newID
      }

      func updateContact(_ mutable: CNMutableContact) throws {
        storedContactsByID[mutable.identifier] = (mutable.copy() as? CNContact) ?? mutable
        updatedIdentifiers.append(mutable.identifier)
      }

      func executeAtomicMergeRevert(
        adding additions: [(mutable: CNMutableContact, containerIdentifier: String?)],
        updating survivorMutable: CNMutableContact
      ) throws -> [String] {
        var ids: [String] = []
        for addition in additions {
          let newID = try addContact(
            addition.mutable,
            toContainerWithIdentifier: addition.containerIdentifier
          )
          ids.append(newID)
        }

        try updateContact(survivorMutable)
        return ids
      }

      func restoreGroupMemberships(
        _ groupIdentifiers: [String],
        forAddedContact mutable: CNMutableContact
      ) {}

      func resolveUnifiedIdentifier(forNewIdentifier firstNewID: String) -> String {
        return firstNewID
      }

      func removeDonatedGroupMemberships(
        _ groupIdentifiers: [String],
        fromSurvivor liveSurvivor: CNContact,
        survivorIdentifier: String
      ) {}
    }

    let backend = ExistingContactUndoBackend()
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let analytics = EnhancementMockAnalytics()
    let store = EnhancementMockStore()
    store.customUndoHandler = { operation in
      return ContactStoreService.executeUndoOperation(operation, in: backend)
    }

    // 1. Older action: format a phone contact ("+14155550140" -> "+1 415-555-0140").
    let unformattedCard = makeTestCNContact(
      givenName: "Nora",
      familyName: "Vance",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550140")]
    )
    store.allRecords = makePhoneContacts(from: unformattedCard).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()
    await viewModel.saveContacts()
    #expect(viewModel.undoStack.count == 1)

    let postFormatMutable = unformattedCard.mutableCopy() as! CNMutableContact
    postFormatMutable.phoneNumbers = [
      unformattedCard.phoneNumbers[0].settingValue(
        CNPhoneNumber(stringValue: "+1 415-555-0140")
      )
    ]
    let postFormatCard = postFormatMutable.copy() as! CNContact
    backend.storedContactsByID[unformattedCard.identifier] = postFormatCard

    // 2. Newer action: remove two empty ghost cards, pushing .recreateDeletedContacts on top of
    // undoStack[0] above the older .restoreModifiedContacts entry at undoStack[1].
    let ghostA = makeTestCNContact()
    let ghostB = makeTestCNContact()
    store.allRecords = [
      .phonelessContact(ghostA),
      .phonelessContact(ghostB),
    ]
    await viewModel.getContacts()
    #expect(viewModel.incompleteCardItems.count == 2)
    await viewModel.removeSelectedIncompleteCards()
    #expect(viewModel.undoStack.count == 2)
    #expect(viewModel.latestUndoBannerTitle != nil)

    // Both ghostA and ghostB already exist in the Contacts store (e.g. synced back from CardDAV).
    backend.storedContactsByID[ghostA.identifier] = ghostA
    backend.storedContactsByID[ghostB.identifier] = ghostB

    // Undo #1 pops the already-satisfied .recreateDeletedContacts entry without duplicating
    // records, showing an error, or logging a spurious write event.
    await viewModel.undoLastAction()
    #expect(backend.addedContactCount == 0)
    #expect(viewModel.operationErrorMessage == nil)
    #expect(viewModel.latestUndoBannerTitle == nil)
    #expect(viewModel.undoStack.count == 1)
    #expect(!analytics.events.contains(.undoCleanup))

    // Undo #2 immediately executes the unblocked older .restoreModifiedContacts entry!
    await viewModel.undoLastAction()
    #expect(viewModel.undoStack.isEmpty)
    #expect(viewModel.operationErrorMessage == nil)
    #expect(analytics.events.contains(.undoCleanup))
    #expect(
      backend.storedContactsByID[unformattedCard.identifier]?.phoneNumbers.first?.value.stringValue
        == "+14155550140"
    )

    // 3. Partial recreate failure followed by external sync-back before retry (including when a
    // retained snapshot's activeContactIdentifier had diverged from its original contact.identifier)
    // prunes Attempt #1, pops Attempt #2, remaps queued entries back to the live contact ID, and
    // unblocks Undo #3.
    let syncedBackOriginal = makeTestCNContact(
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550149")]
    )

    let syncedBackEditedMutable = syncedBackOriginal.mutableCopy() as! CNMutableContact
    syncedBackEditedMutable.phoneNumbers = [
      syncedBackOriginal.phoneNumbers[0].settingValue(
        CNPhoneNumber(stringValue: "+1 415-555-0149")
      )
    ]
    let syncedBackEdited = syncedBackEditedMutable.copy() as! CNContact
    let ghostFirst = makeTestCNContact()

    // Seed older format entry on syncedBackOriginal, then remove [ghostFirst, syncedBackEdited].
    store.allRecords =
      makePhoneContacts(from: syncedBackOriginal).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()
    await viewModel.saveContacts()
    #expect(viewModel.undoStack.count == 1)

    store.allRecords =
      [.phonelessContact(ghostFirst)]
      + makePhoneContacts(from: syncedBackEdited).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()
    #expect(viewModel.incompleteCardItems.count == 2)
    for item in viewModel.incompleteCardItems where !item.isChecked {
      viewModel.toggleIncompleteCardSelection(for: item.id)
    }

    await viewModel.removeSelectedIncompleteCards()
    #expect(viewModel.undoStack.count == 2)

    // Remap syncedBackEdited's active ID to a transient ID across undoStack to simulate a prior
    // recreation whose transient ID disappeared before the original synced back.
    let transientID = "transient-stale-id"
    backend.storedContactsByID = [ghostFirst.identifier: ghostFirst]
    backend.failingAddPhones = ["+1 415-555-0149"]

    // Attempt #1: ghostFirst already exists (pruned!), syncedBackEdited fails -> entry retained.
    await viewModel.undoLastAction()
    #expect(viewModel.undoStack.count == 2)
    #expect(viewModel.operationErrorMessage != nil)
    viewModel.operationErrorMessage = nil

    // Simulate transient ID remapping, then original card syncing back under syncedBackOriginal.identifier.
    let remapResult = SaveOperationResult(
      succeededCount: 0,
      failedCount: 1,
      recreatedIdentifierMap: [syncedBackOriginal.identifier: transientID]
    )
    store.simulatedUndoResult = remapResult
    store.customUndoHandler = nil
    await viewModel.undoLastAction()
    viewModel.operationErrorMessage = nil

    store.simulatedUndoResult = nil
    store.customUndoHandler = { operation in
      return ContactStoreService.executeUndoOperation(operation, in: backend)
    }
    backend.failingAddPhones = []
    backend.storedContactsByID[syncedBackOriginal.identifier] = syncedBackEdited

    // Attempt #2: syncedBackOriginal already exists under its original identifier -> pops
    // .recreateDeletedContacts AND remaps transientID -> syncedBackOriginal.identifier on undoStack[0]!
    await viewModel.undoLastAction()
    #expect(viewModel.operationErrorMessage == nil)
    #expect(viewModel.undoStack.count == 1)
    #expect(backend.addedContactCount == 0)

    // Attempt #3: older .restoreModifiedContacts entry restores syncedBackOriginal cleanly!
    await viewModel.undoLastAction()
    #expect(viewModel.operationErrorMessage == nil)
    #expect(viewModel.undoStack.isEmpty)
    #expect(
      backend.storedContactsByID[syncedBackOriginal.identifier]?.phoneNumbers.first?.value
        .stringValue == "+14155550149"
    )
  }

  @MainActor
  @Test
  func safeguardRestoredContactPointsSynchronizeDuplicateMergeCustomizationWithPreviewState()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )

    // 1. Multi-phone safeguard: [P1, P2, P3] where P2 and P3 are excluded, then P1 is deleted
    // externally -> safeguard restores P2 in both mergedPreview and group.customization, so
    // tapping P3 keeps BOTH P2 and P3 included and resets customization.isDefault to true.
    let phoneCardAMutable = CNMutableContact()
    phoneCardAMutable.givenName = "Liam"
    phoneCardAMutable.familyName = "Mercer"
    phoneCardAMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0161")
      ),
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0162")
      ),
    ]
    let phoneCardA = phoneCardAMutable.copy() as! CNContact

    let phoneCardBMutable = CNMutableContact()
    phoneCardBMutable.givenName = "Liam"
    phoneCardBMutable.familyName = "Mercer"
    phoneCardBMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0162")
      ),
      CNLabeledValue(
        label: CNLabelWork,
        value: CNPhoneNumber(stringValue: "+1 415-555-0163")
      ),
    ]
    let phoneCardB = phoneCardBMutable.copy() as! CNContact

    store.allRecords =
      makePhoneContacts(from: phoneCardA).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: phoneCardB).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    let initialPhoneGroup = try #require(viewModel.duplicateGroups.first)
    #expect(initialPhoneGroup.mergedPreview.phones.count == 3)
    let p2Initial = try #require(
      initialPhoneGroup.mergedPreview.phones.first(where: { item in
        return item.value == "+1 415-555-0162"
      })
    )
    let p3Initial = try #require(
      initialPhoneGroup.mergedPreview.phones.first(where: { item in
        return item.value == "+1 415-555-0163"
      })
    )

    var excludeP2AndP3 = DuplicateMergeCustomization()
    excludeP2AndP3.excludedPhoneKeys = [p2Initial.selectionKey, p3Initial.selectionKey]
    viewModel.updateDuplicateGroupCustomization(excludeP2AndP3, for: initialPhoneGroup.id)

    // Delete P1 externally on phoneCardA while keeping its CNContact.identifier intact so the
    // duplicate group ID remains stable across refresh.
    let phoneCardAAfterDeleteMutable = phoneCardA.mutableCopy() as! CNMutableContact
    phoneCardAAfterDeleteMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0162")
      )
    ]
    let phoneCardAAfterDelete = phoneCardAAfterDeleteMutable.copy() as! CNContact

    store.allRecords =
      makePhoneContacts(from: phoneCardAAfterDelete).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: phoneCardB).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    let refreshedPhoneGroup = try #require(viewModel.duplicateGroups.first)
    #expect(refreshedPhoneGroup.mergedPreview.phones.count == 2)
    let p2AfterRefresh = try #require(
      refreshedPhoneGroup.mergedPreview.phones.first(where: { item in
        return item.value == "+1 415-555-0162"
      })
    )
    let p3AfterRefresh = try #require(
      refreshedPhoneGroup.mergedPreview.phones.first(where: { item in
        return item.value == "+1 415-555-0163"
      })
    )
    #expect(p2AfterRefresh.isIncluded)
    #expect(!p3AfterRefresh.isIncluded)
    #expect(refreshedPhoneGroup.customization.excludedPhoneKeys == [p3AfterRefresh.selectionKey])

    // Tapping P3 in DuplicateGroupDetailSheet re-includes P3 while keeping P2 included!
    let toggledP3Customization = try #require(
      DuplicateGroupDetailSheet.customizationAfterTogglingPhone(
        p3AfterRefresh,
        in: refreshedPhoneGroup
      )
    )
    viewModel.updateDuplicateGroupCustomization(
      toggledP3Customization,
      for: refreshedPhoneGroup.id
    )

    let reIncludedPhoneGroup = try #require(viewModel.duplicateGroups.first)
    #expect(
      reIncludedPhoneGroup.mergedPreview.phones.allSatisfy { item in
        return item.isIncluded
      }
    )
    #expect(reIncludedPhoneGroup.mergeOperation.survivorMutableContact.phoneNumbers.count == 2)
    #expect(reIncludedPhoneGroup.customization.excludedPhoneKeys.isEmpty)
    #expect(reIncludedPhoneGroup.customization.isDefault)

    // 2. Multi-email 0-phone safeguard: [E1, E2, E3] where E2 and E3 are excluded, then E1 is
    // deleted externally -> safeguard restores E2 in group.customization, and tapping E3 keeps
    // both E2 and E3 included.
    let emailCardA = makeTestCNContact(
      givenName: "Clara",
      familyName: "Oswald",
      emails: [
        (label: CNLabelWork, value: "clara1@example.com"),
        (label: CNLabelHome, value: "clara2@example.com"),
      ]
    )
    let emailCardB = makeTestCNContact(
      givenName: "Clara",
      familyName: "Oswald",
      emails: [
        (label: CNLabelHome, value: "clara2@example.com"),
        (label: CNLabelOther, value: "clara3@example.com"),
      ]
    )

    store.allRecords = [
      .phonelessContact(emailCardA),
      .phonelessContact(emailCardB),
    ]
    await viewModel.getContacts()

    let initialEmailGroup = try #require(viewModel.duplicateGroups.first)
    var excludeE2AndE3 = DuplicateMergeCustomization()
    excludeE2AndE3.excludedEmailKeys = ["clara2@example.com", "clara3@example.com"]
    viewModel.updateDuplicateGroupCustomization(excludeE2AndE3, for: initialEmailGroup.id)

    let emailCardAAfterDeleteMutable = emailCardA.mutableCopy() as! CNMutableContact
    emailCardAAfterDeleteMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "clara2@example.com" as NSString)
    ]
    let emailCardAAfterDelete = emailCardAAfterDeleteMutable.copy() as! CNContact

    store.allRecords = [
      .phonelessContact(emailCardAAfterDelete),
      .phonelessContact(emailCardB),
    ]
    await viewModel.getContacts()

    let refreshedEmailGroup = try #require(viewModel.duplicateGroups.first)
    let e2AfterRefresh = try #require(
      refreshedEmailGroup.mergedPreview.emails.first(where: { item in
        return item.selectionKey == "clara2@example.com"
      })
    )
    let e3AfterRefresh = try #require(
      refreshedEmailGroup.mergedPreview.emails.first(where: { item in
        return item.selectionKey == "clara3@example.com"
      })
    )
    #expect(e2AfterRefresh.isIncluded)
    #expect(!e3AfterRefresh.isIncluded)
    #expect(refreshedEmailGroup.customization.excludedEmailKeys == ["clara3@example.com"])

    let toggledE3Customization = try #require(
      DuplicateGroupDetailSheet.customizationAfterTogglingEmail(
        e3AfterRefresh,
        in: refreshedEmailGroup
      )
    )
    viewModel.updateDuplicateGroupCustomization(
      toggledE3Customization,
      for: refreshedEmailGroup.id
    )

    let reIncludedEmailGroup = try #require(viewModel.duplicateGroups.first)
    #expect(
      reIncludedEmailGroup.mergedPreview.emails.allSatisfy { item in
        return item.isIncluded
      }
    )
    #expect(reIncludedEmailGroup.mergeOperation.survivorMutableContact.emailAddresses.count == 2)
    #expect(reIncludedEmailGroup.customization.isDefault)

    // 3. Cross-type phone + email safeguard & stale deleted exclusion pruning: excluding all
    // phones, emails, and a deleted address normalizes excludedPhoneKeys to [] when the sole phone
    // is safeguard-restored, so re-including the email keeps the phone checked too.
    let mixedA = makeTestCNContact(
      givenName: "Elena",
      familyName: "Rostova",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0171")],
      emails: [(label: CNLabelWork, value: "elena@example.com")]
    )
    let mixedB = makeTestCNContact(
      givenName: "Elena",
      familyName: "Rostova",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0171")]
    )
    let baseMixedGroup = try #require(
      DuplicateDetector.detectGroups(from: [mixedA, mixedB], defaultRegionCode: "US").first
    )
    let solePhoneKey = try #require(baseMixedGroup.mergedPreview.phones.first?.selectionKey)

    var overExcludedMixed = DuplicateMergeCustomization()
    overExcludedMixed.excludedPhoneKeys = [solePhoneKey, "deleted-phone-key"]
    overExcludedMixed.excludedEmailKeys = ["elena@example.com", "deleted-email@example.com"]
    overExcludedMixed.excludedAddressKeys = ["deleted-address-key"]

    let safeguardedMixed = ContactMerger.rebuildDuplicateGroup(
      baseMixedGroup,
      with: overExcludedMixed,
      defaultRegionCode: "US"
    )
    #expect(safeguardedMixed.mergedPreview.phones[0].isIncluded)
    #expect(!safeguardedMixed.mergedPreview.emails[0].isIncluded)
    #expect(safeguardedMixed.customization.excludedPhoneKeys.isEmpty)
    #expect(safeguardedMixed.customization.excludedEmailKeys == ["elena@example.com"])
    #expect(safeguardedMixed.customization.excludedAddressKeys.isEmpty)

    let reIncludeMixedEmail = try #require(
      DuplicateGroupDetailSheet.customizationAfterTogglingEmail(
        safeguardedMixed.mergedPreview.emails[0],
        in: safeguardedMixed
      )
    )
    let fullyIncludedMixed = ContactMerger.rebuildDuplicateGroup(
      safeguardedMixed,
      with: reIncludeMixedEmail,
      defaultRegionCode: "US"
    )
    #expect(fullyIncludedMixed.mergedPreview.phones[0].isIncluded)
    #expect(fullyIncludedMixed.mergedPreview.emails[0].isIncluded)
    #expect(fullyIncludedMixed.customization.isDefault)
  }

  @Test
  func nationalPrefixTransformRuleNeverFabricatesAreaCodesAcrossAllEngines() throws {
    // Build a PhoneNumberUtility whose raw JSON replaces `\d` with `[0-9]` so PhoneNumberKit's
    // backslash-doubling in `MetadataTerritory.init(from:)` cannot mask `nationalPrefixTransformRule`
    // area-code-lengthening rules at runtime, and test both utilities end-to-end.
    let transformActiveUtility = PhoneNumberUtility {
      guard
        let rawData = try PhoneNumberUtility.defaultMetadataCallback(),
        let jsonText = String(data: rawData, encoding: .utf8)
      else {
        return nil
      }

      let activePatternJSON = jsonText.replacingOccurrences(of: #"\\d"#, with: "[0-9]")
      return activePatternJSON.data(using: .utf8)
    }

    // Confirm transformActiveUtility genuinely triggers PhoneNumberKit's lengthening transformRule.
    let rawFabricatedMG = try #require(
      try? transformActiveUtility.parse("+261 212 3456", withRegion: "US", ignoreType: true)
    )
    #expect(rawFabricatedMG.adjustedNationalNumber() == "202123456")

    let rawFabricatedJE = try #require(
      try? transformActiveUtility.parse("+44 456789", withRegion: "US", ignoreType: true)
    )
    #expect(rawFabricatedJE.adjustedNationalNumber() == "1534456789")

    let rawFabricatedBM = try #require(
      try? transformActiveUtility.parse("+1 555-0199", withRegion: "BM", ignoreType: true)
    )
    #expect(rawFabricatedBM.adjustedNationalNumber() == "4415550199")

    let utilities = [Contact.sharedPhoneNumberUtility, transformActiveUtility]

    // 1. Explicit-`+` truncated / area-code-less inputs are rejected across all engines and
    // default regions (including island defaults like BM/JE/CX), eliminating engine divergence.
    let explicitPlusTruncatedCases:
      [(raw: String, regions: [String], fullCounterpart: String)] = [
        ("+261 212 3456", ["US", "MG"], "+261 20 21 234 56"),
        ("+378 886377", ["US", "SM", "IT"], "+378 0549 886377"),
        ("+672 81234", ["US", "AU", "NF"], "+672 3 81234"),
        ("+1 555-0199", ["US", "BM", "GU", "VI", "BB", "KY"], "+1 441-555-0199"),
        ("+44 456789", ["US", "GB", "JE", "GG", "IM"], "+44 1534 456789"),
        ("+61 9123 4567", ["US", "AU", "CX", "CC"], "+61 8 9123 4567"),
      ]

    for utility in utilities {
      for testCase in explicitPlusTruncatedCases {
        let card = makeTestCNContact(
          givenName: "Truncated",
          familyName: "International",
          phones: [
            (label: CNLabelPhoneNumberMain, value: testCase.raw),
            (label: CNLabelWork, value: testCase.fullCounterpart),
          ]
        )

        let defaultNilContact = Contact(
          deviceContact: card,
          devicePhoneNumber: card.phoneNumbers[0],
          defaultRegionCode: nil,
          phoneNumberUtility: utility
        )
        #expect(!defaultNilContact.hasValidPhoneNumber)
        #expect(
          CountryCodeResolver.compatibleOverrideRegionCodes(
            for: defaultNilContact,
            phoneNumberUtility: utility
          ).isEmpty
        )

        for region in testCase.regions {
          if let candidate = try? utility.parse(
            CountryCodeResolver.normalizeExtensionForParsing(
              testCase.raw,
              phoneNumberUtility: utility
            ),
            withRegion: region,
            ignoreType: true
          ) {
            #expect(
              !CountryCodeResolver.isValidExplicitPlusParse(
                candidate,
                forSanitized: testCase.raw,
                phoneNumberUtility: utility
              )
            )
          }

          let contact = Contact(
            deviceContact: card,
            devicePhoneNumber: card.phoneNumbers[0],
            defaultRegionCode: region,
            phoneNumberUtility: utility
          )
          #expect(!contact.hasValidPhoneNumber)
          #expect(
            CountryCodeResolver.makeOverrideCandidate(
              for: contact,
              regionCode: region,
              phoneNumberUtility: utility
            ) == nil
          )

          // CardPolishEngine must not collapse the truncated number into the full area-coded number.
          let polishItems = CardPolishEngine.detectItems(
            from: [card],
            defaultRegionCode: region,
            pinnedRegionCodes: testCase.regions,
            phoneNumberUtility: utility
          )
          for item in polishItems {
            #expect(item.updatedMutableContact.phoneNumbers.count == 2)
          }

          // DuplicateDetector must not canonicalize the truncated number into the full E.164 card.
          let cardTruncatedOnly = makeTestCNContact(
            givenName: "Alice",
            familyName: "Island",
            phones: [(label: CNLabelPhoneNumberMain, value: testCase.raw)]
          )
          let cardFullOnly = makeTestCNContact(
            givenName: "Bob",
            familyName: "Island",
            phones: [(label: CNLabelPhoneNumberMain, value: testCase.fullCounterpart)]
          )
          let groups = DuplicateDetector.detectGroups(
            from: [cardTruncatedOnly, cardFullOnly],
            defaultRegionCode: region,
            pinnedRegionCodes: testCase.regions,
            phoneNumberUtility: utility
          )
          #expect(groups.isEmpty)

          // InvalidNumberAnalyzer must not fabricate an area code on annotated invalid repairs.
          let annotatedCard = makeTestCNContact(
            givenName: "Annotated",
            familyName: "Truncated",
            phones: [(label: CNLabelWork, value: "Work: \(testCase.raw)")]
          )
          let annotatedContact = Contact(
            deviceContact: annotatedCard,
            devicePhoneNumber: annotatedCard.phoneNumbers[0],
            defaultRegionCode: region,
            phoneNumberUtility: utility
          )
          let analyzed = InvalidNumberAnalyzer.analyzeSingle(
            contact: annotatedContact,
            defaultRegionCode: region,
            pinnedRegionCodes: testCase.regions,
            countryProfile: .empty,
            phoneNumberUtility: utility
          )
          #expect(analyzed.proposedPreview == nil)
        }

        // ContactStoreService same-card duplicate collapse must keep both entries distinct.
        let collapsed = ContactStoreService.collapseTouchedExplicitPlusDuplicates(
          in: card.phoneNumbers,
          touchedIndices: [0, 1],
          phoneNumberUtility: utility
        )
        #expect(collapsed.count == 2)
      }

      // 2. IDD-prefixed ("00", "011") and embedded-CC area-code-less international inputs are
      // rejected for their truncated target calling codes without fabricating area codes.
      struct TruncatedInternationalCase {
        let raw: String
        let defaultRegions: [String]
        let targetOverrideRegions: [String]
        let forbiddenCallingCode: UInt64
        let expectsNilResolve: Bool
      }

      let iddAndEmbeddedCases: [TruncatedInternationalCase] = [
        TruncatedInternationalCase(
          raw: "00 261 212 3456",
          defaultRegions: ["GB", "MG", "US"],
          targetOverrideRegions: ["MG"],
          forbiddenCallingCode: 261,
          expectsNilResolve: true
        ),
        TruncatedInternationalCase(
          raw: "00 378 886377",
          defaultRegions: ["GB", "SM", "IT"],
          targetOverrideRegions: ["SM"],
          forbiddenCallingCode: 378,
          expectsNilResolve: true
        ),
        TruncatedInternationalCase(
          raw: "00 672 81234",
          defaultRegions: ["GB", "AU", "NF"],
          targetOverrideRegions: ["NF"],
          forbiddenCallingCode: 672,
          expectsNilResolve: true
        ),
        TruncatedInternationalCase(
          raw: "00 44 456789",
          defaultRegions: ["GB", "JE", "GG", "IM", "US"],
          targetOverrideRegions: ["GB", "JE", "GG", "IM"],
          forbiddenCallingCode: 44,
          expectsNilResolve: true
        ),
        TruncatedInternationalCase(
          raw: "011 1 555-0199",
          defaultRegions: ["US", "CA", "BM", "GU"],
          targetOverrideRegions: ["US", "CA", "BM", "GU", "VI"],
          forbiddenCallingCode: 1,
          expectsNilResolve: false
        ),
        TruncatedInternationalCase(
          raw: "011 44 456789",
          defaultRegions: ["US", "CA"],
          targetOverrideRegions: ["JE", "GG", "IM"],
          forbiddenCallingCode: 44,
          expectsNilResolve: false
        ),
        TruncatedInternationalCase(
          raw: "261 212 3456",
          defaultRegions: ["MG"],
          targetOverrideRegions: ["MG"],
          forbiddenCallingCode: 261,
          expectsNilResolve: false
        ),
        TruncatedInternationalCase(
          raw: "378 886377",
          defaultRegions: ["SM"],
          targetOverrideRegions: ["SM"],
          forbiddenCallingCode: 378,
          expectsNilResolve: true
        ),
        TruncatedInternationalCase(
          raw: "61 9123 4567",
          defaultRegions: ["CX", "CC", "AU"],
          targetOverrideRegions: ["CX", "CC", "AU"],
          forbiddenCallingCode: 61,
          expectsNilResolve: false
        ),
      ]

      for iddCase in iddAndEmbeddedCases {
        let card = makeTestCNContact(
          givenName: "Dialed",
          familyName: "Truncated",
          phones: [(label: CNLabelPhoneNumberMain, value: iddCase.raw)]
        )
        for region in iddCase.defaultRegions {
          let contact = Contact(
            deviceContact: card,
            devicePhoneNumber: card.phoneNumbers[0],
            defaultRegionCode: region,
            phoneNumberUtility: utility
          )
          #expect(!contact.hasValidPhoneNumber)
          let resolution = CountryCodeResolver.resolve(
            for: contact,
            defaultRegionCode: region,
            pinnedRegionCodes: iddCase.targetOverrideRegions,
            phoneNumberUtility: utility
          )
          if iddCase.expectsNilResolve {
            #expect(resolution == nil)
          } else if let resolution {
            #expect(resolution.confidence == .needsReview)
            #expect(
              !resolution.candidates.contains { candidate in
                return candidate.callingCode == iddCase.forbiddenCallingCode
              }
            )
          }

          for overrideRegion in iddCase.targetOverrideRegions {
            #expect(
              CountryCodeResolver.makeOverrideCandidate(
                for: contact,
                regionCode: overrideRegion,
                phoneNumberUtility: utility
              ) == nil
            )
          }
        }
      }

      // 3. Bare non-`+` / non-IDD area-code-less numbers never fabricate island/capital area codes
      // across BM/GU/VI/BB/KY/JE/GG/IM/MG/SM/NF/CX/CC.
      let bareLocalCases:
        [(raw: String, islandRegions: [String], fullCounterpart: String)] = [
          ("555-0199", ["BM", "GU", "VI", "BB", "KY"], "+1 441-555-0199"),
          ("456789", ["GB", "JE", "GG", "IM"], "+44 1534 456789"),
          ("212 3456", ["MG"], "+261 20 21 234 56"),
          ("886377", ["SM"], "+378 0549 886377"),
          ("81234", ["NF"], "+672 3 81234"),
          ("9123 4567", ["CX", "CC"], "+61 8 9123 4567"),
        ]

      for bareCase in bareLocalCases {
        let card = makeTestCNContact(
          givenName: "Local",
          familyName: "Number",
          phones: [
            (label: CNLabelPhoneNumberMain, value: bareCase.raw),
            (label: CNLabelWork, value: bareCase.fullCounterpart),
          ]
        )
        for region in bareCase.islandRegions {
          let contact = Contact(
            deviceContact: card,
            devicePhoneNumber: card.phoneNumbers[0],
            defaultRegionCode: region,
            phoneNumberUtility: utility
          )
          #expect(!contact.hasValidPhoneNumber)
          #expect(
            CountryCodeResolver.resolve(
              for: contact,
              defaultRegionCode: region,
              pinnedRegionCodes: bareCase.islandRegions,
              phoneNumberUtility: utility
            ) == nil
          )
          #expect(
            CountryCodeResolver.makeOverrideCandidate(
              for: contact,
              regionCode: region,
              phoneNumberUtility: utility
            ) == nil
          )

          let polishItems = CardPolishEngine.detectItems(
            from: [card],
            defaultRegionCode: region,
            pinnedRegionCodes: bareCase.islandRegions,
            phoneNumberUtility: utility
          )
          for item in polishItems {
            #expect(item.updatedMutableContact.phoneNumbers.count == 2)
          }

          let annotatedCard = makeTestCNContact(
            givenName: "Local",
            familyName: "Annotated",
            phones: [(label: CNLabelHome, value: "Home: \(bareCase.raw)")]
          )
          let annotatedContact = Contact(
            deviceContact: annotatedCard,
            devicePhoneNumber: annotatedCard.phoneNumbers[0],
            defaultRegionCode: region,
            phoneNumberUtility: utility
          )
          let analyzed = InvalidNumberAnalyzer.analyzeSingle(
            contact: annotatedContact,
            defaultRegionCode: region,
            pinnedRegionCodes: bareCase.islandRegions,
            countryProfile: .empty,
            phoneNumberUtility: utility
          )
          #expect(analyzed.proposedPreview == nil)
        }
      }

      // 4. Complete area-coded numbers in those territories and legitimate non-lengthening
      // trunk/carrier-prefix normalizations (e.g., AR 011 15 -> +54 9 11, BY 8 029 -> +375 29)
      // continue to parse and resolve cleanly.
      let validFullCases: [(raw: String, region: String, expectedE164: String)] = [
        ("+261 20 21 234 56", "MG", "+261202123456"),
        ("+378 0549 886377", "SM", "+3780549886377"),
        ("+672 3 81234", "NF", "+672381234"),
        ("+1 441-555-0199", "BM", "+14415550199"),
        ("+44 1534 456789", "JE", "+441534456789"),
        ("+61 8 9164 1234", "CX", "+61891641234"),
        ("+54 011 15-2345-6789", "AR", "+5491123456789"),
      ]

      for validCase in validFullCases {
        let card = makeTestCNContact(
          givenName: "Valid",
          familyName: "Complete",
          phones: [(label: CNLabelPhoneNumberMobile, value: validCase.raw)]
        )
        let contact = Contact(
          deviceContact: card,
          devicePhoneNumber: card.phoneNumbers[0],
          defaultRegionCode: validCase.region,
          phoneNumberUtility: utility
        )
        #expect(contact.hasValidPhoneNumber)
        #expect(
          utility.format(contact.parsedPhoneNumber, toType: .e164) == validCase.expectedE164
        )
      }

      let arDomesticCard = makeTestCNContact(
        givenName: "Mateo",
        familyName: "Gomez",
        phones: [(label: CNLabelPhoneNumberMobile, value: "011 15-2345-6789")]
      )
      let arDomesticContact = Contact(
        deviceContact: arDomesticCard,
        devicePhoneNumber: arDomesticCard.phoneNumbers[0],
        defaultRegionCode: "AR",
        phoneNumberUtility: utility
      )
      #expect(arDomesticContact.hasValidPhoneNumber)
      let arResolution = try #require(
        CountryCodeResolver.resolve(
          for: arDomesticContact,
          defaultRegionCode: "AR",
          phoneNumberUtility: utility
        )
      )
      #expect(arResolution.selectedCandidate.e164 == "+5491123456789")
    }

    // Also verify BR carrier-selection normalization under transformActiveUtility.
    let brCard = makeTestCNContact(
      givenName: "Lucas",
      familyName: "Silva",
      phones: [(label: CNLabelPhoneNumberMobile, value: "021 31 98765-4321")]
    )
    let brContact = Contact(
      deviceContact: brCard,
      devicePhoneNumber: brCard.phoneNumbers[0],
      defaultRegionCode: "BR",
      phoneNumberUtility: transformActiveUtility
    )
    #expect(brContact.hasValidPhoneNumber)
    let brResolution = try #require(
      CountryCodeResolver.resolve(
        for: brContact,
        defaultRegionCode: "BR",
        phoneNumberUtility: transformActiveUtility
      )
    )
    #expect(brResolution.selectedCandidate.e164 == "+5531987654321")
  }

  @Test
  func localOnlyMissingAreaCodeGuardIgnoresSameCountryAndNonMatchingHintsWhileHonoringValidForeignHints()
    throws
  {
    let utility = Contact.sharedPhoneNumberUtility

    func attachPostalAddress(
      to card: CNContact,
      label: String?,
      address: CNMutablePostalAddress
    ) -> CNContact {
      let mutable = card.mutableCopy() as! CNMutableContact
      mutable.postalAddresses = [
        CNLabeledValue(label: label, value: address.copy() as! CNPostalAddress)
      ]
      return mutable.copy() as! CNContact
    }

    // 1. Direct unit checks on isLocalOnlyLengthMissingAreaCode: same-country hints ("US" on "US",
    // "AU" on "AU") and non-matching foreign hints ("FR", "JP" on 7-digit US; "GB" on 8-digit AU)
    // never disable the missing-area-code guard.
    #expect(
      CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
        digitCount: 7,
        hasLeadingZero: false,
        defaultRegionCode: "US",
        contactHints: ["US"],
        phoneNumberUtility: utility
      )
    )
    #expect(
      CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
        digitCount: 7,
        hasLeadingZero: false,
        defaultRegionCode: "US",
        contactHints: ["US", "FR", "JP"],
        matchingCandidateRegions: ["DE"],
        phoneNumberUtility: utility
      )
    )
    #expect(
      CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
        digitCount: 8,
        hasLeadingZero: false,
        defaultRegionCode: "AU",
        contactHints: ["AU", "GB"],
        matchingCandidateRegions: ["SG"],
        phoneNumberUtility: utility
      )
    )
    #expect(
      !CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
        digitCount: 7,
        hasLeadingZero: false,
        defaultRegionCode: "US",
        contactHints: ["US", "IS"],
        matchingCandidateRegions: ["IS", "DE"],
        phoneNumberUtility: utility
      )
    )
    #expect(
      !CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
        digitCount: 8,
        hasLeadingZero: false,
        defaultRegionCode: "AU",
        contactHints: ["AU", "SG"],
        matchingCandidateRegions: ["SG"],
        phoneNumberUtility: utility
      )
    )

    // 2. US card with "USA" postal address, "+1" sibling phone, or non-matching ".fr" email and a
    // 7-digit local landline ("522-8243") returns nil from resolve (and is not hijacked by active
    // Germany DE +49 across Country Codes, Card Polish, Duplicates, or Invalid Repair).
    let usAddress = CNMutablePostalAddress()
    usAddress.street = "123 Market St"
    usAddress.city = "San Francisco"
    usAddress.state = "CA"
    usAddress.country = "USA"
    usAddress.isoCountryCode = "US"

    let usLocalCard = attachPostalAddress(
      to: makeTestCNContact(
        givenName: "Robert",
        familyName: "Miller",
        phones: [
          (label: CNLabelHome, value: "522-8243"),
          (label: CNLabelPhoneNumberMobile, value: "+1 415-555-0100"),
        ],
        emails: [(label: CNLabelWork, value: "robert@atelier.fr")]
      ),
      label: CNLabelHome,
      address: usAddress
    )
    let deReferenceCard = makeTestCNContact(
      givenName: "Hans",
      familyName: "Weber",
      phones: [(label: CNLabelWork, value: "+49 5228 243")]
    )
    let usLocalContact = Contact(
      deviceContact: usLocalCard,
      devicePhoneNumber: usLocalCard.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let usSiblingContact = Contact(
      deviceContact: usLocalCard,
      devicePhoneNumber: usLocalCard.phoneNumbers[1],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let deRefContact = Contact(
      deviceContact: deReferenceCard,
      devicePhoneNumber: deReferenceCard.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let usProfile = AddressBookCountryProfile.build(
      from: [usLocalContact, usSiblingContact, deRefContact],
      phoneNumberUtility: utility
    )

    #expect(
      CountryCodeResolver.resolve(
        for: usLocalContact,
        defaultRegionCode: "US",
        pinnedRegionCodes: ["DE"],
        profile: usProfile,
        phoneNumberUtility: utility
      ) == nil
    )

    // DuplicateDetector must not match the US-addressed "522-8243" card to a German "+49 5228 243" card.
    let falseGermanGroups = DuplicateDetector.detectGroups(
      from: [usLocalCard, deReferenceCard],
      defaultRegionCode: "US",
      pinnedRegionCodes: ["DE"],
      countryProfile: usProfile,
      phoneNumberUtility: utility
    )
    #expect(falseGermanGroups.isEmpty)

    // InvalidNumberAnalyzer must not repair "Home: 522-8243" on a USA-addressed card into "+49 5228 243".
    let usAnnotatedCard = attachPostalAddress(
      to: makeTestCNContact(
        givenName: "Robert",
        familyName: "Miller",
        phones: [(label: CNLabelHome, value: "Home: 522-8243")]
      ),
      label: CNLabelHome,
      address: usAddress
    )
    let usAnnotatedContact = Contact(
      deviceContact: usAnnotatedCard,
      devicePhoneNumber: usAnnotatedCard.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let usAnalyzed = InvalidNumberAnalyzer.analyzeSingle(
      contact: usAnnotatedContact,
      defaultRegionCode: "US",
      pinnedRegionCodes: ["DE"],
      countryProfile: usProfile,
      phoneNumberUtility: utility
    )
    #expect(usAnalyzed.proposedPreview == nil)

    // 3. AU-addressed Sydney card with 8-digit "9123 4567" (and ".uk" non-matching email) never
    // auto-selects unhinted Singapore SG +65 at .high confidence, never upgrades or collapses in
    // Card Polish, and preserves both numbers when merged by email in Duplicates!
    let auAddress = CNMutablePostalAddress()
    auAddress.street = "200 George St"
    auAddress.city = "Sydney"
    auAddress.state = "NSW"
    auAddress.country = "Australia"
    auAddress.isoCountryCode = "AU"

    let sydneyCard = attachPostalAddress(
      to: makeTestCNContact(
        givenName: "Claire",
        familyName: "Bennett",
        phones: [(label: CNLabelOther, value: "9123 4567")],
        emails: [(label: CNLabelWork, value: "claire@firm.co.uk")]
      ),
      label: CNLabelWork,
      address: auAddress
    )
    let sgCounterpart = makeTestCNContact(
      givenName: "Claire",
      familyName: "Bennett",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+65 9123 4567")],
      emails: [(label: CNLabelWork, value: "claire@firm.co.uk")]
    )
    let sydneyContact = Contact(
      deviceContact: sydneyCard,
      devicePhoneNumber: sydneyCard.phoneNumbers[0],
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    let sgCounterpartContact = Contact(
      deviceContact: sgCounterpart,
      devicePhoneNumber: sgCounterpart.phoneNumbers[0],
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    let auProfile = AddressBookCountryProfile.build(
      from: [sydneyContact, sgCounterpartContact],
      phoneNumberUtility: utility
    )

    let sydneyResolution = try #require(
      CountryCodeResolver.resolve(
        for: sydneyContact,
        defaultRegionCode: "AU",
        pinnedRegionCodes: ["SG"],
        profile: auProfile,
        phoneNumberUtility: utility
      )
    )
    #expect(sydneyResolution.confidence == .needsReview)

    // Card Polish must not upgrade "other" -> "mobile" on the AU-addressed 8-digit landline.
    let sydneyPolishItems = CardPolishEngine.detectItems(
      from: [sydneyCard],
      defaultRegionCode: "AU",
      pinnedRegionCodes: ["SG"],
      countryProfile: auProfile,
      phoneNumberUtility: utility
    )
    #expect(sydneyPolishItems.isEmpty)

    // Duplicate merge by shared email must preserve both "9123 4567" and "+65 9123 4567".
    let sydneyMergeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sydneyCard, sgCounterpart],
        defaultRegionCode: "AU",
        pinnedRegionCodes: ["SG"],
        countryProfile: auProfile,
        phoneNumberUtility: utility
      ).first
    )
    #expect(sydneyMergeGroup.mergeOperation.survivorMutableContact.phoneNumbers.count == 2)

    // 4. Legitimate foreign card-hinted local-length numbers (Iceland "IS" and Panama "PA" 7-digit
    // under "US" default; Singapore "SG" 8-digit under "AU" default) resolve at .high confidence,
    // while unhinted third countries (e.g. heavily represented Germany "DE" or Singapore "SG")
    // cannot piggyback onto foreign-hinted cards at .high confidence.
    let isAddress = CNMutablePostalAddress()
    isAddress.city = "Reykjavík"
    isAddress.country = "Iceland"
    isAddress.isoCountryCode = "IS"

    let icelandCard = attachPostalAddress(
      to: makeTestCNContact(
        givenName: "Jón",
        familyName: "Sigurdsson",
        organizationName: "Nordic Corp",
        phones: [
          (label: CNLabelHome, value: "551 2345"),
          (label: CNLabelPhoneNumberMobile, value: "+1 415-555-0199"),
        ]
      ),
      label: CNLabelHome,
      address: isAddress
    )
    let deAffinityA = makeTestCNContact(
      givenName: "Karl",
      familyName: "Sigurdsson",
      organizationName: "Nordic Corp",
      phones: [(label: CNLabelHome, value: "+49 551 2340")]
    )
    let deAffinityB = makeTestCNContact(
      givenName: "anna",
      familyName: "Sigurdsson",
      organizationName: "Nordic Corp",
      phones: [(label: CNLabelHome, value: "+49 551 2341")]
    )
    let icelandPhoneContact = Contact(
      deviceContact: icelandCard,
      devicePhoneNumber: icelandCard.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let icelandUSSibling = Contact(
      deviceContact: icelandCard,
      devicePhoneNumber: icelandCard.phoneNumbers[1],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let deContactA = Contact(
      deviceContact: deAffinityA,
      devicePhoneNumber: deAffinityA.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let deContactB = Contact(
      deviceContact: deAffinityB,
      devicePhoneNumber: deAffinityB.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let heavyDEProfile = AddressBookCountryProfile.build(
      from: [icelandPhoneContact, icelandUSSibling, deContactA, deContactB],
      phoneNumberUtility: utility
    )

    let icelandResolution = try #require(
      CountryCodeResolver.resolve(
        for: icelandPhoneContact,
        defaultRegionCode: "US",
        pinnedRegionCodes: ["DE"],
        profile: heavyDEProfile,
        phoneNumberUtility: utility
      )
    )
    #expect(icelandResolution.selectedCandidate.regionCode == "IS")
    #expect(icelandResolution.selectedCandidate.e164 == "+3545512345")
    #expect(icelandResolution.confidence == .high)
    #expect(
      !icelandResolution.candidates.contains { candidate in
        return candidate.regionCode == "DE"
      }
    )

    // Panama ".pa" email hint on a 7-digit number under "US" default also resolves cleanly to PA,
    // never letting unhinted high-affinity DE piggyback.
    let panamaCard = makeTestCNContact(
      givenName: "Carlos",
      familyName: "Sigurdsson",
      organizationName: "Nordic Corp",
      phones: [(label: CNLabelWork, value: "264 1234")],
      emails: [(label: CNLabelWork, value: "carlos@banco.pa")]
    )
    let panamaContact = Contact(
      deviceContact: panamaCard,
      devicePhoneNumber: panamaCard.phoneNumbers[0],
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    let panamaResolution = try #require(
      CountryCodeResolver.resolve(
        for: panamaContact,
        defaultRegionCode: "US",
        pinnedRegionCodes: ["DE"],
        profile: heavyDEProfile,
        phoneNumberUtility: utility
      )
    )
    #expect(panamaResolution.selectedCandidate.regionCode == "PA")
    #expect(panamaResolution.selectedCandidate.e164 == "+5072641234")
    #expect(panamaResolution.confidence == .high)

    // Singapore "SG" postal hint on an 8-digit number under "AU" default resolves to SG at .high.
    let sgAddress = CNMutablePostalAddress()
    sgAddress.city = "Singapore"
    sgAddress.country = "Singapore"
    sgAddress.isoCountryCode = "SG"

    let sgHintedCard = attachPostalAddress(
      to: makeTestCNContact(
        givenName: "Mei",
        familyName: "Tan",
        phones: [(label: CNLabelPhoneNumberMobile, value: "9123 4567")]
      ),
      label: CNLabelWork,
      address: sgAddress
    )
    let sgHintedContact = Contact(
      deviceContact: sgHintedCard,
      devicePhoneNumber: sgHintedCard.phoneNumbers[0],
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    let sgHintedProfile = AddressBookCountryProfile.build(
      from: [sgHintedContact],
      phoneNumberUtility: utility
    )
    let sgHintedResolution = try #require(
      CountryCodeResolver.resolve(
        for: sgHintedContact,
        defaultRegionCode: "AU",
        profile: sgHintedProfile,
        phoneNumberUtility: utility
      )
    )
    #expect(sgHintedResolution.selectedCandidate.regionCode == "SG")
    #expect(sgHintedResolution.selectedCandidate.e164 == "+6591234567")
    #expect(sgHintedResolution.confidence == .high)

    // Unhinted high-affinity SG mobile cannot piggyback at .high confidence onto a ".no"-hinted
    // 8-digit number under "AU" default.
    let noHintedCard = makeTestCNContact(
      givenName: "Lars",
      familyName: "Olsen",
      organizationName: "Marina Tech",
      phones: [(label: CNLabelPhoneNumberMobile, value: "9123 4567")],
      emails: [(label: CNLabelWork, value: "lars@firma.no")]
    )
    let sgAffinity1 = makeTestCNContact(
      givenName: "Wei",
      familyName: "Olsen",
      organizationName: "Marina Tech",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+65 9123 0001")]
    )
    let sgAffinity2 = makeTestCNContact(
      givenName: "Jun",
      familyName: "Olsen",
      organizationName: "Marina Tech",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+65 9123 0002")]
    )
    let noHintedContact = Contact(
      deviceContact: noHintedCard,
      devicePhoneNumber: noHintedCard.phoneNumbers[0],
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    let sgAffContact1 = Contact(
      deviceContact: sgAffinity1,
      devicePhoneNumber: sgAffinity1.phoneNumbers[0],
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    let sgAffContact2 = Contact(
      deviceContact: sgAffinity2,
      devicePhoneNumber: sgAffinity2.phoneNumbers[0],
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    let heavySGProfile = AddressBookCountryProfile.build(
      from: [noHintedContact, sgAffContact1, sgAffContact2],
      phoneNumberUtility: utility
    )
    let noVsSGResolution = try #require(
      CountryCodeResolver.resolve(
        for: noHintedContact,
        defaultRegionCode: "AU",
        pinnedRegionCodes: ["SG"],
        profile: heavySGProfile,
        phoneNumberUtility: utility
      )
    )
    if noVsSGResolution.selectedCandidate.regionCode != "NO" {
      #expect(noVsSGResolution.confidence == .needsReview)
    }
  }

  @Test
  func postalAddressMergeDeduplicatesIdenticalPartialsAndRejectsSubAdministrativeAreaConflicts()
    throws
  {
    func makeAddressCard(
      givenName: String = "Jordan",
      familyName: String = "Taylor",
      phone: String = "+1 415-555-0188",
      label: String? = CNLabelHome,
      configure: (CNMutablePostalAddress) -> Void
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.phoneNumbers = [
        CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))
      ]
      let address = CNMutablePostalAddress()
      configure(address)
      mutable.postalAddresses = [
        CNLabeledValue(label: label, value: address.copy() as! CNPostalAddress)
      ]
      return mutable.copy() as! CNContact
    }

    // 1. Conflicting subAdministrativeArea values ("Santa Clara" vs "San Mateo") never merge and
    // drop the absorbed card's subAdministrativeArea—across street-bearing, city+state, and
    // country-level addresses—and remain independently toggleable in MergedContactPreview.
    let santaClaraStreet = makeAddressCard(label: CNLabelHome) { addr in
      addr.street = "100 El Camino Real"
      addr.subAdministrativeArea = "Santa Clara County"
      addr.state = "CA"
      addr.country = "USA"
      addr.isoCountryCode = "US"
    }
    let sanMateoStreet = makeAddressCard(label: CNLabelWork) { addr in
      addr.street = "100 El Camino Real"
      addr.subAdministrativeArea = "San Mateo County"
      addr.state = "CA"
      addr.country = "USA"
      addr.isoCountryCode = "US"
    }
    let countyConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [santaClaraStreet, sanMateoStreet],
        defaultRegionCode: "US"
      ).first
    )
    let countyMergedAddresses = countyConflictGroup.mergeOperation.survivorMutableContact
      .postalAddresses
    #expect(countyMergedAddresses.count == 2)
    let subAdmins = Set(countyMergedAddresses.map { $0.value.subAdministrativeArea })
    #expect(subAdmins == ["Santa Clara County", "San Mateo County"])
    let countyPreviewKeys = countyConflictGroup.mergedPreview.addresses.map(\.selectionKey)
    #expect(Set(countyPreviewKeys).count == 2)

    // Toggling one county address off leaves the other county address included.
    var excludeFirstCounty = countyConflictGroup.synchronizedCustomization()
    excludeFirstCounty.excludedAddressKeys = [countyPreviewKeys[0]]
    let toggledCountyGroup = ContactMerger.rebuildDuplicateGroup(
      countyConflictGroup,
      with: excludeFirstCounty,
      defaultRegionCode: "US"
    )
    #expect(!toggledCountyGroup.mergedPreview.addresses[0].isIncluded)
    #expect(toggledCountyGroup.mergedPreview.addresses[1].isIncluded)
    #expect(toggledCountyGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 1)

    // Streetless city+state with conflicting subAdministrativeArea also stays separate.
    let countyCityA = makeAddressCard { addr in
      addr.city = "Palo Alto"
      addr.subAdministrativeArea = "Santa Clara"
      addr.state = "CA"
    }
    let countyCityB = makeAddressCard { addr in
      addr.city = "Palo Alto"
      addr.subAdministrativeArea = "San Mateo"
      addr.state = "CA"
    }
    let streetlessCountyGroup = try #require(
      DuplicateDetector.detectGroups(from: [countyCityA, countyCityB], defaultRegionCode: "US")
        .first
    )
    #expect(
      streetlessCountyGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 2
    )

    // 2. Identical partial postal addresses without street and country (city-only, ZIP-only,
    // state-only, subLocality-only, subAdministrativeArea-only, and city+state) deduplicate into a
    // single merged address (preserving richer labels) with unique selectionKeys.
    let identicalPartialConfigurators: [(CNMutablePostalAddress) -> Void] = [
      { addr in
        addr.city = "San Francisco"
      },
      { addr in
        addr.postalCode = "94107"
      },
      { addr in
        addr.state = "CA"
      },
      { addr in
        addr.subLocality = "SoMa"
      },
      { addr in
        addr.subAdministrativeArea = "Santa Clara County"
      },
      { addr in
        addr.city = "San Francisco"
        addr.state = "CA"
      },
    ]

    for configure in identicalPartialConfigurators {
      let cardA = makeAddressCard(label: nil, configure: configure)
      let cardB = makeAddressCard(label: CNLabelWork, configure: configure)
      let group = try #require(
        DuplicateDetector.detectGroups(from: [cardA, cardB], defaultRegionCode: "US").first
      )
      #expect(group.mergeOperation.survivorMutableContact.postalAddresses.count == 1)
      #expect(group.mergeOperation.survivorMutableContact.postalAddresses[0].label == CNLabelWork)
      #expect(group.mergedPreview.addresses.count == 1)
    }

    // 3. Genuinely distinct partial addresses and uncorroborated single-field partials vs
    // street-bearing addresses remain separate with distinct selectionKeys.
    let distinctCityA = makeAddressCard { addr in
      addr.city = "San Francisco"
    }
    let distinctCityB = makeAddressCard { addr in
      addr.city = "Oakland"
    }
    let distinctCitiesGroup = try #require(
      DuplicateDetector.detectGroups(from: [distinctCityA, distinctCityB], defaultRegionCode: "US")
        .first
    )
    #expect(distinctCitiesGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 2)
    #expect(Set(distinctCitiesGroup.mergedPreview.addresses.map(\.selectionKey)).count == 2)

    let cityOnlyCard = makeAddressCard(label: CNLabelWork) { addr in
      addr.city = "San Francisco"
    }
    let streetAndCityCard = makeAddressCard(label: CNLabelHome) { addr in
      addr.street = "500 Howard St"
      addr.city = "San Francisco"
      addr.state = "CA"
      addr.postalCode = "94105"
    }
    let cityVsStreetGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [cityOnlyCard, streetAndCityCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(cityVsStreetGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 2)
    #expect(Set(cityVsStreetGroup.mergedPreview.addresses.map(\.selectionKey)).count == 2)
  }

  @Test
  @MainActor
  func staleDuplicateWinnerOverridesClearAcrossExternalEditsAndSynchronizePreviewCheckmarks()
    async throws
  {
    func makeEditableCard(
      identifierCard: CNContact? = nil,
      givenName: String,
      familyName: String,
      organizationName: String = "",
      nickname: String = "",
      phone: String = "+1 415-555-0192",
      email: String? = nil,
      photoBytes: [UInt8]? = nil
    ) -> CNContact {
      let mutable: CNMutableContact
      if let identifierCard {
        mutable = identifierCard.mutableCopy() as! CNMutableContact
      } else {
        mutable = CNMutableContact()
      }

      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.organizationName = organizationName
      mutable.nickname = nickname
      mutable.phoneNumbers = [
        CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))
      ]
      if let email {
        mutable.emailAddresses = [
          CNLabeledValue(label: CNLabelWork, value: email as NSString)
        ]
      } else {
        mutable.emailAddresses = []
      }

      if let photoBytes {
        mutable.imageData = Data(photoBytes)
      } else {
        mutable.imageData = nil
      }

      return mutable.copy() as! CNContact
    }

    // 1. 3-card duplicate group: pick Card 3 for Winning Photo & Winning Name, then simulate an
    // external iOS Contacts edit removing Card 3's photo and clearing Card 3's name/org/nickname
    // while Cards 1 & 2 still have 2 photos and 2 distinct names. Both overrides clear to nil,
    // checkmarks return to Automatic, and no phantom "Customized" / "Reset" state remains.
    let card1 = makeEditableCard(
      givenName: "Robert",
      familyName: "Mercer",
      email: "robert@mercer.io",
      photoBytes: [0x01, 0x02]
    )
    let card2 = makeEditableCard(
      givenName: "Rob",
      familyName: "Mercer",
      photoBytes: [0x03, 0x04]
    )
    let card3 = makeEditableCard(
      givenName: "Bobby",
      familyName: "Mercer",
      nickname: "Bob",
      photoBytes: [0x05, 0x06]
    )

    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()
    store.allRecords =
      makePhoneContacts(from: card1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: card2).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: card3).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    let initialGroup = try #require(viewModel.duplicateGroups.first)
    var custom = DuplicateMergeCustomization()
    custom.preferredNameSourceID = card3.identifier
    custom.preferredPhotoSourceID = card3.identifier
    viewModel.updateDuplicateGroupCustomization(custom, for: initialGroup.id)

    let customizedGroup = try #require(viewModel.duplicateGroups.first)
    #expect(!customizedGroup.customization.isDefault)
    #expect(customizedGroup.customization.preferredNameSourceID == card3.identifier)
    #expect(customizedGroup.customization.preferredPhotoSourceID == card3.identifier)
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
        from: customizedGroup.sourceSummaries,
        preferredNameSourceID: customizedGroup.customization.preferredNameSourceID
      ) == card3.identifier
    )
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredPhotoCardID(
        from: customizedGroup.sourceSummaries,
        preferredPhotoSourceID: customizedGroup.customization.preferredPhotoSourceID
      ) == card3.identifier
    )

    // External edit clears Card 3's photo, person name, org name, and nickname.
    let editedCard3 = makeEditableCard(
      identifierCard: card3,
      givenName: "",
      familyName: "",
      organizationName: "",
      nickname: "",
      photoBytes: nil
    )
    store.allRecords =
      makePhoneContacts(from: card1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: card2).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: editedCard3).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    let refreshedGroup = try #require(viewModel.duplicateGroups.first)
    #expect(refreshedGroup.customization.preferredNameSourceID == nil)
    #expect(refreshedGroup.customization.preferredPhotoSourceID == nil)
    #expect(refreshedGroup.customization.isDefault)
    #expect(refreshedGroup.synchronizedCustomization().isDefault)
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
        from: refreshedGroup.sourceSummaries,
        preferredNameSourceID: refreshedGroup.customization.preferredNameSourceID
      ) == nil
    )
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredPhotoCardID(
        from: refreshedGroup.sourceSummaries,
        preferredPhotoSourceID: refreshedGroup.customization.preferredPhotoSourceID
      ) == nil
    )

    // 2. Also verify stale missing preferredSurvivorID and < 2 remaining photo/name cards clear to
    // nil cleanly in ContactMerger and synchronizedCustomization().
    let singlePhotoCardB = makeEditableCard(
      identifierCard: card2,
      givenName: "Robert",
      familyName: "Mercer",
      photoBytes: nil
    )
    let twoCardGroup = try #require(
      DuplicateDetector.detectGroups(from: [card1, singlePhotoCardB], defaultRegionCode: "US").first
    )

    var staleAllThree = DuplicateMergeCustomization()
    staleAllThree.preferredSurvivorID = "missing-contact-id"
    staleAllThree.preferredNameSourceID = singlePhotoCardB.identifier
    staleAllThree.preferredPhotoSourceID = card1.identifier

    let reconciledTwoCard = ContactMerger.rebuildDuplicateGroup(
      twoCardGroup,
      with: staleAllThree,
      defaultRegionCode: "US"
    )
    #expect(reconciledTwoCard.customization.preferredSurvivorID == nil)
    #expect(reconciledTwoCard.customization.preferredNameSourceID == nil)
    #expect(reconciledTwoCard.customization.preferredPhotoSourceID == nil)
    #expect(reconciledTwoCard.customization.isDefault)

    var directMutatedGroup = twoCardGroup
    directMutatedGroup.customization = staleAllThree
    #expect(directMutatedGroup.synchronizedCustomization().isDefault)
  }

  @MainActor
  @Test
  func alreadyExistingContactsRemapTransientAndUnifiedIdentifiersAcrossAtomicMergeRevertAndRecreate()
    async throws
  {
    final class UnifiedAtomicUndoBackend: UndoStoreBackend {
      var storedContactsByID: [String: CNContact] = [:]
      var unifiedIDByConstituentID: [String: String] = [:]
      var atomicRevertCallCount = 0
      var addedContactCount = 0

      func fetchStoredContact(
        withIdentifier identifier: String,
        keysToFetch: [any CNKeyDescriptor]
      ) -> CNContact? {
        return storedContactsByID[identifier]
      }

      func validContainerIdentifiers() -> Set<String> {
        return ["icloud", "carddav"]
      }

      func addContact(
        _ mutable: CNMutableContact,
        toContainerWithIdentifier containerIdentifier: String?
      ) throws -> String {
        let newID = "minted-\(UUID().uuidString)"
        storedContactsByID[newID] = (mutable.copy() as? CNContact) ?? mutable
        addedContactCount += 1
        return newID
      }

      func updateContact(_ mutable: CNMutableContact) throws {
        storedContactsByID[mutable.identifier] = (mutable.copy() as? CNContact) ?? mutable
      }

      func executeAtomicMergeRevert(
        adding additions: [(mutable: CNMutableContact, containerIdentifier: String?)],
        updating survivorMutable: CNMutableContact
      ) throws -> [String] {
        atomicRevertCallCount += 1
        var minted: [String] = []
        for item in additions {
          let newID = try addContact(
            item.mutable,
            toContainerWithIdentifier: item.containerIdentifier
          )
          minted.append(newID)
        }

        try updateContact(survivorMutable)
        return minted
      }

      func restoreGroupMemberships(
        _ groupIdentifiers: [String],
        forAddedContact mutable: CNMutableContact
      ) {}

      func resolveUnifiedIdentifier(forNewIdentifier firstNewID: String) -> String {
        if let mapped = unifiedIDByConstituentID[firstNewID] {
          return mapped
        }

        return firstNewID
      }

      func removeDonatedGroupMemberships(
        _ groupIdentifiers: [String],
        fromSurvivor liveSurvivor: CNContact,
        survivorIdentifier: String
      ) {}
    }

    let backend = UnifiedAtomicUndoBackend()

    // 1. recreateContacts on a multi-constituent unified snapshot whose constituents already exist
    // under their original constituent IDs (after activeContactIdentifier & sourceTargetIdentifier
    // had diverged to transient IDs) populates both constituent and unified sourceTargetIdentifier
    // remappings without minting duplicate records.
    let constituentA = makeTestCNContact(
      givenName: "Hannah",
      familyName: "Abbott",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0161")]
    )
    let constituentB = makeTestCNContact(
      givenName: "Hannah",
      familyName: "Abbott",
      emails: [(label: CNLabelWork, value: "hannah@hogwarts.uk")]
    )
    backend.storedContactsByID[constituentA.identifier] = constituentA
    backend.storedContactsByID[constituentB.identifier] = constituentB
    backend.unifiedIDByConstituentID[constituentA.identifier] = "live-unified-hannah"
    backend.unifiedIDByConstituentID[constituentB.identifier] = "live-unified-hannah"

    let unifiedSnapshots = [
      DeletedContactUndoSnapshot(
        contact: constituentA,
        activeContactIdentifier: "transient-const-a",
        imageData: nil,
        containerIdentifier: "icloud",
        groupIdentifiers: [],
        sourceTargetIdentifier: "transient-unified-hannah"
      ),
      DeletedContactUndoSnapshot(
        contact: constituentB,
        activeContactIdentifier: "transient-const-b",
        imageData: nil,
        containerIdentifier: "carddav",
        groupIdentifiers: [],
        sourceTargetIdentifier: "transient-unified-hannah"
      ),
    ]

    let recreateResult = ContactStoreService.recreateContacts(unifiedSnapshots, in: backend)
    #expect(recreateResult.failedCount == 0)
    #expect(backend.addedContactCount == 0)
    #expect(
      recreateResult.recreatedIdentifierMap["transient-const-a"] == constituentA.identifier
    )
    #expect(
      recreateResult.recreatedIdentifierMap["transient-const-b"] == constituentB.identifier
    )
    #expect(
      recreateResult.recreatedIdentifierMap["transient-unified-hannah"] == "live-unified-hannah"
    )

    // 2. revertMerges atomic branch records recreatedIdentifierMap for already-existing absorbed
    // snapshots (both single-constituent and multi-constituent unified) and remaps older LIFO
    // undo entries end-to-end when Undo runs on ContactListViewModel.
    let survivorOriginal = makeTestCNContact(
      givenName: "Marcus",
      familyName: "Flint",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0162")],
      emails: [(label: CNLabelHome, value: "marcus@home.io")]
    )
    let survivorMergedMutable = survivorOriginal.mutableCopy() as! CNMutableContact
    survivorMergedMutable.emailAddresses.append(
      CNLabeledValue(label: CNLabelWork, value: "marcus@work.io" as NSString)
    )
    let survivorMerged = survivorMergedMutable.copy() as! CNContact

    let absorbedUnformatted = makeTestCNContact(
      givenName: "Marcus",
      familyName: "Flint",
      phones: [(label: CNLabelWork, value: "+14155550163")],
      emails: [(label: CNLabelWork, value: "marcus@work.io")]
    )
    let absorbedFormattedMutable = absorbedUnformatted.mutableCopy() as! CNMutableContact
    absorbedFormattedMutable.phoneNumbers = [
      absorbedUnformatted.phoneNumbers[0].settingValue(
        CNPhoneNumber(stringValue: "+1 415-555-0163")
      )
    ]
    let absorbedFormatted = absorbedFormattedMutable.copy() as! CNContact

    backend.storedContactsByID[survivorOriginal.identifier] = survivorMerged
    backend.storedContactsByID[absorbedUnformatted.identifier] = absorbedFormatted
    backend.storedContactsByID["live-unified-hannah"] = constituentA

    let mergeSnapshot = MergeGroupUndoSnapshot(
      originalSurvivor: survivorOriginal,
      survivorTargetIdentifier: survivorOriginal.identifier,
      survivorOriginallyHadPhoto: false,
      photoWasDonated: false,
      absorbedSnapshots: [
        DeletedContactUndoSnapshot(
          contact: absorbedFormatted,
          activeContactIdentifier: "transient-absorbed-single",
          imageData: nil,
          containerIdentifier: "icloud",
          groupIdentifiers: [],
          sourceTargetIdentifier: "transient-absorbed-single"
        ),
        DeletedContactUndoSnapshot(
          contact: constituentA,
          activeContactIdentifier: "transient-const-a",
          imageData: nil,
          containerIdentifier: "icloud",
          groupIdentifiers: [],
          sourceTargetIdentifier: "transient-unified-hannah"
        ),
      ]
    )

    let atomicMergeResult = ContactStoreService.revertMerges([mergeSnapshot], in: backend)
    #expect(atomicMergeResult.succeededCount == 1)
    #expect(atomicMergeResult.failedCount == 0)
    #expect(backend.atomicRevertCallCount == 1)
    #expect(backend.addedContactCount == 0)
    #expect(
      atomicMergeResult.recreatedIdentifierMap["transient-absorbed-single"]
        == absorbedUnformatted.identifier
    )
    #expect(
      atomicMergeResult.recreatedIdentifierMap["transient-const-a"] == constituentA.identifier
    )
    #expect(
      atomicMergeResult.recreatedIdentifierMap["transient-unified-hannah"] == "live-unified-hannah"
    )

    // Verify end-to-end LIFO queue remapping through ContactUndoOperation.remappingIdentifiers:
    let olderFormatOp = ContactUndoOperation.restoreModifiedContacts([
      ModifiedContactUndoSnapshot(
        snapshot: absorbedUnformatted,
        targetIdentifier: "transient-absorbed-single"
      ),
      ModifiedContactUndoSnapshot(
        snapshot: constituentA,
        targetIdentifier: "transient-unified-hannah"
      ),
    ])
    let remappedOlderOp = olderFormatOp.remappingIdentifiers(
      atomicMergeResult.recreatedIdentifierMap
    )
    let olderRestoreResult = ContactStoreService.executeUndoOperation(remappedOlderOp, in: backend)
    #expect(olderRestoreResult.succeededCount == 2)
    #expect(olderRestoreResult.failedCount == 0)
    #expect(
      backend.storedContactsByID[absorbedUnformatted.identifier]?.phoneNumbers.first?.value
        .stringValue == "+14155550163"
    )
  }

  @MainActor
  @Test
  func allSixIgnoreActionsAreStrictlyIdempotentWithoutDuplicateIgnoredItemsOrAnalytics()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let formatCard = makeTestCNContact(
      givenName: "Format",
      familyName: "Target",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550170")]
    )
    let countryCard = makeTestCNContact(
      givenName: "Country",
      familyName: "Target",
      phones: [(label: CNLabelPhoneNumberMobile, value: "415-555-0171")]
    )
    let dupCardA = makeTestCNContact(
      givenName: "Duplicate",
      familyName: "Pair",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0172")]
    )
    let dupCardB = makeTestCNContact(
      givenName: "Duplicate",
      familyName: "Pair",
      phones: [(label: CNLabelHome, value: "+1 415-555-0172")]
    )
    let invalidShortCodeCard = makeTestCNContact(
      givenName: "Carrier",
      familyName: "ShortCode",
      phones: [(label: CNLabelOther, value: "611")]
    )
    let invalidBrokenCard = makeTestCNContact(
      givenName: "Broken",
      familyName: "Phone",
      phones: [(label: CNLabelOther, value: "12")]
    )
    let polishCard = makeTestCNContact(
      givenName: "ALLCAPS",
      familyName: "NAME",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0173")]
    )
    let ghostCard = makeTestCNContact()

    store.allRecords =
      makePhoneContacts(from: formatCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: countryCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupCardA).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: dupCardB).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: invalidShortCodeCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: invalidBrokenCard).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: polishCard).map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(ghostCard)]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoredStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    let formatItem = try #require(viewModel.contactsNeedingFormatting.first)
    let countryItem = try #require(viewModel.countryCodeItems.first)
    let dupGroup = try #require(viewModel.duplicateGroups.first)
    let shortCodeInvalid = try #require(
      viewModel.invalidNumberItems.first { item in
        return item.repairAction == .keepShortCode
      }
    )
    let plainInvalid = try #require(
      viewModel.invalidNumberItems.first { item in
        return item.repairAction == nil
      }
    )
    let polishItem = try #require(viewModel.cardPolishItems.first)
    let incompleteItem = try #require(viewModel.incompleteCardItems.first)

    // Invoke every ignore action multiple times with the captured value.
    for _ in 0..<3 {
      viewModel.ignoreFormatContact(formatItem)
      viewModel.ignoreCountryCodeItem(countryItem)
      viewModel.ignoreDuplicateGroup(dupGroup)
      viewModel.ignoreInvalidItem(shortCodeInvalid)
      viewModel.ignoreInvalidItem(plainInvalid)
      viewModel.ignoreCardPolishItem(polishItem)
      viewModel.ignoreIncompleteCardItem(incompleteItem)
    }

    // All active cleanup lists are empty and each item appears exactly once in activeIgnoredItems
    // with globally unique Identifiable IDs.
    #expect(viewModel.contactsNeedingFormatting.isEmpty)
    #expect(viewModel.countryCodeItems.isEmpty)
    #expect(viewModel.duplicateGroups.isEmpty)
    #expect(viewModel.invalidNumberItems.isEmpty)
    #expect(viewModel.cardPolishItems.isEmpty)
    #expect(viewModel.incompleteCardItems.isEmpty)
    #expect(viewModel.activeIgnoredItems.count == 7)
    #expect(Set(viewModel.activeIgnoredItems.map(\.id)).count == 7)
    #expect(viewModel.totalStoredIgnoredCount == 7)

    // Each category logged its analytics event exactly once across all repeated invocations.
    #expect(
      analytics.events.filter { event in
        return event == .ignoreSuggestion(category: CleanupCategory.formatNumbers.rawValue)
      }.count == 1
    )
    #expect(
      analytics.events.filter { event in
        return event == .ignoreSuggestion(category: CleanupCategory.countryCodes.rawValue)
      }.count == 1
    )
    #expect(
      analytics.events.filter { event in
        return event == .ignoreSuggestion(category: CleanupCategory.duplicates.rawValue)
      }.count == 1
    )
    #expect(
      analytics.events.filter { event in
        return event
          == .repairInvalidContact(kind: InvalidRepairAction.keepShortCode.analyticsKind)
      }.count == 1
    )
    #expect(
      analytics.events.filter { event in
        return event == .ignoreSuggestion(category: CleanupCategory.invalidContacts.rawValue)
      }.count == 1
    )
    #expect(
      analytics.events.filter { event in
        return event == .ignoreSuggestion(category: CleanupCategory.cardPolish.rawValue)
      }.count == 1
    )
    #expect(
      analytics.events.filter { event in
        return event == .ignoreSuggestion(category: CleanupCategory.incompleteCards.rawValue)
      }.count == 1
    )
  }

  @Test
  func validFullNationalNonFixedLineNumbersAtLocalOnlyLengthResolveInDefaultCountryAcrossEngines()
    throws
  {
    let utility = Contact.sharedPhoneNumberUtility

    let nationalCases: [(region: String, raw: String, expectedE164: String)] = [
      ("BR", "4004-1234", "+5540041234"),
      ("BR", "3003-1234", "+5530031234"),
      ("AE", "800 4969", "+9718004969"),
      ("IN", "1800 1234", "+9118001234"),
      ("AU", "1345 0123", "+6113450123"),
      ("AU", "163 12345", "+6116312345"),
      ("IL", "1255-123", "+9721255123"),
      ("UY", "405 1234", "+5984051234"),
      ("UY", "800 1234", "+5988001234"),
      ("CA", "310-1234", "+13101234"),
      ("PK", "800 12345", "+9280012345"),
      ("GB", "800 1111", "+448001111"),
      ("AL", "800 1234", "+3558001234"),
      ("BY", "800 1234", "+3758001234"),
      ("HR", "800 1234", "+3858001234"),
      ("NZ", "83 01234", "+648301234"),
      ("PY", "301 234", "+595301234"),
      ("RS", "800 123", "+381800123"),
      ("SI", "80 12345", "+3868012345"),
      ("IR", "96308", "+9896308"),
    ]

    for entry in nationalCases {
      let digits = CountryCodeResolver.extractASCIIPhoneDigits(from: entry.raw)
      #expect(
        !CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
          digitCount: digits.count,
          hasLeadingZero: digits.hasPrefix("0"),
          defaultRegionCode: entry.region,
          rawPhoneInput: entry.raw,
          phoneNumberUtility: utility
        )
      )

      let card = makeTestCNContact(
        givenName: "Service",
        familyName: "Desk",
        phones: [(label: CNLabelWork, value: entry.raw)]
      )
      let contact = Contact(
        deviceContact: card,
        devicePhoneNumber: card.phoneNumbers[0],
        defaultRegionCode: entry.region,
        phoneNumberUtility: utility
      )
      let defaultOnlyResolution = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: entry.region,
          pinnedRegionCodes: [],
          profile: .empty,
          phoneNumberUtility: utility
        )
      )
      #expect(defaultOnlyResolution.selectedCandidate.regionCode == entry.region)
      #expect(defaultOnlyResolution.selectedCandidate.e164 == entry.expectedE164)
      #expect(defaultOnlyResolution.confidence == .high)

      let multiPoolResolution = try #require(
        CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: entry.region,
          pinnedRegionCodes: ["DE", "SG"],
          profile: .empty,
          phoneNumberUtility: utility
        )
      )
      #expect(
        multiPoolResolution.candidates.contains { candidate in
          return candidate.regionCode == entry.region && candidate.e164 == entry.expectedE164
        }
      )
      if multiPoolResolution.selectedCandidate.regionCode != entry.region {
        #expect(multiPoolResolution.confidence == .needsReview)
      }
    }

    // Foreign hints on a card with a valid full-national number in defaultRegionCode must NEVER
    // strip defaultRegionCode from poolCandidates or hand a foreign country an uncontested .high win.
    let caWithGermanEmail = makeTestCNContact(
      givenName: "Bell",
      familyName: "Support",
      phones: [(label: CNLabelWork, value: "310-1234")],
      emails: [(label: CNLabelWork, value: "desk@partner.de")]
    )
    let caContact = Contact(
      deviceContact: caWithGermanEmail,
      devicePhoneNumber: caWithGermanEmail.phoneNumbers[0],
      defaultRegionCode: "CA",
      phoneNumberUtility: utility
    )
    let caVsDeResolution = try #require(
      CountryCodeResolver.resolve(
        for: caContact,
        defaultRegionCode: "CA",
        pinnedRegionCodes: ["DE"],
        profile: .empty,
        phoneNumberUtility: utility
      )
    )
    #expect(
      caVsDeResolution.candidates.contains { candidate in
        return candidate.regionCode == "CA" && candidate.e164 == "+13101234"
      }
    )
    if caVsDeResolution.selectedCandidate.regionCode == "DE" {
      #expect(caVsDeResolution.confidence == .needsReview)
    }

    let pkWithSingaporeEmail = makeTestCNContact(
      givenName: "Helpline",
      familyName: "PK",
      phones: [(label: CNLabelWork, value: "800 12345")],
      emails: [(label: CNLabelWork, value: "help@office.sg")]
    )
    let pkContact = Contact(
      deviceContact: pkWithSingaporeEmail,
      devicePhoneNumber: pkWithSingaporeEmail.phoneNumbers[0],
      defaultRegionCode: "PK",
      phoneNumberUtility: utility
    )
    let pkVsSgResolution = try #require(
      CountryCodeResolver.resolve(
        for: pkContact,
        defaultRegionCode: "PK",
        pinnedRegionCodes: ["SG"],
        profile: .empty,
        phoneNumberUtility: utility
      )
    )
    #expect(
      pkVsSgResolution.candidates.contains { candidate in
        return candidate.regionCode == "PK" && candidate.e164 == "+9280012345"
      }
    )
    if pkVsSgResolution.selectedCandidate.regionCode == "SG" {
      #expect(pkVsSgResolution.confidence == .needsReview)
    }

    // Genuine area-code-less local landlines (including US "310-1234" where 310xxxx is CA-only,
    // AU ungrouped Canberra "61163123" embedded-CC collision, and area-code-fabricating BM/CC)
    // still trigger the missing-area-code safeguard.
    let localOnlyCases: [(region: String, raw: String)] = [
      ("US", "522-8243"),
      ("US", "310-1234"),
      ("CA", "522-8243"),
      ("AU", "9123 4567"),
      ("AU", "61163123"),
      ("BR", "3234-5678"),
      ("BM", "295-1234"),
      ("CC", "9162 1234"),
    ]
    for localCase in localOnlyCases {
      let digits = CountryCodeResolver.extractASCIIPhoneDigits(from: localCase.raw)
      #expect(
        CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
          digitCount: digits.count,
          hasLeadingZero: digits.hasPrefix("0"),
          defaultRegionCode: localCase.region,
          rawPhoneInput: localCase.raw,
          phoneNumberUtility: utility
        )
      )
    }

    // Downstream consistency: InvalidNumberAnalyzer (label strip, multi-number split, vanity).
    let aeAnnotated = makeTestCNContact(
      givenName: "Customer",
      familyName: "Care",
      phones: [(label: CNLabelWork, value: "Tel: 800 4969")]
    )
    let aeAnnotatedContact = Contact(
      deviceContact: aeAnnotated,
      devicePhoneNumber: aeAnnotated.phoneNumbers[0],
      defaultRegionCode: "AE",
      phoneNumberUtility: utility
    )
    let aeRepair = InvalidNumberAnalyzer.analyzeSingle(
      contact: aeAnnotatedContact,
      defaultRegionCode: "AE",
      pinnedRegionCodes: [],
      countryProfile: .empty,
      phoneNumberUtility: utility
    )
    #expect(aeRepair.repairAction == .stripLabelAnnotation(formatted: "+971 800 4969"))

    let brMulti = makeTestCNContact(
      givenName: "Banco",
      familyName: "Central",
      phones: [(label: CNLabelWork, value: "4004-1234 / 3003-1234")]
    )
    let brMultiContact = Contact(
      deviceContact: brMulti,
      devicePhoneNumber: brMulti.phoneNumbers[0],
      defaultRegionCode: "BR",
      phoneNumberUtility: utility
    )
    let brSplitRepair = InvalidNumberAnalyzer.analyzeSingle(
      contact: brMultiContact,
      defaultRegionCode: "BR",
      pinnedRegionCodes: [],
      countryProfile: .empty,
      phoneNumberUtility: utility
    )
    #expect(
      brSplitRepair.repairAction == .splitNumbers(["+55 4004-1234", "+55 3003-1234"])
    )

    let caVanity = makeTestCNContact(
      givenName: "Bell",
      familyName: "Canada",
      phones: [(label: CNLabelWork, value: "310-BELL")]
    )
    let caVanityContact = Contact(
      deviceContact: caVanity,
      devicePhoneNumber: caVanity.phoneNumbers[0],
      defaultRegionCode: "CA",
      phoneNumberUtility: utility
    )
    let caVanityRepair = InvalidNumberAnalyzer.analyzeSingle(
      contact: caVanityContact,
      defaultRegionCode: "CA",
      pinnedRegionCodes: [],
      countryProfile: .empty,
      phoneNumberUtility: utility
    )
    #expect(caVanityRepair.repairAction == .convertVanity(formatted: "+1 310-2355"))

    // Downstream consistency: CardPolishEngine collapses same-card E.164 duplicates and upgrades
    // organization toll-free labels to Main.
    let brDupPhoneCard = makeTestCNContact(
      givenName: "Atendimento",
      familyName: "Itau",
      phones: [
        (label: CNLabelOther, value: "4004-1234"),
        (label: CNLabelWork, value: "+55 4004-1234"),
      ]
    )
    let brPolish = try #require(
      CardPolishEngine.detectItems(
        from: [brDupPhoneCard],
        defaultRegionCode: "BR",
        pinnedRegionCodes: [],
        countryProfile: .empty,
        phoneNumberUtility: utility
      ).first
    )
    #expect(brPolish.updatedMutableContact.phoneNumbers.count == 1)
    #expect(brPolish.updatedMutableContact.phoneNumbers[0].value.stringValue == "+55 4004-1234")

    let aeOrgMutable = CNMutableContact()
    aeOrgMutable.contactType = .organization
    aeOrgMutable.organizationName = "Dubai Water"
    aeOrgMutable.phoneNumbers = [
      CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: "800 4969"))
    ]
    let aeOrgCard = aeOrgMutable.copy() as! CNContact
    let aeOrgPolish = try #require(
      CardPolishEngine.detectItems(
        from: [aeOrgCard],
        defaultRegionCode: "AE",
        pinnedRegionCodes: [],
        countryProfile: .empty,
        phoneNumberUtility: utility
      ).first
    )
    #expect(aeOrgPolish.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberMain)

    let auPagerCard = makeTestCNContact(
      givenName: "Hospital",
      familyName: "OnCall",
      phones: [(label: CNLabelOther, value: "163 12345")]
    )
    let auPagerPolish = try #require(
      CardPolishEngine.detectItems(
        from: [auPagerCard],
        defaultRegionCode: "AU",
        pinnedRegionCodes: [],
        countryProfile: .empty,
        phoneNumberUtility: utility
      ).first
    )
    #expect(auPagerPolish.updatedMutableContact.phoneNumbers[0].label == CNLabelPhoneNumberPager)

    // Downstream consistency: DuplicateDetector matches bare national service numbers against +CC.
    let caDupA = makeTestCNContact(
      givenName: "Bell",
      familyName: "Mobility",
      phones: [(label: CNLabelWork, value: "310-1234")]
    )
    let caDupB = makeTestCNContact(
      givenName: "Bell",
      familyName: "Mobility",
      phones: [(label: CNLabelWork, value: "+1 310-1234")]
    )
    let caGroups = DuplicateDetector.detectGroups(
      from: [caDupA, caDupB],
      defaultRegionCode: "CA",
      pinnedRegionCodes: ["DE"],
      countryProfile: .empty,
      phoneNumberUtility: utility
    )
    let caMergedGroup = try #require(caGroups.first)
    #expect(caMergedGroup.confidence == .high)
    #expect(caMergedGroup.mergeOperation.survivorMutableContact.phoneNumbers.count == 1)
  }

  @Test
  func selectingNicknameOnlyCardAsWinningNameUpdatesMergedDisplayNameAcrossPersonAndOrgGroups()
    throws
  {
    let sharedPhone = "+1 415-555-0142"

    // 1. Named .person survivor ("Dr. Sarah J. Connor PhD" with previousFamilyName + Furigana) +
    // nickname-only card ("Mom").
    let sarahMutable = CNMutableContact()
    sarahMutable.contactType = .person
    sarahMutable.namePrefix = "Dr."
    sarahMutable.givenName = "Sarah"
    sarahMutable.middleName = "J."
    sarahMutable.familyName = "Connor"
    sarahMutable.nameSuffix = "PhD"
    sarahMutable.previousFamilyName = "Reese"
    sarahMutable.nickname = "S"
    sarahMutable.phoneticGivenName = "サラ"
    sarahMutable.phoneticMiddleName = "ジェイ"
    sarahMutable.phoneticFamilyName = "コナー"
    sarahMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: sharedPhone)
      )
    ]
    sarahMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "sarah@connor.example" as NSString)
    ]
    let sarahCard = sarahMutable.copy() as! CNContact

    let momMutable = CNMutableContact()
    momMutable.contactType = .person
    momMutable.nickname = "Mom"
    momMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: sharedPhone)
      )
    ]
    let momCard = momMutable.copy() as! CNContact

    let personGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sarahCard, momCard],
        defaultRegionCode: "US"
      ).first
    )
    let distinctPersonNames = DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
      from: personGroup.sourceSummaries
    )
    #expect(distinctPersonNames.count == 2)
    #expect(
      Set(distinctPersonNames.compactMap(\.selectableName)) == Set(["Dr. Sarah J. Connor PhD", "Mom"])
    )

    var pickMomOnPerson = DuplicateMergeCustomization()
    pickMomOnPerson.preferredNameSourceID = momCard.identifier
    let customizedPersonGroup = ContactMerger.rebuildDuplicateGroup(
      personGroup,
      with: pickMomOnPerson,
      defaultRegionCode: "US"
    )

    #expect(customizedPersonGroup.mergedPreview.displayName == "Mom")
    let mergedPersonCopy =
      customizedPersonGroup.mergeOperation.survivorMutableContact.copy() as! CNContact
    #expect(CNContactFormatter.string(from: mergedPersonCopy, style: .fullName) == "Mom")
    #expect(mergedPersonCopy.contactType == .person)
    #expect(mergedPersonCopy.nickname == "Mom")
    #expect(mergedPersonCopy.namePrefix.isEmpty)
    #expect(mergedPersonCopy.givenName.isEmpty)
    #expect(mergedPersonCopy.middleName.isEmpty)
    #expect(mergedPersonCopy.familyName.isEmpty)
    #expect(mergedPersonCopy.nameSuffix.isEmpty)
    #expect(mergedPersonCopy.previousFamilyName.isEmpty)
    #expect(mergedPersonCopy.phoneticGivenName.isEmpty)
    #expect(mergedPersonCopy.phoneticMiddleName.isEmpty)
    #expect(mergedPersonCopy.phoneticFamilyName.isEmpty)

    // Also verify when the nickname-only card is explicitly chosen as Primary Card alongside
    // Winning Name (overriding donor person-name backfill).
    var momPrimaryAndName = DuplicateMergeCustomization()
    momPrimaryAndName.preferredSurvivorID = momCard.identifier
    momPrimaryAndName.preferredNameSourceID = momCard.identifier
    let momPrimaryGroup = ContactMerger.rebuildDuplicateGroup(
      personGroup,
      with: momPrimaryAndName,
      defaultRegionCode: "US"
    )
    #expect(momPrimaryGroup.mergedPreview.displayName == "Mom")
    let momPrimaryCopy =
      momPrimaryGroup.mergeOperation.survivorMutableContact.copy() as! CNContact
    #expect(CNContactFormatter.string(from: momPrimaryCopy, style: .fullName) == "Mom")
    #expect(momPrimaryCopy.givenName.isEmpty)
    #expect(momPrimaryCopy.familyName.isEmpty)
    #expect(momPrimaryCopy.nickname == "Mom")

    // 2. .organization survivor ("Connor Security") + nickname-only card ("Mom"): selecting "Mom"
    // switches contactType to .person so "Mom" is the formatted display name while preserving
    // organizationName as company metadata.
    let orgMutable = CNMutableContact()
    orgMutable.contactType = .organization
    orgMutable.organizationName = "Connor Security"
    orgMutable.departmentName = "Operations"
    orgMutable.phoneticOrganizationName = "コナーセキュリティ"
    orgMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: sharedPhone)
      )
    ]
    orgMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "info@connor.example" as NSString)
    ]
    let orgCard = orgMutable.copy() as! CNContact

    let orgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [orgCard, momCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(orgGroup.mergedPreview.displayName == "Connor Security")

    var pickMomOnOrg = DuplicateMergeCustomization()
    pickMomOnOrg.preferredNameSourceID = momCard.identifier
    let customizedOrgGroup = ContactMerger.rebuildDuplicateGroup(
      orgGroup,
      with: pickMomOnOrg,
      defaultRegionCode: "US"
    )

    #expect(customizedOrgGroup.mergedPreview.displayName == "Mom")
    let mergedOrgCopy =
      customizedOrgGroup.mergeOperation.survivorMutableContact.copy() as! CNContact
    #expect(CNContactFormatter.string(from: mergedOrgCopy, style: .fullName) == "Mom")
    #expect(mergedOrgCopy.contactType == .person)
    #expect(mergedOrgCopy.nickname == "Mom")
    #expect(mergedOrgCopy.organizationName == "Connor Security")
    #expect(customizedOrgGroup.mergedPreview.organizationSummary == "Connor Security")
  }

  @Test
  func winningNameMaintainsOneToOneParityWithSelectableIdentityAcrossAllSixteenCardCombinations()
    throws
  {
    let sharedPhone = "+1 415-555-0188"

    // 1. Direct regression check: .person-typed business card with nickname = "Plumber" and
    // organizationName = "Acme Plumbing" lists "Plumber" in Winning Name and produces "Plumber"
    // (keeping contactType == .person and preserving organizationName = "Acme Plumbing") when
    // chosen over either a named person card or an .organization card.
    let plumberPersonMutable = CNMutableContact()
    plumberPersonMutable.contactType = .person
    plumberPersonMutable.nickname = "Plumber"
    plumberPersonMutable.organizationName = "Acme Plumbing"
    plumberPersonMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: sharedPhone))
    ]
    let plumberPersonCard = plumberPersonMutable.copy() as! CNContact
    #expect(ContactMerger.selectableIdentityName(for: plumberPersonCard) == "Plumber")

    let acmeOrgMutable = CNMutableContact()
    acmeOrgMutable.contactType = .organization
    acmeOrgMutable.nickname = "Plumber"
    acmeOrgMutable.organizationName = "Acme Plumbing"
    acmeOrgMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMain, value: CNPhoneNumber(stringValue: sharedPhone))
    ]
    acmeOrgMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "dispatch@acme.example" as NSString)
    ]
    let acmeOrgCard = acmeOrgMutable.copy() as! CNContact
    #expect(ContactMerger.selectableIdentityName(for: acmeOrgCard) == "Acme Plumbing")

    let businessGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeOrgCard, plumberPersonCard],
        defaultRegionCode: "US"
      ).first
    )
    let distinctBusinessCards = DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
      from: businessGroup.sourceSummaries
    )
    #expect(distinctBusinessCards.count == 2)
    #expect(
      Set(distinctBusinessCards.compactMap(\.selectableName)) == Set(["Acme Plumbing", "Plumber"])
    )

    var pickPlumberCustomization = DuplicateMergeCustomization()
    pickPlumberCustomization.preferredNameSourceID = plumberPersonCard.identifier
    let plumberWonGroup = ContactMerger.rebuildDuplicateGroup(
      businessGroup,
      with: pickPlumberCustomization,
      defaultRegionCode: "US"
    )
    #expect(plumberWonGroup.mergedPreview.displayName == "Plumber")
    #expect(
      plumberWonGroup.synchronizedCustomization().preferredNameSourceID
        == plumberPersonCard.identifier
    )
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
        from: plumberWonGroup.sourceSummaries,
        preferredNameSourceID: plumberWonGroup.customization.preferredNameSourceID
      ) == plumberPersonCard.identifier
    )
    let plumberWonContact =
      plumberWonGroup.mergeOperation.survivorMutableContact.copy() as! CNContact
    #expect(CNContactFormatter.string(from: plumberWonContact, style: .fullName) == "Plumber")
    #expect(plumberWonContact.contactType == .person)
    #expect(plumberWonContact.nickname == "Plumber")
    #expect(plumberWonContact.organizationName == "Acme Plumbing")

    // 2. Exhaustive 16-combination matrix:
    // (contactType: .person / .organization) x (structuredPersonName: false / true) x
    // (nickname: false / true) x (organizationName: false / true), tested against BOTH a named
    // .person reference card ("John Doe") and an .organization reference card ("Reference Corp"),
    // plus invisible/whitespace-padded structured fields.
    let personRefMutable = CNMutableContact()
    personRefMutable.contactType = .person
    personRefMutable.givenName = "John"
    personRefMutable.familyName = "Doe"
    personRefMutable.nickname = "JD"
    personRefMutable.organizationName = "Reference Corp"
    personRefMutable.phoneticGivenName = "ジョン"
    personRefMutable.phoneticFamilyName = "ドウ"
    personRefMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: sharedPhone)
      )
    ]
    personRefMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "john@ref.example" as NSString)
    ]
    let personRefCard = personRefMutable.copy() as! CNContact

    let orgRefMutable = CNMutableContact()
    orgRefMutable.contactType = .organization
    orgRefMutable.organizationName = "Reference Corp"
    orgRefMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: sharedPhone)
      )
    ]
    orgRefMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "hq@ref.example" as NSString)
    ]
    let orgRefCard = orgRefMutable.copy() as! CNContact

    let contactTypes: [CNContactType] = [.person, .organization]
    for contactType in contactTypes {
      for hasStructuredPerson in [false, true] {
        for hasNickname in [false, true] {
          for hasOrganization in [false, true] {
            let candidateMutable = CNMutableContact()
            candidateMutable.contactType = contactType
            if hasStructuredPerson {
              candidateMutable.givenName = "Sarah"
              candidateMutable.familyName = "Connor"
            } else {
              // Populate whitespace + invisible directional scalar when empty to verify cleaned
              // parity between selectableIdentityName and synthesizeMergedContact.
              candidateMutable.givenName = " \u{200E} "
            }

            if hasNickname {
              candidateMutable.nickname = "Plumber"
            }

            if hasOrganization {
              candidateMutable.organizationName = "Acme Plumbing"
            }

            candidateMutable.phoneNumbers = [
              CNLabeledValue(
                label: CNLabelWork,
                value: CNPhoneNumber(stringValue: sharedPhone)
              )
            ]
            let candidateCard = candidateMutable.copy() as! CNContact

            let expectedIdentity: String?
            if contactType == .organization {
              if hasOrganization {
                expectedIdentity = "Acme Plumbing"
              } else if hasStructuredPerson {
                expectedIdentity = "Sarah Connor"
              } else if hasNickname {
                expectedIdentity = "Plumber"
              } else {
                expectedIdentity = nil
              }
            } else {
              if hasStructuredPerson {
                expectedIdentity = "Sarah Connor"
              } else if hasNickname {
                expectedIdentity = "Plumber"
              } else if hasOrganization {
                expectedIdentity = "Acme Plumbing"
              } else {
                expectedIdentity = nil
              }
            }

            let actualSelectable = ContactMerger.selectableIdentityName(for: candidateCard)
            #expect(actualSelectable == expectedIdentity)

            for referenceCard in [personRefCard, orgRefCard] {
              let detectedGroup = try #require(
                DuplicateDetector.detectGroups(
                  from: [referenceCard, candidateCard],
                  defaultRegionCode: "US"
                ).first
              )
              var customization = DuplicateMergeCustomization()
              customization.preferredNameSourceID = candidateCard.identifier
              let rebuilt = ContactMerger.rebuildDuplicateGroup(
                detectedGroup,
                with: customization,
                defaultRegionCode: "US"
              )

              if let expectedIdentity {
                #expect(rebuilt.mergedPreview.displayName == expectedIdentity)
                let mergedCopy =
                  rebuilt.mergeOperation.survivorMutableContact.copy() as! CNContact
                #expect(
                  CNContactFormatter.string(from: mergedCopy, style: .fullName) == expectedIdentity
                )
                #expect(
                  rebuilt.synchronizedCustomization().preferredNameSourceID
                    == candidateCard.identifier
                )
                #expect(
                  DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
                    from: rebuilt.sourceSummaries,
                    preferredNameSourceID: rebuilt.customization.preferredNameSourceID
                  ) == candidateCard.identifier
                )
              } else {
                #expect(rebuilt.customization.preferredNameSourceID == nil)
                #expect(rebuilt.synchronizedCustomization().preferredNameSourceID == nil)
                #expect(
                  DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
                    from: rebuilt.sourceSummaries,
                    preferredNameSourceID: candidateCard.identifier
                  ) == nil
                )
              }
            }
          }
        }
      }
    }
  }

  @MainActor
  @Test
  func inFlightReevaluationGatesConfirmationPreparationAndAwaitsCountryChangesAcrossAllMutations()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    // 1. Seed cards spanning Country Codes, Invalid Repair, Card Polish, Duplicates, Format
    // Numbers, and Incomplete Cards whose resolutions change when Default Country or pinned
    // countries change.
    let usBareCard = makeTestCNContact(
      givenName: "Nora",
      familyName: "Stone",
      phones: [(label: CNLabelPhoneNumberMobile, value: "202-555-0144")]
    )
    let usMultiInvalidCard = makeTestCNContact(
      givenName: "Owen",
      familyName: "Grant",
      phones: [(label: CNLabelWork, value: "202-555-0177 / 202-555-0178")]
    )
    let ukPolishCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Bennett",
      phones: [
        (label: CNLabelPhoneNumberMobile, value: "020 7946 0958"),
        (label: CNLabelHome, value: "20 7946 0958"),
      ]
    )
    let dupGB1 = makeTestCNContact(
      givenName: "Liam",
      familyName: "Brooks",
      phones: [(label: CNLabelPhoneNumberMobile, value: "020 7946 0988")]
    )
    let dupGB2 = makeTestCNContact(
      givenName: "Liam",
      familyName: "Brooks",
      phones: [(label: CNLabelHome, value: "20 7946 0988")]
    )
    let ghostCard = makeTestCNContact()

    store.allRecords =
      [usBareCard, usMultiInvalidCard, ukPolishCard, dupGB1, dupGB2]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(ghostCard)]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(!viewModel.isLoading)
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.isBusy)

    let liamGroupID = try #require(viewModel.duplicateGroups.first?.id)
    let multiInvalidID = try #require(
      viewModel.invalidNumberItems.first { item in
        return item.contact.deviceContact.identifier == usMultiInvalidCard.identifier
      }?.id
    )
    #expect(viewModel.selectedCountryCodeCount == 3)
    #expect(viewModel.selectedDuplicateGroupCount == 0)

    // 2. While a contact scan is in flight (isLoading == true), all three confirmation-preparation
    // methods reject stale snapshots and leave pending targets empty.
    store.streamDelayNanoseconds = 60_000_000
    let inFlightScan = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    #expect(viewModel.isBusy)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().isEmpty)
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: liamGroupID) == nil)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().isEmpty)
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)

    await inFlightScan.value
    store.streamDelayNanoseconds = 0
    #expect(!viewModel.isBusy)

    // 3. Triggering setDefaultCountryRegionCode("GB") immediately marks isReevaluating/isBusy true
    // on @MainActor, gating all three confirmation-preparation methods while reevaluationTask runs.
    viewModel.setDefaultCountryRegionCode("GB")
    #expect(viewModel.isReevaluating)
    #expect(viewModel.isBusy)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().isEmpty)
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: liamGroupID) == nil)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().isEmpty)
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)

    // Calling saveCountryCodes() while GB reevaluationTask is still in flight awaits the GB
    // re-evaluation instead of saving Nora's stale "+1 202-555-0144" US candidate: instead,
    // Claire's and Liam's London numbers resolve to "+44 20 7946 0958" / "+44 20 7946 0988".
    await viewModel.saveCountryCodes()
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.isBusy)
    #expect(store.savedPhoneUpdateBatches.count == 1)
    let savedCountryReplacements = Set(
      store.savedPhoneUpdateBatches[0].map(\.replacementPhoneNumber)
    )
    #expect(savedCountryReplacements == ["+44 20 7946 0958", "+44 20 7946 0988"])

    // 4. Card Polish: under GB, Claire's card has a checked same-card duplicate collapse item
    // ("020 7946 0958" + "20 7946 0958"). Switching Default Country back to "US" and immediately
    // calling saveCardPolish() without awaiting reevaluationTask must await the US re-evaluation
    // (under which Claire's UK numbers do not collapse) and save 0 modified contacts.
    #expect(viewModel.selectedCardPolishCount == 1)
    viewModel.setDefaultCountryRegionCode("US")
    #expect(viewModel.isReevaluating)
    await viewModel.saveCardPolish()
    #expect(!viewModel.isReevaluating)
    #expect(store.savedModifiedBatches.isEmpty)

    // 5. Invalid Repair: under US, Owen's "202-555-0177 / 202-555-0178" has a .splitMultiple
    // repair action. Switching Default Country to "GB" and immediately calling applyInvalidRepair
    // must await the GB re-evaluation (under which the bare US numbers are not repairable) and
    // perform 0 saves; switching back to "US" and immediately calling applyInvalidRepair awaits
    // the US re-evaluation and applies the fresh +1 split.
    let usRepairBeforeSwitch = try #require(
      viewModel.invalidNumberItems.first { item in
        return item.id == multiInvalidID
      }
    )
    #expect(usRepairBeforeSwitch.repairAction != nil)

    viewModel.setDefaultCountryRegionCode("GB")
    #expect(viewModel.isReevaluating)
    await viewModel.applyInvalidRepair(for: multiInvalidID)
    #expect(!viewModel.isReevaluating)
    #expect(store.savedModifiedBatches.isEmpty)

    viewModel.setDefaultCountryRegionCode("US")
    #expect(viewModel.isReevaluating)
    await viewModel.applyInvalidRepair(for: multiInvalidID)
    #expect(!viewModel.isReevaluating)
    #expect(store.savedModifiedBatches.count == 1)
    #expect(
      store.savedModifiedBatches[0][0].phoneNumbers.map(\.value.stringValue) == [
        "+1 202-555-0177",
        "+1 202-555-0178",
      ]
    )

    // 6. Direct batch merge: under GB, Liam's "0161 496 0188" and "161 496 0188" form a checked
    // .high duplicate group. Switching Default Country to "US" and immediately calling
    // mergeSelectedDuplicates() awaits the US re-evaluation, downgrading the group to unchecked
    // .needsReview and executing 0 merges.
    viewModel.setDefaultCountryRegionCode("GB")
    await viewModel.reevaluationTask?.value
    #expect(viewModel.selectedDuplicateGroupCount == 1)

    viewModel.setDefaultCountryRegionCode("US")
    #expect(viewModel.isReevaluating)
    await viewModel.mergeSelectedDuplicates()
    #expect(!viewModel.isReevaluating)
    #expect(store.mergedBatches.isEmpty)

    // 7. Format Numbers, Incomplete Removal, Backup Export, and Undo each await any in-flight
    // pinned-country re-evaluation cleanly (including rapid back-to-back country changes).
    let unformattedIntlCard = makeTestCNContact(
      givenName: "Maya",
      familyName: "Lin",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550191")]
    )
    store.allRecords =
      makePhoneContacts(from: unformattedIntlCard).map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(ghostCard)]
    await viewModel.getContacts()

    viewModel.togglePinnedCountryRegionCode("DE")
    viewModel.togglePinnedCountryRegionCode("FR")
    #expect(viewModel.isReevaluating)
    let backupDoc = await viewModel.prepareVCardBackupDocument()
    #expect(!viewModel.isReevaluating)
    #expect(backupDoc != nil)

    viewModel.togglePinnedCountryRegionCode("JP")
    #expect(viewModel.isReevaluating)
    await viewModel.saveContacts()
    #expect(!viewModel.isReevaluating)
    #expect(store.savedFormattedBatches.count == 1)

    let incompleteSnapshot = viewModel.prepareBatchIncompleteRemovalConfirmation()
    #expect(incompleteSnapshot.count == 1)
    viewModel.togglePinnedCountryRegionCode("AU")
    #expect(viewModel.isReevaluating)
    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(!viewModel.isReevaluating)
    #expect(store.deletedBatches.count == 1)

    viewModel.togglePinnedCountryRegionCode("ES")
    #expect(viewModel.isReevaluating)
    await viewModel.undoLastAction()
    #expect(!viewModel.isReevaluating)
    #expect(store.undoOperations.count == 1)

    viewModel.togglePinnedCountryRegionCode("IT")
    #expect(viewModel.isReevaluating)
    await viewModel.removeSelectedIncompleteCards()
    #expect(!viewModel.isReevaluating)
    #expect(store.deletedBatches.count == 2)
  }

  @MainActor
  @Test
  func duplicateMergeConfirmationInvalidatesStaleCountryDependentMergeOutputWhilePreservingIgnoreSignature()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("GB")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    // Two cards share an email (so confidence stays .high and isChecked stays true under BOTH GB
    // and US) and carry bare UK landline forms ("020 7946 0958" and "20 7946 0958"):
    // - Under GB: both phones resolve to +442079460958 and deduplicate to 1 survivor phone.
    // - Under US: neither phone resolves to +44, so survivor keeps 2 raw phones.
    // Notice group.id and group.ignoreSignature stay identical across GB and US, whereas
    // group.confirmationSignature changes because the merged survivor phone output changed!
    let card1 = makeTestCNContact(
      givenName: "Hannah",
      familyName: "Abbott",
      phones: [(label: CNLabelPhoneNumberMain, value: "020 7946 0958")],
      emails: [(label: CNLabelWork, value: "hannah@abbott.org")]
    )
    let card2 = makeTestCNContact(
      givenName: "Hannah",
      familyName: "Abbott",
      phones: [(label: CNLabelWork, value: "20 7946 0958")],
      emails: [(label: CNLabelWork, value: "hannah@abbott.org")]
    )

    store.allRecords =
      makePhoneContacts(from: card1).map(StreamedContactRecord.phoneEntry)
      + makePhoneContacts(from: card2).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    let gbGroup = try #require(viewModel.duplicateGroups.first)
    #expect(gbGroup.confidence == .high)
    #expect(gbGroup.isChecked)
    #expect(gbGroup.mergedPreview.phones.count == 1)

    // 1. Batch confirmation prepared under GB must NOT execute after switching to US (even when
    // confirmPendingBatchDuplicateMerge() is called immediately while reevaluationTask is running).
    let batchTargets = viewModel.prepareBatchDuplicateMergeConfirmation()
    #expect(batchTargets.count == 1)
    #expect(viewModel.hasPendingBatchMergeConfirmation)

    viewModel.setDefaultCountryRegionCode("US")
    #expect(viewModel.isReevaluating)
    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(store.mergedBatches.isEmpty)

    let usGroup = try #require(viewModel.duplicateGroups.first)
    #expect(usGroup.id == gbGroup.id)
    #expect(usGroup.confidence == .high)
    #expect(usGroup.isChecked)
    #expect(usGroup.mergedPreview.phones.count == 2)
    #expect(usGroup.ignoreSignature == gbGroup.ignoreSignature)
    #expect(usGroup.confirmationSignature != gbGroup.confirmationSignature)

    // 2. Single-group confirmation prepared under US must NOT execute after switching back to GB.
    let singleTarget = try #require(
      viewModel.prepareSingleDuplicateMergeConfirmation(for: usGroup.id)
    )
    #expect(singleTarget.signature == usGroup.confirmationSignature)
    #expect(viewModel.hasPendingSingleMergeConfirmation)

    viewModel.setDefaultCountryRegionCode("GB")
    #expect(viewModel.isReevaluating)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(store.mergedBatches.isEmpty)

    // 3. Direct unconfirmed mergeSingleDuplicateGroup(id:) awaits an in-flight country change and
    // executes the fresh post-reevaluation merge operation (1 deduplicated phone under GB when
    // switched from US -> GB immediately before calling mergeSingleDuplicateGroup).
    viewModel.setDefaultCountryRegionCode("US")
    await viewModel.reevaluationTask?.value
    #expect(viewModel.duplicateGroups.first?.mergedPreview.phones.count == 2)

    viewModel.setDefaultCountryRegionCode("GB")
    #expect(viewModel.isReevaluating)
    await viewModel.mergeSingleDuplicateGroup(id: gbGroup.id)
    #expect(!viewModel.isReevaluating)
    #expect(store.mergedBatches.count == 1)
    #expect(store.mergedBatches[0][0].survivorMutableContact.phoneNumbers.count == 1)

    // 4. Swipe-to-ignore still uses country-independent ignoreSignature so dismissals survive
    // subsequent country switches in UserDefaults.
    let currentGroup = try #require(viewModel.duplicateGroups.first)
    viewModel.ignoreDuplicateGroup(currentGroup)
    #expect(viewModel.duplicateGroups.isEmpty)

    viewModel.setDefaultCountryRegionCode("US")
    await viewModel.reevaluationTask?.value
    #expect(viewModel.duplicateGroups.isEmpty)
  }

  @MainActor
  @Test
  func cleanedIdentityFormatterAndFallbacksEliminateUnknownNamePreserveScriptHintsAndPreventSignatureCollisions()
    async throws
  {
    // 1. Invisible-polluted name slots that cause raw CNContactFormatter(.fullName) to return nil
    // or blank strings resolve cleanly across Contact, CardPolishEngine, IncompleteCardsEngine,
    // ContactMerger, live search, and CountryCodeResolver script hints.
    let momGivenPollutedMutable = CNMutableContact()
    momGivenPollutedMutable.contactType = .person
    momGivenPollutedMutable.givenName = "\u{200E}"
    momGivenPollutedMutable.nickname = "Mom"
    let momGivenPollutedPhoneless = momGivenPollutedMutable.copy() as! CNContact
    #expect(
      CountryCodeResolver.trimInvisibleAndWhitespace(
        CNContactFormatter.string(from: momGivenPollutedPhoneless, style: .fullName) ?? ""
      ).isEmpty
    )

    let momPrefixPollutedMutable = CNMutableContact()
    momPrefixPollutedMutable.contactType = .person
    momPrefixPollutedMutable.namePrefix = "\u{200E}"
    momPrefixPollutedMutable.familyName = "   "
    momPrefixPollutedMutable.nickname = "Mom"
    momPrefixPollutedMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: " \u{200E} " as NSString)
    ]
    momPrefixPollutedMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+14155550161")
      )
    ]
    let momPrefixPollutedCard = momPrefixPollutedMutable.copy() as! CNContact
    #expect(
      CountryCodeResolver.trimInvisibleAndWhitespace(
        CNContactFormatter.string(from: momPrefixPollutedCard, style: .fullName) ?? ""
      ).isEmpty
    )

    let momContact = Contact(
      deviceContact: momPrefixPollutedCard,
      devicePhoneNumber: momPrefixPollutedCard.phoneNumbers[0]
    )
    #expect(momContact.name == "Mom")
    #expect(momContact.initials == "M")
    #expect(ContactMerger.selectableIdentityName(for: momPrefixPollutedCard) == "Mom")

    let orgBlankCompanyPersonMutable = CNMutableContact()
    orgBlankCompanyPersonMutable.contactType = .organization
    orgBlankCompanyPersonMutable.organizationName = " \u{200E} "
    orgBlankCompanyPersonMutable.givenName = "Sarah"
    orgBlankCompanyPersonMutable.familyName = "Connor"
    orgBlankCompanyPersonMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: " \u{200E} " as NSString)
    ]
    orgBlankCompanyPersonMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelWork,
        value: CNPhoneNumber(stringValue: "+14155550162")
      )
    ]
    let orgBlankCompanyPersonCard = orgBlankCompanyPersonMutable.copy() as! CNContact

    let sarahOrgContact = Contact(
      deviceContact: orgBlankCompanyPersonCard,
      devicePhoneNumber: orgBlankCompanyPersonCard.phoneNumbers[0]
    )
    #expect(sarahOrgContact.name == "Sarah Connor")
    #expect(sarahOrgContact.initials == "SC")
    #expect(ContactMerger.selectableIdentityName(for: orgBlankCompanyPersonCard) == "Sarah Connor")

    let orgBlankCompanyNicknameMutable = CNMutableContact()
    orgBlankCompanyNicknameMutable.contactType = .organization
    orgBlankCompanyNicknameMutable.organizationName = " \u{200E} "
    orgBlankCompanyNicknameMutable.givenName = "\u{200B}"
    orgBlankCompanyNicknameMutable.nickname = "Boss"
    let orgBlankCompanyNicknamePhoneless = orgBlankCompanyNicknameMutable.copy() as! CNContact
    #expect(ContactMerger.selectableIdentityName(for: orgBlankCompanyNicknamePhoneless) == "Boss")

    let polishCleanedTitles = CardPolishEngine.detectItems(
      from: [momPrefixPollutedCard, orgBlankCompanyPersonCard],
      defaultRegionCode: "US"
    )
    #expect(polishCleanedTitles.count == 2)
    let momPolish = try #require(
      polishCleanedTitles.first { item in
        return item.id == momPrefixPollutedCard.identifier
      }
    )
    #expect(momPolish.displayName == "Mom")
    #expect(momPolish.proposedDisplayName == "Mom")
    #expect(momPolish.initials == "M")

    let sarahPolish = try #require(
      polishCleanedTitles.first { item in
        return item.id == orgBlankCompanyPersonCard.identifier
      }
    )
    #expect(sarahPolish.displayName == "Sarah Connor")
    #expect(sarahPolish.proposedDisplayName == "Sarah Connor")
    #expect(sarahPolish.initials == "SC")

    // 2. Unicode script hints (Hebrew, Japanese Kana, Korean Hangul, plus Cyrillic/Arabic names
    // and monograms) survive invisible-polluted structured slots and blank .organization fields.
    let hebrewNickMutable = CNMutableContact()
    hebrewNickMutable.givenName = "\u{200E}"
    hebrewNickMutable.nickname = "אמא"
    hebrewNickMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "054-234-5678")
      )
    ]
    let hebrewNickCard = hebrewNickMutable.copy() as! CNContact
    let hebrewContact = Contact(
      deviceContact: hebrewNickCard,
      devicePhoneNumber: hebrewNickCard.phoneNumbers[0],
      defaultRegionCode: "US"
    )
    #expect(hebrewContact.name == "אמא")
    #expect(hebrewContact.initials == "א")
    #expect(
      AddressBookCountryProfile.extractScriptRegions(
        from: hebrewContact.name,
        deviceContact: hebrewNickCard
      ) == ["IL"]
    )
    let hebrewResolved = try #require(
      CountryCodeResolver.resolve(for: hebrewContact, defaultRegionCode: "US")
    )
    #expect(hebrewResolved.selectedCandidate.regionCode == "IL")

    let kanaNickMutable = CNMutableContact()
    kanaNickMutable.namePrefix = "\u{200E}"
    kanaNickMutable.nickname = "お母さん"
    kanaNickMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "090-1234-5678"))
    ]
    let kanaNickCard = kanaNickMutable.copy() as! CNContact
    let kanaContact = Contact(
      deviceContact: kanaNickCard,
      devicePhoneNumber: kanaNickCard.phoneNumbers[0],
      defaultRegionCode: "US"
    )
    #expect(kanaContact.name == "お母さん")
    #expect(
      AddressBookCountryProfile.extractScriptRegions(
        from: kanaContact.name,
        deviceContact: kanaNickCard
      ) == ["JP"]
    )
    let kanaResolved = try #require(
      CountryCodeResolver.resolve(for: kanaContact, defaultRegionCode: "US")
    )
    #expect(kanaResolved.selectedCandidate.regionCode == "JP")

    let hangulOrgMutable = CNMutableContact()
    hangulOrgMutable.contactType = .organization
    hangulOrgMutable.organizationName = " \u{200E} "
    hangulOrgMutable.familyName = "김"
    hangulOrgMutable.givenName = "민수"
    hangulOrgMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "010-1234-5678"))
    ]
    let hangulOrgCard = hangulOrgMutable.copy() as! CNContact
    let hangulContact = Contact(
      deviceContact: hangulOrgCard,
      devicePhoneNumber: hangulOrgCard.phoneNumbers[0],
      defaultRegionCode: "US"
    )
    #expect(hangulContact.name != "Unknown name")
    #expect(hangulContact.name.contains("김"))
    #expect(hangulContact.name.contains("민수"))
    #expect(
      AddressBookCountryProfile.extractScriptRegions(
        from: hangulContact.name,
        deviceContact: hangulOrgCard
      ) == ["KR"]
    )
    let hangulResolved = try #require(
      CountryCodeResolver.resolve(for: hangulContact, defaultRegionCode: "US")
    )
    #expect(hangulResolved.selectedCandidate.regionCode == "KR")

    let cyrillicNickMutable = CNMutableContact()
    cyrillicNickMutable.givenName = "\u{200E}"
    cyrillicNickMutable.nickname = "Мама"
    cyrillicNickMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+14155550163"))
    ]
    let cyrillicNickCard = cyrillicNickMutable.copy() as! CNContact
    let cyrillicContact = Contact(
      deviceContact: cyrillicNickCard,
      devicePhoneNumber: cyrillicNickCard.phoneNumbers[0]
    )
    #expect(cyrillicContact.name == "Мама")
    #expect(cyrillicContact.initials == "М")

    let arabicNickMutable = CNMutableContact()
    arabicNickMutable.givenName = "\u{200E}"
    arabicNickMutable.nickname = "أمي"
    arabicNickMutable.phoneNumbers = [
      CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+14155550164"))
    ]
    let arabicNickCard = arabicNickMutable.copy() as! CNContact
    let arabicContact = Contact(
      deviceContact: arabicNickCard,
      devicePhoneNumber: arabicNickCard.phoneNumbers[0]
    )
    #expect(arabicContact.name == "أمي")
    #expect(arabicContact.initials == "أ")

    // 3. Fallback identity resolution across previousFamilyName, phonetic person/org names,
    // departmentName, jobTitle, and standalone affixes eliminates "Unknown name" and colliding
    // IncompleteCardsEngine stateSignatures across distinct .unreachableNameOnly cards.
    func buildSecondaryCard(configure: (CNMutableContact) -> Void) -> CNContact {
      let mutable = CNMutableContact()
      configure(mutable)
      return mutable.copy() as! CNContact
    }

    let prevFamilyCard = buildSecondaryCard { $0.previousFamilyName = "Bouvier" }
    let phoneticPersonCard = buildSecondaryCard {
      $0.phoneticFamilyName = "ヤマダ"
      $0.phoneticGivenName = "タロウ"
    }
    let phoneticOrgCard = buildSecondaryCard { $0.phoneticOrganizationName = "カブシキガイシャ" }
    let deptOnlyCard = buildSecondaryCard { $0.departmentName = "Cardiology" }
    let jobOnlyCard = buildSecondaryCard { $0.jobTitle = "On-Call Plumber" }
    let sameWordInJobCard = buildSecondaryCard { $0.jobTitle = "Cardiology" }
    let directorSalesCard = buildSecondaryCard {
      $0.jobTitle = "Director"
      $0.departmentName = "Sales"
    }
    let directorLegalCard = buildSecondaryCard {
      $0.jobTitle = "Director"
      $0.departmentName = "Legal"
    }
    let prefixOnlyCard = buildSecondaryCard { $0.namePrefix = "Dr." }
    let suffixOnlyCard = buildSecondaryCard { $0.nameSuffix = "Jr." }

    let unreachableCards = [
      momGivenPollutedPhoneless,
      orgBlankCompanyNicknamePhoneless,
      prevFamilyCard,
      phoneticPersonCard,
      phoneticOrgCard,
      deptOnlyCard,
      jobOnlyCard,
      sameWordInJobCard,
      directorSalesCard,
      directorLegalCard,
      prefixOnlyCard,
      suffixOnlyCard,
    ]

    let detectedIncomplete = IncompleteCardsEngine.detectItems(from: unreachableCards)
    #expect(detectedIncomplete.count == unreachableCards.count)

    for item in detectedIncomplete {
      #expect(item.kind == .unreachableNameOnly)
      #expect(item.displayTitle != "Unknown name")
      #expect(!item.displayTitle.isEmpty)
      #expect(item.initials != "#")
      #expect(!item.stateSignature.contains("Unknown name"))
    }

    let uniqueSignatures = Set(detectedIncomplete.map(\.stateSignature))
    #expect(uniqueSignatures.count == unreachableCards.count)

    // Verify exact fallback titles and Contact / CardPolishEngine / ContactMerger parity.
    #expect(Contact.resolvedIdentityName(for: prevFamilyCard) == "Bouvier")
    #expect(Contact.resolvedIdentityName(for: phoneticOrgCard) == "カブシキガイシャ")
    #expect(Contact.resolvedIdentityName(for: deptOnlyCard) == "Cardiology")
    #expect(Contact.resolvedIdentityName(for: jobOnlyCard) == "On-Call Plumber")
    #expect(Contact.resolvedIdentityName(for: directorSalesCard) == "Director • Sales")
    #expect(Contact.resolvedIdentityName(for: directorLegalCard) == "Director • Legal")
    #expect(Contact.resolvedIdentityName(for: prefixOnlyCard) == "Dr.")
    #expect(Contact.resolvedIdentityName(for: suffixOnlyCard) == "Jr.")

    let phoneticTitle = try #require(Contact.resolvedIdentityName(for: phoneticPersonCard))
    #expect(phoneticTitle.contains("ヤマダ"))
    #expect(phoneticTitle.contains("タロウ"))

    // Adding phones + blank emails to secondary-identity cards never produces "Unknown name" in
    // Contact.init or CardPolishEngine, and ContactMerger uses the fallback displayTitle while
    // keeping selectableIdentityName nil for non-.fullName fields.
    for (idx, baseCard) in [prevFamilyCard, phoneticPersonCard, phoneticOrgCard, deptOnlyCard, jobOnlyCard]
      .enumerated()
    {
      let withPhoneMutable = baseCard.mutableCopy() as! CNMutableContact
      withPhoneMutable.emailAddresses = [
        CNLabeledValue(label: CNLabelWork, value: " \u{200E} " as NSString)
      ]
      withPhoneMutable.phoneNumbers = [
        CNLabeledValue(
          label: CNLabelWork,
          value: CNPhoneNumber(stringValue: String(format: "+1415555017%d", idx))
        )
      ]
      let withPhoneCard = withPhoneMutable.copy() as! CNContact
      let phoneEntry = Contact(
        deviceContact: withPhoneCard,
        devicePhoneNumber: withPhoneCard.phoneNumbers[0]
      )
      #expect(phoneEntry.name != "Unknown name")
      #expect(phoneEntry.initials != "#")

      let polishItem = try #require(
        CardPolishEngine.detectItems(from: [withPhoneCard], defaultRegionCode: "US").first
      )
      #expect(polishItem.displayName == phoneEntry.name)
      #expect(polishItem.proposedDisplayName == phoneEntry.name)
      #expect(polishItem.initials != "#")
    }

    let jobDupA = buildSecondaryCard {
      $0.jobTitle = "On-Call Plumber"
      $0.phoneNumbers = [
        CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0190"))
      ]
    }
    let jobDupB = buildSecondaryCard {
      $0.jobTitle = "On-Call Plumber"
      $0.phoneNumbers = [
        CNLabeledValue(
          label: CNLabelPhoneNumberMain,
          value: CNPhoneNumber(stringValue: "+1 415-555-0190")
        )
      ]
    }
    let jobDupGroup = try #require(
      DuplicateDetector.detectGroups(from: [jobDupA, jobDupB], defaultRegionCode: "US").first
    )
    #expect(jobDupGroup.mergedPreview.displayName == "On-Call Plumber")
    #expect(ContactMerger.selectableIdentityName(for: jobDupA) == nil)

    // 4. End-to-end ViewModel check: live search finds cleaned nickname/org-person/fallback cards,
    // and editing a secondary identity field on a checked .unreachableNameOnly card invalidates
    // a pending batch-removal confirmation via its per-field stateSignature.
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    store.allRecords = [
      .phoneEntry(momContact),
      .phoneEntry(sarahOrgContact),
      .phonelessContact(jobOnlyCard),
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: EnhancementMockAnalytics(),
      preferences: prefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: defaults),
      loadOnInit: false
    )
    await viewModel.getContacts()

    viewModel.searchText = "Mom"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["Mom"])
    viewModel.searchText = "Sarah Connor"
    #expect(viewModel.filteredContactsNeedingFormatting.map(\.name) == ["Sarah Connor"])
    viewModel.searchText = "On-Call Plumber"
    #expect(viewModel.filteredNeedsReviewIncompleteCardItems.map(\.displayTitle) == ["On-Call Plumber"])
    viewModel.searchText = ""

    viewModel.toggleIncompleteCardSelection(for: jobOnlyCard.identifier)
    #expect(viewModel.selectedIncompleteCardCount == 1)
    let removalSnapshot = viewModel.prepareBatchIncompleteRemovalConfirmation()
    #expect(removalSnapshot.count == 1)

    let editedJobMutable = jobOnlyCard.mutableCopy() as! CNMutableContact
    editedJobMutable.departmentName = "Facilities"
    let editedJobCard = editedJobMutable.copy() as! CNContact
    store.allRecords = [
      .phoneEntry(momContact),
      .phoneEntry(sarahOrgContact),
      .phonelessContact(editedJobCard),
    ]
    await viewModel.getContacts()

    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(store.deletedBatches.isEmpty)
  }

  @MainActor
  @Test
  func cancelledRefreshScanResumesPendingCountryReevaluationAndNeverLeavesStaleSuggestionsActive()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let usBareCard = makeTestCNContact(
      givenName: "Nora",
      familyName: "Vance",
      phones: [(label: CNLabelPhoneNumberMobile, value: "202-555-0144")]
    )
    let ukPolishCard = makeTestCNContact(
      givenName: "Claire",
      familyName: "Fraser",
      phones: [
        (label: CNLabelWork, value: "020 7946 0958"),
        (label: CNLabelPhoneNumberMain, value: "20 7946 0958"),
      ]
    )
    let dupGB1 = makeTestCNContact(
      givenName: "Liam",
      familyName: "Brooks",
      phones: [(label: CNLabelWork, value: "020 7946 0988")]
    )
    let dupGB2 = makeTestCNContact(
      givenName: "Liam",
      familyName: "Brooks",
      phones: [(label: CNLabelHome, value: "20 7946 0988")]
    )

    store.allRecords =
      [usBareCard, ukPolishCard, dupGB1, dupGB2]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(!viewModel.isBusy)

    let initialUSReplacements = Set(
      viewModel.countryCodeItems.map { item in
        item.formattedReplacement()
      }
    )
    #expect(initialUSReplacements.contains("+1 202-555-0144"))
    #expect(!initialUSReplacements.contains("+44 20 7946 0958"))
    #expect(viewModel.selectedCardPolishCount == 0)
    #expect(viewModel.selectedDuplicateGroupCount == 0)

    // 1. Triggering setDefaultCountryRegionCode("GB") starts reevaluationTask; starting a slow
    // refresh scan immediately preempts reevaluationTask, and cancelling that refresh scan must
    // seamlessly kick off cached re-evaluation so isBusy stays true until GB results publish.
    store.streamDelayNanoseconds = 150_000_000
    viewModel.setDefaultCountryRegionCode("GB")
    #expect(viewModel.isReevaluating)
    #expect(viewModel.isBusy)

    let cancelledPreemptingScan = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    #expect(!viewModel.isReevaluating)
    #expect(viewModel.isBusy)

    cancelledPreemptingScan.cancel()
    await cancelledPreemptingScan.value
    #expect(!viewModel.isLoading)

    if !viewModel.isBusy {
      let publishedReplacements = Set(
        viewModel.countryCodeItems.map { item in
          item.formattedReplacement()
        }
      )
      #expect(!publishedReplacements.contains("+1 202-555-0144"))
      #expect(publishedReplacements.contains("+44 20 7946 0958"))
    } else {
      #expect(viewModel.isReevaluating)
      #expect(viewModel.reevaluationTask != nil)
    }

    // Calling saveCountryCodes() immediately after the cancelled scan awaits the fallback GB
    // re-evaluation and saves only GB numbers, never Nora's stale US "+1 202-555-0144".
    store.streamDelayNanoseconds = 0
    await viewModel.saveCountryCodes()
    #expect(!viewModel.isBusy)
    #expect(store.savedPhoneUpdateBatches.count == 1)
    let savedGBReplacements = Set(
      store.savedPhoneUpdateBatches[0].map(\.replacementPhoneNumber)
    )
    #expect(
      savedGBReplacements == [
        "+44 20 7946 0958",
        "+44 20 7946 0988",
      ]
    )
    #expect(viewModel.selectedCardPolishCount == 1)
    #expect(viewModel.selectedDuplicateGroupCount == 1)

    // 2. Changing Default Country ("GB" -> "US") while isFetchingContacts == true defers
    // scheduleCachedReevaluation(); cancelling that scan must trigger fallback US re-evaluation.
    store.streamDelayNanoseconds = 150_000_000
    let midScanDefaultChangeTask = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    viewModel.setDefaultCountryRegionCode("US")
    #expect(viewModel.defaultCountryRegionCode == "US")
    #expect(!viewModel.isReevaluating)
    #expect(viewModel.isBusy)

    midScanDefaultChangeTask.cancel()
    await midScanDefaultChangeTask.value
    #expect(!viewModel.isLoading)

    await viewModel.reevaluationTask?.value
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.isBusy)

    let postCancelUSReplacements = Set(
      viewModel.countryCodeItems.map { item in
        item.formattedReplacement()
      }
    )
    #expect(postCancelUSReplacements.contains("+1 202-555-0144"))
    #expect(!postCancelUSReplacements.contains("+44 20 7946 0958"))
    #expect(viewModel.selectedCardPolishCount == 0)
    #expect(viewModel.selectedDuplicateGroupCount == 0)

    // 3. Toggling a Pinned Active Country ("GB") while isFetchingContacts == true and cancelling
    // the scan must also trigger fallback cached re-evaluation (promoting Claire's and Liam's
    // "020 ..." London numbers from Invalid into Country Codes under US default + pinned GB).
    let midScanPinChangeTask = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    viewModel.togglePinnedCountryRegionCode("GB")
    #expect(viewModel.isCountryPinned("GB"))
    #expect(!viewModel.isReevaluating)
    #expect(viewModel.isBusy)

    midScanPinChangeTask.cancel()
    await midScanPinChangeTask.value
    #expect(!viewModel.isLoading)

    await viewModel.reevaluationTask?.value
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.isBusy)

    let postPinReplacements = Set(
      viewModel.countryCodeItems.map { item in
        item.formattedReplacement()
      }
    )
    #expect(postPinReplacements.contains("+1 202-555-0144"))
    #expect(postPinReplacements.contains("+44 20 7946 0958"))
    #expect(postPinReplacements.contains("+44 20 7946 0988"))

    // 4. An uncancelled scan during which pinned countries change publishes the new configuration
    // directly without leaving a trailing fallback reevaluationTask running afterward.
    store.streamDelayNanoseconds = 60_000_000
    let completingScanTask = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    viewModel.togglePinnedCountryRegionCode("GB")
    #expect(!viewModel.isCountryPinned("GB"))

    await completingScanTask.value
    store.streamDelayNanoseconds = 0
    #expect(!viewModel.isLoading)
    #expect(!viewModel.isReevaluating)
    #expect(!viewModel.isBusy)
    #expect(viewModel.reevaluationTask == nil)

    let finalReplacements = Set(
      viewModel.countryCodeItems.map { item in
        item.formattedReplacement()
      }
    )
    #expect(finalReplacements.contains("+1 202-555-0144"))
    #expect(!finalReplacements.contains("+44 20 7946 0958"))
  }

  @MainActor
  @Test
  func cancelledMutationUndoAndBackupTasksAbortWithoutCommittingStaleStoreWrites()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    // Seed cards covering all 6 cleanup categories plus an initial undo entry so every mutation,
    // undo, and .vcf backup path has actionable selected items ready to commit if not aborted.
    let seedFormatCard = makeTestCNContact(
      givenName: "Seed",
      familyName: "Undo",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550101")]
    )
    let formatCard = makeTestCNContact(
      givenName: "Maya",
      familyName: "Lin",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550102")]
    )
    let usCountryCard = makeTestCNContact(
      givenName: "Nora",
      familyName: "Vance",
      phones: [(label: CNLabelPhoneNumberMobile, value: "202-555-0144")]
    )
    let invalidRepairCard = makeTestCNContact(
      givenName: "Owen",
      familyName: "Grant",
      phones: [(label: CNLabelWork, value: "202-555-0177 / 202-555-0178")]
    )
    let polishCard = makeTestCNContact(
      givenName: "JOHN",
      familyName: "DOE",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0103")]
    )
    let dupA = makeTestCNContact(
      givenName: "Hannah",
      familyName: "Abbott",
      phones: [(label: CNLabelPhoneNumberMain, value: "+1 415-555-0104")],
      emails: [(label: CNLabelWork, value: "hannah@abbott.org")]
    )
    let dupB = makeTestCNContact(
      givenName: "Hannah",
      familyName: "Abbott",
      phones: [(label: CNLabelWork, value: "+1 415-555-0104")],
      emails: [(label: CNLabelWork, value: "hannah@abbott.org")]
    )
    let ghostCard = makeTestCNContact()

    store.allRecords =
      makePhoneContacts(from: seedFormatCard).map(StreamedContactRecord.phoneEntry)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    await viewModel.saveContacts()
    #expect(viewModel.canUndo)
    #expect(store.savedFormattedBatches.count == 1)

    store.allRecords =
      [formatCard, usCountryCard, invalidRepairCard, polishCard, dupA, dupB]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(ghostCard)]
    await viewModel.getContacts()

    let duplicateGroupID = try #require(viewModel.duplicateGroups.first?.id)
    let invalidItemID = try #require(viewModel.invalidNumberItems.first?.id)
    let batchMergeSnapshot = viewModel.prepareBatchDuplicateMergeConfirmation()
    #expect(batchMergeSnapshot.count == 1)
    let singleMergeSnapshot = try #require(
      viewModel.prepareSingleDuplicateMergeConfirmation(for: duplicateGroupID)
    )
    #expect(singleMergeSnapshot.id == duplicateGroupID)
    let batchIncompleteSnapshot = viewModel.prepareBatchIncompleteRemovalConfirmation()
    #expect(batchIncompleteSnapshot.count == 1)

    let baselineAnalyticsCount = analytics.events.count

    func assertZeroAdditionalStoreMutationsOrExports() {
      #expect(store.savedFormattedBatches.count == 1)
      #expect(store.savedPhoneUpdateBatches.isEmpty)
      #expect(store.savedModifiedBatches.isEmpty)
      #expect(store.mergedBatches.isEmpty)
      #expect(store.deletedBatches.isEmpty)
      #expect(store.undoOperations.isEmpty)
      #expect(viewModel.canUndo)
      #expect(viewModel.operationErrorMessage == nil)
      #expect(viewModel.hasPendingBatchMergeConfirmation)
      #expect(viewModel.hasPendingSingleMergeConfirmation)
      #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    }

    // 1. Pre-cancelled tasks while idle (isBusy == false): every single async mutation, undo, and
    // .vcf backup entry point must check cancellation via awaitPendingEvaluations() and abort.
    let idleOperations: [() async -> Void] = [
      { await viewModel.saveContacts() },
      { await viewModel.saveCountryCodes() },
      { await viewModel.saveCardPolish() },
      { await viewModel.applyInvalidRepair(for: invalidItemID) },
      { await viewModel.confirmPendingSingleDuplicateMerge() },
      { await viewModel.confirmPendingBatchDuplicateMerge() },
      { await viewModel.mergeSelectedDuplicates() },
      { await viewModel.mergeSingleDuplicateGroup(id: duplicateGroupID) },
      { await viewModel.confirmPendingBatchIncompleteRemoval() },
      { await viewModel.removeSelectedIncompleteCards() },
      { await viewModel.undoLastAction() },
      {
        let doc = await viewModel.prepareVCardBackupDocument()
        #expect(doc == nil)
      },
    ]

    for operation in idleOperations {
      let task = Task { @MainActor in
        withUnsafeCurrentTask { current in
          current?.cancel()
        }

        await operation()
      }
      await task.value
      assertZeroAdditionalStoreMutationsOrExports()
    }

    #expect(analytics.events.count == baselineAnalyticsCount)

    // 2. Cancelled while an active contact scan (isLoading == true) is in flight — including when
    // both the scan and all queued mutation/undo/export tasks are cancelled after a mid-scan
    // country change kicks off fallback country re-evaluation!
    store.streamDelayNanoseconds = 150_000_000
    let activeScan = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    viewModel.setDefaultCountryRegionCode("GB")
    let midScanAnalyticsCount = analytics.events.count

    var inFlightScanTasks: [Task<Void, Never>] = []
    for operation in idleOperations {
      let task = Task {
        await operation()
      }
      inFlightScanTasks.append(task)
    }

    await Task.yield()
    for task in inFlightScanTasks {
      task.cancel()
    }

    activeScan.cancel()
    await activeScan.value
    for task in inFlightScanTasks {
      await task.value
    }

    await viewModel.reevaluationTask?.value
    store.streamDelayNanoseconds = 0
    #expect(!viewModel.isBusy)
    assertZeroAdditionalStoreMutationsOrExports()
    #expect(analytics.events.count == midScanAnalyticsCount)

    // 3. Cancelled while a country re-evaluation (isReevaluating == true) is in flight and gets
    // superseded by another country change ("GB" -> "DE" -> "US").
    viewModel.setDefaultCountryRegionCode("DE")
    #expect(viewModel.isReevaluating)

    var inFlightReevalTasks: [Task<Void, Never>] = []
    for operation in idleOperations {
      let task = Task {
        await operation()
      }
      inFlightReevalTasks.append(task)
    }

    for task in inFlightReevalTasks {
      task.cancel()
    }

    viewModel.setDefaultCountryRegionCode("US")
    let postSwitchAnalyticsCount = analytics.events.count

    for task in inFlightReevalTasks {
      await task.value
    }

    await viewModel.reevaluationTask?.value
    #expect(!viewModel.isBusy)
    assertZeroAdditionalStoreMutationsOrExports()
    #expect(analytics.events.count == postSwitchAnalyticsCount)

    // 4. Normal uncancelled backup export and mutation still succeed cleanly once evaluations settle.
    let validBackup = await viewModel.prepareVCardBackupDocument()
    #expect(validBackup != nil)
    await viewModel.saveCountryCodes()
    #expect(store.savedPhoneUpdateBatches.count == 1)
    #expect(
      store.savedPhoneUpdateBatches[0].map(\.replacementPhoneNumber) == ["+1 202-555-0144"]
    )
  }

  @MainActor
  @Test
  func namelessIncompleteStateSignatureTracksAllContactPointsAndRichMetadataAcrossExternalEdits()
    async throws
  {
    let baseNameless = makeTestCNContact(
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0150")]
    )
    let baseItem = try #require(IncompleteCardsEngine.detectItems(from: [baseNameless]).first)
    #expect(baseItem.kind == .namelessContact)

    func signatureForMutation(_ mutate: (CNMutableContact) -> Void) throws -> String {
      let mutable = baseNameless.mutableCopy() as! CNMutableContact
      mutate(mutable)
      let mutated = mutable.copy() as! CNContact
      let item = try #require(IncompleteCardsEngine.detectItems(from: [mutated]).first)
      #expect(item.kind == .namelessContact)
      return item.stateSignature
    }

    // 1. Every secondary contact point, label, 8-subfield postal address, URL, social profile, IM,
    // birthday, non-Gregorian birthday, date, contact relation, contactType, and photo digest
    // produces a distinct .namelessContact stateSignature even when primaryPoint stays identical.
    var observedSignatures: Set<String> = [baseItem.stateSignature]

    let mutations: [(CNMutableContact) -> Void] = [
      { $0.contactType = .organization },
      {
        $0.phoneNumbers = [
          CNLabeledValue(
            label: CNLabelWork,
            value: CNPhoneNumber(stringValue: "+1 415-555-0150")
          )
        ]
      },
      {
        $0.phoneNumbers.append(
          CNLabeledValue(
            label: CNLabelHome,
            value: CNPhoneNumber(stringValue: "+1 415-555-0151")
          )
        )
      },
      {
        $0.phoneNumbers.append(
          CNLabeledValue(
            label: CNLabelWork,
            value: CNPhoneNumber(stringValue: "+1 415-555-0151")
          )
        )
      },
      {
        $0.emailAddresses = [
          CNLabeledValue(label: CNLabelHome, value: "anon@example.com" as NSString)
        ]
      },
      {
        $0.emailAddresses = [
          CNLabeledValue(label: CNLabelWork, value: "anon@example.com" as NSString)
        ]
      },
      {
        $0.emailAddresses = [
          CNLabeledValue(label: CNLabelHome, value: "anon@example.com" as NSString),
          CNLabeledValue(label: CNLabelWork, value: "backup@example.com" as NSString),
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelWork, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.subLocality = "SoMa"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.city = "San Francisco"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.subAdministrativeArea = "San Francisco County"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.state = "CA"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.postalCode = "94105"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.country = "United States"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.street = "100 Market St"
        addr.isoCountryCode = "US"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        $0.urlAddresses = [
          CNLabeledValue(
            label: CNLabelURLAddressHomePage,
            value: "https://cleandial.example.com" as NSString
          )
        ]
      },
      {
        $0.urlAddresses = [
          CNLabeledValue(
            label: CNLabelWork,
            value: "https://cleandial.example.com" as NSString
          )
        ]
      },
      {
        $0.socialProfiles = [
          CNLabeledValue(
            label: CNLabelWork,
            value: CNSocialProfile(
              urlString: "https://github.com/alice",
              username: "alice",
              userIdentifier: "id-1",
              service: CNSocialProfileServiceTwitter
            )
          )
        ]
      },
      {
        $0.socialProfiles = [
          CNLabeledValue(
            label: CNLabelWork,
            value: CNSocialProfile(
              urlString: "https://github.com/alice",
              username: "alice",
              userIdentifier: "id-2",
              service: CNSocialProfileServiceTwitter
            )
          )
        ]
      },
      {
        $0.instantMessageAddresses = [
          CNLabeledValue(
            label: CNLabelHome,
            value: CNInstantMessageAddress(
              username: "alice_im",
              service: CNInstantMessageServiceJabber
            )
          )
        ]
      },
      {
        $0.instantMessageAddresses = [
          CNLabeledValue(
            label: CNLabelHome,
            value: CNInstantMessageAddress(
              username: "alice_im",
              service: CNInstantMessageServiceSkype
            )
          )
        ]
      },
      {
        $0.birthday = DateComponents(month: 7, day: 14)
      },
      {
        $0.birthday = DateComponents(year: 1991, month: 7, day: 14)
      },
      {
        var lunar = DateComponents()
        lunar.calendar = Calendar(identifier: .chinese)
        lunar.month = 8
        lunar.day = 15
        lunar.isLeapMonth = false
        $0.nonGregorianBirthday = lunar
      },
      {
        var lunarLeap = DateComponents()
        lunarLeap.calendar = Calendar(identifier: .chinese)
        lunarLeap.month = 8
        lunarLeap.day = 15
        lunarLeap.isLeapMonth = true
        $0.nonGregorianBirthday = lunarLeap
      },
      {
        let dateComp = NSDateComponents()
        dateComp.month = 10
        dateComp.day = 22
        $0.dates = [CNLabeledValue(label: CNLabelDateAnniversary, value: dateComp)]
      },
      {
        let dateComp = NSDateComponents()
        dateComp.year = 2020
        dateComp.month = 10
        dateComp.day = 22
        $0.dates = [CNLabeledValue(label: CNLabelDateAnniversary, value: dateComp)]
      },
      {
        $0.contactRelations = [
          CNLabeledValue(
            label: CNLabelContactRelationAssistant,
            value: CNContactRelation(name: "Pat")
          )
        ]
      },
      {
        $0.contactRelations = [
          CNLabeledValue(
            label: CNLabelContactRelationManager,
            value: CNContactRelation(name: "Pat")
          )
        ]
      },
      {
        $0.imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
      },
      {
        // Same byte count (5 bytes), different content -> SHA-256 digest still changes!
        $0.imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
      },
    ]

    for mutation in mutations {
      let sig = try signatureForMutation(mutation)
      #expect(!observedSignatures.contains(sig))
      observedSignatures.insert(sig)
    }

    // 2. Verify .blankGhost transitions out of .blankGhost on any non-blank identity, reachability,
    // or personal metadata addition.
    let blankGhost = makeTestCNContact()
    #expect(IncompleteCardsEngine.detectItems(from: [blankGhost]).first?.kind == .blankGhost)

    let ghostExitMutations: [(CNMutableContact) -> Void] = [
      { $0.givenName = "Alex" },
      { $0.organizationName = "Acme" },
      {
        $0.phoneNumbers = [
          CNLabeledValue(
            label: CNLabelPhoneNumberMobile,
            value: CNPhoneNumber(stringValue: "+1 415-555-0199")
          )
        ]
      },
      {
        $0.emailAddresses = [
          CNLabeledValue(label: CNLabelHome, value: "ghost@example.com" as NSString)
        ]
      },
      {
        let addr = CNMutablePostalAddress()
        addr.city = "Austin"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        $0.urlAddresses = [
          CNLabeledValue(label: CNLabelWork, value: "https://example.org" as NSString)
        ]
      },
      {
        $0.socialProfiles = [
          CNLabeledValue(
            label: CNLabelWork,
            value: CNSocialProfile(
              urlString: nil,
              username: "handle",
              userIdentifier: nil,
              service: CNSocialProfileServiceTwitter
            )
          )
        ]
      },
      {
        $0.instantMessageAddresses = [
          CNLabeledValue(
            label: CNLabelHome,
            value: CNInstantMessageAddress(
              username: "im_user",
              service: CNInstantMessageServiceJabber
            )
          )
        ]
      },
      { $0.birthday = DateComponents(month: 3, day: 9) },
      {
        var hebrew = DateComponents()
        hebrew.calendar = Calendar(identifier: .hebrew)
        hebrew.month = 1
        hebrew.day = 10
        $0.nonGregorianBirthday = hebrew
      },
      {
        let d = NSDateComponents()
        d.month = 5
        d.day = 1
        $0.dates = [CNLabeledValue(label: CNLabelDateAnniversary, value: d)]
      },
      {
        $0.contactRelations = [
          CNLabeledValue(
            label: CNLabelContactRelationSpouse,
            value: CNContactRelation(name: "Taylor")
          )
        ]
      },
      { $0.imageData = Data([0x01, 0x02]) },
    ]

    for mutateGhost in ghostExitMutations {
      let mutable = blankGhost.mutableCopy() as! CNMutableContact
      mutateGhost(mutable)
      let card = mutable.copy() as! CNContact
      let detected = IncompleteCardsEngine.detectItems(from: [card]).first
      #expect(detected?.kind != .blankGhost)
    }

    // 3. End-to-end ViewModel integration: external edits to secondary fields / metadata / photos
    // on a .namelessContact clear saved deletion checkboxes, prune/invalidate pending batch
    // deletion confirmations, and un-hide ignored nameless cards!
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let namelessCardA = makeTestCNContact(
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0181")]
    )
    let namelessCardB = makeTestCNContact(
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0182")]
    )

    func updateRecords(cardA: CNContact, cardB: CNContact) {
      store.allRecords =
        makePhoneContacts(from: cardA).map(StreamedContactRecord.phoneEntry)
        + makePhoneContacts(from: cardB).map(StreamedContactRecord.phoneEntry)
    }

    updateRecords(cardA: namelessCardA, cardB: namelessCardB)

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.incompleteCardItems.count == 2)

    // Check card A and prepare batch removal confirmation, then externally add a secondary email
    // to card A: refresh must uncheck card A, clear the pending confirmation, and delete 0 cards.
    viewModel.toggleIncompleteCardSelection(for: namelessCardA.identifier)
    #expect(viewModel.selectedIncompleteCardCount == 1)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().count == 1)
    #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)

    let cardAWithEmailMutable = namelessCardA.mutableCopy() as! CNMutableContact
    cardAWithEmailMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "desk@example.com" as NSString)
    ]
    let cardAWithEmail = cardAWithEmailMutable.copy() as! CNContact
    updateRecords(cardA: cardAWithEmail, cardB: namelessCardB)
    await viewModel.getContacts()

    let refreshedCardA = try #require(
      viewModel.incompleteCardItems.first { item in
        return item.id == namelessCardA.identifier
      }
    )
    #expect(!refreshedCardA.isChecked)
    #expect(viewModel.selectedIncompleteCardCount == 0)
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(store.deletedBatches.isEmpty)

    // Check BOTH card A and card B, prepare batch confirmation for 2 cards, then externally add a
    // birthday to card A: refresh must prune only card A from the pending batch confirmation and
    // uncheck card A while keeping unmutated card B confirmed and deletable!
    viewModel.toggleIncompleteCardSelection(for: namelessCardA.identifier)
    viewModel.toggleIncompleteCardSelection(for: namelessCardB.identifier)
    #expect(viewModel.selectedIncompleteCardCount == 2)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().count == 2)

    let cardAWithBirthdayMutable = cardAWithEmail.mutableCopy() as! CNMutableContact
    cardAWithBirthdayMutable.birthday = DateComponents(month: 12, day: 1)
    let cardAWithBirthday = cardAWithBirthdayMutable.copy() as! CNContact
    updateRecords(cardA: cardAWithBirthday, cardB: namelessCardB)
    await viewModel.getContacts()

    #expect(viewModel.selectedIncompleteCardCount == 1)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 1)
    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(store.deletedBatches.count == 1)
    #expect(store.deletedBatches[0].map(\.identifier) == [namelessCardB.identifier])

    // Swipe-to-ignore card A, then externally add a URL / photo on card A: refresh must un-hide it!
    store.allRecords =
      makePhoneContacts(from: cardAWithBirthday).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()
    let itemToIgnore = try #require(viewModel.incompleteCardItems.first)
    viewModel.ignoreIncompleteCardItem(itemToIgnore)
    #expect(viewModel.incompleteCardItems.isEmpty)

    let cardAWithPhotoMutable = cardAWithBirthday.mutableCopy() as! CNMutableContact
    cardAWithPhotoMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "https://status.example.com" as NSString)
    ]
    cardAWithPhotoMutable.imageData = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let cardAWithPhoto = cardAWithPhotoMutable.copy() as! CNContact
    store.allRecords =
      makePhoneContacts(from: cardAWithPhoto).map(StreamedContactRecord.phoneEntry)
    await viewModel.getContacts()

    #expect(viewModel.incompleteCardItems.count == 1)
    #expect(viewModel.incompleteCardItems.first?.id == namelessCardA.identifier)
  }

  @MainActor
  @Test
  func duplicateConfirmationSignatureDetectsSecondaryScalarNonGregorianAndRichMetadataEditsAcrossPrimaryAndAbsorbedCards()
    async throws
  {
    // Seed a primary survivor card and an absorbed duplicate card where both already carry rich
    // fields (URL, social, IM, relation, date, non-Gregorian birthday, photo, org/job) so in-place
    // value edits do not alter coarse badge counts ("Photo", "Birthday", "1 URL") or
    // extraFieldsCount, and verify confirmationSignature changes while ignoreSignature stays stable!
    let primaryMutable = CNMutableContact()
    primaryMutable.givenName = "Elena"
    primaryMutable.familyName = "Gilbert"
    primaryMutable.organizationName = "Mystic Hospital"
    primaryMutable.departmentName = "Emergency"
    primaryMutable.jobTitle = "Resident"
    primaryMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0190")
      )
    ]
    primaryMutable.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "elena@mystic.org" as NSString)
    ]
    let primaryAddr = CNMutablePostalAddress()
    primaryAddr.street = "10 Maple Ave"
    primaryAddr.city = "San Francisco"
    primaryAddr.state = "CA"
    primaryAddr.postalCode = "94107"
    primaryAddr.country = "United States"
    primaryAddr.isoCountryCode = "US"
    primaryMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: primaryAddr.copy() as! CNPostalAddress)
    ]
    primaryMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "https://mystic.org/elena" as NSString)
    ]
    primaryMutable.socialProfiles = [
      CNLabeledValue(
        label: CNLabelWork,
        value: CNSocialProfile(
          urlString: "https://twitter.com/elena_v1",
          username: "elena_v1",
          userIdentifier: "u-1",
          service: CNSocialProfileServiceTwitter
        )
      )
    ]
    primaryMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: CNLabelWork,
        value: CNInstantMessageAddress(
          username: "elena_im_1",
          service: CNInstantMessageServiceJabber
        )
      )
    ]
    primaryMutable.contactRelations = [
      CNLabeledValue(
        label: CNLabelContactRelationBrother,
        value: CNContactRelation(name: "Jeremy")
      )
    ]
    let primaryDate = NSDateComponents()
    primaryDate.year = 2021
    primaryDate.month = 6
    primaryDate.day = 15
    primaryMutable.dates = [CNLabeledValue(label: CNLabelDateAnniversary, value: primaryDate)]
    primaryMutable.imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x10])
    let primaryCard = primaryMutable.copy() as! CNContact

    let absorbedMutable = CNMutableContact()
    absorbedMutable.givenName = "Elena"
    absorbedMutable.familyName = "Gilbert"
    absorbedMutable.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0190")
      )
    ]
    absorbedMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "https://blog.example.com/v1" as NSString)
    ]
    absorbedMutable.socialProfiles = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNSocialProfile(
          urlString: "https://flickr.com/elena_a1",
          username: "elena_a1",
          userIdentifier: "f-1",
          service: CNSocialProfileServiceFlickr
        )
      )
    ]
    absorbedMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNInstantMessageAddress(
          username: "elena_skype_1",
          service: CNInstantMessageServiceSkype
        )
      )
    ]
    absorbedMutable.contactRelations = [
      CNLabeledValue(
        label: CNLabelContactRelationAssistant,
        value: CNContactRelation(name: "Bonnie")
      )
    ]
    let absorbedDate = NSDateComponents()
    absorbedDate.month = 9
    absorbedDate.day = 3
    absorbedMutable.dates = [CNLabeledValue(label: CNLabelOther, value: absorbedDate)]
    absorbedMutable.imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x20])
    let absorbedCard = absorbedMutable.copy() as! CNContact

    let baseGroup = try #require(
      DuplicateDetector.detectGroups(from: [primaryCard, absorbedCard], defaultRegionCode: "US")
        .first
    )
    #expect(baseGroup.confidence == .high)
    #expect(baseGroup.mergeOperation.survivorIdentifier == primaryCard.identifier)
    let baselineIgnoreSig = baseGroup.ignoreSignature
    let baselineConfirmSig = baseGroup.confirmationSignature

    // 1. Primary-card edits across secondary scalars, phonetics, nonGregorianBirthday, postal
    // subfields, URLs, social profiles, IMs, relations, dates, and same-size photo bytes must all
    // change confirmationSignature while keeping ignoreSignature identical.
    let primaryMutations: [(CNMutableContact) -> Void] = [
      { $0.departmentName = "Cardiology" },
      { $0.previousFamilyName = " Petrova " },
      { $0.nickname = "Lena" },
      { $0.phoneticGivenName = "エレナ" },
      { $0.phoneticMiddleName = "マリー" },
      { $0.phoneticFamilyName = "ギルバート" },
      { $0.phoneticOrganizationName = "ミスティック" },
      {
        var lunar = DateComponents()
        lunar.calendar = Calendar(identifier: .chinese)
        lunar.month = 4
        lunar.day = 8
        $0.nonGregorianBirthday = lunar
      },
      {
        let addr = primaryAddr.mutableCopy() as! CNMutablePostalAddress
        addr.subAdministrativeArea = "San Francisco County"
        $0.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      },
      {
        $0.urlAddresses = [
          CNLabeledValue(label: CNLabelWork, value: "https://mystic.org/elena-md" as NSString)
        ]
      },
      {
        $0.socialProfiles = [
          CNLabeledValue(
            label: CNLabelWork,
            value: CNSocialProfile(
              urlString: "https://twitter.com/elena_v2",
              username: "elena_v2",
              userIdentifier: "u-1",
              service: CNSocialProfileServiceTwitter
            )
          )
        ]
      },
      {
        $0.instantMessageAddresses = [
          CNLabeledValue(
            label: CNLabelWork,
            value: CNInstantMessageAddress(
              username: "elena_im_2",
              service: CNInstantMessageServiceJabber
            )
          )
        ]
      },
      {
        $0.contactRelations = [
          CNLabeledValue(
            label: CNLabelContactRelationBrother,
            value: CNContactRelation(name: "Jeremy Gilbert")
          )
        ]
      },
      {
        let updatedDate = NSDateComponents()
        updatedDate.year = 2022
        updatedDate.month = 6
        updatedDate.day = 15
        $0.dates = [CNLabeledValue(label: CNLabelDateAnniversary, value: updatedDate)]
      },
      {
        $0.imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x11])
      },
    ]

    for mutatePrimary in primaryMutations {
      let editedMutable = primaryCard.mutableCopy() as! CNMutableContact
      mutatePrimary(editedMutable)
      let editedPrimary = editedMutable.copy() as! CNContact
      let updatedGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [editedPrimary, absorbedCard],
          defaultRegionCode: "US"
        ).first
      )
      #expect(updatedGroup.confidence == .high)
      #expect(updatedGroup.ignoreSignature == baselineIgnoreSig)
      #expect(updatedGroup.confirmationSignature != baselineConfirmSig)
    }

    // 2. Absorbed-card edits across secondary scalars (even when overshadowed by primary's
    // departmentName), backfilled scalars (previousFamilyName, nickname, phonetics),
    // nonGregorianBirthday, URLs, social profiles, IMs, relations, dates, and photo bytes must
    // also change confirmationSignature while keeping ignoreSignature identical!
    let absorbedMutations: [(CNMutableContact) -> Void] = [
      { $0.departmentName = "Pediatrics" },
      { $0.previousFamilyName = "Petrova" },
      { $0.nickname = "Lena" },
      { $0.phoneticFamilyName = "ギルバート" },
      {
        var hebrew = DateComponents()
        hebrew.calendar = Calendar(identifier: .hebrew)
        hebrew.month = 7
        hebrew.day = 1
        $0.nonGregorianBirthday = hebrew
      },
      {
        $0.urlAddresses = [
          CNLabeledValue(label: CNLabelHome, value: "https://blog.example.com/v2" as NSString)
        ]
      },
      {
        $0.socialProfiles = [
          CNLabeledValue(
            label: CNLabelHome,
            value: CNSocialProfile(
              urlString: "https://flickr.com/elena_a2",
              username: "elena_a2",
              userIdentifier: "f-1",
              service: CNSocialProfileServiceFlickr
            )
          )
        ]
      },
      {
        $0.instantMessageAddresses = [
          CNLabeledValue(
            label: CNLabelHome,
            value: CNInstantMessageAddress(
              username: "elena_skype_2",
              service: CNInstantMessageServiceSkype
            )
          )
        ]
      },
      {
        $0.contactRelations = [
          CNLabeledValue(
            label: CNLabelContactRelationAssistant,
            value: CNContactRelation(name: "Caroline")
          )
        ]
      },
      {
        let updatedDate = NSDateComponents()
        updatedDate.month = 9
        updatedDate.day = 19
        $0.dates = [CNLabeledValue(label: CNLabelOther, value: updatedDate)]
      },
      {
        $0.imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x21])
      },
    ]

    for mutateAbsorbed in absorbedMutations {
      let editedMutable = absorbedCard.mutableCopy() as! CNMutableContact
      mutateAbsorbed(editedMutable)
      let editedAbsorbed = editedMutable.copy() as! CNContact
      let updatedGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [primaryCard, editedAbsorbed],
          defaultRegionCode: "US"
        ).first
      )
      #expect(updatedGroup.confidence == .high)
      #expect(updatedGroup.ignoreSignature == baselineIgnoreSig)
      #expect(updatedGroup.confirmationSignature != baselineConfirmSig)
    }

    // 3. End-to-end ViewModel integration: external secondary-scalar / rich-metadata edits on
    // either the primary or absorbed card invalidate pending single-group and batch merge
    // confirmations, while normal unmutated merges succeed cleanly!
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let siblingDup1 = makeTestCNContact(
      givenName: "Damon",
      familyName: "Salvatore",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0195")],
      emails: [(label: CNLabelHome, value: "damon@mystic.org")]
    )
    let siblingDup2 = makeTestCNContact(
      givenName: "Damon",
      familyName: "Salvatore",
      phones: [(label: CNLabelWork, value: "+1 415-555-0195")],
      emails: [(label: CNLabelHome, value: "damon@mystic.org")]
    )

    func setStoreContacts(_ cards: [CNContact]) {
      store.allRecords =
        cards
        .flatMap(makePhoneContacts)
        .map(StreamedContactRecord.phoneEntry)
    }

    setStoreContacts([primaryCard, absorbedCard, siblingDup1, siblingDup2])

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()
    #expect(viewModel.duplicateGroups.count == 2)

    let elenaGroup = try #require(
      viewModel.duplicateGroups.first { group in
        return group.mergedPreview.displayName == "Elena Gilbert"
      }
    )

    // 3a. Single-group confirmation invalidated by primary-card departmentName edit.
    let singleSnap1 = try #require(
      viewModel.prepareSingleDuplicateMergeConfirmation(for: elenaGroup.id)
    )
    #expect(singleSnap1.id == elenaGroup.id)
    #expect(viewModel.hasPendingSingleMergeConfirmation)

    let primaryEditedDeptMutable = primaryCard.mutableCopy() as! CNMutableContact
    primaryEditedDeptMutable.departmentName = "Neurology"
    let primaryEditedDept = primaryEditedDeptMutable.copy() as! CNContact
    setStoreContacts([primaryEditedDept, absorbedCard, siblingDup1, siblingDup2])
    await viewModel.getContacts()

    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // 3b. Single-group confirmation invalidated by absorbed-card URL + nonGregorianBirthday edit.
    let elenaAfterDept = try #require(
      viewModel.duplicateGroups.first { group in
        return group.id == elenaGroup.id
      }
    )
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: elenaAfterDept.id) != nil)
    #expect(viewModel.hasPendingSingleMergeConfirmation)

    let absorbedEditedMetaMutable = absorbedCard.mutableCopy() as! CNMutableContact
    var lunarBday = DateComponents()
    lunarBday.calendar = Calendar(identifier: .chinese)
    lunarBday.month = 5
    lunarBday.day = 5
    absorbedEditedMetaMutable.nonGregorianBirthday = lunarBday
    absorbedEditedMetaMutable.urlAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "https://blog.example.com/updated" as NSString)
    ]
    let absorbedEditedMeta = absorbedEditedMetaMutable.copy() as! CNContact
    setStoreContacts([primaryEditedDept, absorbedEditedMeta, siblingDup1, siblingDup2])
    await viewModel.getContacts()

    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // 3c. Batch confirmation across both groups: editing absorbed card's IM handle on Elena's
    // group prunes Elena's mutated group while merging Damon's unmutated group cleanly!
    let batchSnap = viewModel.prepareBatchDuplicateMergeConfirmation()
    #expect(batchSnap.count == 2)

    let absorbedEditedIMMutable = absorbedEditedMeta.mutableCopy() as! CNMutableContact
    absorbedEditedIMMutable.instantMessageAddresses = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNInstantMessageAddress(
          username: "elena_new_handle",
          service: CNInstantMessageServiceSkype
        )
      )
    ]
    let absorbedEditedIM = absorbedEditedIMMutable.copy() as! CNContact
    setStoreContacts([primaryEditedDept, absorbedEditedIM, siblingDup1, siblingDup2])
    await viewModel.getContacts()

    #expect(viewModel.pendingMergeConfirmationCount == 1)
    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(store.mergedBatches.count == 1)
    #expect(store.mergedBatches[0].count == 1)
    #expect(
      [siblingDup1.identifier, siblingDup2.identifier].contains(
        store.mergedBatches[0][0].survivorIdentifier
      )
    )

    // 3d. Normal unmutated single-group confirmation on Elena's latest state succeeds cleanly and
    // carries the updated absorbed IM handle into survivorMutableContact!
    setStoreContacts([primaryEditedDept, absorbedEditedIM])
    await viewModel.getContacts()
    let latestElenaGroup = try #require(viewModel.duplicateGroups.first)
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: latestElenaGroup.id) != nil)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.count == 2)
    let mergedElenaSurvivor = store.mergedBatches[1][0].survivorMutableContact
    #expect(mergedElenaSurvivor.departmentName == "Neurology")
    #expect(
      mergedElenaSurvivor.instantMessageAddresses.map(\.value.username).contains("elena_new_handle")
    )
  }

  // MARK: - Partial-Key CNContact / CNMutableContact Safety Tests

  @Test func mixedAndPartialKeyContactsNeverReadOrWriteUnfetchedMutableProperties() throws {
    let recorder = PartialKeyViolationRecorder()

    // 0. Sanity-check the spy itself: reading or writing an unfetched key on a mutableCopy()
    // records an explicit CNPropertyNotFetchedException violation.
    let probeRecorder = PartialKeyViolationRecorder()
    let probe = PartialKeySpyMutableContact(
      customIdentifier: "probe-partial",
      availableKeys: [CNContactGivenNameKey],
      backing: PartialKeyContactBacking(givenName: "Probe"),
      recorder: probeRecorder
    )
    let probeCopy = try #require(probe.mutableCopy() as? CNMutableContact)
    #expect(!probeCopy.isKeyAvailable(CNContactImageDataKey))
    #expect(!probeCopy.isKeyAvailable(CNContactFamilyNameKey))
    _ = probeCopy.familyName
    probeCopy.imageData = Data([0x01])
    #expect(
      probeRecorder.violations == [
        "read:\(CNContactFamilyNameKey)",
        "write:\(CNContactImageDataKey)",
      ]
    )

    // 1a. Mixed-key photo fallback: bulk-enumerated survivor (without CNContactImageDataKey) +
    // full-key donor (with CNContactImageDataKey and non-nil imageData).
    let bulkKeysWithoutFullImage: Set<String> = [
      CNContactTypeKey,
      CNContactNamePrefixKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactPreviousFamilyNameKey,
      CNContactNameSuffixKey,
      CNContactNicknameKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactOrganizationNameKey,
      CNContactDepartmentNameKey,
      CNContactJobTitleKey,
      CNContactBirthdayKey,
      CNContactNonGregorianBirthdayKey,
      CNContactPhoneNumbersKey,
      CNContactEmailAddressesKey,
      CNContactPostalAddressesKey,
      CNContactUrlAddressesKey,
      CNContactRelationsKey,
      CNContactSocialProfilesKey,
      CNContactInstantMessageAddressesKey,
      CNContactDatesKey,
      CNContactImageDataAvailableKey,
      CNContactThumbnailImageDataKey,
    ]

    let sharedPhone = CNLabeledValue(
      label: CNLabelPhoneNumberMobile,
      value: CNPhoneNumber(stringValue: "+1 415-555-0140")
    )
    let extraPhone = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "+1 415-555-0141")
    )
    let survivorEmail = CNLabeledValue(
      label: CNLabelWork,
      value: "nora@example.com" as NSString
    )
    let survivorAddr = CNMutablePostalAddress()
    survivorAddr.street = "500 Howard St"
    survivorAddr.city = "San Francisco"
    survivorAddr.state = "CA"
    survivorAddr.postalCode = "94105"
    survivorAddr.isoCountryCode = "US"

    let bulkSurvivorNoPhoto = PartialKeySpyMutableContact(
      customIdentifier: "bulk-survivor-no-photo",
      availableKeys: bulkKeysWithoutFullImage,
      backing: PartialKeyContactBacking(
        givenName: "Nora",
        familyName: "Allen",
        organizationName: "Central Labs",
        jobTitle: "Scientist",
        imageDataAvailable: false,
        phoneNumbers: [sharedPhone, extraPhone],
        emailAddresses: [survivorEmail],
        postalAddresses: [
          CNLabeledValue(label: CNLabelWork, value: survivorAddr.copy() as! CNPostalAddress)
        ]
      ),
      recorder: recorder
    )

    let donorPhotoBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let fullKeyDonorMutable = CNMutableContact()
    fullKeyDonorMutable.givenName = "Nora"
    fullKeyDonorMutable.familyName = "Allen"
    fullKeyDonorMutable.phoneNumbers = [sharedPhone]
    fullKeyDonorMutable.imageData = donorPhotoBytes
    let fullKeyDonor = try #require(fullKeyDonorMutable.copy() as? CNContact)

    let mixedPhotoGroups = DuplicateDetector.detectGroups(
      from: [bulkSurvivorNoPhoto, fullKeyDonor],
      defaultRegionCode: "US"
    )
    let mixedPhotoGroup = try #require(mixedPhotoGroups.first)
    _ = mixedPhotoGroup.confirmationSignature
    #expect(recorder.violations.isEmpty)
    #expect(mixedPhotoGroup.mergeOperation.survivorIdentifier == bulkSurvivorNoPhoto.identifier)
    #expect(mixedPhotoGroup.mergeOperation.photoDonorIdentifier == fullKeyDonor.identifier)
    #expect(mixedPhotoGroup.mergedPreview.hasPhoto)
    #expect(!mixedPhotoGroup.mergeOperation.survivorMutableContact.isKeyAvailable(CNContactImageDataKey))

    // 1b. Explicit preferredPhotoSourceID customization when both bulk-enumerated survivor
    // (photo via thumbnail/imageDataAvailable, no CNContactImageDataKey) and full-key donor have photos.
    let bulkSurvivorWithThumb = PartialKeySpyMutableContact(
      customIdentifier: "bulk-survivor-thumb",
      availableKeys: bulkKeysWithoutFullImage,
      backing: PartialKeyContactBacking(
        givenName: "Nora",
        familyName: "Allen",
        organizationName: "Central Labs",
        jobTitle: "Director",
        thumbnailImageData: Data([0xFF, 0xD8, 0xFF]),
        imageDataAvailable: true,
        phoneNumbers: [sharedPhone, extraPhone],
        emailAddresses: [survivorEmail]
      ),
      recorder: recorder
    )

    let baseThumbGroup = ContactMerger.makeDuplicateGroup(
      from: [bulkSurvivorWithThumb, fullKeyDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "US"
    )
    var chooseDonorPhoto = DuplicateMergeCustomization()
    chooseDonorPhoto.preferredPhotoSourceID = fullKeyDonor.identifier
    let customizedThumbGroup = ContactMerger.rebuildDuplicateGroup(
      baseThumbGroup,
      with: chooseDonorPhoto,
      defaultRegionCode: "US"
    )
    _ = customizedThumbGroup.confirmationSignature
    #expect(recorder.violations.isEmpty)
    #expect(customizedThumbGroup.mergeOperation.survivorIdentifier == bulkSurvivorWithThumb.identifier)
    #expect(customizedThumbGroup.mergeOperation.photoDonorIdentifier == fullKeyDonor.identifier)
    #expect(customizedThumbGroup.mergedPreview.hasPhoto)

    // 1c. When survivor DOES have CNContactImageDataKey loaded, donor imageData is still copied in-memory.
    let fullKeySurvivorMutable = CNMutableContact()
    fullKeySurvivorMutable.givenName = "Nora"
    fullKeySurvivorMutable.familyName = "Allen"
    fullKeySurvivorMutable.organizationName = "Central Labs"
    fullKeySurvivorMutable.jobTitle = "Scientist"
    fullKeySurvivorMutable.phoneNumbers = [sharedPhone, extraPhone]
    fullKeySurvivorMutable.emailAddresses = [survivorEmail]
    fullKeySurvivorMutable.postalAddresses = [
      CNLabeledValue(label: CNLabelWork, value: survivorAddr.copy() as! CNPostalAddress)
    ]
    let fullKeySurvivor = try #require(fullKeySurvivorMutable.copy() as? CNContact)
    let fullKeyGroup = ContactMerger.makeDuplicateGroup(
      from: [fullKeySurvivor, fullKeyDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "US"
    )
    #expect(fullKeyGroup.mergeOperation.survivorIdentifier == fullKeySurvivor.identifier)
    #expect(fullKeyGroup.mergeOperation.photoDonorIdentifier == fullKeyDonor.identifier)
    #expect(fullKeyGroup.mergeOperation.survivorMutableContact.imageData == donorPhotoBytes)

    // 2a. Partial name-key survivor: only CNContactGivenNameKey + CNContactPhoneNumbersKey
    // (empty givenName backfill and 1-letter initial upgrade, with phonetic donor).
    let richPersonDonorMutable = CNMutableContact()
    richPersonDonorMutable.givenName = "Daniel"
    richPersonDonorMutable.middleName = "Michael"
    richPersonDonorMutable.familyName = "Craig"
    richPersonDonorMutable.phoneticGivenName = "ダニエル"
    richPersonDonorMutable.phoneticMiddleName = "マイケル"
    richPersonDonorMutable.phoneticFamilyName = "クレイグ"
    richPersonDonorMutable.organizationName = "MI6"
    richPersonDonorMutable.phoneticOrganizationName = "エムアイシックス"
    richPersonDonorMutable.phoneNumbers = [sharedPhone]
    let richPersonDonor = try #require(richPersonDonorMutable.copy() as? CNContact)

    let givenOnlyEmptySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "given-only-empty",
      availableKeys: [CNContactGivenNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        givenName: "",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forceGivenEmptyPrimary = DuplicateMergeCustomization()
    forceGivenEmptyPrimary.preferredSurvivorID = givenOnlyEmptySurvivor.identifier
    let givenBackfilledGroup = ContactMerger.makeDuplicateGroup(
      from: [givenOnlyEmptySurvivor, richPersonDonor],
      reason: "Same phone number",
      confidence: .high,
      customization: forceGivenEmptyPrimary,
      defaultRegionCode: "US"
    )
    _ = givenBackfilledGroup.confirmationSignature
    #expect(recorder.violations.isEmpty)
    #expect(givenBackfilledGroup.mergeOperation.survivorMutableContact.givenName == "Daniel")

    let givenInitialOnlySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "given-only-initial",
      availableKeys: [CNContactGivenNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        givenName: "D.",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forceGivenInitialPrimary = DuplicateMergeCustomization()
    forceGivenInitialPrimary.preferredSurvivorID = givenInitialOnlySurvivor.identifier
    let givenUpgradedGroup = ContactMerger.makeDuplicateGroup(
      from: [givenInitialOnlySurvivor, richPersonDonor],
      reason: "Same phone number",
      confidence: .high,
      customization: forceGivenInitialPrimary,
      defaultRegionCode: "US"
    )
    #expect(recorder.violations.isEmpty)
    #expect(givenUpgradedGroup.mergeOperation.survivorMutableContact.givenName == "Daniel")

    // 2b. Partial name-key survivor: only CNContactFamilyNameKey + CNContactPhoneNumbersKey.
    let familyOnlyEmptySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "family-only-empty",
      availableKeys: [CNContactFamilyNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        familyName: "",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forceFamilyPrimary = DuplicateMergeCustomization()
    forceFamilyPrimary.preferredSurvivorID = familyOnlyEmptySurvivor.identifier
    let familyBackfilledGroup = ContactMerger.makeDuplicateGroup(
      from: [familyOnlyEmptySurvivor, richPersonDonor],
      reason: "Same phone number",
      confidence: .high,
      customization: forceFamilyPrimary,
      defaultRegionCode: "US"
    )
    #expect(recorder.violations.isEmpty)
    #expect(familyBackfilledGroup.mergeOperation.survivorMutableContact.familyName == "Craig")

    // 2c. Partial name-key survivor: only CNContactMiddleNameKey + CNContactPhoneNumbersKey
    // (both empty backfill and 1-letter initial upgrade).
    let middleOnlyEmptySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "middle-only-empty",
      availableKeys: [CNContactMiddleNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        middleName: "",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forceMiddleEmptyPrimary = DuplicateMergeCustomization()
    forceMiddleEmptyPrimary.preferredSurvivorID = middleOnlyEmptySurvivor.identifier
    let middleBackfilledGroup = ContactMerger.makeDuplicateGroup(
      from: [middleOnlyEmptySurvivor, richPersonDonor],
      reason: "Same phone number",
      confidence: .high,
      customization: forceMiddleEmptyPrimary,
      defaultRegionCode: "US"
    )
    #expect(recorder.violations.isEmpty)
    #expect(middleBackfilledGroup.mergeOperation.survivorMutableContact.middleName == "Michael")

    let middleInitialOnlySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "middle-only-initial",
      availableKeys: [CNContactMiddleNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        middleName: "M.",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forceMiddleInitialPrimary = DuplicateMergeCustomization()
    forceMiddleInitialPrimary.preferredSurvivorID = middleInitialOnlySurvivor.identifier
    let middleUpgradedGroup = ContactMerger.makeDuplicateGroup(
      from: [middleInitialOnlySurvivor, richPersonDonor],
      reason: "Same phone number",
      confidence: .high,
      customization: forceMiddleInitialPrimary,
      defaultRegionCode: "US"
    )
    #expect(recorder.violations.isEmpty)
    #expect(middleUpgradedGroup.mergeOperation.survivorMutableContact.middleName == "Michael")

    // 2d. Organization-typed survivor without givenName/middleName/familyName keys fetched, plus
    // phonetic-only survivor without givenName fetched (preserving existing phonetic value).
    let orgPartialSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "org-partial-survivor",
      availableKeys: [CNContactTypeKey, CNContactOrganizationNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        contactType: .organization,
        organizationName: "MI6",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forceOrgPrimary = DuplicateMergeCustomization()
    forceOrgPrimary.preferredSurvivorID = orgPartialSurvivor.identifier
    let orgPartialGroup = ContactMerger.makeDuplicateGroup(
      from: [orgPartialSurvivor, richPersonDonor],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      customization: forceOrgPrimary,
      defaultRegionCode: "US"
    )
    #expect(recorder.violations.isEmpty)
    #expect(orgPartialGroup.mergeOperation.survivorMutableContact.contactType == .organization)

    let phoneticOnlySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "phonetic-only-survivor",
      availableKeys: [CNContactPhoneticGivenNameKey, CNContactPhoneNumbersKey],
      backing: PartialKeyContactBacking(
        phoneticGivenName: "ケンジ",
        phoneNumbers: [sharedPhone, extraPhone]
      ),
      recorder: recorder
    )
    var forcePhoneticPrimary = DuplicateMergeCustomization()
    forcePhoneticPrimary.preferredSurvivorID = phoneticOnlySurvivor.identifier
    forcePhoneticPrimary.preferredNameSourceID = richPersonDonor.identifier
    let phoneticPartialGroup = ContactMerger.makeDuplicateGroup(
      from: [phoneticOnlySurvivor, richPersonDonor],
      reason: "Same phone number",
      confidence: .high,
      customization: forcePhoneticPrimary,
      defaultRegionCode: "US"
    )
    #expect(recorder.violations.isEmpty)
    #expect(
      phoneticPartialGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "ケンジ"
    )

    // 3. Sibling partial-key guards across ContactStoreService, InvalidNumberAnalyzer, and CardPolishEngine.
    let phonelessKeyContact = PartialKeySpyMutableContact(
      customIdentifier: "no-phones-key",
      availableKeys: [CNContactGivenNameKey],
      backing: PartialKeyContactBacking(givenName: "john smith"),
      recorder: recorder
    )
    let updatedNil = ContactStoreService.makeUpdatedContact(
      from: phonelessKeyContact,
      replacing: sharedPhone,
      with: "+1 415 555 0140"
    )
    #expect(updatedNil == nil)

    let vanityPhone = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "1-800-FLOWERS")
    )
    let partialContactModel = Contact(
      deviceContact: phonelessKeyContact,
      devicePhoneNumber: vanityPhone,
      defaultRegionCode: "US"
    )
    let invalidItem = InvalidNumberAnalyzer.analyzeSingle(
      contact: partialContactModel,
      defaultRegionCode: "US",
      pinnedRegionCodes: [],
      countryProfile: .empty
    )
    let repairedNil = InvalidNumberAnalyzer.makeRepairedContact(for: invalidItem)
    #expect(repairedNil == nil)

    let polishItems = CardPolishEngine.detectItems(
      from: [phonelessKeyContact],
      defaultRegionCode: "US"
    )
    #expect(polishItems.isEmpty)
    #expect(recorder.violations.isEmpty)
  }

  // MARK: - Pending Confirmation Reconciliation Across Selection, Customization & Filter Mutations

  @Test @MainActor
  func selectionTogglesCustomizationsSearchAndContainerSwitchesReconcilePendingConfirmations()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let analytics = EnhancementMockAnalytics()
    let store = EnhancementMockStore()

    let alice1 = makeTestCNContact(
      givenName: "Alice",
      familyName: "Vance",
      phones: [
        (label: CNLabelPhoneNumberMobile, value: "+1 415-555-0150"),
        (label: CNLabelWork, value: "+1 415-555-0151"),
      ]
    )
    let alice2 = makeTestCNContact(
      givenName: "Alice",
      familyName: "Vance",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0150")],
      emails: [(label: CNLabelWork, value: "alice@example.com")]
    )
    let bob1 = makeTestCNContact(
      givenName: "Bob",
      familyName: "Mercer",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0160")]
    )
    let bob2 = makeTestCNContact(
      givenName: "Bob",
      familyName: "Mercer",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0160")]
    )

    let ghostA = CNMutableContact().copy() as! CNContact
    let ghostB = CNMutableContact().copy() as! CNContact
    let namelessCard = makeTestCNContact(
      givenName: "",
      familyName: "",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0177")]
    )

    let allCards = [alice1, alice2, bob1, bob2, ghostA, ghostB, namelessCard]
    var records: [StreamedContactRecord] = []
    for card in allCards {
      let entries = makePhoneContacts(from: card)
      if entries.isEmpty {
        records.append(.phonelessContact(card))
      } else {
        for entry in entries {
          records.append(.phoneEntry(entry))
        }
      }
    }

    store.allRecords = records

    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    await viewModel.getContacts()

    #expect(viewModel.duplicateGroups.count == 2)
    #expect(viewModel.incompleteCardItems.count == 3)

    let aliceGroup = try #require(
      viewModel.duplicateGroups.first { group in
        return group.mergedPreview.displayName == "Alice Vance"
      }
    )
    let bobGroup = try #require(
      viewModel.duplicateGroups.first { group in
        return group.mergedPreview.displayName == "Bob Mercer"
      }
    )

    // 1. Toggling individual duplicate group selection immediately reconciles batch confirmation.
    let initialMergeSnap = viewModel.prepareBatchDuplicateMergeConfirmation()
    #expect(initialMergeSnap.count == 2)
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 2)

    viewModel.toggleDuplicateGroupSelection(for: aliceGroup.id)
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 1)

    // Re-checking a pruned group must not silently re-insert it without re-preparing confirmation.
    viewModel.toggleDuplicateGroupSelection(for: aliceGroup.id)
    #expect(viewModel.pendingMergeConfirmationCount == 1)

    viewModel.toggleDuplicateGroupSelection(for: bobGroup.id)
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 0)
    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // 2. Bulk deselecting ready duplicate groups immediately clears pending batch confirmation.
    viewModel.toggleDuplicateGroupSelection(for: bobGroup.id)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().count == 2)
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 2)

    viewModel.setAllReadyDuplicateGroupsChecked(false)
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 0)
    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // 3. Updating or resetting a duplicate group customization immediately reconciles both batch
    // and single-group confirmation snapshots whenever confirmationSignature changes.
    viewModel.setAllReadyDuplicateGroupsChecked(true)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().count == 2)
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: aliceGroup.id) != nil)
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 2)
    #expect(viewModel.hasPendingSingleMergeConfirmation)

    let currentAlice = try #require(
      viewModel.duplicateGroups.first { group in
        return group.id == aliceGroup.id
      }
    )
    let excludedPhoneKey = try #require(currentAlice.mergedPreview.phones.last?.selectionKey)
    var customAlice = DuplicateMergeCustomization()
    customAlice.excludedPhoneKeys = [excludedPhoneKey]
    viewModel.updateDuplicateGroupCustomization(customAlice, for: aliceGroup.id)

    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.pendingSingleMergeTarget == nil)
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 1)
    await viewModel.confirmPendingSingleDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    // Resetting customization back to default also reconciles any single confirmation prepared on
    // the customized group.
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: aliceGroup.id) != nil)
    #expect(viewModel.hasPendingSingleMergeConfirmation)
    viewModel.updateDuplicateGroupCustomization(DuplicateMergeCustomization(), for: aliceGroup.id)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.pendingSingleMergeTarget == nil)

    // 4. Incomplete card individual toggle and bulk deselect immediately reconcile pending removal.
    viewModel.toggleIncompleteCardSelection(for: namelessCard.identifier)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().count == 3)
    #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 3)

    viewModel.toggleIncompleteCardSelection(for: ghostA.identifier)
    #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 2)

    viewModel.setAllReadyIncompleteCardsChecked(false)
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 0)
    await viewModel.confirmPendingBatchIncompleteRemoval()
    #expect(store.deletedBatches.isEmpty)

    // 5. Changing searchText prunes confirmed batch targets hidden from visible results, and
    // switching containers clears all pending confirmations synchronously.
    viewModel.setAllReadyIncompleteCardsChecked(true)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().count == 2)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().count == 2)
    #expect(viewModel.pendingMergeConfirmationCount == 2)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 2)

    viewModel.searchText = "Alice"
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 1)
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 0)

    viewModel.searchText = "NoMatchingQueryXYZ"
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 0)
    await viewModel.confirmPendingBatchDuplicateMerge()
    #expect(store.mergedBatches.isEmpty)

    viewModel.searchText = ""
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().count == 2)
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: bobGroup.id) != nil)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().count == 2)
    #expect(viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.hasPendingSingleMergeConfirmation)
    #expect(viewModel.hasPendingBatchIncompleteRemovalConfirmation)

    viewModel.setSelectedContainerID("container-secondary")
    #expect(!viewModel.hasPendingBatchMergeConfirmation)
    #expect(viewModel.pendingMergeConfirmationCount == 0)
    #expect(!viewModel.hasPendingSingleMergeConfirmation)
    #expect(!viewModel.hasPendingBatchIncompleteRemovalConfirmation)
    #expect(viewModel.pendingIncompleteRemovalConfirmationCount == 0)
    await viewModel.getContacts()
  }

  @Test
  func phoneticOnlyPersonAndOrganizationMergesPreservePhoneticsAcrossSurvivorshipMakePrimaryAndWinningName()
    throws
  {
    let sharedPhone = CNLabeledValue(
      label: CNLabelPhoneNumberMobile,
      value: CNPhoneNumber(stringValue: "+81 90-1234-5678")
    )
    let extraWorkPhone = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "+81 3-1234-5678")
    )
    let fullKeys: Set<String> = [
      CNContactTypeKey,
      CNContactNamePrefixKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactPreviousFamilyNameKey,
      CNContactNameSuffixKey,
      CNContactNicknameKey,
      CNContactOrganizationNameKey,
      CNContactDepartmentNameKey,
      CNContactJobTitleKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactBirthdayKey,
      CNContactNonGregorianBirthdayKey,
      CNContactImageDataAvailableKey,
      CNContactThumbnailImageDataKey,
      CNContactImageDataKey,
      CNContactPhoneNumbersKey,
      CNContactEmailAddressesKey,
      CNContactPostalAddressesKey,
      CNContactUrlAddressesKey,
      CNContactRelationsKey,
      CNContactSocialProfilesKey,
      CNContactInstantMessageAddressesKey,
      CNContactDatesKey,
    ]
    let recorder = PartialKeyViolationRecorder()

    // 1. Nameless + phonetic-only person ("ヤマダ タロウ") across both survivorship orders and
    // Make Primary on the nameless card.
    let namelessEarlyID = PartialKeySpyMutableContact(
      customIdentifier: "0000-nameless-person",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(phoneNumbers: [sharedPhone]),
      recorder: recorder
    )
    let phoneticTaroLateID = PartialKeySpyMutableContact(
      customIdentifier: "zzzz-phonetic-taro",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        phoneticGivenName: "タロウ",
        phoneticFamilyName: "ヤマダ",
        phoneNumbers: [sharedPhone]
      ),
      recorder: recorder
    )

    let expectedTaroTitle = try #require(
      ContactMerger.selectableIdentityName(for: phoneticTaroLateID)
    )
    #expect(expectedTaroTitle.contains("ヤマダ"))
    #expect(expectedTaroTitle.contains("タロウ"))
    #expect(ContactMerger.selectableIdentityName(for: namelessEarlyID) == nil)

    // Even when the nameless card has a lexicographically earlier identifier, richnessScore ranks
    // the phonetic-named card ahead of the otherwise equivalent nameless card.
    let rankedPersonPair = ContactMerger.rankContactsForSurvivorship(
      [namelessEarlyID, phoneticTaroLateID]
    )
    #expect(rankedPersonPair.first?.identifier == phoneticTaroLateID.identifier)

    let defaultTaroGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessEarlyID, phoneticTaroLateID],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(defaultTaroGroup.mergeOperation.survivorIdentifier == phoneticTaroLateID.identifier)
    #expect(defaultTaroGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ")
    #expect(defaultTaroGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ")
    #expect(defaultTaroGroup.mergedPreview.displayName == expectedTaroTitle)
    #expect(defaultTaroGroup.mergedPreview.automaticDisplayName == expectedTaroTitle)
    #expect(
      DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
        from: defaultTaroGroup.sourceSummaries
      ).count == 1
    )

    // Reverse survivorship order #1: nameless card carries a photo + extra phone so it naturally
    // outscores the phonetic-only card, yet the merged survivor still backfills ヤマダ タロウ and
    // records automaticDisplayName after phonetic reconciliation.
    let namelessRichPhoto = PartialKeySpyMutableContact(
      customIdentifier: "nameless-rich-photo",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [sharedPhone, extraWorkPhone]
      ),
      recorder: recorder
    )
    let photoSurvivorTaroGroup = ContactMerger.makeDuplicateGroup(
      from: [phoneticTaroLateID, namelessRichPhoto],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(
      photoSurvivorTaroGroup.mergeOperation.survivorIdentifier == namelessRichPhoto.identifier
    )
    #expect(
      photoSurvivorTaroGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ"
    )
    #expect(
      photoSurvivorTaroGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ"
    )
    #expect(photoSurvivorTaroGroup.mergedPreview.displayName == expectedTaroTitle)
    #expect(photoSurvivorTaroGroup.mergedPreview.automaticDisplayName == expectedTaroTitle)
    #expect(photoSurvivorTaroGroup.mergedPreview.hasPhoto)

    // Reverse survivorship order #2: user taps Make Primary on the nameless card.
    var makeNamelessPrimary = DuplicateMergeCustomization()
    makeNamelessPrimary.preferredSurvivorID = namelessEarlyID.identifier
    let namelessPrimaryTaroGroup = ContactMerger.rebuildDuplicateGroup(
      defaultTaroGroup,
      with: makeNamelessPrimary,
      defaultRegionCode: "JP"
    )
    #expect(
      namelessPrimaryTaroGroup.mergeOperation.survivorIdentifier == namelessEarlyID.identifier
    )
    #expect(
      namelessPrimaryTaroGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ"
    )
    #expect(
      namelessPrimaryTaroGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ"
    )
    #expect(namelessPrimaryTaroGroup.mergedPreview.displayName == expectedTaroTitle)
    #expect(namelessPrimaryTaroGroup.mergedPreview.automaticDisplayName == expectedTaroTitle)

    // 2. Nameless + phonetic-only organization ("ソニー") across both survivorship orders and
    // Make Primary on the nameless card.
    let namelessOrgEarlyID = PartialKeySpyMutableContact(
      customIdentifier: "0000-nameless-org",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(phoneNumbers: [extraWorkPhone]),
      recorder: recorder
    )
    let phoneticSonyLateID = PartialKeySpyMutableContact(
      customIdentifier: "zzzz-phonetic-sony",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [extraWorkPhone]
      ),
      recorder: recorder
    )
    #expect(ContactMerger.selectableIdentityName(for: phoneticSonyLateID) == "ソニー")

    let rankedOrgPair = ContactMerger.rankContactsForSurvivorship(
      [namelessOrgEarlyID, phoneticSonyLateID]
    )
    #expect(rankedOrgPair.first?.identifier == phoneticSonyLateID.identifier)

    let defaultSonyGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessOrgEarlyID, phoneticSonyLateID],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(defaultSonyGroup.mergeOperation.survivorIdentifier == phoneticSonyLateID.identifier)
    #expect(
      defaultSonyGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー"
    )
    #expect(defaultSonyGroup.mergedPreview.displayName == "ソニー")
    #expect(defaultSonyGroup.mergedPreview.automaticDisplayName == "ソニー")

    let photoSurvivorSonyGroup = ContactMerger.makeDuplicateGroup(
      from: [phoneticSonyLateID, namelessRichPhoto],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(
      photoSurvivorSonyGroup.mergeOperation.survivorIdentifier == namelessRichPhoto.identifier
    )
    #expect(
      photoSurvivorSonyGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー"
    )
    #expect(photoSurvivorSonyGroup.mergedPreview.displayName == "ソニー")
    #expect(photoSurvivorSonyGroup.mergedPreview.automaticDisplayName == "ソニー")

    var makeNamelessOrgPrimary = DuplicateMergeCustomization()
    makeNamelessOrgPrimary.preferredSurvivorID = namelessOrgEarlyID.identifier
    let namelessPrimarySonyGroup = ContactMerger.rebuildDuplicateGroup(
      defaultSonyGroup,
      with: makeNamelessOrgPrimary,
      defaultRegionCode: "JP"
    )
    #expect(
      namelessPrimarySonyGroup.mergeOperation.survivorIdentifier == namelessOrgEarlyID.identifier
    )
    #expect(
      namelessPrimarySonyGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "ソニー"
    )
    #expect(namelessPrimarySonyGroup.mergedPreview.displayName == "ソニー")
    #expect(namelessPrimarySonyGroup.mergedPreview.automaticDisplayName == "ソニー")

    // 3. Compatible partial phonetic-only donors backfill empty slots without cross-polluting
    // conflicting phonetic names across distinct people.
    let partialYamadaPhoto = PartialKeySpyMutableContact(
      customIdentifier: "partial-yamada-photo",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        phoneticFamilyName: "ヤマダ",
        thumbnailImageData: Data([0x89, 0x50]),
        imageDataAvailable: true,
        phoneNumbers: [sharedPhone]
      ),
      recorder: recorder
    )
    let partialBackfilledGroup = ContactMerger.makeDuplicateGroup(
      from: [partialYamadaPhoto, phoneticTaroLateID],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(partialBackfilledGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ")
    #expect(partialBackfilledGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ")
    #expect(partialBackfilledGroup.mergedPreview.automaticDisplayName == expectedTaroTitle)
    #expect(partialBackfilledGroup.mergedPreview.displayName == expectedTaroTitle)

    // Explicitly picking the surname-only phonetic card ("ヤマダ") as Winning Name keeps 1:1 parity
    // with selectableIdentityName ("ヤマダ") without re-backfilling "タロウ".
    var pickSurnameOnlyPhonetic = DuplicateMergeCustomization()
    pickSurnameOnlyPhonetic.preferredNameSourceID = partialYamadaPhoto.identifier
    let surnameOnlyWonGroup = ContactMerger.rebuildDuplicateGroup(
      partialBackfilledGroup,
      with: pickSurnameOnlyPhonetic,
      defaultRegionCode: "JP"
    )
    #expect(surnameOnlyWonGroup.mergedPreview.displayName == "ヤマダ")
    #expect(surnameOnlyWonGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ")
    #expect(surnameOnlyWonGroup.mergeOperation.survivorMutableContact.phoneticGivenName.isEmpty)

    // Conflicting phonetic person donor ("ヤマダ ケイ ハナコ") never leaks phoneticMiddleName ("ケイ")
    // onto "ヤマダ タロウ".
    let conflictingHanakoMiddle = PartialKeySpyMutableContact(
      customIdentifier: "zzzz-phonetic-hanako-middle",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        phoneticGivenName: "ハナコ",
        phoneticMiddleName: "ケイ",
        phoneticFamilyName: "ヤマダ",
        phoneNumbers: [sharedPhone]
      ),
      recorder: recorder
    )
    let noCrossLeakGroup = ContactMerger.makeDuplicateGroup(
      from: [
        PartialKeySpyMutableContact(
          customIdentifier: "0000-taro-with-email",
          availableKeys: fullKeys,
          backing: PartialKeyContactBacking(
            phoneticGivenName: "タロウ",
            phoneticFamilyName: "ヤマダ",
            phoneNumbers: [sharedPhone],
            emailAddresses: [
              CNLabeledValue(label: CNLabelHome, value: "taro@example.jp" as NSString)
            ]
          ),
          recorder: recorder
        ),
        conflictingHanakoMiddle,
      ],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    #expect(noCrossLeakGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ")
    #expect(noCrossLeakGroup.mergeOperation.survivorMutableContact.phoneticMiddleName.isEmpty)
    #expect(noCrossLeakGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ")

    // 4. Winning Name selection between primary-named cards (person, nickname, and organization)
    // and phonetic-only person / phonetic-only organization cards maintains 1:1 parity across
    // selectableIdentityName, DuplicateGroupDetailSheet, and mergedPreview.displayName.
    let richPrimaryPerson = PartialKeySpyMutableContact(
      customIdentifier: "rich-primary-person",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        namePrefix: "Dr.",
        givenName: "太郎",
        middleName: "健",
        familyName: "山田",
        previousFamilyName: "旧姓",
        nameSuffix: "PhD",
        nickname: "タロちゃん",
        organizationName: "Reference Corp",
        phoneticOrganizationName: "レファレンス",
        phoneNumbers: [sharedPhone, extraWorkPhone],
        emailAddresses: [
          CNLabeledValue(label: CNLabelWork, value: "yamada@ref.example" as NSString)
        ]
      ),
      recorder: recorder
    )
    let primaryPersonSelectable = try #require(
      ContactMerger.selectableIdentityName(for: richPrimaryPerson)
    )

    let primaryVsPhoneticPersonGroup = ContactMerger.makeDuplicateGroup(
      from: [richPrimaryPerson, phoneticTaroLateID],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let distinctPrimaryVsPhoneticPerson = DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
      from: primaryVsPhoneticPersonGroup.sourceSummaries
    )
    #expect(distinctPrimaryVsPhoneticPerson.count == 2)
    #expect(
      Set(distinctPrimaryVsPhoneticPerson.compactMap(\.selectableName))
        == Set([primaryPersonSelectable, expectedTaroTitle])
    )

    var pickPhoneticPerson = DuplicateMergeCustomization()
    pickPhoneticPerson.preferredNameSourceID = phoneticTaroLateID.identifier
    let phoneticPersonWon = ContactMerger.rebuildDuplicateGroup(
      primaryVsPhoneticPersonGroup,
      with: pickPhoneticPerson,
      defaultRegionCode: "JP"
    )
    #expect(phoneticPersonWon.mergedPreview.displayName == expectedTaroTitle)
    #expect(
      phoneticPersonWon.synchronizedCustomization().preferredNameSourceID
        == phoneticTaroLateID.identifier
    )
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
        from: phoneticPersonWon.sourceSummaries,
        preferredNameSourceID: phoneticPersonWon.customization.preferredNameSourceID
      ) == phoneticTaroLateID.identifier
    )
    let phoneticPersonWonContact = phoneticPersonWon.mergeOperation.survivorMutableContact
    #expect(phoneticPersonWonContact.contactType == .person)
    #expect(phoneticPersonWonContact.namePrefix.isEmpty)
    #expect(phoneticPersonWonContact.givenName.isEmpty)
    #expect(phoneticPersonWonContact.middleName.isEmpty)
    #expect(phoneticPersonWonContact.familyName.isEmpty)
    #expect(phoneticPersonWonContact.previousFamilyName.isEmpty)
    #expect(phoneticPersonWonContact.nameSuffix.isEmpty)
    #expect(phoneticPersonWonContact.nickname.isEmpty)
    #expect(phoneticPersonWonContact.organizationName.isEmpty)
    #expect(phoneticPersonWonContact.phoneticOrganizationName.isEmpty)
    #expect(phoneticPersonWonContact.phoneticFamilyName == "ヤマダ")
    #expect(phoneticPersonWonContact.phoneticGivenName == "タロウ")

    let primaryVsPhoneticOrgGroup = ContactMerger.makeDuplicateGroup(
      from: [richPrimaryPerson, phoneticSonyLateID],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let distinctPrimaryVsPhoneticOrg = DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
      from: primaryVsPhoneticOrgGroup.sourceSummaries
    )
    #expect(distinctPrimaryVsPhoneticOrg.count == 2)
    #expect(
      Set(distinctPrimaryVsPhoneticOrg.compactMap(\.selectableName))
        == Set([primaryPersonSelectable, "ソニー"])
    )

    var pickPhoneticOrg = DuplicateMergeCustomization()
    pickPhoneticOrg.preferredNameSourceID = phoneticSonyLateID.identifier
    let phoneticOrgWon = ContactMerger.rebuildDuplicateGroup(
      primaryVsPhoneticOrgGroup,
      with: pickPhoneticOrg,
      defaultRegionCode: "JP"
    )
    #expect(phoneticOrgWon.mergedPreview.displayName == "ソニー")
    #expect(
      phoneticOrgWon.synchronizedCustomization().preferredNameSourceID
        == phoneticSonyLateID.identifier
    )
    #expect(
      DuplicateGroupDetailSheet.resolvedPreferredNameCardID(
        from: phoneticOrgWon.sourceSummaries,
        preferredNameSourceID: phoneticOrgWon.customization.preferredNameSourceID
      ) == phoneticSonyLateID.identifier
    )
    let phoneticOrgWonContact = phoneticOrgWon.mergeOperation.survivorMutableContact
    #expect(phoneticOrgWonContact.contactType == .organization)
    #expect(phoneticOrgWonContact.namePrefix.isEmpty)
    #expect(phoneticOrgWonContact.givenName.isEmpty)
    #expect(phoneticOrgWonContact.middleName.isEmpty)
    #expect(phoneticOrgWonContact.familyName.isEmpty)
    #expect(phoneticOrgWonContact.previousFamilyName.isEmpty)
    #expect(phoneticOrgWonContact.nameSuffix.isEmpty)
    #expect(phoneticOrgWonContact.nickname.isEmpty)
    #expect(phoneticOrgWonContact.organizationName.isEmpty)
    #expect(phoneticOrgWonContact.phoneticGivenName.isEmpty)
    #expect(phoneticOrgWonContact.phoneticMiddleName.isEmpty)
    #expect(phoneticOrgWonContact.phoneticFamilyName.isEmpty)
    #expect(phoneticOrgWonContact.phoneticOrganizationName == "ソニー")

    // Reverse direction: when a phonetic-only card won survivorship (via photo) over a primary-named
    // card, choosing the primary-named card in Winning Name clears the orphan phonetic identity.
    let phoneticSonyWithPhoto = PartialKeySpyMutableContact(
      customIdentifier: "phonetic-sony-photo",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        phoneticOrganizationName: "ソニー",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [extraWorkPhone]
      ),
      recorder: recorder
    )
    let simplePrimaryPerson = PartialKeySpyMutableContact(
      customIdentifier: "simple-primary-person",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "佐藤",
        phoneNumbers: [extraWorkPhone]
      ),
      recorder: recorder
    )
    let hanakoSelectable = try #require(
      ContactMerger.selectableIdentityName(for: simplePrimaryPerson)
    )
    let photoSonyVsHanakoGroup = ContactMerger.makeDuplicateGroup(
      from: [phoneticSonyWithPhoto, simplePrimaryPerson],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var pickHanako = DuplicateMergeCustomization()
    pickHanako.preferredNameSourceID = simplePrimaryPerson.identifier
    let hanakoWonOverPhoneticSony = ContactMerger.rebuildDuplicateGroup(
      photoSonyVsHanakoGroup,
      with: pickHanako,
      defaultRegionCode: "JP"
    )
    #expect(hanakoWonOverPhoneticSony.mergedPreview.displayName == hanakoSelectable)
    #expect(
      hanakoWonOverPhoneticSony.mergeOperation.survivorMutableContact.phoneticOrganizationName
        .isEmpty
    )
    #expect(recorder.violations.isEmpty)
  }

  @Test
  func duplicateDetectorRoutesConflictingAndUnverifiedPhoneticIdentitiesToNeedsReviewWhileKeepingMatchingAndNamelessPairsHigh()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+81 3-1234-5678"))
    ]
    let sharedEmail = [
      CNLabeledValue(label: CNLabelHome, value: "family@example.jp" as NSString)
    ]

    func makePhoneticTestContact(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = [],
      emails: [CNLabeledValue<NSString>] = []
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails
      return mutable.copy() as! CNContact
    }

    // 1. Conflicting phonetic-only person cards ("ヤマダ タロウ" vs "ヤマダ ハナコ", plus dakuten
    // distinction "ヤマダ" vs "ヤマタ" and opposite given-only vs family-only phonetic roles) route
    // to .needsReview (unchecked) across both shared phones and shared emails.
    let phoneticTaroPhone = makePhoneticTestContact(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: sharedPhone
    )
    let phoneticHanakoPhone = makePhoneticTestContact(
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "ヤマダ",
      phones: sharedPhone
    )
    let conflictingPhoneticPersonPhoneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroPhone, phoneticHanakoPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingPhoneticPersonPhoneGroup.confidence == .needsReview)
    #expect(!conflictingPhoneticPersonPhoneGroup.isChecked)

    let phoneticTaroEmail = makePhoneticTestContact(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      emails: sharedEmail
    )
    let phoneticHanakoEmail = makePhoneticTestContact(
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "ヤマダ",
      emails: sharedEmail
    )
    let conflictingPhoneticPersonEmailGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroEmail, phoneticHanakoEmail],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingPhoneticPersonEmailGroup.confidence == .needsReview)
    #expect(!conflictingPhoneticPersonEmailGroup.isChecked)

    // Dakuten ("ヤマダ" vs "ヤマタ") must NOT collapse under diacritic folding.
    let phoneticYamataPhone = makePhoneticTestContact(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマタ",
      phones: sharedPhone
    )
    let dakutenConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroPhone, phoneticYamataPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(dakutenConflictGroup.confidence == .needsReview)
    #expect(!dakutenConflictGroup.isChecked)

    // Opposite single-component phonetic roles (given-only "タカシ" vs family-only "タカシ").
    let phoneticGivenOnlyTakashi = makePhoneticTestContact(
      phoneticGivenName: "タカシ",
      phones: sharedPhone
    )
    let phoneticFamilyOnlyTakashi = makePhoneticTestContact(
      phoneticFamilyName: "タカシ",
      phones: sharedPhone
    )
    let oppositePhoneticRoleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticGivenOnlyTakashi, phoneticFamilyOnlyTakashi],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(oppositePhoneticRoleGroup.confidence == .needsReview)
    #expect(!oppositePhoneticRoleGroup.isChecked)

    // Conflicting phonetic-only organizations ("ソニー" vs "パナソニック") and phonetic-only org vs
    // phonetic-only person route to .needsReview (unchecked).
    let phoneticSony = makePhoneticTestContact(
      contactType: .organization,
      phoneticOrganizationName: "ソニー",
      phones: sharedPhone
    )
    let phoneticPanasonic = makePhoneticTestContact(
      contactType: .organization,
      phoneticOrganizationName: "パナソニック",
      phones: sharedPhone
    )
    let conflictingPhoneticOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticSony, phoneticPanasonic],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingPhoneticOrgGroup.confidence == .needsReview)
    #expect(!conflictingPhoneticOrgGroup.isChecked)

    let phoneticOrgVsPersonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticSony, phoneticTaroPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(phoneticOrgVsPersonGroup.confidence == .needsReview)
    #expect(!phoneticOrgVsPersonGroup.isChecked)

    // Identical phonetic-only person cards (including Hiragana "やまだ たろう" / halfwidth Katakana
    // "ﾔﾏﾀﾞ ﾀﾛｳ" vs fullwidth Katakana "ヤマダ タロウ") and identical phonetic-only org cards
    // sharing a phone/email remain .high (Ready to Merge, checked).
    let phoneticTaroHiragana = makePhoneticTestContact(
      phoneticGivenName: "たろう",
      phoneticFamilyName: "やまだ",
      phones: sharedPhone
    )
    let phoneticTaroHalfwidth = makePhoneticTestContact(
      phoneticGivenName: "ﾀﾛｳ",
      phoneticFamilyName: "ﾔﾏﾀﾞ",
      emails: sharedEmail
    )
    let matchingPhoneticPersonPhoneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroPhone, phoneticTaroHiragana],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(matchingPhoneticPersonPhoneGroup.confidence == .high)
    #expect(matchingPhoneticPersonPhoneGroup.isChecked)

    let matchingPhoneticPersonEmailGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroEmail, phoneticTaroHalfwidth],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(matchingPhoneticPersonEmailGroup.confidence == .high)
    #expect(matchingPhoneticPersonEmailGroup.isChecked)

    let phoneticSonyHalfwidth = makePhoneticTestContact(
      contactType: .organization,
      phoneticOrganizationName: "ｿﾆｰ",
      phones: sharedPhone
    )
    let matchingPhoneticOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticSony, phoneticSonyHalfwidth],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(matchingPhoneticOrgGroup.confidence == .high)
    #expect(matchingPhoneticOrgGroup.isChecked)

    // Matching phonetic-only names with NO shared phone or email surface in .needsReview via
    // phonetic name bucketing.
    let phoneticTaroOtherPhone = makePhoneticTestContact(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: [
        CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: "+81 90-9999-8888")
        )
      ]
    )
    let phoneticNameOnlyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroPhone, phoneticTaroOtherPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(phoneticNameOnlyGroup.confidence == .needsReview)
    #expect(!phoneticNameOnlyGroup.isChecked)

    // 2. Two cards with matching primary names (identical Kanji "山田 太郎" with homograph readings
    // "タロウ" vs "フトシ", surname-only "山田" + "山田" with "タロウ" vs "ハナコ", or identical org
    // "日本橋店" with "ニホンバシテン" vs "ニッポンバシテン") route to .needsReview instead of .high.
    let kanjiYamadaTaro = makePhoneticTestContact(
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: sharedPhone
    )
    let kanjiYamadaFutoshi = makePhoneticTestContact(
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "フトシ",
      phoneticFamilyName: "ヤマダ",
      phones: sharedPhone
    )
    let homographGivenReadingGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [kanjiYamadaTaro, kanjiYamadaFutoshi],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(homographGivenReadingGroup.confidence == .needsReview)
    #expect(!homographGivenReadingGroup.isChecked)

    // 3-card transitive cluster where a Furigana-less "山田 太郎" bridges "タロウ" and "フトシ" must
    // still classify as .needsReview via classifyComponent's all-pairs check.
    let kanjiYamadaNoFurigana = makePhoneticTestContact(
      givenName: "太郎",
      familyName: "山田",
      phones: sharedPhone
    )
    let bridgedHomographGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [kanjiYamadaTaro, kanjiYamadaNoFurigana, kanjiYamadaFutoshi],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(bridgedHomographGroup.cardCount == 3)
    #expect(bridgedHomographGroup.confidence == .needsReview)
    #expect(!bridgedHomographGroup.isChecked)

    // One-sided Furigana on matching Kanji ("山田 太郎" [ヤマダ タロウ] + "山田 太郎" [no Furigana])
    // remains .high and enriches Furigana cleanly.
    let oneSidedFuriganaGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [kanjiYamadaTaro, kanjiYamadaNoFurigana],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(oneSidedFuriganaGroup.confidence == .high)
    #expect(oneSidedFuriganaGroup.isChecked)

    let surnameYamadaTaroReading = makePhoneticTestContact(
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: sharedPhone
    )
    let surnameYamadaHanakoReading = makePhoneticTestContact(
      familyName: "山田",
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "ヤマダ",
      phones: sharedPhone
    )
    let surnameConflictingPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [surnameYamadaTaroReading, surnameYamadaHanakoReading],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(surnameConflictingPhoneticGroup.confidence == .needsReview)
    #expect(!surnameConflictingPhoneticGroup.isChecked)

    let orgNihonbashiTokyo = makePhoneticTestContact(
      contactType: .organization,
      organizationName: "日本橋店",
      phoneticOrganizationName: "ニホンバシテン",
      phones: sharedPhone
    )
    let orgNipponbashiOsaka = makePhoneticTestContact(
      contactType: .organization,
      organizationName: "日本橋店",
      phoneticOrganizationName: "ニッポンバシテン",
      phones: sharedPhone
    )
    let homographOrgReadingGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [orgNihonbashiTokyo, orgNipponbashiOsaka],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(homographOrgReadingGroup.confidence == .needsReview)
    #expect(!homographOrgReadingGroup.isChecked)

    // 3. Primary-named card (without phonetics, e.g. Kanji "山田 太郎") paired with a phonetic-only
    // card (either "サトウ ハナコ" or unverified "ヤマダ タロウ") routes to .needsReview (unchecked),
    // including across a 3-card nameless bridge, whereas a phonetic-only card paired with a truly
    // nameless card remains .high (Ready to Merge, checked) and preserves the phonetic name.
    let phoneticSatoHanako = makePhoneticTestContact(
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "サトウ",
      phones: sharedPhone
    )
    let kanjiVsDifferentPhoneticOnlyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [kanjiYamadaNoFurigana, phoneticSatoHanako],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(kanjiVsDifferentPhoneticOnlyGroup.confidence == .needsReview)
    #expect(!kanjiVsDifferentPhoneticOnlyGroup.isChecked)

    let kanjiVsUnverifiedSamePhoneticOnlyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [kanjiYamadaNoFurigana, phoneticTaroPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(kanjiVsUnverifiedSamePhoneticOnlyGroup.confidence == .needsReview)
    #expect(!kanjiVsUnverifiedSamePhoneticOnlyGroup.isChecked)

    let primaryOrgNoPhonetic = makePhoneticTestContact(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phones: sharedPhone
    )
    let primaryOrgVsPhoneticOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [primaryOrgNoPhonetic, phoneticSony],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(primaryOrgVsPhoneticOrgGroup.confidence == .needsReview)
    #expect(!primaryOrgVsPhoneticOrgGroup.isChecked)

    let trulyNamelessPhone = makePhoneticTestContact(phones: sharedPhone)
    let bridgedPrimaryNamelessPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [kanjiYamadaNoFurigana, trulyNamelessPhone, phoneticSatoHanako],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(bridgedPrimaryNamelessPhoneticGroup.cardCount == 3)
    #expect(bridgedPrimaryNamelessPhoneticGroup.confidence == .needsReview)
    #expect(!bridgedPrimaryNamelessPhoneticGroup.isChecked)

    let phoneticPersonPlusNamelessGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticTaroPhone, trulyNamelessPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(phoneticPersonPlusNamelessGroup.confidence == .high)
    #expect(phoneticPersonPlusNamelessGroup.isChecked)
    #expect(
      phoneticPersonPlusNamelessGroup.mergeOperation.survivorMutableContact.phoneticFamilyName
        == "ヤマダ"
    )
    #expect(
      phoneticPersonPlusNamelessGroup.mergeOperation.survivorMutableContact.phoneticGivenName
        == "タロウ"
    )

    let phoneticOrgPlusNamelessGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticSony, trulyNamelessPhone],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(phoneticOrgPlusNamelessGroup.confidence == .high)
    #expect(phoneticOrgPlusNamelessGroup.isChecked)
    #expect(
      phoneticOrgPlusNamelessGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "ソニー"
    )
  }

  @MainActor
  @Test
  func synchronousReloadTransitionsImmediatelyGateIsBusyPreemptOldContainerReevaluationAndSuspendAwaitPendingEvaluations()
    async throws
  {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let ignoreStore = IgnoredSuggestionsStore(userDefaults: defaults)
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let containerA = ContactAccountContainer(
      id: "container-a",
      name: "iCloud",
      type: .cardDAV,
      contactCount: 5
    )
    let containerB = ContactAccountContainer(
      id: "container-b",
      name: "Work",
      type: .exchange,
      contactCount: 4
    )
    store.containers = [containerA, containerB]

    let aFormatCard = makeTestCNContact(
      givenName: "Alice",
      familyName: "ContainerA",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550101")]
    )
    let aLondonBareCard = makeTestCNContact(
      givenName: "Arthur",
      familyName: "LondonA",
      phones: [(label: CNLabelPhoneNumberMobile, value: "020 7946 0958")]
    )
    let aDup1 = makeTestCNContact(
      givenName: "Aaron",
      familyName: "DupA",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0155")]
    )
    let aDup2 = makeTestCNContact(
      givenName: "Aaron",
      familyName: "DupA",
      phones: [(label: CNLabelHome, value: "+1 415-555-0155")]
    )
    let aGhost = makeTestCNContact()

    let bFormatCard = makeTestCNContact(
      givenName: "Bob",
      familyName: "ContainerB",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550202")]
    )
    let bDup1 = makeTestCNContact(
      givenName: "Bella",
      familyName: "DupB",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0266")]
    )
    let bDup2 = makeTestCNContact(
      givenName: "Bella",
      familyName: "DupB",
      phones: [(label: CNLabelHome, value: "+1 415-555-0266")]
    )
    let bGhost = makeTestCNContact()

    let recordsA =
      [aFormatCard, aLondonBareCard, aDup1, aDup2]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(aGhost)]
    let recordsB =
      [bFormatCard, bDup1, bDup2]
      .flatMap(makePhoneContacts)
      .map(StreamedContactRecord.phoneEntry)
      + [.phonelessContact(bGhost)]

    store.recordsByContainer = [
      containerA.id: recordsA,
      containerB.id: recordsB,
    ]
    store.allRecords = recordsA + recordsB

    // 1. init(loadOnInit: true) registers an active fetch session and marks isBusy synchronously.
    store.streamDelayNanoseconds = 30_000_000
    let initLoadedVM = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: true
    )
    #expect(initLoadedVM.isLoading)
    #expect(initLoadedVM.isBusy)
    #expect(await initLoadedVM.awaitPendingEvaluations())
    #expect(!initLoadedVM.isBusy)
    #expect(initLoadedVM.hasCompletedInitialLoad)
    store.streamDelayNanoseconds = 0

    // 2. Load Container A, trigger an in-flight country reevaluationTask ("GB"), and immediately
    // switch to Container B via setSelectedContainerID: old reevaluationTask is cancelled and
    // cleared synchronously, isBusy is immediately true, confirmation snapshots are gated, stale
    // Container A GB results never publish, and awaitPendingEvaluations / mutations wait for
    // Container B's scan.
    let viewModel = ContactListViewModel(
      contactStore: store,
      analytics: analytics,
      preferences: prefs,
      ignoredStore: ignoreStore,
      loadOnInit: false
    )
    viewModel.setSelectedContainerID(containerA.id)
    #expect(viewModel.isLoading)
    #expect(viewModel.isBusy)
    #expect(await viewModel.awaitPendingEvaluations())
    #expect(!viewModel.isBusy)

    let aGroupID = try #require(viewModel.duplicateGroups.first?.id)
    #expect(viewModel.countryCodeItems.first?.selectedCandidate.regionCode != "GB")
    #expect(viewModel.selectedCountryCodeCount == 0)

    store.streamDelayNanoseconds = 50_000_000
    viewModel.setDefaultCountryRegionCode("GB")
    let oldContainerReevalTask = try #require(viewModel.reevaluationTask)
    #expect(viewModel.isReevaluating)
    #expect(viewModel.isBusy)

    viewModel.setSelectedContainerID(containerB.id)
    #expect(viewModel.isLoading)
    #expect(!viewModel.isReevaluating)
    #expect(viewModel.reevaluationTask == nil)
    #expect(oldContainerReevalTask.isCancelled)
    #expect(viewModel.isBusy)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().isEmpty)
    #expect(viewModel.prepareSingleDuplicateMergeConfirmation(for: aGroupID) == nil)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().isEmpty)

    // Even after oldContainerReevalTask finishes unwinding, Container A's London number must never
    // publish a GB "+44" resolution while Container B's fetch is running.
    await oldContainerReevalTask.value
    #expect(viewModel.isLoading)
    #expect(viewModel.isBusy)
    #expect(viewModel.countryCodeItems.first?.selectedCandidate.regionCode != "GB")
    #expect(viewModel.selectedCountryCodeCount == 0)

    // Calling saveContacts() immediately without awaiting first suspends in awaitPendingEvaluations
    // until Container B finishes loading, formatting ONLY Container B's "+14155550202" card and
    // never Container A's "+14155550101" card.
    await viewModel.saveContacts()
    #expect(!viewModel.isBusy)
    #expect(!viewModel.isLoading)
    #expect(viewModel.countryCodeItems.isEmpty)
    #expect(store.savedFormattedBatches.count == 1)
    #expect(
      store.savedFormattedBatches[0].map(\.deviceContact.identifier) == [bFormatCard.identifier]
    )
    #expect(
      viewModel.duplicateGroups.flatMap(\.sourceContacts).map(\.identifier).sorted()
        == [bDup1.identifier, bDup2.identifier].sorted()
    )

    // Verify awaitPendingEvaluations() directly on setSelectedContainerID back to Container A,
    // including when an external refresh scan was just cancelled and is winding down.
    let transientScan = Task {
      await viewModel.getContacts()
    }
    while !viewModel.isLoading {
      await Task.yield()
    }

    transientScan.cancel()
    viewModel.setSelectedContainerID(containerA.id)
    #expect(viewModel.isLoading)
    #expect(viewModel.isBusy)
    #expect(await viewModel.awaitPendingEvaluations())
    #expect(!viewModel.isBusy)
    #expect(viewModel.selectedContainerID == containerA.id)
    #expect(viewModel.countryCodeItems.count == 1)
    #expect(viewModel.countryCodeItems.first?.selectedCandidate.regionCode == "GB")
    #expect(viewModel.selectedCountryCodeCount == 1)
    #expect(
      viewModel.countryCodeItems.first?.contact.deviceContact.identifier
        == aLondonBareCard.identifier
    )

    // 3. restoreIgnoredSuggestion(digest:) and restoreAllIgnoredSuggestions() synchronously gate
    // isBusy, preempt any in-flight reevaluationTask, block confirmation preparation, and suspend
    // awaitPendingEvaluations() until the restored items are reloaded.
    let formatToIgnore = try #require(viewModel.contactsNeedingFormatting.first)
    let ghostToIgnore = try #require(viewModel.incompleteCardItems.first)
    viewModel.ignoreFormatContact(formatToIgnore)
    viewModel.ignoreIncompleteCardItem(ghostToIgnore)
    #expect(viewModel.contactsNeedingFormatting.isEmpty)
    #expect(viewModel.incompleteCardItems.isEmpty)
    #expect(viewModel.activeIgnoredItems.count == 2)

    let formatIgnoreDigest = try #require(
      viewModel.activeIgnoredItems.first { item in
        return item.category == .formatNumbers
      }?.digest
    )

    viewModel.togglePinnedCountryRegionCode("DE")
    let preRestoreReevalTask = try #require(viewModel.reevaluationTask)
    #expect(viewModel.isReevaluating)

    viewModel.restoreIgnoredSuggestion(digest: formatIgnoreDigest)
    #expect(viewModel.isLoading)
    #expect(!viewModel.isReevaluating)
    #expect(viewModel.reevaluationTask == nil)
    #expect(preRestoreReevalTask.isCancelled)
    #expect(viewModel.isBusy)
    #expect(viewModel.prepareBatchDuplicateMergeConfirmation().isEmpty)
    #expect(await viewModel.awaitPendingEvaluations())
    #expect(!viewModel.isBusy)
    #expect(viewModel.contactsNeedingFormatting.count == 1)
    #expect(viewModel.incompleteCardItems.isEmpty)

    viewModel.togglePinnedCountryRegionCode("FR")
    let preRestoreAllReevalTask = try #require(viewModel.reevaluationTask)
    viewModel.restoreAllIgnoredSuggestions()
    #expect(viewModel.isLoading)
    #expect(!viewModel.isReevaluating)
    #expect(viewModel.reevaluationTask == nil)
    #expect(preRestoreAllReevalTask.isCancelled)
    #expect(viewModel.isBusy)
    #expect(viewModel.prepareBatchIncompleteRemovalConfirmation().isEmpty)

    // Calling awaitPendingEvaluations() immediately waits until the restored ghost card is back in
    // incompleteCardItems.
    #expect(await viewModel.awaitPendingEvaluations())
    #expect(!viewModel.isBusy)
    #expect(viewModel.incompleteCardItems.count == 1)
    #expect(viewModel.activeIgnoredItems.isEmpty)

    // 4. Missing-contact refresh path in prepareCNContactForDetailView(_:) also marks isBusy
    // synchronously and suspends awaitPendingEvaluations() until the refresh finishes.
    store.simulateMissingDetailContact = true
    viewModel.togglePinnedCountryRegionCode("IT")
    let preDetailMissingReevalTask = try #require(viewModel.reevaluationTask)
    let missingDetailResult = viewModel.prepareCNContactForDetailView(aFormatCard)
    #expect(missingDetailResult == nil)
    #expect(viewModel.operationErrorMessage != nil)
    #expect(viewModel.isLoading)
    #expect(!viewModel.isReevaluating)
    #expect(viewModel.reevaluationTask == nil)
    #expect(preDetailMissingReevalTask.isCancelled)
    #expect(viewModel.isBusy)
    #expect(await viewModel.awaitPendingEvaluations())
    #expect(!viewModel.isBusy)
    store.simulateMissingDetailContact = false
    store.streamDelayNanoseconds = 0
  }

  @Test
  func emojiSymbolAndPunctuationOnlyNamesAndPostalAddressesPreserveNonEmptyIdentityTokens()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0140")
      )
    ]
    let sharedEmail = [
      CNLabeledValue(label: CNLabelHome, value: "shared@cleandial.example" as NSString)
    ]

    func makeEmojiCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = [],
      emails: [CNLabeledValue<NSString>] = [],
      street: String? = nil,
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails
      if let street {
        let addr = CNMutablePostalAddress()
        addr.street = street
        mutable.postalAddresses = [
          CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
        ]
      }

      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Distinct emoji-named pairs sharing a phone or email ("❤️" + "🏠", "❤️" + "Alice Smith",
    // "❤️" + "Pizza Hut", and punctuation-only "???" + "Alice Smith") route to .needsReview
    // (unchecked) instead of .high, and never graft "Smith" onto "❤️" or "???".
    let heartCard = makeEmojiCard(givenName: "❤️", phones: sharedPhone, hasPhoto: true)
    let houseCard = makeEmojiCard(givenName: "🏠", phones: sharedPhone)
    let aliceSmithCard = makeEmojiCard(
      givenName: "Alice",
      familyName: "Smith",
      phones: sharedPhone
    )
    let pizzaHutCard = makeEmojiCard(
      contactType: .organization,
      organizationName: "Pizza Hut",
      phones: sharedPhone
    )
    let questionCard = makeEmojiCard(givenName: "???", phones: sharedPhone, hasPhoto: true)

    let heartVsHouseGroup = try #require(
      DuplicateDetector.detectGroups(from: [heartCard, houseCard], defaultRegionCode: "US").first
    )
    #expect(heartVsHouseGroup.confidence == .needsReview)
    #expect(!heartVsHouseGroup.isChecked)

    let heartVsAliceGroup = try #require(
      DuplicateDetector.detectGroups(from: [heartCard, aliceSmithCard], defaultRegionCode: "US")
        .first
    )
    #expect(heartVsAliceGroup.confidence == .needsReview)
    #expect(!heartVsAliceGroup.isChecked)
    #expect(heartVsAliceGroup.mergeOperation.survivorIdentifier == heartCard.identifier)
    #expect(heartVsAliceGroup.mergeOperation.survivorMutableContact.givenName == "❤️")
    #expect(heartVsAliceGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)
    #expect(heartVsAliceGroup.mergedPreview.displayName == "❤️")

    let heartVsPizzaHutGroup = try #require(
      DuplicateDetector.detectGroups(from: [heartCard, pizzaHutCard], defaultRegionCode: "US").first
    )
    #expect(heartVsPizzaHutGroup.confidence == .needsReview)
    #expect(!heartVsPizzaHutGroup.isChecked)
    #expect(heartVsPizzaHutGroup.reason == "Shared phone, business & person")

    let questionVsAliceGroup = try #require(
      DuplicateDetector.detectGroups(from: [questionCard, aliceSmithCard], defaultRegionCode: "US")
        .first
    )
    #expect(questionVsAliceGroup.confidence == .needsReview)
    #expect(!questionVsAliceGroup.isChecked)
    #expect(questionVsAliceGroup.mergeOperation.survivorIdentifier == questionCard.identifier)
    #expect(questionVsAliceGroup.mergeOperation.survivorMutableContact.givenName == "???")
    #expect(questionVsAliceGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)
    #expect(questionVsAliceGroup.mergedPreview.displayName == "???")

    // Distinct emoji nicknames, organization names, phonetic names, and non-alphabetic 1-character
    // emoji prefixes ("❤️ Smith" vs "❤️🏠 Smith") also route to .needsReview.
    let nickHeartEmail = makeEmojiCard(nickname: "❤️", emails: sharedEmail)
    let nickHouseEmail = makeEmojiCard(nickname: "🏠", emails: sharedEmail)
    let nickEmojiConflict = try #require(
      DuplicateDetector.detectGroups(
        from: [nickHeartEmail, nickHouseEmail],
        defaultRegionCode: "US"
      ).first
    )
    #expect(nickEmojiConflict.confidence == .needsReview)
    #expect(!nickEmojiConflict.isChecked)

    let orgPizza = makeEmojiCard(
      contactType: .organization,
      organizationName: "🍕",
      phones: sharedPhone
    )
    let orgHouse = makeEmojiCard(
      contactType: .organization,
      organizationName: "🏠",
      phones: sharedPhone
    )
    let orgEmojiConflict = try #require(
      DuplicateDetector.detectGroups(from: [orgPizza, orgHouse], defaultRegionCode: "US").first
    )
    #expect(orgEmojiConflict.confidence == .needsReview)
    #expect(!orgEmojiConflict.isChecked)

    let phoneticHeart = makeEmojiCard(phoneticGivenName: "❤️", phones: sharedPhone)
    let phoneticHouse = makeEmojiCard(phoneticGivenName: "🏠", phones: sharedPhone)
    let phoneticEmojiConflict = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticHeart, phoneticHouse],
        defaultRegionCode: "US"
      ).first
    )
    #expect(phoneticEmojiConflict.confidence == .needsReview)
    #expect(!phoneticEmojiConflict.isChecked)

    let heartSmith = makeEmojiCard(givenName: "❤️", familyName: "Smith", phones: sharedPhone)
    let heartHouseSmith = makeEmojiCard(
      givenName: "❤️🏠",
      familyName: "Smith",
      phones: sharedPhone
    )
    let nonInitialEmojiGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [heartSmith, heartHouseSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(nonInitialEmojiGroup.confidence == .needsReview)
    #expect(!nonInitialEmojiGroup.isChecked)

    // 2. Identical emoji-named pairs sharing a phone/email ("❤️" + "❤️", text-presentation "❤" +
    // emoji-presentation "❤️", and U+FE0E "❤︎" + U+FE0F "❤️") match as .exact -> .high, while
    // ordinary punctuation separators between words continue to fold normally.
    let heartDuplicate = makeEmojiCard(givenName: "❤️", phones: sharedPhone)
    let bareHeartCard = makeEmojiCard(givenName: "❤", phones: sharedPhone)
    let textHeartEmail = makeEmojiCard(givenName: "❤\u{FE0E}", emails: sharedEmail)
    let emojiHeartEmail = makeEmojiCard(givenName: "❤\u{FE0F}", emails: sharedEmail)

    let exactEmojiHeartGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [heartCard, heartDuplicate],
        defaultRegionCode: "US"
      ).first
    )
    #expect(exactEmojiHeartGroup.confidence == .high)
    #expect(exactEmojiHeartGroup.isChecked)

    let variationHeartGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [heartCard, bareHeartCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(variationHeartGroup.confidence == .high)
    #expect(variationHeartGroup.isChecked)

    let variationHeartEmailGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [textHeartEmail, emojiHeartEmail],
        defaultRegionCode: "US"
      ).first
    )
    #expect(variationHeartEmailGroup.confidence == .high)
    #expect(variationHeartEmailGroup.isChecked)

    let punctuatedNameA = makeEmojiCard(
      givenName: "Jean-Luc",
      familyName: "O'Connor",
      phones: sharedPhone
    )
    let punctuatedNameB = makeEmojiCard(
      givenName: "Jean Luc",
      familyName: "O’Connor",
      phones: sharedPhone
    )
    let punctuatedMatchGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [punctuatedNameA, punctuatedNameB],
        defaultRegionCode: "US"
      ).first
    )
    #expect(punctuatedMatchGroup.confidence == .high)
    #expect(punctuatedMatchGroup.isChecked)

    // 3. Distinct emoji/symbol/punctuation-only postal addresses produce distinct non-empty
    // canonicalPostalAddressSelectionKeys (never collapsing to "||||||") and are both preserved
    // during merging, while variation-selector-equivalent emoji addresses deduplicate cleanly.
    let addrHomeEmoji = CNMutablePostalAddress()
    addrHomeEmoji.street = "🏠"
    let addrPizzaEmoji = CNMutablePostalAddress()
    addrPizzaEmoji.street = "🍕"
    let addrBareHeart = CNMutablePostalAddress()
    addrBareHeart.street = "❤"
    let addrEmojiHeart = CNMutablePostalAddress()
    addrEmojiHeart.street = "❤️"
    let addrQuestions = CNMutablePostalAddress()
    addrQuestions.street = "???"

    let homeKey = ContactMerger.canonicalPostalAddressSelectionKey(
      addrHomeEmoji.copy() as! CNPostalAddress
    )
    let pizzaKey = ContactMerger.canonicalPostalAddressSelectionKey(
      addrPizzaEmoji.copy() as! CNPostalAddress
    )
    let bareHeartKey = ContactMerger.canonicalPostalAddressSelectionKey(
      addrBareHeart.copy() as! CNPostalAddress
    )
    let emojiHeartKey = ContactMerger.canonicalPostalAddressSelectionKey(
      addrEmojiHeart.copy() as! CNPostalAddress
    )
    let questionsKey = ContactMerger.canonicalPostalAddressSelectionKey(
      addrQuestions.copy() as! CNPostalAddress
    )

    #expect(homeKey != "||||||")
    #expect(pizzaKey != "||||||")
    #expect(questionsKey != "||||||")
    #expect(homeKey != pizzaKey)
    #expect(homeKey != questionsKey)
    #expect(bareHeartKey == emojiHeartKey)

    let emojiAddrCardA = makeEmojiCard(
      givenName: "Maya",
      familyName: "Lin",
      phones: sharedPhone,
      street: "🏠"
    )
    let emojiAddrCardB = makeEmojiCard(
      givenName: "Maya",
      familyName: "Lin",
      phones: sharedPhone,
      street: "🍕"
    )
    let mergedEmojiAddrGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [emojiAddrCardA, emojiAddrCardB],
        defaultRegionCode: "US"
      ).first
    )
    #expect(mergedEmojiAddrGroup.mergedPreview.addresses.count == 2)
    #expect(
      Set(mergedEmojiAddrGroup.mergedPreview.addresses.map(\.selectionKey))
        == Set([homeKey, pizzaKey])
    )
    #expect(
      mergedEmojiAddrGroup.mergeOperation.survivorMutableContact.postalAddresses.count == 2
    )
  }

  @Test
  func organizationCardsWithContactPersonFieldsCompareByOrganizationIdentityAndPreserveOrgTypeOnNamelessMerge()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0160")
      )
    ]
    let phoneA = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0161")
      )
    ]
    let phoneB = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0162")
      )
    ]
    let jpSharedPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0160")
      )
    ]

    func makeOrgRepCard(
      contactType: CNContactType,
      organizationName: String = "",
      phoneticOrganizationName: String = "",
      givenName: String = "",
      familyName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = [],
      emails: [(label: String?, value: String)] = []
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.organizationName = organizationName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { item in
        CNLabeledValue(label: item.label, value: item.value as NSString)
      }
      return mutable.copy() as! CNContact
    }

    // 1. Name-bucketing: two distinct .organization businesses ("Acme Plumbing" vs "Beta Electric")
    // listing the same contact person ("Bob Builder") without shared phone or email must NEVER be
    // paired as "Same name — verify same person", whereas two matching .organization businesses
    // ("Acme Plumbing") without shared phone/email still bucket by organization name.
    let acmeDiffPhone = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Acme Plumbing",
      givenName: "Bob",
      familyName: "Builder",
      phones: phoneA
    )
    let betaDiffPhone = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Beta Electric",
      givenName: "Bob",
      familyName: "Builder",
      phones: phoneB
    )
    #expect(
      DuplicateDetector.detectGroups(
        from: [acmeDiffPhone, betaDiffPhone],
        defaultRegionCode: "US"
      ).isEmpty
    )

    let acmeSecondBranch = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Acme Plumbing",
      givenName: "Bob",
      familyName: "Builder",
      phones: phoneB
    )
    let sameOrgNameOnlyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeDiffPhone, acmeSecondBranch],
        defaultRegionCode: "US"
      ).first
    )
    #expect(sameOrgNameOnlyGroup.confidence == .needsReview)
    #expect(!sameOrgNameOnlyGroup.isChecked)

    // 2. Shared phone/email: distinct .organization businesses ("Acme Plumbing" vs "Beta Electric")
    // or conflicting phoneticOrganizationName readings ("日本橋店" "ニホンバシテン" vs "ニッポンバシテン")
    // route to .needsReview (.distinctNames) even when contact-person fields match, and an
    // .organization card with contact-person fields paired with a .person card ("Bob Builder")
    // routes to .needsReview (.organizationAndPerson) instead of .high.
    let acmeShared = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Acme Plumbing",
      givenName: "Bob",
      familyName: "Builder",
      phones: sharedPhone
    )
    let betaShared = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Beta Electric",
      givenName: "Bob",
      familyName: "Builder",
      phones: sharedPhone
    )
    let distinctOrgsSameRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeShared, betaShared],
        defaultRegionCode: "US"
      ).first
    )
    #expect(distinctOrgsSameRepGroup.confidence == .needsReview)
    #expect(!distinctOrgsSameRepGroup.isChecked)
    #expect(distinctOrgsSameRepGroup.reason == "Shared phone, different names")

    let nihonbashiWithRep = makeOrgRepCard(
      contactType: .organization,
      organizationName: "日本橋店",
      phoneticOrganizationName: "ニホンバシテン",
      givenName: "太郎",
      familyName: "山田",
      phones: jpSharedPhone
    )
    let nipponbashiWithRep = makeOrgRepCard(
      contactType: .organization,
      organizationName: "日本橋店",
      phoneticOrganizationName: "ニッポンバシテン",
      givenName: "太郎",
      familyName: "山田",
      phones: jpSharedPhone
    )
    let conflictingPhoneticOrgSameRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [nihonbashiWithRep, nipponbashiWithRep],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingPhoneticOrgSameRepGroup.confidence == .needsReview)
    #expect(!conflictingPhoneticOrgSameRepGroup.isChecked)
    #expect(conflictingPhoneticOrgSameRepGroup.reason == "Shared phone, different names")

    let bobPersonShared = makeOrgRepCard(
      contactType: .person,
      organizationName: "Acme Plumbing",
      givenName: "Bob",
      familyName: "Builder",
      phones: sharedPhone
    )
    let orgRepVsPersonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeShared, bobPersonShared],
        defaultRegionCode: "US"
      ).first
    )
    #expect(orgRepVsPersonGroup.confidence == .needsReview)
    #expect(!orgRepVsPersonGroup.isChecked)
    #expect(orgRepVsPersonGroup.reason == "Shared phone, business & person")

    // Phonetic-only .organization card with contact-person fields vs .person card also routes to
    // .organizationAndPerson (.needsReview).
    let phoneticOnlyOrgWithRep = makeOrgRepCard(
      contactType: .organization,
      phoneticOrganizationName: "アクメ",
      givenName: "Bob",
      familyName: "Builder",
      phones: sharedPhone
    )
    let phoneticOrgRepVsPersonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticOnlyOrgWithRep, bobPersonShared],
        defaultRegionCode: "US"
      ).first
    )
    #expect(phoneticOrgRepVsPersonGroup.confidence == .needsReview)
    #expect(!phoneticOrgRepVsPersonGroup.isChecked)
    #expect(phoneticOrgRepVsPersonGroup.reason == "Shared phone, business & person")

    // Same .organization company with conflicting contact persons ("Alice" vs "Bob") sharing a
    // switchboard phone also routes to .needsReview, while matching .organization + rep merges at
    // .high.
    let acmeAliceRepShared = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Acme Plumbing",
      givenName: "Alice",
      familyName: "Smith",
      phones: sharedPhone
    )
    let sameOrgDifferentRepsGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeShared, acmeAliceRepShared],
        defaultRegionCode: "US"
      ).first
    )
    #expect(sameOrgDifferentRepsGroup.confidence == .needsReview)
    #expect(!sameOrgDifferentRepsGroup.isChecked)

    let acmeDuplicateShared = makeOrgRepCard(
      contactType: .organization,
      organizationName: "Acme Plumbing",
      givenName: "Bob",
      familyName: "Builder",
      phones: sharedPhone,
      emails: [(label: CNLabelWork, value: "dispatch@acme.example")]
    )
    let exactOrgWithRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeShared, acmeDuplicateShared],
        defaultRegionCode: "US"
      ).first
    )
    #expect(exactOrgWithRepGroup.confidence == .high)
    #expect(exactOrgWithRepGroup.isChecked)
    #expect(
      exactOrgWithRepGroup.mergeOperation.survivorMutableContact.contactType == .organization
    )
    #expect(exactOrgWithRepGroup.mergedPreview.displayName == "Acme Plumbing")

    // 3. Merging a completely nameless default .person card into an .organization survivor
    // ("Acme Plumbing" with rep "Bob Builder") merges at .high and preserves
    // merged.contactType == .organization ("Acme Plumbing") without flipping to .person.
    let namelessDefaultPersonCard = makeOrgRepCard(
      contactType: .person,
      phones: sharedPhone,
      emails: [(label: CNLabelWork, value: "billing@acme.example")]
    )
    let orgWithRepPlusNamelessGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeShared, namelessDefaultPersonCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(orgWithRepPlusNamelessGroup.confidence == .high)
    #expect(orgWithRepPlusNamelessGroup.isChecked)
    #expect(
      orgWithRepPlusNamelessGroup.mergeOperation.survivorIdentifier == acmeShared.identifier
    )
    let mergedOrgSurvivor = orgWithRepPlusNamelessGroup.mergeOperation.survivorMutableContact
    #expect(mergedOrgSurvivor.contactType == .organization)
    #expect(mergedOrgSurvivor.organizationName == "Acme Plumbing")
    #expect(mergedOrgSurvivor.givenName == "Bob")
    #expect(mergedOrgSurvivor.familyName == "Builder")
    #expect(orgWithRepPlusNamelessGroup.mergedPreview.displayName == "Acme Plumbing")
    #expect(orgWithRepPlusNamelessGroup.mergedPreview.automaticDisplayName == "Acme Plumbing")
  }

  @Test
  func nonGivenFamilyPersonCardsDetectOrganizationAndComponentConflictsWhilePreservingEnrichment()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0175")
      )
    ]
    let sharedEmail = [
      CNLabeledValue(label: CNLabelHome, value: "household@cleandial.example" as NSString)
    ]

    func makePartialPersonCard(
      contactType: CNContactType = .person,
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      organizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = [],
      emails: [CNLabeledValue<NSString>] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Any .person card carrying nickname, middleName, namePrefix, or nameSuffix paired with an
    // .organization card (or org-only .person card) routes to .organizationAndPerson (.needsReview)
    // rather than .oneEmpty -> .high.
    let connorOrg = makePartialPersonCard(
      contactType: .organization,
      organizationName: "Connor Security",
      phones: sharedPhone
    )
    let connorOrgTypedAsPerson = makePartialPersonCard(
      contactType: .person,
      organizationName: "Connor Security",
      phones: sharedPhone
    )
    let nonGivenFamilyPersonCards = [
      makePartialPersonCard(nickname: "Mom", phones: sharedPhone),
      makePartialPersonCard(middleName: "Marie", phones: sharedPhone),
      makePartialPersonCard(namePrefix: "Dr.", phones: sharedPhone),
      makePartialPersonCard(nameSuffix: "Jr.", phones: sharedPhone),
    ]

    for personCard in nonGivenFamilyPersonCards {
      for orgCard in [connorOrg, connorOrgTypedAsPerson] {
        let group = try #require(
          DuplicateDetector.detectGroups(
            from: [personCard, orgCard],
            defaultRegionCode: "US"
          ).first
        )
        #expect(group.confidence == .needsReview)
        #expect(!group.isChecked)
        #expect(group.reason == "Shared phone, business & person")
      }
    }

    // 2. Conflicting non-given/family person components route shared-phone and shared-email pairs
    // to .needsReview (unchecked) instead of .bothEmpty / .oneEmpty -> .high.
    let marieOnly = makePartialPersonCard(
      middleName: "Marie",
      phones: sharedPhone,
      hasPhoto: true
    )
    let elizabethOnly = makePartialPersonCard(middleName: "Elizabeth", phones: sharedPhone)
    let johnRobertSmith = makePartialPersonCard(
      givenName: "John",
      middleName: "Robert",
      familyName: "Smith",
      phones: sharedPhone
    )
    let johnPlainSmith = makePartialPersonCard(
      givenName: "John",
      familyName: "Smith",
      phones: sharedPhone
    )

    let middleVsMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [marieOnly, elizabethOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(middleVsMiddleGroup.confidence == .needsReview)
    #expect(!middleVsMiddleGroup.isChecked)

    let middleVsFullConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [marieOnly, johnRobertSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(middleVsFullConflictGroup.confidence == .needsReview)
    #expect(!middleVsFullConflictGroup.isChecked)

    let middleVsUnmatchedFullGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [marieOnly, johnPlainSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(middleVsUnmatchedFullGroup.confidence == .needsReview)
    #expect(!middleVsUnmatchedFullGroup.isChecked)
    #expect(middleVsUnmatchedFullGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(middleVsUnmatchedFullGroup.mergeOperation.survivorMutableContact.middleName == "Marie")
    #expect(middleVsUnmatchedFullGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)

    // Suffix conflicts: "Jr." vs "Sr.", "Jr." vs "Robert Smith Sr.", "Bobby Jr." vs "Bobby Sr.",
    // and "Rob Jr." vs "Rob Smith Sr.".
    let jrOnly = makePartialPersonCard(nameSuffix: "Jr.", phones: sharedPhone)
    let srOnly = makePartialPersonCard(nameSuffix: "Sr.", phones: sharedPhone)
    let robertSmithSr = makePartialPersonCard(
      givenName: "Robert",
      familyName: "Smith",
      nameSuffix: "Sr.",
      phones: sharedPhone
    )
    let bobbyJrNick = makePartialPersonCard(
      nameSuffix: "Jr.",
      nickname: "Bobby",
      phones: sharedPhone
    )
    let bobbySrNick = makePartialPersonCard(
      nameSuffix: "Sr.",
      nickname: "Bobby",
      phones: sharedPhone
    )
    let robJrNick = makePartialPersonCard(
      nameSuffix: "Jr.",
      nickname: "Rob",
      phones: sharedPhone
    )
    let robJrGiven = makePartialPersonCard(
      givenName: "Rob",
      nameSuffix: "Jr.",
      phones: sharedPhone
    )
    let robSmithSr = makePartialPersonCard(
      givenName: "Rob",
      familyName: "Smith",
      nameSuffix: "Sr.",
      phones: sharedPhone
    )

    for (lhs, rhs) in [
      (jrOnly, srOnly),
      (jrOnly, robertSmithSr),
      (bobbyJrNick, bobbySrNick),
      (robJrNick, robSmithSr),
      (robJrGiven, robSmithSr),
    ] {
      let group = try #require(
        DuplicateDetector.detectGroups(from: [lhs, rhs], defaultRegionCode: "US").first
      )
      #expect(group.confidence == .needsReview)
      #expect(!group.isChecked)
    }

    // Prefix conflicts ("Dr." vs "Mr.") and nickname-only conflicts ("Mom" vs "Dad").
    let drOnlyEmail = makePartialPersonCard(namePrefix: "Dr.", emails: sharedEmail)
    let mrOnlyEmail = makePartialPersonCard(namePrefix: "Mr.", emails: sharedEmail)
    let prefixConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drOnlyEmail, mrOnlyEmail],
        defaultRegionCode: "US"
      ).first
    )
    #expect(prefixConflictGroup.confidence == .needsReview)
    #expect(!prefixConflictGroup.isChecked)

    let momOnlyEmail = makePartialPersonCard(nickname: "Mom", emails: sharedEmail)
    let dadOnlyEmail = makePartialPersonCard(nickname: "Dad", emails: sharedEmail)
    let nicknameConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [momOnlyEmail, dadOnlyEmail],
        defaultRegionCode: "US"
      ).first
    )
    #expect(nicknameConflictGroup.confidence == .needsReview)
    #expect(!nicknameConflictGroup.isChecked)

    // 3. Compatible enrichment cases ("John Smith" + "John M. Smith", "Rob" + "Rob Smith",
    // "Rob Jr." + "Rob Smith Jr.", "Marie" + "Sarah Marie Smith") remain .high compatible, while
    // one-sided generational suffix ("Rob" vs "Rob Smith Jr.") stays .needsReview without grafting.
    let johnMSmith = makePartialPersonCard(
      givenName: "John",
      middleName: "M.",
      familyName: "Smith",
      phones: sharedPhone
    )
    let johnMiddleEnrichGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [johnPlainSmith, johnMSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(johnMiddleEnrichGroup.confidence == .high)
    #expect(johnMiddleEnrichGroup.isChecked)
    #expect(johnMiddleEnrichGroup.mergeOperation.survivorMutableContact.middleName == "M.")

    let robNickOnly = makePartialPersonCard(nickname: "Rob", phones: sharedPhone, hasPhoto: true)
    let robSmith = makePartialPersonCard(
      givenName: "Rob",
      familyName: "Smith",
      phones: sharedPhone
    )
    let robNickEnrichGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [robNickOnly, robSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(robNickEnrichGroup.confidence == .high)
    #expect(robNickEnrichGroup.isChecked)
    #expect(robNickEnrichGroup.mergeOperation.survivorMutableContact.givenName == "Rob")
    #expect(robNickEnrichGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
    #expect(robNickEnrichGroup.mergeOperation.survivorMutableContact.nickname == "Rob")

    let robNickJrPhoto = makePartialPersonCard(
      nameSuffix: "Jr.",
      nickname: "Rob",
      phones: sharedPhone,
      hasPhoto: true
    )
    let robSmithJr = makePartialPersonCard(
      givenName: "Rob",
      familyName: "Smith",
      nameSuffix: "Jr.",
      phones: sharedPhone
    )
    let robJrDonorEnrichGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [robNickJrPhoto, robSmithJr],
        defaultRegionCode: "US"
      ).first
    )
    #expect(robJrDonorEnrichGroup.confidence == .high)
    #expect(robJrDonorEnrichGroup.isChecked)
    #expect(robJrDonorEnrichGroup.mergeOperation.survivorMutableContact.givenName == "Rob")
    #expect(robJrDonorEnrichGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
    #expect(robJrDonorEnrichGroup.mergeOperation.survivorMutableContact.nameSuffix == "Jr.")

    let robOneSidedJrGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [robNickOnly, robSmithJr],
        defaultRegionCode: "US"
      ).first
    )
    #expect(robOneSidedJrGroup.confidence == .needsReview)
    #expect(!robOneSidedJrGroup.isChecked)
    #expect(robOneSidedJrGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(robOneSidedJrGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)
    #expect(robOneSidedJrGroup.mergeOperation.survivorMutableContact.nameSuffix.isEmpty)

    let sarahMarieSmith = makePartialPersonCard(
      givenName: "Sarah",
      middleName: "Marie",
      familyName: "Smith",
      phones: sharedPhone
    )
    let marieCompatibleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [marieOnly, sarahMarieSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(marieCompatibleGroup.confidence == .high)
    #expect(marieCompatibleGroup.isChecked)
    #expect(marieCompatibleGroup.mergeOperation.survivorMutableContact.givenName == "Sarah")
    #expect(marieCompatibleGroup.mergeOperation.survivorMutableContact.middleName == "Marie")
    #expect(marieCompatibleGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
  }

  @Test
  func previousFamilyNameIntegratesAcrossDuplicateDetectionSurvivorshipWinningNameAndPhoneticReconciliation()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0192")
      )
    ]
    let jpSharedPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0192")
      )
    ]
    let recorder = PartialKeyViolationRecorder()
    let fullKeys: Set<String> = [
      CNContactTypeKey,
      CNContactNamePrefixKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactPreviousFamilyNameKey,
      CNContactNameSuffixKey,
      CNContactNicknameKey,
      CNContactOrganizationNameKey,
      CNContactDepartmentNameKey,
      CNContactJobTitleKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactPhoneNumbersKey,
      CNContactEmailAddressesKey,
      CNContactImageDataKey,
      CNContactImageDataAvailableKey,
      CNContactThumbnailImageDataKey,
    ]

    func makePrevFamilyCard(
      id: String = UUID().uuidString,
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let photoData: Data?
      if hasPhoto {
        photoData = Data([0x89, 0x50, 0x4E, 0x47])
      } else {
        photoData = nil
      }

      return PartialKeySpyMutableContact(
        customIdentifier: id,
        availableKeys: fullKeys,
        backing: PartialKeyContactBacking(
          contactType: contactType,
          givenName: givenName,
          familyName: familyName,
          previousFamilyName: previousFamilyName,
          nickname: nickname,
          organizationName: organizationName,
          phoneticGivenName: phoneticGivenName,
          phoneticFamilyName: phoneticFamilyName,
          phoneticOrganizationName: phoneticOrganizationName,
          imageData: photoData,
          thumbnailImageData: photoData,
          imageDataAvailable: hasPhoto,
          phoneNumbers: phones
        ),
        recorder: recorder
      )
    }

    // 1. Conflicting previousFamilyName values ("Jane Doe" [Smith] vs "Jane Doe" [Johnson], and
    // previousFamilyName-only "Bouvier" vs "Simpson") route to .needsReview rather than .high,
    // while one-sided compatible enrichment ("Jane Doe" [Smith] + "Jane Doe" []) remains .high.
    let janeSmithMaiden = makePrevFamilyCard(
      givenName: "Jane",
      familyName: "Doe",
      previousFamilyName: "Smith",
      phones: sharedPhone
    )
    let janeJohnsonMaiden = makePrevFamilyCard(
      givenName: "Jane",
      familyName: "Doe",
      previousFamilyName: "Johnson",
      phones: sharedPhone
    )
    let conflictingJaneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [janeSmithMaiden, janeJohnsonMaiden],
        defaultRegionCode: "US"
      ).first
    )
    #expect(conflictingJaneGroup.confidence == .needsReview)
    #expect(!conflictingJaneGroup.isChecked)

    let janePlain = makePrevFamilyCard(
      givenName: "Jane",
      familyName: "Doe",
      phones: sharedPhone
    )
    let compatibleJaneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [janeSmithMaiden, janePlain],
        defaultRegionCode: "US"
      ).first
    )
    #expect(compatibleJaneGroup.confidence == .high)
    #expect(compatibleJaneGroup.isChecked)
    #expect(
      compatibleJaneGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Smith"
    )

    let bouvierOnly = makePrevFamilyCard(
      id: "zzzz-bouvier",
      previousFamilyName: "Bouvier",
      phones: sharedPhone
    )
    let simpsonPrevOnly = makePrevFamilyCard(
      id: "aaaa-simpson-prev",
      previousFamilyName: "Simpson",
      phones: sharedPhone
    )
    let bouvierVsSimpsonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [bouvierOnly, simpsonPrevOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(bouvierVsSimpsonGroup.confidence == .needsReview)
    #expect(!bouvierVsSimpsonGroup.isChecked)

    // Partial-key CNContact without CNContactPreviousFamilyNameKey fetched never throws.
    let partialNoPrevKey = PartialKeySpyMutableContact(
      customIdentifier: "partial-no-prev",
      availableKeys: fullKeys.subtracting([CNContactPreviousFamilyNameKey]),
      backing: PartialKeyContactBacking(
        givenName: "Jane",
        familyName: "Doe",
        phoneNumbers: sharedPhone
      ),
      recorder: recorder
    )
    let partialPrevGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [partialNoPrevKey, janeSmithMaiden],
        defaultRegionCode: "US"
      ).first
    )
    #expect(partialPrevGroup.confidence == .high)

    // 2. previousFamilyName-only ("Bouvier") + .organization ("Acme") routes to
    // .organizationAndPerson (.needsReview), and previousFamilyName-only ("Bouvier") +
    // phonetic-only ("ヤマダ タロウ" / "タナカ" / "ソニー") routes to .needsReview.
    let acmeOrg = makePrevFamilyCard(
      contactType: .organization,
      organizationName: "Acme",
      phones: sharedPhone
    )
    let bouvierVsOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [bouvierOnly, acmeOrg],
        defaultRegionCode: "US"
      ).first
    )
    #expect(bouvierVsOrgGroup.confidence == .needsReview)
    #expect(!bouvierVsOrgGroup.isChecked)
    #expect(bouvierVsOrgGroup.reason == "Shared phone, business & person")

    let phoneticYamadaTaro = makePrevFamilyCard(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: jpSharedPhone
    )
    let phoneticTanaka = makePrevFamilyCard(
      id: "0000-tanaka",
      phoneticFamilyName: "タナカ",
      phones: jpSharedPhone
    )
    let bouvierJP = makePrevFamilyCard(
      id: "zzzz-bouvier-jp",
      previousFamilyName: "Bouvier",
      phones: jpSharedPhone
    )
    for phoneticCard in [phoneticYamadaTaro, phoneticTanaka] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [bouvierJP, phoneticCard],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(group.confidence == .needsReview)
      #expect(!group.isChecked)
    }

    // 3. Survivorship scoring, donor gating, Winning Name 1:1 parity, and phonetic reconciliation:
    // - previousFamilyName-only card ("zzzz-bouvier") outscores an otherwise identical nameless
    //   card ("0000-nameless").
    let namelessEarly = makePrevFamilyCard(id: "0000-nameless", phones: sharedPhone)
    let rankedWithNameless = ContactMerger.rankContactsForSurvivorship(
      [namelessEarly, bouvierOnly]
    )
    #expect(rankedWithNameless.first?.identifier == bouvierOnly.identifier)

    // - previousFamilyName-only survivor with photo ("Bouvier") + unrelated "Homer Simpson"
    //   routes to .needsReview and does NOT graft "Homer Simpson" onto "Bouvier".
    let bouvierWithPhoto = makePrevFamilyCard(
      id: "bouvier-photo",
      previousFamilyName: "Bouvier",
      phones: sharedPhone,
      hasPhoto: true
    )
    let homerSimpson = makePrevFamilyCard(
      givenName: "Homer",
      familyName: "Simpson",
      phones: sharedPhone
    )
    let bouvierVsHomerGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [bouvierWithPhoto, homerSimpson],
        defaultRegionCode: "US"
      ).first
    )
    #expect(bouvierVsHomerGroup.confidence == .needsReview)
    #expect(!bouvierVsHomerGroup.isChecked)
    #expect(bouvierVsHomerGroup.mergeOperation.survivorIdentifier == bouvierWithPhoto.identifier)
    #expect(bouvierVsHomerGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(bouvierVsHomerGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)
    #expect(
      bouvierVsHomerGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Bouvier"
    )
    #expect(bouvierVsHomerGroup.mergedPreview.displayName == "Bouvier")

    // - selectableIdentityName supports previousFamilyName-only cards ("Bouvier") and Winning Name
    //   selection maintains 1:1 parity with Contact.resolvedIdentityName even when paired with a
    //   rich person+org+nickname card.
    #expect(ContactMerger.selectableIdentityName(for: bouvierOnly) == "Bouvier")
    #expect(
      ContactMerger.selectableIdentityName(for: bouvierOnly)
        == Contact.resolvedIdentityName(for: bouvierOnly)
    )

    let richPersonWithOrgAndNick = makePrevFamilyCard(
      id: "0000-rich-homer",
      givenName: "Homer",
      familyName: "Simpson",
      nickname: "Homie",
      organizationName: "Springfield Nuclear",
      phones: sharedPhone,
      hasPhoto: true
    )
    let homerVsBouvierGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [richPersonWithOrgAndNick, bouvierOnly],
        defaultRegionCode: "US"
      ).first
    )
    let distinctSelectableCards = DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
      from: homerVsBouvierGroup.sourceSummaries
    )
    #expect(distinctSelectableCards.count == 2)
    #expect(
      Set(distinctSelectableCards.compactMap(\.selectableName))
        == Set(["Homer Simpson", "Bouvier"])
    )

    var pickBouvierName = DuplicateMergeCustomization()
    pickBouvierName.preferredNameSourceID = bouvierOnly.identifier
    let bouvierWonGroup = ContactMerger.rebuildDuplicateGroup(
      homerVsBouvierGroup,
      with: pickBouvierName,
      defaultRegionCode: "US"
    )
    #expect(bouvierWonGroup.mergedPreview.displayName == "Bouvier")
    let bouvierWonContact = bouvierWonGroup.mergeOperation.survivorMutableContact
    #expect(bouvierWonContact.contactType == .person)
    #expect(bouvierWonContact.previousFamilyName == "Bouvier")
    #expect(bouvierWonContact.givenName.isEmpty)
    #expect(bouvierWonContact.familyName.isEmpty)
    #expect(bouvierWonContact.nickname.isEmpty)
    #expect(bouvierWonContact.organizationName.isEmpty)
    #expect(
      Contact.resolvedIdentityName(for: bouvierWonContact.copy() as! CNContact) == "Bouvier"
    )

    // - Merging "Smith" (previousFamilyName-only) with "タナカ" (phonetic-only) in EITHER
    //   survivorship order never produces a hybrid card displaying "Smith" with unrelated
    //   phoneticFamilyName = "タナカ".
    let smithPrevOnly = makePrevFamilyCard(
      id: "zzzz-smith-prev",
      previousFamilyName: "Smith",
      phones: jpSharedPhone
    )
    let smithBeatsTanakaGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithPrevOnly, phoneticTanaka],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(smithBeatsTanakaGroup.confidence == .needsReview)
    #expect(
      smithBeatsTanakaGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Smith"
    )
    #expect(
      smithBeatsTanakaGroup.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty
    )
    #expect(smithBeatsTanakaGroup.mergedPreview.displayName == "Smith")

    let tanakaWithPhoto = makePrevFamilyCard(
      id: "0000-tanaka-photo",
      phoneticFamilyName: "タナカ",
      phones: jpSharedPhone,
      hasPhoto: true
    )
    let tanakaPhotoVsSmithGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [tanakaWithPhoto, smithPrevOnly],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(tanakaPhotoVsSmithGroup.confidence == .needsReview)
    #expect(
      tanakaPhotoVsSmithGroup.mergeOperation.survivorIdentifier == tanakaWithPhoto.identifier
    )
    #expect(
      tanakaPhotoVsSmithGroup.mergeOperation.survivorMutableContact.previousFamilyName.isEmpty
    )
    #expect(
      tanakaPhotoVsSmithGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "タナカ"
    )
    #expect(tanakaPhotoVsSmithGroup.mergedPreview.displayName == "タナカ")

    var pickSmithOverTanaka = DuplicateMergeCustomization()
    pickSmithOverTanaka.preferredNameSourceID = smithPrevOnly.identifier
    let smithChosenOverTanaka = ContactMerger.rebuildDuplicateGroup(
      tanakaPhotoVsSmithGroup,
      with: pickSmithOverTanaka,
      defaultRegionCode: "JP"
    )
    #expect(
      smithChosenOverTanaka.mergeOperation.survivorMutableContact.previousFamilyName == "Smith"
    )
    #expect(
      smithChosenOverTanaka.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty
    )
    #expect(smithChosenOverTanaka.mergedPreview.displayName == "Smith")
    #expect(recorder.violations.isEmpty)
  }

  @Test
  func automaticMergeClearsOrphanPhoneticSurvivorFieldsAndNormalizesContactTypeSymmetricallyInParityWithWinningName()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0198")
      )
    ]

    func makeMergeCard(
      contactType: CNContactType,
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = jpPhone
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    func assertAutomaticMatchesWinningName(
      survivor: CNContact,
      donor: CNContact,
      expectedContactType: CNContactType
    ) throws {
      let autoGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [survivor, donor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(autoGroup.mergeOperation.survivorIdentifier == survivor.identifier)

      var pickDonor = DuplicateMergeCustomization()
      pickDonor.preferredNameSourceID = donor.identifier
      let explicitGroup = ContactMerger.rebuildDuplicateGroup(
        autoGroup,
        with: pickDonor,
        defaultRegionCode: "JP"
      )

      let autoMerged = autoGroup.mergeOperation.survivorMutableContact
      let explicitMerged = explicitGroup.mergeOperation.survivorMutableContact

      #expect(autoMerged.contactType == expectedContactType)
      #expect(explicitMerged.contactType == expectedContactType)
      #expect(autoGroup.mergedPreview.displayName == explicitGroup.mergedPreview.displayName)
      #expect(
        autoGroup.mergedPreview.automaticDisplayName == explicitGroup.mergedPreview.displayName
      )
      #expect(autoMerged.namePrefix == explicitMerged.namePrefix)
      #expect(autoMerged.givenName == explicitMerged.givenName)
      #expect(autoMerged.middleName == explicitMerged.middleName)
      #expect(autoMerged.familyName == explicitMerged.familyName)
      #expect(autoMerged.previousFamilyName == explicitMerged.previousFamilyName)
      #expect(autoMerged.nameSuffix == explicitMerged.nameSuffix)
      #expect(autoMerged.nickname == explicitMerged.nickname)
      #expect(autoMerged.organizationName == explicitMerged.organizationName)
      #expect(autoMerged.phoneticGivenName == explicitMerged.phoneticGivenName)
      #expect(autoMerged.phoneticMiddleName == explicitMerged.phoneticMiddleName)
      #expect(autoMerged.phoneticFamilyName == explicitMerged.phoneticFamilyName)
      #expect(autoMerged.phoneticOrganizationName == explicitMerged.phoneticOrganizationName)
    }

    // 1. Both .person-typed and .organization-typed phonetic-only organization survivors ("ソニー"
    // with photo) preserve phoneticOrganizationName = "ソニー" and normalize/keep contactType =
    // .organization against standalone .person donors ("佐藤 花子", nickname "ママ",
    // previousFamilyName "Smith", middleName "Marie", prefix "Dr.", suffix "Jr.") until Winning
    // Name picks the person card—while a truly nameless .organization survivor absorbs primary or
    // phonetic-only .person donors in 1:1 parity with Winning Name.
    let personTypedPhoneticSonyPhoto = makeMergeCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )
    let phoneticSonyOrgPhoto = makeMergeCard(
      contactType: .organization,
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )
    let namelessOrgPhoto = makeMergeCard(
      contactType: .organization,
      hasPhoto: true
    )
    let satoHanako = makeMergeCard(
      contactType: .person,
      givenName: "花子",
      familyName: "佐藤"
    )
    let mamaNickname = makeMergeCard(
      contactType: .person,
      nickname: "ママ"
    )
    let smithPrevFamily = makeMergeCard(
      contactType: .person,
      previousFamilyName: "Smith"
    )
    let marieMiddle = makeMergeCard(
      contactType: .person,
      middleName: "Marie"
    )
    let drPrefix = makeMergeCard(
      contactType: .person,
      namePrefix: "Dr."
    )
    let jrSuffix = makeMergeCard(
      contactType: .person,
      nameSuffix: "Jr."
    )
    let phoneticYamadaPerson = makeMergeCard(
      contactType: .person,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )

    for personDonor in [
      satoHanako,
      mamaNickname,
      smithPrevFamily,
      marieMiddle,
      drPrefix,
      jrSuffix,
    ] {
      try assertAutomaticMatchesWinningName(
        survivor: namelessOrgPhoto,
        donor: personDonor,
        expectedContactType: .person
      )

      for phoneticOrgSurvivor in [personTypedPhoneticSonyPhoto, phoneticSonyOrgPhoto] {
        let orgSurvivorGroup = try #require(
          DuplicateDetector.detectGroups(
            from: [phoneticOrgSurvivor, personDonor],
            defaultRegionCode: "JP"
          ).first
        )
        #expect(orgSurvivorGroup.confidence == .needsReview)
        let preservedOrgMerged = orgSurvivorGroup.mergeOperation.survivorMutableContact
        #expect(preservedOrgMerged.contactType == .organization)
        #expect(preservedOrgMerged.phoneticOrganizationName == "ソニー")

        var pickPersonOverSony = DuplicateMergeCustomization()
        pickPersonOverSony.preferredNameSourceID = personDonor.identifier
        let personWonOverSony = ContactMerger.rebuildDuplicateGroup(
          orgSurvivorGroup,
          with: pickPersonOverSony,
          defaultRegionCode: "JP"
        ).mergeOperation.survivorMutableContact
        #expect(personWonOverSony.contactType == .person)
        #expect(personWonOverSony.phoneticOrganizationName.isEmpty)
      }
    }

    let namelessOrgPlusPhoneticPerson = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessOrgPhoto, phoneticYamadaPerson],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(
      namelessOrgPlusPhoneticPerson.mergeOperation.survivorIdentifier
        == namelessOrgPhoto.identifier
    )
    #expect(
      namelessOrgPlusPhoneticPerson.mergeOperation.survivorMutableContact.contactType == .person
    )
    #expect(
      namelessOrgPlusPhoneticPerson.mergeOperation.survivorMutableContact.phoneticFamilyName
        == "ヤマダ"
    )
    #expect(
      namelessOrgPlusPhoneticPerson.mergeOperation.survivorMutableContact.phoneticGivenName
        == "タロウ"
    )

    // 2. Phonetic-only .person survivor ("ヤマダ タロウ" with photo) preserves its phonetic .person
    // identity against unverified nickname "ママ" or primary .organization ("ソニー株式会社") until
    // Winning Name explicitly picks the donor (clearing overridden person phonetics), while a
    // truly nameless .person survivor (with photo) absorbs nickname "ママ" and primary or
    // phonetic-only .organization ("ソニー株式会社" / "ソニー") in 1:1 parity with Winning Name.
    let phoneticYamadaPersonPhoto = makeMergeCard(
      contactType: .person,
      phoneticGivenName: "タロウ",
      phoneticMiddleName: "ケイ",
      phoneticFamilyName: "ヤマダ",
      hasPhoto: true
    )
    let namelessPersonPhoto = makeMergeCard(
      contactType: .person,
      hasPhoto: true
    )
    let sonyPrimaryOrg = makeMergeCard(
      contactType: .organization,
      organizationName: "ソニー株式会社"
    )
    let sonyPhoneticOrg = makeMergeCard(
      contactType: .organization,
      phoneticOrganizationName: "ソニー"
    )

    try assertAutomaticMatchesWinningName(
      survivor: namelessPersonPhoto,
      donor: mamaNickname,
      expectedContactType: .person
    )

    let yamadaVsMamaGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticYamadaPersonPhoto, mamaNickname],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(yamadaVsMamaGroup.confidence == .needsReview)
    let yamadaPlusMama = yamadaVsMamaGroup.mergeOperation.survivorMutableContact
    #expect(yamadaPlusMama.contactType == .person)
    #expect(yamadaPlusMama.nickname.isEmpty)
    #expect(yamadaPlusMama.phoneticGivenName == "タロウ")
    #expect(yamadaPlusMama.phoneticMiddleName == "ケイ")
    #expect(yamadaPlusMama.phoneticFamilyName == "ヤマダ")

    var pickMamaOverYamada = DuplicateMergeCustomization()
    pickMamaOverYamada.preferredNameSourceID = mamaNickname.identifier
    let mamaChosenOverYamada = ContactMerger.rebuildDuplicateGroup(
      yamadaVsMamaGroup,
      with: pickMamaOverYamada,
      defaultRegionCode: "JP"
    ).mergeOperation.survivorMutableContact
    #expect(mamaChosenOverYamada.contactType == .person)
    #expect(mamaChosenOverYamada.nickname == "ママ")
    #expect(mamaChosenOverYamada.phoneticGivenName.isEmpty)
    #expect(mamaChosenOverYamada.phoneticMiddleName.isEmpty)
    #expect(mamaChosenOverYamada.phoneticFamilyName.isEmpty)

    let yamadaVsSonyOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticYamadaPersonPhoto, sonyPrimaryOrg],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(yamadaVsSonyOrgGroup.confidence == .needsReview)
    let yamadaPlusSonyOrg = yamadaVsSonyOrgGroup.mergeOperation.survivorMutableContact
    #expect(yamadaPlusSonyOrg.contactType == .person)
    #expect(yamadaPlusSonyOrg.organizationName.isEmpty)
    #expect(yamadaPlusSonyOrg.phoneticGivenName == "タロウ")
    #expect(yamadaPlusSonyOrg.phoneticMiddleName == "ケイ")
    #expect(yamadaPlusSonyOrg.phoneticFamilyName == "ヤマダ")

    var pickSonyOverYamada = DuplicateMergeCustomization()
    pickSonyOverYamada.preferredNameSourceID = sonyPrimaryOrg.identifier
    let sonyChosenOverYamada = ContactMerger.rebuildDuplicateGroup(
      yamadaVsSonyOrgGroup,
      with: pickSonyOverYamada,
      defaultRegionCode: "JP"
    ).mergeOperation.survivorMutableContact
    #expect(sonyChosenOverYamada.contactType == .organization)
    #expect(sonyChosenOverYamada.organizationName == "ソニー株式会社")
    #expect(sonyChosenOverYamada.phoneticGivenName.isEmpty)
    #expect(sonyChosenOverYamada.phoneticMiddleName.isEmpty)
    #expect(sonyChosenOverYamada.phoneticFamilyName.isEmpty)

    let namelessPersonPlusPrimaryOrg = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPersonPhoto, sonyPrimaryOrg],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(namelessPersonPlusPrimaryOrg.confidence == .high)
    #expect(
      namelessPersonPlusPrimaryOrg.mergeOperation.survivorIdentifier
        == namelessPersonPhoto.identifier
    )
    #expect(
      namelessPersonPlusPrimaryOrg.mergeOperation.survivorMutableContact.contactType
        == .organization
    )
    #expect(namelessPersonPlusPrimaryOrg.mergedPreview.displayName == "ソニー株式会社")

    let namelessPersonPlusPhoneticOrg = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPersonPhoto, sonyPhoneticOrg],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(namelessPersonPlusPhoneticOrg.confidence == .high)
    #expect(
      namelessPersonPlusPhoneticOrg.mergeOperation.survivorIdentifier
        == namelessPersonPhoto.identifier
    )
    #expect(
      namelessPersonPlusPhoneticOrg.mergeOperation.survivorMutableContact.contactType
        == .organization
    )
    #expect(namelessPersonPlusPhoneticOrg.mergedPreview.displayName == "ソニー")
  }

  @Test
  func automaticMergePreservesOrganizationIdentityAcrossOrgOnlyPersonSurvivorsPhoneticOrgRepsAndPersonDonors()
    throws
  {
    let usPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0181")
      )
    ]
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0181")
      )
    ]

    func makeCard(
      contactType: CNContactType,
      givenName: String = "",
      familyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>],
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Org-only .person-typed survivor ("Acme Plumbing" + photo) + matching .organization donor
    // with contact-person ("Bob Builder" or nickname "Plumber"): .high auto-merge where Winning
    // Name is hidden normalizes merged.contactType to .organization ("Acme Plumbing") rather than
    // staying .person and displaying "Bob Builder" / "Plumber".
    let acmeOrgOnlyPersonPhoto = makeCard(
      contactType: .person,
      organizationName: "Acme Plumbing",
      phones: usPhone,
      hasPhoto: true
    )
    let acmeOrgWithBobRep = makeCard(
      contactType: .organization,
      givenName: "Bob",
      familyName: "Builder",
      organizationName: "Acme Plumbing",
      phones: usPhone
    )
    let acmeOrgWithPlumberNick = makeCard(
      contactType: .organization,
      nickname: "Plumber",
      organizationName: "Acme Plumbing",
      phones: usPhone
    )

    let orgOnlyPlusBobGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeOrgOnlyPersonPhoto, acmeOrgWithBobRep],
        defaultRegionCode: "US"
      ).first
    )
    #expect(orgOnlyPlusBobGroup.confidence == .high)
    #expect(orgOnlyPlusBobGroup.isChecked)
    #expect(
      orgOnlyPlusBobGroup.mergeOperation.survivorIdentifier == acmeOrgOnlyPersonPhoto.identifier
    )
    #expect(
      DuplicateGroupDetailSheet.makeDistinctNamedSourceCards(
        from: orgOnlyPlusBobGroup.sourceSummaries
      ).count == 1
    )
    let mergedOrgOnlyPlusBob = orgOnlyPlusBobGroup.mergeOperation.survivorMutableContact
    #expect(mergedOrgOnlyPlusBob.contactType == .organization)
    #expect(mergedOrgOnlyPlusBob.organizationName == "Acme Plumbing")
    #expect(mergedOrgOnlyPlusBob.givenName == "Bob")
    #expect(mergedOrgOnlyPlusBob.familyName == "Builder")
    #expect(orgOnlyPlusBobGroup.mergedPreview.displayName == "Acme Plumbing")
    #expect(orgOnlyPlusBobGroup.mergedPreview.automaticDisplayName == "Acme Plumbing")

    let orgOnlyPlusNickGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeOrgOnlyPersonPhoto, acmeOrgWithPlumberNick],
        defaultRegionCode: "US"
      ).first
    )
    #expect(orgOnlyPlusNickGroup.confidence == .high)
    #expect(orgOnlyPlusNickGroup.isChecked)
    let mergedOrgOnlyPlusNick = orgOnlyPlusNickGroup.mergeOperation.survivorMutableContact
    #expect(mergedOrgOnlyPlusNick.contactType == .organization)
    #expect(mergedOrgOnlyPlusNick.organizationName == "Acme Plumbing")
    #expect(mergedOrgOnlyPlusNick.nickname == "Plumber")
    #expect(orgOnlyPlusNickGroup.mergedPreview.displayName == "Acme Plumbing")
    #expect(orgOnlyPlusNickGroup.mergedPreview.automaticDisplayName == "Acme Plumbing")

    // 2. Phonetic-only .organization card ("ソニー") carrying phonetic contact-person ("ヤマダ タロウ")
    // preserves contactType == .organization ("ソニー") across identical copies, nameless cards in
    // both survivorship orders, and phonetic-org-only .person survivors.
    let sonyPhoneticOrgWithRepA = makeCard(
      contactType: .organization,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      phones: jpPhone
    )
    let sonyPhoneticOrgWithRepB = makeCard(
      contactType: .organization,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      phones: jpPhone,
      emails: ["info@sony.example.jp"]
    )
    let namelessJP = makeCard(
      contactType: .person,
      phones: jpPhone
    )
    let namelessJPWithPhoto = makeCard(
      contactType: .person,
      phones: jpPhone,
      hasPhoto: true
    )
    let sonyPhoneticOrgOnlyPersonPhoto = makeCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー",
      phones: jpPhone,
      hasPhoto: true
    )

    for pair in [
      [sonyPhoneticOrgWithRepA, sonyPhoneticOrgWithRepB],
      [sonyPhoneticOrgWithRepA, namelessJP],
      [namelessJPWithPhoto, sonyPhoneticOrgWithRepA],
      [sonyPhoneticOrgOnlyPersonPhoto, sonyPhoneticOrgWithRepA],
    ] {
      let group = try #require(
        DuplicateDetector.detectGroups(from: pair, defaultRegionCode: "JP").first
      )
      #expect(group.confidence == .high)
      #expect(group.isChecked)
      let merged = group.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .organization)
      #expect(merged.phoneticOrganizationName == "ソニー")
      #expect(merged.phoneticFamilyName == "ヤマダ")
      #expect(merged.phoneticGivenName == "タロウ")
      #expect(group.mergedPreview.displayName == "ソニー")
      #expect(group.mergedPreview.automaticDisplayName == "ソニー")
    }

    // 3. Primary .organization survivor with its own contact-person ("Acme Plumbing" + "Bob
    // Builder", or phoneticOrganizationName "ソニー" + contact-person) paired with an unrelated
    // .person donor ("Alice Smith" or "Mom", including Make Primary) preserves
    // contactType == .organization ("Acme Plumbing" / "ソニー") while Winning Name keeps 1:1 parity.
    let acmePrimaryWithBob = makeCard(
      contactType: .organization,
      givenName: "Bob",
      familyName: "Builder",
      organizationName: "Acme Plumbing",
      phones: usPhone,
      emails: ["dispatch@acme.example"],
      hasPhoto: true
    )
    let aliceSmithDonor = makeCard(
      contactType: .person,
      givenName: "Alice",
      familyName: "Smith",
      phones: usPhone
    )
    let momDonorWithPhoto = makeCard(
      contactType: .person,
      nickname: "Mom",
      phones: usPhone,
      emails: ["mom1@example.com", "mom2@example.com"],
      hasPhoto: true
    )

    let acmeVsAliceGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmePrimaryWithBob, aliceSmithDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(acmeVsAliceGroup.confidence == .needsReview)
    #expect(acmeVsAliceGroup.mergeOperation.survivorIdentifier == acmePrimaryWithBob.identifier)
    #expect(acmeVsAliceGroup.mergeOperation.survivorMutableContact.contactType == .organization)
    #expect(acmeVsAliceGroup.mergedPreview.displayName == "Acme Plumbing")
    #expect(acmeVsAliceGroup.mergedPreview.automaticDisplayName == "Acme Plumbing")

    var chooseAliceName = DuplicateMergeCustomization()
    chooseAliceName.preferredNameSourceID = aliceSmithDonor.identifier
    let aliceWonGroup = ContactMerger.rebuildDuplicateGroup(
      acmeVsAliceGroup,
      with: chooseAliceName,
      defaultRegionCode: "US"
    )
    #expect(aliceWonGroup.mergeOperation.survivorMutableContact.contactType == .person)
    #expect(aliceWonGroup.mergeOperation.survivorMutableContact.givenName == "Alice")
    #expect(aliceWonGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
    #expect(aliceWonGroup.mergedPreview.displayName == "Alice Smith")

    var chooseAcmeName = DuplicateMergeCustomization()
    chooseAcmeName.preferredNameSourceID = acmePrimaryWithBob.identifier
    let acmeWonGroup = ContactMerger.rebuildDuplicateGroup(
      acmeVsAliceGroup,
      with: chooseAcmeName,
      defaultRegionCode: "US"
    )
    #expect(acmeWonGroup.mergeOperation.survivorMutableContact.contactType == .organization)
    #expect(acmeWonGroup.mergedPreview.displayName == "Acme Plumbing")

    let acmePlainWithBob = makeCard(
      contactType: .organization,
      givenName: "Bob",
      familyName: "Builder",
      organizationName: "Acme Plumbing",
      phones: usPhone
    )
    let momVsAcmeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [momDonorWithPhoto, acmePlainWithBob],
        defaultRegionCode: "US"
      ).first
    )
    var makeAcmePrimary = DuplicateMergeCustomization()
    makeAcmePrimary.preferredSurvivorID = acmePlainWithBob.identifier
    let acmeMadePrimaryGroup = ContactMerger.rebuildDuplicateGroup(
      momVsAcmeGroup,
      with: makeAcmePrimary,
      defaultRegionCode: "US"
    )
    #expect(acmeMadePrimaryGroup.mergeOperation.survivorIdentifier == acmePlainWithBob.identifier)
    #expect(
      acmeMadePrimaryGroup.mergeOperation.survivorMutableContact.contactType == .organization
    )
    #expect(acmeMadePrimaryGroup.mergedPreview.displayName == "Acme Plumbing")
    #expect(acmeMadePrimaryGroup.mergedPreview.automaticDisplayName == "Acme Plumbing")

    var chooseMomOnAcmePrimary = makeAcmePrimary
    chooseMomOnAcmePrimary.preferredNameSourceID = momDonorWithPhoto.identifier
    let momWonOnAcmePrimary = ContactMerger.rebuildDuplicateGroup(
      acmeMadePrimaryGroup,
      with: chooseMomOnAcmePrimary,
      defaultRegionCode: "US"
    )
    #expect(momWonOnAcmePrimary.mergeOperation.survivorMutableContact.contactType == .person)
    #expect(momWonOnAcmePrimary.mergeOperation.survivorMutableContact.nickname == "Mom")
    #expect(momWonOnAcmePrimary.mergedPreview.displayName == "Mom")

    let sonyPhoneticOrgWithRepPhoto = makeCard(
      contactType: .organization,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      phones: jpPhone,
      hasPhoto: true
    )
    let aliceJP = makeCard(
      contactType: .person,
      givenName: "Alice",
      familyName: "Smith",
      phones: jpPhone
    )
    let sonyPhoneticRepVsAliceGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPhoneticOrgWithRepPhoto, aliceJP],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(sonyPhoneticRepVsAliceGroup.confidence == .needsReview)
    #expect(
      sonyPhoneticRepVsAliceGroup.mergeOperation.survivorMutableContact.contactType
        == .organization
    )
    #expect(sonyPhoneticRepVsAliceGroup.mergedPreview.displayName == "ソニー")
    #expect(sonyPhoneticRepVsAliceGroup.mergedPreview.automaticDisplayName == "ソニー")

    var chooseAliceJP = DuplicateMergeCustomization()
    chooseAliceJP.preferredNameSourceID = aliceJP.identifier
    let aliceWonOverSonyPhonetic = ContactMerger.rebuildDuplicateGroup(
      sonyPhoneticRepVsAliceGroup,
      with: chooseAliceJP,
      defaultRegionCode: "JP"
    )
    #expect(aliceWonOverSonyPhonetic.mergeOperation.survivorMutableContact.contactType == .person)
    #expect(aliceWonOverSonyPhonetic.mergedPreview.displayName == "Alice Smith")
  }

  @Test
  func highConfidencePersonDonorCompatibilityAndKanaComponentMatchingPreserveAbsorbedNameAndPhoneticFields()
    throws
  {
    let usPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0182")
      )
    ]
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-5555-0182")
      )
    ]

    func makePersonTestCard(
      contactType: CNContactType = .person,
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneNumbers = phones
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1a. ("Jane Doe") + (previousFamilyName: "Doe") enriches previousFamilyName at .high across
    // both survivorship orders, whereas conflicting ("Alice Smith") + (previousFamilyName:
    // "Bouvier") stays .needsReview and does not graft another person's maiden name.
    let janeDoePhoto = makePersonTestCard(
      givenName: "Jane",
      familyName: "Doe",
      phones: usPhone,
      hasPhoto: true
    )
    let doeMaidenOnly = makePersonTestCard(
      previousFamilyName: "Doe",
      phones: usPhone
    )
    let janeMaidenGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [janeDoePhoto, doeMaidenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(janeMaidenGroup.confidence == .high)
    #expect(janeMaidenGroup.isChecked)
    #expect(janeMaidenGroup.mergeOperation.survivorMutableContact.givenName == "Jane")
    #expect(janeMaidenGroup.mergeOperation.survivorMutableContact.familyName == "Doe")
    #expect(janeMaidenGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Doe")

    let doeMaidenPhoto = makePersonTestCard(
      previousFamilyName: "Doe",
      phones: usPhone,
      hasPhoto: true
    )
    let janeDoePlain = makePersonTestCard(
      givenName: "Jane",
      familyName: "Doe",
      phones: usPhone
    )
    let reverseJaneMaidenGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [doeMaidenPhoto, janeDoePlain],
        defaultRegionCode: "US"
      ).first
    )
    #expect(reverseJaneMaidenGroup.confidence == .high)
    #expect(reverseJaneMaidenGroup.mergeOperation.survivorMutableContact.givenName == "Jane")
    #expect(reverseJaneMaidenGroup.mergeOperation.survivorMutableContact.familyName == "Doe")
    #expect(
      reverseJaneMaidenGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Doe"
    )

    let aliceSmithPhoto = makePersonTestCard(
      givenName: "Alice",
      familyName: "Smith",
      phones: usPhone,
      hasPhoto: true
    )
    let bouvierMaidenOnly = makePersonTestCard(
      previousFamilyName: "Bouvier",
      phones: usPhone
    )
    let aliceVsBouvierGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [aliceSmithPhoto, bouvierMaidenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(aliceVsBouvierGroup.confidence == .needsReview)
    #expect(aliceVsBouvierGroup.mergeOperation.survivorMutableContact.previousFamilyName.isEmpty)

    // 1b. ("Rob Smith Jr.") + (nickname: "Rob", nameSuffix: "Jr.", previousFamilyName: "Jones")
    // backfills nickname and previousFamilyName at .high, while ("Rob Smith") + that Jr. donor
    // stays .needsReview without grafting Jr. or Jones.
    let robSmithJrPhoto = makePersonTestCard(
      givenName: "Rob",
      familyName: "Smith",
      nameSuffix: "Jr.",
      phones: usPhone,
      hasPhoto: true
    )
    let robJrNickMaiden = makePersonTestCard(
      previousFamilyName: "Jones",
      nameSuffix: "Jr.",
      nickname: "Rob",
      phones: usPhone
    )
    let robJrGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [robSmithJrPhoto, robJrNickMaiden],
        defaultRegionCode: "US"
      ).first
    )
    #expect(robJrGroup.confidence == .high)
    #expect(robJrGroup.mergeOperation.survivorMutableContact.nickname == "Rob")
    #expect(robJrGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Jones")
    #expect(robJrGroup.mergeOperation.survivorMutableContact.nameSuffix == "Jr.")

    let robSmithPlainPhoto = makePersonTestCard(
      givenName: "Rob",
      familyName: "Smith",
      phones: usPhone,
      hasPhoto: true
    )
    let robPlainVsJrGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [robSmithPlainPhoto, robJrNickMaiden],
        defaultRegionCode: "US"
      ).first
    )
    #expect(robPlainVsJrGroup.confidence == .needsReview)
    #expect(robPlainVsJrGroup.mergeOperation.survivorMutableContact.nameSuffix.isEmpty)
    #expect(robPlainVsJrGroup.mergeOperation.survivorMutableContact.previousFamilyName.isEmpty)

    // 1c. ("Rob Smith") + (.person, nickname: "Rob", organizationName: "Acme Corp") and
    // (nickname: "Mom" + photo) + (.person, nickname: "Mom", previousFamilyName: "Bouvier",
    // organizationName: "School") enrich person attributes alongside employer organizationName.
    let robNickWithEmployer = makePersonTestCard(
      contactType: .person,
      nickname: "Rob",
      organizationName: "Acme Corp",
      phones: usPhone
    )
    let robWithEmployerGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [robSmithPlainPhoto, robNickWithEmployer],
        defaultRegionCode: "US"
      ).first
    )
    #expect(robWithEmployerGroup.confidence == .high)
    #expect(robWithEmployerGroup.mergeOperation.survivorMutableContact.nickname == "Rob")
    #expect(
      robWithEmployerGroup.mergeOperation.survivorMutableContact.organizationName == "Acme Corp"
    )

    let momPhoto = makePersonTestCard(
      contactType: .person,
      nickname: "Mom",
      phones: usPhone,
      hasPhoto: true
    )
    let momBouvierSchool = makePersonTestCard(
      contactType: .person,
      previousFamilyName: "Bouvier",
      nickname: "Mom",
      organizationName: "School",
      phones: usPhone
    )
    let momEnrichGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [momPhoto, momBouvierSchool],
        defaultRegionCode: "US"
      ).first
    )
    #expect(momEnrichGroup.confidence == .high)
    #expect(momEnrichGroup.mergeOperation.survivorMutableContact.nickname == "Mom")
    #expect(momEnrichGroup.mergeOperation.survivorMutableContact.previousFamilyName == "Bouvier")
    #expect(momEnrichGroup.mergeOperation.survivorMutableContact.organizationName == "School")

    // 2a. ("Dr." + photo) + ("Dr. John") enriches givenName = "John" at .high, while ("Dr." +
    // photo) + ("John") stays .needsReview and does not graft given-only "John".
    let drOnlyPhoto = makePersonTestCard(
      namePrefix: "Dr.",
      phones: usPhone,
      hasPhoto: true
    )
    let drJohn = makePersonTestCard(
      namePrefix: "Dr.",
      givenName: "John",
      phones: usPhone
    )
    let drJohnGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drOnlyPhoto, drJohn],
        defaultRegionCode: "US"
      ).first
    )
    #expect(drJohnGroup.confidence == .high)
    #expect(drJohnGroup.mergeOperation.survivorMutableContact.namePrefix == "Dr.")
    #expect(drJohnGroup.mergeOperation.survivorMutableContact.givenName == "John")
    #expect(drJohnGroup.mergedPreview.displayName == "Dr. John")

    let plainJohn = makePersonTestCard(
      givenName: "John",
      phones: usPhone
    )
    let drVsPlainJohnGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drOnlyPhoto, plainJohn],
        defaultRegionCode: "US"
      ).first
    )
    #expect(drVsPlainJohnGroup.confidence == .needsReview)
    #expect(drVsPlainJohnGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)

    // 2b. (nickname: "John Smith" + photo) + (givenName: "John", familyName: "Smith") enriches
    // givenName and familyName across both survivorship orders.
    let johnSmithNicknamePhoto = makePersonTestCard(
      nickname: "John Smith",
      phones: usPhone,
      hasPhoto: true
    )
    let johnSmithStructured = makePersonTestCard(
      givenName: "John",
      familyName: "Smith",
      phones: usPhone
    )
    let fullNicknameGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [johnSmithNicknamePhoto, johnSmithStructured],
        defaultRegionCode: "US"
      ).first
    )
    #expect(fullNicknameGroup.confidence == .high)
    #expect(fullNicknameGroup.mergeOperation.survivorMutableContact.givenName == "John")
    #expect(fullNicknameGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
    #expect(fullNicknameGroup.mergeOperation.survivorMutableContact.nickname == "John Smith")

    // 2c. Compound affix-only survivor ("Dr. Jr." + photo) never grafts uncorroborated
    // "Alice Smith", "Dr. Alice Smith", or "Alice Smith Jr." into "Dr. Alice Smith Jr.", while
    // enriching corroborated "Dr. Alice Smith Jr." at .high.
    let drJrOnlyPhoto = makePersonTestCard(
      namePrefix: "Dr.",
      nameSuffix: "Jr.",
      phones: usPhone,
      hasPhoto: true
    )
    let alicePlain = makePersonTestCard(
      givenName: "Alice",
      familyName: "Smith",
      phones: usPhone
    )
    let drAliceNoSuffix = makePersonTestCard(
      namePrefix: "Dr.",
      givenName: "Alice",
      familyName: "Smith",
      phones: usPhone
    )
    let aliceJrNoPrefix = makePersonTestCard(
      givenName: "Alice",
      familyName: "Smith",
      nameSuffix: "Jr.",
      phones: usPhone
    )
    for uncorroboratedAlice in [alicePlain, drAliceNoSuffix, aliceJrNoPrefix] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [drJrOnlyPhoto, uncorroboratedAlice],
          defaultRegionCode: "US"
        ).first
      )
      #expect(group.confidence == .needsReview)
      #expect(group.mergeOperation.survivorMutableContact.givenName.isEmpty)
      #expect(group.mergeOperation.survivorMutableContact.familyName.isEmpty)
    }

    let drAliceJr = makePersonTestCard(
      namePrefix: "Dr.",
      givenName: "Alice",
      familyName: "Smith",
      nameSuffix: "Jr.",
      phones: usPhone
    )
    let corroboratedDrJrGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drJrOnlyPhoto, drAliceJr],
        defaultRegionCode: "US"
      ).first
    )
    #expect(corroboratedDrJrGroup.confidence == .high)
    #expect(corroboratedDrJrGroup.mergeOperation.survivorMutableContact.givenName == "Alice")
    #expect(corroboratedDrJrGroup.mergeOperation.survivorMutableContact.familyName == "Smith")

    // 3. Kana nameComponentsMatch & donor compatibility fold middle-dot punctuation and
    // Hiragana/Katakana script variations while preserving voiced dakuten distinctions.
    let yamadaDotPhoto = makePersonTestCard(
      givenName: "ヤマダ・タロウ",
      phones: jpPhone,
      hasPhoto: true
    )
    let yamadaSpaceRich = makePersonTestCard(
      givenName: "ヤマダ タロウ",
      nickname: "タロちゃん",
      phoneticGivenName: "ヤマダ タロウ",
      phones: jpPhone
    )
    let kanaMiddleDotGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [yamadaDotPhoto, yamadaSpaceRich],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(kanaMiddleDotGroup.confidence == .high)
    #expect(kanaMiddleDotGroup.mergeOperation.survivorMutableContact.nickname == "タロちゃん")
    #expect(
      kanaMiddleDotGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "ヤマダ タロウ"
    )

    let hiraganaYamadaPhoto = makePersonTestCard(
      givenName: "たろう",
      familyName: "やまだ",
      phones: jpPhone,
      hasPhoto: true
    )
    let katakanaYamadaRich = makePersonTestCard(
      givenName: "タロウ",
      familyName: "ヤマダ",
      nickname: "タロ",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: jpPhone
    )
    let hiraganaKatakanaGroup = ContactMerger.makeDuplicateGroup(
      from: [hiraganaYamadaPhoto, katakanaYamadaRich],
      reason: "Same phone number",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    #expect(hiraganaKatakanaGroup.mergeOperation.survivorMutableContact.nickname == "タロ")
    #expect(
      hiraganaKatakanaGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ"
    )
    #expect(
      hiraganaKatakanaGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ"
    )

    let yamataVoicelessRich = makePersonTestCard(
      givenName: "タロウ",
      familyName: "ヤマタ",
      nickname: "タロ別",
      phoneticFamilyName: "ヤマタ",
      phones: jpPhone
    )
    let dakutenMismatchGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [katakanaYamadaRich, yamataVoicelessRich],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(dakutenMismatchGroup.confidence == .needsReview)
    let yamadaPlainPhoto = makePersonTestCard(
      givenName: "タロウ",
      familyName: "ヤマダ",
      phones: jpPhone,
      hasPhoto: true
    )
    let dakutenMergeCheck = try #require(
      DuplicateDetector.detectGroups(
        from: [yamadaPlainPhoto, yamataVoicelessRich],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(dakutenMergeCheck.mergeOperation.survivorMutableContact.nickname.isEmpty)
    #expect(dakutenMergeCheck.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty)
  }

  @Test
  func previousFamilyNicknameAndAffixOnlyPhoneticReadingsSurviveNamelessSurvivorMergesAndWinningNameWithParity()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0183")
      )
    ]

    func makePhoneticPartialCard(
      contactType: CNContactType = .person,
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = jpPhone
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    let namelessWithPhoto = makePhoneticPartialCard(hasPhoto: true)
    let namelessPlain = makePhoneticPartialCard()

    let satoPrevPhonetic = makePhoneticPartialCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ"
    )
    let mamaNickPhonetic = makePhoneticPartialCard(
      nickname: "ママ",
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "サトウ"
    )
    let drPrefixPhonetic = makePhoneticPartialCard(
      namePrefix: "Dr.",
      phoneticFamilyName: "サトウ"
    )
    let jrSuffixPhonetic = makePhoneticPartialCard(
      nameSuffix: "Jr.",
      phoneticGivenName: "タロウ",
      phoneticMiddleName: "ケイ"
    )

    // 1. Automatic merge preserves phonetic readings identically across both survivorship orders
    // (nameless survivor with photo absorbing partial-person donor vs. partial-person survivor
    // absorbing nameless donor) for previousFamilyName-, nickname-, prefix-, and suffix-only cards.
    for partialDonor in [satoPrevPhonetic, mamaNickPhonetic, drPrefixPhonetic, jrSuffixPhonetic] {
      let namelessSurvivorGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [namelessWithPhoto, partialDonor],
          defaultRegionCode: "JP"
        ).first
      )
      let donorSurvivorGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [partialDonor, namelessPlain],
          defaultRegionCode: "JP"
        ).first
      )

      #expect(namelessSurvivorGroup.confidence == .high)
      #expect(
        namelessSurvivorGroup.mergeOperation.survivorIdentifier == namelessWithPhoto.identifier
      )
      #expect(donorSurvivorGroup.mergeOperation.survivorIdentifier == partialDonor.identifier)

      let mergedFromNameless = namelessSurvivorGroup.mergeOperation.survivorMutableContact
      let mergedFromDonor = donorSurvivorGroup.mergeOperation.survivorMutableContact

      #expect(mergedFromNameless.contactType == .person)
      #expect(mergedFromDonor.contactType == .person)
      #expect(namelessSurvivorGroup.mergedPreview.displayName == donorSurvivorGroup.mergedPreview.displayName)
      #expect(mergedFromNameless.namePrefix == mergedFromDonor.namePrefix)
      #expect(mergedFromNameless.previousFamilyName == mergedFromDonor.previousFamilyName)
      #expect(mergedFromNameless.nameSuffix == mergedFromDonor.nameSuffix)
      #expect(mergedFromNameless.nickname == mergedFromDonor.nickname)
      #expect(mergedFromNameless.phoneticGivenName == mergedFromDonor.phoneticGivenName)
      #expect(mergedFromNameless.phoneticMiddleName == mergedFromDonor.phoneticMiddleName)
      #expect(mergedFromNameless.phoneticFamilyName == mergedFromDonor.phoneticFamilyName)
      #expect(mergedFromNameless.phoneticOrganizationName.isEmpty)
    }

    // 2. Conflicting phonetics on a phonetic-only .person survivor ("タナカ イチロウ") stay anchored
    // against conflicting satoPrevPhonetic ("サトウ") until Winning Name selects satoPrevPhonetic
    // (which replaces "タナカ イチロウ" with "サトウ" without leaking).
    let unrelatedTanakaPhoto = makePhoneticPartialCard(
      phoneticGivenName: "イチロウ",
      phoneticFamilyName: "タナカ",
      hasPhoto: true
    )
    let tanakaVsSatoGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [unrelatedTanakaPhoto, satoPrevPhonetic],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(tanakaVsSatoGroup.confidence == .needsReview)
    let preservedTanakaMerged = tanakaVsSatoGroup.mergeOperation.survivorMutableContact
    #expect(preservedTanakaMerged.contactType == .person)
    #expect(preservedTanakaMerged.previousFamilyName.isEmpty)
    #expect(preservedTanakaMerged.phoneticGivenName == "イチロウ")
    #expect(preservedTanakaMerged.phoneticFamilyName == "タナカ")

    var pickSatoOverTanaka = DuplicateMergeCustomization()
    pickSatoOverTanaka.preferredNameSourceID = satoPrevPhonetic.identifier
    let satoChosenOverTanakaGroup = ContactMerger.rebuildDuplicateGroup(
      tanakaVsSatoGroup,
      with: pickSatoOverTanaka,
      defaultRegionCode: "JP"
    )
    let satoChosenOverTanakaMerged =
      satoChosenOverTanakaGroup.mergeOperation.survivorMutableContact
    #expect(satoChosenOverTanakaMerged.contactType == .person)
    #expect(satoChosenOverTanakaMerged.previousFamilyName == "佐藤")
    #expect(satoChosenOverTanakaMerged.phoneticGivenName.isEmpty)
    #expect(satoChosenOverTanakaMerged.phoneticMiddleName.isEmpty)
    #expect(satoChosenOverTanakaMerged.phoneticFamilyName == "サトウ")
    #expect(satoChosenOverTanakaMerged.phoneticOrganizationName.isEmpty)
    #expect(satoChosenOverTanakaGroup.mergedPreview.displayName == "佐藤")

    let unrelatedSonyPhoto = makePhoneticPartialCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )

    let sonyVsSatoGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [unrelatedSonyPhoto, satoPrevPhonetic],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(sonyVsSatoGroup.confidence == .needsReview)
    let preservedSonyMerged = sonyVsSatoGroup.mergeOperation.survivorMutableContact
    #expect(preservedSonyMerged.contactType == .organization)
    #expect(preservedSonyMerged.previousFamilyName.isEmpty)
    #expect(preservedSonyMerged.phoneticFamilyName.isEmpty)
    #expect(preservedSonyMerged.phoneticOrganizationName == "ソニー")
    #expect(sonyVsSatoGroup.mergedPreview.displayName == "ソニー")

    var pickSatoOverSony = DuplicateMergeCustomization()
    pickSatoOverSony.preferredNameSourceID = satoPrevPhonetic.identifier
    let satoChosenOverSonyGroup = ContactMerger.rebuildDuplicateGroup(
      sonyVsSatoGroup,
      with: pickSatoOverSony,
      defaultRegionCode: "JP"
    )
    let satoChosenOverSonyMerged =
      satoChosenOverSonyGroup.mergeOperation.survivorMutableContact
    #expect(satoChosenOverSonyMerged.contactType == .person)
    #expect(satoChosenOverSonyMerged.previousFamilyName == "佐藤")
    #expect(satoChosenOverSonyMerged.phoneticGivenName.isEmpty)
    #expect(satoChosenOverSonyMerged.phoneticMiddleName.isEmpty)
    #expect(satoChosenOverSonyMerged.phoneticFamilyName == "サトウ")
    #expect(satoChosenOverSonyMerged.phoneticOrganizationName.isEmpty)
    #expect(satoChosenOverSonyGroup.mergedPreview.displayName == "佐藤")

    // 3. Winning Name selection of previousFamilyName-, nickname-, and affix-only cards preserves
    // nameSource's own phonetic person fields (and compatible same-identity donor phonetics),
    // clears phoneticOrganizationName and conflicting person phonetics, and maintains 1:1 parity
    // with Automatic merge.
    let richConflictingSurvivor = makePhoneticPartialCard(
      namePrefix: "Prof.",
      givenName: "太郎",
      middleName: "健",
      familyName: "山田",
      previousFamilyName: "鈴木",
      nameSuffix: "PhD",
      nickname: "タロ",
      organizationName: "ソニー株式会社",
      phoneticGivenName: "タロウ",
      phoneticMiddleName: "ケン",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      emails: ["yamada@sony.example.jp", "taro@example.jp"],
      hasPhoto: true
    )

    for partialWinner in [satoPrevPhonetic, mamaNickPhonetic, drPrefixPhonetic, jrSuffixPhonetic] {
      let autoBaseline = try #require(
        DuplicateDetector.detectGroups(
          from: [namelessWithPhoto, partialWinner],
          defaultRegionCode: "JP"
        ).first
      )
      let conflictGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [richConflictingSurvivor, partialWinner],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(conflictGroup.mergeOperation.survivorIdentifier == richConflictingSurvivor.identifier)

      var pickPartial = DuplicateMergeCustomization()
      pickPartial.preferredNameSourceID = partialWinner.identifier
      let explicitWonGroup = ContactMerger.rebuildDuplicateGroup(
        conflictGroup,
        with: pickPartial,
        defaultRegionCode: "JP"
      )
      let explicitMerged = explicitWonGroup.mergeOperation.survivorMutableContact
      let autoMerged = autoBaseline.mergeOperation.survivorMutableContact

      #expect(explicitMerged.contactType == .person)
      #expect(explicitWonGroup.mergedPreview.displayName == autoBaseline.mergedPreview.displayName)
      #expect(explicitMerged.namePrefix == autoMerged.namePrefix)
      #expect(explicitMerged.givenName.isEmpty)
      #expect(explicitMerged.middleName.isEmpty)
      #expect(explicitMerged.familyName.isEmpty)
      #expect(explicitMerged.previousFamilyName == autoMerged.previousFamilyName)
      #expect(explicitMerged.nameSuffix == autoMerged.nameSuffix)
      #expect(explicitMerged.nickname == autoMerged.nickname)
      #expect(explicitMerged.phoneticGivenName == autoMerged.phoneticGivenName)
      #expect(explicitMerged.phoneticMiddleName == autoMerged.phoneticMiddleName)
      #expect(explicitMerged.phoneticFamilyName == autoMerged.phoneticFamilyName)
      if partialWinner.identifier == satoPrevPhonetic.identifier {
        #expect(explicitMerged.organizationName.isEmpty)
        #expect(explicitMerged.phoneticOrganizationName.isEmpty)
      }
    }

    // 4. Two same-identity previousFamilyName-only cards ("佐藤" with photo vs "佐藤" + "サトウ")
    // reconcile "サトウ" across both survivorship orders AND when the Furigana-less "佐藤" card is
    // chosen as Winning Name in a 3-card group with a conflicting person card.
    let satoPrevNoPhoneticPhoto = makePhoneticPartialCard(
      previousFamilyName: "佐藤",
      hasPhoto: true
    )
    let twinSatoGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoPrevNoPhoneticPhoto, satoPrevPhonetic],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(twinSatoGroup.confidence == .high)
    #expect(twinSatoGroup.mergeOperation.survivorMutableContact.previousFamilyName == "佐藤")
    #expect(twinSatoGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "サトウ")

    let threeCardGroup = ContactMerger.makeDuplicateGroup(
      from: [richConflictingSurvivor, satoPrevNoPhoneticPhoto, satoPrevPhonetic],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var pickSatoWithoutPhonetic = DuplicateMergeCustomization()
    pickSatoWithoutPhonetic.preferredNameSourceID = satoPrevNoPhoneticPhoto.identifier
    let threeCardSatoWon = ContactMerger.rebuildDuplicateGroup(
      threeCardGroup,
      with: pickSatoWithoutPhonetic,
      defaultRegionCode: "JP"
    )
    let threeCardMerged = threeCardSatoWon.mergeOperation.survivorMutableContact
    #expect(threeCardMerged.contactType == .person)
    #expect(threeCardMerged.previousFamilyName == "佐藤")
    #expect(threeCardMerged.phoneticFamilyName == "サトウ")
    #expect(threeCardMerged.phoneticGivenName.isEmpty)
    #expect(threeCardMerged.phoneticMiddleName.isEmpty)
    #expect(threeCardMerged.phoneticOrganizationName.isEmpty)
    #expect(threeCardSatoWon.mergedPreview.displayName == "佐藤")
  }

  @Test
  func highConfidenceMergesPreserveAndBackfillPhoneticOrganizationRepsAndSingleComponentEmptySlotPersonPhonetics()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0191")
      )
    ]

    func makeJPPhoneticCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = jpPhone
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1a. Phonetic-org + phonetic-rep survivor ("ソニー" + "ヤマダ タロウ" + photo) absorbing
    // compatible primary .organization donor ("ソニー株式会社" + "ソニー") preserves "ヤマダ" and
    // "タロウ" across both survivorship orders and Winning Name.
    let sonyPhoneticOrgWithRepPhoto = makeJPPhoneticCard(
      contactType: .organization,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )
    let sonyPrimaryOrgPlain = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticOrganizationName: "ソニー"
    )

    let forwardPhoneticOrgRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPhoneticOrgWithRepPhoto, sonyPrimaryOrgPlain],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(forwardPhoneticOrgRepGroup.confidence == .high)
    #expect(forwardPhoneticOrgRepGroup.isChecked)
    #expect(
      forwardPhoneticOrgRepGroup.mergeOperation.survivorIdentifier
        == sonyPhoneticOrgWithRepPhoto.identifier
    )
    let forwardOrgMerged = forwardPhoneticOrgRepGroup.mergeOperation.survivorMutableContact
    #expect(forwardOrgMerged.contactType == .organization)
    #expect(forwardOrgMerged.organizationName == "ソニー株式会社")
    #expect(forwardOrgMerged.phoneticOrganizationName == "ソニー")
    #expect(forwardOrgMerged.phoneticFamilyName == "ヤマダ")
    #expect(forwardOrgMerged.phoneticGivenName == "タロウ")
    #expect(forwardPhoneticOrgRepGroup.mergedPreview.displayName == "ソニー株式会社")

    var pickSonyPrimaryName = DuplicateMergeCustomization()
    pickSonyPrimaryName.preferredNameSourceID = sonyPrimaryOrgPlain.identifier
    let explicitSonyPrimaryWon = ContactMerger.rebuildDuplicateGroup(
      forwardPhoneticOrgRepGroup,
      with: pickSonyPrimaryName,
      defaultRegionCode: "JP"
    )
    #expect(
      explicitSonyPrimaryWon.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ"
    )
    #expect(
      explicitSonyPrimaryWon.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ"
    )

    let sonyPrimaryOrgPhoto = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )
    let sonyPhoneticOrgWithRepPlain = makeJPPhoneticCard(
      contactType: .organization,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let reversePhoneticOrgRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPrimaryOrgPhoto, sonyPhoneticOrgWithRepPlain],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(reversePhoneticOrgRepGroup.confidence == .high)
    #expect(
      reversePhoneticOrgRepGroup.mergeOperation.survivorIdentifier
        == sonyPrimaryOrgPhoto.identifier
    )
    let reverseOrgMerged = reversePhoneticOrgRepGroup.mergeOperation.survivorMutableContact
    #expect(reverseOrgMerged.contactType == .organization)
    #expect(reverseOrgMerged.organizationName == "ソニー株式会社")
    #expect(reverseOrgMerged.phoneticOrganizationName == "ソニー")
    #expect(reverseOrgMerged.phoneticFamilyName == "ヤマダ")
    #expect(reverseOrgMerged.phoneticGivenName == "タロウ")

    // 1b. Two primary .organization cards ("ソニー株式会社") backfill compatible phonetic
    // contact-person readings without leaking unrelated .person or conflicting .organization
    // phonetic readings.
    let sonyPrimaryNoPhoneticPhoto = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      hasPhoto: true
    )
    let sonyPrimaryWithPhoneticRep = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticGivenName: "タロウ",
      phoneticMiddleName: "ケイ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let bothPrimarySonyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPrimaryNoPhoneticPhoto, sonyPrimaryWithPhoneticRep],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(bothPrimarySonyGroup.confidence == .high)
    let bothPrimaryMerged = bothPrimarySonyGroup.mergeOperation.survivorMutableContact
    #expect(bothPrimaryMerged.contactType == .organization)
    #expect(bothPrimaryMerged.organizationName == "ソニー株式会社")
    #expect(bothPrimaryMerged.phoneticOrganizationName == "ソニー")
    #expect(bothPrimaryMerged.phoneticFamilyName == "ヤマダ")
    #expect(bothPrimaryMerged.phoneticMiddleName == "ケイ")
    #expect(bothPrimaryMerged.phoneticGivenName == "タロウ")

    let unrelatedPhoneticPerson = makeJPPhoneticCard(
      contactType: .person,
      phoneticGivenName: "イチロウ",
      phoneticFamilyName: "タナカ"
    )
    let panasonicOrgWithRep = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "パナソニック株式会社",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "パナソニック"
    )
    let conflictingSonyRep = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ"
    )

    for incompatibleDonor in [unrelatedPhoneticPerson, panasonicOrgWithRep] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [sonyPrimaryNoPhoneticPhoto, incompatibleDonor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(group.confidence == .needsReview)
      #expect(group.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty)
      #expect(group.mergeOperation.survivorMutableContact.phoneticGivenName.isEmpty)
    }

    let sonyWithYamadaOnlyPhoto = makeJPPhoneticCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticFamilyName: "ヤマダ",
      hasPhoto: true
    )
    let conflictingRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyWithYamadaOnlyPhoto, conflictingSonyRep],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingRepGroup.confidence == .needsReview)
    #expect(conflictingRepGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ")
    #expect(conflictingRepGroup.mergeOperation.survivorMutableContact.phoneticGivenName.isEmpty)

    // 1c. Nameless survivor (with photo or Make Primary) absorbing primary .organization donor
    // carrying phonetic contact-person fields matches Winning Name 1:1.
    let namelessPhoto = makeJPPhoneticCard(hasPhoto: true)
    let namelessPlain = makeJPPhoneticCard()

    let namelessAbsorbsSonyRep = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPhoto, sonyPrimaryWithPhoneticRep],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(namelessAbsorbsSonyRep.confidence == .high)
    #expect(
      namelessAbsorbsSonyRep.mergeOperation.survivorIdentifier == namelessPhoto.identifier
    )
    let namelessSonyAuto = namelessAbsorbsSonyRep.mergeOperation.survivorMutableContact
    #expect(namelessSonyAuto.contactType == .organization)
    #expect(namelessSonyAuto.organizationName == "ソニー株式会社")
    #expect(namelessSonyAuto.phoneticOrganizationName == "ソニー")
    #expect(namelessSonyAuto.phoneticFamilyName == "ヤマダ")
    #expect(namelessSonyAuto.phoneticMiddleName == "ケイ")
    #expect(namelessSonyAuto.phoneticGivenName == "タロウ")

    var explicitSonyRepWin = DuplicateMergeCustomization()
    explicitSonyRepWin.preferredNameSourceID = sonyPrimaryWithPhoneticRep.identifier
    let namelessSonyExplicit = ContactMerger.rebuildDuplicateGroup(
      namelessAbsorbsSonyRep,
      with: explicitSonyRepWin,
      defaultRegionCode: "JP"
    ).mergeOperation.survivorMutableContact
    #expect(namelessSonyAuto.contactType == namelessSonyExplicit.contactType)
    #expect(namelessSonyAuto.organizationName == namelessSonyExplicit.organizationName)
    #expect(
      namelessSonyAuto.phoneticOrganizationName == namelessSonyExplicit.phoneticOrganizationName
    )
    #expect(namelessSonyAuto.phoneticFamilyName == namelessSonyExplicit.phoneticFamilyName)
    #expect(namelessSonyAuto.phoneticMiddleName == namelessSonyExplicit.phoneticMiddleName)
    #expect(namelessSonyAuto.phoneticGivenName == namelessSonyExplicit.phoneticGivenName)

    let sonyRepWithNamelessPlainGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPrimaryWithPhoneticRep, namelessPlain],
        defaultRegionCode: "JP"
      ).first
    )
    var makeNamelessPrimary = DuplicateMergeCustomization()
    makeNamelessPrimary.preferredSurvivorID = namelessPlain.identifier
    let namelessMadePrimarySony = ContactMerger.rebuildDuplicateGroup(
      sonyRepWithNamelessPlainGroup,
      with: makeNamelessPrimary,
      defaultRegionCode: "JP"
    ).mergeOperation.survivorMutableContact
    #expect(namelessMadePrimarySony.contactType == .organization)
    #expect(namelessMadePrimarySony.organizationName == "ソニー株式会社")
    #expect(namelessMadePrimarySony.phoneticOrganizationName == "ソニー")
    #expect(namelessMadePrimarySony.phoneticFamilyName == "ヤマダ")
    #expect(namelessMadePrimarySony.phoneticMiddleName == "ケイ")
    #expect(namelessMadePrimarySony.phoneticGivenName == "タロウ")

    // 2. Single-component .person merges where another core component remains empty backfill the
    // empty core component's phonetic reading across both survivorship orders (given-only +
    // phoneticFamilyName, nickname + given-only, and symmetric family-only + phoneticGivenName)
    // while blocking conflicting or unverified orphan phonetic readings.
    let taroGivenPhoto = makeJPPhoneticCard(
      givenName: "太郎",
      phoneticGivenName: "タロウ",
      hasPhoto: true
    )
    let taroNickWithPhoneticFamily = makeJPPhoneticCard(
      nickname: "太郎",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )
    let taroGivenWithPhoneticFamily = makeJPPhoneticCard(
      givenName: "太郎",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )

    for compatibleTaroDonor in [taroNickWithPhoneticFamily, taroGivenWithPhoneticFamily] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [taroGivenPhoto, compatibleTaroDonor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(group.confidence == .high)
      #expect(group.isChecked)
      let merged = group.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .person)
      #expect(merged.givenName == "太郎")
      #expect(merged.familyName.isEmpty)
      #expect(merged.phoneticGivenName == "タロウ")
      #expect(merged.phoneticFamilyName == "ヤマダ")
    }

    let yamadaFamilyPhoto = makeJPPhoneticCard(
      familyName: "山田",
      phoneticFamilyName: "ヤマダ",
      hasPhoto: true
    )
    let yamadaFamilyWithPhoneticGiven = makeJPPhoneticCard(
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )
    let yamadaPrevWithPhoneticGiven = makeJPPhoneticCard(
      previousFamilyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )

    for compatibleYamadaDonor in [yamadaFamilyWithPhoneticGiven, yamadaPrevWithPhoneticGiven] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [yamadaFamilyPhoto, compatibleYamadaDonor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(group.confidence == .high)
      #expect(group.isChecked)
      let merged = group.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .person)
      #expect(merged.givenName.isEmpty)
      #expect(merged.familyName == "山田")
      #expect(merged.phoneticGivenName == "タロウ")
      #expect(merged.phoneticFamilyName == "ヤマダ")
    }

    let taroGivenNoPhoneticPhoto = makeJPPhoneticCard(
      givenName: "太郎",
      hasPhoto: true
    )
    let unverifiedNickPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroGivenNoPhoneticPhoto, taroNickWithPhoneticFamily],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(unverifiedNickPhoneticGroup.confidence == .needsReview)
    #expect(unverifiedNickPhoneticGroup.mergeOperation.survivorMutableContact.phoneticGivenName.isEmpty)
    #expect(
      unverifiedNickPhoneticGroup.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty
    )

    let conflictingJiroReading = makeJPPhoneticCard(
      givenName: "太郎",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "ヤマダ"
    )
    let conflictingReadingGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroGivenPhoto, conflictingJiroReading],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingReadingGroup.confidence == .needsReview)
    #expect(
      conflictingReadingGroup.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ"
    )
    #expect(conflictingReadingGroup.mergeOperation.survivorMutableContact.phoneticFamilyName.isEmpty)
  }

  @Test
  func donorPersonNameCompatibilityEnforcesPhoneticOneSidedSuffixAndSingleComponentAffixGuards()
    throws
  {
    let usPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0192")
      )
    ]
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0192")
      )
    ]

    func makeCompatCard(
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneNumbers = phones
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Homograph Kanji cards with conflicting Furigana readings ("角田 [ツノダ]" vs
    // "角田 太郎 [カクダ タロウ]") and partial-person cards with unverified cross-script phonetics
    // ("Smith [タナカ]" vs "Alice Smith") never graft conflicting primary names or wipe survivor
    // phonetic readings, while verified cross-script/Furigana partial cards ("佐藤 [サトウ]" +
    // "佐藤 花子 [サトウ ハナコ]") enrich at .high confidence.
    let tsunodaPhoto = makeCompatCard(
      familyName: "角田",
      phoneticFamilyName: "ツノダ",
      phones: jpPhone,
      hasPhoto: true
    )
    let kakudaTaro = makeCompatCard(
      givenName: "太郎",
      familyName: "角田",
      nickname: "カクちゃん",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "カクダ",
      phones: jpPhone
    )
    let homographConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [tsunodaPhoto, kakudaTaro],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(homographConflictGroup.confidence == .needsReview)
    #expect(!homographConflictGroup.isChecked)
    let mergedTsunoda = homographConflictGroup.mergeOperation.survivorMutableContact
    #expect(mergedTsunoda.familyName == "角田")
    #expect(mergedTsunoda.givenName.isEmpty)
    #expect(mergedTsunoda.nickname.isEmpty)
    #expect(mergedTsunoda.phoneticFamilyName == "ツノダ")
    #expect(mergedTsunoda.phoneticGivenName.isEmpty)

    let smithPrevTanakaPhoto = makeCompatCard(
      previousFamilyName: "Smith",
      phoneticFamilyName: "タナカ",
      phones: jpPhone,
      hasPhoto: true
    )
    let aliceSmithPlain = makeCompatCard(
      givenName: "Alice",
      familyName: "Smith",
      phones: jpPhone
    )
    let unverifiedOrphanPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithPrevTanakaPhoto, aliceSmithPlain],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(unverifiedOrphanPhoneticGroup.confidence == .needsReview)
    let mergedSmithPrevTanaka = unverifiedOrphanPhoneticGroup.mergeOperation.survivorMutableContact
    #expect(mergedSmithPrevTanaka.givenName.isEmpty)
    #expect(mergedSmithPrevTanaka.familyName.isEmpty)
    #expect(mergedSmithPrevTanaka.previousFamilyName == "Smith")
    #expect(mergedSmithPrevTanaka.phoneticFamilyName == "タナカ")

    let satoPrevVerifiedPhoto = makeCompatCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phones: jpPhone,
      hasPhoto: true
    )
    let satoHanakoVerified = makeCompatCard(
      givenName: "花子",
      familyName: "佐藤",
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "サトウ",
      phones: jpPhone
    )
    let verifiedCrossComponentGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoPrevVerifiedPhoto, satoHanakoVerified],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(verifiedCrossComponentGroup.confidence == .high)
    #expect(verifiedCrossComponentGroup.isChecked)
    let mergedVerifiedSato = verifiedCrossComponentGroup.mergeOperation.survivorMutableContact
    #expect(mergedVerifiedSato.givenName == "花子")
    #expect(mergedVerifiedSato.familyName == "佐藤")
    #expect(mergedVerifiedSato.previousFamilyName == "佐藤")
    #expect(mergedVerifiedSato.phoneticGivenName == "ハナコ")
    #expect(mergedVerifiedSato.phoneticFamilyName == "サトウ")

    // 2. One-sided generational nameSuffix across two core-named cards ("Robert Smith" + "Robert
    // Smith Jr.", and "R. Smith Jr." + "Dr. Robert Edward Smith") stays .needsReview and never
    // grafts child/parent suffixes, prefixes, middle names, initial expansions, or nicknames.
    let fatherRobertPhoto = makeCompatCard(
      givenName: "Robert",
      familyName: "Smith",
      phones: usPhone,
      hasPhoto: true
    )
    let sonRobertJr = makeCompatCard(
      givenName: "Robert",
      middleName: "Lee",
      familyName: "Smith",
      nameSuffix: "Jr.",
      nickname: "Bobby",
      phones: usPhone
    )
    let fatherSurvivorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [fatherRobertPhoto, sonRobertJr],
        defaultRegionCode: "US"
      ).first
    )
    #expect(fatherSurvivorGroup.confidence == .needsReview)
    #expect(!fatherSurvivorGroup.isChecked)
    let mergedFather = fatherSurvivorGroup.mergeOperation.survivorMutableContact
    #expect(mergedFather.givenName == "Robert")
    #expect(mergedFather.middleName.isEmpty)
    #expect(mergedFather.familyName == "Smith")
    #expect(mergedFather.nameSuffix.isEmpty)
    #expect(mergedFather.nickname.isEmpty)

    let sonRSmithJrPhoto = makeCompatCard(
      givenName: "R.",
      familyName: "Smith",
      nameSuffix: "Jr.",
      phones: usPhone,
      hasPhoto: true
    )
    let fatherDrRobertEdward = makeCompatCard(
      namePrefix: "Dr.",
      givenName: "Robert",
      middleName: "Edward",
      familyName: "Smith",
      nickname: "Senior",
      phones: usPhone
    )
    let sonSurvivorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonRSmithJrPhoto, fatherDrRobertEdward],
        defaultRegionCode: "US"
      ).first
    )
    #expect(sonSurvivorGroup.confidence == .needsReview)
    #expect(!sonSurvivorGroup.isChecked)
    let mergedSon = sonSurvivorGroup.mergeOperation.survivorMutableContact
    #expect(mergedSon.namePrefix.isEmpty)
    #expect(mergedSon.givenName == "R.")
    #expect(mergedSon.middleName.isEmpty)
    #expect(mergedSon.familyName == "Smith")
    #expect(mergedSon.nameSuffix == "Jr.")
    #expect(mergedSon.nickname.isEmpty)

    // 3. Single-component core-name prefix & nickname conflict guards: surname-only "Mr. Smith" +
    // "Smith [Mom]", surname-only "Smith" + "Mrs. Smith", given-only "Thomas" + "Dr. Thomas", and
    // given-only "Dr. Maya" + "Maya Patel" never graft conflicting prefixes, nicknames, or
    // surnames, whereas unprefixed given-only "Maya" + "Dr. Maya Patel" and surname-only "Smith"
    // + "Mrs. Alice Smith" still enrich at .high confidence.
    let mrSmithPhoto = makeCompatCard(
      namePrefix: "Mr.",
      familyName: "Smith",
      phones: usPhone,
      hasPhoto: true
    )
    let smithMom = makeCompatCard(
      familyName: "Smith",
      nickname: "Mom",
      phones: usPhone
    )
    let mrSmithVsMomGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [mrSmithPhoto, smithMom],
        defaultRegionCode: "US"
      ).first
    )
    #expect(mrSmithVsMomGroup.confidence == .needsReview)
    #expect(mrSmithVsMomGroup.mergeOperation.survivorMutableContact.namePrefix == "Mr.")
    #expect(mrSmithVsMomGroup.mergeOperation.survivorMutableContact.nickname.isEmpty)

    let plainSmithPhoto = makeCompatCard(
      familyName: "Smith",
      phones: usPhone,
      hasPhoto: true
    )
    let mrsSmithOnly = makeCompatCard(
      namePrefix: "Mrs.",
      familyName: "Smith",
      phones: usPhone
    )
    let smithVsMrsSmithGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [plainSmithPhoto, mrsSmithOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(smithVsMrsSmithGroup.confidence == .needsReview)
    #expect(smithVsMrsSmithGroup.mergeOperation.survivorMutableContact.namePrefix.isEmpty)

    let thomasGivenPhoto = makeCompatCard(
      givenName: "Thomas",
      phones: usPhone,
      hasPhoto: true
    )
    let drThomasGiven = makeCompatCard(
      namePrefix: "Dr.",
      givenName: "Thomas",
      nickname: "Doc",
      phones: usPhone
    )
    let thomasVsDrThomasGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [thomasGivenPhoto, drThomasGiven],
        defaultRegionCode: "US"
      ).first
    )
    #expect(thomasVsDrThomasGroup.confidence == .needsReview)
    #expect(thomasVsDrThomasGroup.mergeOperation.survivorMutableContact.namePrefix.isEmpty)
    #expect(thomasVsDrThomasGroup.mergeOperation.survivorMutableContact.nickname.isEmpty)

    let drMayaPhoto = makeCompatCard(
      namePrefix: "Dr.",
      givenName: "Maya",
      phones: usPhone,
      hasPhoto: true
    )
    let mayaPatelPlain = makeCompatCard(
      givenName: "Maya",
      familyName: "Patel",
      phones: usPhone
    )
    let drMayaVsMayaPatelGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drMayaPhoto, mayaPatelPlain],
        defaultRegionCode: "US"
      ).first
    )
    #expect(drMayaVsMayaPatelGroup.confidence == .needsReview)
    #expect(drMayaVsMayaPatelGroup.mergeOperation.survivorMutableContact.namePrefix == "Dr.")
    #expect(drMayaVsMayaPatelGroup.mergeOperation.survivorMutableContact.givenName == "Maya")
    #expect(drMayaVsMayaPatelGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)

    let mayaPlainPhoto = makeCompatCard(
      givenName: "Maya",
      phones: usPhone,
      hasPhoto: true
    )
    let drMayaPatel = makeCompatCard(
      namePrefix: "Dr.",
      givenName: "Maya",
      familyName: "Patel",
      phones: usPhone
    )
    let mayaEnrichGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [mayaPlainPhoto, drMayaPatel],
        defaultRegionCode: "US"
      ).first
    )
    #expect(mayaEnrichGroup.confidence == .high)
    #expect(mayaEnrichGroup.isChecked)
    #expect(mayaEnrichGroup.mergeOperation.survivorMutableContact.namePrefix == "Dr.")
    #expect(mayaEnrichGroup.mergeOperation.survivorMutableContact.givenName == "Maya")
    #expect(mayaEnrichGroup.mergeOperation.survivorMutableContact.familyName == "Patel")

    let mrsAliceSmith = makeCompatCard(
      namePrefix: "Mrs.",
      givenName: "Alice",
      familyName: "Smith",
      phones: usPhone
    )
    let smithToMrsAliceGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [plainSmithPhoto, mrsAliceSmith],
        defaultRegionCode: "US"
      ).first
    )
    #expect(smithToMrsAliceGroup.confidence == .high)
    #expect(smithToMrsAliceGroup.isChecked)
    #expect(smithToMrsAliceGroup.mergeOperation.survivorMutableContact.namePrefix == "Mrs.")
    #expect(smithToMrsAliceGroup.mergeOperation.survivorMutableContact.givenName == "Alice")
    #expect(smithToMrsAliceGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
  }

  @Test
  func threeCardNamelessSurvivorSeedsPersonIdentityFromHighestRankedAbsorbedDonorBeforeBackfill()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0193")
      )
    ]

    func makeRankedCard(
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      phoneticFamilyName: String = "",
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneNumbers = sharedPhone
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelHome, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // Nameless survivor outscores both absorbed donors via photo (+20 + 6 + 3*5 = 41), while
    // AbsorbedRank1 outscores AbsorbedRank2 via emails so survivorship order is strictly
    // [namelessSurvivor, absorbedRank1, absorbedRank2].
    let namelessSurvivor = makeRankedCard(
      emails: ["home1@example.com", "home2@example.com", "home3@example.com"],
      hasPhoto: true
    )

    // 1. [NamelessSurvivor, AbsorbedRank1(nickname: "Mom", phoneticFamilyName: "サトウ"),
    // AbsorbedRank2(givenName: "Alice", familyName: "Smith", previousFamilyName: "Jones",
    // namePrefix: "Dr.")]: AbsorbedRank1 ("Mom") wins person identity and phonetics without being
    // usurped by lower-ranked AbsorbedRank2's earlier givenName/familyName/prefix/prevFamily loops.
    let momRank1 = makeRankedCard(
      nickname: "Mom",
      phoneticFamilyName: "サトウ",
      emails: ["mom1@example.com", "mom2@example.com", "mom3@example.com", "mom4@example.com"]
    )
    let aliceRank2 = makeRankedCard(
      namePrefix: "Dr.",
      givenName: "Alice",
      familyName: "Smith",
      previousFamilyName: "Jones",
      phoneticFamilyName: "スミス"
    )
    let momThreeCardGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessSurvivor, momRank1, aliceRank2],
        defaultRegionCode: "US"
      ).first
    )
    #expect(momThreeCardGroup.confidence == .needsReview)
    #expect(momThreeCardGroup.mergeOperation.survivorIdentifier == namelessSurvivor.identifier)
    #expect(momThreeCardGroup.sourceContacts[1].identifier == momRank1.identifier)
    #expect(momThreeCardGroup.sourceContacts[2].identifier == aliceRank2.identifier)
    let mergedMomFirst = momThreeCardGroup.mergeOperation.survivorMutableContact
    #expect(mergedMomFirst.nickname == "Mom")
    #expect(mergedMomFirst.givenName.isEmpty)
    #expect(mergedMomFirst.familyName.isEmpty)
    #expect(mergedMomFirst.namePrefix.isEmpty)
    #expect(mergedMomFirst.previousFamilyName.isEmpty)
    #expect(mergedMomFirst.phoneticFamilyName == "サトウ")
    #expect(momThreeCardGroup.mergedPreview.displayName == "Mom")

    // 2. [NamelessSurvivor, AbsorbedRank1(middleName: "Marie"), AbsorbedRank2(givenName: "Bob",
    // familyName: "Jones")] and [NamelessSurvivor, AbsorbedRank1(nameSuffix: "Jr."),
    // AbsorbedRank2(givenName: "Robert", familyName: "Smith")]: higher-ranked middleName-only and
    // suffix-only absorbed cards reject conflicting lower-ranked core-name cards, AND Make Primary
    // on a plain nameless card honors AbsorbedRank1 identically.
    let marieRank1 = makeRankedCard(
      middleName: "Marie",
      emails: ["marie1@example.com", "marie2@example.com", "marie3@example.com", "marie4@example.com"]
    )
    let bobJonesRank2 = makeRankedCard(
      givenName: "Bob",
      familyName: "Jones"
    )
    let marieThreeCardGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessSurvivor, marieRank1, bobJonesRank2],
        defaultRegionCode: "US"
      ).first
    )
    let mergedMarieFirst = marieThreeCardGroup.mergeOperation.survivorMutableContact
    #expect(mergedMarieFirst.middleName == "Marie")
    #expect(mergedMarieFirst.givenName.isEmpty)
    #expect(mergedMarieFirst.familyName.isEmpty)
    #expect(marieThreeCardGroup.mergedPreview.displayName == "Marie")

    let jrRank1 = makeRankedCard(
      nameSuffix: "Jr.",
      emails: ["jr1@example.com", "jr2@example.com", "jr3@example.com", "jr4@example.com"]
    )
    let robertPlainRank2 = makeRankedCard(
      givenName: "Robert",
      familyName: "Smith"
    )
    let namelessPlain = makeRankedCard()
    let jrMakePrimaryBase = try #require(
      DuplicateDetector.detectGroups(
        from: [jrRank1, robertPlainRank2, namelessPlain],
        defaultRegionCode: "US"
      ).first
    )
    var makeNamelessSurvivor = DuplicateMergeCustomization()
    makeNamelessSurvivor.preferredSurvivorID = namelessPlain.identifier
    let jrMadePrimaryGroup = ContactMerger.rebuildDuplicateGroup(
      jrMakePrimaryBase,
      with: makeNamelessSurvivor,
      defaultRegionCode: "US"
    )
    let mergedJrFirst = jrMadePrimaryGroup.mergeOperation.survivorMutableContact
    #expect(jrMadePrimaryGroup.mergeOperation.survivorIdentifier == namelessPlain.identifier)
    #expect(mergedJrFirst.nameSuffix == "Jr.")
    #expect(mergedJrFirst.givenName.isEmpty)
    #expect(mergedJrFirst.familyName.isEmpty)
    #expect(jrMadePrimaryGroup.mergedPreview.displayName == "Jr.")

    // 3. Compatible lower-ranked AbsorbedRank2 still enriches higher-ranked AbsorbedRank1 at .high
    // confidence (e.g. [NamelessSurvivor, AbsorbedRank1(nickname: "Rob"), AbsorbedRank2(givenName:
    // "Rob", familyName: "Smith")]).
    let robNickRank1 = makeRankedCard(
      nickname: "Rob",
      emails: ["rob1@example.com", "rob2@example.com", "rob3@example.com", "rob4@example.com"]
    )
    let robSmithRank2 = makeRankedCard(
      givenName: "Rob",
      familyName: "Smith"
    )
    let compatibleThreeCardGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessSurvivor, robNickRank1, robSmithRank2],
        defaultRegionCode: "US"
      ).first
    )
    #expect(compatibleThreeCardGroup.confidence == .high)
    #expect(compatibleThreeCardGroup.isChecked)
    let mergedCompatible = compatibleThreeCardGroup.mergeOperation.survivorMutableContact
    #expect(mergedCompatible.givenName == "Rob")
    #expect(mergedCompatible.familyName == "Smith")
    #expect(mergedCompatible.nickname == "Rob")
    #expect(compatibleThreeCardGroup.mergedPreview.displayName == "Rob Smith")
  }

  @Test
  func kanaPersonNameBackfillDeduplicatesCrossScriptAndMiddleDotBoundaryTokensWhilePreservingDakuten()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-5555-0194")
      )
    ]

    func makeKanaNameCard(
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.phoneNumbers = jpPhone
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Hiragana surname survivor ("やまだ") + Katakana unstructured givenName donor ("タロウ ヤマダ"
    // or "タロウ・ヤマダ" or halfwidth "ﾀﾛｳ･ﾔﾏﾀﾞ"), and Katakana surname survivor ("ヤマダ") +
    // middle-dot givenName donor ("タロウ・ヤマダ" or "タロウ・ケン・ヤマダ"), strip the duplicate
    // trailing surname token cleanly without leaving dangling middle dots.
    let hiraganaYamadaPhoto = makeKanaNameCard(
      familyName: "やまだ",
      hasPhoto: true
    )
    let katakanaSpaceDonor = makeKanaNameCard(givenName: "タロウ ヤマダ")
    let katakanaDotDonor = makeKanaNameCard(givenName: "タロウ・ヤマダ")
    let halfwidthDotDonor = makeKanaNameCard(givenName: "ﾀﾛｳ･ﾔﾏﾀﾞ")

    let spaceStrippedGroup = ContactMerger.makeDuplicateGroup(
      from: [hiraganaYamadaPhoto, katakanaSpaceDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(spaceStrippedGroup.mergeOperation.survivorMutableContact.familyName == "やまだ")
    #expect(spaceStrippedGroup.mergeOperation.survivorMutableContact.givenName == "タロウ")

    let dotAgainstHiraganaGroup = ContactMerger.makeDuplicateGroup(
      from: [hiraganaYamadaPhoto, katakanaDotDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(dotAgainstHiraganaGroup.mergeOperation.survivorMutableContact.familyName == "やまだ")
    #expect(dotAgainstHiraganaGroup.mergeOperation.survivorMutableContact.givenName == "タロウ")

    let halfwidthStrippedGroup = ContactMerger.makeDuplicateGroup(
      from: [hiraganaYamadaPhoto, halfwidthDotDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(halfwidthStrippedGroup.mergeOperation.survivorMutableContact.familyName == "やまだ")
    #expect(halfwidthStrippedGroup.mergeOperation.survivorMutableContact.givenName == "ﾀﾛｳ")

    let katakanaYamadaPhoto = makeKanaNameCard(
      familyName: "ヤマダ",
      hasPhoto: true
    )
    let dotAgainstKatakanaGroup = ContactMerger.makeDuplicateGroup(
      from: [katakanaYamadaPhoto, katakanaDotDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(dotAgainstKatakanaGroup.mergeOperation.survivorMutableContact.familyName == "ヤマダ")
    #expect(dotAgainstKatakanaGroup.mergeOperation.survivorMutableContact.givenName == "タロウ")

    let threeTokenDotDonor = makeKanaNameCard(givenName: "タロウ・ケン・ヤマダ")
    let threeTokenGroup = ContactMerger.makeDuplicateGroup(
      from: [katakanaYamadaPhoto, threeTokenDotDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(threeTokenGroup.mergeOperation.survivorMutableContact.familyName == "ヤマダ")
    #expect(threeTokenGroup.mergeOperation.survivorMutableContact.givenName == "タロウ・ケン")

    // 2. Reverse survivorship order (unstructured "タロウ・ヤマダ" survivor + "やまだ" surname-only
    // donor) and cross-script middleName boundary deduplication ("たろう・けん" + middleName "ケン")
    // avoid duplicating boundary Kana tokens, while initial upgrades ("T." + "やまだ" +
    // "Taro・ヤマダ") strip middle-dot surname suffixes cleanly.
    let unstructuredDotPhoto = makeKanaNameCard(
      givenName: "タロウ・ヤマダ",
      hasPhoto: true
    )
    let hiraganaYamadaPlain = makeKanaNameCard(familyName: "やまだ")
    let reverseFamilyDedupGroup = ContactMerger.makeDuplicateGroup(
      from: [unstructuredDotPhoto, hiraganaYamadaPlain],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(
      reverseFamilyDedupGroup.mergeOperation.survivorMutableContact.givenName == "タロウ・ヤマダ"
    )
    #expect(reverseFamilyDedupGroup.mergeOperation.survivorMutableContact.familyName.isEmpty)

    let hiraganaGivenWithMiddleDotPhoto = makeKanaNameCard(
      givenName: "たろう・けん",
      familyName: "やまだ",
      hasPhoto: true
    )
    let katakanaMiddleDonor = makeKanaNameCard(
      givenName: "タロウ・ケン",
      middleName: "ケン",
      familyName: "ヤマダ"
    )
    let middleDedupGroup = ContactMerger.makeDuplicateGroup(
      from: [hiraganaGivenWithMiddleDotPhoto, katakanaMiddleDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(middleDedupGroup.mergeOperation.survivorMutableContact.middleName.isEmpty)

    let initialMixedPhoto = makeKanaNameCard(
      givenName: "T.",
      middleName: "K.",
      familyName: "やまだ",
      hasPhoto: true
    )
    let expandedMixedDonor = makeKanaNameCard(
      givenName: "Taro・Ken・ヤマダ",
      familyName: "ヤマダ"
    )
    let initialMixedGroup = ContactMerger.makeDuplicateGroup(
      from: [initialMixedPhoto, expandedMixedDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(initialMixedGroup.mergeOperation.survivorMutableContact.givenName == "Taro")
    #expect(initialMixedGroup.mergeOperation.survivorMutableContact.middleName == "Ken")
    #expect(initialMixedGroup.mergeOperation.survivorMutableContact.familyName == "やまだ")

    // 3. Voiced dakuten distinctions remain preserved ("タロウ" + "やまだ" with middleName "だろう"
    // does not falsely collapse "だろう" into voiceless "たろう").
    let hiraganaTaroYamadaPhoto = makeKanaNameCard(
      givenName: "たろう",
      familyName: "やまだ",
      hasPhoto: true
    )
    let voicedDaroMiddleDonor = makeKanaNameCard(
      givenName: "タロウ",
      middleName: "ダロウ",
      familyName: "ヤマダ"
    )
    let dakutenMiddlePreservedGroup = ContactMerger.makeDuplicateGroup(
      from: [hiraganaTaroYamadaPhoto, voicedDaroMiddleDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(dakutenMiddlePreservedGroup.mergeOperation.survivorMutableContact.middleName == "ダロウ")
  }

  @Test
  func punctuatedSingleSegmentGivenNamesDoNotDuplicateMiddleOrFamilyTokensDuringMerge() throws {
    let usPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 214-555-0195")
      )
    ]

    func makePunctuatedNameCard(
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.phoneNumbers = usPhone
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Compound single-word names ("O'Neill", "Jean-Luc", Catalan "Col·legi") never detach
    // trailing fragments across internal apostrophes, hyphens, or non-Kana middle dots—avoiding
    // fabricated "O'Neill Neill", "Jean-Luc Luc", and "Col·legi Legi" merges and flagging
    // structured-surname vs. single-segment compound-given pairs for review.
    let neillFamilyPhoto = makePunctuatedNameCard(familyName: "Neill", hasPhoto: true)
    let oNeillGivenOnly = makePunctuatedNameCard(givenName: "O'Neill")
    let neillGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [neillFamilyPhoto, oNeillGivenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(neillGroup.confidence == .needsReview)
    #expect(neillGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(neillGroup.mergeOperation.survivorMutableContact.familyName == "Neill")

    let oInitialNeillPhoto = makePunctuatedNameCard(
      givenName: "O.",
      familyName: "Neill",
      hasPhoto: true
    )
    let oInitialVsONeillGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [oInitialNeillPhoto, oNeillGivenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(oInitialVsONeillGroup.confidence == .needsReview)
    #expect(oInitialVsONeillGroup.mergeOperation.survivorMutableContact.givenName == "O.")
    #expect(oInitialVsONeillGroup.mergeOperation.survivorMutableContact.familyName == "Neill")

    let lucFamilyPhoto = makePunctuatedNameCard(familyName: "Luc", hasPhoto: true)
    let jeanLucGivenOnly = makePunctuatedNameCard(givenName: "Jean-Luc")
    let lucGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [lucFamilyPhoto, jeanLucGivenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(lucGroup.confidence == .needsReview)
    #expect(lucGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(lucGroup.mergeOperation.survivorMutableContact.familyName == "Luc")

    let jeanStructuredLuc = makePunctuatedNameCard(
      givenName: "Jean",
      familyName: "Luc",
      hasPhoto: true
    )
    let jeanLucVsStructuredGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jeanStructuredLuc, jeanLucGivenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jeanLucVsStructuredGroup.confidence == .needsReview)
    #expect(jeanLucVsStructuredGroup.mergeOperation.survivorMutableContact.givenName == "Jean")
    #expect(jeanLucVsStructuredGroup.mergeOperation.survivorMutableContact.familyName == "Luc")

    let legiFamilyPhoto = makePunctuatedNameCard(familyName: "Legi", hasPhoto: true)
    let collegiGivenOnly = makePunctuatedNameCard(givenName: "Col·legi")
    let collegiGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [legiFamilyPhoto, collegiGivenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(collegiGroup.confidence == .needsReview)
    #expect(collegiGroup.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(collegiGroup.mergeOperation.survivorMutableContact.familyName == "Legi")

    let colStructuredLegi = makePunctuatedNameCard(
      givenName: "Col",
      familyName: "Legi",
      hasPhoto: true
    )
    let collegiVsStructuredGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [colStructuredLegi, collegiGivenOnly],
        defaultRegionCode: "US"
      ).first
    )
    #expect(collegiVsStructuredGroup.confidence == .needsReview)
    #expect(collegiVsStructuredGroup.mergeOperation.survivorMutableContact.givenName == "Col")
    #expect(collegiVsStructuredGroup.mergeOperation.survivorMutableContact.familyName == "Legi")

    // 2. Dotted multi-component single-segment givenName values ("J.R.", "J.Ewing") never
    // duplicate existing middleName ("R." / "Robert") or familyName ("Ewing") during initial
    // upgrades or empty-givenName backfill, while upgrading "J." -> "J.R." when middleName is
    // empty and expanding genuine single-word names like "J." -> "John" and "J." -> "Jean-Luc".
    let jInitialRMiddleEwingPhoto = makePunctuatedNameCard(
      givenName: "J.",
      middleName: "R.",
      familyName: "Ewing",
      hasPhoto: true
    )
    let jrDottedEwingDonor = makePunctuatedNameCard(
      givenName: "J.R.",
      familyName: "Ewing"
    )
    let jrWithInitialMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialRMiddleEwingPhoto, jrDottedEwingDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jrWithInitialMiddleGroup.confidence == .high)
    #expect(jrWithInitialMiddleGroup.mergeOperation.survivorMutableContact.givenName == "J.")
    #expect(jrWithInitialMiddleGroup.mergeOperation.survivorMutableContact.middleName == "R.")
    #expect(jrWithInitialMiddleGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    let jInitialRobertMiddleEwingPhoto = makePunctuatedNameCard(
      givenName: "J.",
      middleName: "Robert",
      familyName: "Ewing",
      hasPhoto: true
    )
    let jrWithFullMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialRobertMiddleEwingPhoto, jrDottedEwingDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jrWithFullMiddleGroup.confidence == .high)
    #expect(jrWithFullMiddleGroup.mergeOperation.survivorMutableContact.givenName == "J.")
    #expect(jrWithFullMiddleGroup.mergeOperation.survivorMutableContact.middleName == "Robert")
    #expect(jrWithFullMiddleGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    let jInitialEwingPhoto = makePunctuatedNameCard(
      givenName: "J.",
      familyName: "Ewing",
      hasPhoto: true
    )
    let jDotEwingDonor = makePunctuatedNameCard(
      givenName: "J.Ewing",
      familyName: "Ewing"
    )
    let jDotEwingUpgradeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialEwingPhoto, jDotEwingDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jDotEwingUpgradeGroup.confidence == .high)
    #expect(jDotEwingUpgradeGroup.mergeOperation.survivorMutableContact.givenName == "J.")
    #expect(jDotEwingUpgradeGroup.mergeOperation.survivorMutableContact.middleName.isEmpty)
    #expect(jDotEwingUpgradeGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    let emptyGivenRobertEwingPhoto = makePunctuatedNameCard(
      middleName: "Robert",
      familyName: "Ewing",
      hasPhoto: true
    )
    let jrBackfillWithMiddleGroup = ContactMerger.makeDuplicateGroup(
      from: [emptyGivenRobertEwingPhoto, jrDottedEwingDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "US"
    )
    #expect(jrBackfillWithMiddleGroup.mergeOperation.survivorMutableContact.givenName == "J.")
    #expect(jrBackfillWithMiddleGroup.mergeOperation.survivorMutableContact.middleName == "Robert")
    #expect(jrBackfillWithMiddleGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    let emptyGivenEwingPhoto = makePunctuatedNameCard(
      familyName: "Ewing",
      hasPhoto: true
    )
    let jDotEwingBackfillGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [emptyGivenEwingPhoto, jDotEwingDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jDotEwingBackfillGroup.confidence == .high)
    #expect(jDotEwingBackfillGroup.mergeOperation.survivorMutableContact.givenName == "J.")
    #expect(jDotEwingBackfillGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    // When merged.middleName is empty, "J." + "Ewing" paired with "J.R." + "Ewing" validly upgrades
    // "J." to "J.R." ("J.R. Ewing"), and genuine expansions ("J." -> "John", "J." -> "Jean-Luc")
    // continue to expand cleanly.
    let jrValidUpgradeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialEwingPhoto, jrDottedEwingDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jrValidUpgradeGroup.confidence == .high)
    #expect(jrValidUpgradeGroup.mergeOperation.survivorMutableContact.givenName == "J.R.")
    #expect(jrValidUpgradeGroup.mergeOperation.survivorMutableContact.middleName.isEmpty)
    #expect(jrValidUpgradeGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    let johnEwingDonor = makePunctuatedNameCard(
      givenName: "John",
      familyName: "Ewing"
    )
    let johnValidUpgradeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialEwingPhoto, johnEwingDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(johnValidUpgradeGroup.confidence == .high)
    #expect(johnValidUpgradeGroup.mergeOperation.survivorMutableContact.givenName == "John")
    #expect(johnValidUpgradeGroup.mergeOperation.survivorMutableContact.familyName == "Ewing")

    let jInitialPicardPhoto = makePunctuatedNameCard(
      givenName: "J.",
      familyName: "Picard",
      hasPhoto: true
    )
    let jeanLucPicardDonor = makePunctuatedNameCard(
      givenName: "Jean-Luc",
      familyName: "Picard"
    )
    let jeanLucValidUpgradeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialPicardPhoto, jeanLucPicardDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jeanLucValidUpgradeGroup.confidence == .high)
    #expect(
      jeanLucValidUpgradeGroup.mergeOperation.survivorMutableContact.givenName == "Jean-Luc"
    )
    #expect(jeanLucValidUpgradeGroup.mergeOperation.survivorMutableContact.familyName == "Picard")
  }

  @Test
  func phoneticOrganizationCardsWithEmptyOrgNameAndPrimaryPersonFieldsPreservePhoneticOrgAndBackfillFurigana()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0196")
      )
    ]

    func makePhoneticOrgRepCard(
      contactType: CNContactType = .organization,
      givenName: String = "",
      familyName: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = jpPhone
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Nameless survivor (via photo richness and via Make Primary) absorbing an .organization
    // card with empty organizationName, phoneticOrganizationName == "ソニー", and primary
    // contact-person fields ("山田 太郎 [ヤマダ タロウ]") preserves phoneticOrganizationName == "ソニー"
    // alongside contactType == .organization and all contact-person Furigana.
    let namelessPhotoSurvivor = makePhoneticOrgRepCard(
      contactType: .person,
      emails: ["photo1@example.jp", "photo2@example.jp", "photo3@example.jp"],
      hasPhoto: true
    )
    let namelessPlain = makePhoneticOrgRepCard(contactType: .person)
    let sonyPhoneticOrgWithPrimaryRep = makePhoneticOrgRepCard(
      contactType: .organization,
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )

    let photoSurvivorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPhotoSurvivor, sonyPhoneticOrgWithPrimaryRep],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(photoSurvivorGroup.confidence == .high)
    #expect(photoSurvivorGroup.isChecked)
    #expect(
      photoSurvivorGroup.mergeOperation.survivorIdentifier == namelessPhotoSurvivor.identifier
    )
    let mergedFromPhotoSurvivor = photoSurvivorGroup.mergeOperation.survivorMutableContact
    #expect(mergedFromPhotoSurvivor.contactType == .organization)
    #expect(mergedFromPhotoSurvivor.organizationName.isEmpty)
    #expect(mergedFromPhotoSurvivor.phoneticOrganizationName == "ソニー")
    #expect(mergedFromPhotoSurvivor.givenName == "太郎")
    #expect(mergedFromPhotoSurvivor.familyName == "山田")
    #expect(mergedFromPhotoSurvivor.phoneticGivenName == "タロウ")
    #expect(mergedFromPhotoSurvivor.phoneticFamilyName == "ヤマダ")

    let baseMakePrimaryGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPhoneticOrgWithPrimaryRep, namelessPlain],
        defaultRegionCode: "JP"
      ).first
    )
    var makeNamelessPrimary = DuplicateMergeCustomization()
    makeNamelessPrimary.preferredSurvivorID = namelessPlain.identifier
    let madePrimaryGroup = ContactMerger.rebuildDuplicateGroup(
      baseMakePrimaryGroup,
      with: makeNamelessPrimary,
      defaultRegionCode: "JP"
    )
    #expect(madePrimaryGroup.mergeOperation.survivorIdentifier == namelessPlain.identifier)
    let mergedMadePrimary = madePrimaryGroup.mergeOperation.survivorMutableContact
    #expect(mergedMadePrimary.contactType == .organization)
    #expect(mergedMadePrimary.organizationName.isEmpty)
    #expect(mergedMadePrimary.phoneticOrganizationName == "ソニー")
    #expect(mergedMadePrimary.givenName == "太郎")
    #expect(mergedMadePrimary.familyName == "山田")
    #expect(mergedMadePrimary.phoneticGivenName == "タロウ")
    #expect(mergedMadePrimary.phoneticFamilyName == "ヤマダ")

    // 2. Two .high-confidence .organization cards with empty organizationName,
    // phoneticOrganizationName == "ソニー", and single-component givenName == "太郎" backfill
    // compatible empty-slot phoneticFamilyName ("ヤマダ") across both survivorship orders and a
    // 3-card nameless-survivor merge.
    let sonyTaroGivenPhoneticPhoto = makePhoneticOrgRepCard(
      contactType: .organization,
      givenName: "太郎",
      phoneticGivenName: "タロウ",
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )
    let sonyTaroWithYamadaFurigana = makePhoneticOrgRepCard(
      contactType: .organization,
      givenName: "太郎",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )

    let emptySlotForwardGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyTaroGivenPhoneticPhoto, sonyTaroWithYamadaFurigana],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(emptySlotForwardGroup.confidence == .high)
    #expect(emptySlotForwardGroup.isChecked)
    let mergedForward = emptySlotForwardGroup.mergeOperation.survivorMutableContact
    #expect(mergedForward.contactType == .organization)
    #expect(mergedForward.phoneticOrganizationName == "ソニー")
    #expect(mergedForward.givenName == "太郎")
    #expect(mergedForward.familyName.isEmpty)
    #expect(mergedForward.phoneticGivenName == "タロウ")
    #expect(mergedForward.phoneticFamilyName == "ヤマダ")

    let threeCardNamelessPlusTwoSony = try #require(
      DuplicateDetector.detectGroups(
        from: [
          namelessPhotoSurvivor,
          makePhoneticOrgRepCard(
            contactType: .organization,
            givenName: "太郎",
            phoneticGivenName: "タロウ",
            phoneticOrganizationName: "ソニー",
            emails: ["rep@sony.example.jp"]
          ),
          sonyTaroWithYamadaFurigana,
        ],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(threeCardNamelessPlusTwoSony.confidence == .high)
    let mergedThreeCard = threeCardNamelessPlusTwoSony.mergeOperation.survivorMutableContact
    #expect(mergedThreeCard.contactType == .organization)
    #expect(mergedThreeCard.phoneticOrganizationName == "ソニー")
    #expect(mergedThreeCard.givenName == "太郎")
    #expect(mergedThreeCard.phoneticGivenName == "タロウ")
    #expect(mergedThreeCard.phoneticFamilyName == "ヤマダ")

    // 3. Phonetic-only .organization survivor ("ソニー" without primary person fields) absorbing
    // compatible .organization donor ("ソニー" + "山田 太郎 [ヤマダ タロウ]") also preserves "ソニー".
    let sonyPhoneticOnlyPhoto = makePhoneticOrgRepCard(
      contactType: .organization,
      phoneticOrganizationName: "ソニー",
      hasPhoto: true
    )
    let sonyPhoneticOnlyPlusRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyPhoneticOnlyPhoto, sonyPhoneticOrgWithPrimaryRep],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(sonyPhoneticOnlyPlusRepGroup.confidence == .high)
    let mergedFromPhoneticOnlyOrg =
      sonyPhoneticOnlyPlusRepGroup.mergeOperation.survivorMutableContact
    #expect(mergedFromPhoneticOnlyOrg.contactType == .organization)
    #expect(mergedFromPhoneticOnlyOrg.phoneticOrganizationName == "ソニー")
    #expect(mergedFromPhoneticOnlyOrg.givenName == "太郎")
    #expect(mergedFromPhoneticOnlyOrg.familyName == "山田")
    #expect(mergedFromPhoneticOnlyOrg.phoneticGivenName == "タロウ")
    #expect(mergedFromPhoneticOnlyOrg.phoneticFamilyName == "ヤマダ")
  }

  @Test
  func middleNameOnlyInitialAndPrefixHighConfidenceMergesExpandMiddleAndPreserveAbsorbedFields()
    throws
  {
    let usPhone = [
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0197")
      )
    ]

    func makeMiddleOnlyCard(
      namePrefix: String = "",
      middleName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      phoneticMiddleName: String = "",
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.namePrefix = namePrefix
      mutable.middleName = middleName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneNumbers = usPhone
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Middle-name-only 1-letter initial survivor ("M." + photo) absorbing full middle-name
    // donor ("Ms." + "Marie" + previousFamilyName "Bouvier" + phoneticMiddleName "マリー") merges
    // at .high confidence, upgrades "M." -> "Marie", and preserves "Ms.", "Bouvier", and "マリー".
    let mInitialPhoto = makeMiddleOnlyCard(
      middleName: "M.",
      hasPhoto: true
    )
    let msMarieBouvier = makeMiddleOnlyCard(
      namePrefix: "Ms.",
      middleName: "Marie",
      previousFamilyName: "Bouvier",
      phoneticMiddleName: "マリー"
    )
    let initialSurvivorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [mInitialPhoto, msMarieBouvier],
        defaultRegionCode: "US"
      ).first
    )
    #expect(initialSurvivorGroup.confidence == .high)
    #expect(initialSurvivorGroup.isChecked)
    #expect(initialSurvivorGroup.mergeOperation.survivorIdentifier == mInitialPhoto.identifier)
    let mergedFromInitial = initialSurvivorGroup.mergeOperation.survivorMutableContact
    #expect(mergedFromInitial.namePrefix == "Ms.")
    #expect(mergedFromInitial.middleName == "Marie")
    #expect(mergedFromInitial.previousFamilyName == "Bouvier")
    #expect(mergedFromInitial.phoneticMiddleName == "マリー")

    // 2. Alphabetic prefix middle-name survivor ("Mar" + photo) absorbing "Ms. Marie [マリー]"
    // also upgrades "Mar" -> "Marie" and preserves "Ms.", "Bouvier", and "マリー".
    let marPrefixPhoto = makeMiddleOnlyCard(
      middleName: "Mar",
      hasPhoto: true
    )
    let prefixSurvivorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [marPrefixPhoto, msMarieBouvier],
        defaultRegionCode: "US"
      ).first
    )
    #expect(prefixSurvivorGroup.confidence == .high)
    #expect(prefixSurvivorGroup.isChecked)
    let mergedFromPrefix = prefixSurvivorGroup.mergeOperation.survivorMutableContact
    #expect(mergedFromPrefix.namePrefix == "Ms.")
    #expect(mergedFromPrefix.middleName == "Marie")
    #expect(mergedFromPrefix.previousFamilyName == "Bouvier")
    #expect(mergedFromPrefix.phoneticMiddleName == "マリー")

    // 3. When the initial survivor ("M." + photo) itself carries phoneticMiddleName ("マリー") and
    // the absorbed donor expands "M." -> "Marie" without Furigana, "マリー" is still preserved.
    let mInitialWithFuriganaPhoto = makeMiddleOnlyCard(
      middleName: "M.",
      phoneticMiddleName: "マリー",
      hasPhoto: true
    )
    let marieWithoutFurigana = makeMiddleOnlyCard(
      namePrefix: "Ms.",
      middleName: "Marie",
      previousFamilyName: "Bouvier"
    )
    let survivorFuriganaPreservedGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [mInitialWithFuriganaPhoto, marieWithoutFurigana],
        defaultRegionCode: "US"
      ).first
    )
    #expect(survivorFuriganaPreservedGroup.confidence == .high)
    let mergedPreservingSurvivorFurigana =
      survivorFuriganaPreservedGroup.mergeOperation.survivorMutableContact
    #expect(mergedPreservingSurvivorFurigana.namePrefix == "Ms.")
    #expect(mergedPreservingSurvivorFurigana.middleName == "Marie")
    #expect(mergedPreservingSurvivorFurigana.previousFamilyName == "Bouvier")
    #expect(mergedPreservingSurvivorFurigana.phoneticMiddleName == "マリー")

    // 4. Conflicting middle-name-only cards ("Marie" vs "Elizabeth") remain .needsReview and
    // never overwrite or absorb conflicting fields.
    let elizabethDonor = makeMiddleOnlyCard(
      namePrefix: "Dr.",
      middleName: "Elizabeth",
      previousFamilyName: "Taylor",
      phoneticMiddleName: "エリザベス"
    )
    let conflictingMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [mInitialPhoto, elizabethDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(conflictingMiddleGroup.confidence == .needsReview)
    let mergedConflicting = conflictingMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedConflicting.namePrefix.isEmpty)
    #expect(mergedConflicting.middleName == "M.")
    #expect(mergedConflicting.previousFamilyName.isEmpty)
    #expect(mergedConflicting.phoneticMiddleName.isEmpty)
  }

  @Test
  func mixedScriptLatinAndKanaNamesFoldNonKanaDiacriticsWhilePreservingKanaDakutenAcrossDetectionAndMerge()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-5555-0198")
      )
    ]

    func makeMixedScriptCard(
      contactType: CNContactType = .person,
      namePrefix: String = "",
      givenName: String = "",
      familyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = jpPhone
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Mixed Latin+Kana person names ("José タロウ" vs "Jose タロウ", including decomposed
    // accents and Hiragana "Jose たろう" phonetic readings) fold non-Kana diacritics in
    // ContactMerger just like DuplicateDetector—absorbing familyName, namePrefix, nickname, and
    // Furigana losslessly.
    let joseAccentedPhoto = makeMixedScriptCard(
      givenName: "José タロウ",
      hasPhoto: true
    )
    let josePlainRich = makeMixedScriptCard(
      namePrefix: "Dr.",
      givenName: "Jose タロウ",
      familyName: "山田",
      nickname: "ホセ",
      phoneticGivenName: "Jose\u{0301} たろう",
      phoneticFamilyName: "ヤマダ"
    )
    let mixedPersonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [joseAccentedPhoto, josePlainRich],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(mixedPersonGroup.confidence == .high)
    #expect(mixedPersonGroup.isChecked)
    let mergedMixedPerson = mixedPersonGroup.mergeOperation.survivorMutableContact
    #expect(mergedMixedPerson.namePrefix == "Dr.")
    #expect(mergedMixedPerson.givenName == "José タロウ")
    #expect(mergedMixedPerson.familyName == "山田")
    #expect(mergedMixedPerson.nickname == "ホセ")
    #expect(mergedMixedPerson.phoneticGivenName == "Jose\u{0301} たろう")
    #expect(mergedMixedPerson.phoneticFamilyName == "ヤマダ")

    let joseHiraganaPrimaryDonor = makeMixedScriptCard(
      namePrefix: "Dr.",
      givenName: "Jose たろう",
      familyName: "山田",
      nickname: "ホセ"
    )
    let crossScriptPrimaryMerged = ContactMerger.makeDuplicateGroup(
      from: [joseAccentedPhoto, joseHiraganaPrimaryDonor],
      reason: "Same phone number",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    ).mergeOperation.survivorMutableContact
    #expect(crossScriptPrimaryMerged.namePrefix == "Dr.")
    #expect(crossScriptPrimaryMerged.familyName == "山田")
    #expect(crossScriptPrimaryMerged.nickname == "ホセ")

    // Mixed-script phonetic readings ("Jose タロウ" vs "José たろう") also match at .high
    // confidence without false phonetic conflict flags.
    let joseWithPlainPhoneticPhoto = makeMixedScriptCard(
      givenName: "José タロウ",
      phoneticGivenName: "Jose タロウ",
      hasPhoto: true
    )
    let mixedPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [joseWithPlainPhoneticPhoto, josePlainRich],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(mixedPhoneticGroup.confidence == .high)
    #expect(mixedPhoneticGroup.mergeOperation.survivorMutableContact.familyName == "山田")
    #expect(mixedPhoneticGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ")

    // 2. Mixed Latin+Kana .organization names and phoneticOrganizationName values ("Café ソニー" vs
    // "Cafe ソニー" / "Café そにー") match at .high confidence and backfill organization Furigana
    // and contact-person readings losslessly.
    let cafeSonyAccentedPhoto = makeMixedScriptCard(
      contactType: .organization,
      organizationName: "Café ソニー",
      phoneticGivenName: "タロウ",
      phoneticOrganizationName: "Café そにー",
      hasPhoto: true
    )
    let cafeSonyPlainDonor = makeMixedScriptCard(
      contactType: .organization,
      organizationName: "Cafe ソニー",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "Cafe ソニー"
    )
    let mixedOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [cafeSonyAccentedPhoto, cafeSonyPlainDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(mixedOrgGroup.confidence == .high)
    #expect(mixedOrgGroup.isChecked)
    let mergedMixedOrg = mixedOrgGroup.mergeOperation.survivorMutableContact
    #expect(mergedMixedOrg.contactType == .organization)
    #expect(mergedMixedOrg.organizationName == "Café ソニー")
    #expect(mergedMixedOrg.phoneticOrganizationName == "Café そにー")
    #expect(mergedMixedOrg.phoneticGivenName == "タロウ")
    #expect(mergedMixedOrg.phoneticFamilyName == "ヤマダ")

    let cafeSonyWithoutPhoneticOrgPhoto = makeMixedScriptCard(
      contactType: .organization,
      organizationName: "Café ソニー",
      hasPhoto: true
    )
    let backfilledOrgPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [cafeSonyWithoutPhoneticOrgPhoto, cafeSonyPlainDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(backfilledOrgPhoneticGroup.confidence == .high)
    #expect(
      backfilledOrgPhoneticGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "Cafe ソニー"
    )

    // 3. Voiced Kana dakuten/handakuten distinctions remain strictly preserved even alongside
    // accented Latin characters ("José ダロウ" vs "Jose タロウ", "ヤマダ" vs "ヤマタ").
    let joseVoicedPhonetic = makeMixedScriptCard(
      givenName: "José タロウ",
      phoneticGivenName: "José ダロウ",
      phoneticFamilyName: "ヤマダ",
      hasPhoto: true
    )
    let joseVoicelessPhonetic = makeMixedScriptCard(
      givenName: "Jose タロウ",
      nickname: "別タロウ",
      phoneticGivenName: "Jose タロウ",
      phoneticFamilyName: "ヤマタ"
    )
    let dakutenConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [joseVoicedPhonetic, joseVoicelessPhonetic],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(dakutenConflictGroup.confidence == .needsReview)
    #expect(dakutenConflictGroup.mergeOperation.survivorMutableContact.nickname.isEmpty)
    #expect(
      dakutenConflictGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ"
    )
  }

  @Test
  func organizationSurvivorsWithoutPrimaryPersonFieldsRejectIncompatiblePersonAndCompanyDonorsAndPreservePhoneticReps()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0199")
      )
    ]
    let usPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0199")
      )
    ]

    func makeOrgCompatTestCard(
      contactType: CNContactType,
      givenName: String = "",
      familyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>],
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. .organization survivor "ソニー株式会社" carrying phonetic contact-person "ヤマダ タロウ"
    // (without primary person fields) rejects conflicting contact-person donors ("鈴木 次郎
    // [スズキ ジロウ]" and unverified "鈴木 次郎" without Furigana) instead of overwriting/wiping
    // "ヤマダ タロウ", while accepting verified matching "山田 太郎 [ヤマダ タロウ]".
    let sonyWithPhoneticYamadaPhoto = makeOrgCompatTestCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      phones: jpPhone,
      hasPhoto: true
    )
    let sonyConflictingSuzukiDonor = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "次郎",
      familyName: "鈴木",
      organizationName: "ソニー株式会社",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "ソニー",
      phones: jpPhone
    )
    let sonyUnverifiedSuzukiDonor = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "次郎",
      familyName: "鈴木",
      organizationName: "ソニー株式会社",
      phones: jpPhone
    )

    for incompatibleRepDonor in [sonyConflictingSuzukiDonor, sonyUnverifiedSuzukiDonor] {
      let conflictGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [sonyWithPhoneticYamadaPhoto, incompatibleRepDonor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(conflictGroup.confidence == .needsReview)
      let mergedConflict = conflictGroup.mergeOperation.survivorMutableContact
      #expect(mergedConflict.contactType == .organization)
      #expect(mergedConflict.organizationName == "ソニー株式会社")
      #expect(mergedConflict.givenName.isEmpty)
      #expect(mergedConflict.familyName.isEmpty)
      #expect(mergedConflict.phoneticFamilyName == "ヤマダ")
      #expect(mergedConflict.phoneticGivenName == "タロウ")
      #expect(mergedConflict.phoneticOrganizationName == "ソニー")
    }

    let sonyVerifiedYamadaDonor = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "太郎",
      familyName: "山田",
      organizationName: "ソニー株式会社",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: jpPhone
    )
    let verifiedRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyWithPhoneticYamadaPhoto, sonyVerifiedYamadaDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(verifiedRepGroup.confidence == .high)
    let mergedVerifiedRep = verifiedRepGroup.mergeOperation.survivorMutableContact
    #expect(mergedVerifiedRep.givenName == "太郎")
    #expect(mergedVerifiedRep.familyName == "山田")
    #expect(mergedVerifiedRep.phoneticFamilyName == "ヤマダ")
    #expect(mergedVerifiedRep.phoneticGivenName == "タロウ")

    // 2. Organization-identity survivors without contact-person fields ("Acme Plumbing", or
    // phonetic .organization "ソニー") reject standalone non-org .person donors ("Alice Smith") and
    // conflicting .organization donors ("Zenith Electric" rep "Bob Builder", "パナソニック" rep
    // "鈴木 次郎"), while backfilling compatible same-organization contact-person donors.
    let acmeNoRepPhoto = makeOrgCompatTestCard(
      contactType: .organization,
      organizationName: "Acme Plumbing",
      phones: usPhone,
      hasPhoto: true
    )
    let aliceStandalonePerson = makeOrgCompatTestCard(
      contactType: .person,
      givenName: "Alice",
      familyName: "Smith",
      nickname: "Ally",
      phones: usPhone
    )
    let zenithWithBobDonor = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "Bob",
      familyName: "Builder",
      organizationName: "Zenith Electric",
      phones: usPhone
    )

    for incompatibleUSDonor in [aliceStandalonePerson, zenithWithBobDonor] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [acmeNoRepPhoto, incompatibleUSDonor],
          defaultRegionCode: "US"
        ).first
      )
      #expect(group.confidence == .needsReview)
      let merged = group.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .organization)
      #expect(merged.organizationName == "Acme Plumbing")
      #expect(merged.givenName.isEmpty)
      #expect(merged.familyName.isEmpty)
      #expect(merged.nickname.isEmpty)
    }

    let acmeCompatibleBobDonor = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "Bob",
      familyName: "Builder",
      organizationName: "Acme Plumbing",
      phones: usPhone
    )
    let acmeCompatibleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeNoRepPhoto, acmeCompatibleBobDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(acmeCompatibleGroup.confidence == .high)
    let mergedAcmeCompatible = acmeCompatibleGroup.mergeOperation.survivorMutableContact
    #expect(mergedAcmeCompatible.organizationName == "Acme Plumbing")
    #expect(mergedAcmeCompatible.givenName == "Bob")
    #expect(mergedAcmeCompatible.familyName == "Builder")

    let sonyPhoneticNoRepPhoto = makeOrgCompatTestCard(
      contactType: .organization,
      phoneticOrganizationName: "ソニー",
      phones: jpPhone,
      emails: ["info1@sony.example.jp", "info2@sony.example.jp"],
      hasPhoto: true
    )
    let panasonicPhoneticWithRep = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "次郎",
      familyName: "鈴木",
      organizationName: "パナソニック株式会社",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "パナソニック",
      phones: jpPhone
    )
    let panasonicPhoneticOnlyWithRep = makeOrgCompatTestCard(
      contactType: .organization,
      givenName: "次郎",
      familyName: "鈴木",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "パナソニック",
      phones: jpPhone
    )
    for conflictingPanasonicDonor in [panasonicPhoneticWithRep, panasonicPhoneticOnlyWithRep] {
      let sonyVsPanasonicGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [sonyPhoneticNoRepPhoto, conflictingPanasonicDonor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(sonyVsPanasonicGroup.confidence == .needsReview)
      #expect(
        sonyVsPanasonicGroup.mergeOperation.survivorIdentifier == sonyPhoneticNoRepPhoto.identifier
      )
      let mergedSonyVsPanasonic = sonyVsPanasonicGroup.mergeOperation.survivorMutableContact
      #expect(mergedSonyVsPanasonic.contactType == .organization)
      #expect(mergedSonyVsPanasonic.organizationName.isEmpty)
      #expect(mergedSonyVsPanasonic.phoneticOrganizationName == "ソニー")
      #expect(mergedSonyVsPanasonic.givenName.isEmpty)
      #expect(mergedSonyVsPanasonic.familyName.isEmpty)
    }
  }

  @Test
  func reconcilePhoneticComponentFallbackRejectsIncompatibleDonorsWhileBackfillingCompatibleFurigana()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-5555-0200")
      )
    ]

    func makePhoneticFallbackCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = jpPhone
      mutable.emailAddresses = emails.map { addr in
        CNLabeledValue(label: CNLabelWork, value: addr as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Homograph surname across different given names ("角田 花子 [ハナコ]" + "角田 太郎 [カクダ タロウ]")
    // or conflicting given-name Furigana ("角田 太郎 [タロウ]" + "角田 太郎 [カクダ ジロウ]") never
    // grafts "カクダ" from the rejected donor onto the survivor.
    let tsunodaHanakoNoSurnameFuriganaPhoto = makePhoneticFallbackCard(
      givenName: "花子",
      familyName: "角田",
      phoneticGivenName: "ハナコ",
      hasPhoto: true
    )
    let kakudaTaroDonor = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "角田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "カクダ"
    )
    let differentGivenHomographGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [tsunodaHanakoNoSurnameFuriganaPhoto, kakudaTaroDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(differentGivenHomographGroup.confidence == .needsReview)
    let mergedHanako = differentGivenHomographGroup.mergeOperation.survivorMutableContact
    #expect(mergedHanako.familyName == "角田")
    #expect(mergedHanako.givenName == "花子")
    #expect(mergedHanako.phoneticGivenName == "ハナコ")
    #expect(mergedHanako.phoneticFamilyName.isEmpty)

    let taroGivenFuriganaOnlyPhoto = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "角田",
      phoneticGivenName: "タロウ",
      hasPhoto: true
    )
    let kakudaJiroPhoneticConflictDonor = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "角田",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "カクダ"
    )
    let conflictingGivenFuriganaGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroGivenFuriganaOnlyPhoto, kakudaJiroPhoneticConflictDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingGivenFuriganaGroup.confidence == .needsReview)
    let mergedTaroConflict = conflictingGivenFuriganaGroup.mergeOperation.survivorMutableContact
    #expect(mergedTaroConflict.familyName == "角田")
    #expect(mergedTaroConflict.givenName == "太郎")
    #expect(mergedTaroConflict.phoneticGivenName == "タロウ")
    #expect(mergedTaroConflict.phoneticFamilyName.isEmpty)

    // 3-card homograph group: survivor "角田 太郎" (no Furigana, photo) + higher-ranked
    // "角田 太郎 [ツノダ]" + lower-ranked conflicting "角田 太郎 [カクダ タロウ]" adopts "ツノダ"
    // without mixing "タロウ" from the conflicting "カクダ" donor.
    let taroNoFuriganaPhoto = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "角田",
      emails: ["p1@example.jp", "p2@example.jp"],
      hasPhoto: true
    )
    let tsunodaHigherRanked = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "角田",
      phoneticFamilyName: "ツノダ",
      emails: ["t1@example.jp", "t2@example.jp"]
    )
    let threeCardHomographGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroNoFuriganaPhoto, tsunodaHigherRanked, kakudaTaroDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(threeCardHomographGroup.confidence == .needsReview)
    let mergedThreeCard = threeCardHomographGroup.mergeOperation.survivorMutableContact
    #expect(mergedThreeCard.phoneticFamilyName == "ツノダ")
    #expect(mergedThreeCard.phoneticGivenName.isEmpty)

    // 2. Homograph organization with conflicting contact persons ("角田商事" rep "山田 花子" vs
    // "角田商事 [カクダショウジ]" rep "鈴木 太郎") or conflicting .person employer cards never graft
    // "カクダショウジ".
    let tsunodaShojiHanakoPhoto = makePhoneticFallbackCard(
      contactType: .organization,
      givenName: "花子",
      familyName: "山田",
      organizationName: "角田商事",
      hasPhoto: true
    )
    let kakudaShojiSuzukiDonor = makePhoneticFallbackCard(
      contactType: .organization,
      givenName: "太郎",
      familyName: "鈴木",
      organizationName: "角田商事",
      phoneticOrganizationName: "カクダショウジ"
    )
    let conflictingOrgRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [tsunodaShojiHanakoPhoto, kakudaShojiSuzukiDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingOrgRepGroup.confidence == .needsReview)
    #expect(
      conflictingOrgRepGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName.isEmpty
    )

    // 3. Compatible same-person and same-organization donors ("山田 太郎" [no Furigana] +
    // "山田 太郎 [ヤマダ タロウ]", "ソニー株式会社" + "ソニー株式会社 [ソニー]", and "M." upgraded to
    // "Marie" from compatible "[マリー]") still backfill missing Furigana losslessly.
    let yamadaTaroNoFuriganaPhoto = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "山田",
      hasPhoto: true
    )
    let yamadaTaroWithFurigana = makePhoneticFallbackCard(
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )
    let compatiblePersonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [yamadaTaroNoFuriganaPhoto, yamadaTaroWithFurigana],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(compatiblePersonGroup.confidence == .high)
    let mergedCompatiblePerson = compatiblePersonGroup.mergeOperation.survivorMutableContact
    #expect(mergedCompatiblePerson.phoneticFamilyName == "ヤマダ")
    #expect(mergedCompatiblePerson.phoneticGivenName == "タロウ")

    let sonyOrgNoFuriganaPhoto = makePhoneticFallbackCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      hasPhoto: true
    )
    let sonyOrgWithFurigana = makePhoneticFallbackCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticOrganizationName: "ソニー"
    )
    let compatibleOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sonyOrgNoFuriganaPhoto, sonyOrgWithFurigana],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(compatibleOrgGroup.confidence == .high)
    #expect(
      compatibleOrgGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー"
    )

    let mInitialPersonPhoto = makePhoneticFallbackCard(
      givenName: "Alice",
      middleName: "M.",
      familyName: "Smith",
      hasPhoto: true
    )
    let marieExpandedWithFurigana = makePhoneticFallbackCard(
      givenName: "Alice",
      middleName: "Marie",
      familyName: "Smith",
      phoneticMiddleName: "マリー"
    )
    let compatibleMiddleExpandGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [mInitialPersonPhoto, marieExpandedWithFurigana],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(compatibleMiddleExpandGroup.confidence == .high)
    let mergedMiddleExpand = compatibleMiddleExpandGroup.mergeOperation.survivorMutableContact
    #expect(mergedMiddleExpand.middleName == "Marie")
    #expect(mergedMiddleExpand.phoneticMiddleName == "マリー")
  }

  @Test
  func compoundGivenAndMultiTokenFamilyBackfillsSubsumeMiddleTokensAndPreserveHyphenatedGivenSegments()
    throws
  {
    let sharedPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0196")
      )
    ]

    func makeCompoundNameCard(
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      nickname: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.nickname = nickname
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneNumbers = sharedPhone
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Compound givenName upgrades/backfills ("Jean-Luc") subsume matching trailing middleName
    // ("Luc" or "L.") and clear orphan phoneticMiddleName when donor's middleName is empty.
    let jInitialLucPicardPhoto = makeCompoundNameCard(
      givenName: "J.",
      middleName: "Luc",
      familyName: "Picard",
      phoneticMiddleName: "リュック",
      hasPhoto: true
    )
    let jeanLucPicardDonor = makeCompoundNameCard(
      givenName: "Jean-Luc",
      familyName: "Picard",
      phoneticGivenName: "ジャン＝リュック",
      phoneticFamilyName: "ピカード"
    )
    let upgradeFullMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialLucPicardPhoto, jeanLucPicardDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(upgradeFullMiddleGroup.confidence == .high)
    let mergedUpgradeFullMiddle = upgradeFullMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedUpgradeFullMiddle.givenName == "Jean-Luc")
    #expect(mergedUpgradeFullMiddle.middleName.isEmpty)
    #expect(mergedUpgradeFullMiddle.familyName == "Picard")
    #expect(mergedUpgradeFullMiddle.phoneticGivenName == "ジャン＝リュック")
    #expect(mergedUpgradeFullMiddle.phoneticMiddleName.isEmpty)
    #expect(mergedUpgradeFullMiddle.phoneticFamilyName == "ピカード")
    #expect(upgradeFullMiddleGroup.mergedPreview.displayName == "Jean-Luc Picard")

    let jInitialLInitialPicardPhoto = makeCompoundNameCard(
      givenName: "J.",
      middleName: "L.",
      familyName: "Picard",
      hasPhoto: true
    )
    let upgradeInitialMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jInitialLInitialPicardPhoto, jeanLucPicardDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(upgradeInitialMiddleGroup.confidence == .high)
    let mergedUpgradeInitialMiddle = upgradeInitialMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedUpgradeInitialMiddle.givenName == "Jean-Luc")
    #expect(mergedUpgradeInitialMiddle.middleName.isEmpty)
    #expect(mergedUpgradeInitialMiddle.familyName == "Picard")
    #expect(upgradeInitialMiddleGroup.mergedPreview.displayName == "Jean-Luc Picard")

    let emptyGivenLucPicardPhoto = makeCompoundNameCard(
      middleName: "Luc",
      familyName: "Picard",
      phoneticMiddleName: "リュック",
      hasPhoto: true
    )
    let backfillGivenFullMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [emptyGivenLucPicardPhoto, jeanLucPicardDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(backfillGivenFullMiddleGroup.confidence == .high)
    let mergedBackfillGivenFull = backfillGivenFullMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedBackfillGivenFull.givenName == "Jean-Luc")
    #expect(mergedBackfillGivenFull.middleName.isEmpty)
    #expect(mergedBackfillGivenFull.familyName == "Picard")
    #expect(mergedBackfillGivenFull.phoneticMiddleName.isEmpty)
    #expect(backfillGivenFullMiddleGroup.mergedPreview.displayName == "Jean-Luc Picard")

    let emptyGivenLInitialPicardPhoto = makeCompoundNameCard(
      middleName: "L.",
      familyName: "Picard",
      hasPhoto: true
    )
    let backfillGivenInitialMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [emptyGivenLInitialPicardPhoto, jeanLucPicardDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(backfillGivenInitialMiddleGroup.confidence == .high)
    let mergedBackfillGivenInitial =
      backfillGivenInitialMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedBackfillGivenInitial.givenName == "Jean-Luc")
    #expect(mergedBackfillGivenInitial.middleName.isEmpty)
    #expect(mergedBackfillGivenInitial.familyName == "Picard")

    // Single-token givenName expansions ("Jeffrey") never falsely subsume a distinct middle initial ("J.").
    let jjAbramsPhoto = makeCompoundNameCard(
      givenName: "J.",
      middleName: "J.",
      familyName: "Abrams",
      hasPhoto: true
    )
    let jeffreyAbramsDonor = makeCompoundNameCard(
      givenName: "Jeffrey",
      familyName: "Abrams"
    )
    let jjAbramsGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jjAbramsPhoto, jeffreyAbramsDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jjAbramsGroup.confidence == .high)
    #expect(jjAbramsGroup.mergeOperation.survivorMutableContact.givenName == "Jeffrey")
    #expect(jjAbramsGroup.mergeOperation.survivorMutableContact.middleName == "J.")
    #expect(jjAbramsGroup.mergeOperation.survivorMutableContact.familyName == "Abrams")

    // 2. Symmetrically, multi-token or hyphenated familyName backfills ("Smith-Jones",
    // "Smith Jones") subsume matching leading middleName ("Smith" or "S.").
    let sarahSmithMiddlePhoto = makeCompoundNameCard(
      givenName: "Sarah",
      middleName: "Smith",
      phoneticMiddleName: "スミス",
      hasPhoto: true
    )
    let sarahSmithJonesHyphenDonor = makeCompoundNameCard(
      givenName: "Sarah",
      familyName: "Smith-Jones",
      phoneticFamilyName: "スミス＝ジョーンズ"
    )
    let hyphenFamilyFullMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sarahSmithMiddlePhoto, sarahSmithJonesHyphenDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(hyphenFamilyFullMiddleGroup.confidence == .high)
    let mergedHyphenFamilyFull = hyphenFamilyFullMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedHyphenFamilyFull.givenName == "Sarah")
    #expect(mergedHyphenFamilyFull.middleName.isEmpty)
    #expect(mergedHyphenFamilyFull.familyName == "Smith-Jones")
    #expect(mergedHyphenFamilyFull.phoneticMiddleName.isEmpty)
    #expect(mergedHyphenFamilyFull.phoneticFamilyName == "スミス＝ジョーンズ")
    #expect(hyphenFamilyFullMiddleGroup.mergedPreview.displayName == "Sarah Smith-Jones")

    let sarahSInitialMiddlePhoto = makeCompoundNameCard(
      givenName: "Sarah",
      middleName: "S.",
      hasPhoto: true
    )
    let hyphenFamilyInitialMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sarahSInitialMiddlePhoto, sarahSmithJonesHyphenDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(hyphenFamilyInitialMiddleGroup.confidence == .high)
    let mergedHyphenFamilyInitial =
      hyphenFamilyInitialMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedHyphenFamilyInitial.givenName == "Sarah")
    #expect(mergedHyphenFamilyInitial.middleName.isEmpty)
    #expect(mergedHyphenFamilyInitial.familyName == "Smith-Jones")

    let sarahSmithJonesSpaceDonor = makeCompoundNameCard(
      givenName: "Sarah",
      familyName: "Smith Jones"
    )
    let spaceFamilyFullMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sarahSmithMiddlePhoto, sarahSmithJonesSpaceDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(spaceFamilyFullMiddleGroup.confidence == .high)
    let mergedSpaceFamilyFull = spaceFamilyFullMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedSpaceFamilyFull.givenName == "Sarah")
    #expect(mergedSpaceFamilyFull.middleName.isEmpty)
    #expect(mergedSpaceFamilyFull.familyName == "Smith Jones")
    #expect(spaceFamilyFullMiddleGroup.mergedPreview.displayName == "Sarah Smith Jones")

    let spaceFamilyInitialMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sarahSInitialMiddlePhoto, sarahSmithJonesSpaceDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(spaceFamilyInitialMiddleGroup.confidence == .high)
    let mergedSpaceFamilyInitial =
      spaceFamilyInitialMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedSpaceFamilyInitial.givenName == "Sarah")
    #expect(mergedSpaceFamilyInitial.middleName.isEmpty)
    #expect(mergedSpaceFamilyInitial.familyName == "Smith Jones")

    // Single-token familyName backfills ("Johnson") never falsely subsume a middle initial ("J.").
    let sarahJMiddlePhoto = makeCompoundNameCard(
      givenName: "Sarah",
      middleName: "J.",
      hasPhoto: true
    )
    let sarahJohnsonDonor = makeCompoundNameCard(
      givenName: "Sarah",
      familyName: "Johnson"
    )
    let sarahJohnsonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [sarahJMiddlePhoto, sarahJohnsonDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(sarahJohnsonGroup.confidence == .high)
    #expect(sarahJohnsonGroup.mergeOperation.survivorMutableContact.givenName == "Sarah")
    #expect(sarahJohnsonGroup.mergeOperation.survivorMutableContact.middleName == "J.")
    #expect(sarahJohnsonGroup.mergeOperation.survivorMutableContact.familyName == "Johnson")

    // 3. Single-segment hyphenated givenName ("Jean-Luc") is never split into givenName="Jean",
    // middleName="Luc" or equated with "Jean Picard" to absorb affixes/nicknames.
    let jeanLucSurvivorPhoto = makeCompoundNameCard(
      givenName: "Jean-Luc",
      familyName: "Picard",
      hasPhoto: true
    )
    let jeanMiddleLucDonor = makeCompoundNameCard(
      namePrefix: "Dr.",
      givenName: "Jean",
      middleName: "Luc",
      familyName: "Picard",
      nickname: "Johnny"
    )
    let hyphenVsSplitMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jeanLucSurvivorPhoto, jeanMiddleLucDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(hyphenVsSplitMiddleGroup.confidence == .needsReview)
    let mergedHyphenVsSplit = hyphenVsSplitMiddleGroup.mergeOperation.survivorMutableContact
    #expect(mergedHyphenVsSplit.givenName == "Jean-Luc")
    #expect(mergedHyphenVsSplit.middleName.isEmpty)
    #expect(mergedHyphenVsSplit.familyName == "Picard")
    #expect(mergedHyphenVsSplit.namePrefix.isEmpty)
    #expect(mergedHyphenVsSplit.nickname.isEmpty)

    let unstructuredJeanLucPhoto = makeCompoundNameCard(
      givenName: "Jean-Luc Picard",
      hasPhoto: true
    )
    let unstructuredVsSplitMiddleGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [unstructuredJeanLucPhoto, jeanMiddleLucDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(unstructuredVsSplitMiddleGroup.confidence == .needsReview)
    #expect(
      unstructuredVsSplitMiddleGroup.mergeOperation.survivorMutableContact.givenName
        == "Jean-Luc Picard"
    )
    #expect(unstructuredVsSplitMiddleGroup.mergeOperation.survivorMutableContact.middleName.isEmpty)

    let unstructuredVsHyphenStructuredGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [unstructuredJeanLucPhoto, jeanLucPicardDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(unstructuredVsHyphenStructuredGroup.confidence == .high)
    #expect(
      unstructuredVsHyphenStructuredGroup.mergeOperation.survivorMutableContact.givenName
        == "Jean-Luc"
    )
    #expect(
      unstructuredVsHyphenStructuredGroup.mergeOperation.survivorMutableContact.middleName.isEmpty
    )
    #expect(
      unstructuredVsHyphenStructuredGroup.mergeOperation.survivorMutableContact.familyName
        == "Picard"
    )

    let jeanPicardPlainPhoto = makeCompoundNameCard(
      givenName: "Jean",
      familyName: "Picard",
      hasPhoto: true
    )
    let jeanLucWithAffixesDonor = makeCompoundNameCard(
      namePrefix: "Capt.",
      givenName: "Jean-Luc",
      familyName: "Picard",
      nickname: "JL"
    )
    let jeanVsJeanLucGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jeanPicardPlainPhoto, jeanLucWithAffixesDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(jeanVsJeanLucGroup.confidence == .needsReview)
    let mergedJeanVsJeanLuc = jeanVsJeanLucGroup.mergeOperation.survivorMutableContact
    #expect(mergedJeanVsJeanLuc.givenName == "Jean")
    #expect(mergedJeanVsJeanLuc.middleName.isEmpty)
    #expect(mergedJeanVsJeanLuc.familyName == "Picard")
    #expect(mergedJeanVsJeanLuc.namePrefix.isEmpty)
    #expect(mergedJeanVsJeanLuc.nickname.isEmpty)
  }

  @Test
  func phoneticOnlyPersonSurvivorsAndAbsorbedAnchorsRejectIncompatibleDonorsWhileEnrichingVerifiedPrimaryMatches()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-1234-5688")
      )
    ]
    let extraJPPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-1234-5688")
      ),
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0188")
      ),
    ]

    func makePhoneticPersonAnchorTestCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = jpPhone,
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { email in
        return CNLabeledValue(label: CNLabelWork, value: email as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    let phoneticYamadaSurvivorPhoto = makePhoneticPersonAnchorTestCard(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: extraJPPhone,
      hasPhoto: true
    )
    let expectedYamadaPhoneticTitle = try #require(
      Contact.resolvedIdentityName(for: phoneticYamadaSurvivorPhoto)
    )

    // 1. Phonetic-only .person survivor rejects unverified primary-only .person donors (including
    // employer organizationName that would otherwise format ahead of phonetic person names).
    let unverifiedSuzukiDonor = makePhoneticPersonAnchorTestCard(
      givenName: "花子",
      familyName: "鈴木",
      organizationName: "トヨタ自動車"
    )
    let unverifiedDonorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticYamadaSurvivorPhoto, unverifiedSuzukiDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(unverifiedDonorGroup.confidence == .needsReview)
    let mergedUnverified = unverifiedDonorGroup.mergeOperation.survivorMutableContact
    #expect(mergedUnverified.contactType == .person)
    #expect(mergedUnverified.givenName.isEmpty)
    #expect(mergedUnverified.familyName.isEmpty)
    #expect(mergedUnverified.organizationName.isEmpty)
    #expect(mergedUnverified.phoneticFamilyName == "ヤマダ")
    #expect(mergedUnverified.phoneticGivenName == "タロウ")
    #expect(unverifiedDonorGroup.mergedPreview.displayName == expectedYamadaPhoneticTitle)

    // Make Primary on a lower-richness phonetic-only .person card maintains identical protection.
    let phoneticYamadaPlain = makePhoneticPersonAnchorTestCard(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )
    let richUnverifiedSuzuki = makePhoneticPersonAnchorTestCard(
      givenName: "花子",
      familyName: "鈴木",
      organizationName: "トヨタ自動車",
      phones: extraJPPhone,
      hasPhoto: true
    )
    let makePrimaryBaseGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [richUnverifiedSuzuki, phoneticYamadaPlain],
        defaultRegionCode: "JP"
      ).first
    )
    var makePhoneticPrimary = DuplicateMergeCustomization()
    makePhoneticPrimary.preferredSurvivorID = phoneticYamadaPlain.identifier
    let makePrimaryPhoneticGroup = ContactMerger.rebuildDuplicateGroup(
      makePrimaryBaseGroup,
      with: makePhoneticPrimary,
      defaultRegionCode: "JP"
    )
    let mergedMakePrimaryPhonetic = makePrimaryPhoneticGroup.mergeOperation.survivorMutableContact
    #expect(mergedMakePrimaryPhonetic.contactType == .person)
    #expect(mergedMakePrimaryPhonetic.givenName.isEmpty)
    #expect(mergedMakePrimaryPhonetic.familyName.isEmpty)
    #expect(mergedMakePrimaryPhonetic.organizationName.isEmpty)
    #expect(mergedMakePrimaryPhonetic.phoneticFamilyName == "ヤマダ")
    #expect(mergedMakePrimaryPhonetic.phoneticGivenName == "タロウ")
    #expect(makePrimaryPhoneticGroup.mergedPreview.displayName == expectedYamadaPhoneticTitle)

    // 2. Phonetic-only .person survivor rejects conflicting phonetic .person donors and
    // .organization donors without backfilling organizationName or flipping contactType.
    let conflictingPhoneticSuzukiDonor = makePhoneticPersonAnchorTestCard(
      givenName: "花子",
      familyName: "鈴木",
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "スズキ"
    )
    let conflictingPhoneticGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticYamadaSurvivorPhoto, conflictingPhoneticSuzukiDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(conflictingPhoneticGroup.confidence == .needsReview)
    let mergedConflictingPhonetic =
      conflictingPhoneticGroup.mergeOperation.survivorMutableContact
    #expect(mergedConflictingPhonetic.contactType == .person)
    #expect(mergedConflictingPhonetic.givenName.isEmpty)
    #expect(mergedConflictingPhonetic.familyName.isEmpty)
    #expect(mergedConflictingPhonetic.phoneticFamilyName == "ヤマダ")
    #expect(mergedConflictingPhonetic.phoneticGivenName == "タロウ")
    #expect(conflictingPhoneticGroup.mergedPreview.displayName == expectedYamadaPhoneticTitle)

    let acmeOrgDonor = makePhoneticPersonAnchorTestCard(
      contactType: .organization,
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let orgDonorGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticYamadaSurvivorPhoto, acmeOrgDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(orgDonorGroup.confidence == .needsReview)
    let mergedOrgRejected = orgDonorGroup.mergeOperation.survivorMutableContact
    #expect(mergedOrgRejected.contactType == .person)
    #expect(mergedOrgRejected.organizationName.isEmpty)
    #expect(mergedOrgRejected.phoneticOrganizationName.isEmpty)
    #expect(mergedOrgRejected.phoneticFamilyName == "ヤマダ")
    #expect(mergedOrgRejected.phoneticGivenName == "タロウ")
    #expect(orgDonorGroup.mergedPreview.displayName == expectedYamadaPhoneticTitle)

    // 3. Phonetic-only .person survivor accepts a verified same-reading primary .person donor whose
    // Furigana matches, enriching primary person fields while preserving Furigana.
    let verifiedYamadaPrimaryDonor = makePhoneticPersonAnchorTestCard(
      givenName: "太郎",
      familyName: "山田",
      organizationName: "ソニー",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ"
    )
    let expectedVerifiedPrimaryTitle = try #require(
      Contact.resolvedIdentityName(for: verifiedYamadaPrimaryDonor)
    )
    let verifiedGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [phoneticYamadaSurvivorPhoto, verifiedYamadaPrimaryDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(verifiedGroup.confidence == .high)
    let mergedVerified = verifiedGroup.mergeOperation.survivorMutableContact
    #expect(mergedVerified.contactType == .person)
    #expect(mergedVerified.familyName == "山田")
    #expect(mergedVerified.givenName == "太郎")
    #expect(mergedVerified.organizationName == "ソニー")
    #expect(mergedVerified.phoneticFamilyName == "ヤマダ")
    #expect(mergedVerified.phoneticGivenName == "タロウ")
    #expect(verifiedGroup.mergedPreview.displayName == expectedVerifiedPrimaryTitle)

    // 4. In 3+-card groups where a truly nameless card wins survivorship and AbsorbedRank1 is a
    // phonetic-only .person card, AbsorbedRank1 anchors person compatibility—blocking lower-ranked
    // conflicting person/org cards while accepting lower-ranked verified same-reading donors.
    let namelessPhotoSurvivor = makePhoneticPersonAnchorTestCard(
      phones: extraJPPhone,
      emails: ["a@example.jp", "b@example.jp", "c@example.jp", "d@example.jp"],
      hasPhoto: true
    )
    let phoneticYamadaRank1 = makePhoneticPersonAnchorTestCard(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: extraJPPhone,
      emails: ["a@example.jp", "b@example.jp", "c@example.jp", "d@example.jp"]
    )
    let threeCardOrgConflictGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoSurvivor, phoneticYamadaRank1, acmeOrgDonor],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let mergedThreeCardOrgConflict =
      threeCardOrgConflictGroup.mergeOperation.survivorMutableContact
    #expect(
      threeCardOrgConflictGroup.mergeOperation.survivorIdentifier
        == namelessPhotoSurvivor.identifier
    )
    #expect(mergedThreeCardOrgConflict.contactType == .person)
    #expect(mergedThreeCardOrgConflict.organizationName.isEmpty)
    #expect(mergedThreeCardOrgConflict.phoneticOrganizationName.isEmpty)
    #expect(mergedThreeCardOrgConflict.phoneticFamilyName == "ヤマダ")
    #expect(mergedThreeCardOrgConflict.phoneticGivenName == "タロウ")
    #expect(threeCardOrgConflictGroup.mergedPreview.displayName == expectedYamadaPhoneticTitle)

    let threeCardUnverifiedConflictGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoSurvivor, phoneticYamadaRank1, unverifiedSuzukiDonor],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let mergedThreeCardUnverified =
      threeCardUnverifiedConflictGroup.mergeOperation.survivorMutableContact
    #expect(mergedThreeCardUnverified.contactType == .person)
    #expect(mergedThreeCardUnverified.givenName.isEmpty)
    #expect(mergedThreeCardUnverified.familyName.isEmpty)
    #expect(mergedThreeCardUnverified.organizationName.isEmpty)
    #expect(mergedThreeCardUnverified.phoneticFamilyName == "ヤマダ")
    #expect(mergedThreeCardUnverified.phoneticGivenName == "タロウ")
    #expect(
      threeCardUnverifiedConflictGroup.mergedPreview.displayName == expectedYamadaPhoneticTitle
    )

    let threeCardVerifiedEnrichGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoSurvivor, phoneticYamadaRank1, verifiedYamadaPrimaryDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    let mergedThreeCardVerified =
      threeCardVerifiedEnrichGroup.mergeOperation.survivorMutableContact
    #expect(mergedThreeCardVerified.contactType == .person)
    #expect(mergedThreeCardVerified.familyName == "山田")
    #expect(mergedThreeCardVerified.givenName == "太郎")
    #expect(mergedThreeCardVerified.organizationName == "ソニー")
    #expect(mergedThreeCardVerified.phoneticFamilyName == "ヤマダ")
    #expect(mergedThreeCardVerified.phoneticGivenName == "タロウ")
    #expect(
      threeCardVerifiedEnrichGroup.mergedPreview.displayName == expectedVerifiedPrimaryTitle
    )
  }

  @Test
  func personTypedPhoneticOnlyOrganizationCardsAnchorOrganizationIdentityAcrossSurvivorsMakePrimaryAndRank1Donors()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0177")
      )
    ]
    let extraJPPhones = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0177")
      ),
      CNLabeledValue(
        label: CNLabelPhoneNumberWorkFax,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0178")
      ),
    ]

    func makePersonTypedPhoneticOrgTestCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = jpPhone,
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { email in
        return CNLabeledValue(label: CNLabelWork, value: email as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    let personTypedSonyPhoto = makePersonTypedPhoneticOrgTestCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー",
      phones: extraJPPhones,
      emails: ["info1@sony.example.jp", "info2@sony.example.jp"],
      hasPhoto: true
    )
    let suzukiPersonDonor = makePersonTypedPhoneticOrgTestCard(
      contactType: .person,
      givenName: "次郎",
      familyName: "鈴木",
      organizationName: "トヨタ自動車",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ"
    )
    let panasonicOrgDonor = makePersonTypedPhoneticOrgTestCard(
      contactType: .organization,
      givenName: "健太",
      familyName: "佐藤",
      organizationName: "パナソニック",
      phoneticGivenName: "ケンタ",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "パナソニック"
    )

    // 1. As primary survivor (and via Make Primary), .person-typed phonetic-only org ("ソニー")
    // rejects absorbed .person ("鈴木 次郎") and conflicting .organization ("パナソニック") donors,
    // normalizing contactType = .organization and preserving phoneticOrganizationName = "ソニー".
    for incompatibleDonor in [suzukiPersonDonor, panasonicOrgDonor] {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [personTypedSonyPhoto, incompatibleDonor],
          defaultRegionCode: "JP"
        ).first
      )
      #expect(group.confidence == .needsReview)
      let merged = group.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .organization)
      #expect(merged.organizationName.isEmpty)
      #expect(merged.givenName.isEmpty)
      #expect(merged.familyName.isEmpty)
      #expect(merged.phoneticOrganizationName == "ソニー")
      #expect(merged.phoneticGivenName.isEmpty)
      #expect(merged.phoneticFamilyName.isEmpty)
      #expect(group.mergedPreview.displayName == "ソニー")
    }

    let personTypedSonyPlain = makePersonTypedPhoneticOrgTestCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー"
    )
    let richSuzukiCard = makePersonTypedPhoneticOrgTestCard(
      contactType: .person,
      givenName: "次郎",
      familyName: "鈴木",
      phones: extraJPPhones,
      hasPhoto: true
    )
    let makePrimaryBase = try #require(
      DuplicateDetector.detectGroups(
        from: [richSuzukiCard, personTypedSonyPlain],
        defaultRegionCode: "JP"
      ).first
    )
    var makeSonyPrimary = DuplicateMergeCustomization()
    makeSonyPrimary.preferredSurvivorID = personTypedSonyPlain.identifier
    let makePrimarySonyGroup = ContactMerger.rebuildDuplicateGroup(
      makePrimaryBase,
      with: makeSonyPrimary,
      defaultRegionCode: "JP"
    )
    let mergedMakePrimarySony = makePrimarySonyGroup.mergeOperation.survivorMutableContact
    #expect(mergedMakePrimarySony.contactType == .organization)
    #expect(mergedMakePrimarySony.organizationName.isEmpty)
    #expect(mergedMakePrimarySony.givenName.isEmpty)
    #expect(mergedMakePrimarySony.familyName.isEmpty)
    #expect(mergedMakePrimarySony.phoneticOrganizationName == "ソニー")
    #expect(makePrimarySonyGroup.mergedPreview.displayName == "ソニー")

    // 2. Verified matching "ソニー株式会社 [ソニー]" donor enriches organizationName = "ソニー株式会社"
    // (and compatible contact-person fields) while keeping phoneticOrganizationName = "ソニー",
    // and a compatible phonetic-only .organization donor with contact-person fields preserves
    // phoneticOrganizationName = "ソニー" alongside contactType = .organization.
    let verifiedSonyFullDonor = makePersonTypedPhoneticOrgTestCard(
      contactType: .organization,
      givenName: "健太",
      familyName: "佐藤",
      organizationName: "ソニー株式会社",
      phoneticGivenName: "ケンタ",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー"
    )
    let verifiedSonyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [personTypedSonyPhoto, verifiedSonyFullDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(verifiedSonyGroup.confidence == .high)
    let mergedVerifiedSony = verifiedSonyGroup.mergeOperation.survivorMutableContact
    #expect(mergedVerifiedSony.contactType == .organization)
    #expect(mergedVerifiedSony.organizationName == "ソニー株式会社")
    #expect(mergedVerifiedSony.phoneticOrganizationName == "ソニー")
    #expect(mergedVerifiedSony.familyName == "佐藤")
    #expect(mergedVerifiedSony.givenName == "健太")
    #expect(mergedVerifiedSony.phoneticFamilyName == "サトウ")
    #expect(mergedVerifiedSony.phoneticGivenName == "ケンタ")
    #expect(verifiedSonyGroup.mergedPreview.displayName == "ソニー株式会社")

    let phoneticSonyWithRepDonor = makePersonTypedPhoneticOrgTestCard(
      contactType: .organization,
      givenName: "健太",
      familyName: "佐藤",
      phoneticGivenName: "ケンタ",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー"
    )
    let expectedPhoneticSonyRepTitle = try #require(
      Contact.resolvedIdentityName(for: phoneticSonyWithRepDonor)
    )
    let phoneticSonyWithRepGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [personTypedSonyPhoto, phoneticSonyWithRepDonor],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(phoneticSonyWithRepGroup.confidence == .high)
    let mergedPhoneticSonyWithRep =
      phoneticSonyWithRepGroup.mergeOperation.survivorMutableContact
    #expect(mergedPhoneticSonyWithRep.contactType == .organization)
    #expect(mergedPhoneticSonyWithRep.organizationName.isEmpty)
    #expect(mergedPhoneticSonyWithRep.phoneticOrganizationName == "ソニー")
    #expect(mergedPhoneticSonyWithRep.familyName == "佐藤")
    #expect(mergedPhoneticSonyWithRep.givenName == "健太")
    #expect(phoneticSonyWithRepGroup.mergedPreview.displayName == expectedPhoneticSonyRepTitle)

    // 3. As AbsorbedRank1 behind a truly nameless survivor in 3+-card groups, .person-typed
    // phonetic-only org ("ソニー") blocks lower-ranked conflicting person/org cards while accepting
    // lower-ranked verified "ソニー株式会社 [ソニー]" enrichment.
    let namelessPhotoSurvivor = makePersonTypedPhoneticOrgTestCard(
      phones: extraJPPhones,
      emails: ["a@sony.example.jp", "b@sony.example.jp", "c@sony.example.jp", "d@sony.example.jp"],
      hasPhoto: true
    )
    let personTypedSonyRank1 = makePersonTypedPhoneticOrgTestCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー",
      phones: extraJPPhones,
      emails: ["a@sony.example.jp", "b@sony.example.jp", "c@sony.example.jp", "d@sony.example.jp"]
    )

    for conflictingRank2 in [suzukiPersonDonor, panasonicOrgDonor] {
      let threeCardConflictGroup = ContactMerger.makeDuplicateGroup(
        from: [namelessPhotoSurvivor, personTypedSonyRank1, conflictingRank2],
        reason: "Shared phone, different names",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      let mergedThreeCardConflict =
        threeCardConflictGroup.mergeOperation.survivorMutableContact
      #expect(
        threeCardConflictGroup.mergeOperation.survivorIdentifier
          == namelessPhotoSurvivor.identifier
      )
      #expect(mergedThreeCardConflict.contactType == .organization)
      #expect(mergedThreeCardConflict.organizationName.isEmpty)
      #expect(mergedThreeCardConflict.givenName.isEmpty)
      #expect(mergedThreeCardConflict.familyName.isEmpty)
      #expect(mergedThreeCardConflict.phoneticOrganizationName == "ソニー")
      #expect(threeCardConflictGroup.mergedPreview.displayName == "ソニー")
    }

    let threeCardVerifiedSonyGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoSurvivor, personTypedSonyRank1, verifiedSonyFullDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    let mergedThreeCardVerifiedSony =
      threeCardVerifiedSonyGroup.mergeOperation.survivorMutableContact
    #expect(mergedThreeCardVerifiedSony.contactType == .organization)
    #expect(mergedThreeCardVerifiedSony.organizationName == "ソニー株式会社")
    #expect(mergedThreeCardVerifiedSony.phoneticOrganizationName == "ソニー")
    #expect(threeCardVerifiedSonyGroup.mergedPreview.displayName == "ソニー株式会社")
  }

  @Test
  func winningNameOnPhoneticOnlyOrganizationCardsPreservesOrgTypeAndPhoneticsAcrossNicknamePrevFamilyAndPurePhoneticReps()
    throws
  {
    let jpPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0166")
      )
    ]
    let extraJPPhones = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0166")
      ),
      CNLabeledValue(
        label: CNLabelPhoneNumberWorkFax,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0167")
      ),
    ]

    func makePhoneticOrgWinningNameCard(
      contactType: CNContactType = .organization,
      givenName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = jpPhone,
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { email in
        return CNLabeledValue(label: CNLabelWork, value: email as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    let richPanasonicSurvivor = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      givenName: "次郎",
      familyName: "鈴木",
      organizationName: "パナソニック",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "パナソニック",
      phones: extraJPPhones,
      emails: ["p1@panasonic.example.jp", "p2@panasonic.example.jp"],
      hasPhoto: true
    )

    // 1. Phonetic-only .organization card with nickname rep ("ソニー営業"): Winning Name preserves
    // contactType = .organization and phoneticOrganizationName = "ソニー", clears overridden
    // organizationName, reconciles compatible sibling rep fields/phonetics, and matches Make Primary.
    let sonyNicknameRep = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      nickname: "ソニー営業",
      phoneticOrganizationName: "ソニー"
    )
    let sonyNicknameSiblingWithPrevAndFurigana = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      previousFamilyName: "山田",
      nickname: "ソニー営業",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let nicknameGroup = ContactMerger.makeDuplicateGroup(
      from: [richPanasonicSurvivor, sonyNicknameRep, sonyNicknameSiblingWithPrevAndFurigana],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )

    var winSonyNickname = DuplicateMergeCustomization()
    winSonyNickname.preferredNameSourceID = sonyNicknameRep.identifier
    let wonSonyNicknameGroup = ContactMerger.rebuildDuplicateGroup(
      nicknameGroup,
      with: winSonyNickname,
      defaultRegionCode: "JP"
    )

    var primarySonyNickname = DuplicateMergeCustomization()
    primarySonyNickname.preferredSurvivorID = sonyNicknameRep.identifier
    let primarySonyNicknameGroup = ContactMerger.rebuildDuplicateGroup(
      nicknameGroup,
      with: primarySonyNickname,
      defaultRegionCode: "JP"
    )

    let wonNickMerged = wonSonyNicknameGroup.mergeOperation.survivorMutableContact
    let primaryNickMerged = primarySonyNicknameGroup.mergeOperation.survivorMutableContact
    #expect(wonNickMerged.contactType == .organization)
    #expect(wonNickMerged.organizationName.isEmpty)
    #expect(wonNickMerged.phoneticOrganizationName == "ソニー")
    #expect(wonNickMerged.nickname == "ソニー営業")
    #expect(wonNickMerged.previousFamilyName == "山田")
    #expect(wonNickMerged.phoneticFamilyName == "ヤマダ")
    #expect(wonNickMerged.givenName.isEmpty)
    #expect(wonNickMerged.familyName.isEmpty)
    #expect(wonNickMerged.phoneticGivenName.isEmpty)
    #expect(wonSonyNicknameGroup.mergedPreview.displayName == "ソニー営業")
    #expect(wonNickMerged.contactType == primaryNickMerged.contactType)
    #expect(wonNickMerged.organizationName == primaryNickMerged.organizationName)
    #expect(wonNickMerged.phoneticOrganizationName == primaryNickMerged.phoneticOrganizationName)
    #expect(wonNickMerged.nickname == primaryNickMerged.nickname)
    #expect(wonNickMerged.previousFamilyName == primaryNickMerged.previousFamilyName)
    #expect(wonNickMerged.phoneticFamilyName == primaryNickMerged.phoneticFamilyName)
    #expect(
      wonSonyNicknameGroup.mergedPreview.displayName
        == primarySonyNicknameGroup.mergedPreview.displayName
    )

    // 2. Phonetic-only .organization card with previousFamilyName rep ("山田"): Winning Name keeps
    // contactType = .organization and phoneticOrganizationName = "ソニー", clears overridden
    // organizationName, backfills compatible sibling rep phonetics, and matches Make Primary.
    let sonyPrevFamilyRep = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      previousFamilyName: "山田",
      phoneticOrganizationName: "ソニー"
    )
    let sonyPrevFamilySiblingWithFurigana = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      previousFamilyName: "山田",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let prevFamilyGroup = ContactMerger.makeDuplicateGroup(
      from: [richPanasonicSurvivor, sonyPrevFamilyRep, sonyPrevFamilySiblingWithFurigana],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )

    var winSonyPrevFamily = DuplicateMergeCustomization()
    winSonyPrevFamily.preferredNameSourceID = sonyPrevFamilyRep.identifier
    let wonSonyPrevFamilyGroup = ContactMerger.rebuildDuplicateGroup(
      prevFamilyGroup,
      with: winSonyPrevFamily,
      defaultRegionCode: "JP"
    )

    var primarySonyPrevFamily = DuplicateMergeCustomization()
    primarySonyPrevFamily.preferredSurvivorID = sonyPrevFamilyRep.identifier
    let primarySonyPrevFamilyGroup = ContactMerger.rebuildDuplicateGroup(
      prevFamilyGroup,
      with: primarySonyPrevFamily,
      defaultRegionCode: "JP"
    )

    let wonPrevMerged = wonSonyPrevFamilyGroup.mergeOperation.survivorMutableContact
    let primaryPrevMerged = primarySonyPrevFamilyGroup.mergeOperation.survivorMutableContact
    #expect(wonPrevMerged.contactType == .organization)
    #expect(wonPrevMerged.organizationName.isEmpty)
    #expect(wonPrevMerged.phoneticOrganizationName == "ソニー")
    #expect(wonPrevMerged.previousFamilyName == "山田")
    #expect(wonPrevMerged.phoneticFamilyName == "ヤマダ")
    #expect(wonPrevMerged.givenName.isEmpty)
    #expect(wonPrevMerged.familyName.isEmpty)
    #expect(wonPrevMerged.nickname.isEmpty)
    #expect(wonSonyPrevFamilyGroup.mergedPreview.displayName == "山田")
    #expect(wonPrevMerged.contactType == primaryPrevMerged.contactType)
    #expect(wonPrevMerged.organizationName == primaryPrevMerged.organizationName)
    #expect(wonPrevMerged.phoneticOrganizationName == primaryPrevMerged.phoneticOrganizationName)
    #expect(wonPrevMerged.previousFamilyName == primaryPrevMerged.previousFamilyName)
    #expect(wonPrevMerged.phoneticFamilyName == primaryPrevMerged.phoneticFamilyName)
    #expect(
      wonSonyPrevFamilyGroup.mergedPreview.displayName
        == primarySonyPrevFamilyGroup.mergedPreview.displayName
    )

    // 3. Pure phonetic-only .organization (and .person-typed phonetic-only org) Winning Name
    // invokes backfillCompatibleOrganizationContactPersonPhonetics(from: allGroupCards) in 1:1
    // parity with Make Primary while rejecting conflicting phonetic reps.
    let sonyPurePhoneticOrg = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      phoneticOrganizationName: "ソニー"
    )
    let sonyPhoneticRepSibling = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー",
      emails: ["rep@sony.example.jp"]
    )
    let sonyConflictingPhoneticRepSibling = makePhoneticOrgWinningNameCard(
      contactType: .organization,
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "ソニー"
    )
    let purePhoneticOrgGroup = ContactMerger.makeDuplicateGroup(
      from: [
        richPanasonicSurvivor,
        sonyPurePhoneticOrg,
        sonyPhoneticRepSibling,
        sonyConflictingPhoneticRepSibling,
      ],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )

    var winPurePhoneticSony = DuplicateMergeCustomization()
    winPurePhoneticSony.preferredNameSourceID = sonyPurePhoneticOrg.identifier
    let wonPurePhoneticSonyGroup = ContactMerger.rebuildDuplicateGroup(
      purePhoneticOrgGroup,
      with: winPurePhoneticSony,
      defaultRegionCode: "JP"
    )

    var primaryPurePhoneticSony = DuplicateMergeCustomization()
    primaryPurePhoneticSony.preferredSurvivorID = sonyPurePhoneticOrg.identifier
    let primaryPurePhoneticSonyGroup = ContactMerger.rebuildDuplicateGroup(
      purePhoneticOrgGroup,
      with: primaryPurePhoneticSony,
      defaultRegionCode: "JP"
    )

    let wonPureMerged = wonPurePhoneticSonyGroup.mergeOperation.survivorMutableContact
    let primaryPureMerged = primaryPurePhoneticSonyGroup.mergeOperation.survivorMutableContact
    #expect(wonPureMerged.contactType == .organization)
    #expect(wonPureMerged.organizationName.isEmpty)
    #expect(wonPureMerged.phoneticOrganizationName == "ソニー")
    #expect(wonPureMerged.phoneticFamilyName == "ヤマダ")
    #expect(wonPureMerged.phoneticGivenName == "タロウ")
    #expect(wonPureMerged.givenName.isEmpty)
    #expect(wonPureMerged.familyName.isEmpty)
    #expect(wonPurePhoneticSonyGroup.mergedPreview.displayName == "ソニー")
    #expect(wonPureMerged.contactType == primaryPureMerged.contactType)
    #expect(wonPureMerged.organizationName == primaryPureMerged.organizationName)
    #expect(wonPureMerged.phoneticOrganizationName == primaryPureMerged.phoneticOrganizationName)
    #expect(wonPureMerged.phoneticFamilyName == primaryPureMerged.phoneticFamilyName)
    #expect(wonPureMerged.phoneticGivenName == primaryPureMerged.phoneticGivenName)
    #expect(
      wonPurePhoneticSonyGroup.mergedPreview.displayName
        == primaryPurePhoneticSonyGroup.mergedPreview.displayName
    )
  }

  @Test
  func previousFamilyNameOnlyPersonCardsWithoutFuriganaSuppressOrganizationBackfillAndPreserveDisplayParity()
    throws
  {
    let usPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0148")
      )
    ]
    let extraUSPhones = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0148")
      ),
      CNLabeledValue(
        label: CNLabelHome,
        value: CNPhoneNumber(stringValue: "+1 415-555-0149")
      ),
    ]

    func makePrevFamilyAnchorTestCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = usPhone,
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { email in
        return CNLabeledValue(label: CNLabelWork, value: email as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    let smithPrevOnlySurvivor = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Smith",
      organizationName: " \u{200B} ",
      emails: ["s1@example.com", "s2@example.com"],
      hasPhoto: true
    )
    let smithPrevWithFuriganaSurvivor = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Smith",
      phoneticFamilyName: "スミス",
      emails: ["s1@example.com", "s2@example.com"],
      hasPhoto: true
    )
    let smithPrevOnlyPlain = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Smith"
    )

    let acmeOrgDonor = makePrevFamilyAnchorTestCard(
      contactType: .organization,
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let acmePersonTypedOrgOnlyDonor = makePrevFamilyAnchorTestCard(
      contactType: .person,
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let bobJonesEmployerDonor = makePrevFamilyAnchorTestCard(
      givenName: "Bob",
      familyName: "Jones",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let momEmployerDonor = makePrevFamilyAnchorTestCard(
      nickname: "Mom",
      organizationName: "School",
      phoneticOrganizationName: "スクール"
    )
    let bouvierEmployerDonor = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Bouvier",
      organizationName: "School",
      phoneticOrganizationName: "スクール"
    )
    let smithWithOrgDonor = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Smith",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let phoneticOnlyOrgDonor = makePrevFamilyAnchorTestCard(
      contactType: .organization,
      phoneticOrganizationName: "アクメ"
    )

    // 1. previousFamilyName-only .person survivor without Furigana ("Smith") suppresses
    // organizationName and phoneticOrganizationName backfill across org-primary, org-only,
    // phonetic-only org, conflicting person+org, and unenriched same-previousFamilyName+org donors,
    // matching Winning Name on "Smith" and Furigana-bearing previousFamilyName-only survivors.
    let unenrichedOrgBearingDonors = [
      acmeOrgDonor,
      acmePersonTypedOrgOnlyDonor,
      bobJonesEmployerDonor,
      momEmployerDonor,
      bouvierEmployerDonor,
      smithWithOrgDonor,
      phoneticOnlyOrgDonor,
    ]
    for donor in unenrichedOrgBearingDonors {
      let group = try #require(
        DuplicateDetector.detectGroups(
          from: [smithPrevOnlySurvivor, donor],
          defaultRegionCode: "US"
        ).first
      )
      let merged = group.mergeOperation.survivorMutableContact
      #expect(group.mergeOperation.survivorIdentifier == smithPrevOnlySurvivor.identifier)
      #expect(merged.contactType == .person)
      #expect(merged.previousFamilyName == "Smith")
      #expect(merged.givenName.isEmpty)
      #expect(merged.familyName.isEmpty)
      #expect(merged.nickname.isEmpty)
      #expect(merged.organizationName.isEmpty)
      #expect(merged.phoneticOrganizationName.isEmpty)
      #expect(group.mergedPreview.displayName == "Smith")
      #expect(group.mergedPreview.automaticDisplayName == "Smith")
      #expect(Contact.resolvedIdentityName(for: merged.copy() as! CNContact) == "Smith")

      var winSmith = DuplicateMergeCustomization()
      winSmith.preferredNameSourceID = smithPrevOnlySurvivor.identifier
      let smithWonGroup = ContactMerger.rebuildDuplicateGroup(
        group,
        with: winSmith,
        defaultRegionCode: "US"
      )
      let smithWonMerged = smithWonGroup.mergeOperation.survivorMutableContact
      #expect(merged.contactType == smithWonMerged.contactType)
      #expect(merged.previousFamilyName == smithWonMerged.previousFamilyName)
      #expect(merged.organizationName == smithWonMerged.organizationName)
      #expect(merged.phoneticOrganizationName == smithWonMerged.phoneticOrganizationName)
      #expect(group.mergedPreview.displayName == smithWonGroup.mergedPreview.displayName)

      let furiganaParityGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [smithPrevWithFuriganaSurvivor, donor],
          defaultRegionCode: "US"
        ).first
      )
      let furiganaMerged = furiganaParityGroup.mergeOperation.survivorMutableContact
      #expect(furiganaMerged.organizationName.isEmpty)
      #expect(furiganaMerged.phoneticOrganizationName.isEmpty)
      #expect(furiganaParityGroup.mergedPreview.displayName == "Smith")
    }

    // 2. Make Primary on a previousFamilyName-only .person card without Furigana ("Smith") over a
    // richer organization or person-with-employer automatic survivor preserves "Smith" in 1:1
    // parity with Winning Name on "Smith".
    let richAcmeSurvivor = makePrevFamilyAnchorTestCard(
      contactType: .organization,
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ",
      phones: extraUSPhones,
      emails: ["hq@acme.example", "support@acme.example"],
      hasPhoto: true
    )
    let richBobEmployerSurvivor = makePrevFamilyAnchorTestCard(
      givenName: "Bob",
      familyName: "Jones",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ",
      phones: extraUSPhones,
      emails: ["bob1@acme.example", "bob2@acme.example"],
      hasPhoto: true
    )

    for richSurvivor in [richAcmeSurvivor, richBobEmployerSurvivor] {
      let baseGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [richSurvivor, smithPrevOnlyPlain],
          defaultRegionCode: "US"
        ).first
      )
      #expect(baseGroup.mergeOperation.survivorIdentifier == richSurvivor.identifier)

      var makeSmithPrimary = DuplicateMergeCustomization()
      makeSmithPrimary.preferredSurvivorID = smithPrevOnlyPlain.identifier
      let smithPrimaryGroup = ContactMerger.rebuildDuplicateGroup(
        baseGroup,
        with: makeSmithPrimary,
        defaultRegionCode: "US"
      )

      var pickSmithWinningName = DuplicateMergeCustomization()
      pickSmithWinningName.preferredNameSourceID = smithPrevOnlyPlain.identifier
      let smithWinningNameGroup = ContactMerger.rebuildDuplicateGroup(
        baseGroup,
        with: pickSmithWinningName,
        defaultRegionCode: "US"
      )

      let primaryMerged = smithPrimaryGroup.mergeOperation.survivorMutableContact
      let winningMerged = smithWinningNameGroup.mergeOperation.survivorMutableContact
      #expect(smithPrimaryGroup.mergeOperation.survivorIdentifier == smithPrevOnlyPlain.identifier)
      #expect(primaryMerged.contactType == .person)
      #expect(primaryMerged.previousFamilyName == "Smith")
      #expect(primaryMerged.givenName.isEmpty)
      #expect(primaryMerged.familyName.isEmpty)
      #expect(primaryMerged.organizationName.isEmpty)
      #expect(primaryMerged.phoneticOrganizationName.isEmpty)
      #expect(smithPrimaryGroup.mergedPreview.displayName == "Smith")
      #expect(smithPrimaryGroup.mergedPreview.automaticDisplayName == "Smith")
      #expect(primaryMerged.contactType == winningMerged.contactType)
      #expect(primaryMerged.previousFamilyName == winningMerged.previousFamilyName)
      #expect(primaryMerged.organizationName == winningMerged.organizationName)
      #expect(primaryMerged.phoneticOrganizationName == winningMerged.phoneticOrganizationName)
      #expect(
        smithPrimaryGroup.mergedPreview.displayName
          == smithWinningNameGroup.mergedPreview.displayName
      )
    }

    // 3. In 3+-card groups where a truly nameless card wins survivorship and AbsorbedRank1 is a
    // previousFamilyName-only .person card without Furigana ("Smith"), AbsorbedRank1 anchors
    // person identity and blocks lower-ranked organizationName / phoneticOrganizationName backfill
    // while still accepting compatible empty-component Furigana from a sibling "Smith" card.
    let namelessPhotoSurvivor = makePrevFamilyAnchorTestCard(
      phones: extraUSPhones,
      emails: ["a@example.com", "b@example.com", "c@example.com", "d@example.com"],
      hasPhoto: true
    )
    let smithPrevRank1 = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Smith",
      phones: extraUSPhones,
      emails: ["a@example.com", "b@example.com", "c@example.com", "d@example.com"]
    )
    let smithFuriganaSibling = makePrevFamilyAnchorTestCard(
      previousFamilyName: "Smith",
      phoneticFamilyName: "スミス"
    )

    for conflictingRank2 in [acmeOrgDonor, bobJonesEmployerDonor, phoneticOnlyOrgDonor] {
      let threeCardConflictGroup = ContactMerger.makeDuplicateGroup(
        from: [namelessPhotoSurvivor, smithPrevRank1, conflictingRank2],
        reason: "Shared phone, different names",
        confidence: .needsReview,
        defaultRegionCode: "US"
      )
      let mergedConflict = threeCardConflictGroup.mergeOperation.survivorMutableContact
      #expect(
        threeCardConflictGroup.mergeOperation.survivorIdentifier
          == namelessPhotoSurvivor.identifier
      )
      #expect(mergedConflict.contactType == .person)
      #expect(mergedConflict.previousFamilyName == "Smith")
      #expect(mergedConflict.givenName.isEmpty)
      #expect(mergedConflict.familyName.isEmpty)
      #expect(mergedConflict.organizationName.isEmpty)
      #expect(mergedConflict.phoneticOrganizationName.isEmpty)
      #expect(threeCardConflictGroup.mergedPreview.displayName == "Smith")
      #expect(threeCardConflictGroup.mergedPreview.automaticDisplayName == "Smith")
    }

    let fourCardWithCompatibleFuriganaGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoSurvivor, smithPrevRank1, acmeOrgDonor, smithFuriganaSibling],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "US"
    )
    let mergedFourCard = fourCardWithCompatibleFuriganaGroup.mergeOperation.survivorMutableContact
    #expect(mergedFourCard.contactType == .person)
    #expect(mergedFourCard.previousFamilyName == "Smith")
    #expect(mergedFourCard.phoneticFamilyName == "スミス")
    #expect(mergedFourCard.organizationName.isEmpty)
    #expect(mergedFourCard.phoneticOrganizationName.isEmpty)
    #expect(fourCardWithCompatibleFuriganaGroup.mergedPreview.displayName == "Smith")

    // 4. Once a compatible donor enriches structured person fields ("Jane Smith") onto merged,
    // organizationName and phoneticOrganizationName backfill normally across 2-card and 3+-card
    // groups, and nameless/organization merges without conflicting person identity remain intact.
    let janeSmithWithAcme = makePrevFamilyAnchorTestCard(
      givenName: "Jane",
      familyName: "Smith",
      organizationName: "Acme Corp",
      phoneticFamilyName: "スミス",
      phoneticOrganizationName: "アクメ"
    )

    let twoCardEnrichedGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithPrevOnlySurvivor, janeSmithWithAcme],
        defaultRegionCode: "US"
      ).first
    )
    #expect(twoCardEnrichedGroup.confidence == .high)
    let twoCardEnrichedMerged = twoCardEnrichedGroup.mergeOperation.survivorMutableContact
    #expect(twoCardEnrichedMerged.contactType == .person)
    #expect(twoCardEnrichedMerged.givenName == "Jane")
    #expect(twoCardEnrichedMerged.familyName == "Smith")
    #expect(twoCardEnrichedMerged.previousFamilyName == "Smith")
    #expect(twoCardEnrichedMerged.organizationName == "Acme Corp")
    #expect(twoCardEnrichedMerged.phoneticFamilyName == "スミス")
    #expect(twoCardEnrichedMerged.phoneticOrganizationName == "アクメ")
    #expect(twoCardEnrichedGroup.mergedPreview.displayName == "Jane Smith")

    let threeCardEnrichedGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoSurvivor, smithPrevRank1, janeSmithWithAcme],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "US"
    )
    let threeCardEnrichedMerged = threeCardEnrichedGroup.mergeOperation.survivorMutableContact
    #expect(threeCardEnrichedMerged.contactType == .person)
    #expect(threeCardEnrichedMerged.givenName == "Jane")
    #expect(threeCardEnrichedMerged.familyName == "Smith")
    #expect(threeCardEnrichedMerged.previousFamilyName == "Smith")
    #expect(threeCardEnrichedMerged.organizationName == "Acme Corp")
    #expect(threeCardEnrichedMerged.phoneticFamilyName == "スミス")
    #expect(threeCardEnrichedMerged.phoneticOrganizationName == "アクメ")
    #expect(threeCardEnrichedGroup.mergedPreview.displayName == "Jane Smith")

    let namelessPlain = makePrevFamilyAnchorTestCard()
    let namelessPlusOwnPrevAndOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPhotoSurvivor, smithWithOrgDonor],
        defaultRegionCode: "US"
      ).first
    )
    let ownPrevAndOrgPlusNamelessGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithWithOrgDonor, namelessPlain],
        defaultRegionCode: "US"
      ).first
    )
    let mergedFromNamelessAnchor =
      namelessPlusOwnPrevAndOrgGroup.mergeOperation.survivorMutableContact
    let mergedFromOwnCardSurvivor =
      ownPrevAndOrgPlusNamelessGroup.mergeOperation.survivorMutableContact
    #expect(mergedFromNamelessAnchor.previousFamilyName == "Smith")
    #expect(mergedFromNamelessAnchor.organizationName == "Acme Corp")
    #expect(mergedFromNamelessAnchor.phoneticOrganizationName == "アクメ")
    #expect(
      mergedFromNamelessAnchor.previousFamilyName == mergedFromOwnCardSurvivor.previousFamilyName
    )
    #expect(mergedFromNamelessAnchor.organizationName == mergedFromOwnCardSurvivor.organizationName)
    #expect(
      mergedFromNamelessAnchor.phoneticOrganizationName
        == mergedFromOwnCardSurvivor.phoneticOrganizationName
    )
    #expect(
      namelessPlusOwnPrevAndOrgGroup.mergedPreview.displayName
        == ownPrevAndOrgPlusNamelessGroup.mergedPreview.displayName
    )
    #expect(namelessPlusOwnPrevAndOrgGroup.mergedPreview.displayName == "Acme Corp")

    let namelessPlusAcmeOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPhotoSurvivor, acmeOrgDonor],
        defaultRegionCode: "US"
      ).first
    )
    let mergedNamelessOrg = namelessPlusAcmeOrgGroup.mergeOperation.survivorMutableContact
    #expect(mergedNamelessOrg.contactType == .organization)
    #expect(mergedNamelessOrg.organizationName == "Acme Corp")
    #expect(mergedNamelessOrg.phoneticOrganizationName == "アクメ")
    #expect(namelessPlusAcmeOrgGroup.mergedPreview.displayName == "Acme Corp")
  }

  @Test
  func personCardsWithPreviousFamilyNameAndOrganizationUseOrganizationIdentityAcrossBucketingClassificationAndMerger()
    throws
  {
    let sharedUSPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0171")
      )
    ]
    let distinctUSPhoneA = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0172")
      )
    ]
    let distinctUSPhoneB = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0173")
      )
    ]
    let richerUSPhones = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+1 415-555-0171")
      ),
      CNLabeledValue(
        label: CNLabelWork,
        value: CNPhoneNumber(stringValue: "+1 415-555-0174")
      ),
    ]

    func makePrevOrgCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = sharedUSPhone,
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { email in
        return CNLabeledValue(label: CNLabelWork, value: email as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Bucketing: .person cards with previousFamilyName + organizationName (no structured person
    // or nickname fields) bucket in orgOnlyBuckets rather than fullNameBuckets["prevfamily:..."].
    let acmeSmithNoSharedPhone = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Acme Corp",
      phones: distinctUSPhoneA
    )
    let zenithSmithNoSharedPhone = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Zenith Electric",
      phones: distinctUSPhoneB
    )
    let smithPrevOnlyNoSharedPhone = makePrevOrgCard(
      previousFamilyName: "Smith",
      phones: distinctUSPhoneB
    )
    let acmeOrgNoSharedPhone = makePrevOrgCard(
      contactType: .organization,
      organizationName: "Acme Corp",
      phones: distinctUSPhoneB
    )
    let acmePersonSmithSecondNoSharedPhone = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Acme Corp",
      phones: distinctUSPhoneB
    )

    #expect(Contact.resolvedIdentityName(for: acmeSmithNoSharedPhone) == "Acme Corp")
    #expect(ContactMerger.selectableIdentityName(for: acmeSmithNoSharedPhone) == "Acme Corp")

    let distinctOrgSamePrevNoPhoneGroups = DuplicateDetector.detectGroups(
      from: [acmeSmithNoSharedPhone, zenithSmithNoSharedPhone],
      defaultRegionCode: "US"
    )
    #expect(distinctOrgSamePrevNoPhoneGroups.isEmpty)

    let smithPrevVsAcmeSmithNoPhoneGroups = DuplicateDetector.detectGroups(
      from: [acmeSmithNoSharedPhone, smithPrevOnlyNoSharedPhone],
      defaultRegionCode: "US"
    )
    #expect(smithPrevVsAcmeSmithNoPhoneGroups.isEmpty)

    let twoAcmeWithPrevNoPhoneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeSmithNoSharedPhone, acmePersonSmithSecondNoSharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(twoAcmeWithPrevNoPhoneGroup.confidence == .needsReview)
    #expect(!twoAcmeWithPrevNoPhoneGroup.isChecked)
    #expect(twoAcmeWithPrevNoPhoneGroup.reason == "Same name — verify same person")

    let acmePrevAndAcmeOrgNoPhoneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeSmithNoSharedPhone, acmeOrgNoSharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(acmePrevAndAcmeOrgNoPhoneGroup.confidence == .needsReview)
    #expect(!acmePrevAndAcmeOrgNoPhoneGroup.isChecked)
    #expect(acmePrevAndAcmeOrgNoPhoneGroup.reason == "Same name — verify same person")

    // 2. Pair classification: conflicting organizationName, homograph organizationName with
    // conflicting phoneticOrganizationName, conflicting previousFamilyName on matching orgs,
    // previousFamilyName-only vs previousFamilyName+organizationName, and orphan/conflicting
    // phoneticOrganizationName on previousFamilyName-only cards all route to .needsReview.
    let acmeSmithSharedPhone = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let zenithSmithSharedPhone = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Zenith Electric",
      phoneticOrganizationName: "ゼニス"
    )
    let conflictingBusinessesGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeSmithSharedPhone, zenithSmithSharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(conflictingBusinessesGroup.confidence == .needsReview)
    #expect(!conflictingBusinessesGroup.isChecked)
    #expect(conflictingBusinessesGroup.reason == "Shared phone, different names")

    let nihonbashiSmithCard = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "日本橋",
      phoneticOrganizationName: "にほんばし"
    )
    let nipponbashiSmithCard = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "日本橋",
      phoneticOrganizationName: "にっぽんばし"
    )
    let homographOrgConflictGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [nihonbashiSmithCard, nipponbashiSmithCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(homographOrgConflictGroup.confidence == .needsReview)
    #expect(!homographOrgConflictGroup.isChecked)
    #expect(homographOrgConflictGroup.reason == "Shared phone, different names")

    let acmeJonesSharedPhone = makePrevOrgCard(
      previousFamilyName: "Jones",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let conflictingPrevOnSameOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeSmithSharedPhone, acmeJonesSharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(conflictingPrevOnSameOrgGroup.confidence == .needsReview)
    #expect(!conflictingPrevOnSameOrgGroup.isChecked)
    #expect(conflictingPrevOnSameOrgGroup.reason == "Shared phone, different names")

    let smithPrevOnlyRicher = makePrevOrgCard(
      previousFamilyName: "Smith",
      phones: richerUSPhones,
      emails: ["smith@example.com"],
      hasPhoto: true
    )
    let smithPrevVsAcmeSmithSharedPhoneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithPrevOnlyRicher, acmeSmithSharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(smithPrevVsAcmeSmithSharedPhoneGroup.confidence == .needsReview)
    #expect(!smithPrevVsAcmeSmithSharedPhoneGroup.isChecked)
    #expect(smithPrevVsAcmeSmithSharedPhoneGroup.reason == "Shared phone, business & person")

    let smithPrevOnlyPlain = makePrevOrgCard(
      previousFamilyName: "Smith"
    )
    let smithPrevWithPhoneticOrgAcme = makePrevOrgCard(
      previousFamilyName: "Smith",
      phoneticOrganizationName: "アクメ"
    )
    let smithPrevWithPhoneticOrgSony = makePrevOrgCard(
      previousFamilyName: "Smith",
      phoneticOrganizationName: "ソニー"
    )
    let smithPrevVsOrphanPhoneticOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithPrevOnlyPlain, smithPrevWithPhoneticOrgAcme],
        defaultRegionCode: "US"
      ).first
    )
    #expect(smithPrevVsOrphanPhoneticOrgGroup.confidence == .needsReview)
    #expect(!smithPrevVsOrphanPhoneticOrgGroup.isChecked)

    let conflictingOrphanPhoneticOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [smithPrevWithPhoneticOrgAcme, smithPrevWithPhoneticOrgSony],
        defaultRegionCode: "US"
      ).first
    )
    #expect(conflictingOrphanPhoneticOrgGroup.confidence == .needsReview)
    #expect(!conflictingOrphanPhoneticOrgGroup.isChecked)

    let acmeOnlySharedPhone = makePrevOrgCard(
      contactType: .organization,
      organizationName: "Acme Corp"
    )
    let compatibleAcmeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeSmithSharedPhone, acmeOnlySharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(compatibleAcmeGroup.confidence == .high)
    #expect(compatibleAcmeGroup.isChecked)

    // 3. ContactMerger parity: when (contactType == .person, structured/nickname empty,
    // previousFamilyName = "Smith", organizationName = "Acme Corp") is primary survivor,
    // AbsorbedRank1 behind a nameless survivor, or Make Primary against a richer person card,
    // ContactMerger treats its primary identity as "Acme Corp" (contactType = .organization)
    // and never lets a .person donor hijack the business title.
    let acmeSmithPhotoSurvivor = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Acme Corp",
      phoneticFamilyName: "スミス",
      phoneticOrganizationName: "アクメ",
      phones: richerUSPhones,
      emails: ["hq@acme.example"],
      hasPhoto: true
    )
    let janeSmithPlainPerson = makePrevOrgCard(
      givenName: "Jane",
      familyName: "Smith",
      emails: ["jane@example.com"]
    )

    let acmeSurvivorVsJaneGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [acmeSmithPhotoSurvivor, janeSmithPlainPerson],
        defaultRegionCode: "US"
      ).first
    )
    #expect(acmeSurvivorVsJaneGroup.confidence == .needsReview)
    #expect(
      acmeSurvivorVsJaneGroup.mergeOperation.survivorIdentifier
        == acmeSmithPhotoSurvivor.identifier
    )
    let acmeSurvivorMerged = acmeSurvivorVsJaneGroup.mergeOperation.survivorMutableContact
    #expect(acmeSurvivorMerged.contactType == .organization)
    #expect(acmeSurvivorMerged.organizationName == "Acme Corp")
    #expect(acmeSurvivorMerged.phoneticOrganizationName == "アクメ")
    #expect(acmeSurvivorMerged.previousFamilyName == "Smith")
    #expect(acmeSurvivorMerged.phoneticFamilyName == "スミス")
    #expect(acmeSurvivorMerged.givenName.isEmpty)
    #expect(acmeSurvivorMerged.familyName.isEmpty)
    #expect(acmeSurvivorVsJaneGroup.mergedPreview.displayName == "Acme Corp")
    #expect(acmeSurvivorVsJaneGroup.mergedPreview.automaticDisplayName == "Acme Corp")

    let richJaneSurvivor = makePrevOrgCard(
      givenName: "Jane",
      familyName: "Smith",
      phones: richerUSPhones,
      emails: ["jane1@example.com", "jane2@example.com"],
      hasPhoto: true
    )
    let janeSurvivorVsAcmeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [richJaneSurvivor, acmeSmithSharedPhone],
        defaultRegionCode: "US"
      ).first
    )
    #expect(janeSurvivorVsAcmeGroup.mergeOperation.survivorIdentifier == richJaneSurvivor.identifier)

    var makeAcmeSmithPrimary = DuplicateMergeCustomization()
    makeAcmeSmithPrimary.preferredSurvivorID = acmeSmithSharedPhone.identifier
    let acmeMadePrimaryGroup = ContactMerger.rebuildDuplicateGroup(
      janeSurvivorVsAcmeGroup,
      with: makeAcmeSmithPrimary,
      defaultRegionCode: "US"
    )
    let acmeMadePrimaryMerged = acmeMadePrimaryGroup.mergeOperation.survivorMutableContact
    #expect(
      acmeMadePrimaryGroup.mergeOperation.survivorIdentifier == acmeSmithSharedPhone.identifier
    )
    #expect(acmeMadePrimaryMerged.contactType == .organization)
    #expect(acmeMadePrimaryMerged.organizationName == "Acme Corp")
    #expect(acmeMadePrimaryMerged.phoneticOrganizationName == "アクメ")
    #expect(acmeMadePrimaryMerged.previousFamilyName == "Smith")
    #expect(acmeMadePrimaryMerged.givenName.isEmpty)
    #expect(acmeMadePrimaryMerged.familyName.isEmpty)
    #expect(acmeMadePrimaryGroup.mergedPreview.displayName == "Acme Corp")
    #expect(acmeMadePrimaryGroup.mergedPreview.automaticDisplayName == "Acme Corp")

    let namelessPhotoCard = makePrevOrgCard(
      phones: richerUSPhones,
      emails: ["n1@example.com", "n2@example.com", "n3@example.com", "n4@example.com"],
      hasPhoto: true
    )
    let acmeSmithRank1 = makePrevOrgCard(
      previousFamilyName: "Smith",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ",
      phones: richerUSPhones,
      emails: ["a1@acme.example", "a2@acme.example", "a3@acme.example", "a4@acme.example"]
    )
    let namelessAbsorbingAcmeSmithGroup = ContactMerger.makeDuplicateGroup(
      from: [namelessPhotoCard, acmeSmithRank1, janeSmithPlainPerson],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "US"
    )
    #expect(namelessAbsorbingAcmeSmithGroup.sourceContacts[1].identifier == acmeSmithRank1.identifier)
    let namelessAbsorbingMerged =
      namelessAbsorbingAcmeSmithGroup.mergeOperation.survivorMutableContact
    #expect(namelessAbsorbingMerged.contactType == .organization)
    #expect(namelessAbsorbingMerged.organizationName == "Acme Corp")
    #expect(namelessAbsorbingMerged.phoneticOrganizationName == "アクメ")
    #expect(namelessAbsorbingMerged.previousFamilyName == "Smith")
    #expect(namelessAbsorbingMerged.givenName.isEmpty)
    #expect(namelessAbsorbingMerged.familyName.isEmpty)
    #expect(namelessAbsorbingAcmeSmithGroup.mergedPreview.displayName == "Acme Corp")

    // Partial-key contact without CNContactTypeKey still treats (previousFamilyName = "Smith",
    // organizationName = "Acme Corp") as an organization-primary identity with zero key violations.
    let recorder = PartialKeyViolationRecorder()
    let keysWithoutType: Set<String> = [
      CNContactNamePrefixKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactPreviousFamilyNameKey,
      CNContactNameSuffixKey,
      CNContactNicknameKey,
      CNContactOrganizationNameKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactPhoneNumbersKey,
    ]
    let partialAcmeSmith = PartialKeySpyMutableContact(
      customIdentifier: "partial-acme-smith",
      availableKeys: keysWithoutType,
      backing: PartialKeyContactBacking(
        previousFamilyName: "Smith",
        organizationName: "Acme Corp",
        phoneticOrganizationName: "アクメ",
        phoneNumbers: sharedUSPhone
      ),
      recorder: recorder
    )
    let partialAcmeDonor = PartialKeySpyMutableContact(
      customIdentifier: "partial-acme-donor",
      availableKeys: keysWithoutType,
      backing: PartialKeyContactBacking(
        previousFamilyName: "Smith",
        organizationName: "Acme Corp",
        phoneticFamilyName: "スミス",
        phoneNumbers: sharedUSPhone
      ),
      recorder: recorder
    )
    let partialGroup = ContactMerger.makeDuplicateGroup(
      from: [partialAcmeSmith, partialAcmeDonor],
      reason: "Same phone number",
      confidence: .high,
      defaultRegionCode: "US"
    )
    let partialMerged = partialGroup.mergeOperation.survivorMutableContact
    #expect(partialMerged.organizationName == "Acme Corp")
    #expect(partialMerged.phoneticOrganizationName == "アクメ")
    #expect(partialMerged.phoneticFamilyName == "スミス")
    #expect(recorder.violations.isEmpty)
  }

  @Test
  func organizationWinningNamePreservesRetainedNonCorePersonFuriganaAndRejectsIncompatibleContactPersonNicknames()
    throws
  {
    let sharedJPPhone = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0191")
      )
    ]
    let richerJPPhones = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMain,
        value: CNPhoneNumber(stringValue: "+81 3-5555-0191")
      ),
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+81 90-5555-0192")
      ),
    ]

    func makeOrgWinningTestCard(
      contactType: CNContactType = .person,
      namePrefix: String = "",
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nameSuffix: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [CNLabeledValue<CNPhoneNumber>] = sharedJPPhone,
      emails: [String] = [],
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.namePrefix = namePrefix
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nameSuffix = nameSuffix
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones
      mutable.emailAddresses = emails.map { email in
        return CNLabeledValue(label: CNLabelWork, value: email as NSString)
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Non-core nickname-only survivor ("ママ" with "サトウ ハナコ" Furigana, plus 3-card sibling
    // Furigana backfill) keeps both its nickname and its Furigana when an .organization card (with
    // empty, standalone-nickname, or conflicting rep) wins Winning Name.
    let mamaWithFuriganaSurvivor = makeOrgWinningTestCard(
      nickname: "ママ",
      phoneticGivenName: "ハナコ",
      phoneticFamilyName: "サトウ",
      phones: richerJPPhones,
      emails: ["mama@example.jp"],
      hasPhoto: true
    )
    let sonyPlainOrg = makeOrgWinningTestCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticOrganizationName: "ソニー"
    )
    let sonyStandaloneNickOrg = makeOrgWinningTestCard(
      contactType: .organization,
      nickname: "ソニー窓口",
      organizationName: "ソニー株式会社",
      phoneticOrganizationName: "ソニー"
    )
    let sonyConflictingYamadaOrg = makeOrgWinningTestCard(
      contactType: .organization,
      givenName: "太郎",
      familyName: "山田",
      nickname: "タロちゃん",
      organizationName: "ソニー株式会社",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let sonyPhoneticRepYamadaOrg = makeOrgWinningTestCard(
      contactType: .organization,
      organizationName: "ソニー株式会社",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )

    for orgCandidate in [
      sonyPlainOrg,
      sonyStandaloneNickOrg,
      sonyConflictingYamadaOrg,
      sonyPhoneticRepYamadaOrg,
    ] {
      let baseGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [mamaWithFuriganaSurvivor, orgCandidate],
          defaultRegionCode: "JP"
        ).first
      )
      var winOrg = DuplicateMergeCustomization()
      winOrg.preferredNameSourceID = orgCandidate.identifier
      let wonGroup = ContactMerger.rebuildDuplicateGroup(
        baseGroup,
        with: winOrg,
        defaultRegionCode: "JP"
      )
      let merged = wonGroup.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .organization)
      #expect(merged.organizationName == "ソニー株式会社")
      #expect(merged.phoneticOrganizationName == "ソニー")
      #expect(merged.nickname == "ママ")
      #expect(merged.phoneticFamilyName == "サトウ")
      #expect(merged.phoneticGivenName == "ハナコ")
      #expect(wonGroup.mergedPreview.displayName == "ソニー株式会社")
    }

    // 2. Non-core previousFamilyName-only ("佐藤"), namePrefix-only ("Dr."), and nameSuffix-only
    // ("Jr.") survivors never absorb conflicting phonetic readings or conflicting contact-person
    // nicknames from an .organization Winning Name card, while keeping their own Furigana or
    // backfilling compatible empty-component Furigana.
    let satoPrevNoFuriganaSurvivor = makeOrgWinningTestCard(
      previousFamilyName: "佐藤",
      phones: richerJPPhones,
      emails: ["sato@example.jp"],
      hasPhoto: true
    )
    for orgCandidate in [sonyConflictingYamadaOrg, sonyPhoneticRepYamadaOrg] {
      let baseGroup = try #require(
        DuplicateDetector.detectGroups(
          from: [satoPrevNoFuriganaSurvivor, orgCandidate],
          defaultRegionCode: "JP"
        ).first
      )
      var winOrg = DuplicateMergeCustomization()
      winOrg.preferredNameSourceID = orgCandidate.identifier
      let wonGroup = ContactMerger.rebuildDuplicateGroup(
        baseGroup,
        with: winOrg,
        defaultRegionCode: "JP"
      )
      let merged = wonGroup.mergeOperation.survivorMutableContact
      #expect(merged.contactType == .organization)
      #expect(merged.organizationName == "ソニー株式会社")
      #expect(merged.phoneticOrganizationName == "ソニー")
      #expect(merged.previousFamilyName == "佐藤")
      #expect(merged.nickname.isEmpty)
      #expect(merged.phoneticFamilyName.isEmpty)
      #expect(merged.phoneticGivenName.isEmpty)
      #expect(wonGroup.mergedPreview.displayName == "ソニー株式会社")
    }

    let sonyCompatibleSatoPrevOrg = makeOrgWinningTestCard(
      contactType: .organization,
      previousFamilyName: "佐藤",
      organizationName: "ソニー株式会社",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー"
    )
    let satoCompatibleBaseGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoPrevNoFuriganaSurvivor, sonyCompatibleSatoPrevOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winCompatibleSatoSony = DuplicateMergeCustomization()
    winCompatibleSatoSony.preferredNameSourceID = sonyCompatibleSatoPrevOrg.identifier
    let wonCompatibleSatoSonyGroup = ContactMerger.rebuildDuplicateGroup(
      satoCompatibleBaseGroup,
      with: winCompatibleSatoSony,
      defaultRegionCode: "JP"
    )
    let mergedCompatibleSatoSony =
      wonCompatibleSatoSonyGroup.mergeOperation.survivorMutableContact
    #expect(mergedCompatibleSatoSony.contactType == .organization)
    #expect(mergedCompatibleSatoSony.organizationName == "ソニー株式会社")
    #expect(mergedCompatibleSatoSony.phoneticOrganizationName == "ソニー")
    #expect(mergedCompatibleSatoSony.previousFamilyName == "佐藤")
    #expect(mergedCompatibleSatoSony.phoneticFamilyName == "サトウ")

    let drPrefixSurvivor = makeOrgWinningTestCard(
      namePrefix: "Dr.",
      phoneticFamilyName: "スミス",
      phones: richerJPPhones,
      hasPhoto: true
    )
    let jrSuffixSurvivor = makeOrgWinningTestCard(
      nameSuffix: "Jr.",
      phones: richerJPPhones,
      hasPhoto: true
    )
    let drGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [drPrefixSurvivor, sonyConflictingYamadaOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winSonyOverDr = DuplicateMergeCustomization()
    winSonyOverDr.preferredNameSourceID = sonyConflictingYamadaOrg.identifier
    let wonDrGroup = ContactMerger.rebuildDuplicateGroup(
      drGroup,
      with: winSonyOverDr,
      defaultRegionCode: "JP"
    )
    let mergedDr = wonDrGroup.mergeOperation.survivorMutableContact
    #expect(mergedDr.namePrefix == "Dr.")
    #expect(mergedDr.nickname.isEmpty)
    #expect(mergedDr.phoneticFamilyName == "スミス")
    #expect(mergedDr.phoneticGivenName.isEmpty)
    #expect(mergedDr.organizationName == "ソニー株式会社")
    #expect(mergedDr.phoneticOrganizationName == "ソニー")

    let jrGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [jrSuffixSurvivor, sonyConflictingYamadaOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winSonyOverJr = DuplicateMergeCustomization()
    winSonyOverJr.preferredNameSourceID = sonyConflictingYamadaOrg.identifier
    let wonJrGroup = ContactMerger.rebuildDuplicateGroup(
      jrGroup,
      with: winSonyOverJr,
      defaultRegionCode: "JP"
    )
    let mergedJr = wonJrGroup.mergeOperation.survivorMutableContact
    #expect(mergedJr.nameSuffix == "Jr.")
    #expect(mergedJr.nickname.isEmpty)
    #expect(mergedJr.phoneticFamilyName.isEmpty)
    #expect(mergedJr.phoneticGivenName.isEmpty)
    #expect(mergedJr.organizationName == "ソニー株式会社")

    // 3. Structured person survivor ("Alice Smith", with empty or populated nickname, plus 3-card
    // .person sibling Furigana) never adopts an incompatible organization rep's nickname ("Bobby")
    // or overwrites an existing nickname ("Ally"), while backfilling compatible rep nicknames
    // ("Ali") when merged.nickname is empty, and replacing stale org-only phonetic reps on
    // organization-to-organization Winning Name switches.
    let alicePlainSurvivor = makeOrgWinningTestCard(
      givenName: "Alice",
      familyName: "Smith",
      phones: richerJPPhones,
      hasPhoto: true
    )
    let aliceNicknamedSurvivor = makeOrgWinningTestCard(
      givenName: "Alice",
      familyName: "Smith",
      nickname: "Ally",
      phones: richerJPPhones,
      hasPhoto: true
    )
    let aliceFuriganaSibling = makeOrgWinningTestCard(
      givenName: "Alice",
      familyName: "Smith",
      phoneticGivenName: "アリス",
      phoneticFamilyName: "スミス"
    )
    let acmeBobRepOrg = makeOrgWinningTestCard(
      contactType: .organization,
      givenName: "Bob",
      familyName: "Builder",
      nickname: "Bobby",
      organizationName: "Acme Plumbing",
      phoneticOrganizationName: "アクメ"
    )
    let acmePhoneticRepBobbyOrg = makeOrgWinningTestCard(
      contactType: .organization,
      nickname: "Bobby",
      organizationName: "Acme Plumbing",
      phoneticFamilyName: "ビルダー",
      phoneticOrganizationName: "アクメ"
    )
    let acmePrevFamilyRepBobbyOrg = makeOrgWinningTestCard(
      contactType: .organization,
      previousFamilyName: "Builder",
      nickname: "Bobby",
      organizationName: "Acme Plumbing",
      phoneticOrganizationName: "アクメ"
    )
    let acmeCompatibleAliceRepOrg = makeOrgWinningTestCard(
      contactType: .organization,
      givenName: "Alice",
      familyName: "Smith",
      nickname: "Ali",
      organizationName: "Acme Plumbing",
      phoneticOrganizationName: "アクメ"
    )

    for conflictingAcme in [acmeBobRepOrg, acmePhoneticRepBobbyOrg, acmePrevFamilyRepBobbyOrg] {
      let aliceThreeCardGroup = ContactMerger.makeDuplicateGroup(
        from: [alicePlainSurvivor, aliceFuriganaSibling, conflictingAcme],
        reason: "Shared phone, business & person",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      var winConflictingAcme = DuplicateMergeCustomization()
      winConflictingAcme.preferredNameSourceID = conflictingAcme.identifier
      let wonConflictingAcmeGroup = ContactMerger.rebuildDuplicateGroup(
        aliceThreeCardGroup,
        with: winConflictingAcme,
        defaultRegionCode: "JP"
      )
      let mergedAlice = wonConflictingAcmeGroup.mergeOperation.survivorMutableContact
      #expect(mergedAlice.contactType == .organization)
      #expect(mergedAlice.organizationName == "Acme Plumbing")
      #expect(mergedAlice.phoneticOrganizationName == "アクメ")
      #expect(mergedAlice.givenName == "Alice")
      #expect(mergedAlice.familyName == "Smith")
      #expect(mergedAlice.nickname.isEmpty)
      #expect(mergedAlice.phoneticGivenName == "アリス")
      #expect(mergedAlice.phoneticFamilyName == "スミス")
      #expect(wonConflictingAcmeGroup.mergedPreview.displayName == "Acme Plumbing")
    }

    let allyVsCompatibleAcmeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [aliceNicknamedSurvivor, acmeCompatibleAliceRepOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winCompatibleAcmeOverAlly = DuplicateMergeCustomization()
    winCompatibleAcmeOverAlly.preferredNameSourceID = acmeCompatibleAliceRepOrg.identifier
    let wonCompatibleAcmeOverAllyGroup = ContactMerger.rebuildDuplicateGroup(
      allyVsCompatibleAcmeGroup,
      with: winCompatibleAcmeOverAlly,
      defaultRegionCode: "JP"
    )
    #expect(
      wonCompatibleAcmeOverAllyGroup.mergeOperation.survivorMutableContact.nickname == "Ally"
    )

    let allyVsStandaloneNickOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [aliceNicknamedSurvivor, sonyStandaloneNickOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winStandaloneNickOrgOverAlly = DuplicateMergeCustomization()
    winStandaloneNickOrgOverAlly.preferredNameSourceID = sonyStandaloneNickOrg.identifier
    let wonStandaloneNickOrgOverAllyGroup = ContactMerger.rebuildDuplicateGroup(
      allyVsStandaloneNickOrgGroup,
      with: winStandaloneNickOrgOverAlly,
      defaultRegionCode: "JP"
    )
    #expect(
      wonStandaloneNickOrgOverAllyGroup.mergeOperation.survivorMutableContact.nickname == "Ally"
    )

    let alicePlainVsCompatibleAcmeGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [alicePlainSurvivor, acmeCompatibleAliceRepOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winCompatibleAcmeOverAlice = DuplicateMergeCustomization()
    winCompatibleAcmeOverAlice.preferredNameSourceID = acmeCompatibleAliceRepOrg.identifier
    let wonCompatibleAcmeOverAliceGroup = ContactMerger.rebuildDuplicateGroup(
      alicePlainVsCompatibleAcmeGroup,
      with: winCompatibleAcmeOverAlice,
      defaultRegionCode: "JP"
    )
    #expect(
      wonCompatibleAcmeOverAliceGroup.mergeOperation.survivorMutableContact.nickname == "Ali"
    )

    let panasonicPhoneticRepSurvivor = makeOrgWinningTestCard(
      contactType: .organization,
      organizationName: "パナソニック",
      phoneticGivenName: "ジロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "パナソニック",
      phones: richerJPPhones,
      hasPhoto: true
    )
    let sonySalesNickOrg = makeOrgWinningTestCard(
      contactType: .organization,
      nickname: "ソニー営業",
      organizationName: "ソニー株式会社",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let orgToOrgGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [panasonicPhoneticRepSurvivor, sonySalesNickOrg],
        defaultRegionCode: "JP"
      ).first
    )
    var winSonySalesOverPanasonic = DuplicateMergeCustomization()
    winSonySalesOverPanasonic.preferredNameSourceID = sonySalesNickOrg.identifier
    let wonSonySalesGroup = ContactMerger.rebuildDuplicateGroup(
      orgToOrgGroup,
      with: winSonySalesOverPanasonic,
      defaultRegionCode: "JP"
    )
    let mergedOrgToOrg = wonSonySalesGroup.mergeOperation.survivorMutableContact
    #expect(mergedOrgToOrg.contactType == .organization)
    #expect(mergedOrgToOrg.organizationName == "ソニー株式会社")
    #expect(mergedOrgToOrg.phoneticOrganizationName == "ソニー")
    #expect(mergedOrgToOrg.nickname == "ソニー営業")
    #expect(mergedOrgToOrg.phoneticFamilyName == "ヤマダ")
    #expect(mergedOrgToOrg.phoneticGivenName.isEmpty)
  }

  @Test
  func structuredPersonAndNicknameWinningNameOverridesRestoreSuppressedOrganizationMetadata()
    throws
  {
    let richerPhones = ["+81 3-1234-5678", "+81 90-1111-2222"]
    let sharedPhone = ["+81 3-1234-5678"]

    func makeCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [String] = sharedPhone,
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones.map { raw in
        return CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: raw)
        )
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    let prevFamilySurvivor = makeCard(
      previousFamilyName: "Smith",
      phones: richerPhones,
      hasPhoto: true
    )
    let phoneticPersonSurvivor = makeCard(
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: richerPhones,
      hasPhoto: true
    )
    let phoneticOrgPersonTypedSurvivor = makeCard(
      contactType: .person,
      phoneticOrganizationName: "パナソニック",
      phones: richerPhones,
      hasPhoto: true
    )

    let suppressingSurvivors = [
      prevFamilySurvivor,
      phoneticPersonSurvivor,
      phoneticOrgPersonTypedSurvivor,
    ]

    let structuredWithOwnOrg = makeCard(
      givenName: "Alice",
      familyName: "Jones",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let structuredWithoutOrg = makeCard(
      givenName: "Alice",
      familyName: "Jones"
    )
    let nicknameWithOwnOrg = makeCard(
      nickname: "Bobby",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let nicknameWithoutOrg = makeCard(
      nickname: "Bobby"
    )
    let siblingOrgDonor = makeCard(
      contactType: .organization,
      organizationName: "Sibling Dynamics",
      phoneticOrganizationName: "シブリング"
    )

    for survivor in suppressingSurvivors {
      // 1. 2-card group where structured-person Winning Name carries its own organizationName and
      // phoneticOrganizationName.
      let twoCardStructuredGroup = ContactMerger.makeDuplicateGroup(
        from: [survivor, structuredWithOwnOrg],
        reason: "Shared phone, verify identity",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      #expect(
        twoCardStructuredGroup.mergeOperation.survivorMutableContact.organizationName.isEmpty
      )

      var winStructuredOwnOrg = DuplicateMergeCustomization()
      winStructuredOwnOrg.preferredNameSourceID = structuredWithOwnOrg.identifier
      let wonTwoCardStructured = ContactMerger.rebuildDuplicateGroup(
        twoCardStructuredGroup,
        with: winStructuredOwnOrg,
        defaultRegionCode: "JP"
      )
      let mergedTwoCardStructured = wonTwoCardStructured.mergeOperation.survivorMutableContact
      #expect(mergedTwoCardStructured.contactType == .person)
      #expect(mergedTwoCardStructured.givenName == "Alice")
      #expect(mergedTwoCardStructured.familyName == "Jones")
      #expect(mergedTwoCardStructured.organizationName == "Acme Corp")
      #expect(mergedTwoCardStructured.phoneticOrganizationName == "アクメ")
      #expect(wonTwoCardStructured.mergedPreview.displayName == "Alice Jones")
      #expect(wonTwoCardStructured.mergedPreview.organizationSummary == "Acme Corp")

      // 2. 3-card group where structured-person Winning Name has empty organizationName and
      // backfills organizationName + phoneticOrganizationName from sibling group donor, while
      // prioritizing sourceOrg when nameSource itself carries organizationName in a 3-card group.
      let threeCardStructuredBackfillGroup = ContactMerger.makeDuplicateGroup(
        from: [survivor, structuredWithoutOrg, siblingOrgDonor],
        reason: "Shared phone, verify identity",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      #expect(
        threeCardStructuredBackfillGroup.mergeOperation.survivorMutableContact.organizationName
          .isEmpty
      )

      var winStructuredBackfill = DuplicateMergeCustomization()
      winStructuredBackfill.preferredNameSourceID = structuredWithoutOrg.identifier
      let wonThreeCardStructured = ContactMerger.rebuildDuplicateGroup(
        threeCardStructuredBackfillGroup,
        with: winStructuredBackfill,
        defaultRegionCode: "JP"
      )
      let mergedThreeCardStructured = wonThreeCardStructured.mergeOperation.survivorMutableContact
      #expect(mergedThreeCardStructured.contactType == .person)
      #expect(mergedThreeCardStructured.givenName == "Alice")
      #expect(mergedThreeCardStructured.familyName == "Jones")
      #expect(mergedThreeCardStructured.organizationName == "Sibling Dynamics")
      #expect(mergedThreeCardStructured.phoneticOrganizationName == "シブリング")
      #expect(wonThreeCardStructured.mergedPreview.displayName == "Alice Jones")

      let threeCardStructuredPriorityGroup = ContactMerger.makeDuplicateGroup(
        from: [survivor, siblingOrgDonor, structuredWithOwnOrg],
        reason: "Shared phone, verify identity",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      let wonThreeCardStructuredPriority = ContactMerger.rebuildDuplicateGroup(
        threeCardStructuredPriorityGroup,
        with: winStructuredOwnOrg,
        defaultRegionCode: "JP"
      )
      let mergedStructuredPriority =
        wonThreeCardStructuredPriority.mergeOperation.survivorMutableContact
      #expect(mergedStructuredPriority.organizationName == "Acme Corp")
      #expect(mergedStructuredPriority.phoneticOrganizationName == "アクメ")

      // 3. 2-card and 3-card groups where nickname .person Winning Name either prioritizes its
      // own sourceOrg or backfills organizationName + phoneticOrganizationName from group donors.
      let twoCardNicknameGroup = ContactMerger.makeDuplicateGroup(
        from: [survivor, nicknameWithOwnOrg],
        reason: "Shared phone, verify identity",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      #expect(twoCardNicknameGroup.mergeOperation.survivorMutableContact.organizationName.isEmpty)

      var winNicknameOwnOrg = DuplicateMergeCustomization()
      winNicknameOwnOrg.preferredNameSourceID = nicknameWithOwnOrg.identifier
      let wonTwoCardNickname = ContactMerger.rebuildDuplicateGroup(
        twoCardNicknameGroup,
        with: winNicknameOwnOrg,
        defaultRegionCode: "JP"
      )
      let mergedTwoCardNickname = wonTwoCardNickname.mergeOperation.survivorMutableContact
      #expect(mergedTwoCardNickname.contactType == .person)
      #expect(mergedTwoCardNickname.nickname == "Bobby")
      #expect(mergedTwoCardNickname.organizationName == "Acme Corp")
      #expect(mergedTwoCardNickname.phoneticOrganizationName == "アクメ")
      #expect(wonTwoCardNickname.mergedPreview.displayName == "Bobby")

      let threeCardNicknameBackfillGroup = ContactMerger.makeDuplicateGroup(
        from: [survivor, nicknameWithoutOrg, siblingOrgDonor],
        reason: "Shared phone, verify identity",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      #expect(
        threeCardNicknameBackfillGroup.mergeOperation.survivorMutableContact.organizationName
          .isEmpty
      )

      var winNicknameBackfill = DuplicateMergeCustomization()
      winNicknameBackfill.preferredNameSourceID = nicknameWithoutOrg.identifier
      let wonThreeCardNickname = ContactMerger.rebuildDuplicateGroup(
        threeCardNicknameBackfillGroup,
        with: winNicknameBackfill,
        defaultRegionCode: "JP"
      )
      let mergedThreeCardNickname = wonThreeCardNickname.mergeOperation.survivorMutableContact
      #expect(mergedThreeCardNickname.contactType == .person)
      #expect(mergedThreeCardNickname.nickname == "Bobby")
      #expect(mergedThreeCardNickname.organizationName == "Sibling Dynamics")
      #expect(mergedThreeCardNickname.phoneticOrganizationName == "シブリング")
      #expect(wonThreeCardNickname.mergedPreview.displayName == "Bobby")

      let threeCardNicknamePriorityGroup = ContactMerger.makeDuplicateGroup(
        from: [survivor, siblingOrgDonor, nicknameWithOwnOrg],
        reason: "Shared phone, verify identity",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      let wonThreeCardNicknamePriority = ContactMerger.rebuildDuplicateGroup(
        threeCardNicknamePriorityGroup,
        with: winNicknameOwnOrg,
        defaultRegionCode: "JP"
      )
      let mergedNicknamePriority =
        wonThreeCardNicknamePriority.mergeOperation.survivorMutableContact
      #expect(mergedNicknamePriority.organizationName == "Acme Corp")
      #expect(mergedNicknamePriority.phoneticOrganizationName == "アクメ")
    }
  }

  @Test
  func contactMergerPreservesPersonOwnedPhoneticOrganizationNameWhileClearingOrphanOrgReadings()
    throws
  {
    let richerPhones = ["+81 3-1234-5678", "+81 90-1111-2222"]
    let sharedPhone = ["+81 3-1234-5678"]

    func makeCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      familyName: String = "",
      previousFamilyName: String = "",
      nickname: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [String] = sharedPhone,
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.familyName = familyName
      mutable.previousFamilyName = previousFamilyName
      mutable.nickname = nickname
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones.map { raw in
        return CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: raw)
        )
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Exact-duplicate .person cards with empty organizationName and populated
    // phoneticOrganizationName preserve phoneticOrganizationName on pre-checked .high merges.
    let taroSonyA = makeCard(
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let taroSonyB = makeCard(
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phoneticOrganizationName: "ソニー"
    )
    let exactTaroGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroSonyA, taroSonyB],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(exactTaroGroup.confidence == .high)
    #expect(exactTaroGroup.isChecked)
    let mergedExactTaro = exactTaroGroup.mergeOperation.survivorMutableContact
    #expect(mergedExactTaro.contactType == .person)
    #expect(mergedExactTaro.organizationName.isEmpty)
    #expect(mergedExactTaro.phoneticOrganizationName == "ソニー")

    // 2. Compatible .person donor backfill and nameless merges across both survivorship orders
    // and Make Primary preserve phoneticOrganizationName when organizationName is empty.
    let taroWithoutPhoneticOrgSurvivor = makeCard(
      givenName: "太郎",
      familyName: "山田",
      phoneticGivenName: "タロウ",
      phoneticFamilyName: "ヤマダ",
      phones: richerPhones,
      hasPhoto: true
    )
    let compatibleBackfillGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroWithoutPhoneticOrgSurvivor, taroSonyB],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(compatibleBackfillGroup.confidence == .high)
    #expect(
      compatibleBackfillGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "ソニー"
    )

    let namelessPhotoSurvivor = makeCard(
      phones: richerPhones,
      hasPhoto: true
    )
    let namelessPlain = makeCard()

    let namelessSurvivorTaroGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [namelessPhotoSurvivor, taroSonyA],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(namelessSurvivorTaroGroup.confidence == .high)
    #expect(
      namelessSurvivorTaroGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "ソニー"
    )

    let taroSurvivorNamelessGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [taroSonyA, namelessPlain],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(
      taroSurvivorNamelessGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "ソニー"
    )
    var makeNamelessPrimary = DuplicateMergeCustomization()
    makeNamelessPrimary.preferredSurvivorID = namelessPlain.identifier
    let madeNamelessPrimaryTaro = ContactMerger.rebuildDuplicateGroup(
      taroSurvivorNamelessGroup,
      with: makeNamelessPrimary,
      defaultRegionCode: "JP"
    )
    #expect(
      madeNamelessPrimaryTaro.mergeOperation.survivorMutableContact.phoneticOrganizationName
        == "ソニー"
    )

    // 3. previousFamilyName-only .person card that itself owns phoneticOrganizationName preserves
    // it across survivorship, Make Primary, and Winning Name.
    let satoPrevSony = makeCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー"
    )
    let satoPrevSonyRich = makeCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー",
      phones: richerPhones,
      hasPhoto: true
    )
    let suzukiPanasonicRich = makeCard(
      givenName: "一郎",
      familyName: "鈴木",
      phoneticGivenName: "イチロウ",
      phoneticFamilyName: "スズキ",
      phoneticOrganizationName: "パナソニック",
      phones: richerPhones,
      hasPhoto: true
    )

    let satoPrevSurvivorGroup = ContactMerger.makeDuplicateGroup(
      from: [satoPrevSonyRich, namelessPlain],
      reason: "Shared phone",
      confidence: .high,
      defaultRegionCode: "JP"
    )
    #expect(
      satoPrevSurvivorGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー"
    )

    let suzukiVsSatoPrevGroup = ContactMerger.makeDuplicateGroup(
      from: [suzukiPanasonicRich, satoPrevSony],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var makeSatoPrevPrimary = DuplicateMergeCustomization()
    makeSatoPrevPrimary.preferredSurvivorID = satoPrevSony.identifier
    let madeSatoPrevPrimary = ContactMerger.rebuildDuplicateGroup(
      suzukiVsSatoPrevGroup,
      with: makeSatoPrevPrimary,
      defaultRegionCode: "JP"
    )
    #expect(
      madeSatoPrevPrimary.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー"
    )

    var winSatoPrevName = DuplicateMergeCustomization()
    winSatoPrevName.preferredNameSourceID = satoPrevSony.identifier
    let wonSatoPrevName = ContactMerger.rebuildDuplicateGroup(
      suzukiVsSatoPrevGroup,
      with: winSatoPrevName,
      defaultRegionCode: "JP"
    )
    #expect(wonSatoPrevName.mergeOperation.survivorMutableContact.contactType == .person)
    #expect(wonSatoPrevName.mergeOperation.survivorMutableContact.previousFamilyName == "佐藤")
    #expect(
      wonSatoPrevName.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー"
    )

    // 4. Orphan pure phonetic-only organization cards ("ソニー") and incompatible organization or
    // conflicting person cards still clear phoneticOrganizationName when absorbed or overridden.
    let purePhoneticOrgPersonTyped = makeCard(
      contactType: .person,
      phoneticOrganizationName: "ソニー",
      phones: richerPhones,
      hasPhoto: true
    )
    let purePhoneticOrgTyped = makeCard(
      contactType: .organization,
      phoneticOrganizationName: "ソニー",
      phones: richerPhones,
      hasPhoto: true
    )
    let hanakoPlain = makeCard(
      givenName: "花子",
      familyName: "佐藤"
    )
    let hanakoRich = makeCard(
      givenName: "花子",
      familyName: "佐藤",
      phones: richerPhones,
      hasPhoto: true
    )
    for pureSony in [purePhoneticOrgPersonTyped, purePhoneticOrgTyped] {
      let sonySurvivorGroup = ContactMerger.makeDuplicateGroup(
        from: [pureSony, hanakoPlain],
        reason: "Shared phone, business & person",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      var winHanako = DuplicateMergeCustomization()
      winHanako.preferredNameSourceID = hanakoPlain.identifier
      let wonHanako = ContactMerger.rebuildDuplicateGroup(
        sonySurvivorGroup,
        with: winHanako,
        defaultRegionCode: "JP"
      )
      #expect(wonHanako.mergeOperation.survivorMutableContact.phoneticOrganizationName.isEmpty)

      let hanakoSurvivorGroup = ContactMerger.makeDuplicateGroup(
        from: [hanakoRich, pureSony],
        reason: "Shared phone, business & person",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      #expect(
        hanakoSurvivorGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName.isEmpty
      )
    }

    let smithPrevPlainRich = makeCard(
      previousFamilyName: "Smith",
      phones: richerPhones,
      hasPhoto: true
    )
    let acmeOrgDonor = makeCard(
      contactType: .organization,
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    let aliceSmithAcmeDonor = makeCard(
      givenName: "Alice",
      familyName: "Smith",
      organizationName: "Acme Corp",
      phoneticOrganizationName: "アクメ"
    )
    for incompatibleDonor in [acmeOrgDonor, purePhoneticOrgPersonTyped, purePhoneticOrgTyped] {
      let smithGroup = ContactMerger.makeDuplicateGroup(
        from: [smithPrevPlainRich, incompatibleDonor],
        reason: "Shared phone, business & person",
        confidence: .needsReview,
        defaultRegionCode: "JP"
      )
      #expect(smithGroup.mergeOperation.survivorMutableContact.organizationName.isEmpty)
      #expect(smithGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName.isEmpty)
    }

    let smithVsAliceAcmeGroup = ContactMerger.makeDuplicateGroup(
      from: [smithPrevPlainRich, aliceSmithAcmeDonor],
      reason: "Shared phone, verify same person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSmithPrevOnly = DuplicateMergeCustomization()
    winSmithPrevOnly.preferredNameSourceID = smithPrevPlainRich.identifier
    let wonSmithPrevOnly = ContactMerger.rebuildDuplicateGroup(
      smithVsAliceAcmeGroup,
      with: winSmithPrevOnly,
      defaultRegionCode: "JP"
    )
    #expect(wonSmithPrevOnly.mergeOperation.survivorMutableContact.organizationName.isEmpty)
    #expect(wonSmithPrevOnly.mergeOperation.survivorMutableContact.phoneticOrganizationName.isEmpty)

    let suzukiVsPlainHanakoGroup = ContactMerger.makeDuplicateGroup(
      from: [suzukiPanasonicRich, hanakoPlain],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winPlainHanako = DuplicateMergeCustomization()
    winPlainHanako.preferredNameSourceID = hanakoPlain.identifier
    let wonPlainHanako = ContactMerger.rebuildDuplicateGroup(
      suzukiVsPlainHanakoGroup,
      with: winPlainHanako,
      defaultRegionCode: "JP"
    )
    #expect(wonPlainHanako.mergeOperation.survivorMutableContact.phoneticOrganizationName.isEmpty)
  }

  @Test
  func duplicateDetectorBucketsAndMatchesPreviousFamilyPersonCardsWithSamePhoneticOrganizationName()
    throws
  {
    func makePrevFamilyCard(
      contactType: CNContactType = .person,
      previousFamilyName: String,
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phone: String? = nil,
      email: String? = nil
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.previousFamilyName = previousFamilyName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      if let phone {
        mutable.phoneNumbers = [
          CNLabeledValue(
            label: CNLabelPhoneNumberMobile,
            value: CNPhoneNumber(stringValue: phone)
          )
        ]
      }

      if let email {
        mutable.emailAddresses = [
          CNLabeledValue(label: CNLabelWork, value: email as NSString)
        ]
      }

      return mutable.copy() as! CNContact
    }

    // 1. Byte-for-byte identical (and Kana-variant matching) .person cards carrying
    // previousFamilyName + phoneticOrganizationName (empty organizationName) classify as .high
    // when sharing a phone or email, and surface in .needsReview ("Same name — verify same
    // person") via the prevfamily: bucket when sharing no contact points.
    let satoSharedA = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー",
      phone: "+81 3-1234-5678"
    )
    let satoSharedB = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー",
      phone: "+81 3-1234-5678"
    )
    let highGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoSharedA, satoSharedB],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(highGroup.confidence == .high)
    #expect(highGroup.isChecked)
    #expect(highGroup.mergeOperation.survivorMutableContact.previousFamilyName == "佐藤")
    #expect(highGroup.mergeOperation.survivorMutableContact.phoneticFamilyName == "サトウ")
    #expect(highGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName == "ソニー")

    let satoHiraganaOrg = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "そにー",
      phone: "+81 3-1234-5678"
    )
    let kanaVariantHighGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoSharedA, satoHiraganaOrg],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(kanaVariantHighGroup.confidence == .high)
    #expect(kanaVariantHighGroup.isChecked)
    #expect(
      ["ソニー", "そにー"].contains(
        kanaVariantHighGroup.mergeOperation.survivorMutableContact.phoneticOrganizationName
      )
    )

    let satoNoFuriganaSharedA = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticOrganizationName: "ソニー",
      email: "sato@example.jp"
    )
    let satoNoFuriganaSharedB = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticOrganizationName: "ソニー",
      email: "sato@example.jp"
    )
    let highEmailGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoNoFuriganaSharedA, satoNoFuriganaSharedB],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(highEmailGroup.confidence == .high)
    #expect(highEmailGroup.isChecked)

    let satoNameOnlyA = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー",
      phone: "+81 90-1111-2222"
    )
    let satoNameOnlyB = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "ソニー",
      phone: "+81 90-3333-4444"
    )
    let nameOnlyGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoNameOnlyA, satoNameOnlyB],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(nameOnlyGroup.confidence == .needsReview)
    #expect(!nameOnlyGroup.isChecked)
    #expect(nameOnlyGroup.reason == "Same name — verify same person")

    // 2. Mismatched phoneticOrganizationName (one empty and one non-empty, or two distinct
    // non-empty phonetic org strings) never auto-merges or matches by name alone.
    let satoEmptyPhoneticOrgShared = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phone: "+81 3-1234-5678"
    )
    let satoPanasonicShared = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "パナソニック",
      phone: "+81 3-1234-5678"
    )
    let oneEmptySharedGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoSharedA, satoEmptyPhoneticOrgShared],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(oneEmptySharedGroup.confidence == .needsReview)
    #expect(!oneEmptySharedGroup.isChecked)

    let differentPhoneticOrgSharedGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoSharedA, satoPanasonicShared],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(differentPhoneticOrgSharedGroup.confidence == .needsReview)
    #expect(!differentPhoneticOrgSharedGroup.isChecked)

    let satoEmptyPhoneticOrgNameOnly = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phone: "+81 90-5555-6666"
    )
    let satoPanasonicNameOnly = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      phoneticFamilyName: "サトウ",
      phoneticOrganizationName: "パナソニック",
      phone: "+81 90-7777-8888"
    )
    #expect(
      DuplicateDetector.detectGroups(
        from: [satoNameOnlyA, satoEmptyPhoneticOrgNameOnly],
        defaultRegionCode: "JP"
      ).isEmpty
    )
    #expect(
      DuplicateDetector.detectGroups(
        from: [satoNameOnlyA, satoPanasonicNameOnly],
        defaultRegionCode: "JP"
      ).isEmpty
    )

    let satoEmptyNoPersonPhoneticShared = makePrevFamilyCard(
      previousFamilyName: "佐藤",
      email: "sato@example.jp"
    )
    let orgVsPersonGroup = try #require(
      DuplicateDetector.detectGroups(
        from: [satoNoFuriganaSharedA, satoEmptyNoPersonPhoneticShared],
        defaultRegionCode: "JP"
      ).first
    )
    #expect(orgVsPersonGroup.confidence == .needsReview)
    #expect(!orgVsPersonGroup.isChecked)
  }

  @Test
  func organizationWinningNameDoesNotRegraftSubsumedMiddleNameFuriganaOntoRetainedPersonIdentity()
    throws
  {
    let richerPhones = ["+1 415-555-0144", "+1 415-555-0199"]
    let sharedPhone = ["+1 415-555-0144"]

    func makeCard(
      contactType: CNContactType = .person,
      givenName: String = "",
      middleName: String = "",
      familyName: String = "",
      organizationName: String = "",
      phoneticGivenName: String = "",
      phoneticMiddleName: String = "",
      phoneticFamilyName: String = "",
      phoneticOrganizationName: String = "",
      phones: [String] = sharedPhone,
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = contactType
      mutable.givenName = givenName
      mutable.middleName = middleName
      mutable.familyName = familyName
      mutable.organizationName = organizationName
      mutable.phoneticGivenName = phoneticGivenName
      mutable.phoneticMiddleName = phoneticMiddleName
      mutable.phoneticFamilyName = phoneticFamilyName
      mutable.phoneticOrganizationName = phoneticOrganizationName
      mutable.phoneNumbers = phones.map { raw in
        return CNLabeledValue(
          label: CNLabelPhoneNumberMobile,
          value: CNPhoneNumber(stringValue: raw)
        )
      }
      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Subsumed middleName ("Luc" -> compound givenName "Jean-Luc") keeps phoneticMiddleName
    // ("リュック") cleared even after selecting an .organization Winning Name ("Starfleet") that
    // carries empty middleName + phoneticMiddleName = "リュック".
    let jInitialLucPicardSurvivor = makeCard(
      givenName: "J.",
      middleName: "Luc",
      familyName: "Picard",
      phoneticMiddleName: "リュック",
      phones: richerPhones,
      hasPhoto: true
    )
    let jeanLucPicardDonor = makeCard(
      givenName: "Jean-Luc",
      familyName: "Picard",
      phoneticGivenName: "ジャン＝リュック",
      phoneticFamilyName: "ピカード"
    )
    let starfleetOrgWithMiddleFurigana = makeCard(
      contactType: .organization,
      givenName: "Jean-Luc",
      familyName: "Picard",
      organizationName: "Starfleet",
      phoneticMiddleName: "リュック",
      phoneticOrganizationName: "スターフリート"
    )

    let picardGroup = ContactMerger.makeDuplicateGroup(
      from: [jInitialLucPicardSurvivor, jeanLucPicardDonor, starfleetOrgWithMiddleFurigana],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "US"
    )
    let autoMergedPicard = picardGroup.mergeOperation.survivorMutableContact
    #expect(autoMergedPicard.givenName == "Jean-Luc")
    #expect(autoMergedPicard.middleName.isEmpty)
    #expect(autoMergedPicard.phoneticMiddleName.isEmpty)

    var winStarfleet = DuplicateMergeCustomization()
    winStarfleet.preferredNameSourceID = starfleetOrgWithMiddleFurigana.identifier
    let wonStarfleetGroup = ContactMerger.rebuildDuplicateGroup(
      picardGroup,
      with: winStarfleet,
      defaultRegionCode: "US"
    )
    let mergedWonStarfleet = wonStarfleetGroup.mergeOperation.survivorMutableContact
    #expect(mergedWonStarfleet.contactType == .organization)
    #expect(mergedWonStarfleet.organizationName == "Starfleet")
    #expect(mergedWonStarfleet.phoneticOrganizationName == "スターフリート")
    #expect(mergedWonStarfleet.givenName == "Jean-Luc")
    #expect(mergedWonStarfleet.middleName.isEmpty)
    #expect(mergedWonStarfleet.familyName == "Picard")
    #expect(mergedWonStarfleet.phoneticGivenName == "ジャン＝リュック")
    #expect(mergedWonStarfleet.phoneticMiddleName.isEmpty)
    #expect(mergedWonStarfleet.phoneticFamilyName == "ピカード")

    // 2. Symmetrically, when middleName ("Smith") is subsumed into compound familyName
    // ("Smith-Jones"), or when familyName is unfetched so backfillCompatibleEmptyComponentPersonPhonetics
    // enters its donor loop, choosing an .organization Winning Name never re-grafts the subsumed
    // middle-name Furigana reading.
    let sarahMiddleSmithSurvivor = makeCard(
      givenName: "Sarah",
      middleName: "Smith",
      phoneticMiddleName: "スミス",
      phones: richerPhones,
      hasPhoto: true
    )
    let sarahSmithJonesCompoundDonor = makeCard(
      givenName: "Sarah",
      familyName: "Smith-Jones",
      phoneticGivenName: "サラ",
      phoneticFamilyName: "スミス＝ジョーンズ"
    )
    let acmeOrgWithMiddleFurigana = makeCard(
      contactType: .organization,
      givenName: "Sarah",
      familyName: "Smith-Jones",
      organizationName: "Acme Corp",
      phoneticMiddleName: "スミス",
      phoneticOrganizationName: "アクメ"
    )

    let smithJonesGroup = ContactMerger.makeDuplicateGroup(
      from: [
        sarahMiddleSmithSurvivor,
        sarahSmithJonesCompoundDonor,
        acmeOrgWithMiddleFurigana,
      ],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "US"
    )
    var winAcme = DuplicateMergeCustomization()
    winAcme.preferredNameSourceID = acmeOrgWithMiddleFurigana.identifier
    let wonAcmeGroup = ContactMerger.rebuildDuplicateGroup(
      smithJonesGroup,
      with: winAcme,
      defaultRegionCode: "US"
    )
    let mergedWonAcme = wonAcmeGroup.mergeOperation.survivorMutableContact
    #expect(mergedWonAcme.contactType == .organization)
    #expect(mergedWonAcme.organizationName == "Acme Corp")
    #expect(mergedWonAcme.givenName == "Sarah")
    #expect(mergedWonAcme.familyName == "Smith-Jones")
    #expect(mergedWonAcme.middleName.isEmpty)
    #expect(mergedWonAcme.phoneticGivenName == "サラ")
    #expect(mergedWonAcme.phoneticMiddleName.isEmpty)
    #expect(mergedWonAcme.phoneticFamilyName == "スミス＝ジョーンズ")

    let recorder = PartialKeyViolationRecorder()
    let survivorKeys: Set<String> = [
      CNContactTypeKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactOrganizationNameKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactPhoneNumbersKey,
      CNContactImageDataAvailableKey,
      CNContactThumbnailImageDataKey,
    ]
    let partialPhone = CNLabeledValue(
      label: CNLabelPhoneNumberMobile,
      value: CNPhoneNumber(stringValue: "+1 415-555-0144")
    )
    let partialExtraPhone = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "+1 415-555-0199")
    )
    let partialJLucSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "partial-j-luc-survivor",
      availableKeys: survivorKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "J.",
        middleName: "Luc",
        familyName: "Picard",
        phoneticMiddleName: "リュック",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [partialPhone, partialExtraPhone]
      ),
      recorder: recorder
    )
    let partialJeanLucDonor = PartialKeySpyMutableContact(
      customIdentifier: "partial-jean-luc-donor",
      availableKeys: survivorKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Jean-Luc",
        familyName: "Picard",
        phoneticGivenName: "ジャン＝リュック",
        phoneNumbers: [partialPhone]
      ),
      recorder: recorder
    )
    let partialStarfleetOrg = PartialKeySpyMutableContact(
      customIdentifier: "partial-starfleet-org",
      availableKeys: survivorKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        givenName: "Jean-Luc",
        familyName: "Picard",
        organizationName: "Starfleet",
        phoneticMiddleName: "リュック",
        phoneticFamilyName: "ピカード",
        phoneticOrganizationName: "スターフリート",
        phoneNumbers: [partialPhone]
      ),
      recorder: recorder
    )
    let partialSubsumedGroup = ContactMerger.makeDuplicateGroup(
      from: [partialJLucSurvivor, partialJeanLucDonor, partialStarfleetOrg],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "US"
    )
    var winPartialStarfleet = DuplicateMergeCustomization()
    winPartialStarfleet.preferredNameSourceID = partialStarfleetOrg.identifier
    let wonPartialStarfleet = ContactMerger.rebuildDuplicateGroup(
      partialSubsumedGroup,
      with: winPartialStarfleet,
      defaultRegionCode: "US"
    )
    let mergedPartialStarfleet = wonPartialStarfleet.mergeOperation.survivorMutableContact
    #expect(mergedPartialStarfleet.givenName == "Jean-Luc")
    #expect(mergedPartialStarfleet.middleName.isEmpty)
    #expect(mergedPartialStarfleet.familyName == "Picard")
    #expect(mergedPartialStarfleet.phoneticMiddleName.isEmpty)
    #expect(recorder.violations.isEmpty)

    // 3. Replacing the retained person identity via a structured-person Winning Name resets
    // didSubsumeMiddleName so empty-middle Furigana backfill works normally for the new person.
    let crusherPlain = makeCard(
      givenName: "Beverly",
      familyName: "Crusher"
    )
    let crusherEmptyMiddleFuriganaDonor = makeCard(
      givenName: "Beverly",
      familyName: "Crusher",
      phoneticMiddleName: "ハワード"
    )
    let picardPlusCrusherGroup = ContactMerger.makeDuplicateGroup(
      from: [
        jInitialLucPicardSurvivor,
        jeanLucPicardDonor,
        crusherPlain,
        crusherEmptyMiddleFuriganaDonor,
      ],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "US"
    )
    var winCrusher = DuplicateMergeCustomization()
    winCrusher.preferredNameSourceID = crusherPlain.identifier
    let wonCrusherGroup = ContactMerger.rebuildDuplicateGroup(
      picardPlusCrusherGroup,
      with: winCrusher,
      defaultRegionCode: "US"
    )
    let mergedWonCrusher = wonCrusherGroup.mergeOperation.survivorMutableContact
    #expect(mergedWonCrusher.givenName == "Beverly")
    #expect(mergedWonCrusher.familyName == "Crusher")
    #expect(mergedWonCrusher.middleName.isEmpty)
    #expect(mergedWonCrusher.phoneticMiddleName == "ハワード")
  }

  @Test
  func partialKeySurvivorsMissingWinningIdentityKeyPreserveFetchedNamesWithoutFallthroughOrWiping()
    throws
  {
    let recorder = PartialKeyViolationRecorder()
    let primaryPhone = CNLabeledValue(
      label: CNLabelPhoneNumberMobile,
      value: CNPhoneNumber(stringValue: "+81 3-1234-5678")
    )
    let extraPhone = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "+81 90-1111-2222")
    )
    let fullKeys: Set<String> = [
      CNContactTypeKey,
      CNContactNamePrefixKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactPreviousFamilyNameKey,
      CNContactNameSuffixKey,
      CNContactNicknameKey,
      CNContactOrganizationNameKey,
      CNContactDepartmentNameKey,
      CNContactJobTitleKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactPhoneNumbersKey,
      CNContactEmailAddressesKey,
      CNContactImageDataAvailableKey,
      CNContactThumbnailImageDataKey,
    ]

    // 1. Organization Winning Name when survivor lacks CNContactOrganizationNameKey: neither flips
    // contactType nor wipes structured-person or phonetic-only person survivor fields.
    let noOrgKeys = fullKeys.subtracting([CNContactOrganizationNameKey])
    let aliceNoOrgKeySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "alice-no-org-key",
      availableKeys: noOrgKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Alice",
        familyName: "Smith",
        phoneticGivenName: "アリス",
        phoneticFamilyName: "スミス",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let phoneticOnlyNoOrgKeySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "phonetic-only-no-org-key",
      availableKeys: noOrgKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        phoneticGivenName: "タロウ",
        phoneticFamilyName: "ヤマダ",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let acmeOrgWinner = PartialKeySpyMutableContact(
      customIdentifier: "acme-org-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        givenName: "Bob",
        familyName: "Builder",
        nickname: "Bobby",
        organizationName: "Acme Corp",
        phoneticOrganizationName: "アクメ",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )

    var winOrg = DuplicateMergeCustomization()
    winOrg.preferredNameSourceID = acmeOrgWinner.identifier

    let aliceVsOrgGroup = ContactMerger.makeDuplicateGroup(
      from: [aliceNoOrgKeySurvivor, acmeOrgWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let wonAliceVsOrg = ContactMerger.rebuildDuplicateGroup(
      aliceVsOrgGroup,
      with: winOrg,
      defaultRegionCode: "JP"
    )
    let mergedAliceVsOrg = wonAliceVsOrg.mergeOperation.survivorMutableContact
    #expect(mergedAliceVsOrg.contactType == .person)
    #expect(mergedAliceVsOrg.givenName == "Alice")
    #expect(mergedAliceVsOrg.familyName == "Smith")
    #expect(mergedAliceVsOrg.nickname.isEmpty)
    #expect(mergedAliceVsOrg.phoneticGivenName == "アリス")
    #expect(mergedAliceVsOrg.phoneticFamilyName == "スミス")

    let phoneticVsOrgGroup = ContactMerger.makeDuplicateGroup(
      from: [phoneticOnlyNoOrgKeySurvivor, acmeOrgWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let wonPhoneticVsOrg = ContactMerger.rebuildDuplicateGroup(
      phoneticVsOrgGroup,
      with: winOrg,
      defaultRegionCode: "JP"
    )
    let mergedPhoneticVsOrg = wonPhoneticVsOrg.mergeOperation.survivorMutableContact
    #expect(mergedPhoneticVsOrg.contactType == .person)
    #expect(mergedPhoneticVsOrg.givenName.isEmpty)
    #expect(mergedPhoneticVsOrg.familyName.isEmpty)
    #expect(mergedPhoneticVsOrg.phoneticGivenName == "タロウ")
    #expect(mergedPhoneticVsOrg.phoneticFamilyName == "ヤマダ")

    // 2. Structured-person Winning Name ("Alice" given-only) when survivor lacks
    // CNContactGivenNameKey preserves survivor's fetched familyName/organizationName/Furigana.
    let noGivenKeys = fullKeys.subtracting([CNContactGivenNameKey])
    let smithNoGivenKeySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "smith-no-given-key",
      availableKeys: noGivenKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        familyName: "Smith",
        organizationName: "Smith Co",
        phoneticFamilyName: "スミス",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let aliceGivenOnlyWinner = PartialKeySpyMutableContact(
      customIdentifier: "alice-given-only-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Alice",
        previousFamilyName: "Jones",
        nickname: "Ali",
        phoneticGivenName: "アリス",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let smithVsAliceGivenGroup = ContactMerger.makeDuplicateGroup(
      from: [smithNoGivenKeySurvivor, aliceGivenOnlyWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winAliceGiven = DuplicateMergeCustomization()
    winAliceGiven.preferredNameSourceID = aliceGivenOnlyWinner.identifier
    let wonSmithVsAliceGiven = ContactMerger.rebuildDuplicateGroup(
      smithVsAliceGivenGroup,
      with: winAliceGiven,
      defaultRegionCode: "JP"
    )
    let mergedSmithVsAliceGiven = wonSmithVsAliceGiven.mergeOperation.survivorMutableContact
    #expect(mergedSmithVsAliceGiven.familyName == "Smith")
    #expect(mergedSmithVsAliceGiven.organizationName == "Smith Co")
    #expect(mergedSmithVsAliceGiven.previousFamilyName.isEmpty)
    #expect(mergedSmithVsAliceGiven.nickname.isEmpty)
    #expect(mergedSmithVsAliceGiven.phoneticFamilyName == "スミス")
    #expect(mergedSmithVsAliceGiven.phoneticGivenName.isEmpty)

    // 3. Nickname + phonetic Winning Name ("Bobby" + "ボビー") when survivor lacks
    // CNContactNicknameKey never falls through into previousFamilyName or phonetic-only branches.
    let noNicknameKeys = fullKeys.subtracting([CNContactNicknameKey])
    let aliceNoNicknameKeySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "alice-no-nickname-key",
      availableKeys: noNicknameKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Alice",
        familyName: "Smith",
        organizationName: "Smith Co",
        phoneticGivenName: "アリス",
        phoneticFamilyName: "スミス",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let bobbyNickAndPhoneticWinner = PartialKeySpyMutableContact(
      customIdentifier: "bobby-nick-phonetic-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        previousFamilyName: "Builder",
        nickname: "Bobby",
        phoneticGivenName: "ボビー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let aliceVsBobbyNickGroup = ContactMerger.makeDuplicateGroup(
      from: [aliceNoNicknameKeySurvivor, bobbyNickAndPhoneticWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winBobbyNick = DuplicateMergeCustomization()
    winBobbyNick.preferredNameSourceID = bobbyNickAndPhoneticWinner.identifier
    let wonAliceVsBobbyNick = ContactMerger.rebuildDuplicateGroup(
      aliceVsBobbyNickGroup,
      with: winBobbyNick,
      defaultRegionCode: "JP"
    )
    let mergedAliceVsBobbyNick = wonAliceVsBobbyNick.mergeOperation.survivorMutableContact
    #expect(mergedAliceVsBobbyNick.givenName == "Alice")
    #expect(mergedAliceVsBobbyNick.familyName == "Smith")
    #expect(mergedAliceVsBobbyNick.organizationName == "Smith Co")
    #expect(mergedAliceVsBobbyNick.previousFamilyName.isEmpty)
    #expect(mergedAliceVsBobbyNick.phoneticGivenName == "アリス")
    #expect(mergedAliceVsBobbyNick.phoneticFamilyName == "スミス")

    // 4. previousFamilyName-only Winning Name ("佐藤" + "サトウ") when survivor lacks
    // CNContactPreviousFamilyNameKey preserves survivor's fetched structured/org/phonetic fields.
    let noPrevFamilyKeys = fullKeys.subtracting([CNContactPreviousFamilyNameKey])
    let hanakoNoPrevFamilyKeySurvivor = PartialKeySpyMutableContact(
      customIdentifier: "hanako-no-prev-family-key",
      availableKeys: noPrevFamilyKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "山田",
        organizationName: "Yamada Co",
        phoneticGivenName: "ハナコ",
        phoneticFamilyName: "ヤマダ",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let satoPrevFamilyWinner = PartialKeySpyMutableContact(
      customIdentifier: "sato-prev-family-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        previousFamilyName: "佐藤",
        phoneticFamilyName: "サトウ",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsSatoPrevGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoPrevFamilyKeySurvivor, satoPrevFamilyWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSatoPrev = DuplicateMergeCustomization()
    winSatoPrev.preferredNameSourceID = satoPrevFamilyWinner.identifier
    let wonHanakoVsSatoPrev = ContactMerger.rebuildDuplicateGroup(
      hanakoVsSatoPrevGroup,
      with: winSatoPrev,
      defaultRegionCode: "JP"
    )
    let mergedHanakoVsSatoPrev = wonHanakoVsSatoPrev.mergeOperation.survivorMutableContact
    #expect(mergedHanakoVsSatoPrev.givenName == "花子")
    #expect(mergedHanakoVsSatoPrev.familyName == "山田")
    #expect(mergedHanakoVsSatoPrev.organizationName == "Yamada Co")
    #expect(mergedHanakoVsSatoPrev.phoneticGivenName == "ハナコ")
    #expect(mergedHanakoVsSatoPrev.phoneticFamilyName == "ヤマダ")

    // 5. Phonetic-person-only Winning Name ("タロウ") when survivor lacks
    // CNContactPhoneticGivenNameKey never calls clearPrimaryStructuredAndOrgIdentityOnMerged().
    let noPhoneticGivenKeys = fullKeys.subtracting([CNContactPhoneticGivenNameKey])
    let hanakoNoPhoneticGivenSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "hanako-no-phonetic-given",
      availableKeys: noPhoneticGivenKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "佐藤",
        organizationName: "Sato Co",
        phoneticFamilyName: "サトウ",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let taroPhoneticOnlyWinner = PartialKeySpyMutableContact(
      customIdentifier: "taro-phonetic-only-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        phoneticGivenName: "タロウ",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsTaroPhoneticGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoPhoneticGivenSurvivor, taroPhoneticOnlyWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winTaroPhonetic = DuplicateMergeCustomization()
    winTaroPhonetic.preferredNameSourceID = taroPhoneticOnlyWinner.identifier
    let wonHanakoVsTaroPhonetic = ContactMerger.rebuildDuplicateGroup(
      hanakoVsTaroPhoneticGroup,
      with: winTaroPhonetic,
      defaultRegionCode: "JP"
    )
    let mergedHanakoVsTaroPhonetic = wonHanakoVsTaroPhonetic.mergeOperation.survivorMutableContact
    #expect(mergedHanakoVsTaroPhonetic.givenName == "花子")
    #expect(mergedHanakoVsTaroPhonetic.familyName == "佐藤")
    #expect(mergedHanakoVsTaroPhonetic.organizationName == "Sato Co")
    #expect(mergedHanakoVsTaroPhonetic.phoneticFamilyName == "サトウ")

    // 6. Phonetic-org-only Winning Name ("ソニー") when survivor lacks
    // CNContactPhoneticOrganizationNameKey never wipes survivor's primary identity or flips type.
    let noPhoneticOrgKeys = fullKeys.subtracting([CNContactPhoneticOrganizationNameKey])
    let hanakoNoPhoneticOrgSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "hanako-no-phonetic-org",
      availableKeys: noPhoneticOrgKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "佐藤",
        organizationName: "Sato Co",
        phoneticFamilyName: "サトウ",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let sonyPhoneticOrgWinner = PartialKeySpyMutableContact(
      customIdentifier: "sony-phonetic-org-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        phoneticFamilyName: "ヤマダ",
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsSonyPhoneticOrgGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoPhoneticOrgSurvivor, sonyPhoneticOrgWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSonyPhoneticOrg = DuplicateMergeCustomization()
    winSonyPhoneticOrg.preferredNameSourceID = sonyPhoneticOrgWinner.identifier
    let wonHanakoVsSonyPhoneticOrg = ContactMerger.rebuildDuplicateGroup(
      hanakoVsSonyPhoneticOrgGroup,
      with: winSonyPhoneticOrg,
      defaultRegionCode: "JP"
    )
    let mergedHanakoVsSonyPhoneticOrg =
      wonHanakoVsSonyPhoneticOrg.mergeOperation.survivorMutableContact
    #expect(mergedHanakoVsSonyPhoneticOrg.contactType == .person)
    #expect(mergedHanakoVsSonyPhoneticOrg.givenName == "花子")
    #expect(mergedHanakoVsSonyPhoneticOrg.familyName == "佐藤")
    #expect(mergedHanakoVsSonyPhoneticOrg.organizationName == "Sato Co")
    #expect(mergedHanakoVsSonyPhoneticOrg.phoneticFamilyName == "サトウ")

    #expect(recorder.violations.isEmpty)
  }

  @Test
  func detectGroupsBucketsMultiWordUnstructuredFamilyNameCardsWithStructuredCounterparts() throws {
    func makeNameOnlyCard(
      givenName: String = "",
      familyName: String = "",
      phone: String? = nil,
      hasPhoto: Bool = false
    ) -> CNContact {
      let mutable = CNMutableContact()
      mutable.contactType = .person
      mutable.givenName = givenName
      mutable.familyName = familyName
      if let phone {
        mutable.phoneNumbers = [
          CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))
        ]
      }

      if hasPhoto {
        mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
      }

      return mutable.copy() as! CNContact
    }

    // 1. Multi-word unstructured familyName ("John Smith") matches structured ("John" + "Smith")
    // as a name-only Needs Review group and restructures onto the photo-bearing survivor.
    let unstructuredFamilyJohn = makeNameOnlyCard(
      familyName: "John Smith",
      phone: "+1 415-555-0101",
      hasPhoto: true
    )
    let structuredJohn = makeNameOnlyCard(
      givenName: "John",
      familyName: "Smith",
      phone: "+1 415-555-0202"
    )
    let johnGroups = DuplicateDetector.detectGroups(
      from: [unstructuredFamilyJohn, structuredJohn],
      defaultRegionCode: "US"
    )
    let johnGroup = try #require(johnGroups.first)
    #expect(johnGroups.count == 1)
    #expect(johnGroup.confidence == .needsReview)
    #expect(!johnGroup.isChecked)
    #expect(johnGroup.reason == "Same name — verify same person")
    #expect(johnGroup.mergeOperation.survivorIdentifier == unstructuredFamilyJohn.identifier)
    #expect(johnGroup.mergeOperation.survivorMutableContact.givenName == "John")
    #expect(johnGroup.mergeOperation.survivorMutableContact.familyName == "Smith")

    // 2. Multi-segment Kana middle-dot unstructured familyName ("タロウ・ヤマダ" and Hiragana
    // "たろう・やまだ") buckets with structured ("タロウ" + "ヤマダ" / "たろう" + "やまだ").
    let unstructuredKatakanaTaro = makeNameOnlyCard(
      familyName: "タロウ・ヤマダ",
      hasPhoto: true
    )
    let structuredKatakanaTaro = makeNameOnlyCard(
      givenName: "タロウ",
      familyName: "ヤマダ"
    )
    let katakanaGroups = DuplicateDetector.detectGroups(
      from: [unstructuredKatakanaTaro, structuredKatakanaTaro],
      defaultRegionCode: "JP"
    )
    let katakanaGroup = try #require(katakanaGroups.first)
    #expect(katakanaGroups.count == 1)
    #expect(katakanaGroup.confidence == .needsReview)
    #expect(!katakanaGroup.isChecked)
    #expect(katakanaGroup.mergeOperation.survivorMutableContact.givenName == "タロウ")
    #expect(katakanaGroup.mergeOperation.survivorMutableContact.familyName == "ヤマダ")

    let unstructuredHiraganaTaro = makeNameOnlyCard(
      familyName: "たろう・やまだ"
    )
    let structuredHiraganaTaro = makeNameOnlyCard(
      givenName: "たろう",
      familyName: "やまだ"
    )
    let hiraganaGroups = DuplicateDetector.detectGroups(
      from: [unstructuredHiraganaTaro, structuredHiraganaTaro],
      defaultRegionCode: "JP"
    )
    #expect(hiraganaGroups.count == 1)
    #expect(hiraganaGroups.first?.confidence == .needsReview)

    // 3. 3-word unstructured familyName ("John Paul Smith") buckets with structured
    // ("John Paul" + "Smith").
    let unstructuredThreeWord = makeNameOnlyCard(familyName: "John Paul Smith")
    let structuredThreeWord = makeNameOnlyCard(givenName: "John Paul", familyName: "Smith")
    let threeWordGroups = DuplicateDetector.detectGroups(
      from: [unstructuredThreeWord, structuredThreeWord],
      defaultRegionCode: "US"
    )
    #expect(threeWordGroups.count == 1)
    #expect(threeWordGroups.first?.confidence == .needsReview)

    // 4. Single-token surname ("family:thomas") stays isolated from single-token given name
    // ("given:thomas"), while matching surname-only cards and compound surname-only cards still
    // detect as Needs Review.
    let givenOnlyThomas = makeNameOnlyCard(givenName: "Thomas")
    let familyOnlyThomasA = makeNameOnlyCard(familyName: "Thomas")
    #expect(
      DuplicateDetector.detectGroups(
        from: [givenOnlyThomas, familyOnlyThomasA],
        defaultRegionCode: "US"
      ).isEmpty
    )

    let familyOnlyThomasB = makeNameOnlyCard(familyName: "Thomas")
    let surnameOnlyGroups = DuplicateDetector.detectGroups(
      from: [givenOnlyThomas, familyOnlyThomasA, familyOnlyThomasB],
      defaultRegionCode: "US"
    )
    #expect(surnameOnlyGroups.count == 1)
    #expect(surnameOnlyGroups.first?.sourceContacts.count == 2)

    let hyphenSurnameA = makeNameOnlyCard(familyName: "Smith-Jones")
    let spacedSurnameB = makeNameOnlyCard(familyName: "Smith Jones")
    #expect(
      DuplicateDetector.detectGroups(
        from: [hyphenSurnameA, spacedSurnameB],
        defaultRegionCode: "US"
      ).count == 1
    )

    // 5. Opposite-role unstructured givenName ("John Smith") vs familyName ("John Smith") and
    // unsplit hyphenated familyName ("Smith-Jones") vs structured ("Smith" + "Jones") remain
    // rejected by compareNames.
    let unstructuredGivenJohn = makeNameOnlyCard(givenName: "John Smith")
    #expect(
      DuplicateDetector.detectGroups(
        from: [unstructuredGivenJohn, unstructuredFamilyJohn],
        defaultRegionCode: "US"
      ).isEmpty
    )

    let structuredSmithJones = makeNameOnlyCard(givenName: "Smith", familyName: "Jones")
    #expect(
      DuplicateDetector.detectGroups(
        from: [hyphenSurnameA, structuredSmithJones],
        defaultRegionCode: "US"
      ).isEmpty
    )
  }

  @Test
  func partialKeyWinningNameRequiresAllMultiComponentKeysAndOrganizationTypeWhenShadowed() throws {
    let recorder = PartialKeyViolationRecorder()
    let primaryPhone = CNLabeledValue(
      label: CNLabelPhoneNumberMain,
      value: CNPhoneNumber(stringValue: "+81 3-5555-0142")
    )
    let extraPhone = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "+81 3-5555-0143")
    )
    let fullKeys: Set<String> = [
      CNContactTypeKey,
      CNContactNamePrefixKey,
      CNContactGivenNameKey,
      CNContactMiddleNameKey,
      CNContactFamilyNameKey,
      CNContactPreviousFamilyNameKey,
      CNContactNameSuffixKey,
      CNContactNicknameKey,
      CNContactOrganizationNameKey,
      CNContactDepartmentNameKey,
      CNContactJobTitleKey,
      CNContactPhoneticGivenNameKey,
      CNContactPhoneticMiddleNameKey,
      CNContactPhoneticFamilyNameKey,
      CNContactPhoneticOrganizationNameKey,
      CNContactPhoneNumbersKey,
      CNContactEmailAddressesKey,
      CNContactImageDataAvailableKey,
      CNContactThumbnailImageDataKey,
    ]

    // 1. Multi-component structured person Winning Name ("Dr. Alice", "Alice Jones",
    // "Robert Smith Jr.") requires writability for EVERY non-empty structured component so a
    // partial-key survivor never wipes "Smith" or writes a mutilated "Dr." / "Jones".
    let noGivenKeys = fullKeys.subtracting([CNContactGivenNameKey])
    let smithNoGivenSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "smith-no-given-multi",
      availableKeys: noGivenKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        familyName: "Smith",
        organizationName: "Smith Co",
        phoneticFamilyName: "スミス",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let drAliceWinner = PartialKeySpyMutableContact(
      customIdentifier: "dr-alice-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        namePrefix: "Dr.",
        givenName: "Alice",
        phoneticGivenName: "アリス",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let smithVsDrAliceGroup = ContactMerger.makeDuplicateGroup(
      from: [smithNoGivenSurvivor, drAliceWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winDrAlice = DuplicateMergeCustomization()
    winDrAlice.preferredNameSourceID = drAliceWinner.identifier
    let wonDrAliceGroup = ContactMerger.rebuildDuplicateGroup(
      smithVsDrAliceGroup,
      with: winDrAlice,
      defaultRegionCode: "JP"
    )
    let mergedSmithVsDrAlice = wonDrAliceGroup.mergeOperation.survivorMutableContact
    #expect(mergedSmithVsDrAlice.namePrefix.isEmpty)
    #expect(mergedSmithVsDrAlice.familyName == "Smith")
    #expect(mergedSmithVsDrAlice.organizationName == "Smith Co")
    #expect(mergedSmithVsDrAlice.phoneticFamilyName == "スミス")
    #expect(wonDrAliceGroup.mergedPreview.displayName == "Smith")

    let aliceJonesWinner = PartialKeySpyMutableContact(
      customIdentifier: "alice-jones-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Alice",
        familyName: "Jones",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let smithVsAliceJonesGroup = ContactMerger.makeDuplicateGroup(
      from: [smithNoGivenSurvivor, aliceJonesWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winAliceJones = DuplicateMergeCustomization()
    winAliceJones.preferredNameSourceID = aliceJonesWinner.identifier
    let wonAliceJonesGroup = ContactMerger.rebuildDuplicateGroup(
      smithVsAliceJonesGroup,
      with: winAliceJones,
      defaultRegionCode: "JP"
    )
    let mergedSmithVsAliceJones = wonAliceJonesGroup.mergeOperation.survivorMutableContact
    #expect(mergedSmithVsAliceJones.familyName == "Smith")
    #expect(mergedSmithVsAliceJones.organizationName == "Smith Co")
    #expect(wonAliceJonesGroup.mergedPreview.displayName == "Smith")

    let noSuffixKeys = fullKeys.subtracting([CNContactNameSuffixKey])
    let aliceNoSuffixSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "alice-no-suffix-survivor",
      availableKeys: noSuffixKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Alice",
        familyName: "Smith",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let robertJrWinner = PartialKeySpyMutableContact(
      customIdentifier: "robert-jr-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Robert",
        familyName: "Smith",
        nameSuffix: "Jr.",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let aliceVsRobertJrGroup = ContactMerger.makeDuplicateGroup(
      from: [aliceNoSuffixSurvivor, robertJrWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winRobertJr = DuplicateMergeCustomization()
    winRobertJr.preferredNameSourceID = robertJrWinner.identifier
    let wonRobertJrGroup = ContactMerger.rebuildDuplicateGroup(
      aliceVsRobertJrGroup,
      with: winRobertJr,
      defaultRegionCode: "JP"
    )
    #expect(wonRobertJrGroup.mergeOperation.survivorMutableContact.givenName == "Alice")
    #expect(wonRobertJrGroup.mergeOperation.survivorMutableContact.familyName == "Smith")

    // Missing an unused empty structured component key (CNContactMiddleNameKey) still allows
    // writing "Alice Jones" faithfully.
    let noMiddleKeys = fullKeys.subtracting([CNContactMiddleNameKey])
    let bobNoMiddleSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "bob-no-middle-survivor",
      availableKeys: noMiddleKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "Bob",
        familyName: "Smith",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let bobVsAliceJonesGroup = ContactMerger.makeDuplicateGroup(
      from: [bobNoMiddleSurvivor, aliceJonesWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let wonBobVsAliceJones = ContactMerger.rebuildDuplicateGroup(
      bobVsAliceJonesGroup,
      with: winAliceJones,
      defaultRegionCode: "JP"
    )
    #expect(wonBobVsAliceJones.mergeOperation.survivorMutableContact.givenName == "Alice")
    #expect(wonBobVsAliceJones.mergeOperation.survivorMutableContact.familyName == "Jones")

    // 2. Multi-component phonetic person Winning Name ("ヤマダ タロウ") requires writability for
    // EVERY non-empty phonetic person component so a survivor lacking CNContactPhoneticGivenNameKey
    // never wipes "佐藤 花子" / "Sato Co" to write a truncated "ヤマダ".
    let noPhoneticGivenKeys = fullKeys.subtracting([CNContactPhoneticGivenNameKey])
    let hanakoNoPhoneticGivenSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "hanako-no-phonetic-given-multi",
      availableKeys: noPhoneticGivenKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "佐藤",
        organizationName: "Sato Co",
        phoneticFamilyName: "サトウ",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let yamadaTaroPhoneticWinner = PartialKeySpyMutableContact(
      customIdentifier: "yamada-taro-phonetic-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        phoneticGivenName: "タロウ",
        phoneticFamilyName: "ヤマダ",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsYamadaTaroGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoPhoneticGivenSurvivor, yamadaTaroPhoneticWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winYamadaTaro = DuplicateMergeCustomization()
    winYamadaTaro.preferredNameSourceID = yamadaTaroPhoneticWinner.identifier
    let wonHanakoVsYamadaTaro = ContactMerger.rebuildDuplicateGroup(
      hanakoVsYamadaTaroGroup,
      with: winYamadaTaro,
      defaultRegionCode: "JP"
    )
    let mergedHanakoVsYamadaTaro = wonHanakoVsYamadaTaro.mergeOperation.survivorMutableContact
    #expect(mergedHanakoVsYamadaTaro.givenName == "花子")
    #expect(mergedHanakoVsYamadaTaro.familyName == "佐藤")
    #expect(mergedHanakoVsYamadaTaro.organizationName == "Sato Co")
    #expect(mergedHanakoVsYamadaTaro.phoneticFamilyName == "サトウ")

    // Missing an unused empty phonetic component key (CNContactPhoneticMiddleNameKey) still writes
    // "ヤマダ タロウ" cleanly.
    let noPhoneticMiddleKeys = fullKeys.subtracting([CNContactPhoneticMiddleNameKey])
    let hanakoNoPhoneticMiddleSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "hanako-no-phonetic-middle",
      availableKeys: noPhoneticMiddleKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "佐藤",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let hanakoNoMidVsYamadaGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoPhoneticMiddleSurvivor, yamadaTaroPhoneticWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let wonHanakoNoMidVsYamada = ContactMerger.rebuildDuplicateGroup(
      hanakoNoMidVsYamadaGroup,
      with: winYamadaTaro,
      defaultRegionCode: "JP"
    )
    #expect(wonHanakoNoMidVsYamada.mergeOperation.survivorMutableContact.givenName.isEmpty)
    #expect(wonHanakoNoMidVsYamada.mergeOperation.survivorMutableContact.familyName.isEmpty)
    #expect(
      wonHanakoNoMidVsYamada.mergeOperation.survivorMutableContact.phoneticGivenName == "タロウ"
    )
    #expect(
      wonHanakoNoMidVsYamada.mergeOperation.survivorMutableContact.phoneticFamilyName == "ヤマダ"
    )

    // 3. Organization and sourceIsPhoneticOnlyOrgCard Winning Name overrides require
    // CNContactTypeKey (or an already-.organization survivor) whenever retained or adopted
    // person / nickname / phonetic-person fields would shadow sourceOrg or sourcePhoneticOrg.
    let noTypeKeys = fullKeys.subtracting([CNContactTypeKey])
    let hanakoNoTypeSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "hanako-no-type-survivor",
      availableKeys: noTypeKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        givenName: "花子",
        familyName: "佐藤",
        organizationName: "Sato Co",
        phoneticFamilyName: "サトウ",
        phoneticOrganizationName: "サトウ商会",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )

    // 3a. Primary organization Winning Name ("Acme Corp") refused when survivor lacks
    // CNContactTypeKey and retains structured person fields (or would adopt sourceNickname), while
    // succeeding on an unshadowed org-only survivor or an already-.organization survivor.
    let acmeOrgWinner = PartialKeySpyMutableContact(
      customIdentifier: "acme-org-shadow-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        organizationName: "Acme Corp",
        phoneticOrganizationName: "アクメ",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsAcmeNoTypeGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoTypeSurvivor, acmeOrgWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winAcme = DuplicateMergeCustomization()
    winAcme.preferredNameSourceID = acmeOrgWinner.identifier
    let wonHanakoVsAcmeNoType = ContactMerger.rebuildDuplicateGroup(
      hanakoVsAcmeNoTypeGroup,
      with: winAcme,
      defaultRegionCode: "JP"
    )
    let mergedHanakoVsAcmeNoType = wonHanakoVsAcmeNoType.mergeOperation.survivorMutableContact
    #expect(!mergedHanakoVsAcmeNoType.isKeyAvailable(CNContactTypeKey))
    #expect(mergedHanakoVsAcmeNoType.givenName == "花子")
    #expect(mergedHanakoVsAcmeNoType.familyName == "佐藤")
    #expect(mergedHanakoVsAcmeNoType.organizationName == "Sato Co")
    #expect(mergedHanakoVsAcmeNoType.phoneticOrganizationName == "サトウ商会")

    let orgOnlyNoTypeSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "org-only-no-type-survivor",
      availableKeys: noTypeKeys,
      backing: PartialKeyContactBacking(
        contactType: .person,
        organizationName: "Old Co",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let acmeWithNicknameWinner = PartialKeySpyMutableContact(
      customIdentifier: "acme-with-nick-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        nickname: "Ace",
        organizationName: "Acme Corp",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let orgOnlyVsAcmeNickGroup = ContactMerger.makeDuplicateGroup(
      from: [orgOnlyNoTypeSurvivor, acmeWithNicknameWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winAcmeNick = DuplicateMergeCustomization()
    winAcmeNick.preferredNameSourceID = acmeWithNicknameWinner.identifier
    let wonOrgOnlyVsAcmeNick = ContactMerger.rebuildDuplicateGroup(
      orgOnlyVsAcmeNickGroup,
      with: winAcmeNick,
      defaultRegionCode: "JP"
    )
    #expect(wonOrgOnlyVsAcmeNick.mergeOperation.survivorMutableContact.organizationName == "Old Co")
    #expect(wonOrgOnlyVsAcmeNick.mergeOperation.survivorMutableContact.nickname.isEmpty)

    let orgOnlyVsPlainAcmeGroup = ContactMerger.makeDuplicateGroup(
      from: [orgOnlyNoTypeSurvivor, acmeOrgWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let wonOrgOnlyVsPlainAcme = ContactMerger.rebuildDuplicateGroup(
      orgOnlyVsPlainAcmeGroup,
      with: winAcme,
      defaultRegionCode: "JP"
    )
    #expect(
      wonOrgOnlyVsPlainAcme.mergeOperation.survivorMutableContact.organizationName == "Acme Corp"
    )
    #expect(wonOrgOnlyVsPlainAcme.mergedPreview.displayName == "Acme Corp")

    let alreadyOrgSurvivor = PartialKeySpyMutableContact(
      customIdentifier: "already-org-survivor",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        givenName: "花子",
        familyName: "佐藤",
        organizationName: "Sato Co",
        thumbnailImageData: Data([0x89, 0x50, 0x4E, 0x47]),
        imageDataAvailable: true,
        phoneNumbers: [primaryPhone, extraPhone]
      ),
      recorder: recorder
    )
    let alreadyOrgVsAcmeGroup = ContactMerger.makeDuplicateGroup(
      from: [alreadyOrgSurvivor, acmeOrgWinner],
      reason: "Shared phone, different names",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    let wonAlreadyOrgVsAcme = ContactMerger.rebuildDuplicateGroup(
      alreadyOrgVsAcmeGroup,
      with: winAcme,
      defaultRegionCode: "JP"
    )
    #expect(wonAlreadyOrgVsAcme.mergeOperation.survivorMutableContact.contactType == .organization)
    #expect(
      wonAlreadyOrgVsAcme.mergeOperation.survivorMutableContact.organizationName == "Acme Corp"
    )
    #expect(wonAlreadyOrgVsAcme.mergeOperation.survivorMutableContact.givenName == "花子")
    #expect(wonAlreadyOrgVsAcme.mergedPreview.displayName == "Acme Corp")

    // 3b. Pure phonetic-only organization Winning Name ("ソニー") refused when survivor lacks
    // CNContactTypeKey and either nameSource or a compatible org donor carries phonetic-person rep
    // readings that would shadow "ソニー" on a .person card.
    let sonyWithRepWinner = PartialKeySpyMutableContact(
      customIdentifier: "sony-with-rep-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        phoneticFamilyName: "ヤマダ",
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsSonyWithRepGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoTypeSurvivor, sonyWithRepWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSonyWithRep = DuplicateMergeCustomization()
    winSonyWithRep.preferredNameSourceID = sonyWithRepWinner.identifier
    let wonHanakoVsSonyWithRep = ContactMerger.rebuildDuplicateGroup(
      hanakoVsSonyWithRepGroup,
      with: winSonyWithRep,
      defaultRegionCode: "JP"
    )
    let mergedHanakoVsSonyWithRep = wonHanakoVsSonyWithRep.mergeOperation.survivorMutableContact
    #expect(mergedHanakoVsSonyWithRep.givenName == "花子")
    #expect(mergedHanakoVsSonyWithRep.familyName == "佐藤")
    #expect(mergedHanakoVsSonyWithRep.organizationName == "Sato Co")
    #expect(mergedHanakoVsSonyWithRep.phoneticFamilyName == "サトウ")
    #expect(mergedHanakoVsSonyWithRep.phoneticOrganizationName == "サトウ商会")

    let sonyPureWinner = PartialKeySpyMutableContact(
      customIdentifier: "sony-pure-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let threeCardSonyBackfillGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoTypeSurvivor, sonyPureWinner, sonyWithRepWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSonyPure = DuplicateMergeCustomization()
    winSonyPure.preferredNameSourceID = sonyPureWinner.identifier
    let wonThreeCardSonyBackfill = ContactMerger.rebuildDuplicateGroup(
      threeCardSonyBackfillGroup,
      with: winSonyPure,
      defaultRegionCode: "JP"
    )
    #expect(wonThreeCardSonyBackfill.mergeOperation.survivorMutableContact.givenName == "花子")
    #expect(wonThreeCardSonyBackfill.mergeOperation.survivorMutableContact.familyName == "佐藤")
    #expect(
      wonThreeCardSonyBackfill.mergeOperation.survivorMutableContact.organizationName == "Sato Co"
    )

    // 3c. sourceIsPhoneticOnlyOrgCard inside structured-person, nickname, and previousFamilyName
    // Winning Name branches also refuses partial-key overrides when survivor lacks CNContactTypeKey.
    let sonyStructuredRepWinner = PartialKeySpyMutableContact(
      customIdentifier: "sony-structured-rep-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        givenName: "太郎",
        familyName: "山田",
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsSonyStructuredGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoTypeSurvivor, sonyStructuredRepWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSonyStructured = DuplicateMergeCustomization()
    winSonyStructured.preferredNameSourceID = sonyStructuredRepWinner.identifier
    let wonHanakoVsSonyStructured = ContactMerger.rebuildDuplicateGroup(
      hanakoVsSonyStructuredGroup,
      with: winSonyStructured,
      defaultRegionCode: "JP"
    )
    #expect(wonHanakoVsSonyStructured.mergeOperation.survivorMutableContact.givenName == "花子")
    #expect(wonHanakoVsSonyStructured.mergeOperation.survivorMutableContact.familyName == "佐藤")
    #expect(
      wonHanakoVsSonyStructured.mergeOperation.survivorMutableContact.organizationName == "Sato Co"
    )

    let sonyNicknameRepWinner = PartialKeySpyMutableContact(
      customIdentifier: "sony-nick-rep-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        nickname: "タロ",
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsSonyNickGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoTypeSurvivor, sonyNicknameRepWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSonyNick = DuplicateMergeCustomization()
    winSonyNick.preferredNameSourceID = sonyNicknameRepWinner.identifier
    let wonHanakoVsSonyNick = ContactMerger.rebuildDuplicateGroup(
      hanakoVsSonyNickGroup,
      with: winSonyNick,
      defaultRegionCode: "JP"
    )
    #expect(wonHanakoVsSonyNick.mergeOperation.survivorMutableContact.givenName == "花子")
    #expect(wonHanakoVsSonyNick.mergeOperation.survivorMutableContact.familyName == "佐藤")
    #expect(wonHanakoVsSonyNick.mergeOperation.survivorMutableContact.nickname.isEmpty)
    #expect(
      wonHanakoVsSonyNick.mergeOperation.survivorMutableContact.organizationName == "Sato Co"
    )

    let sonyPrevFamilyRepWinner = PartialKeySpyMutableContact(
      customIdentifier: "sony-prev-family-rep-winner",
      availableKeys: fullKeys,
      backing: PartialKeyContactBacking(
        contactType: .organization,
        previousFamilyName: "山田",
        phoneticOrganizationName: "ソニー",
        phoneNumbers: [primaryPhone]
      ),
      recorder: recorder
    )
    let hanakoVsSonyPrevGroup = ContactMerger.makeDuplicateGroup(
      from: [hanakoNoTypeSurvivor, sonyPrevFamilyRepWinner],
      reason: "Shared phone, business & person",
      confidence: .needsReview,
      defaultRegionCode: "JP"
    )
    var winSonyPrev = DuplicateMergeCustomization()
    winSonyPrev.preferredNameSourceID = sonyPrevFamilyRepWinner.identifier
    let wonHanakoVsSonyPrev = ContactMerger.rebuildDuplicateGroup(
      hanakoVsSonyPrevGroup,
      with: winSonyPrev,
      defaultRegionCode: "JP"
    )
    #expect(wonHanakoVsSonyPrev.mergeOperation.survivorMutableContact.givenName == "花子")
    #expect(wonHanakoVsSonyPrev.mergeOperation.survivorMutableContact.familyName == "佐藤")
    #expect(wonHanakoVsSonyPrev.mergeOperation.survivorMutableContact.previousFamilyName.isEmpty)
    #expect(
      wonHanakoVsSonyPrev.mergeOperation.survivorMutableContact.organizationName == "Sato Co"
    )

    #expect(recorder.violations.isEmpty)
  }
}

// MARK: - Partial-Key CNContact / CNMutableContact Test Spy

private final class PartialKeyViolationRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recordedViolations: [String] = []

  var violations: [String] {
    lock.lock()
    defer {
      lock.unlock()
    }

    return recordedViolations
  }

  func record(_ violation: String) {
    lock.lock()
    recordedViolations.append(violation)
    lock.unlock()
  }
}

private struct PartialKeyContactBacking {
  var contactType: CNContactType = .person
  var namePrefix: String = ""
  var givenName: String = ""
  var middleName: String = ""
  var familyName: String = ""
  var previousFamilyName: String = ""
  var nameSuffix: String = ""
  var nickname: String = ""
  var organizationName: String = ""
  var departmentName: String = ""
  var jobTitle: String = ""
  var phoneticGivenName: String = ""
  var phoneticMiddleName: String = ""
  var phoneticFamilyName: String = ""
  var phoneticOrganizationName: String = ""
  var birthday: DateComponents?
  var nonGregorianBirthday: DateComponents?
  var note: String = ""
  var imageData: Data?
  var thumbnailImageData: Data?
  var imageDataAvailable: Bool = false
  var phoneNumbers: [CNLabeledValue<CNPhoneNumber>] = []
  var emailAddresses: [CNLabeledValue<NSString>] = []
  var postalAddresses: [CNLabeledValue<CNPostalAddress>] = []
  var urlAddresses: [CNLabeledValue<NSString>] = []
  var contactRelations: [CNLabeledValue<CNContactRelation>] = []
  var socialProfiles: [CNLabeledValue<CNSocialProfile>] = []
  var instantMessageAddresses: [CNLabeledValue<CNInstantMessageAddress>] = []
  var dates: [CNLabeledValue<NSDateComponents>] = []
}

private final class PartialKeySpyMutableContact: CNMutableContact {
  private let customIdentifier: String
  private let availableKeys: Set<String>
  private var backing: PartialKeyContactBacking
  private let recorder: PartialKeyViolationRecorder

  init(
    customIdentifier: String,
    availableKeys: Set<String>,
    backing: PartialKeyContactBacking,
    recorder: PartialKeyViolationRecorder
  ) {
    self.customIdentifier = customIdentifier
    self.availableKeys = availableKeys
    self.backing = backing
    self.recorder = recorder
    super.init()
  }

  required init?(coder: NSCoder) {
    return nil
  }

  private func verifyFetched(_ key: String, access: String) {
    if key != CNContactIdentifierKey && !availableKeys.contains(key) {
      recorder.record("\(access):\(key)")
    }
  }

  override var identifier: String {
    return customIdentifier
  }

  override func isKeyAvailable(_ key: String) -> Bool {
    if key == CNContactIdentifierKey {
      return true
    } else {
      return availableKeys.contains(key)
    }
  }

  override func copy(with zone: NSZone? = nil) -> Any {
    return PartialKeySpyMutableContact(
      customIdentifier: customIdentifier,
      availableKeys: availableKeys,
      backing: backing,
      recorder: recorder
    )
  }

  override func mutableCopy(with zone: NSZone? = nil) -> Any {
    return PartialKeySpyMutableContact(
      customIdentifier: customIdentifier,
      availableKeys: availableKeys,
      backing: backing,
      recorder: recorder
    )
  }

  override var contactType: CNContactType {
    get {
      verifyFetched(CNContactTypeKey, access: "read")
      return backing.contactType
    }
    set {
      verifyFetched(CNContactTypeKey, access: "write")
      backing.contactType = newValue
    }
  }

  override var namePrefix: String {
    get {
      verifyFetched(CNContactNamePrefixKey, access: "read")
      return backing.namePrefix
    }
    set {
      verifyFetched(CNContactNamePrefixKey, access: "write")
      backing.namePrefix = newValue
    }
  }

  override var givenName: String {
    get {
      verifyFetched(CNContactGivenNameKey, access: "read")
      return backing.givenName
    }
    set {
      verifyFetched(CNContactGivenNameKey, access: "write")
      backing.givenName = newValue
    }
  }

  override var middleName: String {
    get {
      verifyFetched(CNContactMiddleNameKey, access: "read")
      return backing.middleName
    }
    set {
      verifyFetched(CNContactMiddleNameKey, access: "write")
      backing.middleName = newValue
    }
  }

  override var familyName: String {
    get {
      verifyFetched(CNContactFamilyNameKey, access: "read")
      return backing.familyName
    }
    set {
      verifyFetched(CNContactFamilyNameKey, access: "write")
      backing.familyName = newValue
    }
  }

  override var previousFamilyName: String {
    get {
      verifyFetched(CNContactPreviousFamilyNameKey, access: "read")
      return backing.previousFamilyName
    }
    set {
      verifyFetched(CNContactPreviousFamilyNameKey, access: "write")
      backing.previousFamilyName = newValue
    }
  }

  override var nameSuffix: String {
    get {
      verifyFetched(CNContactNameSuffixKey, access: "read")
      return backing.nameSuffix
    }
    set {
      verifyFetched(CNContactNameSuffixKey, access: "write")
      backing.nameSuffix = newValue
    }
  }

  override var nickname: String {
    get {
      verifyFetched(CNContactNicknameKey, access: "read")
      return backing.nickname
    }
    set {
      verifyFetched(CNContactNicknameKey, access: "write")
      backing.nickname = newValue
    }
  }

  override var organizationName: String {
    get {
      verifyFetched(CNContactOrganizationNameKey, access: "read")
      return backing.organizationName
    }
    set {
      verifyFetched(CNContactOrganizationNameKey, access: "write")
      backing.organizationName = newValue
    }
  }

  override var departmentName: String {
    get {
      verifyFetched(CNContactDepartmentNameKey, access: "read")
      return backing.departmentName
    }
    set {
      verifyFetched(CNContactDepartmentNameKey, access: "write")
      backing.departmentName = newValue
    }
  }

  override var jobTitle: String {
    get {
      verifyFetched(CNContactJobTitleKey, access: "read")
      return backing.jobTitle
    }
    set {
      verifyFetched(CNContactJobTitleKey, access: "write")
      backing.jobTitle = newValue
    }
  }

  override var phoneticGivenName: String {
    get {
      verifyFetched(CNContactPhoneticGivenNameKey, access: "read")
      return backing.phoneticGivenName
    }
    set {
      verifyFetched(CNContactPhoneticGivenNameKey, access: "write")
      backing.phoneticGivenName = newValue
    }
  }

  override var phoneticMiddleName: String {
    get {
      verifyFetched(CNContactPhoneticMiddleNameKey, access: "read")
      return backing.phoneticMiddleName
    }
    set {
      verifyFetched(CNContactPhoneticMiddleNameKey, access: "write")
      backing.phoneticMiddleName = newValue
    }
  }

  override var phoneticFamilyName: String {
    get {
      verifyFetched(CNContactPhoneticFamilyNameKey, access: "read")
      return backing.phoneticFamilyName
    }
    set {
      verifyFetched(CNContactPhoneticFamilyNameKey, access: "write")
      backing.phoneticFamilyName = newValue
    }
  }

  override var phoneticOrganizationName: String {
    get {
      verifyFetched(CNContactPhoneticOrganizationNameKey, access: "read")
      return backing.phoneticOrganizationName
    }
    set {
      verifyFetched(CNContactPhoneticOrganizationNameKey, access: "write")
      backing.phoneticOrganizationName = newValue
    }
  }

  override var birthday: DateComponents? {
    get {
      verifyFetched(CNContactBirthdayKey, access: "read")
      return backing.birthday
    }
    set {
      verifyFetched(CNContactBirthdayKey, access: "write")
      backing.birthday = newValue
    }
  }

  override var nonGregorianBirthday: DateComponents? {
    get {
      verifyFetched(CNContactNonGregorianBirthdayKey, access: "read")
      return backing.nonGregorianBirthday
    }
    set {
      verifyFetched(CNContactNonGregorianBirthdayKey, access: "write")
      backing.nonGregorianBirthday = newValue
    }
  }

  override var note: String {
    get {
      verifyFetched(CNContactNoteKey, access: "read")
      return backing.note
    }
    set {
      verifyFetched(CNContactNoteKey, access: "write")
      backing.note = newValue
    }
  }

  override var imageData: Data? {
    get {
      verifyFetched(CNContactImageDataKey, access: "read")
      return backing.imageData
    }
    set {
      verifyFetched(CNContactImageDataKey, access: "write")
      backing.imageData = newValue
    }
  }

  override var thumbnailImageData: Data? {
    verifyFetched(CNContactThumbnailImageDataKey, access: "read")
    return backing.thumbnailImageData
  }

  override var imageDataAvailable: Bool {
    verifyFetched(CNContactImageDataAvailableKey, access: "read")
    return backing.imageDataAvailable
  }

  override var phoneNumbers: [CNLabeledValue<CNPhoneNumber>] {
    get {
      verifyFetched(CNContactPhoneNumbersKey, access: "read")
      return backing.phoneNumbers
    }
    set {
      verifyFetched(CNContactPhoneNumbersKey, access: "write")
      backing.phoneNumbers = newValue
    }
  }

  override var emailAddresses: [CNLabeledValue<NSString>] {
    get {
      verifyFetched(CNContactEmailAddressesKey, access: "read")
      return backing.emailAddresses
    }
    set {
      verifyFetched(CNContactEmailAddressesKey, access: "write")
      backing.emailAddresses = newValue
    }
  }

  override var postalAddresses: [CNLabeledValue<CNPostalAddress>] {
    get {
      verifyFetched(CNContactPostalAddressesKey, access: "read")
      return backing.postalAddresses
    }
    set {
      verifyFetched(CNContactPostalAddressesKey, access: "write")
      backing.postalAddresses = newValue
    }
  }

  override var urlAddresses: [CNLabeledValue<NSString>] {
    get {
      verifyFetched(CNContactUrlAddressesKey, access: "read")
      return backing.urlAddresses
    }
    set {
      verifyFetched(CNContactUrlAddressesKey, access: "write")
      backing.urlAddresses = newValue
    }
  }

  override var contactRelations: [CNLabeledValue<CNContactRelation>] {
    get {
      verifyFetched(CNContactRelationsKey, access: "read")
      return backing.contactRelations
    }
    set {
      verifyFetched(CNContactRelationsKey, access: "write")
      backing.contactRelations = newValue
    }
  }

  override var socialProfiles: [CNLabeledValue<CNSocialProfile>] {
    get {
      verifyFetched(CNContactSocialProfilesKey, access: "read")
      return backing.socialProfiles
    }
    set {
      verifyFetched(CNContactSocialProfilesKey, access: "write")
      backing.socialProfiles = newValue
    }
  }

  override var instantMessageAddresses: [CNLabeledValue<CNInstantMessageAddress>] {
    get {
      verifyFetched(CNContactInstantMessageAddressesKey, access: "read")
      return backing.instantMessageAddresses
    }
    set {
      verifyFetched(CNContactInstantMessageAddressesKey, access: "write")
      backing.instantMessageAddresses = newValue
    }
  }

  override var dates: [CNLabeledValue<NSDateComponents>] {
    get {
      verifyFetched(CNContactDatesKey, access: "read")
      return backing.dates
    }
    set {
      verifyFetched(CNContactDatesKey, access: "write")
      backing.dates = newValue
    }
  }
}
