# Clean Dial

[![iOS](https://img.shields.io/badge/iOS-17.6+-blue.svg)](https://developer.apple.com/ios/)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**Format every phone number in your iOS Contacts into a clean, consistent standard—in seconds.**

Clean Dial is an iOS and iPadOS utility app that simplifies keeping your contact phone numbers in a
user friendly and consistent format. Preview every change before it happens, switch between standard
formats with a single tap, and update your entire address book locally on your device. Available on
the App Store as [Clean Dial](https://apps.apple.com/us/app/clean-dial/id6745625133).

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
Health Hub:

1. Choose **Format Numbers** (**International** or **e.164**), **Country Codes**, **Duplicates**, or
   **Invalid**.
2. Review the live before-and-after preview for every item—and uncheck any you want to skip.
3. Tap the bottom action button to update or merge all selected items at once.

Any unparseable entries (such as short codes or malformed inputs) are safely separated into **Invalid
Contacts** so they are never corrupted and can be repaired directly in-app.

## Screenshots

|                                                                                                                                                                   1. Preview Changes                                                                                                                                                                   |                                                                                                                                                                   2. Switch Formats                                                                                                                                                                    |                                                                                                                                                                   3. Tap to Format                                                                                                                                                                    |                                                                                                                                                                           4. Clean & Private                                                                                                                                                                           |
| :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/2a578b91-3350-4e35-9d51-35842d5a8fc3"><img alt="Preview contact phone number formatting changes in Clean Dial" src="https://github.com/user-attachments/assets/56c95d29-de69-428e-b7a4-d2daa65a9e1e"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/ee144fd0-04a1-4140-86c1-f32b47cd5c21"><img alt="Switch between International, National, and E.164 formats with one tap" src="https://github.com/user-attachments/assets/688edb19-af2d-4d34-9cb2-d24c08333498"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/06ab845d-4fdd-4278-b696-7b512fe014c6"><img alt="Uncheck contacts to skip and tap Format to update the rest in one tap" src="https://github.com/user-attachments/assets/b40fc201-23b2-4758-821f-42e9634c662d"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/55f0f30a-ae2d-439b-b792-ad83c239df5c"><img alt="All valid contacts formatted cleanly with invalid numbers surfaced for review" src="https://github.com/user-attachments/assets/9aedc157-5cb7-4764-822d-082b09890bf0"></picture> |

## Supported Formats

The app supports dialable international phone number formats that preserve country codes while
traveling:

| Format            | Example           | Description                                                                                 |
| ----------------- | ----------------- | ------------------------------------------------------------------------------------------- |
| **International** | `+1 555-564-8583` | International format with spaces and hyphens for readability (default; preserves `ext.`)    |
| **e.164**         | `+15555648583`    | Compact ITU E.164 format (retains International formatting when a phone extension is saved) |

## Features

| Feature                        | Details                                                                                                                                                                                    |
| ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Contacts Health Hub**        | Live cleanliness score and 2×2 smart tiles for **Format Numbers**, **Country Codes**, **Duplicates**, and **Invalid**.                                                                     |
| **Instant Format Switching**   | Toggle between **International** and **e.164** at any time—the list immediately updates to show only numbers with a country code that differ from your chosen format.                      |
| **Global Country Code Repair** | Infers missing `+` country codes from your active country pool and contact signals while holding ambiguous overlaps in **Needs Review** for 1-tap confirmation.                            |
| **Duplicate Merging**          | Detects duplicate contact cards (including email-only cards) with a full merged-card preview and combines accessible fields onto the richest primary card.                                 |
| **Live Before/After Previews** | Every row displays the contact name, localized phone label (`mobile`, `home`, `work`), proposed formatted number, and strikethrough original number so you know exactly what will change.  |
| **Selective Checkboxes**       | High-confidence items are checked by default while review items stay unchecked until confirmed, letting you skip specific rows without blocking a batch update.                            |
| **Invalid Contact Repair**     | Automatically isolates unparseable numbers under **Invalid Contacts** so they are never mangled, and lets you tap any row to edit the contact in-app.                                      |
| **Native Apple Design**        | Built with SwiftUI for iPhone and iPad with Light and Dark Mode support, pull-to-refresh, and automatic syncing whenever you return to the app.                                            |

## How to Use

1. Open **Clean Dial** and tap **Continue** to grant access to your Contacts.
2. Pick a tool in the **Contacts Health Hub** (**Format Numbers**, **Country Codes**, **Duplicates**,
   or **Invalid**).
3. Review the live before-and-after previews (or tap **Preview** on a duplicate group), and uncheck
   any items you want to leave unchanged.
4. Tap the bottom action button to apply all selected updates at once.
5. _(Optional)_ If any entries appear under **Invalid**, tap a contact to open and fix its phone
   number directly in-app.

## App Store

The app is available on the App Store as
[Clean Dial](https://apps.apple.com/us/app/clean-dial/id6745625133).

## Privacy

Your contacts never leave your device.

- **100% Local Contact Processing:** All contact scanning, phone number formatting, country-code
  inference, and duplicate detection and merging happen entirely on-device using Apple's `Contacts`
  framework and `PhoneNumberKit` (contact notes are never accessed). None of your contacts, phone
  numbers, or address book details are ever uploaded to external servers or shared with third
  parties, and only your selected default and pinned country preferences are stored locally in
  `UserDefaults`.
- **De-Identified Diagnostics:** Clean Dial uses Google Analytics for Firebase (without Advertising
  ID / IDFA support) and Firebase Crashlytics in release builds only for pseudonymous feature-usage
  metrics (such as default country code and aggregate formatting or merge counts) and crash
  reports to improve stability. Contact data never leaves your device.
- **Open Source:** Every line of code is publicly auditable in this repository.

## See Also

This app is written for iOS. If you're looking for a similar app on the Android platform, see
[Twitch 2](https://play.google.com/store/apps/details?id=twitch.angelandroidapps.cnf2&hl=en_US).

## Contributing

Contributions are welcome! If you'd like to contribute to this project, please ensure your code
follows the existing style and includes appropriate tests. For major changes, please open an issue
first to discuss what you would like to change.

Found a bug or have a feature suggestion?
[Open an issue on GitHub](https://github.com/fsareshwala/cleandial/issues).
