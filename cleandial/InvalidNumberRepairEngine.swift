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
    let safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    return contacts.map { contact in
      analyzeSingle(
        contact: contact,
        defaultRegionCode: safeRegion,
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
    let raw = CountryCodeResolver.trimInvisibleAndWhitespace(contact.phoneNumber)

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
      contactName: contact.name,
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
      contactName: contact.name,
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
      contactName: contact.name,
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
    let diagnosis = diagnoseUnparseableReason(
      raw,
      defaultRegionCode: defaultRegionCode,
      phoneNumberUtility: phoneNumberUtility
    )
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
    defaultRegionCode: String? = nil,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility
  ) -> CNMutableContact? {
    guard let action = item.repairAction else {
      return nil
    }

    guard let mutable = item.contact.deviceContact.mutableCopy() as? CNMutableContact else {
      return nil
    }

    guard mutable.isKeyAvailable(CNContactPhoneNumbersKey) else {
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
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
      return mutable

    case .splitNumbers(let formattedList):
      guard let firstNumber = formattedList.first else {
        return nil
      }

      let splitLabel: String?
      if let rawLabel = originalLabeled.label {
        let cleaned = CountryCodeResolver.cleanEmailOrURLString(rawLabel)
        if cleaned.isEmpty {
          splitLabel = nil
        } else {
          splitLabel = cleaned
        }
      } else {
        splitLabel = nil
      }

      mutable.phoneNumbers[targetIndex] = originalLabeled.settingLabel(
        splitLabel,
        value: CNPhoneNumber(stringValue: firstNumber)
      )
      if formattedList.count > 1 {
        var insertionOffset = 1
        for extra in formattedList.dropFirst() {
          let extraLabeled = CNLabeledValue(
            label: splitLabel,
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
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility
      )
      return mutable

    case .moveToEmail(let email):
      guard mutable.isKeyAvailable(CNContactEmailAddressesKey) else {
        return nil
      }

      mutable.phoneNumbers.remove(at: targetIndex)
      let trimmedEmail = CountryCodeResolver.cleanEmailOrURLString(email)
      guard !trimmedEmail.isEmpty else {
        return mutable
      }

      let lowerTarget = trimmedEmail.lowercased()
      let alreadyHasEmail = mutable.emailAddresses.contains { existing in
        let cleaned = CountryCodeResolver.cleanEmailOrURLString(String(existing.value))
          .lowercased()
        return cleaned == lowerTarget
      }

      if !alreadyHasEmail {
        let cleanedOrigLabel = CountryCodeResolver.cleanEmailOrURLString(
          originalLabeled.label ?? ""
        )
        let emailLabel: String?
        if cleanedOrigLabel == CNLabelHome
          || cleanedOrigLabel == CNLabelWork
          || cleanedOrigLabel == CNLabelOther
        {
          emailLabel = cleanedOrigLabel
        } else {
          emailLabel = CNLabelOther
        }

        mutable.emailAddresses.append(
          CNLabeledValue(label: emailLabel, value: trimmedEmail as NSString)
        )
      }

      return mutable
    }
  }

  // MARK: - Detection Helpers

  private static let disallowedEmailDelimiters: Set<Character> = [
    ":", "/", "\\", ";", ",", "<", ">", "\"", "(", ")", "[", "]", "{", "}",
    "?", "=", "&", "#",
    "\u{FF08}", "\u{FF09}", "\u{FF3B}", "\u{FF3D}",
  ]

  private static func detectEmailAddress(in raw: String) -> String? {
    var candidate = CountryCodeResolver.cleanEmailOrURLString(raw)
    if candidate.lowercased().hasPrefix("mailto:") {
      candidate = CountryCodeResolver.cleanEmailOrURLString(String(candidate.dropFirst(7)))
    }

    guard !candidate.isEmpty && !candidate.contains(where: { $0.isWhitespace }) else {
      return nil
    }

    if candidate.contains(where: { return disallowedEmailDelimiters.contains($0) }) {
      return nil
    }

    if candidate.contains("..") {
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
    contactName: String,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> [String]? {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    // Do not split multi-pause DTMF conference dial strings (such as "+16699006833,,8582345678")
    // or strings with unbalanced/mismatched grouping parentheses or brackets.
    if raw.contains(",,")
      || raw.contains(";;")
      || sanitized.contains(",,")
      || sanitized.contains(";;")
      || !hasBalancedGroupingDelimiters(in: sanitized)
    {
      return nil
    }

    let rawParts = CountryCodeResolver.splitMultiNumberSegments(sanitized)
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
          contactName: contactName,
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
    "companymain",
    "corporate",
    "desk",
    "dir",
    "direct",
    "facetime",
    "facsimile",
    "fax",
    "hm",
    "home",
    "homefax",
    "hq",
    "iphone",
    "landline",
    "main",
    "mob",
    "mobile",
    "ofc",
    "office",
    "other",
    "otherfax",
    "pager",
    "personal",
    "pgr",
    "ph",
    "phone",
    "pref",
    "primary",
    "private",
    "reception",
    "school",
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
    "workfax",
  ]

  /// Multi-word phone label phrases (such as native `CNLabelPhoneNumberAppleWatch` `"Apple Watch"`,
  /// `"Company Main"`, `"Home Fax"`, `"Work Fax"`, `"Other Fax"`, `"Google Voice"`, `"Voice Mail"`,
  /// etc.) whose constituent words are not all standalone `phoneLabelAnnotationTokens` (preserving
  /// legitimate vanity numbers like `"1-800-MY-APPLE"` or `"1-800-MY-WATCH"`).
  private static let phoneLabelAnnotationPhrases: Set<[String]> = [
    ["apple", "watch"],
    ["cell", "phone"],
    ["company", "main"],
    ["desk", "phone"],
    ["direct", "line"],
    ["face", "time"],
    ["front", "desk"],
    ["google", "voice"],
    ["home", "fax"],
    ["home", "phone"],
    ["land", "line"],
    ["main", "line"],
    ["main", "phone"],
    ["mobile", "phone"],
    ["office", "phone"],
    ["other", "fax"],
    ["voice", "mail"],
    ["whats", "app"],
    ["work", "fax"],
    ["work", "mobile"],
    ["work", "pager"],
    ["work", "phone"],
  ]

  private static func detectLabelAnnotatedPhoneNumber(
    raw: String,
    on deviceContact: CNContact,
    contactName: String,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    guard
      !sanitized.isEmpty
        && !sanitized.contains("@")
        && !CountryCodeResolver.containsTildeRangeCharacter(sanitized)
        && hasBalancedGroupingDelimiters(in: sanitized)
    else {
      return nil
    }

    if let strippedWhole = stripUnparenthesizedEdgePhoneLabels(from: sanitized) {
      if let resolved = resolveCandidatePhoneString(
        strippedWhole,
        on: deviceContact,
        contactName: contactName,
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
          contactName: contactName,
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

    let cleaned = CountryCodeResolver.trimInvisibleAndWhitespace(trailingResult.stripped)
    if cleaned.isEmpty {
      return nil
    }

    return cleaned
  }

  private static func stripLeadingUnparenthesizedLabels(
    from text: String
  ) -> (stripped: String, count: Int) {
    var working = CountryCodeResolver.trimInvisibleAndWhitespace(text)
    var removedCount = 0

    while removedCount < 3 && !working.isEmpty {
      guard let remainderStart = matchLeadingLabelPhraseOrToken(in: working) else {
        break
      }

      working = String(working[remainderStart...])
      removedCount += 1
    }

    return (working, removedCount)
  }

  private static func matchLeadingLabelPhraseOrToken(in working: String) -> String.Index? {
    var firstWordEnd = working.startIndex
    while firstWordEnd < working.endIndex && isASCIILetter(working[firstWordEnd]) {
      firstWordEnd = working.index(after: firstWordEnd)
    }

    if firstWordEnd == working.startIndex || firstWordEnd == working.endIndex {
      return nil
    }

    let firstWord = String(working[working.startIndex..<firstWordEnd]).lowercased()

    if let secondWordStart = scanForwardPhraseWordSeparator(in: working, from: firstWordEnd) {
      var secondWordEnd = secondWordStart
      while secondWordEnd < working.endIndex && isASCIILetter(working[secondWordEnd]) {
        secondWordEnd = working.index(after: secondWordEnd)
      }

      if secondWordEnd > secondWordStart && secondWordEnd < working.endIndex {
        let secondWord = String(working[secondWordStart..<secondWordEnd]).lowercased()
        if phoneLabelAnnotationPhrases.contains([firstWord, secondWord]) {
          if let remainderStart = consumeLeadingLabelBoundary(in: working, from: secondWordEnd) {
            return remainderStart
          }
        }
      }
    }

    guard phoneLabelAnnotationTokens.contains(firstWord) else {
      return nil
    }

    return consumeLeadingLabelBoundary(in: working, from: firstWordEnd)
  }

  private static func scanForwardPhraseWordSeparator(
    in text: String,
    from start: String.Index
  ) -> String.Index? {
    var cursor = start
    while cursor < text.endIndex && text[cursor].isWhitespace {
      cursor = text.index(after: cursor)
    }

    if cursor < text.endIndex && text[cursor] == "-" {
      cursor = text.index(after: cursor)
      while cursor < text.endIndex && text[cursor].isWhitespace {
        cursor = text.index(after: cursor)
      }
    }

    if cursor > start && cursor < text.endIndex {
      return cursor
    }

    return nil
  }

  private static func consumeLeadingLabelBoundary(
    in working: String,
    from wordEnd: String.Index
  ) -> String.Index? {
    guard wordEnd < working.endIndex else {
      return nil
    }

    let nextChar = working[wordEnd]
    guard nextChar == "." || isEdgeLabelDelimiter(nextChar) else {
      return nil
    }

    var remainderStart = wordEnd
    if working[remainderStart] == "." {
      remainderStart = working.index(after: remainderStart)
    }

    var sawDelimiter = false
    if nextChar == "." {
      sawDelimiter = true
    }

    while remainderStart < working.endIndex && isEdgeLabelDelimiter(working[remainderStart]) {
      sawDelimiter = true
      remainderStart = working.index(after: remainderStart)
    }

    guard sawDelimiter && remainderStart < working.endIndex else {
      return nil
    }

    return remainderStart
  }

  private static func stripTrailingUnparenthesizedLabels(
    from text: String
  ) -> (stripped: String, count: Int) {
    var working = CountryCodeResolver.trimInvisibleAndWhitespace(text)
    var removedCount = 0

    while removedCount < 3 && !working.isEmpty {
      guard let trimmedEnd = matchTrailingLabelPhraseOrToken(in: working) else {
        break
      }

      working = String(working[..<trimmedEnd])
      removedCount += 1
    }

    return (working, removedCount)
  }

  private static func matchTrailingLabelPhraseOrToken(in working: String) -> String.Index? {
    var lastWordEnd = working.endIndex
    let lastIndex = working.index(before: lastWordEnd)
    if working[lastIndex] == "." {
      lastWordEnd = lastIndex
    }

    if lastWordEnd == working.startIndex {
      return nil
    }

    var lastWordStart = lastWordEnd
    while lastWordStart > working.startIndex {
      let prevIndex = working.index(before: lastWordStart)
      if isASCIILetter(working[prevIndex]) {
        lastWordStart = prevIndex
      } else {
        break
      }
    }

    if lastWordStart == lastWordEnd || lastWordStart == working.startIndex {
      return nil
    }

    let lastWord = String(working[lastWordStart..<lastWordEnd]).lowercased()

    if let prevWordEnd = scanBackwardPhraseWordSeparator(in: working, before: lastWordStart) {
      var prevWordStart = prevWordEnd
      while prevWordStart > working.startIndex {
        let prevIndex = working.index(before: prevWordStart)
        if isASCIILetter(working[prevIndex]) {
          prevWordStart = prevIndex
        } else {
          break
        }
      }

      if prevWordStart < prevWordEnd && prevWordStart > working.startIndex {
        let prevWord = String(working[prevWordStart..<prevWordEnd]).lowercased()
        if phoneLabelAnnotationPhrases.contains([prevWord, lastWord]) {
          if let trimmedEnd = consumeTrailingLabelBoundary(in: working, before: prevWordStart) {
            return trimmedEnd
          }
        }
      }
    }

    guard phoneLabelAnnotationTokens.contains(lastWord) else {
      return nil
    }

    return consumeTrailingLabelBoundary(in: working, before: lastWordStart)
  }

  private static func scanBackwardPhraseWordSeparator(
    in text: String,
    before end: String.Index
  ) -> String.Index? {
    var cursor = end
    while cursor > text.startIndex {
      let prev = text.index(before: cursor)
      if text[prev].isWhitespace {
        cursor = prev
      } else {
        break
      }
    }

    if cursor > text.startIndex {
      let prev = text.index(before: cursor)
      if text[prev] == "-" {
        cursor = prev
        while cursor > text.startIndex {
          let beforeHyphen = text.index(before: cursor)
          if text[beforeHyphen].isWhitespace {
            cursor = beforeHyphen
          } else {
            break
          }
        }
      }
    }

    if cursor < end && cursor > text.startIndex {
      return cursor
    }

    return nil
  }

  private static func consumeTrailingLabelBoundary(
    in working: String,
    before wordStart: String.Index
  ) -> String.Index? {
    guard wordStart > working.startIndex else {
      return nil
    }

    let precedingIndex = working.index(before: wordStart)
    guard isEdgeLabelDelimiter(working[precedingIndex]) else {
      return nil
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
      return nil
    }

    return trimmedEnd
  }

  private enum GroupingDelimiterKind: Equatable {
    case round
    case square
  }

  private static func openingGroupingDelimiterKind(
    for scalar: UnicodeScalar
  ) -> GroupingDelimiterKind? {
    if scalar == "(" || scalar == "\u{FF08}" {
      return .round
    }

    if scalar == "[" || scalar == "\u{FF3B}" {
      return .square
    }

    return nil
  }

  private static func closingGroupingDelimiterKind(
    for scalar: UnicodeScalar
  ) -> GroupingDelimiterKind? {
    if scalar == ")" || scalar == "\u{FF09}" {
      return .round
    }

    if scalar == "]" || scalar == "\u{FF3D}" {
      return .square
    }

    return nil
  }

  private static func hasBalancedGroupingDelimiters(in text: String) -> Bool {
    var stack: [GroupingDelimiterKind] = []
    for scalar in text.unicodeScalars {
      if let openKind = openingGroupingDelimiterKind(for: scalar) {
        stack.append(openKind)
      } else if let closeKind = closingGroupingDelimiterKind(for: scalar) {
        guard let lastKind = stack.popLast(), lastKind == closeKind else {
          return false
        }
      }
    }

    if stack.isEmpty {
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
    contactName: String,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    guard
      !sanitized.isEmpty
        && !sanitized.contains("@")
        && !CountryCodeResolver.containsTildeRangeCharacter(sanitized)
        && hasBalancedGroupingDelimiters(in: sanitized)
    else {
      return nil
    }

    let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
    let body = split.body
    guard hasBalancedGroupingDelimiters(in: body) else {
      return nil
    }

    var hasKeypadLetter = false
    var leadingPrefixDigitCount = 0
    var delimiterStack: [GroupingDelimiterKind] = []
    var groupHasDigitStack: [Bool] = []
    var translatedBody = ""
    var currentWord = ""
    var currentWordRun: [String] = []
    var alphabeticWordRuns: [[String]] = []

    for scalar in body.unicodeScalars {
      if let openKind = openingGroupingDelimiterKind(for: scalar) {
        if !currentWord.isEmpty {
          currentWordRun.append(currentWord)
          currentWord = ""
        }

        if !currentWordRun.isEmpty {
          alphabeticWordRuns.append(currentWordRun)
          currentWordRun = []
        }

        delimiterStack.append(openKind)
        groupHasDigitStack.append(false)
        translatedBody.unicodeScalars.append(scalar)
        continue
      }

      if let closeKind = closingGroupingDelimiterKind(for: scalar) {
        if !currentWord.isEmpty {
          currentWordRun.append(currentWord)
          currentWord = ""
        }

        if !currentWordRun.isEmpty {
          alphabeticWordRuns.append(currentWordRun)
          currentWordRun = []
        }

        guard
          let lastKind = delimiterStack.popLast(),
          lastKind == closeKind,
          let groupHasDigit = groupHasDigitStack.popLast(),
          groupHasDigit
        else {
          return nil
        }

        translatedBody.unicodeScalars.append(scalar)
        continue
      }

      if !delimiterStack.isEmpty && scalar.properties.isAlphabetic {
        return nil
      }

      if let mapped = mapVanityLetterToDigit(scalar) {
        hasKeypadLetter = true
        currentWord.append(String(scalar).lowercased())
        translatedBody.append(mapped)
      } else {
        if !currentWord.isEmpty {
          currentWordRun.append(currentWord)
          currentWord = ""
        }

        if scalar.value >= 48 && scalar.value <= 57 {
          if !currentWordRun.isEmpty {
            alphabeticWordRuns.append(currentWordRun)
            currentWordRun = []
          }

          if !groupHasDigitStack.isEmpty {
            for index in groupHasDigitStack.indices {
              groupHasDigitStack[index] = true
            }
          }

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
      currentWordRun.append(currentWord)
    }

    if !currentWordRun.isEmpty {
      alphabeticWordRuns.append(currentWordRun)
    }

    // Never translate single-word or multi-word phone label annotations ("Fax", "Work",
    // "Apple Watch", "Company Main", "Google Voice", etc.) into bogus vanity keypad digits.
    if containsPhoneLabelAnnotation(in: alphabeticWordRuns) {
      return nil
    }

    // Require balanced parentheses/brackets and at least 2 leading numeric prefix digits before
    // the first vanity letter (such as 800, 1-800, 0800, +1 888) so notes like "Call 9am-5pm",
    // "Office", "415-2345 (Fax)", or "+49 30 12345 [Mom]" are never converted.
    guard delimiterStack.isEmpty && hasKeypadLetter && leadingPrefixDigitCount >= 2 else {
      return nil
    }

    var candidateString = translatedBody
    if let ext = split.extensionDigits, !ext.isEmpty {
      candidateString += " ext. \(ext)"
    }

    return resolveCandidatePhoneString(
      candidateString,
      on: deviceContact,
      contactName: contactName,
      label: label,
      defaultRegionCode: defaultRegionCode,
      pinnedRegionCodes: pinnedRegionCodes,
      countryProfile: countryProfile,
      phoneNumberUtility: phoneNumberUtility
    )
  }

  private static func containsPhoneLabelAnnotation(in wordRuns: [[String]]) -> Bool {
    for run in wordRuns {
      for word in run {
        if phoneLabelAnnotationTokens.contains(word) {
          return true
        }
      }

      if run.count >= 2 {
        for idx in 0..<(run.count - 1) {
          if phoneLabelAnnotationPhrases.contains([run[idx], run[idx + 1]]) {
            return true
          }
        }
      }
    }

    return false
  }

  private static func resolveCandidatePhoneString(
    _ rawCandidate: String,
    on deviceContact: CNContact,
    contactName: String,
    label: String?,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String? {
    let sanitizedCandidate = CountryCodeResolver.sanitizeRawPhoneString(rawCandidate)
    guard !sanitizedCandidate.isEmpty && hasBalancedGroupingDelimiters(in: sanitizedCandidate)
    else {
      return nil
    }

    let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitizedCandidate)
    guard
      !CountryCodeResolver.hasUnsupportedPhoneCharacters(
        inSanitized: sanitizedCandidate,
        body: split.body
      )
    else {
      return nil
    }

    let safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    if CountryCodeResolver.hasExplicitPlusPrefix(sanitized: sanitizedCandidate) {
      let normalizedInput = CountryCodeResolver.normalizeExtensionForParsing(
        sanitizedCandidate,
        phoneNumberUtility: phoneNumberUtility
      )
      guard
        let strictParsed = try? phoneNumberUtility.parse(
          normalizedInput,
          withRegion: safeRegion,
          ignoreType: false
        ),
        let formattedInternational =
          CountryCodeResolver.validatedExplicitPlusInternationalFormat(
            strictParsed,
            forSanitized: sanitizedCandidate,
            phoneNumberUtility: phoneNumberUtility,
            preferStoredRegionID: true
          )
      else {
        return nil
      }

      return formattedInternational
    }

    // Do NOT pass ContactScanCache here: callers test multiple synthetic candidate strings that
    // share the original contact's `deviceContact.identifier:devicePhoneNumber.identifier` key.
    let labeled = CNLabeledValue(
      label: label,
      value: CNPhoneNumber(stringValue: rawCandidate)
    )
    let identity = Contact.PrecomputedIdentity(
      name: contactName,
      initials: "",
      avatarColorIndex: 0
    )
    let candidateContact = Contact(
      deviceContact: deviceContact,
      devicePhoneNumber: labeled,
      defaultRegionCode: safeRegion,
      phoneNumberUtility: phoneNumberUtility,
      precomputedIdentity: identity,
      parseNonExplicitNumbers: false
    )

    if let resolution = CountryCodeResolver.resolve(
      for: candidateContact,
      defaultRegionCode: safeRegion,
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

  private static func diagnoseUnparseableReason(
    _ raw: String,
    defaultRegionCode: String,
    phoneNumberUtility: PhoneNumberUtility
  ) -> String {
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    if sanitized.isEmpty {
      return "Empty phone number"
    }

    if CountryCodeResolver.hasInvalidZeroCountryCallingPrefix(sanitized) {
      return "Invalid +0 country prefix"
    }

    if hasTildePhoneRange(in: sanitized) {
      return "Phone number range"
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

    let effectiveDigitCount = CountryCodeResolver.effectivePostIDDDigitCountForDiagnosis(
      sanitized: sanitized,
      rawBody: split.body,
      rawDigits: digits,
      defaultRegionCode: defaultRegionCode,
      phoneNumberUtility: phoneNumberUtility
    )
    if effectiveDigitCount > 15 {
      return "Too long (\(digits.count) digits)"
    }

    return "Unrecognized number format"
  }

  private static func hasTildePhoneRange(in sanitized: String) -> Bool {
    let scalars = sanitized.unicodeScalars
    guard
      let firstTildeIndex = scalars.firstIndex(where: { scalar in
        return CountryCodeResolver.isTildeRangeScalar(scalar)
      })
    else {
      return false
    }

    var afterTildeIndex = scalars.index(after: firstTildeIndex)
    while afterTildeIndex < scalars.endIndex
      && CountryCodeResolver.isTildeRangeScalar(scalars[afterTildeIndex])
    {
      afterTildeIndex = scalars.index(after: afterTildeIndex)
    }

    let beforeTilde = CountryCodeResolver.trimInvisibleAndWhitespace(
      String(scalars[..<firstTildeIndex])
    )
    let afterTilde = CountryCodeResolver.trimInvisibleAndWhitespace(
      String(scalars[afterTildeIndex...])
    )

    let beforeBody = CountryCodeResolver.splitPhoneBodyAndExtension(from: beforeTilde).body
    let afterBody = CountryCodeResolver.splitPhoneBodyAndExtension(from: afterTilde).body

    let beforeHasLetters = beforeBody.unicodeScalars.contains { scalar in
      return scalar.properties.isAlphabetic
    }
    let afterHasLetters = afterBody.unicodeScalars.contains { scalar in
      return scalar.properties.isAlphabetic
    }
    if beforeHasLetters
      || afterHasLetters
      || beforeBody.contains(":")
      || afterBody.contains(":")
    {
      return false
    }

    let beforeDigits = CountryCodeResolver.extractAllASCIIDigits(from: beforeTilde)
    let afterDigits = CountryCodeResolver.extractAllASCIIDigits(from: afterTilde)
    if !beforeDigits.isEmpty && !afterDigits.isEmpty {
      return true
    } else {
      return false
    }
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
