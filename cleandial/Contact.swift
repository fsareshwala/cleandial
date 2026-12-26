import Contacts
import Foundation
import PhoneNumberKit

struct Contact: Identifiable, @unchecked Sendable {
  static let sharedPhoneNumberUtility = PhoneNumberUtility()
  static let avatarPaletteCount = 8

  let id: String
  private let phoneNumberUtility: PhoneNumberUtility

  let deviceContact: CNContact
  let devicePhoneNumber: CNLabeledValue<CNPhoneNumber>
  let parsedPhoneNumber: PhoneNumber

  // Precomputed once during background streaming so main-thread list scrolling and format switching
  // avoid repeated CNContactFormatter and PhoneNumberKit formatting calls.
  let name: String
  let phoneNumberLabel: String
  let phoneNumber: String
  let hasExplicitCountryCode: Bool
  let initials: String
  let avatarColorIndex: Int

  private let formattedInternational: String?

  var isChecked: Bool = true

  init(
    deviceContact: CNContact,
    devicePhoneNumber: CNLabeledValue<CNPhoneNumber>,
    isChecked: Bool = true,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) {
    self.id = "\(deviceContact.identifier):\(devicePhoneNumber.identifier)"
    self.deviceContact = deviceContact
    self.devicePhoneNumber = devicePhoneNumber
    self.isChecked = isChecked
    self.phoneNumberUtility = phoneNumberUtility

    let resolvedName = Self.resolvedIdentityName(for: deviceContact) ?? "Unknown name"

    self.name = resolvedName
    self.initials = Self.makeInitials(from: resolvedName)
    self.avatarColorIndex = Self.makeAvatarColorIndex(for: resolvedName)

    self.phoneNumberLabel = CountryCodeResolver.sanitizedLocalizedLabel(devicePhoneNumber.label)

    let rawPhoneNumber = devicePhoneNumber.value.stringValue
    self.phoneNumber = rawPhoneNumber
    let sanitizedPhoneNumber = CountryCodeResolver.sanitizeRawPhoneString(rawPhoneNumber)
    let hasExplicitPlus = CountryCodeResolver.hasExplicitPlusPrefix(sanitizedPhoneNumber)
    self.hasExplicitCountryCode = hasExplicitPlus

    let parsed: PhoneNumber
    if sanitizedPhoneNumber.isEmpty
      || CountryCodeResolver.hasUnsupportedPhoneCharacters(in: sanitizedPhoneNumber)
    {
      parsed = PhoneNumber.notPhoneNumber()
    } else {
      let safeRegion: String
      if let defaultRegionCode {
        safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
      } else {
        safeRegion = CountryCatalog.normalizedDefaultRegionCode()
      }

      let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitizedPhoneNumber)
      let parseInput = CountryCodeResolver.normalizeExtensionForParsing(
        sanitizedPhoneNumber,
        phoneNumberUtility: phoneNumberUtility
      )
      do {
        let candidate = try phoneNumberUtility.parse(
          parseInput,
          withRegion: safeRegion,
          ignoreType: true
        )
        if hasExplicitPlus {
          if CountryCodeResolver.isValidExplicitPlusParse(
            candidate,
            forSanitized: sanitizedPhoneNumber,
            phoneNumberUtility: phoneNumberUtility
          ) {
            parsed = candidate
          } else {
            parsed = PhoneNumber.notPhoneNumber()
          }
        } else if (candidate.numberExtension ?? "") != (split.extensionDigits ?? "") {
          parsed = PhoneNumber.notPhoneNumber()
        } else {
          let rawBodyDigits = CountryCodeResolver.extractASCIIPhoneDigits(from: split.body)
          if CountryCodeResolver.isNonPlusParseDisallowedIDD(
            candidate,
            rawBody: split.body,
            rawBodyDigits: rawBodyDigits,
            parseRegionCode: safeRegion,
            phoneNumberUtility: phoneNumberUtility
          ) {
            parsed = PhoneNumber.notPhoneNumber()
          } else if let subscriberDigits =
            CountryCodeResolver.resolveUnfabricatedNonPlusSubscriberDigits(
              from: rawBodyDigits,
              for: candidate,
              parseRegionCode: safeRegion,
              rawBody: split.body,
              phoneNumberUtility: phoneNumberUtility
            ),
            CountryCodeResolver.isInternationallyFormattable(
              candidate,
              rawSubscriberDigits: subscriberDigits,
              phoneNumberUtility: phoneNumberUtility
            )
          {
            parsed = candidate
          } else {
            parsed = PhoneNumber.notPhoneNumber()
          }
        }
      } catch {
        parsed = PhoneNumber.notPhoneNumber()
      }
    }

    self.parsedPhoneNumber = parsed

    if parsed == PhoneNumber.notPhoneNumber() {
      self.formattedInternational = nil
    } else {
      self.formattedInternational = phoneNumberUtility.format(parsed, toType: .international)
    }
  }

  var hasValidPhoneNumber: Bool {
    if parsedPhoneNumber == PhoneNumber.notPhoneNumber() {
      return false
    } else {
      return true
    }
  }

  func formattedPhoneNumberIfNeeded() -> String? {
    guard hasValidPhoneNumber else {
      return nil
    }

    let formatted = formatPhoneNumber()
    if phoneNumber == formatted {
      return nil
    } else {
      return formatted
    }
  }

  func needsFormatting() -> Bool {
    if formattedPhoneNumberIfNeeded() == nil {
      return false
    } else {
      return true
    }
  }

  func formatPhoneNumber() -> String {
    guard hasValidPhoneNumber else {
      return phoneNumber
    }

    if let formattedInternational {
      return formattedInternational
    }

    return phoneNumberUtility.format(parsedPhoneNumber, toType: .international)
  }

  static func makeInitials(from fullName: String) -> String {
    let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(fullName)
    guard !trimmed.isEmpty && trimmed != "Unknown name" else {
      return "#"
    }

    let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
    let letters = parts.compactMap { part in
      part.first(where: { $0.isLetter || $0.isNumber })
    }

    guard let first = letters.first else {
      return "#"
    }

    if letters.count >= 2, let last = letters.last {
      return "\(first)\(last)".uppercased()
    } else {
      return String(first).uppercased()
    }
  }

  private static func cleanedContactField(
    _ contact: CNContact,
    key: String,
    extractor: (CNContact) -> String
  ) -> String {
    guard contact.isKeyAvailable(key) else {
      return ""
    }

    return CountryCodeResolver.cleanEmailOrURLString(extractor(contact))
  }

  /// Formats a `CNContact`'s primary `.fullName` identity (structured person name, nickname, or
  /// organization name) after stripping non-joiner invisible format scalars and trimming
  /// whitespace on every name slot—formatting `.organization` cards as `.person` whenever
  /// `organizationName` cleans to empty so structured person names or nicknames still render.
  static func primaryFormattedIdentityName(for contact: CNContact) -> String? {
    let prefix = cleanedContactField(contact, key: CNContactNamePrefixKey) { $0.namePrefix }
    let given = cleanedContactField(contact, key: CNContactGivenNameKey) { $0.givenName }
    let middle = cleanedContactField(contact, key: CNContactMiddleNameKey) { $0.middleName }
    let family = cleanedContactField(contact, key: CNContactFamilyNameKey) { $0.familyName }
    let suffix = cleanedContactField(contact, key: CNContactNameSuffixKey) { $0.nameSuffix }
    let nickname = cleanedContactField(contact, key: CNContactNicknameKey) { $0.nickname }
    let organization = cleanedContactField(contact, key: CNContactOrganizationNameKey) {
      $0.organizationName
    }

    let hasPrimaryField =
      !prefix.isEmpty
      || !given.isEmpty
      || !middle.isEmpty
      || !family.isEmpty
      || !suffix.isEmpty
      || !nickname.isEmpty
      || !organization.isEmpty
    guard hasPrimaryField else {
      return nil
    }

    let cleaned = CNMutableContact()
    if contact.isKeyAvailable(CNContactTypeKey)
      && contact.contactType == .organization
      && !organization.isEmpty
    {
      cleaned.contactType = .organization
    } else {
      cleaned.contactType = .person
    }

    cleaned.namePrefix = prefix
    cleaned.givenName = given
    cleaned.middleName = middle
    cleaned.familyName = family
    cleaned.nameSuffix = suffix
    cleaned.nickname = nickname
    cleaned.organizationName = organization

    let fullNameDescriptor = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
    if cleaned.areKeysAvailable([fullNameDescriptor]),
      let formatted = CNContactFormatter.string(from: cleaned, style: .fullName)
    {
      let cleanedFormatted = CountryCodeResolver.cleanEmailOrURLString(formatted)
      if !cleanedFormatted.isEmpty {
        return cleanedFormatted
      }
    }

    if !organization.isEmpty {
      return organization
    }

    if !nickname.isEmpty {
      return nickname
    }

    return nil
  }

  /// Formats a `CNContact`'s phonetic/Furigana person or organization identity when primary
  /// `.fullName` fields are absent, honoring `contactType == .organization` when
  /// `phoneticOrganizationName` is populated.
  static func phoneticFormattedIdentityName(for contact: CNContact) -> String? {
    let phoneticGiven = cleanedContactField(
      contact,
      key: CNContactPhoneticGivenNameKey
    ) {
      $0.phoneticGivenName
    }
    let phoneticMiddle = cleanedContactField(
      contact,
      key: CNContactPhoneticMiddleNameKey
    ) {
      $0.phoneticMiddleName
    }
    let phoneticFamily = cleanedContactField(
      contact,
      key: CNContactPhoneticFamilyNameKey
    ) {
      $0.phoneticFamilyName
    }
    let phoneticOrg = cleanedContactField(
      contact,
      key: CNContactPhoneticOrganizationNameKey
    ) {
      $0.phoneticOrganizationName
    }

    if contact.isKeyAvailable(CNContactTypeKey)
      && contact.contactType == .organization
      && !phoneticOrg.isEmpty
    {
      return phoneticOrg
    }

    if !phoneticGiven.isEmpty || !phoneticMiddle.isEmpty || !phoneticFamily.isEmpty {
      let phoneticContact = CNMutableContact()
      phoneticContact.contactType = .person
      phoneticContact.phoneticGivenName = phoneticGiven
      phoneticContact.phoneticMiddleName = phoneticMiddle
      phoneticContact.phoneticFamilyName = phoneticFamily
      let phoneticDescriptor = CNContactFormatter.descriptorForRequiredKeys(
        for: .phoneticFullName
      )
      if phoneticContact.areKeysAvailable([phoneticDescriptor]),
        let formattedPhonetic = CNContactFormatter.string(
          from: phoneticContact,
          style: .phoneticFullName
        )
      {
        let cleanedPhonetic = CountryCodeResolver.cleanEmailOrURLString(formattedPhonetic)
        if !cleanedPhonetic.isEmpty {
          return cleanedPhonetic
        }
      }

      let joinedPhonetic = [phoneticGiven, phoneticMiddle, phoneticFamily]
        .filter { part in
          if part.isEmpty {
            return false
          } else {
            return true
          }
        }
        .joined(separator: " ")
      if !joinedPhonetic.isEmpty {
        return joinedPhonetic
      }
    }

    if !phoneticOrg.isEmpty {
      return phoneticOrg
    }

    return nil
  }

  /// Resolves the best human-readable identity name for `contact`, starting with cleaned
  /// `CNContactFormatter(.fullName)` output and falling back across `previousFamilyName` /
  /// standalone name affixes, phonetic/Furigana person and organization names, `departmentName`,
  /// and `jobTitle`.
  static func resolvedIdentityName(for contact: CNContact) -> String? {
    if let primary = primaryFormattedIdentityName(for: contact) {
      return primary
    }

    let prefix = cleanedContactField(contact, key: CNContactNamePrefixKey) { $0.namePrefix }
    let given = cleanedContactField(contact, key: CNContactGivenNameKey) { $0.givenName }
    let middle = cleanedContactField(contact, key: CNContactMiddleNameKey) { $0.middleName }
    let family = cleanedContactField(contact, key: CNContactFamilyNameKey) { $0.familyName }
    let previousFamily = cleanedContactField(
      contact,
      key: CNContactPreviousFamilyNameKey
    ) {
      $0.previousFamilyName
    }
    let suffix = cleanedContactField(contact, key: CNContactNameSuffixKey) { $0.nameSuffix }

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

    if let phonetic = phoneticFormattedIdentityName(for: contact) {
      return phonetic
    }

    let jobTitle = cleanedContactField(contact, key: CNContactJobTitleKey) { $0.jobTitle }
    let department = cleanedContactField(contact, key: CNContactDepartmentNameKey) {
      $0.departmentName
    }
    if !jobTitle.isEmpty && !department.isEmpty {
      return "\(jobTitle) • \(department)"
    } else if !department.isEmpty {
      return department
    } else if !jobTitle.isEmpty {
      return jobTitle
    }

    return nil
  }

  /// Resolves a card-level display title across `CardPolishEngine`, `IncompleteCardsEngine`, and
  /// `ContactMerger`, checking `resolvedIdentityName(for:)` first, then non-empty cleaned emails
  /// and sanitized phone numbers before `"Unknown name"`.
  static func resolvedCardDisplayTitle(for contact: CNContact) -> String {
    if let identity = resolvedIdentityName(for: contact) {
      return identity
    }

    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        let email = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
        if !email.isEmpty {
          return email
        }
      }
    }

    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for entry in contact.phoneNumbers {
        let phone = CountryCodeResolver.sanitizeRawPhoneString(entry.value.stringValue)
        if !phone.isEmpty {
          return phone
        }
      }
    }

    return "Unknown name"
  }

  static func makeAvatarColorIndex(for fullName: String) -> Int {
    guard avatarPaletteCount > 0 else {
      return 0
    }

    var hash: UInt64 = 5381
    for scalar in fullName.unicodeScalars {
      hash = ((hash &<< 5) &+ hash) &+ UInt64(scalar.value)
    }

    return Int(hash % UInt64(avatarPaletteCount))
  }
}
