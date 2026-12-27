import AppRating
import OtherApps
import SwiftUI

struct AboutView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL

  var body: some View {
    NavigationStack {
      Form {
        heroSection
        aboutLinksSection
        otherAppsSection
      }
      .navigationTitle("About Clean Dial")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(action: { dismiss() }) {
            Image(systemName: "xmark")
          }
          .accessibilityLabel("Close")
        }
      }
    }
  }

  // MARK: - Hero Section

  private var heroSection: some View {
    Section {
      VStack(spacing: 12) {
        Image("AppIconInApp")
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(width: 84, height: 84)
          .clipShape(.rect(cornerRadius: 20))
          .shadow(color: Color.black.opacity(0.14), radius: 8, y: 4)

        VStack(spacing: 6) {
          Text("Clean Dial")
            .font(.title2.bold())
            .foregroundStyle(Color.primary)

          ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
              versionBadge
              privacyBadge
            }

            VStack(spacing: 6) {
              versionBadge
              privacyBadge
            }
          }
        }
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 8)
    }
  }

  private var versionBadge: some View {
    Text("Version \(Util.appVersion())")
      .font(.caption.weight(.medium))
      .monospacedDigit()
      .foregroundStyle(Color.secondary)
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
  }

  var privacyBadge: some View {
    // Use an explicit HStack rather than Label so Form's list-row LabelStyle does not reserve a
    // wide leading icon column and gutter inside this inline capsule badge.
    HStack(spacing: 4) {
      Image(systemName: "lock.shield.fill")
        .accessibilityHidden(true)
      Text("100% On-Device")
    }
    .font(.caption.weight(.semibold))
    .foregroundStyle(.green)
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
    .background(Color.green.opacity(0.14), in: Capsule())
  }

  // MARK: - About Links Section

  private var aboutLinksSection: some View {
    Section("About") {
      NavigationLink(destination: PrivacyPolicyView()) {
        AboutActionLabel(
          title: "Privacy Policy",
          systemImage: "questionmark.text.page"
        )
      }

      if let writeReviewURL = AppLinks.appStoreWriteReview {
        Button {
          RatingPromptStore.cleanDial().markDismissed()
          openURL(writeReviewURL)
        } label: {
          AboutActionLabel(
            title: "Rate on the App Store",
            systemImage: "star"
          )
        }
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
            title: "Bugs or Feature Requests",
            systemImage: "text.bubble"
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
  }

  // MARK: - Other Apps Section

  private var otherAppsSection: some View {
    Section("Other Apps from the Developer") {
      OtherAppsView()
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
