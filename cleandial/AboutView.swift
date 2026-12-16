import OtherApps
import SwiftUI

struct AboutView: View {
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ZStack {
        Color(UIColor.systemGroupedBackground).ignoresSafeArea()
        VStack(spacing: 10) {
          Image("AppIconInApp")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 100, height: 100)
            .clipShape(.rect(cornerRadius: 20))
            .shadow(radius: 10)

          Text("Clean Dial")
            .font(.largeTitle)
            .fontWeight(.bold)

          Text("Version \(Util.appVersion())")
            .font(.subheadline)
            .foregroundStyle(.secondary)

          Form {
            Section {
              NavigationLink(destination: PrivacyPolicyView()) {
                AboutActionLabel(
                  title: "Privacy Policy",
                  systemImage: "questionmark.text.page"
                )
              }

              if let appStoreURL = AppLinks.appStore {
                ShareLink(
                  item: appStoreURL,
                  message: Text(
                    "Check out Clean Dial, the easiest way to format your contacts!"
                  )
                ) {
                  AboutActionLabel(
                    title: "Share Clean Dial",
                    systemImage: "square.and.arrow.up"
                  )
                }
              }

              if let githubIssuesURL = AppLinks.githubIssues {
                Link(destination: githubIssuesURL) {
                  AboutActionLabel(
                    title: "Report a Bug",
                    systemImage: "exclamationmark.circle"
                  )
                }
              }

              if let githubURL = AppLinks.github {
                Link(destination: githubURL) {
                  Label {
                    VStack(alignment: .leading, spacing: 2) {
                      Text("Source Code")
                        .font(.body)
                        .foregroundStyle(Color.primary)
                      Text(
                        "This app is fully open source. You can read the code on GitHub."
                      )
                      .font(.subheadline)
                      .foregroundStyle(Color.secondary)
                      .fixedSize(horizontal: false, vertical: true)
                    }
                  } icon: {
                    Image(systemName: "curlybraces.square")
                      .foregroundStyle(Color.accentColor)
                  }
                }
              }
            }

            Section(header: Text("Other Apps from the Developer")) {
              OtherAppsView { app in
                FirebaseAnalyticsLogger.shared.log(.tapOtherApp(name: app.appName))
              }
            }
          }
        }
        .padding(.top, 40)
        .navigationTitle("About This App")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button(action: { dismiss() }) {
              Image(systemName: "xmark")
            }
          }
        }
      }
    }
  }
}

private struct AboutActionLabel: View {
  let title: String
  let systemImage: String

  var body: some View {
    Label {
      Text(title)
        .foregroundStyle(Color.primary)
    } icon: {
      Image(systemName: systemImage)
        .foregroundStyle(Color.accentColor)
    }
  }
}

#Preview {
  AboutView()
}
