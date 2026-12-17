import Contacts
import Foundation
import Observation

private final class FetchWaiterCancellationToken: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  func markCancelledOnce() -> Bool {
    return lock.withLock {
      if cancelled {
        return false
      }

      cancelled = true
      return true
    }
  }

  var isCancelled: Bool {
    return lock.withLock {
      return cancelled
    }
  }
}

private final class FetchLoopSession: @unchecked Sendable {
  private let lock = NSLock()
  let task: Task<Void, Never>
  private var uncancelledWaiters = 0
  private var cancelled = false

  init(task: Task<Void, Never>) {
    self.task = task
  }

  var isCancelled: Bool {
    return lock.withLock {
      if cancelled || task.isCancelled {
        return true
      } else {
        return false
      }
    }
  }

  func tryAddWaiter() -> Bool {
    return lock.withLock {
      if cancelled || task.isCancelled {
        return false
      }

      uncancelledWaiters += 1
      return true
    }
  }

  func removeCompletedWaiter() {
    lock.withLock {
      if uncancelledWaiters > 0 {
        uncancelledWaiters -= 1
      }
    }
  }

  func cancelWaiter() {
    let shouldCancelTask = lock.withLock { () -> Bool in
      if uncancelledWaiters > 0 {
        uncancelledWaiters -= 1
      }

      if uncancelledWaiters == 0 && !cancelled {
        cancelled = true
        return true
      }

      return false
    }

    if shouldCancelTask {
      task.cancel()
    }
  }
}

@MainActor
@Observable
final class ContactListViewModel {
  var validContacts: [Contact] = []
  var countryCodeItems: [CountryCodeItem] = []
  var duplicateGroups: [DuplicateGroup] = []
  var invalidContacts: [Contact] = []
  var cardPolishItems: [CardPolishItem] = []
  var selectedCategory: CleanupCategory = .formatNumbers
  var searchText: String = ""
  var operationErrorMessage: String?
  private(set) var availableContainers: [ContactAccountContainer] = []
  private(set) var selectedContainerID: String?
  private(set) var activeIgnoredItems: [IgnoredCleanupItem] = []
  private(set) var undoStack: [CleanupUndoEntry] = []
  var latestUndoBannerTitle: String?
  private(set) var defaultCountryRegionCode: String
  private(set) var pinnedCountryRegionCodes: [String]
  private(set) var countryProfile: AddressBookCountryProfile = .empty
  private(set) var isLoading = false
  private(set) var hasCompletedInitialLoad = false

  private let contactStore: any ContactStoreProviding
  private let analytics: any AnalyticsLogging
  private let preferences: CountryCodePreferences
  private let ignoredStore: IgnoredSuggestionsStore
  private var ignoredDigests: Set<String>
  private var precomputedInvalidItemsByID: [String: InvalidNumberItem] = [:]
  private var streamedTotalPhoneCount = 0
  private var hasStartedInitialLoad = false
  private var isFetchingContacts = false
  private var pendingReloadAfterFetch = false
  private var activeFetchSession: FetchLoopSession?
  private var reevaluationTask: Task<Void, Never>?
  private let batchSize: Int
  private var allValidContactsCache: [Contact] = []
  private var explicitInvalidContactsCache: [Contact] = []
  private var nonExplicitContactsCache: [Contact] = []
  private var allUniqueDeviceContactsCache: [CNContact] = []

  private struct SavedPhoneCheck: Sendable {
    let rawPhoneNumber: String
    let isChecked: Bool
  }

  private struct SavedCountryOverride: Sendable {
    let rawPhoneNumber: String
    let candidate: CountryCodeCandidate
    let isChecked: Bool
  }

  private struct SavedDuplicateCheck: Sendable {
    let isChecked: Bool
    let wasNeedsReview: Bool
  }

  private struct SavedCardCheck: Sendable {
    let signature: String
    let isChecked: Bool
    let wasNeedsReview: Bool
  }

  // Preserves explicit user checkbox toggles and manual country overrides across foreground refreshes
  // and candidate country pool changes, keyed by deterministic Contact.id / DuplicateGroup.id and
  // validated against the raw phone string so external edits never reuse stale parsed numbers.
  private var userFormatChecksByID: [String: SavedPhoneCheck] = [:]
  private var userCountryChecksByID: [String: SavedPhoneCheck] = [:]
  private var manualCountryOverridesByID: [String: SavedCountryOverride] = [:]
  private var userDuplicateChecksByID: [String: SavedDuplicateCheck] = [:]
  private var duplicateCustomizationsByID: [String: DuplicateMergeCustomization] = [:]
  private var userCardPolishChecksByID: [String: SavedCardCheck] = [:]

  init(
    contactStore: any ContactStoreProviding = ContactStoreService.shared,
    analytics: any AnalyticsLogging = FirebaseAnalyticsLogger.shared,
    preferences: CountryCodePreferences = CountryCodePreferences(),
    ignoredStore: IgnoredSuggestionsStore = IgnoredSuggestionsStore(),
    batchSize: Int = 50,
    loadOnInit: Bool = false
  ) {
    self.contactStore = contactStore
    self.analytics = analytics
    self.preferences = preferences
    self.ignoredStore = ignoredStore
    self.ignoredDigests = ignoredStore.loadDigests()
    self.batchSize = batchSize
    let loadedDefault = preferences.loadDefaultRegionCode()
    self.defaultCountryRegionCode = loadedDefault
    self.pinnedCountryRegionCodes = preferences.loadPinnedRegionCodes().filter {
      $0 != loadedDefault
    }

    if loadOnInit {
      self.hasStartedInitialLoad = true
      Task {
        await getContacts()
      }
    }
  }

  // MARK: - Search & Container State

  var isSearchActive: Bool {
    if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return false
    } else {
      return true
    }
  }

  var canUndo: Bool {
    if undoStack.isEmpty {
      return false
    } else {
      return true
    }
  }

  var totalStoredIgnoredCount: Int {
    ignoredDigests.count
  }

  func ignoredItemsCount(for category: CleanupCategory) -> Int {
    return activeIgnoredItems.filter { $0.category == category }.count
  }

  func setSelectedContainerID(_ containerID: String?) {
    guard selectedContainerID != containerID else {
      return
    }

    selectedContainerID = containerID
    let isFiltered: Bool
    if containerID != nil {
      isFiltered = true
    } else {
      isFiltered = false
    }

    analytics.log(.filterContainer(isFiltered: isFiltered))
    Task {
      await getContacts()
    }
  }

  // MARK: - Derived Health & Formatting State

  var contactsNeedingFormatting: [Contact] {
    return validContacts.filter { contact in
      if !contact.needsFormatting() {
        return false
      }

      let digest = Self.makeIgnoreDigest(
        category: .formatNumbers,
        targetID: contact.id,
        signature: contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        return false
      } else {
        return true
      }
    }
  }

  var filteredContactsNeedingFormatting: [Contact] {
    let base = contactsNeedingFormatting
    guard isSearchActive else {
      return base
    }

    return base.filter { contact in
      Self.matchesSearch(
        query: searchText,
        fields: [
          contact.name,
          contact.phoneNumber,
          contact.formatPhoneNumber(),
          contact.phoneNumberLabel,
        ]
      )
    }
  }

  var pendingFormatCount: Int {
    return contactsNeedingFormatting.count
  }

  var selectedFormatCount: Int {
    var count = 0
    for contact in contactsNeedingFormatting {
      if contact.isChecked {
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

  var filteredNeedsReviewCountryCodeItems: [CountryCodeItem] {
    let base = needsReviewCountryCodeItems
    guard isSearchActive else {
      return base
    }

    return base.filter { Self.countryItemMatchesSearch($0, query: searchText) }
  }

  var filteredReadyCountryCodeItems: [CountryCodeItem] {
    let base = readyCountryCodeItems
    guard isSearchActive else {
      return base
    }

    return base.filter { Self.countryItemMatchesSearch($0, query: searchText) }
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

  var filteredNeedsReviewDuplicateGroups: [DuplicateGroup] {
    let base = needsReviewDuplicateGroups
    guard isSearchActive else {
      return base
    }

    return base.filter { Self.duplicateGroupMatchesSearch($0, query: searchText) }
  }

  var filteredReadyDuplicateGroups: [DuplicateGroup] {
    let base = readyDuplicateGroups
    guard isSearchActive else {
      return base
    }

    return base.filter { Self.duplicateGroupMatchesSearch($0, query: searchText) }
  }

  // MARK: - Derived Invalid Number Smart Repair State

  var invalidNumberItems: [InvalidNumberItem] {
    return invalidContacts.map { contact in
      if let cached = precomputedInvalidItemsByID[contact.id],
        cached.contact.phoneNumber == contact.phoneNumber
      {
        return cached
      }

      return InvalidNumberAnalyzer.analyzeSingle(
        contact: contact,
        defaultRegionCode: defaultCountryRegionCode,
        pinnedRegionCodes: pinnedCountryRegionCodes,
        countryProfile: countryProfile
      )
    }
  }

  var filteredInvalidNumberItems: [InvalidNumberItem] {
    let base = invalidNumberItems
    guard isSearchActive else {
      return base
    }

    return base.filter { item in
      Self.matchesSearch(
        query: searchText,
        fields: [
          item.contact.name,
          item.contact.phoneNumber,
          item.contact.phoneNumberLabel,
          item.diagnosis,
          item.proposedPreview ?? "",
        ]
      )
    }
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
    let visiblePhoneRowCount =
      validContacts.count + countryCodeItems.count + invalidContacts.count
    let totalPhones = max(streamedTotalPhoneCount, visiblePhoneRowCount)
    return AddressBookHealth(
      totalContacts: totalPhones,
      totalContactCards: allUniqueDeviceContactsCache.count,
      pendingFormatCount: pendingFormatCount,
      missingCountryCodeCount: countryCodeItems.count,
      duplicateGroupCount: duplicateGroups.count,
      invalidCount: invalidContacts.count,
      cardPolishCount: cardPolishItems.count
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
    case .cardPolish:
      return cardPolishItems.count
    }
  }

  var readyCardPolishItems: [CardPolishItem] {
    cardPolishItems.filter { $0.isReadyToApply }
  }

  var needsReviewCardPolishItems: [CardPolishItem] {
    cardPolishItems.filter { $0.needsReview }
  }

  var filteredReadyCardPolishItems: [CardPolishItem] {
    let base = readyCardPolishItems
    guard isSearchActive else {
      return base
    }

    return base.filter { Self.cardPolishItemMatchesSearch($0, query: searchText) }
  }

  var filteredNeedsReviewCardPolishItems: [CardPolishItem] {
    let base = needsReviewCardPolishItems
    guard isSearchActive else {
      return base
    }

    return base.filter { Self.cardPolishItemMatchesSearch($0, query: searchText) }
  }

  var selectedCardPolishCount: Int {
    var count = 0
    for item in cardPolishItems {
      if item.isChecked {
        count += 1
      }
    }

    return count
  }

  var allReadyCardPolishItemsSelected: Bool {
    let ready = readyCardPolishItems
    guard !ready.isEmpty else {
      return false
    }

    let checkedCount = ready.filter(\.isChecked).count
    if checkedCount == ready.count {
      return true
    } else {
      return false
    }
  }

  func anyCardPolishItems() -> Bool {
    if cardPolishItems.isEmpty {
      return false
    } else {
      return true
    }
  }

  func anyContactNeedsFormatting() -> Bool {
    if contactsNeedingFormatting.isEmpty {
      return false
    } else {
      return true
    }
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

  func prepareContactForDetailView(_ contact: Contact) -> CNContact? {
    if let hydrated = contactStore.fetchContactForDetailView(from: contact.deviceContact) {
      analytics.log(.viewInvalidContactDetail)
      return hydrated
    }

    operationErrorMessage =
      "This contact was modified or deleted outside Clean Dial. Refreshing your contacts."
    Task {
      await getContacts()
    }
    return nil
  }

  // MARK: - Ignore / Keep As-Is Actions

  func ignoreFormatContact(_ contact: Contact) {
    let digest = Self.makeIgnoreDigest(
      category: .formatNumbers,
      targetID: contact.id,
      signature: contact.phoneNumber
    )
    ignoredDigests = ignoredStore.addDigest(digest)
    activeIgnoredItems.append(
      IgnoredCleanupItem(
        digest: digest,
        category: .formatNumbers,
        title: contact.name,
        subtitle: contact.phoneNumber
      )
    )
    analytics.log(.ignoreSuggestion(category: CleanupCategory.formatNumbers.rawValue))
  }

  func ignoreCountryCodeItem(_ item: CountryCodeItem) {
    let digest = Self.makeIgnoreDigest(
      category: .countryCodes,
      targetID: item.id,
      signature: item.contact.phoneNumber
    )
    ignoredDigests = ignoredStore.addDigest(digest)
    countryCodeItems.removeAll { $0.id == item.id }
    activeIgnoredItems.append(
      IgnoredCleanupItem(
        digest: digest,
        category: .countryCodes,
        title: item.contact.name,
        subtitle: item.contact.phoneNumber
      )
    )
    analytics.log(.ignoreSuggestion(category: CleanupCategory.countryCodes.rawValue))
  }

  func ignoreDuplicateGroup(_ group: DuplicateGroup) {
    let digest = Self.makeIgnoreDigest(
      category: .duplicates,
      targetID: group.id,
      signature: group.ignoreSignature
    )
    ignoredDigests = ignoredStore.addDigest(digest)
    duplicateGroups.removeAll { $0.id == group.id }
    activeIgnoredItems.append(
      IgnoredCleanupItem(
        digest: digest,
        category: .duplicates,
        title: group.mergedPreview.displayName,
        subtitle: "\(group.cardCount) cards • \(group.reason)"
      )
    )
    analytics.log(.ignoreSuggestion(category: CleanupCategory.duplicates.rawValue))
  }

  func ignoreInvalidItem(_ item: InvalidNumberItem) {
    let digest = Self.makeIgnoreDigest(
      category: .invalidContacts,
      targetID: item.id,
      signature: item.contact.phoneNumber
    )
    ignoredDigests = ignoredStore.addDigest(digest)
    invalidContacts.removeAll { $0.id == item.id }
    precomputedInvalidItemsByID.removeValue(forKey: item.id)
    activeIgnoredItems.append(
      IgnoredCleanupItem(
        digest: digest,
        category: .invalidContacts,
        title: item.contact.name,
        subtitle: item.contact.phoneNumber
      )
    )
    if item.repairAction == .keepShortCode {
      analytics.log(.repairInvalidContact(kind: InvalidRepairAction.keepShortCode.analyticsKind))
    } else {
      analytics.log(.ignoreSuggestion(category: CleanupCategory.invalidContacts.rawValue))
    }
  }

  func applyInvalidRepair(for itemID: String) async {
    guard let item = invalidNumberItems.first(where: { $0.id == itemID }),
      let action = item.repairAction
    else {
      return
    }

    if action == .keepShortCode {
      ignoreInvalidItem(item)
      return
    }

    guard let repairedMutable = InvalidNumberAnalyzer.makeRepairedContact(for: item) else {
      return
    }

    let originalContact = item.contact.deviceContact
    let result = await contactStore.saveModifiedContacts([repairedMutable])
    if result.succeededCount > 0 {
      pushUndoEntry(
        title: "Repaired \(item.contact.name)",
        detail: "\(item.contact.phoneNumber) → \(item.proposedPreview ?? "Updated")",
        operation: .restoreModifiedContacts([originalContact])
      )
      analytics.log(.repairInvalidContact(kind: action.analyticsKind))
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "invalid number")
    await reloadContactsAfterChange()
  }

  func ignoreCardPolishItem(_ item: CardPolishItem) {
    let digest = Self.makeIgnoreDigest(
      category: .cardPolish,
      targetID: item.id,
      signature: item.changeSignature
    )
    ignoredDigests = ignoredStore.addDigest(digest)
    cardPolishItems.removeAll { $0.id == item.id }
    activeIgnoredItems.append(
      IgnoredCleanupItem(
        digest: digest,
        category: .cardPolish,
        title: item.proposedDisplayName,
        subtitle: item.badgesSummary
      )
    )
    analytics.log(.ignoreSuggestion(category: CleanupCategory.cardPolish.rawValue))
  }

  func toggleCardPolishSelection(for itemID: String) {
    guard let index = cardPolishItems.firstIndex(where: { $0.id == itemID }) else {
      return
    }

    cardPolishItems[index].isChecked.toggle()
    userCardPolishChecksByID[itemID] = SavedCardCheck(
      signature: cardPolishItems[index].changeSignature,
      isChecked: cardPolishItems[index].isChecked,
      wasNeedsReview: cardPolishItems[index].needsReview
    )
  }

  func setAllReadyCardPolishChecked(_ isChecked: Bool) {
    for index in cardPolishItems.indices {
      if cardPolishItems[index].isReadyToApply {
        cardPolishItems[index].isChecked = isChecked
        userCardPolishChecksByID[cardPolishItems[index].id] = SavedCardCheck(
          signature: cardPolishItems[index].changeSignature,
          isChecked: isChecked,
          wasNeedsReview: false
        )
      } else if !isChecked && cardPolishItems[index].isChecked {
        cardPolishItems[index].isChecked = false
        userCardPolishChecksByID[cardPolishItems[index].id] = SavedCardCheck(
          signature: cardPolishItems[index].changeSignature,
          isChecked: false,
          wasNeedsReview: true
        )
      }
    }
  }

  func saveCardPolish() async {
    let selectedItems = cardPolishItems.filter(\.isChecked)
    guard !selectedItems.isEmpty else {
      return
    }

    let originalContacts = selectedItems.map(\.sourceContact)
    let mutables = selectedItems.map(\.updatedMutableContact)
    let result = await contactStore.saveModifiedContacts(mutables)
    if result.succeededCount > 0 {
      if result.failedCount == 0 {
        for item in selectedItems {
          userCardPolishChecksByID.removeValue(forKey: item.id)
        }
      }

      let cardWord: String
      if result.succeededCount == 1 {
        cardWord = "contact"
      } else {
        cardWord = "contacts"
      }

      pushUndoEntry(
        title: "Polished \(result.succeededCount) \(cardWord)",
        detail: "Reverts card field, label, and name changes",
        operation: .restoreModifiedContacts(originalContacts)
      )
      analytics.log(.polishCards(count: result.succeededCount))
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "contact")
    await reloadContactsAfterChange()
  }

  func restoreIgnoredSuggestion(digest: String) {
    ignoredDigests = ignoredStore.removeDigest(digest)
    activeIgnoredItems.removeAll { $0.digest == digest }
    Task {
      await getContacts()
    }
  }

  func restoreAllIgnoredSuggestions() {
    ignoredStore.clearAll()
    ignoredDigests = []
    activeIgnoredItems = []
    Task {
      await getContacts()
    }
  }

  // MARK: - Undo & vCard Backup Actions

  func undoLastAction() async {
    guard let latest = undoStack.first else {
      return
    }

    undoStack.removeFirst()
    latestUndoBannerTitle = nil
    let result = await contactStore.applyUndoOperation(latest.operation)
    if result.succeededCount > 0 {
      analytics.log(.undoCleanup)
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "undo change")
    await reloadContactsAfterChange()
  }

  func prepareVCardBackupDocument() async -> VCardBackupDocument? {
    let snapshotContacts = allUniqueDeviceContactsCache
    guard !snapshotContacts.isEmpty else {
      operationErrorMessage = "There are no contacts available to export."
      return nil
    }

    do {
      let data = try await Task.detached(priority: .userInitiated) {
        try VCardBackupExporter.makeVCardData(from: snapshotContacts)
      }.value
      analytics.log(.exportVCardBackup)
      return VCardBackupDocument(data: data)
    } catch {
      operationErrorMessage = "Could not build the vCard backup archive on-device."
      return nil
    }
  }

  private func pushUndoEntry(
    title: String,
    detail: String,
    operation: ContactUndoOperation
  ) {
    let entry = CleanupUndoEntry(
      title: title,
      detail: detail,
      operation: operation
    )
    undoStack.insert(entry, at: 0)
    if undoStack.count > 20 {
      undoStack.removeLast(undoStack.count - 20)
    }

    latestUndoBannerTitle = title
  }

  private static func uniqueDeviceContacts(from contacts: [Contact]) -> [CNContact] {
    var seen: Set<String> = []
    var unique: [CNContact] = []
    for contact in contacts {
      let id = contact.deviceContact.identifier
      if !seen.contains(id) {
        seen.insert(id)
        unique.append(contact.deviceContact)
      }
    }

    return unique
  }

  // MARK: - Formatting Selection Actions

  func toggleSelection(for contactID: String) {
    guard let index = validContacts.firstIndex(where: { $0.id == contactID }) else {
      return
    }

    validContacts[index].isChecked.toggle()
    userFormatChecksByID[contactID] = SavedPhoneCheck(
      rawPhoneNumber: validContacts[index].phoneNumber,
      isChecked: validContacts[index].isChecked
    )
  }

  func setAllPendingContactsChecked(_ isChecked: Bool) {
    let activeIDs = Set(contactsNeedingFormatting.map(\.id))
    for index in validContacts.indices {
      if activeIDs.contains(validContacts[index].id) {
        validContacts[index].isChecked = isChecked
        userFormatChecksByID[validContacts[index].id] = SavedPhoneCheck(
          rawPhoneNumber: validContacts[index].phoneNumber,
          isChecked: isChecked
        )
      }
    }
  }

  // MARK: - Country Code Selection & Override Actions

  func toggleCountryCodeSelection(for itemID: String) {
    guard let index = countryCodeItems.firstIndex(where: { $0.id == itemID }) else {
      return
    }

    // Ambiguous Needs Review numbers require selecting an explicit country before checking.
    guard countryCodeItems[index].isReadyToApply || countryCodeItems[index].isChecked else {
      return
    }

    countryCodeItems[index].isChecked.toggle()
    let newState = countryCodeItems[index].isChecked
    let rawPhone = countryCodeItems[index].contact.phoneNumber
    userCountryChecksByID[itemID] = SavedPhoneCheck(
      rawPhoneNumber: rawPhone,
      isChecked: newState
    )
    if countryCodeItems[index].isUserOverridden {
      manualCountryOverridesByID[itemID] = SavedCountryOverride(
        rawPhoneNumber: rawPhone,
        candidate: countryCodeItems[index].selectedCandidate,
        isChecked: newState
      )
    }
  }

  func setAllReadyCountryCodesChecked(_ isChecked: Bool) {
    for index in countryCodeItems.indices {
      let itemID = countryCodeItems[index].id
      let rawPhone = countryCodeItems[index].contact.phoneNumber
      if countryCodeItems[index].isReadyToApply {
        countryCodeItems[index].isChecked = isChecked
        userCountryChecksByID[itemID] = SavedPhoneCheck(
          rawPhoneNumber: rawPhone,
          isChecked: isChecked
        )
        if countryCodeItems[index].isUserOverridden {
          manualCountryOverridesByID[itemID] = SavedCountryOverride(
            rawPhoneNumber: rawPhone,
            candidate: countryCodeItems[index].selectedCandidate,
            isChecked: isChecked
          )
        }
      } else if !isChecked && countryCodeItems[index].isChecked {
        countryCodeItems[index].isChecked = false
        userCountryChecksByID[itemID] = SavedPhoneCheck(
          rawPhoneNumber: rawPhone,
          isChecked: false
        )
      }
    }
  }

  func selectCountryCode(_ regionCode: String, for itemID: String) {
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
      let countryName = CountryCatalog.localizedName(for: upper)
      operationErrorMessage = "This phone number isn't valid for \(countryName)."
      return
    }

    let rawPhone = countryCodeItems[index].contact.phoneNumber
    countryCodeItems[index].isUserOverridden = true
    countryCodeItems[index].isChecked = true
    manualCountryOverridesByID[itemID] = SavedCountryOverride(
      rawPhoneNumber: rawPhone,
      candidate: countryCodeItems[index].selectedCandidate,
      isChecked: true
    )
    userCountryChecksByID[itemID] = SavedPhoneCheck(
      rawPhoneNumber: rawPhone,
      isChecked: true
    )
    analytics.log(.countryCodeOverridden)
  }

  func setDefaultCountryRegionCode(_ regionCode: String) {
    let normalized = CountryCatalog.normalizedDefaultRegionCode(from: regionCode)
    guard normalized != defaultCountryRegionCode else {
      return
    }

    defaultCountryRegionCode = normalized
    preferences.saveDefaultRegionCode(normalized)
    if let pinnedIdx = pinnedCountryRegionCodes.firstIndex(of: normalized) {
      pinnedCountryRegionCodes.remove(at: pinnedIdx)
      preferences.savePinnedRegionCodes(pinnedCountryRegionCodes)
    }

    analytics.log(.defaultCountrySelected(regionCode: normalized))
    scheduleCachedCountryCodesAndDuplicatesReevaluation()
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
    scheduleCachedCountryCodesAndDuplicatesReevaluation()
  }

  // MARK: - Duplicate Selection & Merge Actions

  func toggleDuplicateGroupSelection(for groupID: String) {
    guard let index = duplicateGroups.firstIndex(where: { $0.id == groupID }) else {
      return
    }

    duplicateGroups[index].isChecked.toggle()
    userDuplicateChecksByID[groupID] = SavedDuplicateCheck(
      isChecked: duplicateGroups[index].isChecked,
      wasNeedsReview: duplicateGroups[index].needsReview
    )
  }

  func setAllReadyDuplicateGroupsChecked(_ isChecked: Bool) {
    for index in duplicateGroups.indices {
      if duplicateGroups[index].isReadyToMerge {
        duplicateGroups[index].isChecked = isChecked
        userDuplicateChecksByID[duplicateGroups[index].id] = SavedDuplicateCheck(
          isChecked: isChecked,
          wasNeedsReview: false
        )
      } else if !isChecked && duplicateGroups[index].isChecked {
        duplicateGroups[index].isChecked = false
        userDuplicateChecksByID[duplicateGroups[index].id] = SavedDuplicateCheck(
          isChecked: false,
          wasNeedsReview: true
        )
      }
    }
  }

  func updateDuplicateGroupCustomization(
    _ customization: DuplicateMergeCustomization,
    for groupID: String
  ) {
    guard let index = duplicateGroups.firstIndex(where: { $0.id == groupID }) else {
      return
    }

    if customization.isDefault {
      duplicateCustomizationsByID.removeValue(forKey: groupID)
    } else {
      duplicateCustomizationsByID[groupID] = customization
    }

    duplicateGroups[index] = ContactMerger.rebuildDuplicateGroup(
      duplicateGroups[index],
      with: customization,
      defaultRegionCode: defaultCountryRegionCode,
      pinnedRegionCodes: pinnedCountryRegionCodes,
      countryProfile: countryProfile
    )
  }

  func mergeSelectedDuplicates() async {
    let selectedGroups = duplicateGroups.filter { $0.isChecked }
    guard !selectedGroups.isEmpty else {
      return
    }

    await executeDuplicateMergeGroups(selectedGroups)
  }

  func mergeSingleDuplicateGroup(id groupID: String) async {
    guard let group = duplicateGroups.first(where: { $0.id == groupID }) else {
      return
    }

    await executeDuplicateMergeGroups([group])
  }

  private func executeDuplicateMergeGroups(_ groupsToMerge: [DuplicateGroup]) async {
    var undoSnapshots: [MergeGroupUndoSnapshot] = []
    for group in groupsToMerge {
      let survivorID = group.mergeOperation.survivorIdentifier
      guard let survivor = group.sourceContacts.first(where: { $0.identifier == survivorID }) else {
        continue
      }

      let absorbed = group.sourceContacts.filter { $0.identifier != survivorID }
      let absorbedSnapshots = await contactStore.captureDeletedSnapshots(for: absorbed)
      let hadPhoto: Bool
      if survivor.isKeyAvailable(CNContactImageDataAvailableKey) && survivor.imageDataAvailable {
        hadPhoto = true
      } else if survivor.isKeyAvailable(CNContactImageDataKey) && survivor.imageData != nil {
        hadPhoto = true
      } else if survivor.isKeyAvailable(CNContactThumbnailImageDataKey)
        && survivor.thumbnailImageData != nil
      {
        hadPhoto = true
      } else {
        hadPhoto = false
      }

      let donatedPhoto: Bool
      if group.mergeOperation.photoDonorIdentifier != nil {
        donatedPhoto = true
      } else {
        donatedPhoto = false
      }

      undoSnapshots.append(
        MergeGroupUndoSnapshot(
          originalSurvivor: survivor,
          survivorOriginallyHadPhoto: hadPhoto,
          photoWasDonated: donatedPhoto,
          absorbedSnapshots: absorbedSnapshots
        )
      )
    }

    let operations = groupsToMerge.map(\.mergeOperation)
    let result = await contactStore.mergeDuplicateGroups(operations)
    if result.succeededCount > 0 {
      if result.failedCount == 0 {
        for group in groupsToMerge {
          userDuplicateChecksByID.removeValue(forKey: group.id)
          duplicateCustomizationsByID.removeValue(forKey: group.id)
        }
      }

      if !undoSnapshots.isEmpty {
        let groupWord: String
        if result.succeededCount == 1 {
          groupWord = "duplicate group"
        } else {
          groupWord = "duplicate groups"
        }

        pushUndoEntry(
          title: "Merged \(result.succeededCount) \(groupWord)",
          detail: "Restores original primary and merged cards",
          operation: .revertDuplicateMerges(undoSnapshots)
        )
      }

      analytics.log(.mergeDuplicates(groupCount: result.succeededCount))
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "duplicate group")
    await reloadContactsAfterChange()
  }

  // MARK: - Contact Loading & Saving

  func saveContacts() async {
    guard anyContactNeedsFormatting() else {
      return
    }

    let contactsToFormat = contactsNeedingFormatting.filter { $0.isChecked }

    guard !contactsToFormat.isEmpty else {
      return
    }

    let originals = Self.uniqueDeviceContacts(from: contactsToFormat)
    let result = await contactStore.saveFormattedContacts(contactsToFormat)
    if result.succeededCount > 0 {
      if result.failedCount == 0 {
        for contact in contactsToFormat {
          userFormatChecksByID.removeValue(forKey: contact.id)
        }
      }

      let numWord: String
      if result.succeededCount == 1 {
        numWord = "number"
      } else {
        numWord = "numbers"
      }

      pushUndoEntry(
        title: "Formatted \(result.succeededCount) \(numWord)",
        detail: "Restores previous unformatted phone strings",
        operation: .restoreModifiedContacts(originals)
      )
      analytics.log(.formatTypeSaved)
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "phone number")
    await reloadContactsAfterChange()
  }

  func saveCountryCodes() async {
    let checkedItems = countryCodeItems.filter { $0.isChecked }
    guard !checkedItems.isEmpty else {
      return
    }

    let originals = Self.uniqueDeviceContacts(from: checkedItems.map(\.contact))
    let updates = checkedItems.map { item in
      PhoneNumberUpdate(
        contact: item.contact,
        replacementPhoneNumber: item.formattedReplacement()
      )
    }

    let result = await contactStore.savePhoneNumberUpdates(updates)
    if result.succeededCount > 0 {
      if result.failedCount == 0 {
        for item in checkedItems {
          manualCountryOverridesByID.removeValue(forKey: item.id)
          userCountryChecksByID.removeValue(forKey: item.id)
        }
      }

      let numWord: String
      if result.succeededCount == 1 {
        numWord = "number"
      } else {
        numWord = "numbers"
      }

      pushUndoEntry(
        title: "Added country codes to \(result.succeededCount) \(numWord)",
        detail: "Restores original phone numbers without country codes",
        operation: .restoreModifiedContacts(originals)
      )
      analytics.log(.addCountryCodes(count: result.succeededCount))
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "phone number")
    await reloadContactsAfterChange()
  }

  private func recordSaveErrorIfNeeded(result: SaveOperationResult, itemLabel: String) {
    guard result.failedCount > 0 else {
      return
    }

    let pluralSuffix: String
    if result.failedCount == 1 {
      pluralSuffix = ""
    } else {
      pluralSuffix = "s"
    }

    operationErrorMessage =
      "\(result.failedCount) \(itemLabel)\(pluralSuffix) could not be saved (for example, contacts stored in a read-only account)."
  }

  func reloadContactsAfterChange() async {
    if let existingSession = activeFetchSession, !existingSession.isCancelled {
      pendingReloadAfterFetch = true
    }

    await startOrJoinFetchLoop()
  }

  func loadInitialContactsIfNeeded() async {
    guard !hasStartedInitialLoad && !hasCompletedInitialLoad else {
      return
    }

    hasStartedInitialLoad = true
    await getContacts()
    if !hasCompletedInitialLoad {
      hasStartedInitialLoad = false
    }
  }

  func getContacts() async {
    await startOrJoinFetchLoop()
  }

  private func startOrJoinFetchLoop() async {
    while !Task.isCancelled {
      if let windingDown = activeFetchSession, windingDown.isCancelled {
        await windingDown.task.value
        continue
      }

      let session: FetchLoopSession
      if let existingSession = activeFetchSession {
        if !existingSession.tryAddWaiter() {
          await existingSession.task.value
          continue
        }

        session = existingSession
      } else {
        reevaluationTask?.cancel()
        isFetchingContacts = true
        isLoading = true

        let createdTask = Task { @MainActor in
          repeat {
            pendingReloadAfterFetch = false
            await executeSingleFetchPass()
          } while pendingReloadAfterFetch && !Task.isCancelled

          if Task.isCancelled {
            pendingReloadAfterFetch = false
          }

          activeFetchSession = nil
          isFetchingContacts = false
          isLoading = false
        }
        let createdSession = FetchLoopSession(task: createdTask)
        _ = createdSession.tryAddWaiter()
        activeFetchSession = createdSession
        session = createdSession
      }

      let waiterToken = FetchWaiterCancellationToken()

      await withTaskCancellationHandler {
        await session.task.value
      } onCancel: {
        if waiterToken.markCancelledOnce() {
          session.cancelWaiter()
        }
      }

      if !waiterToken.isCancelled {
        session.removeCompletedWaiter()
      }

      if session.isCancelled && !Task.isCancelled {
        continue
      }

      break
    }
  }

  private func executeSingleFetchPass() async {
    switch contactStore.authorizationStatus() {
    case .authorized, .limited:
      await fetchContacts()
    case .notDetermined:
      if await requestAuthorization() {
        await fetchContacts()
      } else {
        clearLoadedContactsState()
        hasCompletedInitialLoad = true
      }
    case .restricted, .denied:
      clearLoadedContactsState()
      hasCompletedInitialLoad = true
    @unknown default:
      clearLoadedContactsState()
      hasCompletedInitialLoad = true
    }
  }

  private func clearLoadedContactsState() {
    validContacts = []
    countryCodeItems = []
    duplicateGroups = []
    invalidContacts = []
    cardPolishItems = []
    availableContainers = []
    activeIgnoredItems = []
    precomputedInvalidItemsByID = [:]
    streamedTotalPhoneCount = 0
    allValidContactsCache = []
    explicitInvalidContactsCache = []
    nonExplicitContactsCache = []
    allUniqueDeviceContactsCache = []
    countryProfile = .empty
    userFormatChecksByID = [:]
    userCountryChecksByID = [:]
    manualCountryOverridesByID = [:]
    userDuplicateChecksByID = [:]
    duplicateCustomizationsByID = [:]
    userCardPolishChecksByID = [:]
    undoStack = []
    latestUndoBannerTitle = nil
  }

  private func requestAuthorization() async -> Bool {
    do {
      return try await contactStore.requestAccess()
    } catch {
      let nsError = error as NSError
      print("Error requesting contact access (\(nsError.domain) code \(nsError.code))")
      return false
    }
  }

  private func fetchContacts() async {
    let streamProgressively = !hasCompletedInitialLoad
    if streamProgressively {
      validContacts = []
      countryCodeItems = []
      duplicateGroups = []
      invalidContacts = []
      cardPolishItems = []
      nonExplicitContactsCache = []
      allUniqueDeviceContactsCache = []
    }

    var stagedValidContacts: [Contact] = []
    var allStreamedPhoneContacts: [Contact] = []
    var explicitInvalidContacts: [Contact] = []
    var pendingNonExplicit: [Contact] = []
    var uniqueDeviceContacts: [CNContact] = []
    var seenDeviceContactIDs: Set<String> = []

    let containerFilter = selectedContainerID
    let recordStream: AsyncStream<StreamedContactRecord>
    if let containerFilter {
      recordStream = contactStore.fetchContactRecords(inContainer: containerFilter)
    } else {
      recordStream = contactStore.fetchContactRecords()
    }

    var recordBatch: [StreamedContactRecord] = []
    for await record in recordStream {
      if Task.isCancelled {
        if streamProgressively {
          validContacts = []
        }

        return
      }

      recordBatch.append(record)
      if recordBatch.count >= batchSize {
        ingestStreamedRecordBatch(
          recordBatch,
          stagedValid: &stagedValidContacts,
          streamProgressively: streamProgressively,
          allStreamedPhones: &allStreamedPhoneContacts,
          explicitInvalid: &explicitInvalidContacts,
          nonExplicit: &pendingNonExplicit,
          uniqueDeviceContacts: &uniqueDeviceContacts,
          seenDeviceContactIDs: &seenDeviceContactIDs
        )
        recordBatch.removeAll(keepingCapacity: true)
      }
    }

    guard !Task.isCancelled else {
      if streamProgressively {
        validContacts = []
      }

      return
    }

    if !recordBatch.isEmpty {
      ingestStreamedRecordBatch(
        recordBatch,
        stagedValid: &stagedValidContacts,
        streamProgressively: streamProgressively,
        allStreamedPhones: &allStreamedPhoneContacts,
        explicitInvalid: &explicitInvalidContacts,
        nonExplicit: &pendingNonExplicit,
        uniqueDeviceContacts: &uniqueDeviceContacts,
        seenDeviceContactIDs: &seenDeviceContactIDs
      )
    }

    stagedValidContacts.sort(by: Self.localeNameOrder)

    var resolvedProfile: AddressBookCountryProfile = .empty
    var resolvedItems: [CountryCodeItem] = []
    var unresolvedInvalids: [Contact] = []
    var analyzedInvalidsResult: [InvalidNumberItem] = []
    var detectedDuplicates: [DuplicateGroup] = []
    var detectedPolish: [CardPolishItem] = []
    var fetchedContainers: [ContactAccountContainer] = []

    while true {
      let defaultRegion = defaultCountryRegionCode
      let pinnedRegions = pinnedCountryRegionCodes
      let savedOverrides = manualCountryOverridesByID
      let savedCountryChecks = userCountryChecksByID
      let savedDuplicateChecks = userDuplicateChecksByID
      let savedDuplicateCustomizations = duplicateCustomizationsByID
      let savedPolishChecks = userCardPolishChecksByID
      let storeRef = contactStore

      let resolutionTask = Task.detached(priority: .userInitiated) {
        () -> (
          AddressBookCountryProfile,
          [CountryCodeItem],
          [Contact],
          [InvalidNumberItem],
          [DuplicateGroup],
          [CardPolishItem],
          [ContactAccountContainer]
        )? in
        if Task.isCancelled {
          return nil
        }

        let containers = storeRef.fetchContainers()
        let builtProfile = AddressBookCountryProfile.build(
          from: allStreamedPhoneContacts,
          additionalDeviceContacts: uniqueDeviceContacts
        )
        let (items, invalids) = Self.resolveCountryCodeItems(
          from: pendingNonExplicit,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: builtProfile,
          manualOverridesByID: savedOverrides,
          userChecksByID: savedCountryChecks
        )

        if Task.isCancelled {
          return nil
        }

        var groups = DuplicateDetector.detectGroups(
          from: uniqueDeviceContacts,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile
        )
        Self.applySavedDuplicateCustomizationsAndChecks(
          customizations: savedDuplicateCustomizations,
          savedChecks: savedDuplicateChecks,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile,
          to: &groups
        )

        var polish = CardPolishEngine.detectItems(
          from: uniqueDeviceContacts,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile
        )
        Self.applySavedCardPolishChecks(savedPolishChecks, to: &polish)

        let combinedRawInvalids = explicitInvalidContacts + invalids
        let analyzedInvalids = InvalidNumberAnalyzer.analyze(
          contacts: combinedRawInvalids,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile
        )

        if Task.isCancelled {
          return nil
        }

        return (builtProfile, items, invalids, analyzedInvalids, groups, polish, containers)
      }

      let outcome = await withTaskCancellationHandler {
        await resolutionTask.value
      } onCancel: {
        resolutionTask.cancel()
      }

      guard !Task.isCancelled,
        let (profile, items, invalids, analyzedInvalids, duplicates, polish, containers) = outcome
      else {
        if streamProgressively {
          validContacts = []
        }

        return
      }

      if defaultCountryRegionCode != defaultRegion || pinnedCountryRegionCodes != pinnedRegions {
        continue
      }

      resolvedProfile = profile
      resolvedItems = items
      unresolvedInvalids = invalids
      analyzedInvalidsResult = analyzedInvalids
      detectedDuplicates = duplicates
      detectedPolish = polish
      fetchedContainers = containers
      break
    }

    availableContainers = fetchedContainers
    if let selectedID = selectedContainerID,
      !fetchedContainers.isEmpty,
      !fetchedContainers.contains(where: { $0.id == selectedID })
    {
      selectedContainerID = nil
    }

    applyLiveFormatChecks(to: &stagedValidContacts)
    applyLiveCountryOverridesAndChecks(
      to: &resolvedItems,
      unresolvedInvalids: &unresolvedInvalids
    )
    Self.applySavedDuplicateCustomizationsAndChecks(
      customizations: duplicateCustomizationsByID,
      savedChecks: userDuplicateChecksByID,
      defaultRegionCode: defaultCountryRegionCode,
      pinnedRegionCodes: pinnedCountryRegionCodes,
      countryProfile: resolvedProfile,
      to: &detectedDuplicates
    )

    Self.applySavedCardPolishChecks(userCardPolishChecksByID, to: &detectedPolish)

    allValidContactsCache = stagedValidContacts
    explicitInvalidContactsCache = explicitInvalidContacts
    nonExplicitContactsCache = pendingNonExplicit
    allUniqueDeviceContactsCache = uniqueDeviceContacts
    streamedTotalPhoneCount = allStreamedPhoneContacts.count
    countryProfile = resolvedProfile

    var combinedInvalid = explicitInvalidContacts + unresolvedInvalids
    combinedInvalid.sort(by: Self.localeNameOrder)
    var precomputedMap: [String: InvalidNumberItem] = [:]
    for analyzed in analyzedInvalidsResult {
      precomputedMap[analyzed.id] = analyzed
    }

    publishFilteredResults(
      stagedValid: stagedValidContacts,
      countryItems: resolvedItems,
      duplicates: detectedDuplicates,
      invalids: combinedInvalid,
      precomputedInvalidMap: precomputedMap,
      polishItems: detectedPolish
    )
    pruneSavedUserSelections(
      validContacts: stagedValidContacts,
      nonExplicitContacts: pendingNonExplicit,
      duplicateGroups: detectedDuplicates,
      polishItems: detectedPolish
    )
    hasCompletedInitialLoad = true
  }

  private func publishFilteredResults(
    stagedValid: [Contact],
    countryItems: [CountryCodeItem],
    duplicates: [DuplicateGroup],
    invalids: [Contact],
    precomputedInvalidMap: [String: InvalidNumberItem] = [:],
    polishItems: [CardPolishItem] = []
  ) {
    var matchedIgnored: [IgnoredCleanupItem] = []

    validContacts = stagedValid
    for contact in stagedValid where contact.needsFormatting() {
      let digest = Self.makeIgnoreDigest(
        category: .formatNumbers,
        targetID: contact.id,
        signature: contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        matchedIgnored.append(
          IgnoredCleanupItem(
            digest: digest,
            category: .formatNumbers,
            title: contact.name,
            subtitle: contact.phoneNumber
          )
        )
      }
    }

    var visibleCountryItems: [CountryCodeItem] = []
    for item in countryItems {
      let digest = Self.makeIgnoreDigest(
        category: .countryCodes,
        targetID: item.id,
        signature: item.contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        matchedIgnored.append(
          IgnoredCleanupItem(
            digest: digest,
            category: .countryCodes,
            title: item.contact.name,
            subtitle: item.contact.phoneNumber
          )
        )
      } else {
        visibleCountryItems.append(item)
      }
    }

    countryCodeItems = visibleCountryItems.sorted { lhs, rhs in
      Self.localeNameOrder(lhs.contact, rhs.contact)
    }

    var visibleDuplicates: [DuplicateGroup] = []
    for group in duplicates {
      let digest = Self.makeIgnoreDigest(
        category: .duplicates,
        targetID: group.id,
        signature: group.ignoreSignature
      )
      if ignoredDigests.contains(digest) {
        matchedIgnored.append(
          IgnoredCleanupItem(
            digest: digest,
            category: .duplicates,
            title: group.mergedPreview.displayName,
            subtitle: "\(group.cardCount) cards • \(group.reason)"
          )
        )
      } else {
        visibleDuplicates.append(group)
      }
    }

    duplicateGroups = visibleDuplicates

    var visibleInvalids: [Contact] = []
    var visibleInvalidMap: [String: InvalidNumberItem] = [:]
    for contact in invalids {
      let digest = Self.makeIgnoreDigest(
        category: .invalidContacts,
        targetID: contact.id,
        signature: contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        matchedIgnored.append(
          IgnoredCleanupItem(
            digest: digest,
            category: .invalidContacts,
            title: contact.name,
            subtitle: contact.phoneNumber
          )
        )
      } else {
        visibleInvalids.append(contact)
        if let analyzed = precomputedInvalidMap[contact.id] {
          visibleInvalidMap[contact.id] = analyzed
        }
      }
    }

    precomputedInvalidItemsByID = visibleInvalidMap
    invalidContacts = visibleInvalids

    var visiblePolish: [CardPolishItem] = []
    for item in polishItems {
      let digest = Self.makeIgnoreDigest(
        category: .cardPolish,
        targetID: item.id,
        signature: item.changeSignature
      )
      if ignoredDigests.contains(digest) {
        matchedIgnored.append(
          IgnoredCleanupItem(
            digest: digest,
            category: .cardPolish,
            title: item.proposedDisplayName,
            subtitle: item.badgesSummary
          )
        )
      } else {
        visiblePolish.append(item)
      }
    }

    cardPolishItems = visiblePolish
    activeIgnoredItems = matchedIgnored
  }

  private func pruneSavedUserSelections(
    validContacts: [Contact],
    nonExplicitContacts: [Contact],
    duplicateGroups: [DuplicateGroup],
    polishItems: [CardPolishItem] = []
  ) {
    let validPhoneByID = Dictionary(
      uniqueKeysWithValues: validContacts.map { ($0.id, $0.phoneNumber) }
    )
    userFormatChecksByID = userFormatChecksByID.filter { id, saved in
      return validPhoneByID[id] == saved.rawPhoneNumber
    }

    let nonExplicitPhoneByID = Dictionary(
      uniqueKeysWithValues: nonExplicitContacts.map { ($0.id, $0.phoneNumber) }
    )
    userCountryChecksByID = userCountryChecksByID.filter { id, saved in
      return nonExplicitPhoneByID[id] == saved.rawPhoneNumber
    }
    manualCountryOverridesByID = manualCountryOverridesByID.filter { id, saved in
      return nonExplicitPhoneByID[id] == saved.rawPhoneNumber
    }

    let activeGroupIDs = Set(duplicateGroups.map(\.id))
    userDuplicateChecksByID = userDuplicateChecksByID.filter { id, _ in
      return activeGroupIDs.contains(id)
    }
    duplicateCustomizationsByID = duplicateCustomizationsByID.filter { id, _ in
      return activeGroupIDs.contains(id)
    }

    let polishSigByID = Dictionary(
      uniqueKeysWithValues: polishItems.map { ($0.id, $0.changeSignature) }
    )
    userCardPolishChecksByID = userCardPolishChecksByID.filter { id, saved in
      return polishSigByID[id] == saved.signature
    }
  }

  private func ingestStreamedRecordBatch(
    _ batch: [StreamedContactRecord],
    stagedValid: inout [Contact],
    streamProgressively: Bool,
    allStreamedPhones: inout [Contact],
    explicitInvalid: inout [Contact],
    nonExplicit: inout [Contact],
    uniqueDeviceContacts: inout [CNContact],
    seenDeviceContactIDs: inout Set<String>
  ) {
    for record in batch {
      switch record {
      case .phoneEntry(var contact):
        let contactID = contact.deviceContact.identifier
        if !seenDeviceContactIDs.contains(contactID) {
          seenDeviceContactIDs.insert(contactID)
          uniqueDeviceContacts.append(contact.deviceContact)
        }

        allStreamedPhones.append(contact)
        if contact.hasExplicitCountryCode {
          if contact.hasValidPhoneNumber {
            if let savedCheck = userFormatChecksByID[contact.id],
              savedCheck.rawPhoneNumber == contact.phoneNumber
            {
              contact.isChecked = savedCheck.isChecked
            }

            stagedValid.append(contact)
            if streamProgressively {
              validContacts.append(contact)
            }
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

  private func scheduleCachedCountryCodesAndDuplicatesReevaluation() {
    reevaluationTask?.cancel()
    if isFetchingContacts {
      return
    }

    let cachedNonExplicit = nonExplicitContactsCache
    let cachedDeviceContacts = allUniqueDeviceContactsCache
    guard !cachedNonExplicit.isEmpty || cachedDeviceContacts.count >= 2 else {
      return
    }

    let defaultRegion = defaultCountryRegionCode
    let pinnedRegions = pinnedCountryRegionCodes
    let profile = countryProfile
    let savedOverrides = manualCountryOverridesByID
    let savedCountryChecks = userCountryChecksByID
    let savedDuplicateChecks = userDuplicateChecksByID
    let savedDuplicateCustomizations = duplicateCustomizationsByID

    reevaluationTask = Task { @MainActor in
      let worker = Task.detached(priority: .userInitiated) {
        () -> ([CountryCodeItem], [Contact], [DuplicateGroup]?)? in
        if Task.isCancelled {
          return nil
        }

        let (newItems, unresolvedInvalids) = Self.resolveCountryCodeItems(
          from: cachedNonExplicit,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: profile,
          manualOverridesByID: savedOverrides,
          userChecksByID: savedCountryChecks
        )

        if Task.isCancelled {
          return nil
        }

        var refreshedGroups: [DuplicateGroup]?
        if cachedDeviceContacts.count >= 2 {
          var groups = DuplicateDetector.detectGroups(
            from: cachedDeviceContacts,
            defaultRegionCode: defaultRegion,
            pinnedRegionCodes: pinnedRegions,
            countryProfile: profile
          )
          Self.applySavedDuplicateCustomizationsAndChecks(
            customizations: savedDuplicateCustomizations,
            savedChecks: savedDuplicateChecks,
            defaultRegionCode: defaultRegion,
            pinnedRegionCodes: pinnedRegions,
            countryProfile: profile,
            to: &groups
          )
          refreshedGroups = groups
        }

        if Task.isCancelled {
          return nil
        }

        return (newItems, unresolvedInvalids, refreshedGroups)
      }

      let outcome = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }

      guard
        !Task.isCancelled,
        let (rawNewItems, rawUnresolvedInvalids, rawRefreshedGroups) = outcome
      else {
        return
      }

      var newItems = rawNewItems
      var unresolvedInvalids = rawUnresolvedInvalids
      applyLiveCountryOverridesAndChecks(
        to: &newItems,
        unresolvedInvalids: &unresolvedInvalids
      )
      var combinedInvalid = explicitInvalidContactsCache + unresolvedInvalids
      combinedInvalid.sort(by: Self.localeNameOrder)

      var refreshedGroups = rawRefreshedGroups ?? duplicateGroups
      Self.applySavedDuplicateCustomizationsAndChecks(
        customizations: duplicateCustomizationsByID,
        savedChecks: userDuplicateChecksByID,
        defaultRegionCode: defaultRegion,
        pinnedRegionCodes: pinnedRegions,
        countryProfile: profile,
        to: &refreshedGroups
      )

      publishFilteredResults(
        stagedValid: allValidContactsCache,
        countryItems: newItems,
        duplicates: refreshedGroups,
        invalids: combinedInvalid,
        polishItems: cardPolishItems
      )
    }
  }

  private func applyLiveFormatChecks(to contacts: inout [Contact]) {
    for index in contacts.indices {
      if let saved = userFormatChecksByID[contacts[index].id],
        saved.rawPhoneNumber == contacts[index].phoneNumber
      {
        contacts[index].isChecked = saved.isChecked
      }
    }
  }

  private func applyLiveCountryOverridesAndChecks(
    to items: inout [CountryCodeItem],
    unresolvedInvalids: inout [Contact]
  ) {
    for index in items.indices {
      let itemID = items[index].id
      let rawPhone = items[index].contact.phoneNumber
      if let manual = manualCountryOverridesByID[itemID], manual.rawPhoneNumber == rawPhone {
        items[index].selectedCandidate = manual.candidate
        items[index].isChecked = manual.isChecked
        items[index].isUserOverridden = true
      } else if !items[index].needsReview,
        let saved = userCountryChecksByID[itemID],
        saved.rawPhoneNumber == rawPhone
      {
        items[index].isChecked = saved.isChecked
      }
    }

    var remainingInvalids: [Contact] = []
    for contact in unresolvedInvalids {
      if let manual = manualCountryOverridesByID[contact.id],
        manual.rawPhoneNumber == contact.phoneNumber
      {
        items.append(
          CountryCodeItem(
            contact: contact,
            selectedCandidate: manual.candidate,
            candidates: [manual.candidate],
            confidence: .high,
            isChecked: manual.isChecked,
            isUserOverridden: true
          )
        )
      } else {
        remainingInvalids.append(contact)
      }
    }

    unresolvedInvalids = remainingInvalids
  }

  // MARK: - Nonisolated Resolution & Sorting Helpers

  nonisolated private static func makeIgnoreDigest(
    category: CleanupCategory,
    targetID: String,
    signature: String
  ) -> String {
    return IgnoredSuggestionsStore.makeDigest(
      category: category,
      targetID: targetID,
      signature: signature
    )
  }

  nonisolated private static func resolveCountryCodeItems(
    from pendingNonExplicit: [Contact],
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    profile: AddressBookCountryProfile,
    manualOverridesByID: [String: SavedCountryOverride],
    userChecksByID: [String: SavedPhoneCheck]
  ) -> (items: [CountryCodeItem], unresolvedInvalids: [Contact]) {
    var items: [CountryCodeItem] = []
    var invalids: [Contact] = []

    for contact in pendingNonExplicit {
      let resolution = CountryCodeResolver.resolve(
        for: contact,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        profile: profile
      )

      if let manual = manualOverridesByID[contact.id],
        manual.rawPhoneNumber == contact.phoneNumber
      {
        let candidateList: [CountryCodeCandidate]
        let confidence: CountryCodeConfidence
        if let resolution {
          candidateList = resolution.candidates
          confidence = resolution.confidence
        } else {
          candidateList = [manual.candidate]
          confidence = .high
        }

        items.append(
          CountryCodeItem(
            contact: contact,
            selectedCandidate: manual.candidate,
            candidates: candidateList,
            confidence: confidence,
            isChecked: manual.isChecked,
            isUserOverridden: true
          )
        )
      } else if let resolution {
        let checkedState: Bool
        if resolution.needsReview {
          checkedState = false
        } else if let savedCheck = userChecksByID[contact.id],
          savedCheck.rawPhoneNumber == contact.phoneNumber
        {
          checkedState = savedCheck.isChecked
        } else {
          checkedState = true
        }

        items.append(
          CountryCodeItem(
            contact: contact,
            selectedCandidate: resolution.selectedCandidate,
            candidates: resolution.candidates,
            confidence: resolution.confidence,
            isChecked: checkedState
          )
        )
      } else {
        invalids.append(contact)
      }
    }

    return (items, invalids)
  }

  nonisolated private static func applySavedDuplicateCustomizationsAndChecks(
    customizations: [String: DuplicateMergeCustomization],
    savedChecks: [String: SavedDuplicateCheck],
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    to groups: inout [DuplicateGroup]
  ) {
    for index in groups.indices {
      let groupID = groups[index].id
      if let custom = customizations[groupID], !custom.isDefault {
        groups[index] = ContactMerger.rebuildDuplicateGroup(
          groups[index],
          with: custom,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile
        )
      }

      guard let previous = savedChecks[groupID] else {
        continue
      }

      // Never carry a checked state from an auto-ready group onto a group that downgraded to Needs Review.
      if groups[index].needsReview && !previous.wasNeedsReview && previous.isChecked {
        groups[index].isChecked = false
      } else {
        groups[index].isChecked = previous.isChecked
      }
    }
  }

  nonisolated private static func applySavedCardPolishChecks(
    _ savedChecks: [String: SavedCardCheck],
    to items: inout [CardPolishItem]
  ) {
    for index in items.indices {
      guard let previous = savedChecks[items[index].id],
        previous.signature == items[index].changeSignature
      else {
        continue
      }

      if items[index].needsReview && !previous.wasNeedsReview && previous.isChecked {
        items[index].isChecked = false
      } else {
        items[index].isChecked = previous.isChecked
      }
    }
  }

  nonisolated private static func cardPolishItemMatchesSearch(
    _ item: CardPolishItem,
    query: String
  ) -> Bool {
    var fields: [String] = [
      item.displayName,
      item.proposedDisplayName,
    ]
    for change in item.changes {
      fields.append(change.badge)
      fields.append(change.beforeSummary)
      fields.append(change.afterSummary)
    }

    return matchesSearch(query: query, fields: fields)
  }

  nonisolated private static func matchesSearch(query rawQuery: String, fields: [String]) -> Bool {
    let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else {
      return true
    }

    let queryDigits = CountryCodeResolver.extractASCIIPhoneDigits(from: trimmed)
    for field in fields {
      if field.lowercased().contains(trimmed) {
        return true
      }

      if queryDigits.count >= 3 {
        let fieldDigits = CountryCodeResolver.extractASCIIPhoneDigits(from: field)
        if fieldDigits.contains(queryDigits) {
          return true
        }
      }
    }

    return false
  }

  nonisolated private static func countryItemMatchesSearch(
    _ item: CountryCodeItem,
    query: String
  ) -> Bool {
    let region = item.selectedCandidate.regionCode
    let countryName = CountryCatalog.localizedName(for: region)
    var fields: [String] = [
      item.contact.name,
      item.contact.phoneNumber,
      item.formattedReplacement(),
      item.contact.phoneNumberLabel,
      region,
      countryName,
      "+\(item.selectedCandidate.callingCode)",
      item.selectedCandidate.reason,
    ]
    for candidate in item.candidates {
      fields.append(candidate.regionCode)
      fields.append(CountryCatalog.localizedName(for: candidate.regionCode))
      fields.append("+\(candidate.callingCode)")
    }

    return matchesSearch(query: query, fields: fields)
  }

  nonisolated private static func duplicateGroupMatchesSearch(
    _ group: DuplicateGroup,
    query: String
  ) -> Bool {
    var fields: [String] = [
      group.mergedPreview.displayName,
      group.mergedPreview.organizationSummary ?? "",
      group.reason,
    ]
    for phone in group.mergedPreview.phones {
      fields.append(phone.value)
    }

    for email in group.mergedPreview.emails {
      fields.append(email.value)
    }

    for address in group.mergedPreview.addresses {
      fields.append(address.value)
    }

    for source in group.sourceSummaries {
      fields.append(source.displayName)
    }

    return matchesSearch(query: query, fields: fields)
  }

  nonisolated private static func localeNameOrder(_ lhs: Contact, _ rhs: Contact) -> Bool {
    let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
    if comparison != .orderedSame {
      return comparison == .orderedAscending
    }

    return lhs.id < rhs.id
  }
}
