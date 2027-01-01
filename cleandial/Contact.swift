import Contacts
import Foundation
import PhoneNumberKit

struct Contact: Identifiable, @unchecked Sendable {
  struct PrecomputedIdentity: Sendable {
    let name: String
    let initials: String
    let avatarColorIndex: Int
  }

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
  let parseRegionCode: String?
  let initials: String
  let avatarColorIndex: Int

  private let formattedInternational: String?

  var isChecked: Bool = true

  init(
    deviceContact: CNContact,
    devicePhoneNumber: CNLabeledValue<CNPhoneNumber>,
    isChecked: Bool = true,
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    precomputedIdentity: PrecomputedIdentity? = nil,
    parseNonExplicitNumbers: Bool = true
  ) {
    self.id = "\(deviceContact.identifier):\(devicePhoneNumber.identifier)"
    self.deviceContact = deviceContact
    self.devicePhoneNumber = devicePhoneNumber
    self.isChecked = isChecked
    self.phoneNumberUtility = phoneNumberUtility

    if let precomputedIdentity {
      self.name = precomputedIdentity.name
      self.initials = precomputedIdentity.initials
      self.avatarColorIndex = precomputedIdentity.avatarColorIndex
    } else {
      let resolvedName = Self.resolvedIdentityName(for: deviceContact) ?? "Unknown name"
      self.name = resolvedName
      self.initials = Self.makeInitials(from: resolvedName)
      self.avatarColorIndex = Self.makeAvatarColorIndex(for: resolvedName)
    }

    self.phoneNumberLabel = CountryCodeResolver.sanitizedLocalizedLabel(devicePhoneNumber.label)

    let rawPhoneNumber = devicePhoneNumber.value.stringValue
    self.phoneNumber = rawPhoneNumber
    let sanitizedPhoneNumber = CountryCodeResolver.sanitizeRawPhoneString(rawPhoneNumber)
    let hasExplicitPlus = CountryCodeResolver.hasExplicitPlusPrefix(sanitized: sanitizedPhoneNumber)
    self.hasExplicitCountryCode = hasExplicitPlus

    let parsed: PhoneNumber
    let resolvedParseRegion: String?
    var precomputedFormattedInternational: String?
    if sanitizedPhoneNumber.isEmpty
      || (!hasExplicitPlus && !parseNonExplicitNumbers)
    {
      parsed = PhoneNumber.notPhoneNumber()
      resolvedParseRegion = nil
    } else {
      let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitizedPhoneNumber)
      if CountryCodeResolver.hasUnsupportedPhoneCharacters(
        inSanitized: sanitizedPhoneNumber,
        body: split.body
      ) {
        parsed = PhoneNumber.notPhoneNumber()
        resolvedParseRegion = nil
      } else {
        let safeRegion: String
        if let defaultRegionCode {
          safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
        } else {
          safeRegion = CountryCatalog.normalizedDefaultRegionCode()
        }

        resolvedParseRegion = safeRegion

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
            if let formatted = CountryCodeResolver.validatedExplicitPlusInternationalFormat(
              candidate,
              forSanitized: sanitizedPhoneNumber,
              phoneNumberUtility: phoneNumberUtility
            ) {
              parsed = candidate
              precomputedFormattedInternational = formatted
            } else {
              parsed = PhoneNumber.notPhoneNumber()
            }
          } else if (candidate.numberExtension ?? "") != (split.extensionDigits ?? "") {
            parsed = PhoneNumber.notPhoneNumber()
          } else {
            let rawBodyDigits = CountryCodeResolver.extractASCIIPhoneDigits(fromBody: split.body)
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
    }

    self.parseRegionCode = resolvedParseRegion
    self.parsedPhoneNumber = parsed

    if parsed == PhoneNumber.notPhoneNumber() {
      self.formattedInternational = nil
    } else if let precomputedFormattedInternational {
      self.formattedInternational = precomputedFormattedInternational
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

  private static let fullNameFormatterDescriptor =
    CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
  private static let phoneticFullNameFormatterDescriptor =
    CNContactFormatter.descriptorForRequiredKeys(for: .phoneticFullName)
  private static let formatterSafeIdentityKeys: [String] = [
    CNContactTypeKey,
    CNContactNamePrefixKey,
    CNContactGivenNameKey,
    CNContactMiddleNameKey,
    CNContactFamilyNameKey,
    CNContactPreviousFamilyNameKey,
    CNContactNameSuffixKey,
    CNContactNicknameKey,
    CNContactPhoneticGivenNameKey,
    CNContactPhoneticMiddleNameKey,
    CNContactPhoneticFamilyNameKey,
    CNContactPhoneticOrganizationNameKey,
    CNContactOrganizationNameKey,
    CNContactDepartmentNameKey,
    CNContactJobTitleKey,
  ]

  private static func allKeysAvailable(_ keys: [String], on contact: CNContact) -> Bool {
    for key in keys {
      if !contact.isKeyAvailable(key) {
        return false
      }
    }

    return true
  }

  private static func inspectedContactField(
    _ contact: CNContact,
    key: String,
    extractor: (CNContact) -> String
  ) -> (value: String, wasMutated: Bool) {
    guard contact.isKeyAvailable(key) else {
      return (value: "", wasMutated: false)
    }

    let raw = extractor(contact)
    let cleaned = CountryCodeResolver.cleanEmailOrURLString(raw)
    if cleaned == raw {
      return (value: cleaned, wasMutated: false)
    } else {
      return (value: cleaned, wasMutated: true)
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
    let prefix = inspectedContactField(contact, key: CNContactNamePrefixKey) { $0.namePrefix }
    let given = inspectedContactField(contact, key: CNContactGivenNameKey) { $0.givenName }
    let middle = inspectedContactField(contact, key: CNContactMiddleNameKey) { $0.middleName }
    let family = inspectedContactField(contact, key: CNContactFamilyNameKey) { $0.familyName }
    let suffix = inspectedContactField(contact, key: CNContactNameSuffixKey) { $0.nameSuffix }
    let nickname = inspectedContactField(contact, key: CNContactNicknameKey) { $0.nickname }
    let organization = inspectedContactField(contact, key: CNContactOrganizationNameKey) {
      $0.organizationName
    }

    let hasPrimaryField =
      !prefix.value.isEmpty
      || !given.value.isEmpty
      || !middle.value.isEmpty
      || !family.value.isEmpty
      || !suffix.value.isEmpty
      || !nickname.value.isEmpty
      || !organization.value.isEmpty
    guard hasPrimaryField else {
      return nil
    }

    let isOrganizationType =
      contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization
    let needsOrganizationToPersonFallback = isOrganizationType && organization.value.isEmpty
    let anyFieldMutated =
      prefix.wasMutated
      || given.wasMutated
      || middle.wasMutated
      || family.wasMutated
      || suffix.wasMutated
      || nickname.wasMutated
      || organization.wasMutated

    let formattingTarget: CNContact
    if !anyFieldMutated
      && !needsOrganizationToPersonFallback
      && allKeysAvailable(formatterSafeIdentityKeys, on: contact)
      && contact.areKeysAvailable([fullNameFormatterDescriptor])
    {
      formattingTarget = contact
    } else {
      let cleaned = CNMutableContact()
      if isOrganizationType && !organization.value.isEmpty {
        cleaned.contactType = .organization
      } else {
        cleaned.contactType = .person
      }

      cleaned.namePrefix = prefix.value
      cleaned.givenName = given.value
      cleaned.middleName = middle.value
      cleaned.familyName = family.value
      cleaned.nameSuffix = suffix.value
      cleaned.nickname = nickname.value
      cleaned.organizationName = organization.value
      formattingTarget = cleaned
    }

    if formattingTarget.areKeysAvailable([fullNameFormatterDescriptor]),
      let formatted = CNContactFormatter.string(from: formattingTarget, style: .fullName)
    {
      let cleanedFormatted = CountryCodeResolver.cleanEmailOrURLString(formatted)
      if !cleanedFormatted.isEmpty {
        return cleanedFormatted
      }
    }

    if !organization.value.isEmpty {
      return organization.value
    }

    if !nickname.value.isEmpty {
      return nickname.value
    }

    return nil
  }

  /// Formats a `CNContact`'s phonetic/Furigana person or organization identity when primary
  /// `.fullName` fields are absent, honoring `contactType == .organization` when
  /// `phoneticOrganizationName` is populated.
  static func phoneticFormattedIdentityName(for contact: CNContact) -> String? {
    let phoneticGiven = inspectedContactField(
      contact,
      key: CNContactPhoneticGivenNameKey
    ) {
      $0.phoneticGivenName
    }
    let phoneticMiddle = inspectedContactField(
      contact,
      key: CNContactPhoneticMiddleNameKey
    ) {
      $0.phoneticMiddleName
    }
    let phoneticFamily = inspectedContactField(
      contact,
      key: CNContactPhoneticFamilyNameKey
    ) {
      $0.phoneticFamilyName
    }
    let phoneticOrg = inspectedContactField(
      contact,
      key: CNContactPhoneticOrganizationNameKey
    ) {
      $0.phoneticOrganizationName
    }

    let isOrganizationType =
      contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization
    if isOrganizationType && !phoneticOrg.value.isEmpty {
      return phoneticOrg.value
    }

    if !phoneticGiven.value.isEmpty
      || !phoneticMiddle.value.isEmpty
      || !phoneticFamily.value.isEmpty
    {
      let anyPhoneticMutated =
        phoneticGiven.wasMutated
        || phoneticMiddle.wasMutated
        || phoneticFamily.wasMutated
      let formattingTarget: CNContact
      if !anyPhoneticMutated
        && !isOrganizationType
        && allKeysAvailable(formatterSafeIdentityKeys, on: contact)
        && contact.areKeysAvailable([phoneticFullNameFormatterDescriptor])
      {
        formattingTarget = contact
      } else {
        let phoneticContact = CNMutableContact()
        phoneticContact.contactType = .person
        phoneticContact.phoneticGivenName = phoneticGiven.value
        phoneticContact.phoneticMiddleName = phoneticMiddle.value
        phoneticContact.phoneticFamilyName = phoneticFamily.value
        formattingTarget = phoneticContact
      }

      if formattingTarget.areKeysAvailable([phoneticFullNameFormatterDescriptor]),
        let formattedPhonetic = CNContactFormatter.string(
          from: formattingTarget,
          style: .phoneticFullName
        )
      {
        let cleanedPhonetic = CountryCodeResolver.cleanEmailOrURLString(formattedPhonetic)
        if !cleanedPhonetic.isEmpty {
          return cleanedPhonetic
        }
      }

      let joinedPhonetic = [phoneticGiven.value, phoneticMiddle.value, phoneticFamily.value]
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

    if !phoneticOrg.value.isEmpty {
      return phoneticOrg.value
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
