import Contacts
import Observation
import PhoneNumberKit

@MainActor
@Observable
final class ContactListViewModel {
  var validContacts: [Contact] = []
  var invalidContacts: [Contact] = []
  var selectedFormatType: PhoneNumberFormat = .international
  var selectedCategory: CleanupCategory = .formatNumbers
  private(set) var isLoading = false
  private(set) var hasCompletedInitialLoad = false

  private let contactStore: any ContactStoreProviding
  private let analytics: any AnalyticsLogging
  private var isFetchingContacts = false
  private let batchSize: Int

  init(
    contactStore: any ContactStoreProviding = ContactStoreService.shared,
    analytics: any AnalyticsLogging = FirebaseAnalyticsLogger.shared,
    batchSize: Int = 50,
    loadOnInit: Bool = true
  ) {
    self.contactStore = contactStore
    self.analytics = analytics
    self.batchSize = batchSize

    if loadOnInit {
      Task {
        await getContacts()
      }
    }
  }

  // MARK: - Derived Health & Formatting State

  var contactsNeedingFormatting: [Contact] {
    let format = selectedFormatType
    return validContacts.filter { $0.needsFormatting(toFormat: format) }
  }

  var pendingFormatCount: Int {
    let format = selectedFormatType
    var count = 0
    for contact in validContacts {
      if contact.needsFormatting(toFormat: format) {
        count += 1
      }
    }

    return count
  }

  var selectedFormatCount: Int {
    let format = selectedFormatType
    var count = 0
    for contact in validContacts {
      if contact.isChecked && contact.needsFormatting(toFormat: format) {
        count += 1
      }
    }

    return count
  }

  var allPendingContactsSelected: Bool {
    let pending = pendingFormatCount
    guard pending > 0 else {
      return false
    }

    if selectedFormatCount == pending {
      return true
    } else {
      return false
    }
  }

  var addressBookHealth: AddressBookHealth {
    AddressBookHealth(
      totalContacts: validContacts.count + invalidContacts.count,
      pendingFormatCount: pendingFormatCount,
      invalidCount: invalidContacts.count
    )
  }

  func count(for category: CleanupCategory) -> Int {
    switch category {
    case .formatNumbers:
      return pendingFormatCount
    case .invalidContacts:
      return invalidContacts.count
    }
  }

  func anyContactNeedsFormatting() -> Bool {
    return validContacts.contains { $0.needsFormatting(toFormat: selectedFormatType) }
  }

  // MARK: - Selection Actions

  func toggleSelection(for contactID: UUID) {
    guard let index = validContacts.firstIndex(where: { $0.id == contactID }) else {
      return
    }

    validContacts[index].isChecked.toggle()
  }

  func setAllPendingContactsChecked(_ isChecked: Bool) {
    let format = selectedFormatType
    for index in validContacts.indices {
      if validContacts[index].needsFormatting(toFormat: format) {
        validContacts[index].isChecked = isChecked
      }
    }
  }

  // MARK: - Contact Loading & Saving

  func saveContacts() async {
    guard anyContactNeedsFormatting() else {
      return
    }

    let formatType = selectedFormatType
    let contactsToFormat = validContacts.filter {
      $0.isChecked && $0.needsFormatting(toFormat: formatType)
    }

    guard !contactsToFormat.isEmpty else {
      return
    }

    await contactStore.saveFormattedContacts(contactsToFormat, toFormat: formatType)

    analytics.log(.formatTypeSaved(formatType))
    await getContacts()
  }

  func getContacts() async {
    guard !isFetchingContacts else {
      return
    }

    isFetchingContacts = true
    isLoading = true
    defer {
      isFetchingContacts = false
      isLoading = false
      hasCompletedInitialLoad = true
    }

    switch contactStore.authorizationStatus() {
    case .authorized, .limited:
      await fetchContacts()
    case .notDetermined:
      if await requestAuthorization() {
        await fetchContacts()
      }
    case .restricted, .denied:
      break
    @unknown default:
      break
    }
  }

  private func requestAuthorization() async -> Bool {
    do {
      return try await contactStore.requestAccess()
    } catch {
      print("Error requesting contact access: \(error)")
      return false
    }
  }

  private func fetchContacts() async {
    validContacts = []
    invalidContacts = []

    var contactBatch: [Contact] = []
    for await contact in contactStore.fetchContacts() {
      contactBatch.append(contact)
      if contactBatch.count >= batchSize {
        appendContacts(contactBatch)
        contactBatch.removeAll(keepingCapacity: true)
      }
    }

    if !contactBatch.isEmpty {
      appendContacts(contactBatch)
    }

    validContacts.sort { $0.name < $1.name }
    invalidContacts.sort { $0.name < $1.name }
  }

  private func appendContacts(_ batch: [Contact]) {
    for contact in batch {
      if contact.hasValidPhoneNumber {
        validContacts.append(contact)
      } else {
        invalidContacts.append(contact)
      }
    }
  }
}
