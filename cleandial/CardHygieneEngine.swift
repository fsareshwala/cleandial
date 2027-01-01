import Contacts
import CryptoKit
import Foundation
import PhoneNumberKit

// MARK: - Card Polish Models (Same-Card Duplicates, Smart Labels & Name/Email Hygiene)

enum CardPolishConfidence: Equatable, Sendable {
  case high
  case needsReview
}

struct CardPolishChange: Equatable, Identifiable, Sendable {
  let id: String
  let badge: String
  let beforeSummary: String
  let afterSummary: String
}

struct CardPolishItem: Identifiable, @unchecked Sendable {
  let id: String
  let sourceContact: CNContact
  let updatedMutableContact: CNMutableContact
  let displayName: String
  let proposedDisplayName: String
  let initials: String
  let avatarColorIndex: Int
  let changes: [CardPolishChange]
  let confidence: CardPolishConfidence
  let changeSignature: String
  var isChecked: Bool

  var needsReview: Bool {
    if confidence == .needsReview {
      return true
    } else {
      return false
    }
  }

  var isReadyToApply: Bool {
    if confidence == .high {
      return true
    } else {
      return false
    }
  }

  var badgesSummary: String {
    return changes.map(\.badge).joined(separator: " • ")
  }
}

// MARK: - Incomplete & Ghost Card Models

enum IncompleteCardKind: String, Equatable, Sendable {
  case blankGhost
  case namelessContact
  case unreachableNameOnly

  var badgeTitle: String {
    switch self {
    case .blankGhost:
      "Empty Ghost Card"
    case .namelessContact:
      "Missing Name"
    case .unreachableNameOnly:
      "No Phone or Email"
    }
  }

  var isReadyToRemoveByDefault: Bool {
    switch self {
    case .blankGhost:
      return true
    case .namelessContact, .unreachableNameOnly:
      return false
    }
  }
}

struct IncompleteCardItem: Identifiable, @unchecked Sendable {
  let id: String
  let contact: CNContact
  let kind: IncompleteCardKind
  let displayTitle: String
  let detailSummary: String
  let initials: String
  let avatarColorIndex: Int
  let stateSignature: String
  var isChecked: Bool
}

// MARK: - Card Polish Engine

enum CardPolishEngine {
  private static let preservedUppercaseShortTokens: Set<String> = [
    "AJ", "BJ", "CJ", "DJ", "EJ", "FJ", "GJ", "HJ", "IJ", "JJ", "KJ", "LJ", "MJ",
    "NJ", "OJ", "PJ", "QJ", "RJ", "SJ", "TJ", "UJ", "VJ", "WJ", "XJ", "YJ", "ZJ",
    "JD", "JR", "SR", "II", "III", "IV", "VI", "VII", "VIII", "MD", "DO", "PHD",
    "DDS", "DMD", "DVM", "RN", "CPA", "ESQ", "LLM", "LLB", "LLD", "MBA",
    "IBM", "LLC", "PLLC", "LLP", "PLC", "PC", "LP", "USA",
    "CEO", "CTO", "CFO", "COO", "VP", "IT", "HR", "PR", "UK", "US", "EU",
  ]

  private static let preservedUppercaseDottedTokens: Set<String> = [
    "LL.M", "LL.B", "LL.D", "LL.P",
  ]

  private static let lowercaseNobiliaryParticles: Set<String> = [
    "al", "bin", "binti", "da", "das", "de", "del", "della", "den", "der", "di",
    "dos", "du", "el", "ibn", "la", "las", "le", "los", "ter", "van", "von", "zu",
  ]

  private static let compoundSurnamePrefixes: Set<String> = [
    "mac", "mc", "saint", "san", "santa", "st",
  ]

  private static let organizationIndicators: Set<String> = [
    "inc", "llc", "pllc", "llp", "plc", "pc", "lp", "ltd", "corp", "co", "company",
    "gmbh", "pty", "usa", "clinic", "hospital", "hotel", "bank", "pizza", "cafe",
    "airline", "airlines", "support", "service", "services", "office", "store", "shop",
    "pharmacy", "dental", "medical", "plumbing", "auto",
  ]

  private static let leadingHonorificPrefixes: Set<String> = [
    "dr", "mr", "mrs", "ms", "mx", "miss", "prof", "rev", "sir", "dame",
    "capt", "col", "gen", "lt", "ltcol", "sgt", "hon", "fr",
  ]

  private static let trailingNameSuffixes: Set<String> = [
    "jr", "sr", "ii", "iii", "iv", "v", "vi", "vii", "viii", "md", "do", "phd",
    "dds", "dmd", "dvm", "pharmd", "psyd", "edd", "rn", "cpa", "esq", "jd",
    "llm", "llb", "lld", "mba",
  ]

  static func detectItems(
    from contacts: [CNContact],
    defaultRegionCode: String = PhoneNumberUtility.defaultRegionCode(),
    pinnedRegionCodes: [String] = [],
    countryProfile: AddressBookCountryProfile = .empty,
    phoneNumberUtility: PhoneNumberUtility = Contact.sharedPhoneNumberUtility,
    scanCache: ContactScanCache? = nil
  ) -> [CardPolishItem] {
    let normalizedDefault = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    let activeCache: ContactScanCache?
    if let scanCache,
      scanCache.matches(defaultRegionCode: normalizedDefault, pinnedRegionCodes: pinnedRegionCodes)
    {
      activeCache = scanCache
    } else {
      activeCache = nil
    }

    var items: [CardPolishItem] = []

    for contact in contacts {
      if let item = analyzeContact(
        contact,
        defaultRegionCode: normalizedDefault,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: activeCache
      ) {
        items.append(item)
      }
    }

    items.sort { lhs, rhs in
      let cmp = lhs.proposedDisplayName.localizedCaseInsensitiveCompare(rhs.proposedDisplayName)
      if cmp != .orderedSame {
        return cmp == .orderedAscending
      }

      return lhs.id < rhs.id
    }

    return items
  }

  private static func makeChangeSignature(
    confidence: CardPolishConfidence,
    changes: [CardPolishChange],
    originalContact: CNContact,
    updatedPhones: [CNLabeledValue<CNPhoneNumber>]?,
    updatedEmails: [CNLabeledValue<NSString>]?,
    nameOutcome: NamePolishOutcome
  ) -> String {
    func atom(_ value: String) -> String {
      return IncompleteCardsEngine.encodeSignatureAtom(value)
    }

    let confidenceToken: String
    if confidence == .high {
      confidenceToken = "high"
    } else {
      confidenceToken = "needsReview"
    }

    var tokens: [String] = ["polish-v2", atom(confidenceToken)]
    tokens.append("changes=\(changes.count)")
    for change in changes {
      tokens.append(
        "c=\(atom(change.id)),\(atom(change.badge)),\(atom(change.beforeSummary)),\(atom(change.afterSummary))"
      )
    }

    if let updatedPhones {
      let beforePhones: [CNLabeledValue<CNPhoneNumber>]
      if originalContact.isKeyAvailable(CNContactPhoneNumbersKey) {
        beforePhones = originalContact.phoneNumbers
      } else {
        beforePhones = []
      }

      tokens.append("phonesBefore=\(beforePhones.count)")
      for entry in beforePhones {
        tokens.append("pb=\(atom(entry.label ?? "")),\(atom(entry.value.stringValue))")
      }

      tokens.append("phonesAfter=\(updatedPhones.count)")
      for entry in updatedPhones {
        tokens.append("pa=\(atom(entry.label ?? "")),\(atom(entry.value.stringValue))")
      }
    }

    if let updatedEmails {
      let beforeEmails: [CNLabeledValue<NSString>]
      if originalContact.isKeyAvailable(CNContactEmailAddressesKey) {
        beforeEmails = originalContact.emailAddresses
      } else {
        beforeEmails = []
      }

      tokens.append("emailsBefore=\(beforeEmails.count)")
      for entry in beforeEmails {
        tokens.append("eb=\(atom(entry.label ?? "")),\(atom(String(entry.value)))")
      }

      tokens.append("emailsAfter=\(updatedEmails.count)")
      for entry in updatedEmails {
        tokens.append("ea=\(atom(entry.label ?? "")),\(atom(String(entry.value)))")
      }
    }

    if nameOutcome.didChangePersonName {
      let origGiven: String
      if originalContact.isKeyAvailable(CNContactGivenNameKey) {
        origGiven = originalContact.givenName
      } else {
        origGiven = ""
      }

      let origMiddle: String
      if originalContact.isKeyAvailable(CNContactMiddleNameKey) {
        origMiddle = originalContact.middleName
      } else {
        origMiddle = ""
      }

      let origFamily: String
      if originalContact.isKeyAvailable(CNContactFamilyNameKey) {
        origFamily = originalContact.familyName
      } else {
        origFamily = ""
      }

      tokens.append(
        "nameBefore=\(atom(origGiven)),\(atom(origMiddle)),\(atom(origFamily))"
      )
      tokens.append(
        "nameAfter=\(atom(nameOutcome.casedGiven)),\(atom(nameOutcome.casedMiddle)),\(atom(nameOutcome.casedFamily))"
      )
    }

    if nameOutcome.didChangeOrg {
      let origOrg: String
      if originalContact.isKeyAvailable(CNContactOrganizationNameKey) {
        origOrg = originalContact.organizationName
      } else {
        origOrg = ""
      }

      tokens.append("orgBefore=\(atom(origOrg))")
      tokens.append("orgAfter=\(atom(nameOutcome.newOrg))")
    }

    return tokens.joined(separator: "|")
  }

  private struct NamePolishOutcome {
    let changes: [CardPolishChange]
    let didChange: Bool
    let didChangePersonName: Bool
    let didChangeOrg: Bool
    let requiresReview: Bool
    let casedGiven: String
    let casedMiddle: String
    let casedFamily: String
    let newOrg: String

    static let unchanged = NamePolishOutcome(
      changes: [],
      didChange: false,
      didChangePersonName: false,
      didChangeOrg: false,
      requiresReview: false,
      casedGiven: "",
      casedMiddle: "",
      casedFamily: "",
      newOrg: ""
    )
  }

  private static func analyzeContact(
    _ contact: CNContact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache?
  ) -> CardPolishItem? {
    var changes: [CardPolishChange] = []
    var requiresReview = false

    // 1. Same-card duplicate phone numbers & smart phone label upgrades.
    var updatedPhonesToApply: [CNLabeledValue<CNPhoneNumber>]?
    if contact.isKeyAvailable(CNContactPhoneNumbersKey) && !contact.phoneNumbers.isEmpty {
      let phoneOutcome = polishPhoneNumbers(
        on: contact,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: scanCache
      )
      if phoneOutcome.didChange {
        updatedPhonesToApply = phoneOutcome.updatedPhones
        changes.append(contentsOf: phoneOutcome.changes)
      }
    }

    // 2. Same-card duplicate emails, whitespace trimming & ALL-CAPS email normalization.
    var updatedEmailsToApply: [CNLabeledValue<NSString>]?
    if contact.isKeyAvailable(CNContactEmailAddressesKey) && !contact.emailAddresses.isEmpty {
      let emailOutcome = polishEmails(contact.emailAddresses)
      if emailOutcome.didChange {
        updatedEmailsToApply = emailOutcome.updatedEmails
        changes.append(contentsOf: emailOutcome.changes)
      }
    }

    // 3. Name whitespace, ALL-CAPS / all-lowercase normalization & single-field name splitting.
    let nameOutcome = polishNameFields(on: contact)
    if nameOutcome.didChange {
      changes.append(contentsOf: nameOutcome.changes)
      if nameOutcome.requiresReview {
        requiresReview = true
      }
    }

    guard !changes.isEmpty else {
      return nil
    }

    guard let mutable = contact.mutableCopy() as? CNMutableContact else {
      return nil
    }

    if let updatedPhonesToApply, mutable.isKeyAvailable(CNContactPhoneNumbersKey) {
      mutable.phoneNumbers = updatedPhonesToApply
    }

    if let updatedEmailsToApply, mutable.isKeyAvailable(CNContactEmailAddressesKey) {
      mutable.emailAddresses = updatedEmailsToApply
    }

    if nameOutcome.didChangePersonName
      && mutable.isKeyAvailable(CNContactGivenNameKey)
      && mutable.isKeyAvailable(CNContactMiddleNameKey)
      && mutable.isKeyAvailable(CNContactFamilyNameKey)
    {
      mutable.givenName = nameOutcome.casedGiven
      mutable.middleName = nameOutcome.casedMiddle
      mutable.familyName = nameOutcome.casedFamily
    }

    if nameOutcome.didChangeOrg && mutable.isKeyAvailable(CNContactOrganizationNameKey) {
      mutable.organizationName = nameOutcome.newOrg
    }

    let originalTitle = displayTitle(for: contact)
    let proposedTitle = displayTitle(for: mutable)
    let confidence: CardPolishConfidence
    let initiallyChecked: Bool
    if requiresReview {
      confidence = .needsReview
      initiallyChecked = false
    } else {
      confidence = .high
      initiallyChecked = true
    }

    let signature = makeChangeSignature(
      confidence: confidence,
      changes: changes,
      originalContact: contact,
      updatedPhones: updatedPhonesToApply,
      updatedEmails: updatedEmailsToApply,
      nameOutcome: nameOutcome
    )

    return CardPolishItem(
      id: contact.identifier,
      sourceContact: contact,
      updatedMutableContact: mutable,
      displayName: originalTitle,
      proposedDisplayName: proposedTitle,
      initials: Contact.makeInitials(from: proposedTitle),
      avatarColorIndex: Contact.makeAvatarColorIndex(for: proposedTitle),
      changes: changes,
      confidence: confidence,
      changeSignature: signature,
      isChecked: initiallyChecked
    )
  }

  fileprivate static func pluralizedCount(
    _ count: Int,
    singular: String,
    plural: String
  ) -> String {
    if count == 1 {
      return "1 \(singular)"
    } else {
      return "\(count) \(plural)"
    }
  }

  // MARK: - Phone Deduplication & Smart Label Upgrade

  private struct CanonicalCardPhone {
    let isBlank: Bool
    let dedupKey: String?
    let parsed: PhoneNumber?
    let hasExplicitPlus: Bool
    let formattedInternational: String?
    let phoneID: String?
    let explicitPlusSanitized: String?
  }

  private static func polishPhoneNumbers(
    on contact: CNContact,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache?
  ) -> (updatedPhones: [CNLabeledValue<CNPhoneNumber>], changes: [CardPolishChange], didChange: Bool) {
    let originals = contact.phoneNumbers
    guard !originals.isEmpty else {
      return ([], [], false)
    }

    let safeRegion = CountryCatalog.normalizedDefaultRegionCode(from: defaultRegionCode)
    let isOrgCard: Bool
    if contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization {
      isOrgCard = true
    } else {
      isOrgCard = false
    }

    if originals.count == 1 {
      let entry = originals[0]
      let raw = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.stringValue)
      let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
      if sanitized.isEmpty {
        return (originals, [], false)
      }

      let needsType = labelUsesPhoneNumberType(entry.label)
      let effectiveParsed: PhoneNumber?
      if needsType {
        let info = analyzeCardPhone(
          entry: entry,
          on: contact,
          safeRegion: safeRegion,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile,
          phoneNumberUtility: phoneNumberUtility,
          scanCache: scanCache
        )
        if let sanitizedPlus = info.explicitPlusSanitized, let phoneID = info.phoneID {
          if let scanCache {
            effectiveParsed = scanCache.typedExplicitPlusParse(
              phoneID: phoneID,
              sanitized: sanitizedPlus,
              normalizedParseInput: CountryCodeResolver.normalizeExtensionForParsing(
                sanitizedPlus,
                phoneNumberUtility: phoneNumberUtility
              ),
              safeRegion: safeRegion,
              phoneNumberUtility: phoneNumberUtility
            )
          } else if info.parsed != nil,
            let typedParsed = try? phoneNumberUtility.parse(
              CountryCodeResolver.normalizeExtensionForParsing(
                sanitizedPlus,
                phoneNumberUtility: phoneNumberUtility
              ),
              withRegion: safeRegion,
              ignoreType: false
            ),
            CountryCodeResolver.isValidExplicitPlusParse(
              typedParsed,
              forSanitized: sanitizedPlus,
              phoneNumberUtility: phoneNumberUtility,
              preferStoredRegionID: true
            )
          {
            effectiveParsed = typedParsed
          } else {
            effectiveParsed = info.parsed
          }
        } else {
          effectiveParsed = info.parsed
        }
      } else {
        effectiveParsed = nil
      }

      var keptPhones = originals
      var changes: [CardPolishChange] = []
      var didChange = false

      if let upgradedLabel = suggestedUpgradedPhoneLabel(
        currentRawLabel: entry.label,
        parsed: effectiveParsed,
        isOrganizationCard: isOrgCard
      ),
        upgradedLabel != entry.label
      {
        let beforeText = displayPhoneLabel(entry.label)
        let afterText = displayPhoneLabel(upgradedLabel)
        keptPhones[0] = entry.settingLabel(upgradedLabel)
        changes.append(
          CardPolishChange(
            id: "phone-labels",
            badge: "Label → \(afterText)",
            beforeSummary: beforeText,
            afterSummary: afterText
          )
        )
        didChange = true
      } else if let rawLabel = entry.label, !rawLabel.isEmpty {
        let cleanedLabel = CountryCodeResolver.cleanEmailOrURLString(rawLabel)
        if cleanedLabel.isEmpty {
          keptPhones[0] = entry.settingLabel(nil)
          changes.append(
            CardPolishChange(
              id: "blank-phone-labels",
              badge: "Remove 1 blank label",
              beforeSummary: "whitespace",
              afterSummary: "unlabeled"
            )
          )
          didChange = true
        } else if cleanedLabel != rawLabel {
          let afterText = displayPhoneLabel(cleanedLabel)
          keptPhones[0] = entry.settingLabel(cleanedLabel)
          changes.append(
            CardPolishChange(
              id: "phone-labels",
              badge: "Label → \(afterText)",
              beforeSummary: rawLabel,
              afterSummary: afterText
            )
          )
          didChange = true
        }
      }

      return (keptPhones, changes, didChange)
    }

    let analyzed: [CanonicalCardPhone] = originals.map { entry in
      analyzeCardPhone(
        entry: entry,
        on: contact,
        safeRegion: safeRegion,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        countryProfile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: scanCache
      )
    }

    var keptPhones: [CNLabeledValue<CNPhoneNumber>] = []
    var keptAnalyzed: [CanonicalCardPhone] = []
    var indexByDedupKey: [String: Int] = [:]
    var collapsedDuplicateCount = 0
    var sampleCollapsedDisplay: String?

    for (idx, entry) in originals.enumerated() {
      let info = analyzed[idx]
      if let key = info.dedupKey, let existingIdx = indexByDedupKey[key] {
        collapsedDuplicateCount += 1
        let existing = keptPhones[existingIdx]
        let existingInfo = keptAnalyzed[existingIdx]

        // Prefer explicit '+' international representation when merging a bare duplicate into a '+' entry.
        let chosenString: String
        let upgradedInfo: CanonicalCardPhone
        if !existingInfo.hasExplicitPlus && info.hasExplicitPlus,
          let intl = info.formattedInternational
        {
          chosenString = intl
          upgradedInfo = info
        } else if existingInfo.hasExplicitPlus, let intl = existingInfo.formattedInternational {
          chosenString = intl
          upgradedInfo = existingInfo
        } else {
          chosenString = existing.value.stringValue
          upgradedInfo = existingInfo
        }

        if sampleCollapsedDisplay == nil {
          sampleCollapsedDisplay = chosenString
        }

        let mergedLabel = chooseRicherPhoneLabel(existing: existing.label, incoming: entry.label)
        if mergedLabel != existing.label || chosenString != existing.value.stringValue {
          keptPhones[existingIdx] = existing.settingLabel(
            mergedLabel,
            value: CNPhoneNumber(stringValue: chosenString)
          )
        }

        keptAnalyzed[existingIdx] = upgradedInfo
      } else {
        if let key = info.dedupKey {
          indexByDedupKey[key] = keptPhones.count
        }

        keptPhones.append(entry)
        keptAnalyzed.append(info)
      }
    }

    var nonBlankPhoneCount = 0
    for info in analyzed where !info.isBlank {
      nonBlankPhoneCount += 1
    }

    var keptNonBlankPhoneCount = 0
    for info in keptAnalyzed where !info.isBlank {
      keptNonBlankPhoneCount += 1
    }

    var changes: [CardPolishChange] = []
    var didChange = false

    if collapsedDuplicateCount > 0 {
      didChange = true
      let dupCountText = pluralizedCount(
        collapsedDuplicateCount,
        singular: "duplicate number",
        plural: "duplicate numbers"
      )
      changes.append(
        CardPolishChange(
          id: "dup-phones",
          badge: "Remove \(dupCountText)",
          beforeSummary: pluralizedCount(
            nonBlankPhoneCount,
            singular: "phone entry",
            plural: "phone entries"
          ),
          afterSummary: sampleCollapsedDisplay ?? "\(keptNonBlankPhoneCount) unique"
        )
      )
    }

    // Evaluate high-confidence label upgrades and blank/invisible custom label cleanup on
    // surviving non-blank phones.
    var labelUpgrades: [(before: String, after: String)] = []
    var blankPhoneLabelClearedCount = 0
    for idx in keptPhones.indices {
      let entry = keptPhones[idx]
      let info = keptAnalyzed[idx]
      if info.isBlank {
        continue
      }

      let effectiveParsed: PhoneNumber?
      if labelUsesPhoneNumberType(entry.label),
        let sanitized = info.explicitPlusSanitized,
        let phoneID = info.phoneID
      {
        if let scanCache {
          effectiveParsed = scanCache.typedExplicitPlusParse(
            phoneID: phoneID,
            sanitized: sanitized,
            normalizedParseInput: CountryCodeResolver.normalizeExtensionForParsing(
              sanitized,
              phoneNumberUtility: phoneNumberUtility
            ),
            safeRegion: safeRegion,
            phoneNumberUtility: phoneNumberUtility
          )
        } else if info.parsed != nil,
          let typedParsed = try? phoneNumberUtility.parse(
            CountryCodeResolver.normalizeExtensionForParsing(
              sanitized,
              phoneNumberUtility: phoneNumberUtility
            ),
            withRegion: safeRegion,
            ignoreType: false
          ),
          CountryCodeResolver.isValidExplicitPlusParse(
            typedParsed,
            forSanitized: sanitized,
            phoneNumberUtility: phoneNumberUtility,
            preferStoredRegionID: true
          )
        {
          effectiveParsed = typedParsed
        } else {
          effectiveParsed = info.parsed
        }
      } else {
        effectiveParsed = info.parsed
      }

      if let upgradedLabel = suggestedUpgradedPhoneLabel(
        currentRawLabel: entry.label,
        parsed: effectiveParsed,
        isOrganizationCard: isOrgCard
      ),
        upgradedLabel != entry.label
      {
        let beforeText = displayPhoneLabel(entry.label)
        let afterText = displayPhoneLabel(upgradedLabel)
        keptPhones[idx] = entry.settingLabel(upgradedLabel)
        labelUpgrades.append((before: beforeText, after: afterText))
        didChange = true
      } else if let rawLabel = entry.label, !rawLabel.isEmpty {
        let cleanedLabel = CountryCodeResolver.cleanEmailOrURLString(rawLabel)
        if cleanedLabel.isEmpty {
          keptPhones[idx] = entry.settingLabel(nil)
          blankPhoneLabelClearedCount += 1
          didChange = true
        } else if cleanedLabel != rawLabel {
          let afterText = displayPhoneLabel(cleanedLabel)
          keptPhones[idx] = entry.settingLabel(cleanedLabel)
          labelUpgrades.append((before: rawLabel, after: afterText))
          didChange = true
        }
      }
    }

    if blankPhoneLabelClearedCount > 0 {
      let blankLabelText = pluralizedCount(
        blankPhoneLabelClearedCount,
        singular: "blank label",
        plural: "blank labels"
      )
      changes.append(
        CardPolishChange(
          id: "blank-phone-labels",
          badge: "Remove \(blankLabelText)",
          beforeSummary: "whitespace",
          afterSummary: "unlabeled"
        )
      )
    }

    if let firstUpgrade = labelUpgrades.first {
      let badge: String
      if labelUpgrades.count == 1 {
        badge = "Label → \(firstUpgrade.after)"
      } else {
        badge = "Update \(labelUpgrades.count) labels"
      }

      changes.append(
        CardPolishChange(
          id: "phone-labels",
          badge: badge,
          beforeSummary: firstUpgrade.before,
          afterSummary: firstUpgrade.after
        )
      )
    }

    return (keptPhones, changes, didChange)
  }

  private static let genericPhoneLabelTokens: Set<String> = ["OTHER", "VOICE", "TEL", "PREF"]

  private static let rawSyncPhoneLabels: Set<String> = [
    "VOICE",
    "TEL",
    "CELL",
    "MOBILE",
    "IPHONE",
    "APPLE WATCH",
    "APPLEWATCH",
    "HOME",
    "WORK",
    "MAIN",
    "OTHER",
    "PREF",
    "FAX",
    "PAGER",
    "HOME FAX",
    "HOMEFAX",
    "WORK FAX",
    "WORKFAX",
    "OTHER FAX",
    "OTHERFAX",
  ]

  private static func labelUsesPhoneNumberType(_ rawLabel: String?) -> Bool {
    let trimmed = CountryCodeResolver.cleanEmailOrURLString(rawLabel ?? "")
    if trimmed.isEmpty || trimmed == CNLabelOther {
      return true
    }

    let upper = trimmed.uppercased()
    return genericPhoneLabelTokens.contains(upper)
  }

  private static func analyzeCardPhone(
    entry: CNLabeledValue<CNPhoneNumber>,
    on contact: CNContact,
    safeRegion: String,
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    phoneNumberUtility: PhoneNumberUtility,
    scanCache: ContactScanCache?
  ) -> CanonicalCardPhone {
    let raw = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.stringValue)
    let sanitized = CountryCodeResolver.sanitizeRawPhoneString(raw)
    guard !sanitized.isEmpty else {
      return CanonicalCardPhone(
        isBlank: true,
        dedupKey: nil,
        parsed: nil,
        hasExplicitPlus: false,
        formattedInternational: nil,
        phoneID: nil,
        explicitPlusSanitized: nil
      )
    }

    let split = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitized)
    let explicitExt = split.extensionDigits ?? ""
    let phoneID = "\(contact.identifier):\(entry.identifier)"

    let hasExplicitPlus = CountryCodeResolver.hasExplicitPlusPrefix(sanitized: sanitized)
    if hasExplicitPlus {
      let cachedParsed: PhoneNumber?
      let cachedE164: String?
      let cachedIntl: String?
      if let scanCache {
        let cached = scanCache.explicitPlusParse(
          phoneID: phoneID,
          sanitized: sanitized,
          normalizedParseInput: CountryCodeResolver.normalizeExtensionForParsing(
            sanitized,
            phoneNumberUtility: phoneNumberUtility
          ),
          safeRegion: safeRegion,
          phoneNumberUtility: phoneNumberUtility
        )
        cachedParsed = cached.parsedIgnoreTypeTrue
        cachedE164 = cached.e164
        cachedIntl = cached.international
      } else if !CountryCodeResolver.hasUnsupportedPhoneCharacters(
        inSanitized: sanitized,
        body: split.body
      ),
        let parsed = try? phoneNumberUtility.parse(
          CountryCodeResolver.normalizeExtensionForParsing(
            sanitized,
            phoneNumberUtility: phoneNumberUtility
          ),
          withRegion: safeRegion,
          ignoreType: true
        ),
        let formattedInternational =
          CountryCodeResolver.validatedExplicitPlusInternationalFormat(
            parsed,
            forSanitized: sanitized,
            phoneNumberUtility: phoneNumberUtility
          )
      {
        cachedParsed = parsed
        cachedE164 = phoneNumberUtility.format(parsed, toType: .e164)
        cachedIntl = formattedInternational
      } else {
        cachedParsed = nil
        cachedE164 = nil
        cachedIntl = nil
      }

      if let parsed = cachedParsed, let e164 = cachedE164, let intl = cachedIntl {
        let ext = parsed.numberExtension ?? explicitExt
        return CanonicalCardPhone(
          isBlank: false,
          dedupKey: "\(e164)#ext:\(ext)",
          parsed: parsed,
          hasExplicitPlus: true,
          formattedInternational: intl,
          phoneID: phoneID,
          explicitPlusSanitized: sanitized
        )
      }

      // CountryCodeResolver.resolve always returns nil for explicit-plus numbers, so avoid a
      // redundant Contact.init + resolver call once explicit-plus parsing has failed.
      return CanonicalCardPhone(
        isBlank: false,
        dedupKey: nil,
        parsed: nil,
        hasExplicitPlus: true,
        formattedInternational: nil,
        phoneID: nil,
        explicitPlusSanitized: nil
      )
    }

    let resolvedResult: CountryCodeResolution?
    if let scanCache, let hit = scanCache.cachedResolution(for: phoneID) {
      resolvedResult = hit
    } else {
      let identity: Contact.PrecomputedIdentity?
      if let scanCache {
        identity = Contact.PrecomputedIdentity(
          name: scanCache.displayName(for: contact),
          initials: "",
          avatarColorIndex: 0
        )
      } else {
        identity = nil
      }

      let tempContact = Contact(
        deviceContact: contact,
        devicePhoneNumber: entry,
        defaultRegionCode: defaultRegionCode,
        phoneNumberUtility: phoneNumberUtility,
        precomputedIdentity: identity,
        parseNonExplicitNumbers: false
      )
      resolvedResult = CountryCodeResolver.resolve(
        for: tempContact,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        profile: countryProfile,
        phoneNumberUtility: phoneNumberUtility,
        scanCache: scanCache
      )
    }

    if let resolution = resolvedResult, resolution.confidence == .high {
      let parsed = resolution.selectedCandidate.parsedPhoneNumber
      let ext = parsed.numberExtension ?? explicitExt
      return CanonicalCardPhone(
        isBlank: false,
        dedupKey: "\(resolution.selectedCandidate.e164)#ext:\(ext)",
        parsed: parsed,
        hasExplicitPlus: false,
        formattedInternational: resolution.selectedCandidate.internationalPreview,
        phoneID: nil,
        explicitPlusSanitized: nil
      )
    }

    return CanonicalCardPhone(
      isBlank: false,
      dedupKey: nil,
      parsed: nil,
      hasExplicitPlus: hasExplicitPlus,
      formattedInternational: nil,
      phoneID: nil,
      explicitPlusSanitized: nil
    )
  }

  private static func chooseRicherPhoneLabel(existing: String?, incoming: String?) -> String? {
    let cleanExisting = CountryCodeResolver.cleanEmailOrURLString(existing ?? "")
    let cleanIncoming = CountryCodeResolver.cleanEmailOrURLString(incoming ?? "")
    if cleanExisting.isEmpty && !cleanIncoming.isEmpty {
      return incoming
    }

    if (cleanExisting == CNLabelOther || isRawSyncPhoneLabel(cleanExisting))
      && !cleanIncoming.isEmpty
      && cleanIncoming != CNLabelOther
      && !isRawSyncPhoneLabel(cleanIncoming)
    {
      return incoming
    }

    if isGenericFallbackPhoneLabel(cleanExisting)
      && !cleanIncoming.isEmpty
      && !isGenericFallbackPhoneLabel(cleanIncoming)
    {
      return incoming
    }

    if cleanExisting.isEmpty && cleanIncoming.isEmpty {
      if let existing, !existing.isEmpty {
        return nil
      }
    }

    return existing
  }

  private static func chooseRicherEmailLabel(existing: String?, incoming: String?) -> String? {
    let cleanExisting = CountryCodeResolver.cleanEmailOrURLString(existing ?? "")
    let cleanIncoming = CountryCodeResolver.cleanEmailOrURLString(incoming ?? "")
    if cleanExisting.isEmpty && !cleanIncoming.isEmpty {
      return incoming
    }

    if isGenericFallbackEmailLabel(cleanExisting)
      && !cleanIncoming.isEmpty
      && !isGenericFallbackEmailLabel(cleanIncoming)
    {
      return incoming
    }

    return existing
  }

  private static func isGenericFallbackEmailLabel(_ label: String) -> Bool {
    let trimmed = CountryCodeResolver.cleanEmailOrURLString(label)
    if trimmed.isEmpty || trimmed == CNLabelOther {
      return true
    }

    if trimmed.uppercased() == "OTHER" {
      return true
    } else {
      return false
    }
  }

  private static func isGenericFallbackPhoneLabel(_ label: String) -> Bool {
    let trimmed = CountryCodeResolver.cleanEmailOrURLString(label)
    if trimmed.isEmpty || trimmed == CNLabelOther {
      return true
    }

    let upper = trimmed.uppercased()
    return genericPhoneLabelTokens.contains(upper)
  }

  private static func isRawSyncPhoneLabel(_ label: String) -> Bool {
    let trimmed = CountryCodeResolver.cleanEmailOrURLString(label)
    // Native Apple phone label constants whose runtime values are plain display strings ("iPhone"
    // and "Apple Watch", rather than "_$!<...>!$_") must be recognized as rich canonical labels.
    if trimmed == CNLabelPhoneNumberiPhone || trimmed == CNLabelPhoneNumberAppleWatch {
      return false
    }

    let upper = trimmed.uppercased()
    return rawSyncPhoneLabels.contains(upper)
  }

  private static func suggestedUpgradedPhoneLabel(
    currentRawLabel: String?,
    parsed: PhoneNumber?,
    isOrganizationCard: Bool
  ) -> String? {
    let raw = currentRawLabel ?? ""
    let trimmed = CountryCodeResolver.cleanEmailOrURLString(raw)
    if trimmed == CNLabelPhoneNumberiPhone {
      if raw != CNLabelPhoneNumberiPhone {
        return CNLabelPhoneNumberiPhone
      }

      return nil
    }

    if trimmed == CNLabelPhoneNumberAppleWatch {
      if raw != CNLabelPhoneNumberAppleWatch {
        return CNLabelPhoneNumberAppleWatch
      }

      return nil
    }

    let upper = trimmed.uppercased()

    // 1. Normalize raw vCard / CardDAV label tokens into native iOS CNLabel constants.
    switch upper {
    case "CELL", "MOBILE":
      return CNLabelPhoneNumberMobile
    case "IPHONE":
      return CNLabelPhoneNumberiPhone
    case "APPLE WATCH", "APPLEWATCH":
      return CNLabelPhoneNumberAppleWatch
    case "HOME":
      return CNLabelHome
    case "WORK":
      return CNLabelWork
    case "MAIN":
      return CNLabelPhoneNumberMain
    case "PAGER":
      return CNLabelPhoneNumberPager
    case "HOME FAX", "HOMEFAX":
      return CNLabelPhoneNumberHomeFax
    case "WORK FAX", "WORKFAX":
      return CNLabelPhoneNumberWorkFax
    case "OTHER FAX", "OTHERFAX", "FAX":
      return CNLabelPhoneNumberOtherFax
    case "OTHER":
      if let parsed {
        if parsed.type == .mobile {
          return CNLabelPhoneNumberMobile
        }

        if parsed.type == .pager {
          return CNLabelPhoneNumberPager
        }
      }

      return CNLabelOther
    case "VOICE", "TEL", "PREF":
      if let parsed {
        if parsed.type == .mobile {
          return CNLabelPhoneNumberMobile
        }

        if parsed.type == .pager {
          return CNLabelPhoneNumberPager
        }

        if isOrganizationCard && (parsed.type == .fixedLine || parsed.type == .tollFree) {
          return CNLabelPhoneNumberMain
        }
      }

      if isOrganizationCard {
        return CNLabelPhoneNumberMain
      } else {
        return CNLabelHome
      }
    default:
      break
    }

    // 2. Upgrade blank or generic "other" labels ONLY when PhoneNumberKit knows an unambiguous
    // number type (e.g. distinct .mobile or .pager range—never guessing on NANP .fixedLineOrMobile).
    guard let parsed else {
      return nil
    }

    if trimmed.isEmpty {
      switch parsed.type {
      case .mobile:
        return CNLabelPhoneNumberMobile
      case .pager:
        return CNLabelPhoneNumberPager
      case .fixedLine, .tollFree:
        if isOrganizationCard {
          return CNLabelPhoneNumberMain
        }

        return nil
      default:
        return nil
      }
    }

    if trimmed == CNLabelOther {
      if parsed.type == .mobile {
        return CNLabelPhoneNumberMobile
      }

      if parsed.type == .pager {
        return CNLabelPhoneNumberPager
      }
    }

    return nil
  }

  private static func displayPhoneLabel(_ rawLabel: String?) -> String {
    let sanitized = CountryCodeResolver.sanitizedLocalizedLabel(rawLabel)
    if sanitized.isEmpty {
      return "unlabeled"
    }

    return sanitized
  }

  // MARK: - Email Deduplication & Hygiene

  private static func polishEmails(
    _ emails: [CNLabeledValue<NSString>]
  ) -> (updatedEmails: [CNLabeledValue<NSString>], changes: [CardPolishChange], didChange: Bool) {
    guard !emails.isEmpty else {
      return ([], [], false)
    }

    var result: [CNLabeledValue<NSString>] = []
    var indexByKey: [String: Int] = [:]
    let trackDuplicates: Bool
    if emails.count > 1 {
      trackDuplicates = true
      indexByKey.reserveCapacity(emails.count)
    } else {
      trackDuplicates = false
    }

    var blankRemovedCount = 0
    var nonBlankCount = 0
    var duplicateCount = 0
    var cleanedCaseOrWhitespaceCount = 0
    var sampleBefore = ""
    var sampleAfter = ""

    for entry in emails {
      let raw = String(entry.value)
      let trimmed = CountryCodeResolver.cleanEmailOrURLString(raw)
      guard !trimmed.isEmpty else {
        blankRemovedCount += 1
        continue
      }

      nonBlankCount += 1

      let normalizedEmail: String
      if isAllUppercaseEmail(trimmed) {
        normalizedEmail = trimmed.lowercased()
      } else {
        normalizedEmail = trimmed
      }

      if normalizedEmail != raw {
        cleanedCaseOrWhitespaceCount += 1
        if sampleBefore.isEmpty {
          sampleBefore = raw
          sampleAfter = normalizedEmail
        }
      }

      if trackDuplicates {
        let key = normalizedEmail.lowercased()
        if let existingIdx = indexByKey[key] {
          duplicateCount += 1
          let existing = result[existingIdx]
          let existingVal = String(existing.value)
          let preferredVal: String
          if isAllUppercaseEmail(existingVal) || existingVal == normalizedEmail.uppercased() {
            preferredVal = normalizedEmail.lowercased()
          } else if normalizedEmail == normalizedEmail.lowercased()
            && existingVal != normalizedEmail
          {
            preferredVal = normalizedEmail
          } else {
            preferredVal = existingVal
          }

          let mergedLabel = chooseRicherEmailLabel(existing: existing.label, incoming: entry.label)
          if mergedLabel != existing.label {
            result[existingIdx] = existing.settingLabel(
              mergedLabel,
              value: preferredVal as NSString
            )
          } else if preferredVal != existingVal {
            result[existingIdx] = existing.settingValue(preferredVal as NSString)
          }
        } else {
          indexByKey[key] = result.count
          if normalizedEmail != raw {
            result.append(entry.settingValue(normalizedEmail as NSString))
          } else {
            result.append(entry)
          }
        }
      } else {
        if normalizedEmail != raw {
          result.append(entry.settingValue(normalizedEmail as NSString))
        } else {
          result.append(entry)
        }
      }
    }

    var blankEmailLabelClearedCount = 0
    var emailLabelUpgrades: [(before: String, after: String)] = []
    for idx in result.indices {
      let entry = result[idx]
      if let rawLabel = entry.label, !rawLabel.isEmpty {
        let cleanedLabel = CountryCodeResolver.cleanEmailOrURLString(rawLabel)
        if cleanedLabel.isEmpty {
          result[idx] = entry.settingLabel(nil)
          blankEmailLabelClearedCount += 1
        } else if cleanedLabel != rawLabel {
          let afterText = CountryCodeResolver.sanitizedLocalizedLabel(cleanedLabel)
          result[idx] = entry.settingLabel(cleanedLabel)
          emailLabelUpgrades.append((before: rawLabel, after: afterText))
        }
      }
    }

    var changes: [CardPolishChange] = []
    let didChange: Bool
    if blankRemovedCount > 0
      || duplicateCount > 0
      || cleanedCaseOrWhitespaceCount > 0
      || blankEmailLabelClearedCount > 0
      || !emailLabelUpgrades.isEmpty
    {
      didChange = true
    } else {
      didChange = false
    }

    if blankRemovedCount > 0 {
      let blankText = pluralizedCount(
        blankRemovedCount,
        singular: "blank email",
        plural: "blank emails"
      )
      changes.append(
        CardPolishChange(
          id: "blank-emails",
          badge: "Remove \(blankText)",
          beforeSummary: pluralizedCount(emails.count, singular: "email", plural: "emails"),
          afterSummary: pluralizedCount(nonBlankCount, singular: "email", plural: "emails")
        )
      )
    }

    if duplicateCount > 0 {
      let dupText = pluralizedCount(
        duplicateCount,
        singular: "duplicate email",
        plural: "duplicate emails"
      )
      changes.append(
        CardPolishChange(
          id: "dup-emails",
          badge: "Remove \(dupText)",
          beforeSummary: pluralizedCount(nonBlankCount, singular: "email", plural: "emails"),
          afterSummary: "\(result.count) unique"
        )
      )
    }

    if cleanedCaseOrWhitespaceCount > 0 {
      changes.append(
        CardPolishChange(
          id: "clean-email",
          badge: "Clean email format",
          beforeSummary: sampleBefore,
          afterSummary: sampleAfter
        )
      )
    }

    if blankEmailLabelClearedCount > 0 {
      let blankLabelText = pluralizedCount(
        blankEmailLabelClearedCount,
        singular: "blank email label",
        plural: "blank email labels"
      )
      changes.append(
        CardPolishChange(
          id: "blank-email-labels",
          badge: "Remove \(blankLabelText)",
          beforeSummary: "whitespace",
          afterSummary: "unlabeled"
        )
      )
    }

    if let firstEmailLabelUpgrade = emailLabelUpgrades.first {
      let badge: String
      if emailLabelUpgrades.count == 1 {
        badge = "Email label → \(firstEmailLabelUpgrade.after)"
      } else {
        badge = "Update \(emailLabelUpgrades.count) email labels"
      }

      changes.append(
        CardPolishChange(
          id: "email-labels",
          badge: badge,
          beforeSummary: firstEmailLabelUpgrade.before,
          afterSummary: firstEmailLabelUpgrade.after
        )
      )
    }

    return (result, changes, didChange)
  }

  private static func isAllUppercaseEmail(_ email: String) -> Bool {
    var letterCount = 0
    for scalar in email.unicodeScalars where scalar.properties.isAlphabetic {
      letterCount += 1
      if !scalar.properties.isUppercase {
        return false
      }
    }

    if letterCount >= 3 {
      return true
    } else {
      return false
    }
  }

  // MARK: - Name Casing, Whitespace & Single-Field Splitting

  private static func polishNameFields(on contact: CNContact) -> NamePolishOutcome {
    guard
      contact.isKeyAvailable(CNContactGivenNameKey),
      contact.isKeyAvailable(CNContactMiddleNameKey),
      contact.isKeyAvailable(CNContactFamilyNameKey)
    else {
      return .unchanged
    }

    let isOrgCard: Bool
    if contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization {
      isOrgCard = true
    } else {
      isOrgCard = false
    }

    let origGiven = contact.givenName
    let origMiddle = contact.middleName
    let origFamily = contact.familyName
    let origOrg: String
    if contact.isKeyAvailable(CNContactOrganizationNameKey) {
      origOrg = contact.organizationName
    } else {
      origOrg = ""
    }

    var newGiven = collapseWhitespace(origGiven)
    var newMiddle = collapseWhitespace(origMiddle)
    var newFamily = collapseWhitespace(origFamily)
    let newOrg = collapseWhitespace(origOrg)

    var didSplitSingleField = false
    var requiresReview = false

    // Split full names stuffed into givenName when middleName and familyName are empty on person cards.
    let matchesOrgName =
      !newOrg.isEmpty && newGiven.caseInsensitiveCompare(newOrg) == .orderedSame
    if !isOrgCard && !matchesOrgName && newMiddle.isEmpty && newFamily.isEmpty && !newGiven.isEmpty {
      if let split = splitSingleFieldPersonName(newGiven) {
        newGiven = split.given
        newMiddle = split.middle
        newFamily = split.family
        didSplitSingleField = true
        if split.requiresReview {
          requiresReview = true
        }
      }
    }

    let shouldPreserveOrgIdentityCasing =
      isOrgCard || (matchesOrgName && newMiddle.isEmpty && newFamily.isEmpty)

    let casedGiven: String
    let casedMiddle: String
    let casedFamily: String
    if shouldPreserveOrgIdentityCasing {
      casedGiven = newGiven
      casedMiddle = newMiddle
      casedFamily = newFamily
    } else {
      let wholeNameAllCaps = isEntirePersonNameAllUppercase(
        given: newGiven,
        middle: newMiddle,
        family: newFamily
      )

      // Normalize ALL-CAPS or all-lowercase person name components conservatively.
      casedGiven = normalizePersonNameCasing(
        newGiven,
        allowLowercaseParticles: false,
        allowStandaloneParticle: false,
        wholeNameIsAllUppercase: wholeNameAllCaps
      )
      casedMiddle = normalizePersonNameCasing(
        newMiddle,
        allowLowercaseParticles: true,
        allowStandaloneParticle: !newFamily.isEmpty,
        wholeNameIsAllUppercase: wholeNameAllCaps
      )
      casedFamily = normalizePersonNameCasing(
        newFamily,
        allowLowercaseParticles: true,
        allowStandaloneParticle: false,
        wholeNameIsAllUppercase: wholeNameAllCaps
      )
    }

    let didChangePersonName =
      casedGiven != origGiven || casedMiddle != origMiddle || casedFamily != origFamily
    let didChangeOrg =
      contact.isKeyAvailable(CNContactOrganizationNameKey) && newOrg != origOrg

    guard didChangePersonName || didChangeOrg else {
      return .unchanged
    }

    let beforeName = formatRawPersonPreview(given: origGiven, middle: origMiddle, family: origFamily)
    let afterName = formatStructuredPersonPreview(
      given: casedGiven,
      middle: casedMiddle,
      family: casedFamily
    )

    var changes: [CardPolishChange] = []
    if didSplitSingleField {
      if casedGiven.isEmpty && !casedFamily.isEmpty {
        changes.append(
          CardPolishChange(
            id: "split-name",
            badge: "Move to last name",
            beforeSummary: "First: \(beforeName)",
            afterSummary: "Last: \(casedFamily)"
          )
        )
      } else {
        changes.append(
          CardPolishChange(
            id: "split-name",
            badge: "Split first & last name",
            beforeSummary: beforeName,
            afterSummary: afterName
          )
        )
      }
    } else if casedGiven != newGiven || casedMiddle != newMiddle || casedFamily != newFamily {
      changes.append(
        CardPolishChange(
          id: "name-case",
          badge: "Fix name capitalization",
          beforeSummary: beforeName,
          afterSummary: afterName
        )
      )
    } else if didChangePersonName {
      if afterName.isEmpty {
        changes.append(
          CardPolishChange(
            id: "name-space",
            badge: "Remove blank name",
            beforeSummary: "whitespace",
            afterSummary: "cleared"
          )
        )
      } else {
        let effectiveBeforeName: String
        if beforeName == afterName {
          var rawComponents: [String] = []
          for component in [origGiven, origMiddle, origFamily] {
            if !component.isEmpty {
              rawComponents.append(component)
            }
          }

          effectiveBeforeName = rawComponents.joined(separator: " ")
        } else {
          effectiveBeforeName = beforeName
        }

        changes.append(
          CardPolishChange(
            id: "name-space",
            badge: "Trim name whitespace",
            beforeSummary: effectiveBeforeName,
            afterSummary: afterName
          )
        )
      }
    }

    if didChangeOrg {
      if newOrg.isEmpty {
        changes.append(
          CardPolishChange(
            id: "org-space",
            badge: "Remove blank company",
            beforeSummary: "whitespace",
            afterSummary: "cleared"
          )
        )
      } else {
        changes.append(
          CardPolishChange(
            id: "org-space",
            badge: "Trim company whitespace",
            beforeSummary: origOrg,
            afterSummary: newOrg
          )
        )
      }
    }

    return NamePolishOutcome(
      changes: changes,
      didChange: true,
      didChangePersonName: didChangePersonName,
      didChangeOrg: didChangeOrg,
      requiresReview: requiresReview,
      casedGiven: casedGiven,
      casedMiddle: casedMiddle,
      casedFamily: casedFamily,
      newOrg: newOrg
    )
  }

  private static func splitSingleFieldPersonName(
    _ singleField: String
  ) -> (given: String, middle: String, family: String, requiresReview: Bool)? {
    guard
      !singleField.contains(",")
        && !singleField.contains("/")
        && !singleField.contains("@")
        && !singleField.contains("(")
        && !singleField.contains(")")
        && !singleField.contains("[")
        && !singleField.contains("]")
    else {
      return nil
    }

    let words = singleField.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard words.count == 2 || words.count == 3 else {
      return nil
    }

    for word in words {
      let hasDigit = word.unicodeScalars.contains { $0.properties.numericType != nil }
      let hasLetter = word.unicodeScalars.contains { $0.properties.isAlphabetic }
      let hasFamilyFirstScript = word.unicodeScalars.contains(where: isFamilyFirstEastAsianScalar)
      if hasDigit || !hasLetter || hasFamilyFirstScript {
        return nil
      }

      let normalizedWord = normalizedAbbreviationToken(word)
      if organizationIndicators.contains(normalizedWord) {
        return nil
      }
    }

    let firstNormalized = normalizedAbbreviationToken(words[0])
    let lastNormalized = normalizedAbbreviationToken(words[words.count - 1])
    if leadingHonorificPrefixes.contains(firstNormalized)
      || trailingNameSuffixes.contains(lastNormalized)
    {
      return nil
    }

    if words.count == 2 {
      if isCompoundSurnameOrParticlePrefix(words[0]) {
        return (
          given: "",
          middle: "",
          family: "\(words[0]) \(words[1])",
          requiresReview: true
        )
      }

      return (given: words[0], middle: "", family: words[1], requiresReview: false)
    }

    // Three-word double-particle surnames entered in `givenName` alone (e.g. "van der Berg",
    // "de la Cruz", "de los Santos", "von der Leyen") belong intact in `familyName`.
    if isCompoundSurnameOrParticlePrefix(words[0]) && isLowercaseNobiliaryParticle(words[1]) {
      return (
        given: "",
        middle: "",
        family: "\(words[0]) \(words[1]) \(words[2])",
        requiresReview: true
      )
    }

    // Three-word single-field names (e.g. "John Paul Smith", "Maria de Cruz", or "Camille St. Clair")
    if isCompoundSurnameOrParticlePrefix(words[1]) {
      return (
        given: words[0],
        middle: "",
        family: "\(words[1]) \(words[2])",
        requiresReview: true
      )
    }

    return (given: words[0], middle: words[1], family: words[2], requiresReview: true)
  }

  private static func normalizedSurnamePrefixToken(_ word: String) -> String {
    return CountryCodeResolver.trimInvisibleAndWhitespace(
      CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(word)
    )
      .trimmingCharacters(in: .punctuationCharacters)
      .lowercased()
  }

  private static func isLowercaseNobiliaryParticle(_ word: String) -> Bool {
    return lowercaseNobiliaryParticles.contains(normalizedSurnamePrefixToken(word))
  }

  private static func isCompoundSurnameOrParticlePrefix(_ word: String) -> Bool {
    let stripped = normalizedSurnamePrefixToken(word)
    if lowercaseNobiliaryParticles.contains(stripped)
      || compoundSurnamePrefixes.contains(stripped)
    {
      return true
    } else {
      return false
    }
  }

  /// Returns true for CJK Unified/Compatibility Ideographs, Hiragana, Katakana, Bopomofo, and
  /// Hangul scalars whose traditional name order is family-first rather than Western `<Given> <Family>`.
  private static func isFamilyFirstEastAsianScalar(_ scalar: Unicode.Scalar) -> Bool {
    if scalar.properties.isIdeographic {
      return true
    }

    let v = scalar.value
    if (v >= 0x3040 && v <= 0x30FF)
      || (v >= 0x3100 && v <= 0x312F)
      || (v >= 0x31A0 && v <= 0x31FF)
      || (v >= 0xFF66 && v <= 0xFF9F)
    {
      return true
    }

    if (v >= 0xAC00 && v <= 0xD7FF)
      || (v >= 0x1100 && v <= 0x11FF)
      || (v >= 0x3130 && v <= 0x318F)
      || (v >= 0xA960 && v <= 0xA97F)
    {
      return true
    }

    return false
  }

  /// Trims leading/trailing punctuation and strips internal abbreviation periods (such as in
  /// "M.D.", "Ph.D.", "D.D.S.", or "L.L.C.") without collapsing hyphens or other internal
  /// punctuation so hyphenated surnames and compound tokens remain distinct.
  private static func normalizedAbbreviationToken(_ token: String) -> String {
    let cleaned = CountryCodeResolver.trimInvisibleAndWhitespace(
      CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(token)
    )
    let trimmed = cleaned.trimmingCharacters(in: .punctuationCharacters)
    guard trimmed.contains(".") else {
      return trimmed.lowercased()
    }

    var collapsed = ""
    collapsed.reserveCapacity(trimmed.count)
    for character in trimmed {
      if character != "." {
        collapsed.append(character)
      }
    }

    return collapsed.lowercased()
  }

  private static func isPreservedUppercaseToken(_ token: String) -> Bool {
    let cleaned = CountryCodeResolver.trimInvisibleAndWhitespace(
      CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(token)
    )
    let trimmedUpper = cleaned.trimmingCharacters(in: .punctuationCharacters).uppercased()
    return isPreservedUppercaseStrippedToken(trimmedUpper)
  }

  private static func isPreservedUppercaseStrippedToken(_ trimmedUpper: String) -> Bool {
    if preservedUppercaseShortTokens.contains(trimmedUpper) {
      return true
    }

    if preservedUppercaseDottedTokens.contains(trimmedUpper) {
      return true
    }

    if isSingleLetterDottedInitialism(trimmedUpper) {
      return true
    }

    return false
  }

  private static func isSingleLetterDottedInitialism(_ trimmedToken: String) -> Bool {
    guard trimmedToken.contains(".") else {
      return false
    }

    let segments = trimmedToken.split(separator: ".", omittingEmptySubsequences: false)
    guard segments.count >= 2 else {
      return false
    }

    for segment in segments {
      guard segment.count == 1, let character = segment.first, character.isLetter else {
        return false
      }
    }

    return true
  }

  private enum ASCIIUppercaseScanState {
    case foundLowercase
    case asciiOnly
    case foundNonASCII
  }

  private static func scanASCIIUppercaseState(
    _ text: String,
    sawPotentialThreePlusUpper: inout Bool
  ) -> ASCIIUppercaseScanState {
    var currentTokenUpperCount = 0
    for byte in text.utf8 {
      if byte >= 0x80 {
        return .foundNonASCII
      }

      if byte >= 0x61 && byte <= 0x7A {
        return .foundLowercase
      }

      if byte >= 0x41 && byte <= 0x5A {
        currentTokenUpperCount += 1
        if currentTokenUpperCount >= 3 {
          sawPotentialThreePlusUpper = true
        }
      } else if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) || byte == 0x2C {
        currentTokenUpperCount = 0
      }
    }

    return .asciiOnly
  }

  static func isEntirePersonNameAllUppercase(
    given: String,
    middle: String,
    family: String
  ) -> Bool {
    var sawPotentialThreePlusUpper = false
    var sawNonASCII = false

    let givenState = scanASCIIUppercaseState(
      given,
      sawPotentialThreePlusUpper: &sawPotentialThreePlusUpper
    )
    if givenState == .foundLowercase {
      return false
    }

    if givenState == .foundNonASCII {
      sawNonASCII = true
    }

    let middleState = scanASCIIUppercaseState(
      middle,
      sawPotentialThreePlusUpper: &sawPotentialThreePlusUpper
    )
    if middleState == .foundLowercase {
      return false
    }

    if middleState == .foundNonASCII {
      sawNonASCII = true
    }

    let familyState = scanASCIIUppercaseState(
      family,
      sawPotentialThreePlusUpper: &sawPotentialThreePlusUpper
    )
    if familyState == .foundLowercase {
      return false
    }

    if familyState == .foundNonASCII {
      sawNonASCII = true
    }

    if !sawNonASCII && !sawPotentialThreePlusUpper {
      return false
    }

    return isEntirePersonNameAllUppercaseSlowPath(
      given: given,
      middle: middle,
      family: family
    )
  }

  static func isEntirePersonNameAllUppercaseSlowPath(
    given: String,
    middle: String,
    family: String
  ) -> Bool {
    let words = [given, middle, family]
      .joined(separator: " ")
      .split(whereSeparator: { $0.isWhitespace })
    var hasThreePlusUpperWord = false

    for word in words {
      let subtokens = word.split(separator: ",", omittingEmptySubsequences: true)
      for subtoken in subtokens {
        let tokenString = String(subtoken)
        var letterCount = 0
        for scalar in tokenString.unicodeScalars where scalar.properties.isAlphabetic {
          if scalar.properties.isLowercase {
            return false
          }

          if scalar.properties.isUppercase {
            letterCount += 1
          }
        }

        if letterCount >= 3 && !isPreservedUppercaseToken(tokenString) {
          hasThreePlusUpperWord = true
        }
      }
    }

    if hasThreePlusUpperWord {
      return true
    } else {
      return false
    }
  }

  static func isSingleMixedCaseASCIIWord(_ text: String) -> Bool {
    var hasUpper = false
    var hasLower = false

    for byte in text.utf8 {
      if byte >= 0x80 {
        return false
      }

      if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) || byte == 0x2C {
        return false
      }

      if byte >= 0x41 && byte <= 0x5A {
        hasUpper = true
      } else if byte >= 0x61 && byte <= 0x7A {
        hasLower = true
      }
    }

    if hasUpper && hasLower {
      return true
    } else {
      return false
    }
  }

  static func normalizePersonNameCasing(
    _ text: String,
    allowLowercaseParticles: Bool,
    allowStandaloneParticle: Bool,
    wholeNameIsAllUppercase: Bool
  ) -> String {
    guard !text.isEmpty else {
      return text
    }

    if isSingleMixedCaseASCIIWord(text) {
      return text
    }

    let effectiveAllUppercase: Bool
    if wholeNameIsAllUppercase {
      effectiveAllUppercase = true
    } else {
      effectiveAllUppercase = isEntirePersonNameAllUppercase(given: text, middle: "", family: "")
    }

    let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    var transformed: [String] = []
    transformed.reserveCapacity(words.count)

    for (index, word) in words.enumerated() {
      transformed.append(
        normalizeWordCasing(
          word,
          isLeadingWord: index == 0,
          totalWords: words.count,
          allowLowercaseParticles: allowLowercaseParticles,
          allowStandaloneParticle: allowStandaloneParticle,
          wholeNameIsAllUppercase: effectiveAllUppercase
        )
      )
    }

    return transformed.joined(separator: " ")
  }

  private static func normalizeWordCasing(
    _ word: String,
    isLeadingWord: Bool,
    totalWords: Int,
    allowLowercaseParticles: Bool,
    allowStandaloneParticle: Bool,
    wholeNameIsAllUppercase: Bool
  ) -> String {
    if word.contains(",") {
      let segments = word.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
      var nonEmptyCount = 0
      for segment in segments where !segment.isEmpty {
        nonEmptyCount += 1
      }

      if nonEmptyCount >= 2 {
        var normalizedSegments: [String] = []
        normalizedSegments.reserveCapacity(segments.count)
        for (segmentIndex, segment) in segments.enumerated() {
          if segment.isEmpty {
            normalizedSegments.append(segment)
          } else {
            normalizedSegments.append(
              normalizeWordCasing(
                segment,
                isLeadingWord: isLeadingWord && segmentIndex == 0,
                totalWords: totalWords,
                allowLowercaseParticles: allowLowercaseParticles,
                allowStandaloneParticle: allowStandaloneParticle,
                wholeNameIsAllUppercase: wholeNameIsAllUppercase
              )
            )
          }
        }

        return normalizedSegments.joined(separator: ",")
      }
    }

    var letterCount = 0
    var allUpper = true
    var allLower = true
    var hasCasedScript = false

    for scalar in word.unicodeScalars where scalar.properties.isAlphabetic {
      letterCount += 1
      if scalar.properties.isUppercase || scalar.properties.isLowercase {
        hasCasedScript = true
      }

      if !scalar.properties.isUppercase {
        allUpper = false
      }

      if !scalar.properties.isLowercase {
        allLower = false
      }
    }

    guard hasCasedScript && letterCount >= 2 else {
      return word
    }

    if allUpper {
      let strippedUpper = CountryCodeResolver.trimInvisibleAndWhitespace(
        CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(word)
      )
        .trimmingCharacters(in: .punctuationCharacters)
        .uppercased()
      if isPreservedUppercaseStrippedToken(strippedUpper) {
        return word
      }

      if letterCount < 3 && !wholeNameIsAllUppercase {
        return word
      }

      if allowLowercaseParticles
        && (totalWords > 1 || allowStandaloneParticle)
        && lowercaseNobiliaryParticles.contains(strippedUpper.lowercased())
      {
        return word.lowercased()
      }

      return titleCasePunctuatedWord(word)
    }

    if allLower {
      let strippedUpper = CountryCodeResolver.trimInvisibleAndWhitespace(
        CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(word)
      )
        .trimmingCharacters(in: .punctuationCharacters)
        .uppercased()
      if preservedUppercaseDottedTokens.contains(strippedUpper) {
        return word.uppercased()
      }

      if allowLowercaseParticles
        && (totalWords > 1 || allowStandaloneParticle)
        && lowercaseNobiliaryParticles.contains(strippedUpper.lowercased())
      {
        return word
      }

      return titleCasePunctuatedWord(word)
    }

    return word
  }

  private static func titleCasePunctuatedWord(_ word: String) -> String {
    var result = ""
    var capitalizeNext = true
    var forceCapitalizeAtIndex: Int?
    let characters = Array(word)

    for (idx, char) in characters.enumerated() {
      if char == "-" || char == "." || char == "," || char == "/" {
        result.append(char)
        capitalizeNext = true
        forceCapitalizeAtIndex = nil
      } else if char == "'" || char == "’" {
        result.append(char)
        forceCapitalizeAtIndex = nil
        let afterApostrophe = CountryCodeResolver.trimInvisibleAndWhitespace(
          CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(
            String(characters[(idx + 1)...])
          )
        )
        let segmentEnd =
          afterApostrophe.firstIndex(where: { nextChar in
            if nextChar.isLetter {
              return false
            } else {
              return true
            }
          }) ?? afterApostrophe.endIndex
        let nextLetterSegment = afterApostrophe[..<segmentEnd].lowercased()
        if nextLetterSegment == "s" {
          capitalizeNext = false
        } else {
          capitalizeNext = true
        }
      } else if char.isLetter {
        if idx == forceCapitalizeAtIndex {
          result.append(String(char).uppercased())
          forceCapitalizeAtIndex = nil
          capitalizeNext = false
        } else if capitalizeNext {
          result.append(String(char).uppercased())
          capitalizeNext = false
          if hasMcSurnamePrefix(in: characters, startingAt: idx) {
            forceCapitalizeAtIndex = idx + 2
          }
        } else {
          result.append(String(char).lowercased())
        }
      } else {
        result.append(char)
        forceCapitalizeAtIndex = nil
      }
    }

    return result
  }

  private static func hasMcSurnamePrefix(
    in characters: [Character],
    startingAt startIndex: Int
  ) -> Bool {
    guard startIndex + 3 < characters.count else {
      return false
    }

    let first = characters[startIndex]
    let second = characters[startIndex + 1]
    guard (first == "m" || first == "M") && (second == "c" || second == "C") else {
      return false
    }

    var segmentLetterCount = 0
    var scanIndex = startIndex
    while scanIndex < characters.count && characters[scanIndex].isLetter {
      segmentLetterCount += 1
      scanIndex += 1
    }

    if segmentLetterCount >= 4 {
      return true
    } else {
      return false
    }
  }

  static func collapseWhitespace(_ raw: String) -> String {
    if isAlreadyCollapsedWhitespace(raw) {
      return raw
    }

    let stripped = CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(raw)
    let parts = stripped
      .split(whereSeparator: { $0.isWhitespace })
      .map { CountryCodeResolver.trimInvisibleAndWhitespace(String($0)) }
      .filter { !$0.isEmpty }
    return parts.joined(separator: " ")
  }

  private static func isAlreadyCollapsedWhitespace(_ raw: String) -> Bool {
    if raw.isEmpty {
      return true
    }

    var isAtStart = true
    var previousWasSpace = false
    var previousWasJoiner = false

    for scalar in raw.unicodeScalars {
      let value = scalar.value
      if value == 0x20 {
        if isAtStart || previousWasSpace || previousWasJoiner {
          return false
        }

        previousWasSpace = true
        previousWasJoiner = false
      } else if value == 0x200C || value == 0x200D {
        if isAtStart || previousWasSpace {
          return false
        }

        previousWasSpace = false
        previousWasJoiner = true
      } else if CountryCodeResolver.isWhitespaceOrInvisibleFormatScalar(scalar)
        || scalar.properties.isWhitespace
      {
        return false
      } else if previousWasSpace && value >= 0x80 {
        // Non-ASCII scalars (combining marks, variation selectors, spacing marks, etc.) can
        // extend a preceding U+0020 grapheme cluster; delegate to the exact slow path.
        return false
      } else {
        previousWasSpace = false
        previousWasJoiner = false
      }

      isAtStart = false
    }

    if previousWasSpace || previousWasJoiner {
      return false
    } else {
      return true
    }
  }

  private static func formatRawPersonPreview(given: String, middle: String, family: String) -> String {
    let parts = [given, middle, family]
      .map { CountryCodeResolver.trimInvisibleAndWhitespace($0) }
      .filter { !$0.isEmpty }
    return parts.joined(separator: " ")
  }

  private static func formatStructuredPersonPreview(
    given: String,
    middle: String,
    family: String
  ) -> String {
    let parts = [given, middle, family].filter { !$0.isEmpty }
    if !given.isEmpty && !family.isEmpty && middle.isEmpty {
      return "\(given) · \(family)"
    }

    return parts.joined(separator: " ")
  }

  fileprivate static func displayTitle(for contact: CNContact) -> String {
    return Contact.resolvedCardDisplayTitle(for: contact)
  }
}

// MARK: - Incomplete & Ghost Cards Engine

enum IncompleteCardsEngine {
  static func detectItems(
    from contacts: [CNContact],
    thumbnailDataProvider: ((Set<String>) -> [String: Data])? = nil,
    thumbnailDigestProvider: ((Set<String>) -> [String: String])? = nil
  ) -> [IncompleteCardItem] {
    var items: [IncompleteCardItem] = []
    let hasThumbnailProvider: Bool
    if thumbnailDigestProvider != nil || thumbnailDataProvider != nil {
      hasThumbnailProvider = true
    } else {
      hasThumbnailProvider = false
    }

    var deferredNamelessIndices: [Int] = []
    var neededIDs: Set<String> = []

    for contact in contacts {
      if let item = classifyContact(contact, deferNamelessSignature: hasThumbnailProvider) {
        if hasThumbnailProvider && item.kind == .namelessContact && item.stateSignature.isEmpty {
          deferredNamelessIndices.append(items.count)
          neededIDs.insert(item.id)
        }

        items.append(item)
      }
    }

    if !neededIDs.isEmpty {
      let hydratedThumbnailDigests: [String: String]
      if let thumbnailDigestProvider {
        hydratedThumbnailDigests = thumbnailDigestProvider(neededIDs)
      } else if let thumbnailDataProvider {
        let hydratedThumbnails = thumbnailDataProvider(neededIDs)
        hydratedThumbnailDigests = DuplicateGroup.makeThumbnailDigests(from: hydratedThumbnails)
      } else {
        hydratedThumbnailDigests = [:]
      }

      for index in deferredNamelessIndices {
        let item = items[index]
        let thumbDigest: String?
        if let candidate = hydratedThumbnailDigests[item.id], !candidate.isEmpty {
          thumbDigest = candidate
        } else {
          thumbDigest = nil
        }

        let signature = makeNamelessStateSignature(
          for: item.contact,
          primaryPoint: item.displayTitle,
          hydratedThumbnailDigest: thumbDigest
        )
        items[index] = IncompleteCardItem(
          id: item.id,
          contact: item.contact,
          kind: item.kind,
          displayTitle: item.displayTitle,
          detailSummary: item.detailSummary,
          initials: item.initials,
          avatarColorIndex: item.avatarColorIndex,
          stateSignature: signature,
          isChecked: item.isChecked
        )
      }
    }

    items.sort { lhs, rhs in
      if lhs.kind != rhs.kind {
        return sortOrder(for: lhs.kind) < sortOrder(for: rhs.kind)
      }

      let cmp = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
      if cmp != .orderedSame {
        return cmp == .orderedAscending
      }

      return lhs.id < rhs.id
    }

    return items
  }

  private static func sortOrder(for kind: IncompleteCardKind) -> Int {
    switch kind {
    case .blankGhost:
      0
    case .namelessContact:
      1
    case .unreachableNameOnly:
      2
    }
  }

  private static func classifyContact(
    _ contact: CNContact,
    deferNamelessSignature: Bool = false
  ) -> IncompleteCardItem? {
    let hasAnyIdentity = hasAnyPersonName(contact) || hasAnyOrganizationInfo(contact)
    let hasPhoneOrEmail = hasAnyNonEmptyPhone(contact) || hasAnyNonEmptyEmail(contact)
    let hasAnyReachability: Bool
    if hasPhoneOrEmail {
      hasAnyReachability = true
    } else if hasAnyNonEmptyPostalAddress(contact) || hasAnyURLSocialOrIM(contact) {
      hasAnyReachability = true
    } else {
      hasAnyReachability = false
    }

    // Complete cards (both identity and reachability) exit immediately without scanning metadata
    // or allocating phone/email arrays.
    if hasAnyIdentity && hasAnyReachability {
      return nil
    }

    // 1. Nameless card (has phone/email/address, zero person or company name).
    if !hasAnyIdentity && hasAnyReachability {
      let nonEmptyPhones = extractNonEmptyPhones(contact)
      let nonEmptyEmails = extractNonEmptyEmails(contact)
      let primaryPoint = nonEmptyPhones.first ?? nonEmptyEmails.first ?? "Unnamed Contact"
      var extraCount = (nonEmptyPhones.count + nonEmptyEmails.count) - 1
      if extraCount < 0 {
        extraCount = 0
      }

      let summary: String
      if extraCount > 0 {
        let moreFieldsText = CardPolishEngine.pluralizedCount(
          extraCount,
          singular: "more field",
          plural: "more fields"
        )
        summary = "No name • +\(moreFieldsText)"
      } else {
        summary = "Tap Edit to add a name, or select to remove"
      }

      let signature: String
      if deferNamelessSignature && ContactStoreService.needsThumbnailFetch(for: contact) {
        signature = ""
      } else {
        signature = makeNamelessStateSignature(for: contact, primaryPoint: primaryPoint)
      }

      return IncompleteCardItem(
        id: contact.identifier,
        contact: contact,
        kind: .namelessContact,
        displayTitle: primaryPoint,
        detailSummary: summary,
        initials: "#",
        avatarColorIndex: Contact.makeAvatarColorIndex(for: primaryPoint),
        stateSignature: signature,
        isChecked: false
      )
    }

    let hasPersonalMetadata = hasAnyBirthdayDateRelationOrPhoto(contact)

    // 2. Completely blank ghost card (zero name, zero contact points, zero metadata).
    if !hasAnyIdentity && !hasPersonalMetadata {
      return IncompleteCardItem(
        id: contact.identifier,
        contact: contact,
        kind: .blankGhost,
        displayTitle: "Empty Contact Card",
        detailSummary: "No name, phone, email, or details",
        initials: "?",
        avatarColorIndex: 0,
        stateSignature: "ghost",
        isChecked: true
      )
    }

    // 3. Name-only unreachable placeholder (has name/org, zero phones/emails/addresses/URLs/IM/social,
    // and no birthday/anniversary/family relation metadata that users intentionally keep for Calendar).
    if hasAnyIdentity && !hasPersonalMetadata {
      let title = CardPolishEngine.displayTitle(for: contact)
      let signature = makeUnreachableStateSignature(for: contact, displayTitle: title)
      return IncompleteCardItem(
        id: contact.identifier,
        contact: contact,
        kind: .unreachableNameOnly,
        displayTitle: title,
        detailSummary: "Name only — no phone, email, or address",
        initials: Contact.makeInitials(from: title),
        avatarColorIndex: Contact.makeAvatarColorIndex(for: title),
        stateSignature: signature,
        isChecked: false
      )
    }

    return nil
  }

  fileprivate static func encodeSignatureAtom(_ value: String) -> String {
    return "\(value.utf8.count):\(value)"
  }

  private static func sha256Hex(for data: Data) -> String {
    return IgnoredSuggestionsStore.hexString(from: SHA256.hash(data: data))
  }

  private static func serializeBirthdayComponents(_ components: DateComponents) -> String {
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
    if hasDefinedDateComponent(components.era), let eraValue = components.era {
      era = "\(eraValue)"
    } else {
      era = ""
    }

    let year: String
    if hasDefinedDateComponent(components.year), let yearValue = components.year {
      year = "\(yearValue)"
    } else {
      year = ""
    }

    let month: String
    if hasDefinedDateComponent(components.month), let monthValue = components.month {
      month = "\(monthValue)"
    } else {
      month = ""
    }

    let day: String
    if hasDefinedDateComponent(components.day), let dayValue = components.day {
      day = "\(dayValue)"
    } else {
      day = ""
    }

    return "\(encodeSignatureAtom(calendarID)),\(leap),\(era),\(year),\(month),\(day)"
  }

  private static func makeNamelessStateSignature(
    for contact: CNContact,
    primaryPoint: String,
    hydratedThumbnailDigest: String? = nil
  ) -> String {
    var tokens: [String] = ["nameless", encodeSignatureAtom(primaryPoint)]
    if contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization {
      tokens.append("type=org")
    }

    if contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for entry in contact.phoneNumbers {
        let sanitized = CountryCodeResolver.sanitizeRawPhoneString(entry.value.stringValue)
        if !sanitized.isEmpty {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          tokens.append(
            "phone=\(encodeSignatureAtom(label)),\(encodeSignatureAtom(sanitized))"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactEmailAddressesKey) {
      for entry in contact.emailAddresses {
        let cleaned = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
        if !cleaned.isEmpty {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          tokens.append(
            "email=\(encodeSignatureAtom(label)),\(encodeSignatureAtom(cleaned))"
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
          let encodedSubfields = subfields.map { encodeSignatureAtom($0) }.joined(separator: ",")
          tokens.append("postal=\(encodeSignatureAtom(label)),\(encodedSubfields)")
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
            "url=\(encodeSignatureAtom(label)),\(encodeSignatureAtom(cleanedURL))"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactSocialProfilesKey) {
      for entry in contact.socialProfiles {
        let profile = entry.value
        if isNonEmptySocialProfile(profile) {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let service = CountryCodeResolver.trimInvisibleAndWhitespace(profile.service)
          let username = CountryCodeResolver.trimInvisibleAndWhitespace(profile.username)
          let urlString = CountryCodeResolver.cleanEmailOrURLString(profile.urlString)
          let userIdentifier = CountryCodeResolver.trimInvisibleAndWhitespace(
            profile.userIdentifier
          )
          let encodedParts = [label, service, username, urlString, userIdentifier]
            .map { encodeSignatureAtom($0) }
            .joined(separator: ",")
          tokens.append("social=\(encodedParts)")
        }
      }
    }

    if contact.isKeyAvailable(CNContactInstantMessageAddressesKey) {
      for entry in contact.instantMessageAddresses {
        let im = entry.value
        if isNonEmptyInstantMessage(im) {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let service = CountryCodeResolver.trimInvisibleAndWhitespace(im.service)
          let username = CountryCodeResolver.trimInvisibleAndWhitespace(im.username)
          let encodedParts = [label, service, username]
            .map { encodeSignatureAtom($0) }
            .joined(separator: ",")
          tokens.append("im=\(encodedParts)")
        }
      }
    }

    if contact.isKeyAvailable(CNContactBirthdayKey),
      let birthday = contact.birthday,
      isNonEmptyBirthdayComponents(birthday)
    {
      tokens.append("bday=\(serializeBirthdayComponents(birthday))")
    }

    if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey),
      let altBirthday = contact.nonGregorianBirthday,
      isNonEmptyBirthdayComponents(altBirthday)
    {
      tokens.append("altBday=\(serializeBirthdayComponents(altBirthday))")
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
            "date=\(encodeSignatureAtom(label)),\(encodeSignatureAtom(calendarID)),\(leap),\(era),\(year),\(month),\(day)"
          )
        }
      }
    }

    if contact.isKeyAvailable(CNContactRelationsKey) {
      for entry in contact.contactRelations {
        if isNonEmptyContactRelation(entry.value) {
          let label = CountryCodeResolver.cleanEmailOrURLString(entry.label ?? "")
          let name = CountryCodeResolver.trimInvisibleAndWhitespace(entry.value.name)
          tokens.append(
            "rel=\(encodeSignatureAtom(label)),\(encodeSignatureAtom(name))"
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
      resolvedThumbnailDigest = DuplicateGroup.makeThumbnailDigest(for: thumbnailData)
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
      tokens.append("img=\(imageData.count):\(sha256Hex(for: imageData))")
    }

    return tokens.joined(separator: "|")
  }

  private static let unreachableLabeledFields:
    [(label: String, key: String, extractor: (CNContact) -> String)] = [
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
      ("title", CNContactJobTitleKey, { $0.jobTitle }),
    ]

  private static let personNameKeysAndExtractors: [(String, (CNContact) -> String)] = [
    (CNContactGivenNameKey, { $0.givenName }),
    (CNContactFamilyNameKey, { $0.familyName }),
    (CNContactNamePrefixKey, { $0.namePrefix }),
    (CNContactMiddleNameKey, { $0.middleName }),
    (CNContactNameSuffixKey, { $0.nameSuffix }),
    (CNContactNicknameKey, { $0.nickname }),
    (CNContactPreviousFamilyNameKey, { $0.previousFamilyName }),
    (CNContactPhoneticGivenNameKey, { $0.phoneticGivenName }),
    (CNContactPhoneticMiddleNameKey, { $0.phoneticMiddleName }),
    (CNContactPhoneticFamilyNameKey, { $0.phoneticFamilyName }),
  ]

  private static let organizationKeysAndExtractors: [(String, (CNContact) -> String)] = [
    (CNContactOrganizationNameKey, { $0.organizationName }),
    (CNContactDepartmentNameKey, { $0.departmentName }),
    (CNContactJobTitleKey, { $0.jobTitle }),
    (CNContactPhoneticOrganizationNameKey, { $0.phoneticOrganizationName }),
  ]

  private static func makeUnreachableStateSignature(
    for contact: CNContact,
    displayTitle: String
  ) -> String {
    var tokens: [String] = ["unreachable", encodeSignatureAtom(displayTitle)]
    if contact.isKeyAvailable(CNContactTypeKey) && contact.contactType == .organization {
      tokens.append("type=org")
    }

    for entry in unreachableLabeledFields where contact.isKeyAvailable(entry.key) {
      let cleaned = CountryCodeResolver.cleanEmailOrURLString(entry.extractor(contact))
      if !cleaned.isEmpty {
        tokens.append("\(entry.label)=\(encodeSignatureAtom(cleaned))")
      }
    }

    return tokens.joined(separator: "|")
  }

  private static func hasAnyPersonName(_ contact: CNContact) -> Bool {
    for (key, extractor) in personNameKeysAndExtractors {
      if contact.isKeyAvailable(key) {
        if !CountryCodeResolver.cleanEmailOrURLString(extractor(contact)).isEmpty {
          return true
        }
      }
    }

    return false
  }

  private static func hasAnyOrganizationInfo(_ contact: CNContact) -> Bool {
    for (key, extractor) in organizationKeysAndExtractors {
      if contact.isKeyAvailable(key) {
        if !CountryCodeResolver.cleanEmailOrURLString(extractor(contact)).isEmpty {
          return true
        }
      }
    }

    return false
  }

  static func isNonEmptySocialProfile(_ profile: CNSocialProfile) -> Bool {
    if !CountryCodeResolver.trimInvisibleAndWhitespace(profile.username).isEmpty {
      return true
    }

    if CountryCodeResolver.canonicalNonEmptyURLKey(profile.urlString) != nil {
      return true
    }

    if !CountryCodeResolver.trimInvisibleAndWhitespace(profile.userIdentifier).isEmpty {
      return true
    }

    return false
  }

  static func isNonEmptyInstantMessage(_ address: CNInstantMessageAddress) -> Bool {
    if CountryCodeResolver.trimInvisibleAndWhitespace(address.username).isEmpty {
      return false
    } else {
      return true
    }
  }

  static func isNonEmptyContactRelation(_ relation: CNContactRelation) -> Bool {
    if CountryCodeResolver.trimInvisibleAndWhitespace(relation.name).isEmpty {
      return false
    } else {
      return true
    }
  }

  static func hasDefinedDateComponent(_ value: Int?) -> Bool {
    guard let value else {
      return false
    }

    if value == NSDateComponentUndefined {
      return false
    } else {
      return true
    }
  }

  static func isNonEmptyBirthdayComponents(_ components: DateComponents?) -> Bool {
    guard let components else {
      return false
    }

    if hasDefinedDateComponent(components.year)
      || hasDefinedDateComponent(components.month)
      || hasDefinedDateComponent(components.day)
    {
      return true
    } else {
      return false
    }
  }

  private static func hasAnyNonEmptyPhone(_ contact: CNContact) -> Bool {
    guard contact.isKeyAvailable(CNContactPhoneNumbersKey) else {
      return false
    }

    for entry in contact.phoneNumbers {
      if !CountryCodeResolver.sanitizeRawPhoneString(entry.value.stringValue).isEmpty {
        return true
      }
    }

    return false
  }

  private static func hasAnyNonEmptyEmail(_ contact: CNContact) -> Bool {
    guard contact.isKeyAvailable(CNContactEmailAddressesKey) else {
      return false
    }

    for entry in contact.emailAddresses {
      if !CountryCodeResolver.cleanEmailOrURLString(String(entry.value)).isEmpty {
        return true
      }
    }

    return false
  }

  private static func extractNonEmptyPhones(_ contact: CNContact) -> [String] {
    guard contact.isKeyAvailable(CNContactPhoneNumbersKey) else {
      return []
    }

    return contact.phoneNumbers.compactMap { entry in
      let sanitized = CountryCodeResolver.sanitizeRawPhoneString(entry.value.stringValue)
      if sanitized.isEmpty {
        return nil
      }

      return sanitized
    }
  }

  private static func extractNonEmptyEmails(_ contact: CNContact) -> [String] {
    guard contact.isKeyAvailable(CNContactEmailAddressesKey) else {
      return []
    }

    return contact.emailAddresses.compactMap { entry in
      let trimmed = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
      if trimmed.isEmpty {
        return nil
      }

      return trimmed
    }
  }

  private static func hasAnyNonEmptyPostalAddress(_ contact: CNContact) -> Bool {
    guard contact.isKeyAvailable(CNContactPostalAddressesKey) else {
      return false
    }

    for entry in contact.postalAddresses {
      let addr = entry.value
      if !CountryCodeResolver.trimInvisibleAndWhitespace(addr.street).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.subLocality).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.city).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.subAdministrativeArea).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.state).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.postalCode).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.country).isEmpty
        || !CountryCodeResolver.trimInvisibleAndWhitespace(addr.isoCountryCode).isEmpty
      {
        return true
      }
    }

    return false
  }

  private static func hasAnyURLSocialOrIM(_ contact: CNContact) -> Bool {
    if contact.isKeyAvailable(CNContactUrlAddressesKey) {
      for entry in contact.urlAddresses {
        if CountryCodeResolver.canonicalNonEmptyURLKey(String(entry.value)) != nil {
          return true
        }
      }
    }

    if contact.isKeyAvailable(CNContactSocialProfilesKey) {
      for entry in contact.socialProfiles {
        if isNonEmptySocialProfile(entry.value) {
          return true
        }
      }
    }

    if contact.isKeyAvailable(CNContactInstantMessageAddressesKey) {
      for entry in contact.instantMessageAddresses {
        if isNonEmptyInstantMessage(entry.value) {
          return true
        }
      }
    }

    return false
  }

  private static func hasAnyBirthdayDateRelationOrPhoto(_ contact: CNContact) -> Bool {
    if contact.isKeyAvailable(CNContactBirthdayKey)
      && isNonEmptyBirthdayComponents(contact.birthday)
    {
      return true
    }

    if contact.isKeyAvailable(CNContactNonGregorianBirthdayKey)
      && isNonEmptyBirthdayComponents(contact.nonGregorianBirthday)
    {
      return true
    }

    if contact.isKeyAvailable(CNContactDatesKey) {
      for entry in contact.dates {
        let dateValue = entry.value
        if dateValue.year != NSDateComponentUndefined
          || dateValue.month != NSDateComponentUndefined
          || dateValue.day != NSDateComponentUndefined
        {
          return true
        }
      }
    }

    if contact.isKeyAvailable(CNContactRelationsKey) {
      for entry in contact.contactRelations {
        if isNonEmptyContactRelation(entry.value) {
          return true
        }
      }
    }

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
