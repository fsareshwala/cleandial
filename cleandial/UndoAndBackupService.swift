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
        if let replacementActiveID = mapping[copy.activeContactIdentifier] {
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
          if let replacementActiveID = mapping[updatedAbsorbed.activeContactIdentifier] {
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
            neededIDs.insert(source.identifier)
          }

          if !neededIDs.isEmpty {
            chunkThumbnails = thumbnailProvider(neededIDs)
          }
        }

        var sanitizedBatch: [CNContact] = []
        sanitizedBatch.reserveCapacity(slice.count)
        var resolvedPhotos: [Data?] = []
        resolvedPhotos.reserveCapacity(slice.count)
        var hasAnyPhoto = false

        for source in slice {
          let sanitized = makeSanitizedExportContact(from: source)
          guard sanitized.areKeysAvailable([vcardRequired]) else {
            continue
          }

          let photoData = resolvedExportPhotoData(
            from: source,
            hydratedThumbnails: chunkThumbnails
          )
          if let photoData, !photoData.isEmpty {
            hasAnyPhoto = true
            resolvedPhotos.append(photoData)
          } else {
            resolvedPhotos.append(nil)
          }

          sanitizedBatch.append(sanitized)
        }

        if sanitizedBatch.isEmpty {
          return
        }

        let batchData = try CNContactVCardSerialization.data(with: sanitizedBatch)
        if !hasAnyPhoto {
          combinedData.append(batchData)
          return
        }

        if let spliced = splicingPhotos(resolvedPhotos, intoBatchedVCardData: batchData) {
          combinedData.append(spliced)
          return
        }

        // Defensive fallback if line-anchored END:VCARD count does not match sanitizedBatch.count.
        var photoFreeBatch: [CNContact] = []
        photoFreeBatch.reserveCapacity(sanitizedBatch.count)

        func flushPhotoFreeBatch() throws {
          guard !photoFreeBatch.isEmpty else {
            return
          }

          let freeData = try CNContactVCardSerialization.data(with: photoFreeBatch)
          combinedData.append(freeData)
          photoFreeBatch.removeAll(keepingCapacity: true)
        }

        for (index, sanitized) in sanitizedBatch.enumerated() {
          if let photoData = resolvedPhotos[index] {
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

  private static func resolvedExportPhotoData(
    from source: CNContact,
    hydratedThumbnails: [String: Data]
  ) -> Data? {
    if source.isKeyAvailable(CNContactThumbnailImageDataKey),
      let thumbnail = source.thumbnailImageData,
      !thumbnail.isEmpty
    {
      return thumbnail
    }

    if let hydrated = hydratedThumbnails[source.identifier], !hydrated.isEmpty {
      return hydrated
    }

    if source.isKeyAvailable(CNContactImageDataKey),
      let fullImage = source.imageData,
      !fullImage.isEmpty
    {
      return fullImage
    }

    return nil
  }

  private static func photoPropertyHeader(for photoData: Data) -> String {
    return photoData.withUnsafeBytes { rawBuffer -> String in
      let bytes = rawBuffer.bindMemory(to: UInt8.self)
      if bytes.count >= 3
        && bytes[0] == 0xFF
        && bytes[1] == 0xD8
        && bytes[2] == 0xFF
      {
        return "PHOTO;ENCODING=b;TYPE=JPEG:"
      }

      if bytes.count >= 8
        && bytes[0] == 0x89
        && bytes[1] == 0x50
        && bytes[2] == 0x4E
        && bytes[3] == 0x47
        && bytes[4] == 0x0D
        && bytes[5] == 0x0A
        && bytes[6] == 0x1A
        && bytes[7] == 0x0A
      {
        return "PHOTO;ENCODING=b;TYPE=PNG:"
      }

      return "PHOTO;ENCODING=b:"
    }
  }

  /// Computes the exact byte length of an RFC 2426 §2.6 75-byte-folded vCard 3.0 `PHOTO` property
  /// in O(1) without allocating base64 output.
  static func foldedPhotoPropertyByteCount(for photoData: Data, header: String) -> Int {
    let maxLineBytes = 75
    let headerCount = header.utf8.count
    if photoData.isEmpty {
      return headerCount + 2
    }

    let encodedCount = ((photoData.count + 2) / 3) * 4
    let firstChunkLimit = max(1, maxLineBytes - headerCount)
    let continuationLines: Int
    if encodedCount <= firstChunkLimit {
      continuationLines = 0
    } else {
      let continuationLimit = maxLineBytes - 1
      let remaining = encodedCount - firstChunkLimit
      continuationLines = (remaining + continuationLimit - 1) / continuationLimit
    }

    return headerCount + encodedCount + (continuationLines * 3) + 2
  }

  /// Appends an RFC 2426 vCard 3.0 `PHOTO` property folded at 75 ASCII bytes per line directly
  /// into `output`.
  private static func appendFoldedPhotoProperty(
    for photoData: Data,
    header: String,
    into output: inout Data
  ) {
    let maxLineBytes = 75
    let headerCount = header.utf8.count
    let crlfSpace: [UInt8] = [0x0D, 0x0A, 0x20]
    let crlf: [UInt8] = [0x0D, 0x0A]

    output.append(contentsOf: header.utf8)

    autoreleasepool {
      let encodedData = photoData.base64EncodedData()
      encodedData.withUnsafeBytes { rawBuffer in
        let bytes = rawBuffer.bindMemory(to: UInt8.self)
        guard let base = bytes.baseAddress, !bytes.isEmpty else {
          return
        }

        let firstChunkLimit = max(1, maxLineBytes - headerCount)
        let firstChunkEnd = min(bytes.count, firstChunkLimit)
        output.append(base, count: firstChunkEnd)

        var offset = firstChunkEnd
        let continuationLimit = maxLineBytes - 1
        while offset < bytes.count {
          let chunkEnd = min(bytes.count, offset + continuationLimit)
          output.append(contentsOf: crlfSpace)
          output.append(base + offset, count: chunkEnd - offset)
          offset = chunkEnd
        }
      }
    }

    output.append(contentsOf: crlf)
  }

  /// Formats an RFC 2426 vCard 3.0 `PHOTO` property folded at 75 ASCII bytes per line.
  static func foldedPhotoPropertyData(for photoData: Data) -> Data {
    let header = photoPropertyHeader(for: photoData)
    var output = Data()
    output.reserveCapacity(foldedPhotoPropertyByteCount(for: photoData, header: header))
    appendFoldedPhotoProperty(for: photoData, header: header, into: &output)
    return output
  }

  /// Finds byte offsets of line-anchored `END:VCARD` markers preceded by `\n` (covering `\r\n`
  /// and `\n`) and followed by `\r\n`, `\n`, or EOF.
  private static func endVCardLineStarts(in buffer: UnsafeBufferPointer<UInt8>) -> [Int] {
    guard let base = buffer.baseAddress else {
      return []
    }

    let count = buffer.count
    let markerCount = 9
    var positions: [Int] = []
    var searchStart = 0

    while searchStart < count {
      var newlineOffset = searchStart
      while newlineOffset < count && base[newlineOffset] != 0x0A {
        newlineOffset += 1
      }

      let candidateStart = newlineOffset + 1
      if candidateStart + markerCount > count {
        break
      }

      if base[candidateStart] == 0x45
        && base[candidateStart + 1] == 0x4E
        && base[candidateStart + 2] == 0x44
        && base[candidateStart + 3] == 0x3A
        && base[candidateStart + 4] == 0x56
        && base[candidateStart + 5] == 0x43
        && base[candidateStart + 6] == 0x41
        && base[candidateStart + 7] == 0x52
        && base[candidateStart + 8] == 0x44
      {
        let markerEnd = candidateStart + markerCount
        let hasValidTrailing: Bool
        if markerEnd == count {
          hasValidTrailing = true
        } else if base[markerEnd] == 0x0A {
          hasValidTrailing = true
        } else if base[markerEnd] == 0x0D
          && markerEnd + 1 < count
          && base[markerEnd + 1] == 0x0A
        {
          hasValidTrailing = true
        } else {
          hasValidTrailing = false
        }

        if hasValidTrailing {
          positions.append(candidateStart)
          searchStart = markerEnd
          continue
        }
      }

      searchStart = candidateStart
    }

    return positions
  }

  /// Splices folded vCard 3.0 `PHOTO` lines immediately before each corresponding line-anchored
  /// `END:VCARD` boundary in a batched vCard payload, returning `nil` if boundary count mismatches.
  static func splicingPhotos(_ photos: [Data?], intoBatchedVCardData vcardData: Data) -> Data? {
    return vcardData.withUnsafeBytes { rawBuffer -> Data? in
      let byteBuffer = rawBuffer.bindMemory(to: UInt8.self)
      guard let base = byteBuffer.baseAddress else {
        if photos.isEmpty {
          return vcardData
        } else {
          return nil
        }
      }

      let boundaries = endVCardLineStarts(in: byteBuffer)
      guard boundaries.count == photos.count else {
        return nil
      }

      var extraBytes = 0
      for photoData in photos {
        if let photoData, !photoData.isEmpty {
          let header = photoPropertyHeader(for: photoData)
          extraBytes += foldedPhotoPropertyByteCount(for: photoData, header: header)
        }
      }

      if extraBytes == 0 {
        return vcardData
      }

      var output = Data()
      output.reserveCapacity(byteBuffer.count + extraBytes)
      var cursor = 0

      for (index, boundary) in boundaries.enumerated() {
        if let photoData = photos[index], !photoData.isEmpty {
          let segmentLength = boundary - cursor
          if segmentLength > 0 {
            output.append(base + cursor, count: segmentLength)
          }

          let header = photoPropertyHeader(for: photoData)
          appendFoldedPhotoProperty(for: photoData, header: header, into: &output)
          cursor = boundary
        }
      }

      let remainingLength = byteBuffer.count - cursor
      if remainingLength > 0 {
        output.append(base + cursor, count: remainingLength)
      }

      return output
    }
  }

  /// Inserts a folded vCard 3.0 `PHOTO` line immediately before the closing `END:VCARD` line
  /// because `CNContactVCardSerialization.data(with:)` omits `PHOTO` on iOS 26.5.
  private static func embeddingPhoto(_ photoData: Data, inSingleVCardData vcardData: Data) -> Data {
    guard !photoData.isEmpty else {
      return vcardData
    }

    return splicingPhotos([photoData], intoBatchedVCardData: vcardData) ?? vcardData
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
