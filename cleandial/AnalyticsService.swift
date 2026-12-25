import FirebaseAnalytics
import PhoneNumberKit

enum AnalyticsEvent: Equatable, Sendable {
  case formatContacts
  case formatTypeSaved
  case addCountryCodes(count: Int)
  case defaultCountrySelected(regionCode: String)
  case countryCodeOverridden
  case mergeDuplicates(groupCount: Int)
  case viewDuplicatePreview
  case viewInvalidContactDetail
  case repairInvalidContact(kind: String)
  case polishCards(count: Int)
  case removeIncompleteCards(count: Int)
  case ignoreSuggestion(category: String)
  case undoCleanup
  case exportVCardBackup
  case filterContainer(isFiltered: Bool)
  case refreshContacts
  case viewAbout
  case requestAuthorization
  case openSettings
  case tapOtherApp(name: String)
  case tapRateApp(source: String)
  case dismissRatingBanner
  case viewPrivacyPolicy

  var name: String {
    switch self {
    case .formatContacts:
      "format_contacts"
    case .formatTypeSaved:
      AnalyticsEventSelectItem
    case .addCountryCodes:
      "add_country_codes"
    case .defaultCountrySelected:
      "default_country_selected"
    case .countryCodeOverridden:
      "country_code_overridden"
    case .mergeDuplicates:
      "merge_duplicates"
    case .viewDuplicatePreview:
      "view_duplicate_preview"
    case .viewInvalidContactDetail:
      "view_invalid_contact_detail"
    case .repairInvalidContact:
      "repair_invalid_contact"
    case .polishCards:
      "polish_cards"
    case .removeIncompleteCards:
      "remove_incomplete_cards"
    case .ignoreSuggestion:
      "ignore_suggestion"
    case .undoCleanup:
      "undo_cleanup"
    case .exportVCardBackup:
      "export_vcard_backup"
    case .filterContainer:
      "filter_container"
    case .refreshContacts:
      "refresh_contacts"
    case .viewAbout:
      "view_about"
    case .requestAuthorization:
      "request_authorization"
    case .openSettings:
      "open_settings"
    case .tapOtherApp:
      "tap_other_app"
    case .tapRateApp:
      "tap_rate_app"
    case .dismissRatingBanner:
      "dismiss_rating_banner"
    case .viewPrivacyPolicy:
      "view_privacy_policy"
    }
  }

  var parameters: [String: Any]? {
    switch self {
    case .formatContacts:
      ["format": PhoneNumberFormat.international.rawValue]
    case .formatTypeSaved:
      [
        AnalyticsParameterItemID: "format-type",
        AnalyticsParameterItemName: "Format Type",
        AnalyticsParameterContentType: "International",
      ]
    case .addCountryCodes(let count):
      ["count": count]
    case .defaultCountrySelected(let regionCode):
      ["region": regionCode]
    case .mergeDuplicates(let groupCount):
      ["groups": groupCount]
    case .repairInvalidContact(let kind):
      ["repair_kind": kind]
    case .polishCards(let count):
      ["count": count]
    case .removeIncompleteCards(let count):
      ["count": count]
    case .ignoreSuggestion(let category):
      ["category": category]
    case .filterContainer(let isFiltered):
      ["filtered": isFiltered]
    case .tapOtherApp(let name):
      ["app_name": name]
    case .tapRateApp(let source):
      ["source": source]
    case .countryCodeOverridden,
      .viewDuplicatePreview,
      .viewInvalidContactDetail,
      .undoCleanup,
      .exportVCardBackup,
      .refreshContacts,
      .viewAbout,
      .requestAuthorization,
      .openSettings,
      .dismissRatingBanner,
      .viewPrivacyPolicy:
      nil
    }
  }
}

protocol AnalyticsLogging: Sendable {
  func log(_ event: AnalyticsEvent)
}

struct FirebaseAnalyticsLogger: AnalyticsLogging {
  static let shared = FirebaseAnalyticsLogger()

  func log(_ event: AnalyticsEvent) {
    Analytics.logEvent(event.name, parameters: event.parameters)
  }
}
