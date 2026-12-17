import Contacts
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Privacy-Safe vCard Backup Serialization & FileDocument

enum VCardBackupExporter {
  static func defaultFilename(date: Date = Date()) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    let stamp = formatter.string(from: date)
    return "CleanDial-Contacts-Backup-\(stamp).vcf"
  }

  /// Builds a standards-compliant `.vcf` archive in small batches using freshly initialized
  /// `CNMutableContact` copies so `CNContactVCardSerialization` never accesses restricted
  /// `CNContactNoteKey` or throws `CNPropertyNotFetchedException`, and uses compact thumbnails
  /// instead of bulk full-resolution images to keep peak memory low.
  static func makeVCardData(
    from contacts: [CNContact],
    chunkSize: Int = 50
  ) throws -> Data {
    guard !contacts.isEmpty else {
      return Data()
    }

    let safeChunkSize = max(1, chunkSize)
    let vcardRequired = CNContactVCardSerialization.descriptorForRequiredKeys()
    var combinedData = Data()
    var startIndex = 0

    while startIndex < contacts.count {
      let endIndex = min(contacts.count, startIndex + safeChunkSize)
      let slice = contacts[startIndex..<endIndex]

      try autoreleasepool {
        var sanitizedBatch: [CNContact] = []
        sanitizedBatch.reserveCapacity(slice.count)

        for source in slice {
          let sanitized = makeSanitizedExportContact(from: source)
          if sanitized.areKeysAvailable([vcardRequired]) {
            sanitizedBatch.append(sanitized)
          }
        }

        if !sanitizedBatch.isEmpty {
          let chunkData = try CNContactVCardSerialization.data(with: sanitizedBatch)
          combinedData.append(chunkData)
        }
      }

      startIndex = endIndex
    }

    return combinedData
  }

  static func makeFreshMutableContact(
    from source: CNContact,
    explicitImageData: Data? = nil,
    includeThumbnailFallback: Bool = false
  ) -> CNMutableContact {
    let fresh = CNMutableContact()
    if source.isKeyAvailable(CNContactTypeKey) {
      fresh.contactType = source.contactType
    }

    if source.isKeyAvailable(CNContactNamePrefixKey) {
      fresh.namePrefix = source.namePrefix
    }

    if source.isKeyAvailable(CNContactGivenNameKey) {
      fresh.givenName = source.givenName
    }

    if source.isKeyAvailable(CNContactMiddleNameKey) {
      fresh.middleName = source.middleName
    }

    if source.isKeyAvailable(CNContactFamilyNameKey) {
      fresh.familyName = source.familyName
    }

    if source.isKeyAvailable(CNContactPreviousFamilyNameKey) {
      fresh.previousFamilyName = source.previousFamilyName
    }

    if source.isKeyAvailable(CNContactNameSuffixKey) {
      fresh.nameSuffix = source.nameSuffix
    }

    if source.isKeyAvailable(CNContactNicknameKey) {
      fresh.nickname = source.nickname
    }

    if source.isKeyAvailable(CNContactPhoneticGivenNameKey) {
      fresh.phoneticGivenName = source.phoneticGivenName
    }

    if source.isKeyAvailable(CNContactPhoneticMiddleNameKey) {
      fresh.phoneticMiddleName = source.phoneticMiddleName
    }

    if source.isKeyAvailable(CNContactPhoneticFamilyNameKey) {
      fresh.phoneticFamilyName = source.phoneticFamilyName
    }

    if source.isKeyAvailable(CNContactPhoneticOrganizationNameKey) {
      fresh.phoneticOrganizationName = source.phoneticOrganizationName
    }

    if source.isKeyAvailable(CNContactOrganizationNameKey) {
      fresh.organizationName = source.organizationName
    }

    if source.isKeyAvailable(CNContactDepartmentNameKey) {
      fresh.departmentName = source.departmentName
    }

    if source.isKeyAvailable(CNContactJobTitleKey) {
      fresh.jobTitle = source.jobTitle
    }

    if source.isKeyAvailable(CNContactBirthdayKey) {
      fresh.birthday = source.birthday
    }

    if source.isKeyAvailable(CNContactNonGregorianBirthdayKey) {
      fresh.nonGregorianBirthday = source.nonGregorianBirthday
    }

    if source.isKeyAvailable(CNContactPhoneNumbersKey) {
      fresh.phoneNumbers = source.phoneNumbers.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactEmailAddressesKey) {
      fresh.emailAddresses = source.emailAddresses.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactPostalAddressesKey) {
      fresh.postalAddresses = source.postalAddresses.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactUrlAddressesKey) {
      fresh.urlAddresses = source.urlAddresses.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactRelationsKey) {
      fresh.contactRelations = source.contactRelations.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactSocialProfilesKey) {
      fresh.socialProfiles = source.socialProfiles.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactInstantMessageAddressesKey) {
      fresh.instantMessageAddresses = source.instantMessageAddresses.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if source.isKeyAvailable(CNContactDatesKey) {
      fresh.dates = source.dates.map { item in
        CNLabeledValue(label: item.label, value: item.value)
      }
    }

    if let explicitImageData {
      fresh.imageData = explicitImageData
    } else if source.isKeyAvailable(CNContactImageDataKey), let fullImage = source.imageData {
      fresh.imageData = fullImage
    } else if includeThumbnailFallback,
      source.isKeyAvailable(CNContactThumbnailImageDataKey),
      let thumb = source.thumbnailImageData
    {
      fresh.imageData = thumb
    }

    return fresh
  }

  private static func makeSanitizedExportContact(from source: CNContact) -> CNContact {
    let mutable = makeFreshMutableContact(from: source, includeThumbnailFallback: true)
    if let copied = mutable.copy() as? CNContact {
      return copied
    }

    return mutable
  }
}

struct VCardBackupDocument: FileDocument {
  static var readableContentTypes: [UTType] {
    [.vCard]
  }

  let data: Data

  init(data: Data) {
    self.data = data
  }

  init(configuration: ReadConfiguration) throws {
    self.data = configuration.file.regularFileContents ?? Data()
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    return FileWrapper(regularFileWithContents: data)
  }
}
