import AppRating
import Foundation
import OtherApps

enum Util {
  static func appVersion(from bundle: Bundle = .main) -> String {
    bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown Version"
  }
}

enum AppLinks {
  static let githubURLString = "https://github.com/fsareshwala/cleandial"
  static let githubIssuesURLString = "\(githubURLString)/issues"
  static let googlePrivacyPolicyURLString = "https://policies.google.com/privacy"
  static let firebasePrivacyURLString = "https://firebase.google.com/support/privacy"

  private static var currentApp: DeveloperAppInfo {
    DeveloperAppsCatalog.app() ?? .cleanDial
  }

  static var github: URL? {
    URL(string: githubURLString)
  }

  static var githubIssues: URL? {
    URL(string: githubIssuesURLString)
  }

  static var appStore: URL? {
    currentApp.appStoreURL
  }

  static var appStoreWriteReview: URL? {
    currentApp.writeReviewURL
  }
}

extension RatingPromptStore {
  static let cleanDialMinimumHealthPercentage = 95
  static let cleanDialCompletedCleanupKey = "cleandial.rating.hasCompletedCleanup"
  static let cleanDialDismissedBannerKey = "cleandial.rating.hasDismissedBanner"

  static func cleanDial(userDefaults: UserDefaults = .standard) -> RatingPromptStore {
    RatingPromptStore(
      userDefaults: userDefaults,
      minimumEventCount: 1,
      eventCountKey: cleanDialCompletedCleanupKey,
      dismissedKey: cleanDialDismissedBannerKey
    )
  }
}
