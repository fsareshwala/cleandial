import SwiftUI

/// Cleanup categories displayed as inline-switching smart tiles in the 3×2 Contacts Health Hub.
enum CleanupCategory: String, CaseIterable, Identifiable, Sendable {
  case formatNumbers
  case countryCodes
  case duplicates
  case invalidContacts
  case cardPolish
  case incompleteCards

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
    case .cardPolish:
      "Card Polish"
    case .incompleteCards:
      "Incomplete"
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
    case .cardPolish:
      "Card Polish"
    case .incompleteCards:
      "Incomplete Contacts"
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
    case .cardPolish:
      "sparkles"
    case .incompleteCards:
      "person.crop.circle.badge.exclamationmark"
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
    case .cardPolish:
      .indigo
    case .incompleteCards:
      .pink
    }
  }
}
