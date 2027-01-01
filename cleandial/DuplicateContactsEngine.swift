import Contacts
import CryptoKit
import Foundation
import PhoneNumberKit

// MARK: - Duplicate Models

enum DuplicateConfidence: Equatable, Sendable {
  case high
  case needsReview
}

struct DuplicateMergeCustomization: Equatable, Sendable {
  var preferredSurvivorID: String?
  var preferredNameSourceID: String?
  var preferredPhotoSourceID: String?
  var excludedPhoneKeys: Set<String> = []
  var excludedEmailKeys: Set<String> = []
  var excludedAddressKeys: Set<String> = []

  var isDefault: Bool {
    if preferredSurvivorID == nil
      && preferredNameSourceID == nil
      && preferredPhotoSourceID == nil
      && excludedPhoneKeys.isEmpty
      && excludedEmailKeys.isEmpty
      && excludedAddressKeys.isEmpty
    {
      return true
    } else {
      return false
    }
  }
}

struct MergedPreviewValue: Equatable, Identifiable, Sendable {
  let id: String
  let selectionKey: String
  let label: String
  let value: String
  let isNewlyCombined: Bool
  let isIncluded: Bool

  init(
    id: String,
    selectionKey: String? = nil,
    label: String,
    value: String,
    isNewlyCombined: Bool,
    isIncluded: Bool = true
  ) {
    self.id = id
    self.selectionKey = selectionKey ?? id
    self.label = label
    self.value = value
    self.isNewlyCombined = isNewlyCombined
    self.isIncluded = isIncluded
  }
}

struct DuplicateSourceCardSummary: Equatable, Identifiable, Sendable {
  let id: String
  let displayName: String
  let selectableName: String?
  let organizationSummary: String?
  let phoneSummaries: [String]
  let emailSummaries: [String]
  let addressSummaries: [String]
  let metadataBadges: [String]
  let hasPhoto: Bool
  let isPrimarySurvivor: Bool
}

struct MergedContactPreview: Equatable, Sendable {
  let displayName: String
  let automaticDisplayName: String
  let initials: String
  let avatarColorIndex: Int
  let organizationSummary: String?
  let phones: [MergedPreviewValue]
  let emails: [MergedPreviewValue]
  let addresses: [MergedPreviewValue]
  let birthdaySummary: String?
  let hasPhoto: Bool
  let extraFieldsCount: Int
  let conciseSummary: String
}

struct DuplicateGroup: Identifiable, @unchecked Sendable {
  let id: String
  let sourceContacts: [CNContact]
  let sourceSummaries: [DuplicateSourceCardSummary]
  let reason: String
  let confidence: DuplicateConfidence
  let mergedPreview: MergedContactPreview
  let mergeOperation: DuplicateMergeOperation
  var customization: DuplicateMergeCustomization
  var isChecked: Bool
  let ignoreSignature: String
  let confirmationSignature: String
  let hydratedThumbnailDigests: [String: String]

  init(
    id: String,
    sourceContacts: [CNContact],
    sourceSummaries: [DuplicateSourceCardSummary],
    reason: String,
    confidence: DuplicateConfidence,
    mergedPreview: MergedContactPreview,
    mergeOperation: DuplicateMergeOperation,
    customization: DuplicateMergeCustomization = DuplicateMergeCustomization(),
    isChecked: Bool,
    hydratedThumbnailDigests: [String: String] = [:]
  ) {
    self.id = id
    self.sourceContacts = sourceContacts
    self.sourceSummaries = sourceSummaries
    self.reason = reason
    self.confidence = confidence
    self.mergedPreview = mergedPreview
    self.mergeOperation = mergeOperation
    self.customization = customization
    self.isChecked = isChecked
    self.hydratedThumbnailDigests = hydratedThumbnailDigests

    let computedIgnoreSignature = Self.makeIgnoreSignature(from: sourceSummaries)
    self.ignoreSignature = computedIgnoreSignature
    self.confirmationSignature = Self.makeConfirmationSignature(
      ignoreSignature: computedIgnoreSignature,
      sourceContacts: sourceContacts,
      sourceSummaries: sourceSummaries,
      reason: reason,
      confidence: confidence,
      mergedPreview: mergedPreview,
      mergeOperation: mergeOperation,
      hydratedThumbnailDigests: hydratedThumbnailDigests
    )
  }

  var cardCount: Int {
    sourceContacts.count
  }

  var needsReview: Bool {
    if confidence == .needsReview {
      return true
    } else {
      return false
    }
  }

  var isReadyToMerge: Bool {
    if confidence == .high {
      return true
    } else {
      return false
    }
  }

  static func makeIgnoreSignature(from sourceSummaries: [DuplicateSourceCardSummary]) -> String {
    let parts = sourceSummaries.map { summary in
      "\(summary.id):\(summary.displayName):\(summary.phoneSummaries.joined(separator: ",")):\(summary.emailSummaries.joined(separator: ","))"
    }
    return parts.sorted().joined(separator: "|")
  }

  /// Computes the validation signature snapshotted when presenting a batch or single-group merge
  /// confirmation dialog so country re-evaluations, confidence downgrades, merge customizations, or
  /// external contact edits invalidate stale `DuplicateMergeOperation`s without altering
  /// country-independent `ignoreSignature` digests stored in `IgnoredSuggestionsStore`.
  static func makeConfirmationSignature(
    ignoreSignature: String,
    sourceContacts: [CNContact],
    sourceSummaries: [DuplicateSourceCardSummary],
    reason: String,
    confidence: DuplicateConfidence,
    mergedPreview: MergedContactPreview,
    mergeOperation: DuplicateMergeOperation,
    hydratedThumbnailDigests: [String: String] = [:]
  ) -> String {
    let confidenceToken: String
    switch confidence {
    case .high:
      confidenceToken = "high"
    case .needsReview:
      confidenceToken = "needsReview"
    }

    let sourcePart = sourceSummaries.map { summary in
      let phones = summary.phoneSummaries.joined(separator: ",")
      let emails = summary.emailSummaries.joined(separator: ",")
      let addresses = summary.addressSummaries.joined(separator: ",")
      let badges = summary.metadataBadges.joined(separator: ",")
      return
        "\(summary.id):\(summary.displayName):\(summary.organizationSummary ?? ""):\(phones):\(emails):\(addresses):\(badges):\(summary.isPrimarySurvivor)"
    }.sorted().joined(separator: "|")

    let previewPhones = mergedPreview.phones.map { item in
      "\(item.selectionKey):\(item.label):\(item.value):\(item.isIncluded)"
    }.joined(separator: ",")
    let previewEmails = mergedPreview.emails.map { item in
      "\(item.selectionKey):\(item.label):\(item.value):\(item.isIncluded)"
    }.joined(separator: ",")
    let previewAddresses = mergedPreview.addresses.map { item in
      "\(item.selectionKey):\(item.label):\(item.value):\(item.isIncluded)"
    }.joined(separator: ",")

    let survivor = mergeOperation.survivorMutableContact
    let survivorFingerprint = Self.completeContactFieldFingerprint(
      for: survivor,
      includeIdentifier: false,
      hydratedThumbnailDigest: hydratedThumbnailDigests[mergeOperation.survivorIdentifier]
    )
    let sourceFingerprints = sourceContacts.map { card in
      Self.completeContactFieldFingerprint(
        for: card,
        includeIdentifier: true,
        hydratedThumbnailDigest: hydratedThumbnailDigests[card.identifier]
      )
    }.sorted().joined(separator: "|")

    let absorbedIDs = mergeOperation.absorbedIdentifiers.sorted().joined(separator: ",")

    return [
      ignoreSignature,
      confidenceToken,
      reason,
      mergeOperation.survivorIdentifier,
      absorbedIDs,
      mergeOperation.photoDonorIdentifier ?? "",
      mergedPreview.displayName,
      mergedPreview.automaticDisplayName,
      mergedPreview.organizationSummary ?? "",
      mergedPreview.birthdaySummary ?? "",
      "\(mergedPreview.hasPhoto)",
      "\(mergedPreview.extraFieldsCount)",
      mergedPreview.conciseSummary,
      previewPhones,
      previewEmails,
      previewAddresses,
      survivorFingerprint,
      sourceFingerprints,
      sourcePart,
    ].joined(separator: "||")
  }

  fileprivate static func encodeConfirmationAtom(_ value: String) -> String {
    return "\(value.utf8.count):\(value)"
  }

  private static func confirmationSHA256Hex(for data: Data) -> String {
    return IgnoredSuggestionsStore.hexString(from: SHA256.hash(data: data))
  }

  /// Precomputes the exact confirmation-signature thumbnail token (`"<byteCount>:<sha256Hex>"`)
  /// so `DuplicateGroup` retains compact digests instead of raw thumbnail `Data` buffers.
  static func makeThumbnailDigest(for data: Data) -> String {
    return "\(data.count):\(confirmationSHA256Hex(for: data))"
  }

  static func makeThumbnailDigests(from hydratedThumbnails: [String: Data]) -> [String: String] {
    guard !hydratedThumbnails.isEmpty else {
      return [:]
    }

    var digests: [String: String] = [:]
    digests.reserveCapacity(hydratedThumbnails.count)
    for (identifier, data) in hydratedThumbnails where !data.isEmpty {
      digests[identifier] = makeThumbnailDigest(for: data)
    }

    return digests
  }

  private static func serializeBirthdayForConfirmation(_ components: DateComponents) -> String {
    let calendarID: String
    if let calendar = components.calendar {
      calendarID = String(describing: calendar.identifier)
    } else {
      calendarID = "nil"
    }

    let leap: String
    if components.isLeapMonth == true {
      leap = "leap"
    } else {
      leap = "std"
    }

    let era: String
    if IncompleteCardsEngine.hasDefinedDateComponent(components.era), let eraVal = components.era {
      era = "\(eraVal)"
    } else {
      era = ""
    }

    let year: String
    if IncompleteCardsEngine.hasDefinedDateComponent(components.year), let yearVal = components.year
    {
      year = "\(yearVal)"
    } else {
      year = ""
    }

    let month: String
    if IncompleteCardsEngine.hasDefinedDateComponent(components.month),
      let monthVal = components.month
    {
      month = "\(monthVal)"
    } else {
      month = ""
    }

    let day: String
    if IncompleteCardsEngine.hasDefinedDateComponent(components.day), let dayVal = components.day {
      day = "\(dayVal)"
    } else {
      day = ""
    }

    return "\(encodeConfirmationAtom(calendarID)),\(leap),\(era),\(year),\(month),\(day)"
  }

  private static let confirmationScalarFields: [
    (label: String, key: String, extractor: (CNContact) -> String)
  ] = [
    ("prefix", CNContactNamePrefixKey, { $0.namePrefix }),
    ("given", CNContactGivenNameKey, { $0.givenName }),
    ("middle", CNContactMiddleNameKey, { $0.middleName }),
    ("family", CNContactFamilyNameKey, { $0.familyName }),
    ("prevFamily", CNContactPreviousFamilyNameKey, { $0.previousFamilyName }),
    ("suffix", CNContactNameSuffixKey, { $0.nameSuffix }),
    ("nickname", CNContactNicknameKey, { $0.nickname }),
    ("phoneticGiven", CNContactPhoneticGivenNameKey, { $0.phoneticGivenName }),
    ("phoneticMiddle", CNContactPhoneticMiddleNameKey, { $0.phoneticMiddleName }),
    ("phoneticFamily", CNContactPhoneticFamilyNameKey, { $0.phoneticFamilyName }),
    ("org", CNContactOrganizationNameKey, { $0.organizationName }),
    ("phoneticOrg", CNContactPhoneticOrganizationNameKey, { $0.phoneticOrganizationName }),
    ("dept", CNContactDepartmentNameKey, { $0.departmentName }),
    ("job", CNContactJobTitleKey, { $0.jobTitle }),
  ]

  private static func completeContactFieldFingerprint(
    for contact: CNContact,
    includeIdentifier: Bool,
    hydratedThumbnailDigest: String? = nil
  ) -> String {
    var tokens: [String] = []
    if includeIdentifier {
      tokens.append("id=\(encodeConfirmationAtom(contact.identifier))")
    }

    if contact.isKeyAvailable(CNContactTypeKey) {
      switch contact.contactType {
      case .person:
        tokens.append("type=person")
      case .organization:
        tokens.append("type=org")
      @unknown default:
        tokens.append("type=\(contact.contactType.rawValue)")
      }
    }

    for field in confirmationScalarFields where contact.isKeyAvailable(field.key) {
      let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(field.extractor(contact))
      if !trimmed.isEmpty {
        tokens.append("\(field.label)=\(encodeConfirmationAtom(trimmed))")
      }
    }

    if contact.isKeyAvailable(CNContactBirthdayKey),
      let birthday = contact.birthday,
      IncompleteCardsEngine.isNonEmptyBirthdayComponents(birthday)
    {
      tokens.append("bday=\(serializeBirthdayForConfirmation(birthday))")
    }

    if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey),
      let altBirthday = contact.nonGregorianBirthday,
      IncompleteCardsEngine.isNonEmptyBirthdayComponents(altBirthday)
    {
      tokens.append("altBday=\(serializeBirthdayForConfirmation(altBirthday))")
    }

    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for entry in contact.phoneNumbers {
        let trimmedPhone = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.stringValue)
        if !trimmedPhone.isEmpty {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          tokens.append(
            "phone=\(encodeConfirmationAtom(label)),\(encodeConfirmationAtom(trimmedPhone))"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        let cleanedEmail = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
        if !cleanedEmail.isEmpty {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          tokens.append(
            "email=\(encodeConfirmationAtom(label)),\(encodeConfirmationAtom(cleanedEmail))"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactPostalAddressesKey) {
      for entry in contact.postalAddresses {
        let addr = entry.value
        let subfields = [
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.street),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.subLocality),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.city),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.subAdministrativeArea),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.state),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.postalCode),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.country),
          CountryCodeResolver.trimInvisibleAndWhitespace(addr.isoCountryCode),
        ]
        let hasNonEmptySubfield = subfields.contains { field in
          if field.isEmpty {
            return false
          } else {
            return true
          }
        }

        if hasNonEmptySubfield {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let encodedSubfields = subfields
            .map { encodeConfirmationAtom($0) }
            .joined(separator: ",")
          tokens.append("postal=\(encodeConfirmationAtom(label)),\(encodedSubfields)")
        }
      }
    }

    if contact.isKeyAvailable(CNContactUrlAddressesKey) {
      for entry in contact.urlAddresses {
        let rawURL = String(entry.value)
        if CountryCodeResolver.canonicalNonEmptyURLKey(rawURL) != nil {
          let cleanedURL = CountryCodeResolver.cleanEmailOrURLString(rawURL)
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          tokens.append(
            "url=\(encodeConfirmationAtom(label)),\(encodeConfirmationAtom(cleanedURL))"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactSocialProfilesKey) {
      for entry in contact.socialProfiles {
        let profile = entry.value
        if IncompleteCardsEngine.isNonEmptySocialProfile(profile) {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let service = CountryCodeResolver.trimInvisibleAndWhitespace(profile.service)
          let username = CountryCodeResolver.trimInvisibleAndWhitespace(profile.username)
          let urlString = CountryCodeResolver.cleanEmailOrURLString(profile.urlString)
          let userIdentifier = CountryCodeResolver.trimInvisibleAndWhitespace(
            profile.userIdentifier
          )
          let encodedParts = [label, service, username, urlString, userIdentifier]
            .map { encodeConfirmationAtom($0) }
            .joined(separator: ",")
          tokens.append("social=\(encodedParts)")
        }
      }
    }

    if contact.isKeyAvailable(CNContactInstantMessageAddressesKey) {
      for entry in contact.instantMessageAddresses {
        let im = entry.value
        if IncompleteCardsEngine.isNonEmptyInstantMessage(im) {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let service = CountryCodeResolver.trimInvisibleAndWhitespace(im.service)
          let username = CountryCodeResolver.trimInvisibleAndWhitespace(im.username)
          let encodedParts = [label, service, username]
            .map { encodeConfirmationAtom($0) }
            .joined(separator: ",")
          tokens.append("im=\(encodedParts)")
        }
      }
    }

    if contact.isKeyAvailable(CNContactRelationsKey) {
      for entry in contact.contactRelations {
        if IncompleteCardsEngine.isNonEmptyContactRelation(entry.value) {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let name = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.name)
          tokens.append(
            "rel=\(encodeConfirmationAtom(label)),\(encodeConfirmationAtom(name))"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactDatesKey) {
      for entry in contact.dates {
        let dateValue = entry.value
        if dateValue.year != NSDateComponentUndefined
          || dateValue.month != NSDateComponentUndefined
          || dateValue.day != NSDateComponentUndefined
        {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let calendarID: String
          if let calendar = dateValue.calendar {
            calendarID = String(describing: calendar.identifier)
          } else {
            calendarID = "nil"
          }

          let leap: String
          if dateValue.isLeapMonth {
            leap = "leap"
          } else {
            leap = "std"
          }

          let era: String
          if dateValue.era != NSDateComponentUndefined {
            era = "\(dateValue.era)"
          } else {
            era = ""
          }

          let year: String
          if dateValue.year != NSDateComponentUndefined {
            year = "\(dateValue.year)"
          } else {
            year = ""
          }

          let month: String
          if dateValue.month != NSDateComponentUndefined {
            month = "\(dateValue.month)"
          } else {
            month = ""
          }

          let day: String
          if dateValue.day != NSDateComponentUndefined {
            day = "\(dateValue.day)"
          } else {
            day = ""
          }

          tokens.append(
            "date=\(encodeConfirmationAtom(label)),\(encodeConfirmationAtom(calendarID)),\(leap),\(era),\(year),\(month),\(day)"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactImageDataAvailableKey) && contact.imageDataAvailable {
      tokens.append("imgAvail=1")
    }

    let resolvedThumbnailDigest: String?
    if contact.isKeyAvailable(CNContactThumbnailImageDataKey),
      let thumbnailData = contact.thumbnailImageData,
      !thumbnailData.isEmpty
    {
      resolvedThumbnailDigest = makeThumbnailDigest(for: thumbnailData)
    } else if let hydratedThumbnailDigest, !hydratedThumbnailDigest.isEmpty {
      resolvedThumbnailDigest = hydratedThumbnailDigest
    } else {
      resolvedThumbnailDigest = nil
    }

    if let resolvedThumbnailDigest {
      tokens.append("thumb=\(resolvedThumbnailDigest)")
    }

    if contact.isKeyAvailable(CNContactImageDataKey),
      let imageData = contact.imageData,
      !imageData.isEmpty
    {
      tokens.append("img=\(imageData.count):\(confirmationSHA256Hex(for: imageData))")
    }

    return tokens.joined(separator: ";")
  }

  /// Returns a copy of `customization` whose winner overrides and exclusion sets match the live
  /// `sourceSummaries` and `mergedPreview` state so UI mutations never retain stale survivor,
  /// name, or photo source IDs or resurrect safeguard-cleared exclusion keys.
  func synchronizedCustomization() -> DuplicateMergeCustomization {
    var synced = customization
    let validCardIDs = Set(sourceSummaries.map(\.id)).union(sourceContacts.map(\.identifier))
    if let preferredSurvivor = synced.preferredSurvivorID,
      !validCardIDs.contains(preferredSurvivor)
    {
      synced.preferredSurvivorID = nil
    }

    var distinctNames: Set<String> = []
    var namedCardIDs: Set<String> = []
    for summary in sourceSummaries {
      if let rawName = summary.selectableName {
        let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(rawName)
        if !trimmed.isEmpty {
          distinctNames.insert(trimmed)
          namedCardIDs.insert(summary.id)
        }
      }
    }

    if distinctNames.count < 2 {
      synced.preferredNameSourceID = nil
    } else if let preferredName = synced.preferredNameSourceID,
      !namedCardIDs.contains(preferredName)
    {
      synced.preferredNameSourceID = nil
    }

    let photoCardIDs = Set(
      sourceSummaries.compactMap { summary in
        if summary.hasPhoto {
          return summary.id
        } else {
          return nil
        }
      }
    )
    if photoCardIDs.count < 2 {
      synced.preferredPhotoSourceID = nil
    } else if let preferredPhoto = synced.preferredPhotoSourceID,
      !photoCardIDs.contains(preferredPhoto)
    {
      synced.preferredPhotoSourceID = nil
    }

    synced.excludedPhoneKeys = Set(
      mergedPreview.phones.compactMap { item in
        if item.isIncluded {
          return nil
        } else {
          return item.selectionKey
        }
      }
    )
    synced.excludedEmailKeys = Set(
      mergedPreview.emails.compactMap { item in
        if item.isIncluded {
          return nil
        } else {
          return item.selectionKey
        }
      }
    )
    synced.excludedAddressKeys = Set(
      mergedPreview.addresses.compactMap { item in
        if item.isIncluded {
          return nil
        } else {
          return item.selectionKey
        }
      }
    )
    return synced
  }
}

// MARK: - Duplicate Detector & Non-Destructive Merger

enum DuplicateDetector {
  /// Maximum bucket size evaluated pairwise to guard against degenerate blank/company buckets.
  private static let maxBucketSize = 80

  static func detectGroups(
    from rawContacts: [CNContact],
    defaultRegionCode: String = PhoneNumberUtility.defaultRegionCode(),
    pinnedRegionCodes: [String] = [],
    countryProfile: AddressBookCountryProfile = .empty,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    scanCache: ContactScanCache? = nil,
    thumbnailDataProvider: ((Set<String>) -> [String: Data])? = nil,
    thumbnailDigestProvider: ((Set<String>) -> [String: String])? = nil
  ) -> [DuplicateGroup] {
    // 1. Deduplicate CNContact references by identifier (since multi-number contacts stream N rows).
    var uniqueContacts: [CNContact] = []
    var seenIdentifiers: Set<String> = []
    for contact in rawContacts {
      if !seenIdentifiers.contains(contact.identifier) {
        seenIdentifiers.insert(contact.identifier)
        uniqueContacts.append(contact)
      }
    }

    guard uniqueContacts.count >= 2 else {
      return []
    }

    let normalizedDefault = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)

    let activeCache: ContactScanCache?
    if let scanCache,
      scanCache.matches(defaultRegionCode: normalizedDefault, pinnedRegionCodes: pinnedRegionCodes)
    {
      activeCache = scanCache
    } else {
      activeCache = nil
    }

    // 2. Build O(n) fingerprints and inverted-index hash buckets.
    var fingerprints: [ContactFingerprint] = []
    fingerprints.reserveCapacity(uniqueContacts.count)
    var phoneBuckets: [String: [Int]] = [:]
    phoneBuckets.reserveCapacity(uniqueContacts.count)
    var emailBuckets: [String: [Int]] = [:]
    var fullNameBuckets: [String: [Int]] = [:]
    var orgOnlyBuckets: [String: [Int]] = [:]
    var phoneticFullNameBuckets: [String: [Int]] = [:]
    var phoneticOrgOnlyBuckets: [String: [Int]] = [:]

    for (index, contact) in uniqueContacts.enumerated() {
      let fp = makeFingerprint(
        for: contact,
        defaultRegionCode: normalizedDefault,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: activeCache,
        onPhoneBucketKey: { phoneKey in
          phoneBuckets[phoneKey, default: []].append(index)
        }
      )
      fingerprints.append(fp)

      for emailKey in fp.canonicalEmails {
        emailBuckets[emailKey, default: []].append(index)
      }

      if isOrganizationPrimaryCard(fp) {
        if fp.foldedOrgName.count >= 2 {
          orgOnlyBuckets[fp.foldedOrgName, default: []].append(index)
        } else if fp.foldedOrgName.isEmpty && fp.foldedPhoneticOrgName.count >= 2 {
          phoneticOrgOnlyBuckets[fp.foldedPhoneticOrgName, default: []].append(index)
        }
      } else if fp.foldedPersonFullName.count >= 2 {
        let nameBucketKey: String
        if fp.givenFolded.isEmpty && !fp.familyFolded.isEmpty
          && !fp.foldedPersonFullName.contains(" ")
        {
          nameBucketKey = "family:\(fp.foldedPersonFullName)"
        } else if !fp.givenFolded.isEmpty && fp.familyFolded.isEmpty
          && !fp.foldedPersonFullName.contains(" ")
        {
          nameBucketKey = "given:\(fp.foldedPersonFullName)"
        } else {
          nameBucketKey = fp.foldedPersonFullName
        }

        fullNameBuckets[nameBucketKey, default: []].append(index)
      } else if !hasPrimaryStructuredPersonOrNickname(fp)
        && fp.foldedOrgName.isEmpty
        && fp.previousFamilyFolded.count >= 2
      {
        fullNameBuckets["prevfamily:\(fp.previousFamilyFolded)", default: []].append(index)
      } else if !hasPrimaryIdentity(fp) {
        if isPhoneticOrgOnlyCard(fp) {
          if fp.foldedPhoneticOrgName.count >= 2 {
            phoneticOrgOnlyBuckets[fp.foldedPhoneticOrgName, default: []].append(index)
          }
        } else if fp.foldedPhoneticPersonFullName.count >= 2 {
          let phoneticBucketKey: String
          if fp.phoneticGivenFolded.isEmpty && !fp.phoneticFamilyFolded.isEmpty
            && !fp.foldedPhoneticPersonFullName.contains(" ")
          {
            phoneticBucketKey = "family:\(fp.foldedPhoneticPersonFullName)"
          } else if !fp.phoneticGivenFolded.isEmpty && fp.phoneticFamilyFolded.isEmpty
            && !fp.foldedPhoneticPersonFullName.contains(" ")
          {
            phoneticBucketKey = "given:\(fp.foldedPhoneticPersonFullName)"
          } else {
            phoneticBucketKey = fp.foldedPhoneticPersonFullName
          }

          phoneticFullNameBuckets[phoneticBucketKey, default: []].append(index)
        }
      }
    }

    // 3. Collect unique candidate pairs across buckets in O(n) average time.
    var candidatePairs: Set<PairKey> = []
    func collectPairs(from buckets: [String: [Int]]) {
      for indices in buckets.values {
        guard indices.count >= 2 && indices.count <= maxBucketSize else {
          continue
        }

        for a in 0..<indices.count {
          for b in (a + 1)..<indices.count {
            candidatePairs.insert(PairKey(indices[a], indices[b]))
          }
        }
      }
    }

    collectPairs(from: phoneBuckets)
    collectPairs(from: emailBuckets)
    collectPairs(from: fullNameBuckets)
    collectPairs(from: orgOnlyBuckets)
    collectPairs(from: phoneticFullNameBuckets)
    collectPairs(from: phoneticOrgOnlyBuckets)

    guard !candidatePairs.isEmpty else {
      return []
    }

    // 4. Evaluate candidate pairs and merge connected components via two-phase Union-Find so
    // name-only Needs Review collisions never pollute high-confidence shared-phone/email clusters.
    var candidateEdges: [MatchedEdge] = []
    for pair in candidatePairs.sorted(by: { lhs, rhs in
      if lhs.low != rhs.low {
        return lhs.low < rhs.low
      }

      return lhs.high < rhs.high
    }) {
      if let edge = evaluatePair(
        lowIndex: pair.low,
        highIndex: pair.high,
        fpA: fingerprints[pair.low],
        fpB: fingerprints[pair.high]
      ) {
        candidateEdges.append(edge)
      }
    }

    guard !candidateEdges.isEmpty else {
      return []
    }

    var unionFind = UnionFind(count: uniqueContacts.count)
    var matchedEdges: [MatchedEdge] = []

    for edge in candidateEdges where edge.confidence == .high {
      unionFind.unite(edge.lowIndex, edge.highIndex)
      matchedEdges.append(edge)
    }

    var highComponentSizes: [Int: Int] = [:]
    for index in 0..<uniqueContacts.count {
      let root = unionFind.find(index)
      highComponentSizes[root, default: 0] += 1
    }

    for (root, count) in highComponentSizes where count >= 2 {
      unionFind.markHighCluster(for: root)
    }

    for edge in candidateEdges where edge.confidence == .needsReview {
      let rootLow = unionFind.find(edge.lowIndex)
      let rootHigh = unionFind.find(edge.highIndex)
      if rootLow != rootHigh
        && (unionFind.isHighCluster(rootLow) || unionFind.isHighCluster(rootHigh))
      {
        continue
      }

      unionFind.unite(edge.lowIndex, edge.highIndex)
      matchedEdges.append(edge)
    }

    var membersByRoot: [Int: [Int]] = [:]
    for index in 0..<uniqueContacts.count {
      let root = unionFind.find(index)
      membersByRoot[root, default: []].append(index)
    }

    var edgesByRoot: [Int: [MatchedEdge]] = [:]
    for edge in matchedEdges {
      let root = unionFind.find(edge.lowIndex)
      edgesByRoot[root, default: []].append(edge)
    }

    // 5. Lazily fetch thumbnails only for detected duplicate source cards that need them and
    // precompute compact digests so raw thumbnail Data is never retained on DuplicateGroups.
    var hydratedThumbnailDigests: [String: String] = [:]
    if thumbnailDigestProvider != nil || thumbnailDataProvider != nil {
      var neededIDs: Set<String> = []
      for (_, memberIndices) in membersByRoot where memberIndices.count >= 2 {
        for memberIndex in memberIndices {
          let card = uniqueContacts[memberIndex]
          if ContactStoreService.needsThumbnailFetch(for: card) {
            neededIDs.insert(card.identifier)
          }
        }
      }

      if !neededIDs.isEmpty {
        if let thumbnailDigestProvider {
          hydratedThumbnailDigests = thumbnailDigestProvider(neededIDs)
        } else if let thumbnailDataProvider {
          let hydratedThumbnails = thumbnailDataProvider(neededIDs)
          hydratedThumbnailDigests = DuplicateGroup.makeThumbnailDigests(from: hydratedThumbnails)
        }
      }
    }

    // 6. Build one DuplicateGroup per multi-card component.
    var groups: [DuplicateGroup] = []
    for (root, memberIndices) in membersByRoot {
      guard memberIndices.count >= 2 else {
        continue
      }

      let componentEdges = edgesByRoot[root] ?? []
      let (confidence, primaryReason) = classifyComponent(
        memberIndices: memberIndices,
        edges: componentEdges,
        fingerprints: fingerprints
      )

      let memberContacts = memberIndices.map { uniqueContacts[$0] }
      var precomputedPhoneRecords: [String: [DuplicateDetector.NormalizedPhoneRecord?]] = [:]
      precomputedPhoneRecords.reserveCapacity(memberIndices.count)
      for memberIndex in memberIndices {
        precomputedPhoneRecords[uniqueContacts[memberIndex].identifier] =
          fingerprints[memberIndex].phoneRecordsByIndex
      }

      let groupThumbnailDigests = ContactMerger.sliceHydratedThumbnailDigests(
        hydratedThumbnailDigests,
        for: memberContacts
      )
      let group = ContactMerger.makeDuplicateGroup(
        from: memberContacts,
        reason: primaryReason,
        confidence: confidence,
        defaultRegionCode: normalizedDefault,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: activeCache,
        hydratedThumbnailDigests: groupThumbnailDigests,
        precomputedPhoneRecordsByContactID: precomputedPhoneRecords
      )
      groups.append(group)
    }

    groups.sort { lhs, rhs in
      let cmp = lhs.mergedPreview.displayName.localizedCaseInsensitiveCompare(
        rhs.mergedPreview.displayName
      )
      if cmp != .orderedSame {
        return cmp == .orderedAscending
      }

      return lhs.id < rhs.id
    }

    return groups
  }

  // MARK: - Fingerprinting & Pair Classification

  struct CandidateE164Set: Hashable, ExpressibleByArrayLiteral {
    private enum Storage: Hashable {
      case empty
      case single(String)
      case multiple(Set<String>)
    }

    private let storage: Storage

    static let empty = CandidateE164Set(storage: .empty)

    private init(storage: Storage) {
      self.storage = storage
    }

    static func single(_ value: String) -> CandidateE164Set {
      return CandidateE164Set(storage: .single(value))
    }

    init(arrayLiteral elements: String...) {
      self.init(elements)
    }

    init(_ set: Set<String>) {
      if set.isEmpty {
        self.storage = .empty
      } else if set.count == 1, let only = set.first {
        self.storage = .single(only)
      } else {
        self.storage = .multiple(set)
      }
    }

    init<S: Sequence>(_ elements: S) where S.Element == String {
      var first: String?
      var set: Set<String>?
      for element in elements {
        if let existingFirst = first {
          if element == existingFirst {
            continue
          }

          if set != nil {
            set?.insert(element)
          } else {
            set = [existingFirst, element]
          }
        } else {
          first = element
        }
      }

      if let set {
        self.storage = .multiple(set)
      } else if let first {
        self.storage = .single(first)
      } else {
        self.storage = .empty
      }
    }

    var isEmpty: Bool {
      switch storage {
      case .empty:
        return true
      case .single, .multiple:
        return false
      }
    }

    var count: Int {
      switch storage {
      case .empty:
        return 0
      case .single:
        return 1
      case .multiple(let set):
        return set.count
      }
    }

    func contains(_ member: String) -> Bool {
      switch storage {
      case .empty:
        return false
      case .single(let value):
        if value == member {
          return true
        } else {
          return false
        }
      case .multiple(let set):
        return set.contains(member)
      }
    }

    func isDisjoint(with other: CandidateE164Set) -> Bool {
      switch (storage, other.storage) {
      case (.empty, _), (_, .empty):
        return true
      case (.single(let lhs), .single(let rhs)):
        if lhs == rhs {
          return false
        } else {
          return true
        }
      case (.single(let lhs), .multiple(let rhsSet)):
        if rhsSet.contains(lhs) {
          return false
        } else {
          return true
        }
      case (.multiple(let lhsSet), .single(let rhs)):
        if lhsSet.contains(rhs) {
          return false
        } else {
          return true
        }
      case (.multiple(let lhsSet), .multiple(let rhsSet)):
        return lhsSet.isDisjoint(with: rhsSet)
      }
    }
  }

  struct NormalizedPhoneRecord: Hashable {
    let dedupKey: String
    let e164Base: String?
    let candidateE164s: CandidateE164Set
    let nationalDigits: String?
    let extensionDigits: String
    let hasExplicitPlus: Bool
    let isLocalMissingAreaCode: Bool

    init(
      dedupKey: String,
      e164Base: String?,
      candidateE164s: CandidateE164Set,
      nationalDigits: String?,
      extensionDigits: String,
      hasExplicitPlus: Bool,
      isLocalMissingAreaCode: Bool = false
    ) {
      self.dedupKey = dedupKey
      self.e164Base = e164Base
      self.candidateE164s = candidateE164s
      self.nationalDigits = nationalDigits
      self.extensionDigits = extensionDigits
      self.hasExplicitPlus = hasExplicitPlus
      self.isLocalMissingAreaCode = isLocalMissingAreaCode
    }
  }

  fileprivate struct BirthdayFingerprint: Equatable {
    let calendarIdentifier: Calendar.Identifier?
    let isLeapMonth: Bool
    let era: Int?
    let year: Int?
    let month: Int?
    let day: Int?
  }

  fileprivate struct ContactFingerprint {
    let prefixFolded: String
    let givenFolded: String
    let givenWordSegments: [String]
    let middleFolded: String
    let familyFolded: String
    let familyWordSegments: [String]
    let previousFamilyFolded: String
    let suffixFolded: String
    let nicknameFolded: String
    let foldedPersonFullName: String
    let foldedOrgName: String
    let phoneticGivenFolded: String
    let phoneticMiddleFolded: String
    let phoneticFamilyFolded: String
    let foldedPhoneticPersonFullName: String
    let foldedPhoneticOrgName: String
    let isOrganizationCard: Bool
    let birthday: BirthdayFingerprint?
    let nonGregorianBirthday: BirthdayFingerprint?
    let phones: [NormalizedPhoneRecord]
    let phoneRecordsByIndex: [NormalizedPhoneRecord?]
    let canonicalPhones: Set<String>
    let canonicalEmails: Set<String>
  }

  private struct PairKey: Hashable {
    let low: Int
    let high: Int

    init(_ a: Int, _ b: Int) {
      if a <= b {
        self.low = a
        self.high = b
      } else {
        self.low = b
        self.high = a
      }
    }
  }

  private struct MatchedEdge {
    let lowIndex: Int
    let highIndex: Int
    let confidence: DuplicateConfidence
    let priority: Int
    let reason: String
    let sharesContactPoint: Bool
  }

  private enum NameCompatibility {
    case bothEmpty
    case oneEmpty
    case exact
    case compatibleSubsetOrInitial
    case organizationAndPerson
    case distinctNames
  }

  enum PhoneMatchKind {
    case none
    case extensionMismatch
    case ambiguousNationalMatch
    case matched
  }

  fileprivate static func makeFingerprint(
    for contact: CNContact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache? = nil,
    onPhoneBucketKey: ((String) -> Void)? = nil
  ) -> ContactFingerprint {
    let prefix = foldAlreadyCleanedToken(
      safeString(contact, key: CNContactNamePrefixKey) { $0.namePrefix }
    )
    let rawGiven = safeString(contact, key: CNContactGivenNameKey) { $0.givenName }
    let rawFamily = safeString(contact, key: CNContactFamilyNameKey) { $0.familyName }
    let given = foldAlreadyCleanedToken(rawGiven)
    let givenWordSegments = foldedPersonWordSegments(in: rawGiven, folded: given)
    let middle = foldAlreadyCleanedToken(
      safeString(contact, key: CNContactMiddleNameKey) { $0.middleName }
    )
    let family = foldAlreadyCleanedToken(rawFamily)
    let familyWordSegments = foldedPersonWordSegments(in: rawFamily, folded: family)
    let previousFamily = foldAlreadyCleanedToken(
      safeString(contact, key: CNContactPreviousFamilyNameKey) { $0.previousFamilyName }
    )
    let suffix = foldAlreadyCleanedToken(
      safeString(contact, key: CNContactNameSuffixKey) { $0.nameSuffix }
    )
    let nickname = foldAlreadyCleanedToken(
      safeString(contact, key: CNContactNicknameKey) { $0.nickname }
    )
    let org = foldAlreadyCleanedToken(
      safeString(contact, key: CNContactOrganizationNameKey) { $0.organizationName }
    )
    let phoneticGiven = foldAlreadyCleanedPhoneticToken(
      safeString(contact, key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
    )
    let phoneticMiddle = foldAlreadyCleanedPhoneticToken(
      safeString(contact, key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
    )
    let phoneticFamily = foldAlreadyCleanedPhoneticToken(
      safeString(contact, key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
    )
    let phoneticOrg = foldAlreadyCleanedPhoneticToken(
      safeString(contact, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
    )
    let isOrgCard: Bool
    if contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization {
      isOrgCard = true
    } else {
      isOrgCard = false
    }

    let birthday: BirthdayFingerprint?
    if contact.isKeyAvailable(CNContactBirthdayKey) {
      birthday = makeBirthdayFingerprint(
        from: contact.birthday,
        defaultCalendar: .gregorian
      )
    } else {
      birthday = nil
    }

    let nonGregorianBirthday: BirthdayFingerprint?
    if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey) {
      nonGregorianBirthday = makeBirthdayFingerprint(
        from: contact.nonGregorianBirthday,
        defaultCalendar: nil
      )
    } else {
      nonGregorianBirthday = nil
    }

    let personTokens = [given, family].filter { part in
      if part.isEmpty {
        return false
      } else {
        return true
      }
    }
    let foldedPersonFullName = personTokens.joined(separator: " ")

    let phoneticPersonTokens = [phoneticGiven, phoneticFamily].filter { part in
      if part.isEmpty {
        return false
      } else {
        return true
      }
    }
    let foldedPhoneticPersonFullName = phoneticPersonTokens.joined(separator: " ")

    var phones: [NormalizedPhoneRecord] = []
    var phoneRecordsByIndex: [NormalizedPhoneRecord?] = []
    var canonicalPhones: Set<String> = []

    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      let phoneNumbers = contact.phoneNumbers
      if phoneNumbers.count == 1 {
        let entry = phoneNumbers[0]
        let record = canonicalPhoneKeys(
          rawPhone: entry.value.stringValue,
          on: contact,
          labeledPhone: entry,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile,
          phoneNumberUtility: phoneNumberUtility,
          scanCache: scanCache,
          onBucketKey: onPhoneBucketKey
        )
        phoneRecordsByIndex.append(record)
        if let record {
          phones.append(record)
          canonicalPhones.insert(record.dedupKey)
        }
      } else if phoneNumbers.count > 1 {
        phones.reserveCapacity(phoneNumbers.count)
        phoneRecordsByIndex.reserveCapacity(phoneNumbers.count)
        var seenPhoneBucketKeys: Set<String> = []
        for entry in phoneNumbers {
          let record: NormalizedPhoneRecord?
          if let onPhoneBucketKey {
            record = canonicalPhoneKeys(
              rawPhone: entry.value.stringValue,
              on: contact,
              labeledPhone: entry,
              defaultRegionCode: defaultRegionCode,
              pinnedRegionCodes: pinnedRegionCodes,
              countryProfile: countryProfile,
              phoneNumberUtility: phoneNumberUtility,
              scanCache: scanCache,
              onBucketKey: { bucketKey in
                if seenPhoneBucketKeys.insert(bucketKey).inserted {
                  onPhoneBucketKey(bucketKey)
                }
              }
            )
          } else {
            record = canonicalPhoneKeys(
              rawPhone: entry.value.stringValue,
              on: contact,
              labeledPhone: entry,
              defaultRegionCode: defaultRegionCode,
              pinnedRegionCodes: pinnedRegionCodes,
              countryProfile: countryProfile,
              phoneNumberUtility: phoneNumberUtility,
              scanCache: scanCache
            )
          }

          phoneRecordsByIndex.append(record)
          if let record {
            phones.append(record)
            canonicalPhones.insert(record.dedupKey)
          }
        }
      }
    }

    var canonicalEmails: Set<String> = []
    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        let cleaned = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
          .lowercased()
        if !cleaned.isEmpty {
          canonicalEmails.insert(cleaned)
        }
      }
    }

    return ContactFingerprint(
      prefixFolded: prefix,
      givenFolded: given,
      givenWordSegments: givenWordSegments,
      middleFolded: middle,
      familyFolded: family,
      familyWordSegments: familyWordSegments,
      previousFamilyFolded: previousFamily,
      suffixFolded: suffix,
      nicknameFolded: nickname,
      foldedPersonFullName: foldedPersonFullName,
      foldedOrgName: org,
      phoneticGivenFolded: phoneticGiven,
      phoneticMiddleFolded: phoneticMiddle,
      phoneticFamilyFolded: phoneticFamily,
      foldedPhoneticPersonFullName: foldedPhoneticPersonFullName,
      foldedPhoneticOrgName: phoneticOrg,
      isOrganizationCard: isOrgCard,
      birthday: birthday,
      nonGregorianBirthday: nonGregorianBirthday,
      phones: phones,
      phoneRecordsByIndex: phoneRecordsByIndex,
      canonicalPhones: canonicalPhones,
      canonicalEmails: canonicalEmails
    )
  }

  fileprivate static func canonicalPhoneKeys(
    rawPhone: String,
    on deviceContact: CNContact,
    labeledPhone: CNLabeledValue<CNPhoneNumber>,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache? = nil,
    onBucketKey: ((String) -> Void)? = nil
  ) -> NormalizedPhoneRecord? {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(rawPhone)
    guard !sanitized.isEmpty else {
      return nil
    }

    let splitExt = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
    let explicitExt = splitExt.extensionDigits ?? ""
    let safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    let phoneID = "\(deviceContact.identifier):\(labeledPhone.identifier)"
    let hasExplicitPlus = CountryCodeResolver.hasExplicitPlusPrefix(sanitized: sanitized)

    if hasExplicitPlus {
      let cachedParsed: PhoneNumber?
      let cachedE164: String?
      if let scanCache {
        let entry = scanCache.explicitPlusParse(
          phoneID: phoneID,
          sanitized: sanitized,
          normalizedParseInput: CountryCodeResolver.normalizeExtensionForParsing(
            sanitized,
            phoneNumberUtility: phoneNumberUtility
          ),
          safeRegion: safeRegion,
          phoneNumberUtility: phoneNumberUtility
        )
        cachedParsed = entry.parsedIgnoreTypeTrue
        cachedE164 = entry.e164
      } else if !CountryCodeResolver.hasUnsupportedPhoneCharacters(
        inSanitized: sanitized,
        body: splitExt.body
      ),
        let parsed = try? phoneNumberUtility.parse(
          CountryCodeResolver.normalizeExtensionForParsing(
            sanitized,
            phoneNumberUtility: phoneNumberUtility
          ),
          withRegion: safeRegion,
          ignoreType: true
        ),
        CountryCodeResolver.isValidExplicitPlusParse(
          parsed,
          forSanitized: sanitized,
          phoneNumberUtility: phoneNumberUtility
        )
      {
        cachedParsed = parsed
        cachedE164 = phoneNumberUtility.format(parsed, toType: .e164)
      } else {
        cachedParsed = nil
        cachedE164 = nil
      }

      if let parsed = cachedParsed, let e164 = cachedE164 {
        let ext = parsed.numberExtension ?? explicitExt
        if let onBucketKey {
          onBucketKey("e164:\(e164)")
        }

        let national = parsed.adjustedNationalNumber()
        let nationalOpt: String?
        if national.count >= 8 {
          if let onBucketKey {
            onBucketKey("nat:\(national)")
          }

          nationalOpt = national
        } else {
          nationalOpt = nil
        }

        let record = NormalizedPhoneRecord(
          dedupKey: "\(e164)#ext:\(ext)",
          e164Base: e164,
          candidateE164s: .single(e164),
          nationalDigits: nationalOpt,
          extensionDigits: ext,
          hasExplicitPlus: true
        )
        return record
      }
    }

    let resolvedResult: CountryCodeResolution?
    let cachedName: String?
    if let scanCache, let hit = scanCache.cachedResolution(for: phoneID) {
      resolvedResult = hit
      cachedName = scanCache.displayName(for: deviceContact)
    } else {
      let identity: Contact.PrecomputedIdentity?
      if let scanCache {
        let resolvedName = scanCache.displayName(for: deviceContact)
        cachedName = resolvedName
        identity = Contact.PrecomputedIdentity(
          name: resolvedName,
          initials: "",
          avatarColorIndex: 0
        )
      } else {
        cachedName = nil
        identity = nil
      }

      let tempContact = Contact(
        deviceContact: deviceContact,
        devicePhoneNumber: labeledPhone,
        defaultRegionCode: safeRegion,
        phoneNumberUtility: phoneNumberUtility,
        precomputedIdentity: identity,
        parseNonExplicitNumbers: false
      )
      resolvedResult = CountryCodeResolver.resolve(
        for: tempContact,
        defaultRegionCode: safeRegion,
        pinnedRegionCodes: pinnedRegionCodes,
        profile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: scanCache
      )
    }

    if let resolution = resolvedResult {
      let parsed = resolution.selectedCandidate.parsedPhoneNumber
      let e164 = resolution.selectedCandidate.e164
      let ext = parsed.numberExtension ?? explicitExt
      let isHighConfidence = resolution.confidence == .high

      var firstCandidateE164: String?
      var secondCandidateE164: String?
      var multiCandidateE164Set: Set<String>?
      let needsCandidateSet = !isHighConfidence
      let needsBucketEmit = onBucketKey != nil
      if needsCandidateSet || needsBucketEmit {
        for candidate in resolution.candidates {
          let candidateE164 = candidate.e164
          if let first = firstCandidateE164 {
            if candidateE164 == first {
              continue
            }

            if let second = secondCandidateE164 {
              if candidateE164 == second {
                continue
              }

              if multiCandidateE164Set != nil {
                if multiCandidateE164Set?.insert(candidateE164).inserted == true {
                  if let onBucketKey {
                    onBucketKey("e164:\(candidateE164)")
                  }
                }
              } else {
                var set = Set<String>(minimumCapacity: resolution.candidates.count)
                set.insert(first)
                set.insert(second)
                set.insert(candidateE164)
                multiCandidateE164Set = set
                if let onBucketKey {
                  onBucketKey("e164:\(candidateE164)")
                }
              }
            } else {
              secondCandidateE164 = candidateE164
              if let onBucketKey {
                onBucketKey("e164:\(candidateE164)")
              }
            }
          } else {
            firstCandidateE164 = candidateE164
            if let onBucketKey {
              onBucketKey("e164:\(candidateE164)")
            }
          }
        }
      }

      let national = parsed.adjustedNationalNumber()
      let nationalOpt: String?
      if national.count >= 8 {
        if let onBucketKey {
          onBucketKey("nat:\(national)")
        }

        nationalOpt = national
      } else {
        nationalOpt = nil
      }

      if isHighConfidence {
        let record = NormalizedPhoneRecord(
          dedupKey: "\(e164)#ext:\(ext)",
          e164Base: e164,
          candidateE164s: .single(e164),
          nationalDigits: nationalOpt,
          extensionDigits: ext,
          hasExplicitPlus: false
        )
        return record
      }

      let candidateE164s: CandidateE164Set
      if let multiCandidateE164Set {
        candidateE164s = CandidateE164Set(multiCandidateE164Set)
      } else if let first = firstCandidateE164, let second = secondCandidateE164 {
        candidateE164s = CandidateE164Set([first, second])
      } else if let first = firstCandidateE164 {
        candidateE164s = .single(first)
      } else {
        candidateE164s = .empty
      }

      let rawBodyDigits = CountryCodeResolver.extractASCIIPhoneDigits(fromBody: splitExt.body)
      let nameForHints =
        cachedName ?? Contact.resolvedIdentityName(for: deviceContact) ?? "Unknown name"
      let contactHints = CountryCodeResolver.extractContactHintRegions(
        for: deviceContact,
        contactName: nameForHints,
        profile: countryProfile,
        scanCache: scanCache
      )
      let matchingRegions = Set(resolution.candidates.map(\.regionCode))
      let isLocalOnly = CountryCodeResolver.isLocalOnlyLengthMissingAreaCode(
        digitCount: rawBodyDigits.count,
        hasLeadingZero: rawBodyDigits.hasPrefix("0"),
        defaultRegionCode: safeRegion,
        rawPhoneInput: sanitized,
        contactHints: contactHints,
        matchingCandidateRegions: matchingRegions,
        phoneNumberUtility: phoneNumberUtility
      )
      let record = NormalizedPhoneRecord(
        dedupKey: "nat:\(national)#ext:\(ext)",
        e164Base: nil,
        candidateE164s: candidateE164s,
        nationalDigits: nationalOpt,
        extensionDigits: ext,
        hasExplicitPlus: false,
        isLocalMissingAreaCode: isLocalOnly
      )
      return record
    }

    let asciiDigits = extractDigitsOnly(from: splitExt.body)
    let hasNonZeroDigit = asciiDigits.contains { digit in
      if digit == "0" {
        return false
      } else {
        return true
      }
    }
    if asciiDigits.count >= 7
      && hasNonZeroDigit
      && !CountryCodeResolver.hasUnsupportedPhoneCharacters(
        inSanitized: sanitized,
        body: splitExt.body
      )
    {
      let hasPlus = hasExplicitPlus
      let rawBucket: String
      if hasPlus {
        rawBucket = "raw:+\(asciiDigits)"
      } else {
        rawBucket = "raw:\(asciiDigits)"
      }

      let fallbackKey = "\(rawBucket)#ext:\(explicitExt)"
      if let onBucketKey {
        onBucketKey(rawBucket)
      }

      let nationalOpt: String?
      if asciiDigits.count >= 8 && !hasPlus {
        if let onBucketKey {
          onBucketKey("nat:\(asciiDigits)")
        }

        nationalOpt = asciiDigits
      } else {
        nationalOpt = nil
      }

      let record = NormalizedPhoneRecord(
        dedupKey: fallbackKey,
        e164Base: nil,
        candidateE164s: .empty,
        nationalDigits: nationalOpt,
        extensionDigits: explicitExt,
        hasExplicitPlus: hasPlus
      )
      return record
    }

    return nil
  }

  static func comparePhoneLists(
    _ listA: [NormalizedPhoneRecord],
    _ listB: [NormalizedPhoneRecord]
  ) -> PhoneMatchKind {
    var sawExtensionMismatch = false
    var sawAmbiguousNationalMatch = false
    for pA in listA {
      for pB in listB {
        if let eA = pA.e164Base, let eB = pB.e164Base {
          if eA == eB {
            if pA.extensionDigits == pB.extensionDigits {
              return .matched
            }

            if pA.extensionDigits.isEmpty || pB.extensionDigits.isEmpty {
              sawExtensionMismatch = true
            }
          }

          continue
        }

        if pA.e164Base == nil && pB.e164Base == nil && pA.dedupKey == pB.dedupKey {
          if !pA.candidateE164s.isEmpty
            && !pB.candidateE164s.isEmpty
            && pA.candidateE164s.isDisjoint(with: pB.candidateE164s)
          {
            continue
          }

          if pA.isLocalMissingAreaCode
            || pB.isLocalMissingAreaCode
            || pA.candidateE164s.count > 1
            || pB.candidateE164s.count > 1
          {
            sawAmbiguousNationalMatch = true
            continue
          }

          return .matched
        }

        if !pA.hasExplicitPlus || !pB.hasExplicitPlus {
          if let eA = pA.e164Base, pB.e164Base == nil, pB.candidateE164s.contains(eA) {
            if pA.extensionDigits == pB.extensionDigits {
              sawAmbiguousNationalMatch = true
            } else if pA.extensionDigits.isEmpty || pB.extensionDigits.isEmpty {
              sawExtensionMismatch = true
            }

            continue
          }

          if let eB = pB.e164Base, pA.e164Base == nil, pA.candidateE164s.contains(eB) {
            if pA.extensionDigits == pB.extensionDigits {
              sawAmbiguousNationalMatch = true
            } else if pA.extensionDigits.isEmpty || pB.extensionDigits.isEmpty {
              sawExtensionMismatch = true
            }

            continue
          }

          if let nA = pA.nationalDigits, let nB = pB.nationalDigits, nA == nB {
            if !pA.candidateE164s.isEmpty
              && !pB.candidateE164s.isEmpty
              && pA.candidateE164s.isDisjoint(with: pB.candidateE164s)
            {
              continue
            }

            if let eA = pA.e164Base,
              !pB.candidateE164s.isEmpty,
              !pB.candidateE164s.contains(eA)
            {
              continue
            }

            if let eB = pB.e164Base,
              !pA.candidateE164s.isEmpty,
              !pA.candidateE164s.contains(eB)
            {
              continue
            }

            if pA.extensionDigits == pB.extensionDigits {
              sawAmbiguousNationalMatch = true
            } else if pA.extensionDigits.isEmpty || pB.extensionDigits.isEmpty {
              sawExtensionMismatch = true
            }
          }
        }
      }
    }

    if sawAmbiguousNationalMatch {
      return .ambiguousNationalMatch
    }

    if sawExtensionMismatch {
      return .extensionMismatch
    }

    return .none
  }

  fileprivate static func effectiveBirthdayEra(
    for components: DateComponents,
    resolvedCalendar: Calendar.Identifier?
  ) -> Int? {
    if let era = components.era, era != NSDateComponentUndefined {
      return era
    }

    if let year = components.year,
      year != NSDateComponentUndefined,
      resolvedCalendar == .gregorian || resolvedCalendar == .iso8601
    {
      return 1
    }

    return nil
  }

  private static func makeBirthdayFingerprint(
    from components: DateComponents?,
    defaultCalendar: Calendar.Identifier?
  ) -> BirthdayFingerprint? {
    guard
      let components,
      IncompleteCardsEngine.isNonEmptyBirthdayComponents(components)
    else {
      return nil
    }

    let resolvedCalendar = components.calendar?.identifier ?? defaultCalendar
    let isLeap = components.isLeapMonth ?? false

    let validYear: Int?
    if let year = components.year, year != NSDateComponentUndefined {
      validYear = year
    } else {
      validYear = nil
    }

    let validMonth: Int?
    if let month = components.month, month != NSDateComponentUndefined {
      validMonth = month
    } else {
      validMonth = nil
    }

    let validDay: Int?
    if let day = components.day, day != NSDateComponentUndefined {
      validDay = day
    } else {
      validDay = nil
    }

    let validEra = effectiveBirthdayEra(
      for: components,
      resolvedCalendar: resolvedCalendar
    )

    return BirthdayFingerprint(
      calendarIdentifier: resolvedCalendar,
      isLeapMonth: isLeap,
      era: validEra,
      year: validYear,
      month: validMonth,
      day: validDay
    )
  }

  private static func birthdaysConflict(
    _ a: BirthdayFingerprint?,
    _ b: BirthdayFingerprint?
  ) -> Bool {
    guard let a, let b else {
      return false
    }

    if a.calendarIdentifier != b.calendarIdentifier {
      return true
    }

    if a.isLeapMonth != b.isLeapMonth {
      return true
    }

    if let monthA = a.month, let monthB = b.month, monthA != monthB {
      return true
    }

    if let dayA = a.day, let dayB = b.day, dayA != dayB {
      return true
    }

    if let yearA = a.year, let yearB = b.year, yearA != yearB {
      return true
    }

    if let eraA = a.era, let eraB = b.era, eraA != eraB {
      return true
    }

    return false
  }

  private static func hasBirthdayConflict(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> Bool {
    if birthdaysConflict(a.birthday, b.birthday) {
      return true
    }

    if birthdaysConflict(a.nonGregorianBirthday, b.nonGregorianBirthday) {
      return true
    }

    return false
  }

  private static func evaluatePair(
    lowIndex: Int,
    highIndex: Int,
    fpA: ContactFingerprint,
    fpB: ContactFingerprint
  ) -> MatchedEdge? {
    let phoneMatch = comparePhoneLists(fpA.phones, fpB.phones)
    let sharesEmail = !fpA.canonicalEmails.isDisjoint(with: fpB.canonicalEmails)
    let nameCompat = compareNames(fpA, fpB)
    let birthdayConflict = hasBirthdayConflict(fpA, fpB)

    // 1. Exact duplicate card (same non-empty name and identical non-empty phone/email sets).
    let hasAnyContactPoint = !fpA.canonicalPhones.isEmpty || !fpA.canonicalEmails.isEmpty
    if nameCompat == .exact
      && hasAnyContactPoint
      && !birthdayConflict
      && fpA.canonicalPhones == fpB.canonicalPhones
      && fpA.canonicalEmails == fpB.canonicalEmails
      && (fpA.canonicalPhones.isEmpty || phoneMatch == .matched)
    {
      return MatchedEdge(
        lowIndex: lowIndex,
        highIndex: highIndex,
        confidence: .high,
        priority: 100,
        reason: "Exact duplicate card",
        sharesContactPoint: true
      )
    }

    // 2. Shared phone number.
    if phoneMatch == .matched {
      if birthdayConflict {
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 42,
          reason: "Shared phone, different birthdays",
          sharesContactPoint: true
        )
      }

      switch nameCompat {
      case .exact, .compatibleSubsetOrInitial, .oneEmpty, .bothEmpty:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .high,
          priority: 90,
          reason: "Same phone number",
          sharesContactPoint: true
        )
      case .organizationAndPerson:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 45,
          reason: "Shared phone, business & person",
          sharesContactPoint: true
        )
      case .distinctNames:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 40,
          reason: "Shared phone, different names",
          sharesContactPoint: true
        )
      }
    } else if phoneMatch == .extensionMismatch {
      return MatchedEdge(
        lowIndex: lowIndex,
        highIndex: highIndex,
        confidence: .needsReview,
        priority: 44,
        reason: "Main number & extension — verify same person",
        sharesContactPoint: true
      )
    }

    // 3. Shared email address.
    if sharesEmail {
      if birthdayConflict {
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 38,
          reason: "Shared email, different birthdays",
          sharesContactPoint: true
        )
      }

      switch nameCompat {
      case .exact, .compatibleSubsetOrInitial, .oneEmpty, .bothEmpty:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .high,
          priority: 85,
          reason: "Same email address",
          sharesContactPoint: true
        )
      case .organizationAndPerson:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 37,
          reason: "Shared email, business & person",
          sharesContactPoint: true
        )
      case .distinctNames:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 35,
          reason: "Shared email, different names",
          sharesContactPoint: true
        )
      }
    }

    // 4. Ambiguous bare national digits matching an explicit-country-code phone, or exact same full
    // name (or org-only name) with no shared phone or email -> Needs Review!
    if phoneMatch == .ambiguousNationalMatch {
      return MatchedEdge(
        lowIndex: lowIndex,
        highIndex: highIndex,
        confidence: .needsReview,
        priority: 46,
        reason: "Matching digits, ambiguous country code",
        sharesContactPoint: true
      )
    }

    if nameCompat == .exact {
      return MatchedEdge(
        lowIndex: lowIndex,
        highIndex: highIndex,
        confidence: .needsReview,
        priority: 50,
        reason: "Same name — verify same person",
        sharesContactPoint: false
      )
    }

    return nil
  }

  private static func middleNamesConflict(_ middleA: String, _ middleB: String) -> Bool {
    if middleA.isEmpty || middleB.isEmpty || middleA == middleB {
      return false
    }

    if canMatchAsAlphabeticPrefix(middleA, middleB) {
      return false
    }

    return true
  }

  private static func hasPrimaryStructuredPersonOrNickname(_ fp: ContactFingerprint) -> Bool {
    if !fp.foldedPersonFullName.isEmpty
      || !fp.middleFolded.isEmpty
      || !fp.prefixFolded.isEmpty
      || !fp.suffixFolded.isEmpty
      || !fp.nicknameFolded.isEmpty
    {
      return true
    } else {
      return false
    }
  }

  private static func hasPrimaryPersonIdentity(_ fp: ContactFingerprint) -> Bool {
    if hasPrimaryStructuredPersonOrNickname(fp) || !fp.previousFamilyFolded.isEmpty {
      return true
    } else {
      return false
    }
  }

  private static func hasPrimaryIdentity(_ fp: ContactFingerprint) -> Bool {
    if hasPrimaryPersonIdentity(fp) || !fp.foldedOrgName.isEmpty {
      return true
    } else {
      return false
    }
  }

  private static func hasPhoneticPersonIdentity(_ fp: ContactFingerprint) -> Bool {
    if !fp.foldedPhoneticPersonFullName.isEmpty || !fp.phoneticMiddleFolded.isEmpty {
      return true
    } else {
      return false
    }
  }

  private static func hasPhoneticIdentity(_ fp: ContactFingerprint) -> Bool {
    if hasPhoneticPersonIdentity(fp) || !fp.foldedPhoneticOrgName.isEmpty {
      return true
    } else {
      return false
    }
  }

  private static func isPhoneticOrgOnlyCard(_ fp: ContactFingerprint) -> Bool {
    guard !hasPrimaryIdentity(fp) && !fp.foldedPhoneticOrgName.isEmpty else {
      return false
    }

    if fp.isOrganizationCard || !hasPhoneticPersonIdentity(fp) {
      return true
    } else {
      return false
    }
  }

  private static func isOrganizationPrimaryCard(_ fp: ContactFingerprint) -> Bool {
    if fp.isOrganizationCard
      && (!fp.foldedOrgName.isEmpty || !fp.foldedPhoneticOrgName.isEmpty)
    {
      return true
    }

    if !hasPrimaryStructuredPersonOrNickname(fp) && !fp.foldedOrgName.isEmpty {
      return true
    }

    if isPhoneticOrgOnlyCard(fp) {
      return true
    }

    return false
  }

  private static func withoutOrganizationIdentity(_ fp: ContactFingerprint) -> ContactFingerprint {
    return ContactFingerprint(
      prefixFolded: fp.prefixFolded,
      givenFolded: fp.givenFolded,
      givenWordSegments: fp.givenWordSegments,
      middleFolded: fp.middleFolded,
      familyFolded: fp.familyFolded,
      familyWordSegments: fp.familyWordSegments,
      previousFamilyFolded: fp.previousFamilyFolded,
      suffixFolded: fp.suffixFolded,
      nicknameFolded: fp.nicknameFolded,
      foldedPersonFullName: fp.foldedPersonFullName,
      foldedOrgName: "",
      phoneticGivenFolded: fp.phoneticGivenFolded,
      phoneticMiddleFolded: fp.phoneticMiddleFolded,
      phoneticFamilyFolded: fp.phoneticFamilyFolded,
      foldedPhoneticPersonFullName: fp.foldedPhoneticPersonFullName,
      foldedPhoneticOrgName: "",
      isOrganizationCard: false,
      birthday: fp.birthday,
      nonGregorianBirthday: fp.nonGregorianBirthday,
      phones: fp.phones,
      phoneRecordsByIndex: fp.phoneRecordsByIndex,
      canonicalPhones: fp.canonicalPhones,
      canonicalEmails: fp.canonicalEmails
    )
  }

  private static func compareOrganizationPrimaryCards(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> NameCompatibility {
    let aHasContactPerson = hasPrimaryPersonIdentity(a) || hasPhoneticPersonIdentity(a)
    let bHasContactPerson = hasPrimaryPersonIdentity(b) || hasPhoneticPersonIdentity(b)

    if !a.foldedOrgName.isEmpty && !b.foldedOrgName.isEmpty {
      if a.foldedOrgName != b.foldedOrgName {
        return .distinctNames
      }

      if !a.foldedPhoneticOrgName.isEmpty
        && !b.foldedPhoneticOrgName.isEmpty
        && a.foldedPhoneticOrgName != b.foldedPhoneticOrgName
      {
        return .distinctNames
      }

      if aHasContactPerson && bHasContactPerson {
        let personCompat = compareNames(
          withoutOrganizationIdentity(a),
          withoutOrganizationIdentity(b)
        )
        if personCompat == .distinctNames {
          return .distinctNames
        }

        if personCompat == .compatibleSubsetOrInitial {
          return .compatibleSubsetOrInitial
        }
      }

      return .exact
    }

    if !a.foldedOrgName.isEmpty || !b.foldedOrgName.isEmpty {
      let primaryOrg: ContactFingerprint
      let phoneticOrg: ContactFingerprint
      if !a.foldedOrgName.isEmpty {
        primaryOrg = a
        phoneticOrg = b
      } else {
        primaryOrg = b
        phoneticOrg = a
      }

      guard
        !primaryOrg.foldedPhoneticOrgName.isEmpty,
        primaryOrg.foldedPhoneticOrgName == phoneticOrg.foldedPhoneticOrgName
      else {
        return .distinctNames
      }

      if aHasContactPerson && bHasContactPerson {
        let personCompat = compareNames(
          withoutOrganizationIdentity(primaryOrg),
          withoutOrganizationIdentity(phoneticOrg)
        )
        if personCompat == .distinctNames {
          return .distinctNames
        }
      }

      return .compatibleSubsetOrInitial
    }

    if a.foldedPhoneticOrgName != b.foldedPhoneticOrgName {
      return .distinctNames
    }

    if aHasContactPerson && bHasContactPerson {
      let personCompat = compareNames(
        withoutOrganizationIdentity(a),
        withoutOrganizationIdentity(b)
      )
      if personCompat == .distinctNames {
        return .distinctNames
      }

      if personCompat == .compatibleSubsetOrInitial {
        return .compatibleSubsetOrInitial
      }
    }

    return .exact
  }

  private static func phoneticPersonReadingsConflict(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> Bool {
    if !a.phoneticFamilyFolded.isEmpty
      && !b.phoneticFamilyFolded.isEmpty
      && a.phoneticFamilyFolded != b.phoneticFamilyFolded
    {
      return true
    }

    if !a.phoneticGivenFolded.isEmpty
      && !b.phoneticGivenFolded.isEmpty
      && a.phoneticGivenFolded != b.phoneticGivenFolded
    {
      return true
    }

    if !a.phoneticMiddleFolded.isEmpty
      && !b.phoneticMiddleFolded.isEmpty
      && a.phoneticMiddleFolded != b.phoneticMiddleFolded
    {
      return true
    }

    return false
  }

  private static func hasUnverifiedOrphanPhoneticPersonComponent(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> Bool {
    if a.givenFolded.isEmpty
      && !a.phoneticGivenFolded.isEmpty
      && !b.givenFolded.isEmpty
      && b.phoneticGivenFolded != a.phoneticGivenFolded
    {
      return true
    }

    if b.givenFolded.isEmpty
      && !b.phoneticGivenFolded.isEmpty
      && !a.givenFolded.isEmpty
      && a.phoneticGivenFolded != b.phoneticGivenFolded
    {
      return true
    }

    if a.familyFolded.isEmpty
      && !a.phoneticFamilyFolded.isEmpty
      && !b.familyFolded.isEmpty
      && b.phoneticFamilyFolded != a.phoneticFamilyFolded
    {
      return true
    }

    if b.familyFolded.isEmpty
      && !b.phoneticFamilyFolded.isEmpty
      && !a.familyFolded.isEmpty
      && a.phoneticFamilyFolded != b.phoneticFamilyFolded
    {
      return true
    }

    if a.middleFolded.isEmpty
      && !a.phoneticMiddleFolded.isEmpty
      && !b.middleFolded.isEmpty
      && b.phoneticMiddleFolded != a.phoneticMiddleFolded
    {
      return true
    }

    if b.middleFolded.isEmpty
      && !b.phoneticMiddleFolded.isEmpty
      && !a.middleFolded.isEmpty
      && a.phoneticMiddleFolded != b.phoneticMiddleFolded
    {
      return true
    }

    return false
  }

  private static func comparePhoneticOnlyPersons(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> NameCompatibility {
    let aIsGivenOnly = !a.phoneticGivenFolded.isEmpty && a.phoneticFamilyFolded.isEmpty
    let bIsGivenOnly = !b.phoneticGivenFolded.isEmpty && b.phoneticFamilyFolded.isEmpty
    let aIsFamilyOnly = a.phoneticGivenFolded.isEmpty && !a.phoneticFamilyFolded.isEmpty
    let bIsFamilyOnly = b.phoneticGivenFolded.isEmpty && !b.phoneticFamilyFolded.isEmpty
    if (aIsGivenOnly && bIsFamilyOnly) || (aIsFamilyOnly && bIsGivenOnly) {
      return .distinctNames
    }

    if !a.foldedPhoneticPersonFullName.isEmpty
      && a.foldedPhoneticPersonFullName == b.foldedPhoneticPersonFullName
    {
      let aHasBoth = !a.phoneticGivenFolded.isEmpty && !a.phoneticFamilyFolded.isEmpty
      let bHasBoth = !b.phoneticGivenFolded.isEmpty && !b.phoneticFamilyFolded.isEmpty
      if aHasBoth != bHasBoth {
        if !a.phoneticMiddleFolded.isEmpty
          && !b.phoneticMiddleFolded.isEmpty
          && a.phoneticMiddleFolded != b.phoneticMiddleFolded
        {
          return .distinctNames
        }

        let singleField: String
        let splitGiven: String
        let splitFamily: String
        if aHasBoth {
          if bIsGivenOnly {
            singleField = b.phoneticGivenFolded
          } else {
            singleField = b.phoneticFamilyFolded
          }

          splitGiven = a.phoneticGivenFolded
          splitFamily = a.phoneticFamilyFolded
        } else {
          if aIsGivenOnly {
            singleField = a.phoneticGivenFolded
          } else {
            singleField = a.phoneticFamilyFolded
          }

          splitGiven = b.phoneticGivenFolded
          splitFamily = b.phoneticFamilyFolded
        }

        let segments = singleField.split(separator: " ").map(String.init)
        if canSplitWordSegments(segments, intoGiven: splitGiven, andFamily: splitFamily) {
          return .exact
        } else {
          return .distinctNames
        }
      }
    }

    if phoneticPersonReadingsConflict(a, b) {
      return .distinctNames
    }

    if !a.foldedPhoneticPersonFullName.isEmpty
      && a.foldedPhoneticPersonFullName == b.foldedPhoneticPersonFullName
    {
      return .exact
    }

    if a.foldedPhoneticPersonFullName.isEmpty
      && b.foldedPhoneticPersonFullName.isEmpty
      && !a.phoneticMiddleFolded.isEmpty
      && a.phoneticMiddleFolded == b.phoneticMiddleFolded
    {
      return .exact
    }

    if !a.phoneticFamilyFolded.isEmpty
      && a.phoneticFamilyFolded == b.phoneticFamilyFolded
      && (a.phoneticGivenFolded.isEmpty || b.phoneticGivenFolded.isEmpty)
    {
      return .compatibleSubsetOrInitial
    }

    if !a.phoneticGivenFolded.isEmpty
      && a.phoneticGivenFolded == b.phoneticGivenFolded
      && (a.phoneticFamilyFolded.isEmpty || b.phoneticFamilyFolded.isEmpty)
    {
      return .compatibleSubsetOrInitial
    }

    return .distinctNames
  }

  private static func comparePrimaryAgainstPhoneticOnly(
    primary: ContactFingerprint,
    phoneticOnly: ContactFingerprint
  ) -> NameCompatibility {
    let primaryIsOrg =
      isOrganizationPrimaryCard(primary)
      || (!hasPrimaryPersonIdentity(primary) && primary.isOrganizationCard)
    let phoneticIsOrg = isPhoneticOrgOnlyCard(phoneticOnly)
    if primaryIsOrg != phoneticIsOrg {
      return .organizationAndPerson
    }

    if primaryIsOrg && phoneticIsOrg {
      if !primary.foldedPhoneticOrgName.isEmpty
        && primary.foldedPhoneticOrgName == phoneticOnly.foldedPhoneticOrgName
      {
        return .compatibleSubsetOrInitial
      }

      return .distinctNames
    }

    if phoneticPersonReadingsConflict(primary, phoneticOnly) {
      return .distinctNames
    }

    if !phoneticOnly.phoneticGivenFolded.isEmpty
      && primary.phoneticGivenFolded != phoneticOnly.phoneticGivenFolded
    {
      return .distinctNames
    }

    if !phoneticOnly.phoneticMiddleFolded.isEmpty
      && primary.phoneticMiddleFolded != phoneticOnly.phoneticMiddleFolded
    {
      return .distinctNames
    }

    if !phoneticOnly.phoneticFamilyFolded.isEmpty
      && primary.phoneticFamilyFolded != phoneticOnly.phoneticFamilyFolded
    {
      return .distinctNames
    }

    if !phoneticOnly.foldedPhoneticOrgName.isEmpty
      && primary.foldedPhoneticOrgName != phoneticOnly.foldedPhoneticOrgName
    {
      return .distinctNames
    }

    return .compatibleSubsetOrInitial
  }

  private static func canSplitWordSegments(
    _ segments: [String],
    intoGiven expectedGiven: String,
    andFamily expectedFamily: String
  ) -> Bool {
    guard segments.count >= 2 && !expectedGiven.isEmpty && !expectedFamily.isEmpty else {
      return false
    }

    for splitIndex in 1..<segments.count {
      let prefixGiven = segments[..<splitIndex].joined(separator: " ")
      let suffixFamily = segments[splitIndex...].joined(separator: " ")
      if prefixGiven == expectedGiven && suffixFamily == expectedFamily {
        return true
      }
    }

    return false
  }

  private static func compareNames(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> NameCompatibility {
    let aIsOrgPrimary = isOrganizationPrimaryCard(a)
    let bIsOrgPrimary = isOrganizationPrimaryCard(b)
    if aIsOrgPrimary && bIsOrgPrimary {
      return compareOrganizationPrimaryCards(a, b)
    }

    if aIsOrgPrimary != bIsOrgPrimary {
      let orgCard: ContactFingerprint
      let otherCard: ContactFingerprint
      if aIsOrgPrimary {
        orgCard = a
        otherCard = b
      } else {
        orgCard = b
        otherCard = a
      }

      if !hasPrimaryIdentity(otherCard) && !hasPhoneticIdentity(otherCard) {
        return .oneEmpty
      }

      if !hasPrimaryPersonIdentity(otherCard) && !hasPhoneticPersonIdentity(otherCard) {
        return compareOrganizationPrimaryCards(orgCard, otherCard)
      }

      return .organizationAndPerson
    }

    let aHasPrimary = hasPrimaryIdentity(a)
    let bHasPrimary = hasPrimaryIdentity(b)
    let aHasPhonetic = hasPhoneticIdentity(a)
    let bHasPhonetic = hasPhoneticIdentity(b)

    if !aHasPrimary && !bHasPrimary {
      if !aHasPhonetic && !bHasPhonetic {
        return .bothEmpty
      }

      if !aHasPhonetic || !bHasPhonetic {
        if !aHasPhonetic && a.isOrganizationCard && !isPhoneticOrgOnlyCard(b) {
          return .organizationAndPerson
        }

        if !bHasPhonetic && b.isOrganizationCard && !isPhoneticOrgOnlyCard(a) {
          return .organizationAndPerson
        }

        return .oneEmpty
      }

      if isPhoneticOrgOnlyCard(a) && isPhoneticOrgOnlyCard(b) {
        if a.foldedPhoneticOrgName == b.foldedPhoneticOrgName {
          return .exact
        } else {
          return .distinctNames
        }
      }

      if isPhoneticOrgOnlyCard(a) || isPhoneticOrgOnlyCard(b) {
        return .organizationAndPerson
      }

      return comparePhoneticOnlyPersons(a, b)
    }

    if aHasPrimary && !bHasPrimary && bHasPhonetic {
      return comparePrimaryAgainstPhoneticOnly(primary: a, phoneticOnly: b)
    }

    if !aHasPrimary && aHasPhonetic && bHasPrimary {
      return comparePrimaryAgainstPhoneticOnly(primary: b, phoneticOnly: a)
    }

    if !aHasPrimary || !bHasPrimary {
      let emptyCard: ContactFingerprint
      let namedCard: ContactFingerprint
      if !aHasPrimary {
        emptyCard = a
        namedCard = b
      } else {
        emptyCard = b
        namedCard = a
      }

      if emptyCard.isOrganizationCard && hasPrimaryPersonIdentity(namedCard) {
        return .organizationAndPerson
      }

      return .oneEmpty
    }

    let aHasAnyPerson = hasPrimaryPersonIdentity(a)
    let bHasAnyPerson = hasPrimaryPersonIdentity(b)

    if !aHasAnyPerson && !bHasAnyPerson {
      if !a.foldedPhoneticOrgName.isEmpty
        && !b.foldedPhoneticOrgName.isEmpty
        && a.foldedPhoneticOrgName != b.foldedPhoneticOrgName
      {
        return .distinctNames
      }

      if a.foldedOrgName == b.foldedOrgName {
        return .exact
      } else {
        return .distinctNames
      }
    }

    if aHasAnyPerson != bHasAnyPerson {
      return .organizationAndPerson
    }

    if !a.prefixFolded.isEmpty && !b.prefixFolded.isEmpty && a.prefixFolded != b.prefixFolded {
      return .distinctNames
    }

    if !a.nicknameFolded.isEmpty && !b.nicknameFolded.isEmpty
      && a.nicknameFolded != b.nicknameFolded
    {
      return .distinctNames
    }

    if !a.previousFamilyFolded.isEmpty
      && !b.previousFamilyFolded.isEmpty
      && a.previousFamilyFolded != b.previousFamilyFolded
    {
      return .distinctNames
    }

    if middleNamesConflict(a.middleFolded, b.middleFolded) {
      return .distinctNames
    }

    // Any suffix mismatch (including one-sided suffixes like "Robert Smith" vs "Robert Smith Jr."
    // or conflicting suffixes on nickname/affix cards like "Bobby Jr." vs "Bobby Sr.") requires
    // user review rather than auto-merging parent and child cards.
    if a.suffixFolded != b.suffixFolded {
      return .distinctNames
    }

    if phoneticPersonReadingsConflict(a, b) {
      return .distinctNames
    }

    if hasUnverifiedOrphanPhoneticPersonComponent(a, b) {
      return .distinctNames
    }

    if !hasPrimaryStructuredPersonOrNickname(a)
      && !hasPrimaryStructuredPersonOrNickname(b)
      && a.foldedOrgName.isEmpty
      && b.foldedOrgName.isEmpty
    {
      if a.foldedPhoneticOrgName != b.foldedPhoneticOrgName {
        if (a.foldedPhoneticOrgName.isEmpty && !hasPhoneticPersonIdentity(b))
          || (b.foldedPhoneticOrgName.isEmpty && !hasPhoneticPersonIdentity(a))
        {
          return .organizationAndPerson
        }

        return .distinctNames
      }
    }

    let aHasGivenOrFamily = !a.foldedPersonFullName.isEmpty
    let bHasGivenOrFamily = !b.foldedPersonFullName.isEmpty

    if !aHasGivenOrFamily && !bHasGivenOrFamily {
      if !a.nicknameFolded.isEmpty && a.nicknameFolded == b.nicknameFolded {
        if a.middleFolded == b.middleFolded
          && a.prefixFolded == b.prefixFolded
          && a.previousFamilyFolded == b.previousFamilyFolded
        {
          return .exact
        }

        if (a.middleFolded.isEmpty || b.middleFolded.isEmpty || a.middleFolded == b.middleFolded)
          && (a.prefixFolded.isEmpty || b.prefixFolded.isEmpty || a.prefixFolded == b.prefixFolded)
        {
          return .compatibleSubsetOrInitial
        }

        return .distinctNames
      }

      if !a.middleFolded.isEmpty && !b.middleFolded.isEmpty {
        if a.nicknameFolded.isEmpty && b.nicknameFolded.isEmpty {
          if a.middleFolded == b.middleFolded
            && a.prefixFolded == b.prefixFolded
            && a.previousFamilyFolded == b.previousFamilyFolded
          {
            return .exact
          }

          if a.prefixFolded.isEmpty || b.prefixFolded.isEmpty || a.prefixFolded == b.prefixFolded {
            return .compatibleSubsetOrInitial
          }
        }

        return .distinctNames
      }

      if !a.previousFamilyFolded.isEmpty && a.previousFamilyFolded == b.previousFamilyFolded {
        if a.nicknameFolded.isEmpty
          && b.nicknameFolded.isEmpty
          && a.middleFolded.isEmpty
          && b.middleFolded.isEmpty
        {
          if a.prefixFolded == b.prefixFolded {
            return .exact
          }

          if a.prefixFolded.isEmpty || b.prefixFolded.isEmpty {
            return .compatibleSubsetOrInitial
          }
        }

        return .distinctNames
      }

      if !a.prefixFolded.isEmpty
        && a.prefixFolded == b.prefixFolded
        && a.middleFolded.isEmpty
        && b.middleFolded.isEmpty
        && a.nicknameFolded.isEmpty
        && b.nicknameFolded.isEmpty
        && a.previousFamilyFolded.isEmpty
        && b.previousFamilyFolded.isEmpty
      {
        return .exact
      }

      if !a.suffixFolded.isEmpty
        && a.suffixFolded == b.suffixFolded
        && a.prefixFolded.isEmpty
        && b.prefixFolded.isEmpty
        && a.middleFolded.isEmpty
        && b.middleFolded.isEmpty
        && a.nicknameFolded.isEmpty
        && b.nicknameFolded.isEmpty
        && a.previousFamilyFolded.isEmpty
        && b.previousFamilyFolded.isEmpty
      {
        return .exact
      }

      return .distinctNames
    }

    if !aHasGivenOrFamily || !bHasGivenOrFamily {
      let partial: ContactFingerprint
      let full: ContactFingerprint
      if !aHasGivenOrFamily {
        partial = a
        full = b
      } else {
        partial = b
        full = a
      }

      if !partial.nicknameFolded.isEmpty {
        if partial.nicknameFolded != full.nicknameFolded
          && partial.nicknameFolded != full.givenFolded
          && partial.nicknameFolded != full.foldedPersonFullName
        {
          return .distinctNames
        }
      }

      if !partial.middleFolded.isEmpty && full.middleFolded.isEmpty {
        return .distinctNames
      }

      if !partial.prefixFolded.isEmpty && full.prefixFolded != partial.prefixFolded {
        return .distinctNames
      }

      if !partial.previousFamilyFolded.isEmpty
        && partial.nicknameFolded.isEmpty
        && partial.middleFolded.isEmpty
        && full.previousFamilyFolded != partial.previousFamilyFolded
        && full.familyFolded != partial.previousFamilyFolded
      {
        return .distinctNames
      }

      return .compatibleSubsetOrInitial
    }

    // Do not equate a given-name-only card ("Thomas") with a surname-only card ("Dr. Thomas" or
    // family-only "Thomas"), since opposite single-component roles may denote different people.
    let aIsGivenOnly = !a.givenFolded.isEmpty && a.familyFolded.isEmpty
    let bIsGivenOnly = !b.givenFolded.isEmpty && b.familyFolded.isEmpty
    let aIsFamilyOnly = a.givenFolded.isEmpty && !a.familyFolded.isEmpty
    let bIsFamilyOnly = b.givenFolded.isEmpty && !b.familyFolded.isEmpty
    if (aIsGivenOnly && bIsFamilyOnly) || (aIsFamilyOnly && bIsGivenOnly) {
      return .distinctNames
    }

    if a.foldedPersonFullName == b.foldedPersonFullName {
      let aHasBothGivenAndFamily = !a.givenFolded.isEmpty && !a.familyFolded.isEmpty
      let bHasBothGivenAndFamily = !b.givenFolded.isEmpty && !b.familyFolded.isEmpty
      if aHasBothGivenAndFamily && !bHasBothGivenAndFamily {
        let singleFieldSegments: [String]
        if bIsGivenOnly {
          singleFieldSegments = b.givenWordSegments
        } else {
          singleFieldSegments = b.familyWordSegments
        }

        if !canSplitWordSegments(
          singleFieldSegments,
          intoGiven: a.givenFolded,
          andFamily: a.familyFolded
        ) {
          return .distinctNames
        }
      } else if !aHasBothGivenAndFamily && bHasBothGivenAndFamily {
        let singleFieldSegments: [String]
        if aIsGivenOnly {
          singleFieldSegments = a.givenWordSegments
        } else {
          singleFieldSegments = a.familyWordSegments
        }

        if !canSplitWordSegments(
          singleFieldSegments,
          intoGiven: b.givenFolded,
          andFamily: b.familyFolded
        ) {
          return .distinctNames
        }
      }

      if aIsFamilyOnly && bIsFamilyOnly {
        if a.prefixFolded != b.prefixFolded || a.nicknameFolded != b.nicknameFolded {
          return .distinctNames
        }
      }

      if aIsGivenOnly && bIsGivenOnly && !a.givenFolded.contains(" ") {
        if a.prefixFolded != b.prefixFolded {
          return .distinctNames
        }
      }

      if a.middleFolded.isEmpty || b.middleFolded.isEmpty || a.middleFolded == b.middleFolded {
        return .exact
      }

      if canMatchAsAlphabeticPrefix(a.middleFolded, b.middleFolded) {
        return .compatibleSubsetOrInitial
      }

      return .distinctNames
    }

    // Same non-empty family name where one given name is empty or a 1-character initial of the other
    if !a.familyFolded.isEmpty && a.familyFolded == b.familyFolded {
      if a.givenFolded.isEmpty || b.givenFolded.isEmpty {
        if (a.givenFolded.isEmpty && !a.prefixFolded.isEmpty)
          || (b.givenFolded.isEmpty && !b.prefixFolded.isEmpty)
        {
          return .distinctNames
        }

        if (a.givenFolded.isEmpty && !a.nicknameFolded.isEmpty
          && a.nicknameFolded != b.givenFolded)
          || (b.givenFolded.isEmpty && !b.nicknameFolded.isEmpty
            && b.nicknameFolded != a.givenFolded)
        {
          return .distinctNames
        }

        if middleNamesConflict(a.middleFolded, b.middleFolded) {
          return .distinctNames
        }

        return .compatibleSubsetOrInitial
      }

      if (isSingleAlphabeticInitial(a.givenFolded) && b.givenFolded.hasPrefix(a.givenFolded))
        || (isSingleAlphabeticInitial(b.givenFolded) && a.givenFolded.hasPrefix(b.givenFolded))
      {
        if middleNamesConflict(a.middleFolded, b.middleFolded) {
          return .distinctNames
        }

        return .compatibleSubsetOrInitial
      }

      return .distinctNames
    }

    // Single-name contact ("Maya") matching full-name contact ("Maya Patel")
    if a.familyFolded.isEmpty && !b.familyFolded.isEmpty && !a.givenFolded.isEmpty
      && a.givenFolded == b.givenFolded
    {
      if !a.prefixFolded.isEmpty && a.prefixFolded != b.prefixFolded {
        return .distinctNames
      }

      if middleNamesConflict(a.middleFolded, b.middleFolded) {
        return .distinctNames
      }

      return .compatibleSubsetOrInitial
    }

    if b.familyFolded.isEmpty && !a.familyFolded.isEmpty && !b.givenFolded.isEmpty
      && b.givenFolded == a.givenFolded
    {
      if !b.prefixFolded.isEmpty && b.prefixFolded != a.prefixFolded {
        return .distinctNames
      }

      if middleNamesConflict(a.middleFolded, b.middleFolded) {
        return .distinctNames
      }

      return .compatibleSubsetOrInitial
    }

    return .distinctNames
  }

  private static func classifyComponent(
    memberIndices: [Int],
    edges: [MatchedEdge],
    fingerprints: [ContactFingerprint]
  ) -> (confidence: DuplicateConfidence, reason: String) {
    // Any pair of distinct conflicting person names inside the cluster forces Needs Review.
    var hasConflictingNames = false
    for i in 0..<memberIndices.count {
      for j in (i + 1)..<memberIndices.count {
        let compat = compareNames(
          fingerprints[memberIndices[i]],
          fingerprints[memberIndices[j]]
        )
        if compat == .distinctNames || compat == .organizationAndPerson
          || hasBirthdayConflict(fingerprints[memberIndices[i]], fingerprints[memberIndices[j]])
        {
          hasConflictingNames = true
          break
        }
      }

      if hasConflictingNames {
        break
      }
    }

    if !hasConflictingNames {
      // Check whether high-confidence edges alone span the entire component.
      var localIndexMap: [Int: Int] = [:]
      localIndexMap.reserveCapacity(memberIndices.count)
      for (localIdx, globalIdx) in memberIndices.enumerated() {
        localIndexMap[globalIdx] = localIdx
      }

      var highUF = UnionFind(count: memberIndices.count)
      for edge in edges where edge.confidence == .high {
        if let u = localIndexMap[edge.lowIndex], let v = localIndexMap[edge.highIndex] {
          highUF.unite(u, v)
        }
      }

      let firstRoot = highUF.find(0)
      var highEdgesSpanAll = true
      for idx in 1..<memberIndices.count {
        if highUF.find(idx) != firstRoot {
          highEdgesSpanAll = false
          break
        }
      }

      if highEdgesSpanAll {
        let bestHigh = edges
          .filter { $0.confidence == .high }
          .max { $0.priority < $1.priority }
        return (.high, bestHigh?.reason ?? "Same phone number")
      }
    }

    let bestReview = edges
      .filter { $0.confidence == .needsReview }
      .max { $0.priority < $1.priority }
    if let bestReview {
      return (.needsReview, bestReview.reason)
    }

    if hasConflictingNames {
      return (.needsReview, "Conflicting details — verify same person")
    }

    return (.needsReview, "Same name — verify same person")
  }
}

// MARK: - Non-Destructive Contact Merger

enum ContactMerger {
  static func findMatchingPhoneIndex(
    for incoming: DuplicateDetector.NormalizedPhoneRecord,
    in mergedPhoneRecords: [DuplicateDetector.NormalizedPhoneRecord]
  ) -> Int? {
    for idx in mergedPhoneRecords.indices {
      let existing = mergedPhoneRecords[idx]
      guard existing.extensionDigits == incoming.extensionDigits else {
        continue
      }

      if existing.dedupKey == incoming.dedupKey {
        if existing.e164Base != nil && incoming.e164Base != nil {
          return idx
        }

        if !existing.isLocalMissingAreaCode
          && !incoming.isLocalMissingAreaCode
          && existing.candidateE164s.count <= 1
          && incoming.candidateE164s.count <= 1
        {
          if existing.candidateE164s.isEmpty
            || incoming.candidateE164s.isEmpty
            || !existing.candidateE164s.isDisjoint(with: incoming.candidateE164s)
          {
            return idx
          }
        }

        continue
      }

      if let eA = existing.e164Base, let eB = incoming.e164Base {
        if eA == eB {
          return idx
        }

        continue
      }

      if !existing.hasExplicitPlus || !incoming.hasExplicitPlus {
        if existing.isLocalMissingAreaCode || incoming.isLocalMissingAreaCode {
          continue
        }

        if existing.candidateE164s.count > 1 || incoming.candidateE164s.count > 1 {
          continue
        }

        if let nA = existing.nationalDigits, let nB = incoming.nationalDigits, nA == nB {
          if let eA = existing.e164Base {
            guard incoming.candidateE164s == [eA] else {
              continue
            }
          }

          if let eB = incoming.e164Base {
            guard existing.candidateE164s == [eB] else {
              continue
            }
          }

          return idx
        }
      }
    }

    return nil
  }

  static func makeDuplicateGroup(
    from contacts: [CNContact],
    reason: String,
    confidence: DuplicateConfidence,
    customization: DuplicateMergeCustomization = DuplicateMergeCustomization(),
    defaultRegionCode: String = PhoneNumberUtility.defaultRegionCode(),
    pinnedRegionCodes: [String] = [],
    countryProfile: AddressBookCountryProfile = .empty,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    scanCache: ContactScanCache? = nil,
    hydratedThumbnailDigests: [String: String] = [:],
    precomputedPhoneRecordsByContactID: [String: [DuplicateDetector.NormalizedPhoneRecord?]]? = nil
  ) -> DuplicateGroup {
    let normalizedDefault = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    let activeCache: ContactScanCache?
    if let scanCache,
      scanCache.matches(defaultRegionCode: normalizedDefault, pinnedRegionCodes: pinnedRegionCodes)
    {
      activeCache = scanCache
    } else {
      activeCache = nil
    }

    var ranked = rankContactsForSurvivorship(contacts)
    var reconciledCustomization = customization
    if let preferredID = customization.preferredSurvivorID,
      let preferredIndex = ranked.firstIndex(where: { $0.identifier == preferredID })
    {
      if preferredIndex > 0 {
        let chosen = ranked.remove(at: preferredIndex)
        ranked.insert(chosen, at: 0)
      }
    } else {
      reconciledCustomization.preferredSurvivorID = nil
    }

    let survivor = ranked[0]
    let absorbed = Array(ranked.dropFirst())

    let (mergedMutable, photoDonorID, preview, effectiveCustomization) = synthesizeMergedContact(
      survivor: survivor,
      absorbed: absorbed,
      customization: reconciledCustomization,
      defaultRegionCode: normalizedDefault,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility,
      scanCache: activeCache,
      precomputedPhoneRecordsByContactID: precomputedPhoneRecordsByContactID
    )

    let deleteCopies = absorbed.compactMap { $0.mutableCopy() as? CNMutableContact }
    let operation = DuplicateMergeOperation(
      survivorMutableContact: mergedMutable,
      survivorIdentifier: survivor.identifier,
      absorbedContactsToDelete: deleteCopies,
      absorbedIdentifiers: absorbed.map(\.identifier),
      photoDonorIdentifier: photoDonorID
    )

    let summaries = ranked.enumerated().map { index, card in
      makeSourceSummary(for: card, isPrimarySurvivor: index == 0)
    }

    let stableID = contacts.map(\.identifier).sorted().joined(separator: "|")
    let initiallyChecked: Bool
    if confidence == .high {
      initiallyChecked = true
    } else {
      initiallyChecked = false
    }

    return DuplicateGroup(
      id: stableID,
      sourceContacts: ranked,
      sourceSummaries: summaries,
      reason: reason,
      confidence: confidence,
      mergedPreview: preview,
      mergeOperation: operation,
      customization: effectiveCustomization,
      isChecked: initiallyChecked,
      hydratedThumbnailDigests: hydratedThumbnailDigests
    )
  }

  static func sliceHydratedThumbnailDigests(
    _ hydratedThumbnailDigests: [String: String],
    for contacts: [CNContact]
  ) -> [String: String] {
    guard !hydratedThumbnailDigests.isEmpty else {
      return [:]
    }

    var sliced: [String: String] = [:]
    for contact in contacts {
      if let digest = hydratedThumbnailDigests[contact.identifier], !digest.isEmpty {
        sliced[contact.identifier] = digest
      }
    }

    return sliced
  }

  static func rebuildDuplicateGroup(
    _ group: DuplicateGroup,
    with customization: DuplicateMergeCustomization,
    defaultRegionCode: String = PhoneNumberUtility.defaultRegionCode(),
    pinnedRegionCodes: [String] = [],
    countryProfile: AddressBookCountryProfile = .empty,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> DuplicateGroup {
    let groupThumbnailDigests = sliceHydratedThumbnailDigests(
      group.hydratedThumbnailDigests,
      for: group.sourceContacts
    )
    var rebuilt = makeDuplicateGroup(
      from: group.sourceContacts,
      reason: group.reason,
      confidence: group.confidence,
      customization: customization,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility,
      hydratedThumbnailDigests: groupThumbnailDigests
    )
    rebuilt.isChecked = group.isChecked
    return rebuilt
  }

  static func rankContactsForSurvivorship(_ contacts: [CNContact]) -> [CNContact] {
    guard contacts.count > 1 else {
      return contacts
    }

    let scored = contacts.map { contact in
      return (contact: contact, score: richnessScore(for: contact))
    }
    return scored
      .sorted { lhs, rhs in
        if lhs.score != rhs.score {
          return lhs.score > rhs.score
        }

        return lhs.contact.identifier < rhs.contact.identifier
      }
      .map(\.contact)
  }

  private static func richnessScore(for contact: CNContact) -> Int {
    var score = 0
    if hasPhotoAvailable(contact) {
      score += 20
    }

    let given = safeString(contact, key: CNContactGivenNameKey) { $0.givenName }
    let family = safeString(contact, key: CNContactFamilyNameKey) { $0.familyName }
    let foldedGiven = foldAlreadyCleanedToken(given)
    if !given.isEmpty && !family.isEmpty {
      if foldedGiven.count > 1 {
        score += 18
      } else {
        score += 11
      }
    } else if !given.isEmpty || !family.isEmpty {
      score += 7
    }

    score += nonBlankPhoneCount(in: contact) * 6
    score += nonBlankEmailCount(in: contact) * 5
    score += nonBlankPostalAddressCount(in: contact) * 5
    score += nonBlankURLCount(in: contact) * 2
    score += nonBlankSocialProfileCount(in: contact) * 2
    score += nonBlankInstantMessageCount(in: contact) * 2
    score += nonBlankRelationCount(in: contact) * 2
    score += nonBlankDateCount(in: contact) * 2

    if !safeString(contact, key: CNContactOrganizationNameKey, extractor: { $0.organizationName })
      .isEmpty
    {
      score += 4
    }

    if !safeString(
      contact,
      key: CNContactPreviousFamilyNameKey,
      extractor: { $0.previousFamilyName }
    ).isEmpty {
      score += 2
    }

    if !safeString(
      contact,
      key: CNContactPhoneticGivenNameKey,
      extractor: { $0.phoneticGivenName }
    ).isEmpty {
      score += 1
    }

    if !safeString(
      contact,
      key: CNContactPhoneticMiddleNameKey,
      extractor: { $0.phoneticMiddleName }
    ).isEmpty {
      score += 1
    }

    if !safeString(
      contact,
      key: CNContactPhoneticFamilyNameKey,
      extractor: { $0.phoneticFamilyName }
    ).isEmpty {
      score += 1
    }

    if !safeString(
      contact,
      key: CNContactPhoneticOrganizationNameKey,
      extractor: { $0.phoneticOrganizationName }
    ).isEmpty {
      score += 1
    }

    if !safeString(contact, key: CNContactDepartmentNameKey, extractor: { $0.departmentName })
      .isEmpty
    {
      score += 2
    }

    if !safeString(contact, key: CNContactJobTitleKey, extractor: { $0.jobTitle }).isEmpty {
      score += 3
    }

    if hasNonEmptyBirthday(contact) {
      score += 4
    }

    return score
  }

  private static func isNonEmptyPhoneString(_ raw: String) -> Bool {
    let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(raw)
    if trimmed.isEmpty || CountryCodeResolver.sanitizeRawPhoneString(trimmed).isEmpty {
      return false
    } else {
      return true
    }
  }

  private static func isNonEmptyURLString(_ raw: String) -> Bool {
    if CountryCodeResolver.canonicalNonEmptyURLKey(raw) == nil {
      return false
    } else {
      return true
    }
  }

  private static func canonicalDateCalendarIdentifier(for calendar: Calendar?) -> String {
    guard let identifier = calendar?.identifier else {
      return String(describing: Calendar.Identifier.gregorian)
    }

    let raw = CountryCodeResolver.trimInvisibleAndWhitespace(String(describing: identifier))
    if raw.isEmpty {
      return String(describing: Calendar.Identifier.gregorian)
    }

    return raw
  }

  private static func canonicalDateEraToken(
    for dateComponents: NSDateComponents,
    calendar: Calendar?
  ) -> String {
    let resolvedIdentifier = calendar?.identifier ?? .gregorian
    let isGregorianOrISO8601 =
      (resolvedIdentifier == .gregorian || resolvedIdentifier == .iso8601)
    if dateComponents.era == NSDateComponentUndefined {
      if isGregorianOrISO8601 {
        return "1"
      } else {
        return "undef"
      }
    }

    return String(dateComponents.era)
  }

  private static func isNonEmptyDateComponents(_ dateValue: NSDateComponents) -> Bool {
    if dateValue.year != NSDateComponentUndefined
      || dateValue.month != NSDateComponentUndefined
      || dateValue.day != NSDateComponentUndefined
    {
      return true
    } else {
      return false
    }
  }

  private static func hasNonEmptyBirthday(_ contact: CNContact) -> Bool {
    if contact.isKeyAvailable(CNContactBirthdayKey)
      && IncompleteCardsEngine.isNonEmptyBirthdayComponents(contact.birthday)
    {
      return true
    }

    if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey)
      && IncompleteCardsEngine.isNonEmptyBirthdayComponents(contact.nonGregorianBirthday)
    {
      return true
    }

    return false
  }

  private static func nonBlankPhoneCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactPhoneNumbersKey) else {
      return 0
    }

    var count = 0
    for entry in contact.phoneNumbers {
      if isNonEmptyPhoneString(entry.value.stringValue) {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankEmailCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactEmailAddressesKey) else {
      return 0
    }

    var count = 0
    for entry in contact.emailAddresses {
      if !CountryCodeResolver.cleanEmailOrURLString(String(entry.value)).isEmpty {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankPostalAddressCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactPostalAddressesKey) else {
      return 0
    }

    var count = 0
    for entry in contact.postalAddresses {
      if !isPostalAddressCompletelyEmpty(entry.value) {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankURLCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactUrlAddressesKey) else {
      return 0
    }

    var count = 0
    for entry in contact.urlAddresses {
      if isNonEmptyURLString(String(entry.value)) {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankSocialProfileCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactSocialProfilesKey) else {
      return 0
    }

    var count = 0
    for entry in contact.socialProfiles {
      if IncompleteCardsEngine.isNonEmptySocialProfile(entry.value) {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankInstantMessageCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactInstantMessageAddressesKey) else {
      return 0
    }

    var count = 0
    for entry in contact.instantMessageAddresses {
      if IncompleteCardsEngine.isNonEmptyInstantMessage(entry.value) {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankRelationCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactRelationsKey) else {
      return 0
    }

    var count = 0
    for entry in contact.contactRelations {
      if IncompleteCardsEngine.isNonEmptyContactRelation(entry.value) {
        count += 1
      }
    }

    return count
  }

  private static func nonBlankDateCount(in contact: CNContact) -> Int {
    guard contact.isKeyAvailable(CNContactDatesKey) else {
      return 0
    }

    var count = 0
    for entry in contact.dates {
      if isNonEmptyDateComponents(entry.value) {
        count += 1
      }
    }

    return count
  }

  private static func synthesizeMergedContact(
    survivor: CNContact,
    absorbed: [CNContact],
    customization: DuplicateMergeCustomization,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache? = nil,
    precomputedPhoneRecordsByContactID: [String: [DuplicateDetector.NormalizedPhoneRecord?]]? = nil
  ) -> (
    mutable: CNMutableContact,
    photoDonorID: String?,
    preview: MergedContactPreview,
    effectiveCustomization: DuplicateMergeCustomization
  ) {
    let merged = (survivor.mutableCopy() as? CNMutableContact) ?? CNMutableContact()
    var newlyAddedFieldCount = 0

    // 1. Fill missing scalar string fields on survivor from absorbed contacts in rank order.
    func fillScalarIfEmpty(
      key: String,
      getter: (CNContact) -> String,
      mutableGetter: (CNMutableContact) -> String,
      setter: (CNMutableContact, String) -> Void
    ) {
      guard survivor.isKeyAvailable(key) && merged.isKeyAvailable(key) else {
        return
      }

      let current = mutableGetter(merged)
      if !CountryCodeResolver.trimInvisibleAndWhitespace(current).isEmpty {
        return
      }

      if !current.isEmpty {
        setter(merged, "")
      }

      for donor in absorbed where donor.isKeyAvailable(key) {
        let candidate = CountryCodeResolver.trimInvisibleAndWhitespace(getter(donor))
        if !candidate.isEmpty {
          setter(merged, candidate)
          newlyAddedFieldCount += 1
          return
        }
      }
    }

    func containsKanaScalar(_ text: String) -> Bool {
      return containsKanaUnicodeScalar(text)
    }

    func normalizeInvisiblePersonToken(_ raw: String) -> String {
      let stripped = CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(raw)
      return stripped
        .split(whereSeparator: { $0.isWhitespace })
        .map { CountryCodeResolver.trimInvisibleAndWhitespace(String($0)) }
        .filter { token in
          if token.isEmpty {
            return false
          } else {
            return true
          }
        }
        .joined(separator: " ")
    }

    func foldPersonComparisonToken(_ raw: String) -> String {
      if containsKanaScalar(raw) {
        return foldPhoneticToken(raw)
      } else {
        return foldToken(raw)
      }
    }

    func nameComponentsMatch(_ lhs: String, _ rhs: String) -> Bool {
      let trimmedLHS = normalizeInvisiblePersonToken(lhs)
      let trimmedRHS = normalizeInvisiblePersonToken(rhs)
      guard !trimmedLHS.isEmpty && !trimmedRHS.isEmpty else {
        return false
      }

      if containsKanaScalar(trimmedLHS) || containsKanaScalar(trimmedRHS) {
        let phoneticLHS = foldPhoneticToken(trimmedLHS)
        let phoneticRHS = foldPhoneticToken(trimmedRHS)
        guard !phoneticLHS.isEmpty && !phoneticRHS.isEmpty else {
          return trimmedLHS.caseInsensitiveCompare(trimmedRHS) == .orderedSame
        }

        return phoneticLHS == phoneticRHS
      }

      let foldedLHS = foldToken(trimmedLHS)
      let foldedRHS = foldToken(trimmedRHS)
      guard !foldedLHS.isEmpty && !foldedRHS.isEmpty else {
        return trimmedLHS.caseInsensitiveCompare(trimmedRHS) == .orderedSame
      }

      return foldedLHS == foldedRHS
    }

    func isSingleLetterInitial(_ folded: String) -> Bool {
      return isSingleAlphabeticInitial(folded)
    }

    func tokensOverlapInitialOrExact(_ a: String, _ b: String) -> Bool {
      guard !a.isEmpty && !b.isEmpty else {
        return false
      }

      if a == b {
        return true
      }

      if isSingleLetterInitial(a) && b.hasPrefix(a) {
        return true
      }

      if isSingleLetterInitial(b) && a.hasPrefix(b) {
        return true
      }

      return false
    }

    func middleTokensConflict(_ a: String, _ b: String) -> Bool {
      if a.isEmpty || b.isEmpty || a == b {
        return false
      }

      if tokensOverlapInitialOrExact(a, b) {
        return false
      }

      if !containsKanaScalar(a) && !containsKanaScalar(b) {
        if canMatchAsAlphabeticPrefix(a, b) {
          return false
        }
      }

      return true
    }

    func personSegmentTokens(
      for segmentWord: String,
      allowPunctuationOnly: Bool
    ) -> [String] {
      if allowPunctuationOnly {
        return foldPersonComparisonToken(segmentWord).split(separator: " ").map(String.init)
      }

      let strippedWord = normalizeVisibleTextForTokenFolding(segmentWord)
      if extractFoldedPrimaryTokens(fromNormalizedVisible: strippedWord).isEmpty {
        return []
      }

      return foldPersonComparisonToken(segmentWord)
        .split(separator: " ")
        .map(String.init)
    }

    func detachTrailingMatchingPersonWords(
      from rawText: String,
      matchingSuffixTokens suffixTokens: [String]
    ) -> String? {
      let segments = splitPersonWordSegments(in: rawText)
      guard !suffixTokens.isEmpty && segments.count > 1 else {
        return nil
      }

      let suffixContainsPunctuationOnly = suffixTokens.contains { token in
        return extractFoldedPrimaryTokens(fromNormalizedVisible: token).isEmpty
      }
      var collectedTokens: [String] = []
      var cutIndex = segments.count
      while cutIndex > 1 && collectedTokens.count < suffixTokens.count {
        let wordTokens = personSegmentTokens(
          for: segments[cutIndex - 1].word,
          allowPunctuationOnly: suffixContainsPunctuationOnly
        )
        if wordTokens.isEmpty {
          cutIndex -= 1
          continue
        }

        collectedTokens = wordTokens + collectedTokens
        cutIndex -= 1
      }

      if collectedTokens == suffixTokens && cutIndex >= 1 {
        return String(rawText[..<segments[cutIndex - 1].range.upperBound])
      }

      return nil
    }

    func detachLeadingMatchingPersonWords(
      from rawText: String,
      matchingPrefixTokens prefixTokens: [String]
    ) -> String? {
      let segments = splitPersonWordSegments(in: rawText)
      guard !prefixTokens.isEmpty && segments.count > 1 else {
        return nil
      }

      let prefixContainsPunctuationOnly = prefixTokens.contains { token in
        return extractFoldedPrimaryTokens(fromNormalizedVisible: token).isEmpty
      }
      var collectedTokens: [String] = []
      var nextIndex = 0
      while nextIndex < (segments.count - 1) && collectedTokens.count < prefixTokens.count {
        let wordTokens = personSegmentTokens(
          for: segments[nextIndex].word,
          allowPunctuationOnly: prefixContainsPunctuationOnly
        )
        if wordTokens.isEmpty {
          nextIndex += 1
          continue
        }

        collectedTokens += wordTokens
        nextIndex += 1
      }

      if collectedTokens == prefixTokens && nextIndex < segments.count {
        return String(rawText[segments[nextIndex].range.lowerBound...])
      }

      return nil
    }

    func trimTrailingMatchingPersonWords(
      from rawText: String,
      matchingSuffixTokens suffixTokens: [String]
    ) -> String {
      if let detached = detachTrailingMatchingPersonWords(
        from: rawText,
        matchingSuffixTokens: suffixTokens
      ) {
        return detached
      } else {
        return rawText
      }
    }

    func mergedRawString(
      key: String,
      extractor: (CNMutableContact) -> String
    ) -> String {
      guard merged.isKeyAvailable(key) else {
        return ""
      }

      return extractor(merged)
    }

    func mergedPersonString(
      key: String,
      extractor: (CNMutableContact) -> String
    ) -> String {
      guard survivor.isKeyAvailable(key) else {
        return ""
      }

      return CountryCodeResolver.trimInvisibleAndWhitespace(
        mergedRawString(key: key, extractor: extractor)
      )
    }

    func cardHasPrimaryStructuredPersonOrNickname(_ card: CNContact) -> Bool {
      let prefix = safeString(card, key: CNContactNamePrefixKey) { $0.namePrefix }
      let given = safeString(card, key: CNContactGivenNameKey) { $0.givenName }
      let middle = safeString(card, key: CNContactMiddleNameKey) { $0.middleName }
      let family = safeString(card, key: CNContactFamilyNameKey) { $0.familyName }
      let suffix = safeString(card, key: CNContactNameSuffixKey) { $0.nameSuffix }
      let nickname = safeString(card, key: CNContactNicknameKey) { $0.nickname }
      if !prefix.isEmpty
        || !given.isEmpty
        || !middle.isEmpty
        || !family.isEmpty
        || !suffix.isEmpty
        || !nickname.isEmpty
      {
        return true
      } else {
        return false
      }
    }

    func cardHasPrimaryPersonIdentity(_ card: CNContact) -> Bool {
      let prevFamily = safeString(card, key: CNContactPreviousFamilyNameKey) {
        $0.previousFamilyName
      }
      if cardHasPrimaryStructuredPersonOrNickname(card) || !prevFamily.isEmpty {
        return true
      } else {
        return false
      }
    }

    func cardHasAnyPhoneticPersonIdentity(_ card: CNContact) -> Bool {
      let pGiven = safeString(card, key: CNContactPhoneticGivenNameKey) {
        $0.phoneticGivenName
      }
      let pMiddle = safeString(card, key: CNContactPhoneticMiddleNameKey) {
        $0.phoneticMiddleName
      }
      let pFamily = safeString(card, key: CNContactPhoneticFamilyNameKey) {
        $0.phoneticFamilyName
      }
      if !pGiven.isEmpty || !pMiddle.isEmpty || !pFamily.isEmpty {
        return true
      } else {
        return false
      }
    }

    func cardHasAnyPhoneticIdentity(_ card: CNContact) -> Bool {
      let pOrg = safeString(card, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      if cardHasAnyPhoneticPersonIdentity(card) || !pOrg.isEmpty {
        return true
      } else {
        return false
      }
    }

    func cardHasPrimaryPersonOrOrgIdentity(_ card: CNContact) -> Bool {
      let org = safeString(card, key: CNContactOrganizationNameKey) { $0.organizationName }
      if cardHasPrimaryPersonIdentity(card) || !org.isEmpty {
        return true
      } else {
        return false
      }
    }

    func cardIsOrganizationPrimaryOrOrgOnly(_ card: CNContact) -> Bool {
      let org = safeString(card, key: CNContactOrganizationNameKey) { $0.organizationName }
      guard !org.isEmpty else {
        return false
      }

      if card.isKeyAvailable(CNContactTypeKey) && card.contactType == .organization {
        return true
      }

      if cardHasPrimaryStructuredPersonOrNickname(card) {
        return false
      } else {
        return true
      }
    }

    func cardIsPhoneticOrganizationIdentity(_ card: CNContact) -> Bool {
      guard !cardHasPrimaryPersonOrOrgIdentity(card) else {
        return false
      }

      let pOrg = safeString(card, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      guard !pOrg.isEmpty else {
        return false
      }

      if card.isKeyAvailable(CNContactTypeKey) && card.contactType == .organization {
        return true
      }

      if cardHasAnyPhoneticPersonIdentity(card) {
        return false
      } else {
        return true
      }
    }

    func cardHasOrganizationIdentity(_ card: CNContact) -> Bool {
      if cardIsOrganizationPrimaryOrOrgOnly(card) {
        return true
      }

      if cardIsPhoneticOrganizationIdentity(card) {
        return true
      }

      let pOrg = safeString(card, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      if card.isKeyAvailable(CNContactTypeKey)
        && card.contactType == .organization
        && !pOrg.isEmpty
      {
        return true
      }

      return false
    }

    func cardIsPhoneticOnlyPersonIdentity(_ card: CNContact) -> Bool {
      if cardHasPrimaryPersonOrOrgIdentity(card) {
        return false
      }

      if cardHasOrganizationIdentity(card) || cardIsPhoneticOrganizationIdentity(card) {
        return false
      }

      return cardHasAnyPhoneticPersonIdentity(card)
    }

    func arePhoneticPersonTuplesCompatible(
      targetGiven: String,
      targetMiddle: String,
      targetFamily: String,
      donorGiven: String,
      donorMiddle: String,
      donorFamily: String
    ) -> Bool {
      let tG = foldPhoneticToken(targetGiven)
      let tM = foldPhoneticToken(targetMiddle)
      let tF = foldPhoneticToken(targetFamily)
      let dG = foldPhoneticToken(donorGiven)
      let dM = foldPhoneticToken(donorMiddle)
      let dF = foldPhoneticToken(donorFamily)

      if !tF.isEmpty && !dF.isEmpty && tF != dF {
        return false
      }

      if !tG.isEmpty && !dG.isEmpty && tG != dG {
        return false
      }

      if !tM.isEmpty && !dM.isEmpty && tM != dM {
        return false
      }

      let tGivenOnly = !tG.isEmpty && tF.isEmpty
      let dGivenOnly = !dG.isEmpty && dF.isEmpty
      let tFamilyOnly = tG.isEmpty && !tF.isEmpty
      let dFamilyOnly = dG.isEmpty && !dF.isEmpty
      if (tGivenOnly && dFamilyOnly) || (tFamilyOnly && dGivenOnly) {
        return false
      }

      if !tF.isEmpty && tF == dF {
        return true
      }

      if !tG.isEmpty && tG == dG {
        return true
      }

      if tG.isEmpty && tF.isEmpty && dG.isEmpty && dF.isEmpty && !tM.isEmpty && tM == dM {
        return true
      }

      return false
    }

    func areOrganizationCardsCompatible(
      _ orgCardA: CNContact,
      _ orgCardB: CNContact
    ) -> Bool {
      guard cardHasOrganizationIdentity(orgCardA) && cardHasOrganizationIdentity(orgCardB) else {
        return false
      }

      let orgA = safeString(orgCardA, key: CNContactOrganizationNameKey) { $0.organizationName }
      let pOrgA = safeString(orgCardA, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      let orgB = safeString(orgCardB, key: CNContactOrganizationNameKey) { $0.organizationName }
      let pOrgB = safeString(orgCardB, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }

      if !orgA.isEmpty && !orgB.isEmpty {
        if !nameComponentsMatch(orgA, orgB) {
          return false
        }

        if !pOrgA.isEmpty
          && !pOrgB.isEmpty
          && foldPhoneticToken(pOrgA) != foldPhoneticToken(pOrgB)
        {
          return false
        }

        return true
      }

      if !pOrgA.isEmpty
        && !pOrgB.isEmpty
        && foldPhoneticToken(pOrgA) == foldPhoneticToken(pOrgB)
      {
        return true
      }

      return false
    }

    var organizationIdentityAnchorCard: CNContact?
    if cardHasOrganizationIdentity(survivor) {
      organizationIdentityAnchorCard = survivor
    } else if !cardHasPrimaryPersonOrOrgIdentity(survivor)
      && !cardIsPhoneticOnlyPersonIdentity(survivor)
    {
      if let topIdentityDonor = absorbed.first(where: { card in
        if cardHasPrimaryPersonOrOrgIdentity(card)
          || cardHasOrganizationIdentity(card)
          || cardIsPhoneticOnlyPersonIdentity(card)
        {
          return true
        } else {
          return false
        }
      }) {
        if cardHasOrganizationIdentity(topIdentityDonor) {
          organizationIdentityAnchorCard = topIdentityDonor
        }
      } else if !cardHasAnyPhoneticIdentity(survivor),
        let topPhoneticDonor = absorbed.first(where: { card in
          return cardHasAnyPhoneticIdentity(card)
        }),
        cardHasOrganizationIdentity(topPhoneticDonor)
      {
        organizationIdentityAnchorCard = topPhoneticDonor
      }
    }

    var primaryPersonAnchorCard: CNContact?
    var phoneticPersonAnchorCard: CNContact?
    var acceptedPhoneticGiven = ""
    var acceptedPhoneticMiddle = ""
    var acceptedPhoneticFamily = ""
    var didSubsumeMiddleName = false

    func seedPhoneticPersonCompatibility(from card: CNContact?) {
      if let card {
        acceptedPhoneticGiven = foldPhoneticToken(
          safeString(card, key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
        )
        acceptedPhoneticMiddle = foldPhoneticToken(
          safeString(card, key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
        )
        acceptedPhoneticFamily = foldPhoneticToken(
          safeString(card, key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
        )
      } else {
        acceptedPhoneticGiven = ""
        acceptedPhoneticMiddle = ""
        acceptedPhoneticFamily = ""
      }
    }

    func resetPersonCompatibilityAnchor(
      to anchor: CNContact?,
      phoneticSource: CNContact? = nil
    ) {
      primaryPersonAnchorCard = anchor
      if let anchor {
        if cardHasOrganizationIdentity(anchor) {
          organizationIdentityAnchorCard = anchor
        } else {
          organizationIdentityAnchorCard = nil
        }

        seedPhoneticPersonCompatibility(from: anchor)
      } else {
        seedPhoneticPersonCompatibility(from: phoneticSource)
      }
    }

    typealias FoldedDonorPersonFields = (
      rawGiven: String,
      rawMiddle: String,
      rawFamily: String,
      prefix: String,
      given: String,
      middle: String,
      family: String,
      suffix: String,
      prevFamily: String,
      nickname: String
    )
    typealias FoldedDonorPhoneticFields = (given: String, middle: String, family: String)

    struct FoldedMergedPersonFields {
      let rawGiven: String
      let rawMiddle: String
      let rawFamily: String
      let prefix: String
      let given: String
      let middle: String
      let family: String
      let suffix: String
      let prevFamily: String
      let nickname: String
    }

    var donorPersonFieldsCache: [String: FoldedDonorPersonFields] = [:]
    var donorPhoneticFieldsCache: [String: FoldedDonorPhoneticFields] = [:]
    var donorPhoneticOrgCache: [String: String] = [:]
    var cachedMergedPersonFields: FoldedMergedPersonFields?

    func invalidateMergedPersonFieldsCache() {
      cachedMergedPersonFields = nil
    }

    func foldedMergedPersonFields() -> FoldedMergedPersonFields {
      if let cached = cachedMergedPersonFields {
        return cached
      }

      let rawGiven = mergedPersonString(key: CNContactGivenNameKey) { $0.givenName }
      let rawMiddle = mergedPersonString(key: CNContactMiddleNameKey) { $0.middleName }
      let rawFamily = mergedPersonString(key: CNContactFamilyNameKey) { $0.familyName }
      let computed = FoldedMergedPersonFields(
        rawGiven: rawGiven,
        rawMiddle: rawMiddle,
        rawFamily: rawFamily,
        prefix: foldPersonComparisonToken(
          mergedPersonString(key: CNContactNamePrefixKey) { $0.namePrefix }
        ),
        given: foldPersonComparisonToken(rawGiven),
        middle: foldPersonComparisonToken(rawMiddle),
        family: foldPersonComparisonToken(rawFamily),
        suffix: foldPersonComparisonToken(
          mergedPersonString(key: CNContactNameSuffixKey) { $0.nameSuffix }
        ),
        prevFamily: foldPersonComparisonToken(
          mergedPersonString(key: CNContactPreviousFamilyNameKey) { $0.previousFamilyName }
        ),
        nickname: foldPersonComparisonToken(
          mergedPersonString(key: CNContactNicknameKey) { $0.nickname }
        )
      )
      cachedMergedPersonFields = computed
      return computed
    }

    func foldedDonorPersonFields(for donor: CNContact) -> FoldedDonorPersonFields {
      if let cached = donorPersonFieldsCache[donor.identifier] {
        return cached
      }

      let rawGiven = safeString(donor, key: CNContactGivenNameKey) { $0.givenName }
      let rawMiddle = safeString(donor, key: CNContactMiddleNameKey) { $0.middleName }
      let rawFamily = safeString(donor, key: CNContactFamilyNameKey) { $0.familyName }
      let computed: FoldedDonorPersonFields = (
        rawGiven: rawGiven,
        rawMiddle: rawMiddle,
        rawFamily: rawFamily,
        prefix: foldPersonComparisonToken(
          safeString(donor, key: CNContactNamePrefixKey) { $0.namePrefix }
        ),
        given: foldPersonComparisonToken(rawGiven),
        middle: foldPersonComparisonToken(rawMiddle),
        family: foldPersonComparisonToken(rawFamily),
        suffix: foldPersonComparisonToken(
          safeString(donor, key: CNContactNameSuffixKey) { $0.nameSuffix }
        ),
        prevFamily: foldPersonComparisonToken(
          safeString(donor, key: CNContactPreviousFamilyNameKey) { $0.previousFamilyName }
        ),
        nickname: foldPersonComparisonToken(
          safeString(donor, key: CNContactNicknameKey) { $0.nickname }
        )
      )
      donorPersonFieldsCache[donor.identifier] = computed
      return computed
    }

    func foldedDonorPhoneticFields(for donor: CNContact) -> FoldedDonorPhoneticFields {
      if let cached = donorPhoneticFieldsCache[donor.identifier] {
        return cached
      }

      let computed: FoldedDonorPhoneticFields = (
        given: foldPhoneticToken(
          safeString(donor, key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
        ),
        middle: foldPhoneticToken(
          safeString(donor, key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
        ),
        family: foldPhoneticToken(
          safeString(donor, key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
        )
      )
      donorPhoneticFieldsCache[donor.identifier] = computed
      return computed
    }

    func foldedDonorPhoneticOrg(for donor: CNContact) -> String {
      if let cached = donorPhoneticOrgCache[donor.identifier] {
        return cached
      }

      let computed = foldPhoneticToken(
        safeString(donor, key: CNContactPhoneticOrganizationNameKey) {
          $0.phoneticOrganizationName
        }
      )
      donorPhoneticOrgCache[donor.identifier] = computed
      return computed
    }

    func recordAcceptedPersonDonor(_ donor: CNContact) {
      if primaryPersonAnchorCard == nil {
        resetPersonCompatibilityAnchor(to: donor)
        return
      }

      let dPhonetic = foldedDonorPhoneticFields(for: donor)
      if acceptedPhoneticGiven.isEmpty && !dPhonetic.given.isEmpty {
        acceptedPhoneticGiven = dPhonetic.given
      }

      if !didSubsumeMiddleName && acceptedPhoneticMiddle.isEmpty && !dPhonetic.middle.isEmpty {
        acceptedPhoneticMiddle = dPhonetic.middle
      }

      if acceptedPhoneticFamily.isEmpty && !dPhonetic.family.isEmpty {
        acceptedPhoneticFamily = dPhonetic.family
      }
    }

    if cardHasPrimaryPersonIdentity(survivor) {
      resetPersonCompatibilityAnchor(to: survivor)
    } else if let orgAnchor = organizationIdentityAnchorCard {
      if !cardHasPrimaryPersonIdentity(orgAnchor) && cardHasAnyPhoneticPersonIdentity(orgAnchor) {
        resetPersonCompatibilityAnchor(to: nil, phoneticSource: orgAnchor)
      } else {
        resetPersonCompatibilityAnchor(to: nil)
      }
    } else if cardIsPhoneticOnlyPersonIdentity(survivor) {
      phoneticPersonAnchorCard = survivor
      resetPersonCompatibilityAnchor(to: nil, phoneticSource: survivor)
    } else if cardHasPrimaryPersonOrOrgIdentity(survivor)
      && cardHasAnyPhoneticPersonIdentity(survivor)
    {
      resetPersonCompatibilityAnchor(to: nil, phoneticSource: survivor)
    } else if !cardHasPrimaryPersonOrOrgIdentity(survivor)
      && !cardHasAnyPhoneticIdentity(survivor),
      let topIdentityDonor = absorbed.first(where: { card in
        if cardHasPrimaryPersonOrOrgIdentity(card)
          || cardHasOrganizationIdentity(card)
          || cardIsPhoneticOnlyPersonIdentity(card)
        {
          return true
        } else {
          return false
        }
      }),
      cardIsPhoneticOnlyPersonIdentity(topIdentityDonor)
    {
      phoneticPersonAnchorCard = topIdentityDonor
      resetPersonCompatibilityAnchor(to: nil, phoneticSource: topIdentityDonor)
    } else {
      resetPersonCompatibilityAnchor(to: nil)
    }

    func isDonorPersonNameCompatible(_ donor: CNContact) -> Bool {
      if let anchor = primaryPersonAnchorCard, anchor.identifier == donor.identifier {
        return true
      }

      let tFields = foldedMergedPersonFields()
      let rawTGiven = tFields.rawGiven
      let rawTMiddle = tFields.rawMiddle
      let rawTFamily = tFields.rawFamily
      let tPrefix = tFields.prefix
      let tGiven = tFields.given
      let tMiddle = tFields.middle
      let tFamily = tFields.family
      let tSuffix = tFields.suffix
      let tPrevFamily = tFields.prevFamily
      let tNickname = tFields.nickname

      let dFields = foldedDonorPersonFields(for: donor)
      let rawDGiven = dFields.rawGiven
      let rawDMiddle = dFields.rawMiddle
      let rawDFamily = dFields.rawFamily
      let dPrefix = dFields.prefix
      let dGiven = dFields.given
      let dMiddle = dFields.middle
      let dFamily = dFields.family
      let dSuffix = dFields.suffix
      let dPrevFamily = dFields.prevFamily
      let dNickname = dFields.nickname

      let targetHasAnyPersonField =
        !tPrefix.isEmpty || !tGiven.isEmpty || !tMiddle.isEmpty || !tFamily.isEmpty
        || !tSuffix.isEmpty || !tPrevFamily.isEmpty || !tNickname.isEmpty
      if !targetHasAnyPersonField {
        guard cardHasPrimaryPersonIdentity(donor) else {
          return false
        }

        if let orgAnchor = organizationIdentityAnchorCard {
          guard areOrganizationCardsCompatible(orgAnchor, donor) else {
            return false
          }

          let dPhonetic = foldedDonorPhoneticFields(for: donor)
          if !acceptedPhoneticGiven.isEmpty && dPhonetic.given != acceptedPhoneticGiven {
            return false
          }

          if !acceptedPhoneticMiddle.isEmpty && dPhonetic.middle != acceptedPhoneticMiddle {
            return false
          }

          if !acceptedPhoneticFamily.isEmpty && dPhonetic.family != acceptedPhoneticFamily {
            return false
          }

          return true
        }

        if cardHasOrganizationIdentity(donor) {
          return false
        }

        let hasAcceptedPhoneticPerson =
          !acceptedPhoneticGiven.isEmpty
          || !acceptedPhoneticMiddle.isEmpty
          || !acceptedPhoneticFamily.isEmpty
        if hasAcceptedPhoneticPerson {
          let dPhonetic = foldedDonorPhoneticFields(for: donor)
          if !acceptedPhoneticGiven.isEmpty && dPhonetic.given != acceptedPhoneticGiven {
            return false
          }

          if !acceptedPhoneticMiddle.isEmpty && dPhonetic.middle != acceptedPhoneticMiddle {
            return false
          }

          if !acceptedPhoneticFamily.isEmpty && dPhonetic.family != acceptedPhoneticFamily {
            return false
          }

          if let phoneticAnchor = phoneticPersonAnchorCard {
            let anchorPOrg = foldedDonorPhoneticOrg(for: phoneticAnchor)
            let dPOrg = foldedDonorPhoneticOrg(for: donor)
            if !anchorPOrg.isEmpty && dPOrg != anchorPOrg {
              return false
            }
          }
        }

        return true
      }

      guard cardHasPrimaryPersonIdentity(donor) else {
        return false
      }

      let effectiveOrgAnchor: CNContact?
      if let orgAnchor = organizationIdentityAnchorCard {
        effectiveOrgAnchor = orgAnchor
      } else if let anchor = primaryPersonAnchorCard, cardHasOrganizationIdentity(anchor) {
        effectiveOrgAnchor = anchor
      } else {
        effectiveOrgAnchor = nil
      }

      let donorIsOrg = cardHasOrganizationIdentity(donor)
      if let effectiveOrgAnchor {
        if !areOrganizationCardsCompatible(effectiveOrgAnchor, donor) {
          return false
        }
      } else if donorIsOrg {
        return false
      }

      if !tPrefix.isEmpty && !dPrefix.isEmpty && tPrefix != dPrefix {
        return false
      }

      if !tNickname.isEmpty && !dNickname.isEmpty && tNickname != dNickname {
        return false
      }

      if !tPrevFamily.isEmpty && !dPrevFamily.isEmpty && tPrevFamily != dPrevFamily {
        return false
      }

      if (containsKanaScalar(rawTMiddle) || containsKanaScalar(rawDMiddle))
        && !rawTMiddle.isEmpty
        && !rawDMiddle.isEmpty
        && !nameComponentsMatch(rawTMiddle, rawDMiddle)
      {
        return false
      }

      if middleTokensConflict(tMiddle, dMiddle) {
        return false
      }

      if tSuffix != dSuffix {
        return false
      }

      let dPhonetic = foldedDonorPhoneticFields(for: donor)
      let dPGiven = dPhonetic.given
      let dPMiddle = dPhonetic.middle
      let dPFamily = dPhonetic.family
      if !acceptedPhoneticFamily.isEmpty
        && !dPFamily.isEmpty
        && acceptedPhoneticFamily != dPFamily
      {
        return false
      }

      if !acceptedPhoneticGiven.isEmpty
        && !dPGiven.isEmpty
        && acceptedPhoneticGiven != dPGiven
      {
        return false
      }

      if !acceptedPhoneticMiddle.isEmpty
        && !dPMiddle.isEmpty
        && acceptedPhoneticMiddle != dPMiddle
      {
        return false
      }

      if tGiven.isEmpty
        && !acceptedPhoneticGiven.isEmpty
        && !dGiven.isEmpty
        && dPGiven != acceptedPhoneticGiven
      {
        return false
      }

      if dGiven.isEmpty
        && !dPGiven.isEmpty
        && !tGiven.isEmpty
        && acceptedPhoneticGiven != dPGiven
      {
        return false
      }

      if tFamily.isEmpty
        && !acceptedPhoneticFamily.isEmpty
        && !dFamily.isEmpty
        && dPFamily != acceptedPhoneticFamily
      {
        return false
      }

      if dFamily.isEmpty
        && !dPFamily.isEmpty
        && !tFamily.isEmpty
        && acceptedPhoneticFamily != dPFamily
      {
        return false
      }

      if tMiddle.isEmpty
        && !acceptedPhoneticMiddle.isEmpty
        && !dMiddle.isEmpty
        && dPMiddle != acceptedPhoneticMiddle
      {
        return false
      }

      if dMiddle.isEmpty
        && !dPMiddle.isEmpty
        && !tMiddle.isEmpty
        && acceptedPhoneticMiddle != dPMiddle
      {
        return false
      }

      let targetHasGivenOrFamily = !tGiven.isEmpty || !tFamily.isEmpty
      let donorHasGivenOrFamily = !dGiven.isEmpty || !dFamily.isEmpty

      if !targetHasGivenOrFamily && !donorHasGivenOrFamily {
        if !tNickname.isEmpty && tNickname == dNickname {
          if tMiddle.isEmpty || dMiddle.isEmpty || nameComponentsMatch(rawTMiddle, rawDMiddle) {
            return true
          }

          return false
        }

        if !tMiddle.isEmpty && !dMiddle.isEmpty {
          if tNickname.isEmpty
            && dNickname.isEmpty
            && (nameComponentsMatch(rawTMiddle, rawDMiddle)
              || (!containsKanaScalar(rawTMiddle)
                && !containsKanaScalar(rawDMiddle)
                && !middleTokensConflict(tMiddle, dMiddle)))
          {
            return true
          }

          return false
        }

        if !tPrevFamily.isEmpty && tPrevFamily == dPrevFamily {
          if tNickname.isEmpty
            && dNickname.isEmpty
            && tMiddle.isEmpty
            && dMiddle.isEmpty
          {
            return true
          }

          return false
        }

        if !tPrefix.isEmpty
          && tPrefix == dPrefix
          && tMiddle.isEmpty
          && dMiddle.isEmpty
          && tNickname.isEmpty
          && dNickname.isEmpty
          && tPrevFamily.isEmpty
          && dPrevFamily.isEmpty
        {
          return true
        }

        if !tSuffix.isEmpty
          && tSuffix == dSuffix
          && tPrefix.isEmpty
          && dPrefix.isEmpty
          && tMiddle.isEmpty
          && dMiddle.isEmpty
          && tNickname.isEmpty
          && dNickname.isEmpty
          && tPrevFamily.isEmpty
          && dPrevFamily.isEmpty
        {
          return true
        }

        return false
      }

      if !targetHasGivenOrFamily || !donorHasGivenOrFamily {
        let partialPrefix: String
        let partialMiddle: String
        let partialPrevFamily: String
        let partialNickname: String
        let fullPrefix: String
        let fullGiven: String
        let fullMiddle: String
        let fullFamily: String
        let fullPrevFamily: String
        let fullNickname: String
        if !targetHasGivenOrFamily {
          partialPrefix = tPrefix
          partialMiddle = tMiddle
          partialPrevFamily = tPrevFamily
          partialNickname = tNickname
          fullPrefix = dPrefix
          fullGiven = dGiven
          fullMiddle = dMiddle
          fullFamily = dFamily
          fullPrevFamily = dPrevFamily
          fullNickname = dNickname
        } else {
          partialPrefix = dPrefix
          partialMiddle = dMiddle
          partialPrevFamily = dPrevFamily
          partialNickname = dNickname
          fullPrefix = tPrefix
          fullGiven = tGiven
          fullMiddle = tMiddle
          fullFamily = tFamily
          fullPrevFamily = tPrevFamily
          fullNickname = tNickname
        }

        let fullName = [fullGiven, fullFamily]
          .filter { part in
            if part.isEmpty {
              return false
            } else {
              return true
            }
          }
          .joined(separator: " ")

        if !partialNickname.isEmpty {
          if partialNickname != fullNickname
            && partialNickname != fullGiven
            && partialNickname != fullName
          {
            return false
          }
        }

        if !partialMiddle.isEmpty && fullMiddle.isEmpty {
          return false
        }

        if !partialPrefix.isEmpty && fullPrefix != partialPrefix {
          return false
        }

        if !partialPrevFamily.isEmpty
          && partialNickname.isEmpty
          && partialMiddle.isEmpty
          && fullPrevFamily != partialPrevFamily
          && fullFamily != partialPrevFamily
        {
          return false
        }

        return true
      }

      var effRawTGiven = rawTGiven
      var effRawDGiven = rawDGiven
      var effTGiven = tGiven
      var effTFamily = tFamily
      var effDGiven = dGiven
      var effDFamily = dFamily

      if effDFamily.isEmpty && !effTFamily.isEmpty && !effDGiven.isEmpty {
        let tFamWords = effTFamily.split(separator: " ").map(String.init)
        if let detachedGiven = detachTrailingMatchingPersonWords(
          from: rawDGiven,
          matchingSuffixTokens: tFamWords
        ) {
          let foldedDetachedGiven = foldPersonComparisonToken(detachedGiven)
          if !foldedDetachedGiven.isEmpty {
            effRawDGiven = detachedGiven
            effDGiven = foldedDetachedGiven
            effDFamily = effTFamily
          }
        }
      } else if effTFamily.isEmpty && !effDFamily.isEmpty && !effTGiven.isEmpty {
        let dFamWords = effDFamily.split(separator: " ").map(String.init)
        if let detachedGiven = detachTrailingMatchingPersonWords(
          from: rawTGiven,
          matchingSuffixTokens: dFamWords
        ) {
          let foldedDetachedGiven = foldPersonComparisonToken(detachedGiven)
          if !foldedDetachedGiven.isEmpty {
            effRawTGiven = detachedGiven
            effTGiven = foldedDetachedGiven
            effTFamily = effDFamily
          }
        }
      } else if effDGiven.isEmpty && !effTGiven.isEmpty && !effDFamily.isEmpty {
        let tGivWords = effTGiven.split(separator: " ").map(String.init)
        if let detachedFamily = detachLeadingMatchingPersonWords(
          from: rawDFamily,
          matchingPrefixTokens: tGivWords
        ) {
          let foldedDetachedFamily = foldPersonComparisonToken(detachedFamily)
          if !foldedDetachedFamily.isEmpty {
            effDGiven = effTGiven
            effDFamily = foldedDetachedFamily
          }
        }
      } else if effTGiven.isEmpty && !effDGiven.isEmpty && !effTFamily.isEmpty {
        let dGivWords = effDGiven.split(separator: " ").map(String.init)
        if let detachedFamily = detachLeadingMatchingPersonWords(
          from: rawTFamily,
          matchingPrefixTokens: dGivWords
        ) {
          let foldedDetachedFamily = foldPersonComparisonToken(detachedFamily)
          if !foldedDetachedFamily.isEmpty {
            effTGiven = effDGiven
            effTFamily = foldedDetachedFamily
          }
        }
      }

      let tIsGivenOnly = !effTGiven.isEmpty && effTFamily.isEmpty
      let dIsGivenOnly = !effDGiven.isEmpty && effDFamily.isEmpty
      let tIsFamilyOnly = effTGiven.isEmpty && !effTFamily.isEmpty
      let dIsFamilyOnly = effDGiven.isEmpty && !effDFamily.isEmpty
      if (tIsGivenOnly && dIsFamilyOnly) || (tIsFamilyOnly && dIsGivenOnly) {
        return false
      }

      if !effTFamily.isEmpty && !effDFamily.isEmpty && effTFamily != effDFamily {
        return false
      }

      if effTGiven.isEmpty && effDGiven.isEmpty {
        if tPrefix != dPrefix || tNickname != dNickname {
          return false
        }

        return true
      }

      if effTGiven.isEmpty || effDGiven.isEmpty {
        if (effTGiven.isEmpty && !tPrefix.isEmpty) || (effDGiven.isEmpty && !dPrefix.isEmpty) {
          return false
        }

        if (effTGiven.isEmpty && !tNickname.isEmpty && tNickname != effDGiven)
          || (effDGiven.isEmpty && !dNickname.isEmpty && dNickname != effTGiven)
        {
          return false
        }

        return true
      }

      if tIsGivenOnly && dIsGivenOnly {
        if effTGiven != effDGiven {
          return false
        }

        if !effTGiven.contains(" ") && tPrefix != dPrefix {
          return false
        }

        return true
      }

      let familyKeysAvailable =
        survivor.isKeyAvailable(CNContactFamilyNameKey)
        && donor.isKeyAvailable(CNContactFamilyNameKey)

      if tIsGivenOnly {
        if !tPrefix.isEmpty && tPrefix != dPrefix {
          return false
        }

        if effTGiven == effDGiven {
          return true
        }

        if !familyKeysAvailable && tokensOverlapInitialOrExact(effTGiven, effDGiven) {
          return true
        }

        return false
      }

      if dIsGivenOnly {
        if !dPrefix.isEmpty && dPrefix != tPrefix {
          return false
        }

        if effDGiven == effTGiven {
          return true
        }

        if !familyKeysAvailable && tokensOverlapInitialOrExact(effTGiven, effDGiven) {
          return true
        }

        return false
      }

      if tokensOverlapInitialOrExact(effTGiven, effDGiven) {
        return true
      }

      let tGivenSegments = splitPersonWordSegments(in: effRawTGiven)
        .map { segment in
          return foldPersonComparisonToken(segment.word)
        }
        .filter { folded in
          if folded.isEmpty {
            return false
          } else {
            return true
          }
        }
      let dGivenSegments = splitPersonWordSegments(in: effRawDGiven)
        .map { segment in
          return foldPersonComparisonToken(segment.word)
        }
        .filter { folded in
          if folded.isEmpty {
            return false
          } else {
            return true
          }
        }
      if dGivenSegments.count == 2 && tGivenSegments.count == 1 {
        if tokensOverlapInitialOrExact(tGivenSegments[0], dGivenSegments[0])
          && (tMiddle.isEmpty || tokensOverlapInitialOrExact(tMiddle, dGivenSegments[1]))
        {
          return true
        }
      } else if tGivenSegments.count == 2 && dGivenSegments.count == 1 {
        if tokensOverlapInitialOrExact(dGivenSegments[0], tGivenSegments[0])
          && (dMiddle.isEmpty || tokensOverlapInitialOrExact(dMiddle, tGivenSegments[1]))
        {
          return true
        }
      }

      return false
    }

    func fillCompatiblePersonScalarIfEmpty(
      key: String,
      from donors: [CNContact],
      getter: (CNContact) -> String,
      mutableGetter: (CNMutableContact) -> String,
      setter: (CNMutableContact, String) -> Void
    ) {
      guard survivor.isKeyAvailable(key) && merged.isKeyAvailable(key) else {
        return
      }

      let current = mutableGetter(merged)
      if !CountryCodeResolver.trimInvisibleAndWhitespace(current).isEmpty {
        return
      }

      if !current.isEmpty {
        setter(merged, "")
        invalidateMergedPersonFieldsCache()
      }

      for donor in donors where donor.isKeyAvailable(key) && isDonorPersonNameCompatible(donor) {
        let candidate = CountryCodeResolver.trimInvisibleAndWhitespace(getter(donor))
        if !candidate.isEmpty {
          setter(merged, candidate)
          invalidateMergedPersonFieldsCache()
          recordAcceptedPersonDonor(donor)
          newlyAddedFieldCount += 1
          return
        }
      }
    }

    // Normalize unstructured single-field names (e.g. givenName = "John Smith", familyName = "")
    // to a donor's structured (givenName, middleName, familyName) when tokens match, and avoid
    // appending duplicate name tokens (such as "John Smith Smith").
    func personNameTokens(given: String, middle: String, family: String) -> [String] {
      let joined = [
        foldPersonComparisonToken(given),
        foldPersonComparisonToken(middle),
        foldPersonComparisonToken(family),
      ]
      .filter { part in
        if part.isEmpty {
          return false
        } else {
          return true
        }
      }
      .joined(separator: " ")
      if joined.isEmpty {
        return []
      }

      return joined.split(separator: " ").map(String.init)
    }

    func personNameWordSegmentTokens(given: String, middle: String, family: String) -> [String] {
      var segments: [String] = []
      for field in [given, middle, family] {
        for wordSegment in splitPersonWordSegments(in: field) {
          let folded = foldPersonComparisonToken(wordSegment.word)
          if !folded.isEmpty {
            segments.append(folded)
          }
        }
      }

      return segments
    }

    func populatedNameFieldCount(given: String, middle: String, family: String) -> Int {
      var count = 0
      if !CountryCodeResolver.trimInvisibleAndWhitespace(given).isEmpty {
        count += 1
      }

      if !CountryCodeResolver.trimInvisibleAndWhitespace(middle).isEmpty {
        count += 1
      }

      if !CountryCodeResolver.trimInvisibleAndWhitespace(family).isEmpty {
        count += 1
      }

      return count
    }

    if survivor.isKeyAvailable(CNContactGivenNameKey)
      && merged.isKeyAvailable(CNContactGivenNameKey)
      && CountryCodeResolver.trimInvisibleAndWhitespace(merged.givenName).isEmpty
      && !merged.givenName.isEmpty
    {
      merged.givenName = ""
      invalidateMergedPersonFieldsCache()
    }

    if survivor.isKeyAvailable(CNContactMiddleNameKey)
      && merged.isKeyAvailable(CNContactMiddleNameKey)
      && CountryCodeResolver.trimInvisibleAndWhitespace(merged.middleName).isEmpty
      && !merged.middleName.isEmpty
    {
      merged.middleName = ""
      invalidateMergedPersonFieldsCache()
    }

    if survivor.isKeyAvailable(CNContactFamilyNameKey)
      && merged.isKeyAvailable(CNContactFamilyNameKey)
      && CountryCodeResolver.trimInvisibleAndWhitespace(merged.familyName).isEmpty
      && !merged.familyName.isEmpty
    {
      merged.familyName = ""
      invalidateMergedPersonFieldsCache()
    }

    if phoneticPersonAnchorCard != nil {
      for donor in absorbed {
        if let phoneticAnchor = phoneticPersonAnchorCard,
          donor.identifier == phoneticAnchor.identifier
        {
          continue
        }

        if cardIsPhoneticOnlyPersonIdentity(donor) {
          let dPGiven = foldPhoneticToken(
            safeString(donor, key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
          )
          let dPMiddle = foldPhoneticToken(
            safeString(donor, key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
          )
          let dPFamily = foldPhoneticToken(
            safeString(donor, key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
          )
          if arePhoneticPersonTuplesCompatible(
            targetGiven: acceptedPhoneticGiven,
            targetMiddle: acceptedPhoneticMiddle,
            targetFamily: acceptedPhoneticFamily,
            donorGiven: dPGiven,
            donorMiddle: dPMiddle,
            donorFamily: dPFamily
          ) {
            if acceptedPhoneticGiven.isEmpty && !dPGiven.isEmpty {
              acceptedPhoneticGiven = dPGiven
            }

            if acceptedPhoneticMiddle.isEmpty && !dPMiddle.isEmpty {
              acceptedPhoneticMiddle = dPMiddle
            }

            if acceptedPhoneticFamily.isEmpty && !dPFamily.isEmpty {
              acceptedPhoneticFamily = dPFamily
            }
          }
        } else if cardHasPrimaryPersonIdentity(donor) && isDonorPersonNameCompatible(donor) {
          break
        }
      }
    }

    // When the survivor itself has no primary person or organization identity (such as a nameless
    // card with a photo or Make Primary), seed merged's initial person identity from the highest-
    // ranked compatible person-identity donor first so lower-ranked conflicting donors in 3+-card
    // groups cannot populate earlier per-field loops and usurp higher-ranked absorbed cards.
    if !cardHasPrimaryPersonOrOrgIdentity(survivor) {
      if let seedDonor = absorbed.first(where: { card in
        if !cardHasPrimaryPersonIdentity(card) {
          return false
        }

        return isDonorPersonNameCompatible(card)
      }) {
        func seedPersonField(
          key: String,
          normalizePersonWhitespace: Bool,
          getter: (CNContact) -> String,
          mutableGetter: (CNMutableContact) -> String,
          setter: (CNMutableContact, String) -> Void
        ) -> Bool {
          guard
            survivor.isKeyAvailable(key),
            merged.isKeyAvailable(key),
            seedDonor.isKeyAvailable(key)
          else {
            return false
          }

          let current = CountryCodeResolver.trimInvisibleAndWhitespace(mutableGetter(merged))
          if !current.isEmpty {
            return false
          }

          let candidate: String
          if normalizePersonWhitespace {
            candidate = normalizeInvisiblePersonToken(getter(seedDonor))
          } else {
            candidate = CountryCodeResolver.trimInvisibleAndWhitespace(getter(seedDonor))
          }

          guard !candidate.isEmpty else {
            return false
          }

          setter(merged, candidate)
          invalidateMergedPersonFieldsCache()
          newlyAddedFieldCount += 1
          return true
        }

        var didSeedAnyPersonField = false
        if seedPersonField(
          key: CNContactNamePrefixKey,
          normalizePersonWhitespace: false,
          getter: { $0.namePrefix },
          mutableGetter: { $0.namePrefix },
          setter: { $0.namePrefix = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if seedPersonField(
          key: CNContactGivenNameKey,
          normalizePersonWhitespace: true,
          getter: { $0.givenName },
          mutableGetter: { $0.givenName },
          setter: { $0.givenName = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if seedPersonField(
          key: CNContactMiddleNameKey,
          normalizePersonWhitespace: true,
          getter: { $0.middleName },
          mutableGetter: { $0.middleName },
          setter: { $0.middleName = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if seedPersonField(
          key: CNContactFamilyNameKey,
          normalizePersonWhitespace: false,
          getter: { $0.familyName },
          mutableGetter: { $0.familyName },
          setter: { $0.familyName = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if seedPersonField(
          key: CNContactPreviousFamilyNameKey,
          normalizePersonWhitespace: false,
          getter: { $0.previousFamilyName },
          mutableGetter: { $0.previousFamilyName },
          setter: { $0.previousFamilyName = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if seedPersonField(
          key: CNContactNameSuffixKey,
          normalizePersonWhitespace: false,
          getter: { $0.nameSuffix },
          mutableGetter: { $0.nameSuffix },
          setter: { $0.nameSuffix = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if seedPersonField(
          key: CNContactNicknameKey,
          normalizePersonWhitespace: false,
          getter: { $0.nickname },
          mutableGetter: { $0.nickname },
          setter: { $0.nickname = $1 }
        ) {
          didSeedAnyPersonField = true
        }

        if didSeedAnyPersonField {
          resetPersonCompatibilityAnchor(to: seedDonor)
        }
      }
    }

    let canReadAllPersonNameKeys =
      survivor.isKeyAvailable(CNContactGivenNameKey)
      && survivor.isKeyAvailable(CNContactMiddleNameKey)
      && survivor.isKeyAvailable(CNContactFamilyNameKey)
      && merged.isKeyAvailable(CNContactGivenNameKey)
      && merged.isKeyAvailable(CNContactMiddleNameKey)
      && merged.isKeyAvailable(CNContactFamilyNameKey)
    if canReadAllPersonNameKeys {
      let survivorSegments = personNameWordSegmentTokens(
        given: merged.givenName,
        middle: merged.middleName,
        family: merged.familyName
      )
      let survivorFieldCount = populatedNameFieldCount(
        given: merged.givenName,
        middle: merged.middleName,
        family: merged.familyName
      )
      if !survivorSegments.isEmpty {
        for donor in absorbed
        where donor.isKeyAvailable(CNContactGivenNameKey)
          && donor.isKeyAvailable(CNContactMiddleNameKey)
          && donor.isKeyAvailable(CNContactFamilyNameKey)
          && isDonorPersonNameCompatible(donor)
        {
          let donorGiven = CountryCodeResolver.trimInvisibleAndWhitespace(donor.givenName)
          let donorMiddle = CountryCodeResolver.trimInvisibleAndWhitespace(donor.middleName)
          let donorFamily = CountryCodeResolver.trimInvisibleAndWhitespace(donor.familyName)
          let donorSegments = personNameWordSegmentTokens(
            given: donorGiven,
            middle: donorMiddle,
            family: donorFamily
          )
          let donorFieldCount = populatedNameFieldCount(
            given: donorGiven,
            middle: donorMiddle,
            family: donorFamily
          )
          if donorSegments == survivorSegments && donorFieldCount > survivorFieldCount {
            merged.givenName = donorGiven
            merged.middleName = donorMiddle
            merged.familyName = donorFamily
            invalidateMergedPersonFieldsCache()
            recordAcceptedPersonDonor(donor)
            break
          }
        }
      }
    }

    struct DottedPersonSubSegment {
      let rangeIncludingDot: Range<String.Index>
      let coreWord: String
    }

    func isPersonInitialDotCharacter(_ ch: Character) -> Bool {
      if ch == "." || ch == "．" {
        return true
      } else {
        return false
      }
    }

    func splitDottedPersonSubSegments(in text: String) -> [DottedPersonSubSegment] {
      var subSegments: [DottedPersonSubSegment] = []
      var index = text.startIndex
      while index < text.endIndex {
        while index < text.endIndex && isPersonInitialDotCharacter(text[index]) {
          index = text.index(after: index)
        }

        guard index < text.endIndex else {
          break
        }

        let coreStart = index
        while index < text.endIndex && !isPersonInitialDotCharacter(text[index]) {
          index = text.index(after: index)
        }

        let coreEnd = index
        while index < text.endIndex && isPersonInitialDotCharacter(text[index]) {
          index = text.index(after: index)
        }

        let fullEnd = index
        subSegments.append(
          DottedPersonSubSegment(
            rangeIncludingDot: coreStart..<fullEnd,
            coreWord: String(text[coreStart..<coreEnd])
          )
        )
      }

      return subSegments
    }

    func trimTrailingDuplicatePersonComponents(
      from rawText: String,
      existingMiddleFolded: String,
      existingFamilyTokens: [String],
      allowMiddleUpgrade: Bool
    ) -> (cleanedText: String, upgradedMiddle: String?) {
      var cleaned = trimTrailingMatchingPersonWords(
        from: rawText,
        matchingSuffixTokens: existingFamilyTokens
      )
      var upgradedMiddle: String?
      let wordSegments = splitPersonWordSegments(in: cleaned)
      if !existingMiddleFolded.isEmpty && wordSegments.count > 1 {
        let trailingWord = wordSegments[wordSegments.count - 1].word
        let trailingFolded = foldPersonComparisonToken(trailingWord)
        if tokensOverlapInitialOrExact(trailingFolded, existingMiddleFolded) {
          if allowMiddleUpgrade
            && isSingleLetterInitial(existingMiddleFolded)
            && trailingFolded.count > 1
          {
            upgradedMiddle = trailingWord
          }

          cleaned = String(cleaned[..<wordSegments[wordSegments.count - 2].range.upperBound])
        }
      }

      guard splitPersonWordSegments(in: cleaned).count == 1 else {
        return (cleaned, upgradedMiddle)
      }

      var dottedSegments = splitDottedPersonSubSegments(in: cleaned)
      guard dottedSegments.count > 1 else {
        return (cleaned, upgradedMiddle)
      }

      if !existingFamilyTokens.isEmpty {
        var collectedFamilyTokens: [String] = []
        var cutIndex = dottedSegments.count
        while cutIndex > 1 && collectedFamilyTokens.count < existingFamilyTokens.count {
          let subTokens = foldPersonComparisonToken(dottedSegments[cutIndex - 1].coreWord)
            .split(separator: " ")
            .map(String.init)
          if subTokens.isEmpty {
            cutIndex -= 1
            continue
          }

          collectedFamilyTokens = subTokens + collectedFamilyTokens
          cutIndex -= 1
        }

        if collectedFamilyTokens == existingFamilyTokens && cutIndex >= 1 {
          cleaned = String(cleaned[..<dottedSegments[cutIndex - 1].rangeIncludingDot.upperBound])
          dottedSegments = Array(dottedSegments.prefix(cutIndex))
        }
      }

      if dottedSegments.count > 1 && !existingMiddleFolded.isEmpty {
        let existingMiddleTokens = existingMiddleFolded.split(separator: " ").map(String.init)
        var collectedMiddleTokens: [String] = []
        var cutIndex = dottedSegments.count
        while cutIndex > 1 && collectedMiddleTokens.count < existingMiddleTokens.count {
          let subTokens = foldPersonComparisonToken(dottedSegments[cutIndex - 1].coreWord)
            .split(separator: " ")
            .map(String.init)
          if subTokens.isEmpty {
            cutIndex -= 1
            continue
          }

          collectedMiddleTokens = subTokens + collectedMiddleTokens
          cutIndex -= 1
        }

        if collectedMiddleTokens == existingMiddleTokens && cutIndex >= 1 {
          cleaned = String(cleaned[..<dottedSegments[cutIndex - 1].rangeIncludingDot.upperBound])
        } else {
          let lastSub = dottedSegments[dottedSegments.count - 1]
          let lastSubFolded = foldPersonComparisonToken(lastSub.coreWord)
          if tokensOverlapInitialOrExact(lastSubFolded, existingMiddleFolded) {
            if allowMiddleUpgrade
              && upgradedMiddle == nil
              && isSingleLetterInitial(existingMiddleFolded)
              && lastSubFolded.count > 1
            {
              upgradedMiddle = lastSub.coreWord
            }

            cleaned = String(
              cleaned[..<dottedSegments[dottedSegments.count - 2].rangeIncludingDot.upperBound]
            )
          }
        }
      }

      return (cleaned, upgradedMiddle)
    }

    func doesCompoundComponentSubsumeMiddle(
      rawMiddle: String,
      rawCompoundField: String,
      atLeadingEdge: Bool
    ) -> Bool {
      let middleFolded = foldPersonComparisonToken(rawMiddle)
      let middleTokens = middleFolded.split(separator: " ").map(String.init)
      let compoundFolded = foldPersonComparisonToken(rawCompoundField)
      let compoundTokens = compoundFolded.split(separator: " ").map(String.init)
      guard !middleTokens.isEmpty && compoundTokens.count > middleTokens.count else {
        return false
      }

      let edgeSlice: [String]
      if atLeadingEdge {
        edgeSlice = Array(compoundTokens.prefix(middleTokens.count))
      } else {
        edgeSlice = Array(compoundTokens.suffix(middleTokens.count))
      }

      if edgeSlice == middleTokens {
        return true
      }

      if middleTokens.count == 1 {
        let mToken = middleTokens[0]
        let cToken = edgeSlice[0]
        if isSingleLetterInitial(mToken) && cToken.count > 1 && cToken.hasPrefix(mToken) {
          return true
        }

        if !containsKanaScalar(rawMiddle)
          && !containsKanaScalar(rawCompoundField)
          && cToken.count > mToken.count
          && cToken.hasPrefix(mToken)
          && canMatchAsAlphabeticPrefix(mToken, cToken)
        {
          return true
        }
      }

      return false
    }

    func clearSubsumedMergedMiddleName(from donor: CNContact) {
      guard
        survivor.isKeyAvailable(CNContactMiddleNameKey),
        merged.isKeyAvailable(CNContactMiddleNameKey)
      else {
        return
      }

      merged.middleName = ""
      invalidateMergedPersonFieldsCache()
      didSubsumeMiddleName = true
      let donorPhoneticMiddle = safeString(
        donor,
        key: CNContactPhoneticMiddleNameKey
      ) {
        $0.phoneticMiddleName
      }
      if donorPhoneticMiddle.isEmpty {
        acceptedPhoneticMiddle = ""
        if survivor.isKeyAvailable(CNContactPhoneticMiddleNameKey)
          && merged.isKeyAvailable(CNContactPhoneticMiddleNameKey)
        {
          merged.phoneticMiddleName = ""
        }
      }
    }

    if survivor.isKeyAvailable(CNContactGivenNameKey)
      && merged.isKeyAvailable(CNContactGivenNameKey)
      && CountryCodeResolver.trimInvisibleAndWhitespace(merged.givenName).isEmpty
    {
      let currentMiddle = mergedRawString(key: CNContactMiddleNameKey) { $0.middleName }
      let existingMiddleFolded = foldPersonComparisonToken(currentMiddle)
      let currentFamily = mergedRawString(key: CNContactFamilyNameKey) { $0.familyName }
      let existingFamilyTokens = foldPersonComparisonToken(currentFamily)
        .split(separator: " ")
        .map(String.init)
      let existingTokens = personNameTokens(
        given: merged.givenName,
        middle: currentMiddle,
        family: currentFamily
      )
      for donor in absorbed
      where donor.isKeyAvailable(CNContactGivenNameKey) && isDonorPersonNameCompatible(donor) {
        let rawCandidate = normalizeInvisiblePersonToken(donor.givenName)
        let candidate = trimTrailingDuplicatePersonComponents(
          from: rawCandidate,
          existingMiddleFolded: existingMiddleFolded,
          existingFamilyTokens: existingFamilyTokens,
          allowMiddleUpgrade: false
        ).cleanedText
        let candidateTokens = foldPersonComparisonToken(candidate)
          .split(separator: " ")
          .map(String.init)
        if !candidateTokens.isEmpty && !existingTokens.starts(with: candidateTokens) {
          merged.givenName = candidate
          invalidateMergedPersonFieldsCache()
          recordAcceptedPersonDonor(donor)
          newlyAddedFieldCount += 1
          if safeString(donor, key: CNContactMiddleNameKey, extractor: { $0.middleName }).isEmpty
            && doesCompoundComponentSubsumeMiddle(
              rawMiddle: currentMiddle,
              rawCompoundField: candidate,
              atLeadingEdge: false
            )
          {
            clearSubsumedMergedMiddleName(from: donor)
          }

          break
        }
      }
    }

    if survivor.isKeyAvailable(CNContactFamilyNameKey)
      && merged.isKeyAvailable(CNContactFamilyNameKey)
      && CountryCodeResolver.trimInvisibleAndWhitespace(merged.familyName).isEmpty
    {
      let currentGiven = mergedRawString(key: CNContactGivenNameKey) { $0.givenName }
      let existingGivenTokens = foldPersonComparisonToken(currentGiven)
        .split(separator: " ")
        .map(String.init)
      let currentMiddle = mergedRawString(key: CNContactMiddleNameKey) { $0.middleName }
      let existingTokens = personNameTokens(
        given: currentGiven,
        middle: currentMiddle,
        family: merged.familyName
      )
      for donor in absorbed
      where donor.isKeyAvailable(CNContactFamilyNameKey) && isDonorPersonNameCompatible(donor) {
        let rawCandidate = CountryCodeResolver.trimInvisibleAndWhitespace(donor.familyName)
        let candidate: String
        if safeString(donor, key: CNContactGivenNameKey, extractor: { $0.givenName }).isEmpty,
          let detachedFamily = detachLeadingMatchingPersonWords(
            from: rawCandidate,
            matchingPrefixTokens: existingGivenTokens
          )
        {
          candidate = CountryCodeResolver.trimInvisibleAndWhitespace(detachedFamily)
        } else {
          candidate = rawCandidate
        }

        let candidateTokens = foldPersonComparisonToken(candidate)
          .split(separator: " ")
          .map(String.init)
        if !candidateTokens.isEmpty
          && Array(existingTokens.suffix(candidateTokens.count)) != candidateTokens
        {
          merged.familyName = candidate
          invalidateMergedPersonFieldsCache()
          recordAcceptedPersonDonor(donor)
          newlyAddedFieldCount += 1
          if safeString(donor, key: CNContactMiddleNameKey, extractor: { $0.middleName }).isEmpty
            && doesCompoundComponentSubsumeMiddle(
              rawMiddle: currentMiddle,
              rawCompoundField: candidate,
              atLeadingEdge: true
            )
          {
            clearSubsumedMergedMiddleName(from: donor)
          }

          break
        }
      }
    }

    if survivor.isKeyAvailable(CNContactMiddleNameKey)
      && merged.isKeyAvailable(CNContactMiddleNameKey)
      && CountryCodeResolver.trimInvisibleAndWhitespace(merged.middleName).isEmpty
    {
      let currentGiven = mergedRawString(key: CNContactGivenNameKey) { $0.givenName }
      let currentFamily = mergedRawString(key: CNContactFamilyNameKey) { $0.familyName }
      let givenTokens = foldPersonComparisonToken(currentGiven)
        .split(separator: " ")
        .map(String.init)
      let familyTokens = foldPersonComparisonToken(currentFamily)
        .split(separator: " ")
        .map(String.init)
      let exactBoundaryTokens = Set(givenTokens).union(familyTokens)
      let interiorTokens = Set(givenTokens.dropFirst()).union(familyTokens.dropLast())
      for donor in absorbed
      where donor.isKeyAvailable(CNContactMiddleNameKey) && isDonorPersonNameCompatible(donor) {
        let candidate = CountryCodeResolver.trimInvisibleAndWhitespace(donor.middleName)
        let candidateFolded = foldPersonComparisonToken(candidate)
        let candidateTokens = candidateFolded.split(separator: " ").map(String.init)
        let allCandidateTokensOnBoundary: Bool
        if candidateTokens.isEmpty {
          allCandidateTokensOnBoundary = false
        } else {
          allCandidateTokensOnBoundary = candidateTokens.allSatisfy { token in
            return exactBoundaryTokens.contains(token)
          }
        }

        let duplicatesBoundary =
          exactBoundaryTokens.contains(candidateFolded) || allCandidateTokensOnBoundary
        let overlapsInterior = interiorTokens.contains { token in
          return tokensOverlapInitialOrExact(token, candidateFolded)
        }

        let donorGiven = safeString(donor, key: CNContactGivenNameKey) { $0.givenName }
        let donorFamily = safeString(donor, key: CNContactFamilyNameKey) { $0.familyName }
        let subsumedByCompoundGiven =
          doesCompoundComponentSubsumeMiddle(
            rawMiddle: candidate,
            rawCompoundField: currentGiven,
            atLeadingEdge: false
          )
          && !doesCompoundComponentSubsumeMiddle(
            rawMiddle: candidate,
            rawCompoundField: donorGiven,
            atLeadingEdge: false
          )
        let subsumedByCompoundFamily =
          doesCompoundComponentSubsumeMiddle(
            rawMiddle: candidate,
            rawCompoundField: currentFamily,
            atLeadingEdge: true
          )
          && !doesCompoundComponentSubsumeMiddle(
            rawMiddle: candidate,
            rawCompoundField: donorFamily,
            atLeadingEdge: true
          )
        let subsumedByCompoundBoundary = subsumedByCompoundGiven || subsumedByCompoundFamily

        if !candidateFolded.isEmpty
          && !duplicatesBoundary
          && !overlapsInterior
          && !subsumedByCompoundBoundary
        {
          merged.middleName = candidate
          invalidateMergedPersonFieldsCache()
          recordAcceptedPersonDonor(donor)
          newlyAddedFieldCount += 1
          break
        }
      }
    }

    // Upgrade 1-letter initial given/middle names (e.g. "D." -> "Daniel", "M." -> "Michelle")
    // when a compatible absorbed duplicate card carries the expanded name, stripping any trailing
    // tokens that already appear in middleName or familyName so names never duplicate.
    if survivor.isKeyAvailable(CNContactGivenNameKey)
      && merged.isKeyAvailable(CNContactGivenNameKey)
    {
      let currentGivenFolded = foldPersonComparisonToken(merged.givenName)
      if isSingleLetterInitial(currentGivenFolded) {
        let currentFamily = mergedRawString(key: CNContactFamilyNameKey) { $0.familyName }
        let existingFamilyTokens = foldPersonComparisonToken(currentFamily)
          .split(separator: " ")
          .map(String.init)
        let canUpgradeMiddle =
          survivor.isKeyAvailable(CNContactMiddleNameKey)
          && merged.isKeyAvailable(CNContactMiddleNameKey)
        for donor in absorbed
        where donor.isKeyAvailable(CNContactGivenNameKey) && isDonorPersonNameCompatible(donor) {
          let donorGiven = normalizeInvisiblePersonToken(donor.givenName)
          let currentMiddle = mergedRawString(key: CNContactMiddleNameKey) { $0.middleName }
          let existingMiddleFolded = foldPersonComparisonToken(currentMiddle)
          let trimmedResult = trimTrailingDuplicatePersonComponents(
            from: donorGiven,
            existingMiddleFolded: existingMiddleFolded,
            existingFamilyTokens: existingFamilyTokens,
            allowMiddleUpgrade: canUpgradeMiddle
          )
          let cleanedDonorGiven = trimmedResult.cleanedText
          let upgradedMiddleFromGiven = trimmedResult.upgradedMiddle
          let remainingDotted = splitDottedPersonSubSegments(in: cleanedDonorGiven)
          let conflictsWithPopulatedMiddle: Bool
          if !existingMiddleFolded.isEmpty
            && splitPersonWordSegments(in: cleanedDonorGiven).count == 1
            && remainingDotted.count > 1
            && foldPersonComparisonToken(remainingDotted[0].coreWord) == currentGivenFolded
          {
            conflictsWithPopulatedMiddle = true
          } else {
            conflictsWithPopulatedMiddle = false
          }

          let cleanedGivenFolded = foldPersonComparisonToken(cleanedDonorGiven)
          if !conflictsWithPopulatedMiddle
            && cleanedGivenFolded.count > 1
            && cleanedGivenFolded.hasPrefix(currentGivenFolded)
          {
            merged.givenName = cleanedDonorGiven
            recordAcceptedPersonDonor(donor)
            newlyAddedFieldCount += 1
            if let upgradedMiddleFromGiven, canUpgradeMiddle {
              merged.middleName = upgradedMiddleFromGiven
              newlyAddedFieldCount += 1
            } else if canUpgradeMiddle
              && safeString(donor, key: CNContactMiddleNameKey, extractor: { $0.middleName })
                .isEmpty
              && doesCompoundComponentSubsumeMiddle(
                rawMiddle: currentMiddle,
                rawCompoundField: cleanedDonorGiven,
                atLeadingEdge: false
              )
            {
              clearSubsumedMergedMiddleName(from: donor)
            }

            invalidateMergedPersonFieldsCache()
            break
          } else if cleanedGivenFolded == currentGivenFolded,
            let upgradedMiddleFromGiven,
            canUpgradeMiddle
          {
            merged.middleName = upgradedMiddleFromGiven
            invalidateMergedPersonFieldsCache()
            recordAcceptedPersonDonor(donor)
            newlyAddedFieldCount += 1
            break
          }
        }
      }
    }

    if survivor.isKeyAvailable(CNContactMiddleNameKey)
      && merged.isKeyAvailable(CNContactMiddleNameKey)
    {
      let rawCurrentMiddle = merged.middleName
      let currentMiddleFolded = foldPersonComparisonToken(rawCurrentMiddle)
      let currentMiddleHasKana = containsKanaScalar(rawCurrentMiddle)
      if !currentMiddleFolded.isEmpty && !currentMiddleHasKana {
        let currentFamily = mergedRawString(key: CNContactFamilyNameKey) { $0.familyName }
        let existingFamilyTokens = foldPersonComparisonToken(currentFamily)
          .split(separator: " ")
          .map(String.init)
        for donor in absorbed
        where donor.isKeyAvailable(CNContactMiddleNameKey) && isDonorPersonNameCompatible(donor) {
          let donorMiddle = normalizeInvisiblePersonToken(donor.middleName)
          if containsKanaScalar(donorMiddle) {
            continue
          }

          let cleanedDonorMiddle = trimTrailingDuplicatePersonComponents(
            from: donorMiddle,
            existingMiddleFolded: "",
            existingFamilyTokens: existingFamilyTokens,
            allowMiddleUpgrade: false
          ).cleanedText
          let cleanedMiddleFolded = foldPersonComparisonToken(cleanedDonorMiddle)
          let canExpandMiddle: Bool
          if isSingleLetterInitial(currentMiddleFolded) {
            if cleanedMiddleFolded.count > 1 && cleanedMiddleFolded.hasPrefix(currentMiddleFolded) {
              canExpandMiddle = true
            } else {
              canExpandMiddle = false
            }
          } else if cleanedMiddleFolded.count > currentMiddleFolded.count
            && cleanedMiddleFolded.hasPrefix(currentMiddleFolded)
            && canMatchAsAlphabeticPrefix(currentMiddleFolded, cleanedMiddleFolded)
          {
            canExpandMiddle = true
          } else {
            canExpandMiddle = false
          }

          if canExpandMiddle {
            merged.middleName = cleanedDonorMiddle
            invalidateMergedPersonFieldsCache()
            recordAcceptedPersonDonor(donor)
            newlyAddedFieldCount += 1
            break
          }
        }
      }
    }

    fillCompatiblePersonScalarIfEmpty(
      key: CNContactNamePrefixKey,
      from: absorbed,
      getter: { $0.namePrefix },
      mutableGetter: { $0.namePrefix },
      setter: { $0.namePrefix = $1 }
    )
    fillCompatiblePersonScalarIfEmpty(
      key: CNContactPreviousFamilyNameKey,
      from: absorbed,
      getter: { $0.previousFamilyName },
      mutableGetter: { $0.previousFamilyName },
      setter: { $0.previousFamilyName = $1 }
    )
    fillCompatiblePersonScalarIfEmpty(
      key: CNContactNameSuffixKey,
      from: absorbed,
      getter: { $0.nameSuffix },
      mutableGetter: { $0.nameSuffix },
      setter: { $0.nameSuffix = $1 }
    )
    fillCompatiblePersonScalarIfEmpty(
      key: CNContactNicknameKey,
      from: absorbed,
      getter: { $0.nickname },
      mutableGetter: { $0.nickname },
      setter: { $0.nickname = $1 }
    )
    func hasMergedPrimaryStructuredPersonOrNickname() -> Bool {
      let prefix = mergedPersonString(key: CNContactNamePrefixKey) { $0.namePrefix }
      let given = mergedPersonString(key: CNContactGivenNameKey) { $0.givenName }
      let middle = mergedPersonString(key: CNContactMiddleNameKey) { $0.middleName }
      let family = mergedPersonString(key: CNContactFamilyNameKey) { $0.familyName }
      let suffix = mergedPersonString(key: CNContactNameSuffixKey) { $0.nameSuffix }
      let nickname = mergedPersonString(key: CNContactNicknameKey) { $0.nickname }
      if !prefix.isEmpty
        || !given.isEmpty
        || !middle.isEmpty
        || !family.isEmpty
        || !suffix.isEmpty
        || !nickname.isEmpty
      {
        return true
      } else {
        return false
      }
    }

    func hasMergedPrimaryPersonIdentity() -> Bool {
      let prevFamily = mergedPersonString(key: CNContactPreviousFamilyNameKey) {
        $0.previousFamilyName
      }
      if hasMergedPrimaryStructuredPersonOrNickname() || !prevFamily.isEmpty {
        return true
      } else {
        return false
      }
    }

    func hasMergedAnyPhoneticPersonFields() -> Bool {
      let pGiven = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
      )
      let pMiddle = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
      )
      let pFamily = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
      )
      if !pGiven.isEmpty || !pMiddle.isEmpty || !pFamily.isEmpty {
        return true
      } else {
        return false
      }
    }

    if let orgAnchor = organizationIdentityAnchorCard {
      if survivor.isKeyAvailable(CNContactOrganizationNameKey)
        && merged.isKeyAvailable(CNContactOrganizationNameKey)
      {
        let currentOrg = merged.organizationName
        if CountryCodeResolver.trimInvisibleAndWhitespace(currentOrg).isEmpty {
          if !currentOrg.isEmpty {
            merged.organizationName = ""
          }

          for donor in absorbed
          where donor.isKeyAvailable(CNContactOrganizationNameKey)
            && areOrganizationCardsCompatible(orgAnchor, donor)
          {
            let candidate = CountryCodeResolver.trimInvisibleAndWhitespace(donor.organizationName)
            if !candidate.isEmpty {
              merged.organizationName = candidate
              newlyAddedFieldCount += 1
              break
            }
          }
        }
      }
    } else if hasMergedPrimaryStructuredPersonOrNickname()
      || (!hasMergedPrimaryPersonIdentity()
        && primaryPersonAnchorCard == nil
        && !hasMergedAnyPhoneticPersonFields()
        && phoneticPersonAnchorCard == nil)
    {
      fillScalarIfEmpty(
        key: CNContactOrganizationNameKey,
        getter: { $0.organizationName },
        mutableGetter: { $0.organizationName },
        setter: { $0.organizationName = $1 }
      )
    } else if survivor.isKeyAvailable(CNContactOrganizationNameKey)
      && merged.isKeyAvailable(CNContactOrganizationNameKey)
    {
      let currentOrg = merged.organizationName
      if CountryCodeResolver.trimInvisibleAndWhitespace(currentOrg).isEmpty {
        if !currentOrg.isEmpty {
          merged.organizationName = ""
        }

        if let personAnchor = primaryPersonAnchorCard,
          personAnchor.identifier != survivor.identifier,
          personAnchor.isKeyAvailable(CNContactOrganizationNameKey)
        {
          let anchorOrg = CountryCodeResolver.trimInvisibleAndWhitespace(
            personAnchor.organizationName
          )
          if !anchorOrg.isEmpty {
            merged.organizationName = anchorOrg
            newlyAddedFieldCount += 1
          }
        }
      }
    }

    fillScalarIfEmpty(
      key: CNContactDepartmentNameKey,
      getter: { $0.departmentName },
      mutableGetter: { $0.departmentName },
      setter: { $0.departmentName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactJobTitleKey,
      getter: { $0.jobTitle },
      mutableGetter: { $0.jobTitle },
      setter: { $0.jobTitle = $1 }
    )

    let allGroupCards = [survivor] + absorbed
    let survivorOriginalPhoneticGiven = safeString(
      survivor,
      key: CNContactPhoneticGivenNameKey
    ) {
      $0.phoneticGivenName
    }
    let survivorOriginalPhoneticMiddle = safeString(
      survivor,
      key: CNContactPhoneticMiddleNameKey
    ) {
      $0.phoneticMiddleName
    }
    let survivorOriginalPhoneticFamily = safeString(
      survivor,
      key: CNContactPhoneticFamilyNameKey
    ) {
      $0.phoneticFamilyName
    }
    let survivorOriginalPhoneticOrg = safeString(
      survivor,
      key: CNContactPhoneticOrganizationNameKey
    ) {
      $0.phoneticOrganizationName
    }

    func cleanInvisiblePhoneticFieldIfEmpty(
      key: String,
      mutableGetter: (CNMutableContact) -> String,
      setter: (CNMutableContact, String) -> Void
    ) {
      guard survivor.isKeyAvailable(key) && merged.isKeyAvailable(key) else {
        return
      }

      let current = mutableGetter(merged)
      if CountryCodeResolver.cleanEmailOrURLString(current).isEmpty && !current.isEmpty {
        setter(merged, "")
      }
    }

    cleanInvisiblePhoneticFieldIfEmpty(
      key: CNContactPhoneticGivenNameKey,
      mutableGetter: { $0.phoneticGivenName },
      setter: { $0.phoneticGivenName = $1 }
    )
    cleanInvisiblePhoneticFieldIfEmpty(
      key: CNContactPhoneticMiddleNameKey,
      mutableGetter: { $0.phoneticMiddleName },
      setter: { $0.phoneticMiddleName = $1 }
    )
    cleanInvisiblePhoneticFieldIfEmpty(
      key: CNContactPhoneticFamilyNameKey,
      mutableGetter: { $0.phoneticFamilyName },
      setter: { $0.phoneticFamilyName = $1 }
    )
    cleanInvisiblePhoneticFieldIfEmpty(
      key: CNContactPhoneticOrganizationNameKey,
      mutableGetter: { $0.phoneticOrganizationName },
      setter: { $0.phoneticOrganizationName = $1 }
    )

    func hasMergedCorePersonName() -> Bool {
      let given = mergedPersonString(key: CNContactGivenNameKey) { $0.givenName }
      let middle = mergedPersonString(key: CNContactMiddleNameKey) { $0.middleName }
      let family = mergedPersonString(key: CNContactFamilyNameKey) { $0.familyName }
      if !given.isEmpty || !middle.isEmpty || !family.isEmpty {
        return true
      } else {
        return false
      }
    }

    func cardHasCorePersonName(_ card: CNContact) -> Bool {
      let given = safeString(card, key: CNContactGivenNameKey) { $0.givenName }
      let middle = safeString(card, key: CNContactMiddleNameKey) { $0.middleName }
      let family = safeString(card, key: CNContactFamilyNameKey) { $0.familyName }
      if !given.isEmpty || !middle.isEmpty || !family.isEmpty {
        return true
      } else {
        return false
      }
    }

    func hasMergedPrimaryPersonOrOrgIdentity() -> Bool {
      let org = mergedPersonString(key: CNContactOrganizationNameKey) { $0.organizationName }
      if hasMergedPrimaryPersonIdentity() || !org.isEmpty {
        return true
      } else {
        return false
      }
    }

    func hasMergedAnyPhoneticPersonIdentity() -> Bool {
      return hasMergedAnyPhoneticPersonFields()
    }

    // Normalize contactType symmetrically to match the effective primary or phonetic identity of
    // the primary survivor (or the absorbed donor when the primary survivor lacked a primary/
    // phonetic identity), preserving .organization across org-only .person survivors and primary/
    // phonetic .organization cards that carry their own contact-person fields.
    if survivor.isKeyAvailable(CNContactTypeKey) && merged.isKeyAvailable(CNContactTypeKey) {
      if cardHasOrganizationIdentity(survivor) {
        merged.contactType = .organization
      } else if cardHasPrimaryPersonIdentity(survivor)
        || cardIsPhoneticOnlyPersonIdentity(survivor)
      {
        merged.contactType = .person
      } else if !cardHasPrimaryPersonOrOrgIdentity(survivor) {
        if organizationIdentityAnchorCard != nil {
          merged.contactType = .organization
        } else if primaryPersonAnchorCard != nil
          || phoneticPersonAnchorCard != nil
          || hasMergedPrimaryPersonIdentity()
        {
          merged.contactType = .person
        } else if hasMergedPrimaryPersonOrOrgIdentity() {
          if let topPrimaryDonor = absorbed.first(where: { card in
            return cardHasPrimaryPersonOrOrgIdentity(card)
          }) {
            if cardHasOrganizationIdentity(topPrimaryDonor) {
              merged.contactType = .organization
            } else {
              merged.contactType = .person
            }
          }
        } else if cardHasAnyPhoneticIdentity(survivor) {
          if cardIsPhoneticOrganizationIdentity(survivor) {
            merged.contactType = .organization
          } else {
            merged.contactType = .person
          }
        } else if let topPhoneticDonor = absorbed.first(where: { card in
          return cardHasAnyPhoneticIdentity(card)
        }) {
          if cardHasOrganizationIdentity(topPhoneticDonor)
            || cardIsPhoneticOrganizationIdentity(topPhoneticDonor)
          {
            merged.contactType = .organization
          } else {
            merged.contactType = .person
          }
        }
      } else {
        merged.contactType = .person
      }
    }

    func isMergedOrganizationPrimaryIdentity() -> Bool {
      let mergedOrg = mergedPersonString(key: CNContactOrganizationNameKey) {
        $0.organizationName
      }
      let mergedPhoneticOrg = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticOrganizationNameKey) {
          $0.phoneticOrganizationName
        }
      )
      let mergedIsOrgType =
        merged.isKeyAvailable(CNContactTypeKey) && merged.contactType == .organization
      if !mergedOrg.isEmpty {
        if mergedIsOrgType {
          return true
        }

        if hasMergedPrimaryStructuredPersonOrNickname() {
          return false
        } else {
          return true
        }
      }

      if !mergedPhoneticOrg.isEmpty {
        if mergedIsOrgType {
          return true
        }

        if hasMergedPrimaryPersonIdentity() || hasMergedAnyPhoneticPersonIdentity() {
          return false
        } else {
          return true
        }
      }

      return false
    }

    func isCardCompatibleWithMergedOrganization(_ card: CNContact) -> Bool {
      guard cardHasOrganizationIdentity(card) else {
        return false
      }

      let mergedOrg = mergedPersonString(key: CNContactOrganizationNameKey) {
        $0.organizationName
      }
      let mergedPhoneticOrg = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticOrganizationNameKey) {
          $0.phoneticOrganizationName
        }
      )
      let cardOrg = safeString(card, key: CNContactOrganizationNameKey) { $0.organizationName }
      let cardPhoneticOrg = safeString(card, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }

      if !mergedOrg.isEmpty && !cardOrg.isEmpty {
        if !nameComponentsMatch(mergedOrg, cardOrg) {
          return false
        }

        if !mergedPhoneticOrg.isEmpty
          && !cardPhoneticOrg.isEmpty
          && foldPhoneticToken(mergedPhoneticOrg) != foldPhoneticToken(cardPhoneticOrg)
        {
          return false
        }

        return true
      }

      if !mergedPhoneticOrg.isEmpty
        && !cardPhoneticOrg.isEmpty
        && foldPhoneticToken(mergedPhoneticOrg) == foldPhoneticToken(cardPhoneticOrg)
      {
        return true
      }

      return false
    }

    func isFallbackPhoneticDonorCompatible(
      _ card: CNContact,
      forNameKey nameKey: String,
      primarySource: CNContact
    ) -> Bool {
      if card.identifier == primarySource.identifier {
        return true
      }

      if nameKey == CNContactOrganizationNameKey {
        if isMergedOrganizationPrimaryIdentity() {
          guard cardHasOrganizationIdentity(card) else {
            return false
          }

          if hasMergedPrimaryPersonIdentity() {
            if cardHasPrimaryPersonIdentity(card) {
              return isDonorPersonNameCompatible(card)
            }

            if cardHasAnyPhoneticPersonIdentity(card) {
              let dPGiven = foldPhoneticToken(
                safeString(card, key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
              )
              let dPMiddle = foldPhoneticToken(
                safeString(card, key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
              )
              let dPFamily = foldPhoneticToken(
                safeString(card, key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
              )
              if !acceptedPhoneticGiven.isEmpty
                && !dPGiven.isEmpty
                && acceptedPhoneticGiven != dPGiven
              {
                return false
              }

              if !acceptedPhoneticMiddle.isEmpty
                && !dPMiddle.isEmpty
                && acceptedPhoneticMiddle != dPMiddle
              {
                return false
              }

              if !acceptedPhoneticFamily.isEmpty
                && !dPFamily.isEmpty
                && acceptedPhoneticFamily != dPFamily
              {
                return false
              }
            }

            return true
          }

          let hasAcceptedPhoneticPerson =
            !acceptedPhoneticGiven.isEmpty
            || !acceptedPhoneticMiddle.isEmpty
            || !acceptedPhoneticFamily.isEmpty
          if hasAcceptedPhoneticPerson {
            if cardHasPrimaryPersonIdentity(card) {
              return isDonorPersonNameCompatible(card)
            }

            if cardHasAnyPhoneticPersonIdentity(card) {
              let dPGiven = safeString(card, key: CNContactPhoneticGivenNameKey) {
                $0.phoneticGivenName
              }
              let dPMiddle = safeString(card, key: CNContactPhoneticMiddleNameKey) {
                $0.phoneticMiddleName
              }
              let dPFamily = safeString(card, key: CNContactPhoneticFamilyNameKey) {
                $0.phoneticFamilyName
              }
              return arePhoneticPersonTuplesCompatible(
                targetGiven: acceptedPhoneticGiven,
                targetMiddle: acceptedPhoneticMiddle,
                targetFamily: acceptedPhoneticFamily,
                donorGiven: dPGiven,
                donorMiddle: dPMiddle,
                donorFamily: dPFamily
              )
            }
          }

          return true
        }

        if cardHasOrganizationIdentity(card) {
          return false
        }

        if hasMergedPrimaryPersonIdentity() {
          return isDonorPersonNameCompatible(card)
        }

        return false
      }

      if isMergedOrganizationPrimaryIdentity() {
        guard isCardCompatibleWithMergedOrganization(card) else {
          return false
        }
      } else if cardHasOrganizationIdentity(card) {
        return false
      }

      return isDonorPersonNameCompatible(card)
    }

    func reconcilePhoneticComponent(
      nameKey: String,
      phoneticKey: String,
      mergedNameGetter: (CNMutableContact) -> String,
      primarySource: CNContact,
      nameGetter: (CNContact) -> String,
      phoneticGetter: (CNContact) -> String,
      phoneticSetter: (CNMutableContact, String) -> Void
    ) {
      guard
        survivor.isKeyAvailable(phoneticKey),
        merged.isKeyAvailable(phoneticKey),
        survivor.isKeyAvailable(nameKey),
        merged.isKeyAvailable(nameKey)
      else {
        return
      }

      let trimmedMergedName = normalizeInvisiblePersonToken(
        mergedRawString(key: nameKey, extractor: mergedNameGetter)
      )
      let primarySourceName = normalizeInvisiblePersonToken(
        safeString(primarySource, key: nameKey, extractor: nameGetter)
      )
      let primarySourcePhonetic = safeString(
        primarySource,
        key: phoneticKey,
        extractor: phoneticGetter
      )

      var resolvedPhonetic = ""
      if trimmedMergedName.isEmpty {
        if nameKey == CNContactOrganizationNameKey {
          let keepPhoneticOnlyOrg = !hasMergedPrimaryPersonOrOrgIdentity()
          let keepOrgCardPhoneticIdentity =
            cardHasOrganizationIdentity(primarySource)
            && (!merged.isKeyAvailable(CNContactTypeKey) || merged.contactType == .organization)
          let keepPersonOwnedPhoneticOrg =
            hasMergedPrimaryPersonIdentity()
            && !isMergedOrganizationPrimaryIdentity()
            && cardHasPrimaryPersonIdentity(primarySource)
            && !cardHasOrganizationIdentity(primarySource)
            && isDonorPersonNameCompatible(primarySource)
          if primarySourceName.isEmpty
            && (keepPhoneticOnlyOrg || keepOrgCardPhoneticIdentity || keepPersonOwnedPhoneticOrg)
          {
            resolvedPhonetic = primarySourcePhonetic
          }

          if resolvedPhonetic.isEmpty
            && hasMergedPrimaryPersonIdentity()
            && !isMergedOrganizationPrimaryIdentity()
          {
            for card in allGroupCards
            where card.identifier != primarySource.identifier
              && isFallbackPhoneticDonorCompatible(
                card,
                forNameKey: nameKey,
                primarySource: primarySource
              )
            {
              let cardName = normalizeInvisiblePersonToken(
                safeString(card, key: nameKey, extractor: nameGetter)
              )
              if cardName.isEmpty {
                let candidatePhonetic = safeString(
                  card,
                  key: phoneticKey,
                  extractor: phoneticGetter
                )
                if !candidatePhonetic.isEmpty {
                  resolvedPhonetic = candidatePhonetic
                  if cardHasPrimaryPersonIdentity(card) {
                    recordAcceptedPersonDonor(card)
                  }

                  break
                }
              }
            }
          }
        } else if primarySourceName.isEmpty
          && !(nameKey == CNContactMiddleNameKey && didSubsumeMiddleName)
          && (cardHasPrimaryPersonOrOrgIdentity(primarySource)
            || !hasMergedPrimaryPersonOrOrgIdentity()
            || isCardCompatibleWithMergedOrganization(primarySource))
        {
          resolvedPhonetic = primarySourcePhonetic
        }
      } else if nameComponentsMatch(trimmedMergedName, primarySourceName)
        && !primarySourcePhonetic.isEmpty
      {
        resolvedPhonetic = primarySourcePhonetic
      } else {
        for card in allGroupCards
        where isFallbackPhoneticDonorCompatible(
          card,
          forNameKey: nameKey,
          primarySource: primarySource
        ) {
          let cardName = safeString(card, key: nameKey, extractor: nameGetter)
          if nameComponentsMatch(trimmedMergedName, cardName) {
            let candidatePhonetic = safeString(card, key: phoneticKey, extractor: phoneticGetter)
            if !candidatePhonetic.isEmpty {
              resolvedPhonetic = candidatePhonetic
              if nameKey != CNContactOrganizationNameKey && cardHasPrimaryPersonIdentity(card) {
                recordAcceptedPersonDonor(card)
              }

              break
            }
          }
        }

        if resolvedPhonetic.isEmpty
          && !primarySourceName.isEmpty
          && !primarySourcePhonetic.isEmpty
        {
          let foldedMerged = foldPersonComparisonToken(trimmedMergedName)
          let foldedPrimary = foldPersonComparisonToken(primarySourceName)
          let primaryExpandedToMerged: Bool
          if nameKey == CNContactGivenNameKey {
            primaryExpandedToMerged = tokensOverlapInitialOrExact(foldedPrimary, foldedMerged)
          } else if nameKey == CNContactMiddleNameKey
            && !containsKanaScalar(primarySourceName)
            && !containsKanaScalar(trimmedMergedName)
          {
            if middleTokensConflict(foldedPrimary, foldedMerged) {
              primaryExpandedToMerged = false
            } else {
              primaryExpandedToMerged = true
            }
          } else {
            primaryExpandedToMerged = false
          }

          if primaryExpandedToMerged {
            resolvedPhonetic = primarySourcePhonetic
          }
        }
      }

      phoneticSetter(merged, resolvedPhonetic)
    }

    func reconcileAllPhoneticComponents(
      personSource: CNContact,
      orgSource: CNContact
    ) {
      if cardHasPrimaryPersonIdentity(personSource) {
        recordAcceptedPersonDonor(personSource)
      }

      reconcilePhoneticComponent(
        nameKey: CNContactOrganizationNameKey,
        phoneticKey: CNContactPhoneticOrganizationNameKey,
        mergedNameGetter: { $0.organizationName },
        primarySource: orgSource,
        nameGetter: { $0.organizationName },
        phoneticGetter: { $0.phoneticOrganizationName },
        phoneticSetter: { $0.phoneticOrganizationName = $1 }
      )
      reconcilePhoneticComponent(
        nameKey: CNContactFamilyNameKey,
        phoneticKey: CNContactPhoneticFamilyNameKey,
        mergedNameGetter: { $0.familyName },
        primarySource: personSource,
        nameGetter: { $0.familyName },
        phoneticGetter: { $0.phoneticFamilyName },
        phoneticSetter: { $0.phoneticFamilyName = $1 }
      )
      reconcilePhoneticComponent(
        nameKey: CNContactGivenNameKey,
        phoneticKey: CNContactPhoneticGivenNameKey,
        mergedNameGetter: { $0.givenName },
        primarySource: personSource,
        nameGetter: { $0.givenName },
        phoneticGetter: { $0.phoneticGivenName },
        phoneticSetter: { $0.phoneticGivenName = $1 }
      )
      reconcilePhoneticComponent(
        nameKey: CNContactMiddleNameKey,
        phoneticKey: CNContactPhoneticMiddleNameKey,
        mergedNameGetter: { $0.middleName },
        primarySource: personSource,
        nameGetter: { $0.middleName },
        phoneticGetter: { $0.phoneticMiddleName },
        phoneticSetter: { $0.phoneticMiddleName = $1 }
      )
    }

    func backfillCompatibleOrganizationContactPersonPhonetics(from candidates: [CNContact]) {
      guard isMergedOrganizationPrimaryIdentity() && !hasMergedPrimaryPersonIdentity() else {
        return
      }

      var curPGiven = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
      )
      var curPMiddle = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
      )
      var curPFamily = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
      )

      for donor in candidates
      where isCardCompatibleWithMergedOrganization(donor)
        && !cardHasPrimaryPersonIdentity(donor)
      {
        let dPGiven = safeString(donor, key: CNContactPhoneticGivenNameKey) {
          $0.phoneticGivenName
        }
        let dPMiddle = safeString(donor, key: CNContactPhoneticMiddleNameKey) {
          $0.phoneticMiddleName
        }
        let dPFamily = safeString(donor, key: CNContactPhoneticFamilyNameKey) {
          $0.phoneticFamilyName
        }
        if dPGiven.isEmpty && dPMiddle.isEmpty && dPFamily.isEmpty {
          continue
        }

        let hasCurrentPhoneticPerson =
          !curPGiven.isEmpty || !curPMiddle.isEmpty || !curPFamily.isEmpty
        let isCompatibleRep: Bool
        if !hasCurrentPhoneticPerson {
          isCompatibleRep = true
        } else {
          isCompatibleRep = arePhoneticPersonTuplesCompatible(
            targetGiven: curPGiven,
            targetMiddle: curPMiddle,
            targetFamily: curPFamily,
            donorGiven: dPGiven,
            donorMiddle: dPMiddle,
            donorFamily: dPFamily
          )
        }

        guard isCompatibleRep else {
          continue
        }

        if curPGiven.isEmpty
          && !dPGiven.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticGivenNameKey)
          && merged.isKeyAvailable(CNContactPhoneticGivenNameKey)
        {
          merged.phoneticGivenName = dPGiven
          curPGiven = dPGiven
        }

        if curPMiddle.isEmpty
          && !dPMiddle.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticMiddleNameKey)
          && merged.isKeyAvailable(CNContactPhoneticMiddleNameKey)
        {
          merged.phoneticMiddleName = dPMiddle
          curPMiddle = dPMiddle
        }

        if curPFamily.isEmpty
          && !dPFamily.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticFamilyNameKey)
          && merged.isKeyAvailable(CNContactPhoneticFamilyNameKey)
        {
          merged.phoneticFamilyName = dPFamily
          curPFamily = dPFamily
        }
      }
    }

    func backfillCompatibleEmptyComponentPersonPhonetics(from candidates: [CNContact]) {
      guard hasMergedPrimaryPersonIdentity() else {
        return
      }

      let mergedGiven = mergedPersonString(key: CNContactGivenNameKey) { $0.givenName }
      let mergedMiddle: String
      let canBackfillMiddle: Bool
      if didSubsumeMiddleName {
        mergedMiddle = ""
        canBackfillMiddle = false
      } else {
        mergedMiddle = mergedPersonString(key: CNContactMiddleNameKey) { $0.middleName }
        canBackfillMiddle = mergedMiddle.isEmpty
      }

      let mergedFamily = mergedPersonString(key: CNContactFamilyNameKey) { $0.familyName }
      guard mergedGiven.isEmpty || canBackfillMiddle || mergedFamily.isEmpty else {
        return
      }

      let isOrgMerge = isMergedOrganizationPrimaryIdentity()
      var curPGiven = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
      )
      var curPMiddle: String
      if didSubsumeMiddleName {
        curPMiddle = ""
      } else {
        curPMiddle = CountryCodeResolver.cleanEmailOrURLString(
          mergedPersonString(key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
        )
      }

      var curPFamily = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
      )

      for donor in candidates where cardHasPrimaryPersonIdentity(donor) {
        if isOrgMerge {
          if !isCardCompatibleWithMergedOrganization(donor) {
            continue
          }
        } else if cardHasOrganizationIdentity(donor) {
          continue
        }

        guard isDonorPersonNameCompatible(donor) else {
          continue
        }

        let dGiven = safeString(donor, key: CNContactGivenNameKey) { $0.givenName }
        let dMiddle: String
        let dPMiddle: String
        if didSubsumeMiddleName {
          dMiddle = ""
          dPMiddle = ""
        } else {
          dMiddle = safeString(donor, key: CNContactMiddleNameKey) { $0.middleName }
          dPMiddle = safeString(donor, key: CNContactPhoneticMiddleNameKey) {
            $0.phoneticMiddleName
          }
        }

        let dFamily = safeString(donor, key: CNContactFamilyNameKey) { $0.familyName }
        let dPGiven = safeString(donor, key: CNContactPhoneticGivenNameKey) {
          $0.phoneticGivenName
        }
        let dPFamily = safeString(donor, key: CNContactPhoneticFamilyNameKey) {
          $0.phoneticFamilyName
        }
        if dPGiven.isEmpty && dPMiddle.isEmpty && dPFamily.isEmpty {
          continue
        }

        if !curPGiven.isEmpty
          && !dPGiven.isEmpty
          && foldPhoneticToken(curPGiven) != foldPhoneticToken(dPGiven)
        {
          continue
        }

        if !didSubsumeMiddleName
          && !curPMiddle.isEmpty
          && !dPMiddle.isEmpty
          && foldPhoneticToken(curPMiddle) != foldPhoneticToken(dPMiddle)
        {
          continue
        }

        if !curPFamily.isEmpty
          && !dPFamily.isEmpty
          && foldPhoneticToken(curPFamily) != foldPhoneticToken(dPFamily)
        {
          continue
        }

        if !mergedGiven.isEmpty
          && dGiven.isEmpty
          && !dPGiven.isEmpty
          && foldPhoneticToken(curPGiven) != foldPhoneticToken(dPGiven)
        {
          continue
        }

        if mergedGiven.isEmpty
          && !curPGiven.isEmpty
          && !dGiven.isEmpty
          && foldPhoneticToken(curPGiven) != foldPhoneticToken(dPGiven)
        {
          continue
        }

        if !didSubsumeMiddleName
          && !mergedMiddle.isEmpty
          && dMiddle.isEmpty
          && !dPMiddle.isEmpty
          && foldPhoneticToken(curPMiddle) != foldPhoneticToken(dPMiddle)
        {
          continue
        }

        if !didSubsumeMiddleName
          && mergedMiddle.isEmpty
          && !curPMiddle.isEmpty
          && !dMiddle.isEmpty
          && foldPhoneticToken(curPMiddle) != foldPhoneticToken(dPMiddle)
        {
          continue
        }

        if !mergedFamily.isEmpty
          && dFamily.isEmpty
          && !dPFamily.isEmpty
          && foldPhoneticToken(curPFamily) != foldPhoneticToken(dPFamily)
        {
          continue
        }

        if mergedFamily.isEmpty
          && !curPFamily.isEmpty
          && !dFamily.isEmpty
          && foldPhoneticToken(curPFamily) != foldPhoneticToken(dPFamily)
        {
          continue
        }

        if mergedGiven.isEmpty
          && dGiven.isEmpty
          && curPGiven.isEmpty
          && !dPGiven.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticGivenNameKey)
          && merged.isKeyAvailable(CNContactPhoneticGivenNameKey)
        {
          merged.phoneticGivenName = dPGiven
          curPGiven = dPGiven
        }

        if canBackfillMiddle
          && dMiddle.isEmpty
          && curPMiddle.isEmpty
          && !dPMiddle.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticMiddleNameKey)
          && merged.isKeyAvailable(CNContactPhoneticMiddleNameKey)
        {
          merged.phoneticMiddleName = dPMiddle
          curPMiddle = dPMiddle
        }

        if mergedFamily.isEmpty
          && dFamily.isEmpty
          && curPFamily.isEmpty
          && !dPFamily.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticFamilyNameKey)
          && merged.isKeyAvailable(CNContactPhoneticFamilyNameKey)
        {
          merged.phoneticFamilyName = dPFamily
          curPFamily = dPFamily
        }
      }
    }

    func isOrgDonorCompatibleWithAnchor(
      _ card: CNContact,
      anchor: CNContact
    ) -> Bool {
      let donorOrg = safeString(card, key: CNContactOrganizationNameKey) {
        $0.organizationName
      }
      guard !donorOrg.isEmpty else {
        return false
      }

      if cardHasOrganizationIdentity(anchor) && cardHasOrganizationIdentity(card) {
        return areOrganizationCardsCompatible(anchor, card)
      }

      let anchorOrg = safeString(anchor, key: CNContactOrganizationNameKey) {
        $0.organizationName
      }
      if !anchorOrg.isEmpty && !nameComponentsMatch(anchorOrg, donorOrg) {
        return false
      }

      let anchorPhoneticOrg = safeString(anchor, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      let donorPhoneticOrg = safeString(card, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      if !anchorPhoneticOrg.isEmpty
        && !donorPhoneticOrg.isEmpty
        && foldPhoneticToken(anchorPhoneticOrg) != foldPhoneticToken(donorPhoneticOrg)
      {
        return false
      }

      return true
    }

    var winningPersonNameCard = survivor
    var winningOrgNameCard = survivor

    if safeString(survivor, key: CNContactOrganizationNameKey, extractor: { $0.organizationName })
      .isEmpty
    {
      let mergedOrg = mergedPersonString(key: CNContactOrganizationNameKey) {
        $0.organizationName
      }
      if !mergedOrg.isEmpty,
        let topOrgDonor = absorbed.first(where: { card in
          let anchor: CNContact
          if let orgAnchor = organizationIdentityAnchorCard {
            anchor = orgAnchor
          } else {
            anchor = survivor
          }

          guard isOrgDonorCompatibleWithAnchor(card, anchor: anchor) else {
            return false
          }

          let dOrg = safeString(card, key: CNContactOrganizationNameKey) { $0.organizationName }
          return nameComponentsMatch(mergedOrg, dOrg)
        })
      {
        winningOrgNameCard = topOrgDonor
      } else if mergedOrg.isEmpty
        && !cardHasOrganizationIdentity(survivor)
        && organizationIdentityAnchorCard != nil
        && (!merged.isKeyAvailable(CNContactTypeKey) || merged.contactType == .organization),
        let topPhoneticOrgDonor = absorbed.first(where: { card in
          return cardHasOrganizationIdentity(card)
        })
      {
        winningOrgNameCard = topPhoneticOrgDonor
      }
    }

    if !cardHasPrimaryPersonIdentity(survivor) && hasMergedPrimaryPersonIdentity() {
      if let anchor = primaryPersonAnchorCard {
        winningPersonNameCard = anchor
      } else if let topCompatiblePersonDonor = absorbed.first(where: { card in
        if !cardHasPrimaryPersonIdentity(card) {
          return false
        }

        return isDonorPersonNameCompatible(card)
      }) {
        winningPersonNameCard = topCompatiblePersonDonor
      } else if let topPersonDonor = absorbed.first(where: { card in
        return cardHasPrimaryPersonIdentity(card)
      }) {
        winningPersonNameCard = topPersonDonor
      }

      if organizationIdentityAnchorCard == nil
        && mergedPersonString(
          key: CNContactOrganizationNameKey,
          extractor: { $0.organizationName }
        ).isEmpty
      {
        winningOrgNameCard = winningPersonNameCard
      }
    } else if !cardHasPrimaryPersonOrOrgIdentity(survivor)
      && !hasMergedPrimaryPersonIdentity()
      && !cardIsPhoneticOrganizationIdentity(survivor)
    {
      if let phoneticAnchor = phoneticPersonAnchorCard {
        winningPersonNameCard = phoneticAnchor
        if organizationIdentityAnchorCard == nil
          && mergedPersonString(
            key: CNContactOrganizationNameKey,
            extractor: { $0.organizationName }
          ).isEmpty
        {
          winningOrgNameCard = phoneticAnchor
        }
      } else {
        let mergedOrg = mergedPersonString(key: CNContactOrganizationNameKey) {
          $0.organizationName
        }
        if !mergedOrg.isEmpty {
          winningPersonNameCard = winningOrgNameCard
        }
      }
    }

    reconcileAllPhoneticComponents(
      personSource: winningPersonNameCard,
      orgSource: winningOrgNameCard
    )
    backfillCompatibleOrganizationContactPersonPhonetics(from: allGroupCards)
    backfillCompatibleEmptyComponentPersonPhonetics(from: allGroupCards)

    // When the merged contact has no primary structured person, nickname, affix, or organization
    // name, losslessly backfill compatible phonetic/Furigana person or organization fields from
    // phonetic-only donors (including when a nameless card won survivorship or was made primary).
    if !hasMergedPrimaryPersonOrOrgIdentity() {
      var curPGiven = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
      )
      var curPMiddle = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
      )
      var curPFamily = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
      )
      var curPOrg = CountryCodeResolver.cleanEmailOrURLString(
        mergedPersonString(key: CNContactPhoneticOrganizationNameKey) {
          $0.phoneticOrganizationName
        }
      )

      let isPhoneticOrgMerge: Bool
      if organizationIdentityAnchorCard != nil {
        isPhoneticOrgMerge = true
      } else if phoneticPersonAnchorCard != nil {
        isPhoneticOrgMerge = false
      } else if cardHasAnyPhoneticIdentity(survivor) {
        isPhoneticOrgMerge = cardIsPhoneticOrganizationIdentity(survivor)
      } else if let topPhoneticDonor = absorbed.first(where: { card in
        if cardHasPrimaryPersonOrOrgIdentity(card) {
          return false
        } else {
          return cardHasAnyPhoneticIdentity(card)
        }
      }) {
        isPhoneticOrgMerge = cardIsPhoneticOrganizationIdentity(topPhoneticDonor)
      } else {
        isPhoneticOrgMerge = false
      }

      if isPhoneticOrgMerge {
        if curPOrg.isEmpty
          && survivor.isKeyAvailable(CNContactPhoneticOrganizationNameKey)
          && merged.isKeyAvailable(CNContactPhoneticOrganizationNameKey)
        {
          for donor in absorbed where cardIsPhoneticOrganizationIdentity(donor) {
            let dPOrg = safeString(donor, key: CNContactPhoneticOrganizationNameKey) {
              $0.phoneticOrganizationName
            }
            if !dPOrg.isEmpty {
              merged.phoneticOrganizationName = dPOrg
              curPOrg = dPOrg
              break
            }
          }
        }

        let foldedCurPOrg = foldPhoneticToken(curPOrg)
        if !foldedCurPOrg.isEmpty {
          for donor in absorbed where cardIsPhoneticOrganizationIdentity(donor) {
            let dPOrg = safeString(donor, key: CNContactPhoneticOrganizationNameKey) {
              $0.phoneticOrganizationName
            }
            if foldPhoneticToken(dPOrg) != foldedCurPOrg {
              continue
            }

            let dPGiven = safeString(donor, key: CNContactPhoneticGivenNameKey) {
              $0.phoneticGivenName
            }
            let dPMiddle = safeString(donor, key: CNContactPhoneticMiddleNameKey) {
              $0.phoneticMiddleName
            }
            let dPFamily = safeString(donor, key: CNContactPhoneticFamilyNameKey) {
              $0.phoneticFamilyName
            }
            let dHasPhoneticPerson = !dPGiven.isEmpty || !dPMiddle.isEmpty || !dPFamily.isEmpty
            if !dHasPhoneticPerson {
              continue
            }

            let hasCurrentPhoneticPerson =
              !curPGiven.isEmpty || !curPMiddle.isEmpty || !curPFamily.isEmpty
            let isCompatibleRep: Bool
            if !hasCurrentPhoneticPerson {
              isCompatibleRep = true
            } else {
              isCompatibleRep = arePhoneticPersonTuplesCompatible(
                targetGiven: curPGiven,
                targetMiddle: curPMiddle,
                targetFamily: curPFamily,
                donorGiven: dPGiven,
                donorMiddle: dPMiddle,
                donorFamily: dPFamily
              )
            }

            guard isCompatibleRep else {
              continue
            }

            if curPGiven.isEmpty
              && !dPGiven.isEmpty
              && survivor.isKeyAvailable(CNContactPhoneticGivenNameKey)
              && merged.isKeyAvailable(CNContactPhoneticGivenNameKey)
            {
              merged.phoneticGivenName = dPGiven
              curPGiven = dPGiven
            }

            if curPMiddle.isEmpty
              && !dPMiddle.isEmpty
              && survivor.isKeyAvailable(CNContactPhoneticMiddleNameKey)
              && merged.isKeyAvailable(CNContactPhoneticMiddleNameKey)
            {
              merged.phoneticMiddleName = dPMiddle
              curPMiddle = dPMiddle
            }

            if curPFamily.isEmpty
              && !dPFamily.isEmpty
              && survivor.isKeyAvailable(CNContactPhoneticFamilyNameKey)
              && merged.isKeyAvailable(CNContactPhoneticFamilyNameKey)
            {
              merged.phoneticFamilyName = dPFamily
              curPFamily = dPFamily
            }
          }
        }
      } else {
        for donor in absorbed
        where !cardHasPrimaryPersonOrOrgIdentity(donor)
          && !cardIsPhoneticOrganizationIdentity(donor)
        {
          let dPGiven = safeString(donor, key: CNContactPhoneticGivenNameKey) {
            $0.phoneticGivenName
          }
          let dPMiddle = safeString(donor, key: CNContactPhoneticMiddleNameKey) {
            $0.phoneticMiddleName
          }
          let dPFamily = safeString(donor, key: CNContactPhoneticFamilyNameKey) {
            $0.phoneticFamilyName
          }
          let dPOrg = safeString(donor, key: CNContactPhoneticOrganizationNameKey) {
            $0.phoneticOrganizationName
          }
          let dHasPhoneticPerson = !dPGiven.isEmpty || !dPMiddle.isEmpty || !dPFamily.isEmpty
          if !dHasPhoneticPerson {
            continue
          }

          let hasCurrentPhoneticPerson =
            !curPGiven.isEmpty || !curPMiddle.isEmpty || !curPFamily.isEmpty
          let isCompatibleDonor: Bool
          if !hasCurrentPhoneticPerson {
            if curPOrg.isEmpty {
              isCompatibleDonor = true
            } else {
              isCompatibleDonor = false
            }
          } else {
            isCompatibleDonor = arePhoneticPersonTuplesCompatible(
              targetGiven: curPGiven,
              targetMiddle: curPMiddle,
              targetFamily: curPFamily,
              donorGiven: dPGiven,
              donorMiddle: dPMiddle,
              donorFamily: dPFamily
            )
          }

          guard isCompatibleDonor else {
            continue
          }

          if curPGiven.isEmpty
            && !dPGiven.isEmpty
            && survivor.isKeyAvailable(CNContactPhoneticGivenNameKey)
            && merged.isKeyAvailable(CNContactPhoneticGivenNameKey)
          {
            merged.phoneticGivenName = dPGiven
            curPGiven = dPGiven
          }

          if curPMiddle.isEmpty
            && !dPMiddle.isEmpty
            && survivor.isKeyAvailable(CNContactPhoneticMiddleNameKey)
            && merged.isKeyAvailable(CNContactPhoneticMiddleNameKey)
          {
            merged.phoneticMiddleName = dPMiddle
            curPMiddle = dPMiddle
          }

          if curPFamily.isEmpty
            && !dPFamily.isEmpty
            && survivor.isKeyAvailable(CNContactPhoneticFamilyNameKey)
            && merged.isKeyAvailable(CNContactPhoneticFamilyNameKey)
          {
            merged.phoneticFamilyName = dPFamily
            curPFamily = dPFamily
          }

          if curPOrg.isEmpty
            && !dPOrg.isEmpty
            && survivor.isKeyAvailable(CNContactPhoneticOrganizationNameKey)
            && merged.isKeyAvailable(CNContactPhoneticOrganizationNameKey)
          {
            merged.phoneticOrganizationName = dPOrg
            curPOrg = dPOrg
          }
        }
      }
    }

    let automaticSnapshot = (merged.copy() as? CNContact) ?? survivor
    let automaticDisplayName = displayTitle(for: automaticSnapshot)

    let reconciledPreferredSurvivorID: String?
    if let preferredSurvivor = customization.preferredSurvivorID,
      allGroupCards.contains(where: { return $0.identifier == preferredSurvivor })
    {
      reconciledPreferredSurvivorID = preferredSurvivor
    } else {
      reconciledPreferredSurvivorID = nil
    }

    var distinctSelectableNames: Set<String> = []
    for card in allGroupCards {
      if let candidateName = selectableIdentityName(for: card) {
        let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(candidateName)
        if !trimmed.isEmpty {
          distinctSelectableNames.insert(trimmed)
        }
      }
    }

    let reconciledPreferredNameSourceID: String?
    if distinctSelectableNames.count >= 2,
      let preferredNameID = customization.preferredNameSourceID,
      let nameCard = allGroupCards.first(where: { return $0.identifier == preferredNameID }),
      let candidateName = selectableIdentityName(for: nameCard),
      !CountryCodeResolver.trimInvisibleAndWhitespace(candidateName).isEmpty
    {
      reconciledPreferredNameSourceID = preferredNameID
    } else {
      reconciledPreferredNameSourceID = nil
    }

    func clearPrimaryStructuredAndOrgIdentityOnMerged() {
      if survivor.isKeyAvailable(CNContactNamePrefixKey)
        && merged.isKeyAvailable(CNContactNamePrefixKey)
      {
        merged.namePrefix = ""
      }

      if survivor.isKeyAvailable(CNContactGivenNameKey)
        && merged.isKeyAvailable(CNContactGivenNameKey)
      {
        merged.givenName = ""
      }

      if survivor.isKeyAvailable(CNContactMiddleNameKey)
        && merged.isKeyAvailable(CNContactMiddleNameKey)
      {
        merged.middleName = ""
      }

      if survivor.isKeyAvailable(CNContactFamilyNameKey)
        && merged.isKeyAvailable(CNContactFamilyNameKey)
      {
        merged.familyName = ""
      }

      if survivor.isKeyAvailable(CNContactNameSuffixKey)
        && merged.isKeyAvailable(CNContactNameSuffixKey)
      {
        merged.nameSuffix = ""
      }

      if survivor.isKeyAvailable(CNContactPreviousFamilyNameKey)
        && merged.isKeyAvailable(CNContactPreviousFamilyNameKey)
      {
        merged.previousFamilyName = ""
      }

      if survivor.isKeyAvailable(CNContactNicknameKey)
        && merged.isKeyAvailable(CNContactNicknameKey)
      {
        merged.nickname = ""
      }

      if survivor.isKeyAvailable(CNContactOrganizationNameKey)
        && merged.isKeyAvailable(CNContactOrganizationNameKey)
      {
        merged.organizationName = ""
      }

      invalidateMergedPersonFieldsCache()
    }

    // Override winning person, organization, or phonetic-only identity when explicitly chosen by
    // the user, maintaining 1:1 parity with selectableIdentityName(for:).
    if let preferredNameID = reconciledPreferredNameSourceID,
      let nameSource = allGroupCards.first(where: { return $0.identifier == preferredNameID })
    {
      func canWriteMergedKey(_ key: String) -> Bool {
        if survivor.isKeyAvailable(key) && merged.isKeyAvailable(key) {
          return true
        } else {
          return false
        }
      }

      let isMergedAlreadyOrganization =
        merged.isKeyAvailable(CNContactTypeKey) && merged.contactType == .organization
      let canEnsureOrganizationContactType =
        isMergedAlreadyOrganization || canWriteMergedKey(CNContactTypeKey)

      let sourcePrefix = safeString(nameSource, key: CNContactNamePrefixKey) { $0.namePrefix }
      let sourceGiven = safeString(nameSource, key: CNContactGivenNameKey) { $0.givenName }
      let sourceMiddle = safeString(nameSource, key: CNContactMiddleNameKey) { $0.middleName }
      let sourceFamily = safeString(nameSource, key: CNContactFamilyNameKey) { $0.familyName }
      let sourcePrevFamily = safeString(nameSource, key: CNContactPreviousFamilyNameKey) {
        $0.previousFamilyName
      }
      let sourceSuffix = safeString(nameSource, key: CNContactNameSuffixKey) { $0.nameSuffix }
      let sourceNickname = safeString(nameSource, key: CNContactNicknameKey) { $0.nickname }
      let sourceOrg = safeString(nameSource, key: CNContactOrganizationNameKey) {
        $0.organizationName
      }
      let sourcePhoneticGiven = safeString(nameSource, key: CNContactPhoneticGivenNameKey) {
        $0.phoneticGivenName
      }
      let sourcePhoneticMiddle = safeString(nameSource, key: CNContactPhoneticMiddleNameKey) {
        $0.phoneticMiddleName
      }
      let sourcePhoneticFamily = safeString(nameSource, key: CNContactPhoneticFamilyNameKey) {
        $0.phoneticFamilyName
      }
      let sourcePhoneticOrg = safeString(nameSource, key: CNContactPhoneticOrganizationNameKey) {
        $0.phoneticOrganizationName
      }
      let sourceHasStructuredPersonName =
        !sourcePrefix.isEmpty || !sourceGiven.isEmpty || !sourceMiddle.isEmpty
        || !sourceFamily.isEmpty || !sourceSuffix.isEmpty
      let sourceHasPhoneticPersonName =
        !sourcePhoneticGiven.isEmpty || !sourcePhoneticMiddle.isEmpty
        || !sourcePhoneticFamily.isEmpty
      let sourceIsOrgCard =
        nameSource.isKeyAvailable(CNContactTypeKey) && nameSource.contactType == .organization
      let sourceIsPhoneticOnlyOrgCard =
        (sourceIsOrgCard && sourceOrg.isEmpty && !sourcePhoneticOrg.isEmpty)
        || cardIsPhoneticOrganizationIdentity(nameSource)
      let canWritePhoneticOnlyOrgIdentity =
        !sourceIsPhoneticOnlyOrgCard
        || (canEnsureOrganizationContactType
          && canWriteMergedKey(CNContactPhoneticOrganizationNameKey))

      if (sourceIsOrgCard && !sourceOrg.isEmpty)
        || (!sourceHasStructuredPersonName && sourceNickname.isEmpty && !sourceOrg.isEmpty)
      {
        let hadRetainedPrimaryPerson = hasMergedPrimaryPersonIdentity()
        let currentMergedNickname = mergedPersonString(key: CNContactNicknameKey) {
          $0.nickname
        }
        let willAdoptSourceNickname: Bool
        if !sourceNickname.isEmpty
          && canWriteMergedKey(CNContactNicknameKey)
          && currentMergedNickname.isEmpty
        {
          let sourceHasContactPersonBesidesNickname =
            sourceHasStructuredPersonName
            || !sourcePrevFamily.isEmpty
            || sourceHasPhoneticPersonName
          if !hadRetainedPrimaryPerson || !sourceHasContactPersonBesidesNickname {
            willAdoptSourceNickname = true
          } else {
            let savedOrgAnchor = organizationIdentityAnchorCard
            organizationIdentityAnchorCard = nameSource
            willAdoptSourceNickname = isDonorPersonNameCompatible(nameSource)
            organizationIdentityAnchorCard = savedOrgAnchor
          }
        } else {
          willAdoptSourceNickname = false
        }

        let wouldShadowSourceOrgAsPerson =
          hasMergedPrimaryStructuredPersonOrNickname() || willAdoptSourceNickname
        if canWriteMergedKey(CNContactOrganizationNameKey)
          && (!wouldShadowSourceOrgAsPerson || canEnsureOrganizationContactType)
        {
          let retainedPhoneticGiven = CountryCodeResolver.cleanEmailOrURLString(
            mergedPersonString(key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
          )
          let retainedPhoneticMiddle = CountryCodeResolver.cleanEmailOrURLString(
            mergedPersonString(key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
          )
          let retainedPhoneticFamily = CountryCodeResolver.cleanEmailOrURLString(
            mergedPersonString(key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
          )

          winningOrgNameCard = nameSource
          organizationIdentityAnchorCard = nameSource
          if !hadRetainedPrimaryPerson {
            didSubsumeMiddleName = false
            phoneticPersonAnchorCard = nil
            winningPersonNameCard = nameSource
            seedPhoneticPersonCompatibility(from: nameSource)
          }

          merged.organizationName = sourceOrg

          if willAdoptSourceNickname {
            merged.nickname = sourceNickname
            invalidateMergedPersonFieldsCache()
          }

          if canWriteMergedKey(CNContactTypeKey) {
            merged.contactType = .organization
          }

          reconcileAllPhoneticComponents(
            personSource: winningPersonNameCard,
            orgSource: winningOrgNameCard
          )
          if hadRetainedPrimaryPerson {
            if !retainedPhoneticGiven.isEmpty
              && canWriteMergedKey(CNContactPhoneticGivenNameKey)
              && CountryCodeResolver.cleanEmailOrURLString(merged.phoneticGivenName).isEmpty
            {
              merged.phoneticGivenName = retainedPhoneticGiven
            }

            if !didSubsumeMiddleName
              && !retainedPhoneticMiddle.isEmpty
              && canWriteMergedKey(CNContactPhoneticMiddleNameKey)
              && CountryCodeResolver.cleanEmailOrURLString(merged.phoneticMiddleName).isEmpty
            {
              merged.phoneticMiddleName = retainedPhoneticMiddle
            }

            if !retainedPhoneticFamily.isEmpty
              && canWriteMergedKey(CNContactPhoneticFamilyNameKey)
              && CountryCodeResolver.cleanEmailOrURLString(merged.phoneticFamilyName).isEmpty
            {
              merged.phoneticFamilyName = retainedPhoneticFamily
            }
          }

          backfillCompatibleOrganizationContactPersonPhonetics(from: allGroupCards)
          backfillCompatibleEmptyComponentPersonPhonetics(from: allGroupCards)
        }
      } else if sourceHasStructuredPersonName {
        let canWriteAllStructuredPersonComponents =
          (sourcePrefix.isEmpty || canWriteMergedKey(CNContactNamePrefixKey))
          && (sourceGiven.isEmpty || canWriteMergedKey(CNContactGivenNameKey))
          && (sourceMiddle.isEmpty || canWriteMergedKey(CNContactMiddleNameKey))
          && (sourceFamily.isEmpty || canWriteMergedKey(CNContactFamilyNameKey))
          && (sourceSuffix.isEmpty || canWriteMergedKey(CNContactNameSuffixKey))
        if canWriteAllStructuredPersonComponents && canWritePhoneticOnlyOrgIdentity {
          didSubsumeMiddleName = false
          winningPersonNameCard = nameSource
          resetPersonCompatibilityAnchor(to: nameSource)
          if sourceIsPhoneticOnlyOrgCard {
            winningOrgNameCard = nameSource
            organizationIdentityAnchorCard = nameSource
            if canWriteMergedKey(CNContactOrganizationNameKey) {
              merged.organizationName = ""
            }
          } else if mergedPersonString(
            key: CNContactOrganizationNameKey,
            extractor: { $0.organizationName }
          ).isEmpty {
            if !sourceOrg.isEmpty && canWriteMergedKey(CNContactOrganizationNameKey) {
              merged.organizationName = sourceOrg
              winningOrgNameCard = nameSource
              newlyAddedFieldCount += 1
            } else if canWriteMergedKey(CNContactOrganizationNameKey),
              let topOrgDonor = allGroupCards.first(where: { card in
                return isOrgDonorCompatibleWithAnchor(card, anchor: nameSource)
              })
            {
              merged.organizationName = safeString(
                topOrgDonor,
                key: CNContactOrganizationNameKey
              ) {
                $0.organizationName
              }
              winningOrgNameCard = topOrgDonor
              newlyAddedFieldCount += 1
            } else {
              winningOrgNameCard = nameSource
            }
          }

          if canWriteMergedKey(CNContactNamePrefixKey) {
            merged.namePrefix = sourcePrefix
          }

          if canWriteMergedKey(CNContactGivenNameKey) {
            merged.givenName = sourceGiven
          }

          if canWriteMergedKey(CNContactMiddleNameKey) {
            merged.middleName = sourceMiddle
          }

          if canWriteMergedKey(CNContactFamilyNameKey) {
            merged.familyName = sourceFamily
          }

          if canWriteMergedKey(CNContactNameSuffixKey) {
            merged.nameSuffix = sourceSuffix
          }

          if canWriteMergedKey(CNContactPreviousFamilyNameKey) {
            merged.previousFamilyName = safeString(
              nameSource,
              key: CNContactPreviousFamilyNameKey
            ) {
              $0.previousFamilyName
            }
          }

          if canWriteMergedKey(CNContactNicknameKey) {
            merged.nickname = sourceNickname
          }

          invalidateMergedPersonFieldsCache()
          let otherGroupCards = allGroupCards.filter { card in
            if card.identifier == nameSource.identifier {
              return false
            } else {
              return true
            }
          }
          fillCompatiblePersonScalarIfEmpty(
            key: CNContactPreviousFamilyNameKey,
            from: otherGroupCards,
            getter: { $0.previousFamilyName },
            mutableGetter: { $0.previousFamilyName },
            setter: { $0.previousFamilyName = $1 }
          )
          fillCompatiblePersonScalarIfEmpty(
            key: CNContactNicknameKey,
            from: otherGroupCards,
            getter: { $0.nickname },
            mutableGetter: { $0.nickname },
            setter: { $0.nickname = $1 }
          )

          if canWriteMergedKey(CNContactTypeKey) {
            if sourceIsPhoneticOnlyOrgCard {
              merged.contactType = .organization
            } else {
              merged.contactType = .person
            }
          }

          reconcileAllPhoneticComponents(
            personSource: winningPersonNameCard,
            orgSource: winningOrgNameCard
          )
          if sourceIsPhoneticOnlyOrgCard {
            merged.phoneticOrganizationName = sourcePhoneticOrg
          }

          backfillCompatibleEmptyComponentPersonPhonetics(from: allGroupCards)
        }
      } else if !sourceNickname.isEmpty {
        if canWriteMergedKey(CNContactNicknameKey) && canWritePhoneticOnlyOrgIdentity {
          didSubsumeMiddleName = false
          winningPersonNameCard = nameSource
          resetPersonCompatibilityAnchor(to: nameSource)
          if sourceIsPhoneticOnlyOrgCard {
            winningOrgNameCard = nameSource
            organizationIdentityAnchorCard = nameSource
            if canWriteMergedKey(CNContactOrganizationNameKey) {
              merged.organizationName = ""
            }
          } else if !sourceOrg.isEmpty && canWriteMergedKey(CNContactOrganizationNameKey) {
            if mergedPersonString(
              key: CNContactOrganizationNameKey,
              extractor: { $0.organizationName }
            ).isEmpty {
              newlyAddedFieldCount += 1
            }

            winningOrgNameCard = nameSource
            merged.organizationName = sourceOrg
          } else if mergedPersonString(
            key: CNContactOrganizationNameKey,
            extractor: { $0.organizationName }
          ).isEmpty {
            if canWriteMergedKey(CNContactOrganizationNameKey),
              let topOrgDonor = allGroupCards.first(where: { card in
                return isOrgDonorCompatibleWithAnchor(card, anchor: nameSource)
              })
            {
              merged.organizationName = safeString(
                topOrgDonor,
                key: CNContactOrganizationNameKey
              ) {
                $0.organizationName
              }
              winningOrgNameCard = topOrgDonor
              newlyAddedFieldCount += 1
            } else {
              winningOrgNameCard = nameSource
            }
          }

          if canWriteMergedKey(CNContactNamePrefixKey) {
            merged.namePrefix = ""
          }

          if canWriteMergedKey(CNContactGivenNameKey) {
            merged.givenName = ""
          }

          if canWriteMergedKey(CNContactMiddleNameKey) {
            merged.middleName = ""
          }

          if canWriteMergedKey(CNContactFamilyNameKey) {
            merged.familyName = ""
          }

          if canWriteMergedKey(CNContactNameSuffixKey) {
            merged.nameSuffix = ""
          }

          if canWriteMergedKey(CNContactPreviousFamilyNameKey) {
            merged.previousFamilyName = safeString(
              nameSource,
              key: CNContactPreviousFamilyNameKey
            ) {
              $0.previousFamilyName
            }
          }

          merged.nickname = sourceNickname
          invalidateMergedPersonFieldsCache()

          let otherGroupCards = allGroupCards.filter { card in
            if card.identifier == nameSource.identifier {
              return false
            } else {
              return true
            }
          }
          fillCompatiblePersonScalarIfEmpty(
            key: CNContactPreviousFamilyNameKey,
            from: otherGroupCards,
            getter: { $0.previousFamilyName },
            mutableGetter: { $0.previousFamilyName },
            setter: { $0.previousFamilyName = $1 }
          )

          if canWriteMergedKey(CNContactTypeKey) {
            if sourceIsPhoneticOnlyOrgCard {
              merged.contactType = .organization
            } else {
              merged.contactType = .person
            }
          }

          reconcileAllPhoneticComponents(
            personSource: winningPersonNameCard,
            orgSource: winningOrgNameCard
          )
          if sourceIsPhoneticOnlyOrgCard {
            merged.phoneticOrganizationName = sourcePhoneticOrg
          }

          backfillCompatibleEmptyComponentPersonPhonetics(from: allGroupCards)
        }
      } else if !sourcePrevFamily.isEmpty {
        if canWriteMergedKey(CNContactPreviousFamilyNameKey) && canWritePhoneticOnlyOrgIdentity {
          didSubsumeMiddleName = false
          winningPersonNameCard = nameSource
          winningOrgNameCard = nameSource
          resetPersonCompatibilityAnchor(to: nameSource)
          if sourceIsPhoneticOnlyOrgCard {
            organizationIdentityAnchorCard = nameSource
          }

          clearPrimaryStructuredAndOrgIdentityOnMerged()
          merged.previousFamilyName = sourcePrevFamily
          invalidateMergedPersonFieldsCache()

          if canWriteMergedKey(CNContactTypeKey) {
            if sourceIsPhoneticOnlyOrgCard {
              merged.contactType = .organization
            } else {
              merged.contactType = .person
            }
          }

          reconcileAllPhoneticComponents(
            personSource: winningPersonNameCard,
            orgSource: winningOrgNameCard
          )
          if sourceIsPhoneticOnlyOrgCard {
            merged.phoneticOrganizationName = sourcePhoneticOrg
          }

          backfillCompatibleEmptyComponentPersonPhonetics(from: allGroupCards)
        }
      } else if sourceIsPhoneticOnlyOrgCard {
        let foldedSourcePhoneticOrg = foldPhoneticToken(sourcePhoneticOrg)
        let wouldShadowSourcePhoneticOrgAsPerson =
          sourceHasPhoneticPersonName
          || allGroupCards.contains { donor in
            guard
              cardHasOrganizationIdentity(donor),
              !cardHasPrimaryPersonIdentity(donor)
            else {
              return false
            }

            let donorPhoneticOrg = safeString(
              donor,
              key: CNContactPhoneticOrganizationNameKey
            ) {
              $0.phoneticOrganizationName
            }
            guard
              !foldedSourcePhoneticOrg.isEmpty,
              foldPhoneticToken(donorPhoneticOrg) == foldedSourcePhoneticOrg
            else {
              return false
            }

            let dPGiven = safeString(donor, key: CNContactPhoneticGivenNameKey) {
              $0.phoneticGivenName
            }
            let dPMiddle = safeString(donor, key: CNContactPhoneticMiddleNameKey) {
              $0.phoneticMiddleName
            }
            let dPFamily = safeString(donor, key: CNContactPhoneticFamilyNameKey) {
              $0.phoneticFamilyName
            }
            if (!dPGiven.isEmpty && canWriteMergedKey(CNContactPhoneticGivenNameKey))
              || (!dPMiddle.isEmpty && canWriteMergedKey(CNContactPhoneticMiddleNameKey))
              || (!dPFamily.isEmpty && canWriteMergedKey(CNContactPhoneticFamilyNameKey))
            {
              return true
            } else {
              return false
            }
          }
        if !sourcePhoneticOrg.isEmpty
          && canWriteMergedKey(CNContactPhoneticOrganizationNameKey)
          && (!wouldShadowSourcePhoneticOrgAsPerson || canEnsureOrganizationContactType)
        {
          didSubsumeMiddleName = false
          winningOrgNameCard = nameSource
          winningPersonNameCard = nameSource
          if sourceHasPhoneticPersonName {
            resetPersonCompatibilityAnchor(to: nil, phoneticSource: nameSource)
          } else {
            resetPersonCompatibilityAnchor(to: nil)
          }

          organizationIdentityAnchorCard = nameSource
          clearPrimaryStructuredAndOrgIdentityOnMerged()
          if canWriteMergedKey(CNContactPhoneticGivenNameKey) {
            merged.phoneticGivenName = sourcePhoneticGiven
          }

          if canWriteMergedKey(CNContactPhoneticMiddleNameKey) {
            merged.phoneticMiddleName = sourcePhoneticMiddle
          }

          if canWriteMergedKey(CNContactPhoneticFamilyNameKey) {
            merged.phoneticFamilyName = sourcePhoneticFamily
          }

          merged.phoneticOrganizationName = sourcePhoneticOrg

          if canWriteMergedKey(CNContactTypeKey) {
            merged.contactType = .organization
          }

          backfillCompatibleOrganizationContactPersonPhonetics(from: allGroupCards)
        }
      } else if sourceHasPhoneticPersonName {
        let canWriteAllPhoneticPersonComponents =
          (sourcePhoneticGiven.isEmpty || canWriteMergedKey(CNContactPhoneticGivenNameKey))
          && (sourcePhoneticMiddle.isEmpty || canWriteMergedKey(CNContactPhoneticMiddleNameKey))
          && (sourcePhoneticFamily.isEmpty || canWriteMergedKey(CNContactPhoneticFamilyNameKey))
        if canWriteAllPhoneticPersonComponents {
          didSubsumeMiddleName = false
          clearPrimaryStructuredAndOrgIdentityOnMerged()
          if canWriteMergedKey(CNContactPhoneticGivenNameKey) {
            merged.phoneticGivenName = sourcePhoneticGiven
          }

          if canWriteMergedKey(CNContactPhoneticMiddleNameKey) {
            merged.phoneticMiddleName = sourcePhoneticMiddle
          }

          if canWriteMergedKey(CNContactPhoneticFamilyNameKey) {
            merged.phoneticFamilyName = sourcePhoneticFamily
          }

          if canWriteMergedKey(CNContactPhoneticOrganizationNameKey) {
            merged.phoneticOrganizationName = sourcePhoneticOrg
          }

          if canWriteMergedKey(CNContactTypeKey) {
            merged.contactType = .person
          }
        }
      }
    }

    let finalPhoneticFields: [(key: String, original: String, current: String)] = [
      (
        CNContactPhoneticGivenNameKey,
        survivorOriginalPhoneticGiven,
        CountryCodeResolver.cleanEmailOrURLString(
          mergedPersonString(key: CNContactPhoneticGivenNameKey) { $0.phoneticGivenName }
        )
      ),
      (
        CNContactPhoneticMiddleNameKey,
        survivorOriginalPhoneticMiddle,
        CountryCodeResolver.cleanEmailOrURLString(
          mergedPersonString(key: CNContactPhoneticMiddleNameKey) { $0.phoneticMiddleName }
        )
      ),
      (
        CNContactPhoneticFamilyNameKey,
        survivorOriginalPhoneticFamily,
        CountryCodeResolver.cleanEmailOrURLString(
          mergedPersonString(key: CNContactPhoneticFamilyNameKey) { $0.phoneticFamilyName }
        )
      ),
      (
        CNContactPhoneticOrganizationNameKey,
        survivorOriginalPhoneticOrg,
        CountryCodeResolver.cleanEmailOrURLString(
          mergedPersonString(key: CNContactPhoneticOrganizationNameKey) {
            $0.phoneticOrganizationName
          }
        )
      ),
    ]
    for phoneticField in finalPhoneticFields
    where survivor.isKeyAvailable(phoneticField.key) && merged.isKeyAvailable(phoneticField.key) {
      if !phoneticField.current.isEmpty && phoneticField.current != phoneticField.original {
        newlyAddedFieldCount += 1
      }
    }

    // 2. Birthdays (including enriching a yearless month/day birthday with a donor's birth year;
    // component-empty DateComponents() values are treated as absent and cleared to nil).
    if survivor.isKeyAvailable(CNContactBirthdayKey)
      && merged.isKeyAvailable(CNContactBirthdayKey)
    {
      if !IncompleteCardsEngine.isNonEmptyBirthdayComponents(merged.birthday) {
        merged.birthday = nil
        for donor in absorbed where donor.isKeyAvailable(CNContactBirthdayKey) {
          if let bday = donor.birthday,
            IncompleteCardsEngine.isNonEmptyBirthdayComponents(bday)
          {
            merged.birthday = bday
            newlyAddedFieldCount += 1
            break
          }
        }
      } else if var existingBday = merged.birthday,
        !IncompleteCardsEngine.hasDefinedDateComponent(existingBday.year),
        let existingMonth = existingBday.month,
        let existingDay = existingBday.day,
        existingMonth != NSDateComponentUndefined,
        existingDay != NSDateComponentUndefined
      {
        let existingCalendar = existingBday.calendar?.identifier ?? .gregorian
        let existingEra = DuplicateDetector.effectiveBirthdayEra(
          for: existingBday,
          resolvedCalendar: existingCalendar
        )
        for donor in absorbed where donor.isKeyAvailable(CNContactBirthdayKey) {
          if let donorBday = donor.birthday,
            let donorYear = donorBday.year,
            donorYear != NSDateComponentUndefined,
            canonicalDateCalendarIdentifier(for: donorBday.calendar)
              == canonicalDateCalendarIdentifier(for: existingBday.calendar),
            (donorBday.isLeapMonth ?? false) == (existingBday.isLeapMonth ?? false),
            donorBday.month == existingMonth,
            donorBday.day == existingDay
          {
            let donorCalendar = donorBday.calendar?.identifier ?? .gregorian
            let donorEra = DuplicateDetector.effectiveBirthdayEra(
              for: donorBday,
              resolvedCalendar: donorCalendar
            )
            guard existingEra == nil || donorEra == nil || existingEra == donorEra else {
              continue
            }

            existingBday.year = donorYear
            if !IncompleteCardsEngine.hasDefinedDateComponent(existingBday.era),
              IncompleteCardsEngine.hasDefinedDateComponent(donorBday.era)
            {
              existingBday.era = donorBday.era
            }

            merged.birthday = existingBday
            newlyAddedFieldCount += 1
            break
          }
        }
      }
    }

    if survivor.isKeyAvailable(CNContactNonGregorianBirthdayKey)
      && merged.isKeyAvailable(CNContactNonGregorianBirthdayKey)
    {
      if !IncompleteCardsEngine.isNonEmptyBirthdayComponents(merged.nonGregorianBirthday) {
        merged.nonGregorianBirthday = nil
        for donor in absorbed where donor.isKeyAvailable(CNContactNonGregorianBirthdayKey) {
          if let altBday = donor.nonGregorianBirthday,
            IncompleteCardsEngine.isNonEmptyBirthdayComponents(altBday)
          {
            merged.nonGregorianBirthday = altBday
            newlyAddedFieldCount += 1
            break
          }
        }
      } else if var existingAlt = merged.nonGregorianBirthday,
        !IncompleteCardsEngine.hasDefinedDateComponent(existingAlt.year),
        let existingMonth = existingAlt.month,
        let existingDay = existingAlt.day,
        existingMonth != NSDateComponentUndefined,
        existingDay != NSDateComponentUndefined
      {
        for donor in absorbed where donor.isKeyAvailable(CNContactNonGregorianBirthdayKey) {
          if let donorAlt = donor.nonGregorianBirthday,
            let donorYear = donorAlt.year,
            donorYear != NSDateComponentUndefined,
            donorAlt.calendar?.identifier == existingAlt.calendar?.identifier,
            (donorAlt.isLeapMonth ?? false) == (existingAlt.isLeapMonth ?? false),
            (!IncompleteCardsEngine.hasDefinedDateComponent(existingAlt.era)
              || !IncompleteCardsEngine.hasDefinedDateComponent(donorAlt.era)
              || existingAlt.era == donorAlt.era),
            donorAlt.month == existingMonth,
            donorAlt.day == existingDay
          {
            existingAlt.year = donorYear
            if !IncompleteCardsEngine.hasDefinedDateComponent(existingAlt.era),
              IncompleteCardsEngine.hasDefinedDateComponent(donorAlt.era)
            {
              existingAlt.era = donorAlt.era
            }

            merged.nonGregorianBirthday = existingAlt
            newlyAddedFieldCount += 1
            break
          }
        }
      } else if var existingAlt = merged.nonGregorianBirthday,
        IncompleteCardsEngine.hasDefinedDateComponent(existingAlt.year),
        !IncompleteCardsEngine.hasDefinedDateComponent(existingAlt.era),
        let existingMonth = existingAlt.month,
        let existingDay = existingAlt.day,
        existingMonth != NSDateComponentUndefined,
        existingDay != NSDateComponentUndefined
      {
        for donor in absorbed where donor.isKeyAvailable(CNContactNonGregorianBirthdayKey) {
          if let donorAlt = donor.nonGregorianBirthday,
            IncompleteCardsEngine.hasDefinedDateComponent(donorAlt.era),
            donorAlt.calendar?.identifier == existingAlt.calendar?.identifier,
            (donorAlt.isLeapMonth ?? false) == (existingAlt.isLeapMonth ?? false),
            donorAlt.year == existingAlt.year,
            donorAlt.month == existingMonth,
            donorAlt.day == existingDay
          {
            existingAlt.era = donorAlt.era
            merged.nonGregorianBirthday = existingAlt
            newlyAddedFieldCount += 1
            break
          }
        }
      }
    }

    // 3. Photo preservation (honoring explicit preferredPhotoSourceID when customized, or automatic fallback)
    let photoBearingGroupCards = allGroupCards.filter { card in
      return hasPhotoAvailable(card)
    }
    let reconciledPreferredPhotoSourceID: String?
    if photoBearingGroupCards.count >= 2,
      let preferredPhotoID = customization.preferredPhotoSourceID,
      photoBearingGroupCards.contains(where: { return $0.identifier == preferredPhotoID })
    {
      reconciledPreferredPhotoSourceID = preferredPhotoID
    } else {
      reconciledPreferredPhotoSourceID = nil
    }

    var photoDonorID: String?
    var resultingHasPhoto = hasPhotoAvailable(survivor)
    if let preferredPhotoID = reconciledPreferredPhotoSourceID,
      let chosenPhotoCard = photoBearingGroupCards.first(where: {
        return $0.identifier == preferredPhotoID
      })
    {
      resultingHasPhoto = true
      if chosenPhotoCard.identifier == survivor.identifier {
        photoDonorID = nil
      } else {
        photoDonorID = chosenPhotoCard.identifier
        newlyAddedFieldCount += 1
        if merged.isKeyAvailable(CNContactImageDataKey),
          chosenPhotoCard.isKeyAvailable(CNContactImageDataKey),
          let data = chosenPhotoCard.imageData
        {
          merged.imageData = data
        }
      }
    } else if !resultingHasPhoto {
      for donor in absorbed where hasPhotoAvailable(donor) {
        photoDonorID = donor.identifier
        resultingHasPhoto = true
        newlyAddedFieldCount += 1
        if merged.isKeyAvailable(CNContactImageDataKey),
          donor.isKeyAvailable(CNContactImageDataKey),
          let data = donor.imageData
        {
          merged.imageData = data
        }

        break
      }
    }

    // 4. Phone Numbers (deduplicated by canonical phone + extension identity, preserving survivor
    // CNLabeledValue identifiers and upgrading to explicit '+' when available)
    var mergedPhones: [CNLabeledValue<CNPhoneNumber>] = []
    var mergedPhoneRecords: [DuplicateDetector.NormalizedPhoneRecord] = []
    var newlyAddedPhoneIndices: Set<Int> = []

    func ingestPhones(from card: CNContact, isSurvivor: Bool) {
      guard card.isKeyAvailable(CNContactPhoneNumbersKey) else {
        return
      }

      let precomputedForCard = precomputedPhoneRecordsByContactID?[card.identifier]
      for (entryIndex, entry) in card.phoneNumbers.enumerated() {
        let rawVal = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.stringValue)
        guard isNonEmptyPhoneString(rawVal) else {
          continue
        }

        let canonicalRecord: DuplicateDetector.NormalizedPhoneRecord?
        if let precomputedForCard, entryIndex < precomputedForCard.count {
          canonicalRecord = precomputedForCard[entryIndex]
        } else {
          canonicalRecord = DuplicateDetector.canonicalPhoneKeys(
            rawPhone: rawVal,
            on: card,
            labeledPhone: entry,
            defaultRegionCode: defaultRegionCode,
            pinnedRegionCodes: pinnedRegionCodes,
            countryProfile: countryProfile,
            phoneNumberUtility: phoneNumberUtility,
            scanCache: scanCache
          )
        }

        let resolvedRecord =
          canonicalRecord
          ?? DuplicateDetector.NormalizedPhoneRecord(
            dedupKey: "verbatim:\(rawVal.lowercased())",
            e164Base: nil,
            candidateE164s: [],
            nationalDigits: nil,
            extensionDigits: "",
            hasExplicitPlus: CountryCodeResolver.hasExplicitPlusPrefix(rawVal)
          )

        if let existingIdx = Self.findMatchingPhoneIndex(
          for: resolvedRecord,
          in: mergedPhoneRecords
        ) {
          let existing = mergedPhones[existingIdx]
          let existingRecord = mergedPhoneRecords[existingIdx]
          let existingStr = existing.value.stringValue
          let existingIsValidPlus =
            existingRecord.hasExplicitPlus && existingRecord.e164Base != nil
          let candidateIsValidPlus =
            resolvedRecord.hasExplicitPlus && resolvedRecord.e164Base != nil

          let chosenValue: CNPhoneNumber
          let didUpgradeToPlus: Bool
          if !existingIsValidPlus && candidateIsValidPlus {
            chosenValue = CNPhoneNumber(stringValue: rawVal)
            didUpgradeToPlus = true
          } else {
            chosenValue = existing.value
            didUpgradeToPlus = false
          }

          let existingLabelEmpty = CountryCodeResolver.cleanEmailOrURLString(
            existing.label ?? ""
          ).isEmpty
          let candidateLabelEmpty = CountryCodeResolver.cleanEmailOrURLString(
            entry.label ?? ""
          ).isEmpty
          if existingLabelEmpty && !candidateLabelEmpty {
            mergedPhones[existingIdx] = existing.settingLabel(
              sanitizedStoredLabel(entry.label),
              value: chosenValue
            )
          } else if chosenValue.stringValue != existingStr {
            mergedPhones[existingIdx] = existing.settingValue(chosenValue)
          }

          if didUpgradeToPlus {
            mergedPhoneRecords[existingIdx] = resolvedRecord
          }
        } else {
          let newIndex = mergedPhones.count
          let cleanedLabel = sanitizedStoredLabel(entry.label)
          if cleanedLabel != entry.label {
            mergedPhones.append(entry.settingLabel(cleanedLabel))
          } else {
            mergedPhones.append(entry)
          }

          mergedPhoneRecords.append(resolvedRecord)
          if !isSurvivor {
            newlyAddedPhoneIndices.insert(newIndex)
            newlyAddedFieldCount += 1
          }
        }
      }
    }

    ingestPhones(from: survivor, isSurvivor: true)
    for donor in absorbed {
      ingestPhones(from: donor, isSurvivor: false)
    }

    if survivor.isKeyAvailable(CNContactPhoneNumbersKey)
      && merged.isKeyAvailable(CNContactPhoneNumbersKey)
    {
      merged.phoneNumbers = mergedPhones
    }

    // 5. Email Addresses (case-insensitive deduplication)
    var mergedEmails: [CNLabeledValue<NSString>] = []
    var emailIndexByKey: [String: Int] = [:]
    var newlyAddedEmailIndices: Set<Int> = []

    func ingestEmails(from card: CNContact, isSurvivor: Bool) {
      guard card.isKeyAvailable(CNContactEmailAddressesKey) else {
        return
      }

      for entry in card.emailAddresses {
        let rawEmail = String(entry.value)
        let trimmed = CountryCodeResolver.cleanEmailOrURLString(rawEmail)
        guard !trimmed.isEmpty else {
          continue
        }

        let key = trimmed.lowercased()
        if let existingIdx = emailIndexByKey[key] {
          let existing = mergedEmails[existingIdx]
          if CountryCodeResolver.cleanEmailOrURLString(existing.label ?? "").isEmpty
            && !CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "").isEmpty
          {
            mergedEmails[existingIdx] = existing.settingLabel(sanitizedStoredLabel(entry.label))
          }
        } else {
          let newIdx = mergedEmails.count
          emailIndexByKey[key] = newIdx
          let cleanedLabel = sanitizedStoredLabel(entry.label)
          let normalizedEntry: CNLabeledValue<NSString>
          if cleanedLabel != entry.label || trimmed != rawEmail {
            normalizedEntry = entry.settingLabel(cleanedLabel, value: trimmed as NSString)
          } else {
            normalizedEntry = entry
          }

          mergedEmails.append(normalizedEntry)
          if !isSurvivor {
            newlyAddedEmailIndices.insert(newIdx)
            newlyAddedFieldCount += 1
          }
        }
      }
    }

    ingestEmails(from: survivor, isSurvivor: true)
    for donor in absorbed {
      ingestEmails(from: donor, isSurvivor: false)
    }

    if survivor.isKeyAvailable(CNContactEmailAddressesKey)
      && merged.isKeyAvailable(CNContactEmailAddressesKey)
    {
      merged.emailAddresses = mergedEmails
    }

    // 6. Postal Addresses (merge missing postalCode/state/country into matching street+city)
    var mergedAddresses: [CNLabeledValue<CNPostalAddress>] = []
    var mergedFoldedAddresses: [FoldedAddress] = []
    var newlyAddedAddressIndices: Set<Int> = []

    func ingestAddressesSafely() {
      guard
        survivor.isKeyAvailable(CNContactPostalAddressesKey),
        merged.isKeyAvailable(CNContactPostalAddressesKey)
      else {
        return
      }

      let allCards = [survivor] + absorbed
      for cardIndex in allCards.indices {
        let card = allCards[cardIndex]
        let isSurvivor = (cardIndex == 0)
        guard card.isKeyAvailable(CNContactPostalAddressesKey) else {
          continue
        }

        for entry in card.postalAddresses {
          let addr = entry.value
          if isPostalAddressCompletelyEmpty(addr) {
            continue
          }

          let foldedAddr = FoldedAddress(addr)
          if let matchIdx = mergedFoldedAddresses.firstIndex(where: { existingFolded in
            return foldedAddressesRepresentSameLocation(existingFolded, foldedAddr)
          }) {
            let existingLabeled = mergedAddresses[matchIdx]
            let mergedAddr = mergeAddressFields(
              primary: existingLabeled.value,
              secondary: addr
            )
            let didUpdateAddressValue = (mergedAddr != existingLabeled.value)
            let existingLabelEmpty = CountryCodeResolver.cleanEmailOrURLString(
              existingLabeled.label ?? ""
            ).isEmpty
            let incomingLabelEmpty = CountryCodeResolver.cleanEmailOrURLString(
              entry.label ?? ""
            ).isEmpty
            if existingLabelEmpty && !incomingLabelEmpty {
              mergedAddresses[matchIdx] = existingLabeled.settingLabel(
                sanitizedStoredLabel(entry.label),
                value: mergedAddr
              )
            } else if didUpdateAddressValue {
              mergedAddresses[matchIdx] = existingLabeled.settingValue(mergedAddr)
            }

            if didUpdateAddressValue {
              mergedFoldedAddresses[matchIdx] = FoldedAddress(mergedAddr)
            }
          } else {
            let newIdx = mergedAddresses.count
            let cleanedLabel = sanitizedStoredLabel(entry.label)
            if cleanedLabel != entry.label {
              mergedAddresses.append(entry.settingLabel(cleanedLabel))
            } else {
              mergedAddresses.append(entry)
            }

            mergedFoldedAddresses.append(foldedAddr)
            if !isSurvivor {
              newlyAddedAddressIndices.insert(newIdx)
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.postalAddresses = mergedAddresses
    }

    ingestAddressesSafely()

    // 7. URLs, Social Profiles, Instant Messages, Contact Relations & Dates
    var extraFieldsCount = 0

    if survivor.isKeyAvailable(CNContactUrlAddressesKey)
      && merged.isKeyAvailable(CNContactUrlAddressesKey)
    {
      var urls: [CNLabeledValue<NSString>] = []
      var seenURLs: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactUrlAddressesKey) {
        for entry in card.urlAddresses {
          let rawURL = String(entry.value)
          guard let key = CountryCodeResolver.canonicalNonEmptyURLKey(rawURL) else {
            continue
          }

          let cleaned = CountryCodeResolver.cleanEmailOrURLString(rawURL)
          if !seenURLs.contains(key) {
            seenURLs.insert(key)
            let normalizedEntry: CNLabeledValue<NSString>
            if cleaned != rawURL {
              normalizedEntry = entry.settingValue(cleaned as NSString)
            } else {
              normalizedEntry = entry
            }

            urls.append(normalizedEntry)
            if idx > 0 {
              extraFieldsCount += 1
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.urlAddresses = urls
    }

    if survivor.isKeyAvailable(CNContactSocialProfilesKey)
      && merged.isKeyAvailable(CNContactSocialProfilesKey)
    {
      var socials: [CNLabeledValue<CNSocialProfile>] = []
      var seenSocials: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactSocialProfilesKey) {
        for entry in card.socialProfiles {
          guard IncompleteCardsEngine.isNonEmptySocialProfile(entry.value) else {
            continue
          }

          let service = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.service)
            .lowercased()
          let username = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.username)
            .lowercased()
          let urlString = CountryCodeResolver.cleanEmailOrURLString(entry.value.urlString)
            .lowercased()
          let userIdentifier = CountryCodeResolver.trimInvisibleAndWhitespace(
            entry.value.userIdentifier
          )
            .lowercased()
          let key = [service, username, urlString, userIdentifier]
            .map { value in
              return DuplicateGroup.encodeConfirmationAtom(value)
            }
            .joined(separator: "|")
          if !seenSocials.contains(key) {
            seenSocials.insert(key)
            socials.append(entry)
            if idx > 0 {
              extraFieldsCount += 1
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.socialProfiles = socials
    }

    if survivor.isKeyAvailable(CNContactInstantMessageAddressesKey)
      && merged.isKeyAvailable(CNContactInstantMessageAddressesKey)
    {
      var ims: [CNLabeledValue<CNInstantMessageAddress>] = []
      var seenIMs: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactInstantMessageAddressesKey) {
        for entry in card.instantMessageAddresses {
          guard IncompleteCardsEngine.isNonEmptyInstantMessage(entry.value) else {
            continue
          }

          let service = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.service)
            .lowercased()
          let username = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.username)
            .lowercased()
          let key =
            "\(DuplicateGroup.encodeConfirmationAtom(service))|\(DuplicateGroup.encodeConfirmationAtom(username))"
          if !seenIMs.contains(key) {
            seenIMs.insert(key)
            ims.append(entry)
            if idx > 0 {
              extraFieldsCount += 1
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.instantMessageAddresses = ims
    }

    if survivor.isKeyAvailable(CNContactRelationsKey)
      && merged.isKeyAvailable(CNContactRelationsKey)
    {
      var relations: [CNLabeledValue<CNContactRelation>] = []
      var seenRelations: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactRelationsKey) {
        for entry in card.contactRelations {
          guard IncompleteCardsEngine.isNonEmptyContactRelation(entry.value) else {
            continue
          }

          let trimmedName = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.name)
            .lowercased()
          let foldedName = foldToken(entry.value.name)
          let nameKey: String
          if foldedName.isEmpty {
            nameKey = trimmedName
          } else {
            nameKey = foldedName
          }

          let labelKey = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
            .lowercased()
          let key =
            "\(DuplicateGroup.encodeConfirmationAtom(labelKey))|\(DuplicateGroup.encodeConfirmationAtom(nameKey))"
          if !seenRelations.contains(key) {
            seenRelations.insert(key)
            relations.append(entry)
            if idx > 0 {
              extraFieldsCount += 1
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.contactRelations = relations
    }

    if survivor.isKeyAvailable(CNContactDatesKey)
      && merged.isKeyAvailable(CNContactDatesKey)
    {
      var dates: [CNLabeledValue<NSDateComponents>] = []
      var dateIndexByKey: [String: Int] = [:]
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactDatesKey) {
        for entry in card.dates {
          let d = entry.value
          guard isNonEmptyDateComponents(d) else {
            continue
          }

          let calID = canonicalDateCalendarIdentifier(for: d.calendar)
          let eraToken = canonicalDateEraToken(for: d, calendar: d.calendar)

          let leapFlag: String
          if d.isLeapMonth {
            leapFlag = "leap"
          } else {
            leapFlag = "std"
          }

          let normalizedLabel = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
            .lowercased()
          let key = [
            normalizedLabel,
            calID,
            leapFlag,
            eraToken,
            String(d.year),
            String(d.month),
            String(d.day),
          ]
            .map { value in
              return DuplicateGroup.encodeConfirmationAtom(value)
            }
            .joined(separator: "|")
          if let existingIdx = dateIndexByKey[key] {
            let existing = dates[existingIdx]
            if existing.value.era == NSDateComponentUndefined
              && d.era != NSDateComponentUndefined,
              let updatedDate = existing.value.copy() as? NSDateComponents
            {
              updatedDate.era = d.era
              if updatedDate.calendar == nil, let donorCalendar = d.calendar {
                updatedDate.calendar = donorCalendar
              }

              dates[existingIdx] = existing.settingValue(updatedDate)
            }
          } else {
            dateIndexByKey[key] = dates.count
            dates.append(entry)
            if idx > 0 {
              extraFieldsCount += 1
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.dates = dates
    }

    // 8. Apply user field-exclusion toggles (safeguarding against removing every phone and email)
    // and build UI-ready MergedContactPreview off the main thread!
    // Disambiguate colliding `dedupKey`s so ambiguous/local-only retained rows stay individually
    // toggleable in the merge preview.
    var usedPhoneKeys: Set<String> = []
    usedPhoneKeys.reserveCapacity(mergedPhoneRecords.count)
    let phoneSelectionKeys: [String] = mergedPhoneRecords.map { record in
      let baseKey = record.dedupKey
      if usedPhoneKeys.insert(baseKey).inserted {
        return baseKey
      }

      var occurrence = 2
      while true {
        let candidate = "\(baseKey)#dup:\(occurrence)"
        if usedPhoneKeys.insert(candidate).inserted {
          return candidate
        }

        occurrence += 1
      }
    }
    let emailSelectionKeys = mergedEmails.map {
      CountryCodeResolver.cleanEmailOrURLString(String($0.value)).lowercased()
    }
    let addressSelectionKeys = mergedAddresses.map {
      canonicalPostalAddressSelectionKey($0.value)
    }

    let validPhoneKeySet = Set(phoneSelectionKeys)
    let validEmailKeySet = Set(emailSelectionKeys)
    let validAddressKeySet = Set(addressSelectionKeys)

    var effectiveExcludedPhones = customization.excludedPhoneKeys.intersection(validPhoneKeySet)
    var effectiveExcludedEmails = customization.excludedEmailKeys.intersection(validEmailKeySet)
    let effectiveExcludedAddresses = customization.excludedAddressKeys.intersection(
      validAddressKeySet
    )

    let totalContactPoints = mergedPhones.count + mergedEmails.count
    let remainingPhonesCount = phoneSelectionKeys.filter {
      if effectiveExcludedPhones.contains($0) {
        return false
      } else {
        return true
      }
    }.count
    let remainingEmailsCount = emailSelectionKeys.filter {
      if effectiveExcludedEmails.contains($0) {
        return false
      } else {
        return true
      }
    }.count

    if totalContactPoints > 0 && (remainingPhonesCount + remainingEmailsCount) == 0 {
      if let firstPhoneKey = phoneSelectionKeys.first {
        effectiveExcludedPhones.remove(firstPhoneKey)
      } else if let firstEmailKey = emailSelectionKeys.first {
        effectiveExcludedEmails.remove(firstEmailKey)
      }
    }

    var effectiveCustomization = customization
    effectiveCustomization.preferredSurvivorID = reconciledPreferredSurvivorID
    effectiveCustomization.preferredNameSourceID = reconciledPreferredNameSourceID
    effectiveCustomization.preferredPhotoSourceID = reconciledPreferredPhotoSourceID
    effectiveCustomization.excludedPhoneKeys = effectiveExcludedPhones
    effectiveCustomization.excludedEmailKeys = effectiveExcludedEmails
    effectiveCustomization.excludedAddressKeys = effectiveExcludedAddresses

    if survivor.isKeyAvailable(CNContactPhoneNumbersKey)
      && merged.isKeyAvailable(CNContactPhoneNumbersKey)
    {
      var includedPhones: [CNLabeledValue<CNPhoneNumber>] = []
      for (idx, item) in mergedPhones.enumerated() {
        if !effectiveExcludedPhones.contains(phoneSelectionKeys[idx]) {
          includedPhones.append(item)
        }
      }

      merged.phoneNumbers = includedPhones
    }

    if survivor.isKeyAvailable(CNContactEmailAddressesKey)
      && merged.isKeyAvailable(CNContactEmailAddressesKey)
    {
      var includedEmails: [CNLabeledValue<NSString>] = []
      for (idx, item) in mergedEmails.enumerated() {
        if !effectiveExcludedEmails.contains(emailSelectionKeys[idx]) {
          includedEmails.append(item)
        }
      }

      merged.emailAddresses = includedEmails
    }

    if survivor.isKeyAvailable(CNContactPostalAddressesKey)
      && merged.isKeyAvailable(CNContactPostalAddressesKey)
    {
      var includedAddresses: [CNLabeledValue<CNPostalAddress>] = []
      for (idx, item) in mergedAddresses.enumerated() {
        if !effectiveExcludedAddresses.contains(addressSelectionKeys[idx]) {
          includedAddresses.append(item)
        }
      }

      merged.postalAddresses = includedAddresses
    }

    let immutableSnapshot = (merged.copy() as? CNContact) ?? survivor
    let displayName = displayTitle(for: immutableSnapshot)
    let initials = Contact.makeInitials(from: displayName)
    let avatarColorIndex = Contact.makeAvatarColorIndex(for: displayName)

    let phonePreviews = mergedPhones.enumerated().map { idx, item in
      let key = phoneSelectionKeys[idx]
      let included: Bool
      if effectiveExcludedPhones.contains(key) {
        included = false
      } else {
        included = true
      }

      return MergedPreviewValue(
        id: "phone-\(idx)",
        selectionKey: key,
        label: localizedLabelString(item.label),
        value: item.value.stringValue,
        isNewlyCombined: newlyAddedPhoneIndices.contains(idx),
        isIncluded: included
      )
    }

    let emailPreviews = mergedEmails.enumerated().map { idx, item in
      let key = emailSelectionKeys[idx]
      let included: Bool
      if effectiveExcludedEmails.contains(key) {
        included = false
      } else {
        included = true
      }

      return MergedPreviewValue(
        id: "email-\(idx)",
        selectionKey: key,
        label: localizedLabelString(item.label),
        value: String(item.value),
        isNewlyCombined: newlyAddedEmailIndices.contains(idx),
        isIncluded: included
      )
    }

    let addressPreviews = mergedAddresses.enumerated().map { idx, item in
      let key = addressSelectionKeys[idx]
      let included: Bool
      if effectiveExcludedAddresses.contains(key) {
        included = false
      } else {
        included = true
      }

      return MergedPreviewValue(
        id: "addr-\(idx)",
        selectionKey: key,
        label: localizedLabelString(item.label),
        value: formatPostalAddressOneLine(item.value),
        isNewlyCombined: newlyAddedAddressIndices.contains(idx),
        isIncluded: included
      )
    }

    let activePhoneCount = phonePreviews.filter(\.isIncluded).count
    let activeEmailCount = emailPreviews.filter(\.isIncluded).count
    let activeAddressCount = addressPreviews.filter(\.isIncluded).count

    let preview = MergedContactPreview(
      displayName: displayName,
      automaticDisplayName: automaticDisplayName,
      initials: initials,
      avatarColorIndex: avatarColorIndex,
      organizationSummary: formatOrganizationSummary(for: immutableSnapshot),
      phones: phonePreviews,
      emails: emailPreviews,
      addresses: addressPreviews,
      birthdaySummary: formatBirthdaySummary(for: immutableSnapshot),
      hasPhoto: resultingHasPhoto,
      extraFieldsCount: extraFieldsCount,
      conciseSummary: buildConciseSummary(
        phoneCount: activePhoneCount,
        emailCount: activeEmailCount,
        addressCount: activeAddressCount,
        newlyAddedFieldCount: newlyAddedFieldCount
      )
    )

    return (merged, photoDonorID, preview, effectiveCustomization)
  }

  // MARK: - Formatting & Summary Helpers

  private static func makeSourceSummary(
    for contact: CNContact,
    isPrimarySurvivor: Bool
  ) -> DuplicateSourceCardSummary {
    var phones: [String] = []
    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for entry in contact.phoneNumbers {
        let trimmedPhone = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.stringValue)
        guard isNonEmptyPhoneString(trimmedPhone) else {
          continue
        }

        let lbl = localizedLabelString(entry.label)
        if lbl.isEmpty {
          phones.append(trimmedPhone)
        } else {
          phones.append("\(trimmedPhone) (\(lbl))")
        }
      }
    }

    var emails: [String] = []
    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        let trimmedEmail = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
        if !trimmedEmail.isEmpty {
          emails.append(trimmedEmail)
        }
      }
    }

    var addresses: [String] = []
    if contact.isKeyAvailable(CNContactPostalAddressesKey) {
      for entry in contact.postalAddresses {
        if isPostalAddressCompletelyEmpty(entry.value) {
          continue
        }

        let formatted = formatPostalAddressOneLine(entry.value)
        if !formatted.isEmpty {
          addresses.append(formatted)
        }
      }
    }

    var badges: [String] = []
    if hasPhotoAvailable(contact) {
      badges.append("Photo")
    }

    if hasNonEmptyBirthday(contact) {
      badges.append("Birthday")
    }

    let urlCount = nonBlankURLCount(in: contact)
    if urlCount > 0 {
      badges.append("\(urlCount) URL")
    }

    let cardHasPhoto = hasPhotoAvailable(contact)
    return DuplicateSourceCardSummary(
      id: contact.identifier,
      displayName: displayTitle(for: contact),
      selectableName: selectableIdentityName(for: contact),
      organizationSummary: formatOrganizationSummary(for: contact),
      phoneSummaries: phones,
      emailSummaries: emails,
      addressSummaries: addresses,
      metadataBadges: badges,
      hasPhoto: cardHasPhoto,
      isPrimarySurvivor: isPrimarySurvivor
    )
  }

  private static func buildConciseSummary(
    phoneCount: Int,
    emailCount: Int,
    addressCount: Int,
    newlyAddedFieldCount: Int
  ) -> String {
    if newlyAddedFieldCount == 0 {
      return "Removes redundant duplicate card"
    }

    var parts: [String] = []
    if phoneCount > 0 {
      let word: String
      if phoneCount == 1 {
        word = "number"
      } else {
        word = "numbers"
      }

      parts.append("\(phoneCount) \(word)")
    }

    if emailCount > 0 {
      let word: String
      if emailCount == 1 {
        word = "email"
      } else {
        word = "emails"
      }

      parts.append("\(emailCount) \(word)")
    }

    if addressCount > 0 {
      let word: String
      if addressCount == 1 {
        word = "address"
      } else {
        word = "addresses"
      }

      parts.append("\(addressCount) \(word)")
    }

    if parts.isEmpty {
      return "Combines contact details"
    }

    return "Keeps " + parts.joined(separator: ", ")
  }

  private static func isPostalAddressCompletelyEmpty(_ address: CNPostalAddress) -> Bool {
    let fields = [
      address.street,
      address.subLocality,
      address.city,
      address.subAdministrativeArea,
      address.state,
      address.postalCode,
      address.country,
      address.isoCountryCode,
    ]
    for field in fields {
      if !CountryCodeResolver.trimInvisibleAndWhitespace(field).isEmpty {
        return false
      }
    }

    return true
  }

  static func canonicalPostalCountryKey(_ address: CNPostalAddress) -> String {
    if let resolvedISO = CountryCatalog.resolvePostalRegionCode(
      fromCountryOrISOCode: address.isoCountryCode
    ) {
      return resolvedISO
    }

    if let resolvedCountry = CountryCatalog.resolvePostalRegionCode(
      fromCountryOrISOCode: address.country
    ) {
      return resolvedCountry
    }

    return foldToken(address.country)
  }

  private struct FoldedAddress {
    let street: String
    let subLocality: String
    let city: String
    let subAdministrativeArea: String
    let state: String
    let postalCode: String
    let country: String
    let countrySlot: String

    init(_ address: CNPostalAddress) {
      let street = foldToken(address.street)
      let subLocality = foldToken(address.subLocality)
      let city = foldToken(address.city)
      let subAdministrativeArea = foldToken(address.subAdministrativeArea)
      let state = foldToken(address.state)
      let postalCode = foldToken(address.postalCode)
      let country = ContactMerger.canonicalPostalCountryKey(address)
      let countrySlot: String
      if country.isEmpty {
        countrySlot = foldToken(address.isoCountryCode)
      } else {
        countrySlot = country
      }

      self.street = street
      self.subLocality = subLocality
      self.city = city
      self.subAdministrativeArea = subAdministrativeArea
      self.state = state
      self.postalCode = postalCode
      self.country = country
      self.countrySlot = countrySlot
    }
  }

  private static func foldedAddressesRepresentSameLocation(
    _ a: FoldedAddress,
    _ b: FoldedAddress
  ) -> Bool {
    // Conflicting non-empty state, postal code, country, city, sub-administrative area, or
    // sub-locality always represent distinct locations.
    if !a.state.isEmpty && !b.state.isEmpty && a.state != b.state {
      return false
    }

    if !a.postalCode.isEmpty && !b.postalCode.isEmpty && a.postalCode != b.postalCode {
      return false
    }

    if !a.countrySlot.isEmpty && !b.countrySlot.isEmpty && a.countrySlot != b.countrySlot {
      return false
    }

    if !a.city.isEmpty && !b.city.isEmpty && a.city != b.city {
      return false
    }

    if !a.subAdministrativeArea.isEmpty
      && !b.subAdministrativeArea.isEmpty
      && a.subAdministrativeArea != b.subAdministrativeArea
    {
      return false
    }

    if !a.subLocality.isEmpty && !b.subLocality.isEmpty && a.subLocality != b.subLocality {
      return false
    }

    // Identical non-empty canonical address tuples always represent the same location and must
    // collapse so MergedContactPreview never emits duplicate selectionKey rows.
    if a.street == b.street
      && a.subLocality == b.subLocality
      && a.city == b.city
      && a.subAdministrativeArea == b.subAdministrativeArea
      && a.state == b.state
      && a.postalCode == b.postalCode
      && a.countrySlot == b.countrySlot
    {
      return true
    }

    if !a.street.isEmpty && a.street == b.street {
      if (!a.city.isEmpty && a.city == b.city)
        || (!a.postalCode.isEmpty && a.postalCode == b.postalCode)
      {
        return true
      }

      if a.city.isEmpty && b.city.isEmpty && a.postalCode.isEmpty && b.postalCode.isEmpty {
        return true
      }
    }

    if a.street.isEmpty && b.street.isEmpty {
      if !a.city.isEmpty && a.city == b.city {
        if (!a.state.isEmpty && a.state == b.state)
          || (!a.postalCode.isEmpty && a.postalCode == b.postalCode)
          || (!a.country.isEmpty && a.country == b.country)
          || (!a.subAdministrativeArea.isEmpty
            && a.subAdministrativeArea == b.subAdministrativeArea)
          || (!a.subLocality.isEmpty && a.subLocality == b.subLocality)
        {
          return true
        }
      } else if a.city.isEmpty && b.city.isEmpty && !a.country.isEmpty && a.country == b.country
        && a.state == b.state && a.subAdministrativeArea == b.subAdministrativeArea
        && a.subLocality == b.subLocality && a.postalCode == b.postalCode
      {
        return true
      }
    }

    return false
  }

  static func addressesRepresentSameLocation(
    _ a: CNPostalAddress,
    _ b: CNPostalAddress
  ) -> Bool {
    if isPostalAddressCompletelyEmpty(a) || isPostalAddressCompletelyEmpty(b) {
      return false
    }

    return foldedAddressesRepresentSameLocation(FoldedAddress(a), FoldedAddress(b))
  }

  private static func mergedPostalSubfield(primary: String, secondary: String) -> String {
    let trimmedPrimary = CountryCodeResolver.trimInvisibleAndWhitespace(primary)
    if !trimmedPrimary.isEmpty {
      return trimmedPrimary
    }

    let trimmedSecondary = CountryCodeResolver.trimInvisibleAndWhitespace(secondary)
    if !trimmedSecondary.isEmpty {
      return trimmedSecondary
    }

    return ""
  }

  private static func mergedPostalISOCountryCode(primary: String, secondary: String) -> String {
    let primaryCanonical = CountryCatalog.resolvePostalRegionCode(
      fromCountryOrISOCode: primary
    )
    let secondaryCanonical = CountryCatalog.resolvePostalRegionCode(
      fromCountryOrISOCode: secondary
    )
    if let primaryCanonical {
      return primaryCanonical
    }

    if let secondaryCanonical {
      return secondaryCanonical
    }

    return mergedPostalSubfield(primary: primary, secondary: secondary)
  }

  private static func mergeAddressFields(
    primary: CNPostalAddress,
    secondary: CNPostalAddress
  ) -> CNPostalAddress {
    let mutable = (primary.mutableCopy() as? CNMutablePostalAddress) ?? CNMutablePostalAddress()
    mutable.street = mergedPostalSubfield(
      primary: mutable.street,
      secondary: secondary.street
    )
    mutable.subLocality = mergedPostalSubfield(
      primary: mutable.subLocality,
      secondary: secondary.subLocality
    )
    mutable.city = mergedPostalSubfield(
      primary: mutable.city,
      secondary: secondary.city
    )
    mutable.subAdministrativeArea = mergedPostalSubfield(
      primary: mutable.subAdministrativeArea,
      secondary: secondary.subAdministrativeArea
    )
    mutable.state = mergedPostalSubfield(
      primary: mutable.state,
      secondary: secondary.state
    )
    mutable.postalCode = mergedPostalSubfield(
      primary: mutable.postalCode,
      secondary: secondary.postalCode
    )
    mutable.country = mergedPostalSubfield(
      primary: mutable.country,
      secondary: secondary.country
    )
    mutable.isoCountryCode = mergedPostalISOCountryCode(
      primary: mutable.isoCountryCode,
      secondary: secondary.isoCountryCode
    )

    return (mutable.copy() as? CNPostalAddress) ?? primary
  }

  static func canonicalPostalAddressSelectionKey(_ address: CNPostalAddress) -> String {
    var countrySlot = canonicalPostalCountryKey(address)
    if countrySlot.isEmpty {
      countrySlot = foldToken(address.isoCountryCode)
    }

    let components = [
      foldToken(address.street),
      foldToken(address.subLocality),
      foldToken(address.city),
      foldToken(address.subAdministrativeArea),
      foldToken(address.state),
      foldToken(address.postalCode),
      countrySlot,
    ]
    // Length-prefix each component (matching DuplicateGroup.encodeConfirmationAtom) because
    // Character("|").isSymbol is true and foldToken preserves "|" inside subfield values.
    var encodedComponents: [String] = []
    encodedComponents.reserveCapacity(components.count)
    for component in components {
      encodedComponents.append("\(component.utf8.count):\(component)")
    }

    return encodedComponents.joined(separator: "|")
  }

  static func selectableIdentityName(for contact: CNContact) -> String? {
    if let primary = Contact.primaryFormattedIdentityName(for: contact) {
      return primary
    }

    let prefix = safeString(contact, key: CNContactNamePrefixKey) { $0.namePrefix }
    let given = safeString(contact, key: CNContactGivenNameKey) { $0.givenName }
    let middle = safeString(contact, key: CNContactMiddleNameKey) { $0.middleName }
    let family = safeString(contact, key: CNContactFamilyNameKey) { $0.familyName }
    let previousFamily = safeString(contact, key: CNContactPreviousFamilyNameKey) {
      $0.previousFamilyName
    }
    let suffix = safeString(contact, key: CNContactNameSuffixKey) { $0.nameSuffix }
    let structuredFallback = [prefix, given, middle, family, previousFamily, suffix]
      .filter { part in
        if part.isEmpty {
          return false
        } else {
          return true
        }
      }
      .joined(separator: " ")
    if !structuredFallback.isEmpty {
      return structuredFallback
    }

    return Contact.phoneticFormattedIdentityName(for: contact)
  }

  private static func displayTitle(for contact: CNContact) -> String {
    return Contact.resolvedCardDisplayTitle(for: contact)
  }

  private static func formatOrganizationSummary(for contact: CNContact) -> String? {
    let org = safeString(contact, key: CNContactOrganizationNameKey) { $0.organizationName }
    let title = safeString(contact, key: CNContactJobTitleKey) { $0.jobTitle }
    if !title.isEmpty && !org.isEmpty {
      return "\(title) • \(org)"
    } else if !org.isEmpty {
      return org
    } else if !title.isEmpty {
      return title
    }

    return nil
  }

  private struct BirthdayFormatterKey: Hashable {
    let localeIdentifier: String
    let calendarIdentifier: Calendar.Identifier
    let timeZoneIdentifier: String
    let template: String
  }

  private static let birthdayFormatterLock = NSLock()
  private static var birthdayFormatterCache: [BirthdayFormatterKey: DateFormatter] = [:]

  static func formatBirthdayDate(
    _ date: Date,
    hasYear: Bool,
    locale: Locale = .current,
    calendar: Calendar = .current,
    timeZone: TimeZone = .current
  ) -> String {
    let template: String
    if hasYear {
      template = "yMMMd"
    } else {
      template = "MMMd"
    }

    let key = BirthdayFormatterKey(
      localeIdentifier: locale.identifier,
      calendarIdentifier: calendar.identifier,
      timeZoneIdentifier: timeZone.identifier,
      template: template
    )

    return birthdayFormatterLock.withLock {
      let formatter: DateFormatter
      if let cached = birthdayFormatterCache[key] {
        formatter = cached
      } else {
        let created = DateFormatter()
        created.locale = locale
        created.calendar = calendar
        created.timeZone = timeZone
        created.setLocalizedDateFormatFromTemplate(template)
        birthdayFormatterCache[key] = created
        formatter = created
      }

      return formatter.string(from: date)
    }
  }

  private static func formatBirthdaySummary(for contact: CNContact) -> String? {
    if contact.isKeyAvailable(CNContactBirthdayKey),
      let bday = contact.birthday,
      let formatted = formatBirthdayComponents(
        bday,
        defaultCalendar: Calendar(identifier: .gregorian)
      )
    {
      return formatted
    }

    if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey),
      let altBday = contact.nonGregorianBirthday,
      let altCalendar = altBday.calendar,
      let formatted = formatBirthdayComponents(altBday, defaultCalendar: altCalendar)
    {
      return formatted
    }

    return nil
  }

  private static func formatBirthdayComponents(
    _ bday: DateComponents,
    defaultCalendar: Calendar
  ) -> String? {
    guard
      let month = bday.month,
      let day = bday.day,
      month != NSDateComponentUndefined,
      day != NSDateComponentUndefined
    else {
      return nil
    }

    let validYear: Int?
    if let year = bday.year, year != NSDateComponentUndefined {
      validYear = year
    } else {
      validYear = nil
    }

    let calendar = bday.calendar ?? defaultCalendar
    var comps = DateComponents()
    comps.calendar = calendar
    comps.month = month
    comps.day = day
    if let isLeapMonth = bday.isLeapMonth {
      comps.isLeapMonth = isLeapMonth
    }

    if let era = bday.era, era != NSDateComponentUndefined {
      comps.era = era
    }

    let resolvedDate: Date?
    if let validYear {
      comps.year = validYear
      resolvedDate = calendar.date(from: comps)
    } else if calendar.identifier == .gregorian || calendar.identifier == .iso8601 {
      comps.year = 2000
      resolvedDate = calendar.date(from: comps)
    } else {
      resolvedDate =
        calendar.date(from: comps)
        ?? calendar.nextDate(
          after: Date(),
          matching: comps,
          matchingPolicy: .nextTimePreservingSmallerComponents
        )
    }

    guard let date = resolvedDate else {
      return nil
    }

    let hasYear: Bool
    if validYear != nil {
      hasYear = true
    } else {
      hasYear = false
    }

    return formatBirthdayDate(
      date,
      hasYear: hasYear,
      calendar: calendar,
      timeZone: calendar.timeZone
    )
  }

  private static func formatPostalAddressOneLine(_ address: CNPostalAddress) -> String {
    let trimmedCountry = CountryCodeResolver.trimInvisibleAndWhitespace(address.country)
    let countryDisplay: String
    if trimmedCountry.isEmpty {
      countryDisplay = CountryCodeResolver.trimInvisibleAndWhitespace(address.isoCountryCode)
    } else {
      countryDisplay = trimmedCountry
    }

    var streetLines: [String] = []
    for rawLine in address.street.components(separatedBy: .newlines) {
      let trimmedLine = CountryCodeResolver.trimInvisibleAndWhitespace(rawLine)
      if !trimmedLine.isEmpty {
        streetLines.append(trimmedLine)
      }
    }

    let formattedStreet = streetLines.joined(separator: ", ")

    let rawParts = [
      formattedStreet,
      address.subLocality,
      address.city,
      address.subAdministrativeArea,
      address.state,
      address.postalCode,
      countryDisplay,
    ]
    var parts: [String] = []
    for rawPart in rawParts {
      let trimmedPart = CountryCodeResolver.trimInvisibleAndWhitespace(rawPart)
      if !trimmedPart.isEmpty {
        parts.append(trimmedPart)
      }
    }

    return parts.joined(separator: ", ")
  }

  private static func sanitizedStoredLabel(_ rawLabel: String?) -> String? {
    guard let rawLabel, !rawLabel.isEmpty else {
      return rawLabel
    }

    let cleaned = CountryCodeResolver.cleanEmailOrURLString(rawLabel)
    if cleaned.isEmpty {
      return nil
    }

    return cleaned
  }

  private static func localizedLabelString(_ rawLabel: String?) -> String {
    return CountryCodeResolver.sanitizedLocalizedLabel(rawLabel)
  }

  private static func hasPhotoAvailable(_ contact: CNContact) -> Bool {
    if contact.isKeyAvailable(CNContactImageDataAvailableKey) && contact.imageDataAvailable {
      return true
    }

    if contact.isKeyAvailable(CNContactImageDataKey),
      let imageData = contact.imageData,
      !imageData.isEmpty
    {
      return true
    }

    if contact.isKeyAvailable(CNContactThumbnailImageDataKey),
      let thumbnailData = contact.thumbnailImageData,
      !thumbnailData.isEmpty
    {
      return true
    }

    return false
  }
}

// MARK: - Shared Internal Utilities

private struct UnionFind {
  private var parent: [Int]
  private var rank: [Int]
  private var containsHighCluster: [Bool]

  init(count: Int) {
    self.parent = Array(0..<count)
    self.rank = Array(repeating: 0, count: count)
    self.containsHighCluster = Array(repeating: false, count: count)
  }

  mutating func markHighCluster(for x: Int) {
    let root = find(x)
    containsHighCluster[root] = true
  }

  mutating func isHighCluster(_ x: Int) -> Bool {
    let root = find(x)
    return containsHighCluster[root]
  }

  mutating func find(_ x: Int) -> Int {
    if parent[x] != x {
      parent[x] = find(parent[x])
    }

    return parent[x]
  }

  mutating func unite(_ a: Int, _ b: Int) {
    let rootA = find(a)
    let rootB = find(b)
    if rootA == rootB {
      return
    }

    let mergedHasHigh = containsHighCluster[rootA] || containsHighCluster[rootB]
    if rank[rootA] < rank[rootB] {
      parent[rootA] = rootB
      containsHighCluster[rootB] = mergedHasHigh
    } else if rank[rootA] > rank[rootB] {
      parent[rootB] = rootA
      containsHighCluster[rootA] = mergedHasHigh
    } else {
      parent[rootB] = rootA
      rank[rootA] += 1
      containsHighCluster[rootA] = mergedHasHigh
    }
  }
}

private func safeString(
  _ contact: CNContact,
  key: String,
  extractor: (CNContact) -> String
) -> String {
  guard contact.isKeyAvailable(key) else {
    return ""
  }

  return CountryCodeResolver.cleanEmailOrURLString(extractor(contact))
}

private struct PersonWordSegment {
  let range: Range<String.Index>
  let word: String
}

func mayContainPersonNameWordDelimiter(_ text: String) -> Bool {
  for scalar in text.unicodeScalars {
    let v = scalar.value
    if v < 0x80 {
      if v == 0x20 || (v >= 0x09 && v <= 0x0D) {
        return true
      }
    } else {
      if scalar.properties.isWhitespace {
        return true
      }

      if v == 0x30FB || v == 0xFF65 || v == 0x00B7 || v == 0x2027 {
        return true
      }
    }
  }

  return false
}

func foldedPersonWordSegments(in text: String, folded: String) -> [String] {
  guard !text.isEmpty else {
    return []
  }

  if !mayContainPersonNameWordDelimiter(text) {
    if folded.isEmpty {
      return []
    } else {
      return [folded]
    }
  }

  return splitPersonWordSegments(in: text)
    .map { segment in
      return foldToken(segment.word)
    }
    .filter { token in
      if token.isEmpty {
        return false
      } else {
        return true
      }
    }
}

private func isPersonNameWordDelimiter(_ ch: Character, hasKanaContext: Bool) -> Bool {
  if ch.isWhitespace {
    return true
  }

  for scalar in ch.unicodeScalars {
    let v = scalar.value
    if v == 0x30FB || v == 0xFF65 {
      return true
    }

    if hasKanaContext && (v == 0x00B7 || v == 0x2027) {
      return true
    }
  }

  return false
}

private func splitPersonWordSegments(in text: String) -> [PersonWordSegment] {
  let hasKana = containsKanaUnicodeScalar(text)
  var segments: [PersonWordSegment] = []
  var segmentStart: String.Index?
  var index = text.startIndex
  while index < text.endIndex {
    let ch = text[index]
    if isPersonNameWordDelimiter(ch, hasKanaContext: hasKana) {
      if let start = segmentStart {
        segments.append(
          PersonWordSegment(range: start..<index, word: String(text[start..<index]))
        )
        segmentStart = nil
      }
    } else if segmentStart == nil {
      segmentStart = index
    }

    index = text.index(after: index)
  }

  if let start = segmentStart {
    segments.append(
      PersonWordSegment(
        range: start..<text.endIndex,
        word: String(text[start..<text.endIndex])
      )
    )
  }

  return segments
}

private func scalarsContainKana(_ scalars: String.UnicodeScalarView) -> Bool {
  for scalar in scalars {
    let v = scalar.value
    if (v >= 0x3040 && v <= 0x30FF) || (v >= 0xFF66 && v <= 0xFF9F) {
      return true
    }
  }

  return false
}

private func containsKanaUnicodeScalar(_ text: String) -> Bool {
  return scalarsContainKana(text.unicodeScalars)
}

private func characterContainsKanaUnicodeScalar(_ ch: Character) -> Bool {
  for scalar in ch.unicodeScalars {
    let v = scalar.value
    if (v >= 0x3040 && v <= 0x30FF) || (v >= 0xFF66 && v <= 0xFF9F) {
      return true
    }
  }

  return false
}

private func isCJKKanaOrHangulScalar(_ scalar: UnicodeScalar) -> Bool {
  let v = scalar.value
  if (v >= 0x3040 && v <= 0x312F)
    || (v >= 0x3400 && v <= 0x9FFF)
    || (v >= 0xAC00 && v <= 0xD7AF)
    || (v >= 0xF900 && v <= 0xFAFF)
    || (v >= 0xFF66 && v <= 0xFF9F)
  {
    return true
  } else {
    return false
  }
}

private func isSingleAlphabeticInitial(_ folded: String) -> Bool {
  guard folded.count == 1, let scalar = folded.unicodeScalars.first else {
    return false
  }

  if isCJKKanaOrHangulScalar(scalar) {
    return false
  }

  return scalar.properties.isAlphabetic
}

private func canMatchAsAlphabeticPrefix(_ a: String, _ b: String) -> Bool {
  guard !a.isEmpty && !b.isEmpty else {
    return false
  }

  for scalar in a.unicodeScalars {
    if scalar.properties.isWhitespace {
      continue
    }

    if !scalar.properties.isAlphabetic || isCJKKanaOrHangulScalar(scalar) {
      return false
    }
  }

  for scalar in b.unicodeScalars {
    if scalar.properties.isWhitespace {
      continue
    }

    if !scalar.properties.isAlphabetic || isCJKKanaOrHangulScalar(scalar) {
      return false
    }
  }

  if a.hasPrefix(b) || b.hasPrefix(a) {
    return true
  } else {
    return false
  }
}

func stripEmojiPresentationVariationSelectors(_ text: String) -> String {
  var needsStripping = false
  for scalar in text.unicodeScalars {
    if scalar.value == 0xFE0E || scalar.value == 0xFE0F {
      needsStripping = true
      break
    }
  }

  guard needsStripping else {
    return text
  }

  var output = String.UnicodeScalarView()
  output.reserveCapacity(text.unicodeScalars.count)
  for scalar in text.unicodeScalars {
    if scalar.value == 0xFE0E || scalar.value == 0xFE0F {
      continue
    }

    output.append(scalar)
  }

  return String(output)
}

private func normalizeVisibleTextForTokenFolding(_ raw: String) -> String {
  let stripped = CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(raw)
  let withoutVariationSelectors = stripEmojiPresentationVariationSelectors(stripped)
  return CountryCodeResolver.trimInvisibleAndWhitespace(withoutVariationSelectors)
}

/// Normalizes a string already returned by `CountryCodeResolver.cleanEmailOrURLString` /
/// `safeString`: skips redundant invisible-scalar stripping and only re-trims when an emoji
/// presentation variation selector (`U+FE0E` / `U+FE0F`) was removed and could expose edge
/// whitespace.
private func stripVariationSelectorsAndRetrimIfNeeded(_ cleaned: String) -> String {
  let withoutVariationSelectors = stripEmojiPresentationVariationSelectors(cleaned)
  if withoutVariationSelectors.utf8.count == cleaned.utf8.count {
    return cleaned
  }

  return CountryCodeResolver.trimInvisibleAndWhitespace(withoutVariationSelectors)
}

private func isEmojiOrSymbolTokenCharacter(_ ch: Character) -> Bool {
  if ch.isSymbol {
    return true
  }

  for scalar in ch.unicodeScalars {
    let v = scalar.value
    if v == 0x20E3 || v == 0x203C || v == 0x2049 || v == 0x3030 || v == 0x303D {
      return true
    }

    if scalar.properties.isEmojiPresentation {
      return true
    }
  }

  return false
}

private let tokenFoldingPOSIXLocale = Locale(identifier: "en_US_POSIX")

private func flushFoldedNonASCIIRun(
  _ pendingRun: inout String,
  currentToken: inout String,
  tokens: inout [String]
) {
  guard !pendingRun.isEmpty else {
    return
  }

  let folded = pendingRun.folding(
    options: [.diacriticInsensitive, .caseInsensitive],
    locale: tokenFoldingPOSIXLocale
  )
  pendingRun.removeAll(keepingCapacity: true)
  for sub in folded {
    if sub.isLetter || sub.isNumber || isEmojiOrSymbolTokenCharacter(sub) {
      currentToken.append(sub)
    } else if !currentToken.isEmpty {
      tokens.append(currentToken)
      currentToken = ""
    }
  }
}

private func appendASCIIOrQueueNonASCII(
  _ ch: Character,
  pendingNonASCII: inout String,
  currentToken: inout String,
  tokens: inout [String]
) {
  if let ascii = ch.asciiValue {
    flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
    if ascii >= 65 && ascii <= 90 {
      currentToken.append(Character(UnicodeScalar(ascii + 32)))
    } else {
      currentToken.append(ch)
    }

    return
  }

  pendingNonASCII.append(ch)
}

private func extractFoldedPrimaryTokens(fromNormalizedVisible text: String) -> [String] {
  var tokens: [String] = []
  var currentToken = ""
  var pendingNonASCII = ""

  for ch in text {
    if isEmojiOrSymbolTokenCharacter(ch) {
      flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
      currentToken += String(ch).lowercased()
    } else if ch.isLetter || ch.isNumber {
      appendASCIIOrQueueNonASCII(
        ch,
        pendingNonASCII: &pendingNonASCII,
        currentToken: &currentToken,
        tokens: &tokens
      )
    } else {
      flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
      if !currentToken.isEmpty {
        tokens.append(currentToken)
        currentToken = ""
      }
    }
  }

  flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
  if !currentToken.isEmpty {
    tokens.append(currentToken)
  }

  return tokens
}

func foldPhoneticToken(_ raw: String) -> String {
  let trimmed = normalizeVisibleTextForTokenFolding(raw)
  return foldNormalizedVisiblePhoneticToken(trimmed)
}

func foldAlreadyCleanedPhoneticToken(_ cleaned: String) -> String {
  guard !cleaned.isEmpty else {
    return ""
  }

  let trimmed = stripVariationSelectorsAndRetrimIfNeeded(cleaned)
  return foldNormalizedVisiblePhoneticToken(trimmed)
}

private func foldNormalizedVisiblePhoneticToken(_ trimmed: String) -> String {
  guard !trimmed.isEmpty else {
    return ""
  }

  if let fast = fastFoldCleanASCIIToken(trimmed) {
    return fast
  }

  let compat = stripEmojiPresentationVariationSelectors(
    trimmed.precomposedStringWithCompatibilityMapping
  )
  if containsKanaUnicodeScalar(compat) {
    var normalizedScalars = String.UnicodeScalarView()
    for scalar in compat.unicodeScalars {
      let v = scalar.value
      if (v >= 0x3041 && v <= 0x3096) || v == 0x309D || v == 0x309E {
        if let katakana = UnicodeScalar(v + 0x60) {
          normalizedScalars.append(katakana)
        } else {
          normalizedScalars.append(scalar)
        }
      } else {
        normalizedScalars.append(scalar)
      }
    }

    let normalized = String(normalizedScalars)
    var tokens: [String] = []
    var currentToken = ""
    var pendingNonASCII = ""
    for ch in normalized {
      if isEmojiOrSymbolTokenCharacter(ch) {
        flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
        currentToken += String(ch).lowercased()
      } else if ch.isLetter || ch.isNumber {
        if characterContainsKanaUnicodeScalar(ch) {
          flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
          currentToken.append(ch)
        } else {
          appendASCIIOrQueueNonASCII(
            ch,
            pendingNonASCII: &pendingNonASCII,
            currentToken: &currentToken,
            tokens: &tokens
          )
        }
      } else {
        flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
        if !currentToken.isEmpty {
          tokens.append(currentToken)
          currentToken = ""
        }
      }
    }

    flushFoldedNonASCIIRun(&pendingNonASCII, currentToken: &currentToken, tokens: &tokens)
    if !currentToken.isEmpty {
      tokens.append(currentToken)
    }

    if !tokens.isEmpty {
      return tokens.joined(separator: " ")
    }

    let fallbackParts = normalized.lowercased().split { ch in
      return ch.isWhitespace
    }
    return fallbackParts.joined(separator: " ")
  }

  return foldToken(compat)
}

private func isASCIIAlphanumericByte(_ byte: UInt8) -> Bool {
  if (byte >= 0x30 && byte <= 0x39)
    || (byte >= 0x41 && byte <= 0x5A)
    || (byte >= 0x61 && byte <= 0x7A)
  {
    return true
  } else {
    return false
  }
}

/// Fast path for already-trimmed strings consisting solely of ASCII alphanumeric words separated
/// by single `0x20` spaces, bypassing `Character` iteration and token array allocations.
private func fastFoldCleanASCIIToken(_ text: String) -> String? {
  let utf8 = text.utf8
  guard let first = utf8.first, let last = utf8.last else {
    return nil
  }

  if !isASCIIAlphanumericByte(first) || !isASCIIAlphanumericByte(last) {
    return nil
  }

  var hasUppercase = false
  var previousWasSpace = false
  for byte in utf8 {
    if isASCIIAlphanumericByte(byte) {
      if byte >= 0x41 && byte <= 0x5A {
        hasUppercase = true
      }

      previousWasSpace = false
    } else if byte == 0x20 && !previousWasSpace {
      previousWasSpace = true
    } else {
      return nil
    }
  }

  if !hasUppercase {
    return text
  }

  var lowercasedBytes = [UInt8]()
  lowercasedBytes.reserveCapacity(utf8.count)
  for byte in utf8 {
    if byte >= 0x41 && byte <= 0x5A {
      lowercasedBytes.append(byte + 32)
    } else {
      lowercasedBytes.append(byte)
    }
  }

  return String(decoding: lowercasedBytes, as: UTF8.self)
}

func foldToken(_ raw: String) -> String {
  let trimmed = normalizeVisibleTextForTokenFolding(raw)
  return foldNormalizedVisibleToken(trimmed)
}

func foldAlreadyCleanedToken(_ cleaned: String) -> String {
  guard !cleaned.isEmpty else {
    return ""
  }

  let trimmed = stripVariationSelectorsAndRetrimIfNeeded(cleaned)
  return foldNormalizedVisibleToken(trimmed)
}

private func foldNormalizedVisibleToken(_ trimmed: String) -> String {
  guard !trimmed.isEmpty else {
    return ""
  }

  if let fastFolded = fastFoldCleanASCIIToken(trimmed) {
    return fastFolded
  }

  let primaryTokens = extractFoldedPrimaryTokens(fromNormalizedVisible: trimmed)
  if !primaryTokens.isEmpty {
    return primaryTokens.joined(separator: " ")
  }

  let fallbackParts = trimmed.lowercased().split { ch in
    return ch.isWhitespace
  }
  return fallbackParts.joined(separator: " ")
}

private func extractDigitsOnly(from text: String) -> String {
  var digits = ""
  for scalar in text.unicodeScalars {
    if scalar.value >= 48 && scalar.value <= 57 {
      digits.unicodeScalars.append(scalar)
    } else if scalar.properties.numericType == .decimal,
      let num = scalar.properties.numericValue
    {
      let intDigit = Int(num.rounded())
      if intDigit >= 0 && intDigit <= 9, let asciiDigit = UnicodeScalar(48 + intDigit) {
        digits.unicodeScalars.append(asciiDigit)
      }
    }
  }

  return digits
}
