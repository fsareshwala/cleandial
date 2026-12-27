import SwiftUI

struct PrivacyPolicyView: View {
  static let title = "Privacy Policy"

  static let policyText = """
    **Effective Date:** December 27, 2026

    Your privacy is our priority. Clean Dial formats phone numbers, infers missing country codes, repairs invalid entries, polishes contact cards, cleans up empty or incomplete cards, merges duplicate contacts, supports reversible session undo, and exports user-initiated vCard (`.vcf`) backups locally on your device. Clean Dial collects no personal or usage data and never transmits your contact data off your device—your address book is never collected by us, stored on external servers, or shared with third parties.

    **1. On-Device Contact Processing & Local Storage**
    All contact scanning, phone number formatting, country-code inference, invalid-number repair, card polishing, incomplete-card cleanup, duplicate detection and merging, session undo, and vCard (`.vcf`) backup generation are performed entirely on your device using Apple’s Contacts and ContactsUI frameworks and an offline phone-number parsing library (`PhoneNumberKit`, which runs locally from bundled metadata and makes no network requests). To provide these tools, Clean Dial reads your contacts’ names (including prefixes, suffixes, nicknames, previous family names, and phonetic pronunciation), phone numbers, email addresses, postal addresses, organization, department, and job title details, birthdays (Gregorian and non-Gregorian), URLs, social and messaging profiles, relationships, dates, photos and thumbnails, account containers, and contact group memberships on-device. If you grant iOS Limited Contacts Access, Clean Dial can access only the specific contacts you select. Contact notes are never accessed—Clean Dial does not request Apple’s restricted notes entitlement, so notes on a surviving primary card remain untouched during updates and duplicate merges, notes on deleted or merged-away cards cannot be transferred or captured in session undo snapshots, and notes are not included in Clean Dial’s exported `.vcf` backups.

    None of your contacts, phone numbers, or address book details are ever uploaded to external servers or shared with third parties by Clean Dial. Scanned contact data and reversible session undo snapshots (up to 20 actions per session) are held strictly in memory while the app is open and are cleared when the app closes. Any changes you apply—including formatting phone numbers, adding country codes, repairing invalid entries, polishing cards, editing a card in Apple’s in-app system contact sheet, or merging and removing duplicate, empty, or selected incomplete contact cards—are saved directly to your device’s iOS Contacts database (which iOS itself may sync with accounts you configure on your device, such as iCloud, Google, Exchange, or CardDAV). In local app preferences (`UserDefaults`), Clean Dial stores only your selected default and pinned 2-letter ISO country codes, 64-character one-way SHA-256 digests of dismissed cleanup suggestions (computed from the cleanup category, local item identifier, and suggestion state signature so raw names, phone numbers, and emails are never written to preferences), and non-identifying completed-cleanup count and dismissal state for the in-app rating banner. User-initiated vCard (`.vcf`) backups (containing accessible contact fields and compact thumbnail photos, excluding contact notes) are generated locally in memory only when you explicitly export them and are saved solely to the destination you select in the iOS export sheet, after which the exported file is governed by the storage location or recipient you choose.

    **2. Open Source**
    To ensure total transparency, Clean Dial is open source. You can inspect the complete source code to verify these privacy claims and see how data is handled at [\(AppLinks.githubURLString)](\(AppLinks.githubURLString)).

    **3. Information Collected**
    Clean Dial does not collect, transmit, store, or sell any personal information, contact data, device identifiers, usage telemetry, or crash diagnostics. The app makes no background network requests and requires no user account or sign-in.

    **4. Data Security, Retention & Your Controls**
    Because your address book is processed locally within iOS’s app sandbox and no data is transmitted off your device, your contacts remain entirely under your control. You can grant, limit, or revoke Contacts access at any time in **iOS Settings → Privacy & Security → Contacts**, clear dismissed suggestion digests in-app via **Ignored Suggestions → Restore All Ignored Suggestions**, and remove all local app preferences by uninstalling Clean Dial.

    **5. Third-Party Services & External Links**
    Clean Dial integrates no third-party analytics, crash-reporting, or advertising SDKs. Listings under **Other Apps from the Developer** use locally bundled icons and metadata with no background network requests. Tapping external links in the app (such as GitHub or the Apple App Store) or sharing Clean Dial via the iOS share sheet opens those services directly under their respective privacy policies.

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
    .navigationTitle(Self.title)
    .navigationBarTitleDisplayMode(.inline)
  }
}

#Preview {
  NavigationStack {
    PrivacyPolicyView()
  }
}
