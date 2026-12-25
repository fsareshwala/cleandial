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

    let formattedFullName: String?
    if let rawFullName = CNContactFormatter.string(from: deviceContact, style: .fullName) {
      formattedFullName = CountryCodeResolver.trimInvisibleAndWhitespace(rawFullName)
    } else {
      formattedFullName = nil
    }

    let resolvedName: String
    if let formattedFullName, !formattedFullName.isEmpty {
      resolvedName = formattedFullName
    } else if deviceContact.isKeyAvailable(CNContactOrganizationNameKey) {
      let trimmedOrg = CountryCodeResolver.trimInvisibleAndWhitespace(
        deviceContact.organizationName
      )
      if !trimmedOrg.isEmpty {
        resolvedName = trimmedOrg
      } else {
        resolvedName = "Unknown name"
      }
    } else {
      resolvedName = "Unknown name"
    }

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
