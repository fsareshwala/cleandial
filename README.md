# Clean Dial

[![iOS](https://img.shields.io/badge/iOS-17.6+-blue.svg)](https://developer.apple.com/ios/)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**Format every phone number in your iOS Contacts into a clean, consistent standard—in seconds.**

Clean Dial is an iOS and iPadOS Contacts Health Hub that simplifies keeping your address book in a
user-friendly, consistent standard. Preview every change before it happens, infer missing country
codes, customize duplicate merges losslessly, polish ALL CAPS names and labels, repair invalid
numbers in one tap, undo any edit during your session, and export one-tap `.vcf` backups—100%
locally on your device. Available on the App Store as
[Clean Dial](https://apps.apple.com/us/app/clean-dial/id6745625133).

## The Problem

Over years of importing contacts, saving numbers from messages, and traveling across regions, an
address book quickly becomes a mix of inconsistent styles (`5555648583`, `(555) 564-8583`,
`555.564.8583`, `+1 555-564-8583`):

1. **Inconsistent formatting:** Phone numbers saved from different apps and devices rarely follow
   the same convention, making your Contacts list messy and harder to scan.
2. **Dialing and caller ID friction:** Missing country codes or non-standard formatting can break
   international dialing, messaging apps, and caller ID matching when traveling or switching
   carriers.
3. **Tedious manual editing:** Opening hundreds of contacts one by one in the built-in Contacts app
   to retype phone numbers is slow, repetitive, and makes malformed entries easy to miss.

## The Solution

Clean Dial scans your Contacts on-device and cleans up your address book from a single Contacts
Health Hub where zero-issue tiles automatically stay out of the way:

1. Filter by account (such as **iCloud** or **Gmail**) or search across any active cleanup category:
   **Format Numbers**, **Country Codes**, **Duplicates**, **Card Polish**, **Incomplete**, or
   **Invalid**.
2. Review the live before-and-after preview for every item—customize merge fields, dismiss
   intentional exceptions via **Keep As-Is**, or uncheck rows you want to skip.
3. Tap the bottom action button to apply selected updates at once, with instant **Session Undo** and
   one-tap **vCard (`.vcf`) Backup** export whenever you want a safety net.

Any unparseable entries (such as combined numbers, vanity numbers, misplaced emails, or carrier
short codes) are safely separated into **Invalid Contacts** with 1-tap inline smart repairs.

## Screenshots

|                                                                                                                                                                     Format Numbers                                                                                                                                                                     |                                                                                                                                                                      Country Codes                                                                                                                                                                     |                                                                                                                                                                    Merge Duplicates                                                                                                                                                                    |                                                                                                                                                                             Clean & Private                                                                                                                                                                            |
| :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/2a578b91-3350-4e35-9d51-35842d5a8fc3"><img alt="Format every contact phone number from the Contacts Health Hub" src="https://github.com/user-attachments/assets/56c95d29-de69-428e-b7a4-d2daa65a9e1e"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/ee144fd0-04a1-4140-86c1-f32b47cd5c21"><img alt="Infer missing country codes and review ambiguous numbers in one tap" src="https://github.com/user-attachments/assets/688edb19-af2d-4d34-9cb2-d24c08333498"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/06ab845d-4fdd-4278-b696-7b512fe014c6"><img alt="Preview and merge duplicate contacts without losing data" src="https://github.com/user-attachments/assets/b40fc201-23b2-4758-821f-42e9634c662d"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/55f0f30a-ae2d-439b-b792-ad83c239df5c"><img alt="All valid contacts formatted cleanly on-device with invalid numbers surfaced for repair" src="https://github.com/user-attachments/assets/9aedc157-5cb7-4764-822d-082b09890bf0"></picture> |

## Formatting Standard

Clean Dial formats phone numbers into the human-readable **International** standard so every contact
remains clear to read and dialable worldwide while traveling:

| Format            | Example           | Description                                                                              |
| ----------------- | ----------------- | ---------------------------------------------------------------------------------------- |
| **International** | `+1 555-564-8583` | Country code + national digit grouping with spaces and hyphens (preserves `ext.` digits) |

## Features

| Feature                             | Details                                                                                                                                                                                            |
| ----------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Focused Contacts Health Hub**     | Live cleanliness score and smart tiles (**Format Numbers**, **Country Codes**, **Duplicates**, **Card Polish**, **Incomplete**, and **Invalid**) that automatically hide once a category is clean. |
| **Readable International Format**   | Standardizes every number with a country code into clean, consistent **International** format (preserving phone extensions) while collapsing newly created same-card duplicates on save.           |
| **Global Country Code Repair**      | Infers missing `+` country codes from your active country pool and contact signals while holding ambiguous overlaps in **Needs Review** for 1-tap confirmation.                                    |
| **Customizable Duplicate Merging**  | Detects duplicate contact cards (including email-only cards) and lets you pick the primary card, winning name, photo, and exact phones, emails, and addresses to keep while preserving notes.      |
| **Card Polish & Label Hygiene**     | Normalizes ALL CAPS or lowercase names (preserving acronyms, `Mc`/`Mac`, `O'`, and hyphens), splits single-field names, collapses same-card duplicate phones/emails, and upgrades generic labels.  |
| **Incomplete & Ghost Card Cleanup** | Finds empty ghost cards, nameless entries, and unreachable name-only contacts so you can review and remove dead weight safely.                                                                     |
| **1-Tap Smart Invalid Repair**      | Splits multi-number fields into separate entries, converts vanity letters (`1-800-MY-APPLE`) to digits, moves misplaced emails out of phone fields, or keeps carrier short codes (`*86`) in 1 tap. |
| **Session Undo & `.vcf` Backups**   | Reverts any cleanup action from an in-memory session undo journal and exports chunked, standards-compliant `.vcf` contact backups straight to Files or AirDrop.                                    |
| **Account Filter, Search & Ignore** | Filters by `CNContainer` account (iCloud, Gmail, Exchange, local), searches live across every category, and remembers **Keep As-Is** exceptions privately via irreversible SHA-256 digests.        |
| **Native Apple Design**             | Built with SwiftUI for iPhone and iPad with Light and Dark Mode support, pull-to-refresh, and automatic syncing whenever you return to the app.                                                    |

## How to Use

1. Open **Clean Dial** and tap **Continue** to grant access to your Contacts.
2. _(Optional)_ Export a one-tap **Export Backup (`.vcf`)** from the top-right menu or filter to a
   specific Contacts account.
3. Pick any active tile in the **Contacts Health Hub** (**Format Numbers**, **Country Codes**,
   **Duplicates**, **Card Polish**, **Incomplete**, or **Invalid**).
4. Review the live before-and-after previews (tap **Preview** on a duplicate group to customize
   fields, or swipe/choose **Keep As-Is** on intentional exceptions), and uncheck any items you want
   to leave unchanged.
5. Tap the bottom action button to apply all selected updates at once—and tap **Undo** anytime
   during your session if you change your mind.

## App Store

The app is available on the App Store as
[Clean Dial](https://apps.apple.com/us/app/clean-dial/id6745625133).

## Privacy

Clean Dial never transmits your contacts off your device.

- **100% Local Contact Processing:** All contact scanning, phone number formatting, country-code
  inference, duplicate merging, card polishing, incomplete-card cleanup, smart invalid repair,
  `.vcf` backup generation, and session undo happen entirely on-device using Apple's `Contacts` and
  `ContactsUI` frameworks and bundled offline `PhoneNumberKit` metadata (contact notes are never
  accessed and are excluded from `.vcf` backups and deletion undo snapshots). Edits are saved
  directly to your on-device iOS Contacts database (which iOS itself may sync with accounts you
  configure, such as iCloud), undo snapshots (up to 20 actions) exist strictly in memory while the
  app is open, `.vcf` backups are saved only to the destination you select in the iOS export sheet,
  and local app preferences (`UserDefaults`) store only your 2-letter country preferences and
  one-way SHA-256 digests of dismissed suggestions.
- **De-Identified Diagnostics:** Clean Dial uses Google Analytics for Firebase (without Advertising
  ID / IDFA support, cross-app tracking, or SKAdNetwork registration) and Firebase Crashlytics for
  pseudonymous feature-usage events (such as selected default 2-letter country code, formatting
  standard, repair/category types, and aggregate counts solely for added country codes, merged
  duplicate groups, polished cards, and removed incomplete cards), device/app metadata (including
  Apple's Identifier for Vendor / IDFV, per-install Firebase/Crashlytics identifiers, and coarse
  IP-derived region), and crash stack traces. Contact data is never included.
- **Open Source:** Every line of code is publicly auditable in this repository. See the full
  [Privacy Policy](PRIVACY.md) for complete details.

## See Also

This app is written for iOS. If you're looking for a similar app on the Android platform, see
[Twitch 2](https://play.google.com/store/apps/details?id=twitch.angelandroidapps.cnf2&hl=en_US).

## Contributing

Contributions are welcome! If you'd like to contribute to this project, please ensure your code
follows the existing style and includes appropriate tests. For major changes, please open an issue
first to discuss what you would like to change.

Found a bug or have a feature suggestion?
[Open an issue on GitHub](https://github.com/fsareshwala/cleandial/issues).
