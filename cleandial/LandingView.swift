import Contacts
import SwiftUI

struct FeatureView: View {
  let imageName: String
  let title: String
  let subtitle: String

  var body: some View {
    HStack {
      Image(systemName: imageName)
        .resizable()
        .foregroundStyle(.tint)
        .scaledToFit()
        .frame(width: 35, height: 35)
        .padding(.trailing)
        .accessibilityHidden(true)

      VStack(alignment: .leading) {
        Text(title)
          .font(.headline)
          .foregroundStyle(.primary)

        Text(subtitle)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
    }
  }
}

struct LandingView: View {
  @Binding var authorizationStatus: CNAuthorizationStatus
  @State private var isRequestingAccess = false

  var body: some View {
    ScrollView {
      VStack(spacing: 24) {
        LogoHeaderView()
          .padding(.top, 24)

        VStack(alignment: .leading, spacing: 25) {
          FeatureView(
            imageName: "person.text.rectangle",
            title: "Format contact phone numbers",
            subtitle: "Standardize every number into a clean, readable international format"
          )

          FeatureView(
            imageName: "globe",
            title: "Fix country codes & duplicates",
            subtitle: "Infer missing region codes and merge duplicate cards without losing data"
          )

          FeatureView(
            imageName: "hand.raised.app",
            title: "Privacy focused",
            subtitle: "Your contacts never leave your device"
          )
        }
        .padding(.horizontal)

        Text("Please tap the button below to grant Clean Dial access to your contacts")
          .font(.callout)
          .padding(.horizontal)
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity, alignment: .center)
      }
      .padding(.bottom, 16)
    }
    .safeAreaInset(edge: .bottom) {
      Button(action: { requestAuthorization() }) {
        Text("Continue")
          .font(.headline)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .disabled(isRequestingAccess)
      .padding()
      .background(.ultraThinMaterial)
    }
  }

  private func requestAuthorization() {
    guard !isRequestingAccess else {
      return
    }

    isRequestingAccess = true
    FirebaseAnalyticsLogger.shared.log(.requestAuthorization)
    Task {
      _ = try? await ContactStoreService.shared.requestAccess()
      authorizationStatus = ContactStoreService.shared.authorizationStatus()
      isRequestingAccess = false
    }
  }
}

#Preview {
  LandingView(authorizationStatus: .constant(.notDetermined))
}
