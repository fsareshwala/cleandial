import Contacts
import PhoneNumberKit

extension PhoneNumberFormat {
  static let allOptions: [PhoneNumberFormat] = [.international, .national, .e164]

  var displayName: String {
    switch self {
    case .international:
      "International"
    case .national:
      "National"
    case .e164:
      "e.164"
    }
  }

  var analyticsName: String {
    switch self {
    case .e164:
      "E164"
    case .international:
      "International"
    case .national:
      "National"
    }
  }
}

struct Contact: Identifiable, @unchecked Sendable {
  static let sharedPhoneNumberUtility = PhoneNumberUtility()
  static let avatarPaletteCount = 8

  let id = UUID()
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
  private let formattedNational: String?
  private let formattedE164: String?

  var isChecked: Bool = true

  init(
    deviceContact: CNContact,
    devicePhoneNumber: CNLabeledValue<CNPhoneNumber>,
    isChecked: Bool = true,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) {
    self.deviceContact = deviceContact
    self.devicePhoneNumber = devicePhoneNumber
    self.isChecked = isChecked
    self.phoneNumberUtility = phoneNumberUtility

    let resolvedName =
      CNContactFormatter.string(from: deviceContact, style: .fullName) ?? "Unknown name"
    self.name = resolvedName
    self.initials = Self.makeInitials(from: resolvedName)
    self.avatarColorIndex = Self.makeAvatarColorIndex(for: resolvedName)

    if let label = devicePhoneNumber.label {
      self.phoneNumberLabel = CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: label)
    } else {
      self.phoneNumberLabel = ""
    }

    let rawPhoneNumber = devicePhoneNumber.value.stringValue
    self.phoneNumber = rawPhoneNumber
    let sanitizedPhoneNumber = CountryCodeResolver.sanitizeRawPhoneString(rawPhoneNumber)
    if sanitizedPhoneNumber.hasPrefix("+") {
      self.hasExplicitCountryCode = true
    } else {
      self.hasExplicitCountryCode = false
    }

    let parsed: PhoneNumber
    do {
      parsed = try phoneNumberUtility.parse(sanitizedPhoneNumber, ignoreType: true)
    } catch {
      parsed = PhoneNumber.notPhoneNumber()
    }

    self.parsedPhoneNumber = parsed

    if parsed == PhoneNumber.notPhoneNumber() {
      self.formattedInternational = nil
      self.formattedNational = nil
      self.formattedE164 = nil
    } else {
      self.formattedInternational = phoneNumberUtility.format(parsed, toType: .international)
      self.formattedNational = phoneNumberUtility.format(parsed, toType: .national)
      self.formattedE164 = phoneNumberUtility.format(parsed, toType: .e164)
    }
  }

  var hasValidPhoneNumber: Bool {
    if parsedPhoneNumber == PhoneNumber.notPhoneNumber() {
      return false
    } else {
      return true
    }
  }

  func formattedPhoneNumberIfNeeded(for format: PhoneNumberFormat) -> String? {
    guard hasValidPhoneNumber else {
      return nil
    }

    let formatted = formatPhoneNumber(format)
    if phoneNumber == formatted {
      return nil
    } else {
      return formatted
    }
  }

  func needsFormatting(toFormat: PhoneNumberFormat) -> Bool {
    if formattedPhoneNumberIfNeeded(for: toFormat) == nil {
      return false
    } else {
      return true
    }
  }

  func formatPhoneNumber(_ toFormat: PhoneNumberFormat) -> String {
    switch toFormat {
    case .international:
      if let formattedInternational {
        return formattedInternational
      }

      return phoneNumberUtility.format(parsedPhoneNumber, toType: .international)
    case .national:
      if let formattedNational {
        return formattedNational
      }

      return phoneNumberUtility.format(parsedPhoneNumber, toType: .national)
    case .e164:
      if let formattedE164 {
        return formattedE164
      }

      return phoneNumberUtility.format(parsedPhoneNumber, toType: .e164)
    }
  }

  static func makeInitials(from fullName: String) -> String {
    let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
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
