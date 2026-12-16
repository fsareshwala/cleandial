import Foundation

/// Aggregated address book cleanliness metrics displayed in the Health Hub summary banner.
struct AddressBookHealth: Equatable, Sendable {
  let totalContacts: Int
  let pendingFormatCount: Int
  let missingCountryCodeCount: Int
  let duplicateGroupCount: Int
  let invalidCount: Int

  init(
    totalContacts: Int,
    pendingFormatCount: Int,
    missingCountryCodeCount: Int = 0,
    duplicateGroupCount: Int = 0,
    invalidCount: Int
  ) {
    self.totalContacts = totalContacts
    self.pendingFormatCount = pendingFormatCount
    self.missingCountryCodeCount = missingCountryCodeCount
    self.duplicateGroupCount = duplicateGroupCount
    self.invalidCount = invalidCount
  }

  var issueCount: Int {
    pendingFormatCount + missingCountryCodeCount + duplicateGroupCount + invalidCount
  }

  var cleanCount: Int {
    max(0, totalContacts - issueCount)
  }

  var isAllClean: Bool {
    if issueCount == 0 {
      return true
    } else {
      return false
    }
  }

  var percentage: Int {
    guard totalContacts > 0 else {
      return 100
    }

    guard issueCount > 0 else {
      return 100
    }

    let raw = Int((Double(cleanCount) / Double(totalContacts) * 100.0).rounded())
    return min(99, max(0, raw))
  }

  var progress: Double {
    Double(percentage) / 100.0
  }

  var summaryText: String {
    guard totalContacts > 0 else {
      return "No phone numbers found"
    }

    let contactWord: String
    if totalContacts == 1 {
      contactWord = "number"
    } else {
      contactWord = "numbers"
    }

    if issueCount == 0 {
      return "\(totalContacts) \(contactWord) • All clean"
    }

    let itemWord: String
    if issueCount == 1 {
      itemWord = "item"
    } else {
      itemWord = "items"
    }

    return "\(totalContacts) \(contactWord) • \(issueCount) \(itemWord) to review"
  }
}
