import Contacts
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - In-Memory Session Undo Models

/// Pre-edit snapshot of a modified contact card along with its active target identifier, which
/// updates if a subsequent deletion or merge undo recreates the card under a new identifier.
struct ModifiedContactUndoSnapshot: @unchecked Sendable {
  let snapshot: CNContact
  var targetIdentifier: String

  init(snapshot: CNContact, targetIdentifier: String? = nil) {
    self.snapshot = snapshot
    self.targetIdentifier = targetIdentifier ?? snapshot.identifier
  }
}

/// Pre-deletion snapshot of a contact card along with its originating container and group IDs so
/// session undo can recreate absorbed or removed cards without persisting PII to disk.
struct DeletedContactUndoSnapshot: @unchecked Sendable {
  let contact: CNContact
  var activeContactIdentifier: String
  let imageData: Data?
  let containerIdentifier: String?
  let groupIdentifiers: [String]
  var sourceTargetIdentifier: String

  init(
    contact: CNContact,
    activeContactIdentifier: String? = nil,
    imageData: Data?,
    containerIdentifier: String?,
    groupIdentifiers: [String],
    sourceTargetIdentifier: String? = nil
  ) {
    self.contact = contact
    self.activeContactIdentifier = activeContactIdentifier ?? contact.identifier
    self.imageData = imageData
    self.containerIdentifier = containerIdentifier
    self.groupIdentifiers = groupIdentifiers
    self.sourceTargetIdentifier = sourceTargetIdentifier ?? contact.identifier
  }
}

/// Pre-edit snapshot of a survivor card prior to an atomic duplicate merge.
struct MergeGroupUndoSnapshot: @unchecked Sendable {
  let originalSurvivor: CNContact
  var survivorTargetIdentifier: String
  let originalSurvivorImageData: Data?
  let survivorOriginallyHadPhoto: Bool
  let photoWasDonated: Bool
  let originalSurvivorGroupIdentifiers: Set<String>
  var absorbedSnapshots: [DeletedContactUndoSnapshot]

  init(
    originalSurvivor: CNContact,
    survivorTargetIdentifier: String? = nil,
    originalSurvivorImageData: Data? = nil,
    survivorOriginallyHadPhoto: Bool,
    photoWasDonated: Bool,
    originalSurvivorGroupIdentifiers: Set<String> = [],
    absorbedSnapshots: [DeletedContactUndoSnapshot]
  ) {
    self.originalSurvivor = originalSurvivor
    self.survivorTargetIdentifier = survivorTargetIdentifier ?? originalSurvivor.identifier
    self.originalSurvivorImageData = originalSurvivorImageData
    self.survivorOriginallyHadPhoto = survivorOriginallyHadPhoto
    self.photoWasDonated = photoWasDonated
    self.originalSurvivorGroupIdentifiers = originalSurvivorGroupIdentifiers
    self.absorbedSnapshots = absorbedSnapshots
  }
}

/// Reversible mutation payload held strictly in memory while Clean Dial is open.
enum ContactUndoOperation: @unchecked Sendable {
  case restoreModifiedContacts([ModifiedContactUndoSnapshot])
  case recreateDeletedContacts([DeletedContactUndoSnapshot])
  case revertDuplicateMerges([MergeGroupUndoSnapshot])

  var isEmpty: Bool {
    switch self {
    case .restoreModifiedContacts(let items):
      return items.isEmpty
    case .recreateDeletedContacts(let snapshots):
      return snapshots.isEmpty
    case .revertDuplicateMerges(let merges):
      return merges.isEmpty
    }
  }

  static func makeRestoreModified(_ contacts: [CNContact]) -> ContactUndoOperation {
    let items = contacts.map { contact in
      ModifiedContactUndoSnapshot(snapshot: contact)
    }
    return .restoreModifiedContacts(items)
  }

  func remappingIdentifiers(_ mapping: [String: String]) -> ContactUndoOperation {
    guard !mapping.isEmpty else {
      return self
    }

    switch self {
    case .restoreModifiedContacts(let items):
      let updated = items.map { item -> ModifiedContactUndoSnapshot in
        if let replacementID = mapping[item.targetIdentifier] {
          var copy = item
          copy.targetIdentifier = replacementID
          return copy
        }

        return item
      }
      return .restoreModifiedContacts(updated)

    case .recreateDeletedContacts(let snapshots):
      let updated = snapshots.map { item -> DeletedContactUndoSnapshot in
        var copy = item
        if let replacementActiveID =
          mapping[copy.activeContactIdentifier] ?? mapping[copy.contact.identifier]
        {
          copy.activeContactIdentifier = replacementActiveID
        }

        if let replacementSourceID = mapping[copy.sourceTargetIdentifier] {
          copy.sourceTargetIdentifier = replacementSourceID
        }

        return copy
      }
      return .recreateDeletedContacts(updated)

    case .revertDuplicateMerges(let merges):
      let updated = merges.map { merge -> MergeGroupUndoSnapshot in
        var copy = merge
        if let replacementID = mapping[copy.survivorTargetIdentifier] {
          copy.survivorTargetIdentifier = replacementID
        }

        copy.absorbedSnapshots = copy.absorbedSnapshots.map {
          absorbed -> DeletedContactUndoSnapshot in
          var updatedAbsorbed = absorbed
          if let replacementActiveID =
            mapping[updatedAbsorbed.activeContactIdentifier]
            ?? mapping[updatedAbsorbed.contact.identifier]
          {
            updatedAbsorbed.activeContactIdentifier = replacementActiveID
          }

          if let replacementSourceID = mapping[updatedAbsorbed.sourceTargetIdentifier] {
            updatedAbsorbed.sourceTargetIdentifier = replacementSourceID
          }

          return updatedAbsorbed
        }
        return copy
      }
      return .revertDuplicateMerges(updated)
    }
  }

  func pruningCompletedIdentifiers(_ completedIdentifiers: Set<String>) -> ContactUndoOperation? {
    if isEmpty {
      return nil
    }

    guard !completedIdentifiers.isEmpty else {
      return self
    }

    switch self {
    case .restoreModifiedContacts(let items):
      let remaining = items.filter { item in
        if completedIdentifiers.contains(item.targetIdentifier)
          || completedIdentifiers.contains(item.snapshot.identifier)
        {
          return false
        } else {
          return true
        }
      }
      if remaining.isEmpty {
        return nil
      }

      return .restoreModifiedContacts(remaining)

    case .recreateDeletedContacts(let snapshots):
      let remaining = snapshots.filter { item in
        if completedIdentifiers.contains(item.activeContactIdentifier)
          || completedIdentifiers.contains(item.contact.identifier)
        {
          return false
        } else {
          return true
        }
      }
      if remaining.isEmpty {
        return nil
      }

      return .recreateDeletedContacts(remaining)

    case .revertDuplicateMerges(let merges):
      let remaining = merges.filter { merge in
        if completedIdentifiers.contains(merge.survivorTargetIdentifier)
          || completedIdentifiers.contains(merge.originalSurvivor.identifier)
        {
          return false
        } else {
          return true
        }
      }
      if remaining.isEmpty {
        return nil
      }

      return .revertDuplicateMerges(remaining)
    }
  }
}

/// User-facing entry in the in-memory session undo stack.
struct CleanupUndoEntry: Identifiable, @unchecked Sendable {
  let id: UUID
  let title: String
  let detail: String
  let timestamp: Date
  let operation: ContactUndoOperation

  init(
    id: UUID = UUID(),
    title: String,
    detail: String,
    timestamp: Date = Date(),
    operation: ContactUndoOperation
  ) {
    self.id = id
    self.title = title
    self.detail = detail
    self.timestamp = timestamp
    self.operation = operation
  }

  func remappingIdentifiers(_ mapping: [String: String]) -> CleanupUndoEntry {
    return CleanupUndoEntry(
      id: id,
      title: title,
      detail: detail,
      timestamp: timestamp,
      operation: operation.remappingIdentifiers(mapping)
    )
  }

  func pruningCompletedIdentifiers(_ completedIdentifiers: Set<String>) -> CleanupUndoEntry? {
    guard let remainingOperation = operation.pruningCompletedIdentifiers(completedIdentifiers)
    else {
      return nil
    }

    return CleanupUndoEntry(
      id: id,
      title: title,
      detail: detail,
      timestamp: timestamp,
      operation: remainingOperation
    )
  }
}

// MARK: - Privacy-Safe vCard Backup Serialization & FileDocument

enum VCardBackupExporter {
  private static let filenameFormatterLock = NSLock()
  private static let filenameFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()

  static func defaultFilename(date: Date = Date()) -> String {
    let stamp = filenameFormatterLock.withLock {
      filenameFormatter.timeZone = .current
      return filenameFormatter.string(from: date)
    }
    return "CleanDial-Contacts-Backup-\(stamp).vcf"
  }

  /// Builds a standards-compliant `.vcf` archive in small batches using freshly initialized
  /// `CNMutableContact` copies so `CNContactVCardSerialization` never accesses restricted
  /// `CNContactNoteKey` or throws `CNPropertyNotFetchedException`, and uses compact thumbnails
  /// instead of bulk full-resolution images to keep peak memory low.
  static func makeVCardData(
    from contacts: [CNContact],
    chunkSize: Int = 50,
    thumbnailProvider: ((Set<String>) -> [String: Data])? = nil
  ) throws -> Data {
    guard !contacts.isEmpty else {
      return Data()
    }

    let safeChunkSize = max(1, chunkSize)
    let vcardRequired = CNContactVCardSerialization.descriptorForRequiredKeys()
    var combinedData = Data()
    var startIndex = 0

    while startIndex < contacts.count {
      try Task.checkCancellation()
      let endIndex = min(contacts.count, startIndex + safeChunkSize)
      let slice = contacts[startIndex..<endIndex]

      try autoreleasepool {
        var chunkThumbnails: [String: Data] = [:]
        if let thumbnailProvider {
          var neededIDs: Set<String> = []
          for source in slice where ContactStoreService.needsThumbnailFetch(for: source) {
            if !hasNonEmptyFullImageData(source) {
              neededIDs.insert(source.identifier)
            }
          }

          if !neededIDs.isEmpty {
            chunkThumbnails = thumbnailProvider(neededIDs)
          }
        }

        var photoFreeBatch: [CNContact] = []
        photoFreeBatch.reserveCapacity(slice.count)

        func flushPhotoFreeBatch() throws {
          guard !photoFreeBatch.isEmpty else {
            return
          }

          let batchData = try CNContactVCardSerialization.data(with: photoFreeBatch)
          combinedData.append(batchData)
          photoFreeBatch.removeAll(keepingCapacity: true)
        }

        for source in slice {
          let sanitized = makeSanitizedExportContact(from: source)
          guard sanitized.areKeysAvailable([vcardRequired]) else {
            continue
          }

          if let photoData = resolvedExportPhotoData(
            from: source,
            hydratedThumbnails: chunkThumbnails
          ) {
            try flushPhotoFreeBatch()
            let singleData = try CNContactVCardSerialization.data(with: [sanitized])
            let withPhoto = embeddingPhoto(photoData, inSingleVCardData: singleData)
            combinedData.append(withPhoto)
          } else {
            photoFreeBatch.append(sanitized)
          }
        }

        try flushPhotoFreeBatch()
      }

      startIndex = endIndex
    }

    return combinedData
  }

  static func makeFreshMutableContact(
    from source: CNContact,
    explicitImageData: Data? = nil,
    includeThumbnailFallback: Bool = false,
    includeImageData: Bool = true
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

    if includeImageData {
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
    }

    return fresh
  }

  private static func hasNonEmptyFullImageData(_ source: CNContact) -> Bool {
    if source.isKeyAvailable(CNContactImageDataKey),
      let fullImage = source.imageData,
      !fullImage.isEmpty
    {
      return true
    }

    return false
  }

  private static func resolvedExportPhotoData(
    from source: CNContact,
    hydratedThumbnails: [String: Data]
  ) -> Data? {
    if source.isKeyAvailable(CNContactImageDataKey),
      let fullImage = source.imageData,
      !fullImage.isEmpty
    {
      return fullImage
    }

    if source.isKeyAvailable(CNContactThumbnailImageDataKey),
      let thumbnail = source.thumbnailImageData,
      !thumbnail.isEmpty
    {
      return thumbnail
    }

    if let hydrated = hydratedThumbnails[source.identifier], !hydrated.isEmpty {
      return hydrated
    }

    return nil
  }

  private static func photoPropertyHeader(for photoData: Data) -> String {
    let bytes = [UInt8](photoData.prefix(8))
    if bytes.count >= 3
      && bytes[0] == 0xFF
      && bytes[1] == 0xD8
      && bytes[2] == 0xFF
    {
      return "PHOTO;ENCODING=b;TYPE=JPEG:"
    }

    let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    if bytes == pngSignature {
      return "PHOTO;ENCODING=b;TYPE=PNG:"
    }

    return "PHOTO;ENCODING=b:"
  }

  /// Formats an RFC 2426 vCard 3.0 `PHOTO` property folded at 75 ASCII bytes per line.
  private static func foldedPhotoPropertyData(for photoData: Data) -> Data {
    let maxLineBytes = 75
    let headerBytes = Array(photoPropertyHeader(for: photoData).utf8)
    let encodedBytes = Array(photoData.base64EncodedData())
    let crlfSpace: [UInt8] = [0x0D, 0x0A, 0x20]
    let crlf: [UInt8] = [0x0D, 0x0A]

    var output = Data()
    output.reserveCapacity(headerBytes.count + encodedBytes.count + (encodedBytes.count / 24) + 8)
    output.append(contentsOf: headerBytes)

    let firstChunkLimit = max(1, maxLineBytes - headerBytes.count)
    let firstChunkEnd = min(encodedBytes.count, firstChunkLimit)
    output.append(contentsOf: encodedBytes[0..<firstChunkEnd])

    var offset = firstChunkEnd
    let continuationLimit = maxLineBytes - 1
    while offset < encodedBytes.count {
      let chunkEnd = min(encodedBytes.count, offset + continuationLimit)
      output.append(contentsOf: crlfSpace)
      output.append(contentsOf: encodedBytes[offset..<chunkEnd])
      offset = chunkEnd
    }

    output.append(contentsOf: crlf)
    return output
  }

  /// Inserts a folded vCard 3.0 `PHOTO` line immediately before the closing `END:VCARD` line
  /// because `CNContactVCardSerialization.data(with:)` omits `PHOTO` on iOS 26.5.
  private static func embeddingPhoto(_ photoData: Data, inSingleVCardData vcardData: Data) -> Data {
    guard !photoData.isEmpty else {
      return vcardData
    }

    let endMarker: [UInt8] = Array("END:VCARD".utf8)
    let bytes = [UInt8](vcardData)
    var contentEnd = bytes.count
    while contentEnd > 0 {
      let byte = bytes[contentEnd - 1]
      if byte == 0x0D || byte == 0x0A {
        contentEnd -= 1
      } else {
        break
      }
    }

    guard contentEnd >= endMarker.count else {
      return vcardData
    }

    let markerStart = contentEnd - endMarker.count
    if Array(bytes[markerStart..<contentEnd]) != endMarker {
      return vcardData
    }

    guard markerStart > 0 else {
      return vcardData
    }

    let precedingByte = bytes[markerStart - 1]
    guard precedingByte == 0x0A || precedingByte == 0x0D else {
      return vcardData
    }

    let photoLine = foldedPhotoPropertyData(for: photoData)
    var result = Data()
    result.reserveCapacity(vcardData.count + photoLine.count)
    result.append(contentsOf: bytes[0..<markerStart])
    result.append(photoLine)
    result.append(contentsOf: bytes[markerStart..<bytes.count])
    return result
  }

  private static func makeSanitizedExportContact(
    from source: CNContact
  ) -> CNContact {
    let mutable = makeFreshMutableContact(
      from: source,
      explicitImageData: nil,
      includeThumbnailFallback: false,
      includeImageData: false
    )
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

// MARK: - Session Undo History Sheet

struct UndoHistorySheet: View {
  let entries: [CleanupUndoEntry]
  let isBusy: Bool
  let onUndoMostRecent: () -> Void

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        if entries.isEmpty {
          Section {
            VStack(spacing: 10) {
              Image(systemName: "arrow.uturn.backward.circle")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

              Text("No Recent Actions")
                .font(.headline)

              Text(
                "Changes you apply during this session appear here so you can undo them step-by-step."
              )
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
          }
        } else {
          Section {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
              HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(Color.accentColor)
                  .frame(width: 28, height: 28)
                  .background(Color.accentColor.opacity(0.14), in: Circle())
                  .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                  Text(entry.title)
                    .font(.subheadline.weight(.semibold))

                  Text(entry.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if index == 0 {
                  Button("Undo") {
                    onUndoMostRecent()
                    dismiss()
                  }
                  .font(.caption.weight(.semibold))
                  .buttonStyle(.borderedProminent)
                  .buttonBorderShape(.capsule)
                  .disabled(isBusy)
                } else {
                  Text("Queued")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
              }
              .padding(.vertical, 2)
            }
          } header: {
            Text("Session History (\(entries.count))")
              .monospacedDigit()
          } footer: {
            Text(
              "Undo snapshots are kept strictly in memory while Clean Dial is open and are automatically cleared when the app closes."
            )
          }
        }
      }
      .listStyle(.insetGrouped)
      .navigationTitle("Session Undo")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
  }
}
