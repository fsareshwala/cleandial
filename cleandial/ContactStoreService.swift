import Contacts
import ContactsUI
import PhoneNumberKit

protocol ContactStoreProviding: Sendable {
  func authorizationStatus() -> CNAuthorizationStatus
  func requestAccess() async throws -> Bool
  func fetchContacts() -> AsyncStream<Contact>
  func saveFormattedContacts(_ contacts: [Contact], toFormat format: PhoneNumberFormat) async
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
    AsyncStream { continuation in
      Task.detached(priority: .userInitiated) {
        let store = CNContactStore()
        let keys: [any CNKeyDescriptor] = await [
          CNContactTypeKey as any CNKeyDescriptor,
          CNContactPhoneNumbersKey as any CNKeyDescriptor,
          CNContactViewController.descriptorForRequiredKeys(),
          CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)

        do {
          try store.enumerateContacts(with: request) { contact, _ in
            for phoneNumber in contact.phoneNumbers {
              let newContact = Contact(
                deviceContact: contact,
                devicePhoneNumber: phoneNumber
              )
              continuation.yield(newContact)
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
    await Task.detached {
      let store = CNContactStore()
      let updatedContacts = Self.makeUpdatedContacts(from: contacts, toFormat: format)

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

  // Group phone-number edits by CNContact.identifier so multi-number contacts apply all
  // replacements to one CNMutableContact instead of overwriting earlier saves from stale snapshots.
  static func makeUpdatedContacts(
    from contacts: [Contact],
    toFormat format: PhoneNumberFormat
  ) -> [(name: String, mutableContact: CNMutableContact)] {
    var contactOrder: [String] = []
    var groupedContacts: [String: [Contact]] = [:]

    for contact in contacts {
      let identifier = contact.deviceContact.identifier
      if groupedContacts[identifier] == nil {
        contactOrder.append(identifier)
        groupedContacts[identifier] = [contact]
      } else {
        groupedContacts[identifier]?.append(contact)
      }
    }

    var updatedContacts: [(name: String, mutableContact: CNMutableContact)] = []
    for identifier in contactOrder {
      guard let group = groupedContacts[identifier], let first = group.first else {
        continue
      }

      let replacements = group.map { contact in
        (
          original: contact.devicePhoneNumber,
          formatted: contact.formatPhoneNumber(format)
        )
      }

      guard
        let mutableContact = makeUpdatedContact(
          from: first.deviceContact,
          replacing: replacements
        )
      else {
        continue
      }

      updatedContacts.append((name: first.name, mutableContact: mutableContact))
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
}
