import Contacts
import ContactsUI
import PhoneNumberKit

struct PhoneNumberUpdate: Sendable {
  let contact: Contact
  let replacementPhoneNumber: String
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

protocol ContactStoreProviding: Sendable {
  func authorizationStatus() -> CNAuthorizationStatus
  func requestAccess() async throws -> Bool
  func fetchContacts() -> AsyncStream<Contact>
  func fetchContactRecords() -> AsyncStream<StreamedContactRecord>
  func saveFormattedContacts(_ contacts: [Contact], toFormat format: PhoneNumberFormat) async
  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async
  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async
}

extension ContactStoreProviding {
  func fetchContactRecords() -> AsyncStream<StreamedContactRecord> {
    let contactStream = fetchContacts()
    return AsyncStream { continuation in
      Task {
        for await contact in contactStream {
          continuation.yield(.phoneEntry(contact))
        }

        continuation.finish()
      }
    }
  }

  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async {
  }
}

struct ContactStoreService: ContactStoreProviding {
  static let shared = ContactStoreService()

  func authorizationStatus() -> CNAuthorizationStatus {
    CNContactStore.authorizationStatus(for: .contacts)
  }

  func requestAccess() async throws -> Bool {
    return try await CNContactStore().requestAccess(for: .contacts)
  }

  func fetchContacts() -> AsyncStream<Contact> {
    let recordStream = fetchContactRecords()
    return AsyncStream { continuation in
      Task.detached(priority: .userInitiated) {
        for await record in recordStream {
          if case .phoneEntry(let contact) = record {
            continuation.yield(contact)
          }
        }

        continuation.finish()
      }
    }
  }

  func fetchContactRecords() -> AsyncStream<StreamedContactRecord> {
    AsyncStream { continuation in
      Task.detached(priority: .userInitiated) {
        let store = CNContactStore()
        // Note: Never include CNContactNoteKey without com.apple.developer.contacts.notes
        // entitlement, and defer full-resolution CNContactImageDataKey until merge execution.
        let keys: [any CNKeyDescriptor] = await [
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
          CNContactViewController.descriptorForRequiredKeys(),
          CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)

        do {
          try store.enumerateContacts(with: request) { contact, _ in
            if contact.phoneNumbers.isEmpty {
              continuation.yield(.phonelessContact(contact))
            } else {
              for phoneNumber in contact.phoneNumbers {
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
          print("Error enumerating contacts: \(error)")
          continuation.finish()
        }
      }
    }
  }

  func saveFormattedContacts(_ contacts: [Contact], toFormat format: PhoneNumberFormat) async {
    let updates = contacts.map { contact in
      PhoneNumberUpdate(
        contact: contact,
        replacementPhoneNumber: contact.formatPhoneNumber(format)
      )
    }
    await savePhoneNumberUpdates(updates)
  }

  func savePhoneNumberUpdates(_ updates: [PhoneNumberUpdate]) async {
    guard !updates.isEmpty else {
      return
    }

    await Task.detached {
      let store = CNContactStore()
      let updatedContacts = Self.makeUpdatedContacts(from: updates)

      for entry in updatedContacts {
        let saveRequest = CNSaveRequest()
        saveRequest.update(entry.mutableContact)

        do {
          try store.execute(saveRequest)
        } catch {
          print("Error saving contact \(entry.name): \(error)")
        }
      }
    }.value
  }

  func mergeDuplicateGroups(_ operations: [DuplicateMergeOperation]) async {
    guard !operations.isEmpty else {
      return
    }

    await Task.detached {
      let store = CNContactStore()
      let groupsByContactID = Self.loadGroupsByContactIdentifier(from: store)

      for operation in operations {
        guard !operation.absorbedContactsToDelete.isEmpty else {
          continue
        }

        // Lazily copy full-resolution imageData if an absorbed duplicate had a photo and survivor did not.
        if let donorID = operation.photoDonorIdentifier,
          operation.survivorMutableContact.imageData == nil
        {
          let photoPredicate = CNContact.predicateForContacts(withIdentifiers: [donorID])
          let photoKeys: [any CNKeyDescriptor] = [CNContactImageDataKey as any CNKeyDescriptor]
          if let donor = try? store.unifiedContacts(
            matching: photoPredicate,
            keysToFetch: photoKeys
          ).first,
            let donorImage = donor.imageData
          {
            operation.survivorMutableContact.imageData = donorImage
          }
        }

        // Execute survivor update and absorbed duplicate deletions atomically in one CNSaveRequest.
        let saveRequest = CNSaveRequest()
        saveRequest.update(operation.survivorMutableContact)
        for duplicate in operation.absorbedContactsToDelete {
          saveRequest.delete(duplicate)
        }

        do {
          try store.execute(saveRequest)
        } catch {
          print("Error merging duplicate group for \(operation.survivorIdentifier): \(error)")
          continue
        }

        // Best-effort preservation of same-container CNGroup (Contacts List) memberships.
        Self.preserveGroupMemberships(
          for: operation,
          groupsByContactID: groupsByContactID,
          in: store
        )
      }
    }.value
  }

  // MARK: - Pure Mutation Helpers

  // Group phone-number edits by CNContact.identifier so multi-number contacts apply all
  // replacements to one CNMutableContact instead of overwriting earlier saves from stale snapshots.
  static func makeUpdatedContacts(
    from contacts: [Contact],
    toFormat format: PhoneNumberFormat
  ) -> [(name: String, mutableContact: CNMutableContact)] {
    let updates = contacts.map { contact in
      PhoneNumberUpdate(
        contact: contact,
        replacementPhoneNumber: contact.formatPhoneNumber(format)
      )
    }
    return makeUpdatedContacts(from: updates)
  }

  static func makeUpdatedContacts(
    from updates: [PhoneNumberUpdate]
  ) -> [(name: String, mutableContact: CNMutableContact)] {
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

    var updatedContacts: [(name: String, mutableContact: CNMutableContact)] = []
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

      guard
        let mutableContact = makeUpdatedContact(
          from: first.contact.deviceContact,
          replacing: replacements
        )
      else {
        continue
      }

      updatedContacts.append((name: first.contact.name, mutableContact: mutableContact))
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
    guard !replacements.isEmpty else {
      return nil
    }

    guard let mutableContact = deviceContact.mutableCopy() as? CNMutableContact else {
      return nil
    }

    var didUpdateAnyPhoneNumber = false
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
      didUpdateAnyPhoneNumber = true
    }

    if didUpdateAnyPhoneNumber {
      return mutableContact
    } else {
      return nil
    }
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
      groupSave.addMember(operation.survivorMutableContact, to: group)
      try? store.execute(groupSave)
    }
  }
}
