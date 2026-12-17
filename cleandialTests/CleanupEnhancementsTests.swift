import Contacts
import Foundation
import PhoneNumberKit
import Testing

@testable import cleandial

// MARK: - Isolated Test Helpers

private func makeTestCNContact(
  givenName: String = "",
  middleName: String = "",
  familyName: String = "",
  organizationName: String = "",
  contactType: CNContactType = .person,
  phones: [(label: String?, value: String)] = [],
  emails: [(label: String?, value: String)] = [],
  streets: [String] = [],
  hasPhoto: Bool = false,
  birthdayMonthDay: (Int, Int)? = nil
) -> CNContact {
  let mutable = CNMutableContact()
  mutable.contactType = contactType
  mutable.givenName = givenName
  mutable.middleName = middleName
  mutable.familyName = familyName
  mutable.organizationName = organizationName
  mutable.phoneNumbers = phones.map { item in
    CNLabeledValue(label: item.label, value: CNPhoneNumber(stringValue: item.value))
  }
  mutable.emailAddresses = emails.map { item in
    CNLabeledValue(label: item.label, value: item.value as NSString)
  }
  mutable.postalAddresses = streets.map { street in
    let addr = CNMutablePostalAddress()
    addr.street = street
    addr.city = "San Francisco"
    addr.state = "CA"
    addr.isoCountryCode = "US"
    return CNLabeledValue(label: CNLabelHome, value: addr.copy() as! CNPostalAddress)
  }
  if hasPhoto {
    mutable.imageData = Data([0x89, 0x50, 0x4E, 0x47])
  }

  if let (month, day) = birthdayMonthDay {
    mutable.birthday = DateComponents(month: month, day: day)
  }

  return mutable.copy() as! CNContact
}

// MARK: - Feature Enhancement Suites

@Suite("Cleanup Enhancements Tests")
struct CleanupEnhancementsTests {
  @Test func sameCardPhoneSaveCollapsesNewlyCreatedDuplicateAndKeepsRicherLabel() {
    let card = makeTestCNContact(
      givenName: "Liam",
      familyName: "Chen",
      phones: [
        (label: CNLabelOther, value: "+1 415-555-0142"),
        (label: CNLabelPhoneNumberMobile, value: "415-555-0142"),
        (label: CNLabelWork, value: "+1 415-555-0142 ext. 204"),
      ]
    )
    let firstEntryID = card.phoneNumbers[0].identifier
    let bareContact = Contact(deviceContact: card, devicePhoneNumber: card.phoneNumbers[1])
    let update = PhoneNumberUpdate(
      contact: bareContact,
      replacementPhoneNumber: "+1 415-555-0142"
    )

    let updated = ContactStoreService.makeUpdatedContacts(from: [update])
    #expect(updated.count == 1)
    let resultingPhones = updated[0].mutableContact.phoneNumbers
    #expect(resultingPhones.count == 2)
    #expect(resultingPhones[0].identifier == firstEntryID)
    #expect(resultingPhones[0].value.stringValue == "+1 415-555-0142")
    #expect(resultingPhones[0].label == CNLabelPhoneNumberMobile)
    #expect(resultingPhones[1].value.stringValue == "+1 415-555-0142 ext. 204")
  }

  @Test func interactiveMergeCustomizationSelectsPrimaryNamePhotoAndExcludesFieldsSafely() {
    let cardA = makeTestCNContact(
      givenName: "Robert",
      middleName: "J.",
      familyName: "Smith",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0100")],
      emails: [
        (label: CNLabelHome, value: "rob@home.io"),
        (label: CNLabelWork, value: "old-job@legacy.com"),
      ],
      streets: ["100 Old St"],
      hasPhoto: true
    )
    let cardB = makeTestCNContact(
      givenName: "Bob",
      familyName: "Smith",
      phones: [(label: CNLabelPhoneNumberMobile, value: "+1 415-555-0100")],
      emails: [(label: CNLabelHome, value: "bob@current.io")],
      hasPhoto: true
    )

    let initialGroup = try! #require(
      DuplicateDetector.detectGroups(from: [cardA, cardB], defaultRegionCode: "US").first
    )
    #expect(initialGroup.mergeOperation.survivorIdentifier == cardA.identifier)

    let staleEmailKey = try! #require(
      initialGroup.mergedPreview.emails.first(where: { $0.value == "old-job@legacy.com" })?
        .selectionKey
    )
    let oldAddressKey = try! #require(initialGroup.mergedPreview.addresses.first?.selectionKey)

    var custom = DuplicateMergeCustomization()
    custom.preferredSurvivorID = cardB.identifier
    custom.preferredNameSourceID = cardB.identifier
    custom.preferredPhotoSourceID = cardA.identifier
    custom.excludedEmailKeys = [staleEmailKey]
    custom.excludedAddressKeys = [oldAddressKey]

    let customized = ContactMerger.rebuildDuplicateGroup(
      initialGroup,
      with: custom,
      defaultRegionCode: "US"
    )
    #expect(customized.mergeOperation.survivorIdentifier == cardB.identifier)
    #expect(customized.mergeOperation.photoDonorIdentifier == cardA.identifier)
    #expect(customized.mergedPreview.displayName == "Bob Smith")
    #expect(
      customized.mergeOperation.survivorMutableContact.emailAddresses.map { String($0.value) }
        .sorted() == ["bob@current.io", "rob@home.io"]
    )
    #expect(customized.mergeOperation.survivorMutableContact.postalAddresses.isEmpty)

    // Guardrail: excluding EVERY phone and email keeps at least one contact point on the survivor.
    var overExcluded = DuplicateMergeCustomization()
    overExcluded.excludedPhoneKeys = Set(initialGroup.mergedPreview.phones.map(\.selectionKey))
    overExcluded.excludedEmailKeys = Set(initialGroup.mergedPreview.emails.map(\.selectionKey))
    let safeguarded = ContactMerger.rebuildDuplicateGroup(
      initialGroup,
      with: overExcluded,
      defaultRegionCode: "US"
    )
    let remainingPoints =
      safeguarded.mergeOperation.survivorMutableContact.phoneNumbers.count
      + safeguarded.mergeOperation.survivorMutableContact.emailAddresses.count
    #expect(remainingPoints >= 1)
  }
}
