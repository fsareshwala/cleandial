import Contacts
import Foundation
import PhoneNumberKit
import Testing

@testable import cleandial

// MARK: - Isolated Test Helpers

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
  private(set) var savedFormattedBatches: [[Contact]] = []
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
    let records: [StreamedContactRecord] = lock.withLock {
      if let containerIdentifier {
        return recordsByContainer[containerIdentifier] ?? []
      }

      return allRecords
    }

    return AsyncStream { continuation in
      for record in records {
        continuation.yield(record)
      }

      continuation.finish()
    }
  }

  func saveFormattedContacts(_ contacts: [Contact]) async -> SaveOperationResult {
    return lock.withLock {
      savedFormattedBatches.append(contacts)
      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    }
  }

  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult {
    return SaveOperationResult(succeededCount: updates.count, failedCount: 0)
  }

  func applyUndoOperation(_ operation: ContactUndoOperation) async -> SaveOperationResult {
    return lock.withLock {
      undoOperations.append(operation)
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
  }

  @MainActor
  @Test func liveSearchAndAccountContainerFilterScopeVisibleContacts() async {
    let defaults = makeIsolatedDefaults()
    let prefs = CountryCodePreferences(userDefaults: defaults)
    prefs.saveDefaultRegionCode("US")
    let store = EnhancementMockStore()
    let analytics = EnhancementMockAnalytics()

    let icloudCard = makeTestCNContact(
      givenName: "Alice",
      familyName: "Cloud",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+14155550111")]
    )
    let workCard = makeTestCNContact(
      givenName: "Work",
      familyName: "Colleague",
      phones: [(label: CNLabelWork, value: "+1 650-555-0199")]
    )

    let icloudRecords = makePhoneContacts(from: icloudCard).map(StreamedContactRecord.phoneEntry)
    let workRecords = makePhoneContacts(from: workCard).map(StreamedContactRecord.phoneEntry)

    store.containers = [
      ContactAccountContainer(id: "icloud", name: "iCloud", type: .cardDAV, contactCount: 1),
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
      loadOnInit: false
    )

    await viewModel.getContacts()
    #expect(viewModel.availableContainers.count == 2)

    viewModel.searchText = "415-555"
    #expect(viewModel.filteredContactsNeedingFormatting.count == 1)
    viewModel.searchText = "nonexistent"
    #expect(viewModel.filteredContactsNeedingFormatting.isEmpty)
    viewModel.searchText = ""

    await viewModel.saveContacts()
    #expect(store.savedFormattedBatches.count == 1)
    #expect(viewModel.canUndo)
    await viewModel.undoLastAction()
    #expect(store.undoOperations.count == 1)
    #expect(analytics.events.contains(.undoCleanup))

    viewModel.setSelectedContainerID("work")
    try? await Task.sleep(nanoseconds: 50_000_000)
    await viewModel.getContacts()
    #expect(viewModel.addressBookHealth.isAllClean)
    #expect(analytics.events.contains(.filterContainer(isFiltered: true)))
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
  }

  @Test func cardPolishCollapsesSameCardDuplicatesUpgradesLabelsAndNormalizesNamesSafely() {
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
    let cleanInitialsCard = makeTestCNContact(
      givenName: "DJ",
      familyName: "Smith",
      phones: [(label: CNLabelOther, value: "+1 415-555-0199")]
    )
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
  }
}
