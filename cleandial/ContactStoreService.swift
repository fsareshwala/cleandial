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
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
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

/// Outcome summary for batch Contacts persistence operations so callers only record analytics for
/// succeeded writes and can alert the user if any read-only or policy-restricted records failed.
struct SaveOperationResult: Equatable, Sendable {
  let succeededCount: Int
  let failedCount: Int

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

protocol ContactStoreProviding: Sendable {
  func authorizationStatus() -> CNAuthorizationStatus
  func requestAccess() async throws -> Bool
  func fetchContainers() -> [ContactAccountContainer]
  func fetchContacts() -> AsyncStream<Contact>
  func fetchContactRecords() -> AsyncStream<StreamedContactRecord>
  func fetchContactRecords(inContainer containerIdentifier: String?) -> AsyncStream<StreamedContactRecord>
  func fetchContactForDetailView(from fallback: CNContact) -> CNContact?
  @discardableResult
  func saveFormattedContacts(_ contacts: [Contact]) async -> SaveOperationResult
  @discardableResult
  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult
  @discardableResult
  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async -> SaveOperationResult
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

  func fetchContactForDetailView(from fallback: CNContact) -> CNContact? {
    let requiredDescriptor = CNContactViewController.descriptorForRequiredKeys()
    if fallback.areKeysAvailable([requiredDescriptor]) {
      return fallback
    }

    return nil
  }

  @discardableResult
  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async -> SaveOperationResult {
    return SaveOperationResult(succeededCount: operations.count, failedCount: 0)
  }
}

struct ContactStoreService: ContactStoreProviding {
  static let shared = ContactStoreService()

  // Note: Never include CNContactNoteKey without com.apple.developer.contacts.notes entitlement,
  // and omit CNContactViewController.descriptorForRequiredKeys() during bulk enumeration because
  // it pulls full-resolution image and poster payloads for every contact in the address book.
  private static func bulkEnumerationKeys() -> [any CNKeyDescriptor] {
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
      CNContactThumbnailImageDataKey as any CNKeyDescriptor,
      CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
    ]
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
      let count = (try? store.unifiedContacts(matching: predicate, keysToFetch: idOnlyKeys).count) ?? 0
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
    let predicate = CNContact.predicateForContacts(withIdentifiers: [fallback.identifier])
    if let fullContact = try? store.unifiedContacts(
      matching: predicate,
      keysToFetch: [requiredDescriptor]
    ).first,
      fullContact.areKeysAvailable([requiredDescriptor])
    {
      return fullContact
    }

    return nil
  }

  func fetchContacts() -> AsyncStream<Contact> {
    let recordStream = fetchContactRecords(inContainer: nil)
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
    return fetchContactRecords(inContainer: nil)
  }

  func fetchContactRecords(
    inContainer containerIdentifier: String?
  ) -> AsyncStream<StreamedContactRecord> {
    AsyncStream { continuation in
      let flag = CancellationFlag()
      let worker = Task.detached(priority: .userInitiated) {
        let store = CNContactStore()
        let keys = Self.bulkEnumerationKeys()
        let request = CNContactFetchRequest(keysToFetch: keys)
        if let containerIdentifier {
          request.predicate = CNContact.predicateForContactsInContainer(
            withIdentifier: containerIdentifier
          )
        }

        do {
          try store.enumerateContacts(with: request) { contact, stop in
            if flag.isCancelled || Task.isCancelled {
              stop.pointee = true
              return
            }

            if contact.phoneNumbers.isEmpty {
              continuation.yield(.phonelessContact(contact))
            } else {
              for phoneNumber in contact.phoneNumbers {
                if flag.isCancelled || Task.isCancelled {
                  stop.pointee = true
                  return
                }

                let newContact = Contact(
                  deviceContact: contact,
                  devicePhoneNumber: phoneNumber
                )
                continuation.yield(.phoneEntry(newContact))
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
    let updates = contacts.map { contact in
      PhoneNumberUpdate(
        contact: contact,
        replacementPhoneNumber: contact.formatPhoneNumber()
      )
    }
    return await savePhoneNumberUpdates(updates)
  }

  @discardableResult
  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async -> SaveOperationResult {
    guard !updates.isEmpty else {
      return .empty
    }

    return await Task.detached {
      let store = CNContactStore()
      let updatedContacts = Self.makeUpdatedContactsWithCounts(from: updates)
      var succeeded = 0
      var failed = 0

      for entry in updatedContacts {
        let saveRequest = CNSaveRequest()
        saveRequest.update(entry.mutableContact)

        do {
          try store.execute(saveRequest)
          succeeded += entry.appliedUpdateCount
        } catch {
          failed += entry.appliedUpdateCount
          let nsError = error as NSError
          print("Error saving contact update (\(nsError.domain) code \(nsError.code))")
        }
      }

      return SaveOperationResult(succeededCount: succeeded, failedCount: failed)
    }.value
  }

  @discardableResult
  func mergeDuplicateGroups(
    _ operations: [DuplicateMergeOperation]
  ) async -> SaveOperationResult {
    guard !operations.isEmpty else {
      return .empty
    }

    return await Task.detached {
      let store = CNContactStore()
      let groupsByContactID = Self.loadGroupsByContactIdentifier(from: store)
      var succeeded = 0
      var failed = 0

      for operation in operations {
        guard !operation.absorbedContactsToDelete.isEmpty else {
          continue
        }

        let survivorToSave = Self.prepareSurvivorForSave(operation: operation, in: store)

        // Execute survivor update and absorbed duplicate deletions atomically in one CNSaveRequest.
        let saveRequest = CNSaveRequest()
        saveRequest.update(survivorToSave)
        for duplicate in operation.absorbedContactsToDelete {
          saveRequest.delete(duplicate)
        }

        do {
          try store.execute(saveRequest)
          succeeded += 1
        } catch {
          failed += 1
          let nsError = error as NSError
          print("Error merging duplicate group (\(nsError.domain) code \(nsError.code))")
          continue
        }

        // Best-effort preservation of same-container CNGroup (Contacts List) memberships.
        Self.preserveGroupMemberships(
          for: operation,
          survivorToAdd: survivorToSave,
          groupsByContactID: groupsByContactID,
          in: store
        )
      }

      return SaveOperationResult(succeededCount: succeeded, failedCount: failed)
    }.value
  }

  private static func prepareSurvivorForSave(
    operation: DuplicateMergeOperation,
    in store: CNContactStore
  ) -> CNMutableContact {
    guard let donorID = operation.photoDonorIdentifier else {
      return operation.survivorMutableContact
    }

    // If imageData key is already loaded in memory (e.g., synthesized CNMutableContact), assign directly.
    if operation.survivorMutableContact.isKeyAvailable(CNContactImageDataKey) {
      if operation.survivorMutableContact.imageData != nil
        && donorID == operation.survivorIdentifier
      {
        return operation.survivorMutableContact
      }
    }

    let photoKeys: [any CNKeyDescriptor] = [CNContactImageDataKey as any CNKeyDescriptor]
    let donorPredicate = CNContact.predicateForContacts(withIdentifiers: [donorID])
    guard
      let donor = try? store.unifiedContacts(
        matching: donorPredicate,
        keysToFetch: photoKeys
      ).first,
      let donorImage = donor.imageData
    else {
      return operation.survivorMutableContact
    }

    if operation.survivorMutableContact.isKeyAvailable(CNContactImageDataKey) {
      operation.survivorMutableContact.imageData = donorImage
      return operation.survivorMutableContact
    }

    // Re-fetch survivor with CNContactImageDataKey so setting imageData never throws CNPropertyNotFetchedException.
    let survivorKeys = bulkEnumerationKeys() + photoKeys
    let survivorPredicate = CNContact.predicateForContacts(
      withIdentifiers: [operation.survivorIdentifier]
    )
    guard
      let refetchedSurvivor = try? store.unifiedContacts(
        matching: survivorPredicate,
        keysToFetch: survivorKeys
      ).first,
      let targetMutable = refetchedSurvivor.mutableCopy() as? CNMutableContact
    else {
      return operation.survivorMutableContact
    }

    copyBulkMergedFields(from: operation.survivorMutableContact, to: targetMutable)
    targetMutable.imageData = donorImage
    return targetMutable
  }

  private static func copyBulkMergedFields(
    from source: CNMutableContact,
    to target: CNMutableContact
  ) {
    target.contactType = source.contactType
    target.namePrefix = source.namePrefix
    target.givenName = source.givenName
    target.middleName = source.middleName
    target.familyName = source.familyName
    target.previousFamilyName = source.previousFamilyName
    target.nameSuffix = source.nameSuffix
    target.nickname = source.nickname
    target.phoneticGivenName = source.phoneticGivenName
    target.phoneticMiddleName = source.phoneticMiddleName
    target.phoneticFamilyName = source.phoneticFamilyName
    target.phoneticOrganizationName = source.phoneticOrganizationName
    target.organizationName = source.organizationName
    target.departmentName = source.departmentName
    target.jobTitle = source.jobTitle
    target.birthday = source.birthday
    target.nonGregorianBirthday = source.nonGregorianBirthday
    target.phoneNumbers = source.phoneNumbers
    target.emailAddresses = source.emailAddresses
    target.postalAddresses = source.postalAddresses
    target.urlAddresses = source.urlAddresses
    target.contactRelations = source.contactRelations
    target.socialProfiles = source.socialProfiles
    target.instantMessageAddresses = source.instantMessageAddresses
    target.dates = source.dates
  }

  // MARK: - Pure Mutation Helpers

  // Group phone-number edits by CNContact.identifier so multi-number contacts apply all
  // replacements to one CNMutableContact instead of overwriting earlier saves from stale snapshots.
  static func makeUpdatedContacts(
    from contacts: [Contact]
  ) -> [(name: String, mutableContact: CNMutableContact)] {
    let updates = contacts.map { contact in
      PhoneNumberUpdate(
        contact: contact,
        replacementPhoneNumber: contact.formatPhoneNumber()
      )
    }
    return makeUpdatedContacts(from: updates)
  }

  static func makeUpdatedContacts(
    from updates: [PhoneNumberUpdate]
  ) -> [(name: String, mutableContact: CNMutableContact)] {
    return makeUpdatedContactsWithCounts(from: updates).map { entry in
      (name: entry.name, mutableContact: entry.mutableContact)
    }
  }

  private static func makeUpdatedContactsWithCounts(
    from updates: [PhoneNumberUpdate]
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
        replacing: replacements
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
    with formattedNumber: String
  ) -> CNMutableContact? {
    return makeUpdatedContact(
      from: deviceContact,
      replacing: [(original: originalPhoneNumber, formatted: formattedNumber)]
    )
  }

  static func makeUpdatedContact(
    from deviceContact: CNContact,
    replacing replacements: [(original: CNLabeledValue<CNPhoneNumber>, formatted: String)]
  ) -> CNMutableContact? {
    return makeUpdatedContactWithCount(from: deviceContact, replacing: replacements).mutableContact
  }

  private static func makeUpdatedContactWithCount(
    from deviceContact: CNContact,
    replacing replacements: [(original: CNLabeledValue<CNPhoneNumber>, formatted: String)]
  ) -> (mutableContact: CNMutableContact?, appliedCount: Int) {
    guard !replacements.isEmpty else {
      return (nil, 0)
    }

    guard let mutableContact = deviceContact.mutableCopy() as? CNMutableContact else {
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
        touchedIndices: touchedIndices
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
  private static func collapseTouchedExplicitPlusDuplicates(
    in phoneNumbers: [CNLabeledValue<CNPhoneNumber>],
    touchedIndices: Set<Int>,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> [CNLabeledValue<CNPhoneNumber>] {
    let safeRegion = CountryCatalog.normalizedDefaultRegionCode()
    var canonicalByIndex: [Int: (key: String, formatted: String)] = [:]

    for (index, entry) in phoneNumbers.enumerated() {
      let raw = entry.value.stringValue
      let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
      guard
        sanitized.hasPrefix("+"),
        !CountryCodeResolver.hasUnsupportedPhoneCharacters(in: sanitized),
        let parsed = try? phoneNumberUtility.parse(
          CountryCodeResolver.normalizeExtensionForParsing(sanitized),
          withRegion: safeRegion,
          ignoreType: true
        ),
        CountryCodeResolver.isValidExplicitPlusParse(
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
      let formatted = phoneNumberUtility.format(parsed, toType: .international)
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
    let existingEmpty = (existing ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let incomingEmpty = (incoming ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    if existingEmpty && !incomingEmpty {
      return incoming
    }

    if existing == CNLabelOther && !incomingEmpty && incoming != CNLabelOther {
      return incoming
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

  // MARK: - Group Membership Helpers

  private static func loadGroupsByContactIdentifier(
    from store: CNContactStore
  ) -> [String: [CNGroup]] {
    guard let allGroups = try? store.groups(matching: nil), !allGroups.isEmpty else {
      return [:]
    }

    var mapping: [String: [CNGroup]] = [:]
    let idOnlyKeys: [any CNKeyDescriptor] = [CNContactIdentifierKey as any CNKeyDescriptor]

    for group in allGroups {
      let predicate = CNContact.predicateForContactsInGroup(withIdentifier: group.identifier)
      guard let members = try? store.unifiedContacts(matching: predicate, keysToFetch: idOnlyKeys)
      else {
        continue
      }

      for member in members {
        mapping[member.identifier, default: []].append(group)
      }
    }

    return mapping
  }

  private static func preserveGroupMemberships(
    for operation: DuplicateMergeOperation,
    survivorToAdd: CNMutableContact,
    groupsByContactID: [String: [CNGroup]],
    in store: CNContactStore
  ) {
    let existingSurvivorGroupIDs = Set(
      (groupsByContactID[operation.survivorIdentifier] ?? []).map(\.identifier)
    )
    var candidateGroups: [CNGroup] = []
    var seenGroupIDs = existingSurvivorGroupIDs

    for absorbedID in operation.absorbedIdentifiers {
      for group in groupsByContactID[absorbedID] ?? [] {
        if !seenGroupIDs.contains(group.identifier) {
          seenGroupIDs.insert(group.identifier)
          candidateGroups.append(group)
        }
      }
    }

    for group in candidateGroups {
      let groupSave = CNSaveRequest()
      groupSave.addMember(survivorToAdd, to: group)
      try? store.execute(groupSave)
    }
  }
}
