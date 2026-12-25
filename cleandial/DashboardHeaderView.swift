import SwiftUI

// MARK: - Account Container Filter Pill

struct AccountFilterBar: View {
  let containers: [ContactAccountContainer]
  let selectedContainerID: String?
  let onSelectContainer: (String?) -> Void

  var body: some View {
    HStack(spacing: 8) {
      Menu {
        Button {
          onSelectContainer(nil)
        } label: {
          if selectedContainerID == nil {
            Label("All Accounts", systemImage: "checkmark")
          } else {
            Text("All Accounts")
          }
        }

        ForEach(containers) { container in
          Button {
            onSelectContainer(container.id)
          } label: {
            if selectedContainerID == container.id {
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
        HStack(spacing: 6) {
          Image(systemName: activeIconName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.accentColor)

          Text(activeTitle)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(Color.primary)
            .lineLimit(1)

          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Color.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
          Color(uiColor: .secondarySystemGroupedBackground),
          in: Capsule()
        )
      }

      if selectedContainerID != nil {
        Button {
          onSelectContainer(nil)
        } label: {
          Label("Clear Filter", systemImage: "xmark.circle.fill")
            .labelStyle(.iconOnly)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show all accounts")
      }

      Spacer(minLength: 0)
    }
  }

  private var selectedContainer: ContactAccountContainer? {
    guard let selectedContainerID else {
      return nil
    }

    return containers.first { $0.id == selectedContainerID }
  }

  private var activeTitle: String {
    if let selectedContainer {
      return "\(selectedContainer.displayName) (\(selectedContainer.contactCount))"
    }

    return "All Accounts (\(containers.count))"
  }

  private var activeIconName: String {
    if let selectedContainer {
      return selectedContainer.systemImage
    }

    return "person.crop.rectangle.stack"
  }
}

// MARK: - Address Book Health Banner

struct HealthSummaryCard: View {
  let health: AddressBookHealth
  let isLoading: Bool
  let hasCompletedInitialLoad: Bool

  var body: some View {
    HStack(spacing: 14) {
      ringView

      VStack(alignment: .leading, spacing: 3) {
        Text(headlineText)
          .font(.headline)
          .foregroundStyle(.primary)

        Text(subtitleText)
          .font(.footnote)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      Spacer(minLength: 0)
    }
    .padding(14)
    .background(
      Color(uiColor: .secondarySystemGroupedBackground),
      in: RoundedRectangle(cornerRadius: 16, style: .continuous)
    )
  }

  private var isInitialScan: Bool {
    if isLoading && !hasCompletedInitialLoad {
      return true
    } else {
      return false
    }
  }

  private var headlineText: String {
    if isInitialScan {
      return "Scanning Contacts..."
    } else {
      return "Address Book Health"
    }
  }

  private var subtitleText: String {
    if isInitialScan {
      return "Checking contacts on-device"
    } else {
      return health.summaryText
    }
  }

  private var ringColor: Color {
    if health.isAllClean || health.percentage >= 80 {
      return .green
    } else {
      return .orange
    }
  }

  @ViewBuilder
  private var ringView: some View {
    ZStack {
      Circle()
        .stroke(Color(uiColor: .tertiarySystemFill), lineWidth: 5)

      if isInitialScan {
        ProgressView()
          .controlSize(.small)
      } else {
        Circle()
          .trim(from: 0, to: health.progress)
          .stroke(
            ringColor,
            style: StrokeStyle(lineWidth: 5, lineCap: .round)
          )
          .rotationEffect(.degrees(-90))
          .animation(.easeOut(duration: 0.35), value: health.progress)

        Text("\(health.percentage)%")
          .font(.caption.bold())
          .monospacedDigit()
          .foregroundStyle(.primary)
      }
    }
    .frame(width: 48, height: 48)
    .accessibilityHidden(true)
  }
}

// MARK: - App Store Rating Prompt Card

struct RatingPromptCardView: View {
  let onRate: () -> Void
  let onDismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: "star.fill")
          .font(.subheadline.weight(.bold))
          .foregroundStyle(.orange)
          .frame(width: 36, height: 36)
          .background(
            Color.orange.opacity(0.15),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
          )
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 3) {
          Text("Contacts looking clean!")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)

          Text(
            "If Clean Dial saved you time, a quick App Store rating helps others discover it."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }

        Spacer(minLength: 0)

        Button(action: onDismiss) {
          Image(systemName: "xmark")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss rating banner")
      }

      HStack(spacing: 8) {
        Spacer(minLength: 0)

        Button(action: onDismiss) {
          Text("Not Now")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)

        Button(action: onRate) {
          HStack(spacing: 4) {
            Text("Rate on App Store")
            Image(systemName: "arrow.up.forward")
              .font(.system(size: 10, weight: .bold))
          }
          .font(.caption.weight(.semibold))
          .foregroundStyle(.white)
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(Color.accentColor, in: Capsule())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(14)
    .background(
      Color(uiColor: .secondarySystemGroupedBackground),
      in: RoundedRectangle(cornerRadius: 16, style: .continuous)
    )
    .overlay {
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
    }
  }
}

// MARK: - Inline-Switching Smart Tile Grid

struct SmartTileGrid: View {
  let categories: [CleanupCategory]
  let selectedCategory: CleanupCategory
  let countForCategory: (CleanupCategory) -> Int
  let onSelect: (CleanupCategory) -> Void

  init(
    categories: [CleanupCategory] = CleanupCategory.allCases,
    selectedCategory: CleanupCategory,
    countForCategory: @escaping (CleanupCategory) -> Int,
    onSelect: @escaping (CleanupCategory) -> Void
  ) {
    self.categories = categories
    self.selectedCategory = selectedCategory
    self.countForCategory = countForCategory
    self.onSelect = onSelect
  }

  private var gridColumns: [GridItem] {
    if categories.count == 1 {
      return [GridItem(.flexible(), spacing: 12)]
    } else {
      return [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
      ]
    }
  }

  var body: some View {
    LazyVGrid(columns: gridColumns, spacing: 12) {
      ForEach(categories) { category in
        SmartTileButton(
          category: category,
          count: countForCategory(category),
          isSelected: selectedCategory == category,
          action: { onSelect(category) }
        )
      }
    }
  }
}

private struct SmartTileButton: View {
  let category: CleanupCategory
  let count: Int
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Image(systemName: category.systemImage)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(category.tintColor, in: Circle())
            .accessibilityHidden(true)

          Spacer(minLength: 4)

          Text("\(count)")
            .font(.title2.bold())
            .monospacedDigit()
            .foregroundStyle(.primary)
        }

        Text(category.title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
      }
      .padding(13)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        Color(uiColor: .secondarySystemGroupedBackground),
        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
      )
      .overlay {
        tileBorder
      }
      .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(category.title), \(count)")
    .accessibilityValue(selectionAccessibilityValue)
  }

  private var selectionAccessibilityValue: String {
    if isSelected {
      return "Selected"
    } else {
      return ""
    }
  }

  @ViewBuilder
  private var tileBorder: some View {
    if isSelected {
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(category.tintColor, lineWidth: 2)
    } else {
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5)
    }
  }
}

#Preview {
  VStack(spacing: 12) {
    HealthSummaryCard(
      health: AddressBookHealth(totalContacts: 472, pendingFormatCount: 38, invalidCount: 5),
      isLoading: false,
      hasCompletedInitialLoad: true
    )

    SmartTileGrid(
      selectedCategory: .formatNumbers,
      countForCategory: { category in
        switch category {
        case .formatNumbers:
          return 38
        case .countryCodes:
          return 6
        case .duplicates:
          return 3
        case .invalidContacts:
          return 5
        case .cardPolish:
          return 9
        case .incompleteCards:
          return 2
        }
      },
      onSelect: { _ in }
    )
  }
  .padding()
  .background(Color(uiColor: .systemGroupedBackground))
}
