import SwiftUI

/// Cleanup categories displayed as inline-switching smart tiles in the Health Hub.
/// Future tools (such as duplicate merging) append directly to this enum and expand the 2-column
/// tile grid automatically.
enum CleanupCategory: String, CaseIterable, Identifiable, Sendable {
  case formatNumbers
  case countryCodes
  case invalidContacts

  var id: String {
    rawValue
  }

  var title: String {
    switch self {
    case .formatNumbers:
      "Format Numbers"
    case .countryCodes:
      "Country Codes"
    case .invalidContacts:
      "Invalid"
    }
  }

  var sectionTitle: String {
    switch self {
    case .formatNumbers:
      "Format Numbers"
    case .countryCodes:
      "Country Codes"
    case .invalidContacts:
      "Invalid Contacts"
    }
  }

  var systemImage: String {
    switch self {
    case .formatNumbers:
      "number"
    case .countryCodes:
      "globe"
    case .invalidContacts:
      "exclamationmark.triangle.fill"
    }
  }

  var tintColor: Color {
    switch self {
    case .formatNumbers:
      .accentColor
    case .countryCodes:
      .teal
    case .invalidContacts:
      .orange
    }
  }
}
