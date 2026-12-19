import Foundation

/// Aggregated address book cleanliness metrics displayed in the Health Hub summary banner.
struct AddressBookHealth: Equatable, Sendable {
  let totalContacts: Int
  let totalContactCards: Int
  let pendingFormatCount: Int
  let missingCountryCodeCount: Int
  let duplicateGroupCount: Int
  let invalidCount: Int
  let cardPolishCount: Int
  let incompleteCardCount: Int

  init(
    totalContacts: Int,
    totalContactCards: Int = 0,
    pendingFormatCount: Int,
    missingCountryCodeCount: Int = 0,
    duplicateGroupCount: Int = 0,
    invalidCount: Int,
    cardPolishCount: Int = 0,
    incompleteCardCount: Int = 0
  ) {
    self.totalContacts = totalContacts
    self.totalContactCards = totalContactCards
    self.pendingFormatCount = pendingFormatCount
    self.missingCountryCodeCount = missingCountryCodeCount
    self.duplicateGroupCount = duplicateGroupCount
    self.invalidCount = invalidCount
    self.cardPolishCount = cardPolishCount
    self.incompleteCardCount = incompleteCardCount
  }

  var issueCount: Int {
    pendingFormatCount
      + missingCountryCodeCount
      + duplicateGroupCount
      + invalidCount
      + cardPolishCount
      + incompleteCardCount
  }

  private var evaluatedDenominator: Int {
    max(totalContacts, totalContactCards, issueCount)
  }

  var cleanCount: Int {
    max(0, evaluatedDenominator - issueCount)
  }

  var isAllClean: Bool {
    if issueCount == 0 {
      return true
    } else {
      return false
    }
  }

  var percentage: Int {
    let denominator = evaluatedDenominator
    guard denominator > 0 else {
      return 100
    }

    guard issueCount > 0 else {
      return 100
    }

    let raw = Int((Double(cleanCount) / Double(denominator) * 100.0).rounded())
    return min(99, max(0, raw))
  }

  var progress: Double {
    Double(percentage) / 100.0
  }

  var summaryText: String {
    if totalContacts == 0 {
      guard totalContactCards > 0 else {
        return "No phone numbers found"
      }

      let cardWord: String
      if totalContactCards == 1 {
        cardWord = "contact"
      } else {
        cardWord = "contacts"
      }

      if issueCount == 0 {
        return "\(totalContactCards) \(cardWord) • All clean"
      }

      return "\(totalContactCards) \(cardWord) • \(reviewItemsSuffix)"
    }

    let numberWord: String
    if totalContacts == 1 {
      numberWord = "number"
    } else {
      numberWord = "numbers"
    }

    if issueCount == 0 {
      return "\(totalContacts) \(numberWord) • All clean"
    }

    let cardIssueCount = duplicateGroupCount + cardPolishCount + incompleteCardCount
    if (issueCount > totalContacts || totalContactCards > totalContacts) && cardIssueCount > 0 {
      let cardCount: Int
      if totalContactCards > 0 {
        cardCount = totalContactCards
      } else {
        cardCount = max(duplicateGroupCount * 2, cardIssueCount)
      }

      let cardWord: String
      if cardCount == 1 {
        cardWord = "contact"
      } else {
        cardWord = "contacts"
      }

      return "\(totalContacts) \(numberWord), \(cardCount) \(cardWord) • \(reviewItemsSuffix)"
    }

    return "\(totalContacts) \(numberWord) • \(reviewItemsSuffix)"
  }

  private var reviewItemsSuffix: String {
    let itemWord: String
    if issueCount == 1 {
      itemWord = "item"
    } else {
      itemWord = "items"
    }

    return "\(issueCount) \(itemWord) to review"
  }
}
