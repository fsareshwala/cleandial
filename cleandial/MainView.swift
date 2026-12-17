import Contacts
import SwiftUI

struct DeniedView: View {
  @Environment(\.openURL) private var openURL

  private let deniedMessage = """
    This device has been denied access to your contacts. Please update your settings to allow \
    access.
    """

  var body: some View {
    ActionView(
      message: deniedMessage,
      button: "Open Settings",
      action: { openSettings() }
    )
  }

  private func openSettings() {
    FirebaseAnalyticsLogger.shared.log(.openSettings)
    if let url = URL(string: UIApplication.openSettingsURLString) {
      openURL(url)
    }
  }
}

struct RestrictedView: View {
  private let restrictedMessage = """
    This application is not authorized to access contact data.

    You cannot change this application’s status, possibly due to active restrictions such as \
    parental controls being in place.
    """

  var body: some View {
    ScrollView {
      MessageView(message: restrictedMessage)
        .padding(.vertical, 32)
    }
  }
}

struct MainView: View {
  @State private var authorizationStatus = ContactStoreService.shared.authorizationStatus()
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    Group {
      switch authorizationStatus {
      case .authorized, .limited:
        ContactListView()
      case .notDetermined:
        LandingView(authorizationStatus: $authorizationStatus)
      case .restricted:
        RestrictedView()
      case .denied:
        DeniedView()
      @unknown default:
        DeniedView()
      }
    }
    .onChange(of: scenePhase) {
      if scenePhase == .active {
        let currentStatus = ContactStoreService.shared.authorizationStatus()
        if currentStatus != authorizationStatus {
          authorizationStatus = currentStatus
        }
      }
    }
  }
}

#Preview {
  MainView()
}
