import Contacts
import Foundation
import PhoneNumberKit

// MARK: - Duplicate Models

enum DuplicateConfidence: Equatable, Sendable {
  case high
  case needsReview
}

struct MergedPreviewValue: Equatable, Identifiable, Sendable {
  let id: String
  let label: String
  let value: String
  let isNewlyCombined: Bool
}

struct DuplicateSourceCardSummary: Equatable, Identifiable, Sendable {
  let id: String
  let displayName: String
  let organizationSummary: String?
  let phoneSummaries: [String]
  let emailSummaries: [String]
  let addressSummaries: [String]
  let metadataBadges: [String]
  let isPrimarySurvivor: Bool
}

struct MergedContactPreview: Equatable, Sendable {
  let displayName: String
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
  var isChecked: Bool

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
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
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

    // 2. Build O(n) fingerprints and inverted-index hash buckets.
    let fingerprints = uniqueContacts.map { contact in
      makeFingerprint(
        for: contact,
        defaultRegionCode: normalizedDefault,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility
      )
    }

    var phoneBuckets: [String: [Int]] = [:]
    var emailBuckets: [String: [Int]] = [:]
    var fullNameBuckets: [String: [Int]] = [:]
    var orgOnlyBuckets: [String: [Int]] = [:]

    for (index, fp) in fingerprints.enumerated() {
      for phoneKey in fp.phoneBucketKeys {
        phoneBuckets[phoneKey, default: []].append(index)
      }

      for emailKey in fp.canonicalEmails {
        emailBuckets[emailKey, default: []].append(index)
      }

      if fp.foldedPersonFullName.count >= 2 {
        fullNameBuckets[fp.foldedPersonFullName, default: []].append(index)
      } else if fp.foldedPersonFullName.isEmpty && fp.foldedOrgName.count >= 2 {
        orgOnlyBuckets[fp.foldedOrgName, default: []].append(index)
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

    guard !candidatePairs.isEmpty else {
      return []
    }

    // 4. Evaluate candidate pairs and merge connected components via Union-Find.
    var unionFind = UnionFind(count: uniqueContacts.count)
    var matchedEdges: [MatchedEdge] = []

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
        unionFind.unite(pair.low, pair.high)
        matchedEdges.append(edge)
      }
    }

    guard !matchedEdges.isEmpty else {
      return []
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

    // 5. Build one DuplicateGroup per multi-card component.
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
      let group = ContactMerger.makeDuplicateGroup(
        from: memberContacts,
        reason: primaryReason,
        confidence: confidence,
        defaultRegionCode: normalizedDefault,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility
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

  fileprivate struct ContactFingerprint {
    let givenFolded: String
    let middleFolded: String
    let familyFolded: String
    let foldedPersonFullName: String
    let foldedOrgName: String
    let canonicalPhones: Set<String>
    let phoneBucketKeys: Set<String>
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
  }

  private enum NameCompatibility {
    case bothEmpty
    case oneEmpty
    case exact
    case compatibleSubsetOrInitial
    case distinctNames
  }

  fileprivate static func makeFingerprint(
    for contact: CNContact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> ContactFingerprint {
    let given = foldToken(safeString(contact, key: CNContactGivenNameKey) { $0.givenName })
    let middle = foldToken(safeString(contact, key: CNContactMiddleNameKey) { $0.middleName })
    let family = foldToken(safeString(contact, key: CNContactFamilyNameKey) { $0.familyName })
    let org = foldToken(
      safeString(contact, key: CNContactOrganizationNameKey) { $0.organizationName }
    )

    let personTokens = [given, family].filter { !$0.isEmpty }
    let foldedPersonFullName = personTokens.joined(separator: " ")

    var canonicalPhones: Set<String> = []
    var phoneBucketKeys: Set<String> = []

    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for entry in contact.phoneNumbers {
        let keys = canonicalPhoneKeys(
          rawPhone: entry.value.stringValue,
          on: contact,
          labeledPhone: entry,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile,
          phoneNumberUtility: phoneNumberUtility
        )
        if let primaryKey = keys.primary {
          canonicalPhones.insert(primaryKey)
        }

        phoneBucketKeys.formUnion(keys.bucketKeys)
      }
    }

    var canonicalEmails: Set<String> = []
    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        let cleaned = String(entry.value)
          .trimmingCharacters(in: .whitespacesAndNewlines)
          .lowercased()
        if !cleaned.isEmpty {
          canonicalEmails.insert(cleaned)
        }
      }
    }

    return ContactFingerprint(
      givenFolded: given,
      middleFolded: middle,
      familyFolded: family,
      foldedPersonFullName: foldedPersonFullName,
      foldedOrgName: org,
      canonicalPhones: canonicalPhones,
      phoneBucketKeys: phoneBucketKeys,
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
    phoneNumberUtility: PhoneNumberUtility
  ) -> (primary: String?, bucketKeys: Set<String>) {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(rawPhone)
    guard !sanitized.isEmpty else {
      return (nil, [])
    }

    var buckets: Set<String> = []

    if sanitized.hasPrefix("+"),
      let parsed = try? phoneNumberUtility.parse(sanitized, ignoreType: true),
      parsed != PhoneNumber.notPhoneNumber()
    {
      let e164 = phoneNumberUtility.format(parsed, toType: .e164)
      buckets.insert("e164:\(e164)")
      let national = parsed.adjustedNationalNumber()
      if national.count >= 8 {
        buckets.insert("nat:\(national)")
      }

      return (e164, buckets)
    }

    let tempContact = Contact(
      deviceContact: deviceContact,
      devicePhoneNumber: labeledPhone,
      phoneNumberUtility: phoneNumberUtility
    )
    if let resolution = CountryCodeResolver.resolve(
      for: tempContact,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      profile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    ) {
      let e164 = resolution.selectedCandidate.e164
      buckets.insert("e164:\(e164)")
      let national = resolution.selectedCandidate.parsedPhoneNumber.adjustedNationalNumber()
      if national.count >= 8 {
        buckets.insert("nat:\(national)")
      }

      if resolution.confidence == .high {
        return (e164, buckets)
      }

      return ("nat:\(national)", buckets)
    }

    let asciiDigits = extractDigitsOnly(from: sanitized)
    guard asciiDigits.count >= 7 else {
      return (nil, [])
    }

    let fallbackKey = "raw:\(asciiDigits)"
    buckets.insert(fallbackKey)
    if asciiDigits.count >= 8 {
      buckets.insert("nat:\(asciiDigits)")
    }

    return (fallbackKey, buckets)
  }

  private static func evaluatePair(
    lowIndex: Int,
    highIndex: Int,
    fpA: ContactFingerprint,
    fpB: ContactFingerprint
  ) -> MatchedEdge? {
    let sharesPhone = !fpA.phoneBucketKeys.isDisjoint(with: fpB.phoneBucketKeys)
    let sharesEmail = !fpA.canonicalEmails.isDisjoint(with: fpB.canonicalEmails)
    let nameCompat = compareNames(fpA, fpB)

    // 1. Exact duplicate card (same non-empty name and identical phone & email sets).
    if nameCompat == .exact
      && fpA.canonicalPhones == fpB.canonicalPhones
      && fpA.canonicalEmails == fpB.canonicalEmails
    {
      return MatchedEdge(
        lowIndex: lowIndex,
        highIndex: highIndex,
        confidence: .high,
        priority: 100,
        reason: "Exact duplicate card"
      )
    }

    // 2. Shared phone number.
    if sharesPhone {
      switch nameCompat {
      case .exact, .compatibleSubsetOrInitial, .oneEmpty, .bothEmpty:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .high,
          priority: 90,
          reason: "Same phone number"
        )
      case .distinctNames:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 40,
          reason: "Shared phone, different names"
        )
      }
    }

    // 3. Shared email address.
    if sharesEmail {
      switch nameCompat {
      case .exact, .compatibleSubsetOrInitial, .oneEmpty, .bothEmpty:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .high,
          priority: 85,
          reason: "Same email address"
        )
      case .distinctNames:
        return MatchedEdge(
          lowIndex: lowIndex,
          highIndex: highIndex,
          confidence: .needsReview,
          priority: 35,
          reason: "Shared email, different names"
        )
      }
    }

    // 4. Exact same full name (or org-only name) with no shared phone or email -> Needs Review!
    if nameCompat == .exact {
      return MatchedEdge(
        lowIndex: lowIndex,
        highIndex: highIndex,
        confidence: .needsReview,
        priority: 50,
        reason: "Same name — verify same person"
      )
    }

    return nil
  }

  private static func compareNames(
    _ a: ContactFingerprint,
    _ b: ContactFingerprint
  ) -> NameCompatibility {
    let aHasPerson = !a.foldedPersonFullName.isEmpty
    let bHasPerson = !b.foldedPersonFullName.isEmpty

    if !aHasPerson && !bHasPerson {
      if a.foldedOrgName.isEmpty && b.foldedOrgName.isEmpty {
        return .bothEmpty
      }

      if a.foldedOrgName.isEmpty || b.foldedOrgName.isEmpty {
        return .oneEmpty
      }

      if a.foldedOrgName == b.foldedOrgName {
        return .exact
      } else {
        return .distinctNames
      }
    }

    if !aHasPerson || !bHasPerson {
      return .oneEmpty
    }

    if a.foldedPersonFullName == b.foldedPersonFullName {
      if a.middleFolded.isEmpty || b.middleFolded.isEmpty || a.middleFolded == b.middleFolded {
        return .exact
      }

      if a.middleFolded.hasPrefix(b.middleFolded) || b.middleFolded.hasPrefix(a.middleFolded) {
        return .compatibleSubsetOrInitial
      }

      return .distinctNames
    }

    // Same non-empty family name where one given name is empty or a 1-character initial of the other
    if !a.familyFolded.isEmpty && a.familyFolded == b.familyFolded {
      if a.givenFolded.isEmpty || b.givenFolded.isEmpty {
        return .compatibleSubsetOrInitial
      }

      if (a.givenFolded.count == 1 && b.givenFolded.hasPrefix(a.givenFolded))
        || (b.givenFolded.count == 1 && a.givenFolded.hasPrefix(b.givenFolded))
      {
        return .compatibleSubsetOrInitial
      }

      return .distinctNames
    }

    // Single-name contact ("Maya") matching full-name contact ("Maya Patel")
    if a.familyFolded.isEmpty && !b.familyFolded.isEmpty && !a.givenFolded.isEmpty
      && a.givenFolded == b.givenFolded
    {
      return .compatibleSubsetOrInitial
    }

    if b.familyFolded.isEmpty && !a.familyFolded.isEmpty && !b.givenFolded.isEmpty
      && b.givenFolded == a.givenFolded
    {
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
        if compat == .distinctNames {
          hasConflictingNames = true
          break
        }
      }

      if hasConflictingNames {
        break
      }
    }

    // Check whether high-confidence edges alone span the entire component.
    var localIndexMap: [Int: Int] = [:]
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

    if !hasConflictingNames && highEdgesSpanAll {
      let bestHigh = edges
        .filter { $0.confidence == .high }
        .max { $0.priority < $1.priority }
      return (.high, bestHigh?.reason ?? "Same phone number")
    }

    let bestReview = edges
      .filter { $0.confidence == .needsReview }
      .max { $0.priority < $1.priority }
    return (.needsReview, bestReview?.reason ?? "Same name — verify same person")
  }
}

// MARK: - Non-Destructive Contact Merger

enum ContactMerger {
  static func makeDuplicateGroup(
    from contacts: [CNContact],
    reason: String,
    confidence: DuplicateConfidence,
    defaultRegionCode: String = PhoneNumberUtility.defaultRegionCode(),
    pinnedRegionCodes: [String] = [],
    countryProfile: AddressBookCountryProfile = .empty,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> DuplicateGroup {
    let ranked = rankContactsForSurvivorship(contacts)
    let survivor = ranked[0]
    let absorbed = Array(ranked.dropFirst())

    let (mergedMutable, photoDonorID, preview) = synthesizeMergedContact(
      survivor: survivor,
      absorbed: absorbed,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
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
      isChecked: initiallyChecked
    )
  }

  static func rankContactsForSurvivorship(_ contacts: [CNContact]) -> [CNContact] {
    return contacts.sorted { lhs, rhs in
      let scoreL = richnessScore(for: lhs)
      let scoreR = richnessScore(for: rhs)
      if scoreL != scoreR {
        return scoreL > scoreR
      }

      return lhs.identifier < rhs.identifier
    }
  }

  private static func richnessScore(for contact: CNContact) -> Int {
    var score = 0
    if hasPhotoAvailable(contact) {
      score += 20
    }

    let given = safeString(contact, key: CNContactGivenNameKey) { $0.givenName }
    let family = safeString(contact, key: CNContactFamilyNameKey) { $0.familyName }
    if !given.isEmpty && !family.isEmpty {
      score += 15
    } else if !given.isEmpty || !family.isEmpty {
      score += 7
    }

    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      score += contact.phoneNumbers.count * 6
    }

    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      score += contact.emailAddresses.count * 5
    }

    if contact.isKeyAvailable(CNContactPostalAddressesKey) {
      score += contact.postalAddresses.count * 5
    }

    if !safeString(contact, key: CNContactOrganizationNameKey, extractor: { $0.organizationName })
      .isEmpty
    {
      score += 4
    }

    if !safeString(contact, key: CNContactJobTitleKey, extractor: { $0.jobTitle }).isEmpty {
      score += 3
    }

    if contact.isKeyAvailable(CNContactBirthdayKey) && contact.birthday != nil {
      score += 4
    }

    return score
  }

  private static func synthesizeMergedContact(
    survivor: CNContact,
    absorbed: [CNContact],
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> (mutable: CNMutableContact, photoDonorID: String?, preview: MergedContactPreview) {
    let merged = (survivor.mutableCopy() as? CNMutableContact) ?? CNMutableContact()
    var newlyAddedFieldCount = 0

    // 1. Fill missing scalar string fields on survivor from absorbed contacts in rank order.
    func fillScalarIfEmpty(
      key: String,
      getter: (CNContact) -> String,
      mutableGetter: (CNMutableContact) -> String,
      setter: (CNMutableContact, String) -> Void
    ) {
      guard survivor.isKeyAvailable(key) else {
        return
      }

      if !mutableGetter(merged).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return
      }

      for donor in absorbed where donor.isKeyAvailable(key) {
        let candidate = getter(donor).trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty {
          setter(merged, candidate)
          newlyAddedFieldCount += 1
          return
        }
      }
    }

    fillScalarIfEmpty(
      key: CNContactNamePrefixKey,
      getter: { $0.namePrefix },
      mutableGetter: { $0.namePrefix },
      setter: { $0.namePrefix = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactGivenNameKey,
      getter: { $0.givenName },
      mutableGetter: { $0.givenName },
      setter: { $0.givenName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactMiddleNameKey,
      getter: { $0.middleName },
      mutableGetter: { $0.middleName },
      setter: { $0.middleName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactFamilyNameKey,
      getter: { $0.familyName },
      mutableGetter: { $0.familyName },
      setter: { $0.familyName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactPreviousFamilyNameKey,
      getter: { $0.previousFamilyName },
      mutableGetter: { $0.previousFamilyName },
      setter: { $0.previousFamilyName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactNameSuffixKey,
      getter: { $0.nameSuffix },
      mutableGetter: { $0.nameSuffix },
      setter: { $0.nameSuffix = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactNicknameKey,
      getter: { $0.nickname },
      mutableGetter: { $0.nickname },
      setter: { $0.nickname = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactPhoneticGivenNameKey,
      getter: { $0.phoneticGivenName },
      mutableGetter: { $0.phoneticGivenName },
      setter: { $0.phoneticGivenName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactPhoneticMiddleNameKey,
      getter: { $0.phoneticMiddleName },
      mutableGetter: { $0.phoneticMiddleName },
      setter: { $0.phoneticMiddleName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactPhoneticFamilyNameKey,
      getter: { $0.phoneticFamilyName },
      mutableGetter: { $0.phoneticFamilyName },
      setter: { $0.phoneticFamilyName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactPhoneticOrganizationNameKey,
      getter: { $0.phoneticOrganizationName },
      mutableGetter: { $0.phoneticOrganizationName },
      setter: { $0.phoneticOrganizationName = $1 }
    )
    fillScalarIfEmpty(
      key: CNContactOrganizationNameKey,
      getter: { $0.organizationName },
      mutableGetter: { $0.organizationName },
      setter: { $0.organizationName = $1 }
    )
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

    // 2. Birthdays
    if survivor.isKeyAvailable(CNContactBirthdayKey) && merged.birthday == nil {
      for donor in absorbed where donor.isKeyAvailable(CNContactBirthdayKey) {
        if let bday = donor.birthday {
          merged.birthday = bday
          newlyAddedFieldCount += 1
          break
        }
      }
    }

    if survivor.isKeyAvailable(CNContactNonGregorianBirthdayKey)
      && merged.nonGregorianBirthday == nil
    {
      for donor in absorbed where donor.isKeyAvailable(CNContactNonGregorianBirthdayKey) {
        if let altBday = donor.nonGregorianBirthday {
          merged.nonGregorianBirthday = altBday
          newlyAddedFieldCount += 1
          break
        }
      }
    }

    // 3. Photo preservation (in-memory imageData if already available, plus donor ID for lazy store fetch)
    var photoDonorID: String?
    var resultingHasPhoto = hasPhotoAvailable(survivor)
    if !resultingHasPhoto {
      for donor in absorbed where hasPhotoAvailable(donor) {
        photoDonorID = donor.identifier
        resultingHasPhoto = true
        newlyAddedFieldCount += 1
        if donor.isKeyAvailable(CNContactImageDataKey), let data = donor.imageData {
          merged.imageData = data
        }

        break
      }
    }

    // 4. Phone Numbers (deduplicated by canonical phone identity, upgrading to explicit '+' when available)
    var mergedPhones: [CNLabeledValue<CNPhoneNumber>] = []
    var phoneIndexByKey: [String: Int] = [:]
    var newlyAddedPhoneIndices: Set<Int> = []

    func ingestPhones(from card: CNContact, isSurvivor: Bool) {
      guard card.isKeyAvailable(CNContactPhoneNumbersKey) else {
        return
      }

      for entry in card.phoneNumbers {
        let rawVal = entry.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawVal.isEmpty else {
          continue
        }

        let canonical =
          DuplicateDetector.canonicalPhoneKeys(
            rawPhone: rawVal,
            on: card,
            labeledPhone: entry,
            defaultRegionCode: defaultRegionCode,
            pinnedRegionCodes: pinnedRegionCodes,
            countryProfile: countryProfile,
            phoneNumberUtility: phoneNumberUtility
          ).primary ?? "raw:\(extractDigitsOnly(from: rawVal))"

        if let existingIdx = phoneIndexByKey[canonical] {
          let existing = mergedPhones[existingIdx]
          let existingStr = existing.value.stringValue
          let existingHasPlus = CountryCodeResolver.hasExplicitPlusPrefix(existingStr)
          let candidateHasPlus = CountryCodeResolver.hasExplicitPlusPrefix(rawVal)

          let chosenValue: CNPhoneNumber
          if !existingHasPlus && candidateHasPlus {
            chosenValue = CNPhoneNumber(stringValue: rawVal)
          } else {
            chosenValue = existing.value
          }

          let existingLabelEmpty = (existing.label ?? "").isEmpty
          let candidateLabelEmpty = (entry.label ?? "").isEmpty
          if existingLabelEmpty && !candidateLabelEmpty {
            mergedPhones[existingIdx] = CNLabeledValue(label: entry.label, value: chosenValue)
          } else if chosenValue.stringValue != existingStr {
            mergedPhones[existingIdx] = existing.settingValue(chosenValue)
          }
        } else {
          let newIndex = mergedPhones.count
          phoneIndexByKey[canonical] = newIndex
          mergedPhones.append(entry)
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

    if survivor.isKeyAvailable(CNContactPhoneNumbersKey) {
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
        let trimmed = String(entry.value).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          continue
        }

        let key = trimmed.lowercased()
        if let existingIdx = emailIndexByKey[key] {
          let existing = mergedEmails[existingIdx]
          if (existing.label ?? "").isEmpty && !(entry.label ?? "").isEmpty {
            mergedEmails[existingIdx] = CNLabeledValue(label: entry.label, value: existing.value)
          }
        } else {
          let newIdx = mergedEmails.count
          emailIndexByKey[key] = newIdx
          mergedEmails.append(entry)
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

    if survivor.isKeyAvailable(CNContactEmailAddressesKey) {
      merged.emailAddresses = mergedEmails
    }

    // 6. Postal Addresses (merge missing postalCode/state/country into matching street+city)
    var mergedAddresses: [CNLabeledValue<CNPostalAddress>] = []
    var newlyAddedAddressIndices: Set<Int> = []

    func ingestAddressesSafely() {
      guard survivor.isKeyAvailable(CNContactPostalAddressesKey) else {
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
          let streetKey = foldToken(addr.street)
          let cityKey = foldToken(addr.city)
          let zipKey = foldToken(addr.postalCode)
          if streetKey.isEmpty && cityKey.isEmpty && zipKey.isEmpty {
            continue
          }

          if let matchIdx = mergedAddresses.firstIndex(where: { existing in
            addressesRepresentSameLocation(existing.value, addr)
          }) {
            let mergedAddr = mergeAddressFields(
              primary: mergedAddresses[matchIdx].value,
              secondary: addr
            )
            let chosenLabel: String?
            if (mergedAddresses[matchIdx].label ?? "").isEmpty {
              chosenLabel = entry.label
            } else {
              chosenLabel = mergedAddresses[matchIdx].label
            }

            mergedAddresses[matchIdx] = CNLabeledValue(label: chosenLabel, value: mergedAddr)
          } else {
            let newIdx = mergedAddresses.count
            mergedAddresses.append(entry)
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

    if survivor.isKeyAvailable(CNContactUrlAddressesKey) {
      var urls: [CNLabeledValue<NSString>] = []
      var seenURLs: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactUrlAddressesKey) {
        for entry in card.urlAddresses {
          let cleaned = String(entry.value).trimmingCharacters(in: .whitespacesAndNewlines)
          let key = cleaned.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
          if !key.isEmpty && !seenURLs.contains(key) {
            seenURLs.insert(key)
            urls.append(entry)
            if idx > 0 {
              extraFieldsCount += 1
              newlyAddedFieldCount += 1
            }
          }
        }
      }

      merged.urlAddresses = urls
    }

    if survivor.isKeyAvailable(CNContactSocialProfilesKey) {
      var socials: [CNLabeledValue<CNSocialProfile>] = []
      var seenSocials: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactSocialProfilesKey) {
        for entry in card.socialProfiles {
          let key =
            "\(entry.value.service.lowercased())|\(entry.value.username.lowercased())|\(entry.value.urlString.lowercased())"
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

    if survivor.isKeyAvailable(CNContactInstantMessageAddressesKey) {
      var ims: [CNLabeledValue<CNInstantMessageAddress>] = []
      var seenIMs: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactInstantMessageAddressesKey) {
        for entry in card.instantMessageAddresses {
          let key = "\(entry.value.service.lowercased())|\(entry.value.username.lowercased())"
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

    if survivor.isKeyAvailable(CNContactRelationsKey) {
      var relations: [CNLabeledValue<CNContactRelation>] = []
      var seenRelations: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactRelationsKey) {
        for entry in card.contactRelations {
          let key = "\((entry.label ?? "").lowercased())|\(foldToken(entry.value.name))"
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

    if survivor.isKeyAvailable(CNContactDatesKey) {
      var dates: [CNLabeledValue<NSDateComponents>] = []
      var seenDates: Set<String> = []
      for (idx, card) in ([survivor] + absorbed).enumerated()
      where card.isKeyAvailable(CNContactDatesKey) {
        for entry in card.dates {
          let d = entry.value
          let key = "\((entry.label ?? "").lowercased())|\(d.year)|\(d.month)|\(d.day)"
          if !seenDates.contains(key) {
            seenDates.insert(key)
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

    // 8. Build UI-ready MergedContactPreview off the main thread!
    let immutableSnapshot = (merged.copy() as? CNContact) ?? survivor
    let displayName = displayTitle(for: immutableSnapshot)
    let initials = Contact.makeInitials(from: displayName)
    let avatarColorIndex = Contact.makeAvatarColorIndex(for: displayName)

    let phonePreviews = mergedPhones.enumerated().map { idx, item in
      MergedPreviewValue(
        id: "phone-\(idx)",
        label: localizedLabelString(item.label),
        value: item.value.stringValue,
        isNewlyCombined: newlyAddedPhoneIndices.contains(idx)
      )
    }

    let emailPreviews = mergedEmails.enumerated().map { idx, item in
      MergedPreviewValue(
        id: "email-\(idx)",
        label: localizedLabelString(item.label),
        value: String(item.value),
        isNewlyCombined: newlyAddedEmailIndices.contains(idx)
      )
    }

    let addressPreviews = mergedAddresses.enumerated().map { idx, item in
      MergedPreviewValue(
        id: "addr-\(idx)",
        label: localizedLabelString(item.label),
        value: formatPostalAddressOneLine(item.value),
        isNewlyCombined: newlyAddedAddressIndices.contains(idx)
      )
    }

    let preview = MergedContactPreview(
      displayName: displayName,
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
        phoneCount: phonePreviews.count,
        emailCount: emailPreviews.count,
        addressCount: addressPreviews.count,
        newlyAddedFieldCount: newlyAddedFieldCount
      )
    )

    return (merged, photoDonorID, preview)
  }

  // MARK: - Formatting & Summary Helpers

  private static func makeSourceSummary(
    for contact: CNContact,
    isPrimarySurvivor: Bool
  ) -> DuplicateSourceCardSummary {
    var phones: [String] = []
    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for entry in contact.phoneNumbers {
        let lbl = localizedLabelString(entry.label)
        if lbl.isEmpty {
          phones.append(entry.value.stringValue)
        } else {
          phones.append("\(entry.value.stringValue) (\(lbl))")
        }
      }
    }

    var emails: [String] = []
    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        emails.append(String(entry.value))
      }
    }

    var addresses: [String] = []
    if contact.isKeyAvailable(CNContactPostalAddressesKey) {
      for entry in contact.postalAddresses {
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

    if contact.isKeyAvailable(CNContactBirthdayKey) && contact.birthday != nil {
      badges.append("Birthday")
    }

    if contact.isKeyAvailable(CNContactUrlAddressesKey) && !contact.urlAddresses.isEmpty {
      badges.append("\(contact.urlAddresses.count) URL")
    }

    return DuplicateSourceCardSummary(
      id: contact.identifier,
      displayName: displayTitle(for: contact),
      organizationSummary: formatOrganizationSummary(for: contact),
      phoneSummaries: phones,
      emailSummaries: emails,
      addressSummaries: addresses,
      metadataBadges: badges,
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

  private static func addressesRepresentSameLocation(
    _ a: CNPostalAddress,
    _ b: CNPostalAddress
  ) -> Bool {
    let streetA = foldToken(a.street)
    let streetB = foldToken(b.street)
    let cityA = foldToken(a.city)
    let cityB = foldToken(b.city)
    let zipA = foldToken(a.postalCode)
    let zipB = foldToken(b.postalCode)

    if !streetA.isEmpty && streetA == streetB {
      if cityA.isEmpty || cityB.isEmpty || cityA == cityB || (!zipA.isEmpty && zipA == zipB) {
        return true
      }
    }

    if streetA.isEmpty && streetB.isEmpty && !cityA.isEmpty && cityA == cityB && zipA == zipB {
      return true
    }

    return false
  }

  private static func mergeAddressFields(
    primary: CNPostalAddress,
    secondary: CNPostalAddress
  ) -> CNPostalAddress {
    let mutable = (primary.mutableCopy() as? CNMutablePostalAddress) ?? CNMutablePostalAddress()
    if mutable.street.isEmpty && !secondary.street.isEmpty {
      mutable.street = secondary.street
    }

    if mutable.subLocality.isEmpty && !secondary.subLocality.isEmpty {
      mutable.subLocality = secondary.subLocality
    }

    if mutable.city.isEmpty && !secondary.city.isEmpty {
      mutable.city = secondary.city
    }

    if mutable.subAdministrativeArea.isEmpty && !secondary.subAdministrativeArea.isEmpty {
      mutable.subAdministrativeArea = secondary.subAdministrativeArea
    }

    if mutable.state.isEmpty && !secondary.state.isEmpty {
      mutable.state = secondary.state
    }

    if mutable.postalCode.isEmpty && !secondary.postalCode.isEmpty {
      mutable.postalCode = secondary.postalCode
    }

    if mutable.country.isEmpty && !secondary.country.isEmpty {
      mutable.country = secondary.country
    }

    if mutable.isoCountryCode.isEmpty && !secondary.isoCountryCode.isEmpty {
      mutable.isoCountryCode = secondary.isoCountryCode
    }

    return (mutable.copy() as? CNPostalAddress) ?? primary
  }

  private static func displayTitle(for contact: CNContact) -> String {
    if let formatted = CNContactFormatter.string(from: contact, style: .fullName) {
      let trimmed = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed
      }
    }

    let org = safeString(contact, key: CNContactOrganizationNameKey) { $0.organizationName }
    if !org.isEmpty {
      return org
    }

    if contact.isKeyAvailable(CNContactEmailAddressesKey),
      let firstEmail = contact.emailAddresses.first
    {
      let email = String(firstEmail.value).trimmingCharacters(in: .whitespacesAndNewlines)
      if !email.isEmpty {
        return email
      }
    }

    if contact.isKeyAvailable(CNContactPhoneNumbersKey),
      let firstPhone = contact.phoneNumbers.first
    {
      let phone = firstPhone.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      if !phone.isEmpty {
        return phone
      }
    }

    return "Unknown name"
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

  private static func formatBirthdaySummary(for contact: CNContact) -> String? {
    guard contact.isKeyAvailable(CNContactBirthdayKey), let bday = contact.birthday else {
      return nil
    }

    guard let month = bday.month, let day = bday.day else {
      return nil
    }

    var comps = DateComponents()
    comps.month = month
    comps.day = day
    comps.year = bday.year ?? 2000
    let calendar = Calendar(identifier: .gregorian)
    guard let date = calendar.date(from: comps) else {
      return nil
    }

    let formatter = DateFormatter()
    if bday.year != nil {
      formatter.setLocalizedDateFormatFromTemplate("yMMMd")
    } else {
      formatter.setLocalizedDateFormatFromTemplate("MMMd")
    }

    return formatter.string(from: date)
  }

  private static func formatPostalAddressOneLine(_ address: CNPostalAddress) -> String {
    let parts = [
      address.street.replacingOccurrences(of: "\n", with: ", "),
      address.city,
      address.state,
      address.postalCode,
      address.country,
    ]
    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    .filter { !$0.isEmpty }
    return parts.joined(separator: ", ")
  }

  private static func localizedLabelString(_ rawLabel: String?) -> String {
    guard let rawLabel, !rawLabel.isEmpty else {
      return ""
    }

    return CNLabeledValue<NSString>.localizedString(forLabel: rawLabel)
  }

  private static func hasPhotoAvailable(_ contact: CNContact) -> Bool {
    if contact.isKeyAvailable(CNContactImageDataAvailableKey) && contact.imageDataAvailable {
      return true
    }

    if contact.isKeyAvailable(CNContactImageDataKey) && contact.imageData != nil {
      return true
    }

    if contact.isKeyAvailable(CNContactThumbnailImageDataKey) && contact.thumbnailImageData != nil {
      return true
    }

    return false
  }
}

// MARK: - Shared Internal Utilities

private struct UnionFind {
  private var parent: [Int]
  private var rank: [Int]

  init(count: Int) {
    self.parent = Array(0..<count)
    self.rank = Array(repeating: 0, count: count)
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

    if rank[rootA] < rank[rootB] {
      parent[rootA] = rootB
    } else if rank[rootA] > rank[rootB] {
      parent[rootB] = rootA
    } else {
      parent[rootB] = rootA
      rank[rootA] += 1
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

  return extractor(contact).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func foldToken(_ raw: String) -> String {
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else {
    return ""
  }

  let folded = trimmed.folding(
    options: [.diacriticInsensitive, .caseInsensitive],
    locale: Locale(identifier: "en_US_POSIX")
  )
  let parts = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
  return parts.joined(separator: " ")
}

private func extractDigitsOnly(from text: String) -> String {
  var digits = ""
  for scalar in text.unicodeScalars {
    if scalar.value >= 48 && scalar.value <= 57 {
      digits.unicodeScalars.append(scalar)
    }
  }

  return digits
}
