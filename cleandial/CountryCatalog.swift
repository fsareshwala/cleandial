import Foundation
import PhoneNumberKit

/// Metadata for an ISO 3166-1 alpha-2 country/territory supported by `PhoneNumberKit`.
struct CountryOption: Identifiable, Equatable, Hashable, Sendable {
  let regionCode: String
  let callingCode: UInt64
  let localizedName: String
  let flagEmoji: String

  var id: String {
    regionCode
  }

  var compactPillLabel: String {
    "\(flagEmoji) +\(callingCode)"
  }

  var codePillLabel: String {
    "\(flagEmoji) \(regionCode) +\(callingCode)"
  }

  var fullDisplayName: String {
    "\(flagEmoji) \(localizedName) (+\(callingCode))"
  }

  func matchesSearchQuery(_ rawQuery: String) -> Bool {
    let query = CountryCodeResolver.trimInvisibleAndWhitespace(rawQuery).lowercased()
    if query.isEmpty {
      return true
    }

    if localizedName.lowercased().contains(query) {
      return true
    }

    if regionCode.lowercased().contains(query) {
      return true
    }

    let compactCallingQuery = query.components(separatedBy: .whitespacesAndNewlines).joined()
    if compactCallingQuery.hasPrefix("+") {
      return "+\(callingCode)".hasPrefix(compactCallingQuery)
    }

    if String(callingCode).hasPrefix(compactCallingQuery) {
      return true
    }

    return false
  }
}

/// Thread-safe static lookup catalog for all ISO countries and calling codes in `PhoneNumberKit`.
enum CountryCatalog {
  static let allOptions: [CountryOption] = buildAllOptions()

  static let allRegionCodes: [String] = allOptions.map(\.regionCode)

  static let optionsByRegion: [String: CountryOption] = {
    var map: [String: CountryOption] = [:]
    for option in allOptions {
      map[option.regionCode] = option
    }

    return map
  }()

  private static let regionByNormalizedName: [String: String] = buildCountryNameLookup(
    forRegionCodes: allRegionCodes,
    includeNonDialingPostalAliases: false
  )

  /// Official 2-letter ISO 3166-1 / CLDR leaf country and territory codes, including postal
  /// territories without standalone E.164 dialing metadata (such as `PN`, `AQ`, `GS`, `TF`, `UM`,
  /// `IC`, `EA`, `CQ`, `BV`, `HM`, `CP`, and `DG`) while excluding bogus placeholders (`ZZ`, `XX`)
  /// and supranational macro-groupings (`EU`, `EZ`, `QO`, `UN`).
  static let postalISORegionCodes: Set<String> = buildPostalISORegionCodes()

  private static let postalRegionByNormalizedName: [String: String] = buildCountryNameLookup(
    forRegionCodes: Array(postalISORegionCodes),
    includeNonDialingPostalAliases: true
  )

  static func option(for regionCode: String) -> CountryOption? {
    if let option = optionsByRegion[regionCode] {
      return option
    }

    return optionsByRegion[regionCode.uppercased()]
  }

  static func callingCode(for regionCode: String) -> UInt64? {
    if let option = optionsByRegion[regionCode] {
      return option.callingCode
    }

    return optionsByRegion[regionCode.uppercased()]?.callingCode
  }

  static func localizedName(for regionCode: String) -> String {
    if let option = optionsByRegion[regionCode] {
      return option.localizedName
    }

    let normalized = regionCode.uppercased()
    if let option = optionsByRegion[normalized] {
      return option.localizedName
    }

    return normalized
  }

  static func normalizedDefaultRegionCode(
    from rawRegion: String = PhoneNumberUtility.defaultRegionCode()
  ) -> String {
    let candidate = CountryCodeResolver.trimInvisibleAndWhitespace(rawRegion).uppercased()
    if optionsByRegion[candidate] != nil {
      return candidate
    }

    if let localeRegion = Locale.current.region?.identifier.uppercased(),
      optionsByRegion[localeRegion] != nil
    {
      return localeRegion
    }

    return "US"
  }

  static func flagEmoji(for regionCode: String) -> String {
    let upper = regionCode.uppercased()
    guard upper.count == 2 else {
      return "🌐"
    }

    let base: UInt32 = 127397
    var scalars: [UnicodeScalar] = []
    for scalar in upper.unicodeScalars {
      guard scalar.value >= 65 && scalar.value <= 90 else {
        return "🌐"
      }

      guard let indicator = UnicodeScalar(base + scalar.value) else {
        return "🌐"
      }

      scalars.append(indicator)
    }

    var result = ""
    for scalar in scalars {
      result.unicodeScalars.append(scalar)
    }

    return result
  }

  /// Resolves a free-form postal country name or alias (e.g., `"India"`, `"USA"`, `"UK"`,
  /// `"U.K."`, `"South Korea"`) to an ISO 3166-1 alpha-2 code in `CountryCatalog`.
  static func resolveRegionCode(fromCountryName rawName: String) -> String? {
    let cleaned = CountryCodeResolver.trimInvisibleAndWhitespace(rawName)
    guard !cleaned.isEmpty else {
      return nil
    }

    let upper = cleaned.uppercased()
    if upper.count == 2 && optionsByRegion[upper] != nil {
      return upper
    }

    let key = normalizeCountryNameKey(cleaned)
    if key.count == 2 && optionsByRegion[key.uppercased()] != nil {
      return key.uppercased()
    }

    return regionByNormalizedName[key]
  }

  /// Resolves a free-form postal country name, alias, or 2-letter ISO 3166-1 / CLDR region code
  /// (including `"UK"` → `"GB"` and official postal territories outside `PhoneNumberKit`'s E.164
  /// catalog such as `"PN"`, `"AQ"`, `"GS"`, `"TF"`, `"UM"`, `"IC"`, `"EA"`, `"CQ"`, `"BV"`, and
  /// `"HM"`, while rejecting unrecognized placeholders like `"ZZ"` or `"XX"`).
  static func resolvePostalRegionCode(fromCountryOrISOCode rawValue: String) -> String? {
    let cleaned = CountryCodeResolver.trimInvisibleAndWhitespace(rawValue)
    guard !cleaned.isEmpty else {
      return nil
    }

    let upper = cleaned.uppercased()
    if upper.count == 2 && postalISORegionCodes.contains(upper) {
      return upper
    }

    let key = normalizeCountryNameKey(cleaned)
    if key.count == 2 && postalISORegionCodes.contains(key.uppercased()) {
      return key.uppercased()
    }

    return postalRegionByNormalizedName[key]
  }

  // MARK: - Private Builders

  private static func buildAllOptions() -> [CountryOption] {
    let utility = Contact.sharedPhoneNumberUtility
    let englishLocale = Locale(identifier: "en_US_POSIX")
    let currentLocale = Locale.current
    var items: [CountryOption] = []

    for rawCode in utility.allCountries() {
      let code = rawCode.uppercased()
      guard isTwoLetterASCII(code) else {
        continue
      }

      guard let callingCode = utility.countryCode(for: code), callingCode > 0 else {
        continue
      }

      let name =
        currentLocale.localizedString(forRegionCode: code)
        ?? englishLocale.localizedString(forRegionCode: code)
        ?? code
      let option = CountryOption(
        regionCode: code,
        callingCode: callingCode,
        localizedName: name,
        flagEmoji: flagEmoji(for: code)
      )
      items.append(option)
    }

    items.sort { lhs, rhs in
      lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
    }
    return items
  }

  private static func buildPostalISORegionCodes() -> Set<String> {
    var codes = Set(optionsByRegion.keys)
    for region in Locale.Region.isoRegions {
      let code = region.identifier.uppercased()
      if isTwoLetterASCII(code) && region.subRegions.isEmpty {
        codes.insert(code)
      }
    }

    return codes
  }

  private static func buildCountryNameLookup(
    forRegionCodes regionCodes: [String],
    includeNonDialingPostalAliases: Bool
  ) -> [String: String] {
    var lookup: [String: String] = [
      "antiguaandbarbuda": "AG",
      "bosniaandherzegovina": "BA",
      "brasil": "BR",
      "burma": "MM",
      "cotedivoire": "CI",
      "czechrepublic": "CZ",
      "democraticrepublicofthecongo": "CD",
      "deutschland": "DE",
      "drc": "CD",
      "england": "GB",
      "eswatini": "SZ",
      "greatbritain": "GB",
      "holland": "NL",
      "ivorycoast": "CI",
      "macau": "MO",
      "macedonia": "MK",
      "myanmar": "MM",
      "northmacedonia": "MK",
      "peoplesrepublicofchina": "CN",
      "prc": "CN",
      "republicofkorea": "KR",
      "rok": "KR",
      "romania": "RO",
      "saintkittsandnevis": "KN",
      "saintvincentandthegrenadines": "VC",
      "saotomeandprincipe": "ST",
      "scotland": "GB",
      "southkorea": "KR",
      "swaziland": "SZ",
      "trinidadandtobago": "TT",
      "turkey": "TR",
      "turkiye": "TR",
      "uae": "AE",
      "uk": "GB",
      "unitedstatesofamerica": "US",
      "usa": "US",
      "vatican": "VA",
      "wales": "GB",
    ]

    if includeNonDialingPostalAliases {
      lookup["frenchsouthernandantarcticlands"] = "TF"
      lookup["heardislandandmcdonaldislands"] = "HM"
      lookup["pitcairn"] = "PN"
      lookup["southgeorgiaandthesouthsandwichislands"] = "GS"
      lookup["unitedstatesminoroutlyingislands"] = "UM"
    }

    let locales = [Locale.current, Locale(identifier: "en_US_POSIX")]
    for regionCode in regionCodes.sorted() {
      for locale in locales {
        if let name = locale.localizedString(forRegionCode: regionCode) {
          lookup[normalizeCountryNameKey(name)] = regionCode
          let ampersandExpanded = name.replacingOccurrences(of: "&", with: "and")
          lookup[normalizeCountryNameKey(ampersandExpanded)] = regionCode
        }
      }
    }

    return lookup
  }

  private static func normalizeCountryNameKey(_ name: String) -> String {
    let folded = name.folding(
      options: [.diacriticInsensitive, .caseInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    )
    var scalars: [UnicodeScalar] = []
    for scalar in folded.unicodeScalars {
      if CharacterSet.alphanumerics.contains(scalar) {
        scalars.append(scalar)
      }
    }

    var output = ""
    for scalar in scalars {
      output.unicodeScalars.append(scalar)
    }

    return output
  }

  private static func isTwoLetterASCII(_ code: String) -> Bool {
    guard code.count == 2 else {
      return false
    }

    for scalar in code.unicodeScalars {
      if scalar.value < 65 || scalar.value > 90 {
        return false
      }
    }

    return true
  }
}

// MARK: - Persisted User Preferences

struct CountryCodePreferences {
  private enum Keys {
    static let defaultRegionCode = "cleandial.countryCode.defaultRegionCode"
    static let pinnedRegionCodes = "cleandial.countryCode.pinnedRegionCodes"
  }

  let userDefaults: UserDefaults

  init(userDefaults: UserDefaults = .standard) {
    self.userDefaults = userDefaults
  }

  func loadDefaultRegionCode(
    fallbackRegion: String = PhoneNumberUtility.defaultRegionCode()
  ) -> String {
    if let stored = userDefaults.string(forKey: Keys.defaultRegionCode) {
      let normalized = stored.uppercased()
      if CountryCatalog.option(for: normalized) != nil {
        return normalized
      }
    }

    return CountryCatalog.normalizedDefaultRegionCode(from: fallbackRegion)
  }

  func saveDefaultRegionCode(_ regionCode: String) {
    let normalized = CountryCatalog.normalizedDefaultRegionCode(from: regionCode)
    userDefaults.set(normalized, forKey: Keys.defaultRegionCode)
  }

  func loadPinnedRegionCodes() -> [String] {
    guard let stored = userDefaults.stringArray(forKey: Keys.pinnedRegionCodes) else {
      return []
    }

    var seen: Set<String> = []
    var valid: [String] = []
    for code in stored {
      let upper = code.uppercased()
      if CountryCatalog.option(for: upper) != nil && !seen.contains(upper) {
        seen.insert(upper)
        valid.append(upper)
      }
    }

    return valid
  }

  func savePinnedRegionCodes(_ regionCodes: [String]) {
    var seen: Set<String> = []
    var valid: [String] = []
    for code in regionCodes {
      let upper = code.uppercased()
      if CountryCatalog.option(for: upper) != nil && !seen.contains(upper) {
        seen.insert(upper)
        valid.append(upper)
      }
    }

    userDefaults.set(valid, forKey: Keys.pinnedRegionCodes)
  }
}
