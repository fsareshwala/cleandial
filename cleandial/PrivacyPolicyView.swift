import SwiftUI

struct PrivacyPolicyView: View {
  static let policyText = """
    **Effective Date:** December 17, 2026

    Your privacy is our priority. Clean Dial formats phone numbers, infers missing country codes, repairs invalid entries, polishes contact cards, and merges duplicate contacts locally on your device. Your personal contact data never leaves your device and is never collected, stored on external servers, or shared with third parties.

    **1. On-Device Contact Processing & Local Storage**
    All contact scanning, phone number formatting, country-code inference, card hygiene, and duplicate detection and merging are performed entirely on your device using Apple’s Contacts framework. To provide these tools, Clean Dial reads your contacts’ names, phone numbers, email addresses, postal addresses, organization details, birthdays, URLs, social and messaging profiles, relationships, dates, photos, account containers, and contact group memberships on-device. Contact notes are never accessed.

    None of your contacts, phone numbers, or address book details are ever uploaded to our servers or shared with third parties. Contact data and reversible session undo snapshots are held only in memory while the app is open, and any changes you apply—including formatting phone numbers, adding country codes, polishing cards, or merging and removing duplicate or empty contact cards—are saved directly to your device’s iOS Contacts database (which iOS may sync with accounts you configure on your device, such as iCloud). Clean Dial stores only your selected default and pinned country preferences and non-reversible SHA-256 hashes of dismissed cleanup suggestions locally on your device. User-initiated vCard (`.vcf`) backups are generated locally only when you explicitly export them.

    **2. Open Source**
    To ensure total transparency, Clean Dial is open source. You can inspect the complete source code to verify these privacy claims and see how data is handled at [\(AppLinks.githubURLString)](\(AppLinks.githubURLString)).

    **3. Information Collected**
    To help improve performance and stability in release builds, Clean Dial collects two categories of de-identified usage and diagnostic data that do not include your name, contact list, phone numbers, emails, or advertising identifiers (IDFA):

    • **Usage Analytics:** Google Analytics for Firebase collects pseudonymous app-interaction events (such as screens viewed, buttons tapped, selected default 2-letter country code, and aggregate counts of formatted numbers, added country codes, polished or removed cards, or merged duplicate groups), along with a random per-install app-instance identifier, app and iOS version, device model, and coarse region derived by Google from IP address during transmission.

    • **Crash Reporting:** If the app crashes, Firebase Crashlytics uploads a technical report on the next app launch containing stack traces, error details, app and iOS version, device model and state (such as orientation and available memory or storage), and a random per-install Crashlytics identifier. Crash reports never include contact data.

    **4. Data Security**
    Because your address book is processed locally on your device, your contacts remain under your control. De-identified analytics and crash telemetry transmitted to Firebase are encrypted in transit over HTTPS.

    **5. Third-Party Services & External Links**
    Clean Dial uses the following third-party services provided by Google LLC:

    • Google Analytics for Firebase (without Advertising ID support)
    • Firebase Crashlytics

    Learn how Google handles data in the [Google Privacy Policy](\(AppLinks.googlePrivacyPolicyURLString)) and [Firebase Privacy and Security documentation](\(AppLinks.firebasePrivacyURLString)). Tapping external links in the About screen (such as GitHub or the App Store) opens those services directly under their respective privacy policies.

    **6. Changes to This Policy**
    This policy may be updated from time to time. Any changes will be reflected by updating the "Effective Date" at the top of this page.

    **7. Contact**
    If you have questions or concerns about this Privacy Policy, please open an issue at [\(AppLinks.githubIssuesURLString)](\(AppLinks.githubIssuesURLString)).
    """

  var body: some View {
    ScrollView {
      Text(LocalizedStringKey(Self.policyText))
        .padding()
    }
    .navigationTitle("Privacy Policy")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      FirebaseAnalyticsLogger.shared.log(.viewPrivacyPolicy)
    }
  }
}

#Preview {
  NavigationStack {
    PrivacyPolicyView()
  }
}
