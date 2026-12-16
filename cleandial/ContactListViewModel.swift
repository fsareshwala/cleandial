import Contacts
import Observation
import PhoneNumberKit

@MainActor
@Observable
final class ContactListViewModel {
  var validContacts: [Contact] = []
  var countryCodeItems: [CountryCodeItem] = []
  var duplicateGroups: [DuplicateGroup] = []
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
  private var allUniqueDeviceContactsCache: [CNContact] = []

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

  // MARK: - Derived Duplicate State

  var needsReviewDuplicateGroups: [DuplicateGroup] {
    duplicateGroups.filter { $0.needsReview }
  }

  var readyDuplicateGroups: [DuplicateGroup] {
    duplicateGroups.filter { $0.isReadyToMerge }
  }

  var selectedDuplicateGroupCount: Int {
    var count = 0
    for group in duplicateGroups {
      if group.isChecked {
        count += 1
      }
    }

    return count
  }

  var allReadyDuplicateGroupsSelected: Bool {
    let readyGroups = readyDuplicateGroups
    guard !readyGroups.isEmpty else {
      return false
    }

    let checkedReady = readyGroups.filter { $0.isChecked }.count
    if checkedReady == readyGroups.count {
      return true
    } else {
      return false
    }
  }

  var addressBookHealth: AddressBookHealth {
    let phoneRowCount = validContacts.count + countryCodeItems.count + invalidContacts.count
    let totalCount = max(phoneRowCount, allUniqueDeviceContactsCache.count)
    return AddressBookHealth(
      totalContacts: totalCount,
      pendingFormatCount: pendingFormatCount,
      missingCountryCodeCount: countryCodeItems.count,
      duplicateGroupCount: duplicateGroups.count,
      invalidCount: invalidContacts.count
    )
  }

  func count(for category: CleanupCategory) -> Int {
    switch category {
    case .formatNumbers:
      return pendingFormatCount
    case .countryCodes:
      return countryCodeItems.count
    case .duplicates:
      return duplicateGroups.count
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

  func anyDuplicateGroups() -> Bool {
    if duplicateGroups.isEmpty {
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
    reevaluateCachedCountryCodesAndDuplicates()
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
    reevaluateCachedCountryCodesAndDuplicates()
  }

  // MARK: - Duplicate Selection & Merge Actions

  func toggleDuplicateGroupSelection(for groupID: String) {
    guard let index = duplicateGroups.firstIndex(where: { $0.id == groupID }) else {
      return
    }

    duplicateGroups[index].isChecked.toggle()
  }

  func setAllReadyDuplicateGroupsChecked(_ isChecked: Bool) {
    for index in duplicateGroups.indices {
      if duplicateGroups[index].isReadyToMerge {
        duplicateGroups[index].isChecked = isChecked
      }
    }
  }

  func mergeSelectedDuplicates() async {
    let selectedGroups = duplicateGroups.filter { $0.isChecked }
    guard !selectedGroups.isEmpty else {
      return
    }

    let operations = selectedGroups.map(\.mergeOperation)
    await contactStore.mergeDuplicateGroups(operations)
    analytics.log(.mergeDuplicates(groupCount: operations.count))
    await getContacts()
  }

  func mergeSingleDuplicateGroup(id groupID: String) async {
    guard let group = duplicateGroups.first(where: { $0.id == groupID }) else {
      return
    }

    await contactStore.mergeDuplicateGroups([group.mergeOperation])
    analytics.log(.mergeDuplicates(groupCount: 1))
    await getContacts()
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
    duplicateGroups = []
    invalidContacts = []
    nonExplicitContactsCache = []
    allUniqueDeviceContactsCache = []

    var allStreamedPhoneContacts: [Contact] = []
    var explicitInvalidContacts: [Contact] = []
    var pendingNonExplicit: [Contact] = []
    var uniqueDeviceContacts: [CNContact] = []
    var seenDeviceContactIDs: Set<String> = []

    var recordBatch: [StreamedContactRecord] = []
    for await record in contactStore.fetchContactRecords() {
      recordBatch.append(record)
      if recordBatch.count >= batchSize {
        ingestStreamedRecordBatch(
          recordBatch,
          allStreamedPhones: &allStreamedPhoneContacts,
          explicitInvalid: &explicitInvalidContacts,
          nonExplicit: &pendingNonExplicit,
          uniqueDeviceContacts: &uniqueDeviceContacts,
          seenDeviceContactIDs: &seenDeviceContactIDs
        )
        recordBatch.removeAll(keepingCapacity: true)
      }
    }

    if !recordBatch.isEmpty {
      ingestStreamedRecordBatch(
        recordBatch,
        allStreamedPhones: &allStreamedPhoneContacts,
        explicitInvalid: &explicitInvalidContacts,
        nonExplicit: &pendingNonExplicit,
        uniqueDeviceContacts: &uniqueDeviceContacts,
        seenDeviceContactIDs: &seenDeviceContactIDs
      )
    }

    validContacts.sort { $0.name < $1.name }

    nonExplicitContactsCache = pendingNonExplicit
    allUniqueDeviceContactsCache = uniqueDeviceContacts
    let defaultRegion = defaultCountryRegionCode
    let pinnedRegions = pinnedCountryRegionCodes

    let (profile, resolvedItems, unresolvedInvalids, detectedDuplicates) = await Task.detached(
      priority: .userInitiated
    ) {
      let builtProfile = AddressBookCountryProfile.build(from: allStreamedPhoneContacts)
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

      let groups = DuplicateDetector.detectGroups(
        from: uniqueDeviceContacts,
        defaultRegionCode: defaultRegion,
        pinnedRegionCodes: pinnedRegions,
        countryProfile: builtProfile
      )

      return (builtProfile, items, invalids, groups)
    }.value

    countryProfile = profile
    countryCodeItems = resolvedItems.sorted { $0.contact.name < $1.contact.name }
    duplicateGroups = detectedDuplicates

    var combinedInvalid = explicitInvalidContacts + unresolvedInvalids
    combinedInvalid.sort { $0.name < $1.name }
    invalidContacts = combinedInvalid
  }

  private func ingestStreamedRecordBatch(
    _ batch: [StreamedContactRecord],
    allStreamedPhones: inout [Contact],
    explicitInvalid: inout [Contact],
    nonExplicit: inout [Contact],
    uniqueDeviceContacts: inout [CNContact],
    seenDeviceContactIDs: inout Set<String>
  ) {
    for record in batch {
      switch record {
      case .phoneEntry(let contact):
        let contactID = contact.deviceContact.identifier
        if !seenDeviceContactIDs.contains(contactID) {
          seenDeviceContactIDs.insert(contactID)
          uniqueDeviceContacts.append(contact.deviceContact)
        }

        allStreamedPhones.append(contact)
        if contact.hasExplicitCountryCode {
          if contact.hasValidPhoneNumber {
            validContacts.append(contact)
          } else {
            explicitInvalid.append(contact)
          }
        } else {
          nonExplicit.append(contact)
        }
      case .phonelessContact(let deviceContact):
        if !seenDeviceContactIDs.contains(deviceContact.identifier) {
          seenDeviceContactIDs.insert(deviceContact.identifier)
          uniqueDeviceContacts.append(deviceContact)
        }
      }
    }
  }

  private func reevaluateCachedCountryCodesAndDuplicates() {
    var overridesByID: [UUID: (candidate: CountryCodeCandidate, isChecked: Bool)] = [:]
    for item in countryCodeItems {
      if item.isUserOverridden {
        overridesByID[item.id] = (item.selectedCandidate, item.isChecked)
      }
    }

    var duplicateChecksByID: [String: Bool] = [:]
    for group in duplicateGroups {
      duplicateChecksByID[group.id] = group.isChecked
    }

    if !nonExplicitContactsCache.isEmpty {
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

    if allUniqueDeviceContactsCache.count >= 2 {
      var refreshedGroups = DuplicateDetector.detectGroups(
        from: allUniqueDeviceContactsCache,
        defaultRegionCode: defaultCountryRegionCode,
        pinnedRegionCodes: pinnedCountryRegionCodes,
        countryProfile: countryProfile
      )
      for index in refreshedGroups.indices {
        if let previousCheck = duplicateChecksByID[refreshedGroups[index].id] {
          refreshedGroups[index].isChecked = previousCheck
        }
      }

      duplicateGroups = refreshedGroups
    }
  }
}
