import FirebaseAnalytics
import PhoneNumberKit

enum AnalyticsEvent: Equatable, Sendable {
  case formatContacts(PhoneNumberFormat)
  case formatTypeSaved(PhoneNumberFormat)
  case formatTypeSelected(PhoneNumberFormat)
  case addCountryCodes(count: Int)
  case defaultCountrySelected(regionCode: String)
  case countryCodeOverridden
  case mergeDuplicates(groupCount: Int)
  case viewDuplicatePreview
  case viewInvalidContactDetail
  case refreshContacts
  case viewAbout
  case requestAuthorization
  case openSettings
  case tapOtherApp(name: String)
  case viewPrivacyPolicy

  var name: String {
    switch self {
    case .formatContacts:
      "format_contacts"
    case .formatTypeSaved:
      AnalyticsEventSelectItem
    case .formatTypeSelected:
      "format_type_selected"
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
    case .viewPrivacyPolicy:
      "view_privacy_policy"
    }
  }

  var parameters: [String: Any]? {
    switch self {
    case .formatContacts(let format):
      ["format": format.rawValue]
    case .formatTypeSaved(let format):
      [
        AnalyticsParameterItemID: "format-type",
        AnalyticsParameterItemName: "Format Type",
        AnalyticsParameterContentType: format.analyticsName,
      ]
    case .formatTypeSelected(let format):
      ["type": format.displayName]
    case .addCountryCodes(let count):
      ["count": count]
    case .defaultCountrySelected(let regionCode):
      ["region": regionCode]
    case .mergeDuplicates(let groupCount):
      ["groups": groupCount]
    case .tapOtherApp(let name):
      ["app_name": name]
    case .countryCodeOverridden,
      .viewDuplicatePreview,
      .viewInvalidContactDetail,
      .refreshContacts,
      .viewAbout,
      .requestAuthorization,
      .openSettings,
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
