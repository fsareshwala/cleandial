import SwiftUI

struct ContactListView: View {
  @State private var viewModel = ContactListViewModel()
  @State private var activeSheet: Sheet?
  @State private var isFormattingInProgress: Bool = false
  @State private var selectedInvalidContact: Contact?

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
      .disabled(isFormattingInProgress)
      .overlay {
        if isFormattingInProgress {
          formattingOverlay
        }
      }
      .safeAreaInset(edge: .bottom) {
        if showsFormatActionBar {
          formatActionBar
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
          Button(selectAllButtonTitle) {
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
            "All valid contact phone numbers already match \(viewModel.selectedFormatType.displayName) format.",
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

  // MARK: - Floating Bottom Format Action Bar

  private var showsFormatActionBar: Bool {
    if viewModel.selectedCategory != .formatNumbers {
      return false
    }

    return viewModel.anyContactNeedsFormatting()
  }

  private var selectAllButtonTitle: String {
    if viewModel.allPendingContactsSelected {
      return "Deselect All"
    } else {
      return "Select All"
    }
  }

  private var formatActionTitle: String {
    let count = viewModel.selectedFormatCount
    if count == 0 {
      return "Select Contacts to Format"
    } else if count == 1 {
      return "Format 1 Number"
    } else {
      return "Format \(count) Numbers"
    }
  }

  @ViewBuilder
  private var formatActionBar: some View {
    let selectedCount = viewModel.selectedFormatCount
    let button = Button(action: { doFormat() }) {
      Label {
        Text(formatActionTitle)
          .font(.headline)
          .monospacedDigit()
      } icon: {
        Image(systemName: "person.crop.circle.badge.checkmark")
          .font(.headline)
      }
      .frame(maxWidth: .infinity, minHeight: 28)
    }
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

  private var formattingOverlay: some View {
    VStack {
      ProgressView()
        .controlSize(.large)
      Text("Formatting...")
        .padding(.top)
    }
    .padding(30)
    .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    .shadow(radius: 10)
  }

  private func doFormat() {
    FirebaseAnalyticsLogger.shared.log(.formatContacts(viewModel.selectedFormatType))
    isFormattingInProgress = true
    Task {
      await viewModel.saveContacts()
      isFormattingInProgress = false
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
