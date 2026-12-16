import SwiftUI

private enum CountryPickerTarget: Identifiable {
  case defaultCountry
  case activeCountries
  case itemOverride(UUID)

  var id: String {
    switch self {
    case .defaultCountry:
      "defaultCountry"
    case .activeCountries:
      "activeCountries"
    case .itemOverride(let uuid):
      "override-\(uuid.uuidString)"
    }
  }
}

struct ContactListView: View {
  @State private var viewModel = ContactListViewModel()
  @State private var activeSheet: Sheet?
  @State private var isFormattingInProgress: Bool = false
  @State private var selectedInvalidContact: Contact?
  @State private var countryPickerTarget: CountryPickerTarget?

  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack {
      List {
        dashboardSection
        activeCategorySections
      }
      .listStyle(.insetGrouped)
      .listSectionSpacing(.compact)
      .navigationTitle("Clean Dial")
      .navigationBarTitleDisplayMode(.large)
      .refreshable {
        FirebaseAnalyticsLogger.shared.log(.refreshContacts)
        await viewModel.getContacts()
      }
      .onChange(of: scenePhase) {
        if scenePhase == .active {
          Task {
            await viewModel.getContacts()
          }
        }
      }
      .sensoryFeedback(.selection, trigger: viewModel.selectedFormatType)
      .sensoryFeedback(.selection, trigger: viewModel.selectedCategory)
      .sheet(item: $selectedInvalidContact) { contact in
        ContactDetailView(contact: contact.deviceContact)
      }
      .sheet(item: $activeSheet) { sheet in
        sheet.view
      }
      .sheet(item: $countryPickerTarget) { target in
        countryPickerSheetContent(for: target)
      }
      .disabled(isFormattingInProgress)
      .overlay {
        if isFormattingInProgress {
          formattingOverlay
        }
      }
      .safeAreaInset(edge: .bottom) {
        if showsBottomActionBar {
          bottomActionBar
        }
      }
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button(action: {
            activeSheet = .about
            FirebaseAnalyticsLogger.shared.log(.viewAbout)
          }) {
            Image(systemName: "info.circle")
          }
          .accessibilityLabel("About Clean Dial")
        }
      }
    }
  }

  // MARK: - Dashboard Header Section

  private var dashboardSection: some View {
    Section {
      VStack(spacing: 12) {
        HealthSummaryCard(
          health: viewModel.addressBookHealth,
          isLoading: viewModel.isLoading,
          hasCompletedInitialLoad: viewModel.hasCompletedInitialLoad
        )

        SmartTileGrid(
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
      .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
    }
  }

  // MARK: - Inline Active Category Sections

  @ViewBuilder
  private var activeCategorySections: some View {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      formatNumbersSections
    case .countryCodes:
      countryCodesSections
    case .invalidContacts:
      invalidContactsSection
    }
  }

  @ViewBuilder
  private var formatNumbersSections: some View {
    let pendingContacts = viewModel.contactsNeedingFormatting

    Section {
      FormatTypePicker(selectedFormatType: $viewModel.selectedFormatType)
        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    } header: {
      HStack {
        Text(CleanupCategory.formatNumbers.sectionTitle)

        Spacer()

        if !pendingContacts.isEmpty {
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
    .id("format-numbers-picker")

    Section {
      if pendingContacts.isEmpty {
        EmptyStateRowView(
          title: "All Numbers Formatted",
          description:
            "All numbers with a country code already match \(viewModel.selectedFormatType.displayName) format.",
          systemImage: "checkmark.circle.fill",
          iconColor: .green
        )
      } else {
        ForEach(pendingContacts) { contact in
          if let formatted = contact.formattedPhoneNumberIfNeeded(
            for: viewModel.selectedFormatType
          ) {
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
          }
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
        EmptyStateRowView(
          title: "All Country Codes Present",
          description:
            "Every valid phone number in your address book already includes a country code.",
          systemImage: "checkmark.circle.fill",
          iconColor: .green
        )
      }
      .id("country-codes-empty")
    } else {
      let reviewItems = viewModel.needsReviewCountryCodeItems
      if !reviewItems.isEmpty {
        Section {
          ForEach(reviewItems) { item in
            NeedsReviewCountryCodeRowView(
              item: item,
              preferredFormat: viewModel.selectedFormatType,
              onSelectCountry: { regionCode in
                viewModel.selectCountryCode(regionCode, for: item.id)
              },
              onTapMoreCountries: {
                countryPickerTarget = .itemOverride(item.id)
              },
              onToggleCheck: {
                viewModel.toggleCountryCodeSelection(for: item.id)
              }
            )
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

      let readyItems = viewModel.readyCountryCodeItems
      if !readyItems.isEmpty {
        Section {
          ForEach(readyItems) { item in
            ReadyCountryCodeRowView(
              item: item,
              preferredFormat: viewModel.selectedFormatType,
              onToggleCheck: {
                viewModel.toggleCountryCodeSelection(for: item.id)
              },
              onTapOverrideCountry: {
                countryPickerTarget = .itemOverride(item.id)
              }
            )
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

  @ViewBuilder
  private var invalidContactsSection: some View {
    Section {
      if viewModel.invalidContacts.isEmpty {
        EmptyStateRowView(
          title: "No Invalid Contacts",
          description: "Every phone number in your address book was parsed successfully.",
          systemImage: "checkmark.circle.fill",
          iconColor: .green
        )
      } else {
        invalidContactsBannerRow
      }
    } header: {
      HStack(spacing: 6) {
        Text(CleanupCategory.invalidContacts.sectionTitle)

        Button(action: {
          activeSheet = .invalidContactsInfo
          FirebaseAnalyticsLogger.shared.log(.viewInvalidContactsInfo)
        }) {
          Image(systemName: "info.circle")
            .foregroundStyle(Color.accentColor)
        }
        .accessibilityLabel("About invalid contacts")
      }
    }
    .id("invalid-contacts-header")

    if !viewModel.invalidContacts.isEmpty {
      Section {
        ForEach(viewModel.invalidContacts) { contact in
          Button(action: {
            selectedInvalidContact = contact
            FirebaseAnalyticsLogger.shared.log(.viewInvalidContactDetail)
          }) {
            InvalidContactRowView(contact: contact)
          }
          .buttonStyle(.plain)
        }
      }
      .id("invalid-contacts-list")
    }
  }

  private var invalidContactsBannerRow: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.subheadline)
        .foregroundStyle(.orange)
        .padding(.top, 1)
        .accessibilityHidden(true)

      Text(
        "Unparseable numbers are never modified automatically. Tap a contact to edit it directly."
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.vertical, 4)
    .listRowBackground(Color.orange.opacity(0.1))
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
    case .itemOverride(let itemID):
      let currentCode =
        viewModel.countryCodeItems.first(where: { $0.id == itemID })?
        .selectedCandidate.regionCode ?? viewModel.defaultCountryRegionCode
      CountryPickerSheet(
        title: "Select Country Code",
        selectedRegionCode: currentCode,
        prioritizedRegionCodes: viewModel.activeCountryRegionCodes,
        onSelect: { regionCode in
          viewModel.selectCountryCode(regionCode, for: itemID)
        }
      )
    }
  }

  // MARK: - Floating Bottom Contextual Action Bar

  private var showsBottomActionBar: Bool {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      return viewModel.anyContactNeedsFormatting()
    case .countryCodes:
      return viewModel.anyContactMissingCountryCode()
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
    case .invalidContacts:
      return ""
    }
  }

  private var bottomActionSystemImage: String {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      return "person.crop.circle.badge.checkmark"
    case .countryCodes:
      return "globe"
    case .invalidContacts:
      return "checkmark.circle"
    }
  }

  private var bottomActionSelectedCount: Int {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      return viewModel.selectedFormatCount
    case .countryCodes:
      return viewModel.selectedCountryCodeCount
    case .invalidContacts:
      return 0
    }
  }

  private var bottomActionTint: Color {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      return .accentColor
    case .countryCodes:
      return .teal
    case .invalidContacts:
      return .accentColor
    }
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
    .disabled(selectedCount == 0)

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

  // MARK: - Formatting Overlay & Actions

  private var overlayProgressText: String {
    if viewModel.selectedCategory == .countryCodes {
      return "Adding Country Codes..."
    } else {
      return "Formatting..."
    }
  }

  private var formattingOverlay: some View {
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

  private func performPrimaryAction() {
    switch viewModel.selectedCategory {
    case .formatNumbers:
      FirebaseAnalyticsLogger.shared.log(.formatContacts(viewModel.selectedFormatType))
      isFormattingInProgress = true
      Task {
        await viewModel.saveContacts()
        isFormattingInProgress = false
      }
    case .countryCodes:
      isFormattingInProgress = true
      Task {
        await viewModel.saveCountryCodes()
        isFormattingInProgress = false
      }
    case .invalidContacts:
      break
    }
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
