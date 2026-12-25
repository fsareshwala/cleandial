import Foundation

enum Util {
  static func appVersion(from bundle: Bundle = .main) -> String {
    bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown Version"
  }
}

enum AppLinks {
  static let githubURLString = "https://github.com/fsareshwala/cleandial"
  static let githubIssuesURLString = "\(githubURLString)/issues"
  static let appStoreURLString = "https://apps.apple.com/us/app/clean-dial/id6745625133"
  static let appStoreWriteReviewURLString =
    "https://apps.apple.com/app/id6745625133?action=write-review"
  static let googlePrivacyPolicyURLString = "https://policies.google.com/privacy"
  static let firebasePrivacyURLString = "https://firebase.google.com/support/privacy"

  static var github: URL? {
    URL(string: githubURLString)
  }

  static var githubIssues: URL? {
    URL(string: githubIssuesURLString)
  }

  static var appStore: URL? {
    URL(string: appStoreURLString)
  }

  static var appStoreWriteReview: URL? {
    URL(string: appStoreWriteReviewURLString)
  }
}

/// Persists non-PII boolean flags in `UserDefaults` tracking whether the user has completed at
/// least one cleanup action and whether the inline App Store rating card has been dismissed.
struct RatingPromptPreferences: @unchecked Sendable {
  static let minimumHealthPercentage = 95

  private enum Keys {
    static let hasCompletedCleanup = "cleandial.rating.hasCompletedCleanup"
    static let hasDismissedBanner = "cleandial.rating.hasDismissedBanner"
  }

  private let userDefaults: UserDefaults

  init(userDefaults: UserDefaults = .standard) {
    self.userDefaults = userDefaults
  }

  func hasCompletedCleanup() -> Bool {
    return userDefaults.bool(forKey: Keys.hasCompletedCleanup)
  }

  func markCleanupCompleted() {
    userDefaults.set(true, forKey: Keys.hasCompletedCleanup)
  }

  func isBannerDismissed() -> Bool {
    return userDefaults.bool(forKey: Keys.hasDismissedBanner)
  }

  func markBannerDismissed() {
    userDefaults.set(true, forKey: Keys.hasDismissedBanner)
  }
}
