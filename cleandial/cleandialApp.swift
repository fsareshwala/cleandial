import FirebaseAnalytics
import FirebaseCore
import FirebaseCrashlytics
import SwiftUI

class AppDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    FirebaseApp.configure()

    #if DEBUG
      Analytics.setAnalyticsCollectionEnabled(false)
      Crashlytics.crashlytics().setCrashlyticsCollectionEnabled(false)
    #endif

    return true
  }
}

@main
struct cleandialApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

  var body: some Scene {
    WindowGroup {
      MainView()
    }
  }
}
