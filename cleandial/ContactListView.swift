import AppRating
import Contacts
import SwiftUI
import UniformTypeIdentifiers

private struct HydratedDetailContact: Identifiable {
  let id: String
  let contact: CNContact
}

private enum CountryPickerTarget: Identifiable {
  case defaultCountry
  case activeCountries
  case itemOverride(itemID: String, allowedRegionCodes: Set<String>)

  var id: String {
    switch self {
    case .defaultCountry:
      "defaultCountry"
    case .activeCountries:
      "activeCountries"
    case .itemOverride(let itemID, _):
      "override-\(itemID)"
    }
  }
}

private struct DuplicatePreviewTarget: Identifiable, Equatable {
  let id: String
}

private enum OverlayActivityKind {
  case primaryCategoryAction
  case repairingInvalid
  case undoing
  case preparingBackup
}

struct ContactListView: View {
  @State private var viewModel = ContactListViewModel()
  @State private var activeSheet: Sheet?
  @State private var isOperationInProgress: Bool = false
  @State private var overlayActivity: OverlayActivityKind = .primaryCategoryAction
  @State private var selectedDetailContact: HydratedDetailContact?
  @State private var countryPickerTarget: CountryPickerTarget?
  @State private var duplicatePreviewTarget: DuplicatePreviewTarget?
  @State private var pendingConfirmedSingleMerge: Bool = false
  @State private var showingMergeConfirmation: Bool = false
  @State private var showingIncompleteRemovalConfirmation: Bool = false
  @State private var showingIgnoredItemsSheet: Bool = false
  @State private var showingUndoHistorySheet: Bool = false
  @State private var pendingHistoryUndo: Bool = false
  @State private var backupDocumentToExport: VCardBackupDocument?
  @State private var showingBackupExporter: Bool = false

  @Environment(\.openURL) private var openURL
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack {
      List {
        dashboardSection
        activeCategorySections
        ignoredFooterSectionIfNeeded
      }
      .listStyle(.insetGrouped)
      .listSectionSpacing(.compact)
      .navigationTitle("Clean Dial")
      .navigationBarTitleDisplayMode(.large)
      .searchable(
        text: $viewModel.searchText,
        placement: .navigationBarDrawer(displayMode: .automatic),
        prompt: Text(searchPromptText)
      )
      .task {
        await viewModel.loadInitialContactsIfNeeded()
      }
      .refreshable {
        await viewModel.getContacts()
      }
      .onChange(of: scenePhase) {
        if scenePhase == .active {
          viewModel.refreshRatingBannerState()
          viewModel.triggerForegroundContactsRefresh()
        }
      }
      .sensoryFeedback(.selection, trigger: viewModel.selectedCategory)
      .onChange(of: viewModel.duplicateGroupsRevision) {
        if let target = duplicatePreviewTarget,
          !viewModel.duplicateGroups.contains(where: { group in
            return group.id == target.id
          })
        {
          pendingConfirmedSingleMerge = false
          viewModel.cancelSingleDuplicateMergeConfirmation()
          duplicatePreviewTarget = nil
        }
      }
      .onChange(of: viewModel.pendingMergeConfirmationCount) { _, remainingCount in
        if showingMergeConfirmation && remainingCount == 0 && !isOperationInProgress {
          showingMergeConfirmation = false
        }
      }
      .onChange(of: viewModel.pendingIncompleteRemovalConfirmationCount) { _, remainingCount in
        if showingIncompleteRemovalConfirmation && remainingCount == 0 && !isOperationInProgress {
          showingIncompleteRemovalConfirmation = false
        }
      }
      .sheet(
        item: $selectedDetailContact,
        onDismiss: {
          viewModel.triggerReloadContactsAfterChange()
        }
      ) { detail in
        ContactDetailView(contact: detail.contact)
      }
      .sheet(
        item: $activeSheet,
        onDismiss: {
          viewModel.refreshRatingBannerState()
        }
      ) { sheet in
        sheet.view
      }
      .sheet(item: $countryPickerTarget) { target in
        countryPickerSheetContent(for: target)
      }
      .sheet(
        item: $duplicatePreviewTarget,
        onDismiss: {
          if pendingConfirmedSingleMerge {
            pendingConfirmedSingleMerge = false
            executeConfirmedSingleGroupMerge()
          } else {
            viewModel.cancelSingleDuplicateMergeConfirmation()
          }
        }
      ) { target in
        if let group = viewModel.duplicateGroups.first(where: { candidate in
          return candidate.id == target.id
        }) {
          DuplicateGroupDetailSheet(
            group: group,
            isLoading: viewModel.isBusy || isOperationInProgress,
            hasPendingMergeConfirmation: viewModel.pendingSingleMergeTarget?.id == group.id
              && viewModel.pendingSingleMergeTarget?.signature == group.confirmationSignature,
            onUpdateCustomization: { updatedCustomization in
              viewModel.updateDuplicateGroupCustomization(updatedCustomization, for: group.id)
            },
            onPrepareMergeConfirmation: {
              if viewModel.prepareSingleDuplicateMergeConfirmation(for: group.id) == nil {
                return false
              } else {
                return true
              }
            },
            onCancelMergeConfirmation: {
              viewModel.cancelSingleDuplicateMergeConfirmation()
            },
            onConfirmMerge: {
              pendingConfirmedSingleMerge = true
            }
          )
        }
      }
      .sheet(isPresented: $showingIgnoredItemsSheet) {
        IgnoredItemsSheet(
          activeIgnoredItems: viewModel.activeIgnoredItems,
          totalStoredCount: viewModel.totalStoredIgnoredCount,
          onRestoreItem: { digest in
            viewModel.restoreIgnoredSuggestion(digest: digest)
          },
          onRestoreAll: {
            viewModel.restoreAllIgnoredSuggestions()
          }
        )
      }
      .sheet(
        isPresented: $showingUndoHistorySheet,
        onDismiss: {
          if pendingHistoryUndo {
            pendingHistoryUndo = false
            executeUndoLastAction()
          }
        }
      ) {
        UndoHistorySheet(
          entries: viewModel.undoStack,
          isBusy: isOperationInProgress || viewModel.isBusy,
          onUndoMostRecent: {
            pendingHistoryUndo = true
          }
        )
      }
      .fileExporter(
        isPresented: $showingBackupExporter,
        document: backupDocumentToExport,
        contentTypes: [.vCard],
        defaultFilename: VCardBackupExporter.defaultFilename(),
        onCompletion: { result in
          backupDocumentToExport = nil
          if case .failure = result {
            viewModel.operationErrorMessage = "Could not save the exported vCard backup file."
          }
        },
        onCancellation: {
          backupDocumentToExport = nil
        }
      )
      .alert(
        "Notice",
        isPresented: operationErrorBinding
      ) {
        Button("OK", role: .cancel) {
          viewModel.operationErrorMessage = nil
        }
      } message: {
        Text(viewModel.operationErrorMessage ?? "")
      }
      .confirmationDialog(
        mergeConfirmationTitle,
        isPresented: $showingMergeConfirmation,
        titleVisibility: .visible
      ) {
        Button("Merge Contacts", role: .destructive) {
          executeBatchDuplicateMerge()
        }

        Button("Cancel", role: .cancel) {
          viewModel.cancelBatchDuplicateMergeConfirmation()
        }
      } message: {
        Text(
          "Selected phone numbers, emails, addresses, photos, and accessible details will be combined onto the primary contact per group, and redundant cards will be deleted. Notes on each primary card are preserved."
        )
      }
      .confirmationDialog(
        incompleteRemovalConfirmationTitle,
        isPresented: $showingIncompleteRemovalConfirmation,
        titleVisibility: .visible
      ) {
        Button("Remove Contacts", role: .destructive) {
          executeBatchIncompleteRemoval()
        }

        Button("Cancel", role: .cancel) {
          viewModel.cancelBatchIncompleteRemovalConfirmation()
        }
      } message: {
        Text(
          "Selected contact cards will be removed from your Contacts database. You can undo this during the current app session. Note that iOS restricts reading contact notes, so verify before removing cards you use solely for notes."
        )
      }
      .disabled(isOperationInProgress)
      .overlay {
        if isOperationInProgress {
          operationOverlay
        }
      }
      .safeAreaInset(edge: .bottom) {
        if showsBottomActionBar {
          bottomActionBar
        }
      }
      .toolbar {
        if viewModel.canUndo {
          ToolbarItem(placement: .topBarLeading) {
            Button(action: {
              executeUndoLastAction()
            }) {
              Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(isOperationInProgress || viewModel.isBusy)
            .accessibilityLabel("Undo last cleanup")
          }
        }

        ToolbarItem(placement: .topBarTrailing) {
          toolsMenuButton
        }
      }
    }
  }

  private var toolsMenuButton: some View {
    Menu {
      Button {
        startVCardBackupExport()
      } label: {
        Label("Export Contacts Backup (.vcf)", systemImage: "square.and.arrow.up")
      }
      .disabled(
        !viewModel.hasCompletedInitialLoad
          || viewModel.isBusy
          || viewModel.addressBookHealth.totalContactCards == 0
      )

      Button {
        showingUndoHistorySheet = true
      } label: {
        Label(
          "Session Undo (\(viewModel.undoStack.count))",
          systemImage: "clock.arrow.circlepath"
        )
      }

      Button {
        showingIgnoredItemsSheet = true
      } label: {
        Label(
          "Ignored Suggestions (\(viewModel.totalStoredIgnoredCount))",
          systemImage: "eye.slash"
        )
      }

      if !viewModel.availableContainers.isEmpty {
        Menu {
          Button {
            viewModel.setSelectedContainerID(nil)
          } label: {
            if viewModel.selectedContainerID == nil {
              Label("All Accounts", systemImage: "checkmark")
            } else {
              Text("All Accounts")
            }
          }

          ForEach(viewModel.availableContainers) { container in
            Button {
              viewModel.setSelectedContainerID(container.id)
            } label: {
              if viewModel.selectedContainerID == container.id {
                Label(
                  "\(container.displayName) (\(container.contactCount))",
                  systemImage: "checkmark"
                )
              } else {
                Label(
                  "\(container.displayName) (\(container.contactCount))",
                  systemImage: container.systemImage
                )
              }
            }
          }
        } label: {
          Label("Filter by Account", systemImage: "person.crop.rectangle.stack")
        }
      }

      Divider()

      Button {
        countryPickerTarget = .defaultCountry
      } label: {
        Label("Default Country (\(viewModel.defaultCountryRegionCode))", systemImage: "flag")
      }

      Button {
        countryPickerTarget = .activeCountries
      } label: {
        Label("Active Countries", systemImage: "globe")
      }

      Divider()

      Button {
        activeSheet = .about
      } label: {
        Label("About Clean Dial", systemImage: "info.circle")
      }
    } label: {
      Image(systemName: "ellipsis.rectangle")
    }
    .disabled(isOperationInProgress)
    .accessibilityLabel("More options")
  }

  // MARK: - Dashboard Header Section

  private var dashboardSection: some View {
    Section {
      VStack(spacing: 12) {
        if viewModel.availableContainers.count > 1 || viewModel.selectedContainerID != nil {
          AccountFilterBar(
            containers: viewModel.availableContainers,
            selectedContainerID: viewModel.selectedContainerID,
            onSelectContainer: { containerID in
              viewModel.setSelectedContainerID(containerID)
            }
          )
          .padding(.top, DashboardCardStyle.accountFilterTopClearance)
        }

        HealthSummaryCard(
          health: viewModel.addressBookHealth,
          isLoading: viewModel.isLoading,
          hasCompletedInitialLoad: viewModel.hasCompletedInitialLoad
        )

        if let bannerTitle = viewModel.latestUndoBannerTitle, viewModel.canUndo {
          undoBannerView(title: bannerTitle)
        }

        if viewModel.shouldShowRatingBanner, let writeReviewURL = AppLinks.appStoreWriteReview {
          RatingPromptCardView(
            title: "Contacts looking clean!",
            message:
              "If Clean Dial saved you time, a quick App Store rating helps others discover it.",
            onRate: {
              withAnimation(.snappy(duration: 0.22)) {
                viewModel.recordRatingBannerRateTap()
              }

              openURL(writeReviewURL)
            },
            onDismiss: {
              withAnimation(.snappy(duration: 0.22)) {
                viewModel.dismissRatingBanner()
              }
            }
          )
        }

        let visibleCategories = viewModel.actionableCategories
        if !visibleCategories.isEmpty {
          SmartTileGrid(
            categories: visibleCategories,
            selectedCategory: viewModel.selectedCategory,
            countForCategory: { category in
              viewModel.count(for: category)
            },
            onSelect: { category in
              withAnimation(.snappy(duration: 0.25)) {
                viewModel.selectedCategory = category
              }
            }
          )
        }
      }
      .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
    }
  }

  private func undoBannerView(title: String) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "checkmark.circle.fill")
        .foregroundStyle(.green)
        .accessibilityHidden(true)

      Text(title)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.primary)
        .lineLimit(1)

      Spacer(minLength: 4)

      Button("Undo") {
        executeUndoLastAction()
      }
      .font(.caption.weight(.semibold))
      .buttonStyle(.borderedProminent)
      .buttonBorderShape(.capsule)
      .disabled(isOperationInProgress || viewModel.isBusy)

      Button {
        viewModel.latestUndoBannerTitle = nil
      } label: {
        Image(systemName: "xmark")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss undo banner")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .frame(minHeight: DashboardCardStyle.undoBannerMinHeight)
    .background(
      Color(uiColor: .secondarySystemGroupedBackground),
      in: RoundedRectangle(
        cornerRadius: DashboardCardStyle.undoBannerCornerRadius,
        style: .continuous
      )
    )
  }

  private var searchPromptText: String {
    if viewModel.actionableCategories.isEmpty {
      return "Search Contacts"
    } else {
      return "Search \(viewModel.selectedCategory.sectionTitle)"
    }
  }

  @ViewBuilder
  private var ignoredFooterSectionIfNeeded: some View {
    if viewModel.actionableCategories.isEmpty {
      let totalActiveIgnored = viewModel.activeIgnoredItems.count
      if totalActiveIgnored > 0 {
        Section {
          Button {
            showingIgnoredItemsSheet = true
          } label: {
            HStack(spacing: 8) {
              Image(systemName: "eye.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)

              Text(ignoredAllCleanSummary(count: totalActiveIgnored))
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)

              Spacer()

              Text("Manage")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            }
          }
        }
        .id("ignored-footer-all-clean")
      }
    } else {
      let categoryIgnoredCount = viewModel.ignoredItemsCount(for: viewModel.selectedCategory)
      if categoryIgnoredCount > 0 {
        Section {
          Button {
            showingIgnoredItemsSheet = true
          } label: {
            HStack(spacing: 8) {
              Image(systemName: "eye.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)

              Text("\(categoryIgnoredCount) ignored in \(viewModel.selectedCategory.title)")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)

              Spacer()

              Text("Manage")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            }
          }
        }
        .id("ignored-footer-\(viewModel.selectedCategory.rawValue)")
      }
    }
  }

  private func ignoredAllCleanSummary(count: Int) -> String {
    if count == 1 {
      return "1 ignored suggestion"
    } else {
      return "\(count) ignored suggestions"
    }
  }

  // MARK: - Inline Active Category Sections

  @ViewBuilder
  private var activeCategorySections: some View {
    if viewModel.actionableCategories.isEmpty {
      Section {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else if viewModel.addressBookHealth.totalContacts == 0
          && viewModel.addressBookHealth.totalContactCards == 0
        {
          EmptyStateRowView(
            title: "No Contacts Found",
            description: "Your address book doesn't contain any contacts yet.",
            systemImage: "person.crop.circle.badge.checkmark",
            iconColor: .secondary
          )
        } else {
          EmptyStateRowView(
            title: "All Clean",
            description:
              "Every phone number and contact card in your address book looks great.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      }
      .id("all-clean-overview")
    } else {
      switch viewModel.selectedCategory {
      case .formatNumbers:
        formatNumbersSections
      case .countryCodes:
        countryCodesSections
      case .duplicates:
        duplicatesSections
      case .invalidContacts:
        invalidContactsSection
      case .cardPolish:
        cardPolishSections
      case .incompleteCards:
        incompleteCardsSections
      }
    }
  }

  @ViewBuilder
  private var formatNumbersSections: some View {
    let allPending = viewModel.contactsNeedingFormatting
    let visiblePending = viewModel.filteredContactsNeedingFormatting

    Section {
      if allPending.isEmpty {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else {
          EmptyStateRowView(
            title: "All Numbers Formatted",
            description:
              "All numbers with a country code already match International format.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      } else if visiblePending.isEmpty {
        noSearchResultsRow
      } else {
        ForEach(visiblePending) { contact in
          if let formatted = contact.formattedPhoneNumberIfNeeded() {
            ContactView(
              isChecked: contact.isChecked,
              name: contact.name,
              initials: contact.initials,
              avatarColorIndex: contact.avatarColorIndex,
              phoneNumber: formatted,
              originalPhoneNumber: contact.phoneNumber,
              phoneNumberLabel: contact.phoneNumberLabel,
              onToggle: {
                viewModel.toggleSelection(for: contact.id)
              }
            )
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
              Button {
                viewModel.ignoreFormatContact(contact)
              } label: {
                Label("Keep As-Is", systemImage: "eye.slash")
              }
              .tint(.gray)
            }
          }
        }
      }
    } header: {
      HStack {
        Text(CleanupCategory.formatNumbers.sectionTitle)

        Spacer()

        if !visiblePending.isEmpty {
          Button(selectAllFormatButtonTitle) {
            let nextCheckedState: Bool
            if viewModel.allPendingContactsSelected {
              nextCheckedState = false
            } else {
              nextCheckedState = true
            }

            viewModel.setAllPendingContactsChecked(nextCheckedState)
          }
          .font(.footnote.weight(.semibold))
          .textCase(nil)
        }
      }
    }
    .id("format-numbers-content")
  }

  @ViewBuilder
  private var countryCodesSections: some View {
    Section {
      CountryCodesConfigRows(
        defaultRegionCode: viewModel.defaultCountryRegionCode,
        activeRegionCodes: viewModel.activeCountryRegionCodes,
        onTapDefaultCountry: {
          countryPickerTarget = .defaultCountry
        },
        onTapActiveCountries: {
          countryPickerTarget = .activeCountries
        }
      )
    } header: {
      Text(CleanupCategory.countryCodes.sectionTitle)
    }
    .id("country-codes-config")

    if viewModel.countryCodeItems.isEmpty {
      Section {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else {
          EmptyStateRowView(
            title: "All Country Codes Present",
            description:
              "Every valid phone number in your address book already includes a country code.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      }
      .id("country-codes-empty")
    } else {
      let reviewItems = viewModel.filteredNeedsReviewCountryCodeItems
      let readyItems = viewModel.filteredReadyCountryCodeItems

      if reviewItems.isEmpty && readyItems.isEmpty {
        Section {
          noSearchResultsRow
        }
        .id("country-codes-no-search")
      } else {
        if !reviewItems.isEmpty {
          Section {
            ForEach(reviewItems) { item in
              NeedsReviewCountryCodeRowView(
                item: item,
                onSelectCountry: { regionCode in
                  viewModel.selectCountryCode(regionCode, for: item.id)
                },
                onTapMoreCountries: {
                  openOverridePicker(for: item)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreCountryCodeItem(item)
                } label: {
                  Label("Keep As-Is", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Needs Review (\(reviewItems.count))")
                .monospacedDigit()
              Spacer()
              Text("Tap a country to select")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(nil)
            }
          }
          .id("country-codes-review")
        }

        if !readyItems.isEmpty {
          Section {
            ForEach(readyItems) { item in
              ReadyCountryCodeRowView(
                item: item,
                onToggleCheck: {
                  viewModel.toggleCountryCodeSelection(for: item.id)
                },
                onTapOverrideCountry: {
                  openOverridePicker(for: item)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreCountryCodeItem(item)
                } label: {
                  Label("Keep As-Is", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Ready to Add (\(readyItems.count))")
                .monospacedDigit()

              Spacer()

              Button(selectAllReadyCountryCodesTitle) {
                let nextState: Bool
                if viewModel.allReadyCountryCodeItemsSelected {
                  nextState = false
                } else {
                  nextState = true
                }

                viewModel.setAllReadyCountryCodesChecked(nextState)
              }
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.teal)
              .textCase(nil)
            }
          }
          .id("country-codes-ready")
        }
      }
    }
  }

  @ViewBuilder
  private var duplicatesSections: some View {
    if viewModel.duplicateGroups.isEmpty {
      Section {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else {
          EmptyStateRowView(
            title: "No Duplicate Contacts",
            description: "No duplicate contact cards were found in your address book.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      } header: {
        Text(CleanupCategory.duplicates.sectionTitle)
      }
      .id("duplicates-empty")
    } else {
      let readyGroups = viewModel.filteredReadyDuplicateGroups
      let reviewGroups = viewModel.filteredNeedsReviewDuplicateGroups

      if readyGroups.isEmpty && reviewGroups.isEmpty {
        Section {
          noSearchResultsRow
        } header: {
          Text(CleanupCategory.duplicates.sectionTitle)
        }
        .id("duplicates-no-search")
      } else {
        if !readyGroups.isEmpty {
          Section {
            ForEach(readyGroups) { group in
              DuplicateGroupRowView(
                group: group,
                onToggleCheck: {
                  viewModel.toggleDuplicateGroupSelection(for: group.id)
                },
                onTapPreview: {
                  duplicatePreviewTarget = DuplicatePreviewTarget(id: group.id)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreDuplicateGroup(group)
                } label: {
                  Label("Keep Separate", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Ready to Merge (\(readyGroups.count))")
                .monospacedDigit()

              Spacer()

              Button(selectAllReadyDuplicatesTitle) {
                let nextState: Bool
                if viewModel.allReadyDuplicateGroupsSelected {
                  nextState = false
                } else {
                  nextState = true
                }

                viewModel.setAllReadyDuplicateGroupsChecked(nextState)
              }
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.purple)
              .textCase(nil)
            }
          }
          .id("duplicates-ready")
        }

        if !reviewGroups.isEmpty {
          Section {
            ForEach(reviewGroups) { group in
              DuplicateGroupRowView(
                group: group,
                onToggleCheck: {
                  viewModel.toggleDuplicateGroupSelection(for: group.id)
                },
                onTapPreview: {
                  duplicatePreviewTarget = DuplicatePreviewTarget(id: group.id)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreDuplicateGroup(group)
                } label: {
                  Label("Keep Separate", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Needs Review (\(reviewGroups.count))")
                .monospacedDigit()
              Spacer()
              Text("Verify same person")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(nil)
            }
          }
          .id("duplicates-review")
        }
      }
    }
  }

  private var invalidContactsSection: some View {
    let hasNoInvalidItems = viewModel.invalidContacts.isEmpty
    let visibleItems = viewModel.filteredInvalidNumberItems

    return Section {
      if hasNoInvalidItems {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else {
          EmptyStateRowView(
            title: "No Invalid Contacts",
            description: "Every phone number in your address book was parsed successfully.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      } else if visibleItems.isEmpty {
        noSearchResultsRow
      } else {
        ForEach(visibleItems) { item in
          SmartInvalidContactRowView(
            item: item,
            isBusy: isOperationInProgress || viewModel.isBusy,
            onApplyRepair: {
              executeInvalidSmartRepair(itemID: item.id)
            },
            onIgnore: {
              viewModel.ignoreInvalidItem(item)
            },
            onEditDetail: {
              if let hydrated = viewModel.prepareContactForDetailView(item.contact) {
                selectedDetailContact = HydratedDetailContact(
                  id: item.id,
                  contact: hydrated
                )
              }
            }
          )
          .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
              viewModel.ignoreInvalidItem(item)
            } label: {
              Label("Keep As-Is", systemImage: "eye.slash")
            }
            .tint(.gray)
          }
        }
      }
    } header: {
      Text(CleanupCategory.invalidContacts.sectionTitle)
    } footer: {
      Text(invalidContactsFooterText)
    }
    .id("invalid-contacts")
  }

  @ViewBuilder
  private var cardPolishSections: some View {
    if viewModel.cardPolishItems.isEmpty {
      Section {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else {
          EmptyStateRowView(
            title: "All Cards Polished",
            description:
              "No same-card duplicate fields, unnormalized labels, or capitalization issues were found.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      } header: {
        Text(CleanupCategory.cardPolish.sectionTitle)
      }
      .id("card-polish-empty")
    } else {
      let readyItems = viewModel.filteredReadyCardPolishItems
      let reviewItems = viewModel.filteredNeedsReviewCardPolishItems

      if readyItems.isEmpty && reviewItems.isEmpty {
        Section {
          noSearchResultsRow
        } header: {
          Text(CleanupCategory.cardPolish.sectionTitle)
        }
        .id("card-polish-no-search")
      } else {
        if !readyItems.isEmpty {
          Section {
            ForEach(readyItems) { item in
              CardPolishRowView(
                item: item,
                onToggle: {
                  viewModel.toggleCardPolishSelection(for: item.id)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreCardPolishItem(item)
                } label: {
                  Label("Keep As-Is", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Ready to Polish (\(readyItems.count))")
                .monospacedDigit()

              Spacer()

              Button(selectAllReadyCardPolishTitle) {
                let nextState: Bool
                if viewModel.allReadyCardPolishItemsSelected {
                  nextState = false
                } else {
                  nextState = true
                }

                viewModel.setAllReadyCardPolishChecked(nextState)
              }
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.indigo)
              .textCase(nil)
            }
          }
          .id("card-polish-ready")
        }

        if !reviewItems.isEmpty {
          Section {
            ForEach(reviewItems) { item in
              CardPolishRowView(
                item: item,
                onToggle: {
                  viewModel.toggleCardPolishSelection(for: item.id)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreCardPolishItem(item)
                } label: {
                  Label("Keep As-Is", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Needs Review (\(reviewItems.count))")
                .monospacedDigit()
              Spacer()
              Text("Verify multi-word name split")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(nil)
            }
          }
          .id("card-polish-review")
        }
      }
    }
  }

  @ViewBuilder
  private var incompleteCardsSections: some View {
    if viewModel.incompleteCardItems.isEmpty {
      Section {
        if isInitialScanInProgress {
          ScanningContactsRowView()
        } else {
          EmptyStateRowView(
            title: "No Incomplete Cards",
            description: "Every contact card has both a name and reachable contact details.",
            systemImage: "checkmark.circle.fill",
            iconColor: .green
          )
        }
      } header: {
        Text(CleanupCategory.incompleteCards.sectionTitle)
      }
      .id("incomplete-cards-empty")
    } else {
      let readyGhostItems = viewModel.filteredReadyIncompleteCardItems
      let reviewItems = viewModel.filteredNeedsReviewIncompleteCardItems

      if readyGhostItems.isEmpty && reviewItems.isEmpty {
        Section {
          noSearchResultsRow
        } header: {
          Text(CleanupCategory.incompleteCards.sectionTitle)
        }
        .id("incomplete-cards-no-search")
      } else {
        if !readyGhostItems.isEmpty {
          Section {
            ForEach(readyGhostItems) { item in
              IncompleteCardRowView(
                item: item,
                onToggle: {
                  viewModel.toggleIncompleteCardSelection(for: item.id)
                },
                onEditDetail: {
                  openDetailView(for: item.contact, id: item.id)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreIncompleteCardItem(item)
                } label: {
                  Label("Keep Card", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Empty Ghost Cards (\(readyGhostItems.count))")
                .monospacedDigit()

              Spacer()

              Button(selectAllReadyIncompleteTitle) {
                let nextState: Bool
                if viewModel.allReadyIncompleteCardsSelected {
                  nextState = false
                } else {
                  nextState = true
                }

                viewModel.setAllReadyIncompleteCardsChecked(nextState)
              }
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.pink)
              .textCase(nil)
            }
          }
          .id("incomplete-cards-ready")
        }

        if !reviewItems.isEmpty {
          Section {
            ForEach(reviewItems) { item in
              IncompleteCardRowView(
                item: item,
                onToggle: {
                  viewModel.toggleIncompleteCardSelection(for: item.id)
                },
                onEditDetail: {
                  openDetailView(for: item.contact, id: item.id)
                }
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                  viewModel.ignoreIncompleteCardItem(item)
                } label: {
                  Label("Keep Card", systemImage: "eye.slash")
                }
                .tint(.gray)
              }
            }
          } header: {
            HStack {
              Text("Needs Review (\(reviewItems.count))")
                .monospacedDigit()
              Spacer()
              Text("Edit to complete, or select to remove")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(nil)
            }
          }
          .id("incomplete-cards-review")
        }
      }
    }
  }

  private var noSearchResultsRow: some View {
    EmptyStateRowView(
      title: "No Matching Results",
      description:
        "No items in \(viewModel.selectedCategory.sectionTitle) match \"\(viewModel.searchText)\".",
      systemImage: "magnifyingglass",
      iconColor: .secondary
    )
  }

  private var invalidContactsFooterText: String {
    if viewModel.invalidContacts.isEmpty {
      return
        "Invalid contacts are those with phone numbers that Clean Dial cannot parse automatically."
    } else {
      return
        "Use one-tap fixes for multi-number fields, vanity numbers, misplaced emails, or carrier short codes, or tap Edit to open the contact card."
    }
  }

  private func openDetailView(for deviceContact: CNContact, id: String) {
    if let hydrated = viewModel.prepareCNContactForDetailView(deviceContact) {
      selectedDetailContact = HydratedDetailContact(
        id: id,
        contact: hydrated
      )
    }
  }

  // MARK: - Country Picker Sheets

  @ViewBuilder
  private func countryPickerSheetContent(for target: CountryPickerTarget) -> some View {
    switch target {
    case .defaultCountry:
      CountryPickerSheet(
        title: "Default Country",
        selectedRegionCode: viewModel.defaultCountryRegionCode,
        prioritizedRegionCodes: viewModel.activeCountryRegionCodes,
        onSelect: { regionCode in
          viewModel.setDefaultCountryRegionCode(regionCode)
        }
      )
    case .activeCountries:
      ActiveCountriesSheet(
        defaultRegionCode: viewModel.defaultCountryRegionCode,
        detectedRegions: viewModel.countryProfile.detectedRegionsSorted,
        pinnedRegionCodes: viewModel.pinnedCountryRegionCodes,
        onTogglePin: { regionCode in
          viewModel.togglePinnedCountryRegionCode(regionCode)
        }
      )
    case .itemOverride(let itemID, let allowedRegionCodes):
      CountryPickerSheet(
        title: "Select Country Code",
        selectedRegionCode: selectedOverrideRegionCode(for: itemID),
        prioritizedRegionCodes: viewModel.activeCountryRegionCodes,
        allowedRegionCodes: allowedRegionCodes,
        onSelect: { regionCode in
          viewModel.selectCountryCode(regionCode, for: itemID)
        }
      )
    }
  }

  private func selectedOverrideRegionCode(for itemID: String) -> String {
    if let matchingItem = viewModel.countryCodeItems.first(where: { $0.id == itemID }),
      matchingItem.isReadyToApply
    {
      return matchingItem.selectedCandidate.regionCode
    }

    return ""
  }

  private func openOverridePicker(for item: CountryCodeItem) {
    let allowed = CountryCodeResolver.compatibleOverrideRegionCodes(
      for: item.contact,
      defaultRegionCode: viewModel.defaultCountryRegionCode
    )
    countryPickerTarget = .itemOverride(
      itemID: item.id,
      allowedRegionCodes: allowed.union(item.candidates.map(\.regionCode))
    )
  }

  // MARK: - Floating Bottom Contextual Action Bar

  private var showsBottomActionBar: Bool {
    switch viewModel.selectedCategory {
    case .formatNumbers, .countryCodes, .duplicates, .cardPolish, .incompleteCards:
      return viewModel.hasVisibleItems(in: viewModel.selectedCategory)
    case .invalidContacts:
      return false
    }
  }

  private var selectAllFormatButtonTitle: String {
    if viewModel.allPendingContactsSelected {
      return "Deselect All"
    } else {
      return "Select All"
    }
  }

  private var selectAllReadyCountryCodesTitle: String {
    if viewModel.allReadyCountryCodeItemsSelected {
      return "Deselect All"
    } else {
      return "Select All"
    }
  }

  private var selectAllReadyDuplicatesTitle: String {
    if viewModel.allReadyDuplicateGroupsSelected {
      return "Deselect All"
    } else {
      return "Select All"
    }
  }

  private var selectAllReadyCardPolishTitle: String {
    if viewModel.allReadyCardPolishItemsSelected {
      return "Deselect All"
    } else {
      return "Select All"
    }
  }

  private var selectAllReadyIncompleteTitle: String {
    if viewModel.allReadyIncompleteCardsSelected {
      return "Deselect All"
    } else {
      return "Select All"
    }
  }

  private var mergeConfirmationTitle: String {
    let count = viewModel.pendingMergeConfirmationCount
    if count == 1 {
      return "Merge 1 Duplicate Group?"
    } else {
      return "Merge \(count) Duplicate Groups?"
    }
  }

  private var incompleteRemovalConfirmationTitle: String {
    let count = viewModel.pendingIncompleteRemovalConfirmationCount
    if count == 1 {
      return "Remove 1 Incomplete Contact?"
    } else {
      return "Remove \(count) Incomplete Contacts?"
    }
  }

  private var bottomActionTitle: String {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      let count = viewModel.selectedFormatCount
      if count == 0 {
        return "Select Contacts to Format"
      } else if count == 1 {
        return "Format 1 Number"
      } else {
        return "Format \(count) Numbers"
      }
    case .countryCodes:
      let count = viewModel.selectedCountryCodeCount
      if count == 0 {
        return "Select Numbers to Update"
      } else if count == 1 {
        return "Add Country Code to 1 Number"
      } else {
        return "Add Country Code to \(count) Numbers"
      }
    case .duplicates:
      let count = viewModel.selectedDuplicateGroupCount
      if count == 0 {
        return "Select Duplicates to Merge"
      } else if count == 1 {
        return "Merge 1 Duplicate Group"
      } else {
        return "Merge \(count) Duplicate Groups"
      }
    case .invalidContacts:
      return ""
    case .cardPolish:
      let count = viewModel.selectedCardPolishCount
      if count == 0 {
        return "Select Contacts to Polish"
      } else if count == 1 {
        return "Polish 1 Contact"
      } else {
        return "Polish \(count) Contacts"
      }
    case .incompleteCards:
      let count = viewModel.selectedIncompleteCardCount
      if count == 0 {
        return "Select Cards to Remove"
      } else if count == 1 {
        return "Remove 1 Contact"
      } else {
        return "Remove \(count) Contacts"
      }
    }
  }

  private var bottomActionSystemImage: String {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      return "person.crop.circle.badge.checkmark"
    case .countryCodes:
      return "globe"
    case .duplicates:
      return "person.2.fill"
    case .invalidContacts:
      return "checkmark.circle"
    case .cardPolish:
      return "sparkles"
    case .incompleteCards:
      return "trash"
    }
  }

  private var bottomActionSelectedCount: Int {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      return viewModel.selectedFormatCount
    case .countryCodes:
      return viewModel.selectedCountryCodeCount
    case .duplicates:
      return viewModel.selectedDuplicateGroupCount
    case .invalidContacts:
      return 0
    case .cardPolish:
      return viewModel.selectedCardPolishCount
    case .incompleteCards:
      return viewModel.selectedIncompleteCardCount
    }
  }

  private var bottomActionTint: Color {
    return viewModel.selectedCategory.tintColor
  }

  @ViewBuilder
  private var bottomActionBar: some View {
    let selectedCount = bottomActionSelectedCount
    let button = Button(action: { performPrimaryAction() }) {
      Label {
        Text(bottomActionTitle)
          .font(.headline)
          .monospacedDigit()
      } icon: {
        Image(systemName: bottomActionSystemImage)
          .font(.headline)
      }
      .frame(maxWidth: .infinity, minHeight: 28)
    }
    .tint(bottomActionTint)
    .disabled(selectedCount == 0 || isOperationInProgress || viewModel.isBusy)

    Group {
      if #available(iOS 26.0, *) {
        button
          .buttonStyle(.glassProminent)
          .controlSize(.large)
      } else {
        button
          .buttonStyle(.borderedProminent)
          .buttonBorderShape(.capsule)
          .controlSize(.large)
      }
    }
    .padding(.horizontal, 16)
    .padding(.top, 8)
    .padding(.bottom, 10)
    .background {
      if #available(iOS 26.0, *) {
        Color.clear
      } else {
        Rectangle()
          .fill(.ultraThinMaterial)
          .ignoresSafeArea(edges: .bottom)
      }
    }
  }

  // MARK: - Operation Overlay & Actions

  private var overlayProgressText: String {
    switch overlayActivity {
    case .undoing:
      return "Undoing..."
    case .preparingBackup:
      return "Preparing Backup..."
    case .repairingInvalid:
      return "Repairing Contact..."
    case .primaryCategoryAction:
      switch viewModel.selectedCategory {
      case .formatNumbers:
        return "Formatting..."
      case .countryCodes:
        return "Adding Country Codes..."
      case .duplicates:
        return "Merging Contacts..."
      case .invalidContacts:
        return "Updating..."
      case .cardPolish:
        return "Polishing Contacts..."
      case .incompleteCards:
        return "Removing Contacts..."
      }
    }
  }

  private var isInitialScanInProgress: Bool {
    if !viewModel.hasCompletedInitialLoad && viewModel.isLoading {
      return true
    } else {
      return false
    }
  }

  private var operationErrorBinding: Binding<Bool> {
    Binding(
      get: {
        if viewModel.operationErrorMessage != nil {
          return true
        } else {
          return false
        }
      },
      set: { isPresented in
        if !isPresented {
          viewModel.operationErrorMessage = nil
        }
      }
    )
  }

  private var operationOverlay: some View {
    ZStack {
      Color.black.opacity(0.18)
        .ignoresSafeArea()

      VStack {
        ProgressView()
          .controlSize(.large)
        Text(overlayProgressText)
          .padding(.top)
      }
      .padding(30)
      .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .shadow(radius: 10)
    }
  }

  private func performPrimaryAction() {
    guard !isOperationInProgress && !viewModel.isBusy else {
      return
    }

    overlayActivity = .primaryCategoryAction
    switch viewModel.selectedCategory {
    case .formatNumbers:
      isOperationInProgress = true
      Task {
        await viewModel.saveContacts()
        isOperationInProgress = false
      }
    case .countryCodes:
      isOperationInProgress = true
      Task {
        await viewModel.saveCountryCodes()
        isOperationInProgress = false
      }
    case .duplicates:
      let snapshot = viewModel.prepareBatchDuplicateMergeConfirmation()
      if !snapshot.isEmpty {
        showingMergeConfirmation = true
      }
    case .invalidContacts:
      break
    case .cardPolish:
      isOperationInProgress = true
      Task {
        await viewModel.saveCardPolish()
        isOperationInProgress = false
      }
    case .incompleteCards:
      let snapshot = viewModel.prepareBatchIncompleteRemovalConfirmation()
      if !snapshot.isEmpty {
        showingIncompleteRemovalConfirmation = true
      }
    }
  }

  private func executeBatchDuplicateMerge() {
    guard !isOperationInProgress && !viewModel.isBusy else {
      if !isOperationInProgress {
        viewModel.cancelBatchDuplicateMergeConfirmation()
      }

      return
    }

    overlayActivity = .primaryCategoryAction
    isOperationInProgress = true
    Task {
      await viewModel.confirmPendingBatchDuplicateMerge()
      isOperationInProgress = false
    }
  }

  private func executeConfirmedSingleGroupMerge() {
    guard !isOperationInProgress && !viewModel.isBusy else {
      if !isOperationInProgress {
        viewModel.cancelSingleDuplicateMergeConfirmation()
      }

      return
    }

    overlayActivity = .primaryCategoryAction
    isOperationInProgress = true
    Task {
      await viewModel.confirmPendingSingleDuplicateMerge()
      isOperationInProgress = false
    }
  }

  private func executeBatchIncompleteRemoval() {
    guard !isOperationInProgress && !viewModel.isBusy else {
      if !isOperationInProgress {
        viewModel.cancelBatchIncompleteRemovalConfirmation()
      }

      return
    }

    overlayActivity = .primaryCategoryAction
    isOperationInProgress = true
    Task {
      await viewModel.confirmPendingBatchIncompleteRemoval()
      isOperationInProgress = false
    }
  }

  private func executeInvalidSmartRepair(itemID: String) {
    guard !isOperationInProgress && !viewModel.isBusy else {
      return
    }

    overlayActivity = .repairingInvalid
    isOperationInProgress = true
    Task {
      await viewModel.applyInvalidRepair(for: itemID)
      isOperationInProgress = false
    }
  }

  private func executeUndoLastAction() {
    guard !isOperationInProgress && !viewModel.isBusy else {
      return
    }

    overlayActivity = .undoing
    isOperationInProgress = true
    Task {
      await viewModel.undoLastAction()
      isOperationInProgress = false
    }
  }

  private func startVCardBackupExport() {
    guard !isOperationInProgress && !viewModel.isBusy else {
      return
    }

    overlayActivity = .preparingBackup
    isOperationInProgress = true
    Task {
      let document = await viewModel.prepareVCardBackupDocument()
      isOperationInProgress = false
      if let document {
        backupDocumentToExport = document
        showingBackupExporter = true
      }
    }
  }
}

private struct ScanningContactsRowView: View {
  var body: some View {
    VStack(spacing: 12) {
      ProgressView()
        .controlSize(.large)
      Text("Scanning contacts…")
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 28)
  }
}

private struct EmptyStateRowView: View {
  let title: String
  let description: String
  let systemImage: String
  let iconColor: Color

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: systemImage)
        .font(.system(size: 46))
        .foregroundStyle(iconColor)
        .accessibilityHidden(true)

      VStack(spacing: 6) {
        Text(title)
          .font(.title3.bold())
          .foregroundStyle(.primary)
          .multilineTextAlignment(.center)

        Text(description)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 28)
    .padding(.horizontal, 8)
  }
}

#Preview {
  ContactListView()
}
