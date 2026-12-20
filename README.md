# Clean Dial

[![iOS](https://img.shields.io/badge/iOS-17.6+-blue.svg)](https://developer.apple.com/ios/)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

Over time, an iOS address book collects phone numbers in all kinds of formats (`5555648583`,
`(555) 564-8583`, `555.564.8583`, `+1 555-564-8583`), numbers without country codes, duplicate
cards synced from different accounts, and messy imported fields. Missing country codes can break
dialing, messaging apps, and caller ID when you travel or switch carriers, and fixing hundreds of
contacts one by one in the built-in Contacts app takes forever.

Clean Dial is an iOS and iPadOS app that cleans up your address book locally on your device. It
formats phone numbers into standard international format (`+1 555-564-8583`), fills in missing
country codes, merges duplicate cards, repairs malformed phone fields, tidies up names and labels,
and removes empty ghost cards. You get a before-and-after preview of every change before saving,
plus undo for the rest of your session.

Available on the App Store as [Clean Dial](https://apps.apple.com/us/app/clean-dial/id6745625133).

## Screenshots

|                                                                                                                                                                     Format Numbers                                                                                                                                                                     |                                                                                                                                                                      Country Codes                                                                                                                                                                     |                                                                                                                                                                    Merge Duplicates                                                                                                                                                                    |                                                                                                                                                                             Clean & Private                                                                                                                                                                            |
| :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/2a578b91-3350-4e35-9d51-35842d5a8fc3"><img alt="Format every contact phone number from the Contacts Health Hub" src="https://github.com/user-attachments/assets/56c95d29-de69-428e-b7a4-d2daa65a9e1e"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/ee144fd0-04a1-4140-86c1-f32b47cd5c21"><img alt="Infer missing country codes and review ambiguous numbers in one tap" src="https://github.com/user-attachments/assets/688edb19-af2d-4d34-9cb2-d24c08333498"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/06ab845d-4fdd-4278-b696-7b512fe014c6"><img alt="Preview and merge duplicate contacts without losing data" src="https://github.com/user-attachments/assets/b40fc201-23b2-4758-821f-42e9634c662d"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/55f0f30a-ae2d-439b-b792-ad83c239df5c"><img alt="All valid contacts formatted cleanly on-device with invalid numbers surfaced for repair" src="https://github.com/user-attachments/assets/9aedc157-5cb7-4764-822d-082b09890bf0"></picture> |

## Features

### Health hub, account filter, and search

Clean Dial scans your Contacts (supporting both full access and iOS Limited Contacts Access) and
shows an address book health score alongside tiles for whichever categories have items to review:
Format Numbers, Country Codes, Duplicates, Invalid, Card Polish, and Incomplete. Categories with
zero issues stay hidden. You can filter to a single account (iCloud, Gmail/CardDAV, Exchange, or On
My Device) and search within any category by name, email, digits, phone extension, label, country
code, or diagnosis. Select All and batch actions apply only to your current search matches.

### Format numbers

Numbers that already include a country code are formatted into readable international format
(`+1 555-564-8583`), keeping extensions (`ext. 123`) intact. When formatting causes two entries on
the same card to resolve to the exact same number and extension, Clean Dial collapses the duplicate
on save and keeps the more specific phone label.

### Country codes

For numbers saved without a `+` prefix, Clean Dial infers the country code from your default
country, active countries (auto-detected from your address book or pinned across roughly 240
regions), dialed `00` / `011` exit prefixes, embedded calling codes, and clues on the card itself:
other `+` numbers, postal addresses, scripts and Furigana, email country domains like `.uk`, and
digit grouping. High-confidence matches land pre-selected in Ready to Add with an inline picker if
you want to switch the country. Ambiguous numbers that could belong to more than one country stay
unchecked in Needs Review until you pick one.

### Duplicate contacts

Duplicate cards (including email-only cards) are grouped into Ready to Merge when the match is
clear. Ambiguous cases like shared landlines, `Jr.`/`Sr.` suffixes, main numbers vs. extensions, or
conflicting birthdays stay unchecked in Needs Review. Tapping Preview on any group lets you choose
the primary card, the winning name (person or organization, keeping matching phonetic and Furigana
fields), the winning photo, and which phone numbers, emails, and postal addresses to keep. Merging
fills in partial birthdays and postal addresses, keeps contact group memberships, and leaves notes
on the primary card untouched.

### Invalid numbers

Unparseable phone fields are separated out with a specific diagnosis and quick inline fixes:

- Split multi-number fields (`555-0100 / 555-0101`) into separate entries while keeping each
  number's extension
- Strip phone labels typed inside a number field (such as `Work:` or `Fax`) without turning those
  letters into keypad digits
- Convert vanity letters (`1-800-MY-APPLE`) to digits
- Move misplaced email addresses out of phone fields and into the card's email list
- Keep carrier or service short codes (`*86`) as-is
- Open the built-in contact editor (Edit) for typos, number ranges, or anything else that needs a
  manual fix

### Card polish

Card Polish fixes `ALL CAPS` and `all lowercase` names and company fields while leaving acronyms
(`IBM`), initials, credentials (`Ph.D.`, `M.D.`), hyphenated names, and prefixes or particles like
`Mc`, `Mac`, `O'`, `St.`, `van`, and `de` intact. If a person's full name was saved in a single
field, it splits first and last names automatically (holding three-word names in Needs Review, and
skipping CJK family-first scripts and company suffixes like `LLC`).

On the rest of the card, it strips stray invisible formatting characters, collapses duplicate phone
numbers and duplicate or `ALL CAPS` emails on the same card, removes blank phone and email slots,
normalizes raw synced labels (`IPHONE` to `iPhone`, `APPLE WATCH` to `Apple Watch`), and upgrades
blank or `other` labels when a number is clearly a mobile, pager, or company main/toll-free line.

### Incomplete cards

Completely empty ghost cards are pre-selected for removal, while partial cards (Missing Name or No
Phone or Email) stay unchecked in Needs Review with an inline Edit button. Cards that store a
birthday, date, postal address, URL, social or messaging profile, relationship, or photo are left
alone.

### Keep As-Is, session undo, and `.vcf` backups

You can swipe Keep As-Is on any suggestion across all six categories to hide intentional exceptions,
and restore individual items or everything you dismissed from Ignored Suggestions in the top-right
menu. Undo (and Session Undo in the menu) reverts up to 20 actions from your current session in
memory, including recreating deleted or merged-away cards in their original accounts and contact
groups. Before making bulk changes, you can also export a backup via Export Contacts Backup
(`.vcf`).

## How to use

1. Open Clean Dial and tap Continue to grant Contacts access (full access or selected contacts).
2. Optionally choose Export Contacts Backup (`.vcf`) from the top-right menu, or filter to a
   specific Contacts account.
3. Pick a category tile, check the before-and-after previews (tap Preview on a duplicate group to
   choose fields, or swipe Keep As-Is to dismiss a suggestion), and uncheck anything you want to
   leave alone.
4. Tap the button at the bottom to apply your selected changes. Tap Undo anytime during your session
   if you want to revert an edit.

## Privacy

Clean Dial never sends your contacts off your device.

All contact scanning, phone number formatting, country-code inference, duplicate merging, card
polishing, incomplete-card cleanup, invalid-number repair, `.vcf` export, and session undo run
locally using Apple's `Contacts` and `ContactsUI` frameworks and bundled offline `PhoneNumberKit`
metadata. Clean Dial never accesses contact notes, so notes are excluded from `.vcf` backups and
deletion undo snapshots (notes on a surviving primary card remain untouched during updates and
merges). Edits save directly to your on-device iOS Contacts database, which iOS itself may sync with
accounts you configure such as iCloud or Google. Undo snapshots (up to 20 actions) live in memory
only while the app is open, `.vcf` backups save only to the destination you choose in the iOS export
sheet, and local preferences (`UserDefaults`) store only your 2-letter country selections and
one-way SHA-256 digests of dismissed suggestions.

In release builds, Clean Dial uses Google Analytics for Firebase (with Advertising ID / IDFA
support, cross-app tracking, and SKAdNetwork registration disabled) and Firebase Crashlytics. These
collect pseudonymous usage events (such as your default 2-letter country code, formatting standard,
repair and category types, and aggregate counts solely for added country codes, merged duplicate
groups, polished cards, and removed incomplete cards), device and app metadata (including Apple's
Identifier for Vendor / IDFV, per-install Firebase and Crashlytics identifiers, and coarse
IP-derived region), and crash stack traces. Contact data is never included.

Every line of code is open for inspection in this repository. See [PRIVACY.md](PRIVACY.md) for the
full privacy policy.

## See also

This app is written for iOS. If you're looking for a similar app on the Android platform, see
[Twitch 2](https://play.google.com/store/apps/details?id=twitch.angelandroidapps.cnf2&hl=en_US).

## Contributing

Contributions are welcome! If you'd like to contribute to this project, please ensure your code
follows the style in [docs/CODING_STYLE.md](docs/CODING_STYLE.md) and includes appropriate tests.
For major changes, please open an issue first to discuss what you would like to change.

Found a bug or have a feature suggestion?
[Open an issue on GitHub](https://github.com/fsareshwala/cleandial/issues).
