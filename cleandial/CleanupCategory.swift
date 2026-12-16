import SwiftUI

/// Cleanup categories displayed as inline-switching smart tiles in the 2×2 Contacts Health Hub.
enum CleanupCategory: String, CaseIterable, Identifiable, Sendable {
  case formatNumbers
  case countryCodes
  case duplicates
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
    case .duplicates:
      "Duplicates"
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
    case .duplicates:
      "Duplicate Contacts"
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
    case .duplicates:
      "person.2.fill"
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
    case .duplicates:
      .purple
    case .invalidContacts:
      .orange
    }
  }
}
