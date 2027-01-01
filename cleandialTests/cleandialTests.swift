import AppRating
import Contacts
import Foundation
import OtherApps
import PhoneNumberKit
import SwiftUI
import Testing
import UIKit

@testable import cleandial

// MARK: - Test Helpers

private func makeCNContact(
  givenName: String = "",
  familyName: String = "",
  organizationName: String = "",
  phoneNumbers: [(label: String?, value: String)] = [],
  postalCountries: [(isoCode: String, countryName: String)] = [],
  emails: [String] = []
) -> CNContact {
  let contact = CNMutableContact()
  contact.givenName = givenName
  contact.familyName = familyName
  contact.organizationName = organizationName
  contact.phoneNumbers = phoneNumbers.map {
    CNLabeledValue(label: $0.label, value: CNPhoneNumber(stringValue: $0.value))
  }
  contact.postalAddresses = postalCountries.map { entry in
    let address = CNMutablePostalAddress()
    address.isoCountryCode = entry.isoCode
    address.country = entry.countryName
    return CNLabeledValue(label: CNLabelHome, value: address.copy() as! CNPostalAddress)
  }
  contact.emailAddresses = emails.map { email in
    CNLabeledValue(label: CNLabelWork, value: email as NSString)
  }
  return contact.copy() as! CNContact
}

private func makeContact(
  givenName: String = "Alice",
  familyName: String = "",
  phoneNumber: String,
  label: String? = CNLabelPhoneNumberMobile,
  isChecked: Bool = true
) -> Contact {
  let cnContact = makeCNContact(
    givenName: givenName,
    familyName: familyName,
    phoneNumbers: [(label: label, value: phoneNumber)]
  )
  return Contact(
    deviceContact: cnContact,
    devicePhoneNumber: cnContact.phoneNumbers[0],
    isChecked: isChecked
  )
}

private final class MockContactStore: ContactStoreProviding, @unchecked Sendable {
  private let lock = NSLock()

  var status: CNAuthorizationStatus = .authorized
  var requestAccessResult: Result<Bool, Error> = .success(true)
  var containersToReturn: [ContactAccountContainer] = []
  var contactsToStream: [Contact] = []
  var contactsByContainerID: [String: [Contact]] = [:]
  var phonelessContactsToStream: [CNContact] = []
  var phonelessByContainerID: [String: [CNContact]] = [:]
  var streamDelayNanoseconds: UInt64 = 0
  var simulatedSaveResult: SaveOperationResult?
  var simulateMissingDetailContact = false

  private(set) var requestAccessCallCount = 0
  private(set) var fetchCallCount = 0
  private(set) var lastRequestedContainerID: String?
  private(set) var savedBatches: [[Contact]] = []
  private(set) var savedPhoneUpdates: [[PhoneNumberUpdate]] = []
  private(set) var savedModifiedBatches: [[CNMutableContact]] = []
  private(set) var deletedContactBatches: [[CNContact]] = []
  private(set) var mergedOperationBatches: [[DuplicateMergeOperation]] = []
  private(set) var appliedUndoOperations: [ContactUndoOperation] = []

  func authorizationStatus() -> CNAuthorizationStatus {
    lock.withLock { status }
  }

  func fetchContainers() -> [ContactAccountContainer] {
    return lock.withLock { containersToReturn }
  }

  func requestAccess() async throws -> Bool {
    let result = lock.withLock {
      requestAccessCallCount += 1
      return requestAccessResult
    }
    return try result.get()
  }

  func fetchContacts() -> AsyncStream<Contact> {
    let (contacts, delay) = lock.withLock {
      fetchCallCount += 1
      return (contactsToStream, streamDelayNanoseconds)
    }

    return AsyncStream { continuation in
      let worker = Task {
        if delay > 0 {
          try? await Task.sleep(nanoseconds: delay)
        }

        if Task.isCancelled {
          continuation.finish()
          return
        }

        for contact in contacts {
          if Task.isCancelled {
            break
          }

          continuation.yield(contact)
        }

        continuation.finish()
      }

      continuation.onTermination = { _ in
        worker.cancel()
      }
    }
  }

  func fetchContactRecords() -> AsyncStream<StreamedContactRecord> {
    return fetchContactRecords(inContainer: nil)
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?
  ) -> AsyncStream<StreamedContactRecord> {
    let (contacts, phoneless, delay) = lock.withLock {
      fetchCallCount += 1
      lastRequestedContainerID = containerIdentifier
      if let containerIdentifier {
        let filteredContacts = contactsByContainerID[containerIdentifier] ?? []
        let filteredPhoneless = phonelessByContainerID[containerIdentifier] ?? []
        return (filteredContacts, filteredPhoneless, streamDelayNanoseconds)
      }

      return (contactsToStream, phonelessContactsToStream, streamDelayNanoseconds)
    }

    return AsyncStream { continuation in
      let worker = Task {
        if delay > 0 {
          try? await Task.sleep(nanoseconds: delay)
        }

        if Task.isCancelled {
          continuation.finish()
          return
        }

        for contact in contacts {
          if Task.isCancelled {
            break
          }

          continuation.yield(.phoneEntry(contact))
        }

        for phonelessContact in phoneless {
          if Task.isCancelled {
            break
          }

          continuation.yield(.phonelessContact(phonelessContact))
        }

        continuation.finish()
      }

      continuation.onTermination = { _ in
        worker.cancel()
      }
    }
  }

  func fetchContactForDetailView(from fallback: CNContact) -> CNContact? {
    let isMissing = lock.withLock {
      return simulateMissingDetailContact
    }

    if isMissing {
      return nil
    }

    return fallback
  }

  func saveFormattedContacts(_ contacts: [Contact]) async -> SaveOperationResult {
    return lock.withLock {
      savedBatches.append(contacts)
      if let simulatedSaveResult {
        return simulatedSaveResult
      }

      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    }
  }

  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult {
    return lock.withLock {
      savedPhoneUpdates.append(updates)
      if let simulatedSaveResult {
        return simulatedSaveResult
      }

      return SaveOperationResult(succeededCount: updates.count, failedCount: 0)
    }
  }

  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async -> SaveOperationResult {
    return lock.withLock {
      mergedOperationBatches.append(operations)
      if let simulatedSaveResult {
        return simulatedSaveResult
      }

      return SaveOperationResult(succeededCount: operations.count, failedCount: 0)
    }
  }

  func saveModifiedContacts(_ contacts: [CNMutableContact]) async -> SaveOperationResult {
    return lock.withLock {
      savedModifiedBatches.append(contacts)
      if let simulatedSaveResult {
        return simulatedSaveResult
      }

      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    }
  }

  func deleteContacts(_ contacts: [CNContact]) async -> SaveOperationResult {
    return lock.withLock {
      deletedContactBatches.append(contacts)
      if let simulatedSaveResult {
        return simulatedSaveResult
      }

      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    }
  }

  func applyUndoOperation(_ operation: ContactUndoOperation) async -> SaveOperationResult {
    return lock.withLock {
      appliedUndoOperations.append(operation)
      if let simulatedSaveResult {
        return simulatedSaveResult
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

private final class IsolatedDefaultsTracker: @unchecked Sendable {
  static let shared = IsolatedDefaultsTracker()
  private let lock = NSLock()
  private var suiteNames: [String] = []

  func register(_ suiteName: String) {
    lock.withLock {
      suiteNames.append(suiteName)
    }
  }

  deinit {
    for name in suiteNames {
      UserDefaults.standard.removePersistentDomain(forName: name)
    }
  }
}

private func makeIsolatedPreferences(defaultRegion: String? = "US") -> CountryCodePreferences {
  let suiteName = "cleandial.tests.\(UUID().uuidString)"
  UserDefaults.standard.removePersistentDomain(forName: suiteName)
  IsolatedDefaultsTracker.shared.register(suiteName)
  let defaults = UserDefaults(suiteName: suiteName)!
  let prefs = CountryCodePreferences(userDefaults: defaults)
  if let defaultRegion {
    prefs.saveDefaultRegionCode(defaultRegion)
  }

  return prefs
}

private final class MockBundle: Bundle, @unchecked Sendable {
  private let mockInfoDictionary: [String: Any]?

  init(infoDictionary: [String: Any]?) {
    self.mockInfoDictionary = infoDictionary
    super.init()
  }

  override var infoDictionary: [String: Any]? {
    mockInfoDictionary
  }
}

// MARK: - Contact Tests

@Suite("Contact Tests")
struct ContactTests {
  @Test func validUSPhoneNumberFormatsCorrectly() {
    let contact = makeContact(phoneNumber: "+14155550100")

    #expect(contact.hasValidPhoneNumber)
    #expect(contact.phoneNumber == "+14155550100")
    #expect(contact.formatPhoneNumber() == "+1 415-555-0100")
  }

  @Test func validInternationalPhoneNumberFormatsCorrectly() {
    let contact = makeContact(phoneNumber: "+442079460958")

    #expect(contact.hasValidPhoneNumber)
    #expect(contact.formatPhoneNumber() == "+44 20 7946 0958")
  }

  @Test(arguments: [
    "",
    "abc",
    "123",
    "not-a-number",
    "---",
    "+1 800-555-0199,1234#",
    "+1 415-555-0100;567",
    "+1 415-555-0100 (WhatsApp)",
    "+49 800 12345 TAXI",
  ])
  func invalidPhoneNumbersAreMarkedInvalid(rawNumber: String) {
    let contact = makeContact(phoneNumber: rawNumber)

    #expect(!contact.hasValidPhoneNumber)
    #expect(contact.formatPhoneNumber() == rawNumber)
    #expect(!contact.needsFormatting())
    #expect(contact.formattedPhoneNumberIfNeeded() == nil)
  }

  @Test func needsFormattingAndFormattedIfNeededWhenUnformatted() {
    let contact = makeContact(phoneNumber: "+14155550100")

    #expect(contact.needsFormatting())
    #expect(contact.formattedPhoneNumberIfNeeded() == "+1 415-555-0100")
  }

  @Test func internationalFormatPreservesPhoneExtensions() {
    let compactExt = makeContact(phoneNumber: "+18005550199x1234")
    #expect(compactExt.hasValidPhoneNumber)
    #expect(compactExt.formatPhoneNumber() == "+1 800-555-0199 ext. 1234")

    let cleanExt = makeContact(phoneNumber: "+1 800-555-0199 ext. 1234")
    #expect(!cleanExt.needsFormatting())

    let parenthesizedExt = makeContact(phoneNumber: "+1 415-555-0100 (ext. 123)")
    #expect(parenthesizedExt.hasValidPhoneNumber)
    #expect(parenthesizedExt.parsedPhoneNumber.numberExtension == "123")
    #expect(parenthesizedExt.formatPhoneNumber() == "+1 415-555-0100 ext. 123")

    // Overlong 8+ digit extensions are rejected rather than fused into the subscriber number.
    let overlongGermanExt = makeContact(phoneNumber: "+49 30 1234 ext. 12345678")
    #expect(!overlongGermanExt.hasValidPhoneNumber)

    // Taiwan (#) extensions stay idempotent after formatting, and comma/extn. extensions parse cleanly.
    let taiwanExt = makeContact(phoneNumber: "+886 2 2345 6789 ext. 123")
    #expect(taiwanExt.hasValidPhoneNumber)
    #expect(taiwanExt.formatPhoneNumber() == "+886 2 2345 6789#123")

    let taiwanHashExt = makeContact(phoneNumber: "+886 2 2345 6789#123")
    #expect(taiwanHashExt.hasValidPhoneNumber)
    #expect(taiwanHashExt.parsedPhoneNumber.numberExtension == "123")
    #expect(!taiwanHashExt.needsFormatting())

    for validExtVariant in [
      "+1 415-555-0100, ext. 123",
      "+1 415-555-0100,x123",
      "+1 415-555-0100 extn. 123",
    ] {
      let contact = makeContact(phoneNumber: validExtVariant)
      #expect(contact.hasValidPhoneNumber)
      #expect(contact.parsedPhoneNumber.numberExtension == "123")
      #expect(contact.formatPhoneNumber() == "+1 415-555-0100 ext. 123")
    }

    // Tilde line-range suffixes (~9, ~0105) are rejected rather than rewritten into phantom extensions.
    let tildeRangePlus = makeContact(phoneNumber: "+81 3-1234-5678~9")
    #expect(!tildeRangePlus.hasValidPhoneNumber)
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "03-1234-5678~9"),
        defaultRegionCode: "JP"
      ) == nil
    )
  }

  @Test func unicodeDecimalDigitsNormalizeAndMalformedPlusZeroPrefixesAreRejected() {
    let devanagariPlus = makeContact(phoneNumber: "+९१ ९८१०१ २३४५६")
    #expect(devanagariPlus.hasValidPhoneNumber)
    #expect(devanagariPlus.formatPhoneNumber() == "+91 98101 23456")

    let arabicIndicPlus = makeContact(phoneNumber: "+١ ٤١٥-٥٥٥-٠١٠٠")
    #expect(arabicIndicPlus.hasValidPhoneNumber)
    #expect(arabicIndicPlus.formatPhoneNumber() == "+1 415-555-0100")

    for spacedOrParenthesizedPlus in [
      "+ 44 20 7946 0958",
      "+(44) 20 7946 0958",
      "+ (91) 98101 23456",
      "+-1-415-555-0100",
    ] {
      let contact = makeContact(phoneNumber: spacedOrParenthesizedPlus)
      #expect(contact.hasExplicitCountryCode)
      #expect(contact.hasValidPhoneNumber)
      #expect(contact.needsFormatting())
    }

    for malformed in [
      "+07700 900123",
      "+0412 345 678",
      "+00 44 20 7946 0958",
      "+(44 20 7946 0958",
      "+(323) 555-0199",
      "+(469) 555-0199",
      "+(659) 555-0199",
      "+1 320-1234",
      "+61 13 13 13",
      "+91 000 800 100 1234",
    ] {
      let contact = makeContact(phoneNumber: malformed)
      #expect(contact.hasExplicitCountryCode)
      #expect(!contact.hasValidPhoneNumber)
    }
  }

  @Test func contactIdentifierIsDeterministicForSameDeviceContactAndPhone() {
    let cn = makeCNContact(
      givenName: "Aria",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+14155550100")]
    )
    let first = Contact(deviceContact: cn, devicePhoneNumber: cn.phoneNumbers[0])
    let second = Contact(deviceContact: cn, devicePhoneNumber: cn.phoneNumbers[0])
    #expect(first.id == second.id)
  }

  @Test func alreadyFormattedContactDoesNotNeedFormatting() {
    let contact = makeContact(phoneNumber: "+1 415-555-0100")

    #expect(contact.hasValidPhoneNumber)
    #expect(!contact.needsFormatting())
    #expect(contact.formattedPhoneNumberIfNeeded() == nil)
  }

  @Test func contactNameUsesFullNameAndFallsBackToUnknown() {
    let named = makeContact(givenName: "Alice", familyName: "", phoneNumber: "+14155550100")
    #expect(named.name == "Alice")

    let unnamed = makeContact(givenName: "", familyName: "", phoneNumber: "+14155550100")
    #expect(unnamed.name == "Unknown name")
  }

  @Test func phoneNumberLabelReturnsLocalizedValueOrEmpty() {
    let mobile = makeContact(phoneNumber: "+14155550100", label: CNLabelPhoneNumberMobile)
    let expectedLocalized = CNLabeledValue<CNPhoneNumber>.localizedString(
      forLabel: CNLabelPhoneNumberMobile
    )
    #expect(mobile.phoneNumberLabel == expectedLocalized)

    let unlabeled = makeContact(phoneNumber: "+14155550100", label: nil)
    #expect(unlabeled.phoneNumberLabel.isEmpty)
  }

  @Test func isCheckedDefaultsToTrueAndRespectsInitialValue() {
    let defaultChecked = makeContact(phoneNumber: "+14155550100")
    #expect(defaultChecked.isChecked)

    let unchecked = makeContact(phoneNumber: "+14155550100", isChecked: false)
    #expect(!unchecked.isChecked)
  }

  @Test(arguments: [
    ("Aria Lin", "AL"),
    ("Alice", "A"),
    ("Mary Jane Watson", "MW"),
    ("Unknown name", "#"),
    ("", "#"),
    ("   ", "#"),
    ("...", "#"),
  ])
  func makeInitialsExtractsExpectedMonogram(fullName: String, expected: String) {
    #expect(Contact.makeInitials(from: fullName) == expected)
  }

  @Test func avatarColorIndexIsDeterministicAndWithinPaletteBounds() {
    let first = Contact.makeAvatarColorIndex(for: "Aria Lin")
    let second = Contact.makeAvatarColorIndex(for: "Aria Lin")

    #expect(first == second)
    #expect(first >= 0)
    #expect(first < Contact.avatarPaletteCount)
  }
}

// MARK: - ContactStoreService Tests

@Suite("ContactStoreService Tests")
struct ContactStoreServiceTests {
  @Test func makeUpdatedContactReplacesTargetPhoneNumberAndPreservesOthers() {
    let cnContact = makeCNContact(
      givenName: "Alice",
      phoneNumbers: [
        (label: CNLabelHome, value: "+14155550100"),
        (label: CNLabelWork, value: "+14155550199"),
      ]
    )

    let updated = ContactStoreService.makeUpdatedContact(
      from: cnContact,
      replacing: cnContact.phoneNumbers[1],
      with: "+1 415-555-0199"
    )

    #expect(updated != nil)
    #expect(updated?.phoneNumbers.count == 2)
    #expect(updated?.phoneNumbers[0].value.stringValue == "+14155550100")
    #expect(updated?.phoneNumbers[0].label == CNLabelHome)
    #expect(updated?.phoneNumbers[1].value.stringValue == "+1 415-555-0199")
    #expect(updated?.phoneNumbers[1].label == CNLabelWork)
  }

  @Test func makeUpdatedContactReturnsNilWhenPhoneNumberNotFound() {
    let cnContact = makeCNContact(
      givenName: "Alice",
      phoneNumbers: [(label: CNLabelHome, value: "+14155550100")]
    )
    let missingPhoneNumber = CNLabeledValue(
      label: CNLabelWork,
      value: CNPhoneNumber(stringValue: "+14155559999")
    )

    let updated = ContactStoreService.makeUpdatedContact(
      from: cnContact,
      replacing: missingPhoneNumber,
      with: "+1 415-555-9999"
    )

    #expect(updated == nil)
  }

  @Test func makeUpdatedContactPreservesLabeledValueIdentifierAndHandlesEmptyReplacements() {
    let cnContact = makeCNContact(
      givenName: "Alice",
      phoneNumbers: [(label: CNLabelHome, value: "+14155550100")]
    )
    let originalIdentifier = cnContact.phoneNumbers[0].identifier

    let updated = ContactStoreService.makeUpdatedContact(
      from: cnContact,
      replacing: cnContact.phoneNumbers[0],
      with: "+1 415-555-0100"
    )

    #expect(updated?.phoneNumbers[0].identifier == originalIdentifier)
    #expect(updated?.phoneNumbers[0].label == CNLabelHome)
    #expect(updated?.phoneNumbers[0].value.stringValue == "+1 415-555-0100")

    let emptyResult = ContactStoreService.makeUpdatedContact(
      from: cnContact,
      replacing: []
    )
    #expect(emptyResult == nil)
  }

  @Test func makeUpdatedContactsBatchesMultiplePhoneNumbersForSameCNContact() {
    let sharedCNContact = makeCNContact(
      givenName: "Daniel",
      familyName: "Higgins",
      phoneNumbers: [
        (label: CNLabelHome, value: "+14085551111"),
        (label: CNLabelPhoneNumberMobile, value: "+14085552222"),
        (label: CNLabelWork, value: "+14085553333"),
      ]
    )
    let separateCNContact = makeCNContact(
      givenName: "Anna",
      familyName: "Haro",
      phoneNumbers: [(label: CNLabelHome, value: "+14155554444")]
    )

    // Update two of Daniel's three numbers and Anna's single number; Daniel's work number stays untouched.
    let danielHome = Contact(
      deviceContact: sharedCNContact,
      devicePhoneNumber: sharedCNContact.phoneNumbers[0]
    )
    let annaHome = Contact(
      deviceContact: separateCNContact,
      devicePhoneNumber: separateCNContact.phoneNumbers[0]
    )
    let danielMobile = Contact(
      deviceContact: sharedCNContact,
      devicePhoneNumber: sharedCNContact.phoneNumbers[1]
    )

    let updated = ContactStoreService.makeUpdatedContacts(
      from: [danielHome, annaHome, danielMobile]
    )

    #expect(updated.count == 2)
    #expect(updated[0].name == "Daniel Higgins")
    #expect(updated[0].mutableContact.identifier == sharedCNContact.identifier)
    #expect(updated[0].mutableContact.phoneNumbers.count == 3)
    #expect(updated[0].mutableContact.phoneNumbers[0].value.stringValue == "+1 408-555-1111")
    #expect(
      updated[0].mutableContact.phoneNumbers[0].identifier == sharedCNContact.phoneNumbers[0].identifier
    )
    #expect(updated[0].mutableContact.phoneNumbers[1].value.stringValue == "+1 408-555-2222")
    #expect(
      updated[0].mutableContact.phoneNumbers[1].identifier == sharedCNContact.phoneNumbers[1].identifier
    )
    #expect(updated[0].mutableContact.phoneNumbers[2].value.stringValue == "+14085553333")
    #expect(updated[0].mutableContact.phoneNumbers[2].label == CNLabelWork)

    #expect(updated[1].name == "Anna Haro")
    #expect(updated[1].mutableContact.identifier == separateCNContact.identifier)
    #expect(updated[1].mutableContact.phoneNumbers[0].value.stringValue == "+1 415-555-4444")
  }

  @Test func copyBulkMergedFieldsCopiesAvailablePropertiesSafely() {
    let source = CNMutableContact()
    source.givenName = "Elena"
    source.familyName = "Rostova"
    source.organizationName = "Clean Dial"
    source.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0188"))
    ]

    let target = CNMutableContact()
    target.givenName = "Old"
    ContactStoreService.copyBulkMergedFields(from: source, to: target)

    #expect(target.givenName == "Elena")
    #expect(target.familyName == "Rostova")
    #expect(target.organizationName == "Clean Dial")
    #expect(target.phoneNumbers.first?.value.stringValue == "+1 415-555-0188")
  }
}

// MARK: - ContactListViewModel Tests

@Suite("ContactListViewModel Tests")
@MainActor
struct ContactListViewModelTests {
  @Test func getContactsPartitionsAndSortsWhenAuthorized() async {
    let store = MockContactStore()
    store.status = .authorized
    store.contactsToStream = [
      makeContact(givenName: "Zoe", phoneNumber: "+14155550101"),
      makeContact(givenName: "Bob", phoneNumber: "invalid-1"),
      makeContact(givenName: "Alice", phoneNumber: "+14155550102"),
      makeContact(givenName: "Aaron", phoneNumber: "invalid-2"),
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(viewModel.validContacts.map(\.name) == ["Alice", "Zoe"])
    #expect(viewModel.invalidContacts.map(\.name) == ["Aaron", "Bob"])
    #expect(store.requestAccessCallCount == 0)
    #expect(store.fetchCallCount == 1)
  }

  @Test
  @available(iOS 18.0, *)
  func getContactsFetchesWhenLimited() async {
    let store = MockContactStore()
    store.status = .limited
    store.contactsToStream = [makeContact(givenName: "Alice", phoneNumber: "+14155550100")]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(viewModel.validContacts.count == 1)
    #expect(store.fetchCallCount == 1)
  }

  @Test func getContactsRequestsAccessWhenNotDeterminedAndFetchesIfGranted() async {
    let store = MockContactStore()
    store.status = .notDetermined
    store.requestAccessResult = .success(true)
    store.contactsToStream = [makeContact(givenName: "Alice", phoneNumber: "+14155550100")]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(store.requestAccessCallCount == 1)
    #expect(store.fetchCallCount == 1)
    #expect(viewModel.validContacts.count == 1)
  }

  @Test func getContactsSkipsFetchWhenNotDeterminedAndAccessDenied() async {
    let store = MockContactStore()
    store.status = .notDetermined
    store.requestAccessResult = .success(false)
    store.contactsToStream = [makeContact(givenName: "Alice", phoneNumber: "+14155550100")]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(store.requestAccessCallCount == 1)
    #expect(store.fetchCallCount == 0)
    #expect(viewModel.validContacts.isEmpty)
  }

  @Test func getContactsHandlesRequestAccessErrorGracefully() async {
    enum SampleError: Error { case failed }

    let store = MockContactStore()
    store.status = .notDetermined
    store.requestAccessResult = .failure(SampleError.failed)

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(store.requestAccessCallCount == 1)
    #expect(store.fetchCallCount == 0)
    #expect(viewModel.validContacts.isEmpty)
  }

  @Test(arguments: [CNAuthorizationStatus.denied, CNAuthorizationStatus.restricted])
  func getContactsDoesNotFetchWhenUnauthorized(status: CNAuthorizationStatus) async {
    let store = MockContactStore()
    store.status = status
    store.contactsToStream = [makeContact(givenName: "Alice", phoneNumber: "+14155550100")]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(store.requestAccessCallCount == 0)
    #expect(store.fetchCallCount == 0)
    #expect(viewModel.validContacts.isEmpty)
  }

  @Test(arguments: [0, 5, 12])
  func getContactsHandlesBatchBoundariesAndRemainder(totalContacts: Int) async {
    let store = MockContactStore()
    store.status = .authorized
    store.contactsToStream = (0..<totalContacts).map { index in
      let isValid = index.isMultiple(of: 2)
      let number: String
      if isValid {
        number = "+141555501\(String(format: "%02d", index))"
      } else {
        number = "bad-\(index)"
      }

      return makeContact(givenName: String(format: "User%02d", index), phoneNumber: number)
    }

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      batchSize: 5,
      loadOnInit: false
    )

    await viewModel.getContacts()

    let expectedValid = (0..<totalContacts).filter { $0.isMultiple(of: 2) }.count
    let expectedInvalid = totalContacts - expectedValid
    #expect(viewModel.validContacts.count == expectedValid)
    #expect(viewModel.invalidContacts.count == expectedInvalid)
    #expect(viewModel.validContacts.map(\.name) == viewModel.validContacts.map(\.name).sorted())
    #expect(
      viewModel.invalidContacts.map(\.name) == viewModel.invalidContacts.map(\.name).sorted()
    )
  }

  @Test func getContactsPreventsConcurrentFetches() async {
    let store = MockContactStore()
    store.status = .authorized
    store.streamDelayNanoseconds = 50_000_000
    store.contactsToStream = [makeContact(givenName: "Alice", phoneNumber: "+14155550100")]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    async let firstFetch: Void = viewModel.getContacts()
    async let secondFetch: Void = viewModel.getContacts()
    _ = await (firstFetch, secondFetch)

    #expect(store.fetchCallCount == 1)
  }

  @Test func anyContactNeedsFormattingDetectsUnformattedNumbers() {
    let viewModel = ContactListViewModel(
      contactStore: MockContactStore(),
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )
    viewModel.validContacts = [makeContact(phoneNumber: "+1 415-555-0100")]
    #expect(!viewModel.anyContactNeedsFormatting())

    viewModel.validContacts = [makeContact(phoneNumber: "+14155550100")]
    #expect(viewModel.anyContactNeedsFormatting())
  }

  @Test func saveContactsSavesOnlyCheckedContactsNeedingFormattingAndRefreshes() async {
    let store = MockContactStore()

    let checkedNeedsFormatting = makeContact(
      givenName: "Alice",
      phoneNumber: "+14155550100",
      isChecked: true
    )
    let uncheckedNeedsFormatting = makeContact(
      givenName: "Bob",
      phoneNumber: "+14155550101",
      isChecked: false
    )
    let alreadyFormatted = makeContact(
      givenName: "Charlie",
      phoneNumber: "+1 415-555-0102",
      isChecked: true
    )

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )
    viewModel.validContacts = [
      checkedNeedsFormatting,
      uncheckedNeedsFormatting,
      alreadyFormatted,
    ]

    await viewModel.saveContacts()

    #expect(store.savedBatches.count == 1)
    #expect(store.savedBatches[0].map(\.name) == ["Alice"])
    #expect(store.fetchCallCount == 1)
  }

  @Test func saveContactsSkipsWhenNoContactsNeedFormatting() async {
    let store = MockContactStore()

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )
    viewModel.validContacts = [makeContact(phoneNumber: "+1 415-555-0100")]

    await viewModel.saveContacts()

    #expect(store.savedBatches.isEmpty)
    #expect(store.fetchCallCount == 0)
  }

  @Test func saveContactsSkipsWhenNeedingFormattingContactsAreUnchecked() async {
    let store = MockContactStore()

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )
    viewModel.validContacts = [
      makeContact(phoneNumber: "+14155550100", isChecked: false)
    ]

    await viewModel.saveContacts()

    #expect(store.savedBatches.isEmpty)
    #expect(store.fetchCallCount == 0)
  }

  @Test func inlineCategoryCountsAndBulkSelectionRespondToToggles() {
    let viewModel = ContactListViewModel(
      contactStore: MockContactStore(),
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )
    let first = makeContact(givenName: "Alice", phoneNumber: "+14155550100")
    let second = makeContact(givenName: "Bob", phoneNumber: "+14155550101")
    let alreadyFormatted = makeContact(givenName: "Charlie", phoneNumber: "+1 415-555-0102")
    let invalid = makeContact(givenName: "Gate", phoneNumber: "#4829*")

    viewModel.validContacts = [first, second, alreadyFormatted]
    viewModel.invalidContacts = [invalid]

    #expect(viewModel.selectedCategory == .formatNumbers)
    #expect(viewModel.count(for: .formatNumbers) == 2)
    #expect(viewModel.count(for: .invalidContacts) == 1)
    #expect(viewModel.contactsNeedingFormatting.map(\.name) == ["Alice", "Bob"])
    #expect(viewModel.selectedFormatCount == 2)
    #expect(viewModel.allPendingContactsSelected)
    #expect(viewModel.addressBookHealth.totalContacts == 4)
    #expect(viewModel.addressBookHealth.issueCount == 3)

    viewModel.toggleSelection(for: first.id)
    #expect(viewModel.selectedFormatCount == 1)
    #expect(!viewModel.allPendingContactsSelected)

    viewModel.setAllPendingContactsChecked(false)
    #expect(viewModel.selectedFormatCount == 0)
    #expect(!viewModel.allPendingContactsSelected)

    viewModel.setAllPendingContactsChecked(true)
    #expect(viewModel.selectedFormatCount == 2)
    #expect(viewModel.allPendingContactsSelected)
  }

  @Test func countryCodesFlowPartitionsExclusivelyResolvesAmbiguityAndSaves() async {
    let store = MockContactStore()
    let prefs = makeIsolatedPreferences(defaultRegion: "US")

    // Address book has explicit US (+1), India (+91), and Singapore (+65) contacts so pool = {US, IN, SG}.
    store.contactsToStream = [
      makeContact(givenName: "ExistingUS", phoneNumber: "+14155550100"),
      makeContact(givenName: "ExistingIN", phoneNumber: "+919820011223"),
      makeContact(givenName: "ExistingSG", phoneNumber: "+6591112222"),
      makeContact(givenName: "UnambiguousIN", phoneNumber: "9810123456"),
      makeContact(givenName: "UnambiguousSG", phoneNumber: "91234567"),
      makeContact(givenName: "AmbiguousOverlap", phoneNumber: "9727072587"),
      makeContact(givenName: "BrokenCode", phoneNumber: "#4829*"),
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: prefs,
      loadOnInit: false
    )

    await viewModel.getContacts()

    // Numbers without '+' go exclusively to countryCodeItems (or invalidContacts), never validContacts.
    #expect(viewModel.validContacts.count == 3)
    #expect(viewModel.countryCodeItems.count == 3)
    #expect(viewModel.invalidContacts.map(\.name) == ["BrokenCode"])
    #expect(viewModel.count(for: .countryCodes) == 3)

    // Unambiguous matches are Ready to Add (checked by default); bare 9727072587 is Needs Review (unchecked).
    #expect(
      viewModel.readyCountryCodeItems.map(\.contact.name) == ["UnambiguousIN", "UnambiguousSG"]
    )
    #expect(viewModel.needsReviewCountryCodeItems.map(\.contact.name) == ["AmbiguousOverlap"])
    #expect(viewModel.selectedCountryCodeCount == 2)

    let ambiguousItem = try! #require(viewModel.needsReviewCountryCodeItems.first)
    #expect(!ambiguousItem.isChecked)
    #expect(ambiguousItem.candidates.map(\.regionCode).contains("US"))
    #expect(ambiguousItem.candidates.map(\.regionCode).contains("IN"))

    // Ambiguous Needs Review items cannot be checked via toggleCountryCodeSelection before picking a country.
    viewModel.toggleCountryCodeSelection(for: ambiguousItem.id)
    #expect(!viewModel.countryCodeItems.first(where: { $0.id == ambiguousItem.id })!.isChecked)

    // 1-tap selection of IN resolves Needs Review and checks the row;
    // selecting an incompatible country surfaces an error without corrupting valid items.
    let unambiguousINItem = try! #require(
      viewModel.readyCountryCodeItems.first(where: { $0.contact.name == "UnambiguousIN" })
    )
    viewModel.selectCountryCode("US", for: unambiguousINItem.id)
    #expect(viewModel.operationErrorMessage != nil)
    viewModel.operationErrorMessage = nil

    viewModel.selectCountryCode("IN", for: ambiguousItem.id)
    #expect(viewModel.needsReviewCountryCodeItems.isEmpty)
    #expect(viewModel.selectedCountryCodeCount == 3)

    await viewModel.saveCountryCodes()

    #expect(store.savedPhoneUpdates.count == 1)
    let savedNumbers = Dictionary(
      uniqueKeysWithValues: store.savedPhoneUpdates[0].map {
        ($0.contact.name, $0.replacementPhoneNumber)
      }
    )
    #expect(savedNumbers["AmbiguousOverlap"] == "+91 97270 72587")
    #expect(savedNumbers["UnambiguousIN"] == "+91 98101 23456")
    #expect(savedNumbers["UnambiguousSG"] == "+65 9123 4567")

    // Postal addresses on 0-phone contacts also contribute to the detected country pool.
    let phonelessOnlyStore = MockContactStore()
    phonelessOnlyStore.contactsToStream = [
      makeContact(givenName: "BareSG", phoneNumber: "91234567")
    ]
    phonelessOnlyStore.phonelessContactsToStream = [
      makeCNContact(
        givenName: "Marina Office",
        postalCountries: [(isoCode: "SG", countryName: "Singapore")],
        emails: ["office@marina.sg"]
      )
    ]
    let phonelessPoolVM = ContactListViewModel(
      contactStore: phonelessOnlyStore,
      preferences: makeIsolatedPreferences(defaultRegion: "US"),
      loadOnInit: false
    )
    await phonelessPoolVM.getContacts()
    #expect(phonelessPoolVM.countryProfile.regionCounts["SG"] == 1)
    #expect(phonelessPoolVM.activeCountryRegionCodes.contains("SG"))
    #expect(phonelessPoolVM.readyCountryCodeItems.first?.selectedCandidate.e164 == "+6591234567")
  }

  @Test func duplicatesFlowIngestsZeroPhoneCardsAndMergesSelectedOrSingleGroups() async {
    let store = MockContactStore()
    let prefs = makeIsolatedPreferences(defaultRegion: "US")

    store.contactsToStream = [
      makeContact(givenName: "Aria", familyName: "Lin", phoneNumber: "+1 415-555-0190"),
      makeContact(givenName: "Aria", familyName: "Lin", phoneNumber: "(415) 555-0190"),
      makeContact(givenName: "Maya", familyName: "Patel", phoneNumber: "+1 415-555-0144"),
    ]
    store.phonelessContactsToStream = [
      makeCNContact(
        givenName: "Maya",
        familyName: "Patel",
        emails: ["maya@studio.io"]
      )
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: prefs,
      loadOnInit: false
    )

    await viewModel.getContacts()

    #expect(viewModel.anyDuplicateGroups())
    #expect(viewModel.count(for: .duplicates) == 2)
    #expect(viewModel.readyDuplicateGroups.count == 1)
    #expect(viewModel.needsReviewDuplicateGroups.count == 1)
    #expect(viewModel.selectedDuplicateGroupCount == 1)
    #expect(viewModel.allReadyDuplicateGroupsSelected)
    #expect(viewModel.addressBookHealth.duplicateGroupCount == 2)

    viewModel.setAllReadyDuplicateGroupsChecked(false)
    #expect(viewModel.selectedDuplicateGroupCount == 0)
    #expect(!viewModel.allReadyDuplicateGroupsSelected)

    let readyID = try! #require(viewModel.readyDuplicateGroups.first?.id)
    let reviewID = try! #require(viewModel.needsReviewDuplicateGroups.first?.id)

    viewModel.toggleDuplicateGroupSelection(for: readyID)
    #expect(viewModel.selectedDuplicateGroupCount == 1)

    await viewModel.mergeSelectedDuplicates()
    #expect(store.mergedOperationBatches.count == 1)
    #expect(store.mergedOperationBatches[0].count == 1)

    await viewModel.mergeSingleDuplicateGroup(id: reviewID)
    #expect(store.mergedOperationBatches.count == 2)
    #expect(store.mergedOperationBatches[1].count == 1)
  }

  @Test func reloadPreservesUserSelectionsOverridesClearsOnRevocationAndReportsSaveErrors() async {
    let store = MockContactStore()
    let prefs = makeIsolatedPreferences(defaultRegion: "US")

    let alice = makeContact(givenName: "alice", phoneNumber: "+14155550101")
    let elodie = makeContact(givenName: "Élodie", phoneNumber: "+14155550102")
    let zoe = makeContact(givenName: "Zoe", phoneNumber: "+14155550103")
    let bareSG = makeContact(givenName: "Ben", phoneNumber: "91234567")

    store.contactsToStream = [zoe, elodie, alice, bareSG]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: prefs,
      loadOnInit: false
    )

    await viewModel.getContacts()

    // Case-insensitive locale-aware sorting places "alice" and "Élodie" before "Zoe".
    #expect(viewModel.validContacts.map(\.name) == ["alice", "Élodie", "Zoe"])

    // Uncheck "alice" and reload -> remains unchecked thanks to deterministic Contact.id.
    viewModel.toggleSelection(for: alice.id)
    #expect(viewModel.selectedFormatCount == 2)

    await viewModel.getContacts()
    let reloadedAlice = try! #require(viewModel.validContacts.first(where: { $0.id == alice.id }))
    #expect(!reloadedAlice.isChecked)

    // Simulate 100% read-only account failure -> sets operationErrorMessage and pushes no undo entry.
    store.simulatedSaveResult = SaveOperationResult(succeededCount: 0, failedCount: 2)
    await viewModel.saveContacts()
    #expect(viewModel.operationErrorMessage != nil)
    #expect(!viewModel.canUndo)

    // Revoking authorization clears cached contacts from memory.
    store.status = .denied
    await viewModel.getContacts()
    #expect(viewModel.validContacts.isEmpty)
    #expect(viewModel.invalidContacts.isEmpty)
  }

  @Test func prepareContactForDetailViewHandlesHydratedAndDeletedContactsSafely() async {
    let store = MockContactStore()
    let invalid = makeContact(givenName: "Broken", phoneNumber: "#4829*")
    store.contactsToStream = [invalid]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(),
      loadOnInit: false
    )

    let hydrated = viewModel.prepareContactForDetailView(invalid)
    #expect(hydrated?.identifier == invalid.deviceContact.identifier)
    #expect(viewModel.operationErrorMessage == nil)

    store.simulateMissingDetailContact = true
    let missing = viewModel.prepareContactForDetailView(invalid)
    #expect(missing == nil)
    #expect(viewModel.operationErrorMessage != nil)
  }

  @Test func externalPhoneEditInvalidatesStaleOverrideAndPartialSaveKeepsFailedOverride() async {
    let store = MockContactStore()
    let prefs = makeIsolatedPreferences(defaultRegion: "US")

    let refIN = makeContact(givenName: "RefIN", phoneNumber: "+919820011223")
    let priyaCN = makeCNContact(
      givenName: "Priya",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "9727072587")]
    )
    let priyaOriginal = Contact(
      deviceContact: priyaCN,
      devicePhoneNumber: priyaCN.phoneNumbers[0]
    )
    let rohanOriginal = makeContact(givenName: "Rohan", phoneNumber: "9256997548")
    store.contactsToStream = [refIN, priyaOriginal, rohanOriginal]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: prefs,
      loadOnInit: false
    )
    await viewModel.getContacts()

    // User manually selects IN (+91) on Priya's ambiguous "9727072587".
    viewModel.selectCountryCode("IN", for: priyaOriginal.id)
    #expect(
      viewModel.countryCodeItems.first(where: { $0.id == priyaOriginal.id })?
        .selectedCandidate.e164 == "+919727072587"
    )

    // Simulate partial save failure (Rohan succeeded and became +1, Priya failed in read-only account).
    store.simulatedSaveResult = SaveOperationResult(succeededCount: 1, failedCount: 1)
    let rohanSaved = makeContact(givenName: "Rohan", phoneNumber: "+1 925-699-7548")
    store.contactsToStream = [refIN, priyaOriginal, rohanSaved]
    await viewModel.saveCountryCodes()

    // Priya's failed item retains her manual IN (+91) override and checked state!
    let priyaAfterPartialFail = try! #require(
      viewModel.countryCodeItems.first(where: { $0.id == priyaOriginal.id })
    )
    #expect(priyaAfterPartialFail.isUserOverridden)
    #expect(priyaAfterPartialFail.isChecked)
    #expect(priyaAfterPartialFail.selectedCandidate.regionCode == "IN")

    // Now simulate Priya's existing CNLabeledValue being edited externally to a new number "9810123456"
    // (preserving CNLabeledValue.identifier and Contact.id).
    let editedMutable = priyaCN.mutableCopy() as! CNMutableContact
    editedMutable.phoneNumbers[0] = priyaCN.phoneNumbers[0].settingValue(
      CNPhoneNumber(stringValue: "9810123456")
    )
    let editedCN = editedMutable.copy() as! CNContact
    let priyaEdited = Contact(
      deviceContact: editedCN,
      devicePhoneNumber: editedCN.phoneNumbers[0]
    )
    #expect(priyaEdited.id == priyaOriginal.id)

    store.contactsToStream = [refIN, priyaEdited, rohanSaved]
    await viewModel.getContacts()

    // Stale "+919727072587" override is discarded; new number "9810123456" resolves cleanly to "+919810123456"!
    let priyaReloaded = try! #require(
      viewModel.countryCodeItems.first(where: { $0.id == priyaEdited.id })
    )
    #expect(!priyaReloaded.isUserOverridden)
    #expect(priyaReloaded.selectedCandidate.e164 == "+919810123456")
  }

  @Test func midFetchRegionChangeAndQueuedPostEditReloadPublishLatestState() async {
    let store = MockContactStore()
    store.status = .authorized
    store.streamDelayNanoseconds = 60_000_000
    store.contactsToStream = [
      makeContact(givenName: "LocalTenDigit", phoneNumber: "9810123456")
    ]

    let viewModel = ContactListViewModel(
      contactStore: store,
      preferences: makeIsolatedPreferences(defaultRegion: "US"),
      loadOnInit: false
    )

    let initialTask = Task {
      await viewModel.getContacts()
    }
    try? await Task.sleep(nanoseconds: 15_000_000)

    // Change Default Country to IN while initial scan is still streaming (caches are still empty).
    viewModel.setDefaultCountryRegionCode("IN")
    await initialTask.value

    #expect(viewModel.defaultCountryRegionCode == "IN")
    #expect(viewModel.countryCodeItems.first?.selectedCandidate.regionCode == "IN")
    #expect(viewModel.countryCodeItems.first?.confidence == .high)

    // Queue a post-edit reload while a passive fetch is in flight; confirm a second pass executes
    // and picks up the newly added contact!
    store.streamDelayNanoseconds = 60_000_000
    let passiveFetch = Task {
      await viewModel.getContacts()
    }
    try? await Task.sleep(nanoseconds: 15_000_000)
    store.contactsToStream = [
      makeContact(givenName: "LocalTenDigit", phoneNumber: "9810123456"),
      makeContact(givenName: "RepairedContact", phoneNumber: "+1 415-555-0199"),
    ]
    await viewModel.reloadContactsAfterChange()
    await passiveFetch.value

    #expect(viewModel.validContacts.map(\.name) == ["RepairedContact"])

    // Cancelling an in-flight scan and immediately starting an uncancelled fetch during wind-down
    // starts a fresh scan rather than returning empty from the cancelled loop.
    let cancelledFetch = Task {
      await viewModel.getContacts()
    }
    try? await Task.sleep(nanoseconds: 10_000_000)
    cancelledFetch.cancel()

    store.contactsToStream = [
      makeContact(givenName: "AfterCancel", phoneNumber: "+1 415-555-0188")
    ]
    await viewModel.getContacts()
    #expect(viewModel.validContacts.map(\.name) == ["AfterCancel"])

    // Default initialization is side-effect-free so SwiftUI @State re-evaluations never spawn leaked
    // background scans; loadInitialContactsIfNeeded() scans once on view appearance.
    let lazyStore = MockContactStore()
    lazyStore.contactsToStream = [
      makeContact(givenName: "MountedOnce", phoneNumber: "+1 415-555-0177")
    ]
    let lazyVM = ContactListViewModel(
      contactStore: lazyStore,
      preferences: makeIsolatedPreferences(defaultRegion: "US")
    )
    try? await Task.sleep(nanoseconds: 15_000_000)
    #expect(lazyStore.fetchCallCount == 0)

    await lazyVM.loadInitialContactsIfNeeded()
    await lazyVM.loadInitialContactsIfNeeded()
    #expect(lazyStore.fetchCallCount == 1)
    #expect(lazyVM.validContacts.map(\.name) == ["MountedOnce"])

    // A manual country override applied after a background region re-evaluation snapshots overrides
    // rescues an out-of-pool contact instead of stranding it in invalidContacts.
    let overrideRaceStore = MockContactStore()
    let bareSGContact = makeContact(givenName: "OutOfPoolSG", phoneNumber: "91234567")
    overrideRaceStore.contactsToStream = [bareSGContact]
    let overrideRacePrefs = makeIsolatedPreferences(defaultRegion: "US")
    overrideRacePrefs.savePinnedRegionCodes(["SG"])
    let overrideRaceVM = ContactListViewModel(
      contactStore: overrideRaceStore,
      preferences: overrideRacePrefs
    )
    await overrideRaceVM.getContacts()
    #expect(overrideRaceVM.countryCodeItems.count == 1)

    overrideRaceVM.togglePinnedCountryRegionCode("SG")
    overrideRaceVM.selectCountryCode("SG", for: bareSGContact.id)
    let didCompleteEvaluations = await overrideRaceVM.awaitPendingEvaluations()
    #expect(didCompleteEvaluations)

    #expect(overrideRaceVM.invalidContacts.isEmpty)
    #expect(overrideRaceVM.countryCodeItems.first?.isUserOverridden == true)
    #expect(overrideRaceVM.countryCodeItems.first?.selectedCandidate.regionCode == "SG")
  }

  @Test func ratingBannerRequiresCompletedCleanupAndHighHealthAndPersistsDismissal() async {
    let store = MockContactStore()
    let prefs = makeIsolatedPreferences(defaultRegion: "US")
    let ignoredStore = IgnoredSuggestionsStore(userDefaults: prefs.userDefaults)

    // 1. Fresh install with an already 100%-clean address book never shows the rating banner.
    store.contactsToStream = (1...20).map { index in
      let suffix = String(format: "%04d", 100 + index)
      return makeContact(givenName: "Clean", familyName: "User\(index)", phoneNumber: "+1 415-555-\(suffix)")
    }

    let initialVM = ContactListViewModel(
      contactStore: store,
      preferences: prefs,
      ignoredStore: ignoredStore
    )
    await initialVM.getContacts()
    #expect(initialVM.addressBookHealth.percentage == 100)
    #expect(!initialVM.hasCompletedCleanupForRating)
    #expect(!initialVM.shouldShowRatingBanner)

    // 2. Completing a cleanup while post-save health is still below 95% records eligibility
    // without prematurely showing the banner.
    let unformattedToSave = makeContact(
      givenName: "Format",
      familyName: "Now",
      phoneNumber: "+14155550900"
    )
    let remainingCountryCode1 = makeContact(
      givenName: "Pending",
      familyName: "One",
      phoneNumber: "9256997548"
    )
    let remainingCountryCode2 = makeContact(
      givenName: "Pending",
      familyName: "Two",
      phoneNumber: "4155550142"
    )
    store.contactsToStream = [
      makeContact(givenName: "Clean", familyName: "One", phoneNumber: "+1 415-555-0101"),
      makeContact(givenName: "Clean", familyName: "Two", phoneNumber: "+1 415-555-0102"),
      unformattedToSave,
      remainingCountryCode1,
      remainingCountryCode2,
    ]
    await initialVM.getContacts()
    await initialVM.saveContacts()

    #expect(initialVM.hasCompletedCleanupForRating)
    #expect(initialVM.addressBookHealth.percentage < 95)
    #expect(!initialVM.shouldShowRatingBanner)

    // 3. Empty address book never shows the banner even after a completed cleanup.
    store.contactsToStream = []
    await initialVM.getContacts()
    #expect(!initialVM.shouldShowRatingBanner)

    // 4. Reaching >= 95% health (e.g. 95% with 1 invalid short code left, or 100% All Clean)
    // displays the banner.
    var nearCleanContacts = (1...19).map { index in
      let suffix = String(format: "%04d", 200 + index)
      return makeContact(givenName: "Clean", familyName: "Card\(index)", phoneNumber: "+1 415-555-\(suffix)")
    }
    nearCleanContacts.append(
      makeContact(givenName: "Carrier", familyName: "Support", phoneNumber: "*611")
    )
    store.contactsToStream = nearCleanContacts
    await initialVM.getContacts()
    #expect(initialVM.addressBookHealth.percentage == 95)
    #expect(initialVM.shouldShowRatingBanner)

    // 5. Dismissing hides the banner immediately and persists across sessions.
    initialVM.dismissRatingBanner()
    #expect(!initialVM.shouldShowRatingBanner)
    #expect(initialVM.isRatingBannerDismissed)

    let reloadedVM = ContactListViewModel(
      contactStore: store,
      preferences: prefs,
      ignoredStore: ignoredStore
    )
    await reloadedVM.getContacts()
    #expect(reloadedVM.hasCompletedCleanupForRating)
    #expect(reloadedVM.isRatingBannerDismissed)
    #expect(!reloadedVM.shouldShowRatingBanner)

    // 6. Tapping Rate on the banner (or Rate on the App Store in About) also dismisses permanently.
    let ratePrefs = makeIsolatedPreferences(defaultRegion: "US")
    RatingPromptStore.cleanDial(userDefaults: ratePrefs.userDefaults).recordCompletedEvent()
    let rateVM = ContactListViewModel(
      contactStore: store,
      preferences: ratePrefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: ratePrefs.userDefaults)
    )
    await rateVM.getContacts()
    #expect(rateVM.shouldShowRatingBanner)

    rateVM.recordRatingBannerRateTap()
    #expect(!rateVM.shouldShowRatingBanner)

    let aboutPrefs = makeIsolatedPreferences(defaultRegion: "US")
    let aboutRatingStore = RatingPromptStore.cleanDial(userDefaults: aboutPrefs.userDefaults)
    aboutRatingStore.recordCompletedEvent()
    let aboutVM = ContactListViewModel(
      contactStore: store,
      preferences: aboutPrefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: aboutPrefs.userDefaults)
    )
    await aboutVM.getContacts()
    #expect(aboutVM.shouldShowRatingBanner)

    aboutRatingStore.markDismissed()
    aboutVM.refreshRatingBannerState()
    #expect(!aboutVM.shouldShowRatingBanner)

    // 7. Existing users' legacy boolean UserDefaults keys remain honored without re-prompting.
    let legacyPrefs = makeIsolatedPreferences(defaultRegion: "US")
    legacyPrefs.userDefaults.set(true, forKey: "cleandial.rating.hasCompletedCleanup")
    legacyPrefs.userDefaults.set(false, forKey: "cleandial.rating.hasDismissedBanner")
    let legacyEligibleVM = ContactListViewModel(
      contactStore: store,
      preferences: legacyPrefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: legacyPrefs.userDefaults)
    )
    await legacyEligibleVM.getContacts()
    #expect(legacyEligibleVM.hasCompletedCleanupForRating)
    #expect(legacyEligibleVM.shouldShowRatingBanner)

    legacyPrefs.userDefaults.set(true, forKey: "cleandial.rating.hasDismissedBanner")
    let legacyDismissedVM = ContactListViewModel(
      contactStore: store,
      preferences: legacyPrefs,
      ignoredStore: IgnoredSuggestionsStore(userDefaults: legacyPrefs.userDefaults)
    )
    await legacyDismissedVM.getContacts()
    #expect(legacyDismissedVM.isRatingBannerDismissed)
    #expect(!legacyDismissedVM.shouldShowRatingBanner)
  }
}

// MARK: - Util & Supporting Types Tests

@Suite("Supporting Types Tests")
struct SupportingTypesTests {
  @Test func appVersionReturnsVersionFromBundle() {
    let bundle = MockBundle(infoDictionary: ["CFBundleShortVersionString": "1.2.3"])
    #expect(Util.appVersion(from: bundle) == "1.2.3")
  }

  @Test func appVersionFallsBackWhenMissing() {
    let emptyBundle = MockBundle(infoDictionary: [:])
    #expect(Util.appVersion(from: emptyBundle) == "Unknown Version")

    let nilBundle = MockBundle(infoDictionary: nil)
    #expect(Util.appVersion(from: nilBundle) == "Unknown Version")
  }

  @Test func appLinksProduceValidURLs() {
    #expect(AppLinks.github?.absoluteString == "https://github.com/fsareshwala/cleandial")
    #expect(
      AppLinks.githubIssues?.absoluteString
        == "https://github.com/fsareshwala/cleandial/issues"
    )
    #expect(AppLinks.appStore == DeveloperAppInfo.cleanDial.appStoreURL)
    #expect(
      AppLinks.appStore?.absoluteString
        == "https://apps.apple.com/us/app/clean-dial/id6745625133"
    )
    #expect(AppLinks.appStoreWriteReview == DeveloperAppInfo.cleanDial.writeReviewURL)
    #expect(
      AppLinks.appStoreWriteReview?.absoluteString
        == "https://apps.apple.com/us/app/clean-dial/id6745625133?action=write-review"
    )
  }

  @Test func otherAppsExcludesCleanDialAndIncludesForecashAndMontage() {
    let otherApps = DeveloperAppsCatalog.otherApps(
      excluding: DeveloperAppInfo.cleanDial.bundleIdentifier
    )
    #expect(otherApps.contains(.forecash))
    #expect(otherApps.contains(.montage))
    #expect(!otherApps.contains(.cleanDial))
    #expect(DeveloperAppInfo.forecash.iconUIImage != nil)
    #expect(
      DeveloperAppInfo.forecash.appStoreURL?.absoluteString
        == "https://apps.apple.com/us/app/forecash-bill-planner/id6747775439"
    )
  }

  @Test func sheetIdentifiersMatchRawValues() {
    #expect(Sheet.about.id == "about")
  }

  @Test func privacyPolicyContainsGitHubURL() {
    let policy = PrivacyPolicyView.policyText
    #expect(policy.contains(AppLinks.githubURLString))
    #expect(policy.contains(AppLinks.githubIssuesURLString))
    #expect(policy.contains("country-code inference"))
    #expect(policy.contains("invalid-number repair"))
    #expect(policy.contains("card polishing"))
    #expect(policy.contains("incomplete-card cleanup"))
    #expect(policy.contains("duplicate"))
    #expect(policy.contains("Limited Contacts Access"))
    #expect(policy.contains("Contact notes are never accessed"))
    #expect(policy.contains("UserDefaults"))
    #expect(policy.contains("SHA-256"))
    #expect(policy.contains(".vcf"))
    #expect(policy.contains("does not collect, transmit, store, or sell"))
    #expect(policy.contains("no background network requests"))
    #expect(policy.contains("DEBUG") == false)
  }

  @Test func privacyPolicyMatchesMarkdownSource() throws {
    let privacyURL = try #require(
      Bundle(for: MockBundle.self).url(forResource: "PRIVACY", withExtension: "md"),
      "PRIVACY.md must be bundled as a resource in cleandialTests"
    )
    let markdown = try String(contentsOf: privacyURL, encoding: .utf8)

    let rawBlocks = markdown
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .components(separatedBy: "\n\n")
    let titleBlock = try #require(rawBlocks.first)
    #expect(titleBlock == "# \(PrivacyPolicyView.title)")

    var renderedSections: [String] = []
    var pendingHeading: String?

    for block in rawBlocks.dropFirst() {
      let trimmedLines = block
        .components(separatedBy: .newlines)
        .map { line in
          line.trimmingCharacters(in: .whitespaces)
        }

      let normalized: String
      if let firstLine = trimmedLines.first, firstLine.hasPrefix("- ") {
        var bulletItems: [String] = []
        for line in trimmedLines {
          if line.hasPrefix("- ") {
            bulletItems.append("• \(line.dropFirst(2))")
          } else if !bulletItems.isEmpty {
            bulletItems[bulletItems.count - 1] += " \(line)"
          }
        }

        normalized = bulletItems.joined(separator: "\n")
      } else {
        normalized = trimmedLines.joined(separator: " ")
      }

      if normalized.hasPrefix("## ") {
        pendingHeading = "**\(normalized.dropFirst(3))**"
      } else if let heading = pendingHeading {
        renderedSections.append("\(heading)\n\(normalized)")
        pendingHeading = nil
      } else {
        renderedSections.append(normalized)
      }
    }

    #expect(pendingHeading == nil)
    #expect(renderedSections.joined(separator: "\n\n") == PrivacyPolicyView.policyText)
  }

  @Test func bundleInfoPlistIncludesContactsUsageDescription() {
    let info = Bundle.main.infoDictionary

    let usageDescription = info?["NSContactsUsageDescription"] as? String ?? ""
    #expect(usageDescription.contains("format phone numbers"))
    #expect(usageDescription.contains("country codes"))
    #expect(usageDescription.contains("repair invalid entries"))
    #expect(usageDescription.contains("polish"))
    #expect(usageDescription.contains("duplicate"))
    #expect(usageDescription.contains("export backups"))
  }

  @Test func appPrivacyManifestDeclaresUserDefaultsAndZeroCollectedData() throws {
    let manifestURL = try #require(
      Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
    )
    let data = try Data(contentsOf: manifestURL)
    let rawPlist = try PropertyListSerialization.propertyList(from: data, format: nil)
    let plist = try #require(rawPlist as? [String: Any])

    #expect(plist["NSPrivacyTracking"] as? Bool == false)
    let trackingDomains = try #require(plist["NSPrivacyTrackingDomains"] as? [String])
    #expect(trackingDomains.isEmpty)

    let accessedAPIs = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
    var declaredUserDefaultsReasons: [String] = []
    for entry in accessedAPIs {
      if entry["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults"
      {
        declaredUserDefaultsReasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
      }
    }

    #expect(declaredUserDefaultsReasons == ["CA92.1"])

    let collectedTypes = try #require(plist["NSPrivacyCollectedDataTypes"] as? [Any])
    #expect(collectedTypes.isEmpty)
  }

  @Test func addressBookHealthComputesPercentagesAndSummaryText() {
    let empty = AddressBookHealth(totalContacts: 0, pendingFormatCount: 0, invalidCount: 0)
    #expect(empty.percentage == 100)
    #expect(empty.isAllClean)
    #expect(empty.summaryText == "No phone numbers found")

    let phonelessOnly = AddressBookHealth(
      totalContacts: 0,
      totalContactCards: 10,
      pendingFormatCount: 0,
      invalidCount: 0
    )
    #expect(phonelessOnly.percentage == 100)
    #expect(phonelessOnly.summaryText == "10 contacts • All clean")

    let allClean = AddressBookHealth(totalContacts: 120, pendingFormatCount: 0, invalidCount: 0)
    #expect(allClean.percentage == 100)
    #expect(allClean.isAllClean)
    #expect(allClean.summaryText == "120 numbers • All clean")

    let almostClean = AddressBookHealth(totalContacts: 500, pendingFormatCount: 1, invalidCount: 0)
    #expect(almostClean.percentage == 99)
    #expect(!almostClean.isAllClean)
    #expect(almostClean.summaryText == "500 numbers • 1 item to review")

    let mixed = AddressBookHealth(
      totalContacts: 100,
      pendingFormatCount: 10,
      missingCountryCodeCount: 2,
      duplicateGroupCount: 2,
      invalidCount: 1
    )
    #expect(mixed.percentage == 85)
    #expect(mixed.issueCount == 15)
    #expect(mixed.cleanCount == 85)
    #expect(mixed.summaryText == "100 numbers • 15 items to review")

    let mostlyPhonelessWithOneCleanPhone = AddressBookHealth(
      totalContacts: 1,
      totalContactCards: 101,
      pendingFormatCount: 0,
      duplicateGroupCount: 1,
      invalidCount: 0
    )
    #expect(mostlyPhonelessWithOneCleanPhone.percentage == 99)
    #expect(
      mostlyPhonelessWithOneCleanPhone.summaryText == "1 number, 101 contacts • 1 item to review"
    )
  }

  @Test func cleanupCategoryMetadataCoversCurrentTools() {
    #expect(
      CleanupCategory.allCases == [
        .formatNumbers,
        .countryCodes,
        .duplicates,
        .invalidContacts,
        .cardPolish,
        .incompleteCards,
      ]
    )
    #expect(CleanupCategory.formatNumbers.title == "Format Numbers")
    #expect(CleanupCategory.countryCodes.title == "Country Codes")
    #expect(CleanupCategory.duplicates.title == "Duplicates")
    #expect(CleanupCategory.invalidContacts.title == "Invalid")
    #expect(CleanupCategory.cardPolish.title == "Card Polish")
    #expect(CleanupCategory.incompleteCards.title == "Incomplete")
  }

  @MainActor
  @Test func dashboardCardStyleAndRatingPromptMatchInsetGroupedCornerRadius() {
    #expect(DashboardCardStyle.cornerRadius == RatingPromptCardView.defaultCornerRadius)

    if #available(iOS 26.0, *) {
      #expect(DashboardCardStyle.cornerRadius == 26)
      #expect(RatingPromptCardView.defaultCornerRadius == 26)
      #expect(DashboardCardStyle.undoBannerCornerRadius == 26)
      #expect(DashboardCardStyle.undoBannerMinHeight == 52)
      #expect(DashboardCardStyle.accountFilterTopClearance == 10)
    } else {
      #expect(DashboardCardStyle.cornerRadius == 16)
      #expect(RatingPromptCardView.defaultCornerRadius == 16)
      #expect(DashboardCardStyle.undoBannerCornerRadius == 14)
      #expect(DashboardCardStyle.undoBannerMinHeight == 0)
      #expect(DashboardCardStyle.accountFilterTopClearance == 0)
    }

    let ratingCard = RatingPromptCardView(
      title: "Contacts looking clean!",
      message: "Rate Clean Dial.",
      onRate: {},
      onDismiss: {}
    )
    #expect(ratingCard.cornerRadius == DashboardCardStyle.cornerRadius)

    let containers = [
      ContactAccountContainer(id: "icloud", name: "iCloud", type: .cardDAV, contactCount: 42),
      ContactAccountContainer(id: "local", name: "On My Device", type: .local, contactCount: 10),
    ]
    let health = AddressBookHealth(totalContacts: 50, pendingFormatCount: 2, invalidCount: 0)

    let singleTileDashboard = List {
      Section {
        VStack(spacing: 12) {
          AccountFilterBar(
            containers: containers,
            selectedContainerID: nil,
            onSelectContainer: { _ in }
          )
          .padding(.top, DashboardCardStyle.accountFilterTopClearance)

          HealthSummaryCard(
            health: health,
            isLoading: false,
            hasCompletedInitialLoad: true
          )

          ratingCard

          SmartTileGrid(
            categories: [.formatNumbers],
            selectedCategory: .formatNumbers,
            countForCategory: { _ in 2 },
            onSelect: { _ in }
          )
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
      }
    }
    .listStyle(.insetGrouped)

    let singleController = UIHostingController(rootView: singleTileDashboard)
    singleController.loadViewIfNeeded()
    let singleSize = singleController.sizeThatFits(in: CGSize(width: 390, height: 700))
    #expect(singleSize.width > 0)
    #expect(singleSize.height > 0)

    let multiTileDashboard = List {
      Section {
        VStack(spacing: 12) {
          AccountFilterBar(
            containers: containers,
            selectedContainerID: nil,
            onSelectContainer: { _ in }
          )
          .padding(.top, DashboardCardStyle.accountFilterTopClearance)

          HealthSummaryCard(
            health: health,
            isLoading: false,
            hasCompletedInitialLoad: true
          )

          ratingCard

          SmartTileGrid(
            categories: [.formatNumbers, .duplicates],
            selectedCategory: .formatNumbers,
            countForCategory: { _ in 2 },
            onSelect: { _ in }
          )
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
      }
    }
    .listStyle(.insetGrouped)

    let multiController = UIHostingController(rootView: multiTileDashboard)
    multiController.loadViewIfNeeded()
    let multiSize = multiController.sizeThatFits(in: CGSize(width: 390, height: 700))
    #expect(multiSize.width > 0)
    #expect(multiSize.height > 0)
  }

  @MainActor
  private final class SizeBox {
    var size: CGSize = .zero
  }

  private struct SizeProbeView: View {
    let box: SizeBox

    var body: some View {
      GeometryReader { proxy in
        Color.clear
          .onAppear {
            box.size = proxy.size
          }
          .onChange(of: proxy.size) { _, newSize in
            box.size = newSize
          }
      }
    }
  }

  @MainActor
  @Test func aboutPrivacyBadgeAvoidsFormRowLabelGutter() {
    let aboutController = UIHostingController(rootView: AboutView())
    aboutController.loadViewIfNeeded()
    let aboutSize = aboutController.sizeThatFits(in: CGSize(width: 390, height: 700))
    #expect(aboutSize.width > 0)
    #expect(aboutSize.height > 0)

    let badgeController = UIHostingController(rootView: AboutView().privacyBadge.fixedSize())
    badgeController.loadViewIfNeeded()
    let badgeSize = badgeController.sizeThatFits(in: CGSize(width: 390, height: 100))

    let textController = UIHostingController(
      rootView: Text("100% On-Device")
        .font(.caption.weight(.semibold))
        .fixedSize()
    )
    textController.loadViewIfNeeded()
    let textSize = textController.sizeThatFits(in: CGSize(width: 390, height: 100))

    #expect(badgeSize.width > textSize.width)
    #expect(badgeSize.width - textSize.width <= 44)

    let inFormBox = SizeBox()
    let formLabelBox = SizeBox()
    let comparisonForm = Form {
      Section {
        VStack(spacing: 12) {
          AboutView().privacyBadge
            .background(SizeProbeView(box: inFormBox))

          Label("100% On-Device", systemImage: "lock.shield.fill")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(SizeProbeView(box: formLabelBox))
        }
        .frame(maxWidth: .infinity)
      }
    }

    let formController = UIHostingController(rootView: comparisonForm)
    let windowScene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first
    let window: UIWindow
    if let windowScene {
      window = UIWindow(windowScene: windowScene)
    } else {
      window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    }

    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    if window.bounds.isEmpty {
      window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
    }

    window.rootViewController = formController
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    formController.view.layoutIfNeeded()

    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    window.layoutIfNeeded()
    formController.view.layoutIfNeeded()

    #expect(inFormBox.size.width > 0)
    #expect(formLabelBox.size.width > 0)
    #expect(abs(inFormBox.size.width - badgeSize.width) < 1.0)
    #expect(formLabelBox.size.width > inFormBox.size.width + 8.0)
  }
}

// MARK: - Global Country Code Inference Tests

@Suite("Country Code Inference Tests")
struct CountryCodeInferenceTests {
  @Test func catalogResolvesFlagsCallingCodesAndCountryNames() {
    #expect(CountryCatalog.flagEmoji(for: "US") == "🇺🇸")
    #expect(CountryCatalog.flagEmoji(for: "IN") == "🇮🇳")
    #expect(CountryCatalog.callingCode(for: "SG") == 65)
    #expect(CountryCatalog.callingCode(for: "RO") == 40)
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "India") == "IN")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "USA") == "US")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "South Korea") == "KR")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "România") == "RO")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "Turkey") == "TR")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "Czech Republic") == "CZ")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "Macau") == "MO")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "Myanmar") == "MM")
    #expect(CountryCatalog.resolveRegionCode(fromCountryName: "Trinidad and Tobago") == "TT")
  }

  @Test func preferencesPersistDefaultAndPinnedRegionsInIsolatedDefaults() {
    let prefs = makeIsolatedPreferences(defaultRegion: nil)
    prefs.saveDefaultRegionCode("sg")
    prefs.savePinnedRegionCodes(["in", "au", "in", "INVALID"])

    #expect(prefs.loadDefaultRegionCode() == "SG")
    #expect(prefs.loadPinnedRegionCodes() == ["IN", "AU"])
  }

  @Test func explicitPlusAndDirectionalUnicodeWrappedPlusAreRecognized() {
    let plainPlus = makeContact(phoneNumber: "+1 925-699-7548")
    #expect(plainPlus.hasExplicitCountryCode)
    #expect(CountryCodeResolver.resolve(for: plainPlus, defaultRegionCode: "US") == nil)

    let bidiWrappedPlus = makeContact(phoneNumber: "\u{202A}+91 97270 72587\u{202C}")
    #expect(bidiWrappedPlus.hasExplicitCountryCode)
    #expect(bidiWrappedPlus.hasValidPhoneNumber)
    #expect(CountryCodeResolver.resolve(for: bidiWrappedPlus, defaultRegionCode: "US") == nil)
  }

  @Test(arguments: [
    ("US", "9256997548", ["US"], "US", "+19256997548"),
    ("US", "9810123456", ["IN"], "IN", "+919810123456"),
    ("US", "9987654321", ["IN"], "IN", "+919987654321"),
    ("US", "91234567", ["IN", "SG"], "SG", "+6591234567"),
    ("AU", "0412345678", ["US"], "AU", "+61412345678"),
    ("BR", "11987654321", ["US"], "BR", "+5511987654321"),
    ("CN", "13800138000", ["US"], "CN", "+8613800138000"),
    ("KR", "01012345678", ["US"], "KR", "+821012345678"),
    ("RO", "0722123456", ["US"], "RO", "+40722123456"),
  ])
  func strictValidationDisambiguatesGlobalNumberingPlansWithHighConfidence(
    defaultRegion: String,
    rawNumber: String,
    pinned: [String],
    expectedRegion: String,
    expectedE164: String
  ) {
    let contact = makeContact(phoneNumber: rawNumber)
    let resolution = CountryCodeResolver.resolve(
      for: contact,
      defaultRegionCode: defaultRegion,
      pinnedRegionCodes: pinned
    )

    let unwrapped = try! #require(resolution)
    #expect(unwrapped.confidence == .high)
    #expect(unwrapped.selectedCandidate.regionCode == expectedRegion)
    #expect(unwrapped.selectedCandidate.e164 == expectedE164)
  }

  @Test func overlappingTenDigitNumbersDisambiguateViaContactAndFormattingSignals() {
    let usAndIndiaPool = AddressBookCountryProfile.build(
      from: [
        makeContact(givenName: "RefUS", phoneNumber: "+14155550100"),
        makeContact(givenName: "RefIN", phoneNumber: "+919820011223"),
      ]
    )

    // 1. Bare 9727072587 with zero metadata is flagged Needs Review (not silently assigned US +1!)
    let bareOverlap = makeContact(givenName: "Bare", phoneNumber: "9727072587")
    let bareRes = try! #require(
      CountryCodeResolver.resolve(
        for: bareOverlap,
        defaultRegionCode: "US",
        profile: usAndIndiaPool
      )
    )
    #expect(bareRes.confidence == .needsReview)
    #expect(Set(bareRes.candidates.map(\.regionCode)) == ["US", "IN"])

    // 2. Indian 5+5 spacing ("97270 72587") -> High Confidence IN (+91)
    let indianFormatted = makeContact(givenName: "SpacedIN", phoneNumber: "97270 72587")
    let indianFmtRes = try! #require(
      CountryCodeResolver.resolve(
        for: indianFormatted,
        defaultRegionCode: "US",
        profile: usAndIndiaPool
      )
    )
    #expect(indianFmtRes.confidence == .high)
    #expect(indianFmtRes.selectedCandidate.regionCode == "IN")

    // 3. US 3-3-4 punctuation ("(925) 699-7548") -> High Confidence US (+1)
    let usFormatted = makeContact(givenName: "ParensUS", phoneNumber: "(925) 699-7548")
    let usFmtRes = try! #require(
      CountryCodeResolver.resolve(
        for: usFormatted,
        defaultRegionCode: "US",
        profile: usAndIndiaPool
      )
    )
    #expect(usFmtRes.confidence == .high)
    #expect(usFmtRes.selectedCandidate.regionCode == "US")

    // 4. Bare 9727072587 + Indian postal address -> High Confidence IN (+91)
    let cnWithIndianAddress = makeCNContact(
      givenName: "Priya",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "9727072587")],
      postalCountries: [(isoCode: "IN", countryName: "India")]
    )
    let contactWithAddress = Contact(
      deviceContact: cnWithIndianAddress,
      devicePhoneNumber: cnWithIndianAddress.phoneNumbers[0]
    )
    let addrRes = try! #require(
      CountryCodeResolver.resolve(
        for: contactWithAddress,
        defaultRegionCode: "US",
        profile: usAndIndiaPool
      )
    )
    #expect(addrRes.confidence == .high)
    #expect(addrRes.selectedCandidate.regionCode == "IN")

    // 5. Bare 9727072587 + sibling +91 phone number on the same CNContact -> High Confidence IN (+91)
    let cnWithSibling = makeCNContact(
      givenName: "Rohan",
      phoneNumbers: [
        (label: CNLabelWork, value: "+912240001234"),
        (label: CNLabelPhoneNumberMobile, value: "9727072587"),
      ]
    )
    let siblingExplicit = Contact(
      deviceContact: cnWithSibling,
      devicePhoneNumber: cnWithSibling.phoneNumbers[0]
    )
    let siblingBare = Contact(
      deviceContact: cnWithSibling,
      devicePhoneNumber: cnWithSibling.phoneNumbers[1]
    )
    let siblingProfile = AddressBookCountryProfile.build(
      from: [
        makeContact(givenName: "RefUS", phoneNumber: "+14155550100"),
        siblingExplicit,
        siblingBare,
      ]
    )
    let sibRes = try! #require(
      CountryCodeResolver.resolve(
        for: siblingBare,
        defaultRegionCode: "US",
        profile: siblingProfile
      )
    )
    #expect(sibRes.confidence == .high)
    #expect(sibRes.selectedCandidate.regionCode == "IN")

    // 6. Bare 9727072587 + Devanagari script & .in email -> High Confidence IN (+91)
    let cnWithScript = makeCNContact(
      givenName: "प्रिया",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "9727072587")],
      emails: ["priya@company.in"]
    )
    let scriptContact = Contact(
      deviceContact: cnWithScript,
      devicePhoneNumber: cnWithScript.phoneNumbers[0]
    )
    let scriptRes = try! #require(
      CountryCodeResolver.resolve(
        for: scriptContact,
        defaultRegionCode: "US",
        profile: usAndIndiaPool
      )
    )
    #expect(scriptRes.confidence == .high)
    #expect(scriptRes.selectedCandidate.regionCode == "IN")

    // 7. Address-book area-code / prefix affinity (East Bay 925 vs Gujarat 9727)
    let prefixProfile = AddressBookCountryProfile.build(
      from: [
        makeContact(givenName: "Bay1", phoneNumber: "+19255550111"),
        makeContact(givenName: "Bay2", phoneNumber: "+19255550112"),
        makeContact(givenName: "Guj1", phoneNumber: "+919727111222"),
        makeContact(givenName: "Guj2", phoneNumber: "+919727333444"),
      ]
    )
    let bayRes = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(givenName: "EastBayFriend", phoneNumber: "9256997548"),
        defaultRegionCode: "US",
        profile: prefixProfile
      )
    )
    #expect(bayRes.confidence == .high)
    #expect(bayRes.selectedCandidate.regionCode == "US")

    let gujRes = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(givenName: "GujaratFriend", phoneNumber: "9727072587"),
        defaultRegionCode: "US",
        profile: prefixProfile
      )
    )
    #expect(gujRes.confidence == .high)
    #expect(gujRes.selectedCandidate.regionCode == "IN")
  }

  @Test func sharedCallingCodeDoesNotTriggerFalseAmbiguityAndSpecialPrefixesWork() {
    // US (+1) and CA (+1) both in pool -> deduplicated by resulting E.164 (+14155550142)
    let usCaRes = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "4155550142"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["CA"]
      )
    )
    #expect(usCaRes.confidence == .high)
    #expect(usCaRes.selectedCandidate.e164 == "+14155550142")

    // ITU 00 IDD prefix and NANP 011 IDD prefix
    let idd00 = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "00 91 97270 72587"),
        defaultRegionCode: "RO"
      )
    )
    #expect(idd00.confidence == .high)
    #expect(idd00.selectedCandidate.e164 == "+919727072587")

    let idd011 = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "011 65 9123 4567"),
        defaultRegionCode: "US"
      )
    )
    #expect(idd011.confidence == .high)
    #expect(idd011.selectedCandidate.e164 == "+6591234567")

    // Malformed "00 0..." and "011 0..." numbers never reinterpret "+0..." as a domestic trunk-0 number.
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "00 020 7946 0958"),
        defaultRegionCode: "GB"
      ) == nil
    )
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "011 07700 900123"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["GB"]
      ) == nil
    )

    // Embedded calling code missing '+' ("919727072587") never double-prepends!
    let embedded91 = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "919727072587"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["IN"]
      )
    )
    #expect(embedded91.selectedCandidate.e164 == "+919727072587")

    // Domestic numbers colliding with an active country's calling code stay protected:
    // 1) US-formatted "(659) 234-3456" resolves .high to US +1 even when SG (+65) is pinned;
    // 2) Bare "6592343456" (US vs SG) and bare 11-digit "13102345678" (US +1 vs CN +86) stay Needs Review.
    let usParens659 = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "(659) 234-3456"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["SG"]
      )
    )
    #expect(usParens659.confidence == .high)
    #expect(usParens659.selectedCandidate.regionCode == "US")
    #expect(usParens659.selectedCandidate.e164 == "+16592343456")

    // Grouped 3-digit area codes are never sliced mid-group into 2-digit embedded country codes
    // even when no active region matches the full national number.
    let parens659InSG = CountryCodeResolver.resolve(
      for: makeContact(phoneNumber: "(659) 234-3456"),
      defaultRegionCode: "SG"
    )
    #expect(parens659InSG?.selectedCandidate.regionCode != "SG")
    #expect(parens659InSG?.confidence != .high)
    let parens436WithAT = CountryCodeResolver.resolve(
      for: makeContact(phoneNumber: "(436) 934-5678"),
      defaultRegionCode: "US",
      pinnedRegionCodes: ["AT"]
    )
    #expect(parens436WithAT?.selectedCandidate.regionCode != "AT")
    #expect(parens436WithAT?.confidence != .high)

    let bare659 = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "6592343456"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["SG"]
      )
    )
    #expect(bare659.confidence == .needsReview)
    #expect(bare659.selectedCandidate.regionCode == "US")

    let bareChinese11 = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "13102345678"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["CN"]
      )
    )
    #expect(bareChinese11.confidence == .needsReview)
    #expect(Set(bareChinese11.candidates.map(\.regionCode)) == ["US", "CN"])

    // 7-digit US local number missing area code & DTMF conference string are safely rejected (nil -> Invalid),
    // EVEN when Germany (+49, which allows 7-digit national landlines) is in the active pool!
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "522-8243"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["DE"]
      ) == nil
    )
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "(800) 555-0199,1234#"),
        defaultRegionCode: "US"
      ) == nil
    )

    // UK Sheffield "0114 312 3456" is not misread as NANP "011" -> Austria +43; and manual override
    // on "00 91 74001 23456" restricts IDD overrides to matching +91 (IN) rather than rewriting
    // +91 into GB +44, while invalid/wrong-territory overrides return nil.
    let sheffield = CountryCodeResolver.resolve(
      for: makeContact(phoneNumber: "0114 312 3456"),
      defaultRegionCode: "US"
    )
    #expect(sheffield?.selectedCandidate.regionCode != "AT")

    #expect(
      CountryCodeResolver.makeOverrideCandidate(
        for: makeContact(phoneNumber: "00 91 74001 23456"),
        regionCode: "GB"
      ) == nil
    )
    let overrideIN = try! #require(
      CountryCodeResolver.makeOverrideCandidate(
        for: makeContact(phoneNumber: "00 91 74001 23456"),
        regionCode: "IN"
      )
    )
    #expect(overrideIN.regionCode == "IN")
    #expect(overrideIN.callingCode == 91)
    #expect(overrideIN.e164 == "+917400123456")

    #expect(
      CountryCodeResolver.makeOverrideCandidate(
        for: makeContact(phoneNumber: "415-555-0100"),
        regionCode: "JM"
      ) == nil
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(
        for: makeContact(phoneNumber: "9810123456"),
        regionCode: "US"
      ) == nil
    )

    // Non-primary shared-calling-code countries accept valid shared ranges (e.g. toll-free) without
    // accepting numbers belonging solely to another territory.
    let canadaTollFree = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "800-555-0199"),
        defaultRegionCode: "CA"
      )
    )
    #expect(canadaTollFree.confidence == .high)
    #expect(canadaTollFree.selectedCandidate.regionCode == "CA")
    #expect(canadaTollFree.selectedCandidate.e164 == "+18005550199")

    let jerseyTollFree = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "0800 735 4567"),
        defaultRegionCode: "JE"
      )
    )
    #expect(jerseyTollFree.confidence == .high)
    #expect(jerseyTollFree.selectedCandidate.regionCode == "JE")
    #expect(jerseyTollFree.selectedCandidate.e164 == "+448007354567")

    let kzTollFree = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "8 800 123 4567"),
        defaultRegionCode: "KZ"
      )
    )
    #expect(kzTollFree.confidence == .high)
    #expect(kzTollFree.selectedCandidate.regionCode == "KZ")
    #expect(kzTollFree.selectedCandidate.e164 == "+78001234567")

    // Extensions (including x123, ;ext=123, and 00 IDD with ext) and .co.uk emails are preserved/detected.
    let iddExt = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "00 44 20 7946 0958 ext. 123"),
        defaultRegionCode: "US"
      )
    )
    #expect(iddExt.selectedCandidate.parsedPhoneNumber.numberExtension == "123")

    let rfcExt = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "925-699-7548;ext=42"),
        defaultRegionCode: "US"
      )
    )
    #expect(rfcExt.selectedCandidate.parsedPhoneNumber.numberExtension == "42")

    let ukEmailCard = makeCNContact(
      givenName: "Oliver",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "07700900123")],
      emails: ["oliver@agency.co.uk"]
    )
    #expect(AddressBookCountryProfile.extractEmailRegions(from: ukEmailCard) == ["GB"])

    // Non-decimal enclosed digits ("②") are rejected rather than injected into phone digits.
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "49 30 123456 ②"),
        defaultRegionCode: "US"
      ) == nil
    )

    // Unicode decimal scripts (e.g. Devanagari) normalize cleanly in Step 1 rather than falling into Step 1C,
    // parenthesized extensions are preserved, and 8+ digit extensions are rejected without fusing.
    let devanagariLocal = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "६५९१२३४५६७"),
        defaultRegionCode: "IN"
      )
    )
    #expect(devanagariLocal.confidence == .high)
    #expect(devanagariLocal.selectedCandidate.regionCode == "IN")
    #expect(devanagariLocal.selectedCandidate.e164 == "+916591234567")

    let parensExtLocal = try! #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "(415) 555-0100 (x42)"),
        defaultRegionCode: "US"
      )
    )
    #expect(parensExtLocal.selectedCandidate.parsedPhoneNumber.numberExtension == "42")

    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "030 12345;ext=12345678"),
        defaultRegionCode: "DE"
      ) == nil
    )

    // Domestic-only numbers whose libphonenumber intlFormat is "NA" (e.g., AU "13 13 13", "180 2000",
    // DE "227712") and multi-leading-zero numbers ("000 800 100 1234") are rejected rather than
    // rewritten to "+61 NA" or truncated.
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "13 13 13"),
        defaultRegionCode: "AU"
      ) == nil
    )
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "180 2000"),
        defaultRegionCode: "AU"
      ) == nil
    )
    #expect(
      CountryCodeResolver.makeOverrideCandidate(
        for: makeContact(phoneNumber: "13 13 13"),
        regionCode: "AU"
      ) == nil
    )
    #expect(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "000 800 100 1234"),
        defaultRegionCode: "IN"
      ) == nil
    )
  }

  @Test func countryOptionSearchMatchesPlusPrefixCallingCodeISOAndName() {
    let india = try! #require(CountryCatalog.option(for: "IN"))
    let us = try! #require(CountryCatalog.option(for: "US"))

    #expect(india.matchesSearchQuery(""))
    #expect(india.matchesSearchQuery("+"))
    #expect(us.matchesSearchQuery(" + "))
    #expect(india.matchesSearchQuery("+9"))
    #expect(india.matchesSearchQuery("+91"))
    #expect(india.matchesSearchQuery("+ 91"))
    #expect(india.matchesSearchQuery("91"))
    #expect(india.matchesSearchQuery("IN"))
    #expect(india.matchesSearchQuery("india"))
    #expect(!us.matchesSearchQuery("+91"))
    #expect(!india.matchesSearchQuery("++"))
    #expect(!india.matchesSearchQuery("zzz"))
  }

  @Test func evaluateRegionsAlignmentReusePreservesIDDEmbeddedAndDirectParity() throws {
    // 1. Direct-parse single-group vs multi-group (including extension preservation).
    let directSingle = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "4155550100"),
        defaultRegionCode: "US"
      )
    )
    #expect(directSingle.selectedCandidate.regionCode == "US")
    #expect(directSingle.selectedCandidate.internationalPreview == "+1 415-555-0100")
    #expect(directSingle.confidence == .high)

    let directMulti = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "415-555-0100"),
        defaultRegionCode: "US"
      )
    )
    #expect(directMulti.selectedCandidate.regionCode == "US")
    #expect(directMulti.selectedCandidate.internationalPreview == "+1 415-555-0100")
    #expect(directMulti.confidence == .high)

    let directWithExt = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "415-555-0100 ext. 42"),
        defaultRegionCode: "US"
      )
    )
    #expect(directWithExt.selectedCandidate.regionCode == "US")
    #expect(directWithExt.selectedCandidate.internationalPreview == "+1 415-555-0100 ext. 42")
    #expect(directWithExt.confidence == .high)

    // 2. Embedded calling code: single-group, aligned multi-group, and misaligned multi-group.
    let embeddedSingle = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "919820012345"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["IN"]
      )
    )
    #expect(embeddedSingle.selectedCandidate.regionCode == "IN")
    #expect(embeddedSingle.selectedCandidate.internationalPreview == "+91 98200 12345")

    let embeddedAlignedMulti = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "91 98200 12345"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["IN"]
      )
    )
    #expect(embeddedAlignedMulti.selectedCandidate.regionCode == "IN")
    #expect(embeddedAlignedMulti.selectedCandidate.internationalPreview == "+91 98200 12345")

    let embeddedMisalignedMulti = CountryCodeResolver.resolve(
      for: makeContact(phoneNumber: "919 8200 12345"),
      defaultRegionCode: "US",
      pinnedRegionCodes: ["IN"]
    )
    let misalignedIndiaMatch =
      embeddedMisalignedMulti?.candidates.contains { candidate in
        return candidate.regionCode == "IN"
          && candidate.internationalPreview == "+91 98200 12345"
      } ?? false
    #expect(misalignedIndiaMatch == false)

    // 3. IDD-prefixed: single-group vs multi-group, non-default territory IDD, and bracketed IDD.
    let iddSingle = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "011442079460958"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["GB"]
      )
    )
    #expect(iddSingle.selectedCandidate.regionCode == "GB")
    #expect(iddSingle.selectedCandidate.internationalPreview == "+44 20 7946 0958")
    #expect(iddSingle.confidence == .high)

    let iddMulti = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "011 44 20 7946 0958"),
        defaultRegionCode: "US",
        pinnedRegionCodes: ["GB"]
      )
    )
    #expect(iddMulti.selectedCandidate.regionCode == "GB")
    #expect(iddMulti.selectedCandidate.internationalPreview == "+44 20 7946 0958")
    #expect(iddMulti.confidence == .high)

    let nonDefaultIDD = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "011 44 20 7946 0958"),
        defaultRegionCode: "IN",
        pinnedRegionCodes: ["US", "GB"]
      )
    )
    #expect(nonDefaultIDD.selectedCandidate.regionCode == "GB")
    #expect(nonDefaultIDD.selectedCandidate.internationalPreview == "+44 20 7946 0958")

    let iddBracketed = CountryCodeResolver.resolve(
      for: makeContact(phoneNumber: "(011) 44 20 7946 0958"),
      defaultRegionCode: "US",
      pinnedRegionCodes: ["GB"]
    )
    let bracketedGBMatch =
      iddBracketed?.candidates.contains { candidate in
        return candidate.regionCode == "GB"
          && candidate.internationalPreview == "+44 20 7946 0958"
      } ?? false
    #expect(bracketedGBMatch == false)

    // 4. Direct-parse multi-group with non-matching embedded prefix (alignment.didStripEmbeddedCC == false).
    let gbDirectMulti = try #require(
      CountryCodeResolver.resolve(
        for: makeContact(phoneNumber: "020 7946 0958"),
        defaultRegionCode: "GB"
      )
    )
    #expect(gbDirectMulti.selectedCandidate.regionCode == "GB")
    #expect(gbDirectMulti.selectedCandidate.internationalPreview == "+44 20 7946 0958")
    #expect(gbDirectMulti.confidence == .high)
  }

  @Test func hoistedIDDPrefixCandidatesMatchUnprecomputedSwallowedIDDChecks() throws {
    let utility = Contact.sharedPhoneNumberUtility

    // 1. Verify exact candidate ordering and ownership across default-region-owned IDDs,
    //    multi-length carrier IDDs, triple-zero regions, and fallback IDDs.
    let usOwned = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "011442079460958",
      rawGroups: [3, 2, 2, 4, 4],
      minPostIDDDigits: 7,
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    #expect(usOwned.count == 1)
    #expect(usOwned[0].prefix == "011")
    #expect(usOwned[0].isOwnedByDefaultRegion == true)

    let auCarrier = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "14110011442079460958",
      rawGroups: [8, 2, 2, 4, 4],
      minPostIDDDigits: 7,
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    #expect(auCarrier.count == 1)
    #expect(auCarrier[0].prefix == "14110011")
    #expect(auCarrier[0].isOwnedByDefaultRegion == true)

    let auStandard = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "0011442079460958",
      rawGroups: [4, 2, 2, 4, 4],
      minPostIDDDigits: 7,
      defaultRegionCode: "AU",
      phoneNumberUtility: utility
    )
    #expect(auStandard.isEmpty)

    let keTripleZero = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "000442079460958",
      rawGroups: [3, 2, 2, 4, 4],
      minPostIDDDigits: 7,
      defaultRegionCode: "KE",
      phoneNumberUtility: utility
    )
    #expect(keTripleZero.count == 1)
    #expect(keTripleZero[0].prefix == "000")
    #expect(keTripleZero[0].isOwnedByDefaultRegion == true)

    let usTripleZero = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "000442079460958",
      rawGroups: [3, 2, 2, 4, 4],
      minPostIDDDigits: 7,
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    #expect(usTripleZero.isEmpty)

    let fallbackMultiGroup = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "810442079460958",
      rawGroups: [3, 2, 2, 4, 4],
      minPostIDDDigits: 7,
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    #expect(fallbackMultiGroup.count == 1)
    #expect(fallbackMultiGroup[0].prefix == "810")
    #expect(fallbackMultiGroup[0].isOwnedByDefaultRegion == false)

    let shortEightDigits = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: "01144207",
      rawGroups: [3, 5],
      minPostIDDDigits: 7,
      defaultRegionCode: "US",
      phoneNumberUtility: utility
    )
    #expect(shortEightDigits.isEmpty)

    // 2. Verify precomputed swallowed-IDD candidates match unprecomputed path identically.
    let parityCases: [(raw: String, digits: String, groups: [Int], defaultRegion: String, parseRegion: String)] = [
      (raw: "011 44 20 7946 0958", digits: "011442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "US", parseRegion: "GB"),
      (raw: "0011 44 20 7946 0958", digits: "0011442079460958", groups: [4, 2, 2, 4, 4], defaultRegion: "AU", parseRegion: "GB"),
      (raw: "14110011 44 20 7946 0958", digits: "14110011442079460958", groups: [8, 2, 2, 4, 4], defaultRegion: "AU", parseRegion: "GB"),
      (raw: "810 44 20 7946 0958", digits: "810442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "US", parseRegion: "GB"),
      (raw: "000 44 20 7946 0958", digits: "000442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "KE", parseRegion: "GB"),
      (raw: "415 555 0100", digits: "4155550100", groups: [3, 3, 4], defaultRegion: "US", parseRegion: "US"),
      (raw: "0015 44 20 7946 0958", digits: "0015442079460958", groups: [4, 2, 2, 4, 4], defaultRegion: "US", parseRegion: "GB"),
    ]

    for testCase in parityCases {
      let parsed = try? utility.parse(testCase.raw, withRegion: testCase.parseRegion, ignoreType: false)
      guard let parsed else {
        continue
      }

      let nonZeroZero = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        minPostIDDDigits: 7,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility
      )
      let precomputed = CountryCodeResolver.buildSwallowedIDDPrefixCandidates(
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        hasLeadingBracketedGroup: false,
        nonZeroZeroMatches: nonZeroZero
      )

      let unprecomputedResult = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        parsed,
        regionCode: testCase.parseRegion,
        rawInput: testCase.raw,
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility
      )
      let precomputedResult = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        parsed,
        regionCode: testCase.parseRegion,
        rawInput: testCase.raw,
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: testCase.defaultRegion,
        precomputedPrefixCandidates: precomputed,
        phoneNumberUtility: utility
      )
      #expect(precomputedResult == unprecomputedResult)
    }
  }

  @Test func swallowedExplicitRecognizedIDDProbeCacheMatchesUncached() {
    let utility = Contact.sharedPhoneNumberUtility
    let regions = ["US", "CA", "GB", "JE", "AU", "DE", "FR", "JP", "KE", "001", "ZZ"]

    let testCases: [(raw: String, digits: String, groups: [Int], defaultRegion: String)] = [
      (raw: "011 44 20 7946 0958", digits: "011442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "US"),
      (raw: "010 44 20 7946 0958", digits: "010442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "JP"),
      (raw: "010 81 3 5550 1234", digits: "01081355501234", groups: [3, 2, 1, 4, 4], defaultRegion: "JP"),
      (raw: "810 44 20 7946 0958", digits: "810442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "RU"),
      (raw: "0011 44 20 7946 0958", digits: "0011442079460958", groups: [4, 2, 2, 4, 4], defaultRegion: "AU"),
      (raw: "000 44 20 7946 0958", digits: "000442079460958", groups: [3, 2, 2, 4, 4], defaultRegion: "KE"),
      (raw: "011 1 415 555 0100", digits: "01114155550100", groups: [3, 1, 3, 3, 4], defaultRegion: "US"),
      (raw: "011 1415 555 0100", digits: "01114155550100", groups: [3, 4, 3, 4], defaultRegion: "US"),
      (raw: "810 442079460958", digits: "810442079460958", groups: [3, 12], defaultRegion: "US"),
      (raw: "011 442079460958", digits: "011442079460958", groups: [3, 12], defaultRegion: "US"),
    ]

    for testCase in testCases {
      let nonZeroZero = CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        minPostIDDDigits: 7,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility
      )
      let precomputed = CountryCodeResolver.buildSwallowedIDDPrefixCandidates(
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        hasLeadingBracketedGroup: false,
        nonZeroZeroMatches: nonZeroZero
      )

      var probeCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      for region in regions {
        let parsed = try? utility.parse(testCase.raw, withRegion: region, ignoreType: false)
        guard let parsed else {
          continue
        }

        let uncached = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
          parsed,
          regionCode: region,
          rawInput: testCase.raw,
          rawDigits: testCase.digits,
          rawGroups: testCase.groups,
          hasLeadingBracketedGroup: false,
          defaultRegionCode: testCase.defaultRegion,
          precomputedPrefixCandidates: precomputed,
          phoneNumberUtility: utility
        )
        let cached = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
          parsed,
          regionCode: region,
          rawInput: testCase.raw,
          rawDigits: testCase.digits,
          rawGroups: testCase.groups,
          hasLeadingBracketedGroup: false,
          defaultRegionCode: testCase.defaultRegion,
          precomputedPrefixCandidates: precomputed,
          phoneNumberUtility: utility,
          explicitPlusProbeCache: &probeCache
        )
        #expect(cached == uncached)
      }
    }

    // Verify cache populates only for eligible cross-calling-code parses with internationalPrefix.
    let ukViaUSRaw = "011 44 20 7946 0958"
    let ukViaUSDigits = "011442079460958"
    let ukViaUSGroups = [3, 2, 2, 4, 4]
    let candidates = CountryCodeResolver.buildSwallowedIDDPrefixCandidates(
      rawDigits: ukViaUSDigits,
      rawGroups: ukViaUSGroups,
      hasLeadingBracketedGroup: false,
      nonZeroZeroMatches: CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: ukViaUSDigits,
        rawGroups: ukViaUSGroups,
        minPostIDDDigits: 7,
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      )
    )

    if let syntheticUS = try? utility.parse("415 555 0100", withRegion: "US", ignoreType: false) {
      var crossCodeCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "US",
        rawInput: ukViaUSRaw,
        rawDigits: ukViaUSDigits,
        rawGroups: ukViaUSGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: candidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &crossCodeCache
      )
      let typedKey011 = CountryCodeResolver.ExplicitPlusIDDProbeKey(
        prefix: "011",
        ignoreType: false
      )
      let untypedKey011 = CountryCodeResolver.ExplicitPlusIDDProbeKey(
        prefix: "011",
        ignoreType: true
      )
      #expect(crossCodeCache[typedKey011]?.parsed.countryCode == 44)
      #expect(crossCodeCache[typedKey011]?.isValid == true)
      #expect(crossCodeCache[untypedKey011] == nil)

      var sameCodeCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "GB",
        rawInput: ukViaUSRaw,
        rawDigits: ukViaUSDigits,
        rawGroups: ukViaUSGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: candidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &sameCodeCache
      )
      #expect(sameCodeCache.isEmpty)

      var missingPrefixCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "001",
        rawInput: ukViaUSRaw,
        rawDigits: ukViaUSDigits,
        rawGroups: ukViaUSGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: candidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &missingPrefixCache
      )
      #expect(missingPrefixCache.isEmpty)

      var unknownRegionCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "ZZ",
        rawInput: ukViaUSRaw,
        rawDigits: ukViaUSDigits,
        rawGroups: ukViaUSGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: candidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &unknownRegionCache
      )
      #expect(unknownRegionCache.isEmpty)

      // Negative parse failures are cached only when the extracted calling code is recognized and
      // differs from the probe region's calling code (region-independent ParseManager Step 6 path).
      let invalidUKRaw = "011 44 12345"
      let invalidUKDigits = "0114412345"
      let invalidUKGroups = [3, 2, 5]
      let invalidUKCandidates = CountryCodeResolver.buildSwallowedIDDPrefixCandidates(
        rawDigits: invalidUKDigits,
        rawGroups: invalidUKGroups,
        hasLeadingBracketedGroup: false,
        nonZeroZeroMatches: CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
          rawDigits: invalidUKDigits,
          rawGroups: invalidUKGroups,
          minPostIDDDigits: 7,
          defaultRegionCode: "US",
          phoneNumberUtility: utility
        )
      )

      var negativeCrossCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      let negUncached = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "US",
        rawInput: invalidUKRaw,
        rawDigits: invalidUKDigits,
        rawGroups: invalidUKGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: invalidUKCandidates,
        phoneNumberUtility: utility
      )
      let negCached = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "US",
        rawInput: invalidUKRaw,
        rawDigits: invalidUKDigits,
        rawGroups: invalidUKGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: invalidUKCandidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &negativeCrossCache
      )
      #expect(negCached == negUncached)
      #expect(negativeCrossCache[typedKey011]?.didFailParse == true)
      #expect(negativeCrossCache[typedKey011]?.isValid == false)
      #expect(negativeCrossCache[typedKey011]?.extractedCallingCode == 44)

      var negativeSameCodeCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "GB",
        rawInput: invalidUKRaw,
        rawDigits: invalidUKDigits,
        rawGroups: invalidUKGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: invalidUKCandidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &negativeSameCodeCache
      )
      #expect(negativeSameCodeCache.isEmpty)

      let invalidCCRaw = "011 999 1234567"
      let invalidCCDigits = "0119991234567"
      let invalidCCGroups = [3, 3, 7]
      let invalidCCCandidates = CountryCodeResolver.buildSwallowedIDDPrefixCandidates(
        rawDigits: invalidCCDigits,
        rawGroups: invalidCCGroups,
        hasLeadingBracketedGroup: false,
        nonZeroZeroMatches: CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
          rawDigits: invalidCCDigits,
          rawGroups: invalidCCGroups,
          minPostIDDDigits: 7,
          defaultRegionCode: "US",
          phoneNumberUtility: utility
        )
      )
      var unrecognizedCCCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "US",
        rawInput: invalidCCRaw,
        rawDigits: invalidCCDigits,
        rawGroups: invalidCCGroups,
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: invalidCCCandidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &unrecognizedCCCache
      )
      #expect(unrecognizedCCCache.isEmpty)
    }
  }

  @Test func evaluateStrictOverrideParseGroupAlignmentMatchesPrecomputedStrippedIDD() {
    let utility = Contact.sharedPhoneNumberUtility

    let parityCases: [
      (
        raw: String,
        digits: String,
        groups: [Int],
        region: String,
        precomputed: CountryCodeResolver.StrippedIDDPrefixOutcome
      )
    ] = [
      (
        raw: "011 44 20 7946 0958",
        digits: "011442079460958",
        groups: [3, 2, 2, 4, 4],
        region: "GB",
        precomputed: .stripped("011")
      ),
      (
        raw: "00 44 20 7946 0958",
        digits: "00442079460958",
        groups: [2, 2, 2, 4, 4],
        region: "GB",
        precomputed: .stripped("00")
      ),
      (
        raw: "0011 44 20 7946 0958",
        digits: "0011442079460958",
        groups: [4, 2, 2, 4, 4],
        region: "GB",
        precomputed: .stripped("0011")
      ),
      (
        raw: "810 44 20 7946 0958",
        digits: "810442079460958",
        groups: [3, 2, 2, 4, 4],
        region: "GB",
        precomputed: .stripped("810")
      ),
      (
        raw: "415 555 0100",
        digits: "4155550100",
        groups: [3, 3, 4],
        region: "US",
        precomputed: .none
      ),
      (
        raw: "020 7946 0958",
        digits: "02079460958",
        groups: [3, 4, 4],
        region: "GB",
        precomputed: .none
      ),
    ]

    for testCase in parityCases {
      guard
        let option = CountryCatalog.option(for: testCase.region),
        let parsed = try? utility.parse(
          testCase.raw,
          withRegion: testCase.region,
          ignoreType: false
        )
      else {
        continue
      }

      let unprecomputed = CountryCodeResolver.evaluateStrictOverrideParseGroupAlignment(
        parsed,
        option: option,
        rawInput: testCase.raw,
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        hasLeadingBracketedGroup: false,
        phoneNumberUtility: utility
      )
      let precomputed = CountryCodeResolver.evaluateStrictOverrideParseGroupAlignment(
        parsed,
        option: option,
        rawInput: testCase.raw,
        rawDigits: testCase.digits,
        rawGroups: testCase.groups,
        hasLeadingBracketedGroup: false,
        precomputedStrippedIDD: testCase.precomputed,
        phoneNumberUtility: utility
      )
      #expect(precomputed.isAligned == unprecomputed.isAligned)
      #expect(precomputed.didStripIDD == unprecomputed.didStripIDD)
      #expect(precomputed.didStripEmbeddedCC == unprecomputed.didStripEmbeddedCC)
    }
  }

  @Test func resolveRegionPreferStoredRegionIDMatchesGetRegionCodeParity() throws {
    let utility = Contact.sharedPhoneNumberUtility
    let cases: [(input: String, parseRegion: String, expectedRegion: String?)] = [
      // +1 NANPA shared calling code
      (input: "+1 415 555 0100", parseRegion: "US", expectedRegion: "US"),
      (input: "+1 416 555 0199", parseRegion: "US", expectedRegion: "CA"),
      (input: "+1 876 555 0123", parseRegion: "US", expectedRegion: "JM"),
      (input: "+1 787 555 0123", parseRegion: "US", expectedRegion: "PR"),
      // +44 UK and Crown Dependencies
      (input: "+44 20 7946 0958", parseRegion: "GB", expectedRegion: "GB"),
      (input: "+44 1534 555123", parseRegion: "GB", expectedRegion: "JE"),
      (input: "+44 1481 555123", parseRegion: "GB", expectedRegion: "GG"),
      (input: "+44 1624 555123", parseRegion: "GB", expectedRegion: "IM"),
      // +61 Australia and external territories
      (input: "+61 2 9374 4000", parseRegion: "AU", expectedRegion: "AU"),
      (input: "+61 8 9164 1234", parseRegion: "AU", expectedRegion: "CX"),
      (input: "+61 8 9162 1234", parseRegion: "AU", expectedRegion: "CC"),
      // +7 Russia and Kazakhstan
      (input: "+7 495 123 45 67", parseRegion: "RU", expectedRegion: "RU"),
      (input: "+7 727 250 12 34", parseRegion: "RU", expectedRegion: "KZ"),
      // +358 Finland and Aland Islands
      (input: "+358 9 1234567", parseRegion: "FI", expectedRegion: "FI"),
      (input: "+358 18 12345", parseRegion: "FI", expectedRegion: "AX"),
      // Non-shared calling codes
      (input: "+33 1 42 68 53 00", parseRegion: "US", expectedRegion: "FR"),
      (input: "+49 30 123456", parseRegion: "US", expectedRegion: "DE"),
      (input: "+81 3 3580 3311", parseRegion: "US", expectedRegion: "JP"),
      (input: "+91 98200 12345", parseRegion: "US", expectedRegion: "IN"),
      (input: "+55 11 98765 4321", parseRegion: "US", expectedRegion: "BR"),
    ]

    for testCase in cases {
      let parsed = try utility.parse(
        testCase.input,
        withRegion: testCase.parseRegion,
        ignoreType: false
      )
      let computed = AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: utility,
        preferStoredRegionID: false
      )
      let stored = AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: utility,
        preferStoredRegionID: true
      )
      #expect(stored == computed)
      #expect(stored == testCase.expectedRegion)

      if let expectedRegion = testCase.expectedRegion {
        let belongsComputed = CountryCodeResolver.numberBelongsToTerritory(
          parsed,
          regionCode: expectedRegion,
          phoneNumberUtility: utility,
          preferStoredRegionID: false
        )
        let belongsStored = CountryCodeResolver.numberBelongsToTerritory(
          parsed,
          regionCode: expectedRegion,
          phoneNumberUtility: utility,
          preferStoredRegionID: true
        )
        #expect(belongsStored == belongsComputed)
        #expect(belongsStored)
      }
    }

    // Non-geographic "001" numbers: +979 123 456 789 parses with ignoreType: false and stores
    // regionID "001"; +800 / +888 cover the remaining "001" entries via ignoreType: true (where
    // MetadataManager.territoriesByCountry["001"] is shadowed by +979).
    let parsed979 = try utility.parse("+979 123 456 789", withRegion: "US", ignoreType: false)
    #expect(parsed979.regionID == "001")
    let resolved979Computed = AddressBookCountryProfile.resolveRegion(
      for: parsed979,
      phoneNumberUtility: utility,
      preferStoredRegionID: false
    )
    let resolved979Stored = AddressBookCountryProfile.resolveRegion(
      for: parsed979,
      phoneNumberUtility: utility,
      preferStoredRegionID: true
    )
    #expect(resolved979Stored == resolved979Computed)
    #expect(resolved979Stored == nil)

    let nonGeographicIgnoreTypeTrue = [
      "+800 1234 5678",
      "+888 12345678901",
    ]
    for input in nonGeographicIgnoreTypeTrue {
      let parsed = try utility.parse(input, withRegion: "US", ignoreType: true)
      #expect(parsed.regionID == "001")
      let computed = AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: utility,
        preferStoredRegionID: false
      )
      let stored = AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: utility,
        preferStoredRegionID: true
      )
      #expect(stored == computed)
      #expect(stored == nil)
    }

    // nil regionID falls through identically.
    let notParsed = PhoneNumber.notPhoneNumber()
    #expect(notParsed.regionID == nil)
    let nilRegionComputed = AddressBookCountryProfile.resolveRegion(
      for: notParsed,
      phoneNumberUtility: utility,
      preferStoredRegionID: false
    )
    let nilRegionStored = AddressBookCountryProfile.resolveRegion(
      for: notParsed,
      phoneNumberUtility: utility,
      preferStoredRegionID: true
    )
    #expect(nilRegionStored == nilRegionComputed)
    #expect(nilRegionStored == nil)
  }

  @Test func isValidExplicitPlusParsePreferStoredRegionIDMatchesParity() throws {
    let utility = Contact.sharedPhoneNumberUtility
    let cases: [(input: String, parseRegion: String, expectedValid: Bool)] = [
      // +1 NANPA shared calling code
      (input: "+1 415 555 0100", parseRegion: "US", expectedValid: true),
      (input: "+1 416 555 0199", parseRegion: "US", expectedValid: true),
      (input: "+1 876 555 0123", parseRegion: "US", expectedValid: true),
      (input: "+1 787 555 0123", parseRegion: "US", expectedValid: true),
      // +44 UK and Crown Dependencies (including trunk-0 cases)
      (input: "+44 20 7946 0958", parseRegion: "GB", expectedValid: true),
      (input: "+44 020 7946 0958", parseRegion: "GB", expectedValid: true),
      (input: "+44 1534 555123", parseRegion: "GB", expectedValid: true),
      (input: "+44 1481 555123", parseRegion: "GB", expectedValid: true),
      (input: "+44 1624 555123", parseRegion: "GB", expectedValid: true),
      // +61 Australia and external territories
      (input: "+61 2 9374 4000", parseRegion: "AU", expectedValid: true),
      (input: "+61 8 9164 1234", parseRegion: "AU", expectedValid: true),
      (input: "+61 8 9162 1234", parseRegion: "AU", expectedValid: true),
      // +7 Russia and Kazakhstan
      (input: "+7 495 123 45 67", parseRegion: "RU", expectedValid: true),
      (input: "+7 727 250 12 34", parseRegion: "RU", expectedValid: true),
      // +358 Finland and Aland Islands
      (input: "+358 9 1234567", parseRegion: "FI", expectedValid: true),
      (input: "+358 18 12345", parseRegion: "FI", expectedValid: true),
      // Non-shared calling codes and extensions
      (input: "+33 1 42 68 53 00", parseRegion: "US", expectedValid: true),
      (input: "+39 02 1234 5678", parseRegion: "US", expectedValid: true),
      (input: "+49 30 123456 ext. 42", parseRegion: "US", expectedValid: true),
      // Malformed explicit-plus inputs
      (input: "+01 415 555 0100", parseRegion: "US", expectedValid: false),
      (input: "+44 00 20 7946 0958", parseRegion: "GB", expectedValid: false),
    ]

    for testCase in cases {
      let normalized = CountryCodeResolver.normalizeExtensionForParsing(
        testCase.input,
        phoneNumberUtility: utility
      )
      guard
        let parsed = try? utility.parse(
          normalized,
          withRegion: testCase.parseRegion,
          ignoreType: false
        )
      else {
        #expect(testCase.expectedValid == false)
        continue
      }

      let computed = CountryCodeResolver.isValidExplicitPlusParse(
        parsed,
        forSanitized: testCase.input,
        phoneNumberUtility: utility,
        preferStoredRegionID: false
      )
      let stored = CountryCodeResolver.isValidExplicitPlusParse(
        parsed,
        forSanitized: testCase.input,
        phoneNumberUtility: utility,
        preferStoredRegionID: true
      )
      #expect(stored == computed)
      #expect(stored == testCase.expectedValid)

      let formatted = CountryCodeResolver.validatedExplicitPlusInternationalFormat(
        parsed,
        forSanitized: testCase.input,
        phoneNumberUtility: utility,
        preferStoredRegionID: true
      )
      if testCase.expectedValid {
        #expect(formatted == utility.format(parsed, toType: .international))
      } else {
        #expect(formatted == nil)
      }
    }
  }

  @Test func validatedExplicitPlusInternationalFormatPreservesExtensions() {
    let utility = Contact.sharedPhoneNumberUtility
    let cases: [(raw: String, expected: String)] = [
      (raw: "+1 415 555 0100 ext. 123", expected: "+1 415-555-0100 ext. 123"),
      (raw: "+14155550100;ext=42", expected: "+1 415-555-0100 ext. 42"),
      (raw: "+44 20 7946 0958 x99", expected: "+44 20 7946 0958 x99"),
      (raw: "+49 30 123456 ext. 42", expected: "+49 30 123456 ext. 42"),
    ]

    for testCase in cases {
      let contact = Contact(
        deviceContact: CNMutableContact(),
        devicePhoneNumber: CNLabeledValue(
          label: CNLabelWork,
          value: CNPhoneNumber(stringValue: testCase.raw)
        ),
        defaultRegionCode: "US",
        phoneNumberUtility: utility
      )
      #expect(contact.hasValidPhoneNumber)
      #expect(contact.formatPhoneNumber() == testCase.expected)

      let sanitized = CountryCodeResolver.sanitizeRawPhoneString(testCase.raw)
      let helperFormatted = CountryCodeResolver.validatedExplicitPlusInternationalFormat(
        contact.parsedPhoneNumber,
        forSanitized: sanitized,
        phoneNumberUtility: utility
      )
      #expect(helperFormatted == testCase.expected)
    }
  }

  @Test func callingCodeDirectParseCacheMatchesUncachedParityAndSeparatesIgnoreType() {
    let utility = Contact.sharedPhoneNumberUtility
    let testNumbers: [(raw: String, defaultRegion: String, expectedCachePopulated: Bool)] = [
      // +1 NANP shared calling code (25 territories)
      (raw: "+1 415 555 0100", defaultRegion: "US", expectedCachePopulated: true),
      (raw: "+1 416 555 0199", defaultRegion: "US", expectedCachePopulated: true),
      (raw: "1 415 555 0100", defaultRegion: "US", expectedCachePopulated: true),
      // +44 UK and Crown Dependencies
      (raw: "+44 20 7946 0958", defaultRegion: "GB", expectedCachePopulated: true),
      (raw: "+44 1534 555123", defaultRegion: "GB", expectedCachePopulated: true),
      // +61 Australia and external territories
      (raw: "+61 2 9374 4000", defaultRegion: "AU", expectedCachePopulated: true),
      (raw: "+61 8 9164 1234", defaultRegion: "AU", expectedCachePopulated: true),
      // +7 Russia and Kazakhstan
      (raw: "+7 495 123 45 67", defaultRegion: "RU", expectedCachePopulated: true),
      (raw: "+7 727 250 12 34", defaultRegion: "RU", expectedCachePopulated: true),
    ]

    for testCase in testNumbers {
      let contact = Contact(
        deviceContact: CNMutableContact(),
        devicePhoneNumber: CNLabeledValue(
          label: CNLabelWork,
          value: CNPhoneNumber(stringValue: testCase.raw)
        ),
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility
      )

      var uncachedProbe: [CountryCodeResolver.ExplicitPlusIDDProbeKey:
        CountryCodeResolver.ExplicitPlusIDDProbeResult] = [:]
      var uncachedDirect: [CountryCodeResolver.CallingCodeDirectParseKey:
        CountryCodeResolver.CallingCodeDirectParseResult] = [:]
      let uncachedRegions = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: contact,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility,
        useExplicitPlusProbeCache: false,
        explicitPlusProbeCache: &uncachedProbe,
        callingCodeDirectParseCache: &uncachedDirect
      )

      var cachedProbe: [CountryCodeResolver.ExplicitPlusIDDProbeKey:
        CountryCodeResolver.ExplicitPlusIDDProbeResult] = [:]
      var cachedDirect: [CountryCodeResolver.CallingCodeDirectParseKey:
        CountryCodeResolver.CallingCodeDirectParseResult] = [:]
      let cachedRegions = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: contact,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility,
        useExplicitPlusProbeCache: true,
        explicitPlusProbeCache: &cachedProbe,
        callingCodeDirectParseCache: &cachedDirect
      )

      #expect(cachedRegions == uncachedRegions)
      #expect(uncachedDirect.isEmpty)
      if testCase.expectedCachePopulated {
        #expect(!cachedDirect.isEmpty)
        for key in cachedDirect.keys {
          #expect(key.ignoreType == false)
        }
      }
    }

    // Verify typed (ignoreType: false) and untyped (ignoreType: true) keys never collide.
    var mixedCache: [CountryCodeResolver.CallingCodeDirectParseKey:
      CountryCodeResolver.CallingCodeDirectParseResult] = [:]
    let typed = CountryCodeResolver.parseDirectPlusWithCallingCodeCache(
      plusString: "+14155550100",
      rawDigitsAfterPlus: "14155550100",
      regionCode: "US",
      ignoreType: false,
      cache: &mixedCache,
      phoneNumberUtility: utility
    )
    let untyped = CountryCodeResolver.parseDirectPlusWithCallingCodeCache(
      plusString: "+14155550100",
      rawDigitsAfterPlus: "14155550100",
      regionCode: "CA",
      ignoreType: false,
      cache: &mixedCache,
      phoneNumberUtility: utility
    )
    let crossCCUntyped = CountryCodeResolver.parseDirectPlusWithCallingCodeCache(
      plusString: "+442079460958",
      rawDigitsAfterPlus: "442079460958",
      regionCode: "US",
      ignoreType: true,
      cache: &mixedCache,
      phoneNumberUtility: utility
    )
    let crossCCTyped = CountryCodeResolver.parseDirectPlusWithCallingCodeCache(
      plusString: "+442079460958",
      rawDigitsAfterPlus: "442079460958",
      regionCode: "US",
      ignoreType: false,
      cache: &mixedCache,
      phoneNumberUtility: utility
    )
    #expect(typed != nil)
    #expect(untyped == typed)
    #expect(crossCCUntyped != nil)
    #expect(crossCCTyped != nil)
    #expect(crossCCUntyped?.type == .unknown)
    #expect(crossCCTyped?.type != .unknown)
    #expect(mixedCache.count == 3)
  }

  @Test func isSimpleLiteralIDDPrefixAcceptsOnlyPlainDigitPrefixes() {
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("00"))
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("011"))
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("0011"))
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("810"))

    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("0") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("00|011") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("01[2-9]") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("(00)?") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("00\\d") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("8~10") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("00+") == false)
    #expect(CountryCodeResolver.isSimpleLiteralIDDPrefix("00*") == false)
  }

  @Test func compatibleOverrideRegionCodesCachesExistingIntlIDDProbesWithParity() {
    let utility = Contact.sharedPhoneNumberUtility
    let cases: [
      (
        raw: String,
        defaultRegion: String,
        expectedCacheKeys: [String],
        expectedCallingCode: UInt64?
      )
    ] = [
      // Plain 00... international dialing
      (
        raw: "00 44 20 7946 0958",
        defaultRegion: "DE",
        expectedCacheKeys: ["00"],
        expectedCallingCode: 44
      ),
      // Plain 00... targeting shared calling code (+1)
      (
        raw: "00 1 800 555 0199",
        defaultRegion: "GB",
        expectedCacheKeys: ["00"],
        expectedCallingCode: 1
      ),
      // Carrier-prefixed 00... (Australia 0011 -> +1 800 555 0199 and 0011 -> +44)
      (
        raw: "0011 1 800 555 0199",
        defaultRegion: "AU",
        expectedCacheKeys: ["0011"],
        expectedCallingCode: 1
      ),
      (
        raw: "0011 44 20 7946 0958",
        defaultRegion: "AU",
        expectedCacheKeys: ["0011"],
        expectedCallingCode: 44
      ),
      // Carrier-prefixed 00... (Colombia 00444 5-digit carrier prefix)
      (
        raw: "00444 44 20 7946 0958",
        defaultRegion: "CO",
        expectedCacheKeys: ["00444"],
        expectedCallingCode: 44
      ),
      // Carrier-prefixed 00... (AU 14110011 -> +44 via non-00 IDD)
      (
        raw: "14110011 44 20 7946 0958",
        defaultRegion: "AU",
        expectedCacheKeys: ["14110011"],
        expectedCallingCode: 44
      ),
      // Non-00 IDD (NANP 011 -> +44)
      (
        raw: "011 44 20 7946 0958",
        defaultRegion: "US",
        expectedCacheKeys: ["011"],
        expectedCallingCode: 44
      ),
      // Non-00 IDD (Russia 810 -> +44)
      (
        raw: "810 44 20 7946 0958",
        defaultRegion: "RU",
        expectedCacheKeys: ["810"],
        expectedCallingCode: 44
      ),
      // Shared calling code (+7 RU/KZ via 00)
      (
        raw: "00 7 727 250 12 34",
        defaultRegion: "DE",
        expectedCacheKeys: ["00"],
        expectedCallingCode: 7
      ),
      // Domestic number (no IDD probe cache entries expected)
      (
        raw: "415 555 0100",
        defaultRegion: "US",
        expectedCacheKeys: [],
        expectedCallingCode: nil
      ),
      // Explicit plus number (skips IDD probing altogether)
      (
        raw: "+1 416 555 0199",
        defaultRegion: "US",
        expectedCacheKeys: [],
        expectedCallingCode: nil
      ),
    ]

    for testCase in cases {
      let cnContact = makeCNContact(
        givenName: "Probe",
        familyName: "Test",
        phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: testCase.raw)]
      )
      let contact = Contact(
        deviceContact: cnContact,
        devicePhoneNumber: cnContact.phoneNumbers[0],
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility
      )

      var uncachedUnused: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      let uncachedRegions = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: contact,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility,
        useExplicitPlusProbeCache: false,
        explicitPlusProbeCache: &uncachedUnused
      )
      #expect(uncachedUnused.isEmpty)

      var probeCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      let cachedRegions = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: contact,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility,
        useExplicitPlusProbeCache: true,
        explicitPlusProbeCache: &probeCache
      )
      #expect(cachedRegions == uncachedRegions)

      let defaultRegions = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: contact,
        defaultRegionCode: testCase.defaultRegion,
        phoneNumberUtility: utility
      )
      #expect(defaultRegions == uncachedRegions)

      for key in testCase.expectedCacheKeys {
        let untypedKey = CountryCodeResolver.ExplicitPlusIDDProbeKey(
          prefix: key,
          ignoreType: true
        )
        #expect(probeCache[untypedKey] != nil)
        if let expectedCallingCode = testCase.expectedCallingCode {
          #expect(probeCache[untypedKey]?.parsed.countryCode == expectedCallingCode)
          #expect(probeCache[untypedKey]?.isValid == true)
        }
      }
    }

    // Verify typed (ignoreType: false) and untyped (ignoreType: true) IDD probe caches do not
    // collide when sharing the same dictionary, and makeOverrideCandidate populates the typed path
    // when a direct territory parse swallows a recognized IDD prefix (e.g. "010" mobile/carrier
    // prefix vs JP IDD "010").
    let ukViaUSRaw = "011 44 20 7946 0958"
    let probeCandidates: [(raw: String, defaultRegion: String, prefix: String, expectedCC: UInt64)] = [
      (raw: "010 44 20 7946 0958", defaultRegion: "JP", prefix: "010", expectedCC: 44),
      (raw: "010 49 30 123456", defaultRegion: "JP", prefix: "010", expectedCC: 49),
      (raw: "810 44 20 7946 0958", defaultRegion: "RU", prefix: "810", expectedCC: 44),
      (raw: "810 49 30 123456", defaultRegion: "RU", prefix: "810", expectedCC: 49),
    ]
    var observedTypedHit = false
    for probe in probeCandidates {
      let cn = makeCNContact(
        givenName: "Probe",
        familyName: "Isolation",
        phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: probe.raw)]
      )
      let probeContact = Contact(
        deviceContact: cn,
        devicePhoneNumber: cn.phoneNumbers[0],
        defaultRegionCode: probe.defaultRegion,
        phoneNumberUtility: utility
      )
      let pTypedKey = CountryCodeResolver.ExplicitPlusIDDProbeKey(
        prefix: probe.prefix,
        ignoreType: false
      )
      let pUntypedKey = CountryCodeResolver.ExplicitPlusIDDProbeKey(
        prefix: probe.prefix,
        ignoreType: true
      )
      var sharedCache: [
        CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
      ] = [:]
      _ = CountryCodeResolver.compatibleOverrideRegionCodes(
        for: probeContact,
        defaultRegionCode: probe.defaultRegion,
        phoneNumberUtility: utility,
        useExplicitPlusProbeCache: true,
        explicitPlusProbeCache: &sharedCache
      )
      if sharedCache[pTypedKey]?.parsed.countryCode == probe.expectedCC
        && sharedCache[pUntypedKey]?.parsed.countryCode == probe.expectedCC
      {
        observedTypedHit = true
        break
      }
    }

    #expect(observedTypedHit == true)

    // Poison the untyped entry and verify the strict swallowed-IDD probe (ignoreType: false)
    // does not read it.
    let typedKey = CountryCodeResolver.ExplicitPlusIDDProbeKey(prefix: "011", ignoreType: false)
    let untypedKey = CountryCodeResolver.ExplicitPlusIDDProbeKey(prefix: "011", ignoreType: true)
    var poisonedCache: [
      CountryCodeResolver.ExplicitPlusIDDProbeKey: CountryCodeResolver.ExplicitPlusIDDProbeResult
    ] = [
      untypedKey: CountryCodeResolver.ExplicitPlusIDDProbeResult(
        parsed: PhoneNumber.notPhoneNumber(),
        isValid: false,
        extractedCallingCode: 44,
        didFailParse: true
      ),
    ]
    if let syntheticUS = try? utility.parse("415 555 0100", withRegion: "US", ignoreType: false) {
      let candidates = CountryCodeResolver.buildSwallowedIDDPrefixCandidates(
        rawDigits: "011442079460958",
        rawGroups: [3, 2, 2, 4, 4],
        hasLeadingBracketedGroup: false,
        nonZeroZeroMatches: CountryCodeResolver.candidateNonZeroZeroOrTripleZeroIDDPrefixes(
          rawDigits: "011442079460958",
          rawGroups: [3, 2, 2, 4, 4],
          minPostIDDDigits: 7,
          defaultRegionCode: "US",
          phoneNumberUtility: utility
        )
      )
      _ = CountryCodeResolver.isSwallowedExplicitRecognizedIDD(
        syntheticUS,
        regionCode: "US",
        rawInput: ukViaUSRaw,
        rawDigits: "011442079460958",
        rawGroups: [3, 2, 2, 4, 4],
        hasLeadingBracketedGroup: false,
        defaultRegionCode: "US",
        precomputedPrefixCandidates: candidates,
        phoneNumberUtility: utility,
        explicitPlusProbeCache: &poisonedCache
      )
      #expect(poisonedCache[typedKey]?.isValid == true)
      #expect(poisonedCache[typedKey]?.parsed.countryCode == 44)
      #expect(poisonedCache[untypedKey]?.didFailParse == true)
    }
  }
}

// MARK: - Duplicate Contacts Detection & Merging Tests

@Suite("Duplicate Contacts Tests")
struct DuplicateContactsTests {
  @Test func exactCanonicalPhoneAndEmailMatchesAreReadyToMerge() {
    let exactA = makeCNContact(
      givenName: "Elena",
      familyName: "Rostova",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0123")],
      emails: ["elena@rostova.org"]
    )
    let exactB = makeCNContact(
      givenName: "Elena",
      familyName: "Rostova",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+14155550123")],
      emails: ["ELENA@rostova.org"]
    )

    let exactGroups = DuplicateDetector.detectGroups(
      from: [exactA, exactB],
      defaultRegionCode: "US"
    )
    let exactGroup = try! #require(exactGroups.first)
    #expect(exactGroups.count == 1)
    #expect(exactGroup.confidence == .high)
    #expect(exactGroup.isReadyToMerge)
    #expect(exactGroup.isChecked)

    let parenPlusCard = makeCNContact(
      givenName: "Oliver",
      familyName: "Grant",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+(44) 20 7946 0958")]
    )
    let compactPlusCard = makeCNContact(
      givenName: "Oliver",
      familyName: "Grant",
      phoneNumbers: [(label: CNLabelWork, value: "+442079460958")]
    )
    let parenPlusGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [parenPlusCard, compactPlusCard],
        defaultRegionCode: "US"
      ).first
    )
    #expect(parenPlusGroup.confidence == .high)

    let phoneA = makeCNContact(
      givenName: "Aria",
      familyName: "Lin",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0190")]
    )
    let phoneB = makeCNContact(
      givenName: "Aria",
      familyName: "",
      phoneNumbers: [(label: nil, value: "(415) 555-0190")],
      emails: ["aria@studio.design"]
    )

    let phoneGroups = DuplicateDetector.detectGroups(
      from: [phoneA, phoneB],
      defaultRegionCode: "US"
    )
    let phoneGroup = try! #require(phoneGroups.first)
    #expect(phoneGroups.count == 1)
    #expect(phoneGroup.confidence == .high)
    #expect(phoneGroup.isChecked)
    #expect(phoneGroup.reason == "Same phone number")

    let emailA = makeCNContact(
      givenName: "Liam",
      familyName: "Chen",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0181")],
      emails: ["Liam.Chen@Company.com"]
    )
    let emailB = makeCNContact(
      givenName: "L.",
      familyName: "Chen",
      emails: ["liam.chen@company.com"]
    )

    let emailGroups = DuplicateDetector.detectGroups(
      from: [emailA, emailB],
      defaultRegionCode: "US"
    )
    let emailGroup = try! #require(emailGroups.first)
    #expect(emailGroups.count == 1)
    #expect(emailGroup.confidence == .high)
    #expect(emailGroup.isChecked)
    #expect(emailGroup.reason == "Same email address")
  }

  @Test func multiNumberSingleContactIsDeduplicatedByIdentifier() {
    let multiNumberCard = makeCNContact(
      givenName: "Noah",
      familyName: "Kim",
      phoneNumbers: [
        (label: CNLabelPhoneNumberMobile, value: "+1 415-555-0101"),
        (label: CNLabelWork, value: "+1 415-555-0102"),
        (label: CNLabelHome, value: "+1 415-555-0103"),
      ]
    )

    let groups = DuplicateDetector.detectGroups(
      from: [multiNumberCard, multiNumberCard, multiNumberCard],
      defaultRegionCode: "US"
    )
    #expect(groups.isEmpty)
  }

  @Test func zeroPhoneEmailCardAndPhoneCardWithSameNameRequireReviewAndCombineFields() {
    let phoneCard = makeCNContact(
      givenName: "Maya",
      familyName: "Patel",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0144")]
    )
    let emailOnlyCard = makeCNContact(
      givenName: "Maya",
      familyName: "Patel",
      organizationName: "Vertex Labs",
      emails: ["maya@vertexlabs.io"]
    )

    let groups = DuplicateDetector.detectGroups(
      from: [phoneCard, emailOnlyCard],
      defaultRegionCode: "US"
    )
    let group = try! #require(groups.first)
    #expect(groups.count == 1)
    #expect(group.confidence == .needsReview)
    #expect(group.needsReview)
    #expect(!group.isChecked)
    #expect(group.reason == "Same name — verify same person")
    #expect(group.mergedPreview.phones.count == 1)
    #expect(group.mergedPreview.emails.count == 1)
    #expect(group.mergeOperation.survivorMutableContact.organizationName == "Vertex Labs")
  }

  @Test func spouseSharedLandlineAndCommonNameCollisionStayUncheckedInNeedsReview() {
    let spouseA = makeCNContact(
      givenName: "Alice",
      familyName: "Smith",
      phoneNumbers: [(label: CNLabelHome, value: "(415) 555-0100")]
    )
    let spouseB = makeCNContact(
      givenName: "Bob",
      familyName: "Smith",
      phoneNumbers: [(label: CNLabelHome, value: "+1 415-555-0100")]
    )

    let landlineGroups = DuplicateDetector.detectGroups(
      from: [spouseA, spouseB],
      defaultRegionCode: "US"
    )
    let landlineGroup = try! #require(landlineGroups.first)
    #expect(landlineGroups.count == 1)
    #expect(landlineGroup.confidence == .needsReview)
    #expect(!landlineGroup.isChecked)
    #expect(landlineGroup.reason == "Shared phone, different names")

    let rahulA = makeCNContact(
      givenName: "Rahul",
      familyName: "Sharma",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+91 98200 11223")]
    )
    let rahulB = makeCNContact(
      givenName: "Rahul",
      familyName: "Sharma",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+91 98101 23456")]
    )

    let commonNameGroups = DuplicateDetector.detectGroups(
      from: [rahulA, rahulB],
      defaultRegionCode: "IN"
    )
    let commonNameGroup = try! #require(commonNameGroups.first)
    #expect(commonNameGroups.count == 1)
    #expect(commonNameGroup.confidence == .needsReview)
    #expect(!commonNameGroup.isChecked)
    #expect(commonNameGroup.reason == "Same name — verify same person")
  }

  @Test func transitiveThreeCardClusterFormsSingleUnifiedDuplicateGroup() {
    let cardA = makeCNContact(
      givenName: "Daniel",
      familyName: "Park",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+14155550177")]
    )
    let cardB = makeCNContact(
      givenName: "Daniel",
      familyName: "Park",
      phoneNumbers: [(label: nil, value: "(415) 555-0177")],
      emails: ["dan@park.dev"]
    )
    let mutableC = CNMutableContact()
    mutableC.givenName = "D."
    mutableC.familyName = "Park"
    mutableC.jobTitle = "Staff Engineer"
    mutableC.emailAddresses = [
      CNLabeledValue(label: CNLabelWork, value: "DAN@park.dev" as NSString)
    ]
    let cardC = mutableC.copy() as! CNContact

    let groups = DuplicateDetector.detectGroups(
      from: [cardA, cardB, cardC],
      defaultRegionCode: "US"
    )
    let group = try! #require(groups.first)
    #expect(groups.count == 1)
    #expect(group.cardCount == 3)
    #expect(group.confidence == .high)
    #expect(group.isChecked)
    #expect(group.mergeOperation.absorbedIdentifiers.count == 2)
    #expect(group.mergeOperation.survivorMutableContact.phoneNumbers.count == 1)
    #expect(group.mergeOperation.survivorMutableContact.emailAddresses.count == 1)
    #expect(group.mergeOperation.survivorMutableContact.jobTitle == "Staff Engineer")
  }

  @Test func contactMergerCombinesPhonesEmailsPostalSubfieldsScalarsAndPhotosLosslessly() {
    let primary = CNMutableContact()
    primary.givenName = "Aria"
    primary.familyName = "Lin"
    primary.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "(415) 555-0190")
      )
    ]
    primary.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "aria@home.io" as NSString)
    ]
    let partialAddress = CNMutablePostalAddress()
    partialAddress.street = "123 Market St"
    partialAddress.city = "San Francisco"
    partialAddress.state = "CA"
    primary.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: partialAddress.copy() as! CNPostalAddress)
    ]
    let card1 = primary.copy() as! CNContact

    let secondary = CNMutableContact()
    secondary.givenName = "Aria"
    secondary.organizationName = "Acme Studio"
    secondary.jobTitle = "Design Lead"
    secondary.birthday = DateComponents(month: 7, day: 14)
    secondary.imageData = Data([0x89, 0x50, 0x4E, 0x47])
    secondary.phoneNumbers = [
      CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: "+1 415-555-0190")),
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0199")),
    ]
    secondary.emailAddresses = [
      CNLabeledValue(label: CNLabelHome, value: "ARIA@home.io" as NSString),
      CNLabeledValue(label: CNLabelWork, value: "aria@acmestudio.com" as NSString),
    ]
    let fullerAddress = CNMutablePostalAddress()
    fullerAddress.street = "123 Market St"
    fullerAddress.city = "San Francisco"
    fullerAddress.state = "CA"
    fullerAddress.postalCode = "94105"
    fullerAddress.isoCountryCode = "US"
    secondary.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: fullerAddress.copy() as! CNPostalAddress)
    ]
    let card2 = secondary.copy() as! CNContact

    let groups = DuplicateDetector.detectGroups(
      from: [card1, card2],
      defaultRegionCode: "US"
    )
    let group = try! #require(groups.first)
    let merged = group.mergeOperation.survivorMutableContact

    #expect(merged.givenName == "Aria")
    #expect(merged.familyName == "Lin")
    #expect(merged.organizationName == "Acme Studio")
    #expect(merged.jobTitle == "Design Lead")
    #expect(merged.birthday?.month == 7)
    #expect(merged.birthday?.day == 14)
    #expect(merged.imageData == Data([0x89, 0x50, 0x4E, 0x47]))
    #expect(group.mergedPreview.hasPhoto)

    // (415) 555-0190 and +1 415-555-0190 collapse into one explicit '+' phone with mobile label preserved!
    #expect(merged.phoneNumbers.count == 2)
    let phoneValues = merged.phoneNumbers.map { $0.value.stringValue }
    #expect(phoneValues.contains("+1 415-555-0190"))
    #expect(phoneValues.contains("+1 415-555-0199"))
    let mobileEntry = merged.phoneNumbers.first {
      $0.value.stringValue == "+1 415-555-0190"
    }
    #expect(mobileEntry?.label == CNLabelPhoneNumberMobile)

    // Duplicate email collapsed case-insensitively; distinct work email combined.
    #expect(merged.emailAddresses.count == 2)

    // Matching street + city home address enriches postalCode and isoCountryCode in-place without duplicating,
    // and preserves the primary survivor's (card2's) CNLabeledValue identifiers across phones, emails, and addresses!
    let survivor = group.sourceContacts[0]
    #expect(survivor.identifier == card2.identifier)
    #expect(merged.postalAddresses.count == 1)
    #expect(merged.postalAddresses[0].value.postalCode == "94105")
    #expect(merged.postalAddresses[0].value.isoCountryCode == "US")
    #expect(merged.postalAddresses[0].identifier == survivor.postalAddresses[0].identifier)
    #expect(merged.emailAddresses[0].identifier == survivor.emailAddresses[0].identifier)
    #expect(mobileEntry?.identifier == survivor.phoneNumbers[0].identifier)
  }

  @Test func guardrailsPreventCrossCountryPhonelessSuffixOrgAndExtensionDataLoss() {
    // 1. Explicit +65 vs explicit +852 sharing 8 national digits are NEVER auto-merged via nat: bucket.
    let sgJohn = makeCNContact(
      givenName: "John",
      familyName: "Lee",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+65 9123 4567")]
    )
    let hkJohn = makeCNContact(
      givenName: "John",
      familyName: "Lee",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+852 9123 4567")]
    )
    let crossCountry = try! #require(
      DuplicateDetector.detectGroups(from: [sgJohn, hkJohn], defaultRegionCode: "US").first
    )
    #expect(crossCountry.confidence == .needsReview)
    #expect(!crossCountry.isChecked)

    // 1b. Distinct resolved E.164 numbers sharing 8 national digits (bare SG "9123 4567" vs explicit
    // "+852 9123 4567" on cards sharing an email) keep BOTH numbers on merge, and an ambiguous bare
    // number ("9123 4567" when SG and HK are both active) stays in Needs Review rather than auto-merging.
    let sgBareWithEmail = makeCNContact(
      givenName: "John",
      familyName: "Lee",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "9123 4567")],
      emails: ["john@lee.com"]
    )
    let hkExplicitWithEmail = makeCNContact(
      givenName: "John",
      familyName: "Lee",
      phoneNumbers: [(label: CNLabelWork, value: "+852 9123 4567")],
      emails: ["john@lee.com"]
    )
    let distinctCountryEmailGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [sgBareWithEmail, hkExplicitWithEmail],
        defaultRegionCode: "SG"
      ).first
    )
    #expect(distinctCountryEmailGroup.confidence == .high)
    #expect(distinctCountryEmailGroup.mergeOperation.survivorMutableContact.phoneNumbers.count == 2)

    let ambiguousBareCard = makeCNContact(
      givenName: "David",
      familyName: "Wong",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "9123 4567")]
    )
    let explicitSGCard = makeCNContact(
      givenName: "David",
      familyName: "Wong",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+65 9123 4567")]
    )
    let ambiguousCountryGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [ambiguousBareCard, explicitSGCard],
        defaultRegionCode: "SG",
        pinnedRegionCodes: ["HK"]
      ).first
    )
    #expect(ambiguousCountryGroup.confidence == .needsReview)
    #expect(!ambiguousCountryGroup.isChecked)

    // 1c. A malformed '+' typo ("+212-555-0164", invalid in Morocco +212) never overwrites a valid
    // dialable local number ("(212) 555-0164") when cards sharing an email are merged.
    let validLocalNY = makeCNContact(
      givenName: "Camila",
      familyName: "Alvarez",
      organizationName: "Studio Linea",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "(212) 555-0164")],
      emails: ["camila@studiolinea.co"]
    )
    let malformedPlusNY = makeCNContact(
      givenName: "Camila",
      familyName: "Alvarez",
      phoneNumbers: [(label: CNLabelWork, value: "+212-555-0164")],
      emails: ["camila@studiolinea.co"]
    )
    let malformedPlusGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [validLocalNY, malformedPlusNY],
        defaultRegionCode: "US"
      ).first
    )
    let mergedNYPhones = malformedPlusGroup.mergeOperation.survivorMutableContact.phoneNumbers.map {
      $0.value.stringValue
    }
    #expect(mergedNYPhones.contains("(212) 555-0164"))

    // 2. Two 0-phone, 0-email cards with the same name require review (never auto-checked as Exact duplicate).
    let johnNY = makeCNContact(
      givenName: "John",
      familyName: "Smith",
      postalCountries: [(isoCode: "US", countryName: "United States")]
    )
    let johnUK = makeCNContact(
      givenName: "John",
      familyName: "Smith",
      postalCountries: [(isoCode: "GB", countryName: "United Kingdom")]
    )
    let phonelessGroup = try! #require(
      DuplicateDetector.detectGroups(from: [johnNY, johnUK], defaultRegionCode: "US").first
    )
    #expect(phonelessGroup.confidence == .needsReview)
    #expect(!phonelessGroup.isChecked)

    // 3. Generational suffixes (Jr. vs Sr.) sharing a landline require review.
    let father = CNMutableContact()
    father.givenName = "Robert"
    father.familyName = "Smith"
    father.nameSuffix = "Sr."
    father.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let son = CNMutableContact()
    son.givenName = "Robert"
    son.familyName = "Smith"
    son.nameSuffix = "Jr."
    son.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let suffixGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [father.copy() as! CNContact, son.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(suffixGroup.confidence == .needsReview)
    #expect(!suffixGroup.isChecked)

    // 3b. One-sided suffix ("Robert Smith" vs "Robert Smith Jr.") sharing a landline also requires review,
    // and merging a single-field full name ("John Smith" in givenName) with structured ("John" + "Smith")
    // normalizes to ("John", "Smith") instead of duplicating to "John Smith Smith".
    let plainFather = makeCNContact(
      givenName: "Robert",
      familyName: "Smith",
      phoneNumbers: [(label: CNLabelHome, value: "+1 415-555-0100")]
    )
    let oneSidedSuffixGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [plainFather, son.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(oneSidedSuffixGroup.confidence == .needsReview)
    #expect(!oneSidedSuffixGroup.isChecked)

    let singleFieldSurvivor = CNMutableContact()
    singleFieldSurvivor.givenName = "John Smith"
    singleFieldSurvivor.imageData = Data([0x01, 0x02])
    singleFieldSurvivor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0155")
      )
    ]
    let structuredDonor = makeCNContact(
      givenName: "John",
      familyName: "Smith",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0155")]
    )
    let singleFieldGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [singleFieldSurvivor.copy() as! CNContact, structuredDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(singleFieldGroup.confidence == .high)
    #expect(singleFieldGroup.mergeOperation.survivorMutableContact.givenName == "John")
    #expect(singleFieldGroup.mergeOperation.survivorMutableContact.familyName == "Smith")
    #expect(singleFieldGroup.mergedPreview.displayName == "John Smith")

    // 4. Initialed survivor ("D. Park") upgrades to full givenName ("Daniel"), enriches birth year,
    // keeps distinct extensions on the same base number, and keeps cross-state addresses separate.
    let richInitial = CNMutableContact()
    richInitial.givenName = "D."
    richInitial.familyName = "Park"
    richInitial.birthday = DateComponents(month: 3, day: 15)
    richInitial.imageData = Data([0x01, 0x02])
    richInitial.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0100 ext. 101")),
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0100 ext. 202")),
    ]
    let ilAddr = CNMutablePostalAddress()
    ilAddr.street = "100 Main St"
    ilAddr.city = "Springfield"
    ilAddr.state = "IL"
    richInitial.postalAddresses = [
      CNLabeledValue(label: CNLabelHome, value: ilAddr.copy() as! CNPostalAddress)
    ]

    let fullDonor = CNMutableContact()
    fullDonor.givenName = "Daniel"
    fullDonor.familyName = "Park"
    fullDonor.birthday = DateComponents(year: 1990, month: 3, day: 15)
    fullDonor.phoneNumbers = [
      CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 415-555-0100 ext. 101"))
    ]
    let maAddr = CNMutablePostalAddress()
    maAddr.street = "100 Main St"
    maAddr.city = "Springfield"
    maAddr.state = "MA"
    let countryOnlyAddr = CNMutablePostalAddress()
    countryOnlyAddr.country = "Japan"
    fullDonor.postalAddresses = [
      CNLabeledValue(label: CNLabelWork, value: maAddr.copy() as! CNPostalAddress),
      CNLabeledValue(label: CNLabelOther, value: countryOnlyAddr.copy() as! CNPostalAddress),
    ]

    let enrichedGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [richInitial.copy() as! CNContact, fullDonor.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    let synthesized = enrichedGroup.mergeOperation.survivorMutableContact
    #expect(synthesized.givenName == "Daniel")
    #expect(synthesized.birthday?.year == 1990)
    #expect(synthesized.phoneNumbers.count == 2)
    #expect(synthesized.postalAddresses.count == 3)

    // 4b. Initial expansion strips overlapping middle or family tokens (e.g., "D. M. Smith" +
    // "Daniel Michael Smith" in givenName, or "D. Smith" + unstructured "Daniel Smith") rather
    // than saving "Daniel Michael M. Smith" or "Daniel Smith Smith".
    let initialWithMiddle = CNMutableContact()
    initialWithMiddle.givenName = "D."
    initialWithMiddle.middleName = "M."
    initialWithMiddle.familyName = "Smith"
    initialWithMiddle.imageData = Data([0x01, 0x02])
    initialWithMiddle.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0133")
      )
    ]
    let compoundGivenDonor = makeCNContact(
      givenName: "Daniel Michael",
      familyName: "Smith",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0133")]
    )
    let compoundGivenGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [initialWithMiddle.copy() as! CNContact, compoundGivenDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(compoundGivenGroup.confidence == .high)
    #expect(compoundGivenGroup.mergeOperation.survivorMutableContact.givenName == "Daniel")
    #expect(compoundGivenGroup.mergeOperation.survivorMutableContact.middleName == "Michael")
    #expect(compoundGivenGroup.mergeOperation.survivorMutableContact.familyName == "Smith")

    let initialWithFamily = CNMutableContact()
    initialWithFamily.givenName = "D."
    initialWithFamily.familyName = "Smith"
    initialWithFamily.imageData = Data([0x01, 0x02])
    initialWithFamily.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0134")
      )
    ]
    let unstructuredFullDonor = makeCNContact(
      givenName: "Daniel Smith",
      familyName: "",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0134")]
    )
    let unstructuredInitialGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [initialWithFamily.copy() as! CNContact, unstructuredFullDonor],
        defaultRegionCode: "US"
      ).first
    )
    #expect(unstructuredInitialGroup.mergeOperation.survivorMutableContact.givenName == "Daniel")
    #expect(unstructuredInitialGroup.mergeOperation.survivorMutableContact.familyName == "Smith")

    // 5. Two-phase Union-Find keeps a .high duplicate pair unpolluted by an unrelated same-name 3rd person
    // OR a spouse sharing a home landline, and nonGregorianBirthday year enrichment requires matching calendar & leapMonth.
    let david1 = makeCNContact(
      givenName: "David",
      familyName: "Kim",
      phoneNumbers: [
        (label: CNLabelPhoneNumberMobile, value: "+1 415-555-0111"),
        (label: CNLabelHome, value: "+1 415-555-0100"),
      ]
    )
    let david2 = makeCNContact(
      givenName: "David",
      familyName: "Kim",
      phoneNumbers: [(label: nil, value: "(415) 555-0111")],
      emails: ["david@home.io"]
    )
    let sarahSpouse = makeCNContact(
      givenName: "Sarah",
      familyName: "Kim",
      phoneNumbers: [(label: CNLabelHome, value: "+1 415-555-0100")]
    )
    let unrelatedDavid = makeCNContact(
      givenName: "David",
      familyName: "Kim",
      phoneNumbers: [(label: CNLabelWork, value: "+1 650-555-0199")],
      emails: ["dkim@othercorp.com"]
    )
    let davidGroups = DuplicateDetector.detectGroups(
      from: [unrelatedDavid, sarahSpouse, david1, david2],
      defaultRegionCode: "US"
    )
    #expect(davidGroups.count == 1)
    #expect(davidGroups[0].cardCount == 2)
    #expect(davidGroups[0].confidence == .high)

    let lunarSurvivor = CNMutableContact()
    lunarSurvivor.givenName = "Mei"
    lunarSurvivor.familyName = "Lin"
    lunarSurvivor.organizationName = "Lunar Studio"
    lunarSurvivor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0166")
      )
    ]
    var chineseYearless = DateComponents(calendar: Calendar(identifier: .chinese), month: 5, day: 8)
    chineseYearless.isLeapMonth = false
    lunarSurvivor.nonGregorianBirthday = chineseYearless

    let hebrewDonor = CNMutableContact()
    hebrewDonor.givenName = "Mei"
    hebrewDonor.familyName = "Lin"
    hebrewDonor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0166")
      )
    ]
    var hebrewWithYear = DateComponents(
      calendar: Calendar(identifier: .hebrew),
      year: 5750,
      month: 5,
      day: 8
    )
    hebrewWithYear.isLeapMonth = false
    hebrewDonor.nonGregorianBirthday = hebrewWithYear

    let mismatchedLunarGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [lunarSurvivor.copy() as! CNContact, hebrewDonor.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(mismatchedLunarGroup.mergeOperation.survivorMutableContact.nonGregorianBirthday?.year == nil)

    // 6. Conflicting nicknames ("Mom" vs "Dad"), honorific prefixes ("Mr." vs "Mrs."), and initialed
    // contacts with conflicting middle names ("J. Robert Smith" vs "John Michael Smith") stay in
    // Needs Review rather than auto-merging, and middle/given backfill never duplicates boundary tokens.
    let momCard = CNMutableContact()
    momCard.nickname = "Mom"
    momCard.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let dadCard = CNMutableContact()
    dadCard.nickname = "Dad"
    dadCard.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let nicknameGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [momCard.copy() as! CNContact, dadCard.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(nicknameGroup.confidence == .needsReview)
    #expect(!nicknameGroup.isChecked)

    let mrSmith = CNMutableContact()
    mrSmith.namePrefix = "Mr."
    mrSmith.familyName = "Smith"
    mrSmith.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let mrsSmith = CNMutableContact()
    mrsSmith.namePrefix = "Mrs."
    mrsSmith.familyName = "Smith"
    mrsSmith.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let prefixGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [mrSmith.copy() as! CNContact, mrsSmith.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(prefixGroup.confidence == .needsReview)
    #expect(!prefixGroup.isChecked)

    let jRobert = CNMutableContact()
    jRobert.givenName = "J."
    jRobert.middleName = "Robert"
    jRobert.familyName = "Smith"
    jRobert.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let johnMichael = CNMutableContact()
    johnMichael.givenName = "John"
    johnMichael.middleName = "Michael"
    johnMichael.familyName = "Smith"
    johnMichael.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 415-555-0100"))
    ]
    let middleConflictGroup = try! #require(
      DuplicateDetector.detectGroups(
        from: [jRobert.copy() as! CNContact, johnMichael.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    )
    #expect(middleConflictGroup.confidence == .needsReview)
    #expect(!middleConflictGroup.isChecked)

    let mayaFamily = makeCNContact(
      givenName: "Maya",
      familyName: "Devi",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0142")]
    )
    let mayaMiddle = CNMutableContact()
    mayaMiddle.givenName = "Maya"
    mayaMiddle.middleName = "Devi"
    mayaMiddle.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0142")
      )
    ]
    let mayaMerged = try! #require(
      DuplicateDetector.detectGroups(
        from: [mayaFamily, mayaMiddle.copy() as! CNContact],
        defaultRegionCode: "US"
      ).first
    ).mergeOperation.survivorMutableContact
    #expect(mayaMerged.givenName == "Maya")
    #expect(mayaMerged.middleName.isEmpty)
    #expect(mayaMerged.familyName == "Devi")

    let familyOnlySurvivor = CNMutableContact()
    familyOnlySurvivor.familyName = "Smith"
    familyOnlySurvivor.imageData = Data([0x01, 0x02])
    familyOnlySurvivor.phoneNumbers = [
      CNLabeledValue(
        label: CNLabelPhoneNumberMobile,
        value: CNPhoneNumber(stringValue: "+1 415-555-0143")
      )
    ]
    let unstructuredGivenDonor = makeCNContact(
      givenName: "John Smith",
      phoneNumbers: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0143")]
    )
    let familyBackfilled = try! #require(
      DuplicateDetector.detectGroups(
        from: [familyOnlySurvivor.copy() as! CNContact, unstructuredGivenDonor],
        defaultRegionCode: "US"
      ).first
    ).mergeOperation.survivorMutableContact
    #expect(familyBackfilled.givenName == "John")
    #expect(familyBackfilled.familyName == "Smith")
  }
}
