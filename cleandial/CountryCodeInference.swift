import Contacts
import Foundation
import PhoneNumberKit

// MARK: - Address Book Country Profile

/// Personalized on-device country frequency and contact-context profile built from the user's
/// address book (`+CC` phone numbers, postal addresses, prefixes, organizations, and surnames).
struct AddressBookCountryProfile: Sendable {
  static let empty = AddressBookCountryProfile(
    regionCounts: [:],
    siblingRegionsByContactID: [:],
    postalRegionsByContactID: [:],
    prefix3CountsByRegion: [:],
    prefix4CountsByRegion: [:],
    organizationRegions: [:],
    familyNameRegions: [:]
  )

  let regionCounts: [String: Int]
  let siblingRegionsByContactID: [String: Set<String>]
  let postalRegionsByContactID: [String: Set<String>]
  let prefix3CountsByRegion: [String: [String: Int]]
  let prefix4CountsByRegion: [String: [String: Int]]
  let organizationRegions: [String: [String: Int]]
  let familyNameRegions: [String: [String: Int]]
  let detectedRegionsSorted: [(regionCode: String, count: Int)]

  init(
    regionCounts: [String: Int],
    siblingRegionsByContactID: [String: Set<String>],
    postalRegionsByContactID: [String: Set<String>],
    prefix3CountsByRegion: [String: [String: Int]],
    prefix4CountsByRegion: [String: [String: Int]],
    organizationRegions: [String: [String: Int]],
    familyNameRegions: [String: [String: Int]]
  ) {
    self.regionCounts = regionCounts
    self.siblingRegionsByContactID = siblingRegionsByContactID
    self.postalRegionsByContactID = postalRegionsByContactID
    self.prefix3CountsByRegion = prefix3CountsByRegion
    self.prefix4CountsByRegion = prefix4CountsByRegion
    self.organizationRegions = organizationRegions
    self.familyNameRegions = familyNameRegions
    self.detectedRegionsSorted = regionCounts
      .map { (regionCode: $0.key, count: $0.value) }
      .sorted { lhs, rhs in
        if lhs.count != rhs.count {
          return lhs.count > rhs.count
        }

        return lhs.regionCode < rhs.regionCode
      }
  }

  static func build(
    from contacts: [Contact],
    additionalDeviceContacts: [CNContact] = [],
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> AddressBookCountryProfile {
    var regionCounts: [String: Int] = [:]
    var siblingRegionsByContactID: [String: Set<String>] = [:]
    var postalRegionsByContactID: [String: Set<String>] = [:]
    var prefix3CountsByRegion: [String: [String: Int]] = [:]
    var prefix4CountsByRegion: [String: [String: Int]] = [:]
    var organizationRegions: [String: [String: Int]] = [:]
    var familyNameRegions: [String: [String: Int]] = [:]
    struct CachedCardKeys {
      let orgKey: String?
      let familyKey: String?
    }

    var processedPostalContactIDs: Set<String> = []
    var cardKeysByContactID: [String: CachedCardKeys] = [:]

    func recordPostalRegions(for deviceContact: CNContact) {
      let contactID = deviceContact.identifier
      guard !processedPostalContactIDs.contains(contactID) else {
        return
      }

      processedPostalContactIDs.insert(contactID)
      let postalRegions = extractPostalRegions(from: deviceContact)
      if !postalRegions.isEmpty {
        postalRegionsByContactID[contactID] = postalRegions
        for region in postalRegions {
          regionCounts[region, default: 0] += 1
        }
      }
    }

    for contact in contacts {
      let deviceContact = contact.deviceContact
      let contactID = deviceContact.identifier
      recordPostalRegions(for: deviceContact)

      guard contact.hasExplicitCountryCode && contact.hasValidPhoneNumber else {
        continue
      }

      guard
        let region = resolveRegion(
          for: contact.parsedPhoneNumber,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        continue
      }

      regionCounts[region, default: 0] += 1
      siblingRegionsByContactID[contactID, default: []].insert(region)

      let nationalDigits = contact.parsedPhoneNumber.adjustedNationalNumber()
      if nationalDigits.count >= 3 {
        let p3 = String(nationalDigits.prefix(3))
        prefix3CountsByRegion[region, default: [:]][p3, default: 0] += 1
      }

      if nationalDigits.count >= 4 {
        let p4 = String(nationalDigits.prefix(4))
        prefix4CountsByRegion[region, default: [:]][p4, default: 0] += 1
      }

      let cardKeys: CachedCardKeys
      if let cachedKeys = cardKeysByContactID[contactID] {
        cardKeys = cachedKeys
      } else {
        let computed = CachedCardKeys(
          orgKey: normalizedOrganizationKey(from: deviceContact),
          familyKey: normalizedFamilyNameKey(from: deviceContact)
        )
        cardKeysByContactID[contactID] = computed
        cardKeys = computed
      }

      if let orgKey = cardKeys.orgKey {
        organizationRegions[orgKey, default: [:]][region, default: 0] += 1
      }

      if let familyKey = cardKeys.familyKey {
        familyNameRegions[familyKey, default: [:]][region, default: 0] += 1
      }
    }

    for deviceContact in additionalDeviceContacts {
      recordPostalRegions(for: deviceContact)
    }

    return AddressBookCountryProfile(
      regionCounts: regionCounts,
      siblingRegionsByContactID: siblingRegionsByContactID,
      postalRegionsByContactID: postalRegionsByContactID,
      prefix3CountsByRegion: prefix3CountsByRegion,
      prefix4CountsByRegion: prefix4CountsByRegion,
      organizationRegions: organizationRegions,
      familyNameRegions: familyNameRegions
    )
  }

  func candidateRegionPool(
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    contactHintRegions: Set<String>
  ) -> [String] {
    var ordered: [String] = []
    var seen: Set<String> = []

    func appendIfValid(_ raw: String) {
      let code = raw.uppercased()
      guard CountryCatalog.option(for: code) != nil else {
        return
      }

      if !seen.contains(code) {
        seen.insert(code)
        ordered.append(code)
      }
    }

    appendIfValid(defaultRegionCode)

    for code in pinnedRegionCodes {
      appendIfValid(code)
    }

    for code in contactHintRegions.sorted() {
      appendIfValid(code)
    }

    for entry in detectedRegionsSorted {
      appendIfValid(entry.regionCode)
    }

    return ordered
  }

  // MARK: - Contact Metadata Extractors

  static func extractPostalRegions(from deviceContact: CNContact) -> Set<String> {
    guard deviceContact.isKeyAvailable(CNContactPostalAddressesKey) else {
      return []
    }

    var regions: Set<String> = []
    for labeledAddress in deviceContact.postalAddresses {
      let address = labeledAddress.value
      if let resolvedISO = CountryCatalog.resolveRegionCode(
        fromCountryName: address.isoCountryCode
      ) {
        regions.insert(resolvedISO)
        continue
      }

      if let resolved = CountryCatalog.resolveRegionCode(fromCountryName: address.country) {
        regions.insert(resolved)
      }
    }

    return regions
  }

  static func extractEmailRegions(from deviceContact: CNContact) -> Set<String> {
    return Set(extractEmailTLDByRegion(from: deviceContact).keys)
  }

  // Generic / repurposed ccTLDs that do not reliably indicate geographic residence.
  private static let genericEmailCCs: Set<String> = [
    "AI", "CC", "CO", "FM", "GG", "IO", "LA", "LY", "ME", "MS",
    "NU", "PW", "SC", "SH", "SO", "TK", "TO", "TV", "VC", "WS",
  ]

  /// Maps each inferred ISO 3166-1 alpha-2 region from non-generic email ccTLDs on `deviceContact`
  /// to the actual lowercase TLD suffix matched (preserving `.uk` for `GB` instead of `.gb`).
  static func extractEmailTLDByRegion(from deviceContact: CNContact) -> [String: String] {
    guard deviceContact.isKeyAvailable(CNContactEmailAddressesKey) else {
      return [:]
    }

    var tldByRegion: [String: String] = [:]
    for labeledEmail in deviceContact.emailAddresses {
      let email = CountryCodeResolver.cleanEmailOrURLString(String(labeledEmail.value))
      guard let atIndex = email.lastIndex(of: "@") else {
        continue
      }

      let domain = email[email.index(after: atIndex)...]
      guard let dotIndex = domain.lastIndex(of: ".") else {
        continue
      }

      let tld = String(domain[domain.index(after: dotIndex)...]).uppercased()
      if tld == "UK" {
        tldByRegion["GB"] = "uk"
      } else if tld.count == 2
        && !Self.genericEmailCCs.contains(tld)
        && CountryCatalog.option(for: tld) != nil
      {
        if tldByRegion[tld] == nil {
          tldByRegion[tld] = tld.lowercased()
        }
      }
    }

    return tldByRegion
  }

  static func extractScriptRegions(from fullName: String, deviceContact: CNContact) -> Set<String> {
    var hasHangul = false
    var hasKana = false
    var hasHan = false
    var hasDevanagari = false
    var hasBengali = false
    var hasTamil = false
    var hasIndiaSpecificIndic = false
    var hasThai = false
    var hasGreek = false
    var hasHebrew = false
    var hasRomanianSpecific = false

    func scanScalars(_ text: String) {
      for scalar in text.unicodeScalars {
        let v = scalar.value
        if (v >= 0xAC00 && v <= 0xD7AF) || (v >= 0x1100 && v <= 0x11FF)
          || (v >= 0x3130 && v <= 0x318F)
        {
          hasHangul = true
        } else if (v >= 0x3040 && v <= 0x30FF) || (v >= 0xFF66 && v <= 0xFF9F) {
          hasKana = true
        } else if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) {
          hasHan = true
        } else if v >= 0x0900 && v <= 0x097F {
          hasDevanagari = true
        } else if v >= 0x0980 && v <= 0x09FF {
          hasBengali = true
        } else if v >= 0x0B80 && v <= 0x0BFF {
          hasTamil = true
        } else if (v >= 0x0A00 && v <= 0x0B7F) || (v >= 0x0C00 && v <= 0x0D7F) {
          // Gurmukhi, Gujarati, Oriya, Telugu, Kannada, and Malayalam.
          hasIndiaSpecificIndic = true
        } else if v >= 0x0E00 && v <= 0x0E7F {
          hasThai = true
        } else if v >= 0x0370 && v <= 0x03FF {
          hasGreek = true
        } else if v >= 0x0590 && v <= 0x05FF {
          hasHebrew = true
        } else if v == 0x0218 || v == 0x0219 || v == 0x021A || v == 0x021B
          || v == 0x0162 || v == 0x0163
        {
          // Exclude U+015E/U+015F (Ş/ş) (shared with Turkish, Azerbaijani, and Kurdish) and
          // U+0102/U+0103 (Ă/ă) (shared with Vietnamese names like "Văn" and "Thắng"), so
          // classifying them as Romanian-only would mis-score non-Romanian contacts.
          hasRomanianSpecific = true
        }
      }
    }

    // None of the script ranges above overlap whitespace or directional/format scalars, so
    // scanning each available field's unicodeScalars directly matches cleaning and concatenation
    // with zero intermediate string allocations.
    scanScalars(fullName)
    if deviceContact.isKeyAvailable(CNContactNamePrefixKey) {
      scanScalars(deviceContact.namePrefix)
    }

    if deviceContact.isKeyAvailable(CNContactGivenNameKey) {
      scanScalars(deviceContact.givenName)
    }

    if deviceContact.isKeyAvailable(CNContactMiddleNameKey) {
      scanScalars(deviceContact.middleName)
    }

    if deviceContact.isKeyAvailable(CNContactFamilyNameKey) {
      scanScalars(deviceContact.familyName)
    }

    if deviceContact.isKeyAvailable(CNContactPreviousFamilyNameKey) {
      scanScalars(deviceContact.previousFamilyName)
    }

    if deviceContact.isKeyAvailable(CNContactNameSuffixKey) {
      scanScalars(deviceContact.nameSuffix)
    }

    if deviceContact.isKeyAvailable(CNContactNicknameKey) {
      scanScalars(deviceContact.nickname)
    }

    if deviceContact.isKeyAvailable(CNContactOrganizationNameKey) {
      scanScalars(deviceContact.organizationName)
    }

    if deviceContact.isKeyAvailable(CNContactDepartmentNameKey) {
      scanScalars(deviceContact.departmentName)
    }

    if deviceContact.isKeyAvailable(CNContactJobTitleKey) {
      scanScalars(deviceContact.jobTitle)
    }

    if deviceContact.isKeyAvailable(CNContactPhoneticGivenNameKey) {
      scanScalars(deviceContact.phoneticGivenName)
    }

    if deviceContact.isKeyAvailable(CNContactPhoneticMiddleNameKey) {
      scanScalars(deviceContact.phoneticMiddleName)
    }

    if deviceContact.isKeyAvailable(CNContactPhoneticFamilyNameKey) {
      scanScalars(deviceContact.phoneticFamilyName)
    }

    if deviceContact.isKeyAvailable(CNContactPhoneticOrganizationNameKey) {
      scanScalars(deviceContact.phoneticOrganizationName)
    }

    var regions: Set<String> = []
    if hasHangul {
      regions.insert("KR")
    }

    if hasKana {
      regions.insert("JP")
    }

    if hasHan && !hasKana && !hasHangul {
      regions.insert("CN")
      regions.insert("TW")
      regions.insert("HK")
      regions.insert("SG")
      regions.insert("JP")
    }

    if hasDevanagari {
      regions.insert("IN")
      regions.insert("NP")
    }

    if hasBengali {
      regions.insert("IN")
      regions.insert("BD")
    }

    if hasTamil {
      regions.insert("IN")
      regions.insert("LK")
      regions.insert("SG")
      regions.insert("MY")
    }

    if hasIndiaSpecificIndic {
      regions.insert("IN")
    }

    if hasThai {
      regions.insert("TH")
    }

    if hasGreek {
      regions.insert("GR")
    }

    if hasHebrew {
      regions.insert("IL")
    }

    if hasRomanianSpecific {
      regions.insert("RO")
    }

    return regions
  }

  static func normalizedOrganizationKey(from deviceContact: CNContact) -> String? {
    guard deviceContact.isKeyAvailable(CNContactOrganizationNameKey) else {
      return nil
    }

    let trimmed = CountryCodeResolver.cleanEmailOrURLString(deviceContact.organizationName)
      .lowercased()
    if trimmed.count < 2 {
      return nil
    }

    return trimmed
  }

  static func normalizedFamilyNameKey(from deviceContact: CNContact) -> String? {
    guard deviceContact.isKeyAvailable(CNContactFamilyNameKey) else {
      return nil
    }

    let trimmed = CountryCodeResolver.cleanEmailOrURLString(deviceContact.familyName)
      .lowercased()
    if trimmed.count < 3 {
      return nil
    }

    return trimmed
  }

  /// Resolves the ISO 3166-1 alpha-2 region code for `phoneNumber` if it exists in
  /// `CountryCatalog`. Set `preferStoredRegionID: true` only for numbers parsed with
  /// `ignoreType: false`, where `PhoneNumberKit`'s `ParseManager.validPhoneNumber` already ran
  /// `getRegionCode(of:countryCode:leadingZero:)` and stored the result in `regionID`.
  static func resolveRegion(
    for phoneNumber: PhoneNumber,
    phoneNumberUtility: PhoneNumberUtility,
    preferStoredRegionID: Bool = false
  ) -> String? {
    if preferStoredRegionID, let regionID = phoneNumber.regionID {
      if CountryCatalog.option(for: regionID) != nil {
        return regionID.uppercased()
      }
    } else {
      if let regionID = phoneNumber.regionID, CountryCatalog.option(for: regionID) != nil {
        if let specific = phoneNumberUtility.getRegionCode(of: phoneNumber),
          CountryCatalog.option(for: specific) != nil
        {
          return specific.uppercased()
        }

        return regionID.uppercased()
      }

      if let specific = phoneNumberUtility.getRegionCode(of: phoneNumber),
        CountryCatalog.option(for: specific) != nil
      {
        return specific.uppercased()
      }
    }

    if let main = phoneNumberUtility.mainCountry(forCode: phoneNumber.countryCode),
      CountryCatalog.option(for: main) != nil
    {
      return main.uppercased()
    }

    return nil
  }
}

// MARK: - Inference Output Models

struct CountryCodeCandidate: Equatable, Identifiable, Sendable {
  let regionCode: String
  let callingCode: UInt64
  let parsedPhoneNumber: PhoneNumber
  let e164: String
  let internationalPreview: String
  let score: Int
  let reason: String

  var id: String {
    regionCode
  }
}

enum CountryCodeConfidence: Equatable, Sendable {
  case high
  case needsReview
}

struct CountryCodeResolution: Equatable, Sendable {
  let selectedCandidate: CountryCodeCandidate
  let candidates: [CountryCodeCandidate]
  let confidence: CountryCodeConfidence

  var needsReview: Bool {
    if confidence == .needsReview {
      return true
    } else {
      return false
    }
  }
}

/// Interactive row item displayed inside the **Country Codes** tile.
struct CountryCodeItem: Identifiable, Sendable {
  let contact: Contact
  var selectedCandidate: CountryCodeCandidate
  let candidates: [CountryCodeCandidate]
  var confidence: CountryCodeConfidence
  var isChecked: Bool
  var isUserOverridden: Bool = false

  var id: String {
    contact.id
  }

  var needsReview: Bool {
    if isUserOverridden {
      return false
    }

    if confidence == .needsReview {
      return true
    } else {
      return false
    }
  }

  var isReadyToApply: Bool {
    if needsReview {
      return false
    } else {
      return true
    }
  }

  func formattedReplacement() -> String {
    return selectedCandidate.internationalPreview
  }
}

// MARK: - Ephemeral Scan-Scoped Evaluation Cache

/// Ephemeral, scan-scoped in-memory cache shared sequentially across `CountryCodeResolver`,
/// `DuplicateDetector`, and `CardPolishEngine` within a single detached evaluation pass.
/// Zero disk persistence; discarded when the worker finishes.
final class ContactScanCache {
  struct CachedContactHints {
    let siblingRegions: Set<String>
    let postalRegions: Set<String>
    let emailTLDByRegion: [String: String]
    let emailRegions: Set<String>
    let scriptRegions: Set<String>
    let combinedHintRegions: Set<String>
  }

  struct CachedExplicitPlusParse {
    let parseRegionCode: String
    let parsedIgnoreTypeTrue: PhoneNumber?
    var didComputeIgnoreTypeFalse: Bool = false
    var parsedIgnoreTypeFalse: PhoneNumber?
    let e164: String?
    let international: String?
  }

  let defaultRegionCode: String
  let pinnedRegionCodes: [String]
  let pinnedRegionCodeSet: Set<String>
  let profile: AddressBookCountryProfile
  private var displayNameByContactID: [String: String] = [:]
  private var contactHintsByContactID: [String: CachedContactHints] = [:]
  private var explicitPlusParseByPhoneID: [String: CachedExplicitPlusParse] = [:]
  private var resolutionByPhoneID: [String: CountryCodeResolution?] = [:]

  init(
    defaultRegionCode: String,
    pinnedRegionCodes: [String] = [],
    profile: AddressBookCountryProfile = .empty,
    seededPhoneContacts: [Contact] = [],
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) {
    self.defaultRegionCode = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    self.pinnedRegionCodes = pinnedRegionCodes
    self.pinnedRegionCodeSet = Set(pinnedRegionCodes.map { $0.uppercased() })
    self.profile = profile
    seedPhoneContacts(seededPhoneContacts, phoneNumberUtility: phoneNumberUtility)
  }

  /// Seeds display names and explicit-plus parse entries from a slice without requiring callers
  /// to concatenate multiple arrays into a temporary buffer.
  func seedPhoneContacts(
    _ contacts: [Contact],
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) {
    for contact in contacts {
      let contactID = contact.deviceContact.identifier
      if displayNameByContactID[contactID] == nil {
        displayNameByContactID[contactID] = contact.name
      }

      if contact.hasExplicitCountryCode,
        explicitPlusParseByPhoneID[contact.id] == nil,
        let contactParseRegion = contact.parseRegionCode,
        contactParseRegion == self.defaultRegionCode
      {
        if contact.hasValidPhoneNumber {
          let parsed = contact.parsedPhoneNumber
          explicitPlusParseByPhoneID[contact.id] = CachedExplicitPlusParse(
            parseRegionCode: contactParseRegion,
            parsedIgnoreTypeTrue: parsed,
            didComputeIgnoreTypeFalse: false,
            parsedIgnoreTypeFalse: nil,
            e164: phoneNumberUtility.format(parsed, toType: .e164),
            international: contact.formatPhoneNumber()
          )
        } else {
          explicitPlusParseByPhoneID[contact.id] = CachedExplicitPlusParse(
            parseRegionCode: contactParseRegion,
            parsedIgnoreTypeTrue: nil,
            didComputeIgnoreTypeFalse: false,
            parsedIgnoreTypeFalse: nil,
            e164: nil,
            international: nil
          )
        }
      }
    }
  }

  func matches(
    defaultRegionCode: String,
    pinnedRegionCodes: [String]
  ) -> Bool {
    if self.defaultRegionCode == CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
      && self.pinnedRegionCodes == pinnedRegionCodes
    {
      return true
    } else {
      return false
    }
  }

  func displayName(for deviceContact: CNContact) -> String {
    let contactID = deviceContact.identifier
    if let cached = displayNameByContactID[contactID] {
      return cached
    }

    let resolved = Contact.resolvedIdentityName(for: deviceContact) ?? "Unknown name"
    displayNameByContactID[contactID] = resolved
    return resolved
  }

  func contactHints(
    for deviceContact: CNContact,
    contactName: String? = nil
  ) -> CachedContactHints {
    let contactID = deviceContact.identifier
    if let cached = contactHintsByContactID[contactID] {
      return cached
    }

    let name = contactName ?? displayName(for: deviceContact)
    let siblingRegions = profile.siblingRegionsByContactID[contactID] ?? []
    let postalRegions =
      profile.postalRegionsByContactID[contactID]
      ?? AddressBookCountryProfile.extractPostalRegions(from: deviceContact)
    let emailTLDByRegion = AddressBookCountryProfile.extractEmailTLDByRegion(
      from: deviceContact
    )
    let emailRegions = Set(emailTLDByRegion.keys)
    let scriptRegions = AddressBookCountryProfile.extractScriptRegions(
      from: name,
      deviceContact: deviceContact
    )

    var combined: Set<String> = []
    combined.formUnion(siblingRegions)
    combined.formUnion(postalRegions)
    combined.formUnion(emailRegions)
    combined.formUnion(scriptRegions)

    let entry = CachedContactHints(
      siblingRegions: siblingRegions,
      postalRegions: postalRegions,
      emailTLDByRegion: emailTLDByRegion,
      emailRegions: emailRegions,
      scriptRegions: scriptRegions,
      combinedHintRegions: combined
    )
    contactHintsByContactID[contactID] = entry
    return entry
  }

  func explicitPlusParse(
    phoneID: String,
    sanitized: String,
    normalizedParseInput: @autoclosure () -> String,
    safeRegion: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> CachedExplicitPlusParse {
    let normalizedRegion = CountryCatalog.normalizedDefaultRegionCode(from: safeRegion)
    if let cached = explicitPlusParseByPhoneID[phoneID],
      cached.parseRegionCode == normalizedRegion
    {
      return cached
    }

    let parsed: PhoneNumber?
    let e164: String?
    let international: String?
    if !CountryCodeResolver.hasUnsupportedPhoneCharacters(in: sanitized),
      let candidate = try? phoneNumberUtility.parse(
        normalizedParseInput(),
        withRegion: normalizedRegion,
        ignoreType: true
      ),
      let formattedInternational =
        CountryCodeResolver.validatedExplicitPlusInternationalFormat(
          candidate,
          forSanitized: sanitized,
          phoneNumberUtility: phoneNumberUtility
        )
    {
      parsed = candidate
      e164 = phoneNumberUtility.format(candidate, toType: .e164)
      international = formattedInternational
    } else {
      parsed = nil
      e164 = nil
      international = nil
    }

    let entry = CachedExplicitPlusParse(
      parseRegionCode: normalizedRegion,
      parsedIgnoreTypeTrue: parsed,
      didComputeIgnoreTypeFalse: false,
      parsedIgnoreTypeFalse: nil,
      e164: e164,
      international: international
    )
    explicitPlusParseByPhoneID[phoneID] = entry
    return entry
  }

  func typedExplicitPlusParse(
    phoneID: String,
    sanitized: String,
    normalizedParseInput: @autoclosure () -> String,
    safeRegion: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> PhoneNumber? {
    let normalizedRegion = CountryCatalog.normalizedDefaultRegionCode(from: safeRegion)
    var cachedNormalizedInput: String?
    func resolveNormalizedInput() -> String {
      if let cachedNormalizedInput {
        return cachedNormalizedInput
      }

      let resolved = normalizedParseInput()
      cachedNormalizedInput = resolved
      return resolved
    }

    var entry = explicitPlusParse(
      phoneID: phoneID,
      sanitized: sanitized,
      normalizedParseInput: resolveNormalizedInput(),
      safeRegion: normalizedRegion,
      phoneNumberUtility: phoneNumberUtility
    )
    guard let untypedParsed = entry.parsedIgnoreTypeTrue else {
      return nil
    }

    if entry.didComputeIgnoreTypeFalse {
      return entry.parsedIgnoreTypeFalse ?? untypedParsed
    }

    entry.didComputeIgnoreTypeFalse = true
    if let typedParsed = try? phoneNumberUtility.parse(
      resolveNormalizedInput(),
      withRegion: normalizedRegion,
      ignoreType: false
    ),
      CountryCodeResolver.isValidExplicitPlusParse(
        typedParsed,
        forSanitized: sanitized,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      )
    {
      entry.parsedIgnoreTypeFalse = typedParsed
    } else {
      entry.parsedIgnoreTypeFalse = nil
    }

    explicitPlusParseByPhoneID[phoneID] = entry
    return entry.parsedIgnoreTypeFalse ?? untypedParsed
  }

  func cachedResolution(for phoneID: String) -> CountryCodeResolution?? {
    return resolutionByPhoneID[phoneID]
  }

  func storeResolution(_ resolution: CountryCodeResolution?, for phoneID: String) {
    resolutionByPhoneID[phoneID] = resolution
  }
}

// MARK: - Seven-Signal Global Country Code Resolver

enum CountryCodeResolver {
  private struct RegexCacheKey: Hashable {
    let pattern: String
    let optionsRawValue: UInt
  }

  private static let regexCacheLock = NSLock()
  private static var regexCache: [RegexCacheKey: NSRegularExpression] = [:]

  /// Thread-safe cached lookup for compiled `NSRegularExpression` instances keyed by exact
  /// `(pattern, options.rawValue)`.
  static func cachedRegex(
    pattern: String,
    options: NSRegularExpression.Options = []
  ) -> NSRegularExpression? {
    let key = RegexCacheKey(pattern: pattern, optionsRawValue: options.rawValue)
    return regexCacheLock.withLock {
      if let cached = regexCache[key] {
        return cached
      }

      guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else {
        return nil
      }

      regexCache[key] = compiled
      return compiled
    }
  }

  /// Minimum score lead required over a competing active-pool E.164 interpretation to auto-check.
  private static let highConfidenceMargin = 25

  private enum SimpleNationalPrefixRule: Sendable, Equatable {
    case none
    case literal(String)
    case complex
  }

  private enum SimpleInternationalPrefixRule: Sendable, Equatable {
    case none
    case zeroZero
    case zeroOneOne
    case complex
  }

  private struct MobileLengthBound: Sendable {
    let hasNoMobile: Bool
    let minDigits: Int?
    let allowedLengths: Set<Int>?
    let callingCode: UInt64
    let callingCodeDigits: String
    let nationalPrefixRule: SimpleNationalPrefixRule
    let internationalPrefixRule: SimpleInternationalPrefixRule
    let internationalPrefixRegex: NSRegularExpression?
    let sharedCallingCodeKey: String?
    let isNANPStandardPrefix: Bool

    static let unconstrained = MobileLengthBound(
      hasNoMobile: false,
      minDigits: nil,
      allowedLengths: nil,
      callingCode: 0,
      callingCodeDigits: "",
      nationalPrefixRule: .complex,
      internationalPrefixRule: .complex,
      internationalPrefixRegex: nil,
      sharedCallingCodeKey: nil,
      isNANPStandardPrefix: false
    )
  }

  /// Precomputed mobile digit-length bounds and shared calling-code prefix keys per territory
  /// for the shared `PhoneNumberUtility`, used to skip impossible out-of-pool mobile candidates
  /// and deduplicate shared calling-code `tryTerritoriesWithCode` work.
  private static let sharedMobileLengthBoundByRegion: [String: MobileLengthBound] = {
    var map: [String: MobileLengthBound] = [:]
    let utility = Contact.sharedPhoneNumberUtility
    for regionCode in CountryCatalog.allRegionCodes {
      map[regionCode] = computeMobileLengthBound(
        for: regionCode,
        phoneNumberUtility: utility
      )
    }

    return map
  }()

  private struct FixedLineLengthBounds: Sendable {
    let localOnly: Set<Int>
    let national: Set<Int>
  }

  /// Precomputed `fixedLine` local-only and national length sets per territory for the shared
  /// `PhoneNumberUtility`, avoiding repeated length array allocations in local-only checks.
  private static let sharedFixedLineLengthBoundsByRegion: [String: FixedLineLengthBounds] = {
    var map: [String: FixedLineLengthBounds] = [:]
    let utility = Contact.sharedPhoneNumberUtility
    for regionCode in CountryCatalog.allRegionCodes {
      let localLengths = utility.possiblePhoneNumberLengths(
        forCountry: regionCode,
        phoneNumberType: .fixedLine,
        lengthType: .localOnly
      )
      let nationalLengths = utility.possiblePhoneNumberLengths(
        forCountry: regionCode,
        phoneNumberType: .fixedLine,
        lengthType: .national
      )
      map[regionCode] = FixedLineLengthBounds(
        localOnly: Set(localLengths),
        national: Set(nationalLengths)
      )
    }

    return map
  }()

  private static func isSimpleNANPSevenDigitOrOnePrefix(_ pattern: String) -> Bool {
    guard pattern.hasPrefix("(") && pattern.hasSuffix("\\d{6})$|1") else {
      return false
    }

    guard let regex = cachedRegex(pattern: "^\\(\\[[0-9\\-]+\\]\\\\d\\{6\\}\\)\\$\\|1$") else {
      return false
    }

    let range = NSRange(pattern.startIndex..<pattern.endIndex, in: pattern)
    if regex.firstMatch(in: pattern, options: [], range: range) != nil {
      return true
    } else {
      return false
    }
  }

  private static func computeMobileLengthBound(
    for region: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> MobileLengthBound {
    guard let metadata = phoneNumberUtility.metadata(for: region) else {
      return .unconstrained
    }

    let callingCode = metadata.countryCode
    let callingCodeDigits = String(callingCode)
    let nationalPrefixRule: SimpleNationalPrefixRule
    if let npfp = metadata.nationalPrefixForParsing, !npfp.isEmpty {
      if npfp == "0" && metadata.nationalPrefixTransformRule == nil {
        nationalPrefixRule = .literal("0")
      } else if npfp == "1" && metadata.nationalPrefixTransformRule == nil {
        nationalPrefixRule = .literal("1")
      } else {
        nationalPrefixRule = .complex
      }
    } else {
      nationalPrefixRule = .none
    }

    let internationalPrefixRule: SimpleInternationalPrefixRule
    let internationalPrefixRegex: NSRegularExpression?
    if let idd = metadata.internationalPrefix, !idd.isEmpty {
      if idd == "00" {
        internationalPrefixRule = .zeroZero
        internationalPrefixRegex = nil
      } else if idd == "011" {
        internationalPrefixRule = .zeroOneOne
        internationalPrefixRegex = nil
      } else {
        internationalPrefixRule = .complex
        internationalPrefixRegex = cachedRegex(pattern: "^(?:\(idd))")
      }
    } else {
      internationalPrefixRule = .none
      internationalPrefixRegex = nil
    }

    let isNANPStandardPrefix: Bool
    if callingCode == 1 && internationalPrefixRule == .zeroOneOne {
      if let npfp = metadata.nationalPrefixForParsing, !npfp.isEmpty {
        if npfp == "1" && metadata.nationalPrefixTransformRule == nil {
          isNANPStandardPrefix = true
        } else if isSimpleNANPSevenDigitOrOnePrefix(npfp) {
          isNANPStandardPrefix = true
        } else {
          isNANPStandardPrefix = false
        }
      } else {
        isNANPStandardPrefix = true
      }
    } else {
      isNANPStandardPrefix = false
    }

    let sharedCallingCodeKey: String?
    if internationalPrefixRule != .complex {
      if isNANPStandardPrefix {
        sharedCallingCodeKey = "1|NANP_STD"
      } else {
        let npfpToken = metadata.nationalPrefixForParsing ?? ""
        let nptrToken = metadata.nationalPrefixTransformRule ?? ""
        sharedCallingCodeKey =
          "\(callingCode)|\(internationalPrefixRule)|\(npfpToken)|\(nptrToken)"
      }
    } else {
      sharedCallingCodeKey = nil
    }

    guard let mobile = metadata.mobile else {
      return MobileLengthBound(
        hasNoMobile: true,
        minDigits: nil,
        allowedLengths: nil,
        callingCode: callingCode,
        callingCodeDigits: callingCodeDigits,
        nationalPrefixRule: nationalPrefixRule,
        internationalPrefixRule: internationalPrefixRule,
        internationalPrefixRegex: internationalPrefixRegex,
        sharedCallingCodeKey: sharedCallingCodeKey,
        isNANPStandardPrefix: isNANPStandardPrefix
      )
    }

    guard mobile.possibleLengths != nil else {
      return MobileLengthBound(
        hasNoMobile: false,
        minDigits: nil,
        allowedLengths: nil,
        callingCode: callingCode,
        callingCodeDigits: callingCodeDigits,
        nationalPrefixRule: nationalPrefixRule,
        internationalPrefixRule: internationalPrefixRule,
        internationalPrefixRegex: internationalPrefixRegex,
        sharedCallingCodeKey: sharedCallingCodeKey,
        isNANPStandardPrefix: isNANPStandardPrefix
      )
    }

    let rawNational = phoneNumberUtility.possiblePhoneNumberLengths(
      forCountry: region,
      phoneNumberType: .mobile,
      lengthType: .national
    )
    let rawLocalOnly = phoneNumberUtility.possiblePhoneNumberLengths(
      forCountry: region,
      phoneNumberType: .mobile,
      lengthType: .localOnly
    )
    var allowedLengths: Set<Int> = []
    for length in rawNational {
      if length > 0 {
        allowedLengths.insert(length)
      }
    }

    for length in rawLocalOnly {
      if length > 0 {
        allowedLengths.insert(length)
      }
    }

    if let minLength = allowedLengths.min() {
      return MobileLengthBound(
        hasNoMobile: false,
        minDigits: minLength,
        allowedLengths: allowedLengths,
        callingCode: callingCode,
        callingCodeDigits: callingCodeDigits,
        nationalPrefixRule: nationalPrefixRule,
        internationalPrefixRule: internationalPrefixRule,
        internationalPrefixRegex: internationalPrefixRegex,
        sharedCallingCodeKey: sharedCallingCodeKey,
        isNANPStandardPrefix: isNANPStandardPrefix
      )
    }

    if rawNational == [-1] {
      return MobileLengthBound(
        hasNoMobile: true,
        minDigits: nil,
        allowedLengths: nil,
        callingCode: callingCode,
        callingCodeDigits: callingCodeDigits,
        nationalPrefixRule: nationalPrefixRule,
        internationalPrefixRule: internationalPrefixRule,
        internationalPrefixRegex: internationalPrefixRegex,
        sharedCallingCodeKey: sharedCallingCodeKey,
        isNANPStandardPrefix: isNANPStandardPrefix
      )
    }

    return MobileLengthBound(
      hasNoMobile: false,
      minDigits: nil,
      allowedLengths: nil,
      callingCode: callingCode,
      callingCodeDigits: callingCodeDigits,
      nationalPrefixRule: nationalPrefixRule,
      internationalPrefixRule: internationalPrefixRule,
      internationalPrefixRegex: internationalPrefixRegex,
      sharedCallingCodeKey: sharedCallingCodeKey,
      isNANPStandardPrefix: isNANPStandardPrefix
    )
  }

  /// Invisible Unicode bidi/directional and zero-width scalars often inserted by iOS Contacts/WhatsApp.
  private static let directionalFormatScalars: Set<UInt32> = [
    0x061C,
    0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
    0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
    0x2060,
    0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF,
  ]

  /// Trims leading and trailing whitespace/newlines as well as invisible Unicode directional and
  /// zero-width format scalars, returning `""` when `raw` contains no visible characters while
  /// preserving internal joiners (`U+200C` ZWNJ / `U+200D` ZWJ) inside real names or emoji.
  static func trimInvisibleAndWhitespace(_ raw: String) -> String {
    if !raw.isEmpty {
      let utf8 = raw.utf8
      if let first = utf8.first,
        let last = utf8.last,
        first >= 0x21 && first <= 0x7E,
        last >= 0x21 && last <= 0x7E
      {
        return raw
      }
    }

    let scalars = raw.unicodeScalars
    var start = scalars.startIndex
    while start < scalars.endIndex && isWhitespaceOrInvisibleFormatScalar(scalars[start]) {
      start = scalars.index(after: start)
    }

    if start == scalars.endIndex {
      return ""
    }

    var end = scalars.endIndex
    while end > start {
      let prev = scalars.index(before: end)
      if isWhitespaceOrInvisibleFormatScalar(scalars[prev]) {
        end = prev
      } else {
        break
      }
    }

    return String(scalars[start..<end])
  }

  /// Strips non-joiner invisible Unicode directional and zero-width format scalars anywhere in
  /// `raw` while preserving `U+200C` (ZWNJ) and `U+200D` (ZWJ) joiners inside scripts or emoji.
  static func stripNonJoinerInvisibleFormatScalars(_ raw: String) -> String {
    var hasScalarToStrip = false
    for scalar in raw.unicodeScalars {
      if isNonJoinerInvisibleFormatScalar(scalar) {
        hasScalarToStrip = true
        break
      }
    }

    guard hasScalarToStrip else {
      return raw
    }

    var output = ""
    output.unicodeScalars.reserveCapacity(raw.unicodeScalars.count)
    for scalar in raw.unicodeScalars {
      if isNonJoinerInvisibleFormatScalar(scalar) {
        continue
      }

      output.unicodeScalars.append(scalar)
    }

    return output
  }

  /// Strips internal non-joiner invisible directional and zero-width format scalars while
  /// preserving `U+200C` (ZWNJ) and `U+200D` (ZWJ), then trims leading and trailing whitespace and
  /// invisible format scalars—normalizing email addresses and URLs consistently across engines.
  static func cleanEmailOrURLString(_ raw: String) -> String {
    return trimInvisibleAndWhitespace(stripNonJoinerInvisibleFormatScalars(raw))
  }

  private static let slashAndSpaceSet: CharacterSet = {
    var set = CharacterSet.whitespacesAndNewlines
    set.insert(charactersIn: "/")
    return set
  }()

  /// Returns a lowercased, slash-trimmed canonical URL key when `raw` contains at least one
  /// visible non-slash character after stripping non-joiner invisible format scalars, or `nil`
  /// when `raw` is empty, whitespace/invisible-only, or slash-only (e.g. `"/"`, `"/\u{200E}/"`).
  static func canonicalNonEmptyURLKey(_ raw: String) -> String? {
    let cleaned = cleanEmailOrURLString(raw)
    guard !cleaned.isEmpty else {
      return nil
    }

    let key = cleanEmailOrURLString(
      cleaned.lowercased().trimmingCharacters(in: slashAndSpaceSet)
    )
    if key.isEmpty {
      return nil
    }

    return key
  }

  /// Formats an optional `CNLabeledValue.label` for UI display, collapsing `nil`, empty,
  /// whitespace-only, or invisible-format-only custom labels to `""` and stripping non-joiner
  /// invisible format scalars and edge whitespace from localized or custom label text.
  static func sanitizedLocalizedLabel(_ rawLabel: String?) -> String {
    guard let rawLabel else {
      return ""
    }

    let cleanedRaw = cleanEmailOrURLString(rawLabel)
    guard !cleanedRaw.isEmpty else {
      return ""
    }

    let localized = CNLabeledValue<NSString>.localizedString(forLabel: cleanedRaw)
    return cleanEmailOrURLString(localized)
  }

  static func isNonJoinerInvisibleFormatScalar(_ scalar: UnicodeScalar) -> Bool {
    let value = scalar.value
    if value < 0x061C || value == 0x200C || value == 0x200D {
      return false
    }

    if directionalFormatScalars.contains(value) {
      return true
    } else {
      return false
    }
  }

  static func isWhitespaceOrInvisibleFormatScalar(_ scalar: UnicodeScalar) -> Bool {
    if CharacterSet.whitespacesAndNewlines.contains(scalar) {
      return true
    }

    if directionalFormatScalars.contains(scalar.value) {
      return true
    }

    return false
  }

  static func sanitizeRawPhoneString(_ raw: String) -> String {
    if !raw.isEmpty {
      let utf8 = raw.utf8
      if let first = utf8.first,
        let last = utf8.last,
        first >= 0x21 && first <= 0x7E,
        last >= 0x21 && last <= 0x7E
      {
        var isPrintableASCII = true
        for byte in utf8 {
          if byte < 0x20 || byte > 0x7E {
            isPrintableASCII = false
            break
          }
        }

        if isPrintableASCII {
          return raw
        }
      }
    }

    var output = ""
    for scalar in raw.unicodeScalars {
      let v = scalar.value
      if directionalFormatScalars.contains(v) {
        continue
      }

      if v == 0xFF0B {
        output.append("+")
      } else if v == 0xFF0D {
        output.append("-")
      } else if v == 0xFF08 {
        output.append("(")
      } else if v == 0xFF09 {
        output.append(")")
      } else if v == 0xFF3B {
        output.append("[")
      } else if v == 0xFF3D {
        output.append("]")
      } else if v == 0xFF03 {
        output.append("#")
      } else if v >= 48 && v <= 57 {
        output.unicodeScalars.append(scalar)
      } else if scalar.properties.numericType == .decimal,
        let digitValue = scalar.properties.numericValue
      {
        let intDigit = Int(digitValue.rounded())
        if intDigit >= 0 && intDigit <= 9, let asciiDigit = UnicodeScalar(48 + intDigit) {
          output.unicodeScalars.append(asciiDigit)
        } else {
          output.unicodeScalars.append(scalar)
        }
      } else if v == 0x00A0 || v == 0x202F {
        output.append(" ")
      } else {
        output.unicodeScalars.append(scalar)
      }
    }

    return output.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func isExplicitPlusPrefixSeparator(_ scalar: UnicodeScalar) -> Bool {
    if CharacterSet.whitespacesAndNewlines.contains(scalar) {
      return true
    }

    let value = scalar.value
    if value == 0x002D || value == 0x002E || (value >= 0x2010 && value <= 0x2015) || value == 0x2212
    {
      return true
    }

    return false
  }

  private static func matchingClosingGroupingScalar(
    for openScalar: UnicodeScalar
  ) -> UnicodeScalar? {
    if openScalar == "(" || openScalar == "\u{FF08}" {
      return ")"
    }

    if openScalar == "[" || openScalar == "\u{FF3B}" {
      return "]"
    }

    return nil
  }

  private static func matchesClosingGroupingScalar(
    _ actual: UnicodeScalar,
    expectedClose: UnicodeScalar
  ) -> Bool {
    if expectedClose == ")" {
      if actual == ")" || actual == "\u{FF09}" {
        return true
      } else {
        return false
      }
    }

    if expectedClose == "]" {
      if actual == "]" || actual == "\u{FF3D}" {
        return true
      } else {
        return false
      }
    }

    return false
  }

  private static func hasLeadingGroupedPlus(_ sanitized: String) -> Bool {
    guard
      let firstScalar = sanitized.unicodeScalars.first,
      matchingClosingGroupingScalar(for: firstScalar) != nil
    else {
      return false
    }

    let scalars = sanitized.unicodeScalars
    var index = scalars.index(after: scalars.startIndex)
    while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index]) {
      index = scalars.index(after: index)
    }

    if index < scalars.endIndex && (scalars[index] == "+" || scalars[index] == "\u{FF0B}") {
      return true
    } else {
      return false
    }
  }

  /// Returns `true` when a non-`+` phone string encloses its leading digit group inside ASCII or
  /// fullwidth parentheses `(...)` or square brackets `[...]` (such as domestic area codes like
  /// `"(011) 352-2333"`, `"[011] 352-2333"`, `"(001) ..."`, or `"(00) ..."`), which must never be
  /// interpreted as dialed international exit prefixes.
  static func hasLeadingParenthesizedOrBracketedGroup(_ rawOrSanitized: String) -> Bool {
    return hasLeadingParenthesizedOrBracketedGroup(
      sanitized: sanitizeRawPhoneString(rawOrSanitized)
    )
  }

  private static func hasLeadingParenthesizedOrBracketedGroup(sanitized: String) -> Bool {
    if sanitized.isEmpty || hasExplicitPlusPrefix(sanitized: sanitized) {
      return false
    }

    for scalar in sanitized.unicodeScalars {
      if scalar.value >= 48 && scalar.value <= 57 {
        return false
      }

      if matchingClosingGroupingScalar(for: scalar) != nil {
        return true
      }
    }

    return false
  }

  static func hasInvalidZeroCountryCallingPrefix(_ rawOrSanitized: String) -> Bool {
    let sanitized = sanitizeRawPhoneString(rawOrSanitized)
    guard hasExplicitPlusPrefix(sanitized) else {
      return false
    }

    let scalars = sanitized.unicodeScalars
    var index = scalars.startIndex
    if matchingClosingGroupingScalar(for: scalars[index]) != nil {
      index = scalars.index(after: index)
      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }
    }

    guard index < scalars.endIndex && scalars[index] == "+" else {
      return false
    }

    index = scalars.index(after: index)
    while index < scalars.endIndex
      && (isExplicitPlusPrefixSeparator(scalars[index])
        || matchingClosingGroupingScalar(for: scalars[index]) != nil)
    {
      index = scalars.index(after: index)
    }

    if index < scalars.endIndex && scalars[index] == "0" {
      return true
    } else {
      return false
    }
  }

  private static func extractGroupedPlusCallingDigits(from body: String) -> String? {
    let scalars = body.unicodeScalars
    var index = scalars.startIndex
    let expectedClose: UnicodeScalar

    if body.hasPrefix("+") {
      index = scalars.index(after: index)
      while index < scalars.endIndex && isExplicitPlusPrefixSeparator(scalars[index]) {
        index = scalars.index(after: index)
      }

      guard
        index < scalars.endIndex,
        let closeScalar = matchingClosingGroupingScalar(for: scalars[index])
      else {
        return nil
      }

      expectedClose = closeScalar
      index = scalars.index(after: index)
      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }
    } else if hasLeadingGroupedPlus(body) {
      guard
        index < scalars.endIndex,
        let closeScalar = matchingClosingGroupingScalar(for: scalars[index])
      else {
        return nil
      }

      expectedClose = closeScalar
      index = scalars.index(after: index)
      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }

      guard index < scalars.endIndex && scalars[index] == "+" else {
        return nil
      }

      index = scalars.index(after: index)
      while index < scalars.endIndex && isExplicitPlusPrefixSeparator(scalars[index]) {
        index = scalars.index(after: index)
      }
    } else {
      return nil
    }

    var callingDigits = ""
    while index < scalars.endIndex && scalars[index].value >= 48 && scalars[index].value <= 57 {
      callingDigits.unicodeScalars.append(scalars[index])
      index = scalars.index(after: index)
    }

    guard !callingDigits.isEmpty && callingDigits.count <= 3 else {
      return nil
    }

    while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index]) {
      index = scalars.index(after: index)
    }

    guard
      index < scalars.endIndex
        && matchesClosingGroupingScalar(scalars[index], expectedClose: expectedClose)
    else {
      return nil
    }

    return callingDigits
  }

  private static func hasMalformedPostPlusGrouping(
    in body: String,
    expectedCCDigits: String
  ) -> Bool {
    guard body.hasPrefix("+") else {
      return false
    }

    let scalars = body.unicodeScalars
    var index = scalars.index(after: scalars.startIndex)
    while index < scalars.endIndex && isExplicitPlusPrefixSeparator(scalars[index]) {
      index = scalars.index(after: index)
    }

    guard
      index < scalars.endIndex,
      matchingClosingGroupingScalar(for: scalars[index]) != nil
    else {
      return false
    }

    if let groupedCC = extractGroupedPlusCallingDigits(from: body),
      groupedCC == expectedCCDigits
    {
      return false
    } else {
      return true
    }
  }

  private static func normalizeExplicitPlusPrefixForParsing(
    _ body: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> String {
    if hasLeadingGroupedPlus(body) {
      let scalars = body.unicodeScalars
      guard
        let firstScalar = scalars.first,
        let expectedClose = matchingClosingGroupingScalar(for: firstScalar)
      else {
        return body
      }

      var index = scalars.index(after: scalars.startIndex)
      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }

      guard index < scalars.endIndex && scalars[index] == "+" else {
        return body
      }

      index = scalars.index(after: index)
      while index < scalars.endIndex && isExplicitPlusPrefixSeparator(scalars[index]) {
        index = scalars.index(after: index)
      }

      var callingDigits = ""
      while index < scalars.endIndex && scalars[index].value >= 48 && scalars[index].value <= 57 {
        callingDigits.unicodeScalars.append(scalars[index])
        index = scalars.index(after: index)
      }

      guard
        !callingDigits.isEmpty,
        callingDigits.first != "0",
        callingDigits.count <= 3,
        let callingCode = UInt64(callingDigits),
        phoneNumberUtility.mainCountry(forCode: callingCode) != nil
      else {
        return body
      }

      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }

      guard
        index < scalars.endIndex
          && matchesClosingGroupingScalar(scalars[index], expectedClose: expectedClose)
      else {
        return body
      }

      let afterCloseGroup = scalars.index(after: index)
      let remainder = String(scalars[afterCloseGroup...])
      return "+\(callingDigits)\(remainder)"
    }

    guard body.hasPrefix("+") else {
      return body
    }

    let scalars = body.unicodeScalars
    var index = scalars.index(after: scalars.startIndex)
    var skippedSeparator = false
    while index < scalars.endIndex && isExplicitPlusPrefixSeparator(scalars[index]) {
      skippedSeparator = true
      index = scalars.index(after: index)
    }

    guard index < scalars.endIndex else {
      return body
    }

    if let expectedClose = matchingClosingGroupingScalar(for: scalars[index]) {
      index = scalars.index(after: index)
      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }

      var callingDigits = ""
      while index < scalars.endIndex && scalars[index].value >= 48 && scalars[index].value <= 57 {
        callingDigits.unicodeScalars.append(scalars[index])
        index = scalars.index(after: index)
      }

      guard
        !callingDigits.isEmpty,
        callingDigits.first != "0",
        callingDigits.count <= 3,
        let callingCode = UInt64(callingDigits),
        phoneNumberUtility.mainCountry(forCode: callingCode) != nil
      else {
        return body
      }

      while index < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[index])
      {
        index = scalars.index(after: index)
      }

      guard
        index < scalars.endIndex
          && matchesClosingGroupingScalar(scalars[index], expectedClose: expectedClose)
      else {
        return body
      }

      let afterCloseGroup = scalars.index(after: index)
      let remainder = String(scalars[afterCloseGroup...])
      return "+\(callingDigits)\(remainder)"
    }

    if skippedSeparator && scalars[index].value >= 48 && scalars[index].value <= 57 {
      let remainder = String(scalars[index...])
      return "+\(remainder)"
    }

    return body
  }

  /// Normalizes punctuation or spaces immediately following a leading `+` (e.g., `"+ 44 ..."`,
  /// `"+(91) ..."`) and rewrites compact or RFC 3966 extensions (`";ext=123"`, `"x123"`) into
  /// `" ext. <digits>"` so `PhoneNumberKit` extracts calling codes and extensions reliably.
  static func normalizeExtensionForParsing(
    _ sanitized: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> String {
    let split = splitPhoneBodyAndExtension(from: sanitized)
    let normalizedBody = normalizeExplicitPlusPrefixForParsing(
      split.body,
      phoneNumberUtility: phoneNumberUtility
    )
    if let ext = split.extensionDigits, !ext.isEmpty {
      return "\(normalizedBody) ext. \(ext)"
    }

    return normalizedBody
  }

  static func hasUnsupportedPhoneCharacters(in rawOrSanitized: String) -> Bool {
    let sanitized = sanitizeRawPhoneString(rawOrSanitized)
    let body = splitPhoneBodyAndExtension(from: sanitized).body
    return hasUnsupportedPhoneCharacters(inSanitized: sanitized, body: body)
  }

  static func hasUnsupportedPhoneCharacters(
    inSanitized sanitized: String,
    body: String
  ) -> Bool {
    if containsUnsupportedDialControlCharacters(sanitized: sanitized, body: body) {
      return true
    }

    if containsDisallowedLetters(inBody: body) {
      return true
    }

    return false
  }

  static func hasExplicitPlusPrefix(_ raw: String) -> Bool {
    return hasExplicitPlusPrefix(sanitized: sanitizeRawPhoneString(raw))
  }

  static func hasExplicitPlusPrefix(sanitized: String) -> Bool {
    if sanitized.hasPrefix("+") {
      return true
    }

    if hasLeadingGroupedPlus(sanitized) {
      return true
    }

    return false
  }

  /// Verifies that `PhoneNumberKit` can format `parsed` internationally without emitting a literal
  /// `"NA"` domestic-only placeholder or dropping multiple leading national zeros when casting to
  /// `UInt64`.
  private static func validatedInternationalFormat(
    _ parsed: PhoneNumber,
    rawSubscriberDigits: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> String? {
    guard parsed != PhoneNumber.notPhoneNumber() && parsed.countryCode > 0 else {
      return nil
    }

    if let rawSubscriberDigits,
      parsed.adjustedNationalNumber().count > rawSubscriberDigits.count
    {
      return nil
    }

    if parsed.leadingZero {
      if let rawSubscriberDigits, rawSubscriberDigits.hasPrefix("00") {
        return nil
      }
    }

    let formattedInternational = phoneNumberUtility.format(parsed, toType: .international)
    var internationalBody = formattedInternational
    if let ext = parsed.numberExtension, !ext.isEmpty {
      let mainRegion = phoneNumberUtility.mainCountry(forCode: parsed.countryCode)
      let preferredPrefix: String?
      if let mainRegion {
        preferredPrefix = phoneNumberUtility.metadata(for: mainRegion)?.preferredExtnPrefix
      } else {
        preferredPrefix = nil
      }

      let extPrefix = preferredPrefix ?? " ext. "
      let extSuffix = "\(extPrefix)\(ext)"
      if internationalBody.hasSuffix(extSuffix) {
        internationalBody = String(internationalBody.dropLast(extSuffix.count))
      } else {
        internationalBody = splitPhoneBodyAndExtension(from: internationalBody).body
      }
    }

    if containsDisallowedLetters(internationalBody) {
      return nil
    }

    let expectedDigits = String(parsed.countryCode) + parsed.adjustedNationalNumber()
    let formattedDigits = extractASCIIPhoneDigits(from: internationalBody)
    if formattedDigits == expectedDigits {
      return formattedInternational
    } else {
      return nil
    }
  }

  static func isInternationallyFormattable(
    _ parsed: PhoneNumber,
    rawSubscriberDigits: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Bool {
    if validatedInternationalFormat(
      parsed,
      rawSubscriberDigits: rawSubscriberDigits,
      phoneNumberUtility: phoneNumberUtility
    ) == nil {
      return false
    } else {
      return true
    }
  }

  static func extractSubscriberDigits(
    from rawBodyOrDigits: String,
    for parsed: PhoneNumber,
    parseRegionCode: String? = nil,
    rawBody: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> String {
    let rawBodyDigits = extractASCIIPhoneDigits(from: rawBodyOrDigits)
    if let resolved = resolveUnfabricatedNonPlusSubscriberDigits(
      from: rawBodyDigits,
      for: parsed,
      parseRegionCode: parseRegionCode,
      rawBody: rawBody ?? rawBodyOrDigits,
      phoneNumberUtility: phoneNumberUtility
    ) {
      return resolved
    }

    return rawBodyDigits
  }

  /// Resolves the national/subscriber digits that produced `parsed` from a non-`+` phone body
  /// (after optional unparenthesized/unbracketed IDD exit prefix, calling code, and non-lengthening
  /// domestic trunk/carrier prefix stripping), returning `nil` when `PhoneNumberKit` fabricated
  /// missing area-code digits via a lengthening `nationalPrefixTransformRule` (or via a bracketed
  /// IDD exit prefix).
  static func resolveUnfabricatedNonPlusSubscriberDigits(
    from rawBodyOrDigits: String,
    for parsed: PhoneNumber,
    parseRegionCode: String? = nil,
    rawBody: String? = nil,
    hasLeadingBracketedGroup: Bool? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    preferStoredRegionID: Bool = false
  ) -> String? {
    let rawBodyDigits = extractASCIIPhoneDigits(from: rawBodyOrDigits)
    guard
      !rawBodyDigits.isEmpty && parsed != PhoneNumber.notPhoneNumber() && parsed.countryCode > 0
    else {
      return nil
    }

    let resolvedHasLeadingBracketedGroup: Bool
    if let hasLeadingBracketedGroup {
      resolvedHasLeadingBracketedGroup = hasLeadingBracketedGroup
    } else {
      let groupingSource = rawBody ?? rawBodyOrDigits
      resolvedHasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(groupingSource)
    }

    let allowsIDDPrefixStripping: Bool
    if resolvedHasLeadingBracketedGroup {
      allowsIDDPrefixStripping = false
    } else {
      allowsIDDPrefixStripping = true
    }

    let ccDigits = String(parsed.countryCode)
    let targetRegions = candidateTargetRegions(
      for: parsed,
      parseRegionCode: parseRegionCode,
      phoneNumberUtility: phoneNumberUtility,
      preferStoredRegionID: preferStoredRegionID
    )

    let iddRegions: [String]
    if let parseRegionCode {
      let upperParseRegion = parseRegionCode.uppercased()
      if !upperParseRegion.isEmpty {
        iddRegions = [upperParseRegion]
      } else {
        iddRegions = targetRegions
      }
    } else {
      iddRegions = targetRegions
    }

    let minPostIDDLength = ccDigits.count + 1
    if allowsIDDPrefixStripping && rawBodyDigits.count > minPostIDDLength {
      let maxIDDLength = rawBodyDigits.count - minPostIDDLength
      if maxIDDLength >= 2 {
        for iddRegion in iddRegions {
          guard
            let pattern = phoneNumberUtility.metadata(for: iddRegion)?.internationalPrefix,
            !pattern.isEmpty
          else {
            continue
          }

          if isSimpleLiteralIDDPrefix(pattern) {
            if pattern.count <= maxIDDLength && rawBodyDigits.hasPrefix(pattern) {
              let afterIDD = String(rawBodyDigits.dropFirst(pattern.count))
              if !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) {
                let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
                if let subscriber = resolvePostTrunkSubscriberDigits(
                  from: postCCDigits,
                  for: parsed,
                  targetRegions: targetRegions,
                  phoneNumberUtility: phoneNumberUtility
                ) {
                  return subscriber
                }
              }
            }

            continue
          }

          if let anchoredRegex = cachedRegex(pattern: "^(?:\(pattern))") {
            let nsRange = NSRange(
              rawBodyDigits.startIndex..<rawBodyDigits.endIndex,
              in: rawBodyDigits
            )
            guard
              let match = anchoredRegex.firstMatch(in: rawBodyDigits, options: [], range: nsRange)
            else {
              continue
            }

            if match.range.location == 0
              && match.range.length >= 2
              && match.range.length <= maxIDDLength
            {
              let afterIDD = String(rawBodyDigits.dropFirst(match.range.length))
              if !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) {
                let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
                if let subscriber = resolvePostTrunkSubscriberDigits(
                  from: postCCDigits,
                  for: parsed,
                  targetRegions: targetRegions,
                  phoneNumberUtility: phoneNumberUtility
                ) {
                  return subscriber
                }
              }
            }
          }

          for iddLen in 2...maxIDDLength {
            let prefix = String(rawBodyDigits.prefix(iddLen))
            guard matchesEntirePattern(pattern, in: prefix) else {
              continue
            }

            let afterIDD = String(rawBodyDigits.dropFirst(iddLen))
            guard !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) else {
              continue
            }

            let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
            if let subscriber = resolvePostTrunkSubscriberDigits(
              from: postCCDigits,
              for: parsed,
              targetRegions: targetRegions,
              phoneNumberUtility: phoneNumberUtility
            ) {
              return subscriber
            }
          }
        }
      }
    }

    if !rawBodyDigits.hasPrefix("0") && rawBodyDigits.hasPrefix(ccDigits) {
      let afterCC = String(rawBodyDigits.dropFirst(ccDigits.count))
      if let subscriber = resolvePostTrunkSubscriberDigits(
        from: afterCC,
        for: parsed,
        targetRegions: targetRegions,
        phoneNumberUtility: phoneNumberUtility
      ) {
        return subscriber
      }
    }

    if let domesticSubscriber = resolvePostTrunkSubscriberDigits(
      from: rawBodyDigits,
      for: parsed,
      targetRegions: targetRegions,
      phoneNumberUtility: phoneNumberUtility
    ) {
      return domesticSubscriber
    }

    if allowsIDDPrefixStripping && rawBodyDigits.count > minPostIDDLength {
      let maxIDDLength = min(rawBodyDigits.count - minPostIDDLength, maxFallbackIDDPrefixLength)
      if maxIDDLength >= 2 {
        for iddLen in 2...maxIDDLength {
          let prefix = String(rawBodyDigits.prefix(iddLen))
          guard isRecognizedFallbackIDDPrefix(prefix) else {
            continue
          }

          let afterIDD = String(rawBodyDigits.dropFirst(iddLen))
          guard !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) else {
            continue
          }

          let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
          if let subscriber = resolvePostTrunkSubscriberDigits(
            from: postCCDigits,
            for: parsed,
            targetRegions: targetRegions,
            phoneNumberUtility: phoneNumberUtility
          ) {
            return subscriber
          }
        }
      }
    }

    return nil
  }

  /// Returns `true` when `PhoneNumberKit` produced `parsed` for a non-`+` phone string either by
  /// stripping a parenthesized or square-bracketed leading group (such as `"(011) 352-2333"` or
  /// `"(00) 39 02 1234 5678"`) as an international exit prefix, or by swallowing an explicitly
  /// grouped recognized IDD prefix and valid post-IDD international number (such as
  /// `"810 49 30 123456"` parsed by `DE` as `"+49 8104930123456"`).
  static func isNonPlusParseDisallowedIDD(
    _ parsed: PhoneNumber,
    rawBody: String,
    rawBodyDigits: String,
    parseRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Bool {
    guard parsed != PhoneNumber.notPhoneNumber() && parsed.countryCode > 0 else {
      return false
    }

    let ccDigits = String(parsed.countryCode)
    let nationalDigits = parsed.adjustedNationalNumber()
    let upperParseRegion = parseRegionCode.uppercased()

    if hasLeadingParenthesizedOrBracketedGroup(rawBody) {
      if strippedIDDPrefix(
        from: rawBodyDigits,
        ccDigits: ccDigits,
        nationalDigits: nationalDigits,
        callingCode: parsed.countryCode,
        regionCode: upperParseRegion,
        phoneNumberUtility: phoneNumberUtility
      ) != nil {
        return true
      } else {
        return false
      }
    }

    let rawGroups = extractDigitGroupLengths(from: rawBody)
    if isSwallowedExplicitRecognizedIDD(
      parsed,
      regionCode: upperParseRegion,
      rawInput: rawBody,
      rawDigits: rawBodyDigits,
      rawGroups: rawGroups,
      defaultRegionCode: upperParseRegion,
      phoneNumberUtility: phoneNumberUtility
    ) {
      return true
    } else {
      return false
    }
  }

  private static func candidateTargetRegions(
    for parsed: PhoneNumber,
    parseRegionCode: String?,
    phoneNumberUtility: PhoneNumberUtility,
    preferStoredRegionID: Bool = false
  ) -> [String] {
    var regions: [String] = []
    func appendRegion(_ raw: String?) {
      guard let raw else {
        return
      }

      let upper = raw.uppercased()
      if !upper.isEmpty && !regions.contains(upper) {
        regions.append(upper)
      }
    }

    appendRegion(parsed.regionID)
    appendRegion(
      AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: preferStoredRegionID
      )
    )
    appendRegion(phoneNumberUtility.mainCountry(forCode: parsed.countryCode))
    if let parseRegionCode {
      let upperParse = parseRegionCode.uppercased()
      if phoneNumberUtility.metadata(for: upperParse)?.countryCode == parsed.countryCode {
        appendRegion(upperParse)
      }
    }

    return regions
  }

  static func resolvePostTrunkSubscriberDigits(
    from postPrefixDigits: String,
    for parsed: PhoneNumber,
    targetRegions: [String],
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let nationalDigits = parsed.adjustedNationalNumber()
    guard
      !postPrefixDigits.isEmpty
        && nationalDigits.count <= postPrefixDigits.count
    else {
      return nil
    }

    // When there is no leading zero and post-prefix digits already match the parsed national
    // digits exactly, no strict trunk-prefix strip can produce the same string.
    if !parsed.leadingZero && postPrefixDigits == nationalDigits {
      return postPrefixDigits
    }

    for region in targetRegions {
      guard let territory = phoneNumberUtility.metadata(for: region) else {
        continue
      }

      if let stripped = stripNationalPrefixForParsing(
        from: postPrefixDigits,
        territory: territory
      ) {
        if matchesParsedNationalDigits(stripped, for: parsed) {
          return stripped
        }
      }
    }

    if matchesParsedNationalDigits(postPrefixDigits, for: parsed) {
      return postPrefixDigits
    }

    return nil
  }

  private static func matchesParsedNationalDigits(
    _ candidateDigits: String,
    for parsed: PhoneNumber
  ) -> Bool {
    guard !candidateDigits.isEmpty else {
      return false
    }

    if parsed.leadingZero {
      guard candidateDigits.hasPrefix("0") else {
        return false
      }

      if UInt64(candidateDigits) == parsed.nationalNumber {
        return true
      } else {
        return false
      }
    }

    if candidateDigits == parsed.adjustedNationalNumber() {
      return true
    } else {
      return false
    }
  }

  private static let recognizedNonZeroZeroFallbackIDDPrefixes: Set<String> = [
    "010",
    "011",
    "119",
    "810",
    "990",
    "991",
    "994",
    "996",
    "999",
    "99511",
    "99532",
    "99533",
    "99541",
    "99555",
    "99559",
    "99577",
    "99588",
    "99590",
    "99599",
  ]

  private static let maxKnownZeroZeroCarrierIDDPrefixLength: Int =
    knownZeroZeroCarrierIDDPrefixes.map(\.count).max() ?? 0

  private static let maxFallbackIDDPrefixLength: Int = max(
    2,
    max(
      recognizedNonZeroZeroFallbackIDDPrefixes.map(\.count).max() ?? 0,
      maxKnownZeroZeroCarrierIDDPrefixLength
    )
  )

  private static func isRecognizedFallbackIDDPrefix(_ prefix: String) -> Bool {
    if prefix == "00" {
      return true
    }

    if recognizedNonZeroZeroFallbackIDDPrefixes.contains(prefix) {
      return true
    }

    if knownZeroZeroCarrierIDDPrefixes.contains(prefix) {
      return true
    } else {
      return false
    }
  }

  /// Verifies that an explicit-`+` phone number genuinely begins with a non-zero ITU E.164 calling
  /// code matching `parsed.countryCode` (rejecting malformed `+0...` inputs that `PhoneNumberKit`
  /// would otherwise reinterpret using the fallback region), preserves any parsed extension, and
  /// formats internationally without `"NA"` placeholders or leading-zero truncation. Pass
  /// `preferStoredRegionID: true` only when `parsed` was created with `ignoreType: false`.
  static func validatedExplicitPlusInternationalFormat(
    _ parsed: PhoneNumber,
    forSanitized sanitized: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    preferStoredRegionID: Bool = false
  ) -> String? {
    guard parsed != PhoneNumber.notPhoneNumber() && parsed.countryCode > 0 else {
      return nil
    }

    let split = splitPhoneBodyAndExtension(from: sanitized)
    if hasUnsupportedPhoneCharacters(inSanitized: sanitized, body: split.body) {
      return nil
    }

    if (parsed.numberExtension ?? "") != (split.extensionDigits ?? "") {
      return nil
    }

    let normalizedBody = normalizeExplicitPlusPrefixForParsing(
      split.body,
      phoneNumberUtility: phoneNumberUtility
    )
    guard normalizedBody.hasPrefix("+") else {
      return nil
    }

    let bodyDigits = extractASCIIPhoneDigits(fromBody: split.body)
    guard let firstDigit = bodyDigits.first, firstDigit != "0" else {
      return nil
    }

    let ccDigits = String(parsed.countryCode)
    if hasMalformedPostPlusGrouping(in: split.body, expectedCCDigits: ccDigits) {
      return nil
    }

    if let groupedCC = extractGroupedPlusCallingDigits(from: split.body),
      groupedCC != ccDigits
    {
      return nil
    }

    guard bodyDigits.hasPrefix(ccDigits) else {
      return nil
    }

    let postCCDigits = String(bodyDigits.dropFirst(ccDigits.count))
    let nationalDigits = parsed.adjustedNationalNumber()
    guard
      !postCCDigits.isEmpty
        && nationalDigits.count <= postCCDigits.count
        && (ccDigits.count + nationalDigits.count) <= 15
    else {
      return nil
    }

    let subscriberDigits: String
    if !parsed.leadingZero && postCCDigits == nationalDigits {
      subscriberDigits = postCCDigits
    } else {
      let targetRegions = candidateTargetRegions(
        for: parsed,
        parseRegionCode: nil,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: preferStoredRegionID
      )
      guard
        let resolved = resolvePostTrunkSubscriberDigits(
          from: postCCDigits,
          for: parsed,
          targetRegions: targetRegions,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        return nil
      }

      subscriberDigits = resolved
    }

    return validatedInternationalFormat(
      parsed,
      rawSubscriberDigits: subscriberDigits,
      phoneNumberUtility: phoneNumberUtility
    )
  }

  static func isValidExplicitPlusParse(
    _ parsed: PhoneNumber,
    forSanitized sanitized: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    preferStoredRegionID: Bool = false
  ) -> Bool {
    if validatedExplicitPlusInternationalFormat(
      parsed,
      forSanitized: sanitized,
      phoneNumberUtility: phoneNumberUtility,
      preferStoredRegionID: preferStoredRegionID
    ) == nil {
      return false
    } else {
      return true
    }
  }

  static func extractContactHintRegions(
    for deviceContact: CNContact,
    contactName: String,
    profile: AddressBookCountryProfile = .empty,
    scanCache: ContactScanCache? = nil
  ) -> Set<String> {
    if let scanCache {
      return scanCache.contactHints(
        for: deviceContact,
        contactName: contactName
      ).combinedHintRegions
    }

    let contactID = deviceContact.identifier
    let siblingRegions = profile.siblingRegionsByContactID[contactID] ?? []
    let postalRegions =
      profile.postalRegionsByContactID[contactID]
      ?? AddressBookCountryProfile.extractPostalRegions(from: deviceContact)
    let emailRegions = Set(
      AddressBookCountryProfile.extractEmailTLDByRegion(from: deviceContact).keys
    )
    let scriptRegions = AddressBookCountryProfile.extractScriptRegions(
      from: contactName,
      deviceContact: deviceContact
    )
    var contactHints: Set<String> = []
    contactHints.formUnion(siblingRegions)
    contactHints.formUnion(postalRegions)
    contactHints.formUnion(emailRegions)
    contactHints.formUnion(scriptRegions)
    return contactHints
  }

  static func resolve(
    for contact: Contact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String] = [],
    profile: AddressBookCountryProfile = .empty,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    scanCache: ContactScanCache? = nil
  ) -> CountryCodeResolution? {
    let activeCache: ContactScanCache?
    if let scanCache,
      scanCache.matches(defaultRegionCode: defaultRegionCode, pinnedRegionCodes: pinnedRegionCodes)
    {
      activeCache = scanCache
    } else {
      activeCache = nil
    }

    if let activeCache, let cached = activeCache.cachedResolution(for: contact.id) {
      return cached
    }

    let result = resolveUncached(
      for: contact,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      profile: profile,
      phoneNumberUtility: phoneNumberUtility,
      scanCache: activeCache
    )
    activeCache?.storeResolution(result, for: contact.id)
    return result
  }

  private static func resolveUncached(
    for contact: Contact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    profile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache?
  ) -> CountryCodeResolution? {
    let sanitized = sanitizeRawPhoneString(contact.phoneNumber)
    guard !sanitized.isEmpty && !hasExplicitPlusPrefix(sanitized: sanitized) else {
      return nil
    }

    let splitInput = splitPhoneBodyAndExtension(from: sanitized)
    // Never auto-rewrite DTMF conference pause/wait strings ("," or ";"), service shortcodes ("*", "#"),
    // unsplit tilde line ranges ("~", "⁓", "∼", "～", "˜", "〜"), arbitrary alphabetic annotations, or
    // non-decimal symbols ("①", "²").
    if hasUnsupportedPhoneCharacters(inSanitized: sanitized, body: splitInput.body) {
      return nil
    }

    let expectedExtension = splitInput.extensionDigits ?? ""
    let extensionSuffix: String
    if !expectedExtension.isEmpty {
      extensionSuffix = " ext. \(expectedExtension)"
    } else {
      extensionSuffix = ""
    }

    let parseReadyInput = splitInput.body + extensionSuffix
    let rawDigits = extractASCIIPhoneDigits(fromBody: splitInput.body)
    // E.164 permits up to 15 digits after an IDD exit prefix (up to 8 digits for AU 14XX0011).
    guard rawDigits.count >= 5 && rawDigits.count <= 23 else {
      return nil
    }

    let rawGroups = extractDigitGroupLengths(fromBody: splitInput.body)
    let hasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(
      sanitized: splitInput.body
    )

    let normalizedDefault = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    let siblingRegions: Set<String>
    let postalRegions: Set<String>
    let emailTLDByRegion: [String: String]
    let emailRegions: Set<String>
    let scriptRegions: Set<String>
    let contactHints: Set<String>
    if let scanCache {
      let cachedHints = scanCache.contactHints(
        for: contact.deviceContact,
        contactName: contact.name
      )
      siblingRegions = cachedHints.siblingRegions
      postalRegions = cachedHints.postalRegions
      emailTLDByRegion = cachedHints.emailTLDByRegion
      emailRegions = cachedHints.emailRegions
      scriptRegions = cachedHints.scriptRegions
      contactHints = cachedHints.combinedHintRegions
    } else {
      let contactID = contact.deviceContact.identifier
      siblingRegions = profile.siblingRegionsByContactID[contactID] ?? []
      postalRegions =
        profile.postalRegionsByContactID[contactID]
        ?? AddressBookCountryProfile.extractPostalRegions(from: contact.deviceContact)
      emailTLDByRegion = AddressBookCountryProfile.extractEmailTLDByRegion(
        from: contact.deviceContact
      )
      emailRegions = Set(emailTLDByRegion.keys)
      scriptRegions = AddressBookCountryProfile.extractScriptRegions(
        from: contact.name,
        deviceContact: contact.deviceContact
      )
      var hints: Set<String> = []
      hints.formUnion(siblingRegions)
      hints.formUnion(postalRegions)
      hints.formUnion(emailRegions)
      hints.formUnion(scriptRegions)
      contactHints = hints
    }

    let candidateRegions = profile.candidateRegionPool(
      defaultRegionCode: normalizedDefault,
      pinnedRegionCodes: pinnedRegionCodes,
      contactHintRegions: contactHints
    )

    // Step 0A: Explicit ITU "00" or territory-specific "00X"/"00XX" international exit prefix
    // (never when enclosed in leading parentheses or square brackets).
    if !hasLeadingBracketedGroup
      && rawDigits.hasPrefix("00")
      && !rawDigits.hasPrefix("000")
      && rawDigits.count >= 9
    {
      if let iddResolution = resolveZeroZeroIDDPrefix(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        extensionSuffix: extensionSuffix,
        defaultRegionCode: normalizedDefault,
        phoneNumberUtility: phoneNumberUtility
      ) {
        return iddResolution
      }
    }

    // Step 0B: Non-"00" international exit prefixes owned by `defaultRegionCode` (e.g., RU/BY/KZ/
    // TJ/TM "810", FI/AX "990"/"99[1469]"/"995xx", JP "010", CU "119", US/CA "011", TW/MV "019",
    // IL "012"-"019", etc.) or explicitly grouped recognized non-"00" fallback IDD prefixes.
    let nonZeroZeroIDDPrefixCandidates: [(prefix: String, isOwnedByDefaultRegion: Bool)]
    if !hasLeadingBracketedGroup && rawDigits.count >= 9 {
      nonZeroZeroIDDPrefixCandidates = candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        minPostIDDDigits: 7,
        defaultRegionCode: normalizedDefault,
        phoneNumberUtility: phoneNumberUtility
      )
    } else {
      nonZeroZeroIDDPrefixCandidates = []
    }

    let nonZeroZeroIDDMatch = detectNonZeroZeroIDDMatch(
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      extensionSuffix: extensionSuffix,
      defaultRegionCode: normalizedDefault,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      precomputedPrefixCandidates: nonZeroZeroIDDPrefixCandidates,
      phoneNumberUtility: phoneNumberUtility
    )

    // Beyond 16 raw digits, only IDD-stripped interpretations (capped at 15 E.164 digits) can be
    // valid; reject unstripped 17+ digit strings before domestic or out-of-pool evaluation.
    if rawDigits.count > 16 {
      guard let iddMatch = nonZeroZeroIDDMatch else {
        return nil
      }

      if iddMatch.isOwnedByDefaultRegion {
        return CountryCodeResolution(
          selectedCandidate: iddMatch.candidate,
          candidates: [iddMatch.candidate],
          confidence: .high
        )
      }

      return buildResolution(from: [iddMatch.candidate], forceNeedsReview: true)
    }

    // Guard against <= 7-digit local numbers missing an area code (e.g., US "522-8243") BEFORE
    // testing active-pool foreign countries that allow 7-digit national landlines (e.g., DE +49),
    // unless the card itself carries a foreign country hint that validly parses the number.
    let isDefaultLocalOnlyLength = isLocalOnlyLengthMissingAreaCode(
      digitCount: rawDigits.count,
      hasLeadingZero: rawDigits.hasPrefix("0"),
      defaultRegionCode: normalizedDefault,
      rawPhoneInput: parseReadyInput,
      phoneNumberUtility: phoneNumberUtility
    )
    let foreignHints = Set(contactHints.map { $0.uppercased() }).subtracting([normalizedDefault])
    if isDefaultLocalOnlyLength && rawDigits.count <= 7 && foreignHints.isEmpty {
      return nil
    }

    let swallowedIDDPrefixCandidates = buildSwallowedIDDPrefixCandidates(
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      nonZeroZeroMatches: nonZeroZeroIDDPrefixCandidates
    )
    var explicitPlusIDDProbeCache: [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult] = [:]

    let pinnedRegionCodeSet: Set<String>
    if let scanCache {
      pinnedRegionCodeSet = scanCache.pinnedRegionCodeSet
    } else {
      pinnedRegionCodeSet = Set(pinnedRegionCodes.map { $0.uppercased() })
    }

    // Step 1: Strict validation (`ignoreType: false`) across the Personal Candidate Pool.
    var poolCandidates = evaluateRegions(
      candidateRegions,
      sanitizedRaw: parseReadyInput,
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      swallowedIDDPrefixCandidates: swallowedIDDPrefixCandidates,
      explicitPlusIDDProbeCache: &explicitPlusIDDProbeCache,
      expectedExtension: expectedExtension,
      contact: contact,
      defaultRegionCode: normalizedDefault,
      pinnedRegionCodes: pinnedRegionCodeSet,
      siblingRegions: siblingRegions,
      postalRegions: postalRegions,
      emailTLDByRegion: emailTLDByRegion,
      scriptRegions: scriptRegions,
      profile: profile,
      phoneNumberUtility: phoneNumberUtility
    )

    let matchingRegionSet = Set(poolCandidates.map(\.regionCode))
    let isLocalMissingAreaCode: Bool
    if isDefaultLocalOnlyLength {
      if foreignHints.isEmpty || foreignHints.isDisjoint(with: matchingRegionSet) {
        isLocalMissingAreaCode = true
      } else {
        isLocalMissingAreaCode = false
      }
    } else {
      isLocalMissingAreaCode = false
    }

    if isLocalMissingAreaCode {
      if rawDigits.count <= 7 {
        return nil
      }

      // For 8-digit local-only countries (AU/BR), only allow strict mobile pool matches under Needs Review.
      poolCandidates = poolCandidates.filter { candidate in
        return candidate.parsedPhoneNumber.type == .mobile
      }
      if poolCandidates.isEmpty {
        return nil
      }

      return buildResolution(from: poolCandidates, forceNeedsReview: true)
    }

    if isDefaultLocalOnlyLength {
      // A foreign card hint validly matched this local-only length: keep foreign-hinted candidates
      // (plus strict mobile alternatives for > 7-digit countries) so unhinted third countries never
      // piggyback onto <= 7-digit numbers or auto-win at .high confidence.
      poolCandidates = poolCandidates.filter { candidate in
        if foreignHints.contains(candidate.regionCode) {
          return true
        }

        if rawDigits.count > 7 && candidate.parsedPhoneNumber.type == .mobile {
          return true
        }

        return false
      }
      if poolCandidates.isEmpty {
        return nil
      }

      let forceNeedsReview: Bool
      if let topCandidate = poolCandidates.first,
        !foreignHints.contains(topCandidate.regionCode)
      {
        forceNeedsReview = true
      } else {
        forceNeedsReview = false
      }

      return buildResolution(from: poolCandidates, forceNeedsReview: forceNeedsReview)
    }

    // Compute Step 3 out-of-pool mobile candidates so IDD resolution and Step 1C never suppress
    // competing valid domestic mobile numbers (e.g., Egypt "011 ..." or China "130 ...").
    let allowsGlobalFallback: Bool
    if rawDigits.hasPrefix("0") && rawDigits.count >= 9 {
      allowsGlobalFallback = true
    } else if rawDigits.count >= 10 {
      allowsGlobalFallback = true
    } else {
      allowsGlobalFallback = false
    }

    var outOfPoolCandidates: [CountryCodeCandidate] = []
    if allowsGlobalFallback && (poolCandidates.isEmpty || nonZeroZeroIDDMatch != nil) {
      let candidateRegionSet = Set(candidateRegions)
      let fallbackRegions = CountryCatalog.allRegionCodes.filter {
        !candidateRegionSet.contains($0)
      }
      outOfPoolCandidates = evaluateOutOfPoolMobileRegionsImpl(
        fallbackRegions,
        sanitizedRaw: parseReadyInput,
        rawDigits: rawDigits,
        defaultRegionCode: normalizedDefault,
        phoneNumberUtility: phoneNumberUtility,
        preFilterByMobileLength: true,
        rawGroups: rawGroups,
        hasLeadingBracketedGroup: hasLeadingBracketedGroup,
        expectedExtension: expectedExtension,
        swallowedIDDPrefixCandidates: swallowedIDDPrefixCandidates,
        explicitPlusIDDProbeCache: &explicitPlusIDDProbeCache
      )
    }

    if let iddMatch = nonZeroZeroIDDMatch {
      let genuinePoolCandidates = poolCandidates.filter { candidate in
        return isGenuineDomesticCandidateCompetingWithIDD(
          candidate,
          iddMatch: iddMatch,
          defaultRegionCode: normalizedDefault,
          rawDigits: rawDigits,
          rawGroups: rawGroups,
          phoneNumberUtility: phoneNumberUtility
        )
      }
      let competingCandidates = filterCompetingIDDCandidates(
        genuinePoolCandidates + Array(outOfPoolCandidates.prefix(3)),
        excluding: iddMatch.candidate
      )

      if competingCandidates.isEmpty && iddMatch.isOwnedByDefaultRegion {
        return CountryCodeResolution(
          selectedCandidate: iddMatch.candidate,
          candidates: [iddMatch.candidate],
          confidence: .high
        )
      }

      let combined = deduplicateCandidatesPreservingOrder(
        [iddMatch.candidate] + competingCandidates
      )
      return buildResolution(from: combined, forceNeedsReview: true)
    }

    if !poolCandidates.isEmpty {
      let forceNeedsReview = shouldForceNeedsReviewForExplicitIDDPrefix(
        poolCandidates: poolCandidates,
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        hasLeadingBracketedGroup: hasLeadingBracketedGroup,
        phoneNumberUtility: phoneNumberUtility
      )
      return buildResolution(from: poolCandidates, forceNeedsReview: forceNeedsReview)
    }

    // Step 1C: Embedded calling code without '+' for an out-of-pool country (e.g., "919727072587"),
    // merged with out-of-pool mobile matches so competing interpretations remain selectable.
    var combinedFallbackCandidates: [CountryCodeCandidate] = []
    if !rawDigits.hasPrefix("0") && rawDigits.count >= 10 {
      if let embeddedCandidate = detectOutOfPoolEmbeddedCountryCode(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        extensionSuffix: extensionSuffix,
        defaultRegionCode: normalizedDefault,
        phoneNumberUtility: phoneNumberUtility
      ) {
        combinedFallbackCandidates.append(embeddedCandidate)
      }
    }

    combinedFallbackCandidates.append(contentsOf: outOfPoolCandidates)
    let deduplicatedFallback = deduplicateCandidatesPreservingOrder(combinedFallbackCandidates)
    if deduplicatedFallback.isEmpty {
      return nil
    }

    return buildResolution(from: Array(deduplicatedFallback.prefix(4)), forceNeedsReview: true)
  }

  private struct PreparedOverrideInput {
    let sanitized: String
    let isExplicitPlus: Bool
    let normalizedPlus: String?
    let explicitPlusCallingCode: UInt64?
    let explicitPlusBodyDigits: String
    let splitBody: String
    let extensionSuffix: String
    let parseInput: String
    let expectedExtension: String
    let rawDigits: String
    let rawGroups: [Int]
    let hasLeadingBracketedGroup: Bool
    let nonZeroZeroIDDCandidates: [(prefix: String, isOwnedByDefaultRegion: Bool)]
  }

  private static func prepareOverrideInput(
    for contact: Contact,
    defaultRegionCode: String?,
    phoneNumberUtility: PhoneNumberUtility
  ) -> PreparedOverrideInput? {
    let sanitized = sanitizeRawPhoneString(contact.phoneNumber)
    guard !sanitized.isEmpty else {
      return nil
    }

    let split = splitPhoneBodyAndExtension(from: sanitized)
    guard !hasUnsupportedPhoneCharacters(inSanitized: sanitized, body: split.body) else {
      return nil
    }

    if hasExplicitPlusPrefix(sanitized: sanitized) {
      let normalizedPlus = normalizeExtensionForParsing(
        sanitized,
        phoneNumberUtility: phoneNumberUtility
      )
      guard normalizedPlus.hasPrefix("+") else {
        return nil
      }

      let probeRegion: String
      if let defaultRegionCode {
        probeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
      } else {
        probeRegion = CountryCatalog.normalizedDefaultRegionCode()
      }

      guard
        let probeParsed = try? phoneNumberUtility.parse(
          normalizedPlus,
          withRegion: probeRegion,
          ignoreType: true
        )
      else {
        return nil
      }

      return PreparedOverrideInput(
        sanitized: sanitized,
        isExplicitPlus: true,
        normalizedPlus: normalizedPlus,
        explicitPlusCallingCode: probeParsed.countryCode,
        explicitPlusBodyDigits: extractASCIIPhoneDigits(fromBody: split.body),
        splitBody: "",
        extensionSuffix: "",
        parseInput: "",
        expectedExtension: "",
        rawDigits: "",
        rawGroups: [],
        hasLeadingBracketedGroup: false,
        nonZeroZeroIDDCandidates: []
      )
    }

    let extensionSuffix: String
    if let ext = split.extensionDigits, !ext.isEmpty {
      extensionSuffix = " ext. \(ext)"
    } else {
      extensionSuffix = ""
    }

    let parseInput = split.body + extensionSuffix
    let expectedExtension = split.extensionDigits ?? ""
    let rawDigits = extractASCIIPhoneDigits(fromBody: split.body)
    let rawGroups = extractDigitGroupLengths(fromBody: split.body)
    let hasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(sanitized: split.body)
    let nonZeroZeroIDDCandidates: [(prefix: String, isOwnedByDefaultRegion: Bool)]
    if !hasLeadingBracketedGroup
      && rawDigits.count >= 9
      && (!rawDigits.hasPrefix("00") || rawDigits.hasPrefix("000"))
    {
      nonZeroZeroIDDCandidates = candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        minPostIDDDigits: 7,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
    } else {
      nonZeroZeroIDDCandidates = []
    }

    return PreparedOverrideInput(
      sanitized: sanitized,
      isExplicitPlus: false,
      normalizedPlus: nil,
      explicitPlusCallingCode: nil,
      explicitPlusBodyDigits: "",
      splitBody: split.body,
      extensionSuffix: extensionSuffix,
      parseInput: parseInput,
      expectedExtension: expectedExtension,
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      nonZeroZeroIDDCandidates: nonZeroZeroIDDCandidates
    )
  }

  /// Creates a manual override candidate when the user picks a specific country in the UI.
  static func makeOverrideCandidate(
    for contact: Contact,
    regionCode: String,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> CountryCodeCandidate? {
    let upper = regionCode.uppercased()
    guard let option = CountryCatalog.option(for: upper) else {
      return nil
    }

    guard
      let prepared = prepareOverrideInput(
        for: contact,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
    else {
      return nil
    }

    var unusedProbeCache: [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult] = [:]
    var unusedDirectParseCache: [CallingCodeDirectParseKey: CallingCodeDirectParseResult] = [:]
    return makeOverrideCandidate(
      using: prepared,
      option: option,
      defaultRegionCode: defaultRegionCode,
      useExplicitPlusProbeCache: false,
      explicitPlusProbeCache: &unusedProbeCache,
      callingCodeDirectParseCache: &unusedDirectParseCache,
      phoneNumberUtility: phoneNumberUtility
    )
  }

  private static func parseAndValidateExistingIntlIDDProbe(
    prefix: String,
    afterIDD: String,
    regionCode: String,
    regionMetadata: MetadataTerritory?,
    useExplicitPlusProbeCache: Bool,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult],
    phoneNumberUtility: PhoneNumberUtility
  ) -> PhoneNumber? {
    // In ParseManager.parse("+" + afterIDD, withRegion: regionCode, ignoreType: true), the result
    // is independent of regionCode when afterIDD.count > 2 (minLengthForNSN), region metadata
    // defines an internationalPrefix, and the extracted calling code differs from the region's
    // calling code.
    let cacheKey = ExplicitPlusIDDProbeKey(prefix: prefix, ignoreType: true)
    let canCacheProbe: Bool
    if useExplicitPlusProbeCache,
      regionMetadata?.internationalPrefix != nil,
      afterIDD.count > 2,
      !afterIDD.hasPrefix("0")
    {
      canCacheProbe = true
    } else {
      canCacheProbe = false
    }

    if canCacheProbe,
      let cached = explicitPlusProbeCache[cacheKey],
      let regionCallingCode = regionMetadata?.countryCode,
      regionCallingCode != cached.extractedCallingCode
    {
      if !cached.didFailParse && cached.isValid {
        return cached.parsed
      } else {
        return nil
      }
    }

    let plusString = "+" + afterIDD
    guard
      let parsed = try? phoneNumberUtility.parse(
        plusString,
        withRegion: regionCode,
        ignoreType: true
      )
    else {
      if canCacheProbe,
        let regionCallingCode = regionMetadata?.countryCode,
        let extractedCC = extractPotentialCallingCode(
          afterIDD,
          phoneNumberUtility: phoneNumberUtility
        ),
        regionCallingCode != extractedCC
      {
        explicitPlusProbeCache[cacheKey] = ExplicitPlusIDDProbeResult(
          parsed: PhoneNumber.notPhoneNumber(),
          isValid: false,
          extractedCallingCode: extractedCC,
          didFailParse: true
        )
      }

      return nil
    }

    let isValid = isValidExplicitPlusParse(
      parsed,
      forSanitized: plusString,
      phoneNumberUtility: phoneNumberUtility
    )
    if canCacheProbe,
      let regionCallingCode = regionMetadata?.countryCode,
      regionCallingCode != parsed.countryCode
    {
      explicitPlusProbeCache[cacheKey] = ExplicitPlusIDDProbeResult(
        parsed: parsed,
        isValid: isValid
      )
    }

    if isValid {
      return parsed
    } else {
      return nil
    }
  }

  private static func makeOverrideCandidate(
    using prepared: PreparedOverrideInput,
    option: CountryOption,
    defaultRegionCode: String?,
    useExplicitPlusProbeCache: Bool,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult],
    callingCodeDirectParseCache: inout [CallingCodeDirectParseKey: CallingCodeDirectParseResult],
    phoneNumberUtility: PhoneNumberUtility
  ) -> CountryCodeCandidate? {
    let upper = option.regionCode

    if prepared.isExplicitPlus {
      guard
        let explicitCallingCode = prepared.explicitPlusCallingCode,
        explicitCallingCode == option.callingCode,
        let normalizedPlus = prepared.normalizedPlus,
        let plusParsed = parseDirectPlusWithCallingCodeCache(
          plusString: normalizedPlus,
          rawDigitsAfterPlus: prepared.explicitPlusBodyDigits,
          regionCode: upper,
          ignoreType: false,
          useCache: useExplicitPlusProbeCache,
          cache: &callingCodeDirectParseCache,
          phoneNumberUtility: phoneNumberUtility
        ),
        plusParsed.countryCode == option.callingCode,
        let formattedInternational = validatedExplicitPlusInternationalFormat(
          plusParsed,
          forSanitized: prepared.sanitized,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        ),
        numberBelongsToTerritory(
          plusParsed,
          regionCode: upper,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        )
      else {
        return nil
      }

      return CountryCodeCandidate(
        regionCode: upper,
        callingCode: option.callingCode,
        parsedPhoneNumber: plusParsed,
        e164: phoneNumberUtility.format(plusParsed, toType: .e164),
        internationalPreview: formattedInternational,
        score: 100,
        reason: "Selected \(option.localizedName)"
      )
    }

    let splitBody = prepared.splitBody
    let extensionSuffix = prepared.extensionSuffix
    let parseInput = prepared.parseInput
    let expectedExtension = prepared.expectedExtension
    let rawDigits = prepared.rawDigits
    let rawGroups = prepared.rawGroups
    let hasLeadingBracketedGroup = prepared.hasLeadingBracketedGroup
    if let strictResult = parseForTerritoryOrAlignedEmbeddedCC(
      parseInput: parseInput,
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      expectedExtension: expectedExtension,
      option: option,
      defaultRegionCode: defaultRegionCode,
      useExplicitPlusProbeCache: useExplicitPlusProbeCache,
      explicitPlusProbeCache: &explicitPlusProbeCache,
      callingCodeDirectParseCache: &callingCodeDirectParseCache,
      phoneNumberUtility: phoneNumberUtility
    ) {
      let strictParsed = strictResult.parsed
      if strictParsed.countryCode == option.callingCode,
        numberBelongsToTerritory(
          strictParsed,
          regionCode: upper,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        ),
        isStrictOverrideParseGroupAligned(
          strictParsed,
          option: option,
          rawInput: splitBody,
          rawDigits: rawDigits,
          rawGroups: rawGroups,
          hasLeadingBracketedGroup: hasLeadingBracketedGroup,
          precomputedStrippedIDD: strictResult.strippedIDDOutcome,
          phoneNumberUtility: phoneNumberUtility
        )
      {
        if (strictParsed.numberExtension ?? "") != expectedExtension {
          return nil
        }

        let subscriberDigits: String
        if let cachedSubscriber = strictResult.subscriberDigits {
          subscriberDigits = cachedSubscriber
        } else if let resolved = resolveUnfabricatedNonPlusSubscriberDigits(
          from: rawDigits,
          for: strictParsed,
          parseRegionCode: upper,
          rawBody: splitBody,
          hasLeadingBracketedGroup: hasLeadingBracketedGroup,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        ) {
          subscriberDigits = resolved
        } else {
          return nil
        }

        guard
          let internationalPreview = validatedInternationalFormat(
            strictParsed,
            rawSubscriberDigits: subscriberDigits,
            phoneNumberUtility: phoneNumberUtility
          )
        else {
          return nil
        }

        return CountryCodeCandidate(
          regionCode: upper,
          callingCode: option.callingCode,
          parsedPhoneNumber: strictParsed,
          e164: phoneNumberUtility.format(strictParsed, toType: .e164),
          internationalPreview: internationalPreview,
          score: 100,
          reason: "Selected \(option.localizedName)"
        )
      }
    }

    var candidateDigitVariants: [String] = []
    var isRecognizedIDDInternational = false
    if !hasLeadingBracketedGroup
      && rawDigits.hasPrefix("00")
      && !rawDigits.hasPrefix("000")
      && rawDigits.count > 4
    {
      let regionMetadata: MetadataTerritory?
      if useExplicitPlusProbeCache {
        regionMetadata = phoneNumberUtility.metadata(for: upper)
      } else {
        regionMetadata = nil
      }

      for prefixLen in [3, 4, 5] {
        guard rawDigits.count - prefixLen >= 7 && rawDigits.count - prefixLen <= 15 else {
          continue
        }

        guard rawGroups.count <= 1 || rawGroups.first == prefixLen else {
          continue
        }

        let carrierPrefix = String(rawDigits.prefix(prefixLen))
        guard knownZeroZeroCarrierIDDPrefixes.contains(carrierPrefix) else {
          continue
        }

        let withoutCarrierIDD = String(rawDigits.dropFirst(prefixLen))
        guard !withoutCarrierIDD.hasPrefix("0") else {
          continue
        }

        if let existingIntl = parseAndValidateExistingIntlIDDProbe(
          prefix: carrierPrefix,
          afterIDD: withoutCarrierIDD,
          regionCode: upper,
          regionMetadata: regionMetadata,
          useExplicitPlusProbeCache: useExplicitPlusProbeCache,
          explicitPlusProbeCache: &explicitPlusProbeCache,
          phoneNumberUtility: phoneNumberUtility
        ) {
          let ccLength = String(existingIntl.countryCode).count
          let isCCGroupAligned = (rawGroups.count <= 2 || rawGroups[1] == ccLength)
          if isCCGroupAligned {
            isRecognizedIDDInternational = true
            if existingIntl.countryCode == option.callingCode {
              let subscriber = existingIntl.adjustedNationalNumber()
              if !subscriber.isEmpty {
                candidateDigitVariants.append(subscriber)
              }
            }
          }
        }
      }

      let without00 = String(rawDigits.dropFirst(2))
      if without00.count >= 7 && without00.count <= 15 && !without00.hasPrefix("0"),
        let existingIntl = parseAndValidateExistingIntlIDDProbe(
          prefix: "00",
          afterIDD: without00,
          regionCode: upper,
          regionMetadata: regionMetadata,
          useExplicitPlusProbeCache: useExplicitPlusProbeCache,
          explicitPlusProbeCache: &explicitPlusProbeCache,
          phoneNumberUtility: phoneNumberUtility
        )
      {
        let ccLength = String(existingIntl.countryCode).count
        if isPlainZeroZeroOverrideGroupAligned(ccLength: ccLength, rawGroups: rawGroups) {
          isRecognizedIDDInternational = true
          if existingIntl.countryCode == option.callingCode {
            let subscriber = existingIntl.adjustedNationalNumber()
            if !subscriber.isEmpty {
              candidateDigitVariants.append(subscriber)
            }
          }
        }
      }
    } else if !hasLeadingBracketedGroup && rawDigits.count >= 9 {
      let regionMetadata: MetadataTerritory?
      if useExplicitPlusProbeCache {
        regionMetadata = phoneNumberUtility.metadata(for: upper)
      } else {
        regionMetadata = nil
      }

      for iddCandidate in prepared.nonZeroZeroIDDCandidates {
        let withoutIDD = String(rawDigits.dropFirst(iddCandidate.prefix.count))
        guard withoutIDD.count >= 7 && withoutIDD.count <= 15 && !withoutIDD.hasPrefix("0") else {
          continue
        }

        if let existingIntl = parseAndValidateExistingIntlIDDProbe(
          prefix: iddCandidate.prefix,
          afterIDD: withoutIDD,
          regionCode: upper,
          regionMetadata: regionMetadata,
          useExplicitPlusProbeCache: useExplicitPlusProbeCache,
          explicitPlusProbeCache: &explicitPlusProbeCache,
          phoneNumberUtility: phoneNumberUtility
        ) {
          let ccLength = String(existingIntl.countryCode).count
          let isCCGroupAligned: Bool
          if iddCandidate.isOwnedByDefaultRegion {
            isCCGroupAligned = (rawGroups.count <= 2 || rawGroups[1] == ccLength)
          } else {
            isCCGroupAligned = (rawGroups.count >= 3 && rawGroups[1] == ccLength)
          }

          if isCCGroupAligned {
            isRecognizedIDDInternational = true
            if existingIntl.countryCode == option.callingCode {
              let subscriber = existingIntl.adjustedNationalNumber()
              if !subscriber.isEmpty {
                candidateDigitVariants.append(subscriber)
              }
            }

            break
          }
        }
      }
    }

    if !isRecognizedIDDInternational && !rawDigits.hasPrefix("00") {
      if rawDigits.hasPrefix("0") && rawDigits.count > 1 {
        if option.callingCode == 39 {
          // Italian landline E.164 numbers retain their leading '0'.
          candidateDigitVariants.append(rawDigits)
        }

        candidateDigitVariants.append(String(rawDigits.dropFirst()))
      }

      candidateDigitVariants.append(rawDigits)
    }

    for variant in candidateDigitVariants {
      guard !variant.isEmpty else {
        continue
      }

      let rawAfterPlus = "\(option.callingCode)\(variant)"
      let explicitPlus = "+\(rawAfterPlus)\(extensionSuffix)"
      if let fallbackParsed = parseDirectPlusWithCallingCodeCache(
        plusString: explicitPlus,
        rawDigitsAfterPlus: rawAfterPlus,
        regionCode: upper,
        ignoreType: false,
        useCache: useExplicitPlusProbeCache,
        cache: &callingCodeDirectParseCache,
        phoneNumberUtility: phoneNumberUtility
      ),
        numberBelongsToTerritory(
          fallbackParsed,
          regionCode: upper,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        ),
        let formattedInternational = validatedExplicitPlusInternationalFormat(
          fallbackParsed,
          forSanitized: explicitPlus,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        )
      {
        return CountryCodeCandidate(
          regionCode: upper,
          callingCode: option.callingCode,
          parsedPhoneNumber: fallbackParsed,
          e164: phoneNumberUtility.format(fallbackParsed, toType: .e164),
          internationalPreview: formattedInternational,
          score: 100,
          reason: "Selected \(option.localizedName)"
        )
      }
    }

    return nil
  }

  /// Returns all ISO region codes in `CountryCatalog` that can validly parse `contact.phoneNumber`.
  static func compatibleOverrideRegionCodes(
    for contact: Contact,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Set<String> {
    var probeCache: [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult] = [:]
    var directParseCache: [CallingCodeDirectParseKey: CallingCodeDirectParseResult] = [:]
    return compatibleOverrideRegionCodes(
      for: contact,
      defaultRegionCode: defaultRegionCode,
      phoneNumberUtility: phoneNumberUtility,
      useExplicitPlusProbeCache: true,
      explicitPlusProbeCache: &probeCache,
      callingCodeDirectParseCache: &directParseCache
    )
  }

  static func compatibleOverrideRegionCodes(
    for contact: Contact,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    useExplicitPlusProbeCache: Bool,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult]
  ) -> Set<String> {
    var directParseCache: [CallingCodeDirectParseKey: CallingCodeDirectParseResult] = [:]
    return compatibleOverrideRegionCodes(
      for: contact,
      defaultRegionCode: defaultRegionCode,
      phoneNumberUtility: phoneNumberUtility,
      useExplicitPlusProbeCache: useExplicitPlusProbeCache,
      explicitPlusProbeCache: &explicitPlusProbeCache,
      callingCodeDirectParseCache: &directParseCache
    )
  }

  static func compatibleOverrideRegionCodes(
    for contact: Contact,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    useExplicitPlusProbeCache: Bool,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult],
    callingCodeDirectParseCache: inout [CallingCodeDirectParseKey: CallingCodeDirectParseResult]
  ) -> Set<String> {
    guard
      let prepared = prepareOverrideInput(
        for: contact,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
    else {
      return []
    }

    var compatible: Set<String> = []
    for option in CountryCatalog.allOptions {
      if prepared.isExplicitPlus && option.callingCode != prepared.explicitPlusCallingCode {
        continue
      }

      if makeOverrideCandidate(
        using: prepared,
        option: option,
        defaultRegionCode: defaultRegionCode,
        useExplicitPlusProbeCache: useExplicitPlusProbeCache,
        explicitPlusProbeCache: &explicitPlusProbeCache,
        callingCodeDirectParseCache: &callingCodeDirectParseCache,
        phoneNumberUtility: phoneNumberUtility
      ) != nil {
        compatible.insert(option.regionCode)
      }
    }

    return compatible
  }

  /// Verifies that `parsed` is genuinely valid in `regionCode`, including shared ranges (such as
  /// NANP `800` toll-free in `CA` or `0800` in `JE`/`GG`/`IM`) where `PhoneNumberKit.getRegionCode`
  /// attributes the number to the calling code's primary territory (`US`/`GB`/`RU`).
  static func numberBelongsToTerritory(
    _ parsed: PhoneNumber,
    regionCode: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    preferStoredRegionID: Bool = false
  ) -> Bool {
    let upper = regionCode.uppercased()
    guard let option = CountryCatalog.option(for: upper),
      parsed.countryCode == option.callingCode
    else {
      return false
    }

    let matchedRegion = AddressBookCountryProfile.resolveRegion(
      for: parsed,
      phoneNumberUtility: phoneNumberUtility,
      preferStoredRegionID: preferStoredRegionID
    )
    if matchedRegion == upper {
      return true
    }

    guard let territory = phoneNumberUtility.metadata(for: upper) else {
      return false
    }

    let adjustedNational = parsed.adjustedNationalNumber()
    let rawNational = String(parsed.nationalNumber)
    let descriptors: [MetadataPhoneNumberDesc?] = [
      territory.fixedLine,
      territory.mobile,
      territory.tollFree,
      territory.sharedCost,
      territory.personalNumber,
      territory.voip,
      territory.premiumRate,
      territory.pager,
      territory.uan,
      territory.voicemail,
    ]

    for descriptor in descriptors {
      guard let pattern = descriptor?.nationalNumberPattern, !pattern.isEmpty else {
        continue
      }

      if matchesEntirePattern(pattern, in: adjustedNational) {
        return true
      }

      if adjustedNational != rawNational && matchesEntirePattern(pattern, in: rawNational) {
        return true
      }
    }

    return false
  }

  private static func matchesEntirePattern(_ pattern: String, in text: String) -> Bool {
    guard let regex = cachedRegex(pattern: "^(?:\(pattern))$") else {
      return false
    }

    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    if regex.firstMatch(in: text, options: [], range: range) != nil {
      return true
    } else {
      return false
    }
  }

  // MARK: - Candidate Scoring

  private static func evaluateRegions(
    _ regions: [String],
    sanitizedRaw: String,
    rawDigits: String,
    rawGroups precomputedRawGroups: [Int]? = nil,
    hasLeadingBracketedGroup: Bool,
    swallowedIDDPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil,
    explicitPlusIDDProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult],
    expectedExtension: String,
    contact: Contact,
    defaultRegionCode: String,
    pinnedRegionCodes: Set<String>,
    siblingRegions: Set<String>,
    postalRegions: Set<String>,
    emailTLDByRegion: [String: String],
    scriptRegions: Set<String>,
    profile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> [CountryCodeCandidate] {
    let rawGroups: [Int]
    if let precomputedRawGroups {
      rawGroups = precomputedRawGroups
    } else {
      rawGroups = extractDigitGroupLengths(from: sanitizedRaw)
    }

    let hasFormattingSeparators = rawGroups.count >= 2
    let labelExpectation = classifyPhoneLabel(contact.devicePhoneNumber.label)
    let orgKey = AddressBookCountryProfile.normalizedOrganizationKey(from: contact.deviceContact)
    let familyKey = AddressBookCountryProfile.normalizedFamilyNameKey(from: contact.deviceContact)

    var parsedEntries: [EvaluatedTerritoryEntry] = []
    var hasDirectNationalMatch = false
    var callingCodeDirectParseCache: [CallingCodeDirectParseKey: CallingCodeDirectParseResult] = [:]

    for region in regions {
      guard let option = CountryCatalog.option(for: region) else {
        continue
      }

      guard
        let parseResult = parseForTerritoryOrAlignedEmbeddedCC(
          parseInput: sanitizedRaw,
          rawDigits: rawDigits,
          rawGroups: rawGroups,
          hasLeadingBracketedGroup: hasLeadingBracketedGroup,
          expectedExtension: expectedExtension,
          option: option,
          defaultRegionCode: defaultRegionCode,
          swallowedIDDPrefixCandidates: swallowedIDDPrefixCandidates,
          useExplicitPlusProbeCache: true,
          explicitPlusProbeCache: &explicitPlusIDDProbeCache,
          callingCodeDirectParseCache: &callingCodeDirectParseCache,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        continue
      }

      let parsed = parseResult.parsed
      if (parsed.numberExtension ?? "") != expectedExtension {
        continue
      }

      // Ensure PhoneNumberKit kept this exact territory (or a valid shared range on its metadata)
      // rather than crossing into an out-of-pool shared-calling-code territory.
      guard
        numberBelongsToTerritory(
          parsed,
          regionCode: region,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        )
      else {
        continue
      }

      let subscriberDigits: String
      if let cachedSubscriber = parseResult.subscriberDigits {
        subscriberDigits = cachedSubscriber
      } else if let resolved = resolveUnfabricatedNonPlusSubscriberDigits(
        from: rawDigits,
        for: parsed,
        parseRegionCode: region,
        rawBody: sanitizedRaw,
        hasLeadingBracketedGroup: hasLeadingBracketedGroup,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      ) {
        subscriberDigits = resolved
      } else {
        continue
      }

      guard
        let internationalPreview = validatedInternationalFormat(
          parsed,
          rawSubscriberDigits: subscriberDigits,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        continue
      }

      let alignment = evaluateStrictOverrideParseGroupAlignment(
        parsed,
        option: option,
        rawInput: sanitizedRaw,
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        hasLeadingBracketedGroup: hasLeadingBracketedGroup,
        precomputedStrippedIDD: parseResult.strippedIDDOutcome,
        phoneNumberUtility: phoneNumberUtility
      )
      guard alignment.isAligned else {
        continue
      }

      let didStripEmbeddedCC: Bool
      if let knownEmbedded = parseResult.didStripEmbeddedCC {
        didStripEmbeddedCC = knownEmbedded
      } else if let alignmentEmbedded = alignment.didStripEmbeddedCC {
        didStripEmbeddedCC = alignmentEmbedded
      } else {
        let ccDigits = String(option.callingCode)
        let nationalDigits = parsed.adjustedNationalNumber()
        didStripEmbeddedCC = hasStrippedEmbeddedCallingCode(
          rawDigits: rawDigits,
          ccDigits: ccDigits,
          nationalDigits: nationalDigits,
          callingCode: option.callingCode,
          regionCode: region,
          phoneNumberUtility: phoneNumberUtility
        )
      }

      let didStripIDD = alignment.didStripIDD

      if !didStripEmbeddedCC && !didStripIDD {
        hasDirectNationalMatch = true
      }

      parsedEntries.append(
        EvaluatedTerritoryEntry(
          region: region,
          option: option,
          parsed: parsed,
          subscriberDigits: subscriberDigits,
          internationalPreview: internationalPreview,
          didStripIDD: didStripIDD,
          didStripEmbeddedCC: didStripEmbeddedCC,
          matchesNationalFormat: parseResult.matchesNationalFormat
        )
      )
    }

    var bestByE164: [String: CountryCodeCandidate] = [:]

    for entry in parsedEntries {
      let region = entry.region
      let option = entry.option
      let parsed = entry.parsed

      let e164 = phoneNumberUtility.format(parsed, toType: .e164)
      let internationalPreview = entry.internationalPreview

      var score = 0
      var topReasonWeight = -1
      var topReason = "Matches \(option.localizedName)"

      func recordSignal(weight: Int, reason: String) {
        score += weight
        if weight > topReasonWeight {
          topReasonWeight = weight
          topReason = reason
        }
      }

      // Signal 1: Sibling +CC phone number on the same CNContact (+55)
      if siblingRegions.contains(region) {
        recordSignal(weight: 55, reason: "Contact has +\(option.callingCode) number")
      }

      // Signal 2: Postal address on the same CNContact (+50)
      if postalRegions.contains(region) {
        recordSignal(weight: 50, reason: "Address in \(option.localizedName)")
      }

      // Signal 3: Unicode script / diacritics in contact name or org (+40)
      if scriptRegions.contains(region) {
        recordSignal(weight: 40, reason: "\(option.localizedName) name script")
      }

      // Signal 4: Non-generic email ccTLD (+35)
      if let matchedEmailTLD = emailTLDByRegion[region] {
        recordSignal(weight: 35, reason: ".\(matchedEmailTLD) email domain")
      }

      // Signal 5: Raw national digit-grouping & punctuation template match (+35)
      if hasFormattingSeparators {
        let isNationalFormatMatch: Bool
        if let cachedMatch = entry.matchesNationalFormat {
          isNationalFormatMatch = cachedMatch
        } else {
          let nationalFormatted = phoneNumberUtility.format(parsed, toType: .national)
          isNationalFormatMatch = rawGroupingMatchesNationalFormat(
            rawGroups: rawGroups,
            nationalFormatted: nationalFormatted
          )
        }

        if isNationalFormatMatch {
          recordSignal(weight: 35, reason: "Matches \(option.regionCode) number format")
        }
      }

      // Embedded calling-code digits without '+' (e.g. "919727072587" for IN +91). Never award
      // when explicit grouping splits the calling code inside a wider leading group (e.g. "(659)")
      // or when an ungrouped number also matches another active country's full national length.
      let ccDigits = String(option.callingCode)
      let nationalDigits = parsed.adjustedNationalNumber()
      let isEmbeddedCC = entry.didStripEmbeddedCC
      let allowsEmbeddedCCSignal: Bool
      if hasFormattingSeparators {
        if rawGroups.first == ccDigits.count {
          allowsEmbeddedCCSignal = true
        } else {
          allowsEmbeddedCCSignal = false
        }
      } else if hasDirectNationalMatch {
        allowsEmbeddedCCSignal = false
      } else {
        allowsEmbeddedCCSignal = true
      }

      if isEmbeddedCC && allowsEmbeddedCCSignal {
        recordSignal(weight: 28, reason: "Includes +\(ccDigits) country code")
      }

      // Signal 6: Number type vs. phone label & mobile specificity (+18)
      let isMobileType = (parsed.type == .mobile || parsed.type == .fixedOrMobile)
      if labelExpectation == .mobile && isMobileType {
        recordSignal(weight: 18, reason: "Valid \(option.regionCode) mobile")
      } else if labelExpectation == .landline && (parsed.type == .fixedLine || parsed.type == .fixedOrMobile) {
        recordSignal(weight: 12, reason: "Valid \(option.regionCode) landline")
      } else if isMobileType {
        recordSignal(weight: 10, reason: "Valid \(option.regionCode) mobile")
      }

      // Signal 7: Address-book area-code / mobile-circle prefix & org/surname affinity (+28 / +16)
      let prefixMatches = prefixAffinityCount(
        nationalDigits: nationalDigits,
        region: region,
        profile: profile
      )
      if prefixMatches >= 2 {
        let weight: Int
        if region == defaultRegionCode {
          weight = 25
        } else {
          weight = 33
        }

        let prefixSample = String(nationalDigits.prefix(3))
        recordSignal(weight: weight, reason: "Matches your \(prefixSample) contacts")
      } else if prefixMatches == 1 {
        recordSignal(weight: 14, reason: "Matches existing +\(option.callingCode) contact")
      }

      if let orgKey, dominantRegion(in: profile.organizationRegions[orgKey]) == region {
        recordSignal(weight: 18, reason: "Same organization uses +\(option.callingCode)")
      } else if let familyKey, dominantRegion(in: profile.familyNameRegions[familyKey]) == region {
        recordSignal(weight: 15, reason: "Family contacts use +\(option.callingCode)")
      }

      // Signal 8: Default country & pool frequency tie-breaker (deliberately small so genuine
      // two-country collisions stay in Needs Review unless real evidence breaks the tie!)
      if region == defaultRegionCode {
        recordSignal(weight: 8, reason: "Default country (\(option.regionCode))")
      } else if pinnedRegionCodes.contains(region) || (profile.regionCounts[region] ?? 0) > 0 {
        recordSignal(weight: 4, reason: "Active country (\(option.regionCode))")
      }

      let candidate = CountryCodeCandidate(
        regionCode: region,
        callingCode: option.callingCode,
        parsedPhoneNumber: parsed,
        e164: e164,
        internationalPreview: internationalPreview,
        score: score,
        reason: topReason
      )

      if let existing = bestByE164[e164] {
        // Keep the higher-scored territory (preferring defaultRegionCode on exact ties, e.g. US over CA).
        if candidate.score > existing.score
          || (candidate.score == existing.score && candidate.regionCode == defaultRegionCode)
        {
          bestByE164[e164] = candidate
        }
      } else {
        bestByE164[e164] = candidate
      }
    }

    var sorted = Array(bestByE164.values)
    sorted.sort { lhs, rhs in
      if lhs.score != rhs.score {
        return lhs.score > rhs.score
      }

      if lhs.regionCode == defaultRegionCode {
        return true
      }

      if rhs.regionCode == defaultRegionCode {
        return false
      }

      return lhs.regionCode < rhs.regionCode
    }

    // Upgrade single-candidate reason clarity when a non-default country won by strict elimination!
    if sorted.count == 1, let only = sorted.first, only.regionCode != defaultRegionCode {
      let name = CountryCatalog.localizedName(for: only.regionCode)
      let reason: String
      if only.score <= 22 {
        reason = "Valid only in \(name)"
      } else {
        reason = only.reason
      }

      sorted[0] = CountryCodeCandidate(
        regionCode: only.regionCode,
        callingCode: only.callingCode,
        parsedPhoneNumber: only.parsedPhoneNumber,
        e164: only.e164,
        internationalPreview: only.internationalPreview,
        score: only.score,
        reason: reason
      )
    }

    return sorted
  }

  private static func buildResolution(
    from sortedCandidates: [CountryCodeCandidate],
    forceNeedsReview: Bool
  ) -> CountryCodeResolution? {
    guard let best = sortedCandidates.first else {
      return nil
    }

    let topAlternatives = Array(sortedCandidates.prefix(3))
    if forceNeedsReview {
      return CountryCodeResolution(
        selectedCandidate: best,
        candidates: topAlternatives,
        confidence: .needsReview
      )
    }

    if sortedCandidates.count == 1 {
      return CountryCodeResolution(
        selectedCandidate: best,
        candidates: topAlternatives,
        confidence: .high
      )
    }

    let runnerUp = sortedCandidates[1]
    let margin = best.score - runnerUp.score
    if margin >= highConfidenceMargin {
      return CountryCodeResolution(
        selectedCandidate: best,
        candidates: topAlternatives,
        confidence: .high
      )
    } else {
      return CountryCodeResolution(
        selectedCandidate: best,
        candidates: topAlternatives,
        confidence: .needsReview
      )
    }
  }

  // MARK: - Out-of-Pool & Special-Case Helpers

  private static func deduplicateCandidatesPreservingOrder(
    _ candidates: [CountryCodeCandidate]
  ) -> [CountryCodeCandidate] {
    var seenE164: Set<String> = []
    var result: [CountryCodeCandidate] = []
    for candidate in candidates {
      if !seenE164.contains(candidate.e164) {
        seenE164.insert(candidate.e164)
        result.append(candidate)
      }
    }

    return result
  }

  static func effectivePostIDDDigitCountForDiagnosis(
    sanitized: String,
    rawBody: String,
    rawDigits: String,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Int {
    guard
      !rawDigits.isEmpty,
      !hasExplicitPlusPrefix(sanitized),
      !hasLeadingParenthesizedOrBracketedGroup(rawBody)
    else {
      return rawDigits.count
    }

    let rawGroups = extractDigitGroupLengths(from: rawBody)
    if rawDigits.hasPrefix("00") && !rawDigits.hasPrefix("000") {
      for prefixLen in [5, 4, 3] {
        guard rawDigits.count > prefixLen else {
          continue
        }

        if rawGroups.count <= 1 || rawGroups.first == prefixLen {
          let prefix = String(rawDigits.prefix(prefixLen))
          if knownZeroZeroCarrierIDDPrefixes.contains(prefix) {
            let postIDD = String(rawDigits.dropFirst(prefixLen))
            if !postIDD.hasPrefix("0") {
              return postIDD.count
            }
          }
        }
      }

      if rawDigits.count > 2, rawGroups.count <= 1 || rawGroups.first == 2 {
        let postIDD = String(rawDigits.dropFirst(2))
        if !postIDD.hasPrefix("0") {
          return postIDD.count
        }
      }
    }

    let matches = candidateNonZeroZeroOrTripleZeroIDDPrefixes(
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      minPostIDDDigits: 1,
      defaultRegionCode: defaultRegionCode,
      phoneNumberUtility: phoneNumberUtility
    )
    for match in matches {
      let postIDD = String(rawDigits.dropFirst(match.prefix.count))
      if !postIDD.hasPrefix("0") {
        return postIDD.count
      }
    }

    return rawDigits.count
  }

  private static func resolveZeroZeroIDDPrefix(
    rawDigits: String,
    rawGroups: [Int],
    extensionSuffix: String,
    defaultRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> CountryCodeResolution? {
    let defaultPattern = phoneNumberUtility.metadata(for: defaultRegionCode)?.internationalPrefix
    let defaultAllowsPlain00: Bool
    if let defaultPattern, !defaultPattern.isEmpty {
      defaultAllowsPlain00 = matchesEntirePattern(defaultPattern, in: "00")
    } else {
      defaultAllowsPlain00 = false
    }

    let afterPlain00 = String(rawDigits.dropFirst(2))
    var alignedPlainCandidate: CountryCodeCandidate?
    if afterPlain00.count >= 7 && afterPlain00.count <= 15 && !afterPlain00.hasPrefix("0") {
      let plain00Plus = "+" + afterPlain00 + extensionSuffix
      if let plainCandidate = makeDirectPlusCandidate(
        plusString: plain00Plus,
        reason: "International 00 prefix",
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      ) {
        let plainCCLen = String(plainCandidate.callingCode).count
        if isPlainZeroZeroOverrideGroupAligned(ccLength: plainCCLen, rawGroups: rawGroups) {
          alignedPlainCandidate = plainCandidate
        }
      }
    }

    var defaultLongIDDLength: Int?
    if let defaultPattern, !defaultPattern.isEmpty,
      let regex = cachedRegex(pattern: "^(?:\(defaultPattern))")
    {
      let range = NSRange(rawDigits.startIndex..<rawDigits.endIndex, in: rawDigits)
      if let match = regex.firstMatch(in: rawDigits, options: [], range: range),
        match.range.length >= 3,
        rawDigits.count - match.range.length >= 7,
        rawDigits.count - match.range.length <= 15,
        rawGroups.count <= 1 || rawGroups.first == match.range.length
      {
        defaultLongIDDLength = match.range.length
      }
    }

    if let longLen = defaultLongIDDLength {
      let prefixDigits = String(rawDigits.prefix(longLen))
      let longPlus = "+" + String(rawDigits.dropFirst(longLen)) + extensionSuffix
      if let longCandidate = makeDirectPlusCandidate(
        plusString: longPlus,
        reason: "International \(prefixDigits) prefix",
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      ),
        isCallingCodeAlignedAfterLeadingIDDGroup(longCandidate, rawGroups: rawGroups)
      {
        let shouldComparePlain00: Bool
        if defaultAllowsPlain00 {
          shouldComparePlain00 = true
        } else if let alignedPlainCandidate {
          shouldComparePlain00 = isPlainZeroZeroNationalGroupingAligned(
            alignedPlainCandidate,
            rawGroups: rawGroups,
            phoneNumberUtility: phoneNumberUtility
          )
        } else {
          shouldComparePlain00 = false
        }

        if shouldComparePlain00,
          let alignedPlainCandidate,
          alignedPlainCandidate.e164 != longCandidate.e164
        {
          let combined = deduplicateCandidatesPreservingOrder(
            [longCandidate, alignedPlainCandidate]
          )
          return buildResolution(from: combined, forceNeedsReview: true)
        }

        return CountryCodeResolution(
          selectedCandidate: longCandidate,
          candidates: [longCandidate],
          confidence: .high
        )
      }
    }

    // When explicit digit grouping starts with a 3- to 5-digit "00X"/"00XX"/"00XXX" prefix (such
    // as "001 65 9234 5678", "002 66 2 212 3456", or "0011 65 9234 5678"), check whether that full
    // leading group is a genuine carrier IDD prefix defined in PhoneNumberKit's metadata whose
    // parsed calling code aligns with post-IDD digit groups.
    if rawGroups.count >= 2,
      let firstGroupLen = rawGroups.first,
      firstGroupLen > 2,
      firstGroupLen != defaultLongIDDLength
    {
      var leadingGroupIDDCandidate: CountryCodeCandidate?
      if firstGroupLen >= 3
        && firstGroupLen <= 5
        && rawDigits.count - firstGroupLen >= 7
        && rawDigits.count - firstGroupLen <= 15
      {
        let leadingPrefix = String(rawDigits.prefix(firstGroupLen))
        if knownZeroZeroCarrierIDDPrefixes.contains(leadingPrefix) {
          let groupPlus = "+" + String(rawDigits.dropFirst(firstGroupLen)) + extensionSuffix
          if let candidate = makeDirectPlusCandidate(
            plusString: groupPlus,
            reason: "International \(leadingPrefix) prefix",
            defaultRegionCode: defaultRegionCode,
            phoneNumberUtility: phoneNumberUtility
          ),
            isCallingCodeAlignedAfterLeadingIDDGroup(candidate, rawGroups: rawGroups)
          {
            leadingGroupIDDCandidate = candidate
          }
        }
      }

      if let leadingGroupIDDCandidate, let alignedPlainCandidate {
        if leadingGroupIDDCandidate.e164 == alignedPlainCandidate.e164 {
          return CountryCodeResolution(
            selectedCandidate: alignedPlainCandidate,
            candidates: [alignedPlainCandidate],
            confidence: .high
          )
        }

        let plainGroupingAligned = isPlainZeroZeroNationalGroupingAligned(
          alignedPlainCandidate,
          rawGroups: rawGroups,
          phoneNumberUtility: phoneNumberUtility
        )
        let orderedCandidates: [CountryCodeCandidate]
        if plainGroupingAligned {
          orderedCandidates = [alignedPlainCandidate, leadingGroupIDDCandidate]
        } else {
          orderedCandidates = [leadingGroupIDDCandidate, alignedPlainCandidate]
        }

        let combined = deduplicateCandidatesPreservingOrder(orderedCandidates)
        return buildResolution(from: combined, forceNeedsReview: true)
      }

      if let alignedPlainCandidate {
        return CountryCodeResolution(
          selectedCandidate: alignedPlainCandidate,
          candidates: [alignedPlainCandidate],
          confidence: .high
        )
      }

      if let leadingGroupIDDCandidate {
        return buildResolution(from: [leadingGroupIDDCandidate], forceNeedsReview: true)
      }

      return nil
    }

    guard let alignedPlainCandidate else {
      return nil
    }

    return CountryCodeResolution(
      selectedCandidate: alignedPlainCandidate,
      candidates: [alignedPlainCandidate],
      confidence: .high
    )
  }

  /// Precomputed set of >= 3-digit `00...` (excluding `000...`) carrier international exit
  /// prefixes defined by at least one territory's `internationalPrefix` in `PhoneNumberKit`'s
  /// bundled metadata.
  static let knownZeroZeroCarrierIDDPrefixes: Set<String> = buildKnownZeroZeroCarrierIDDPrefixes()

  private static func buildKnownZeroZeroCarrierIDDPrefixes() -> Set<String> {
    let utility = Contact.sharedPhoneNumberUtility
    var uniquePatterns: Set<String> = []
    for option in CountryCatalog.allOptions {
      if let pattern = utility.metadata(for: option.regionCode)?.internationalPrefix,
        !pattern.isEmpty,
        pattern != "00",
        pattern != "011",
        pattern != "810",
        pattern != "010",
        pattern != "119",
        pattern != "0",
        pattern != "000"
      {
        uniquePatterns.insert(pattern)
      }
    }

    var compiledRegexes: [NSRegularExpression] = []
    for pattern in uniquePatterns {
      if let regex = cachedRegex(pattern: "^(?:\(pattern))$") {
        compiledRegexes.append(regex)
      }
    }

    var prefixes: Set<String> = []
    var candidatePrefixes: [String] = []
    for d3 in 1...9 {
      candidatePrefixes.append("00\(d3)")
    }

    for n4 in 10...99 {
      candidatePrefixes.append("00\(n4)")
    }

    for n5 in 100...999 {
      candidatePrefixes.append("00\(n5)")
    }

    for candidate in candidatePrefixes {
      let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
      for regex in compiledRegexes {
        if regex.firstMatch(in: candidate, options: [], range: range) != nil {
          prefixes.insert(candidate)
          break
        }
      }
    }

    return prefixes
  }

  private struct NonZeroZeroIDDMatch {
    let prefix: String
    let candidate: CountryCodeCandidate
    let isOwnedByDefaultRegion: Bool
  }

  private static func isDefaultRegionOwnedNonZeroZeroIDDPrefix(
    _ prefix: String,
    allowsTripleZero: Bool,
    internationalPrefixRegex: NSRegularExpression
  ) -> Bool {
    if prefix.hasPrefix("00") && prefix != "000" {
      return false
    }

    if prefix == "000" && !allowsTripleZero {
      return false
    }

    let range = NSRange(prefix.startIndex..<prefix.endIndex, in: prefix)
    if internationalPrefixRegex.firstMatch(in: prefix, options: [], range: range) != nil {
      return true
    } else {
      return false
    }
  }

  static func candidateNonZeroZeroOrTripleZeroIDDPrefixes(
    rawDigits: String,
    rawGroups: [Int],
    minPostIDDDigits: Int,
    defaultRegionCode: String?,
    phoneNumberUtility: PhoneNumberUtility
  ) -> [(prefix: String, isOwnedByDefaultRegion: Bool)] {
    guard rawDigits.count > minPostIDDDigits else {
      return []
    }

    var matches: [(prefix: String, isOwnedByDefaultRegion: Bool)] = []
    var seenPrefixes: Set<String> = []

    let maxDefaultLen = min(8, rawDigits.count - minPostIDDDigits)
    if maxDefaultLen >= 2, let defaultRegionCode {
      let upperDefault = defaultRegionCode.uppercased()
      if !upperDefault.isEmpty,
        CountryCatalog.option(for: upperDefault) != nil,
        let pattern = phoneNumberUtility.metadata(for: upperDefault)?.internationalPrefix,
        !pattern.isEmpty,
        let internationalPrefixRegex = cachedRegex(pattern: "^(?:\(pattern))$")
      {
        let allowsTripleZero =
          upperDefault == "KE" || upperDefault == "TZ" || upperDefault == "UG"
        let hasMultipleGroups = rawGroups.count >= 2
        let firstGroupLength = rawGroups.first
        for iddLen in stride(from: maxDefaultLen, through: 2, by: -1) {
          if iddLen == 2 {
            guard hasMultipleGroups && firstGroupLength == 2 else {
              continue
            }
          } else if hasMultipleGroups && firstGroupLength != iddLen {
            continue
          }

          let prefix = String(rawDigits.prefix(iddLen))
          if isDefaultRegionOwnedNonZeroZeroIDDPrefix(
            prefix,
            allowsTripleZero: allowsTripleZero,
            internationalPrefixRegex: internationalPrefixRegex
          ),
            !seenPrefixes.contains(prefix)
          {
            seenPrefixes.insert(prefix)
            matches.append((prefix: prefix, isOwnedByDefaultRegion: true))
          }
        }
      }
    }

    let maxFallbackLen = min(5, rawDigits.count - minPostIDDDigits)
    if maxFallbackLen >= 3 && rawGroups.count >= 3 {
      for iddLen in stride(from: maxFallbackLen, through: 3, by: -1) {
        guard rawGroups.first == iddLen else {
          continue
        }

        let prefix = String(rawDigits.prefix(iddLen))
        if recognizedNonZeroZeroFallbackIDDPrefixes.contains(prefix)
          && !seenPrefixes.contains(prefix)
        {
          seenPrefixes.insert(prefix)
          matches.append((prefix: prefix, isOwnedByDefaultRegion: false))
        }
      }
    }

    return matches
  }

  private static func detectNonZeroZeroIDDMatch(
    rawDigits: String,
    rawGroups: [Int],
    extensionSuffix: String,
    defaultRegionCode: String,
    hasLeadingBracketedGroup: Bool,
    precomputedPrefixCandidates: [(prefix: String, isOwnedByDefaultRegion: Bool)]? = nil,
    phoneNumberUtility: PhoneNumberUtility
  ) -> NonZeroZeroIDDMatch? {
    guard !hasLeadingBracketedGroup && rawDigits.count >= 9 else {
      return nil
    }

    let prefixCandidates: [(prefix: String, isOwnedByDefaultRegion: Bool)]
    if let precomputedPrefixCandidates {
      prefixCandidates = precomputedPrefixCandidates
    } else {
      prefixCandidates = candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        minPostIDDDigits: 7,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
    }

    for prefixCandidate in prefixCandidates {
      let afterIDD = String(rawDigits.dropFirst(prefixCandidate.prefix.count))
      guard
        afterIDD.count >= 7 && afterIDD.count <= 15 && !afterIDD.hasPrefix("0")
      else {
        continue
      }

      let requiresExplicitGroup: Bool
      if prefixCandidate.isOwnedByDefaultRegion {
        requiresExplicitGroup = false
      } else {
        requiresExplicitGroup = true
      }

      if let candidate = makeDirectPlusCandidate(
        plusString: "+" + afterIDD + extensionSuffix,
        reason: "International \(prefixCandidate.prefix) prefix",
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      ),
        isCallingCodeAlignedAfterLeadingIDDGroup(
          candidate,
          rawGroups: rawGroups,
          requiresExplicitCallingCodeGroup: requiresExplicitGroup
        )
      {
        return NonZeroZeroIDDMatch(
          prefix: prefixCandidate.prefix,
          candidate: candidate,
          isOwnedByDefaultRegion: prefixCandidate.isOwnedByDefaultRegion
        )
      }
    }

    return nil
  }

  static func filterCompetingIDDCandidates(
    _ candidates: [CountryCodeCandidate],
    excluding iddCandidate: CountryCodeCandidate
  ) -> [CountryCodeCandidate] {
    return deduplicateCandidatesPreservingOrder(candidates).filter { candidate in
      if candidate.e164 == iddCandidate.e164 {
        return false
      } else {
        return true
      }
    }
  }

  private static func isGenuineDomesticCandidateCompetingWithIDD(
    _ candidate: CountryCodeCandidate,
    iddMatch: NonZeroZeroIDDMatch,
    defaultRegionCode: String,
    rawDigits: String,
    rawGroups: [Int],
    phoneNumberUtility: PhoneNumberUtility
  ) -> Bool {
    let iddCCDigits = String(iddMatch.candidate.callingCode)
    let nationalFormatted = phoneNumberUtility.format(
      candidate.parsedPhoneNumber,
      toType: .national
    )
    let matchesNationalFormat = rawGroupingMatchesNationalFormat(
      rawGroups: rawGroups,
      nationalFormatted: nationalFormatted
    )

    if candidate.callingCode == iddMatch.candidate.callingCode
      && !matchesNationalFormat
      && rawDigits.hasPrefix(iddMatch.prefix + iddCCDigits)
      && (rawGroups.count < 3 || rawGroups[1] == iddCCDigits.count)
    {
      return false
    }

    if rawGroups.count >= 3
      && rawGroups.first == iddMatch.prefix.count
      && rawGroups[1] == iddCCDigits.count
      && !matchesNationalFormat
      && candidate.parsedPhoneNumber.type != .mobile
    {
      if candidate.regionCode == defaultRegionCode {
        let secondGroupDigits = String(
          rawDigits.dropFirst(iddMatch.prefix.count).prefix(rawGroups[1])
        )
        if secondGroupDigits != iddCCDigits {
          return true
        }
      }

      return false
    }

    return true
  }

  private static func shouldForceNeedsReviewForExplicitIDDPrefix(
    poolCandidates: [CountryCodeCandidate],
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool,
    phoneNumberUtility: PhoneNumberUtility
  ) -> Bool {
    guard
      !hasLeadingBracketedGroup,
      rawGroups.count >= 2,
      let firstGroupLen = rawGroups.first,
      firstGroupLen >= 3,
      firstGroupLen <= 5
    else {
      return false
    }

    let leadingPrefix = String(rawDigits.prefix(firstGroupLen))
    let isKnownCarrierZeroZero = knownZeroZeroCarrierIDDPrefixes.contains(leadingPrefix)
    let isFallbackNonZeroZero = recognizedNonZeroZeroFallbackIDDPrefixes.contains(leadingPrefix)
    guard (isKnownCarrierZeroZero || isFallbackNonZeroZero), leadingPrefix != "011" else {
      return false
    }

    if !isKnownCarrierZeroZero {
      guard rawGroups.count >= 3 && rawGroups[1] >= 1 && rawGroups[1] <= 3 else {
        return false
      }
    }

    let hasGenuineMatch = poolCandidates.contains { candidate in
      if String(candidate.callingCode) == leadingPrefix {
        return true
      }

      let nationalFormatted = phoneNumberUtility.format(
        candidate.parsedPhoneNumber,
        toType: .national
      )
      return rawGroupingMatchesNationalFormat(
        rawGroups: rawGroups,
        nationalFormatted: nationalFormatted
      )
    }

    if hasGenuineMatch {
      return false
    } else {
      return true
    }
  }

  static func buildSwallowedIDDPrefixCandidates(
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool,
    nonZeroZeroMatches: [(prefix: String, isOwnedByDefaultRegion: Bool)]
  ) -> [(prefix: String, isKnownCarrierOrOwned: Bool)] {
    guard !hasLeadingBracketedGroup else {
      return []
    }

    var knownCarrierPrefix: String?
    if rawGroups.count >= 2,
      let firstGroupLen = rawGroups.first,
      firstGroupLen >= 3,
      firstGroupLen <= maxKnownZeroZeroCarrierIDDPrefixLength,
      rawDigits.count - firstGroupLen >= 7
    {
      let leading = String(rawDigits.prefix(firstGroupLen))
      if knownZeroZeroCarrierIDDPrefixes.contains(leading) {
        knownCarrierPrefix = leading
      }
    }

    guard let knownCarrierPrefix else {
      if nonZeroZeroMatches.isEmpty {
        return []
      }

      return nonZeroZeroMatches.map { match in
        return (prefix: match.prefix, isKnownCarrierOrOwned: match.isOwnedByDefaultRegion)
      }
    }

    var prefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)] = [
      (prefix: knownCarrierPrefix, isKnownCarrierOrOwned: true),
    ]
    for match in nonZeroZeroMatches {
      if match.prefix != knownCarrierPrefix {
        prefixCandidates.append(
          (prefix: match.prefix, isKnownCarrierOrOwned: match.isOwnedByDefaultRegion)
        )
      }
    }

    return prefixCandidates
  }

  enum StrippedIDDPrefixOutcome: Equatable {
    case notComputed
    case none
    case stripped(String)
  }

  /// Composite cache key isolating untyped (`ignoreType: true`) IDD probes from strict
  /// (`ignoreType: false`) swallowed-IDD probes so shared dictionaries cannot collide.
  struct ExplicitPlusIDDProbeKey: Hashable {
    let prefix: String
    let ignoreType: Bool
  }

  struct ExplicitPlusIDDProbeResult {
    let parsed: PhoneNumber
    let isValid: Bool
    let extractedCallingCode: UInt64
    let didFailParse: Bool

    init(
      parsed: PhoneNumber,
      isValid: Bool,
      extractedCallingCode: UInt64? = nil,
      didFailParse: Bool = false
    ) {
      self.parsed = parsed
      self.isValid = isValid
      self.extractedCallingCode = extractedCallingCode ?? parsed.countryCode
      self.didFailParse = didFailParse
    }
  }

  /// Composite cache key isolating direct `"+"` calling-code parses across `ignoreType: true`
  /// and `ignoreType: false` while keying on the `MetadataTerritory` fields consulted by
  /// `PhoneNumberKit/ParseManager.parse` before region-code resolution.
  struct CallingCodeDirectParseKey: Hashable {
    let plusString: String
    let callingCode: UInt64
    let ignoreType: Bool
    let nationalPrefixForParsing: String?
    let nationalPrefixTransformRule: String?
    let nationalNumberPattern: String?
  }

  /// Cached outcome of a calling-code-scoped direct `"+"` parse.
  struct CallingCodeDirectParseResult {
    let parsed: PhoneNumber?
    let extractedCallingCode: UInt64
  }

  static func parseDirectPlusWithCallingCodeCache(
    plusString: String,
    rawDigitsAfterPlus: String,
    regionCode: String,
    ignoreType: Bool,
    useCache: Bool = true,
    cache: inout [CallingCodeDirectParseKey: CallingCodeDirectParseResult],
    phoneNumberUtility: PhoneNumberUtility
  ) -> PhoneNumber? {
    let metadata: MetadataTerritory?
    if useCache {
      metadata = phoneNumberUtility.metadata(for: regionCode)
    } else {
      metadata = nil
    }

    let cacheKey: CallingCodeDirectParseKey?
    if let metadata,
      metadata.internationalPrefix != nil,
      rawDigitsAfterPlus.count > 2,
      !rawDigitsAfterPlus.hasPrefix("0")
    {
      cacheKey = CallingCodeDirectParseKey(
        plusString: plusString,
        callingCode: metadata.countryCode,
        ignoreType: ignoreType,
        nationalPrefixForParsing: metadata.nationalPrefixForParsing,
        nationalPrefixTransformRule: metadata.nationalPrefixTransformRule,
        nationalNumberPattern: metadata.generalDesc?.nationalNumberPattern
      )
    } else {
      cacheKey = nil
    }

    if let cacheKey, let cached = cache[cacheKey] {
      return cached.parsed
    }

    guard
      let parsed = try? phoneNumberUtility.parse(
        plusString,
        withRegion: regionCode,
        ignoreType: ignoreType
      )
    else {
      if let cacheKey,
        let metadata,
        let extractedCC = extractPotentialCallingCode(
          rawDigitsAfterPlus,
          phoneNumberUtility: phoneNumberUtility
        ),
        extractedCC != metadata.countryCode
      {
        cache[cacheKey] = CallingCodeDirectParseResult(
          parsed: nil,
          extractedCallingCode: extractedCC
        )
      }

      return nil
    }

    if let cacheKey, let metadata {
      if parsed.countryCode != metadata.countryCode {
        cache[cacheKey] = CallingCodeDirectParseResult(
          parsed: parsed,
          extractedCallingCode: parsed.countryCode
        )
      } else if !ignoreType,
        phoneNumberUtility.getRegionCode(of: parsed) == parsed.regionID
      {
        cache[cacheKey] = CallingCodeDirectParseResult(
          parsed: parsed,
          extractedCallingCode: parsed.countryCode
        )
      }
    }

    return parsed
  }

  /// Mirrors `PhoneNumberParser.extractPotentialCountryCode` for pure ASCII digit strings that do
  /// not begin with `"0"`, returning the first matching 1–3 digit ITU calling code or `nil`.
  private static func extractPotentialCallingCode(
    _ digits: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> UInt64? {
    let utf8 = digits.utf8
    guard let first = utf8.first, first >= 49 && first <= 57 else {
      return nil
    }

    let maxLen = min(3, utf8.count)
    var code: UInt64 = 0
    var index = utf8.startIndex
    for _ in 0..<maxLen {
      let byte = utf8[index]
      guard byte >= 48 && byte <= 57 else {
        return nil
      }

      code = code * 10 + UInt64(byte - 48)
      if phoneNumberUtility.metadata(forCode: code) != nil {
        return code
      }

      index = utf8.index(after: index)
    }

    return nil
  }

  static func isSwallowedExplicitRecognizedIDD(
    _ parsed: PhoneNumber,
    regionCode: String,
    rawInput: String,
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool? = nil,
    defaultRegionCode: String? = nil,
    precomputedPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil,
    phoneNumberUtility: PhoneNumberUtility
  ) -> Bool {
    var unusedCache: [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult] = [:]
    var unusedStrippedIDD: StrippedIDDPrefixOutcome = .notComputed
    var unusedMatchesNationalFormat: Bool?
    return checkSwallowedExplicitRecognizedIDD(
      parsed,
      regionCode: regionCode,
      rawInput: rawInput,
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      defaultRegionCode: defaultRegionCode,
      precomputedPrefixCandidates: precomputedPrefixCandidates,
      phoneNumberUtility: phoneNumberUtility,
      useExplicitPlusProbeCache: false,
      explicitPlusProbeCache: &unusedCache,
      strippedIDDOutcome: &unusedStrippedIDD,
      matchesNationalFormatOutcome: &unusedMatchesNationalFormat
    )
  }

  static func isSwallowedExplicitRecognizedIDD(
    _ parsed: PhoneNumber,
    regionCode: String,
    rawInput: String,
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool? = nil,
    defaultRegionCode: String? = nil,
    precomputedPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil,
    phoneNumberUtility: PhoneNumberUtility,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult]
  ) -> Bool {
    var unusedStrippedIDD: StrippedIDDPrefixOutcome = .notComputed
    var unusedMatchesNationalFormat: Bool?
    return checkSwallowedExplicitRecognizedIDD(
      parsed,
      regionCode: regionCode,
      rawInput: rawInput,
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      defaultRegionCode: defaultRegionCode,
      precomputedPrefixCandidates: precomputedPrefixCandidates,
      phoneNumberUtility: phoneNumberUtility,
      useExplicitPlusProbeCache: true,
      explicitPlusProbeCache: &explicitPlusProbeCache,
      strippedIDDOutcome: &unusedStrippedIDD,
      matchesNationalFormatOutcome: &unusedMatchesNationalFormat
    )
  }

  private static func checkSwallowedExplicitRecognizedIDD(
    _ parsed: PhoneNumber,
    regionCode: String,
    rawInput: String,
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool? = nil,
    defaultRegionCode: String? = nil,
    precomputedPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil,
    phoneNumberUtility: PhoneNumberUtility,
    useExplicitPlusProbeCache: Bool,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult],
    strippedIDDOutcome: inout StrippedIDDPrefixOutcome,
    matchesNationalFormatOutcome: inout Bool?
  ) -> Bool {
    let resolvedHasLeadingBracketedGroup: Bool
    if let hasLeadingBracketedGroup {
      resolvedHasLeadingBracketedGroup = hasLeadingBracketedGroup
    } else {
      resolvedHasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(rawInput)
    }

    guard !resolvedHasLeadingBracketedGroup else {
      return false
    }

    let prefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]
    if let precomputedPrefixCandidates {
      prefixCandidates = precomputedPrefixCandidates
    } else {
      let nonZeroZeroMatches = candidateNonZeroZeroOrTripleZeroIDDPrefixes(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        minPostIDDDigits: 7,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
      prefixCandidates = buildSwallowedIDDPrefixCandidates(
        rawDigits: rawDigits,
        rawGroups: rawGroups,
        hasLeadingBracketedGroup: resolvedHasLeadingBracketedGroup,
        nonZeroZeroMatches: nonZeroZeroMatches
      )
    }

    guard !prefixCandidates.isEmpty else {
      return false
    }

    let ccDigits = String(parsed.countryCode)
    let nationalDigits = parsed.adjustedNationalNumber()
    if let matchedIDDPrefix = strippedIDDPrefix(
      from: rawDigits,
      ccDigits: ccDigits,
      nationalDigits: nationalDigits,
      callingCode: parsed.countryCode,
      regionCode: regionCode,
      phoneNumberUtility: phoneNumberUtility
    ) {
      strippedIDDOutcome = .stripped(matchedIDDPrefix)
      return false
    } else {
      strippedIDDOutcome = .none
    }

    let nationalFormatted = phoneNumberUtility.format(parsed, toType: .national)
    let matchesNationalFormat = rawGroupingMatchesNationalFormat(
      rawGroups: rawGroups,
      nationalFormatted: nationalFormatted
    )
    matchesNationalFormatOutcome = matchesNationalFormat

    // In ParseManager.parse("+" + afterIDD, withRegion: regionCode), the result is independent of
    // regionCode when afterIDD.count > 2 (minLengthForNSN), region metadata defines an
    // internationalPrefix, and the extracted calling code differs from the region's calling code.
    let regionMetadata: MetadataTerritory?
    if useExplicitPlusProbeCache {
      regionMetadata = phoneNumberUtility.metadata(for: regionCode)
    } else {
      regionMetadata = nil
    }

    for candidate in prefixCandidates {
      if rawGroups.count >= 3 && (rawGroups[1] < 1 || rawGroups[1] > 3) {
        continue
      }

      if !candidate.isKnownCarrierOrOwned && rawGroups.count < 3 {
        continue
      }

      let afterIDD = String(rawDigits.dropFirst(candidate.prefix.count))
      guard !afterIDD.hasPrefix("0") else {
        continue
      }

      let canCacheProbe: Bool
      if useExplicitPlusProbeCache,
        regionMetadata?.internationalPrefix != nil,
        afterIDD.count > 2
      {
        canCacheProbe = true
      } else {
        canCacheProbe = false
      }

      let cacheKey = ExplicitPlusIDDProbeKey(prefix: candidate.prefix, ignoreType: false)
      let intlParsed: PhoneNumber
      let isValid: Bool
      if canCacheProbe,
        let cached = explicitPlusProbeCache[cacheKey],
        let regionCallingCode = regionMetadata?.countryCode,
        regionCallingCode != cached.extractedCallingCode
      {
        if cached.didFailParse {
          continue
        }

        intlParsed = cached.parsed
        isValid = cached.isValid
      } else {
        let plusString = "+" + afterIDD
        guard
          let parsedCandidate = try? phoneNumberUtility.parse(
            plusString,
            withRegion: regionCode,
            ignoreType: false
          )
        else {
          if canCacheProbe,
            let regionCallingCode = regionMetadata?.countryCode,
            let extractedCC = extractPotentialCallingCode(
              afterIDD,
              phoneNumberUtility: phoneNumberUtility
            ),
            regionCallingCode != extractedCC
          {
            explicitPlusProbeCache[cacheKey] = ExplicitPlusIDDProbeResult(
              parsed: PhoneNumber.notPhoneNumber(),
              isValid: false,
              extractedCallingCode: extractedCC,
              didFailParse: true
            )
          }

          continue
        }

        let validCandidate = isValidExplicitPlusParse(
          parsedCandidate,
          forSanitized: plusString,
          phoneNumberUtility: phoneNumberUtility,
          preferStoredRegionID: true
        )
        if canCacheProbe,
          let regionCallingCode = regionMetadata?.countryCode,
          regionCallingCode != parsedCandidate.countryCode
        {
          explicitPlusProbeCache[cacheKey] = ExplicitPlusIDDProbeResult(
            parsed: parsedCandidate,
            isValid: validCandidate
          )
        }

        intlParsed = parsedCandidate
        isValid = validCandidate
      }

      guard isValid else {
        continue
      }

      let intlCCLen = String(intlParsed.countryCode).count
      if candidate.isKnownCarrierOrOwned {
        guard rawGroups.count <= 2 || rawGroups[1] == intlCCLen else {
          continue
        }
      } else {
        guard rawGroups.count >= 3 && rawGroups[1] == intlCCLen else {
          continue
        }
      }

      if parsed.countryCode == intlParsed.countryCode {
        return true
      }

      if parsed.type != .mobile && !matchesNationalFormat {
        return true
      }
    }

    return false
  }

  private struct TerritoryParseCandidate {
    let parsed: PhoneNumber
    let subscriberDigits: String?
    let didStripEmbeddedCC: Bool?
    let strippedIDDOutcome: StrippedIDDPrefixOutcome
    let matchesNationalFormat: Bool?
  }

  private struct EvaluatedTerritoryEntry {
    let region: String
    let option: CountryOption
    let parsed: PhoneNumber
    let subscriberDigits: String
    let internationalPreview: String
    let didStripIDD: Bool
    let didStripEmbeddedCC: Bool
    let matchesNationalFormat: Bool?
  }

  private static func parseForTerritoryOrAlignedEmbeddedCC(
    parseInput: String,
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool? = nil,
    expectedExtension: String,
    option: CountryOption,
    defaultRegionCode: String? = nil,
    swallowedIDDPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil,
    useExplicitPlusProbeCache: Bool,
    explicitPlusProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult],
    callingCodeDirectParseCache: inout [CallingCodeDirectParseKey: CallingCodeDirectParseResult],
    phoneNumberUtility: PhoneNumberUtility,
    cheapDirectFilter: ((PhoneNumber) -> Bool)? = nil,
    onDirectParseOutcome: ((Result<PhoneNumber, Error>) -> Void)? = nil
  ) -> TerritoryParseCandidate? {
    let resolvedHasLeadingBracketedGroup: Bool
    if let hasLeadingBracketedGroup {
      resolvedHasLeadingBracketedGroup = hasLeadingBracketedGroup
    } else {
      resolvedHasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(parseInput)
    }

    let ccDigits = String(option.callingCode)
    let canTryEmbeddedCC =
      !rawDigits.hasPrefix("0")
      && rawDigits.hasPrefix(ccDigits)
      && (rawGroups.count <= 1 || rawGroups.first == ccDigits.count)

    let directParseResult: Result<PhoneNumber, Error>
    do {
      let parsedDirect = try phoneNumberUtility.parse(
        parseInput,
        withRegion: option.regionCode,
        ignoreType: false
      )
      directParseResult = .success(parsedDirect)
    } catch {
      directParseResult = .failure(error)
    }

    if let onDirectParseOutcome {
      onDirectParseOutcome(directParseResult)
    }

    if case .success(let direct) = directParseResult {
      let passesCheapFilter: Bool
      if let cheapDirectFilter {
        passesCheapFilter = cheapDirectFilter(direct)
      } else {
        passesCheapFilter = true
      }

      if !passesCheapFilter && !canTryEmbeddedCC {
        return nil
      }

      var strippedIDDOutcome: StrippedIDDPrefixOutcome = .notComputed
      var matchesNationalFormatOutcome: Bool?
      if let subscriberDigits = resolveUnfabricatedNonPlusSubscriberDigits(
        from: rawDigits,
        for: direct,
        parseRegionCode: option.regionCode,
        rawBody: parseInput,
        hasLeadingBracketedGroup: resolvedHasLeadingBracketedGroup,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      ),
        !checkSwallowedExplicitRecognizedIDD(
          direct,
          regionCode: option.regionCode,
          rawInput: parseInput,
          rawDigits: rawDigits,
          rawGroups: rawGroups,
          hasLeadingBracketedGroup: resolvedHasLeadingBracketedGroup,
          defaultRegionCode: defaultRegionCode,
          precomputedPrefixCandidates: swallowedIDDPrefixCandidates,
          phoneNumberUtility: phoneNumberUtility,
          useExplicitPlusProbeCache: useExplicitPlusProbeCache,
          explicitPlusProbeCache: &explicitPlusProbeCache,
          strippedIDDOutcome: &strippedIDDOutcome,
          matchesNationalFormatOutcome: &matchesNationalFormatOutcome
        )
      {
        if !passesCheapFilter {
          return nil
        }

        // Only reuse strippedIDDOutcome downstream when direct.countryCode matches
        // option.callingCode so all five strippedIDDPrefix arguments are identical.
        let reusableStrippedIDD: StrippedIDDPrefixOutcome
        if direct.countryCode == option.callingCode {
          reusableStrippedIDD = strippedIDDOutcome
        } else {
          reusableStrippedIDD = .notComputed
        }

        return TerritoryParseCandidate(
          parsed: direct,
          subscriberDigits: subscriberDigits,
          didStripEmbeddedCC: nil,
          strippedIDDOutcome: reusableStrippedIDD,
          matchesNationalFormat: matchesNationalFormatOutcome
        )
      }
    }

    guard canTryEmbeddedCC else {
      return nil
    }

    let extensionSuffix: String
    if expectedExtension.isEmpty {
      extensionSuffix = ""
    } else {
      extensionSuffix = " ext. \(expectedExtension)"
    }

    let plusCandidate = "+" + rawDigits + extensionSuffix
    guard
      let embeddedParsed = parseDirectPlusWithCallingCodeCache(
        plusString: plusCandidate,
        rawDigitsAfterPlus: rawDigits,
        regionCode: option.regionCode,
        ignoreType: false,
        useCache: useExplicitPlusProbeCache,
        cache: &callingCodeDirectParseCache,
        phoneNumberUtility: phoneNumberUtility
      ),
      embeddedParsed.countryCode == option.callingCode
    else {
      return nil
    }

    if let cheapDirectFilter, !cheapDirectFilter(embeddedParsed) {
      return nil
    }

    guard
      isValidExplicitPlusParse(
        embeddedParsed,
        forSanitized: plusCandidate,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      ),
      hasStrippedEmbeddedCallingCode(
        rawDigits: rawDigits,
        ccDigits: ccDigits,
        nationalDigits: embeddedParsed.adjustedNationalNumber(),
        callingCode: option.callingCode,
        regionCode: option.regionCode,
        phoneNumberUtility: phoneNumberUtility
      )
    else {
      return nil
    }

    return TerritoryParseCandidate(
      parsed: embeddedParsed,
      subscriberDigits: nil,
      didStripEmbeddedCC: true,
      strippedIDDOutcome: .notComputed,
      matchesNationalFormat: nil
    )
  }

  private static func matchesNationalDigitsAfterOptionalTrunkPrefix(
    _ postCallingCodeDigits: String,
    nationalDigits: String,
    callingCode: UInt64,
    regionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> Bool {
    if postCallingCodeDigits == nationalDigits {
      return true
    }

    guard postCallingCodeDigits.count > nationalDigits.count else {
      return false
    }

    var candidateRegions: [String] = []
    let upperRegion = regionCode.uppercased()
    if !upperRegion.isEmpty {
      candidateRegions.append(upperRegion)
    }

    if let mainRegion = phoneNumberUtility.mainCountry(forCode: callingCode)?.uppercased(),
      !mainRegion.isEmpty,
      !candidateRegions.contains(mainRegion)
    {
      candidateRegions.append(mainRegion)
    }

    for candidateRegion in candidateRegions {
      guard let territory = phoneNumberUtility.metadata(for: candidateRegion) else {
        continue
      }

      if let stripped = stripNationalPrefixForParsing(
        from: postCallingCodeDigits,
        territory: territory
      ),
        stripped == nationalDigits
      {
        return true
      }
    }

    return false
  }

  static func stripNationalPrefixForParsing(
    from number: String,
    territory: MetadataTerritory
  ) -> String? {
    guard let possibleNationalPrefix = territory.nationalPrefixForParsing,
      !possibleNationalPrefix.isEmpty
    else {
      return nil
    }

    let hasTransformRule: Bool
    if let transformRule = territory.nationalPrefixTransformRule, !transformRule.isEmpty {
      hasTransformRule = true
    } else {
      hasTransformRule = false
    }

    if !hasTransformRule && (possibleNationalPrefix == "0" || possibleNationalPrefix == "1") {
      guard number.hasPrefix(possibleNationalPrefix) else {
        return nil
      }

      let transformedNumber = String(number.dropFirst())
      if let nationalNumberRule = territory.generalDesc?.nationalNumberPattern,
        !nationalNumberRule.isEmpty,
        matchesEntirePattern(nationalNumberRule, in: number),
        !matchesEntirePattern(nationalNumberRule, in: transformedNumber)
      {
        return nil
      }

      return transformedNumber
    }

    let prefixPattern = "^(?:\(possibleNationalPrefix))"
    guard
      let regex = cachedRegex(
        pattern: prefixPattern,
        options: [.caseInsensitive]
      )
    else {
      return nil
    }

    let nsRange = NSRange(number.startIndex..<number.endIndex, in: number)
    guard
      let firstMatch = regex.firstMatch(in: number, options: [], range: nsRange),
      firstMatch.range.location == 0,
      firstMatch.range.length > 0,
      let matchRange = Range(firstMatch.range, in: number)
    else {
      return nil
    }

    let numOfGroups = firstMatch.numberOfRanges - 1
    var firstMatchGroupHasValue = false
    if numOfGroups > 0 {
      let lastGroupNSRange = firstMatch.range(at: numOfGroups)
      if lastGroupNSRange.location != NSNotFound,
        let lastGroupRange = Range(lastGroupNSRange, in: number)
      {
        let captured = number[lastGroupRange].trimmingCharacters(in: .whitespacesAndNewlines)
        if !captured.isEmpty {
          firstMatchGroupHasValue = true
        }
      }
    }

    let transformedNumber: String
    if let transformRule = territory.nationalPrefixTransformRule,
      !transformRule.isEmpty,
      firstMatchGroupHasValue
    {
      transformedNumber = regex.stringByReplacingMatches(
        in: number,
        options: [],
        range: firstMatch.range,
        withTemplate: transformRule
      )
    } else {
      transformedNumber = String(number[matchRange.upperBound...])
    }

    if let nationalNumberRule = territory.generalDesc?.nationalNumberPattern,
      !nationalNumberRule.isEmpty,
      matchesEntirePattern(nationalNumberRule, in: number),
      !matchesEntirePattern(nationalNumberRule, in: transformedNumber)
    {
      return nil
    }

    if transformedNumber == number || transformedNumber.count > number.count {
      return nil
    }

    return transformedNumber
  }

  private static func hasStrippedEmbeddedCallingCode(
    rawDigits: String,
    ccDigits: String,
    nationalDigits: String,
    callingCode: UInt64,
    regionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> Bool {
    guard !rawDigits.hasPrefix("0") && rawDigits.hasPrefix(ccDigits) else {
      return false
    }

    let postCCDigits = String(rawDigits.dropFirst(ccDigits.count))
    guard !postCCDigits.isEmpty else {
      return false
    }

    return matchesNationalDigitsAfterOptionalTrunkPrefix(
      postCCDigits,
      nationalDigits: nationalDigits,
      callingCode: callingCode,
      regionCode: regionCode,
      phoneNumberUtility: phoneNumberUtility
    )
  }

  /// Returns `true` when `pattern` consists solely of at least 2 ASCII decimal digits (e.g.,
  /// `"00"`, `"011"`, `"0011"`, `"810"`), allowing direct prefix checks without querying a regex.
  static func isSimpleLiteralIDDPrefix(_ pattern: String) -> Bool {
    guard pattern.utf8.count >= 2 else {
      return false
    }

    for byte in pattern.utf8 {
      if byte < 48 || byte > 57 {
        return false
      }
    }

    return true
  }

  private static func strippedIDDPrefix(
    from rawDigits: String,
    ccDigits: String,
    nationalDigits: String,
    callingCode: UInt64,
    regionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let minPostIDDLength = ccDigits.count + 1
    guard rawDigits.count > minPostIDDLength else {
      return nil
    }

    let maxIDDLength = rawDigits.count - minPostIDDLength
    if maxIDDLength >= 2,
      let pattern = phoneNumberUtility.metadata(for: regionCode)?.internationalPrefix,
      !pattern.isEmpty
    {
      if isSimpleLiteralIDDPrefix(pattern) {
        if pattern.count <= maxIDDLength && rawDigits.hasPrefix(pattern) {
          let afterIDD = String(rawDigits.dropFirst(pattern.count))
          if !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) {
            let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
            if matchesNationalDigitsAfterOptionalTrunkPrefix(
              postCCDigits,
              nationalDigits: nationalDigits,
              callingCode: callingCode,
              regionCode: regionCode,
              phoneNumberUtility: phoneNumberUtility
            ) {
              return pattern
            }
          }
        }
      } else {
        let shouldCheckIDDPrefixes: Bool
        if let anchoredRegex = cachedRegex(pattern: "^(?:\(pattern))") {
          let nsRange = NSRange(rawDigits.startIndex..<rawDigits.endIndex, in: rawDigits)
          if anchoredRegex.firstMatch(in: rawDigits, options: [], range: nsRange) == nil {
            shouldCheckIDDPrefixes = false
          } else {
            shouldCheckIDDPrefixes = true
          }
        } else {
          shouldCheckIDDPrefixes = true
        }

        if shouldCheckIDDPrefixes {
          for iddLen in 2...maxIDDLength {
            let prefix = String(rawDigits.prefix(iddLen))
            guard matchesEntirePattern(pattern, in: prefix) else {
              continue
            }

            let afterIDD = String(rawDigits.dropFirst(iddLen))
            guard !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) else {
              continue
            }

            let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
            if matchesNationalDigitsAfterOptionalTrunkPrefix(
              postCCDigits,
              nationalDigits: nationalDigits,
              callingCode: callingCode,
              regionCode: regionCode,
              phoneNumberUtility: phoneNumberUtility
            ) {
              return prefix
            }
          }
        }
      }
    }

    let maxFallbackIDDLength = min(maxIDDLength, maxFallbackIDDPrefixLength)
    if maxFallbackIDDLength >= 2 {
      for iddLen in 2...maxFallbackIDDLength {
        let prefix = String(rawDigits.prefix(iddLen))
        guard isRecognizedFallbackIDDPrefix(prefix) else {
          continue
        }

        let afterIDD = String(rawDigits.dropFirst(iddLen))
        guard !afterIDD.hasPrefix("0") && afterIDD.hasPrefix(ccDigits) else {
          continue
        }

        let postCCDigits = String(afterIDD.dropFirst(ccDigits.count))
        if matchesNationalDigitsAfterOptionalTrunkPrefix(
          postCCDigits,
          nationalDigits: nationalDigits,
          callingCode: callingCode,
          regionCode: regionCode,
          phoneNumberUtility: phoneNumberUtility
        ) {
          return prefix
        }
      }
    }

    return nil
  }

  static func evaluateStrictOverrideParseGroupAlignment(
    _ parsed: PhoneNumber,
    option: CountryOption,
    rawInput: String,
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool? = nil,
    precomputedStrippedIDD: StrippedIDDPrefixOutcome = .notComputed,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> (isAligned: Bool, didStripIDD: Bool, didStripEmbeddedCC: Bool?) {
    let ccDigits = String(option.callingCode)
    let nationalDigits = parsed.adjustedNationalNumber()
    let resolvedHasLeadingBracketedGroup: Bool
    if let hasLeadingBracketedGroup {
      resolvedHasLeadingBracketedGroup = hasLeadingBracketedGroup
    } else {
      resolvedHasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(rawInput)
    }

    let iddPrefix: String?
    switch precomputedStrippedIDD {
    case .notComputed:
      iddPrefix = strippedIDDPrefix(
        from: rawDigits,
        ccDigits: ccDigits,
        nationalDigits: nationalDigits,
        callingCode: option.callingCode,
        regionCode: option.regionCode,
        phoneNumberUtility: phoneNumberUtility
      )
    case .none:
      iddPrefix = nil
    case .stripped(let prefix):
      iddPrefix = prefix
    }

    if let iddPrefix {
      if resolvedHasLeadingBracketedGroup {
        return (isAligned: false, didStripIDD: true, didStripEmbeddedCC: nil)
      }

      if rawGroups.count <= 1 {
        return (isAligned: true, didStripIDD: true, didStripEmbeddedCC: nil)
      }

      if iddPrefix == "00" {
        return (
          isAligned: isPlainZeroZeroOverrideGroupAligned(
            ccLength: ccDigits.count,
            rawGroups: rawGroups
          ),
          didStripIDD: true,
          didStripEmbeddedCC: nil
        )
      }

      if rawGroups.first == iddPrefix.count
        && (rawGroups.count <= 2 || rawGroups[1] == ccDigits.count)
      {
        return (isAligned: true, didStripIDD: true, didStripEmbeddedCC: nil)
      } else {
        return (isAligned: false, didStripIDD: true, didStripEmbeddedCC: nil)
      }
    }

    if rawGroups.count <= 1 {
      return (isAligned: true, didStripIDD: false, didStripEmbeddedCC: nil)
    }

    let didStripEmbeddedCC = hasStrippedEmbeddedCallingCode(
      rawDigits: rawDigits,
      ccDigits: ccDigits,
      nationalDigits: nationalDigits,
      callingCode: option.callingCode,
      regionCode: option.regionCode,
      phoneNumberUtility: phoneNumberUtility
    )
    if didStripEmbeddedCC {
      if rawGroups.first == ccDigits.count {
        return (isAligned: true, didStripIDD: false, didStripEmbeddedCC: true)
      } else {
        return (isAligned: false, didStripIDD: false, didStripEmbeddedCC: true)
      }
    }

    return (isAligned: true, didStripIDD: false, didStripEmbeddedCC: false)
  }

  private static func isStrictOverrideParseGroupAligned(
    _ parsed: PhoneNumber,
    option: CountryOption,
    rawInput: String,
    rawDigits: String,
    rawGroups: [Int],
    hasLeadingBracketedGroup: Bool? = nil,
    precomputedStrippedIDD: StrippedIDDPrefixOutcome = .notComputed,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Bool {
    return evaluateStrictOverrideParseGroupAlignment(
      parsed,
      option: option,
      rawInput: rawInput,
      rawDigits: rawDigits,
      rawGroups: rawGroups,
      hasLeadingBracketedGroup: hasLeadingBracketedGroup,
      precomputedStrippedIDD: precomputedStrippedIDD,
      phoneNumberUtility: phoneNumberUtility
    ).isAligned
  }

  private static func isPlainZeroZeroOverrideGroupAligned(
    ccLength: Int,
    rawGroups: [Int]
  ) -> Bool {
    if rawGroups.count <= 1 {
      return true
    }

    guard let firstGroupLen = rawGroups.first else {
      return false
    }

    if firstGroupLen == 2 {
      if rawGroups.count <= 2 || rawGroups[1] == ccLength {
        return true
      } else {
        return false
      }
    }

    if firstGroupLen == 2 + ccLength {
      return true
    } else {
      return false
    }
  }

  private static func isCallingCodeAlignedAfterLeadingIDDGroup(
    _ candidate: CountryCodeCandidate,
    rawGroups: [Int],
    requiresExplicitCallingCodeGroup: Bool = false
  ) -> Bool {
    if rawGroups.count <= 2 {
      if requiresExplicitCallingCodeGroup {
        return false
      } else {
        return true
      }
    }

    let ccLength = String(candidate.callingCode).count
    if rawGroups[1] == ccLength {
      return true
    } else {
      return false
    }
  }

  private static func isPlainZeroZeroNationalGroupingAligned(
    _ candidate: CountryCodeCandidate,
    rawGroups: [Int],
    phoneNumberUtility: PhoneNumberUtility
  ) -> Bool {
    if rawGroups.count <= 1 {
      return true
    }

    guard let firstGroupLen = rawGroups.first else {
      return false
    }

    let ccLength = String(candidate.callingCode).count
    if firstGroupLen == 2 {
      return isCallingCodeAlignedAfterLeadingIDDGroup(candidate, rawGroups: rawGroups)
    }

    guard firstGroupLen == 2 + ccLength else {
      return false
    }

    let postFirstGroups = Array(rawGroups.dropFirst())
    if postFirstGroups.count <= 1 {
      return true
    }

    let nationalFormatted = phoneNumberUtility.format(
      candidate.parsedPhoneNumber,
      toType: .national
    )
    if rawGroupingMatchesNationalFormat(
      rawGroups: postFirstGroups,
      nationalFormatted: nationalFormatted
    ) {
      return true
    }

    let internationalGroups = extractDigitGroupLengths(from: candidate.internationalPreview)
    let expectedNationalGroups = Array(internationalGroups.dropFirst())
    if postFirstGroups == expectedNationalGroups {
      return true
    }

    if let expectedFirst = expectedNationalGroups.first,
      let actualFirst = postFirstGroups.first,
      expectedFirst == actualFirst
    {
      return true
    }

    return false
  }

  private static func makeDirectPlusCandidate(
    plusString: String,
    reason: String,
    defaultRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> CountryCodeCandidate? {
    guard
      let parsed = try? phoneNumberUtility.parse(
        plusString,
        withRegion: defaultRegionCode,
        ignoreType: false
      ),
      let formattedInternational = validatedExplicitPlusInternationalFormat(
        parsed,
        forSanitized: plusString,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      )
    else {
      return nil
    }

    guard
      let region = AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      )
    else {
      return nil
    }

    return CountryCodeCandidate(
      regionCode: region,
      callingCode: parsed.countryCode,
      parsedPhoneNumber: parsed,
      e164: phoneNumberUtility.format(parsed, toType: .e164),
      internationalPreview: formattedInternational,
      score: 80,
      reason: reason
    )
  }

  private static func detectOutOfPoolEmbeddedCountryCode(
    rawDigits: String,
    rawGroups: [Int],
    extensionSuffix: String,
    defaultRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> CountryCodeCandidate? {
    let plusString = "+" + rawDigits + extensionSuffix
    guard
      let parsed = try? phoneNumberUtility.parse(
        plusString,
        withRegion: defaultRegionCode,
        ignoreType: false
      ),
      let formattedInternational = validatedExplicitPlusInternationalFormat(
        parsed,
        forSanitized: plusString,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      )
    else {
      return nil
    }

    let ccString = String(parsed.countryCode)
    if rawGroups.count >= 2 && rawGroups.first != ccString.count {
      return nil
    }

    let nationalString = parsed.adjustedNationalNumber()
    guard
      nationalString.count >= 7,
      let region = AddressBookCountryProfile.resolveRegion(
        for: parsed,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      ),
      hasStrippedEmbeddedCallingCode(
        rawDigits: rawDigits,
        ccDigits: ccString,
        nationalDigits: nationalString,
        callingCode: parsed.countryCode,
        regionCode: region,
        phoneNumberUtility: phoneNumberUtility
      )
    else {
      return nil
    }

    return CountryCodeCandidate(
      regionCode: region,
      callingCode: parsed.countryCode,
      parsedPhoneNumber: parsed,
      e164: phoneNumberUtility.format(parsed, toType: .e164),
      internationalPreview: formattedInternational,
      score: 40,
      reason: "Possible +\(ccString) country code"
    )
  }

  /// Returns `true` when `rawPhoneInput` parses directly in `regionCode` (`ignoreType: false`) as a
  /// complete, unfabricated, internationally formattable national number belonging to `regionCode`
  /// itself (without stripping an international exit prefix or embedded calling code, and without
  /// fabricating missing area-code digits via `nationalPrefixTransformRule`).
  static func isDirectValidNationalNumberInTerritory(
    _ rawPhoneInput: String,
    regionCode: String,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Bool {
    let sanitized = sanitizeRawPhoneString(rawPhoneInput)
    if sanitized.isEmpty || hasExplicitPlusPrefix(sanitized: sanitized) {
      return false
    }

    let split = splitPhoneBodyAndExtension(from: sanitized)
    if hasUnsupportedPhoneCharacters(inSanitized: sanitized, body: split.body) {
      return false
    }

    let upperRegion = CountryCatalog.normalizedDefaultRegionCode(from: regionCode)
    let expectedExtension = split.extensionDigits ?? ""
    let parseInput: String
    if expectedExtension.isEmpty {
      parseInput = split.body
    } else {
      parseInput = "\(split.body) ext. \(expectedExtension)"
    }

    let rawBodyDigits = extractASCIIPhoneDigits(fromBody: split.body)
    guard
      !rawBodyDigits.isEmpty,
      let parsed = try? phoneNumberUtility.parse(
        parseInput,
        withRegion: upperRegion,
        ignoreType: false
      )
    else {
      return false
    }

    if (parsed.numberExtension ?? "") != expectedExtension {
      return false
    }

    guard
      numberBelongsToTerritory(
        parsed,
        regionCode: upperRegion,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      ),
      let subscriberDigits = resolvePostTrunkSubscriberDigits(
        from: rawBodyDigits,
        for: parsed,
        targetRegions: [upperRegion],
        phoneNumberUtility: phoneNumberUtility
      )
    else {
      return false
    }

    return isInternationallyFormattable(
      parsed,
      rawSubscriberDigits: subscriberDigits,
      phoneNumberUtility: phoneNumberUtility
    )
  }

  static func isLocalOnlyLengthMissingAreaCode(
    digitCount: Int,
    hasLeadingZero: Bool,
    defaultRegionCode: String,
    rawPhoneInput: String? = nil,
    contactHints: Set<String> = [],
    matchingCandidateRegions: Set<String>? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> Bool {
    if hasLeadingZero {
      return false
    }

    let normalizedDefault = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    let isLocalOnlyLength: Bool
    if phoneNumberUtility === Contact.sharedPhoneNumberUtility,
      let cachedBounds = sharedFixedLineLengthBoundsByRegion[normalizedDefault]
    {
      if cachedBounds.localOnly.contains(digitCount)
        && !cachedBounds.national.contains(digitCount)
      {
        isLocalOnlyLength = true
      } else {
        isLocalOnlyLength = false
      }
    } else {
      let localLengths = phoneNumberUtility.possiblePhoneNumberLengths(
        forCountry: normalizedDefault,
        phoneNumberType: .fixedLine,
        lengthType: .localOnly
      )
      let nationalLengths = phoneNumberUtility.possiblePhoneNumberLengths(
        forCountry: normalizedDefault,
        phoneNumberType: .fixedLine,
        lengthType: .national
      )
      if localLengths.contains(digitCount) && !nationalLengths.contains(digitCount) {
        isLocalOnlyLength = true
      } else {
        isLocalOnlyLength = false
      }
    }

    guard isLocalOnlyLength else {
      return false
    }

    if let rawPhoneInput {
      if isDirectValidNationalNumberInTerritory(
        rawPhoneInput,
        regionCode: normalizedDefault,
        phoneNumberUtility: phoneNumberUtility
      ) {
        return false
      }
    } else if let matchingCandidateRegions {
      let upperMatching = Set(matchingCandidateRegions.map { $0.uppercased() })
      if upperMatching.contains(normalizedDefault) {
        return false
      }
    }

    let foreignHints = Set(contactHints.map { $0.uppercased() }).subtracting([normalizedDefault])
    if foreignHints.isEmpty {
      return true
    }

    if let matchingCandidateRegions {
      let upperMatching = Set(matchingCandidateRegions.map { $0.uppercased() })
      if foreignHints.isDisjoint(with: upperMatching) {
        return true
      } else {
        return false
      }
    }

    let allNationalNumberTypes: [PhoneNumberType] = [
      .fixedLine,
      .mobile,
      .voip,
      .tollFree,
      .sharedCost,
      .personalNumber,
      .pager,
      .uan,
      .premiumRate,
      .voicemail,
    ]
    for hint in foreignHints {
      for numberType in allNationalNumberTypes {
        let hintNationalLengths = phoneNumberUtility.possiblePhoneNumberLengths(
          forCountry: hint,
          phoneNumberType: numberType,
          lengthType: .national
        )
        if hintNationalLengths.contains(digitCount) {
          return false
        }
      }
    }

    return true
  }

  static func evaluateOutOfPoolMobileRegions(
    _ regions: [String],
    sanitizedRaw: String,
    rawDigits: String,
    defaultRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility,
    preFilterByMobileLength: Bool = true,
    rawGroups precomputedRawGroups: [Int]? = nil,
    hasLeadingBracketedGroup precomputedHasLeadingBracketedGroup: Bool? = nil,
    expectedExtension precomputedExpectedExtension: String? = nil,
    swallowedIDDPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil
  ) -> [CountryCodeCandidate] {
    var explicitPlusIDDProbeCache: [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult] = [:]
    return evaluateOutOfPoolMobileRegionsImpl(
      regions,
      sanitizedRaw: sanitizedRaw,
      rawDigits: rawDigits,
      defaultRegionCode: defaultRegionCode,
      phoneNumberUtility: phoneNumberUtility,
      preFilterByMobileLength: preFilterByMobileLength,
      rawGroups: precomputedRawGroups,
      hasLeadingBracketedGroup: precomputedHasLeadingBracketedGroup,
      expectedExtension: precomputedExpectedExtension,
      swallowedIDDPrefixCandidates: swallowedIDDPrefixCandidates,
      explicitPlusIDDProbeCache: &explicitPlusIDDProbeCache
    )
  }

  private static func evaluateOutOfPoolMobileRegionsImpl(
    _ regions: [String],
    sanitizedRaw: String,
    rawDigits: String,
    defaultRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility,
    preFilterByMobileLength: Bool = true,
    rawGroups precomputedRawGroups: [Int]? = nil,
    hasLeadingBracketedGroup precomputedHasLeadingBracketedGroup: Bool? = nil,
    expectedExtension precomputedExpectedExtension: String? = nil,
    swallowedIDDPrefixCandidates: [(prefix: String, isKnownCarrierOrOwned: Bool)]? = nil,
    explicitPlusIDDProbeCache: inout [ExplicitPlusIDDProbeKey: ExplicitPlusIDDProbeResult]
  ) -> [CountryCodeCandidate] {
    let expectedExtension: String
    if let precomputedExpectedExtension {
      expectedExtension = precomputedExpectedExtension
    } else {
      expectedExtension = splitPhoneBodyAndExtension(from: sanitizedRaw).extensionDigits ?? ""
    }

    let rawGroups: [Int]
    if let precomputedRawGroups {
      rawGroups = precomputedRawGroups
    } else {
      rawGroups = extractDigitGroupLengths(from: sanitizedRaw)
    }

    let hasLeadingBracketedGroup: Bool
    if let precomputedHasLeadingBracketedGroup {
      hasLeadingBracketedGroup = precomputedHasLeadingBracketedGroup
    } else {
      hasLeadingBracketedGroup = hasLeadingParenthesizedOrBracketedGroup(sanitizedRaw)
    }

    var callingCodeDirectParseCache: [CallingCodeDirectParseKey: CallingCodeDirectParseResult] = [:]

    let hasFormatting = rawGroups.count >= 2
    let rawDigitCount = rawDigits.count
    let useSharedMobileBounds: Bool
    if phoneNumberUtility === Contact.sharedPhoneNumberUtility {
      useSharedMobileBounds = true
    } else {
      useSharedMobileBounds = false
    }

    var bestByE164: [String: CountryCodeCandidate] = [:]
    let startsWithZeroZero = rawDigits.hasPrefix("00")
    let startsWithZeroOneOne = rawDigits.hasPrefix("011")
    let startsWithZero = rawDigits.hasPrefix("0")
    let containsPlus = sanitizedRaw.contains("+") || sanitizedRaw.contains("\u{FF0B}")
    var allowedRegionBySharedCCKey: [String: String] = [:]
    var ambiguousAllowedRegionsBySharedCCKey: [String: Set<String>] = [:]

    for region in regions {
      let bound: MobileLengthBound
      if useSharedMobileBounds {
        bound = sharedMobileLengthBoundByRegion[region] ?? .unconstrained
      } else {
        bound = computeMobileLengthBound(
          for: region,
          phoneNumberUtility: phoneNumberUtility
        )
      }

      let iddMayMatchRawDigits: Bool
      switch bound.internationalPrefixRule {
      case .none:
        iddMayMatchRawDigits = false
      case .zeroZero:
        iddMayMatchRawDigits = startsWithZeroZero
      case .zeroOneOne:
        iddMayMatchRawDigits = startsWithZeroOneOne
      case .complex:
        if containsPlus {
          iddMayMatchRawDigits = true
        } else if let regex = bound.internationalPrefixRegex {
          let range = NSRange(rawDigits.startIndex..<rawDigits.endIndex, in: rawDigits)
          if regex.firstMatch(in: rawDigits, options: [], range: range) != nil {
            iddMayMatchRawDigits = true
          } else {
            iddMayMatchRawDigits = false
          }
        } else {
          iddMayMatchRawDigits = true
        }
      }

      let hasCallingCodePrefix = rawDigits.hasPrefix(bound.callingCodeDigits)

      if preFilterByMobileLength {
        if bound.hasNoMobile {
          continue
        }

        if let minLength = bound.minDigits, minLength > rawDigitCount {
          continue
        }

        if let allowedLengths = bound.allowedLengths,
          !containsPlus,
          !iddMayMatchRawDigits,
          !hasCallingCodePrefix
        {
          switch bound.nationalPrefixRule {
          case .none:
            if startsWithZero {
              if !allowedLengths.contains(rawDigitCount)
                && !allowedLengths.contains(rawDigitCount - 1)
              {
                continue
              }
            } else {
              if !allowedLengths.contains(rawDigitCount) {
                continue
              }
            }
          case .literal(let prefix):
            if rawDigits.hasPrefix(prefix) {
              let strippedLength = rawDigitCount - prefix.count
              if !allowedLengths.contains(rawDigitCount)
                && !allowedLengths.contains(strippedLength)
              {
                continue
              }
            } else if startsWithZero {
              if !allowedLengths.contains(rawDigitCount)
                && !allowedLengths.contains(rawDigitCount - 1)
              {
                continue
              }
            } else {
              if !allowedLengths.contains(rawDigitCount) {
                continue
              }
            }
          case .complex:
            break
          }
        }
      }

      let canUseSharedCCCache: Bool
      if preFilterByMobileLength,
        let ccKey = bound.sharedCallingCodeKey,
        !containsPlus,
        !iddMayMatchRawDigits,
        !hasCallingCodePrefix,
        (!bound.isNANPStandardPrefix || rawDigitCount >= 8)
      {
        canUseSharedCCCache = !ccKey.isEmpty
      } else {
        canUseSharedCCCache = false
      }

      if canUseSharedCCCache, let ccKey = bound.sharedCallingCodeKey {
        if let allowedRegion = allowedRegionBySharedCCKey[ccKey] {
          if allowedRegion != region {
            continue
          }
        } else if let ambiguousAllowed = ambiguousAllowedRegionsBySharedCCKey[ccKey],
          !ambiguousAllowed.contains(region)
        {
          continue
        }
      }

      guard let option = CountryCatalog.option(for: region) else {
        continue
      }

      let activeSharedCCKey: String?
      if canUseSharedCCCache {
        activeSharedCCKey = bound.sharedCallingCodeKey
      } else {
        activeSharedCCKey = nil
      }

      guard
        let parseResult = parseForTerritoryOrAlignedEmbeddedCC(
          parseInput: sanitizedRaw,
          rawDigits: rawDigits,
          rawGroups: rawGroups,
          hasLeadingBracketedGroup: hasLeadingBracketedGroup,
          expectedExtension: expectedExtension,
          option: option,
          defaultRegionCode: defaultRegionCode,
          swallowedIDDPrefixCandidates: swallowedIDDPrefixCandidates,
          useExplicitPlusProbeCache: true,
          explicitPlusProbeCache: &explicitPlusIDDProbeCache,
          callingCodeDirectParseCache: &callingCodeDirectParseCache,
          phoneNumberUtility: phoneNumberUtility,
          cheapDirectFilter: { candidate in
            if (candidate.numberExtension ?? "") != expectedExtension {
              return false
            }

            if candidate.countryCode != option.callingCode {
              return false
            }

            // Require strict mobile (not fixedOrMobile/landline) for out-of-pool guesses to avoid broad collisions.
            if candidate.type != .mobile {
              return false
            }

            let matchedRegion = AddressBookCountryProfile.resolveRegion(
              for: candidate,
              phoneNumberUtility: phoneNumberUtility,
              preferStoredRegionID: true
            )
            if matchedRegion == region {
              return true
            } else {
              return false
            }
          },
          onDirectParseOutcome: { outcome in
            guard let ccKey = activeSharedCCKey else {
              return
            }

            switch outcome {
            case .success(let direct):
              guard direct.countryCode == option.callingCode else {
                return
              }

              if let matchedRegion = AddressBookCountryProfile.resolveRegion(
                for: direct,
                phoneNumberUtility: phoneNumberUtility,
                preferStoredRegionID: true
              ) {
                if matchedRegion != region {
                  if direct.type == .mobile {
                    allowedRegionBySharedCCKey[ccKey] = matchedRegion
                  } else {
                    allowedRegionBySharedCCKey[ccKey] = ""
                  }
                } else if phoneNumberUtility.getRegionCode(of: direct) == region {
                  if direct.type == .mobile {
                    allowedRegionBySharedCCKey[ccKey] = region
                  } else {
                    allowedRegionBySharedCCKey[ccKey] = ""
                  }
                }
              }
            case .failure(let error):
              if case PhoneNumberError.ambiguousNumber(let phoneNumbers) = error {
                var matchedRegions: Set<String> = []
                for candidate in phoneNumbers {
                  if candidate.countryCode == option.callingCode,
                    let matchedRegion = AddressBookCountryProfile.resolveRegion(
                      for: candidate,
                      phoneNumberUtility: phoneNumberUtility,
                      preferStoredRegionID: true
                    )
                  {
                    matchedRegions.insert(matchedRegion)
                  }
                }

                ambiguousAllowedRegionsBySharedCCKey[ccKey] = matchedRegions
              }
            }
          }
        )
      else {
        continue
      }

      let parsed = parseResult.parsed
      guard
        isStrictOverrideParseGroupAligned(
          parsed,
          option: option,
          rawInput: sanitizedRaw,
          rawDigits: rawDigits,
          rawGroups: rawGroups,
          hasLeadingBracketedGroup: hasLeadingBracketedGroup,
          precomputedStrippedIDD: parseResult.strippedIDDOutcome,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        continue
      }

      let subscriberDigits: String
      if let cachedSubscriber = parseResult.subscriberDigits {
        subscriberDigits = cachedSubscriber
      } else if let resolved = resolveUnfabricatedNonPlusSubscriberDigits(
        from: rawDigits,
        for: parsed,
        parseRegionCode: region,
        rawBody: sanitizedRaw,
        hasLeadingBracketedGroup: hasLeadingBracketedGroup,
        phoneNumberUtility: phoneNumberUtility,
        preferStoredRegionID: true
      ) {
        subscriberDigits = resolved
      } else {
        continue
      }

      guard
        let internationalPreview = validatedInternationalFormat(
          parsed,
          rawSubscriberDigits: subscriberDigits,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        continue
      }

      var score = 10
      if rawDigits.hasPrefix("0") {
        score += 10
      }

      if hasFormatting {
        let isNationalFormatMatch: Bool
        if let cachedMatch = parseResult.matchesNationalFormat {
          isNationalFormatMatch = cachedMatch
        } else {
          let national = phoneNumberUtility.format(parsed, toType: .national)
          isNationalFormatMatch = rawGroupingMatchesNationalFormat(
            rawGroups: rawGroups,
            nationalFormatted: national
          )
        }

        if isNationalFormatMatch {
          score += 25
        }
      }

      let e164 = phoneNumberUtility.format(parsed, toType: .e164)
      let candidate = CountryCodeCandidate(
        regionCode: region,
        callingCode: option.callingCode,
        parsedPhoneNumber: parsed,
        e164: e164,
        internationalPreview: internationalPreview,
        score: score,
        reason: "Possible \(option.localizedName) mobile"
      )

      if let existing = bestByE164[e164] {
        if candidate.score > existing.score {
          bestByE164[e164] = candidate
        }
      } else {
        bestByE164[e164] = candidate
      }
    }

    return bestByE164.values.sorted { lhs, rhs in
      if lhs.score != rhs.score {
        return lhs.score > rhs.score
      }

      return lhs.regionCode < rhs.regionCode
    }
  }

  // MARK: - String & Pattern Utilities

  private enum LabelExpectation {
    case mobile
    case landline
    case neutral
  }

  private static func classifyPhoneLabel(_ rawLabel: String?) -> LabelExpectation {
    guard let rawLabel else {
      return .neutral
    }

    let cleaned = cleanEmailOrURLString(rawLabel)
    guard !cleaned.isEmpty else {
      return .neutral
    }

    if cleaned == CNLabelPhoneNumberMobile || cleaned == CNLabelPhoneNumberiPhone {
      return .mobile
    }

    let lower = cleaned.lowercased()
    if lower.contains("mobile") || lower.contains("cell") || lower.contains("iphone") {
      return .mobile
    }

    if cleaned == CNLabelHome || cleaned == CNLabelWork
      || cleaned == CNLabelPhoneNumberHomeFax || cleaned == CNLabelPhoneNumberWorkFax
      || cleaned == CNLabelPhoneNumberMain
    {
      return .landline
    }

    return .neutral
  }

  private static func prefixAffinityCount(
    nationalDigits: String,
    region: String,
    profile: AddressBookCountryProfile
  ) -> Int {
    var best = 0
    if nationalDigits.count >= 4 {
      let p4 = String(nationalDigits.prefix(4))
      let c4 = profile.prefix4CountsByRegion[region]?[p4] ?? 0
      if c4 > best {
        best = c4
      }
    }

    if nationalDigits.count >= 3 {
      let p3 = String(nationalDigits.prefix(3))
      let c3 = profile.prefix3CountsByRegion[region]?[p3] ?? 0
      if c3 > best {
        best = c3
      }
    }

    return best
  }

  private static func dominantRegion(in counts: [String: Int]?) -> String? {
    guard let counts, !counts.isEmpty else {
      return nil
    }

    var total = 0
    var topRegion: String?
    var topCount = 0
    for (region, count) in counts {
      total += count
      if count > topCount {
        topCount = count
        topRegion = region
      }
    }

    // Require at least 2 matching contacts and >= 75% consensus.
    if topCount >= 2 && Double(topCount) / Double(total) >= 0.75 {
      return topRegion
    }

    return nil
  }

  static func rawGroupingMatchesNationalFormat(
    rawGroups: [Int],
    nationalFormatted: String
  ) -> Bool {
    let nationalGroups = extractDigitGroupLengths(from: nationalFormatted)
    if rawGroups == nationalGroups {
      return true
    }

    // Handle national formats that prepend a trunk '0' to the first group (e.g., IN "097270 72587"
    // groups [6, 5] vs user-typed "97270 72587" groups [5, 5], or "(020) 7946 0958" groups
    // [3, 4, 4] vs "20 7946 0958" groups [2, 4, 4]) or a separate leading '0'/'1' group.
    let trimmedNational = nationalFormatted.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasLeadingTrunkZero: Bool
    if let firstNonBracket = trimmedNational.first(where: { char in
      if char == "(" || char == "[" || char.isWhitespace {
        return false
      } else {
        return true
      }
    }) {
      if firstNonBracket == "0" {
        hasLeadingTrunkZero = true
      } else {
        hasLeadingTrunkZero = false
      }
    } else {
      hasLeadingTrunkZero = false
    }

    if hasLeadingTrunkZero, nationalGroups.count == rawGroups.count,
      let firstNat = nationalGroups.first, let firstRaw = rawGroups.first,
      firstNat == firstRaw + 1
    {
      if Array(nationalGroups.dropFirst()) == Array(rawGroups.dropFirst()) {
        return true
      }
    }

    if nationalGroups.count == rawGroups.count + 1,
      let firstNat = nationalGroups.first,
      firstNat == 1
    {
      if Array(nationalGroups.dropFirst()) == rawGroups {
        return true
      }
    }

    return false
  }

  private static let trailingExtensionRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern:
      #"(?i)(?:\s*,?\s*\(\s*(?:extension|extn\.?|ext\.?|x\.?|int\.?|anexo|#)\s*:?\s*([0-9]{1,7})\s*\)\s*$|\s*,?\s*\[\s*(?:extension|extn\.?|ext\.?|x\.?|int\.?|anexo|#)\s*:?\s*([0-9]{1,7})\s*\]\s*$|(?:;ext=\s*|(?:(?<=[0-9\)\]])\s*,\s*|\s+)(?:extension|extn\.?|ext\.?|x\.?|int\.?|anexo)\s*:?\s*|(?<=[0-9\)\]])\s*(?:extn\.?|ext\.?|x\.?|#)\s*:?\s*)([0-9]{1,7})\s*$)"#
  )

  private static let multiNumberSeparatorRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern:
      #"(?i)(?:\s+(?:or|and)\s+|[/|\r\n•&]|;(?!ext=[^\S\r\n]*[0-9]{1,7}(?![0-9]))|,(?![^\S\r\n]*(?:\([^\S\r\n]*(?:extension|extn\.?|ext\.?|x\.?|int\.?|anexo|#)[^\S\r\n]*:?[^\S\r\n]*[0-9]{1,7}[^\S\r\n]*\)|\[[^\S\r\n]*(?:extension|extn\.?|ext\.?|x\.?|int\.?|anexo|#)[^\S\r\n]*:?[^\S\r\n]*[0-9]{1,7}[^\S\r\n]*\]|(?:extension|extn\.?|ext\.?|x\.?|int\.?|anexo)[^\S\r\n]*:?[^\S\r\n]*[0-9]{1,7}(?![0-9]))))"#
  )

  /// Splits a multi-number field or preview string across phone separators (`/`, `|`, newlines,
  /// `•`, `&`, `or`, `and`, `;`, `,`) after sanitizing fullwidth punctuation/digits and Unicode
  /// whitespace, while keeping attached `, ext...`, `, (ext...)`, `, [ext...]`, and `;ext=...`
  /// extensions intact on their owning segment.
  static func splitMultiNumberSegments(_ rawOrSanitized: String) -> [String] {
    let sanitized = sanitizeRawPhoneString(rawOrSanitized)
    guard !sanitized.isEmpty else {
      return []
    }

    guard let regex = multiNumberSeparatorRegex else {
      return [sanitized]
    }

    let fullNSRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
    let matches = regex.matches(in: sanitized, options: [], range: fullNSRange)
    if matches.isEmpty {
      return [sanitized]
    }

    var segments: [String] = []
    var currentStart = sanitized.startIndex
    for match in matches {
      guard let separatorRange = Range(match.range, in: sanitized) else {
        continue
      }

      let piece = String(sanitized[currentStart..<separatorRange.lowerBound])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !piece.isEmpty {
        segments.append(piece)
      }

      currentStart = separatorRange.upperBound
    }

    let trailingPiece = String(sanitized[currentStart...])
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !trailingPiece.isEmpty {
      segments.append(trailingPiece)
    }

    return segments
  }

  /// Every branch in `trailingExtensionRegex` requires at least one of `#`, `I`/`i`, or `X`/`x`;
  /// non-ASCII bytes (`>= 0x80`) fall through to the regex to preserve Unicode matching parity.
  private static func mayContainTrailingExtensionMarker(_ text: String) -> Bool {
    for byte in text.utf8 {
      if byte >= 0x80 {
        return true
      }

      if byte == 0x23 || byte == 0x49 || byte == 0x69 || byte == 0x58 || byte == 0x78 {
        return true
      }
    }

    return false
  }

  /// Splits a sanitized phone string into its base dialable body and optional numeric extension
  /// (capped at 7 digits to match `libphonenumber` / `PhoneNumberKit` extension parsing).
  static func splitPhoneBodyAndExtension(
    from text: String
  ) -> (body: String, extensionDigits: String?) {
    guard mayContainTrailingExtensionMarker(text) else {
      return (text, nil)
    }

    guard let regex = trailingExtensionRegex else {
      return (text, nil)
    }

    let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
      let fullRange = Range(match.range(at: 0), in: text)
    else {
      return (text, nil)
    }

    var extRange: Range<String.Index>?
    for groupIndex in 1..<match.numberOfRanges {
      let groupNSRange = match.range(at: groupIndex)
      if groupNSRange.location != NSNotFound {
        extRange = Range(groupNSRange, in: text)
        break
      }
    }

    guard let extRange else {
      return (text, nil)
    }

    let body = String(text[..<fullRange.lowerBound]).trimmingCharacters(
      in: .whitespacesAndNewlines
    )
    let extDigits = String(text[extRange])
    if body.isEmpty {
      return (text, nil)
    }

    return (body, extDigits)
  }

  private static func extractDigitGroupLengths(from text: String) -> [Int] {
    let strippedExtn = splitPhoneBodyAndExtension(from: text).body
    return extractDigitGroupLengths(fromBody: strippedExtn)
  }

  private static func extractDigitGroupLengths(fromBody strippedExtn: String) -> [Int] {
    var groups: [Int] = []
    var currentCount = 0

    for scalar in strippedExtn.unicodeScalars {
      if scalar.value >= 48 && scalar.value <= 57 {
        currentCount += 1
      } else if scalar.properties.numericType == .decimal,
        let digit = scalar.properties.numericValue,
        digit >= 0 && digit <= 9
      {
        currentCount += 1
      } else {
        if currentCount > 0 {
          groups.append(currentCount)
          currentCount = 0
        }
      }
    }

    if currentCount > 0 {
      groups.append(currentCount)
    }

    return groups
  }

  private static func isASCIIPhoneDigitsOnly(_ text: String) -> Bool {
    if text.isEmpty {
      return false
    }

    for byte in text.utf8 {
      if byte < 48 || byte > 57 {
        return false
      }
    }

    return true
  }

  static func extractASCIIPhoneDigits(from text: String) -> String {
    if isASCIIPhoneDigitsOnly(text) {
      return text
    }

    let strippedExtn = splitPhoneBodyAndExtension(from: text).body
    return extractAllASCIIDigits(from: strippedExtn)
  }

  static func extractASCIIPhoneDigits(fromBody body: String) -> String {
    if isASCIIPhoneDigitsOnly(body) {
      return body
    }

    return extractAllASCIIDigits(from: body)
  }

  /// Extracts all ASCII and Unicode `.decimal` digits from `text` without stripping trailing
  /// phone extensions (used by live search so extension digits remain searchable).
  static func extractAllASCIIDigits(from text: String) -> String {
    var digits = ""
    for scalar in text.unicodeScalars {
      if scalar.value >= 48 && scalar.value <= 57 {
        digits.unicodeScalars.append(scalar)
      } else if scalar.properties.numericType == .decimal,
        let num = scalar.properties.numericValue,
        num >= 0 && num <= 9
      {
        digits.append(String(Int(num)))
      }
    }

    return digits
  }

  /// ASCII and Unicode tilde / wave-dash scalars used to write unsplit phone line or extension
  /// ranges (such as `"+49 30 12-00~12-09"`, `"030 12345⁓9"`, or `"+81 3-1234-5670〜9"`), which
  /// `PhoneNumberKit` would otherwise strip in the phone body or reinterpret as an extension.
  private static let tildeRangeScalars: Set<UInt32> = [
    0x007E,
    0x02DC,
    0x2053,
    0x223C,
    0x301C,
    0x3030,
    0xFF5E,
  ]

  static func isTildeRangeScalar(_ scalar: UnicodeScalar) -> Bool {
    if tildeRangeScalars.contains(scalar.value) {
      return true
    } else {
      return false
    }
  }

  static func containsTildeRangeCharacter(_ rawOrSanitized: String) -> Bool {
    for scalar in rawOrSanitized.unicodeScalars {
      if isTildeRangeScalar(scalar) {
        return true
      }
    }

    return false
  }

  private static func containsUnsupportedDialControlCharacters(
    sanitized: String,
    body: String
  ) -> Bool {
    if containsTildeRangeCharacter(sanitized) {
      return true
    }

    for ch in body {
      if ch == "," || ch == ";" || ch == "*" || ch == "#" {
        return true
      }
    }

    return false
  }

  static func containsDisallowedLetters(_ text: String) -> Bool {
    let withoutExtn = splitPhoneBodyAndExtension(from: text).body
    return containsDisallowedLetters(inBody: withoutExtn)
  }

  private static func containsDisallowedLetters(inBody withoutExtn: String) -> Bool {
    for scalar in withoutExtn.unicodeScalars {
      let value = scalar.value
      if value < 0x80 {
        if (value >= 0x41 && value <= 0x5A) || (value >= 0x61 && value <= 0x7A) {
          return true
        }

        continue
      }

      if CharacterSet.letters.contains(scalar) {
        return true
      }

      if scalar.properties.numericValue != nil && scalar.properties.numericType != .decimal {
        return true
      }
    }

    return false
  }
}
