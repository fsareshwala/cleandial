import Contacts
import ContactsUI
import Foundation
import PhoneNumberKit

struct PhoneNumberUpdate: Sendable {
  let contact: Contact
  let replacementPhoneNumber: String
}

/// Metadata for an account container (such as iCloud, Gmail/CardDAV, Exchange, or On My iPhone).
struct ContactAccountContainer: Equatable, Identifiable, Sendable {
  let id: String
  let name: String
  let type: CNContainerType
  let contactCount: Int

  var displayName: String {
    let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(name)
    if !trimmed.isEmpty {
      return trimmed
    }

    switch type {
    case .local:
      return "On My Device"
    case .exchange:
      return "Exchange"
    case .cardDAV:
      return "CardDAV"
    case .unassigned:
      return "Contacts"
    @unknown default:
      return "Account"
    }
  }

  var systemImage: String {
    let lower = displayName.lowercased()
    if lower.contains("icloud") {
      return "icloud"
    }

    switch type {
    case .local:
      return "iphone"
    case .exchange:
      return "building.2"
    case .cardDAV:
      return "globe"
    case .unassigned:
      return "person.crop.rectangle.stack"
    @unknown default:
      return "person.crop.rectangle.stack"
    }
  }
}

/// Outcome summary for batch Contacts persistence operations so callers record undo history only
/// for succeeded writes and alert the user if any read-only or policy-restricted records failed.
struct SaveOperationResult: Equatable, Sendable {
  let succeededCount: Int
  let failedCount: Int
  let missingTargetCount: Int
  let succeededIdentifiers: Set<String>
  let recreatedIdentifierMap: [String: String]

  init(
    succeededCount: Int,
    failedCount: Int,
    missingTargetCount: Int = 0,
    succeededIdentifiers: Set<String> = [],
    recreatedIdentifierMap: [String: String] = [:]
  ) {
    self.succeededCount = succeededCount
    self.failedCount = failedCount
    self.missingTargetCount = missingTargetCount
    self.succeededIdentifiers = succeededIdentifiers
    self.recreatedIdentifierMap = recreatedIdentifierMap
  }

  static let empty = SaveOperationResult(succeededCount: 0, failedCount: 0)
}

/// Streamed item from `ContactStoreProviding.fetchContactRecords()` covering both phone-bearing
/// rows and 0-phone contacts (such as email-only cards needed for duplicate detection).
enum StreamedContactRecord: @unchecked Sendable {
  case phoneEntry(Contact)
  case phonelessContact(CNContact)
}

/// Transactional merge operation updating one primary survivor `CNContact` in-place and deleting
/// its absorbed duplicate `CNContact` records inside a single `CNSaveRequest`.
struct DuplicateMergeOperation: @unchecked Sendable {
  let survivorMutableContact: CNMutableContact
  let survivorIdentifier: String
  let absorbedContactsToDelete: [CNMutableContact]
  let absorbedIdentifiers: [String]
  let photoDonorIdentifier: String?
}

private final class CancellationFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  func cancel() {
    lock.withLock {
      cancelled = true
    }
  }

  var isCancelled: Bool {
    return lock.withLock {
      return cancelled
    }
  }
}

/// Snapshot of `CNGroup` memberships keyed by contact identifier so duplicate merges enumerate
/// groups once across survivor capture, absorbed snapshot capture, and merge execution.
struct ContactGroupMembershipSnapshot: @unchecked Sendable {
  fileprivate let groupsByContactID: [String: [CNGroup]]

  init(groupsByContactID: [String: [CNGroup]]) {
    self.groupsByContactID = groupsByContactID
  }

  func groupIdentifiers(for contactIdentifier: String) -> Set<String> {
    return Set((groupsByContactID[contactIdentifier] ?? []).map(\.identifier))
  }

  func groupIdentifiers(
    forContactIdentifiers identifiers: Set<String>
  ) -> [String: Set<String>] {
    var result: [String: Set<String>] = [:]
    for identifier in identifiers {
      result[identifier] = groupIdentifiers(for: identifier)
    }

    return result
  }
}

protocol ContactStoreProviding: Sendable {
  func authorizationStatus() -> CNAuthorizationStatus
  func requestAccess() async throws -> Bool
  func fetchContainers() -> [ContactAccountContainer]
  func fetchContacts() -> AsyncStream<Contact>
  func fetchContactRecords() -> AsyncStream<StreamedContactRecord>
  func fetchContactRecords(inContainer containerIdentifier: String?) -> AsyncStream<StreamedContactRecord>
  func fetchContactRecords(
    inContainer containerIdentifier: String?,
    defaultRegionCode: String?
  ) -> AsyncStream<StreamedContactRecord>
  func fetchContactForDetailView(from fallback: CNContact) -> CNContact?
  @discardableResult
  func saveFormattedContacts(_ contacts: [Contact]) async -> SaveOperationResult
  @discardableResult
  func saveFormattedContacts(
    _ contacts: [Contact],
    defaultRegionCode: String?
  ) async -> SaveOperationResult
  @discardableResult
  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult
  @discardableResult
  func savePhoneNumberUpdates(
    _ updates: [PhoneNumberUpdate],
    defaultRegionCode: String?
  ) async -> SaveOperationResult
  @discardableResult
  func saveModifiedContacts(_ contacts: [CNMutableContact]) async -> SaveOperationResult
  @discardableResult
  func deleteContacts(_ contacts: [CNContact]) async -> SaveOperationResult
  @discardableResult
  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async -> SaveOperationResult
  @discardableResult
  func mergeDuplicateGroups(
    _ operations: [DuplicateMergeOperation],
    groupMembershipSnapshot: ContactGroupMembershipSnapshot?
  ) async -> SaveOperationResult
  func loadGroupMembershipSnapshot() async -> ContactGroupMembershipSnapshot?
  func captureDeletedSnapshots(for contacts: [CNContact]) async -> [DeletedContactUndoSnapshot]
  func captureDeletedSnapshots(
    for contacts: [CNContact],
    groupMembershipSnapshot: ContactGroupMembershipSnapshot?
  ) async -> [DeletedContactUndoSnapshot]
  func fetchGroupIdentifiers(forContactIdentifiers identifiers: Set<String>) async -> [String: Set<String>]
  func fetchFullResolutionImageData(for contact: CNContact) async -> Data?
  func fetchFullResolutionImageData(forContacts contacts: [CNContact]) async -> [String: Data]
  func fetchThumbnailImageData(forContactIdentifiers identifiers: Set<String>) -> [String: Data]
  func fetchThumbnailDigests(forContactIdentifiers identifiers: Set<String>) -> [String: String]
  @discardableResult
  func applyUndoOperation(_ operation: ContactUndoOperation) async -> SaveOperationResult
}

extension ContactStoreProviding {
  func fetchContainers() -> [ContactAccountContainer] {
    return []
  }

  func fetchContactRecords() -> AsyncStream<StreamedContactRecord> {
    return fetchContactRecords(inContainer: nil)
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?
  ) -> AsyncStream<StreamedContactRecord> {
    let contactStream = fetchContacts()
    return AsyncStream { continuation in
      let worker = Task {
        for await contact in contactStream {
          if Task.isCancelled {
            break
          }

          continuation.yield(.phoneEntry(contact))
        }

        continuation.finish()
      }

      continuation.onTermination = { _ in
        worker.cancel()
      }
    }
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?,
    defaultRegionCode: String?
  ) -> AsyncStream<StreamedContactRecord> {
    return fetchContactRecords(inContainer: containerIdentifier)
  }

  func fetchContactForDetailView(from fallback: CNContact) -> CNContact? {
    let requiredDescriptor = CNContactViewController.descriptorForRequiredKeys()
    if fallback.areKeysAvailable([requiredDescriptor]) {
      return fallback
    }

    return nil
  }

  @discardableResult
  func saveFormattedContacts(
    _ contacts: [Contact],
    defaultRegionCode: String?
  ) async -> SaveOperationResult {
    return await saveFormattedContacts(contacts)
  }

  @discardableResult
  func savePhoneNumberUpdates(
    _ updates: [PhoneNumberUpdate],
    defaultRegionCode: String?
  ) async -> SaveOperationResult {
    return await savePhoneNumberUpdates(updates)
  }

  @discardableResult
  func saveModifiedContacts(_ contacts: [CNMutableContact]) async -> SaveOperationResult {
    return SaveOperationResult(
      succeededCount: contacts.count,
      failedCount: 0,
      succeededIdentifiers: Set(contacts.map(\.identifier))
    )
  }

  @discardableResult
  func deleteContacts(_ contacts: [CNContact]) async -> SaveOperationResult {
    return SaveOperationResult(
      succeededCount: contacts.count,
      failedCount: 0,
      succeededIdentifiers: Set(contacts.map(\.identifier))
    )
  }

  @discardableResult
  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async -> SaveOperationResult {
    return SaveOperationResult(
      succeededCount: operations.count,
      failedCount: 0,
      succeededIdentifiers: Set(operations.map(\.survivorIdentifier))
    )
  }

  @discardableResult
  func mergeDuplicateGroups(
    _ operations: [DuplicateMergeOperation],
    groupMembershipSnapshot: ContactGroupMembershipSnapshot?
  ) async -> SaveOperationResult {
    return await mergeDuplicateGroups(operations)
  }

  func loadGroupMembershipSnapshot() async -> ContactGroupMembershipSnapshot? {
    return nil
  }

  func captureDeletedSnapshots(
    for contacts: [CNContact],
    groupMembershipSnapshot: ContactGroupMembershipSnapshot?
  ) async -> [DeletedContactUndoSnapshot] {
    return await captureDeletedSnapshots(for: contacts)
  }

  func fetchFullResolutionImageData(for contact: CNContact) async -> Data? {
    if contact.isKeyAvailable(CNContactImageDataKey) {
      return contact.imageData
    }

    if contact.isKeyAvailable(CNContactThumbnailImageDataKey) {
      return contact.thumbnailImageData
    }

    return nil
  }

  func fetchFullResolutionImageData(forContacts contacts: [CNContact]) async -> [String: Data] {
    var imagesByID: [String: Data] = [:]
    for contact in contacts {
      let identifier = contact.identifier
      if identifier.isEmpty || imagesByID[identifier] != nil {
        continue
      }

      if let data = await fetchFullResolutionImageData(for: contact), !data.isEmpty {
        imagesByID[identifier] = data
      }
    }

    return imagesByID
  }

  func fetchThumbnailImageData(forContactIdentifiers identifiers: Set<String>) -> [String: Data] {
    return [:]
  }

  func fetchThumbnailDigests(forContactIdentifiers identifiers: Set<String>) -> [String: String] {
    guard !identifiers.isEmpty else {
      return [:]
    }

    return DuplicateGroup.makeThumbnailDigests(
      from: fetchThumbnailImageData(forContactIdentifiers: identifiers)
    )
  }

  func fetchGroupIdentifiers(
    forContactIdentifiers identifiers: Set<String>
  ) async -> [String: Set<String>] {
    return [:]
  }

  func captureDeletedSnapshots(for contacts: [CNContact]) async -> [DeletedContactUndoSnapshot] {
    return contacts.map { contact in
      let existingImage: Data?
      if contact.isKeyAvailable(CNContactImageDataKey) {
        existingImage = contact.imageData
      } else if contact.isKeyAvailable(CNContactThumbnailImageDataKey) {
        existingImage = contact.thumbnailImageData
      } else {
        existingImage = nil
      }

      return DeletedContactUndoSnapshot(
        contact: contact,
        imageData: existingImage,
        containerIdentifier: nil,
        groupIdentifiers: []
      )
    }
  }

  @discardableResult
  func applyUndoOperation(_ operation: ContactUndoOperation) async -> SaveOperationResult {
    switch operation {
    case .restoreModifiedContacts(let contacts):
      return SaveOperationResult(succeededCount: contacts.count, failedCount: 0)
    case .recreateDeletedContacts(let snapshots):
      return SaveOperationResult(succeededCount: snapshots.count, failedCount: 0)
    case .revertDuplicateMerges(let merges):
      return SaveOperationResult(succeededCount: merges.count, failedCount: 0)
    }
  }
}

struct ContactStoreService: ContactStoreProviding {
  static let shared = ContactStoreService()

  // Note: Never include CNContactNoteKey without com.apple.developer.contacts.notes entitlement.
  // Defer CNContactViewController.descriptorForRequiredKeys() to detail hydration and defer both
  // CNContactImageDataKey and CNContactThumbnailImageDataKey to targeted lazy fetches so bulk
  // enumeration never loads image bytes for every contact in the address book.
  static func bulkEnumerationKeys() -> [any CNKeyDescriptor] {
    return [
      CNContactTypeKey as any CNKeyDescriptor,
      CNContactNamePrefixKey as any CNKeyDescriptor,
      CNContactGivenNameKey as any CNKeyDescriptor,
      CNContactMiddleNameKey as any CNKeyDescriptor,
      CNContactFamilyNameKey as any CNKeyDescriptor,
      CNContactPreviousFamilyNameKey as any CNKeyDescriptor,
      CNContactNameSuffixKey as any CNKeyDescriptor,
      CNContactNicknameKey as any CNKeyDescriptor,
      CNContactPhoneticGivenNameKey as any CNKeyDescriptor,
      CNContactPhoneticMiddleNameKey as any CNKeyDescriptor,
      CNContactPhoneticFamilyNameKey as any CNKeyDescriptor,
      CNContactPhoneticOrganizationNameKey as any CNKeyDescriptor,
      CNContactOrganizationNameKey as any CNKeyDescriptor,
      CNContactDepartmentNameKey as any CNKeyDescriptor,
      CNContactJobTitleKey as any CNKeyDescriptor,
      CNContactPhoneNumbersKey as any CNKeyDescriptor,
      CNContactEmailAddressesKey as any CNKeyDescriptor,
      CNContactPostalAddressesKey as any CNKeyDescriptor,
      CNContactUrlAddressesKey as any CNKeyDescriptor,
      CNContactRelationsKey as any CNKeyDescriptor,
      CNContactSocialProfilesKey as any CNKeyDescriptor,
      CNContactInstantMessageAddressesKey as any CNKeyDescriptor,
      CNContactBirthdayKey as any CNKeyDescriptor,
      CNContactNonGregorianBirthdayKey as any CNKeyDescriptor,
      CNContactDatesKey as any CNKeyDescriptor,
      CNContactImageDataAvailableKey as any CNKeyDescriptor,
      CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
    ]
  }

  /// Returns true when a contact lacks non-empty image and thumbnail bytes and either reports
  /// `imageDataAvailable == true` or did not fetch `CNContactImageDataAvailableKey` (defensive
  /// fallback for partial-key mocks).
  static func needsThumbnailFetch(for contact: CNContact) -> Bool {
    if contact.isKeyAvailable(CNContactImageDataKey),
      let fullImage = contact.imageData,
      !fullImage.isEmpty
    {
      return false
    }

    if contact.isKeyAvailable(CNContactThumbnailImageDataKey),
      let thumbnail = contact.thumbnailImageData,
      !thumbnail.isEmpty
    {
      return false
    }

    if contact.isKeyAvailable(CNContactImageDataAvailableKey),
      !contact.imageDataAvailable
    {
      return false
    }

    return true
  }

  func authorizationStatus() -> CNAuthorizationStatus {
    CNContactStore.authorizationStatus(for: .contacts)
  }

  func requestAccess() async throws -> Bool {
    return try await CNContactStore().requestAccess(for: .contacts)
  }

  func fetchContainers() -> [ContactAccountContainer] {
    let store = CNContactStore()
    guard let rawContainers = try? store.containers(matching: nil), !rawContainers.isEmpty else {
      return []
    }

    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
    var containers: [ContactAccountContainer] = []
    containers.reserveCapacity(rawContainers.count)

    for container in rawContainers {
      let predicate = CNContact.predicateForContactsInContainer(withIdentifier: container.identifier)
      let countRequest = CNContactFetchRequest(keysToFetch: idOnlyKeys)
      countRequest.unifyResults = false
      countRequest.predicate = predicate
      var count = 0
      try? store.enumerateContacts(with: countRequest) { _, _ in
        autoreleasepool {
          count += 1
        }
      }

      containers.append(
        ContactAccountContainer(
          id: container.identifier,
          name: container.name,
          type: container.type,
          contactCount: count
        )
      )
    }

    containers.sort { lhs, rhs in
      if lhs.contactCount != rhs.contactCount {
        return lhs.contactCount > rhs.contactCount
      }

      let nameCmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
      if nameCmp != .orderedSame {
        return nameCmp == .orderedAscending
      }

      return lhs.id < rhs.id
    }

    return containers
  }

  func fetchContactForDetailView(from fallback: CNContact) -> CNContact? {
    let requiredDescriptor = CNContactViewController.descriptorForRequiredKeys()
    if fallback.areKeysAvailable([requiredDescriptor]) {
      return fallback
    }

    let store = CNContactStore()
    if let fullContact = Self.fetchStoredContact(
      withIdentifier: fallback.identifier,
      keysToFetch: [requiredDescriptor],
      in: store
    ),
      fullContact.areKeysAvailable([requiredDescriptor])
    {
      return fullContact
    }

    return nil
  }

  func fetchContacts() -> AsyncStream<Contact> {
    let recordStream = fetchContactRecords(inContainer: nil, defaultRegionCode: nil)
    return AsyncStream { continuation in
      let worker = Task.detached(priority: .userInitiated) {
        for await record in recordStream {
          if Task.isCancelled {
            break
          }

          if case .phoneEntry(let contact) = record {
            continuation.yield(contact)
          }
        }

        continuation.finish()
      }

      continuation.onTermination = { _ in
        worker.cancel()
      }
    }
  }

  func fetchContactRecords() -> AsyncStream<StreamedContactRecord> {
    return fetchContactRecords(inContainer: nil, defaultRegionCode: nil)
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?
  ) -> AsyncStream<StreamedContactRecord> {
    return fetchContactRecords(inContainer: containerIdentifier, defaultRegionCode: nil)
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?,
    defaultRegionCode: String?
  ) -> AsyncStream<StreamedContactRecord> {
    AsyncStream { continuation in
      let flag = CancellationFlag()
      let worker = Task.detached(priority: .userInitiated) {
        let resolvedDefaultRegion: String
        if let defaultRegionCode {
          resolvedDefaultRegion = CountryCatalog.normalizedDefaultRegionCode(
            from: defaultRegionCode
          )
        } else {
          resolvedDefaultRegion = CountryCatalog.normalizedDefaultRegionCode()
        }

        let store = CNContactStore()
        let keys = Self.bulkEnumerationKeys()
        let request = CNContactFetchRequest(keysToFetch: keys)
        if let containerIdentifier {
          request.unifyResults = false
          request.predicate = CNContact.predicateForContactsInContainer(
            withIdentifier: containerIdentifier
          )
        }

        do {
          try store.enumerateContacts(with: request) { contact, stop in
            autoreleasepool {
              if flag.isCancelled || Task.isCancelled {
                stop.pointee = true
                return
              }

              if contact.phoneNumbers.isEmpty {
                continuation.yield(.phonelessContact(contact))
              } else {
                let resolvedName = Contact.resolvedIdentityName(for: contact) ?? "Unknown name"
                let identity = Contact.PrecomputedIdentity(
                  name: resolvedName,
                  initials: Contact.makeInitials(from: resolvedName),
                  avatarColorIndex: Contact.makeAvatarColorIndex(for: resolvedName)
                )
                for phoneNumber in contact.phoneNumbers {
                  if flag.isCancelled || Task.isCancelled {
                    stop.pointee = true
                    return
                  }

                  let newContact = Contact(
                    deviceContact: contact,
                    devicePhoneNumber: phoneNumber,
                    defaultRegionCode: resolvedDefaultRegion,
                    precomputedIdentity: identity,
                    parseNonExplicitNumbers: false
                  )
                  continuation.yield(.phoneEntry(newContact))
                }
              }
            }
          }

          continuation.finish()
        } catch {
          let nsError = error as NSError
          print("Error enumerating contacts (\(nsError.domain) code \(nsError.code))")
          continuation.finish()
        }
      }

      continuation.onTermination = { _ in
        flag.cancel()
        worker.cancel()
      }
    }
  }

  @discardableResult
  func saveFormattedContacts(_ contacts: [Contact]) async -> SaveOperationResult {
    return await saveFormattedContacts(contacts, defaultRegionCode: nil)
  }

  @discardableResult
  func saveFormattedContacts(
    _ contacts: [Contact],
    defaultRegionCode: String?
  ) async -> SaveOperationResult {
    let updates = contacts.map { contact in
      PhoneNumberUpdate(
        contact: contact,
        replacementPhoneNumber: contact.formatPhoneNumber()
      )
    }
    return await savePhoneNumberUpdates(updates, defaultRegionCode: defaultRegionCode)
  }

  @discardableResult
  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult {
    return await savePhoneNumberUpdates(updates, defaultRegionCode: nil)
  }

  static let saveBatchChunkSize = 50

  struct SaveBatchItem<Payload> {
    let identifier: String
    let weight: Int
    let payload: Payload
  }

  fileprivate enum SaveBatchError: Error {
    case mutableCopyFailed
  }

  /// Splits batch save items into chunks capped at `maxChunkSize` while ensuring no two items
  /// with the same contact identifier ever share a single `CNSaveRequest`.
  static func partitionIntoUniqueIDChunks<Payload>(
    _ items: [SaveBatchItem<Payload>],
    maxChunkSize: Int = saveBatchChunkSize
  ) -> [[SaveBatchItem<Payload>]] {
    guard !items.isEmpty else {
      return []
    }

    let effectiveLimit = max(1, maxChunkSize)
    var chunks: [[SaveBatchItem<Payload>]] = []
    var currentChunk: [SaveBatchItem<Payload>] = []
    var seenIDs: Set<String> = []

    for item in items {
      if currentChunk.count >= effectiveLimit || seenIDs.contains(item.identifier) {
        if !currentChunk.isEmpty {
          chunks.append(currentChunk)
          currentChunk = []
          seenIDs = []
        }
      }

      currentChunk.append(item)
      seenIDs.insert(item.identifier)
    }

    if !currentChunk.isEmpty {
      chunks.append(currentChunk)
    }

    return chunks
  }

  /// Executes chunked `CNSaveRequest` writes and falls back to per-contact saves within any chunk
  /// whose transactional batch execution throws, preserving exact counts and cancellation checks.
  static func executeBatchedSave<Payload>(
    _ items: [SaveBatchItem<Payload>],
    maxChunkSize: Int = saveBatchChunkSize,
    isCancelled: () -> Bool = {
      return Task.isCancelled
    },
    executeChunk: ([SaveBatchItem<Payload>]) throws -> Void,
    onItemFailure: (Error, SaveBatchItem<Payload>) -> Void = { _, _ in }
  ) -> SaveOperationResult {
    guard !items.isEmpty else {
      return .empty
    }

    let chunks = partitionIntoUniqueIDChunks(items, maxChunkSize: maxChunkSize)
    var succeeded = 0
    var failed = 0
    var succeededIDs: Set<String> = []

    for chunk in chunks {
      if isCancelled() {
        break
      }

      autoreleasepool {
        if chunk.count == 1 {
          let singleItem = chunk[0]
          do {
            try executeChunk(chunk)
            succeeded += singleItem.weight
            succeededIDs.insert(singleItem.identifier)
          } catch {
            failed += singleItem.weight
            onItemFailure(error, singleItem)
          }

          return
        }

        do {
          try executeChunk(chunk)
          for item in chunk {
            succeeded += item.weight
            succeededIDs.insert(item.identifier)
          }
        } catch {
          for item in chunk {
            if isCancelled() {
              break
            }

            autoreleasepool {
              do {
                try executeChunk([item])
                succeeded += item.weight
                succeededIDs.insert(item.identifier)
              } catch {
                failed += item.weight
                onItemFailure(error, item)
              }
            }
          }
        }
      }
    }

    return SaveOperationResult(
      succeededCount: succeeded,
      failedCount: failed,
      succeededIdentifiers: succeededIDs
    )
  }

  @discardableResult
  func savePhoneNumberUpdates(
    _ updates: [PhoneNumberUpdate],
    defaultRegionCode: String?
  ) async -> SaveOperationResult {
    guard !updates.isEmpty else {
      return .empty
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return SaveOperationResult.empty
      }

      let store = CNContactStore()
      let groupedUpdates = Self.makeGroupedPhoneNumberUpdates(from: updates)
      let items = groupedUpdates.map { entry in
        return SaveBatchItem(
          identifier: entry.deviceContact.identifier,
          weight: entry.appliedUpdateCount,
          payload: entry
        )
      }
      return Self.executeBatchedSave(
        items,
        isCancelled: {
          return cancellationFlag.isCancelled || Task.isCancelled
        },
        executeChunk: { chunk in
          let saveRequest = CNSaveRequest()
          for item in chunk {
            guard
              let freshCopy = Self.makeUpdatedContact(
                from: item.payload.deviceContact,
                replacing: item.payload.replacements,
                defaultRegionCode: defaultRegionCode
              )
            else {
              throw SaveBatchError.mutableCopyFailed
            }

            saveRequest.update(freshCopy)
          }

          try store.execute(saveRequest)
        },
        onItemFailure: { error, _ in
          let nsError = error as NSError
          print("Error saving contact update (\(nsError.domain) code \(nsError.code))")
        }
      )
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  @discardableResult
  func saveModifiedContacts(_ contacts: [CNMutableContact]) async -> SaveOperationResult {
    guard !contacts.isEmpty else {
      return .empty
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return SaveOperationResult.empty
      }

      let store = CNContactStore()
      let items = contacts.map { mutableContact in
        return SaveBatchItem(
          identifier: mutableContact.identifier,
          weight: 1,
          payload: mutableContact
        )
      }
      return Self.executeBatchedSave(
        items,
        isCancelled: {
          return cancellationFlag.isCancelled || Task.isCancelled
        },
        executeChunk: { chunk in
          let saveRequest = CNSaveRequest()
          for item in chunk {
            guard let freshCopy = item.payload.mutableCopy() as? CNMutableContact else {
              throw SaveBatchError.mutableCopyFailed
            }

            saveRequest.update(freshCopy)
          }

          try store.execute(saveRequest)
        },
        onItemFailure: { error, _ in
          let nsError = error as NSError
          print("Error saving modified contact (\(nsError.domain) code \(nsError.code))")
        }
      )
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  @discardableResult
  func deleteContacts(_ contacts: [CNContact]) async -> SaveOperationResult {
    guard !contacts.isEmpty else {
      return .empty
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return SaveOperationResult.empty
      }

      let store = CNContactStore()
      let items = contacts.map { contact in
        return SaveBatchItem(
          identifier: contact.identifier,
          weight: 1,
          payload: contact
        )
      }
      return Self.executeBatchedSave(
        items,
        isCancelled: {
          return cancellationFlag.isCancelled || Task.isCancelled
        },
        executeChunk: { chunk in
          let saveRequest = CNSaveRequest()
          for item in chunk {
            guard let mutableCopy = item.payload.mutableCopy() as? CNMutableContact else {
              throw SaveBatchError.mutableCopyFailed
            }

            saveRequest.delete(mutableCopy)
          }

          try store.execute(saveRequest)
        },
        onItemFailure: { error, _ in
          let nsError = error as NSError
          print("Error deleting contact (\(nsError.domain) code \(nsError.code))")
        }
      )
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  @discardableResult
  func mergeDuplicateGroups(
    _ operations: [DuplicateMergeOperation]
  ) async -> SaveOperationResult {
    return await mergeDuplicateGroups(operations, groupMembershipSnapshot: nil)
  }

  static let donorPhotoPrefetchChunkSize = 20

  static func executeDuplicateMergeOperations(
    _ operations: [DuplicateMergeOperation],
    chunkSize: Int = donorPhotoPrefetchChunkSize,
    fetchContactsBatch: ([String], [any CNKeyDescriptor]) -> [String: CNContact],
    fetchContact: (String, [any CNKeyDescriptor]) -> CNContact?,
    executeOperation: (DuplicateMergeOperation, CNMutableContact) -> Void
  ) {
    executeDuplicateMergeOperations(
      operations,
      chunkSize: chunkSize,
      fetchContactsBatch: fetchContactsBatch,
      fetchContact: fetchContact,
      executeChunk: { chunkPairs in
        for pair in chunkPairs {
          executeOperation(pair.operation, pair.survivorToSave)
        }
      }
    )
  }

  static func executeDuplicateMergeOperations(
    _ operations: [DuplicateMergeOperation],
    chunkSize: Int = donorPhotoPrefetchChunkSize,
    isCancelled: () -> Bool = {
      return Task.isCancelled
    },
    fetchContactsBatch: ([String], [any CNKeyDescriptor]) -> [String: CNContact],
    fetchContact: (String, [any CNKeyDescriptor]) -> CNContact?,
    executeChunk: ([(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)]) -> Void
  ) {
    enum DonorPlan {
      case skip
      case inlineAvailable(CNContact)
      case needsBatchFetch(String)
    }

    let safeChunkSize = max(1, chunkSize)
    let photoKeys: [any CNKeyDescriptor] = [
      CNContactIdentifierKey as any CNKeyDescriptor,
      CNContactImageDataKey as any CNKeyDescriptor,
    ]
    var startIndex = 0
    while startIndex < operations.count {
      if isCancelled() {
        break
      }

      let endIndex = min(operations.count, startIndex + safeChunkSize)
      let chunk = Array(operations[startIndex..<endIndex])
      autoreleasepool {
        var donorPlans: [DonorPlan] = []
        donorPlans.reserveCapacity(chunk.count)
        var donorIDsToFetch: [String] = []
        var seenDonorIDsToFetch: Set<String> = []
        var prefetchedDonorByID: [String: CNContact] = [:]
        var prefetchedDonorUseCounts: [String: Int] = [:]
        var queriedMissingDonorIDs: Set<String> = []

        for operation in chunk {
          guard !operation.absorbedContactsToDelete.isEmpty else {
            donorPlans.append(.skip)
            continue
          }

          guard
            let donorID = operation.photoDonorIdentifier,
            !donorID.isEmpty,
            donorID != operation.survivorIdentifier
          else {
            donorPlans.append(.skip)
            continue
          }

          if let matchingDonor = operation.absorbedContactsToDelete.first(where: { candidate in
            return candidate.identifier == donorID
          }) {
            if matchingDonor.isKeyAvailable(CNContactImageDataKey),
              let imageData = matchingDonor.imageData,
              !imageData.isEmpty
            {
              donorPlans.append(.inlineAvailable(matchingDonor))
              continue
            }

            if matchingDonor.isKeyAvailable(CNContactImageDataAvailableKey)
              && !matchingDonor.imageDataAvailable
            {
              donorPlans.append(.skip)
              continue
            }
          }

          donorPlans.append(.needsBatchFetch(donorID))
          prefetchedDonorUseCounts[donorID, default: 0] += 1
          if seenDonorIDsToFetch.insert(donorID).inserted {
            donorIDsToFetch.append(donorID)
          }
        }

        if !donorIDsToFetch.isEmpty {
          let fetchedByID = fetchContactsBatch(donorIDsToFetch, photoKeys)
          for donorID in donorIDsToFetch {
            if let fetched = fetchedByID[donorID],
              fetched.isKeyAvailable(CNContactImageDataKey),
              let imageData = fetched.imageData,
              !imageData.isEmpty
            {
              prefetchedDonorByID[donorID] = fetched
            } else {
              queriedMissingDonorIDs.insert(donorID)
            }
          }
        }

        // Batch-prefetch photo-donated survivors lacking CNContactImageDataKey in the same
        // bounded chunk so prepareSurvivorForSave avoids unbatched per-merge survivor refetches.
        var survivorIDsToFetch: [String] = []
        var seenSurvivorIDsToFetch: Set<String> = []
        var prefetchedSurvivorByID: [String: CNContact] = [:]
        var prefetchedSurvivorUseCounts: [String: Int] = [:]
        var queriedMissingSurvivorIDs: Set<String> = []
        var operationNeedsSurvivorPrefetch = Array(repeating: false, count: chunk.count)
        for (index, operation) in chunk.enumerated() {
          guard !operation.survivorMutableContact.isKeyAvailable(CNContactImageDataKey) else {
            continue
          }

          let hasAvailableDonor: Bool
          switch donorPlans[index] {
          case .skip:
            hasAvailableDonor = false
          case .inlineAvailable:
            hasAvailableDonor = true
          case .needsBatchFetch(let batchDonorID):
            if prefetchedDonorByID[batchDonorID] != nil {
              hasAvailableDonor = true
            } else {
              hasAvailableDonor = false
            }
          }

          guard hasAvailableDonor else {
            continue
          }

          let survivorID = operation.survivorIdentifier
          operationNeedsSurvivorPrefetch[index] = true
          prefetchedSurvivorUseCounts[survivorID, default: 0] += 1
          if seenSurvivorIDsToFetch.insert(survivorID).inserted {
            survivorIDsToFetch.append(survivorID)
          }
        }

        if !survivorIDsToFetch.isEmpty {
          let survivorPhotoKeys =
            bulkEnumerationKeys() + [CNContactImageDataKey as any CNKeyDescriptor]
          let fetchedSurvivorsByID = fetchContactsBatch(survivorIDsToFetch, survivorPhotoKeys)
          for survivorID in survivorIDsToFetch {
            if let fetched = fetchedSurvivorsByID[survivorID] {
              prefetchedSurvivorByID[survivorID] = fetched
            } else {
              queriedMissingSurvivorIDs.insert(survivorID)
            }
          }
        }

        var preparedPairs:
          [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)] = []
        preparedPairs.reserveCapacity(chunk.count)
        for (index, operation) in chunk.enumerated() {
          autoreleasepool {
            guard !operation.absorbedContactsToDelete.isEmpty else {
              return
            }

            let plan = donorPlans[index]
            let shouldUseSurvivorPrefetch = operationNeedsSurvivorPrefetch[index]
            var didHandleDonorLookup = false
            var didHandleSurvivorLookup = false
            let survivorToSave = prepareSurvivorForSave(
              operation: operation,
              fetchContact: { identifier, keys in
                if !didHandleDonorLookup,
                  let donorID = operation.photoDonorIdentifier,
                  identifier == donorID
                {
                  didHandleDonorLookup = true
                  switch plan {
                  case .skip:
                    return nil
                  case .inlineAvailable(let inlineDonor):
                    return inlineDonor
                  case .needsBatchFetch(let batchDonorID):
                    if queriedMissingDonorIDs.contains(batchDonorID) {
                      return nil
                    }

                    guard let prefetched = prefetchedDonorByID[batchDonorID] else {
                      return nil
                    }

                    let remainingUses = (prefetchedDonorUseCounts[batchDonorID] ?? 1) - 1
                    if remainingUses <= 0 {
                      prefetchedDonorUseCounts.removeValue(forKey: batchDonorID)
                      prefetchedDonorByID.removeValue(forKey: batchDonorID)
                    } else {
                      prefetchedDonorUseCounts[batchDonorID] = remainingUses
                    }

                    return prefetched
                  }
                }

                if shouldUseSurvivorPrefetch,
                  !didHandleSurvivorLookup,
                  identifier == operation.survivorIdentifier
                {
                  didHandleSurvivorLookup = true
                  let survivorID = operation.survivorIdentifier
                  if queriedMissingSurvivorIDs.contains(survivorID) {
                    return nil
                  }

                  guard let prefetched = prefetchedSurvivorByID[survivorID] else {
                    return nil
                  }

                  let remainingUses = (prefetchedSurvivorUseCounts[survivorID] ?? 1) - 1
                  if remainingUses <= 0 {
                    prefetchedSurvivorUseCounts.removeValue(forKey: survivorID)
                    prefetchedSurvivorByID.removeValue(forKey: survivorID)
                  } else {
                    prefetchedSurvivorUseCounts[survivorID] = remainingUses
                  }

                  return prefetched
                }

                return fetchContact(identifier, keys)
              }
            )
            preparedPairs.append((operation: operation, survivorToSave: survivorToSave))
          }
        }

        if !preparedPairs.isEmpty {
          executeChunk(preparedPairs)
        }
      }

      startIndex = endIndex
    }
  }

  /// Partitions prepared duplicate-merge pairs into contiguous sub-chunks whose survivor and
  /// absorbed contact identifiers are strictly disjoint so one `CNSaveRequest` never touches the
  /// same contact twice.
  static func partitionMergePairsIntoDisjointChunks(
    _ pairs: [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)]
  ) -> [[(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)]] {
    guard !pairs.isEmpty else {
      return []
    }

    var chunks: [[(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)]] = []
    var currentChunk: [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)] = []
    var seenIdentifiers: Set<String> = []

    for pair in pairs {
      var pairIDs: Set<String> = [
        pair.operation.survivorIdentifier,
        pair.survivorToSave.identifier,
      ]
      for absorbedID in pair.operation.absorbedIdentifiers {
        pairIDs.insert(absorbedID)
      }

      for duplicate in pair.operation.absorbedContactsToDelete {
        pairIDs.insert(duplicate.identifier)
      }

      if !currentChunk.isEmpty && !seenIdentifiers.isDisjoint(with: pairIDs) {
        chunks.append(currentChunk)
        currentChunk = []
        seenIdentifiers.removeAll(keepingCapacity: true)
      }

      currentChunk.append(pair)
      seenIdentifiers.formUnion(pairIDs)
    }

    if !currentChunk.isEmpty {
      chunks.append(currentChunk)
    }

    return chunks
  }

  /// Executes disjoint duplicate-merge pairs in a single `CNSaveRequest` per sub-chunk when size
  /// exceeds 1, falling back to fresh-copy per-operation saves when the batched write throws.
  static func executeBatchedDuplicateMergePairs(
    _ pairs: [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)],
    isCancelled: () -> Bool = {
      return Task.isCancelled
    },
    executeSave: (
      [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)]
    ) throws -> Void,
    onOperationSucceeded: (DuplicateMergeOperation, CNMutableContact) -> Void = { _, _ in },
    onOperationFailed: (Error, DuplicateMergeOperation) -> Void = { _, _ in }
  ) -> SaveOperationResult {
    let subChunks = partitionMergePairsIntoDisjointChunks(pairs)
    var succeeded = 0
    var failed = 0
    var succeededIDs: Set<String> = []

    for subChunk in subChunks {
      if isCancelled() {
        break
      }

      if subChunk.count == 1 {
        let single = subChunk[0]
        do {
          try executeSave([single])
          succeeded += 1
          succeededIDs.insert(single.operation.survivorIdentifier)
          onOperationSucceeded(single.operation, single.survivorToSave)
        } catch {
          failed += 1
          onOperationFailed(error, single.operation)
        }

        continue
      }

      do {
        try executeSave(subChunk)
        for pair in subChunk {
          succeeded += 1
          succeededIDs.insert(pair.operation.survivorIdentifier)
          onOperationSucceeded(pair.operation, pair.survivorToSave)
        }
      } catch {
        for pair in subChunk {
          if isCancelled() {
            break
          }

          do {
            try executeSave([pair])
            succeeded += 1
            succeededIDs.insert(pair.operation.survivorIdentifier)
            onOperationSucceeded(pair.operation, pair.survivorToSave)
          } catch {
            failed += 1
            onOperationFailed(error, pair.operation)
          }
        }
      }
    }

    return SaveOperationResult(
      succeededCount: succeeded,
      failedCount: failed,
      succeededIdentifiers: succeededIDs
    )
  }

  private static func makeMergeSaveRequest(
    for pairs: [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)]
  ) throws -> CNSaveRequest {
    let saveRequest = CNSaveRequest()
    for pair in pairs {
      guard let freshSurvivor = pair.survivorToSave.mutableCopy() as? CNMutableContact else {
        throw SaveBatchError.mutableCopyFailed
      }

      saveRequest.update(freshSurvivor)
      for duplicate in pair.operation.absorbedContactsToDelete {
        guard let freshDuplicate = duplicate.mutableCopy() as? CNMutableContact else {
          throw SaveBatchError.mutableCopyFailed
        }

        saveRequest.delete(freshDuplicate)
      }
    }

    return saveRequest
  }

  @discardableResult
  func mergeDuplicateGroups(
    _ operations: [DuplicateMergeOperation],
    groupMembershipSnapshot: ContactGroupMembershipSnapshot?
  ) async -> SaveOperationResult {
    guard !operations.isEmpty else {
      return .empty
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return SaveOperationResult.empty
      }

      let isCancelled: () -> Bool = {
        return cancellationFlag.isCancelled || Task.isCancelled
      }
      let store = CNContactStore()
      let constituentCache = Self.ContainerConstituentCache()
      let groupsByContactID: [String: [CNGroup]]
      if let groupMembershipSnapshot {
        groupsByContactID = groupMembershipSnapshot.groupsByContactID
      } else {
        groupsByContactID = Self.loadGroupsByContactIdentifier(
          from: store,
          isCancelled: isCancelled
        )
      }

      var succeeded = 0
      var failed = 0
      var succeededIDs: Set<String> = []

      Self.executeDuplicateMergeOperations(
        operations,
        isCancelled: isCancelled,
        fetchContactsBatch: { identifiers, keys in
          return Self.fetchStoredContacts(
            withIdentifiers: identifiers,
            keysToFetch: keys,
            in: store
          )
        },
        fetchContact: { identifier, keys in
          return Self.fetchStoredContact(
            withIdentifier: identifier,
            keysToFetch: keys,
            in: store
          )
        },
        executeChunk: { chunkPairs in
          var succeededPairs:
            [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)] = []
          succeededPairs.reserveCapacity(chunkPairs.count)
          let chunkResult = Self.executeBatchedDuplicateMergePairs(
            chunkPairs,
            isCancelled: isCancelled,
            executeSave: { pairsToSave in
              let saveRequest = try Self.makeMergeSaveRequest(for: pairsToSave)
              try store.execute(saveRequest)
            },
            onOperationSucceeded: { operation, survivorToSave in
              succeededPairs.append((operation: operation, survivorToSave: survivorToSave))
            },
            onOperationFailed: { error, _ in
              let nsError = error as NSError
              print("Error merging duplicate group (\(nsError.domain) code \(nsError.code))")
            }
          )
          // Best-effort preservation of same-container CNGroup (Contacts List) memberships.
          Self.preserveGroupMembershipsBatch(
            for: succeededPairs,
            groupsByContactID: groupsByContactID,
            constituentCache: constituentCache,
            in: store
          )
          succeeded += chunkResult.succeededCount
          failed += chunkResult.failedCount
          succeededIDs.formUnion(chunkResult.succeededIdentifiers)
        }
      )

      return SaveOperationResult(
        succeededCount: succeeded,
        failedCount: failed,
        succeededIdentifiers: succeededIDs
      )
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  func loadGroupMembershipSnapshot() async -> ContactGroupMembershipSnapshot? {
    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return ContactGroupMembershipSnapshot?.none
      }

      let isCancelled: () -> Bool = {
        return cancellationFlag.isCancelled || Task.isCancelled
      }
      let store = CNContactStore()
      let groupsByContactID = Self.loadGroupsByContactIdentifier(
        from: store,
        isCancelled: isCancelled
      )
      if isCancelled() {
        return ContactGroupMembershipSnapshot?.none
      }

      return ContactGroupMembershipSnapshot(groupsByContactID: groupsByContactID)
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  func captureDeletedSnapshots(for contacts: [CNContact]) async -> [DeletedContactUndoSnapshot] {
    return await captureDeletedSnapshots(for: contacts, groupMembershipSnapshot: nil)
  }

  func captureDeletedSnapshots(
    for contacts: [CNContact],
    groupMembershipSnapshot: ContactGroupMembershipSnapshot?
  ) async -> [DeletedContactUndoSnapshot] {
    guard !contacts.isEmpty else {
      return []
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return [DeletedContactUndoSnapshot]()
      }

      let store = CNContactStore()
      let groupsByContactID: [String: [CNGroup]]
      if let groupMembershipSnapshot {
        groupsByContactID = groupMembershipSnapshot.groupsByContactID
      } else {
        groupsByContactID = Self.loadGroupsByContactIdentifier(
          from: store,
          isCancelled: {
            return cancellationFlag.isCancelled || Task.isCancelled
          }
        )
      }

      if cancellationFlag.isCancelled || Task.isCancelled {
        return [DeletedContactUndoSnapshot]()
      }

      let cachedAllContainerIDs = try? store.containers(matching: nil).map(\.identifier)
      let resolution = Self.resolveDeletedSnapshotContainersAndConstituents(
        for: contacts,
        allContainerIdentifiers: {
          if cancellationFlag.isCancelled || Task.isCancelled {
            return []
          }

          return cachedAllContainerIDs ?? []
        },
        enumerateContactIDsInContainer: { containerID, visit in
          if cancellationFlag.isCancelled || Task.isCancelled {
            return
          }

          let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
          let predicate = CNContact.predicateForContactsInContainer(withIdentifier: containerID)
          let request = CNContactFetchRequest(keysToFetch: idOnlyKeys)
          request.predicate = predicate
          request.unifyResults = false
          try store.enumerateContacts(with: request) { contact, stop in
            if cancellationFlag.isCancelled || Task.isCancelled {
              stop.pointee = true
              return
            }

            autoreleasepool {
              visit(contact.identifier)
            }
          }
        },
        fallbackContainerIDForContact: { contactID in
          if cancellationFlag.isCancelled || Task.isCancelled {
            return nil
          }

          let containerPredicate = CNContainer.predicateForContainerOfContact(
            withIdentifier: contactID
          )
          return try? store.containers(matching: containerPredicate).first?.identifier
        },
        fetchConstituents: { unifiedTargets, cachedConstituentIDs in
          if cancellationFlag.isCancelled || Task.isCancelled {
            return [:]
          }

          return Self.fetchConstituentsByUnifiedID(
            forUnifiedContacts: unifiedTargets,
            keysToFetch: Self.bulkEnumerationKeys(),
            chunkSize: Self.donorPhotoPrefetchChunkSize,
            cachedConstituentIDs: cachedConstituentIDs,
            in: store
          )
        }
      )

      if cancellationFlag.isCancelled || Task.isCancelled {
        return [DeletedContactUndoSnapshot]()
      }

      return Self.buildDeletedSnapshots(
        for: contacts,
        groupsByContactID: groupsByContactID,
        containerIDByContactID: resolution.containerIDByContactID,
        constituentsByUnifiedID: resolution.constituentsByUnifiedID,
        constituentContainerIDByContactID: resolution.constituentContainerIDByContactID,
        fetchFullResolutionPhotoData: { photoIDs in
          return Self.fetchFullResolutionImageData(
            forIdentifiers: photoIDs,
            chunkSize: Self.donorPhotoPrefetchChunkSize,
            isCancelled: {
              return cancellationFlag.isCancelled || Task.isCancelled
            },
            fetchChunk: { chunkIDs, photoKeys in
              return Self.fetchStoredContacts(
                withIdentifiers: chunkIDs,
                keysToFetch: photoKeys,
                in: store
              )
            }
          )
        },
        fetchConstituentFullResolutionPhotoData: { constituentPhotoIDs in
          return Self.fetchFullResolutionImageData(
            forIdentifiers: constituentPhotoIDs,
            chunkSize: Self.donorPhotoPrefetchChunkSize,
            isCancelled: {
              return cancellationFlag.isCancelled || Task.isCancelled
            },
            fetchChunk: { chunkIDs, photoKeys in
              let request = CNContactFetchRequest(keysToFetch: photoKeys)
              request.unifyResults = false
              request.predicate = CNContact.predicateForContacts(withIdentifiers: chunkIDs)
              var fetchedByID: [String: CNContact] = [:]
              try? store.enumerateContacts(with: request) { constituent, stop in
                if cancellationFlag.isCancelled || Task.isCancelled {
                  stop.pointee = true
                  return
                }

                autoreleasepool {
                  fetchedByID[constituent.identifier] = constituent
                }
              }

              return fetchedByID
            }
          )
        }
      )
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  /// Assembles deleted-contact undo snapshots while batching full-resolution photo fetches only
  /// for contacts that lack `CNContactImageDataKey` yet report `imageDataAvailable == true`.
  static func buildDeletedSnapshots(
    for contacts: [CNContact],
    groupsByContactID: [String: [CNGroup]] = [:],
    containerIDByContactID: [String: String],
    constituentsByUnifiedID: [String: [CNContact]] = [:],
    constituentContainerIDByContactID: [String: String] = [:],
    chunkSize: Int = donorPhotoPrefetchChunkSize,
    fetchFullResolutionPhotos: ([String]) -> [String: CNContact]
  ) -> [DeletedContactUndoSnapshot] {
    return buildDeletedSnapshots(
      for: contacts,
      groupsByContactID: groupsByContactID,
      containerIDByContactID: containerIDByContactID,
      constituentsByUnifiedID: constituentsByUnifiedID,
      constituentContainerIDByContactID: constituentContainerIDByContactID,
      fetchFullResolutionPhotoData: { photoIDs in
        let safeChunkSize = max(1, chunkSize)
        var photoDataByID: [String: Data] = [:]
        var startIndex = 0
        while startIndex < photoIDs.count {
          let endIndex = min(photoIDs.count, startIndex + safeChunkSize)
          let chunkIDs = Array(photoIDs[startIndex..<endIndex])
          autoreleasepool {
            let fetchedChunk = fetchFullResolutionPhotos(chunkIDs)
            for requestedID in chunkIDs {
              guard
                let fetchedContact = fetchedChunk[requestedID],
                fetchedContact.isKeyAvailable(CNContactImageDataKey),
                let imageData = fetchedContact.imageData,
                !imageData.isEmpty
              else {
                continue
              }

              photoDataByID[requestedID] = imageData
            }
          }

          startIndex = endIndex
        }

        return photoDataByID
      }
    )
  }

  /// Assembles deleted-contact undo snapshots using pre-extracted full-resolution photo `Data` so
  /// callers can release transient `CNContact` photo wrappers immediately per chunk.
  static func buildDeletedSnapshots(
    for contacts: [CNContact],
    groupsByContactID: [String: [CNGroup]] = [:],
    containerIDByContactID: [String: String],
    constituentsByUnifiedID: [String: [CNContact]] = [:],
    constituentContainerIDByContactID: [String: String] = [:],
    fetchFullResolutionPhotoData: ([String]) -> [String: Data],
    fetchConstituentFullResolutionPhotoData: (([String]) -> [String: Data])? = nil
  ) -> [DeletedContactUndoSnapshot] {
    var contactIDsNeedingPhoto: [String] = []
    var seenPhotoIDs: Set<String> = []
    var constituentIDsNeedingPhoto: [String] = []
    var seenConstituentPhotoIDs: Set<String> = []

    for contact in contacts {
      let containerID = containerIDByContactID[contact.identifier]
      if containerID == nil {
        let constituents = constituentsByUnifiedID[contact.identifier] ?? []
        if !constituents.isEmpty {
          if fetchConstituentFullResolutionPhotoData != nil {
            for constituent in constituents {
              if constituent.isKeyAvailable(CNContactImageDataKey) {
                continue
              }

              if !constituent.isKeyAvailable(CNContactImageDataAvailableKey)
                || constituent.imageDataAvailable
              {
                if seenConstituentPhotoIDs.insert(constituent.identifier).inserted {
                  constituentIDsNeedingPhoto.append(constituent.identifier)
                }
              }
            }
          }

          continue
        }
      }

      if contact.isKeyAvailable(CNContactImageDataKey) {
        continue
      }

      if !contact.isKeyAvailable(CNContactImageDataAvailableKey) || contact.imageDataAvailable {
        if seenPhotoIDs.insert(contact.identifier).inserted {
          contactIDsNeedingPhoto.append(contact.identifier)
        }
      }
    }

    let photoDataByContactID: [String: Data]
    if contactIDsNeedingPhoto.isEmpty {
      photoDataByContactID = [:]
    } else {
      photoDataByContactID = fetchFullResolutionPhotoData(contactIDsNeedingPhoto)
    }

    let constituentPhotoDataByID: [String: Data]
    if constituentIDsNeedingPhoto.isEmpty {
      constituentPhotoDataByID = [:]
    } else if let fetchConstituentFullResolutionPhotoData {
      constituentPhotoDataByID = fetchConstituentFullResolutionPhotoData(
        constituentIDsNeedingPhoto
      )
    } else {
      constituentPhotoDataByID = [:]
    }

    var snapshots: [DeletedContactUndoSnapshot] = []
    snapshots.reserveCapacity(contacts.count)

    for contact in contacts {
      autoreleasepool {
        let containerID = containerIDByContactID[contact.identifier]
        if containerID == nil {
          let constituents = constituentsByUnifiedID[contact.identifier] ?? []
          if !constituents.isEmpty {
            for constituent in constituents {
              let cContainerID = constituentContainerIDByContactID[constituent.identifier]
              let cGroupIDs = (groupsByContactID[constituent.identifier] ?? []).map(\.identifier)
              let cImage: Data?
              if constituent.isKeyAvailable(CNContactImageDataKey) {
                cImage = constituent.imageData
              } else if !constituent.isKeyAvailable(CNContactImageDataAvailableKey)
                || constituent.imageDataAvailable
              {
                if let imageData = constituentPhotoDataByID[constituent.identifier],
                  !imageData.isEmpty
                {
                  cImage = imageData
                } else {
                  cImage = nil
                }
              } else {
                cImage = nil
              }

              snapshots.append(
                DeletedContactUndoSnapshot(
                  contact: constituent,
                  imageData: cImage,
                  containerIdentifier: cContainerID,
                  groupIdentifiers: cGroupIDs,
                  sourceTargetIdentifier: contact.identifier
                )
              )
            }

            return
          }
        }

        let groupIDs = (groupsByContactID[contact.identifier] ?? []).map(\.identifier)

        var capturedImage: Data?
        if contact.isKeyAvailable(CNContactImageDataKey) {
          capturedImage = contact.imageData
        } else if !contact.isKeyAvailable(CNContactImageDataAvailableKey)
          || contact.imageDataAvailable
        {
          if let imageData = photoDataByContactID[contact.identifier], !imageData.isEmpty {
            capturedImage = imageData
          } else {
            capturedImage = nil
          }
        }

        snapshots.append(
          DeletedContactUndoSnapshot(
            contact: contact,
            imageData: capturedImage,
            containerIdentifier: containerID,
            groupIdentifiers: groupIDs,
            sourceTargetIdentifier: contact.identifier
          )
        )
      }
    }

    return snapshots
  }

  private static let batchContainerLookupMinimumUniqueCount = 16

  private struct ContainerScanCache {
    let containerIDByConstituentID: [String: String]
    let orderedConstituentIDs: [String]
  }

  private static func resolveContainerIdentifiersWithScan(
    for contactIdentifiers: [String],
    captureScanCache: Bool,
    allContainerIdentifiers: () throws -> [String],
    enumerateContactIDsInContainer: (String, (String) -> Void) throws -> Void,
    fallbackContainerIDForContact: (String) -> String?
  ) -> (
    containerIDByContactID: [String: String],
    missingContactIDs: [String],
    scanCache: ContainerScanCache?
  ) {
    var containerIDByContactID: [String: String] = [:]
    var scanCache: ContainerScanCache?
    let requestedIDSet = Set(contactIdentifiers)
    let containerIDs = (try? allContainerIdentifiers()) ?? []
    let batchThreshold = max(containerIDs.count, batchContainerLookupMinimumUniqueCount)

    if !containerIDs.isEmpty && requestedIDSet.count > batchThreshold {
      var scannedContainerIDByConstituentID: [String: String] = [:]
      var scannedOrderedConstituentIDs: [String] = []
      var allContainersSucceeded = true

      for containerID in containerIDs {
        autoreleasepool {
          do {
            try enumerateContactIDsInContainer(containerID) { memberID in
              if requestedIDSet.contains(memberID) && containerIDByContactID[memberID] == nil {
                containerIDByContactID[memberID] = containerID
              }

              if captureScanCache && scannedContainerIDByConstituentID[memberID] == nil {
                scannedContainerIDByConstituentID[memberID] = containerID
                scannedOrderedConstituentIDs.append(memberID)
              }
            }
          } catch {
            allContainersSucceeded = false
          }
        }
      }

      if captureScanCache && allContainersSucceeded {
        scanCache = ContainerScanCache(
          containerIDByConstituentID: scannedContainerIDByConstituentID,
          orderedConstituentIDs: scannedOrderedConstituentIDs
        )
      }
    }

    var missingContactIDs: [String] = []
    var attemptedFallbackIDs: Set<String> = []
    for contactID in contactIdentifiers {
      if containerIDByContactID[contactID] != nil || attemptedFallbackIDs.contains(contactID) {
        continue
      }

      attemptedFallbackIDs.insert(contactID)
      if let fallbackID = fallbackContainerIDForContact(contactID) {
        containerIDByContactID[contactID] = fallbackID
      } else {
        missingContactIDs.append(contactID)
      }
    }

    return (containerIDByContactID, missingContactIDs, scanCache)
  }

  /// Resolves owning container identifiers for a batch of contacts, enumerating each container
  /// once when the unique contact count exceeds `max(containerIDs.count, 16)` and falling back
  /// once per unique contact for any missing or failed container lookup.
  static func resolveContainerIdentifiers(
    for contactIdentifiers: [String],
    allContainerIdentifiers: () throws -> [String],
    enumerateContactIDsInContainer: (String, (String) -> Void) throws -> Void,
    fallbackContainerIDForContact: (String) -> String?
  ) -> (containerIDByContactID: [String: String], missingContactIDs: [String]) {
    let result = resolveContainerIdentifiersWithScan(
      for: contactIdentifiers,
      captureScanCache: false,
      allContainerIdentifiers: allContainerIdentifiers,
      enumerateContactIDsInContainer: enumerateContactIDsInContainer,
      fallbackContainerIDForContact: fallbackContainerIDForContact
    )
    return (result.containerIDByContactID, result.missingContactIDs)
  }

  /// Resolves owning containers and unified-contact constituents for deleted-contact snapshots,
  /// reusing the initial full container scan across constituent discovery and unresolved
  /// constituent container lookup when every container enumerates successfully.
  static func resolveDeletedSnapshotContainersAndConstituents(
    for contacts: [CNContact],
    allContainerIdentifiers: () throws -> [String],
    enumerateContactIDsInContainer: (String, (String) -> Void) throws -> Void,
    fallbackContainerIDForContact: (String) -> String?,
    fetchConstituents: ([CNContact], [String]?) -> [String: [CNContact]]
  ) -> (
    containerIDByContactID: [String: String],
    constituentsByUnifiedID: [String: [CNContact]],
    constituentContainerIDByContactID: [String: String]
  ) {
    let containerLookup = resolveContainerIdentifiersWithScan(
      for: contacts.map(\.identifier),
      captureScanCache: true,
      allContainerIdentifiers: allContainerIdentifiers,
      enumerateContactIDsInContainer: enumerateContactIDsInContainer,
      fallbackContainerIDForContact: fallbackContainerIDForContact
    )
    let containerIDByContactID = containerLookup.containerIDByContactID
    let missingIDSet = Set(containerLookup.missingContactIDs)

    var unifiedTargets: [CNContact] = []
    var seenUnifiedTargetIDs: Set<String> = []
    for contact in contacts where missingIDSet.contains(contact.identifier) {
      if !seenUnifiedTargetIDs.contains(contact.identifier) {
        seenUnifiedTargetIDs.insert(contact.identifier)
        unifiedTargets.append(contact)
      }
    }

    guard !unifiedTargets.isEmpty else {
      return (containerIDByContactID, [:], containerIDByContactID)
    }

    let scanCache = containerLookup.scanCache
    let constituentsByUnifiedID = fetchConstituents(
      unifiedTargets,
      scanCache?.orderedConstituentIDs
    )

    var constituentContainerIDByContactID = containerIDByContactID
    var unresolvedConstituentIDs: [String] = []
    var seenConstituentIDs: Set<String> = []
    for constituents in constituentsByUnifiedID.values {
      for constituent in constituents {
        if constituentContainerIDByContactID[constituent.identifier] == nil
          && seenConstituentIDs.insert(constituent.identifier).inserted
        {
          unresolvedConstituentIDs.append(constituent.identifier)
        }
      }
    }

    if !unresolvedConstituentIDs.isEmpty {
      let remainingUnresolvedIDs: [String]
      if let scanCache {
        var stillMissingIDs: [String] = []
        for constituentID in unresolvedConstituentIDs {
          if let containerID = scanCache.containerIDByConstituentID[constituentID] {
            constituentContainerIDByContactID[constituentID] = containerID
          } else {
            stillMissingIDs.append(constituentID)
          }
        }

        remainingUnresolvedIDs = stillMissingIDs
      } else {
        remainingUnresolvedIDs = unresolvedConstituentIDs
      }

      if !remainingUnresolvedIDs.isEmpty {
        let constituentLookup = resolveContainerIdentifiers(
          for: remainingUnresolvedIDs,
          allContainerIdentifiers: allContainerIdentifiers,
          enumerateContactIDsInContainer: enumerateContactIDsInContainer,
          fallbackContainerIDForContact: fallbackContainerIDForContact
        )
        for (contactID, containerID) in constituentLookup.containerIDByContactID {
          constituentContainerIDByContactID[contactID] = containerID
        }
      }
    }

    return (
      containerIDByContactID,
      constituentsByUnifiedID,
      constituentContainerIDByContactID
    )
  }

  func fetchGroupIdentifiers(
    forContactIdentifiers identifiers: Set<String>
  ) async -> [String: Set<String>] {
    guard !identifiers.isEmpty else {
      return [:]
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return [String: Set<String>]()
      }

      let store = CNContactStore()
      let groupsByContactID = Self.loadGroupsByContactIdentifier(
        from: store,
        isCancelled: {
          return cancellationFlag.isCancelled || Task.isCancelled
        }
      )
      var result: [String: Set<String>] = [:]
      for identifier in identifiers {
        if cancellationFlag.isCancelled || Task.isCancelled {
          return [String: Set<String>]()
        }

        let groupIDs = Set((groupsByContactID[identifier] ?? []).map(\.identifier))
        result[identifier] = groupIDs
      }

      return result
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  static func fetchFullResolutionImageData(
    forContacts contacts: [CNContact],
    chunkSize: Int = donorPhotoPrefetchChunkSize,
    isCancelled: () -> Bool = {
      return false
    },
    fetchChunk: ([String], [any CNKeyDescriptor]) -> [String: CNContact]
  ) -> [String: Data] {
    guard !contacts.isEmpty else {
      return [:]
    }

    var imagesByID: [String: Data] = [:]
    var identifiersToFetch: [String] = []
    var seenFetchIDs: Set<String> = []
    for contact in contacts {
      let identifier = contact.identifier
      if identifier.isEmpty {
        continue
      }

      if contact.isKeyAvailable(CNContactImageDataKey) {
        if let imageData = contact.imageData, !imageData.isEmpty {
          imagesByID[identifier] = imageData
        }
      } else if seenFetchIDs.insert(identifier).inserted {
        identifiersToFetch.append(identifier)
      }
    }

    guard !identifiersToFetch.isEmpty else {
      return imagesByID
    }

    let fetchedImages = fetchFullResolutionImageData(
      forIdentifiers: identifiersToFetch,
      chunkSize: chunkSize,
      isCancelled: isCancelled,
      fetchChunk: fetchChunk
    )
    for (identifier, imageData) in fetchedImages {
      imagesByID[identifier] = imageData
    }

    return imagesByID
  }

  private static func fetchFullResolutionImageData(
    forIdentifiers identifiersToFetch: [String],
    chunkSize: Int,
    isCancelled: () -> Bool,
    fetchChunk: ([String], [any CNKeyDescriptor]) -> [String: CNContact]
  ) -> [String: Data] {
    guard !identifiersToFetch.isEmpty else {
      return [:]
    }

    let photoKeys: [any CNKeyDescriptor] = [
      CNContactIdentifierKey as any CNKeyDescriptor,
      CNContactImageDataKey as any CNKeyDescriptor,
    ]
    let safeChunkSize = max(1, chunkSize)
    var imagesByID: [String: Data] = [:]
    var startIndex = 0
    while startIndex < identifiersToFetch.count {
      if isCancelled() {
        break
      }

      let endIndex = min(identifiersToFetch.count, startIndex + safeChunkSize)
      let chunkIDs = Array(identifiersToFetch[startIndex..<endIndex])
      autoreleasepool {
        let fetchedByID = fetchChunk(chunkIDs, photoKeys)
        for requestedID in chunkIDs {
          guard
            let fetched = fetchedByID[requestedID],
            fetched.isKeyAvailable(CNContactImageDataKey),
            let imageData = fetched.imageData,
            !imageData.isEmpty
          else {
            continue
          }

          imagesByID[requestedID] = imageData
        }
      }

      startIndex = endIndex
    }

    return imagesByID
  }

  func fetchFullResolutionImageData(forContacts contacts: [CNContact]) async -> [String: Data] {
    guard !contacts.isEmpty else {
      return [:]
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return [String: Data]()
      }

      let store = CNContactStore()
      return Self.fetchFullResolutionImageData(
        forContacts: contacts,
        chunkSize: Self.donorPhotoPrefetchChunkSize,
        isCancelled: {
          return cancellationFlag.isCancelled || Task.isCancelled
        },
        fetchChunk: { chunkIDs, photoKeys in
          return Self.fetchStoredContacts(
            withIdentifiers: chunkIDs,
            keysToFetch: photoKeys,
            in: store
          )
        }
      )
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  func fetchFullResolutionImageData(for contact: CNContact) async -> Data? {
    if contact.isKeyAvailable(CNContactImageDataKey) {
      return contact.imageData
    }

    let cancellationFlag = CancellationFlag()
    let detachedTask = Task.detached {
      if cancellationFlag.isCancelled || Task.isCancelled {
        return Data?.none
      }

      let store = CNContactStore()
      let photoKeys: [any CNKeyDescriptor] = [CNContactImageDataKey as any CNKeyDescriptor]
      guard
        let fetched = Self.fetchStoredContact(
          withIdentifier: contact.identifier,
          keysToFetch: photoKeys,
          in: store
        ),
        fetched.isKeyAvailable(CNContactImageDataKey)
      else {
        return nil
      }

      return fetched.imageData
    }

    return await withTaskCancellationHandler(
      operation: {
        return await detachedTask.value
      },
      onCancel: {
        cancellationFlag.cancel()
        detachedTask.cancel()
      }
    )
  }

  /// Fetches `CNContactThumbnailImageDataKey` values in bounded chunks preferring exact
  /// non-unified constituent records first and falling back to `unifiedContacts` only for
  /// unmatched synthetic unified identifiers, transforming each non-empty thumbnail `Data`
  /// inside the chunk `autoreleasepool` so digest callers drop raw bytes immediately.
  static func fetchThumbnailValues<Value>(
    forContactIdentifiers identifiers: Set<String>,
    chunkSize: Int = saveBatchChunkSize,
    fetchNonUnified: ([String], [any CNKeyDescriptor]) -> [CNContact],
    fetchUnified: ([String], [any CNKeyDescriptor]) -> [CNContact],
    transform: (Data) -> Value
  ) -> [String: Value] {
    guard !identifiers.isEmpty else {
      return [:]
    }

    let orderedIDs = Array(
      identifiers.filter { identifier in
        if identifier.isEmpty {
          return false
        } else {
          return true
        }
      }
    )
    guard !orderedIDs.isEmpty else {
      return [:]
    }

    let thumbKeys: [any CNKeyDescriptor] = [
      CNContactIdentifierKey as any CNKeyDescriptor,
      CNContactThumbnailImageDataKey as any CNKeyDescriptor,
    ]
    let safeChunkSize = max(1, chunkSize)
    var valuesByID: [String: Value] = [:]
    var startIndex = 0

    func validThumbnailData(for contact: CNContact) -> Data? {
      guard
        contact.isKeyAvailable(CNContactThumbnailImageDataKey),
        let thumbnailData = contact.thumbnailImageData,
        !thumbnailData.isEmpty
      else {
        return nil
      }

      return thumbnailData
    }

    while startIndex < orderedIDs.count {
      let endIndex = min(orderedIDs.count, startIndex + safeChunkSize)
      let chunkIDs = Array(orderedIDs[startIndex..<endIndex])

      autoreleasepool {
        var matchedIDs: Set<String> = []
        let constituentContacts = fetchNonUnified(chunkIDs, thumbKeys)
        for contact in constituentContacts {
          matchedIDs.insert(contact.identifier)
          if let thumbnailData = validThumbnailData(for: contact) {
            valuesByID[contact.identifier] = transform(thumbnailData)
          }
        }

        let remainingIDs = chunkIDs.filter { identifier in
          if matchedIDs.contains(identifier) {
            return false
          } else {
            return true
          }
        }

        if !remainingIDs.isEmpty {
          let remainingIDSet = Set(remainingIDs)
          let unifiedContacts = fetchUnified(remainingIDs, thumbKeys)
          var unifiedWithData: [(contact: CNContact, data: Data, cachedValue: Value?)] = []
          unifiedWithData.reserveCapacity(unifiedContacts.count)
          for contact in unifiedContacts {
            if let thumbnailData = validThumbnailData(for: contact) {
              var cachedValue: Value? = nil
              if valuesByID[contact.identifier] == nil
                && remainingIDSet.contains(contact.identifier)
              {
                let value = transform(thumbnailData)
                cachedValue = value
                valuesByID[contact.identifier] = value
              }

              unifiedWithData.append(
                (contact: contact, data: thumbnailData, cachedValue: cachedValue)
              )
            }
          }

          if remainingIDs.count == 1 && unifiedContacts.count == 1 {
            if let firstEntry = unifiedWithData.first,
              valuesByID[remainingIDs[0]] == nil
            {
              valuesByID[remainingIDs[0]] = firstEntry.cachedValue ?? transform(firstEntry.data)
            }
          } else {
            for missingID in remainingIDs where valuesByID[missingID] == nil {
              for index in unifiedWithData.indices {
                if unifiedWithData[index].contact.isUnifiedWithContact(withIdentifier: missingID) {
                  let value: Value
                  if let existing = unifiedWithData[index].cachedValue {
                    value = existing
                  } else {
                    let computed = transform(unifiedWithData[index].data)
                    unifiedWithData[index].cachedValue = computed
                    value = computed
                  }

                  valuesByID[missingID] = value
                  break
                }
              }
            }
          }
        }
      }

      startIndex = endIndex
    }

    return valuesByID
  }

  private static func fetchThumbnailValues<Value>(
    forContactIdentifiers identifiers: Set<String>,
    in store: CNContactStore,
    transform: (Data) -> Value
  ) -> [String: Value] {
    return fetchThumbnailValues(
      forContactIdentifiers: identifiers,
      fetchNonUnified: { chunkIDs, keys in
        let predicate = CNContact.predicateForContacts(withIdentifiers: chunkIDs)
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = false
        request.predicate = predicate
        var fetched: [CNContact] = []
        try? store.enumerateContacts(with: request) { contact, _ in
          fetched.append(contact)
        }

        return fetched
      },
      fetchUnified: { remainingIDs, keys in
        let predicate = CNContact.predicateForContacts(withIdentifiers: remainingIDs)
        return (try? store.unifiedContacts(matching: predicate, keysToFetch: keys)) ?? []
      },
      transform: transform
    )
  }

  /// Fetches `CNContactThumbnailImageDataKey` bytes in bounded chunks preferring exact non-unified
  /// constituent records first and falling back to `unifiedContacts` only for unmatched synthetic
  /// unified identifiers.
  static func fetchThumbnailImageData(
    forContactIdentifiers identifiers: Set<String>,
    chunkSize: Int = saveBatchChunkSize,
    fetchNonUnified: ([String], [any CNKeyDescriptor]) -> [CNContact],
    fetchUnified: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> [String: Data] {
    return fetchThumbnailValues(
      forContactIdentifiers: identifiers,
      chunkSize: chunkSize,
      fetchNonUnified: fetchNonUnified,
      fetchUnified: fetchUnified
    ) { data in
      return data
    }
  }

  /// Fetches `CNContactThumbnailImageDataKey` digests in bounded chunks, hashing each non-empty
  /// thumbnail inside the chunk `autoreleasepool` and dropping the raw `Data` immediately.
  static func fetchThumbnailDigests(
    forContactIdentifiers identifiers: Set<String>,
    chunkSize: Int = saveBatchChunkSize,
    fetchNonUnified: ([String], [any CNKeyDescriptor]) -> [CNContact],
    fetchUnified: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> [String: String] {
    return fetchThumbnailValues(
      forContactIdentifiers: identifiers,
      chunkSize: chunkSize,
      fetchNonUnified: fetchNonUnified,
      fetchUnified: fetchUnified
    ) { data in
      return DuplicateGroup.makeThumbnailDigest(for: data)
    }
  }

  func fetchThumbnailImageData(forContactIdentifiers identifiers: Set<String>) -> [String: Data] {
    guard !identifiers.isEmpty else {
      return [:]
    }

    let store = CNContactStore()
    return Self.fetchThumbnailValues(
      forContactIdentifiers: identifiers,
      in: store
    ) { data in
      return data
    }
  }

  func fetchThumbnailDigests(forContactIdentifiers identifiers: Set<String>) -> [String: String] {
    guard !identifiers.isEmpty else {
      return [:]
    }

    let store = CNContactStore()
    return Self.fetchThumbnailValues(
      forContactIdentifiers: identifiers,
      in: store
    ) { data in
      return DuplicateGroup.makeThumbnailDigest(for: data)
    }
  }

  @discardableResult
  func applyUndoOperation(_ operation: ContactUndoOperation) async -> SaveOperationResult {
    // Intentionally uncancellable: `ContactListViewModel.undoLastAction()` pops the undo entry
    // whenever `failedCount == 0 && succeededCount > 0`, so aborting mid-batch would discard
    // un-reverted snapshots. `executeUndoLastAction()` runs outside view-lifecycle `.task`.
    return await Task.detached {
      let backend = CNContactStoreUndoBackend(store: CNContactStore())
      return Self.executeUndoOperation(operation, in: backend)
    }.value
  }

  static func executeUndoOperation(
    _ operation: ContactUndoOperation,
    in backend: any UndoStoreBackend
  ) -> SaveOperationResult {
    switch operation {
    case .restoreModifiedContacts(let snapshots):
      return restoreContacts(snapshots, in: backend)
    case .recreateDeletedContacts(let deletedSnapshots):
      return recreateContacts(deletedSnapshots, in: backend)
    case .revertDuplicateMerges(let merges):
      return revertMerges(merges, in: backend)
    }
  }

  static func restoreContacts(
    _ snapshots: [ModifiedContactUndoSnapshot],
    in backend: any UndoStoreBackend,
    maxChunkSize: Int = saveBatchChunkSize,
    isCancelled: () -> Bool = {
      return Task.isCancelled
    }
  ) -> SaveOperationResult {
    guard !snapshots.isEmpty else {
      return .empty
    }

    let keys = bulkEnumerationKeys()
    let rawItems = snapshots.map { item in
      return SaveBatchItem(
        identifier: item.targetIdentifier,
        weight: 1,
        payload: item
      )
    }
    let chunks = partitionIntoUniqueIDChunks(rawItems, maxChunkSize: maxChunkSize)
    var succeeded = 0
    var failed = 0
    var missingTargets = 0
    var completedIdentifiers: Set<String> = []

    for chunk in chunks {
      if isCancelled() {
        break
      }

      autoreleasepool {
        let chunkIDs = chunk.map(\.identifier)
        let fetchedByID = backend.fetchStoredContacts(
          withIdentifiers: chunkIDs,
          keysToFetch: keys
        )
        var updatesToSave: [SaveBatchItem<(snapshot: ModifiedContactUndoSnapshot, liveMutable: CNMutableContact)>] = []
        updatesToSave.reserveCapacity(chunk.count)
        var snapshotIDByTargetID: [String: String] = [:]

        for batchItem in chunk {
          let item = batchItem.payload
          guard let liveContact = fetchedByID[item.targetIdentifier] else {
            missingTargets += 1
            completedIdentifiers.insert(item.targetIdentifier)
            completedIdentifiers.insert(item.snapshot.identifier)
            continue
          }

          guard let liveMutable = liveContact.mutableCopy() as? CNMutableContact else {
            failed += 1
            continue
          }

          copyBulkMergedFields(from: item.snapshot, to: liveMutable)
          snapshotIDByTargetID[item.targetIdentifier] = item.snapshot.identifier
          updatesToSave.append(
            SaveBatchItem(
              identifier: item.targetIdentifier,
              weight: 1,
              payload: (snapshot: item, liveMutable: liveMutable)
            )
          )
        }

        if backend.supportsBatchedOperations {
          let batchResult = executeBatchedSave(
            updatesToSave,
            maxChunkSize: maxChunkSize,
            isCancelled: isCancelled,
            executeChunk: { saveChunk in
              try backend.updateContacts(saveChunk.map(\.payload.liveMutable))
            },
            onItemFailure: { error, _ in
              let nsError = error as NSError
              print("Error restoring contact (\(nsError.domain) code \(nsError.code))")
            }
          )
          succeeded += batchResult.succeededCount
          failed += batchResult.failedCount
          for targetID in batchResult.succeededIdentifiers {
            completedIdentifiers.insert(targetID)
            if let snapshotID = snapshotIDByTargetID[targetID] {
              completedIdentifiers.insert(snapshotID)
            }
          }
        } else {
          for updateItem in updatesToSave {
            if isCancelled() {
              break
            }

            do {
              try backend.updateContact(updateItem.payload.liveMutable)
              succeeded += 1
              completedIdentifiers.insert(updateItem.payload.snapshot.targetIdentifier)
              completedIdentifiers.insert(updateItem.payload.snapshot.snapshot.identifier)
            } catch {
              failed += 1
              let nsError = error as NSError
              print("Error restoring contact (\(nsError.domain) code \(nsError.code))")
            }
          }
        }
      }
    }

    return SaveOperationResult(
      succeededCount: succeeded,
      failedCount: failed,
      missingTargetCount: missingTargets,
      succeededIdentifiers: completedIdentifiers
    )
  }

  private static func existingContactIdentifier(
    for item: DeletedContactUndoSnapshot,
    in existingByID: [String: CNContact]
  ) -> String? {
    if existingByID[item.activeContactIdentifier] != nil {
      return item.activeContactIdentifier
    }

    if item.activeContactIdentifier != item.contact.identifier,
      existingByID[item.contact.identifier] != nil
    {
      return item.contact.identifier
    }

    return nil
  }

  private static func existingContactIdentifier(
    for item: DeletedContactUndoSnapshot,
    keysToFetch: [any CNKeyDescriptor],
    in backend: any UndoStoreBackend
  ) -> String? {
    if backend.fetchStoredContact(
      withIdentifier: item.activeContactIdentifier,
      keysToFetch: keysToFetch
    ) != nil {
      return item.activeContactIdentifier
    }

    if item.activeContactIdentifier != item.contact.identifier,
      backend.fetchStoredContact(
        withIdentifier: item.contact.identifier,
        keysToFetch: keysToFetch
      ) != nil
    {
      return item.contact.identifier
    }

    return nil
  }

  private static func recordRecreatedIdentifier(
    _ newIdentifier: String,
    for item: DeletedContactUndoSnapshot,
    recreatedIdentifierMap: inout [String: String],
    firstNewIDBySourceTarget: inout [String: String]
  ) {
    guard !newIdentifier.isEmpty else {
      return
    }

    recreatedIdentifierMap[item.contact.identifier] = newIdentifier
    recreatedIdentifierMap[item.activeContactIdentifier] = newIdentifier
    if firstNewIDBySourceTarget[item.sourceTargetIdentifier] == nil {
      firstNewIDBySourceTarget[item.sourceTargetIdentifier] = newIdentifier
    }
  }

  private static func recordAlreadyExistingIdentifier(
    _ existingIdentifier: String,
    for item: DeletedContactUndoSnapshot,
    recreatedIdentifierMap: inout [String: String],
    firstNewIDBySourceTarget: inout [String: String]
  ) {
    guard !existingIdentifier.isEmpty else {
      return
    }

    if existingIdentifier != item.activeContactIdentifier {
      recreatedIdentifierMap[item.activeContactIdentifier] = existingIdentifier
      if firstNewIDBySourceTarget[item.sourceTargetIdentifier] == nil {
        firstNewIDBySourceTarget[item.sourceTargetIdentifier] = existingIdentifier
      }
    } else if item.sourceTargetIdentifier != item.activeContactIdentifier {
      if firstNewIDBySourceTarget[item.sourceTargetIdentifier] == nil {
        firstNewIDBySourceTarget[item.sourceTargetIdentifier] = existingIdentifier
      }
    }
  }

  private static func addRecreatedItemWithFallback(
    _ item: DeletedContactUndoSnapshot,
    targetContainerIdentifier: String?,
    fresh: CNMutableContact,
    in backend: any UndoStoreBackend,
    succeeded: inout Int,
    failed: inout Int,
    completedIdentifiers: inout Set<String>,
    recreatedIdentifierMap: inout [String: String],
    firstNewIDBySourceTarget: inout [String: String]
  ) {
    do {
      let newIdentifier = try backend.addContact(
        fresh,
        toContainerWithIdentifier: targetContainerIdentifier
      )
      succeeded += 1
      recordRecreatedIdentifier(
        newIdentifier,
        for: item,
        recreatedIdentifierMap: &recreatedIdentifierMap,
        firstNewIDBySourceTarget: &firstNewIDBySourceTarget
      )
      if !newIdentifier.isEmpty {
        completedIdentifiers.insert(newIdentifier)
      }

      completedIdentifiers.insert(item.activeContactIdentifier)
      completedIdentifiers.insert(item.contact.identifier)
      backend.restoreGroupMemberships(item.groupIdentifiers, forAddedContact: fresh)
    } catch {
      // Fall back to default container with a fresh mutable instance if the original container rejected or moved.
      let fallbackFresh = VCardBackupExporter.makeFreshMutableContact(
        from: item.contact,
        explicitImageData: item.imageData
      )
      do {
        let newIdentifier = try backend.addContact(
          fallbackFresh,
          toContainerWithIdentifier: nil
        )
        succeeded += 1
        recordRecreatedIdentifier(
          newIdentifier,
          for: item,
          recreatedIdentifierMap: &recreatedIdentifierMap,
          firstNewIDBySourceTarget: &firstNewIDBySourceTarget
        )
        if !newIdentifier.isEmpty {
          completedIdentifiers.insert(newIdentifier)
        }

        completedIdentifiers.insert(item.activeContactIdentifier)
        completedIdentifiers.insert(item.contact.identifier)
        backend.restoreGroupMemberships(item.groupIdentifiers, forAddedContact: fallbackFresh)
      } catch {
        failed += 1
        let nsError = error as NSError
        print("Error recreating contact (\(nsError.domain) code \(nsError.code))")
      }
    }
  }

  static func recreateContacts(
    _ snapshots: [DeletedContactUndoSnapshot],
    in backend: any UndoStoreBackend,
    maxChunkSize: Int = saveBatchChunkSize,
    isCancelled: () -> Bool = {
      return Task.isCancelled
    }
  ) -> SaveOperationResult {
    guard !snapshots.isEmpty else {
      return .empty
    }

    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
    let validContainers = backend.validContainerIdentifiers()
    let safeChunkSize = max(1, maxChunkSize)
    var succeeded = 0
    var failed = 0
    var completedIdentifiers: Set<String> = []
    var recreatedIdentifierMap: [String: String] = [:]
    var firstNewIDBySourceTarget: [String: String] = [:]
    var startIndex = 0

    while startIndex < snapshots.count {
      if isCancelled() {
        break
      }

      let endIndex = min(snapshots.count, startIndex + safeChunkSize)
      let chunk = Array(snapshots[startIndex..<endIndex])

      autoreleasepool {
        var existenceIDs: [String] = []
        existenceIDs.reserveCapacity(chunk.count * 2)
        for item in chunk {
          existenceIDs.append(item.activeContactIdentifier)
          if item.contact.identifier != item.activeContactIdentifier {
            existenceIDs.append(item.contact.identifier)
          }
        }

        let existingByID = backend.fetchStoredContacts(
          withIdentifiers: existenceIDs,
          keysToFetch: idOnlyKeys
        )
        var pendingAdditions: [
          (item: DeletedContactUndoSnapshot, fresh: CNMutableContact, targetContainer: String?)
        ] = []
        pendingAdditions.reserveCapacity(chunk.count)

        for item in chunk {
          // Never mint a duplicate copy if the original or previously recreated record already exists.
          if let existingID = existingContactIdentifier(for: item, in: existingByID) {
            completedIdentifiers.insert(existingID)
            completedIdentifiers.insert(item.activeContactIdentifier)
            completedIdentifiers.insert(item.contact.identifier)
            recordAlreadyExistingIdentifier(
              existingID,
              for: item,
              recreatedIdentifierMap: &recreatedIdentifierMap,
              firstNewIDBySourceTarget: &firstNewIDBySourceTarget
            )
            continue
          }

          let fresh = VCardBackupExporter.makeFreshMutableContact(
            from: item.contact,
            explicitImageData: item.imageData
          )
          let targetContainer: String?
          if let cid = item.containerIdentifier,
            validContainers.isEmpty || validContainers.contains(cid)
          {
            targetContainer = cid
          } else {
            targetContainer = nil
          }

          pendingAdditions.append(
            (item: item, fresh: fresh, targetContainer: targetContainer)
          )
        }

        if pendingAdditions.isEmpty {
          return
        }

        if backend.supportsBatchedOperations && pendingAdditions.count > 1 {
          do {
            let batchInput = pendingAdditions.map { entry in
              return (
                mutable: entry.fresh,
                containerIdentifier: entry.targetContainer
              )
            }
            let mintedIDs = try backend.addContacts(batchInput)
            var groupEntries: [(groupIdentifiers: [String], mutable: CNMutableContact)] = []
            groupEntries.reserveCapacity(pendingAdditions.count)
            for (idx, entry) in pendingAdditions.enumerated() {
              let newIdentifier: String
              if idx < mintedIDs.count {
                newIdentifier = mintedIDs[idx]
              } else {
                newIdentifier = entry.fresh.identifier
              }

              succeeded += 1
              recordRecreatedIdentifier(
                newIdentifier,
                for: entry.item,
                recreatedIdentifierMap: &recreatedIdentifierMap,
                firstNewIDBySourceTarget: &firstNewIDBySourceTarget
              )
              if !newIdentifier.isEmpty {
                completedIdentifiers.insert(newIdentifier)
              }

              completedIdentifiers.insert(entry.item.activeContactIdentifier)
              completedIdentifiers.insert(entry.item.contact.identifier)
              if !entry.item.groupIdentifiers.isEmpty {
                groupEntries.append(
                  (groupIdentifiers: entry.item.groupIdentifiers, mutable: entry.fresh)
                )
              }
            }

            if !groupEntries.isEmpty {
              backend.restoreGroupMembershipsBatch(groupEntries)
            }

            return
          } catch {
            // Fall through to per-item add with default-container fallback on transactional chunk failure.
          }
        }

        for entry in pendingAdditions {
          if isCancelled() {
            break
          }

          autoreleasepool {
            let freshForItem: CNMutableContact
            if backend.supportsBatchedOperations && pendingAdditions.count > 1 {
              freshForItem = VCardBackupExporter.makeFreshMutableContact(
                from: entry.item.contact,
                explicitImageData: entry.item.imageData
              )
            } else {
              freshForItem = entry.fresh
            }

            addRecreatedItemWithFallback(
              entry.item,
              targetContainerIdentifier: entry.targetContainer,
              fresh: freshForItem,
              in: backend,
              succeeded: &succeeded,
              failed: &failed,
              completedIdentifiers: &completedIdentifiers,
              recreatedIdentifierMap: &recreatedIdentifierMap,
              firstNewIDBySourceTarget: &firstNewIDBySourceTarget
            )
          }
        }
      }

      startIndex = endIndex
    }

    var sourceTargetsNeedingUnifiedLookup: [(sourceTargetID: String, firstNewID: String)] = []
    var newIDsToResolve: [String] = []
    for (sourceTargetID, firstNewID) in firstNewIDBySourceTarget
    where recreatedIdentifierMap[sourceTargetID] == nil {
      sourceTargetsNeedingUnifiedLookup.append(
        (sourceTargetID: sourceTargetID, firstNewID: firstNewID)
      )
      newIDsToResolve.append(firstNewID)
    }

    if !newIDsToResolve.isEmpty {
      let resolvedByNewID = backend.resolveUnifiedIdentifiers(forNewIdentifiers: newIDsToResolve)
      for entry in sourceTargetsNeedingUnifiedLookup {
        let unifiedID = resolvedByNewID[entry.firstNewID] ?? entry.firstNewID
        if !unifiedID.isEmpty && unifiedID != entry.sourceTargetID {
          recreatedIdentifierMap[entry.sourceTargetID] = unifiedID
        }
      }
    }

    return SaveOperationResult(
      succeededCount: succeeded,
      failedCount: failed,
      succeededIdentifiers: completedIdentifiers,
      recreatedIdentifierMap: recreatedIdentifierMap
    )
  }

  private static func applyMergeUndoFields(
    from originalSurvivor: CNContact,
    merge: MergeGroupUndoSnapshot,
    to targetMutable: CNMutableContact
  ) {
    copyBulkMergedFields(from: originalSurvivor, to: targetMutable)
    if merge.photoWasDonated && targetMutable.isKeyAvailable(CNContactImageDataKey) {
      if merge.survivorOriginallyHadPhoto {
        if let originalImageData = merge.originalSurvivorImageData {
          targetMutable.imageData = originalImageData
        }
      } else {
        targetMutable.imageData = nil
      }
    }
  }

  private static func invalidateAliasedPrefetchEntries(
    for liveSurvivor: CNContact,
    liveSurvivorMayBeUnified: Bool,
    survivorTargetIdentifier: String,
    originalSurvivorIdentifier: String,
    prefetchedSurvivors: inout [String: CNContact],
    potentiallyUnifiedSurvivors: inout Set<String>,
    allSurvivorsPotentiallyUnified: Bool,
    prefetchedExisting: inout [String: CNContact],
    potentiallyUnifiedExisting: inout Set<String>,
    allExistingPotentiallyUnified: Bool,
    mutatedIDs: inout Set<String>
  ) {
    let liveIdentifier = liveSurvivor.identifier
    mutatedIDs.insert(liveIdentifier)
    mutatedIDs.insert(survivorTargetIdentifier)
    mutatedIDs.insert(originalSurvivorIdentifier)

    let hasDistinctTargetID = survivorTargetIdentifier != liveIdentifier
    let hasDistinctOriginalID = originalSurvivorIdentifier != liveIdentifier
      && originalSurvivorIdentifier != survivorTargetIdentifier

    // Always remove exact matches for the mutated identifiers in O(1).
    if prefetchedSurvivors.removeValue(forKey: liveIdentifier) != nil {
      potentiallyUnifiedSurvivors.remove(liveIdentifier)
    }

    if prefetchedExisting.removeValue(forKey: liveIdentifier) != nil {
      potentiallyUnifiedExisting.remove(liveIdentifier)
    }

    if hasDistinctTargetID {
      if prefetchedSurvivors.removeValue(forKey: survivorTargetIdentifier) != nil {
        potentiallyUnifiedSurvivors.remove(survivorTargetIdentifier)
      }

      if prefetchedExisting.removeValue(forKey: survivorTargetIdentifier) != nil {
        potentiallyUnifiedExisting.remove(survivorTargetIdentifier)
      }
    }

    if hasDistinctOriginalID {
      if prefetchedSurvivors.removeValue(forKey: originalSurvivorIdentifier) != nil {
        potentiallyUnifiedSurvivors.remove(originalSurvivorIdentifier)
      }

      if prefetchedExisting.removeValue(forKey: originalSurvivorIdentifier) != nil {
        potentiallyUnifiedExisting.remove(originalSurvivorIdentifier)
      }
    }

    func matchesAliasedEntry(key: String, contact: CNContact) -> Bool {
      if key == liveIdentifier || contact.identifier == liveIdentifier {
        return true
      }

      if liveSurvivor.isUnifiedWithContact(withIdentifier: key) {
        return true
      }

      if contact.isUnifiedWithContact(withIdentifier: liveIdentifier) {
        return true
      }

      if hasDistinctTargetID
        && contact.isUnifiedWithContact(withIdentifier: survivorTargetIdentifier)
      {
        return true
      }

      if hasDistinctOriginalID
        && contact.isUnifiedWithContact(withIdentifier: originalSurvivorIdentifier)
      {
        return true
      }

      return false
    }

    func pruneCache(
      _ cache: inout [String: CNContact],
      potentiallyUnified: inout Set<String>,
      allPotentiallyUnified: Bool
    ) {
      guard !cache.isEmpty else {
        return
      }

      var keysToRemove: [String]? = nil

      // Non-unified constituent records (unifyResults = false) are keyed by their own constituent
      // identifier and only alias a unified synthetic record (or a contact fetched via unified
      // fallback). Skip the full scan whenever neither side can participate in cross-ID aliasing.
      if liveSurvivorMayBeUnified || allPotentiallyUnified {
        for (key, contact) in cache {
          if matchesAliasedEntry(key: key, contact: contact) {
            if keysToRemove == nil {
              keysToRemove = [key]
            } else {
              keysToRemove?.append(key)
            }
          }
        }
      } else if !potentiallyUnified.isEmpty {
        for key in potentiallyUnified {
          guard let contact = cache[key] else {
            continue
          }

          if matchesAliasedEntry(key: key, contact: contact) {
            if keysToRemove == nil {
              keysToRemove = [key]
            } else {
              keysToRemove?.append(key)
            }
          }
        }
      }

      guard let invalidatedKeys = keysToRemove else {
        return
      }

      for key in invalidatedKeys {
        cache.removeValue(forKey: key)
        potentiallyUnified.remove(key)
        mutatedIDs.insert(key)
      }
    }

    pruneCache(
      &prefetchedSurvivors,
      potentiallyUnified: &potentiallyUnifiedSurvivors,
      allPotentiallyUnified: allSurvivorsPotentiallyUnified
    )
    pruneCache(
      &prefetchedExisting,
      potentiallyUnified: &potentiallyUnifiedExisting,
      allPotentiallyUnified: allExistingPotentiallyUnified
    )
  }

  static func revertMerges(
    _ merges: [MergeGroupUndoSnapshot],
    in backend: any UndoStoreBackend
  ) -> SaveOperationResult {
    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
    let baseFetchKeys = bulkEnumerationKeys()
    let photoFetchKeys = baseFetchKeys + [CNContactImageDataKey as any CNKeyDescriptor]
    let validContainers = backend.validContainerIdentifiers()
    var prefetchedSurvivorsWithoutPhoto: [String: CNContact] = [:]
    var potentiallyUnifiedSurvivorIDs: Set<String> = []
    var allSurvivorsPotentiallyUnified = false
    var prefetchedSurvivorQueryIDs: Set<String> = []
    var prefetchedExistingByID: [String: CNContact] = [:]
    var potentiallyUnifiedExistingIDs: Set<String> = []
    var allExistingPotentiallyUnified = false
    var prefetchedExistenceQueryIDs: Set<String> = []
    var survivorFrequency: [String: Int] = [:]
    var remainingAbsorbedMergeCountByID: [String: Int] = [:]
    var mutatedIDs: Set<String> = []

    if backend.supportsBatchedOperations && merges.count > 1 {
      for merge in merges {
        survivorFrequency[merge.survivorTargetIdentifier, default: 0] += 1
        var seenInMerge: Set<String> = []
        for item in merge.absorbedSnapshots {
          if seenInMerge.insert(item.activeContactIdentifier).inserted {
            remainingAbsorbedMergeCountByID[item.activeContactIdentifier, default: 0] += 1
          }

          if item.contact.identifier != item.activeContactIdentifier {
            if seenInMerge.insert(item.contact.identifier).inserted {
              remainingAbsorbedMergeCountByID[item.contact.identifier, default: 0] += 1
            }
          }
        }
      }

      // Skip bulk-prefetching photo-donated survivors (CNContactImageDataKey) to avoid holding
      // full-resolution photos for an entire undo batch in memory simultaneously.
      var survivorIDsWithoutPhoto: [String] = []
      for merge in merges {
        let survivorID = merge.survivorTargetIdentifier
        guard
          !merge.photoWasDonated,
          survivorFrequency[survivorID] == 1,
          remainingAbsorbedMergeCountByID[survivorID] == nil
        else {
          continue
        }

        survivorIDsWithoutPhoto.append(survivorID)
        prefetchedSurvivorQueryIDs.insert(survivorID)
      }

      if !survivorIDsWithoutPhoto.isEmpty {
        let survivorBatch = backend.fetchStoredContactsWithProvenance(
          withIdentifiers: survivorIDsWithoutPhoto,
          keysToFetch: baseFetchKeys
        )
        prefetchedSurvivorsWithoutPhoto = survivorBatch.contactsByID
        if let unifiedIDs = survivorBatch.potentiallyUnifiedIDs {
          potentiallyUnifiedSurvivorIDs = unifiedIDs
          for (key, contact) in prefetchedSurvivorsWithoutPhoto where contact.identifier != key {
            potentiallyUnifiedSurvivorIDs.insert(key)
          }
        } else {
          allSurvivorsPotentiallyUnified = true
        }
      }

      var allExistenceIDs: [String] = []
      for merge in merges {
        let survivorID = merge.survivorTargetIdentifier
        if prefetchedSurvivorQueryIDs.contains(survivorID),
          prefetchedSurvivorsWithoutPhoto[survivorID] == nil
        {
          continue
        }

        for item in merge.absorbedSnapshots {
          let activeID = item.activeContactIdentifier
          if survivorFrequency[activeID] == nil,
            remainingAbsorbedMergeCountByID[activeID] == 1,
            prefetchedExistenceQueryIDs.insert(activeID).inserted
          {
            allExistenceIDs.append(activeID)
          }

          let originalID = item.contact.identifier
          if originalID != activeID,
            survivorFrequency[originalID] == nil,
            remainingAbsorbedMergeCountByID[originalID] == 1,
            prefetchedExistenceQueryIDs.insert(originalID).inserted
          {
            allExistenceIDs.append(originalID)
          }
        }
      }

      if !allExistenceIDs.isEmpty {
        let existingBatch = backend.fetchStoredContactsWithProvenance(
          withIdentifiers: allExistenceIDs,
          keysToFetch: idOnlyKeys
        )
        prefetchedExistingByID = existingBatch.contactsByID
        if let unifiedIDs = existingBatch.potentiallyUnifiedIDs {
          potentiallyUnifiedExistingIDs = unifiedIDs
          for (key, contact) in prefetchedExistingByID where contact.identifier != key {
            potentiallyUnifiedExistingIDs.insert(key)
          }
        } else {
          allExistingPotentiallyUnified = true
        }
      }
    }

    func releaseConsumedExistenceIDs(for merge: MergeGroupUndoSnapshot) {
      guard !remainingAbsorbedMergeCountByID.isEmpty && !merge.absorbedSnapshots.isEmpty else {
        return
      }

      var seenInMerge: Set<String> = []
      func releaseID(_ identifier: String) {
        guard seenInMerge.insert(identifier).inserted else {
          return
        }

        guard let remaining = remainingAbsorbedMergeCountByID[identifier] else {
          return
        }

        let updatedCount = remaining - 1
        if updatedCount <= 0 {
          remainingAbsorbedMergeCountByID.removeValue(forKey: identifier)
          if survivorFrequency[identifier] == nil {
            prefetchedExistingByID.removeValue(forKey: identifier)
            potentiallyUnifiedExistingIDs.remove(identifier)
          }
        } else {
          remainingAbsorbedMergeCountByID[identifier] = updatedCount
        }
      }

      for item in merge.absorbedSnapshots {
        releaseID(item.activeContactIdentifier)
        if item.contact.identifier != item.activeContactIdentifier {
          releaseID(item.contact.identifier)
        }
      }
    }

    var succeeded = 0
    var failed = 0
    var missingTargets = 0
    var completedIdentifiers: Set<String> = []
    var combinedRecreatedMap: [String: String] = [:]

    // Process merges in bounded chunks so photo-donated survivor prefetches never hold
    // full-resolution photos for the entire undo batch in memory simultaneously.
    let safePhotoChunkSize = max(1, donorPhotoPrefetchChunkSize)
    var chunkStart = 0
    while chunkStart < merges.count {
      let chunkEnd = min(merges.count, chunkStart + safePhotoChunkSize)
      let mergeChunk = merges[chunkStart..<chunkEnd]
      autoreleasepool {
        var prefetchedPhotoSurvivors: [String: CNContact] = [:]
        var potentiallyUnifiedPhotoSurvivorIDs: Set<String> = []
        var allPhotoSurvivorsPotentiallyUnified = false
        var prefetchedPhotoSurvivorQueryIDs: Set<String> = []

        if backend.supportsBatchedOperations && merges.count > 1 {
          var photoSurvivorIDsInChunk: [String] = []
          for merge in mergeChunk {
            let survivorID = merge.survivorTargetIdentifier
            guard
              merge.photoWasDonated,
              survivorFrequency[survivorID] == 1,
              remainingAbsorbedMergeCountByID[survivorID] == nil,
              !mutatedIDs.contains(survivorID)
            else {
              continue
            }

            photoSurvivorIDsInChunk.append(survivorID)
          }

          if photoSurvivorIDsInChunk.count > 1 {
            prefetchedPhotoSurvivorQueryIDs = Set(photoSurvivorIDsInChunk)
            let photoBatch = backend.fetchStoredContactsWithProvenance(
              withIdentifiers: photoSurvivorIDsInChunk,
              keysToFetch: photoFetchKeys
            )
            prefetchedPhotoSurvivors = photoBatch.contactsByID
            if let unifiedIDs = photoBatch.potentiallyUnifiedIDs {
              potentiallyUnifiedPhotoSurvivorIDs = unifiedIDs
              for (key, contact) in prefetchedPhotoSurvivors where contact.identifier != key {
                potentiallyUnifiedPhotoSurvivorIDs.insert(key)
              }
            } else {
              allPhotoSurvivorsPotentiallyUnified = true
            }
          }
        }

        var pendingDonatedGroupRemovals:
          [(groupIdentifiers: [String], fromSurvivor: CNContact, survivorIdentifier: String)] = []

        for merge in mergeChunk {
          autoreleasepool {
            defer {
              releaseConsumedExistenceIDs(for: merge)
            }

            let fetchKeys: [any CNKeyDescriptor]
            if merge.photoWasDonated {
              fetchKeys = photoFetchKeys
            } else {
              fetchKeys = baseFetchKeys
            }

            let liveSurvivorCandidate: CNContact?
            let liveSurvivorMayBeUnified: Bool
            if merge.photoWasDonated {
              let consumedPhotoSurvivor = prefetchedPhotoSurvivors.removeValue(
                forKey: merge.survivorTargetIdentifier
              )
              let wasPhotoPrefetchedUnified = potentiallyUnifiedPhotoSurvivorIDs.remove(
                merge.survivorTargetIdentifier
              ) != nil
              if prefetchedPhotoSurvivorQueryIDs.contains(merge.survivorTargetIdentifier),
                !mutatedIDs.contains(merge.survivorTargetIdentifier)
              {
                liveSurvivorCandidate = consumedPhotoSurvivor
                if let candidate = consumedPhotoSurvivor {
                  liveSurvivorMayBeUnified = allPhotoSurvivorsPotentiallyUnified
                    || wasPhotoPrefetchedUnified
                    || candidate.identifier != merge.survivorTargetIdentifier
                } else {
                  liveSurvivorMayBeUnified = false
                }
              } else {
                liveSurvivorCandidate = backend.fetchStoredContact(
                  withIdentifier: merge.survivorTargetIdentifier,
                  keysToFetch: fetchKeys
                )
                liveSurvivorMayBeUnified = true
              }
            } else {
              let consumedPrefetchedSurvivor = prefetchedSurvivorsWithoutPhoto.removeValue(
                forKey: merge.survivorTargetIdentifier
              )
              let wasPrefetchedUnified = potentiallyUnifiedSurvivorIDs.remove(
                merge.survivorTargetIdentifier
              ) != nil
              if prefetchedSurvivorQueryIDs.contains(merge.survivorTargetIdentifier),
                !mutatedIDs.contains(merge.survivorTargetIdentifier)
              {
                liveSurvivorCandidate = consumedPrefetchedSurvivor
                if let candidate = consumedPrefetchedSurvivor {
                  liveSurvivorMayBeUnified = allSurvivorsPotentiallyUnified
                    || wasPrefetchedUnified
                    || candidate.identifier != merge.survivorTargetIdentifier
                } else {
                  liveSurvivorMayBeUnified = false
                }
              } else {
                liveSurvivorCandidate = backend.fetchStoredContact(
                  withIdentifier: merge.survivorTargetIdentifier,
                  keysToFetch: fetchKeys
                )
                liveSurvivorMayBeUnified = true
              }
            }

            guard let liveSurvivor = liveSurvivorCandidate else {
              let recreatedOnlyOutcome = recreateContacts(merge.absorbedSnapshots, in: backend)
              for (oldID, newID) in recreatedOnlyOutcome.recreatedIdentifierMap {
                combinedRecreatedMap[oldID] = newID
                mutatedIDs.insert(newID)
              }

              if recreatedOnlyOutcome.failedCount > 0 {
                failed += 1
              } else {
                completedIdentifiers.insert(merge.survivorTargetIdentifier)
                completedIdentifiers.insert(merge.originalSurvivor.identifier)
                if recreatedOnlyOutcome.succeededCount > 0 {
                  succeeded += 1
                } else {
                  missingTargets += 1
                }
              }

              return
            }

            guard let atomicSurvivorMutable = liveSurvivor.mutableCopy() as? CNMutableContact else {
              failed += 1
              return
            }

            // First try a single atomic save request covering all not-yet-recreated absorbed cards and
            // the survivor revert so partial state is avoided whenever all target containers accept writes.
            var fetchedExistingByID: [String: CNContact]? = nil
            if backend.supportsBatchedOperations && !merge.absorbedSnapshots.isEmpty {
              var existenceIDs: [String] = []
              existenceIDs.reserveCapacity(merge.absorbedSnapshots.count * 2)
              var canUsePrefetch = !prefetchedExistenceQueryIDs.isEmpty
              for item in merge.absorbedSnapshots {
                let activeID = item.activeContactIdentifier
                existenceIDs.append(activeID)
                if !prefetchedExistenceQueryIDs.contains(activeID) || mutatedIDs.contains(activeID) {
                  canUsePrefetch = false
                }

                let originalID = item.contact.identifier
                if originalID != activeID {
                  existenceIDs.append(originalID)
                  if !prefetchedExistenceQueryIDs.contains(originalID)
                    || mutatedIDs.contains(originalID)
                  {
                    canUsePrefetch = false
                  }
                }
              }

              if !canUsePrefetch {
                fetchedExistingByID = backend.fetchStoredContacts(
                  withIdentifiers: existenceIDs,
                  keysToFetch: idOnlyKeys
                )
              }
            }

            var missingAbsorbed: [DeletedContactUndoSnapshot] = []
            var atomicAdditions: [(mutable: CNMutableContact, containerIdentifier: String?)] = []
            var preExistingAbsorbed: [(item: DeletedContactUndoSnapshot, existingID: String)] = []
            for item in merge.absorbedSnapshots {
              let existingID: String?
              if backend.supportsBatchedOperations {
                if let fetchedExistingByID {
                  existingID = existingContactIdentifier(for: item, in: fetchedExistingByID)
                } else {
                  existingID = existingContactIdentifier(for: item, in: prefetchedExistingByID)
                }
              } else {
                existingID = existingContactIdentifier(
                  for: item,
                  keysToFetch: idOnlyKeys,
                  in: backend
                )
              }

              if let existingID {
                preExistingAbsorbed.append((item: item, existingID: existingID))
              } else {
                let fresh = VCardBackupExporter.makeFreshMutableContact(
                  from: item.contact,
                  explicitImageData: item.imageData
                )
                let targetContainer: String?
                if let cid = item.containerIdentifier,
                  validContainers.isEmpty || validContainers.contains(cid)
                {
                  targetContainer = cid
                } else {
                  targetContainer = nil
                }

                missingAbsorbed.append(item)
                atomicAdditions.append((mutable: fresh, containerIdentifier: targetContainer))
              }
            }

            applyMergeUndoFields(
              from: merge.originalSurvivor,
              merge: merge,
              to: atomicSurvivorMutable
            )
            var didCompleteAtomically = false
            do {
              let mintedIDs = try backend.executeAtomicMergeRevert(
                adding: atomicAdditions,
                updating: atomicSurvivorMutable
              )
              var atomicRecreatedMap: [String: String] = [:]
              var firstNewIDBySourceTarget: [String: String] = [:]
              for existingEntry in preExistingAbsorbed {
                recordAlreadyExistingIdentifier(
                  existingEntry.existingID,
                  for: existingEntry.item,
                  recreatedIdentifierMap: &atomicRecreatedMap,
                  firstNewIDBySourceTarget: &firstNewIDBySourceTarget
                )
              }

              var atomicGroupRestores:
                [(groupIdentifiers: [String], mutable: CNMutableContact)] = []
              for (idx, item) in missingAbsorbed.enumerated() where idx < mintedIDs.count {
                let mintedID = mintedIDs[idx]
                mutatedIDs.insert(mintedID)
                recordRecreatedIdentifier(
                  mintedID,
                  for: item,
                  recreatedIdentifierMap: &atomicRecreatedMap,
                  firstNewIDBySourceTarget: &firstNewIDBySourceTarget
                )
                if !item.groupIdentifiers.isEmpty {
                  atomicGroupRestores.append(
                    (
                      groupIdentifiers: item.groupIdentifiers,
                      mutable: atomicAdditions[idx].mutable
                    )
                  )
                }
              }

              if !atomicGroupRestores.isEmpty {
                backend.restoreGroupMembershipsBatch(atomicGroupRestores)
              }

              var sourceTargetsNeedingUnifiedLookup:
                [(sourceTargetID: String, firstNewID: String)] = []
              var newIDsToResolve: [String] = []
              for (sourceTargetID, firstNewID) in firstNewIDBySourceTarget
              where atomicRecreatedMap[sourceTargetID] == nil {
                sourceTargetsNeedingUnifiedLookup.append(
                  (sourceTargetID: sourceTargetID, firstNewID: firstNewID)
                )
                newIDsToResolve.append(firstNewID)
              }

              if !newIDsToResolve.isEmpty {
                let resolvedByNewID = backend.resolveUnifiedIdentifiers(
                  forNewIdentifiers: newIDsToResolve
                )
                for entry in sourceTargetsNeedingUnifiedLookup {
                  let unifiedID = resolvedByNewID[entry.firstNewID] ?? entry.firstNewID
                  if !unifiedID.isEmpty && unifiedID != entry.sourceTargetID {
                    atomicRecreatedMap[entry.sourceTargetID] = unifiedID
                    mutatedIDs.insert(unifiedID)
                  }
                }
              }

              for (oldID, newID) in atomicRecreatedMap {
                combinedRecreatedMap[oldID] = newID
                mutatedIDs.insert(newID)
              }

              invalidateAliasedPrefetchEntries(
                for: liveSurvivor,
                liveSurvivorMayBeUnified: liveSurvivorMayBeUnified,
                survivorTargetIdentifier: merge.survivorTargetIdentifier,
                originalSurvivorIdentifier: merge.originalSurvivor.identifier,
                prefetchedSurvivors: &prefetchedSurvivorsWithoutPhoto,
                potentiallyUnifiedSurvivors: &potentiallyUnifiedSurvivorIDs,
                allSurvivorsPotentiallyUnified: allSurvivorsPotentiallyUnified,
                prefetchedExisting: &prefetchedExistingByID,
                potentiallyUnifiedExisting: &potentiallyUnifiedExistingIDs,
                allExistingPotentiallyUnified: allExistingPotentiallyUnified,
                mutatedIDs: &mutatedIDs
              )
              if !prefetchedPhotoSurvivors.isEmpty {
                var unusedExisting: [String: CNContact] = [:]
                var unusedExistingUnified: Set<String> = []
                invalidateAliasedPrefetchEntries(
                  for: liveSurvivor,
                  liveSurvivorMayBeUnified: liveSurvivorMayBeUnified,
                  survivorTargetIdentifier: merge.survivorTargetIdentifier,
                  originalSurvivorIdentifier: merge.originalSurvivor.identifier,
                  prefetchedSurvivors: &prefetchedPhotoSurvivors,
                  potentiallyUnifiedSurvivors: &potentiallyUnifiedPhotoSurvivorIDs,
                  allSurvivorsPotentiallyUnified: allPhotoSurvivorsPotentiallyUnified,
                  prefetchedExisting: &unusedExisting,
                  potentiallyUnifiedExisting: &unusedExistingUnified,
                  allExistingPotentiallyUnified: false,
                  mutatedIDs: &mutatedIDs
                )
              }

              didCompleteAtomically = true
            } catch {
              didCompleteAtomically = false
            }

            if !didCompleteAtomically {
              // Fall back to per-contact recreation (with default-container fallback) before updating the
              // survivor so a read-only original container never loses absorbed contact data.
              let recreatedOutcome = recreateContacts(merge.absorbedSnapshots, in: backend)
              for (oldID, newID) in recreatedOutcome.recreatedIdentifierMap {
                combinedRecreatedMap[oldID] = newID
                mutatedIDs.insert(newID)
              }

              guard recreatedOutcome.failedCount == 0 else {
                failed += 1
                return
              }

              guard let fallbackSurvivorMutable = liveSurvivor.mutableCopy() as? CNMutableContact
              else {
                failed += 1
                return
              }

              applyMergeUndoFields(
                from: merge.originalSurvivor,
                merge: merge,
                to: fallbackSurvivorMutable
              )
              do {
                try backend.updateContact(fallbackSurvivorMutable)
                invalidateAliasedPrefetchEntries(
                  for: liveSurvivor,
                  liveSurvivorMayBeUnified: liveSurvivorMayBeUnified,
                  survivorTargetIdentifier: merge.survivorTargetIdentifier,
                  originalSurvivorIdentifier: merge.originalSurvivor.identifier,
                  prefetchedSurvivors: &prefetchedSurvivorsWithoutPhoto,
                  potentiallyUnifiedSurvivors: &potentiallyUnifiedSurvivorIDs,
                  allSurvivorsPotentiallyUnified: allSurvivorsPotentiallyUnified,
                  prefetchedExisting: &prefetchedExistingByID,
                  potentiallyUnifiedExisting: &potentiallyUnifiedExistingIDs,
                  allExistingPotentiallyUnified: allExistingPotentiallyUnified,
                  mutatedIDs: &mutatedIDs
                )
                if !prefetchedPhotoSurvivors.isEmpty {
                  var unusedExisting: [String: CNContact] = [:]
                  var unusedExistingUnified: Set<String> = []
                  invalidateAliasedPrefetchEntries(
                    for: liveSurvivor,
                    liveSurvivorMayBeUnified: liveSurvivorMayBeUnified,
                    survivorTargetIdentifier: merge.survivorTargetIdentifier,
                    originalSurvivorIdentifier: merge.originalSurvivor.identifier,
                    prefetchedSurvivors: &prefetchedPhotoSurvivors,
                    potentiallyUnifiedSurvivors: &potentiallyUnifiedPhotoSurvivorIDs,
                    allSurvivorsPotentiallyUnified: allPhotoSurvivorsPotentiallyUnified,
                    prefetchedExisting: &unusedExisting,
                    potentiallyUnifiedExisting: &unusedExistingUnified,
                    allExistingPotentiallyUnified: false,
                    mutatedIDs: &mutatedIDs
                  )
                }
              } catch {
                failed += 1
                return
              }
            }

            let donatedGroupIDs = donatedGroupIdentifiersToRemove(for: merge)
            if !donatedGroupIDs.isEmpty {
              pendingDonatedGroupRemovals.append(
                (
                  groupIdentifiers: donatedGroupIDs,
                  fromSurvivor: liveSurvivor,
                  survivorIdentifier: merge.survivorTargetIdentifier
                )
              )
            }

            succeeded += 1
            completedIdentifiers.insert(merge.survivorTargetIdentifier)
            completedIdentifiers.insert(merge.originalSurvivor.identifier)
          }
        }

        if !pendingDonatedGroupRemovals.isEmpty {
          backend.removeDonatedGroupMembershipsBatch(pendingDonatedGroupRemovals)
        }
      }

      chunkStart = chunkEnd
    }

    return SaveOperationResult(
      succeededCount: succeeded,
      failedCount: failed,
      missingTargetCount: missingTargets,
      succeededIdentifiers: completedIdentifiers,
      recreatedIdentifierMap: combinedRecreatedMap
    )
  }

  static func prepareSurvivorForSave(
    operation: DuplicateMergeOperation,
    fetchContact: (String, [any CNKeyDescriptor]) -> CNContact?
  ) -> CNMutableContact {
    guard let donorID = operation.photoDonorIdentifier else {
      return operation.survivorMutableContact
    }

    // CNSaveRequest.update preserves the survivor's existing stored photo when
    // CNContactImageDataKey is unfetched, and keeps loaded imageData intact when available.
    if donorID == operation.survivorIdentifier {
      return operation.survivorMutableContact
    }

    let photoKeys: [any CNKeyDescriptor] = [CNContactImageDataKey as any CNKeyDescriptor]
    guard
      let donor = fetchContact(donorID, photoKeys),
      donor.isKeyAvailable(CNContactImageDataKey),
      let donorImage = donor.imageData,
      !donorImage.isEmpty
    else {
      return operation.survivorMutableContact
    }

    if operation.survivorMutableContact.isKeyAvailable(CNContactImageDataKey) {
      operation.survivorMutableContact.imageData = donorImage
      return operation.survivorMutableContact
    }

    // Re-fetch survivor with CNContactImageDataKey so setting imageData never throws CNPropertyNotFetchedException.
    let survivorKeys = bulkEnumerationKeys() + photoKeys
    guard
      let refetchedSurvivor = fetchContact(operation.survivorIdentifier, survivorKeys),
      let targetMutable = refetchedSurvivor.mutableCopy() as? CNMutableContact
    else {
      return operation.survivorMutableContact
    }

    copyBulkMergedFields(from: operation.survivorMutableContact, to: targetMutable)
    if targetMutable.isKeyAvailable(CNContactImageDataKey) {
      targetMutable.imageData = donorImage
    }

    return targetMutable
  }

  static func copyBulkMergedFields(
    from source: CNContact,
    to target: CNMutableContact
  ) {
    if source.isKeyAvailable(CNContactTypeKey) && target.isKeyAvailable(CNContactTypeKey) {
      target.contactType = source.contactType
    }

    if source.isKeyAvailable(CNContactNamePrefixKey)
      && target.isKeyAvailable(CNContactNamePrefixKey)
    {
      target.namePrefix = source.namePrefix
    }

    if source.isKeyAvailable(CNContactGivenNameKey) && target.isKeyAvailable(CNContactGivenNameKey)
    {
      target.givenName = source.givenName
    }

    if source.isKeyAvailable(CNContactMiddleNameKey)
      && target.isKeyAvailable(CNContactMiddleNameKey)
    {
      target.middleName = source.middleName
    }

    if source.isKeyAvailable(CNContactFamilyNameKey)
      && target.isKeyAvailable(CNContactFamilyNameKey)
    {
      target.familyName = source.familyName
    }

    if source.isKeyAvailable(CNContactPreviousFamilyNameKey)
      && target.isKeyAvailable(CNContactPreviousFamilyNameKey)
    {
      target.previousFamilyName = source.previousFamilyName
    }

    if source.isKeyAvailable(CNContactNameSuffixKey)
      && target.isKeyAvailable(CNContactNameSuffixKey)
    {
      target.nameSuffix = source.nameSuffix
    }

    if source.isKeyAvailable(CNContactNicknameKey) && target.isKeyAvailable(CNContactNicknameKey) {
      target.nickname = source.nickname
    }

    if source.isKeyAvailable(CNContactPhoneticGivenNameKey)
      && target.isKeyAvailable(CNContactPhoneticGivenNameKey)
    {
      target.phoneticGivenName = source.phoneticGivenName
    }

    if source.isKeyAvailable(CNContactPhoneticMiddleNameKey)
      && target.isKeyAvailable(CNContactPhoneticMiddleNameKey)
    {
      target.phoneticMiddleName = source.phoneticMiddleName
    }

    if source.isKeyAvailable(CNContactPhoneticFamilyNameKey)
      && target.isKeyAvailable(CNContactPhoneticFamilyNameKey)
    {
      target.phoneticFamilyName = source.phoneticFamilyName
    }

    if source.isKeyAvailable(CNContactPhoneticOrganizationNameKey)
      && target.isKeyAvailable(CNContactPhoneticOrganizationNameKey)
    {
      target.phoneticOrganizationName = source.phoneticOrganizationName
    }

    if source.isKeyAvailable(CNContactOrganizationNameKey)
      && target.isKeyAvailable(CNContactOrganizationNameKey)
    {
      target.organizationName = source.organizationName
    }

    if source.isKeyAvailable(CNContactDepartmentNameKey)
      && target.isKeyAvailable(CNContactDepartmentNameKey)
    {
      target.departmentName = source.departmentName
    }

    if source.isKeyAvailable(CNContactJobTitleKey) && target.isKeyAvailable(CNContactJobTitleKey) {
      target.jobTitle = source.jobTitle
    }

    if source.isKeyAvailable(CNContactBirthdayKey) && target.isKeyAvailable(CNContactBirthdayKey) {
      target.birthday = source.birthday
    }

    if source.isKeyAvailable(CNContactNonGregorianBirthdayKey)
      && target.isKeyAvailable(CNContactNonGregorianBirthdayKey)
    {
      target.nonGregorianBirthday = source.nonGregorianBirthday
    }

    if source.isKeyAvailable(CNContactPhoneNumbersKey)
      && target.isKeyAvailable(CNContactPhoneNumbersKey)
    {
      target.phoneNumbers = source.phoneNumbers
    }

    if source.isKeyAvailable(CNContactEmailAddressesKey)
      && target.isKeyAvailable(CNContactEmailAddressesKey)
    {
      target.emailAddresses = source.emailAddresses
    }

    if source.isKeyAvailable(CNContactPostalAddressesKey)
      && target.isKeyAvailable(CNContactPostalAddressesKey)
    {
      target.postalAddresses = source.postalAddresses
    }

    if source.isKeyAvailable(CNContactUrlAddressesKey)
      && target.isKeyAvailable(CNContactUrlAddressesKey)
    {
      target.urlAddresses = source.urlAddresses
    }

    if source.isKeyAvailable(CNContactRelationsKey) && target.isKeyAvailable(CNContactRelationsKey)
    {
      target.contactRelations = source.contactRelations
    }

    if source.isKeyAvailable(CNContactSocialProfilesKey)
      && target.isKeyAvailable(CNContactSocialProfilesKey)
    {
      target.socialProfiles = source.socialProfiles
    }

    if source.isKeyAvailable(CNContactInstantMessageAddressesKey)
      && target.isKeyAvailable(CNContactInstantMessageAddressesKey)
    {
      target.instantMessageAddresses = source.instantMessageAddresses
    }

    if source.isKeyAvailable(CNContactDatesKey) && target.isKeyAvailable(CNContactDatesKey) {
      target.dates = source.dates
    }
  }

  // MARK: - Pure Mutation Helpers

  // Group phone-number edits by CNContact.identifier so multi-number contacts apply all
  // replacements to one CNMutableContact instead of overwriting earlier saves from stale snapshots.
  static func makeUpdatedContacts(
    from contacts: [Contact],
    defaultRegionCode: String? = nil
  ) -> [(name: String, mutableContact: CNMutableContact)] {
    let updates = contacts.map { contact in
      PhoneNumberUpdate(
        contact: contact,
        replacementPhoneNumber: contact.formatPhoneNumber()
      )
    }
    return makeUpdatedContacts(from: updates, defaultRegionCode: defaultRegionCode)
  }

  static func makeUpdatedContacts(
    from updates: [PhoneNumberUpdate],
    defaultRegionCode: String? = nil
  ) -> [(name: String, mutableContact: CNMutableContact)] {
    return makeUpdatedContactsWithCounts(
      from: updates,
      defaultRegionCode: defaultRegionCode
    ).map { entry in
      (name: entry.name, mutableContact: entry.mutableContact)
    }
  }

  private struct GroupedPhoneNumberUpdate {
    let deviceContact: CNContact
    let replacements: [(original: CNLabeledValue<CNPhoneNumber>, formatted: String)]
    let appliedUpdateCount: Int
  }

  /// Groups updates by contact identifier and counts matching phone replacements without eagerly
  /// cloning every `CNContact` into a `CNMutableContact`; `savePhoneNumberUpdates` constructs fresh
  /// mutable copies lazily per chunk (and per retry on failed-chunk fallback).
  private static func makeGroupedPhoneNumberUpdates(
    from updates: [PhoneNumberUpdate]
  ) -> [GroupedPhoneNumberUpdate] {
    var contactOrder: [String] = []
    var groupedUpdates: [String: [PhoneNumberUpdate]] = [:]

    for update in updates {
      let identifier = update.contact.deviceContact.identifier
      if groupedUpdates[identifier] == nil {
        contactOrder.append(identifier)
        groupedUpdates[identifier] = [update]
      } else {
        groupedUpdates[identifier]?.append(update)
      }
    }

    var results: [GroupedPhoneNumberUpdate] = []
    results.reserveCapacity(contactOrder.count)

    for identifier in contactOrder {
      guard let group = groupedUpdates[identifier], let first = group.first else {
        continue
      }

      let deviceContact = first.contact.deviceContact
      guard deviceContact.isKeyAvailable(CNContactPhoneNumbersKey) else {
        continue
      }

      let replacements = group.map { item in
        (
          original: item.contact.devicePhoneNumber,
          formatted: item.replacementPhoneNumber
        )
      }

      let appliedCount = countApplicablePhoneReplacements(
        in: deviceContact.phoneNumbers,
        replacing: replacements
      )
      guard appliedCount > 0 else {
        continue
      }

      results.append(
        GroupedPhoneNumberUpdate(
          deviceContact: deviceContact,
          replacements: replacements,
          appliedUpdateCount: appliedCount
        )
      )
    }

    return results
  }

  private static func countApplicablePhoneReplacements(
    in phoneNumbers: [CNLabeledValue<CNPhoneNumber>],
    replacing replacements: [(original: CNLabeledValue<CNPhoneNumber>, formatted: String)]
  ) -> Int {
    guard !replacements.isEmpty else {
      return 0
    }

    if replacements.count == 1 {
      if phoneNumberIndex(of: replacements[0].original, in: phoneNumbers) != nil {
        return 1
      } else {
        return 0
      }
    }

    var workingPhoneNumbers = phoneNumbers
    var appliedCount = 0
    for replacement in replacements {
      guard
        let index = phoneNumberIndex(
          of: replacement.original,
          in: workingPhoneNumbers
        )
      else {
        continue
      }

      workingPhoneNumbers[index] = replacement.original.settingValue(
        CNPhoneNumber(stringValue: replacement.formatted)
      )
      appliedCount += 1
    }

    return appliedCount
  }

  private static func makeUpdatedContactsWithCounts(
    from updates: [PhoneNumberUpdate],
    defaultRegionCode: String? = nil
  ) -> [(name: String, mutableContact: CNMutableContact, appliedUpdateCount: Int)] {
    var contactOrder: [String] = []
    var groupedUpdates: [String: [PhoneNumberUpdate]] = [:]

    for update in updates {
      let identifier = update.contact.deviceContact.identifier
      if groupedUpdates[identifier] == nil {
        contactOrder.append(identifier)
        groupedUpdates[identifier] = [update]
      } else {
        groupedUpdates[identifier]?.append(update)
      }
    }

    var updatedContacts:
      [(name: String, mutableContact: CNMutableContact, appliedUpdateCount: Int)] = []
    for identifier in contactOrder {
      guard let group = groupedUpdates[identifier], let first = group.first else {
        continue
      }

      let replacements = group.map { item in
        (
          original: item.contact.devicePhoneNumber,
          formatted: item.replacementPhoneNumber
        )
      }

      let (mutableContact, appliedCount) = makeUpdatedContactWithCount(
        from: first.contact.deviceContact,
        replacing: replacements,
        defaultRegionCode: defaultRegionCode
      )
      guard let mutableContact else {
        continue
      }

      updatedContacts.append(
        (
          name: first.contact.name,
          mutableContact: mutableContact,
          appliedUpdateCount: appliedCount
        )
      )
    }

    return updatedContacts
  }

  static func makeUpdatedContact(
    from deviceContact: CNContact,
    replacing originalPhoneNumber: CNLabeledValue<CNPhoneNumber>,
    with formattedNumber: String,
    defaultRegionCode: String? = nil
  ) -> CNMutableContact? {
    return makeUpdatedContact(
      from: deviceContact,
      replacing: [(original: originalPhoneNumber, formatted: formattedNumber)],
      defaultRegionCode: defaultRegionCode
    )
  }

  static func makeUpdatedContact(
    from deviceContact: CNContact,
    replacing replacements: [(original: CNLabeledValue<CNPhoneNumber>, formatted: String)],
    defaultRegionCode: String? = nil
  ) -> CNMutableContact? {
    return makeUpdatedContactWithCount(
      from: deviceContact,
      replacing: replacements,
      defaultRegionCode: defaultRegionCode
    ).mutableContact
  }

  private static func makeUpdatedContactWithCount(
    from deviceContact: CNContact,
    replacing replacements: [(original: CNLabeledValue<CNPhoneNumber>, formatted: String)],
    defaultRegionCode: String? = nil
  ) -> (mutableContact: CNMutableContact?, appliedCount: Int) {
    guard !replacements.isEmpty else {
      return (nil, 0)
    }

    guard let mutableContact = deviceContact.mutableCopy() as? CNMutableContact else {
      return (nil, 0)
    }

    guard mutableContact.isKeyAvailable(CNContactPhoneNumbersKey) else {
      return (nil, 0)
    }

    var appliedCount = 0
    var touchedIndices: Set<Int> = []
    for replacement in replacements {
      guard
        let index = phoneNumberIndex(
          of: replacement.original,
          in: mutableContact.phoneNumbers
        )
      else {
        continue
      }

      mutableContact.phoneNumbers[index] = replacement.original.settingValue(
        CNPhoneNumber(stringValue: replacement.formatted)
      )
      touchedIndices.insert(index)
      appliedCount += 1
    }

    if appliedCount > 0 && mutableContact.phoneNumbers.count >= 2 {
      mutableContact.phoneNumbers = collapseTouchedExplicitPlusDuplicates(
        in: mutableContact.phoneNumbers,
        touchedIndices: touchedIndices,
        defaultRegionCode: defaultRegionCode
      )
    }

    if appliedCount > 0 {
      return (mutableContact, appliedCount)
    } else {
      return (nil, 0)
    }
  }

  /// Collapses same-card duplicate phone entries when a newly formatted or country-coded number
  /// matches an already-present explicit-`+` number on the same `CNContact` (e.g., adding `+1` to
  /// `415-555-0199` when `+1 415-555-0199` already exists on the card), preserving the earlier
  /// entry's `CNLabeledValue` identifier and preferring specific non-empty labels.
  static func collapseTouchedExplicitPlusDuplicates(
    in phoneNumbers: [CNLabeledValue<CNPhoneNumber>],
    touchedIndices: Set<Int>,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> [CNLabeledValue<CNPhoneNumber>] {
    let safeRegion: String
    if let defaultRegionCode {
      safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    } else {
      safeRegion = CountryCatalog.normalizedDefaultRegionCode()
    }

    var canonicalByIndex: [Int: (key: String, formatted: String)] = [:]

    for (index, entry) in phoneNumbers.enumerated() {
      let raw = entry.value.stringValue
      let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
      guard
        CountryCodeResolver.hasExplicitPlusPrefix(sanitized),
        !CountryCodeResolver.hasUnsupportedPhoneCharacters(in: sanitized),
        let parsed = try? phoneNumberUtility.parse(
          CountryCodeResolver.normalizeExtensionForParsing(
            sanitized,
            phoneNumberUtility: phoneNumberUtility
          ),
          withRegion: safeRegion,
          ignoreType: true
        ),
        let formatted = CountryCodeResolver.validatedExplicitPlusInternationalFormat(
          parsed,
          forSanitized: sanitized,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        continue
      }

      let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
      let ext = parsed.numberExtension ?? split.extensionDigits ?? ""
      let e164 = phoneNumberUtility.format(parsed, toType: .e164)
      canonicalByIndex[index] = (key: "\(e164)#ext:\(ext)", formatted: formatted)
    }

    var touchedKeys: Set<String> = []
    for idx in touchedIndices {
      if let info = canonicalByIndex[idx] {
        touchedKeys.insert(info.key)
      }
    }

    guard !touchedKeys.isEmpty else {
      return phoneNumbers
    }

    var result: [CNLabeledValue<CNPhoneNumber>] = []
    var resultIndexByKey: [String: Int] = [:]

    for (index, entry) in phoneNumbers.enumerated() {
      guard let info = canonicalByIndex[index], touchedKeys.contains(info.key) else {
        result.append(entry)
        continue
      }

      if let existingResultIdx = resultIndexByKey[info.key] {
        let existing = result[existingResultIdx]
        let preferredLabel = preferredPhoneLabel(existing: existing.label, incoming: entry.label)
        let preferredValue: CNPhoneNumber
        if touchedIndices.contains(index) {
          preferredValue = CNPhoneNumber(stringValue: info.formatted)
        } else {
          preferredValue = existing.value
        }

        if preferredLabel != existing.label {
          result[existingResultIdx] = existing.settingLabel(preferredLabel, value: preferredValue)
        } else if preferredValue.stringValue != existing.value.stringValue {
          result[existingResultIdx] = existing.settingValue(preferredValue)
        }
      } else {
        resultIndexByKey[info.key] = result.count
        result.append(entry)
      }
    }

    return result
  }

  private static func preferredPhoneLabel(existing: String?, incoming: String?) -> String? {
    let cleanExisting = CountryCodeResolver.cleanEmailOrURLString(existing ?? "")
    let cleanIncoming = CountryCodeResolver.cleanEmailOrURLString(incoming ?? "")
    if cleanExisting.isEmpty && !cleanIncoming.isEmpty {
      return incoming
    }

    if cleanExisting == CNLabelOther && !cleanIncoming.isEmpty && cleanIncoming != CNLabelOther {
      return incoming
    }

    if cleanExisting.isEmpty && cleanIncoming.isEmpty {
      if let existing, !existing.isEmpty {
        return nil
      }
    }

    return existing
  }

  private static func phoneNumberIndex(
    of target: CNLabeledValue<CNPhoneNumber>,
    in phoneNumbers: [CNLabeledValue<CNPhoneNumber>]
  ) -> Int? {
    let identifierMatch = phoneNumbers.firstIndex { phoneNumber in
      return phoneNumber.identifier == target.identifier
    }

    if let identifierMatch {
      return identifierMatch
    }

    return phoneNumbers.firstIndex(of: target)
  }

  // MARK: - Constituent & Group Membership Helpers

  /// Fetches a contact by identifier preferring its exact non-unified constituent record first so
  /// single-container operations never widen into cross-account unified overwrites, falling back to
  /// `unifiedContacts` only when `identifier` is a multi-record synthetic unified identifier.
  fileprivate static func fetchStoredContact(
    withIdentifier identifier: String,
    keysToFetch: [any CNKeyDescriptor],
    in store: CNContactStore
  ) -> CNContact? {
    let predicate = CNContact.predicateForContacts(withIdentifiers: [identifier])
    let nonUnifiedRequest = CNContactFetchRequest(keysToFetch: keysToFetch)
    nonUnifiedRequest.unifyResults = false
    nonUnifiedRequest.predicate = predicate

    var matchedConstituent: CNContact?
    try? store.enumerateContacts(with: nonUnifiedRequest) { contact, stop in
      matchedConstituent = contact
      stop.pointee = true
    }

    if let matchedConstituent {
      return matchedConstituent
    }

    return try? store.unifiedContacts(matching: predicate, keysToFetch: keysToFetch).first
  }

  struct StoredContactBatchResult {
    let contactsByID: [String: CNContact]
    /// Identifiers resolved via unified fallback or whose returned contact identifier differed from
    /// the requested key. When `nil`, callers must conservatively treat every entry as potentially
    /// unified (for example, test backends implementing only `fetchStoredContacts`).
    let potentiallyUnifiedIDs: Set<String>?
  }

  /// Fetches contacts by identifier in bounded chunks, preferring exact non-unified constituent
  /// records first and falling back to `unifiedContacts` only for unmatched identifiers, returning
  /// which identifiers required the unified fallback.
  static func fetchStoredContactsWithProvenance(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor],
    chunkSize: Int = saveBatchChunkSize,
    fetchNonUnified: ([String], [any CNKeyDescriptor]) -> [CNContact],
    fetchUnified: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> StoredContactBatchResult {
    var uniqueIDs: [String] = []
    var seenIDs: Set<String> = []
    for identifier in identifiers where !identifier.isEmpty {
      if seenIDs.insert(identifier).inserted {
        uniqueIDs.append(identifier)
      }
    }

    guard !uniqueIDs.isEmpty else {
      return StoredContactBatchResult(contactsByID: [:], potentiallyUnifiedIDs: [])
    }

    let safeChunkSize = max(1, chunkSize)
    var results: [String: CNContact] = [:]
    var potentiallyUnifiedIDs: Set<String> = []
    var startIndex = 0

    while startIndex < uniqueIDs.count {
      let endIndex = min(uniqueIDs.count, startIndex + safeChunkSize)
      let chunkIDs = Array(uniqueIDs[startIndex..<endIndex])

      autoreleasepool {
        var matchedIDs: Set<String> = []
        let constituentContacts = fetchNonUnified(chunkIDs, keysToFetch)
        for contact in constituentContacts {
          matchedIDs.insert(contact.identifier)
          results[contact.identifier] = contact
        }

        let remainingIDs = chunkIDs.filter { identifier in
          if matchedIDs.contains(identifier) {
            return false
          } else {
            return true
          }
        }

        if !remainingIDs.isEmpty {
          let remainingIDSet = Set(remainingIDs)
          let unifiedContacts = fetchUnified(remainingIDs, keysToFetch)
          for contact in unifiedContacts {
            if results[contact.identifier] == nil && remainingIDSet.contains(contact.identifier) {
              results[contact.identifier] = contact
              potentiallyUnifiedIDs.insert(contact.identifier)
            }
          }

          if remainingIDs.count == 1 && unifiedContacts.count == 1 {
            results[remainingIDs[0]] = unifiedContacts[0]
            potentiallyUnifiedIDs.insert(remainingIDs[0])
          } else {
            for missingID in remainingIDs where results[missingID] == nil {
              if let unifiedMatch = unifiedContacts.first(where: { contact in
                return contact.isUnifiedWithContact(withIdentifier: missingID)
              }) {
                results[missingID] = unifiedMatch
                potentiallyUnifiedIDs.insert(missingID)
              }
            }
          }
        }
      }

      startIndex = endIndex
    }

    return StoredContactBatchResult(
      contactsByID: results,
      potentiallyUnifiedIDs: potentiallyUnifiedIDs
    )
  }

  /// Fetches contacts by identifier in bounded chunks, preferring exact non-unified constituent
  /// records first and falling back to `unifiedContacts` only for unmatched identifiers.
  static func fetchStoredContacts(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor],
    chunkSize: Int = saveBatchChunkSize,
    fetchNonUnified: ([String], [any CNKeyDescriptor]) -> [CNContact],
    fetchUnified: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> [String: CNContact] {
    return fetchStoredContactsWithProvenance(
      withIdentifiers: identifiers,
      keysToFetch: keysToFetch,
      chunkSize: chunkSize,
      fetchNonUnified: fetchNonUnified,
      fetchUnified: fetchUnified
    ).contactsByID
  }

  fileprivate static func fetchStoredContactsWithProvenance(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor],
    chunkSize: Int = saveBatchChunkSize,
    in store: CNContactStore
  ) -> StoredContactBatchResult {
    return fetchStoredContactsWithProvenance(
      withIdentifiers: identifiers,
      keysToFetch: keysToFetch,
      chunkSize: chunkSize,
      fetchNonUnified: { chunkIDs, keys in
        let predicate = CNContact.predicateForContacts(withIdentifiers: chunkIDs)
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = false
        request.predicate = predicate
        var fetched: [CNContact] = []
        try? store.enumerateContacts(with: request) { contact, _ in
          fetched.append(contact)
        }

        return fetched
      },
      fetchUnified: { remainingIDs, keys in
        let predicate = CNContact.predicateForContacts(withIdentifiers: remainingIDs)
        return (try? store.unifiedContacts(matching: predicate, keysToFetch: keys)) ?? []
      }
    )
  }

  fileprivate static func fetchStoredContacts(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor],
    chunkSize: Int = saveBatchChunkSize,
    in store: CNContactStore
  ) -> [String: CNContact] {
    return fetchStoredContactsWithProvenance(
      withIdentifiers: identifiers,
      keysToFetch: keysToFetch,
      chunkSize: chunkSize,
      in: store
    ).contactsByID
  }

  /// Resolves unified identifiers for newly added constituent identifiers in bounded chunks.
  static func resolveUnifiedIdentifiers(
    forNewIdentifiers identifiers: [String],
    chunkSize: Int = saveBatchChunkSize,
    fetchUnified: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> [String: String] {
    var uniqueIDs: [String] = []
    var seenIDs: Set<String> = []
    for identifier in identifiers where !identifier.isEmpty {
      if seenIDs.insert(identifier).inserted {
        uniqueIDs.append(identifier)
      }
    }

    guard !uniqueIDs.isEmpty else {
      return [:]
    }

    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
    let safeChunkSize = max(1, chunkSize)
    var resolved: [String: String] = [:]
    var startIndex = 0

    while startIndex < uniqueIDs.count {
      let endIndex = min(uniqueIDs.count, startIndex + safeChunkSize)
      let chunkIDs = Array(uniqueIDs[startIndex..<endIndex])

      autoreleasepool {
        let unifiedContacts = fetchUnified(chunkIDs, idOnlyKeys)
        var unifiedIDsPresent: Set<String> = []
        for contact in unifiedContacts {
          unifiedIDsPresent.insert(contact.identifier)
        }

        if chunkIDs.count == 1 && unifiedContacts.count == 1 {
          resolved[chunkIDs[0]] = unifiedContacts[0].identifier
          return
        }

        for candidateID in chunkIDs {
          if unifiedIDsPresent.contains(candidateID) {
            resolved[candidateID] = candidateID
          } else if let match = unifiedContacts.first(where: { contact in
            return contact.isUnifiedWithContact(withIdentifier: candidateID)
          }) {
            resolved[candidateID] = match.identifier
          } else {
            resolved[candidateID] = candidateID
          }
        }
      }

      startIndex = endIndex
    }

    return resolved
  }

  static func resolveConstituentsByUnifiedID(
    forUnifiedContacts unifiedContacts: [CNContact],
    keysToFetch: [any CNKeyDescriptor],
    isUnifiedMatch: (CNContact, String) -> Bool = { unified, candidateID in
      if candidateID == unified.identifier {
        return true
      }

      return unified.isUnifiedWithContact(withIdentifier: candidateID)
    },
    enumerateAllConstituentIDs: () -> [String],
    fetchConstituentsMatchingIDs: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> [String: [CNContact]] {
    guard !unifiedContacts.isEmpty else {
      return [:]
    }

    let allConstituentIDs = enumerateAllConstituentIDs()
    var unifiedByID: [String: CNContact] = [:]
    unifiedByID.reserveCapacity(unifiedContacts.count)
    for unified in unifiedContacts {
      if unifiedByID[unified.identifier] == nil {
        unifiedByID[unified.identifier] = unified
      }
    }

    var constituentIDsByUnifiedID: [String: [String]] = [:]
    var uniqueMatchedIDs: [String] = []
    var seenMatchedIDs: Set<String> = []

    for candidateID in allConstituentIDs {
      let matchedUnified: CNContact?
      if let exactUnified = unifiedByID[candidateID] {
        matchedUnified = exactUnified
      } else {
        matchedUnified = unifiedContacts.first(where: { unified in
          return isUnifiedMatch(unified, candidateID)
        })
      }

      if let unified = matchedUnified {
        if !seenMatchedIDs.contains(candidateID) {
          seenMatchedIDs.insert(candidateID)
          constituentIDsByUnifiedID[unified.identifier, default: []].append(candidateID)
          uniqueMatchedIDs.append(candidateID)
        }
      }
    }

    guard !uniqueMatchedIDs.isEmpty else {
      return [:]
    }

    let fetchedConstituents = fetchConstituentsMatchingIDs(uniqueMatchedIDs, keysToFetch)
    var fetchedByID: [String: CNContact] = [:]
    for fetched in fetchedConstituents {
      fetchedByID[fetched.identifier] = fetched
    }

    var result: [String: [CNContact]] = [:]
    for (unifiedID, matchedIDs) in constituentIDsByUnifiedID {
      var ordered: [CNContact] = []
      for matchedID in matchedIDs {
        if let contact = fetchedByID[matchedID] {
          ordered.append(contact)
        }
      }

      if !ordered.isEmpty {
        result[unifiedID] = ordered
      }
    }

    return result
  }

  static func fetchConstituentsInChunks(
    matchingIDs: [String],
    keysToFetch: [any CNKeyDescriptor],
    chunkSize: Int = saveBatchChunkSize,
    fetchChunk: ([String], [any CNKeyDescriptor]) -> [CNContact]
  ) -> [CNContact] {
    guard !matchingIDs.isEmpty else {
      return []
    }

    let safeChunkSize = max(1, chunkSize)
    var fetchedConstituents: [CNContact] = []
    fetchedConstituents.reserveCapacity(matchingIDs.count)
    var startIndex = 0
    while startIndex < matchingIDs.count {
      let endIndex = min(matchingIDs.count, startIndex + safeChunkSize)
      let chunkIDs = Array(matchingIDs[startIndex..<endIndex])
      autoreleasepool {
        fetchedConstituents.append(contentsOf: fetchChunk(chunkIDs, keysToFetch))
      }

      startIndex = endIndex
    }

    return fetchedConstituents
  }

  private static func fetchConstituentsByUnifiedID(
    forUnifiedContacts unifiedContacts: [CNContact],
    keysToFetch: [any CNKeyDescriptor],
    chunkSize: Int = saveBatchChunkSize,
    cachedConstituentIDs: [String]? = nil,
    in store: CNContactStore
  ) -> [String: [CNContact]] {
    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
    return resolveConstituentsByUnifiedID(
      forUnifiedContacts: unifiedContacts,
      keysToFetch: keysToFetch,
      enumerateAllConstituentIDs: {
        if let cachedConstituentIDs {
          return cachedConstituentIDs
        }

        let idRequest = CNContactFetchRequest(keysToFetch: idOnlyKeys)
        idRequest.unifyResults = false
        var identifiers: [String] = []
        try? store.enumerateContacts(with: idRequest) { candidate, _ in
          autoreleasepool {
            identifiers.append(candidate.identifier)
          }
        }

        return identifiers
      },
      fetchConstituentsMatchingIDs: { matchedIDs, keys in
        return fetchConstituentsInChunks(
          matchingIDs: matchedIDs,
          keysToFetch: keys,
          chunkSize: chunkSize,
          fetchChunk: { chunkIDs, chunkKeys in
            let targetedRequest = CNContactFetchRequest(keysToFetch: chunkKeys)
            targetedRequest.unifyResults = false
            targetedRequest.predicate = CNContact.predicateForContacts(withIdentifiers: chunkIDs)
            var fetched: [CNContact] = []
            try? store.enumerateContacts(with: targetedRequest) { contact, _ in
              autoreleasepool {
                fetched.append(contact)
              }
            }

            return fetched
          }
        )
      }
    )
  }

  private static func loadGroupsByContactIdentifier(
    from store: CNContactStore,
    isCancelled: @escaping () -> Bool = {
      return false
    }
  ) -> [String: [CNGroup]] {
    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]
    return loadGroupsByContactIdentifier(
      isCancelled: isCancelled,
      fetchAllGroups: {
        return try? store.groups(matching: nil)
      },
      fetchUnifiedMemberIDs: { group in
        let predicate = CNContact.predicateForContactsInGroup(withIdentifier: group.identifier)
        guard
          let unifiedMembers = try? store.unifiedContacts(
            matching: predicate,
            keysToFetch: idOnlyKeys
          )
        else {
          return nil
        }

        return unifiedMembers.map(\.identifier)
      },
      enumerateConstituentMemberIDs: { group, visit in
        let predicate = CNContact.predicateForContactsInGroup(withIdentifier: group.identifier)
        let constituentRequest = CNContactFetchRequest(keysToFetch: idOnlyKeys)
        constituentRequest.unifyResults = false
        constituentRequest.predicate = predicate
        try? store.enumerateContacts(with: constituentRequest) { member, stop in
          if isCancelled() {
            stop.pointee = true
            return
          }

          autoreleasepool {
            if !visit(member.identifier) {
              stop.pointee = true
            }
          }
        }
      }
    )
  }

  static func loadGroupsByContactIdentifier(
    isCancelled: @escaping () -> Bool = {
      return false
    },
    fetchAllGroups: () -> [CNGroup]?,
    fetchUnifiedMemberIDs: (CNGroup) -> [String]?,
    enumerateConstituentMemberIDs: (CNGroup, (String) -> Bool) -> Void
  ) -> [String: [CNGroup]] {
    if isCancelled() {
      return [:]
    }

    guard let allGroups = fetchAllGroups(), !allGroups.isEmpty else {
      return [:]
    }

    var mapping: [String: [CNGroup]] = [:]
    var seenGroupIDsByContactID: [String: Set<String>] = [:]

    func recordGroup(_ group: CNGroup, for contactID: String) {
      if seenGroupIDsByContactID[contactID, default: []].insert(group.identifier).inserted {
        mapping[contactID, default: []].append(group)
      }
    }

    for group in allGroups {
      if isCancelled() {
        return [:]
      }

      autoreleasepool {
        if let unifiedMemberIDs = fetchUnifiedMemberIDs(group) {
          for memberID in unifiedMemberIDs {
            if isCancelled() {
              return
            }

            recordGroup(group, for: memberID)
          }
        }
      }

      if isCancelled() {
        return [:]
      }

      enumerateConstituentMemberIDs(group) { memberID in
        if isCancelled() {
          return false
        }

        recordGroup(group, for: memberID)
        return true
      }

      if isCancelled() {
        return [:]
      }
    }

    return mapping
  }

  /// Per-call cache of non-unified constituent identifiers per container and group-to-container
  /// mappings, scoped strictly to a single `mergeDuplicateGroups` or `applyUndoOperation` call so
  /// fallback group updates do not re-enumerate the same container or re-query group containers
  /// repeatedly.
  final class ContainerConstituentCache {
    private struct CachedContainer {
      let orderedIDs: [String]
      let idSet: Set<String>
    }

    private var constituentsByContainerID: [String: CachedContainer] = [:]
    private var containerIDByGroupID: [String: String?] = [:]

    func containerID(
      forGroupIdentifier groupID: String,
      fetch: (String) throws -> String?
    ) -> String? {
      if let cached = containerIDByGroupID[groupID] {
        return cached
      }

      do {
        let fetched = try fetch(groupID)
        containerIDByGroupID[groupID] = fetched
        return fetched
      } catch {
        return nil
      }
    }

    func findMatchingConstituent(
      inContainer containerID: String,
      directIdentifier: String? = nil,
      matching isMatch: (String) -> Bool,
      enumerateContainer: (String, (CNContact) -> Void) throws -> Void,
      fetchConstituent: (String) -> CNContact?
    ) -> CNContact? {
      if let cached = constituentsByContainerID[containerID] {
        var skippedDirectID: String?
        if let directIdentifier, cached.idSet.contains(directIdentifier) {
          if let fetched = fetchConstituent(directIdentifier) {
            return fetched
          }

          skippedDirectID = directIdentifier
        }

        for candidateID in cached.orderedIDs {
          if candidateID == skippedDirectID {
            continue
          }

          if isMatch(candidateID) {
            if let fetched = fetchConstituent(candidateID) {
              return fetched
            }
          }
        }

        return nil
      }

      var collectedIDs: [String] = []
      var collectedIDSet: Set<String> = []
      var matchedContact: CNContact?
      do {
        try withoutActuallyEscaping(isMatch) { matchPredicate in
          try enumerateContainer(containerID) { candidate in
            let candidateID = candidate.identifier
            collectedIDs.append(candidateID)
            collectedIDSet.insert(candidateID)
            if matchedContact == nil && matchPredicate(candidateID) {
              matchedContact = candidate
            }
          }
        }

        constituentsByContainerID[containerID] = CachedContainer(
          orderedIDs: collectedIDs,
          idSet: collectedIDSet
        )
      } catch {
        return matchedContact
      }

      return matchedContact
    }

    func invalidate(containerIdentifier: String?) {
      guard let containerIdentifier else {
        constituentsByContainerID.removeAll()
        return
      }

      constituentsByContainerID.removeValue(forKey: containerIdentifier)
    }

    func invalidate(
      forAdditions additions: [(mutable: CNMutableContact, containerIdentifier: String?)]
    ) {
      for addition in additions {
        guard let containerID = addition.containerIdentifier else {
          constituentsByContainerID.removeAll()
          return
        }

        constituentsByContainerID.removeValue(forKey: containerID)
      }
    }
  }

  private static func findMatchingConstituent(
    inContainer containerID: String,
    keysToFetch: [any CNKeyDescriptor],
    constituentCache: ContainerConstituentCache,
    directIdentifier: String? = nil,
    in store: CNContactStore,
    matching isMatch: (String) -> Bool
  ) -> CNContact? {
    return constituentCache.findMatchingConstituent(
      inContainer: containerID,
      directIdentifier: directIdentifier,
      matching: isMatch,
      enumerateContainer: { targetContainerID, visit in
        let request = CNContactFetchRequest(keysToFetch: keysToFetch)
        request.unifyResults = false
        request.predicate = CNContact.predicateForContactsInContainer(
          withIdentifier: targetContainerID
        )
        try store.enumerateContacts(with: request) { candidate, _ in
          autoreleasepool {
            visit(candidate)
          }
        }
      },
      fetchConstituent: { matchedID in
        let targetedRequest = CNContactFetchRequest(keysToFetch: keysToFetch)
        targetedRequest.unifyResults = false
        targetedRequest.predicate = CNContact.predicateForContacts(withIdentifiers: [matchedID])
        var matched: CNContact?
        try? store.enumerateContacts(with: targetedRequest) { candidate, stop in
          autoreleasepool {
            if candidate.identifier == matchedID {
              matched = candidate
              stop.pointee = true
            }
          }
        }

        return matched
      }
    )
  }

  fileprivate static func freshMutableContact(
    for contact: CNContact,
    cache: inout [ObjectIdentifier: CNMutableContact]
  ) throws -> CNMutableContact {
    let key = ObjectIdentifier(contact)
    if let existing = cache[key] {
      return existing
    }

    guard let freshCopy = contact.mutableCopy() as? CNMutableContact else {
      throw SaveBatchError.mutableCopyFailed
    }

    cache[key] = freshCopy
    return freshCopy
  }

  private final class PreservedGroupContext {
    let operation: DuplicateMergeOperation
    let survivorToAdd: CNMutableContact
    let secondaryReference: CNContact?
    var didLoadUnifiedSurvivor = false
    var unifiedSurvivor: CNContact?
    var cachedConstituentByContainerID: [String: CNContact?] = [:]

    init(operation: DuplicateMergeOperation, survivorToAdd: CNMutableContact) {
      self.operation = operation
      self.survivorToAdd = survivorToAdd
      if survivorToAdd === operation.survivorMutableContact {
        self.secondaryReference = nil
      } else {
        self.secondaryReference = operation.survivorMutableContact
      }
    }
  }

  private static func preserveGroupMembershipsBatch(
    for pairs: [(operation: DuplicateMergeOperation, survivorToSave: CNMutableContact)],
    groupsByContactID: [String: [CNGroup]],
    constituentCache: ContainerConstituentCache = ContainerConstituentCache(),
    in store: CNContactStore
  ) {
    guard !pairs.isEmpty else {
      return
    }

    var updates: [(context: PreservedGroupContext, group: CNGroup)] = []
    for pair in pairs {
      let existingSurvivorGroupIDs = Set(
        (groupsByContactID[pair.operation.survivorIdentifier] ?? []).map(\.identifier)
      )
      var candidateGroups: [CNGroup] = []
      var seenGroupIDs = existingSurvivorGroupIDs

      for absorbedID in pair.operation.absorbedIdentifiers {
        for group in groupsByContactID[absorbedID] ?? [] {
          if !seenGroupIDs.contains(group.identifier) {
            seenGroupIDs.insert(group.identifier)
            candidateGroups.append(group)
          }
        }
      }

      guard !candidateGroups.isEmpty else {
        continue
      }

      let context = PreservedGroupContext(
        operation: pair.operation,
        survivorToAdd: pair.survivorToSave
      )
      for group in candidateGroups {
        updates.append((context: context, group: group))
      }
    }

    guard !updates.isEmpty else {
      return
    }

    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]

    executeBatchedGroupMemberUpdates(
      updates,
      executeBatch: { chunk in
        var freshCopies: [ObjectIdentifier: CNMutableContact] = [:]
        freshCopies.reserveCapacity(chunk.count)
        let groupSave = CNSaveRequest()
        for entry in chunk {
          let freshCopy = try freshMutableContact(
            for: entry.context.survivorToAdd,
            cache: &freshCopies
          )
          groupSave.addMember(freshCopy, to: entry.group)
        }

        try store.execute(groupSave)
      },
      onItemFailure: { error, entry in
        let context = entry.context
        let group = entry.group
        // If survivorToAdd is a unified contact across multiple accounts, find its constituent
        // record residing inside the target CNGroup's container so CNGroup containment succeeds.
        guard
          let groupContainerID = constituentCache.containerID(
            forGroupIdentifier: group.identifier,
            fetch: { groupID in
              let containerPred = CNContainer.predicateForContainerOfGroup(withIdentifier: groupID)
              return try store.containers(matching: containerPred).first?.identifier
            }
          )
        else {
          let nsError = error as NSError
          print("Error preserving group membership (\(nsError.domain) code \(nsError.code))")
          return
        }

        let matchingConstituent: CNContact?
        if let cachedConstituent = context.cachedConstituentByContainerID[groupContainerID] {
          matchingConstituent = cachedConstituent
        } else {
          let fetchUnifiedSurvivor = { () -> CNContact? in
            let queryIDs: [String]
            if context.survivorToAdd.identifier == context.operation.survivorIdentifier {
              queryIDs = [context.operation.survivorIdentifier]
            } else {
              queryIDs = [context.operation.survivorIdentifier, context.survivorToAdd.identifier]
            }

            let predicate = CNContact.predicateForContacts(withIdentifiers: queryIDs)
            return try? store.unifiedContacts(matching: predicate, keysToFetch: idOnlyKeys).first
          }
          let resolvedConstituent = findMatchingConstituent(
            inContainer: groupContainerID,
            keysToFetch: idOnlyKeys,
            constituentCache: constituentCache,
            directIdentifier: context.operation.survivorIdentifier,
            in: store
          ) { candidateID in
            return matchesConstituentIdentifier(
              candidateID,
              survivorIdentifier: context.operation.survivorIdentifier,
              primaryContact: context.survivorToAdd,
              secondaryContact: context.secondaryReference,
              didLoadUnifiedFallback: &context.didLoadUnifiedSurvivor,
              unifiedFallbackContact: &context.unifiedSurvivor,
              fetchUnifiedFallback: fetchUnifiedSurvivor
            )
          }
          context.cachedConstituentByContainerID[groupContainerID] = resolvedConstituent
          matchingConstituent = resolvedConstituent
        }

        guard let matchingConstituent else {
          let nsError = error as NSError
          print("Error preserving group membership (\(nsError.domain) code \(nsError.code))")
          return
        }

        let constituentToAdd: CNContact
        if let freshConstituent = matchingConstituent.mutableCopy() as? CNMutableContact {
          constituentToAdd = freshConstituent
        } else {
          constituentToAdd = matchingConstituent
        }

        let constituentSave = CNSaveRequest()
        constituentSave.addMember(constituentToAdd, to: group)
        do {
          try store.execute(constituentSave)
        } catch {
          let nsError = error as NSError
          print("Error preserving group membership (\(nsError.domain) code \(nsError.code))")
        }
      }
    )
  }

  private static func preserveGroupMemberships(
    for operation: DuplicateMergeOperation,
    survivorToAdd: CNMutableContact,
    groupsByContactID: [String: [CNGroup]],
    constituentCache: ContainerConstituentCache = ContainerConstituentCache(),
    in store: CNContactStore
  ) {
    preserveGroupMembershipsBatch(
      for: [(operation: operation, survivorToSave: survivorToAdd)],
      groupsByContactID: groupsByContactID,
      constituentCache: constituentCache,
      in: store
    )
  }

  static func donatedGroupIdentifiersToRemove(for merge: MergeGroupUndoSnapshot) -> [String] {
    var ordered: [String] = []
    var seen: Set<String> = []
    for absorbed in merge.absorbedSnapshots {
      for groupID in absorbed.groupIdentifiers {
        if !merge.originalSurvivorGroupIdentifiers.contains(groupID) && !seen.contains(groupID) {
          seen.insert(groupID)
          ordered.append(groupID)
        }
      }
    }

    return ordered
  }

  @discardableResult
  static func removeMemberFromGroupWithFallback(
    directRemove: () -> Bool,
    findContainerID: () -> String?,
    removeMatchingConstituent: (String) -> Void
  ) -> Bool {
    if directRemove() {
      return false
    }

    guard let groupContainerID = findContainerID() else {
      return true
    }

    removeMatchingConstituent(groupContainerID)
    return true
  }

  static func resolveGroupsByID(
    preloaded: [String: CNGroup]?,
    loadAll: () -> [CNGroup]
  ) -> [String: CNGroup] {
    if let preloaded {
      return preloaded
    }

    var mappedGroups: [String: CNGroup] = [:]
    for group in loadAll() {
      mappedGroups[group.identifier] = group
    }

    return mappedGroups
  }

  static func matchesConstituentIdentifier(
    _ candidateID: String,
    survivorIdentifier: String,
    primaryContact: CNContact,
    secondaryContact: CNContact? = nil,
    didLoadUnifiedFallback: inout Bool,
    unifiedFallbackContact: inout CNContact?,
    fetchUnifiedFallback: () -> CNContact?
  ) -> Bool {
    if candidateID == survivorIdentifier {
      return true
    }

    if primaryContact.isUnifiedWithContact(withIdentifier: candidateID) {
      return true
    }

    if let secondaryContact, secondaryContact.isUnifiedWithContact(withIdentifier: candidateID) {
      return true
    }

    if !didLoadUnifiedFallback {
      didLoadUnifiedFallback = true
      unifiedFallbackContact = fetchUnifiedFallback()
    }

    guard let unifiedFallbackContact else {
      return false
    }

    if unifiedFallbackContact.identifier == candidateID {
      return true
    }

    return unifiedFallbackContact.isUnifiedWithContact(withIdentifier: candidateID)
  }

  private final class RemovedDonatedGroupContext {
    let liveSurvivor: CNContact
    let survivorIdentifier: String
    var didLoadUnifiedSurvivor = false
    var unifiedSurvivor: CNContact?
    var cachedConstituentByContainerID: [String: CNContact?] = [:]

    init(liveSurvivor: CNContact, survivorIdentifier: String) {
      self.liveSurvivor = liveSurvivor
      self.survivorIdentifier = survivorIdentifier
    }
  }

  fileprivate static func removeDonatedGroupMembershipsBatch(
    _ entries: [
      (groupIdentifiers: [String], fromSurvivor: CNContact, survivorIdentifier: String)
    ],
    groupsByID preloadedGroupsByID: [String: CNGroup]? = nil,
    constituentCache: ContainerConstituentCache? = nil,
    in store: CNContactStore
  ) {
    guard !entries.isEmpty else {
      return
    }

    let groupsByID = resolveGroupsByID(preloaded: preloadedGroupsByID) {
      return (try? store.groups(matching: nil)) ?? []
    }

    var updates: [(context: RemovedDonatedGroupContext, group: CNGroup)] = []
    for entry in entries {
      var targetGroups: [CNGroup] = []
      var seenGroupIDs: Set<String> = []
      for groupID in entry.groupIdentifiers {
        guard seenGroupIDs.insert(groupID).inserted else {
          continue
        }

        if let group = groupsByID[groupID] {
          targetGroups.append(group)
        }
      }

      guard !targetGroups.isEmpty else {
        continue
      }

      let context = RemovedDonatedGroupContext(
        liveSurvivor: entry.fromSurvivor,
        survivorIdentifier: entry.survivorIdentifier
      )
      for group in targetGroups {
        updates.append((context: context, group: group))
      }
    }

    guard !updates.isEmpty else {
      return
    }

    let activeConstituentCache = constituentCache ?? ContainerConstituentCache()
    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]

    // Attempt batched direct removal first and fall back per-item (then container scan) only when
    // direct removal fails (matching preserveGroupMembershipsBatch's safety pattern for unified cards).
    executeBatchedGroupMemberUpdates(
      updates,
      executeBatch: { chunk in
        var freshCopies: [ObjectIdentifier: CNMutableContact] = [:]
        freshCopies.reserveCapacity(chunk.count)
        let groupRemove = CNSaveRequest()
        for entry in chunk {
          let freshSurvivor = try freshMutableContact(
            for: entry.context.liveSurvivor,
            cache: &freshCopies
          )
          groupRemove.removeMember(freshSurvivor, from: entry.group)
        }

        try store.execute(groupRemove)
      },
      onItemFailure: { error, entry in
        let context = entry.context
        let group = entry.group
        guard
          let groupContainerID = activeConstituentCache.containerID(
            forGroupIdentifier: group.identifier,
            fetch: { targetGroupID in
              let containerPred = CNContainer.predicateForContainerOfGroup(
                withIdentifier: targetGroupID
              )
              return try store.containers(matching: containerPred).first?.identifier
            }
          )
        else {
          let nsError = error as NSError
          print("Error removing group membership (\(nsError.domain) code \(nsError.code))")
          return
        }

        let matchingConstituent: CNContact?
        if let cachedConstituent = context.cachedConstituentByContainerID[groupContainerID] {
          matchingConstituent = cachedConstituent
        } else {
          let fetchUnifiedSurvivor = { () -> CNContact? in
            let queryIDs: [String]
            if context.liveSurvivor.identifier == context.survivorIdentifier {
              queryIDs = [context.survivorIdentifier]
            } else {
              queryIDs = [context.survivorIdentifier, context.liveSurvivor.identifier]
            }

            let predicate = CNContact.predicateForContacts(withIdentifiers: queryIDs)
            return try? store.unifiedContacts(matching: predicate, keysToFetch: idOnlyKeys).first
          }
          let resolvedConstituent = findMatchingConstituent(
            inContainer: groupContainerID,
            keysToFetch: idOnlyKeys,
            constituentCache: activeConstituentCache,
            directIdentifier: context.survivorIdentifier,
            in: store
          ) { candidateID in
            return matchesConstituentIdentifier(
              candidateID,
              survivorIdentifier: context.survivorIdentifier,
              primaryContact: context.liveSurvivor,
              didLoadUnifiedFallback: &context.didLoadUnifiedSurvivor,
              unifiedFallbackContact: &context.unifiedSurvivor,
              fetchUnifiedFallback: fetchUnifiedSurvivor
            )
          }
          context.cachedConstituentByContainerID[groupContainerID] = resolvedConstituent
          matchingConstituent = resolvedConstituent
        }

        guard let matchingConstituent else {
          let nsError = error as NSError
          print("Error removing group membership (\(nsError.domain) code \(nsError.code))")
          return
        }

        let constituentToRemove: CNContact
        if let freshConstituent = matchingConstituent.mutableCopy() as? CNMutableContact {
          constituentToRemove = freshConstituent
        } else {
          constituentToRemove = matchingConstituent
        }

        let constituentRemove = CNSaveRequest()
        constituentRemove.removeMember(constituentToRemove, from: group)
        do {
          try store.execute(constituentRemove)
        } catch {
          let nsError = error as NSError
          print("Error removing group membership (\(nsError.domain) code \(nsError.code))")
        }
      }
    )
  }

  fileprivate static func removeDonatedGroupMemberships(
    groupIdentifiers: [String],
    fromSurvivor liveSurvivor: CNContact,
    survivorIdentifier: String,
    groupsByID preloadedGroupsByID: [String: CNGroup]? = nil,
    constituentCache: ContainerConstituentCache? = nil,
    in store: CNContactStore
  ) {
    removeDonatedGroupMembershipsBatch(
      [
        (
          groupIdentifiers: groupIdentifiers,
          fromSurvivor: liveSurvivor,
          survivorIdentifier: survivorIdentifier
        )
      ],
      groupsByID: preloadedGroupsByID,
      constituentCache: constituentCache,
      in: store
    )
  }

  /// Batches `(contact, group)` membership updates (additions or removals) into chunked
  /// `CNSaveRequest`s (up to `maxChunkSize`) with per-item fallback when a batched execution
  /// throws, logging only error domain and code (zero PII).
  static func executeBatchedGroupMemberUpdates<Group>(
    _ groups: [Group],
    maxChunkSize: Int = saveBatchChunkSize,
    executeBatch: ([Group]) throws -> Void,
    onItemFailure: (Error, Group) -> Void = { error, _ in
      let nsError = error as NSError
      print("Error updating group membership (\(nsError.domain) code \(nsError.code))")
    }
  ) {
    guard !groups.isEmpty else {
      return
    }

    let safeChunkSize = max(1, maxChunkSize)
    var startIndex = 0
    while startIndex < groups.count {
      let endIndex = min(groups.count, startIndex + safeChunkSize)
      let chunk = Array(groups[startIndex..<endIndex])
      if chunk.count == 1 {
        let single = chunk[0]
        do {
          try executeBatch([single])
        } catch {
          onItemFailure(error, single)
        }
      } else {
        do {
          try executeBatch(chunk)
        } catch {
          for item in chunk {
            do {
              try executeBatch([item])
            } catch {
              onItemFailure(error, item)
            }
          }
        }
      }

      startIndex = endIndex
    }
  }

  /// Batches `(contact, group)` membership additions into chunked `CNSaveRequest`s (up to
  /// `maxChunkSize`) with per-item fallback when a batched execution throws, logging only error
  /// domain and code (zero PII).
  static func executeBatchedGroupMemberAdditions<Group>(
    _ groups: [Group],
    maxChunkSize: Int = saveBatchChunkSize,
    executeBatch: ([Group]) throws -> Void,
    onItemFailure: (Error, Group) -> Void = { error, _ in
      let nsError = error as NSError
      print("Error restoring group membership (\(nsError.domain) code \(nsError.code))")
    }
  ) {
    executeBatchedGroupMemberUpdates(
      groups,
      maxChunkSize: maxChunkSize,
      executeBatch: executeBatch,
      onItemFailure: onItemFailure
    )
  }
}

protocol UndoStoreBackend {
  var supportsBatchedOperations: Bool { get }
  func fetchStoredContact(
    withIdentifier identifier: String,
    keysToFetch: [any CNKeyDescriptor]
  ) -> CNContact?
  func fetchStoredContacts(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor]
  ) -> [String: CNContact]
  func fetchStoredContactsWithProvenance(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor]
  ) -> ContactStoreService.StoredContactBatchResult
  func validContainerIdentifiers() -> Set<String>
  func addContact(
    _ mutable: CNMutableContact,
    toContainerWithIdentifier containerIdentifier: String?
  ) throws -> String
  func addContacts(
    _ additions: [(mutable: CNMutableContact, containerIdentifier: String?)]
  ) throws -> [String]
  func updateContact(_ mutable: CNMutableContact) throws
  func updateContacts(_ mutables: [CNMutableContact]) throws
  func executeAtomicMergeRevert(
    adding additions: [(mutable: CNMutableContact, containerIdentifier: String?)],
    updating survivorMutable: CNMutableContact
  ) throws -> [String]
  func restoreGroupMemberships(
    _ groupIdentifiers: [String],
    forAddedContact mutable: CNMutableContact
  )
  func restoreGroupMembershipsBatch(
    _ entries: [(groupIdentifiers: [String], mutable: CNMutableContact)]
  )
  func resolveUnifiedIdentifier(forNewIdentifier firstNewID: String) -> String
  func resolveUnifiedIdentifiers(forNewIdentifiers identifiers: [String]) -> [String: String]
  func removeDonatedGroupMemberships(
    _ groupIdentifiers: [String],
    fromSurvivor liveSurvivor: CNContact,
    survivorIdentifier: String
  )
  func removeDonatedGroupMembershipsBatch(
    _ entries: [
      (groupIdentifiers: [String], fromSurvivor: CNContact, survivorIdentifier: String)
    ]
  )
}

extension UndoStoreBackend {
  var supportsBatchedOperations: Bool {
    return false
  }

  func fetchStoredContacts(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor]
  ) -> [String: CNContact] {
    var results: [String: CNContact] = [:]
    var seenIDs: Set<String> = []
    for identifier in identifiers where !identifier.isEmpty {
      if seenIDs.insert(identifier).inserted {
        if let contact = fetchStoredContact(withIdentifier: identifier, keysToFetch: keysToFetch) {
          results[identifier] = contact
        }
      }
    }

    return results
  }

  func fetchStoredContactsWithProvenance(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor]
  ) -> ContactStoreService.StoredContactBatchResult {
    return ContactStoreService.StoredContactBatchResult(
      contactsByID: fetchStoredContacts(withIdentifiers: identifiers, keysToFetch: keysToFetch),
      potentiallyUnifiedIDs: nil
    )
  }

  func addContacts(
    _ additions: [(mutable: CNMutableContact, containerIdentifier: String?)]
  ) throws -> [String] {
    var mintedIDs: [String] = []
    mintedIDs.reserveCapacity(additions.count)
    for addition in additions {
      let newID = try addContact(
        addition.mutable,
        toContainerWithIdentifier: addition.containerIdentifier
      )
      mintedIDs.append(newID)
    }

    return mintedIDs
  }

  func updateContacts(_ mutables: [CNMutableContact]) throws {
    for mutable in mutables {
      try updateContact(mutable)
    }
  }

  func resolveUnifiedIdentifiers(forNewIdentifiers identifiers: [String]) -> [String: String] {
    var resolved: [String: String] = [:]
    var seenIDs: Set<String> = []
    for identifier in identifiers where !identifier.isEmpty {
      if seenIDs.insert(identifier).inserted {
        resolved[identifier] = resolveUnifiedIdentifier(forNewIdentifier: identifier)
      }
    }

    return resolved
  }

  func restoreGroupMembershipsBatch(
    _ entries: [(groupIdentifiers: [String], mutable: CNMutableContact)]
  ) {
    for entry in entries {
      restoreGroupMemberships(entry.groupIdentifiers, forAddedContact: entry.mutable)
    }
  }

  func removeDonatedGroupMembershipsBatch(
    _ entries: [
      (groupIdentifiers: [String], fromSurvivor: CNContact, survivorIdentifier: String)
    ]
  ) {
    for entry in entries {
      removeDonatedGroupMemberships(
        entry.groupIdentifiers,
        fromSurvivor: entry.fromSurvivor,
        survivorIdentifier: entry.survivorIdentifier
      )
    }
  }
}

private struct CNContactStoreUndoBackend: UndoStoreBackend {
  let store: CNContactStore
  private let groupsByID: [String: CNGroup]
  private let containerIDs: Set<String>
  private let constituentCache = ContactStoreService.ContainerConstituentCache()
  private let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]

  var supportsBatchedOperations: Bool {
    return true
  }

  init(store: CNContactStore) {
    self.store = store
    let allGroups = (try? store.groups(matching: nil)) ?? []
    var mappedGroups: [String: CNGroup] = [:]
    for group in allGroups {
      mappedGroups[group.identifier] = group
    }

    self.groupsByID = mappedGroups
    let allContainers = (try? store.containers(matching: nil)) ?? []
    self.containerIDs = Set(allContainers.map(\.identifier))
  }

  func fetchStoredContact(
    withIdentifier identifier: String,
    keysToFetch: [any CNKeyDescriptor]
  ) -> CNContact? {
    return ContactStoreService.fetchStoredContact(
      withIdentifier: identifier,
      keysToFetch: keysToFetch,
      in: store
    )
  }

  func fetchStoredContacts(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor]
  ) -> [String: CNContact] {
    return ContactStoreService.fetchStoredContacts(
      withIdentifiers: identifiers,
      keysToFetch: keysToFetch,
      in: store
    )
  }

  func fetchStoredContactsWithProvenance(
    withIdentifiers identifiers: [String],
    keysToFetch: [any CNKeyDescriptor]
  ) -> ContactStoreService.StoredContactBatchResult {
    return ContactStoreService.fetchStoredContactsWithProvenance(
      withIdentifiers: identifiers,
      keysToFetch: keysToFetch,
      in: store
    )
  }

  func validContainerIdentifiers() -> Set<String> {
    return containerIDs
  }

  func addContact(
    _ mutable: CNMutableContact,
    toContainerWithIdentifier containerIdentifier: String?
  ) throws -> String {
    let saveRequest = CNSaveRequest()
    saveRequest.add(mutable, toContainerWithIdentifier: containerIdentifier)
    try store.execute(saveRequest)
    constituentCache.invalidate(containerIdentifier: containerIdentifier)
    return mutable.identifier
  }

  func addContacts(
    _ additions: [(mutable: CNMutableContact, containerIdentifier: String?)]
  ) throws -> [String] {
    let saveRequest = CNSaveRequest()
    for addition in additions {
      saveRequest.add(addition.mutable, toContainerWithIdentifier: addition.containerIdentifier)
    }

    try store.execute(saveRequest)
    constituentCache.invalidate(forAdditions: additions)
    return additions.map(\.mutable.identifier)
  }

  func updateContact(_ mutable: CNMutableContact) throws {
    let saveRequest = CNSaveRequest()
    saveRequest.update(mutable)
    try store.execute(saveRequest)
  }

  func updateContacts(_ mutables: [CNMutableContact]) throws {
    let saveRequest = CNSaveRequest()
    for mutable in mutables {
      guard let freshCopy = mutable.mutableCopy() as? CNMutableContact else {
        throw ContactStoreService.SaveBatchError.mutableCopyFailed
      }

      saveRequest.update(freshCopy)
    }

    try store.execute(saveRequest)
  }

  func executeAtomicMergeRevert(
    adding additions: [(mutable: CNMutableContact, containerIdentifier: String?)],
    updating survivorMutable: CNMutableContact
  ) throws -> [String] {
    let saveRequest = CNSaveRequest()
    for addition in additions {
      saveRequest.add(addition.mutable, toContainerWithIdentifier: addition.containerIdentifier)
    }

    saveRequest.update(survivorMutable)
    try store.execute(saveRequest)
    constituentCache.invalidate(forAdditions: additions)
    return additions.map(\.mutable.identifier)
  }

  func restoreGroupMemberships(
    _ groupIdentifiers: [String],
    forAddedContact mutable: CNMutableContact
  ) {
    restoreGroupMembershipsBatch([(groupIdentifiers: groupIdentifiers, mutable: mutable)])
  }

  func restoreGroupMembershipsBatch(
    _ entries: [(groupIdentifiers: [String], mutable: CNMutableContact)]
  ) {
    var updates: [(mutable: CNMutableContact, group: CNGroup)] = []
    for entry in entries {
      var seenGroupIDs: Set<String> = []
      for groupID in entry.groupIdentifiers {
        guard seenGroupIDs.insert(groupID).inserted else {
          continue
        }

        if let group = groupsByID[groupID] {
          updates.append((mutable: entry.mutable, group: group))
        }
      }
    }

    ContactStoreService.executeBatchedGroupMemberAdditions(
      updates,
      executeBatch: { chunk in
        var freshCopies: [ObjectIdentifier: CNMutableContact] = [:]
        freshCopies.reserveCapacity(chunk.count)
        let groupRequest = CNSaveRequest()
        for entry in chunk {
          let freshCopy = try ContactStoreService.freshMutableContact(
            for: entry.mutable,
            cache: &freshCopies
          )
          groupRequest.addMember(freshCopy, to: entry.group)
        }

        try store.execute(groupRequest)
      }
    )
  }

  func resolveUnifiedIdentifier(forNewIdentifier firstNewID: String) -> String {
    let predicate = CNContact.predicateForContacts(withIdentifiers: [firstNewID])
    let unifiedID =
      (try? store.unifiedContacts(matching: predicate, keysToFetch: idOnlyKeys).first?.identifier)
      ?? firstNewID
    return unifiedID
  }

  func resolveUnifiedIdentifiers(forNewIdentifiers identifiers: [String]) -> [String: String] {
    return ContactStoreService.resolveUnifiedIdentifiers(
      forNewIdentifiers: identifiers,
      fetchUnified: { chunkIDs, keys in
        let predicate = CNContact.predicateForContacts(withIdentifiers: chunkIDs)
        return (try? store.unifiedContacts(matching: predicate, keysToFetch: keys)) ?? []
      }
    )
  }

  func removeDonatedGroupMemberships(
    _ groupIdentifiers: [String],
    fromSurvivor liveSurvivor: CNContact,
    survivorIdentifier: String
  ) {
    removeDonatedGroupMembershipsBatch(
      [
        (
          groupIdentifiers: groupIdentifiers,
          fromSurvivor: liveSurvivor,
          survivorIdentifier: survivorIdentifier
        )
      ]
    )
  }

  func removeDonatedGroupMembershipsBatch(
    _ entries: [
      (groupIdentifiers: [String], fromSurvivor: CNContact, survivorIdentifier: String)
    ]
  ) {
    ContactStoreService.removeDonatedGroupMembershipsBatch(
      entries,
      groupsByID: groupsByID,
      constituentCache: constituentCache,
      in: store
    )
  }
}
