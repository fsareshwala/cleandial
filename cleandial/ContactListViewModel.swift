import Contacts
import Observation
import PhoneNumberKit

@MainActor
@Observable
final class ContactListViewModel {
  var validContacts: [Contact] = []
  var countryCodeItems: [CountryCodeItem] = []
  var invalidContacts: [Contact] = []
  var selectedFormatType: PhoneNumberFormat = .international
  var selectedCategory: CleanupCategory = .formatNumbers
  private(set) var defaultCountryRegionCode: String
  private(set) var pinnedCountryRegionCodes: [String]
  private(set) var countryProfile: AddressBookCountryProfile = .empty
  private(set) var isLoading = false
  private(set) var hasCompletedInitialLoad = false

  private let contactStore: any ContactStoreProviding
  private let analytics: any AnalyticsLogging
  private let preferences: CountryCodePreferences
  private var isFetchingContacts = false
  private let batchSize: Int
  private var nonExplicitContactsCache: [Contact] = []

  init(
    contactStore: any ContactStoreProviding = ContactStoreService.shared,
    analytics: any AnalyticsLogging = FirebaseAnalyticsLogger.shared,
    preferences: CountryCodePreferences = CountryCodePreferences(),
    batchSize: Int = 50,
    loadOnInit: Bool = true
  ) {
    self.contactStore = contactStore
    self.analytics = analytics
    self.preferences = preferences
    self.batchSize = batchSize
    self.defaultCountryRegionCode = preferences.loadDefaultRegionCode()
    self.pinnedCountryRegionCodes = preferences.loadPinnedRegionCodes()

    if loadOnInit {
      Task {
        await getContacts()
      }
    }
  }

  // MARK: - Derived Health & Formatting State

  var contactsNeedingFormatting: [Contact] {
    let format = selectedFormatType
    return validContacts.filter { $0.needsFormatting(toFormat: format) }
  }

  var pendingFormatCount: Int {
    let format = selectedFormatType
    var count = 0
    for contact in validContacts {
      if contact.needsFormatting(toFormat: format) {
        count += 1
      }
    }

    return count
  }

  var selectedFormatCount: Int {
    let format = selectedFormatType
    var count = 0
    for contact in validContacts {
      if contact.isChecked && contact.needsFormatting(toFormat: format) {
        count += 1
      }
    }

    return count
  }

  var allPendingContactsSelected: Bool {
    let pending = pendingFormatCount
    guard pending > 0 else {
      return false
    }

    if selectedFormatCount == pending {
      return true
    } else {
      return false
    }
  }

  // MARK: - Derived Country Code State

  var needsReviewCountryCodeItems: [CountryCodeItem] {
    countryCodeItems.filter { $0.needsReview }
  }

  var readyCountryCodeItems: [CountryCodeItem] {
    countryCodeItems.filter { $0.isReadyToApply }
  }

  var selectedCountryCodeCount: Int {
    var count = 0
    for item in countryCodeItems {
      if item.isChecked {
        count += 1
      }
    }

    return count
  }

  var allReadyCountryCodeItemsSelected: Bool {
    let readyItems = readyCountryCodeItems
    guard !readyItems.isEmpty else {
      return false
    }

    let checkedReady = readyItems.filter { $0.isChecked }.count
    if checkedReady == readyItems.count {
      return true
    } else {
      return false
    }
  }

  var activeCountryRegionCodes: [String] {
    countryProfile.candidateRegionPool(
      defaultRegionCode: defaultCountryRegionCode,
      pinnedRegionCodes: pinnedCountryRegionCodes,
      contactHintRegions: []
    )
  }

  var addressBookHealth: AddressBookHealth {
    AddressBookHealth(
      totalContacts: validContacts.count + countryCodeItems.count + invalidContacts.count,
      pendingFormatCount: pendingFormatCount,
      missingCountryCodeCount: countryCodeItems.count,
      invalidCount: invalidContacts.count
    )
  }

  func count(for category: CleanupCategory) -> Int {
    switch category {
    case .formatNumbers:
      return pendingFormatCount
    case .countryCodes:
      return countryCodeItems.count
    case .invalidContacts:
      return invalidContacts.count
    }
  }

  func anyContactNeedsFormatting() -> Bool {
    return validContacts.contains { $0.needsFormatting(toFormat: selectedFormatType) }
  }

  func anyContactMissingCountryCode() -> Bool {
    if countryCodeItems.isEmpty {
      return false
    } else {
      return true
    }
  }

  // MARK: - Formatting Selection Actions

  func toggleSelection(for contactID: UUID) {
    guard let index = validContacts.firstIndex(where: { $0.id == contactID }) else {
      return
    }

    validContacts[index].isChecked.toggle()
  }

  func setAllPendingContactsChecked(_ isChecked: Bool) {
    let format = selectedFormatType
    for index in validContacts.indices {
      if validContacts[index].needsFormatting(toFormat: format) {
        validContacts[index].isChecked = isChecked
      }
    }
  }

  // MARK: - Country Code Selection & Override Actions

  func toggleCountryCodeSelection(for itemID: UUID) {
    guard let index = countryCodeItems.firstIndex(where: { $0.id == itemID }) else {
      return
    }

    countryCodeItems[index].isChecked.toggle()
  }

  func setAllReadyCountryCodesChecked(_ isChecked: Bool) {
    for index in countryCodeItems.indices {
      if countryCodeItems[index].isReadyToApply {
        countryCodeItems[index].isChecked = isChecked
      }
    }
  }

  func selectCountryCode(_ regionCode: String, for itemID: UUID) {
    guard let index = countryCodeItems.firstIndex(where: { $0.id == itemID }) else {
      return
    }

    let upper = regionCode.uppercased()
    let existingMatch = countryCodeItems[index].candidates.first {
      $0.regionCode == upper
    }

    if let existingMatch {
      countryCodeItems[index].selectedCandidate = existingMatch
    } else if let overrideCandidate = CountryCodeResolver.makeOverrideCandidate(
      for: countryCodeItems[index].contact,
      regionCode: upper
    ) {
      countryCodeItems[index].selectedCandidate = overrideCandidate
    } else {
      return
    }

    countryCodeItems[index].isUserOverridden = true
    countryCodeItems[index].isChecked = true
    analytics.log(.countryCodeOverridden)
  }

  func setDefaultCountryRegionCode(_ regionCode: String) {
    let normalized = CountryCatalog.normalizedDefaultRegionCode(from: regionCode)
    guard normalized != defaultCountryRegionCode else {
      return
    }

    defaultCountryRegionCode = normalized
    preferences.saveDefaultRegionCode(normalized)
    analytics.log(.defaultCountrySelected(regionCode: normalized))
    reevaluateCachedCountryCodes()
  }

  func isCountryPinned(_ regionCode: String) -> Bool {
    return pinnedCountryRegionCodes.contains(regionCode.uppercased())
  }

  func togglePinnedCountryRegionCode(_ regionCode: String) {
    let upper = regionCode.uppercased()
    guard CountryCatalog.option(for: upper) != nil else {
      return
    }

    if let index = pinnedCountryRegionCodes.firstIndex(of: upper) {
      pinnedCountryRegionCodes.remove(at: index)
    } else if upper != defaultCountryRegionCode {
      pinnedCountryRegionCodes.append(upper)
    }

    preferences.savePinnedRegionCodes(pinnedCountryRegionCodes)
    reevaluateCachedCountryCodes()
  }

  // MARK: - Contact Loading & Saving

  func saveContacts() async {
    guard anyContactNeedsFormatting() else {
      return
    }

    let formatType = selectedFormatType
    let contactsToFormat = validContacts.filter {
      $0.isChecked && $0.needsFormatting(toFormat: formatType)
    }

    guard !contactsToFormat.isEmpty else {
      return
    }

    await contactStore.saveFormattedContacts(contactsToFormat, toFormat: formatType)

    analytics.log(.formatTypeSaved(formatType))
    await getContacts()
  }

  func saveCountryCodes() async {
    let checkedItems = countryCodeItems.filter { $0.isChecked }
    guard !checkedItems.isEmpty else {
      return
    }

    let preferredFormat = selectedFormatType
    let updates = checkedItems.map { item in
      PhoneNumberUpdate(
        contact: item.contact,
        replacementPhoneNumber: item.formattedReplacement(preferredFormat: preferredFormat)
      )
    }

    await contactStore.savePhoneNumberUpdates(updates)
    analytics.log(.addCountryCodes(count: updates.count))
    await getContacts()
  }

  func getContacts() async {
    guard !isFetchingContacts else {
      return
    }

    isFetchingContacts = true
    isLoading = true
    defer {
      isFetchingContacts = false
      isLoading = false
      hasCompletedInitialLoad = true
    }

    switch contactStore.authorizationStatus() {
    case .authorized, .limited:
      await fetchContacts()
    case .notDetermined:
      if await requestAuthorization() {
        await fetchContacts()
      }
    case .restricted, .denied:
      break
    @unknown default:
      break
    }
  }

  private func requestAuthorization() async -> Bool {
    do {
      return try await contactStore.requestAccess()
    } catch {
      print("Error requesting contact access: \(error)")
      return false
    }
  }

  private func fetchContacts() async {
    validContacts = []
    countryCodeItems = []
    invalidContacts = []
    nonExplicitContactsCache = []

    var allStreamedContacts: [Contact] = []
    var explicitInvalidContacts: [Contact] = []
    var pendingNonExplicit: [Contact] = []

    var contactBatch: [Contact] = []
    for await contact in contactStore.fetchContacts() {
      contactBatch.append(contact)
      if contactBatch.count >= batchSize {
        ingestStreamedBatch(
          contactBatch,
          allStreamed: &allStreamedContacts,
          explicitInvalid: &explicitInvalidContacts,
          nonExplicit: &pendingNonExplicit
        )
        contactBatch.removeAll(keepingCapacity: true)
      }
    }

    if !contactBatch.isEmpty {
      ingestStreamedBatch(
        contactBatch,
        allStreamed: &allStreamedContacts,
        explicitInvalid: &explicitInvalidContacts,
        nonExplicit: &pendingNonExplicit
      )
    }

    validContacts.sort { $0.name < $1.name }

    nonExplicitContactsCache = pendingNonExplicit
    let defaultRegion = defaultCountryRegionCode
    let pinnedRegions = pinnedCountryRegionCodes

    let (profile, resolvedItems, unresolvedInvalids) = await Task.detached(
      priority: .userInitiated
    ) {
      let builtProfile = AddressBookCountryProfile.build(from: allStreamedContacts)
      var items: [CountryCodeItem] = []
      var invalids: [Contact] = []

      for contact in pendingNonExplicit {
        if let resolution = CountryCodeResolver.resolve(
          for: contact,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: builtProfile
        ) {
          let initiallyChecked: Bool
          if resolution.needsReview {
            initiallyChecked = false
          } else {
            initiallyChecked = true
          }

          items.append(
            CountryCodeItem(
              contact: contact,
              selectedCandidate: resolution.selectedCandidate,
              candidates: resolution.candidates,
              confidence: resolution.confidence,
              isChecked: initiallyChecked
            )
          )
        } else {
          invalids.append(contact)
        }
      }

      return (builtProfile, items, invalids)
    }.value

    countryProfile = profile
    countryCodeItems = resolvedItems.sorted { $0.contact.name < $1.contact.name }

    var combinedInvalid = explicitInvalidContacts + unresolvedInvalids
    combinedInvalid.sort { $0.name < $1.name }
    invalidContacts = combinedInvalid
  }

  private func ingestStreamedBatch(
    _ batch: [Contact],
    allStreamed: inout [Contact],
    explicitInvalid: inout [Contact],
    nonExplicit: inout [Contact]
  ) {
    allStreamed.append(contentsOf: batch)
    for contact in batch {
      if contact.hasExplicitCountryCode {
        if contact.hasValidPhoneNumber {
          validContacts.append(contact)
        } else {
          explicitInvalid.append(contact)
        }
      } else {
        nonExplicit.append(contact)
      }
    }
  }

  private func reevaluateCachedCountryCodes() {
    guard !nonExplicitContactsCache.isEmpty else {
      return
    }

    // Preserve explicit manual user overrides by contact ID across preference changes.
    var overridesByID: [UUID: (candidate: CountryCodeCandidate, isChecked: Bool)] = [:]
    for item in countryCodeItems {
      if item.isUserOverridden {
        overridesByID[item.id] = (item.selectedCandidate, item.isChecked)
      }
    }

    var explicitInvalidOnly = validContacts.filter { !$0.hasValidPhoneNumber }
    for existingInvalid in invalidContacts {
      if existingInvalid.hasExplicitCountryCode {
        explicitInvalidOnly.append(existingInvalid)
      }
    }

    var newItems: [CountryCodeItem] = []
    var unresolvedInvalids: [Contact] = []

    for contact in nonExplicitContactsCache {
      if let resolution = CountryCodeResolver.resolve(
        for: contact,
        defaultRegionCode: defaultCountryRegionCode,
        pinnedRegionCodes: pinnedCountryRegionCodes,
        profile: countryProfile
      ) {
        if let manual = overridesByID[contact.id] {
          newItems.append(
            CountryCodeItem(
              contact: contact,
              selectedCandidate: manual.candidate,
              candidates: resolution.candidates,
              confidence: resolution.confidence,
              isChecked: manual.isChecked,
              isUserOverridden: true
            )
          )
        } else {
          let initiallyChecked: Bool
          if resolution.needsReview {
            initiallyChecked = false
          } else {
            initiallyChecked = true
          }

          newItems.append(
            CountryCodeItem(
              contact: contact,
              selectedCandidate: resolution.selectedCandidate,
              candidates: resolution.candidates,
              confidence: resolution.confidence,
              isChecked: initiallyChecked
            )
          )
        }
      } else {
        unresolvedInvalids.append(contact)
      }
    }

    countryCodeItems = newItems.sorted { $0.contact.name < $1.contact.name }
    var combinedInvalid = explicitInvalidOnly + unresolvedInvalids
    combinedInvalid.sort { $0.name < $1.name }
    invalidContacts = combinedInvalid
  }
}
