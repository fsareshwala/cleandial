import AppRating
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
  private var hasUncancellableBackgroundOwner = false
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

  func markUncancellableBackgroundOwner() -> Bool {
    return lock.withLock {
      if cancelled || task.isCancelled {
        return false
      }

      hasUncancellableBackgroundOwner = true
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

      if uncancelledWaiters == 0 && !hasUncancellableBackgroundOwner && !cancelled {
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

/// Scan-scoped memo shared strictly across sequential `DuplicateDetector` and
/// `IncompleteCardsEngine` runs within a single detached resolution task, optionally seeded
/// from value-type snapshots carried across cached country-code re-evaluations.
private final class ScanThumbnailMemo {
  private let provider: (Set<String>) -> [String: String]
  private var cachedDigestsByID: [String: String]
  private var queriedThumbnailIDs: Set<String>

  init(
    initialDigestsByID: [String: String] = [:],
    initialQueriedIDs: Set<String> = [],
    provider: @escaping (Set<String>) -> [String: String]
  ) {
    self.cachedDigestsByID = initialDigestsByID
    self.queriedThumbnailIDs = initialQueriedIDs
    self.provider = provider
  }

  func thumbnailDigests(for identifiers: Set<String>) -> [String: String] {
    let unqueriedIDs = identifiers.subtracting(queriedThumbnailIDs)
    if !unqueriedIDs.isEmpty {
      autoreleasepool {
        let fetched = provider(unqueriedIDs)
        queriedThumbnailIDs.formUnion(unqueriedIDs)
        for (identifier, digest) in fetched where !digest.isEmpty {
          cachedDigestsByID[identifier] = digest
        }
      }
    }

    var result: [String: String] = [:]
    for identifier in identifiers {
      if let digest = cachedDigestsByID[identifier] {
        result[identifier] = digest
      }
    }

    return result
  }

  func snapshot() -> (digestsByID: [String: String], queriedIDs: Set<String>) {
    return (cachedDigestsByID, queriedThumbnailIDs)
  }

  /// Returns thumbnail digests and queried IDs pruned to identifiers in `duplicateGroups` so
  /// nameless-only thumbnail digests (whose signatures are cached in `allIncompleteItemsCache`)
  /// and cards that dropped out of `duplicateGroups` are released immediately.
  func snapshot(
    keepingDuplicateGroups duplicateGroups: [DuplicateGroup]
  ) -> (digestsByID: [String: String], queriedIDs: Set<String>) {
    return Self.prune(
      digestsByID: cachedDigestsByID,
      queriedIDs: queriedThumbnailIDs,
      keepingDuplicateGroups: duplicateGroups
    )
  }

  /// Prunes thumbnail digests and queried IDs to identifiers present in `duplicateGroups`.
  static func prune(
    digestsByID: [String: String],
    queriedIDs: Set<String>,
    keepingDuplicateGroups duplicateGroups: [DuplicateGroup]
  ) -> (digestsByID: [String: String], queriedIDs: Set<String>) {
    guard !digestsByID.isEmpty || !queriedIDs.isEmpty else {
      return ([:], [])
    }

    var retainedIDs: Set<String> = []
    for group in duplicateGroups {
      for contact in group.sourceContacts {
        retainedIDs.insert(contact.identifier)
      }
    }

    guard !retainedIDs.isEmpty else {
      return ([:], [])
    }

    let hasStaleQueriedID = !queriedIDs.isSubset(of: retainedIDs)
    let hasStaleDigestKey = digestsByID.keys.contains { identifier in
      if retainedIDs.contains(identifier) {
        return false
      } else {
        return true
      }
    }
    guard hasStaleQueriedID || hasStaleDigestKey else {
      return (digestsByID, queriedIDs)
    }

    let prunedDigests = digestsByID.filter { entry in
      return retainedIDs.contains(entry.key)
    }
    let prunedQueriedIDs = queriedIDs.intersection(retainedIDs)
    return (prunedDigests, prunedQueriedIDs)
  }
}

@MainActor
@Observable
final class ContactListViewModel {
  var validContacts: [Contact] = [] {
    didSet {
      if isUpdatingValidContactsInternally {
        return
      }

      rebuildContactsNeedingFormatting(from: validContacts)
    }
  }
  var countryCodeItems: [CountryCodeItem] = [] {
    didSet {
      countryListVersion &+= 1
      if !isUpdatingSearchIndexesInternally {
        searchIndexes.country.removeAll(keepingCapacity: true)
      }
    }
  }
  var duplicateGroups: [DuplicateGroup] = [] {
    didSet {
      duplicateGroupsRevision &+= 1
      if !isUpdatingSearchIndexesInternally {
        searchIndexes.duplicate.removeAll(keepingCapacity: true)
      }
    }
  }
  var invalidContacts: [Contact] = [] {
    didSet {
      invalidListVersion &+= 1
      if !isUpdatingSearchIndexesInternally {
        searchIndexes.invalid.removeAll(keepingCapacity: true)
      }
    }
  }
  var cardPolishItems: [CardPolishItem] = [] {
    didSet {
      polishListVersion &+= 1
      if !isUpdatingSearchIndexesInternally {
        searchIndexes.polish.removeAll(keepingCapacity: true)
      }
    }
  }
  var incompleteCardItems: [IncompleteCardItem] = [] {
    didSet {
      incompleteListVersion &+= 1
      if !isUpdatingSearchIndexesInternally {
        searchIndexes.incomplete.removeAll(keepingCapacity: true)
      }
    }
  }
  var selectedCategory: CleanupCategory = .formatNumbers
  var searchText: String = "" {
    didSet {
      if searchText != oldValue {
        reconcilePendingBatchConfirmations()
      }
    }
  }

  var operationErrorMessage: String?

  private(set) var availableContainers: [ContactAccountContainer] = []
  private(set) var selectedContainerID: String?
  private(set) var activeIgnoredItems: [IgnoredCleanupItem] = []
  private(set) var undoStack: [CleanupUndoEntry] = []
  var latestUndoBannerTitle: String?
  private(set) var hasCompletedCleanupForRating: Bool
  private(set) var isRatingBannerDismissed: Bool

  private(set) var defaultCountryRegionCode: String
  private(set) var pinnedCountryRegionCodes: [String]
  private(set) var countryProfile: AddressBookCountryProfile = .empty
  private(set) var isLoading = false
  private(set) var isReevaluating = false
  private(set) var isApplyingUndo = false
  private(set) var isApplyingMutation = false
  private(set) var hasCompletedInitialLoad = false

  var isBusy: Bool {
    if isLoading || isReevaluating || isApplyingUndo || isApplyingMutation {
      return true
    } else {
      return false
    }
  }

  struct ConfirmedBatchTarget: Equatable, Sendable {
    let id: String
    let signature: String
  }

  private(set) var pendingBatchMergeTargets: [ConfirmedBatchTarget] = []
  private(set) var pendingSingleMergeTarget: ConfirmedBatchTarget?
  private(set) var pendingBatchIncompleteTargets: [ConfirmedBatchTarget] = []

  private let contactStore: any ContactStoreProviding
  private let preferences: CountryCodePreferences
  private let ignoredStore: IgnoredSuggestionsStore
  private let ratingPromptStore: RatingPromptStore
  private var ignoredDigests: Set<String>
  private var precomputedInvalidItemsByID: [String: InvalidNumberItem] = [:] {
    didSet {
      invalidNumberItemsCache = nil
    }
  }
  private var displayedTotalPhoneCount = 0
  private var displayedTotalContactCards = 0

  private struct EvaluatedCountryConfiguration: Equatable {
    let defaultRegionCode: String
    let pinnedRegionCodes: [String]
  }

  private var formatListVersion: Int = 0
  private var countryListVersion: Int = 0
  private(set) var duplicateGroupsRevision: Int = 0
  private var invalidListVersion: Int = 0
  private var polishListVersion: Int = 0
  private var incompleteListVersion: Int = 0

  private struct SelectionSummaryCache {
    let query: String
    let version: Int
    let selectedCount: Int
    let allReadySelected: Bool
    let hadVisibleItems: Bool
  }

  @ObservationIgnored
  private var isUpdatingSearchIndexesInternally = false
  @ObservationIgnored
  private var searchIndexes: SearchIndexes = .empty
  @ObservationIgnored
  private var formatFilterCache: FilteredSliceCache<Contact>?
  @ObservationIgnored
  private(set) var formatFilterCacheRebuildCount = 0
  @ObservationIgnored
  private var formatSelectionCache: SelectionSummaryCache?
  @ObservationIgnored
  private var countryFilterCache: PartitionedSliceCache<CountryCodeItem>?
  @ObservationIgnored
  private(set) var countryFilterCacheRebuildCount = 0
  @ObservationIgnored
  private var countrySelectionCache: SelectionSummaryCache?
  @ObservationIgnored
  private var duplicateFilterCache: PartitionedSliceCache<DuplicateGroup>?
  @ObservationIgnored
  private(set) var duplicateFilterCacheRebuildCount = 0
  @ObservationIgnored
  private var duplicateSelectionCache: SelectionSummaryCache?
  private struct InvalidItemsCache {
    let version: Int
    let items: [InvalidNumberItem]
  }

  @ObservationIgnored
  private var invalidNumberItemsCache: InvalidItemsCache?
  @ObservationIgnored
  private var invalidFilterCache: FilteredSliceCache<InvalidNumberItem>?
  @ObservationIgnored
  private var polishFilterCache: PartitionedSliceCache<CardPolishItem>?
  @ObservationIgnored
  private(set) var polishFilterCacheRebuildCount = 0
  @ObservationIgnored
  private var polishSelectionCache: SelectionSummaryCache?
  @ObservationIgnored
  private var incompleteFilterCache: PartitionedSliceCache<IncompleteCardItem>?
  @ObservationIgnored
  private(set) var incompleteFilterCacheRebuildCount = 0
  @ObservationIgnored
  private var incompleteSelectionCache: SelectionSummaryCache?

  struct PreparedSearchQuery: Equatable, Sendable {
    let rawTrimmedLowercased: String
    let strippedQuery: String
    let explicitExtensionDigits: String?
    let digitQuery: String?

    nonisolated init(rawQuery: String) {
      let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(rawQuery).lowercased()
      self.rawTrimmedLowercased = trimmed
      guard !trimmed.isEmpty else {
        self.strippedQuery = ""
        self.explicitExtensionDigits = nil
        self.digitQuery = nil
        return
      }

      self.strippedQuery = CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(trimmed)

      let sanitizedQuery = CountryCodeResolver.sanitizeRawPhoneString(trimmed)
      if !sanitizedQuery.hasPrefix("#") {
        let probeSplit = CountryCodeResolver.splitPhoneBodyAndExtension(from: "0 \(sanitizedQuery)")
        if probeSplit.body == "0",
          let extDigits = probeSplit.extensionDigits,
          !extDigits.isEmpty
        {
          self.explicitExtensionDigits = extDigits
          self.digitQuery = nil
          return
        }
      }

      self.explicitExtensionDigits = nil
      let queryDigits = CountryCodeResolver.extractAllASCIIDigits(from: trimmed)
      if queryDigits.count >= 3 {
        self.digitQuery = queryDigits
      } else {
        self.digitQuery = nil
      }
    }

    nonisolated var isEmpty: Bool {
      return rawTrimmedLowercased.isEmpty
    }
  }

  struct PreparedSearchDocument: Sendable {
    let trimmedLowercasedFields: [String]
    let strippedLowercasedFields: [String]
    let extensionTokens: [String]
    let digitFields: [String]

    nonisolated init(fields: [String]) {
      var trimmedFields: [String] = []
      var strippedFields: [String] = []
      var extTokens: [String] = []
      var digits: [String] = []
      trimmedFields.reserveCapacity(fields.count)
      strippedFields.reserveCapacity(fields.count)
      digits.reserveCapacity(fields.count)

      for field in fields {
        let trimmedField = CountryCodeResolver.trimInvisibleAndWhitespace(field).lowercased()
        if trimmedField.isEmpty {
          continue
        }

        trimmedFields.append(trimmedField)
        let stripped = CountryCodeResolver.stripNonJoinerInvisibleFormatScalars(trimmedField)
        if !stripped.isEmpty && stripped != trimmedField {
          strippedFields.append(stripped)
        }

        var decimalDigitCount = 0
        for scalar in field.unicodeScalars {
          if (scalar.value >= 48 && scalar.value <= 57) || scalar.properties.numericType == .decimal
          {
            decimalDigitCount += 1
            if decimalDigitCount >= 3 {
              break
            }
          }
        }

        guard decimalDigitCount >= 3 else {
          continue
        }

        let sanitizedField = CountryCodeResolver.sanitizeRawPhoneString(field)
        let directSplit = CountryCodeResolver.splitPhoneBodyAndExtension(from: sanitizedField)
        if let directExt = directSplit.extensionDigits,
          ContactListViewModel.isPlausiblePhoneBodyBeforeExtension(directSplit.body)
        {
          extTokens.append(directExt)
        }

        let segments = ContactListViewModel.splitMultiNumberSearchSegments(sanitizedField)
        if segments.count > 1 {
          for segment in segments {
            let segSplit = CountryCodeResolver.splitPhoneBodyAndExtension(from: segment)
            if let segExt = segSplit.extensionDigits,
              ContactListViewModel.isPlausiblePhoneBodyBeforeExtension(segSplit.body)
            {
              extTokens.append(segExt)
            }
          }
        }

        let fieldDigits = CountryCodeResolver.extractAllASCIIDigits(from: field)
        if fieldDigits.count >= 3 {
          digits.append(fieldDigits)
        }
      }

      self.trimmedLowercasedFields = trimmedFields
      self.strippedLowercasedFields = strippedFields
      self.extensionTokens = extTokens
      self.digitFields = digits
    }

    nonisolated func matches(_ query: PreparedSearchQuery) -> Bool {
      if query.isEmpty {
        return true
      }

      for field in trimmedLowercasedFields {
        if field.contains(query.rawTrimmedLowercased) {
          return true
        }
      }

      if !query.strippedQuery.isEmpty {
        if query.strippedQuery != query.rawTrimmedLowercased {
          for field in trimmedLowercasedFields {
            if field.contains(query.strippedQuery) {
              return true
            }
          }
        }

        for field in strippedLowercasedFields {
          if field.contains(query.strippedQuery) {
            return true
          }
        }
      }

      if let explicitExt = query.explicitExtensionDigits {
        for token in extensionTokens {
          if token.contains(explicitExt) {
            return true
          }
        }

        return false
      }

      if let queryDigits = query.digitQuery {
        for fieldDigits in digitFields {
          if fieldDigits.contains(queryDigits) {
            return true
          }
        }
      }

      return false
    }
  }

  private struct SearchIndexes: Sendable {
    var format: [String: PreparedSearchDocument] = [:]
    var country: [String: PreparedSearchDocument] = [:]
    var duplicate: [String: PreparedSearchDocument] = [:]
    var invalid: [String: PreparedSearchDocument] = [:]
    var polish: [String: PreparedSearchDocument] = [:]
    var incomplete: [String: PreparedSearchDocument] = [:]

    static let empty = SearchIndexes()
  }

  private struct FilteredSliceCache<Item> {
    let query: String
    var version: Int
    var items: [Item]
  }

  private struct PartitionedSliceCache<Item> {
    let query: String
    var version: Int
    var all: [Item]?
    var ready: [Item]
    var needsReview: [Item]
  }

  @ObservationIgnored
  private var hasStartedInitialLoad = false
  @ObservationIgnored
  private var isFetchingContacts = false
  @ObservationIgnored
  private var pendingReloadAfterFetch = false
  @ObservationIgnored
  private var pendingBackgroundReloadAfterCancellation = false
  @ObservationIgnored
  private var waitingToStartFetchCount = 0
  @ObservationIgnored
  private var activeFetchSession: FetchLoopSession?
  @ObservationIgnored
  private var reevaluationGeneration: UInt64 = 0
  @ObservationIgnored
  private(set) var reevaluationTask: Task<Void, Never>?
  @ObservationIgnored
  private var lastPublishedCountryConfiguration: EvaluatedCountryConfiguration?
  @ObservationIgnored
  private var needsCachedCountryReevaluation = false
  private let batchSize: Int
  @ObservationIgnored
  private var explicitInvalidContactsCache: [Contact] = []
  @ObservationIgnored
  private var nonExplicitContactsCache: [Contact] = []
  @ObservationIgnored
  private var allUniqueDeviceContactsCache: [CNContact] = []
  @ObservationIgnored
  private var allIncompleteItemsCache: [IncompleteCardItem]?
  @ObservationIgnored
  private(set) var cachedScanThumbnailDigestsByID: [String: String] = [:]
  @ObservationIgnored
  private(set) var cachedQueriedThumbnailIDs: Set<String> = []
  @ObservationIgnored
  private(set) var lastPublishUsedOffThreadIgnoreFilter = false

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

  // Preserves explicit user checkbox toggles, manual country overrides, and duplicate merge
  // customizations across foreground refreshes and candidate country pool changes.
  @ObservationIgnored
  private var userCountryChecksRevision: UInt64 = 0
  @ObservationIgnored
  private var manualCountryOverridesRevision: UInt64 = 0
  @ObservationIgnored
  private var userDuplicateChecksRevision: UInt64 = 0
  @ObservationIgnored
  private var duplicateCustomizationsRevision: UInt64 = 0
  @ObservationIgnored
  private var userCardPolishChecksRevision: UInt64 = 0
  @ObservationIgnored
  private var userIncompleteChecksRevision: UInt64 = 0

  @ObservationIgnored
  private var userFormatChecksByID: [String: SavedPhoneCheck] = [:]
  @ObservationIgnored
  private var userCountryChecksByID: [String: SavedPhoneCheck] = [:] {
    didSet {
      userCountryChecksRevision &+= 1
    }
  }
  @ObservationIgnored
  private var manualCountryOverridesByID: [String: SavedCountryOverride] = [:] {
    didSet {
      manualCountryOverridesRevision &+= 1
    }
  }
  @ObservationIgnored
  private var userDuplicateChecksByID: [String: SavedDuplicateCheck] = [:] {
    didSet {
      userDuplicateChecksRevision &+= 1
    }
  }
  @ObservationIgnored
  private var duplicateCustomizationsByID: [String: DuplicateMergeCustomization] = [:] {
    didSet {
      duplicateCustomizationsRevision &+= 1
    }
  }
  @ObservationIgnored
  private var userCardPolishChecksByID: [String: SavedCardCheck] = [:] {
    didSet {
      userCardPolishChecksRevision &+= 1
    }
  }
  @ObservationIgnored
  private var userIncompleteChecksByID: [String: SavedCardCheck] = [:] {
    didSet {
      userIncompleteChecksRevision &+= 1
    }
  }

  init(
    contactStore: any ContactStoreProviding = ContactStoreService.shared,
    preferences: CountryCodePreferences = CountryCodePreferences(),
    ignoredStore: IgnoredSuggestionsStore = IgnoredSuggestionsStore(),
    ratingPromptStore: RatingPromptStore? = nil,
    batchSize: Int = 50,
    loadOnInit: Bool = false
  ) {
    self.contactStore = contactStore
    self.preferences = preferences
    self.ignoredStore = ignoredStore
    let resolvedRatingStore =
      ratingPromptStore ?? RatingPromptStore.cleanDial(userDefaults: preferences.userDefaults)
    self.ratingPromptStore = resolvedRatingStore
    self.hasCompletedCleanupForRating = resolvedRatingStore.hasReachedMinimumEvents
    self.isRatingBannerDismissed = resolvedRatingStore.isDismissed
    self.ignoredDigests = ignoredStore.loadDigests()
    self.batchSize = batchSize
    let loadedDefault = preferences.loadDefaultRegionCode()
    self.defaultCountryRegionCode = loadedDefault
    self.pinnedCountryRegionCodes = preferences.loadPinnedRegionCodes().filter {
      $0 != loadedDefault
    }

    if loadOnInit {
      self.hasStartedInitialLoad = true
      startBackgroundFetch(
        queueReloadIfRunning: false,
        preservePendingCountryFlag: false
      )
    }
  }

  // MARK: - Search & Container State

  var isSearchActive: Bool {
    if CountryCodeResolver.trimInvisibleAndWhitespace(searchText).isEmpty {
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

  var shouldShowRatingBanner: Bool {
    guard hasCompletedInitialLoad && !isBusy else {
      return false
    }

    guard hasCompletedCleanupForRating && !isRatingBannerDismissed else {
      return false
    }

    let health = addressBookHealth
    return ratingPromptStore.isEligible {
      guard health.totalContacts > 0 || health.totalContactCards > 0 else {
        return false
      }

      if health.percentage >= RatingPromptStore.cleanDialMinimumHealthPercentage {
        return true
      } else {
        return false
      }
    }
  }

  func recordRatingBannerRateTap() {
    ratingPromptStore.markDismissed()
    isRatingBannerDismissed = ratingPromptStore.isDismissed
  }

  func dismissRatingBanner() {
    ratingPromptStore.markDismissed()
    isRatingBannerDismissed = ratingPromptStore.isDismissed
  }

  func refreshRatingBannerState() {
    hasCompletedCleanupForRating = ratingPromptStore.hasReachedMinimumEvents
    isRatingBannerDismissed = ratingPromptStore.isDismissed
  }

  private func markCleanupCompletedForRating() {
    ratingPromptStore.recordCompletedEvent()
    hasCompletedCleanupForRating = ratingPromptStore.hasReachedMinimumEvents
  }

  var totalStoredIgnoredCount: Int {
    ignoredDigests.count
  }

  func ignoredItemsCount(for category: CleanupCategory) -> Int {
    return activeIgnoredItems.filter { $0.category == category }.count
  }

  func setSelectedContainerID(_ containerID: String?) {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard selectedContainerID != containerID else {
      return
    }

    selectedContainerID = containerID
    pendingBatchMergeTargets = []
    pendingSingleMergeTarget = nil
    pendingBatchIncompleteTargets = []
    invalidateCachedContactsForContainerSwitch()
    startBackgroundFetch(
      queueReloadIfRunning: true,
      preservePendingCountryFlag: false
    )
  }

  // MARK: - Derived Health & Formatting State

  /// Stored cache of non-ignored `validContacts` requiring `International` formatting, updated at
  /// publish/streaming/mutation sites to avoid repeated SHA-256 hashing on every SwiftUI body pass.
  private(set) var contactsNeedingFormatting: [Contact] = [] {
    didSet {
      formatListVersion &+= 1
      if !isUpdatingSearchIndexesInternally {
        searchIndexes.format.removeAll(keepingCapacity: true)
      }
    }
  }

  @ObservationIgnored
  private var isUpdatingValidContactsInternally: Bool = false

  private func clearValidContacts() {
    isUpdatingValidContactsInternally = true
    defer {
      isUpdatingValidContactsInternally = false
    }

    validContacts = []
    contactsNeedingFormatting = []
  }

  private func rebuildContactsNeedingFormatting(from source: [Contact]) {
    let hasIgnoredDigests = !ignoredDigests.isEmpty
    contactsNeedingFormatting = source.filter { contact in
      if !contact.needsFormatting() {
        return false
      }

      if !hasIgnoredDigests {
        return true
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
    let currentQuery = searchText
    let currentVersion = formatListVersion
    if currentQuery.isEmpty {
      formatFilterCache = nil
      return contactsNeedingFormatting
    }

    if let cache = formatFilterCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache.items
    }

    let prepared = PreparedSearchQuery(rawQuery: currentQuery)
    if prepared.isEmpty {
      formatFilterCache = nil
      return contactsNeedingFormatting
    }

    let base = contactsNeedingFormatting
    let result = base.filter { contact in
      let document: PreparedSearchDocument
      if let cached = searchIndexes.format[contact.id] {
        document = cached
      } else {
        let built = Self.makeFormatSearchDocument(for: contact)
        searchIndexes.format[contact.id] = built
        document = built
      }

      return document.matches(prepared)
    }

    formatFilterCacheRebuildCount &+= 1
    formatFilterCache = FilteredSliceCache(
      query: currentQuery,
      version: currentVersion,
      items: result
    )
    return result
  }

  var pendingFormatCount: Int {
    return contactsNeedingFormatting.count
  }

  private func memoizedFormatSelectionSummary() -> SelectionSummaryCache {
    let currentQuery = searchText
    let currentVersion = formatListVersion
    if let cache = formatSelectionCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let visiblePending = filteredContactsNeedingFormatting
    var selectedCount = 0
    var allSelected = !visiblePending.isEmpty
    for contact in visiblePending {
      if contact.isChecked {
        selectedCount += 1
      } else {
        allSelected = false
      }
    }

    let built = SelectionSummaryCache(
      query: currentQuery,
      version: currentVersion,
      selectedCount: selectedCount,
      allReadySelected: allSelected,
      hadVisibleItems: !visiblePending.isEmpty
    )
    formatSelectionCache = built
    return built
  }

  var selectedFormatCount: Int {
    return memoizedFormatSelectionSummary().selectedCount
  }

  var allPendingContactsSelected: Bool {
    return memoizedFormatSelectionSummary().allReadySelected
  }

  // MARK: - Derived Country Code State

  var needsReviewCountryCodeItems: [CountryCodeItem] {
    countryCodeItems.filter { $0.needsReview }
  }

  var readyCountryCodeItems: [CountryCodeItem] {
    countryCodeItems.filter { $0.isReadyToApply }
  }

  private func memoizedCountrySlices() -> PartitionedSliceCache<CountryCodeItem> {
    let currentQuery = searchText
    let currentVersion = countryListVersion
    if let cache = countryFilterCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let prepared = PreparedSearchQuery(rawQuery: currentQuery)
    let visible: [CountryCodeItem]
    let cachedAll: [CountryCodeItem]?
    if prepared.isEmpty {
      visible = countryCodeItems
      cachedAll = nil
    } else {
      let filtered = countryCodeItems.filter { item in
        let document: PreparedSearchDocument
        if let cached = searchIndexes.country[item.id] {
          document = cached
        } else {
          let built = Self.makeCountrySearchDocument(for: item)
          searchIndexes.country[item.id] = built
          document = built
        }

        return document.matches(prepared)
      }
      visible = filtered
      cachedAll = filtered
    }

    var ready: [CountryCodeItem] = []
    var needsReview: [CountryCodeItem] = []
    for item in visible {
      if item.isReadyToApply {
        ready.append(item)
      } else {
        needsReview.append(item)
      }
    }

    let built = PartitionedSliceCache(
      query: currentQuery,
      version: currentVersion,
      all: cachedAll,
      ready: ready,
      needsReview: needsReview
    )
    countryFilterCacheRebuildCount &+= 1
    countryFilterCache = built
    return built
  }

  var filteredNeedsReviewCountryCodeItems: [CountryCodeItem] {
    return memoizedCountrySlices().needsReview
  }

  var filteredReadyCountryCodeItems: [CountryCodeItem] {
    return memoizedCountrySlices().ready
  }

  private var visibleCountryCodeItems: [CountryCodeItem] {
    if let cachedAll = memoizedCountrySlices().all {
      return cachedAll
    } else {
      return countryCodeItems
    }
  }

  private func memoizedCountrySelectionSummary() -> SelectionSummaryCache {
    let currentQuery = searchText
    let currentVersion = countryListVersion
    if let cache = countrySelectionCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let slices = memoizedCountrySlices()
    var selectedCount = 0
    var allReadySelected = !slices.ready.isEmpty
    for item in slices.ready {
      if item.isChecked {
        selectedCount += 1
      } else {
        allReadySelected = false
      }
    }

    for item in slices.needsReview {
      if item.isChecked {
        selectedCount += 1
      }
    }

    let built = SelectionSummaryCache(
      query: currentQuery,
      version: currentVersion,
      selectedCount: selectedCount,
      allReadySelected: allReadySelected,
      hadVisibleItems: !slices.ready.isEmpty || !slices.needsReview.isEmpty
    )
    countrySelectionCache = built
    return built
  }

  var selectedCountryCodeCount: Int {
    return memoizedCountrySelectionSummary().selectedCount
  }

  var allReadyCountryCodeItemsSelected: Bool {
    return memoizedCountrySelectionSummary().allReadySelected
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

  private func memoizedDuplicateSlices() -> PartitionedSliceCache<DuplicateGroup> {
    let currentQuery = searchText
    let currentVersion = duplicateGroupsRevision
    if let cache = duplicateFilterCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let prepared = PreparedSearchQuery(rawQuery: currentQuery)
    let visible: [DuplicateGroup]
    let cachedAll: [DuplicateGroup]?
    if prepared.isEmpty {
      visible = duplicateGroups
      cachedAll = nil
    } else {
      let filtered = duplicateGroups.filter { group in
        let document: PreparedSearchDocument
        if let cached = searchIndexes.duplicate[group.id] {
          document = cached
        } else {
          let built = Self.makeDuplicateSearchDocument(for: group)
          searchIndexes.duplicate[group.id] = built
          document = built
        }

        return document.matches(prepared)
      }
      visible = filtered
      cachedAll = filtered
    }

    var ready: [DuplicateGroup] = []
    var needsReview: [DuplicateGroup] = []
    for group in visible {
      if group.isReadyToMerge {
        ready.append(group)
      } else {
        needsReview.append(group)
      }
    }

    let built = PartitionedSliceCache(
      query: currentQuery,
      version: currentVersion,
      all: cachedAll,
      ready: ready,
      needsReview: needsReview
    )
    duplicateFilterCacheRebuildCount &+= 1
    duplicateFilterCache = built
    return built
  }

  var filteredNeedsReviewDuplicateGroups: [DuplicateGroup] {
    return memoizedDuplicateSlices().needsReview
  }

  var filteredReadyDuplicateGroups: [DuplicateGroup] {
    return memoizedDuplicateSlices().ready
  }

  private var visibleDuplicateGroups: [DuplicateGroup] {
    if let cachedAll = memoizedDuplicateSlices().all {
      return cachedAll
    } else {
      return duplicateGroups
    }
  }

  private func memoizedDuplicateSelectionSummary() -> SelectionSummaryCache {
    let currentQuery = searchText
    let currentVersion = duplicateGroupsRevision
    if let cache = duplicateSelectionCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let slices = memoizedDuplicateSlices()
    var selectedCount = 0
    var allReadySelected = !slices.ready.isEmpty
    for group in slices.ready {
      if group.isChecked {
        selectedCount += 1
      } else {
        allReadySelected = false
      }
    }

    for group in slices.needsReview {
      if group.isChecked {
        selectedCount += 1
      }
    }

    let built = SelectionSummaryCache(
      query: currentQuery,
      version: currentVersion,
      selectedCount: selectedCount,
      allReadySelected: allReadySelected,
      hadVisibleItems: !slices.ready.isEmpty || !slices.needsReview.isEmpty
    )
    duplicateSelectionCache = built
    return built
  }

  var selectedDuplicateGroupCount: Int {
    return memoizedDuplicateSelectionSummary().selectedCount
  }

  var allReadyDuplicateGroupsSelected: Bool {
    return memoizedDuplicateSelectionSummary().allReadySelected
  }

  // MARK: - Derived Invalid Number Smart Repair State

  private func invalidNumberItem(for contact: Contact) -> InvalidNumberItem {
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

  var invalidNumberItems: [InvalidNumberItem] {
    let currentVersion = invalidListVersion
    if let cache = invalidNumberItemsCache, cache.version == currentVersion {
      return cache.items
    }

    let items = invalidContacts.map { contact in
      return invalidNumberItem(for: contact)
    }
    invalidNumberItemsCache = InvalidItemsCache(version: currentVersion, items: items)
    return items
  }

  var filteredInvalidNumberItems: [InvalidNumberItem] {
    let currentQuery = searchText
    let currentVersion = invalidListVersion
    if currentQuery.isEmpty {
      invalidFilterCache = nil
      return invalidNumberItems
    }

    if let cache = invalidFilterCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache.items
    }

    let prepared = PreparedSearchQuery(rawQuery: currentQuery)
    if prepared.isEmpty {
      invalidFilterCache = nil
      return invalidNumberItems
    }

    let base = invalidNumberItems
    let result = base.filter { item in
      let document: PreparedSearchDocument
      if let cached = searchIndexes.invalid[item.id] {
        document = cached
      } else {
        let built = Self.makeInvalidSearchDocument(for: item)
        searchIndexes.invalid[item.id] = built
        document = built
      }

      return document.matches(prepared)
    }

    invalidFilterCache = FilteredSliceCache(
      query: currentQuery,
      version: currentVersion,
      items: result
    )
    return result
  }

  // MARK: - Derived Card Polish State

  var readyCardPolishItems: [CardPolishItem] {
    cardPolishItems.filter { $0.isReadyToApply }
  }

  var needsReviewCardPolishItems: [CardPolishItem] {
    cardPolishItems.filter { $0.needsReview }
  }

  private func memoizedPolishSlices() -> PartitionedSliceCache<CardPolishItem> {
    let currentQuery = searchText
    let currentVersion = polishListVersion
    if let cache = polishFilterCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let prepared = PreparedSearchQuery(rawQuery: currentQuery)
    let visible: [CardPolishItem]
    let cachedAll: [CardPolishItem]?
    if prepared.isEmpty {
      visible = cardPolishItems
      cachedAll = nil
    } else {
      let filtered = cardPolishItems.filter { item in
        let document: PreparedSearchDocument
        if let cached = searchIndexes.polish[item.id] {
          document = cached
        } else {
          let built = Self.makeCardPolishSearchDocument(for: item)
          searchIndexes.polish[item.id] = built
          document = built
        }

        return document.matches(prepared)
      }
      visible = filtered
      cachedAll = filtered
    }

    var ready: [CardPolishItem] = []
    var needsReview: [CardPolishItem] = []
    for item in visible {
      if item.isReadyToApply {
        ready.append(item)
      } else {
        needsReview.append(item)
      }
    }

    let built = PartitionedSliceCache(
      query: currentQuery,
      version: currentVersion,
      all: cachedAll,
      ready: ready,
      needsReview: needsReview
    )
    polishFilterCacheRebuildCount &+= 1
    polishFilterCache = built
    return built
  }

  var filteredReadyCardPolishItems: [CardPolishItem] {
    return memoizedPolishSlices().ready
  }

  var filteredNeedsReviewCardPolishItems: [CardPolishItem] {
    return memoizedPolishSlices().needsReview
  }

  private var visibleCardPolishItems: [CardPolishItem] {
    if let cachedAll = memoizedPolishSlices().all {
      return cachedAll
    } else {
      return cardPolishItems
    }
  }

  private func memoizedPolishSelectionSummary() -> SelectionSummaryCache {
    let currentQuery = searchText
    let currentVersion = polishListVersion
    if let cache = polishSelectionCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let slices = memoizedPolishSlices()
    var selectedCount = 0
    var allReadySelected = !slices.ready.isEmpty
    for item in slices.ready {
      if item.isChecked {
        selectedCount += 1
      } else {
        allReadySelected = false
      }
    }

    for item in slices.needsReview {
      if item.isChecked {
        selectedCount += 1
      }
    }

    let built = SelectionSummaryCache(
      query: currentQuery,
      version: currentVersion,
      selectedCount: selectedCount,
      allReadySelected: allReadySelected,
      hadVisibleItems: !slices.ready.isEmpty || !slices.needsReview.isEmpty
    )
    polishSelectionCache = built
    return built
  }

  var selectedCardPolishCount: Int {
    return memoizedPolishSelectionSummary().selectedCount
  }

  var allReadyCardPolishItemsSelected: Bool {
    return memoizedPolishSelectionSummary().allReadySelected
  }

  func anyCardPolishItems() -> Bool {
    if cardPolishItems.isEmpty {
      return false
    } else {
      return true
    }
  }

  // MARK: - Derived Incomplete & Ghost Cards State

  var readyIncompleteCardItems: [IncompleteCardItem] {
    incompleteCardItems.filter { $0.kind.isReadyToRemoveByDefault }
  }

  var needsReviewIncompleteCardItems: [IncompleteCardItem] {
    incompleteCardItems.filter { item in
      if item.kind.isReadyToRemoveByDefault {
        return false
      } else {
        return true
      }
    }
  }

  private func memoizedIncompleteSlices() -> PartitionedSliceCache<IncompleteCardItem> {
    let currentQuery = searchText
    let currentVersion = incompleteListVersion
    if let cache = incompleteFilterCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let prepared = PreparedSearchQuery(rawQuery: currentQuery)
    let visible: [IncompleteCardItem]
    let cachedAll: [IncompleteCardItem]?
    if prepared.isEmpty {
      visible = incompleteCardItems
      cachedAll = nil
    } else {
      let filtered = incompleteCardItems.filter { item in
        let document: PreparedSearchDocument
        if let cached = searchIndexes.incomplete[item.id] {
          document = cached
        } else {
          let built = Self.makeIncompleteSearchDocument(for: item)
          searchIndexes.incomplete[item.id] = built
          document = built
        }

        return document.matches(prepared)
      }
      visible = filtered
      cachedAll = filtered
    }

    var ready: [IncompleteCardItem] = []
    var needsReview: [IncompleteCardItem] = []
    for item in visible {
      if item.kind.isReadyToRemoveByDefault {
        ready.append(item)
      } else {
        needsReview.append(item)
      }
    }

    let built = PartitionedSliceCache(
      query: currentQuery,
      version: currentVersion,
      all: cachedAll,
      ready: ready,
      needsReview: needsReview
    )
    incompleteFilterCacheRebuildCount &+= 1
    incompleteFilterCache = built
    return built
  }

  var filteredReadyIncompleteCardItems: [IncompleteCardItem] {
    return memoizedIncompleteSlices().ready
  }

  var filteredNeedsReviewIncompleteCardItems: [IncompleteCardItem] {
    return memoizedIncompleteSlices().needsReview
  }

  private var visibleIncompleteCardItems: [IncompleteCardItem] {
    if let cachedAll = memoizedIncompleteSlices().all {
      return cachedAll
    } else {
      return incompleteCardItems
    }
  }

  private func memoizedIncompleteSelectionSummary() -> SelectionSummaryCache {
    let currentQuery = searchText
    let currentVersion = incompleteListVersion
    if let cache = incompleteSelectionCache,
      cache.query == currentQuery,
      cache.version == currentVersion
    {
      return cache
    }

    let slices = memoizedIncompleteSlices()
    var selectedCount = 0
    var allReadySelected = !slices.ready.isEmpty
    for item in slices.ready {
      if item.isChecked {
        selectedCount += 1
      } else {
        allReadySelected = false
      }
    }

    for item in slices.needsReview {
      if item.isChecked {
        selectedCount += 1
      }
    }

    let built = SelectionSummaryCache(
      query: currentQuery,
      version: currentVersion,
      selectedCount: selectedCount,
      allReadySelected: allReadySelected,
      hadVisibleItems: !slices.ready.isEmpty || !slices.needsReview.isEmpty
    )
    incompleteSelectionCache = built
    return built
  }

  var selectedIncompleteCardCount: Int {
    return memoizedIncompleteSelectionSummary().selectedCount
  }

  var allReadyIncompleteCardsSelected: Bool {
    return memoizedIncompleteSelectionSummary().allReadySelected
  }

  func anyIncompleteCardItems() -> Bool {
    if incompleteCardItems.isEmpty {
      return false
    } else {
      return true
    }
  }

  // MARK: - Overall Health & Counts

  var addressBookHealth: AddressBookHealth {
    let visiblePhoneRowCount =
      validContacts.count + countryCodeItems.count + invalidContacts.count
    let totalPhones = max(displayedTotalPhoneCount, visiblePhoneRowCount)
    return AddressBookHealth(
      totalContacts: totalPhones,
      totalContactCards: displayedTotalContactCards,
      pendingFormatCount: pendingFormatCount,
      missingCountryCodeCount: countryCodeItems.count,
      duplicateGroupCount: duplicateGroups.count,
      invalidCount: invalidContacts.count,
      cardPolishCount: cardPolishItems.count,
      incompleteCardCount: incompleteCardItems.count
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
    case .incompleteCards:
      return incompleteCardItems.count
    }
  }

  /// Non-empty cleanup categories with at least one actionable item to display in the tile grid.
  var actionableCategories: [CleanupCategory] {
    return CleanupCategory.allCases.filter { category in
      if count(for: category) > 0 {
        return true
      } else {
        return false
      }
    }
  }

  private func normalizeSelectedCategoryIfNeeded() {
    let actionable = actionableCategories
    guard let firstActionable = actionable.first else {
      if isSearchActive {
        searchText = ""
      }

      return
    }

    if !actionable.contains(selectedCategory) {
      selectedCategory = firstActionable
      if isSearchActive {
        searchText = ""
      }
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

  func hasVisibleItems(in category: CleanupCategory) -> Bool {
    switch category {
    case .formatNumbers:
      if filteredContactsNeedingFormatting.isEmpty {
        return false
      } else {
        return true
      }
    case .countryCodes:
      if visibleCountryCodeItems.isEmpty {
        return false
      } else {
        return true
      }
    case .duplicates:
      if visibleDuplicateGroups.isEmpty {
        return false
      } else {
        return true
      }
    case .invalidContacts:
      if filteredInvalidNumberItems.isEmpty {
        return false
      } else {
        return true
      }
    case .cardPolish:
      if visibleCardPolishItems.isEmpty {
        return false
      } else {
        return true
      }
    case .incompleteCards:
      if visibleIncompleteCardItems.isEmpty {
        return false
      } else {
        return true
      }
    }
  }

  func prepareContactForDetailView(_ contact: Contact) -> CNContact? {
    return prepareCNContactForDetailView(contact.deviceContact)
  }

  func prepareCNContactForDetailView(_ deviceContact: CNContact) -> CNContact? {
    if let hydrated = contactStore.fetchContactForDetailView(from: deviceContact) {
      return hydrated
    }

    operationErrorMessage =
      "This contact was modified or deleted outside Clean Dial. Refreshing your contacts."
    startBackgroundFetch(
      queueReloadIfRunning: true,
      preservePendingCountryFlag: true
    )

    return nil
  }

  // MARK: - Ignore / Keep As-Is Actions

  private func recordIgnoredSuggestionIfNeeded(
    digest: String,
    category: CleanupCategory,
    title: String,
    subtitle: String
  ) {
    let wasAlreadyIgnored =
      ignoredDigests.contains(digest)
      || activeIgnoredItems.contains(where: { item in
        return item.id == digest
      })
    ignoredDigests = ignoredStore.addDigest(digest)
    guard !wasAlreadyIgnored else {
      return
    }

    activeIgnoredItems.append(
      IgnoredCleanupItem(
        digest: digest,
        category: category,
        title: title,
        subtitle: subtitle
      )
    )
  }

  func cachedSearchIndexKeys(for category: CleanupCategory) -> Set<String> {
    switch category {
    case .formatNumbers:
      return Set(searchIndexes.format.keys)
    case .countryCodes:
      return Set(searchIndexes.country.keys)
    case .duplicates:
      return Set(searchIndexes.duplicate.keys)
    case .invalidContacts:
      return Set(searchIndexes.invalid.keys)
    case .cardPolish:
      return Set(searchIndexes.polish.keys)
    case .incompleteCards:
      return Set(searchIndexes.incomplete.keys)
    }
  }

  func ignoreFormatContact(_ contact: Contact) {
    let digest = Self.makeIgnoreDigest(
      category: .formatNumbers,
      targetID: contact.id,
      signature: contact.phoneNumber
    )
    userFormatChecksByID.removeValue(forKey: contact.id)
    if let validIndex = validContacts.firstIndex(where: { candidate in
      return candidate.id == contact.id
    }), !validContacts[validIndex].isChecked {
      isUpdatingValidContactsInternally = true
      validContacts[validIndex].isChecked = true
      isUpdatingValidContactsInternally = false
    }

    isUpdatingSearchIndexesInternally = true
    contactsNeedingFormatting.removeAll { $0.id == contact.id }
    isUpdatingSearchIndexesInternally = false
    searchIndexes.format.removeValue(forKey: contact.id)
    recordIgnoredSuggestionIfNeeded(
      digest: digest,
      category: .formatNumbers,
      title: contact.name,
      subtitle: contact.phoneNumber
    )
    normalizeSelectedCategoryIfNeeded()
  }

  func ignoreCountryCodeItem(_ item: CountryCodeItem) {
    let digest = Self.makeIgnoreDigest(
      category: .countryCodes,
      targetID: item.id,
      signature: item.contact.phoneNumber
    )
    isUpdatingSearchIndexesInternally = true
    countryCodeItems.removeAll { $0.id == item.id }
    isUpdatingSearchIndexesInternally = false
    searchIndexes.country.removeValue(forKey: item.id)
    userCountryChecksByID.removeValue(forKey: item.id)
    manualCountryOverridesByID.removeValue(forKey: item.id)
    recordIgnoredSuggestionIfNeeded(
      digest: digest,
      category: .countryCodes,
      title: item.contact.name,
      subtitle: item.contact.phoneNumber
    )
    normalizeSelectedCategoryIfNeeded()
  }

  func ignoreDuplicateGroup(_ group: DuplicateGroup) {
    let digest = Self.makeIgnoreDigest(
      category: .duplicates,
      targetID: group.id,
      signature: group.ignoreSignature
    )
    isUpdatingSearchIndexesInternally = true
    duplicateGroups.removeAll { $0.id == group.id }
    isUpdatingSearchIndexesInternally = false
    searchIndexes.duplicate.removeValue(forKey: group.id)
    userDuplicateChecksByID.removeValue(forKey: group.id)
    duplicateCustomizationsByID.removeValue(forKey: group.id)
    recordIgnoredSuggestionIfNeeded(
      digest: digest,
      category: .duplicates,
      title: group.mergedPreview.displayName,
      subtitle: "\(group.cardCount) cards • \(group.reason)"
    )
    reconcilePendingBatchConfirmations()
    normalizeSelectedCategoryIfNeeded()
  }

  func ignoreInvalidItem(_ item: InvalidNumberItem) {
    let digest = Self.makeIgnoreDigest(
      category: .invalidContacts,
      targetID: item.id,
      signature: item.contact.phoneNumber
    )
    isUpdatingSearchIndexesInternally = true
    invalidContacts.removeAll { $0.id == item.id }
    isUpdatingSearchIndexesInternally = false
    searchIndexes.invalid.removeValue(forKey: item.id)
    precomputedInvalidItemsByID.removeValue(forKey: item.id)
    recordIgnoredSuggestionIfNeeded(
      digest: digest,
      category: .invalidContacts,
      title: item.contact.name,
      subtitle: item.contact.phoneNumber
    )
    normalizeSelectedCategoryIfNeeded()
  }

  func ignoreCardPolishItem(_ item: CardPolishItem) {
    let digest = Self.makeIgnoreDigest(
      category: .cardPolish,
      targetID: item.id,
      signature: item.changeSignature
    )
    isUpdatingSearchIndexesInternally = true
    cardPolishItems.removeAll { $0.id == item.id }
    isUpdatingSearchIndexesInternally = false
    searchIndexes.polish.removeValue(forKey: item.id)
    userCardPolishChecksByID.removeValue(forKey: item.id)
    recordIgnoredSuggestionIfNeeded(
      digest: digest,
      category: .cardPolish,
      title: item.proposedDisplayName,
      subtitle: item.badgesSummary
    )
    normalizeSelectedCategoryIfNeeded()
  }

  func ignoreIncompleteCardItem(_ item: IncompleteCardItem) {
    let digest = Self.makeIgnoreDigest(
      category: .incompleteCards,
      targetID: item.id,
      signature: item.stateSignature
    )
    isUpdatingSearchIndexesInternally = true
    incompleteCardItems.removeAll { $0.id == item.id }
    isUpdatingSearchIndexesInternally = false
    searchIndexes.incomplete.removeValue(forKey: item.id)
    userIncompleteChecksByID.removeValue(forKey: item.id)
    recordIgnoredSuggestionIfNeeded(
      digest: digest,
      category: .incompleteCards,
      title: item.displayTitle,
      subtitle: item.kind.badgeTitle
    )
    reconcilePendingBatchConfirmations()
    normalizeSelectedCategoryIfNeeded()
  }

  func restoreIgnoredSuggestion(digest: String) {
    ignoredDigests = ignoredStore.removeDigest(digest)
    activeIgnoredItems.removeAll { item in
      return item.digest == digest
    }
    rebuildContactsNeedingFormatting(from: validContacts)
    startBackgroundFetch(
      queueReloadIfRunning: true,
      preservePendingCountryFlag: true
    )
  }

  func restoreAllIgnoredSuggestions() {
    ignoredStore.clearAll()
    ignoredDigests = []
    activeIgnoredItems = []
    rebuildContactsNeedingFormatting(from: validContacts)
    startBackgroundFetch(
      queueReloadIfRunning: true,
      preservePendingCountryFlag: true
    )
  }

  // MARK: - Undo & vCard Backup Actions

  func awaitPendingEvaluations(awaitActiveFetch: Bool = true) async -> Bool {
    while !Task.isCancelled {
      if awaitActiveFetch && isLoading {
        await startOrJoinFetchLoop()
        continue
      }

      if let activeReevaluation = reevaluationTask {
        await activeReevaluation.value
        continue
      }

      break
    }

    if Task.isCancelled {
      return false
    }

    if (awaitActiveFetch && isLoading) || reevaluationTask != nil || isReevaluating {
      return false
    }

    return true
  }

  func undoLastAction() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard let latest = undoStack.first else {
      return
    }

    isApplyingUndo = true
    defer {
      isApplyingUndo = false
    }

    let result = await contactStore.applyUndoOperation(latest.operation)
    if !result.recreatedIdentifierMap.isEmpty {
      for index in undoStack.indices {
        undoStack[index] = undoStack[index].remappingIdentifiers(
          result.recreatedIdentifierMap
        )
      }
    }

    if let latestIndex = undoStack.firstIndex(where: { entry in
      return entry.id == latest.id
    }) {
      if result.failedCount == 0 {
        let shouldPopEntry: Bool
        if result.succeededCount > 0 {
          shouldPopEntry = true
        } else if result.missingTargetCount > 0 {
          shouldPopEntry = true
        } else if !result.succeededIdentifiers.isEmpty {
          if let remainingEntry = undoStack[latestIndex].pruningCompletedIdentifiers(
            result.succeededIdentifiers
          ) {
            undoStack[latestIndex] = remainingEntry
            shouldPopEntry = false
          } else {
            shouldPopEntry = true
          }
        } else if latest.operation.isEmpty {
          shouldPopEntry = true
        } else {
          shouldPopEntry = false
        }

        if shouldPopEntry {
          undoStack.remove(at: latestIndex)
          if undoStack.isEmpty || latestIndex == 0 {
            latestUndoBannerTitle = nil
          }
        }
      } else if !result.succeededIdentifiers.isEmpty {
        if let remainingEntry = undoStack[latestIndex].pruningCompletedIdentifiers(
          result.succeededIdentifiers
        ) {
          undoStack[latestIndex] = remainingEntry
        } else {
          undoStack.remove(at: latestIndex)
          if undoStack.isEmpty || latestIndex == 0 {
            latestUndoBannerTitle = nil
          }
        }
      }
    } else if undoStack.isEmpty {
      latestUndoBannerTitle = nil
    }

    if result.failedCount > 0 {
      recordSaveErrorIfNeeded(result: result, itemLabel: "undo change")
      if result.missingTargetCount > 0, let existingMessage = operationErrorMessage {
        let missingPhrase: String
        if result.missingTargetCount == 1 {
          missingPhrase = "1 contact was"
        } else {
          missingPhrase = "\(result.missingTargetCount) contacts were"
        }

        operationErrorMessage =
          "\(existingMessage) Additionally, \(missingPhrase) deleted outside Clean Dial and could not be restored."
      }
    } else if result.missingTargetCount > 0 {
      let contactPhrase: String
      if result.missingTargetCount == 1 {
        contactPhrase = "1 contact was"
      } else {
        contactPhrase = "\(result.missingTargetCount) contacts were"
      }

      operationErrorMessage =
        "\(contactPhrase) deleted outside Clean Dial and could not be restored."
    }

    await reloadContactsAfterChange()
  }

  func prepareVCardBackupDocument() async -> VCardBackupDocument? {
    guard await awaitPendingEvaluations() else {
      return nil
    }

    let snapshotContacts = allUniqueDeviceContactsCache
    guard !snapshotContacts.isEmpty else {
      operationErrorMessage = "There are no contacts available to export."
      return nil
    }

    do {
      let storeRef = contactStore
      let exportTask = Task.detached(priority: .userInitiated) {
        try VCardBackupExporter.makeVCardData(
          from: snapshotContacts,
          thumbnailProvider: { identifiers in
            return storeRef.fetchThumbnailImageData(forContactIdentifiers: identifiers)
          }
        )
      }
      let data = try await withTaskCancellationHandler {
        try await exportTask.value
      } onCancel: {
        exportTask.cancel()
      }

      guard !Task.isCancelled else {
        return nil
      }

      return VCardBackupDocument(data: data)
    } catch is CancellationError {
      return nil
    } catch {
      if Task.isCancelled {
        return nil
      }

      operationErrorMessage = "Could not build the vCard backup archive on-device."
      return nil
    }
  }

  func pushUndoEntry(
    title: String,
    detail: String,
    operation: ContactUndoOperation
  ) {
    guard !operation.isEmpty else {
      return
    }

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

  // MARK: - Selection Cache Synchronization Helpers

  private func updateFormatFilterCacheSelection(
    priorVersion: Int,
    contactID: String,
    isChecked: Bool
  ) {
    let currentQuery = searchText
    guard let cache = formatFilterCache,
      cache.query == currentQuery,
      cache.version == priorVersion
    else {
      return
    }

    var updatedCache = cache
    formatFilterCache = nil
    if let cachedIndex = updatedCache.items.firstIndex(where: { $0.id == contactID }) {
      updatedCache.items[cachedIndex].isChecked = isChecked
    }

    updatedCache.version = formatListVersion
    formatFilterCache = updatedCache
  }

  private func updateFormatFilterCacheSelections(
    priorVersion: Int,
    activeIDs: Set<String>,
    isChecked: Bool
  ) {
    let currentQuery = searchText
    guard let cache = formatFilterCache,
      cache.query == currentQuery,
      cache.version == priorVersion
    else {
      return
    }

    var updatedCache = cache
    formatFilterCache = nil
    for index in updatedCache.items.indices {
      if activeIDs.contains(updatedCache.items[index].id) {
        updatedCache.items[index].isChecked = isChecked
      }
    }

    updatedCache.version = formatListVersion
    formatFilterCache = updatedCache
  }

  private func updatePartitionedFilterCacheSelection<Item: Identifiable>(
    _ cacheSlot: inout PartitionedSliceCache<Item>?,
    priorVersion: Int,
    newVersion: Int,
    itemID: Item.ID,
    isChecked: Bool,
    isCheckedKeyPath: WritableKeyPath<Item, Bool>
  ) {
    let currentQuery = searchText
    guard let cache = cacheSlot,
      cache.query == currentQuery,
      cache.version == priorVersion
    else {
      return
    }

    var updatedCache = cache
    cacheSlot = nil
    if var allItems = updatedCache.all {
      updatedCache.all = nil
      if let allIndex = allItems.firstIndex(where: { $0.id == itemID }) {
        allItems[allIndex][keyPath: isCheckedKeyPath] = isChecked
      }

      updatedCache.all = allItems
    }

    if let readyIndex = updatedCache.ready.firstIndex(where: { $0.id == itemID }) {
      updatedCache.ready[readyIndex][keyPath: isCheckedKeyPath] = isChecked
    } else if let reviewIndex = updatedCache.needsReview.firstIndex(where: { $0.id == itemID }) {
      updatedCache.needsReview[reviewIndex][keyPath: isCheckedKeyPath] = isChecked
    }

    updatedCache.version = newVersion
    cacheSlot = updatedCache
  }

  private func updatePartitionedFilterCacheSelections<Item: Identifiable>(
    _ cacheSlot: inout PartitionedSliceCache<Item>?,
    priorVersion: Int,
    newVersion: Int,
    visibleIDs: Set<Item.ID>,
    isChecked: Bool,
    isCheckedKeyPath: WritableKeyPath<Item, Bool>,
    isReady: (Item) -> Bool
  ) {
    let currentQuery = searchText
    guard let cache = cacheSlot,
      cache.query == currentQuery,
      cache.version == priorVersion
    else {
      return
    }

    var updatedCache = cache
    cacheSlot = nil
    if var allItems = updatedCache.all {
      updatedCache.all = nil
      for index in allItems.indices {
        guard visibleIDs.contains(allItems[index].id) else {
          continue
        }

        if isReady(allItems[index]) {
          allItems[index][keyPath: isCheckedKeyPath] = isChecked
        } else if !isChecked && allItems[index][keyPath: isCheckedKeyPath] {
          allItems[index][keyPath: isCheckedKeyPath] = false
        }
      }

      updatedCache.all = allItems
    }

    for index in updatedCache.ready.indices {
      if visibleIDs.contains(updatedCache.ready[index].id) {
        updatedCache.ready[index][keyPath: isCheckedKeyPath] = isChecked
      }
    }

    if !isChecked {
      for index in updatedCache.needsReview.indices {
        if visibleIDs.contains(updatedCache.needsReview[index].id)
          && updatedCache.needsReview[index][keyPath: isCheckedKeyPath]
        {
          updatedCache.needsReview[index][keyPath: isCheckedKeyPath] = false
        }
      }
    }

    updatedCache.version = newVersion
    cacheSlot = updatedCache
  }

  // MARK: - Formatting Selection Actions

  func toggleSelection(for contactID: String) {
    guard let index = validContacts.firstIndex(where: { $0.id == contactID }) else {
      return
    }

    let updatedState = !validContacts[index].isChecked
    isUpdatingValidContactsInternally = true
    validContacts[index].isChecked = updatedState
    isUpdatingValidContactsInternally = false
    if let formattingIndex = contactsNeedingFormatting.firstIndex(where: { $0.id == contactID }) {
      let priorVersion = formatListVersion
      isUpdatingSearchIndexesInternally = true
      contactsNeedingFormatting[formattingIndex].isChecked = updatedState
      isUpdatingSearchIndexesInternally = false
      updateFormatFilterCacheSelection(
        priorVersion: priorVersion,
        contactID: contactID,
        isChecked: updatedState
      )
    }

    userFormatChecksByID[contactID] = SavedPhoneCheck(
      rawPhoneNumber: validContacts[index].phoneNumber,
      isChecked: updatedState
    )
  }

  func setAllPendingContactsChecked(_ isChecked: Bool) {
    let activeIDs = Set(filteredContactsNeedingFormatting.map(\.id))
    guard !activeIDs.isEmpty else {
      return
    }

    var updatedValidContacts = validContacts
    var didChangeValid = false
    for index in updatedValidContacts.indices {
      let contactID = updatedValidContacts[index].id
      if activeIDs.contains(contactID) {
        if updatedValidContacts[index].isChecked != isChecked {
          updatedValidContacts[index].isChecked = isChecked
          didChangeValid = true
        }

        userFormatChecksByID[contactID] = SavedPhoneCheck(
          rawPhoneNumber: updatedValidContacts[index].phoneNumber,
          isChecked: isChecked
        )
      }
    }

    if didChangeValid {
      isUpdatingValidContactsInternally = true
      validContacts = updatedValidContacts
      isUpdatingValidContactsInternally = false
    }

    var updatedFormatting = contactsNeedingFormatting
    var didChangeFormatting = false
    for index in updatedFormatting.indices {
      if activeIDs.contains(updatedFormatting[index].id) {
        if updatedFormatting[index].isChecked != isChecked {
          updatedFormatting[index].isChecked = isChecked
          didChangeFormatting = true
        }
      }
    }

    if didChangeFormatting {
      let priorVersion = formatListVersion
      isUpdatingSearchIndexesInternally = true
      contactsNeedingFormatting = updatedFormatting
      isUpdatingSearchIndexesInternally = false
      updateFormatFilterCacheSelections(
        priorVersion: priorVersion,
        activeIDs: activeIDs,
        isChecked: isChecked
      )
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

    let priorVersion = countryListVersion
    isUpdatingSearchIndexesInternally = true
    countryCodeItems[index].isChecked.toggle()
    isUpdatingSearchIndexesInternally = false
    let newState = countryCodeItems[index].isChecked
    updatePartitionedFilterCacheSelection(
      &countryFilterCache,
      priorVersion: priorVersion,
      newVersion: countryListVersion,
      itemID: itemID,
      isChecked: newState,
      isCheckedKeyPath: \.isChecked
    )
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
    let visibleIDs = Set(visibleCountryCodeItems.map(\.id))
    guard !visibleIDs.isEmpty else {
      return
    }

    var updatedItems = countryCodeItems
    var didChange = false
    for index in updatedItems.indices {
      let itemID = updatedItems[index].id
      guard visibleIDs.contains(itemID) else {
        continue
      }

      let rawPhone = updatedItems[index].contact.phoneNumber
      if updatedItems[index].isReadyToApply {
        if updatedItems[index].isChecked != isChecked {
          updatedItems[index].isChecked = isChecked
          didChange = true
        }

        userCountryChecksByID[itemID] = SavedPhoneCheck(
          rawPhoneNumber: rawPhone,
          isChecked: isChecked
        )
        if updatedItems[index].isUserOverridden {
          manualCountryOverridesByID[itemID] = SavedCountryOverride(
            rawPhoneNumber: rawPhone,
            candidate: updatedItems[index].selectedCandidate,
            isChecked: isChecked
          )
        }
      } else if !isChecked && updatedItems[index].isChecked {
        updatedItems[index].isChecked = false
        didChange = true
        userCountryChecksByID[itemID] = SavedPhoneCheck(
          rawPhoneNumber: rawPhone,
          isChecked: false
        )
      }
    }

    if didChange {
      let priorVersion = countryListVersion
      isUpdatingSearchIndexesInternally = true
      countryCodeItems = updatedItems
      isUpdatingSearchIndexesInternally = false
      updatePartitionedFilterCacheSelections(
        &countryFilterCache,
        priorVersion: priorVersion,
        newVersion: countryListVersion,
        visibleIDs: visibleIDs,
        isChecked: isChecked,
        isCheckedKeyPath: \.isChecked,
        isReady: \.isReadyToApply
      )
    }
  }

  func hasCachedCountrySearchDocument(for itemID: String) -> Bool {
    if searchIndexes.country[itemID] == nil {
      return false
    } else {
      return true
    }
  }

  func hasCachedFormatSearchDocument(for itemID: String) -> Bool {
    if searchIndexes.format[itemID] == nil {
      return false
    } else {
      return true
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

    isUpdatingSearchIndexesInternally = true
    defer {
      isUpdatingSearchIndexesInternally = false
    }

    if let existingMatch {
      countryCodeItems[index].selectedCandidate = existingMatch
    } else if let overrideCandidate = CountryCodeResolver.makeOverrideCandidate(
      for: countryCodeItems[index].contact,
      regionCode: upper,
      defaultRegionCode: defaultCountryRegionCode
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
    searchIndexes.country.removeValue(forKey: itemID)
    manualCountryOverridesByID[itemID] = SavedCountryOverride(
      rawPhoneNumber: rawPhone,
      candidate: countryCodeItems[index].selectedCandidate,
      isChecked: true
    )
    userCountryChecksByID[itemID] = SavedPhoneCheck(
      rawPhoneNumber: rawPhone,
      isChecked: true
    )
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

    scheduleCachedReevaluation()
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
    scheduleCachedReevaluation()
  }

  // MARK: - Duplicate Selection, Customization & Merge Actions

  func toggleDuplicateGroupSelection(for groupID: String) {
    guard let index = duplicateGroups.firstIndex(where: { $0.id == groupID }) else {
      return
    }

    let priorVersion = duplicateGroupsRevision
    isUpdatingSearchIndexesInternally = true
    duplicateGroups[index].isChecked.toggle()
    isUpdatingSearchIndexesInternally = false
    let newState = duplicateGroups[index].isChecked
    updatePartitionedFilterCacheSelection(
      &duplicateFilterCache,
      priorVersion: priorVersion,
      newVersion: duplicateGroupsRevision,
      itemID: groupID,
      isChecked: newState,
      isCheckedKeyPath: \.isChecked
    )
    userDuplicateChecksByID[groupID] = SavedDuplicateCheck(
      isChecked: newState,
      wasNeedsReview: duplicateGroups[index].needsReview
    )
    reconcilePendingBatchConfirmations()
  }

  func setAllReadyDuplicateGroupsChecked(_ isChecked: Bool) {
    let visibleIDs = Set(visibleDuplicateGroups.map(\.id))
    guard !visibleIDs.isEmpty else {
      return
    }

    var updatedGroups = duplicateGroups
    var didChange = false
    for index in updatedGroups.indices {
      let groupID = updatedGroups[index].id
      guard visibleIDs.contains(groupID) else {
        continue
      }

      if updatedGroups[index].isReadyToMerge {
        if updatedGroups[index].isChecked != isChecked {
          updatedGroups[index].isChecked = isChecked
          didChange = true
        }

        userDuplicateChecksByID[groupID] = SavedDuplicateCheck(
          isChecked: isChecked,
          wasNeedsReview: false
        )
      } else if !isChecked && updatedGroups[index].isChecked {
        updatedGroups[index].isChecked = false
        didChange = true
        userDuplicateChecksByID[groupID] = SavedDuplicateCheck(
          isChecked: false,
          wasNeedsReview: true
        )
      }
    }

    if didChange {
      let priorVersion = duplicateGroupsRevision
      isUpdatingSearchIndexesInternally = true
      duplicateGroups = updatedGroups
      isUpdatingSearchIndexesInternally = false
      updatePartitionedFilterCacheSelections(
        &duplicateFilterCache,
        priorVersion: priorVersion,
        newVersion: duplicateGroupsRevision,
        visibleIDs: visibleIDs,
        isChecked: isChecked,
        isCheckedKeyPath: \.isChecked,
        isReady: \.isReadyToMerge
      )
    }

    reconcilePendingBatchConfirmations()
  }

  func updateDuplicateGroupCustomization(
    _ customization: DuplicateMergeCustomization,
    for groupID: String
  ) {
    guard let index = duplicateGroups.firstIndex(where: { $0.id == groupID }) else {
      return
    }

    let rebuilt = ContactMerger.rebuildDuplicateGroup(
      duplicateGroups[index],
      with: customization,
      defaultRegionCode: defaultCountryRegionCode,
      pinnedRegionCodes: pinnedCountryRegionCodes,
      countryProfile: countryProfile
    )
    isUpdatingSearchIndexesInternally = true
    duplicateGroups[index] = rebuilt
    isUpdatingSearchIndexesInternally = false
    searchIndexes.duplicate.removeValue(forKey: groupID)

    if rebuilt.customization.isDefault {
      duplicateCustomizationsByID.removeValue(forKey: groupID)
    } else {
      duplicateCustomizationsByID[groupID] = rebuilt.customization
    }

    reconcilePendingBatchConfirmations()
  }

  var hasPendingBatchMergeConfirmation: Bool {
    if pendingBatchMergeTargets.isEmpty {
      return false
    } else {
      return true
    }
  }

  var pendingMergeConfirmationCount: Int {
    return pendingBatchMergeTargets.count
  }

  @discardableResult
  func prepareBatchDuplicateMergeConfirmation() -> [ConfirmedBatchTarget] {
    guard !isBusy else {
      pendingBatchMergeTargets = []
      return []
    }

    let snapshot = visibleDuplicateGroups
      .filter(\.isChecked)
      .map { group in
        ConfirmedBatchTarget(id: group.id, signature: group.confirmationSignature)
      }
    pendingBatchMergeTargets = snapshot
    return snapshot
  }

  func cancelBatchDuplicateMergeConfirmation() {
    pendingBatchMergeTargets = []
  }

  var hasPendingSingleMergeConfirmation: Bool {
    if pendingSingleMergeTarget == nil {
      return false
    } else {
      return true
    }
  }

  @discardableResult
  func prepareSingleDuplicateMergeConfirmation(for groupID: String) -> ConfirmedBatchTarget? {
    guard
      !isBusy,
      let group = duplicateGroups.first(where: { candidate in
        return candidate.id == groupID
      })
    else {
      pendingSingleMergeTarget = nil
      return nil
    }

    let snapshot = ConfirmedBatchTarget(id: group.id, signature: group.confirmationSignature)
    pendingSingleMergeTarget = snapshot
    return snapshot
  }

  func cancelSingleDuplicateMergeConfirmation() {
    pendingSingleMergeTarget = nil
  }

  func confirmPendingSingleDuplicateMerge() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard let target = pendingSingleMergeTarget else {
      return
    }

    pendingSingleMergeTarget = nil
    await mergeSingleDuplicateGroup(
      id: target.id,
      expectedSignature: target.signature
    )
  }

  func confirmPendingBatchDuplicateMerge() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    let targets = pendingBatchMergeTargets
    guard !targets.isEmpty else {
      return
    }

    var signatureByID: [String: String] = [:]
    for target in targets {
      signatureByID[target.id] = target.signature
    }

    let selectedGroups = visibleDuplicateGroups.filter { group in
      guard group.isChecked, let expectedSignature = signatureByID[group.id] else {
        return false
      }

      return group.confirmationSignature == expectedSignature
    }

    guard !selectedGroups.isEmpty else {
      pendingBatchMergeTargets = []
      return
    }

    pendingBatchMergeTargets = []
    await executeDuplicateMergeGroups(selectedGroups)
  }

  func mergeSelectedDuplicates(confirmedGroupIDs: Set<String>? = nil) async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    let selectedGroups: [DuplicateGroup]
    if let confirmedGroupIDs {
      selectedGroups = visibleDuplicateGroups.filter { group in
        return group.isChecked && confirmedGroupIDs.contains(group.id)
      }
    } else {
      selectedGroups = visibleDuplicateGroups.filter(\.isChecked)
    }

    guard !selectedGroups.isEmpty else {
      return
    }

    await executeDuplicateMergeGroups(selectedGroups)
  }

  func mergeSingleDuplicateGroup(id groupID: String, expectedSignature: String? = nil) async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard let group = duplicateGroups.first(where: { $0.id == groupID }) else {
      return
    }

    if let expectedSignature, group.confirmationSignature != expectedSignature {
      return
    }

    if pendingSingleMergeTarget?.id == groupID {
      pendingSingleMergeTarget = nil
    }

    await executeDuplicateMergeGroups([group])
  }

  func executeDuplicateMergeGroups(_ groupsToMerge: [DuplicateGroup]) async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    var preparedGroups: [(group: DuplicateGroup, survivor: CNContact, absorbed: [CNContact])] = []
    preparedGroups.reserveCapacity(groupsToMerge.count)
    var allAbsorbed: [CNContact] = []
    var seenAbsorbedIDs: Set<String> = []
    for group in groupsToMerge {
      let survivorID = group.mergeOperation.survivorIdentifier
      guard let survivor = group.sourceContacts.first(where: { $0.identifier == survivorID }) else {
        continue
      }

      let absorbed = group.sourceContacts.filter { $0.identifier != survivorID }
      preparedGroups.append((group: group, survivor: survivor, absorbed: absorbed))
      for contact in absorbed {
        if seenAbsorbedIDs.insert(contact.identifier).inserted {
          allAbsorbed.append(contact)
        }
      }
    }

    guard !preparedGroups.isEmpty else {
      return
    }

    isApplyingMutation = true
    defer {
      isApplyingMutation = false
    }

    let survivorIdentifiers = Set(preparedGroups.map(\.group.mergeOperation.survivorIdentifier))
    let groupSnapshot = await contactStore.loadGroupMembershipSnapshot()
    guard !Task.isCancelled && !isApplyingUndo else {
      return
    }

    let survivorGroupIDsByID: [String: Set<String>]
    if let groupSnapshot {
      survivorGroupIDsByID = groupSnapshot.groupIdentifiers(
        forContactIdentifiers: survivorIdentifiers
      )
    } else {
      survivorGroupIDsByID = await contactStore.fetchGroupIdentifiers(
        forContactIdentifiers: survivorIdentifiers
      )
      guard !Task.isCancelled && !isApplyingUndo else {
        return
      }
    }

    let snapshotsByTargetID: [String: [DeletedContactUndoSnapshot]]
    if allAbsorbed.isEmpty {
      snapshotsByTargetID = [:]
    } else {
      let allAbsorbedSnapshots = await contactStore.captureDeletedSnapshots(
        for: allAbsorbed,
        groupMembershipSnapshot: groupSnapshot
      )
      guard !Task.isCancelled && !isApplyingUndo else {
        return
      }

      var bucketed: [String: [DeletedContactUndoSnapshot]] = [:]
      for snapshot in allAbsorbedSnapshots {
        bucketed[snapshot.sourceTargetIdentifier, default: []].append(snapshot)
      }

      snapshotsByTargetID = bucketed
    }

    var photoMetadata: [(hadPhoto: Bool, donatedPhoto: Bool)] = []
    photoMetadata.reserveCapacity(preparedGroups.count)
    var survivorsNeedingFullResPhoto: [CNContact] = []
    for entry in preparedGroups {
      let survivor = entry.survivor
      let survivorID = entry.group.mergeOperation.survivorIdentifier
      let hadPhoto: Bool
      if survivor.isKeyAvailable(CNContactImageDataAvailableKey) && survivor.imageDataAvailable {
        hadPhoto = true
      } else if survivor.isKeyAvailable(CNContactImageDataKey),
        let imageData = survivor.imageData,
        !imageData.isEmpty
      {
        hadPhoto = true
      } else if survivor.isKeyAvailable(CNContactThumbnailImageDataKey),
        let thumbnailData = survivor.thumbnailImageData,
        !thumbnailData.isEmpty
      {
        hadPhoto = true
      } else {
        hadPhoto = false
      }

      let donatedPhoto: Bool
      if let donorID = entry.group.mergeOperation.photoDonorIdentifier, donorID != survivorID {
        donatedPhoto = true
      } else {
        donatedPhoto = false
      }

      photoMetadata.append((hadPhoto: hadPhoto, donatedPhoto: donatedPhoto))
      if hadPhoto && donatedPhoto {
        survivorsNeedingFullResPhoto.append(survivor)
      }
    }

    let fullResPhotosByID: [String: Data]
    if survivorsNeedingFullResPhoto.isEmpty {
      fullResPhotosByID = [:]
    } else {
      fullResPhotosByID = await contactStore.fetchFullResolutionImageData(
        forContacts: survivorsNeedingFullResPhoto
      )
      guard !Task.isCancelled && !isApplyingUndo else {
        return
      }
    }

    var undoSnapshots: [MergeGroupUndoSnapshot] = []
    undoSnapshots.reserveCapacity(preparedGroups.count)
    for (index, entry) in preparedGroups.enumerated() {
      let group = entry.group
      let survivor = entry.survivor
      let survivorID = group.mergeOperation.survivorIdentifier
      var absorbedSnapshots: [DeletedContactUndoSnapshot] = []
      for contact in entry.absorbed {
        if let matching = snapshotsByTargetID[contact.identifier] {
          absorbedSnapshots.append(contentsOf: matching)
        }
      }

      let meta = photoMetadata[index]
      let originalSurvivorPhoto: Data?
      if meta.hadPhoto && meta.donatedPhoto,
        let fetchedData = fullResPhotosByID[survivor.identifier],
        !fetchedData.isEmpty
      {
        originalSurvivorPhoto = fetchedData
      } else {
        originalSurvivorPhoto = nil
      }

      undoSnapshots.append(
        MergeGroupUndoSnapshot(
          originalSurvivor: survivor,
          originalSurvivorImageData: originalSurvivorPhoto,
          survivorOriginallyHadPhoto: meta.hadPhoto,
          photoWasDonated: meta.donatedPhoto,
          originalSurvivorGroupIdentifiers: survivorGroupIDsByID[survivorID] ?? [],
          absorbedSnapshots: absorbedSnapshots
        )
      )
    }

    guard !Task.isCancelled && !isApplyingUndo else {
      return
    }

    let operations = preparedGroups.map(\.group.mergeOperation)
    let result = await contactStore.mergeDuplicateGroups(
      operations,
      groupMembershipSnapshot: groupSnapshot
    )
    if result.succeededCount > 0 {
      let recordedUndoSnapshots: [MergeGroupUndoSnapshot]
      if result.failedCount == 0 {
        recordedUndoSnapshots = undoSnapshots
        for entry in preparedGroups {
          userDuplicateChecksByID.removeValue(forKey: entry.group.id)
          duplicateCustomizationsByID.removeValue(forKey: entry.group.id)
        }
      } else {
        recordedUndoSnapshots = undoSnapshots.filter {
          result.succeededIdentifiers.contains($0.originalSurvivor.identifier)
        }
        for entry in preparedGroups
        where result.succeededIdentifiers.contains(entry.group.mergeOperation.survivorIdentifier) {
          userDuplicateChecksByID.removeValue(forKey: entry.group.id)
          duplicateCustomizationsByID.removeValue(forKey: entry.group.id)
        }
      }

      if !recordedUndoSnapshots.isEmpty {
        let groupWord: String
        if result.succeededCount == 1 {
          groupWord = "duplicate group"
        } else {
          groupWord = "duplicate groups"
        }

        pushUndoEntry(
          title: "Merged \(result.succeededCount) \(groupWord)",
          detail: "Restores original primary and merged cards",
          operation: .revertDuplicateMerges(recordedUndoSnapshots)
        )
      }

      markCleanupCompletedForRating()
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "duplicate group")
    await reloadContactsAfterChange()
  }

  // MARK: - Inline Invalid Number Repair Actions

  func applyInvalidRepair(for itemID: String) async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard let contact = invalidContacts.first(where: { $0.id == itemID }) else {
      return
    }

    let item = invalidNumberItem(for: contact)
    guard let action = item.repairAction else {
      return
    }

    if action == .keepShortCode {
      ignoreInvalidItem(item)
      return
    }

    guard let repairedMutable = InvalidNumberAnalyzer.makeRepairedContact(
      for: item,
      defaultRegionCode: defaultCountryRegionCode
    ) else {
      return
    }

    isApplyingMutation = true
    defer {
      isApplyingMutation = false
    }

    let originalContact = item.contact.deviceContact
    let result = await contactStore.saveModifiedContacts([repairedMutable])
    if result.succeededCount > 0 {
      pushUndoEntry(
        title: "Repaired \(item.contact.name)",
        detail: "\(item.contact.phoneNumber) → \(item.proposedPreview ?? "Updated")",
        operation: .makeRestoreModified([originalContact])
      )
      markCleanupCompletedForRating()
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "invalid number")
    await reloadContactsAfterChange()
  }

  // MARK: - Card Polish Selection & Save Actions

  func toggleCardPolishSelection(for itemID: String) {
    guard let index = cardPolishItems.firstIndex(where: { $0.id == itemID }) else {
      return
    }

    let priorVersion = polishListVersion
    isUpdatingSearchIndexesInternally = true
    cardPolishItems[index].isChecked.toggle()
    isUpdatingSearchIndexesInternally = false
    let newState = cardPolishItems[index].isChecked
    updatePartitionedFilterCacheSelection(
      &polishFilterCache,
      priorVersion: priorVersion,
      newVersion: polishListVersion,
      itemID: itemID,
      isChecked: newState,
      isCheckedKeyPath: \.isChecked
    )
    userCardPolishChecksByID[itemID] = SavedCardCheck(
      signature: cardPolishItems[index].changeSignature,
      isChecked: newState,
      wasNeedsReview: cardPolishItems[index].needsReview
    )
  }

  func setAllReadyCardPolishChecked(_ isChecked: Bool) {
    let visibleIDs = Set(visibleCardPolishItems.map(\.id))
    guard !visibleIDs.isEmpty else {
      return
    }

    var updatedItems = cardPolishItems
    var didChange = false
    for index in updatedItems.indices {
      let itemID = updatedItems[index].id
      guard visibleIDs.contains(itemID) else {
        continue
      }

      if updatedItems[index].isReadyToApply {
        if updatedItems[index].isChecked != isChecked {
          updatedItems[index].isChecked = isChecked
          didChange = true
        }

        userCardPolishChecksByID[itemID] = SavedCardCheck(
          signature: updatedItems[index].changeSignature,
          isChecked: isChecked,
          wasNeedsReview: false
        )
      } else if !isChecked && updatedItems[index].isChecked {
        updatedItems[index].isChecked = false
        didChange = true
        userCardPolishChecksByID[itemID] = SavedCardCheck(
          signature: updatedItems[index].changeSignature,
          isChecked: false,
          wasNeedsReview: true
        )
      }
    }

    if didChange {
      let priorVersion = polishListVersion
      isUpdatingSearchIndexesInternally = true
      cardPolishItems = updatedItems
      isUpdatingSearchIndexesInternally = false
      updatePartitionedFilterCacheSelections(
        &polishFilterCache,
        priorVersion: priorVersion,
        newVersion: polishListVersion,
        visibleIDs: visibleIDs,
        isChecked: isChecked,
        isCheckedKeyPath: \.isChecked,
        isReady: \.isReadyToApply
      )
    }
  }

  func saveCardPolish() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    let selectedItems = visibleCardPolishItems.filter(\.isChecked)
    guard !selectedItems.isEmpty else {
      return
    }

    isApplyingMutation = true
    defer {
      isApplyingMutation = false
    }

    let originalContacts = selectedItems.map(\.sourceContact)
    let mutables = selectedItems.map(\.updatedMutableContact)
    let result = await contactStore.saveModifiedContacts(mutables)
    if result.succeededCount > 0 {
      let recordedOriginals: [CNContact]
      if result.failedCount == 0 {
        recordedOriginals = originalContacts
        for item in selectedItems {
          userCardPolishChecksByID.removeValue(forKey: item.id)
        }
      } else if !result.succeededIdentifiers.isEmpty {
        recordedOriginals = originalContacts.filter {
          result.succeededIdentifiers.contains($0.identifier)
        }
        for item in selectedItems where result.succeededIdentifiers.contains(item.id) {
          userCardPolishChecksByID.removeValue(forKey: item.id)
        }
      } else {
        recordedOriginals = []
      }

      let cardWord: String
      if result.succeededCount == 1 {
        cardWord = "contact"
      } else {
        cardWord = "contacts"
      }

      if !recordedOriginals.isEmpty {
        pushUndoEntry(
          title: "Polished \(result.succeededCount) \(cardWord)",
          detail: "Reverts card field, label, and name changes",
          operation: .makeRestoreModified(recordedOriginals)
        )
      }

      markCleanupCompletedForRating()
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "contact")
    await reloadContactsAfterChange()
  }

  // MARK: - Incomplete & Ghost Cards Selection & Removal Actions

  func toggleIncompleteCardSelection(for itemID: String) {
    guard let index = incompleteCardItems.firstIndex(where: { $0.id == itemID }) else {
      return
    }

    let priorVersion = incompleteListVersion
    isUpdatingSearchIndexesInternally = true
    incompleteCardItems[index].isChecked.toggle()
    isUpdatingSearchIndexesInternally = false
    let newState = incompleteCardItems[index].isChecked
    updatePartitionedFilterCacheSelection(
      &incompleteFilterCache,
      priorVersion: priorVersion,
      newVersion: incompleteListVersion,
      itemID: itemID,
      isChecked: newState,
      isCheckedKeyPath: \.isChecked
    )
    userIncompleteChecksByID[itemID] = SavedCardCheck(
      signature: incompleteCardItems[index].stateSignature,
      isChecked: newState,
      wasNeedsReview: !incompleteCardItems[index].kind.isReadyToRemoveByDefault
    )
    reconcilePendingBatchConfirmations()
  }

  func setAllReadyIncompleteCardsChecked(_ isChecked: Bool) {
    let visibleIDs = Set(visibleIncompleteCardItems.map(\.id))
    guard !visibleIDs.isEmpty else {
      return
    }

    var updatedItems = incompleteCardItems
    var didChange = false
    for index in updatedItems.indices {
      let itemID = updatedItems[index].id
      guard visibleIDs.contains(itemID) else {
        continue
      }

      if updatedItems[index].kind.isReadyToRemoveByDefault {
        if updatedItems[index].isChecked != isChecked {
          updatedItems[index].isChecked = isChecked
          didChange = true
        }

        userIncompleteChecksByID[itemID] = SavedCardCheck(
          signature: updatedItems[index].stateSignature,
          isChecked: isChecked,
          wasNeedsReview: false
        )
      } else if !isChecked && updatedItems[index].isChecked {
        updatedItems[index].isChecked = false
        didChange = true
        userIncompleteChecksByID[itemID] = SavedCardCheck(
          signature: updatedItems[index].stateSignature,
          isChecked: false,
          wasNeedsReview: true
        )
      }
    }

    if didChange {
      let priorVersion = incompleteListVersion
      isUpdatingSearchIndexesInternally = true
      incompleteCardItems = updatedItems
      isUpdatingSearchIndexesInternally = false
      updatePartitionedFilterCacheSelections(
        &incompleteFilterCache,
        priorVersion: priorVersion,
        newVersion: incompleteListVersion,
        visibleIDs: visibleIDs,
        isChecked: isChecked,
        isCheckedKeyPath: \.isChecked,
        isReady: { item in
          return item.kind.isReadyToRemoveByDefault
        }
      )
    }

    reconcilePendingBatchConfirmations()
  }

  var hasPendingBatchIncompleteRemovalConfirmation: Bool {
    if pendingBatchIncompleteTargets.isEmpty {
      return false
    } else {
      return true
    }
  }

  var pendingIncompleteRemovalConfirmationCount: Int {
    return pendingBatchIncompleteTargets.count
  }

  @discardableResult
  func prepareBatchIncompleteRemovalConfirmation() -> [ConfirmedBatchTarget] {
    guard !isBusy else {
      pendingBatchIncompleteTargets = []
      return []
    }

    let snapshot = visibleIncompleteCardItems
      .filter(\.isChecked)
      .map { item in
        ConfirmedBatchTarget(id: item.id, signature: item.stateSignature)
      }
    pendingBatchIncompleteTargets = snapshot
    return snapshot
  }

  func cancelBatchIncompleteRemovalConfirmation() {
    pendingBatchIncompleteTargets = []
  }

  func confirmPendingBatchIncompleteRemoval() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    let targets = pendingBatchIncompleteTargets
    guard !targets.isEmpty else {
      return
    }

    var signatureByID: [String: String] = [:]
    for target in targets {
      signatureByID[target.id] = target.signature
    }

    let selectedItems = visibleIncompleteCardItems.filter { item in
      guard item.isChecked, let expectedSignature = signatureByID[item.id] else {
        return false
      }

      return item.stateSignature == expectedSignature
    }

    guard !selectedItems.isEmpty else {
      pendingBatchIncompleteTargets = []
      return
    }

    pendingBatchIncompleteTargets = []
    await executeIncompleteCardRemoval(selectedItems)
  }

  func removeSelectedIncompleteCards(confirmedItemIDs: Set<String>? = nil) async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    let selectedItems: [IncompleteCardItem]
    if let confirmedItemIDs {
      selectedItems = visibleIncompleteCardItems.filter { item in
        return item.isChecked && confirmedItemIDs.contains(item.id)
      }
    } else {
      selectedItems = visibleIncompleteCardItems.filter(\.isChecked)
    }

    guard !selectedItems.isEmpty else {
      return
    }

    await executeIncompleteCardRemoval(selectedItems)
  }

  private func executeIncompleteCardRemoval(_ selectedItems: [IncompleteCardItem]) async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    isApplyingMutation = true
    defer {
      isApplyingMutation = false
    }

    let targets = selectedItems.map(\.contact)
    let undoSnapshots = await contactStore.captureDeletedSnapshots(for: targets)
    guard !Task.isCancelled && !isApplyingUndo else {
      return
    }

    let result = await contactStore.deleteContacts(targets)
    if result.succeededCount > 0 {
      let recordedUndoSnapshots: [DeletedContactUndoSnapshot]
      if result.failedCount == 0 {
        recordedUndoSnapshots = undoSnapshots
        for item in selectedItems {
          userIncompleteChecksByID.removeValue(forKey: item.id)
        }
      } else {
        recordedUndoSnapshots = undoSnapshots.filter {
          result.succeededIdentifiers.contains($0.sourceTargetIdentifier)
        }
        for item in selectedItems where result.succeededIdentifiers.contains(item.id) {
          userIncompleteChecksByID.removeValue(forKey: item.id)
        }
      }

      let cardWord: String
      if result.succeededCount == 1 {
        cardWord = "incomplete card"
      } else {
        cardWord = "incomplete cards"
      }

      if !recordedUndoSnapshots.isEmpty {
        pushUndoEntry(
          title: "Removed \(result.succeededCount) \(cardWord)",
          detail: "Recreates deleted contact cards",
          operation: .recreateDeletedContacts(recordedUndoSnapshots)
        )
      }

      markCleanupCompletedForRating()
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "contact")
    await reloadContactsAfterChange()
  }

  // MARK: - Contact Loading & Saving

  func saveContacts() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard anyContactNeedsFormatting() else {
      return
    }

    let contactsToFormat = filteredContactsNeedingFormatting.filter { $0.isChecked }
    guard !contactsToFormat.isEmpty else {
      return
    }

    isApplyingMutation = true
    defer {
      isApplyingMutation = false
    }

    let originals = Self.uniqueDeviceContacts(from: contactsToFormat)
    let result = await contactStore.saveFormattedContacts(
      contactsToFormat,
      defaultRegionCode: defaultCountryRegionCode
    )
    if result.succeededCount > 0 {
      let recordedOriginals: [CNContact]
      if result.failedCount == 0 {
        recordedOriginals = originals
        for contact in contactsToFormat {
          userFormatChecksByID.removeValue(forKey: contact.id)
        }
      } else if !result.succeededIdentifiers.isEmpty {
        recordedOriginals = originals.filter {
          result.succeededIdentifiers.contains($0.identifier)
        }
        for contact in contactsToFormat
        where result.succeededIdentifiers.contains(contact.deviceContact.identifier) {
          userFormatChecksByID.removeValue(forKey: contact.id)
        }
      } else {
        recordedOriginals = []
      }

      let numWord: String
      if result.succeededCount == 1 {
        numWord = "number"
      } else {
        numWord = "numbers"
      }

      if !recordedOriginals.isEmpty {
        pushUndoEntry(
          title: "Formatted \(result.succeededCount) \(numWord)",
          detail: "Restores previous unformatted phone strings",
          operation: .makeRestoreModified(recordedOriginals)
        )
      }

      markCleanupCompletedForRating()
    }

    recordSaveErrorIfNeeded(result: result, itemLabel: "phone number")
    await reloadContactsAfterChange()
  }

  func saveCountryCodes() async {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    guard await awaitPendingEvaluations() else {
      return
    }

    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    let checkedItems = visibleCountryCodeItems.filter { $0.isChecked }
    guard !checkedItems.isEmpty else {
      return
    }

    isApplyingMutation = true
    defer {
      isApplyingMutation = false
    }

    let originals = Self.uniqueDeviceContacts(from: checkedItems.map(\.contact))
    let updates = checkedItems.map { item in
      PhoneNumberUpdate(
        contact: item.contact,
        replacementPhoneNumber: item.formattedReplacement()
      )
    }

    let result = await contactStore.savePhoneNumberUpdates(
      updates,
      defaultRegionCode: defaultCountryRegionCode
    )
    if result.succeededCount > 0 {
      let recordedOriginals: [CNContact]
      if result.failedCount == 0 {
        recordedOriginals = originals
        for item in checkedItems {
          manualCountryOverridesByID.removeValue(forKey: item.id)
          userCountryChecksByID.removeValue(forKey: item.id)
        }
      } else if !result.succeededIdentifiers.isEmpty {
        recordedOriginals = originals.filter {
          result.succeededIdentifiers.contains($0.identifier)
        }
        for item in checkedItems
        where result.succeededIdentifiers.contains(item.contact.deviceContact.identifier) {
          manualCountryOverridesByID.removeValue(forKey: item.id)
          userCountryChecksByID.removeValue(forKey: item.id)
        }
      } else {
        recordedOriginals = []
      }

      let numWord: String
      if result.succeededCount == 1 {
        numWord = "number"
      } else {
        numWord = "numbers"
      }

      if !recordedOriginals.isEmpty {
        pushUndoEntry(
          title: "Added country codes to \(result.succeededCount) \(numWord)",
          detail: "Restores original phone numbers without country codes",
          operation: .makeRestoreModified(recordedOriginals)
        )
      }

      markCleanupCompletedForRating()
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
      "\(result.failedCount) \(itemLabel)\(pluralSuffix) could not be saved (for example, contacts stored in a read-only Exchange or directory account)."
  }

  func reloadContactsAfterChange() async {
    preemptInFlightReevaluation(preservePendingCountryFlag: true)
    if let existingSession = activeFetchSession, !existingSession.isCancelled {
      pendingReloadAfterFetch = true
    }

    await startOrJoinFetchLoop()
  }

  func triggerForegroundContactsRefresh() {
    guard !isApplyingUndo && !isApplyingMutation else {
      return
    }

    startBackgroundFetch(
      queueReloadIfRunning: false,
      preservePendingCountryFlag: true
    )
  }

  func triggerReloadContactsAfterChange() {
    startBackgroundFetch(
      queueReloadIfRunning: true,
      preservePendingCountryFlag: true
    )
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

  private var currentCountryConfiguration: EvaluatedCountryConfiguration {
    return EvaluatedCountryConfiguration(
      defaultRegionCode: defaultCountryRegionCode,
      pinnedRegionCodes: pinnedCountryRegionCodes
    )
  }

  private func shouldScheduleFallbackCountryReevaluation() -> Bool {
    guard !nonExplicitContactsCache.isEmpty || !allUniqueDeviceContactsCache.isEmpty else {
      return false
    }

    if needsCachedCountryReevaluation {
      return true
    }

    if let lastPublished = lastPublishedCountryConfiguration {
      if lastPublished == currentCountryConfiguration {
        return false
      } else {
        return true
      }
    }

    return false
  }

  private func preemptInFlightReevaluation(preservePendingCountryFlag: Bool) {
    if preservePendingCountryFlag && (reevaluationTask != nil || isReevaluating) {
      needsCachedCountryReevaluation = true
    }

    reevaluationGeneration &+= 1
    reevaluationTask?.cancel()
    reevaluationTask = nil
    isReevaluating = false
  }

  private func invalidateCachedContactsForContainerSwitch() {
    explicitInvalidContactsCache = []
    nonExplicitContactsCache = []
    allUniqueDeviceContactsCache = []
    allIncompleteItemsCache = nil
    cachedScanThumbnailDigestsByID = [:]
    cachedQueriedThumbnailIDs = []
    // Keep displayed health totals and `countryProfile` aligned with the still-visible rows
    // until the replacement container fetch publishes or `clearLoadedContactsState()` runs.
    lastPublishedCountryConfiguration = nil
    needsCachedCountryReevaluation = false
  }

  private func createAndRegisterFetchLoopSession(
    preservePendingCountryFlag: Bool
  ) -> FetchLoopSession {
    preemptInFlightReevaluation(preservePendingCountryFlag: preservePendingCountryFlag)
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

      if self.pendingBackgroundReloadAfterCancellation {
        self.pendingBackgroundReloadAfterCancellation = false
        let replacement = self.createAndRegisterFetchLoopSession(
          preservePendingCountryFlag: false
        )
        _ = replacement.markUncancellableBackgroundOwner()
        return
      }

      if self.waitingToStartFetchCount == 0 {
        if self.shouldScheduleFallbackCountryReevaluation() {
          self.scheduleCachedReevaluation()
        }

        self.isLoading = false
      } else if self.shouldScheduleFallbackCountryReevaluation() {
        self.needsCachedCountryReevaluation = true
      }
    }
    let createdSession = FetchLoopSession(task: createdTask)
    activeFetchSession = createdSession
    return createdSession
  }

  private func startBackgroundFetch(
    queueReloadIfRunning: Bool,
    preservePendingCountryFlag: Bool
  ) {
    preemptInFlightReevaluation(preservePendingCountryFlag: preservePendingCountryFlag)
    isLoading = true

    if let existingSession = activeFetchSession {
      if existingSession.markUncancellableBackgroundOwner() {
        if queueReloadIfRunning {
          pendingReloadAfterFetch = true
        }
      } else {
        pendingBackgroundReloadAfterCancellation = true
      }

      return
    }

    let createdSession = createAndRegisterFetchLoopSession(
      preservePendingCountryFlag: false
    )
    _ = createdSession.markUncancellableBackgroundOwner()
  }

  private func startOrJoinFetchLoop() async {
    while !Task.isCancelled {
      if let windingDown = activeFetchSession, windingDown.isCancelled {
        waitingToStartFetchCount += 1
        await windingDown.task.value
        waitingToStartFetchCount -= 1
        if Task.isCancelled && activeFetchSession == nil && waitingToStartFetchCount == 0 {
          if shouldScheduleFallbackCountryReevaluation() {
            scheduleCachedReevaluation()
          }

          isLoading = false
          break
        }

        continue
      }

      let session: FetchLoopSession
      if let existingSession = activeFetchSession {
        if !existingSession.tryAddWaiter() {
          waitingToStartFetchCount += 1
          await existingSession.task.value
          waitingToStartFetchCount -= 1
          if Task.isCancelled && activeFetchSession == nil && waitingToStartFetchCount == 0 {
            if shouldScheduleFallbackCountryReevaluation() {
              scheduleCachedReevaluation()
            }

            isLoading = false
            break
          }

          continue
        }

        session = existingSession
      } else {
        let createdSession = createAndRegisterFetchLoopSession(
          preservePendingCountryFlag: true
        )
        _ = createdSession.tryAddWaiter()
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
    reevaluationGeneration &+= 1
    reevaluationTask?.cancel()
    reevaluationTask = nil
    isReevaluating = false
    lastPublishedCountryConfiguration = nil
    needsCachedCountryReevaluation = false
    clearValidContacts()
    countryCodeItems = []
    duplicateGroups = []
    invalidContacts = []
    cardPolishItems = []
    incompleteCardItems = []
    availableContainers = []
    selectedContainerID = nil
    activeIgnoredItems = []
    searchIndexes = .empty
    formatFilterCache = nil
    countryFilterCache = nil
    duplicateFilterCache = nil
    invalidFilterCache = nil
    polishFilterCache = nil
    incompleteFilterCache = nil
    precomputedInvalidItemsByID = [:]
    displayedTotalPhoneCount = 0
    displayedTotalContactCards = 0
    explicitInvalidContactsCache = []
    nonExplicitContactsCache = []
    allUniqueDeviceContactsCache = []
    allIncompleteItemsCache = nil
    cachedScanThumbnailDigestsByID = [:]
    cachedQueriedThumbnailIDs = []
    countryProfile = .empty
    userFormatChecksByID = [:]
    userCountryChecksByID = [:]
    manualCountryOverridesByID = [:]
    userDuplicateChecksByID = [:]
    duplicateCustomizationsByID = [:]
    userCardPolishChecksByID = [:]
    userIncompleteChecksByID = [:]
    undoStack = []
    latestUndoBannerTitle = nil
    pendingBatchMergeTargets = []
    pendingSingleMergeTarget = nil
    pendingBatchIncompleteTargets = []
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

  private struct FilteredIgnoreResults: @unchecked Sendable {
    let sourceIgnoredDigests: Set<String>
    var visibleFormatContacts: [Contact]
    var visibleCountryItems: [CountryCodeItem]
    var visibleDuplicates: [DuplicateGroup]
    var visibleInvalids: [Contact]
    var visibleInvalidMap: [String: InvalidNumberItem]
    var visiblePolish: [CardPolishItem]
    var visibleIncomplete: [IncompleteCardItem]
    var matchedIgnoredItems: [IgnoredCleanupItem]
  }

  private struct BackgroundResolutionResult: @unchecked Sendable {
    let profile: AddressBookCountryProfile
    let sortedValidContacts: [Contact]
    let countryItems: [CountryCodeItem]
    let unresolvedInvalids: [Contact]
    let sortedCombinedInvalids: [Contact]
    let analyzedInvalids: [InvalidNumberItem]
    let invalidMap: [String: InvalidNumberItem]
    let duplicateGroups: [DuplicateGroup]
    let cardPolishItems: [CardPolishItem]
    let rawIncompleteItems: [IncompleteCardItem]
    let incompleteItems: [IncompleteCardItem]
    let containers: [ContactAccountContainer]
    let searchIndexes: SearchIndexes
    let filteredResults: FilteredIgnoreResults
    let scanThumbnailDigestsByID: [String: String]
    let queriedThumbnailIDs: Set<String>
  }

  private func fetchContacts() async {
    allIncompleteItemsCache = nil
    cachedScanThumbnailDigestsByID = [:]
    cachedQueriedThumbnailIDs = []
    let streamProgressively = !hasCompletedInitialLoad
    if streamProgressively {
      clearValidContacts()
      countryCodeItems = []
      duplicateGroups = []
      invalidContacts = []
      cardPolishItems = []
      incompleteCardItems = []
      nonExplicitContactsCache = []
      allUniqueDeviceContactsCache = []
      displayedTotalPhoneCount = 0
      displayedTotalContactCards = 0
      countryProfile = .empty
    }

    var stagedValidContacts: [Contact] = []
    var allStreamedPhoneContacts: [Contact] = []
    var explicitInvalidContacts: [Contact] = []
    var pendingNonExplicit: [Contact] = []
    var uniqueDeviceContacts: [CNContact] = []
    var seenDeviceContactIDs: Set<String> = []

    let containerFilter = selectedContainerID
    let fetchDefaultRegion = defaultCountryRegionCode
    let recordStream = contactStore.fetchContactRecords(
      inContainer: containerFilter,
      defaultRegionCode: fetchDefaultRegion
    )

    var recordBatch: [StreamedContactRecord] = []
    var stagedValidMayHaveUnchecked = false
    for await record in recordStream {
      if Task.isCancelled {
        if streamProgressively {
          clearValidContacts()
        }

        return
      }

      if selectedContainerID != containerFilter {
        if streamProgressively {
          clearValidContacts()
        }

        pendingReloadAfterFetch = true
        return
      }

      recordBatch.append(record)
      if recordBatch.count >= batchSize {
        if !userFormatChecksByID.isEmpty {
          stagedValidMayHaveUnchecked = true
        }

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
        clearValidContacts()
      }

      return
    }

    guard selectedContainerID == containerFilter else {
      if streamProgressively {
        clearValidContacts()
      }

      pendingReloadAfterFetch = true
      return
    }

    if !recordBatch.isEmpty {
      if !userFormatChecksByID.isEmpty {
        stagedValidMayHaveUnchecked = true
      }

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

    var resolved: BackgroundResolutionResult?
    var resolvedCountryConfiguration: EvaluatedCountryConfiguration?
    var resolvedDuplicateCustomizations: [String: DuplicateMergeCustomization] = [:]
    var resolvedCountryChecksRevision: UInt64 = 0
    var resolvedManualOverridesRevision: UInt64 = 0
    var resolvedDuplicateChecksRevision: UInt64 = 0
    var resolvedDuplicateCustomizationsRevision: UInt64 = 0
    var resolvedPolishChecksRevision: UInt64 = 0
    var resolvedIncompleteChecksRevision: UInt64 = 0
    let storeRef = contactStore
    let validSnapshot = stagedValidContacts
    var cachedContainers: [ContactAccountContainer]?
    var cachedProfile: AddressBookCountryProfile?
    var cachedRawIncomplete: [IncompleteCardItem]?
    var scanThumbnailDigestsByID: [String: String] = [:]
    var scanQueriedThumbnailIDs: Set<String> = []

    while true {
      let defaultRegion = defaultCountryRegionCode
      let pinnedRegions = pinnedCountryRegionCodes
      let savedOverrides = manualCountryOverridesByID
      let savedCountryChecks = userCountryChecksByID
      let savedDuplicateChecks = userDuplicateChecksByID
      let savedDuplicateCustomizations = duplicateCustomizationsByID
      let savedPolishChecks = userCardPolishChecksByID
      let savedIncompleteChecks = userIncompleteChecksByID
      let snapshotCountryChecksRevision = userCountryChecksRevision
      let snapshotManualOverridesRevision = manualCountryOverridesRevision
      let snapshotDuplicateChecksRevision = userDuplicateChecksRevision
      let snapshotDuplicateCustomizationsRevision = duplicateCustomizationsRevision
      let snapshotPolishChecksRevision = userCardPolishChecksRevision
      let snapshotIncompleteChecksRevision = userIncompleteChecksRevision
      let snapshotIgnoredDigests = ignoredDigests
      let shouldPrebuildSearchIndexes =
        !searchText.isEmpty && !PreparedSearchQuery(rawQuery: searchText).isEmpty
      let priorContainers = cachedContainers
      let priorProfile = cachedProfile
      let priorRawIncomplete = cachedRawIncomplete
      let priorThumbnailDigestsByID = scanThumbnailDigestsByID
      let priorQueriedThumbnailIDs = scanQueriedThumbnailIDs

      let resolutionTask = Task.detached(priority: .userInitiated) {
        () -> BackgroundResolutionResult? in
        if Task.isCancelled {
          return nil
        }

        let containers: [ContactAccountContainer]
        if let priorContainers {
          containers = priorContainers
        } else {
          containers = storeRef.fetchContainers()
        }

        let builtProfile: AddressBookCountryProfile
        if let priorProfile {
          builtProfile = priorProfile
        } else {
          builtProfile = AddressBookCountryProfile.build(
            from: allStreamedPhoneContacts,
            additionalDeviceContacts: uniqueDeviceContacts
          )
        }

        let scanCache = ContactScanCache(
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: builtProfile,
          seededPhoneContacts: allStreamedPhoneContacts
        )
        var sortedValid = validSnapshot
        sortedValid.sort(by: Self.localeNameOrder)

        var (items, invalids) = Self.resolveCountryCodeItems(
          from: pendingNonExplicit,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: builtProfile,
          manualOverridesByID: savedOverrides,
          userChecksByID: savedCountryChecks,
          scanCache: scanCache
        )
        items.sort { lhs, rhs in
          return Self.localeNameOrder(lhs.contact, rhs.contact)
        }

        if Task.isCancelled {
          return nil
        }

        let thumbnailMemo = ScanThumbnailMemo(
          initialDigestsByID: priorThumbnailDigestsByID,
          initialQueriedIDs: priorQueriedThumbnailIDs
        ) { identifiers in
          return storeRef.fetchThumbnailDigests(forContactIdentifiers: identifiers)
        }
        var groups = DuplicateDetector.detectGroups(
          from: uniqueDeviceContacts,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile,
          scanCache: scanCache,
          thumbnailDigestProvider: { identifiers in
            return thumbnailMemo.thumbnailDigests(for: identifiers)
          }
        )
        Self.applySavedDuplicateCustomizationsAndChecks(
          customizations: savedDuplicateCustomizations,
          savedChecks: savedDuplicateChecks,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile,
          to: &groups
        )

        if Task.isCancelled {
          return nil
        }

        var polish = CardPolishEngine.detectItems(
          from: uniqueDeviceContacts,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile,
          scanCache: scanCache
        )
        Self.applySavedCardPolishChecks(savedPolishChecks, to: &polish)

        let rawIncomplete: [IncompleteCardItem]
        if let priorRawIncomplete {
          rawIncomplete = priorRawIncomplete
        } else {
          rawIncomplete = IncompleteCardsEngine.detectItems(
            from: uniqueDeviceContacts,
            thumbnailDigestProvider: { identifiers in
              return thumbnailMemo.thumbnailDigests(for: identifiers)
            }
          )
        }

        var incomplete = rawIncomplete
        Self.applySavedIncompleteChecks(savedIncompleteChecks, to: &incomplete)

        var combinedRawInvalids = explicitInvalidContacts + invalids
        combinedRawInvalids.sort(by: Self.localeNameOrder)
        let analyzedInvalids = InvalidNumberAnalyzer.analyze(
          contacts: combinedRawInvalids,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: builtProfile
        )

        if Task.isCancelled {
          return nil
        }

        let builtSearchIndexes: SearchIndexes
        if shouldPrebuildSearchIndexes {
          builtSearchIndexes = Self.buildSearchIndexes(
            validContacts: sortedValid,
            countryItems: items,
            duplicateGroups: groups,
            invalidItems: analyzedInvalids,
            polishItems: polish,
            incompleteItems: incomplete
          )
        } else {
          builtSearchIndexes = .empty
        }

        var invalidMap: [String: InvalidNumberItem] = [:]
        for analyzed in analyzedInvalids {
          invalidMap[analyzed.id] = analyzed
        }

        let filteredResults = Self.filterIgnoredResults(
          ignoredDigests: snapshotIgnoredDigests,
          stagedValid: sortedValid,
          countryItems: items,
          duplicates: groups,
          invalids: combinedRawInvalids,
          precomputedInvalidMap: invalidMap,
          polishItems: polish,
          incompleteItems: incomplete
        )

        // Defer pruning until the retry loop exits so nameless-only or newly-grouped
        // thumbnails stay memoized across country-configuration retries.
        let thumbnailSnapshot = thumbnailMemo.snapshot()
        return BackgroundResolutionResult(
          profile: builtProfile,
          sortedValidContacts: sortedValid,
          countryItems: items,
          unresolvedInvalids: invalids,
          sortedCombinedInvalids: combinedRawInvalids,
          analyzedInvalids: analyzedInvalids,
          invalidMap: invalidMap,
          duplicateGroups: groups,
          cardPolishItems: polish,
          rawIncompleteItems: rawIncomplete,
          incompleteItems: incomplete,
          containers: containers,
          searchIndexes: builtSearchIndexes,
          filteredResults: filteredResults,
          scanThumbnailDigestsByID: thumbnailSnapshot.digestsByID,
          queriedThumbnailIDs: thumbnailSnapshot.queriedIDs
        )
      }

      let outcome = await withTaskCancellationHandler {
        await resolutionTask.value
      } onCancel: {
        resolutionTask.cancel()
      }

      guard !Task.isCancelled, let unwrapped = outcome else {
        if streamProgressively {
          clearValidContacts()
        }

        return
      }

      if defaultCountryRegionCode != defaultRegion || pinnedCountryRegionCodes != pinnedRegions {
        cachedContainers = unwrapped.containers
        cachedProfile = unwrapped.profile
        cachedRawIncomplete = unwrapped.rawIncompleteItems
        scanThumbnailDigestsByID = unwrapped.scanThumbnailDigestsByID
        scanQueriedThumbnailIDs = unwrapped.queriedThumbnailIDs
        continue
      }

      resolved = unwrapped
      resolvedCountryConfiguration = EvaluatedCountryConfiguration(
        defaultRegionCode: defaultRegion,
        pinnedRegionCodes: pinnedRegions
      )
      resolvedDuplicateCustomizations = savedDuplicateCustomizations
      resolvedCountryChecksRevision = snapshotCountryChecksRevision
      resolvedManualOverridesRevision = snapshotManualOverridesRevision
      resolvedDuplicateChecksRevision = snapshotDuplicateChecksRevision
      resolvedDuplicateCustomizationsRevision = snapshotDuplicateCustomizationsRevision
      resolvedPolishChecksRevision = snapshotPolishChecksRevision
      resolvedIncompleteChecksRevision = snapshotIncompleteChecksRevision
      break
    }

    guard let resolved, let resolvedCountryConfiguration else {
      return
    }

    guard selectedContainerID == containerFilter else {
      if streamProgressively {
        clearValidContacts()
      }

      pendingReloadAfterFetch = true
      return
    }

    var sortedValid = resolved.sortedValidContacts
    var resolvedItems = resolved.countryItems
    var unresolvedInvalids = resolved.unresolvedInvalids
    var detectedDuplicates = resolved.duplicateGroups
    var detectedPolish = resolved.cardPolishItems
    var detectedIncomplete = resolved.incompleteItems

    let countryUserDictsChanged =
      manualCountryOverridesRevision != resolvedManualOverridesRevision
      || userCountryChecksRevision != resolvedCountryChecksRevision
    let duplicateUserDictsChanged =
      duplicateCustomizationsRevision != resolvedDuplicateCustomizationsRevision
      || userDuplicateChecksRevision != resolvedDuplicateChecksRevision
    let polishUserDictsChanged = userCardPolishChecksRevision != resolvedPolishChecksRevision
    let incompleteUserDictsChanged =
      userIncompleteChecksRevision != resolvedIncompleteChecksRevision

    applyLiveFormatChecks(
      to: &sortedValid,
      mayHaveStaleUnchecked: stagedValidMayHaveUnchecked
    )
    let didPromoteLiveOverride: Bool
    if countryUserDictsChanged {
      didPromoteLiveOverride = applyLiveCountryOverridesAndChecks(
        to: &resolvedItems,
        unresolvedInvalids: &unresolvedInvalids
      )
    } else {
      didPromoteLiveOverride = false
    }

    if didPromoteLiveOverride {
      resolvedItems.sort { lhs, rhs in
        return Self.localeNameOrder(lhs.contact, rhs.contact)
      }
    }

    let rebuiltDuplicateGroupIDs: Set<String>
    if duplicateUserDictsChanged {
      rebuiltDuplicateGroupIDs = Self.applySavedDuplicateCustomizationsAndChecks(
        customizations: duplicateCustomizationsByID,
        alreadyAppliedCustomizations: resolvedDuplicateCustomizations,
        savedChecks: userDuplicateChecksByID,
        defaultRegionCode: defaultCountryRegionCode,
        pinnedRegionCodes: pinnedCountryRegionCodes,
        countryProfile: resolved.profile,
        to: &detectedDuplicates
      )
    } else {
      rebuiltDuplicateGroupIDs = []
    }

    reconcileSavedDuplicateCustomizations(with: detectedDuplicates)
    if polishUserDictsChanged {
      Self.applySavedCardPolishChecks(userCardPolishChecksByID, to: &detectedPolish)
    }

    if incompleteUserDictsChanged {
      Self.applySavedIncompleteChecks(userIncompleteChecksByID, to: &detectedIncomplete)
    }

    availableContainers = resolved.containers
    if let selectedID = selectedContainerID,
      !resolved.containers.contains(where: { container in
        if container.id == selectedID {
          return true
        } else {
          return false
        }
      })
    {
      selectedContainerID = nil
      invalidateCachedContactsForContainerSwitch()
      if streamProgressively {
        clearValidContacts()
      }

      pendingReloadAfterFetch = true
      return
    }

    explicitInvalidContactsCache = explicitInvalidContacts
    nonExplicitContactsCache = pendingNonExplicit
    allUniqueDeviceContactsCache = uniqueDeviceContacts
    allIncompleteItemsCache = resolved.rawIncompleteItems
    let prunedThumbnails = ScanThumbnailMemo.prune(
      digestsByID: resolved.scanThumbnailDigestsByID,
      queriedIDs: resolved.queriedThumbnailIDs,
      keepingDuplicateGroups: resolved.duplicateGroups
    )
    cachedScanThumbnailDigestsByID = prunedThumbnails.digestsByID
    cachedQueriedThumbnailIDs = prunedThumbnails.queriedIDs
    displayedTotalPhoneCount = allStreamedPhoneContacts.count
    displayedTotalContactCards = uniqueDeviceContacts.count
    countryProfile = resolved.profile

    let combinedInvalid: [Contact]
    if didPromoteLiveOverride {
      let remainingIDs = Set(unresolvedInvalids.map(\.id))
      let explicitIDs = Set(explicitInvalidContacts.map(\.id))
      combinedInvalid = resolved.sortedCombinedInvalids.filter { contact in
        if explicitIDs.contains(contact.id) || remainingIDs.contains(contact.id) {
          return true
        } else {
          return false
        }
      }
    } else {
      combinedInvalid = resolved.sortedCombinedInvalids
    }

    let precomputedFiltered: FilteredIgnoreResults?
    if ignoredDigests == resolved.filteredResults.sourceIgnoredDigests
      && !didPromoteLiveOverride
      && rebuiltDuplicateGroupIDs.isEmpty
    {
      var adjustedFiltered = resolved.filteredResults
      applyLiveFormatChecks(
        to: &adjustedFiltered.visibleFormatContacts,
        mayHaveStaleUnchecked: stagedValidMayHaveUnchecked
      )
      if countryUserDictsChanged {
        var unusedInvalids: [Contact] = []
        applyLiveCountryOverridesAndChecks(
          to: &adjustedFiltered.visibleCountryItems,
          unresolvedInvalids: &unusedInvalids
        )
      }

      if duplicateUserDictsChanged {
        Self.applySavedDuplicateCustomizationsAndChecks(
          customizations: duplicateCustomizationsByID,
          alreadyAppliedCustomizations: resolvedDuplicateCustomizations,
          savedChecks: userDuplicateChecksByID,
          defaultRegionCode: defaultCountryRegionCode,
          pinnedRegionCodes: pinnedCountryRegionCodes,
          countryProfile: resolved.profile,
          to: &adjustedFiltered.visibleDuplicates
        )
      }

      if polishUserDictsChanged {
        Self.applySavedCardPolishChecks(
          userCardPolishChecksByID,
          to: &adjustedFiltered.visiblePolish
        )
      }

      if incompleteUserDictsChanged {
        Self.applySavedIncompleteChecks(
          userIncompleteChecksByID,
          to: &adjustedFiltered.visibleIncomplete
        )
      }

      precomputedFiltered = adjustedFiltered
    } else {
      precomputedFiltered = nil
    }

    publishFilteredResults(
      stagedValid: sortedValid,
      countryItems: resolvedItems,
      duplicates: detectedDuplicates,
      invalids: combinedInvalid,
      precomputedInvalidMap: resolved.invalidMap,
      polishItems: detectedPolish,
      incompleteItems: detectedIncomplete,
      evaluatedCountryConfiguration: resolvedCountryConfiguration,
      precomputedSearchIndexes: resolved.searchIndexes,
      rebuiltDuplicateGroupIDs: rebuiltDuplicateGroupIDs,
      precomputedFiltered: precomputedFiltered
    )

    pruneSavedUserSelections(
      validContacts: sortedValid,
      nonExplicitContacts: pendingNonExplicit,
      duplicateGroups: detectedDuplicates,
      polishItems: detectedPolish,
      incompleteItems: detectedIncomplete,
      isContainerFiltered: containerFilter != nil
    )
    hasCompletedInitialLoad = true
  }

  private func publishFilteredResults(
    stagedValid: [Contact],
    countryItems: [CountryCodeItem],
    duplicates: [DuplicateGroup],
    invalids: [Contact],
    precomputedInvalidMap: [String: InvalidNumberItem],
    polishItems: [CardPolishItem],
    incompleteItems: [IncompleteCardItem],
    evaluatedCountryConfiguration: EvaluatedCountryConfiguration,
    precomputedSearchIndexes: SearchIndexes? = nil,
    rebuiltDuplicateGroupIDs: Set<String> = [],
    precomputedFiltered: FilteredIgnoreResults? = nil
  ) {
    isUpdatingSearchIndexesInternally = true
    defer {
      isUpdatingSearchIndexesInternally = false
    }

    if var indexes = precomputedSearchIndexes {
      for item in countryItems where item.isUserOverridden {
        indexes.country.removeValue(forKey: item.id)
      }

      for group in duplicates where !group.customization.isDefault {
        indexes.duplicate.removeValue(forKey: group.id)
      }

      for groupID in rebuiltDuplicateGroupIDs {
        indexes.duplicate.removeValue(forKey: groupID)
      }

      searchIndexes = indexes
    } else {
      searchIndexes = .empty
    }

    formatFilterCache = nil
    countryFilterCache = nil
    duplicateFilterCache = nil
    invalidFilterCache = nil
    polishFilterCache = nil
    incompleteFilterCache = nil

    let filtered: FilteredIgnoreResults
    if let precomputedFiltered,
      precomputedFiltered.sourceIgnoredDigests == ignoredDigests
    {
      filtered = precomputedFiltered
      lastPublishUsedOffThreadIgnoreFilter = true
    } else {
      filtered = Self.filterIgnoredResults(
        ignoredDigests: ignoredDigests,
        stagedValid: stagedValid,
        countryItems: countryItems,
        duplicates: duplicates,
        invalids: invalids,
        precomputedInvalidMap: precomputedInvalidMap,
        polishItems: polishItems,
        incompleteItems: incompleteItems
      )
      lastPublishUsedOffThreadIgnoreFilter = false
    }

    isUpdatingValidContactsInternally = true
    validContacts = stagedValid
    isUpdatingValidContactsInternally = false
    contactsNeedingFormatting = filtered.visibleFormatContacts
    countryCodeItems = filtered.visibleCountryItems
    duplicateGroups = filtered.visibleDuplicates
    precomputedInvalidItemsByID = filtered.visibleInvalidMap
    invalidContacts = filtered.visibleInvalids
    cardPolishItems = filtered.visiblePolish
    incompleteCardItems = filtered.visibleIncomplete
    activeIgnoredItems = filtered.matchedIgnoredItems
    lastPublishedCountryConfiguration = evaluatedCountryConfiguration
    if evaluatedCountryConfiguration == currentCountryConfiguration {
      needsCachedCountryReevaluation = false
    } else {
      needsCachedCountryReevaluation = true
    }

    reconcilePendingBatchConfirmations()
    normalizeSelectedCategoryIfNeeded()
  }

  private func reconcilePendingBatchConfirmations() {
    if !pendingBatchMergeTargets.isEmpty {
      var liveGroupsByID: [String: DuplicateGroup] = [:]
      for group in visibleDuplicateGroups {
        liveGroupsByID[group.id] = group
      }

      var retainedMergeTargets: [ConfirmedBatchTarget] = []
      for target in pendingBatchMergeTargets {
        if let liveGroup = liveGroupsByID[target.id],
          liveGroup.isChecked,
          liveGroup.confirmationSignature == target.signature
        {
          retainedMergeTargets.append(target)
        }
      }

      pendingBatchMergeTargets = retainedMergeTargets
    }

    if let target = pendingSingleMergeTarget {
      if let liveGroup = duplicateGroups.first(where: { group in
        return group.id == target.id
      }),
        liveGroup.confirmationSignature == target.signature
      {
        pendingSingleMergeTarget = target
      } else {
        pendingSingleMergeTarget = nil
      }
    }

    if !pendingBatchIncompleteTargets.isEmpty {
      var liveIncompleteByID: [String: IncompleteCardItem] = [:]
      for item in visibleIncompleteCardItems {
        liveIncompleteByID[item.id] = item
      }

      var retainedIncompleteTargets: [ConfirmedBatchTarget] = []
      for target in pendingBatchIncompleteTargets {
        if let liveItem = liveIncompleteByID[target.id],
          liveItem.isChecked,
          liveItem.stateSignature == target.signature
        {
          retainedIncompleteTargets.append(target)
        }
      }

      pendingBatchIncompleteTargets = retainedIncompleteTargets
    }
  }

  private func pruneSavedUserSelections(
    validContacts: [Contact],
    nonExplicitContacts: [Contact],
    duplicateGroups: [DuplicateGroup],
    polishItems: [CardPolishItem],
    incompleteItems: [IncompleteCardItem],
    isContainerFiltered: Bool
  ) {
    if !userFormatChecksByID.isEmpty {
      let validPhoneByID = Dictionary(
        validContacts.map { ($0.id, $0.phoneNumber) },
        uniquingKeysWith: { first, _ in
          return first
        }
      )
      userFormatChecksByID = userFormatChecksByID.filter { id, saved in
        if let currentPhone = validPhoneByID[id] {
          return currentPhone == saved.rawPhoneNumber
        }

        return isContainerFiltered
      }
    }

    if !userCountryChecksByID.isEmpty || !manualCountryOverridesByID.isEmpty {
      let nonExplicitPhoneByID = Dictionary(
        nonExplicitContacts.map { ($0.id, $0.phoneNumber) },
        uniquingKeysWith: { first, _ in
          return first
        }
      )
      if !userCountryChecksByID.isEmpty {
        userCountryChecksByID = userCountryChecksByID.filter { id, saved in
          if let currentPhone = nonExplicitPhoneByID[id] {
            return currentPhone == saved.rawPhoneNumber
          }

          return isContainerFiltered
        }
      }

      if !manualCountryOverridesByID.isEmpty {
        manualCountryOverridesByID = manualCountryOverridesByID.filter { id, saved in
          if let currentPhone = nonExplicitPhoneByID[id] {
            return currentPhone == saved.rawPhoneNumber
          }

          return isContainerFiltered
        }
      }
    }

    if !isContainerFiltered
      && (!userDuplicateChecksByID.isEmpty || !duplicateCustomizationsByID.isEmpty)
    {
      let activeGroupIDs = Set(duplicateGroups.map(\.id))
      if !userDuplicateChecksByID.isEmpty {
        userDuplicateChecksByID = userDuplicateChecksByID.filter { id, _ in
          return activeGroupIDs.contains(id)
        }
      }

      if !duplicateCustomizationsByID.isEmpty {
        duplicateCustomizationsByID = duplicateCustomizationsByID.filter { id, _ in
          return activeGroupIDs.contains(id)
        }
      }
    }

    if !userCardPolishChecksByID.isEmpty {
      let polishSigByID = Dictionary(
        polishItems.map { ($0.id, $0.changeSignature) },
        uniquingKeysWith: { first, _ in
          return first
        }
      )
      userCardPolishChecksByID = userCardPolishChecksByID.filter { id, saved in
        if let currentSignature = polishSigByID[id] {
          return currentSignature == saved.signature
        }

        return isContainerFiltered
      }
    }

    if !userIncompleteChecksByID.isEmpty {
      let incompleteSigByID = Dictionary(
        incompleteItems.map { ($0.id, $0.stateSignature) },
        uniquingKeysWith: { first, _ in
          return first
        }
      )
      userIncompleteChecksByID = userIncompleteChecksByID.filter { id, saved in
        if let currentSignature = incompleteSigByID[id] {
          return currentSignature == saved.signature
        }

        return isContainerFiltered
      }
    }
  }

  func ingestStreamedRecordBatch(
    _ batch: [StreamedContactRecord],
    stagedValid: inout [Contact],
    streamProgressively: Bool,
    allStreamedPhones: inout [Contact],
    explicitInvalid: inout [Contact],
    nonExplicit: inout [Contact],
    uniqueDeviceContacts: inout [CNContact],
    seenDeviceContactIDs: inout Set<String>
  ) {
    var progressiveValidBatch: [Contact] = []
    var progressiveFormatBatch: [Contact] = []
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
              progressiveValidBatch.append(contact)
              if contact.needsFormatting() {
                if ignoredDigests.isEmpty {
                  progressiveFormatBatch.append(contact)
                } else {
                  let digest = Self.makeIgnoreDigest(
                    category: .formatNumbers,
                    targetID: contact.id,
                    signature: contact.phoneNumber
                  )
                  if !ignoredDigests.contains(digest) {
                    progressiveFormatBatch.append(contact)
                  }
                }
              }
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

    if streamProgressively && !progressiveValidBatch.isEmpty {
      isUpdatingValidContactsInternally = true
      validContacts.append(contentsOf: progressiveValidBatch)
      isUpdatingValidContactsInternally = false
      if !progressiveFormatBatch.isEmpty {
        let shouldUpdateDocuments = !searchIndexes.format.isEmpty || isSearchActive
        var builtDocuments: [String: PreparedSearchDocument] = [:]
        if shouldUpdateDocuments {
          builtDocuments.reserveCapacity(progressiveFormatBatch.count)
          for contact in progressiveFormatBatch {
            let document = Self.makeFormatSearchDocument(for: contact)
            searchIndexes.format[contact.id] = document
            builtDocuments[contact.id] = document
          }
        }

        let priorVersion = formatListVersion
        isUpdatingSearchIndexesInternally = true
        contactsNeedingFormatting.append(contentsOf: progressiveFormatBatch)
        isUpdatingSearchIndexesInternally = false

        let currentQuery = searchText
        var incrementallyMatchedContacts: [Contact]?
        var didDetermineEmptyQuery = false
        if let cache = formatFilterCache,
          cache.query == currentQuery,
          cache.version == priorVersion
        {
          let prepared = PreparedSearchQuery(rawQuery: currentQuery)
          if prepared.isEmpty {
            didDetermineEmptyQuery = true
          } else {
            var updatedCache = cache
            var matched: [Contact] = []
            formatFilterCache = nil
            for contact in progressiveFormatBatch {
              let document: PreparedSearchDocument
              if let built = builtDocuments[contact.id] {
                document = built
              } else if let existing = searchIndexes.format[contact.id] {
                document = existing
              } else {
                let built = Self.makeFormatSearchDocument(for: contact)
                searchIndexes.format[contact.id] = built
                document = built
              }

              if document.matches(prepared) {
                updatedCache.items.append(contact)
                matched.append(contact)
              }
            }

            updatedCache.version = formatListVersion
            formatFilterCache = updatedCache
            incrementallyMatchedContacts = matched
          }
        }

        if let selectionCache = formatSelectionCache,
          selectionCache.query == currentQuery,
          selectionCache.version == priorVersion
        {
          let newVisibleItems: [Contact]?
          if let matched = incrementallyMatchedContacts {
            newVisibleItems = matched
          } else if currentQuery.isEmpty
            || didDetermineEmptyQuery
            || PreparedSearchQuery(rawQuery: currentQuery).isEmpty
          {
            newVisibleItems = progressiveFormatBatch
          } else {
            newVisibleItems = nil
          }

          if let newVisibleItems {
            var selectedCount = selectionCache.selectedCount
            var allSelected = selectionCache.allReadySelected
            if !selectionCache.hadVisibleItems && !newVisibleItems.isEmpty {
              allSelected = true
            }

            for contact in newVisibleItems {
              if contact.isChecked {
                selectedCount += 1
              } else {
                allSelected = false
              }
            }

            formatSelectionCache = SelectionSummaryCache(
              query: currentQuery,
              version: formatListVersion,
              selectedCount: selectedCount,
              allReadySelected: allSelected,
              hadVisibleItems: selectionCache.hadVisibleItems || !newVisibleItems.isEmpty
            )
          }
        }
      }
    }
  }

  private func scheduleCachedReevaluation() {
    reevaluationGeneration &+= 1
    reevaluationTask?.cancel()
    reevaluationTask = nil
    if isFetchingContacts {
      needsCachedCountryReevaluation = true
      isReevaluating = false
      return
    }

    let cachedValid = validContacts
    let snapshotMayHaveUnchecked = !userFormatChecksByID.isEmpty
    let cachedExplicitInvalids = explicitInvalidContactsCache
    let cachedNonExplicit = nonExplicitContactsCache
    let cachedDeviceContacts = allUniqueDeviceContactsCache
    let cachedIncomplete = allIncompleteItemsCache
    let initialThumbnailDigestsByID = cachedScanThumbnailDigestsByID
    let initialQueriedThumbnailIDs = cachedQueriedThumbnailIDs
    guard !cachedNonExplicit.isEmpty || !cachedDeviceContacts.isEmpty else {
      if hasCompletedInitialLoad {
        lastPublishedCountryConfiguration = currentCountryConfiguration
      }

      needsCachedCountryReevaluation = false
      isReevaluating = false
      return
    }

    needsCachedCountryReevaluation = true
    let generation = reevaluationGeneration
    isReevaluating = true
    let defaultRegion = defaultCountryRegionCode
    let pinnedRegions = pinnedCountryRegionCodes
    let evaluatedConfiguration = EvaluatedCountryConfiguration(
      defaultRegionCode: defaultRegion,
      pinnedRegionCodes: pinnedRegions
    )
    let profile = countryProfile
    let savedOverrides = manualCountryOverridesByID
    let savedCountryChecks = userCountryChecksByID
    let savedDuplicateChecks = userDuplicateChecksByID
    let savedDuplicateCustomizations = duplicateCustomizationsByID
    let savedPolishChecks = userCardPolishChecksByID
    let savedIncompleteChecks = userIncompleteChecksByID
    let snapshotCountryChecksRevision = userCountryChecksRevision
    let snapshotManualOverridesRevision = manualCountryOverridesRevision
    let snapshotDuplicateChecksRevision = userDuplicateChecksRevision
    let snapshotDuplicateCustomizationsRevision = duplicateCustomizationsRevision
    let snapshotPolishChecksRevision = userCardPolishChecksRevision
    let snapshotIncompleteChecksRevision = userIncompleteChecksRevision
    let snapshotIgnoredDigests = ignoredDigests
    let shouldPrebuildSearchIndexes =
      !searchText.isEmpty && !PreparedSearchQuery(rawQuery: searchText).isEmpty
    let storeRef = contactStore

    reevaluationTask = Task { @MainActor in
      defer {
        if self.reevaluationGeneration == generation {
          self.reevaluationTask = nil
          self.isReevaluating = false
        }
      }

      let worker = Task.detached(priority: .userInitiated) {
        () -> (
          [CountryCodeItem],
          [Contact],
          [Contact],
          [String: InvalidNumberItem],
          [DuplicateGroup],
          [CardPolishItem],
          [IncompleteCardItem],
          [IncompleteCardItem],
          SearchIndexes,
          FilteredIgnoreResults,
          [String: String],
          Set<String>
        )? in
        if Task.isCancelled {
          return nil
        }

        let scanCache = ContactScanCache(
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: profile
        )
        scanCache.seedPhoneContacts(cachedValid)
        scanCache.seedPhoneContacts(cachedNonExplicit)
        scanCache.seedPhoneContacts(cachedExplicitInvalids)
        var (newItems, unresolvedInvalids) = Self.resolveCountryCodeItems(
          from: cachedNonExplicit,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          profile: profile,
          manualOverridesByID: savedOverrides,
          userChecksByID: savedCountryChecks,
          scanCache: scanCache
        )
        newItems.sort { lhs, rhs in
          return Self.localeNameOrder(lhs.contact, rhs.contact)
        }

        if Task.isCancelled {
          return nil
        }

        let thumbnailMemo = ScanThumbnailMemo(
          initialDigestsByID: initialThumbnailDigestsByID,
          initialQueriedIDs: initialQueriedThumbnailIDs
        ) { identifiers in
          return storeRef.fetchThumbnailDigests(forContactIdentifiers: identifiers)
        }
        var groups = DuplicateDetector.detectGroups(
          from: cachedDeviceContacts,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: profile,
          scanCache: scanCache,
          thumbnailDigestProvider: { identifiers in
            return thumbnailMemo.thumbnailDigests(for: identifiers)
          }
        )
        Self.applySavedDuplicateCustomizationsAndChecks(
          customizations: savedDuplicateCustomizations,
          savedChecks: savedDuplicateChecks,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: profile,
          to: &groups
        )

        var polish = CardPolishEngine.detectItems(
          from: cachedDeviceContacts,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: profile,
          scanCache: scanCache
        )
        Self.applySavedCardPolishChecks(savedPolishChecks, to: &polish)

        let rawIncomplete: [IncompleteCardItem]
        if let cachedIncomplete {
          rawIncomplete = cachedIncomplete
        } else {
          rawIncomplete = IncompleteCardsEngine.detectItems(
            from: cachedDeviceContacts,
            thumbnailDigestProvider: { identifiers in
              return thumbnailMemo.thumbnailDigests(for: identifiers)
            }
          )
        }

        var incomplete = rawIncomplete
        Self.applySavedIncompleteChecks(savedIncompleteChecks, to: &incomplete)

        var combinedRawInvalids = cachedExplicitInvalids + unresolvedInvalids
        combinedRawInvalids.sort(by: Self.localeNameOrder)
        let analyzedInvalids = InvalidNumberAnalyzer.analyze(
          contacts: combinedRawInvalids,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: profile
        )

        if Task.isCancelled {
          return nil
        }

        let builtSearchIndexes: SearchIndexes
        if shouldPrebuildSearchIndexes {
          builtSearchIndexes = Self.buildSearchIndexes(
            validContacts: cachedValid,
            countryItems: newItems,
            duplicateGroups: groups,
            invalidItems: analyzedInvalids,
            polishItems: polish,
            incompleteItems: incomplete
          )
        } else {
          builtSearchIndexes = .empty
        }

        var invalidMap: [String: InvalidNumberItem] = [:]
        for entry in analyzedInvalids {
          invalidMap[entry.id] = entry
        }

        let filteredResults = Self.filterIgnoredResults(
          ignoredDigests: snapshotIgnoredDigests,
          stagedValid: cachedValid,
          countryItems: newItems,
          duplicates: groups,
          invalids: combinedRawInvalids,
          precomputedInvalidMap: invalidMap,
          polishItems: polish,
          incompleteItems: incomplete
        )

        let thumbnailSnapshot = thumbnailMemo.snapshot(keepingDuplicateGroups: groups)
        return (
          newItems,
          unresolvedInvalids,
          combinedRawInvalids,
          invalidMap,
          groups,
          polish,
          rawIncomplete,
          incomplete,
          builtSearchIndexes,
          filteredResults,
          thumbnailSnapshot.digestsByID,
          thumbnailSnapshot.queriedIDs
        )
      }

      let outcome = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }

      guard
        !Task.isCancelled,
        !isFetchingContacts,
        self.reevaluationGeneration == generation,
        let (
          rawNewItems,
          rawUnresolvedInvalids,
          sortedCombinedInvalids,
          invalidMap,
          rawRefreshedGroups,
          rawPolish,
          rawIncomplete,
          appliedIncomplete,
          builtSearchIndexes,
          filteredResults,
          refreshedThumbnailDigestsByID,
          refreshedQueriedThumbnailIDs
        ) = outcome
      else {
        return
      }

      cachedScanThumbnailDigestsByID = refreshedThumbnailDigestsByID
      cachedQueriedThumbnailIDs = refreshedQueriedThumbnailIDs

      let countryUserDictsChanged =
        manualCountryOverridesRevision != snapshotManualOverridesRevision
        || userCountryChecksRevision != snapshotCountryChecksRevision
      let duplicateUserDictsChanged =
        duplicateCustomizationsRevision != snapshotDuplicateCustomizationsRevision
        || userDuplicateChecksRevision != snapshotDuplicateChecksRevision
      let polishUserDictsChanged = userCardPolishChecksRevision != snapshotPolishChecksRevision
      let incompleteUserDictsChanged =
        userIncompleteChecksRevision != snapshotIncompleteChecksRevision

      var refreshedValid = cachedValid
      applyLiveFormatChecks(
        to: &refreshedValid,
        mayHaveStaleUnchecked: snapshotMayHaveUnchecked
      )

      var newItems = rawNewItems
      var unresolvedInvalids = rawUnresolvedInvalids
      let didPromoteLiveOverride: Bool
      if countryUserDictsChanged {
        didPromoteLiveOverride = applyLiveCountryOverridesAndChecks(
          to: &newItems,
          unresolvedInvalids: &unresolvedInvalids
        )
      } else {
        didPromoteLiveOverride = false
      }

      if didPromoteLiveOverride {
        newItems.sort { lhs, rhs in
          return Self.localeNameOrder(lhs.contact, rhs.contact)
        }
      }

      let combinedInvalid: [Contact]
      if didPromoteLiveOverride {
        let remainingIDs = Set(unresolvedInvalids.map(\.id))
        let explicitIDs = Set(cachedExplicitInvalids.map(\.id))
        combinedInvalid = sortedCombinedInvalids.filter { contact in
          if explicitIDs.contains(contact.id) || remainingIDs.contains(contact.id) {
            return true
          } else {
            return false
          }
        }
      } else {
        combinedInvalid = sortedCombinedInvalids
      }

      var refreshedGroups = rawRefreshedGroups
      let rebuiltDuplicateGroupIDs: Set<String>
      if duplicateUserDictsChanged {
        rebuiltDuplicateGroupIDs = Self.applySavedDuplicateCustomizationsAndChecks(
          customizations: duplicateCustomizationsByID,
          alreadyAppliedCustomizations: savedDuplicateCustomizations,
          savedChecks: userDuplicateChecksByID,
          defaultRegionCode: defaultRegion,
          pinnedRegionCodes: pinnedRegions,
          countryProfile: profile,
          to: &refreshedGroups
        )
      } else {
        rebuiltDuplicateGroupIDs = []
      }

      reconcileSavedDuplicateCustomizations(with: refreshedGroups)

      var refreshedPolish = rawPolish
      if polishUserDictsChanged {
        Self.applySavedCardPolishChecks(userCardPolishChecksByID, to: &refreshedPolish)
      }

      var refreshedIncomplete = appliedIncomplete
      allIncompleteItemsCache = rawIncomplete
      if incompleteUserDictsChanged {
        Self.applySavedIncompleteChecks(userIncompleteChecksByID, to: &refreshedIncomplete)
      }

      let precomputedFiltered: FilteredIgnoreResults?
      if ignoredDigests == filteredResults.sourceIgnoredDigests
        && !didPromoteLiveOverride
        && rebuiltDuplicateGroupIDs.isEmpty
      {
        var adjustedFiltered = filteredResults
        applyLiveFormatChecks(
          to: &adjustedFiltered.visibleFormatContacts,
          mayHaveStaleUnchecked: snapshotMayHaveUnchecked
        )
        if countryUserDictsChanged {
          var unusedInvalids: [Contact] = []
          applyLiveCountryOverridesAndChecks(
            to: &adjustedFiltered.visibleCountryItems,
            unresolvedInvalids: &unusedInvalids
          )
        }

        if duplicateUserDictsChanged {
          Self.applySavedDuplicateCustomizationsAndChecks(
            customizations: duplicateCustomizationsByID,
            alreadyAppliedCustomizations: savedDuplicateCustomizations,
            savedChecks: userDuplicateChecksByID,
            defaultRegionCode: defaultRegion,
            pinnedRegionCodes: pinnedRegions,
            countryProfile: profile,
            to: &adjustedFiltered.visibleDuplicates
          )
        }

        if polishUserDictsChanged {
          Self.applySavedCardPolishChecks(
            userCardPolishChecksByID,
            to: &adjustedFiltered.visiblePolish
          )
        }

        if incompleteUserDictsChanged {
          Self.applySavedIncompleteChecks(
            userIncompleteChecksByID,
            to: &adjustedFiltered.visibleIncomplete
          )
        }

        precomputedFiltered = adjustedFiltered
      } else {
        precomputedFiltered = nil
      }

      publishFilteredResults(
        stagedValid: refreshedValid,
        countryItems: newItems,
        duplicates: refreshedGroups,
        invalids: combinedInvalid,
        precomputedInvalidMap: invalidMap,
        polishItems: refreshedPolish,
        incompleteItems: refreshedIncomplete,
        evaluatedCountryConfiguration: evaluatedConfiguration,
        precomputedSearchIndexes: builtSearchIndexes,
        rebuiltDuplicateGroupIDs: rebuiltDuplicateGroupIDs,
        precomputedFiltered: precomputedFiltered
      )
    }
  }

  private func applyLiveFormatChecks(
    to contacts: inout [Contact],
    mayHaveStaleUnchecked: Bool
  ) {
    guard !userFormatChecksByID.isEmpty || mayHaveStaleUnchecked else {
      return
    }

    for index in contacts.indices {
      if let saved = userFormatChecksByID[contacts[index].id],
        saved.rawPhoneNumber == contacts[index].phoneNumber
      {
        contacts[index].isChecked = saved.isChecked
      } else {
        contacts[index].isChecked = true
      }
    }
  }

  @discardableResult
  private func applyLiveCountryOverridesAndChecks(
    to items: inout [CountryCodeItem],
    unresolvedInvalids: inout [Contact]
  ) -> Bool {
    guard !manualCountryOverridesByID.isEmpty || !userCountryChecksByID.isEmpty else {
      return false
    }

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

    var promotedAny = false
    var remainingInvalids: [Contact] = []
    for contact in unresolvedInvalids {
      if let manual = manualCountryOverridesByID[contact.id],
        manual.rawPhoneNumber == contact.phoneNumber
      {
        promotedAny = true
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
    return promotedAny
  }

  private func reconcileSavedDuplicateCustomizations(with groups: [DuplicateGroup]) {
    for group in groups {
      if group.customization.isDefault {
        duplicateCustomizationsByID.removeValue(forKey: group.id)
      } else if duplicateCustomizationsByID[group.id] != nil {
        duplicateCustomizationsByID[group.id] = group.customization
      }
    }
  }

  // MARK: - Nonisolated Resolution, Filtering & Sorting Helpers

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

  nonisolated private static func filterIgnoredResults(
    ignoredDigests: Set<String>,
    stagedValid: [Contact],
    countryItems: [CountryCodeItem],
    duplicates: [DuplicateGroup],
    invalids: [Contact],
    precomputedInvalidMap: [String: InvalidNumberItem],
    polishItems: [CardPolishItem],
    incompleteItems: [IncompleteCardItem]
  ) -> FilteredIgnoreResults {
    var matchedIgnored: [IgnoredCleanupItem] = []
    var seenIgnoredDigests: Set<String> = []
    func appendMatchedIgnoredIfUnique(_ item: IgnoredCleanupItem) {
      if seenIgnoredDigests.insert(item.digest).inserted {
        matchedIgnored.append(item)
      }
    }

    let hasIgnoredDigests = !ignoredDigests.isEmpty
    var visibleFormatContacts: [Contact] = []
    for contact in stagedValid where contact.needsFormatting() {
      if !hasIgnoredDigests {
        visibleFormatContacts.append(contact)
        continue
      }

      let digest = makeIgnoreDigest(
        category: .formatNumbers,
        targetID: contact.id,
        signature: contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        appendMatchedIgnoredIfUnique(
          IgnoredCleanupItem(
            digest: digest,
            category: .formatNumbers,
            title: contact.name,
            subtitle: contact.phoneNumber
          )
        )
      } else {
        visibleFormatContacts.append(contact)
      }
    }

    var visibleCountryItems: [CountryCodeItem] = []
    for item in countryItems {
      if !hasIgnoredDigests {
        visibleCountryItems.append(item)
        continue
      }

      let digest = makeIgnoreDigest(
        category: .countryCodes,
        targetID: item.id,
        signature: item.contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        appendMatchedIgnoredIfUnique(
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

    var visibleDuplicates: [DuplicateGroup] = []
    for group in duplicates {
      if !hasIgnoredDigests {
        visibleDuplicates.append(group)
        continue
      }

      let digest = makeIgnoreDigest(
        category: .duplicates,
        targetID: group.id,
        signature: group.ignoreSignature
      )
      if ignoredDigests.contains(digest) {
        appendMatchedIgnoredIfUnique(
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

    var visibleInvalids: [Contact] = []
    var visibleInvalidMap: [String: InvalidNumberItem] = [:]
    for contact in invalids {
      if !hasIgnoredDigests {
        visibleInvalids.append(contact)
        if let analyzed = precomputedInvalidMap[contact.id] {
          visibleInvalidMap[contact.id] = analyzed
        }

        continue
      }

      let digest = makeIgnoreDigest(
        category: .invalidContacts,
        targetID: contact.id,
        signature: contact.phoneNumber
      )
      if ignoredDigests.contains(digest) {
        appendMatchedIgnoredIfUnique(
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

    var visiblePolish: [CardPolishItem] = []
    for item in polishItems {
      if !hasIgnoredDigests {
        visiblePolish.append(item)
        continue
      }

      let digest = makeIgnoreDigest(
        category: .cardPolish,
        targetID: item.id,
        signature: item.changeSignature
      )
      if ignoredDigests.contains(digest) {
        appendMatchedIgnoredIfUnique(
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

    var visibleIncomplete: [IncompleteCardItem] = []
    for item in incompleteItems {
      if !hasIgnoredDigests {
        visibleIncomplete.append(item)
        continue
      }

      let digest = makeIgnoreDigest(
        category: .incompleteCards,
        targetID: item.id,
        signature: item.stateSignature
      )
      if ignoredDigests.contains(digest) {
        appendMatchedIgnoredIfUnique(
          IgnoredCleanupItem(
            digest: digest,
            category: .incompleteCards,
            title: item.displayTitle,
            subtitle: item.kind.badgeTitle
          )
        )
      } else {
        visibleIncomplete.append(item)
      }
    }

    return FilteredIgnoreResults(
      sourceIgnoredDigests: ignoredDigests,
      visibleFormatContacts: visibleFormatContacts,
      visibleCountryItems: visibleCountryItems,
      visibleDuplicates: visibleDuplicates,
      visibleInvalids: visibleInvalids,
      visibleInvalidMap: visibleInvalidMap,
      visiblePolish: visiblePolish,
      visibleIncomplete: visibleIncomplete,
      matchedIgnoredItems: matchedIgnored
    )
  }

  nonisolated private static func resolveCountryCodeItems(
    from pendingNonExplicit: [Contact],
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    profile: AddressBookCountryProfile,
    manualOverridesByID: [String: SavedCountryOverride],
    userChecksByID: [String: SavedPhoneCheck],
    scanCache: ContactScanCache? = nil
  ) -> (items: [CountryCodeItem], unresolvedInvalids: [Contact]) {
    var items: [CountryCodeItem] = []
    var invalids: [Contact] = []

    for contact in pendingNonExplicit {
      let resolution = CountryCodeResolver.resolve(
        for: contact,
        defaultRegionCode: defaultRegionCode,
        pinnedRegionCodes: pinnedRegionCodes,
        profile: profile,
        scanCache: scanCache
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

  @discardableResult
  nonisolated private static func applySavedDuplicateCustomizationsAndChecks(
    customizations: [String: DuplicateMergeCustomization],
    alreadyAppliedCustomizations: [String: DuplicateMergeCustomization]? = nil,
    savedChecks: [String: SavedDuplicateCheck],
    defaultRegionCode: String,
    pinnedRegionCodes: [String],
    countryProfile: AddressBookCountryProfile,
    to groups: inout [DuplicateGroup]
  ) -> Set<String> {
    let hasAppliedCustomizations: Bool
    if let alreadyAppliedCustomizations {
      if alreadyAppliedCustomizations.isEmpty {
        hasAppliedCustomizations = false
      } else {
        hasAppliedCustomizations = true
      }
    } else {
      hasAppliedCustomizations = false
    }

    guard !savedChecks.isEmpty || !customizations.isEmpty || hasAppliedCustomizations else {
      return []
    }

    var rebuiltGroupIDs: Set<String> = []
    for index in groups.indices {
      let groupID = groups[index].id
      let desiredCustomization = customizations[groupID] ?? DuplicateMergeCustomization()
      let didAlreadyApply: Bool
      if let alreadyAppliedCustomizations {
        let appliedCustomization =
          alreadyAppliedCustomizations[groupID] ?? DuplicateMergeCustomization()
        if appliedCustomization == desiredCustomization {
          didAlreadyApply = true
        } else {
          didAlreadyApply = false
        }
      } else {
        didAlreadyApply = false
      }

      if !didAlreadyApply && groups[index].customization != desiredCustomization {
        groups[index] = ContactMerger.rebuildDuplicateGroup(
          groups[index],
          with: desiredCustomization,
          defaultRegionCode: defaultRegionCode,
          pinnedRegionCodes: pinnedRegionCodes,
          countryProfile: countryProfile
        )
        rebuiltGroupIDs.insert(groupID)
      }

      guard let previous = savedChecks[groupID] else {
        continue
      }

      if groups[index].needsReview && !previous.wasNeedsReview && previous.isChecked {
        groups[index].isChecked = false
      } else {
        groups[index].isChecked = previous.isChecked
      }
    }

    return rebuiltGroupIDs
  }

  nonisolated private static func applySavedCardPolishChecks(
    _ savedChecks: [String: SavedCardCheck],
    to items: inout [CardPolishItem]
  ) {
    guard !savedChecks.isEmpty else {
      return
    }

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

  nonisolated private static func applySavedIncompleteChecks(
    _ savedChecks: [String: SavedCardCheck],
    to items: inout [IncompleteCardItem]
  ) {
    guard !savedChecks.isEmpty else {
      return
    }

    for index in items.indices {
      guard let previous = savedChecks[items[index].id],
        previous.signature == items[index].stateSignature
      else {
        continue
      }

      let isNeedsReview = !items[index].kind.isReadyToRemoveByDefault
      if isNeedsReview && !previous.wasNeedsReview && previous.isChecked {
        items[index].isChecked = false
      } else {
        items[index].isChecked = previous.isChecked
      }
    }
  }

  nonisolated private static func isPlausiblePhoneBodyBeforeExtension(_ body: String) -> Bool {
    let digitCount = CountryCodeResolver.extractAllASCIIDigits(from: body).count
    guard digitCount >= 3 else {
      return false
    }

    var letterCount = 0
    for scalar in body.unicodeScalars {
      if scalar.properties.isAlphabetic {
        letterCount += 1
      }
    }

    if letterCount <= digitCount * 2 {
      return true
    } else {
      return false
    }
  }

  nonisolated private static func splitMultiNumberSearchSegments(_ text: String) -> [String] {
    return CountryCodeResolver.splitMultiNumberSegments(text)
  }

  nonisolated private static func appendEmailSearchFields(
    from deviceContact: CNContact,
    to fields: inout [String]
  ) {
    guard deviceContact.isKeyAvailable(CNContactEmailAddressesKey) else {
      return
    }

    for entry in deviceContact.emailAddresses {
      let cleaned = CountryCodeResolver.cleanEmailOrURLString(String(entry.value))
      if !cleaned.isEmpty {
        fields.append(cleaned)
      }
    }
  }

  nonisolated private static func buildSearchIndexes(
    validContacts: [Contact],
    countryItems: [CountryCodeItem],
    duplicateGroups: [DuplicateGroup],
    invalidItems: [InvalidNumberItem],
    polishItems: [CardPolishItem],
    incompleteItems: [IncompleteCardItem]
  ) -> SearchIndexes {
    var indexes = SearchIndexes()
    for contact in validContacts where contact.needsFormatting() {
      indexes.format[contact.id] = makeFormatSearchDocument(for: contact)
    }

    for item in countryItems {
      indexes.country[item.id] = makeCountrySearchDocument(for: item)
    }

    for group in duplicateGroups {
      indexes.duplicate[group.id] = makeDuplicateSearchDocument(for: group)
    }

    for item in invalidItems {
      indexes.invalid[item.id] = makeInvalidSearchDocument(for: item)
    }

    for item in polishItems {
      indexes.polish[item.id] = makeCardPolishSearchDocument(for: item)
    }

    for item in incompleteItems {
      indexes.incomplete[item.id] = makeIncompleteSearchDocument(for: item)
    }

    return indexes
  }

  nonisolated private static func makeFormatSearchDocument(
    for contact: Contact
  ) -> PreparedSearchDocument {
    var fields: [String] = [
      contact.name,
      contact.phoneNumber,
      contact.formatPhoneNumber(),
      contact.phoneNumberLabel,
    ]
    appendEmailSearchFields(from: contact.deviceContact, to: &fields)
    return PreparedSearchDocument(fields: fields)
  }

  nonisolated private static func makeInvalidSearchDocument(
    for item: InvalidNumberItem
  ) -> PreparedSearchDocument {
    var fields: [String] = [
      item.contact.name,
      item.contact.phoneNumber,
      item.contact.phoneNumberLabel,
      item.diagnosis,
      item.proposedPreview ?? "",
    ]
    appendEmailSearchFields(from: item.contact.deviceContact, to: &fields)
    return PreparedSearchDocument(fields: fields)
  }

  nonisolated private static func makeCountrySearchDocument(
    for item: CountryCodeItem
  ) -> PreparedSearchDocument {
    let selectedRegion = item.selectedCandidate.regionCode
    let selectedCallingCode = item.selectedCandidate.callingCode
    let countryName = CountryCatalog.localizedName(for: selectedRegion)
    var fields: [String] = [
      item.contact.name,
      item.contact.phoneNumber,
      item.formattedReplacement(),
      item.contact.phoneNumberLabel,
      selectedRegion,
      countryName,
      "+\(selectedCallingCode)",
      item.selectedCandidate.reason,
    ]
    for candidate in item.candidates {
      if candidate.regionCode == selectedRegion && candidate.callingCode == selectedCallingCode {
        continue
      }

      fields.append(candidate.regionCode)
      fields.append(CountryCatalog.localizedName(for: candidate.regionCode))
      fields.append("+\(candidate.callingCode)")
    }

    appendEmailSearchFields(from: item.contact.deviceContact, to: &fields)
    return PreparedSearchDocument(fields: fields)
  }

  nonisolated private static func makeDuplicateSearchDocument(
    for group: DuplicateGroup
  ) -> PreparedSearchDocument {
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
      for phoneSummary in source.phoneSummaries {
        fields.append(phoneSummary)
      }

      for emailSummary in source.emailSummaries {
        fields.append(emailSummary)
      }
    }

    return PreparedSearchDocument(fields: fields)
  }

  nonisolated private static func makeCardPolishSearchDocument(
    for item: CardPolishItem
  ) -> PreparedSearchDocument {
    var fields: [String] = [
      item.displayName,
      item.proposedDisplayName,
    ]
    for change in item.changes {
      fields.append(change.badge)
      fields.append(change.beforeSummary)
      fields.append(change.afterSummary)
    }

    appendEmailSearchFields(from: item.sourceContact, to: &fields)

    if item.sourceContact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for phone in item.sourceContact.phoneNumbers {
        fields.append(phone.value.stringValue)
      }
    }

    return PreparedSearchDocument(fields: fields)
  }

  nonisolated private static func makeIncompleteSearchDocument(
    for item: IncompleteCardItem
  ) -> PreparedSearchDocument {
    var fields: [String] = [
      item.displayTitle,
      item.detailSummary,
      item.kind.badgeTitle,
    ]
    appendEmailSearchFields(from: item.contact, to: &fields)

    if item.contact.isKeyAvailable(CNContactPhoneNumbersKey) {
      for phone in item.contact.phoneNumbers {
        fields.append(phone.value.stringValue)
      }
    }

    return PreparedSearchDocument(fields: fields)
  }

  nonisolated private static func formatContactMatchesSearch(
    _ contact: Contact,
    query: String
  ) -> Bool {
    return makeFormatSearchDocument(for: contact).matches(PreparedSearchQuery(rawQuery: query))
  }

  nonisolated private static func invalidItemMatchesSearch(
    _ item: InvalidNumberItem,
    query: String
  ) -> Bool {
    return makeInvalidSearchDocument(for: item).matches(PreparedSearchQuery(rawQuery: query))
  }

  nonisolated private static func countryItemMatchesSearch(
    _ item: CountryCodeItem,
    query: String
  ) -> Bool {
    return makeCountrySearchDocument(for: item).matches(PreparedSearchQuery(rawQuery: query))
  }

  nonisolated private static func duplicateGroupMatchesSearch(
    _ group: DuplicateGroup,
    query: String
  ) -> Bool {
    return makeDuplicateSearchDocument(for: group).matches(PreparedSearchQuery(rawQuery: query))
  }

  nonisolated private static func cardPolishItemMatchesSearch(
    _ item: CardPolishItem,
    query: String
  ) -> Bool {
    return makeCardPolishSearchDocument(for: item).matches(PreparedSearchQuery(rawQuery: query))
  }

  nonisolated private static func incompleteItemMatchesSearch(
    _ item: IncompleteCardItem,
    query: String
  ) -> Bool {
    return makeIncompleteSearchDocument(for: item).matches(PreparedSearchQuery(rawQuery: query))
  }

  nonisolated private static func localeNameOrder(_ lhs: Contact, _ rhs: Contact) -> Bool {
    let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
    if comparison != .orderedSame {
      return comparison == .orderedAscending
    }

    return lhs.id < rhs.id
  }
}
