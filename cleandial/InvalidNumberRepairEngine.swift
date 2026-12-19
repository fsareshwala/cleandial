import Contacts
import Foundation
import PhoneNumberKit

// MARK: - Inline Smart Repair Models

enum InvalidRepairAction: Equatable, Sendable {
  case splitNumbers([String])
  case convertVanity(formatted: String)
  case stripLabelAnnotation(formatted: String)
  case moveToEmail(email: String)
  case keepShortCode

  var analyticsKind: String {
    switch self {
    case .splitNumbers:
      "split_numbers"
    case .convertVanity:
      "convert_vanity"
    case .stripLabelAnnotation:
      "strip_label_annotation"
    case .moveToEmail:
      "move_to_email"
    case .keepShortCode:
      "keep_short_code"
    }
  }

  var actionButtonTitle: String {
    switch self {
    case .splitNumbers(let numbers):
      "Split into \(numbers.count)"
    case .convertVanity(let formatted), .stripLabelAnnotation(let formatted):
      "Use \(formatted)"
    case .moveToEmail:
      "Move to Email"
    case .keepShortCode:
      "Keep Code"
    }
  }

  var actionSystemImage: String {
    switch self {
    case .splitNumbers:
      "arrow.triangle.branch"
    case .convertVanity:
      "character.textbox"
    case .stripLabelAnnotation:
      "tag.slash"
    case .moveToEmail:
      "envelope.badge"
    case .keepShortCode:
      "checkmark.shield"
    }
  }
}

struct InvalidNumberItem: Identifiable, @unchecked Sendable {
  let id: String
  let contact: Contact
  let diagnosis: String
  let proposedPreview: String?
  let repairAction: InvalidRepairAction?
}

// MARK: - Invalid Number Analyzer & Pure Mutator

enum InvalidNumberAnalyzer {
  static func analyze(
    contacts: [Contact],
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> [InvalidNumberItem] {
    return contacts.map { contact in
      analyzeSingle(
        contact: contact,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility
      )
    }
  }

  static func analyzeSingle(
    contact: Contact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> InvalidNumberItem {
    let raw = contact.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)

    // 1. Misplaced email address in a phone number field.
    if let detectedEmail = detectEmailAddress(in: raw) {
      return InvalidNumberItem(
        id: contact.id,
        contact: contact,
        diagnosis: "Email address in phone field",
        proposedPreview: detectedEmail,
        repairAction: .moveToEmail(email: detectedEmail)
      )
    }

    // 2. Multi-number string stuffed into a single phone field (e.g. "415-555-0100 / 415-555-0101").
    if let splitFormatted = detectMultiNumberField(
      raw: raw,
      on: contact.deviceContact,
      label: contact.devicePhoneNumber.label,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    ) {
      return InvalidNumberItem(
        id: contact.id,
        contact: contact,
        diagnosis: "\(splitFormatted.count) numbers in one field",
        proposedPreview: splitFormatted.joined(separator: " • "),
        repairAction: .splitNumbers(splitFormatted)
      )
    }

    // 3. Complete phone number with an unparenthesized leading/trailing label annotation
    // (e.g. "+49 30 123456 Fax", "+49 30 12345 Work", "Tel: 415-555-0100").
    if let strippedFormatted = detectLabelAnnotatedPhoneNumber(
      raw: raw,
      on: contact.deviceContact,
      label: contact.devicePhoneNumber.label,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    ) {
      return InvalidNumberItem(
        id: contact.id,
        contact: contact,
        diagnosis: "Phone label in number field",
        proposedPreview: strippedFormatted,
        repairAction: .stripLabelAnnotation(formatted: strippedFormatted)
      )
    }

    // 4. Alphanumeric vanity phone number (e.g. "1-800-MY-APPLE", "+1 800-FLOWERS").
    if let vanityFormatted = detectVanityPhoneNumber(
      raw: raw,
      on: contact.deviceContact,
      label: contact.devicePhoneNumber.label,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    ) {
      return InvalidNumberItem(
        id: contact.id,
        contact: contact,
        diagnosis: "Vanity phone number",
        proposedPreview: vanityFormatted,
        repairAction: .convertVanity(formatted: vanityFormatted)
      )
    }

    // 5. Intentional carrier, voicemail, emergency, or SMS short code (e.g. "*86", "#646#", "611").
    if isShortOrServiceCode(raw) {
      return InvalidNumberItem(
        id: contact.id,
        contact: contact,
        diagnosis: "Carrier or service short code",
        proposedPreview: nil,
        repairAction: .keepShortCode
      )
    }

    // 5. General unparseable number with specific diagnostic hint.
    let diagnosis = diagnoseUnparseableReason(raw)
    return InvalidNumberItem(
      id: contact.id,
      contact: contact,
      diagnosis: diagnosis,
      proposedPreview: nil,
      repairAction: nil
    )
  }

  /// Applies a non-ignore `InvalidRepairAction` to a copy of the item's `CNContact`.
  static func makeRepairedContact(
    for item: InvalidNumberItem,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> CNMutableContact? {
    guard let action = item.repairAction else {
      return nil
    }

    guard let mutable = item.contact.deviceContact.mutableCopy() as? CNMutableContact else {
      return nil
    }

    guard
      let targetIndex = findPhoneIndex(
        of: item.contact.devicePhoneNumber,
        in: mutable.phoneNumbers
      )
    else {
      return nil
    }

    let originalLabeled = mutable.phoneNumbers[targetIndex]

    switch action {
    case .keepShortCode:
      return nil

    case .convertVanity(let formatted), .stripLabelAnnotation(let formatted):
      mutable.phoneNumbers[targetIndex] = originalLabeled.settingValue(
        CNPhoneNumber(stringValue: formatted)
      )
      mutable.phoneNumbers = ContactStoreService.collapseTouchedExplicitPlusDuplicates(
        in: mutable.phoneNumbers,
        touchedIndices: [targetIndex],
        phoneNumberUtility: phoneNumberUtility
      )
      return mutable

    case .splitNumbers(let formattedList):
      guard let firstNumber = formattedList.first else {
        return nil
      }

      mutable.phoneNumbers[targetIndex] = originalLabeled.settingValue(
        CNPhoneNumber(stringValue: firstNumber)
      )
      if formattedList.count > 1 {
        var insertionOffset = 1
        for extra in formattedList.dropFirst() {
          let extraLabeled = CNLabeledValue(
            label: originalLabeled.label,
            value: CNPhoneNumber(stringValue: extra)
          )
          mutable.phoneNumbers.insert(extraLabeled, at: targetIndex + insertionOffset)
          insertionOffset += 1
        }
      }

      let touchedIndices = Set(targetIndex..<(targetIndex + formattedList.count))
      mutable.phoneNumbers = ContactStoreService.collapseTouchedExplicitPlusDuplicates(
        in: mutable.phoneNumbers,
        touchedIndices: touchedIndices,
        phoneNumberUtility: phoneNumberUtility
      )
      return mutable

    case .moveToEmail(let email):
      guard mutable.isKeyAvailable(CNContactEmailAddressesKey) else {
        return nil
      }

      mutable.phoneNumbers.remove(at: targetIndex)
      let lowerTarget = email.lowercased()
      let alreadyHasEmail = mutable.emailAddresses.contains { existing in
        let cleaned = String(existing.value).trimmingCharacters(in: .whitespacesAndNewlines)
          .lowercased()
        return cleaned == lowerTarget
      }

      if !alreadyHasEmail {
        let emailLabel: String?
        if let rawLabel = originalLabeled.label,
          rawLabel == CNLabelHome || rawLabel == CNLabelWork || rawLabel == CNLabelOther
        {
          emailLabel = rawLabel
        } else {
          emailLabel = CNLabelOther
        }

        mutable.emailAddresses.append(
          CNLabeledValue(label: emailLabel, value: email as NSString)
        )
      }

      return mutable
    }
  }

  // MARK: - Detection Helpers

  private static func detectEmailAddress(in raw: String) -> String? {
    var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if candidate.lowercased().hasPrefix("mailto:") {
      candidate = String(candidate.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    guard !candidate.isEmpty && !candidate.contains(where: { $0.isWhitespace }) else {
      return nil
    }

    let disallowedDelimiters: Set<Character> = [
      ":", "/", "\\", ";", ",", "<", ">", "\"", "(", ")", "[", "]",
    ]
    if candidate.contains(where: { disallowedDelimiters.contains($0) }) {
      return nil
    }

    let parts = candidate.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2 else {
      return nil
    }

    let local = parts[0]
    let domain = parts[1]
    guard !local.isEmpty && !local.hasPrefix(".") && !local.hasSuffix(".") else {
      return nil
    }

    guard domain.count >= 4 && domain.contains(".") else {
      return nil
    }

    guard !domain.hasPrefix(".") && !domain.hasSuffix(".") else {
      return nil
    }

    let hasDomainLetter = domain.contains { $0.isLetter }
    if hasDomainLetter {
      return candidate.lowercased()
    } else {
      return nil
    }
  }

  private static func detectMultiNumberField(
    raw: String,
    on deviceContact: CNContact,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> [String]? {
    // Do not split multi-pause DTMF conference dial strings (such as "+16699006833,,8582345678").
    if raw.contains(",,") || raw.contains(";;") {
      return nil
    }

    // Preserve RFC3966 ";ext=" extensions instead of splitting them on semicolon.
    let lowered = raw.lowercased()
    var normalizedSeparators = raw
    if !lowered.contains(";ext=") {
      normalizedSeparators = normalizedSeparators.replacingOccurrences(of: ";", with: "|")
    }

    let textDelimiters = [" / ", "/", "\n", "\r", ",", " | ", "|", " or ", " OR ", " & "]
    var working = normalizedSeparators
    for delimiter in textDelimiters {
      working = working.replacingOccurrences(of: delimiter, with: "\u{001F}")
    }

    let rawParts = working
      .split(separator: "\u{001F}")
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    guard rawParts.count >= 2 && rawParts.count <= 5 else {
      return nil
    }

    var formattedResults: [String] = []
    var seenFormatted: Set<String> = []

    for segment in rawParts {
      guard
        let formatted = resolveCandidatePhoneString(
          segment,
          on: deviceContact,
          label: label,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        return nil
      }

      if !seenFormatted.contains(formatted) {
        seenFormatted.insert(formatted)
        formattedResults.append(formatted)
      }
    }

    if formattedResults.count >= 2 {
      return formattedResults
    } else {
      return nil
    }
  }

  private static let phoneLabelAnnotationTokens: Set<String> = [
    "alt",
    "applewatch",
    "business",
    "cell",
    "cellphone",
    "cellular",
    "company",
    "corporate",
    "desk",
    "dir",
    "direct",
    "facetime",
    "facsimile",
    "fax",
    "hm",
    "home",
    "hq",
    "iphone",
    "landline",
    "main",
    "mob",
    "mobile",
    "ofc",
    "office",
    "other",
    "pager",
    "personal",
    "pgr",
    "ph",
    "phone",
    "pref",
    "primary",
    "private",
    "reception",
    "signal",
    "sms",
    "switchboard",
    "tdd",
    "tel",
    "telegram",
    "telephone",
    "telex",
    "tty",
    "voice",
    "voicemail",
    "whatsapp",
    "wk",
    "work",
  ]

  private static func detectLabelAnnotatedPhoneNumber(
    raw: String,
    on deviceContact: CNContact,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    guard !sanitized.isEmpty && !sanitized.contains("@") && hasBalancedParentheses(in: sanitized)
    else {
      return nil
    }

    if let strippedWhole = stripUnparenthesizedEdgePhoneLabels(from: sanitized) {
      if let resolved = resolveCandidatePhoneString(
        strippedWhole,
        on: deviceContact,
        label: label,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility
      ) {
        return resolved
      }
    }

    let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
    if let ext = split.extensionDigits, !ext.isEmpty {
      if let strippedBody = stripUnparenthesizedEdgePhoneLabels(from: split.body) {
        let candidateWithExt = "\(strippedBody) ext. \(ext)"
        if let resolved = resolveCandidatePhoneString(
          candidateWithExt,
          on: deviceContact,
          label: label,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile,
          phoneNumberUtility: phoneNumberUtility
        ) {
          return resolved
        }
      }
    }

    return nil
  }

  private static func stripUnparenthesizedEdgePhoneLabels(from text: String) -> String? {
    let leadingResult = stripLeadingUnparenthesizedLabels(from: text)
    let trailingResult = stripTrailingUnparenthesizedLabels(from: leadingResult.stripped)
    let totalRemoved = leadingResult.count + trailingResult.count
    guard totalRemoved > 0 else {
      return nil
    }

    let cleaned = trailingResult.stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty {
      return nil
    }

    return cleaned
  }

  private static func stripLeadingUnparenthesizedLabels(
    from text: String
  ) -> (stripped: String, count: Int) {
    var working = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var removedCount = 0

    while removedCount < 3 && !working.isEmpty {
      var wordEnd = working.startIndex
      while wordEnd < working.endIndex && isASCIILetter(working[wordEnd]) {
        wordEnd = working.index(after: wordEnd)
      }

      if wordEnd == working.startIndex || wordEnd == working.endIndex {
        break
      }

      let token = String(working[working.startIndex..<wordEnd]).lowercased()
      guard phoneLabelAnnotationTokens.contains(token) else {
        break
      }

      let nextChar = working[wordEnd]
      guard nextChar == "." || isEdgeLabelDelimiter(nextChar) else {
        break
      }

      var remainderStart = wordEnd
      if working[remainderStart] == "." {
        remainderStart = working.index(after: remainderStart)
      }

      var sawDelimiter = (nextChar == ".")
      while remainderStart < working.endIndex && isEdgeLabelDelimiter(working[remainderStart]) {
        sawDelimiter = true
        remainderStart = working.index(after: remainderStart)
      }

      guard sawDelimiter && remainderStart < working.endIndex else {
        break
      }

      working = String(working[remainderStart...])
      removedCount += 1
    }

    return (working, removedCount)
  }

  private static func stripTrailingUnparenthesizedLabels(
    from text: String
  ) -> (stripped: String, count: Int) {
    var working = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var removedCount = 0

    while removedCount < 3 && !working.isEmpty {
      var wordEnd = working.endIndex
      let lastIndex = working.index(before: wordEnd)
      if working[lastIndex] == "." {
        wordEnd = lastIndex
      }

      if wordEnd == working.startIndex {
        break
      }

      var wordStart = wordEnd
      while wordStart > working.startIndex {
        let prevIndex = working.index(before: wordStart)
        if isASCIILetter(working[prevIndex]) {
          wordStart = prevIndex
        } else {
          break
        }
      }

      if wordStart == wordEnd || wordStart == working.startIndex {
        break
      }

      let token = String(working[wordStart..<wordEnd]).lowercased()
      guard phoneLabelAnnotationTokens.contains(token) else {
        break
      }

      let precedingIndex = working.index(before: wordStart)
      guard isEdgeLabelDelimiter(working[precedingIndex]) else {
        break
      }

      var trimmedEnd = wordStart
      while trimmedEnd > working.startIndex {
        let idx = working.index(before: trimmedEnd)
        if isEdgeLabelDelimiter(working[idx]) {
          trimmedEnd = idx
        } else {
          break
        }
      }

      guard trimmedEnd > working.startIndex else {
        break
      }

      working = String(working[..<trimmedEnd])
      removedCount += 1
    }

    return (working, removedCount)
  }

  private static func hasBalancedParentheses(in text: String) -> Bool {
    var depth = 0
    for scalar in text.unicodeScalars {
      if scalar == "(" || scalar == "\u{FF08}" || scalar == "[" {
        depth += 1
      } else if scalar == ")" || scalar == "\u{FF09}" || scalar == "]" {
        if depth == 0 {
          return false
        }

        depth -= 1
      }
    }

    if depth == 0 {
      return true
    } else {
      return false
    }
  }

  private static func isASCIILetter(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
      return false
    }

    if (scalar.value >= 65 && scalar.value <= 90)
      || (scalar.value >= 97 && scalar.value <= 122)
    {
      return true
    } else {
      return false
    }
  }

  private static func isEdgeLabelDelimiter(_ ch: Character) -> Bool {
    if ch.isWhitespace
      || ch == ":"
      || ch == "-"
      || ch == "\u{2013}"
      || ch == "\u{2014}"
      || ch == ","
    {
      return true
    } else {
      return false
    }
  }

  private static func detectVanityPhoneNumber(
    raw: String,
    on deviceContact: CNContact,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    guard !sanitized.isEmpty && !sanitized.contains("@") else {
      return nil
    }

    let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
    let body = split.body

    var hasKeypadLetter = false
    var leadingPrefixDigitCount = 0
    var parenDepth = 0
    var translatedBody = ""
    var currentWord = ""
    var alphabeticWords: [String] = []

    for scalar in body.unicodeScalars {
      if scalar == "(" || scalar == "\u{FF08}" {
        if !currentWord.isEmpty {
          alphabeticWords.append(currentWord)
          currentWord = ""
        }

        parenDepth += 1
        translatedBody.unicodeScalars.append(scalar)
        continue
      }

      if scalar == ")" || scalar == "\u{FF09}" {
        if !currentWord.isEmpty {
          alphabeticWords.append(currentWord)
          currentWord = ""
        }

        if parenDepth == 0 {
          return nil
        }

        parenDepth -= 1
        translatedBody.unicodeScalars.append(scalar)
        continue
      }

      if parenDepth > 0 && scalar.properties.isAlphabetic {
        return nil
      }

      if let mapped = mapVanityLetterToDigit(scalar) {
        hasKeypadLetter = true
        currentWord.append(String(scalar).lowercased())
        translatedBody.append(mapped)
      } else {
        if !currentWord.isEmpty {
          alphabeticWords.append(currentWord)
          currentWord = ""
        }

        if scalar.value >= 48 && scalar.value <= 57 {
          if !hasKeypadLetter {
            leadingPrefixDigitCount += 1
          }
        } else if scalar.properties.isAlphabetic {
          return nil
        }

        translatedBody.unicodeScalars.append(scalar)
      }
    }

    if !currentWord.isEmpty {
      alphabeticWords.append(currentWord)
    }

    // Never translate phone label / annotation words ("Fax", "Work", "Home", "Mobile", etc.)
    // into bogus vanity keypad digits.
    let containsLabelWord = alphabeticWords.contains { word in
      return phoneLabelAnnotationTokens.contains(word)
    }
    if containsLabelWord {
      return nil
    }

    // Require balanced parentheses and at least 2 leading numeric prefix digits before the first
    // vanity letter (such as 800, 1-800, 0800, +1 888) so notes like "Call 9am-5pm", "Office", or
    // "415-2345 (Fax)" are never converted.
    guard parenDepth == 0 && hasKeypadLetter && leadingPrefixDigitCount >= 2 else {
      return nil
    }

    var candidateString = translatedBody
    if let ext = split.extensionDigits, !ext.isEmpty {
      candidateString += " ext. \(ext)"
    }

    return resolveCandidatePhoneString(
      candidateString,
      on: deviceContact,
      label: label,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    )
  }

  private static func resolveCandidatePhoneString(
    _ rawCandidate: String,
    on deviceContact: CNContact,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let labeled = CNLabeledValue(
      label: label,
      value: CNPhoneNumber(stringValue: rawCandidate)
    )
    let candidateContact = Contact(
      deviceContact: deviceContact,
      devicePhoneNumber: labeled,
      phoneNumberUtility: phoneNumberUtility
    )

    if candidateContact.hasExplicitCountryCode {
      guard candidateContact.hasValidPhoneNumber else {
        return nil
      }

      let sanitized = CountryCodeResolver.sanitizeRawPhoneString(rawCandidate)
      let safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
      let normalizedInput = CountryCodeResolver.normalizeExtensionForParsing(sanitized)
      guard
        let strictParsed = try? phoneNumberUtility.parse(
          normalizedInput,
          withRegion: safeRegion,
          ignoreType: false
        ),
        CountryCodeResolver.isValidExplicitPlusParse(
          strictParsed,
          forSanitized: sanitized,
          phoneNumberUtility: phoneNumberUtility
        )
      else {
        return nil
      }

      return candidateContact.formatPhoneNumber()
    }

    if let resolution = CountryCodeResolver.resolve(
      for: candidateContact,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      profile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    ) {
      if resolution.confidence == .high {
        return resolution.selectedCandidate.internationalPreview
      }
    }

    return nil
  }

  private static func mapVanityLetterToDigit(_ scalar: UnicodeScalar) -> Character? {
    switch scalar.value {
    case 65...67, 97...99:
      return "2"
    case 68...70, 100...102:
      return "3"
    case 71...73, 103...105:
      return "4"
    case 74...76, 106...108:
      return "5"
    case 77...79, 109...111:
      return "6"
    case 80...83, 112...115:
      return "7"
    case 84...86, 116...118:
      return "8"
    case 87...90, 119...122:
      return "9"
    default:
      return nil
    }
  }

  private static func isShortOrServiceCode(_ raw: String) -> Bool {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    guard !sanitized.isEmpty && !CountryCodeResolver.hasExplicitPlusPrefix(sanitized) else {
      return false
    }

    var digitCount = 0
    var hasStarOrHash = false

    for scalar in sanitized.unicodeScalars {
      let v = scalar.value
      if v >= 48 && v <= 57 {
        digitCount += 1
      } else if v == 42 || v == 35 {
        hasStarOrHash = true
      } else if v == 32 || v == 45 {
        continue
      } else {
        return false
      }
    }

    if hasStarOrHash {
      if digitCount >= 1 && digitCount <= 8 {
        return true
      } else {
        return false
      }
    }

    if digitCount >= 3 && digitCount <= 6 {
      return true
    } else {
      return false
    }
  }

  private static func diagnoseUnparseableReason(_ raw: String) -> String {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    if sanitized.isEmpty {
      return "Empty phone number"
    }

    if CountryCodeResolver.hasInvalidZeroCountryCallingPrefix(sanitized) {
      return "Invalid +0 country prefix"
    }

    let hasLetters = sanitized.unicodeScalars.contains { $0.properties.isAlphabetic }
    let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
    let bodyHasLetters = split.body.unicodeScalars.contains { $0.properties.isAlphabetic }
    if hasLetters && bodyHasLetters {
      return "Contains non-phone text"
    }

    let digits = CountryCodeResolver.extractASCIIPhoneDigits(from: split.body)
    if digits.count < 7 {
      let word: String
      if digits.count == 1 {
        word = "digit"
      } else {
        word = "digits"
      }

      return "Too short (\(digits.count) \(word))"
    }

    if digits.count > 15 {
      return "Too long (\(digits.count) digits)"
    }

    return "Unrecognized number format"
  }

  private static func findPhoneIndex(
    of target: CNLabeledValue<CNPhoneNumber>,
    in phoneNumbers: [CNLabeledValue<CNPhoneNumber>]
  ) -> Int? {
    if let match = phoneNumbers.firstIndex(where: { $0.identifier == target.identifier }) {
      return match
    }

    return phoneNumbers.firstIndex(of: target)
  }
}
