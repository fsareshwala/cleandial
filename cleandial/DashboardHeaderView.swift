import SwiftUI

// MARK: - Inset-Grouped Dashboard Card Metrics

enum DashboardCardStyle {
  /// Continuous corner radius matching `.insetGrouped` `List` / `Form` section cards
  /// (`26pt` on iOS 26+, `16pt` on iOS 17–25) so card backgrounds and borders never clip.
  static var cornerRadius: CGFloat {
    if #available(iOS 26.0, *) {
      return 26
    } else {
      return 16
    }
  }

  /// Continuous corner radius for the compact inline Undo banner (`26pt` on iOS 26+ to match
  /// `.insetGrouped` section clipping, `14pt` on iOS 17–25).
  static var undoBannerCornerRadius: CGFloat {
    if #available(iOS 26.0, *) {
      return 26
    } else {
      return 14
    }
  }

  /// Minimum height for the inline Undo banner (`52pt` on iOS 26+ so `26pt` continuous corners
  /// are never clamped smaller than the section's `26pt` mask; `0` on iOS 17–25).
  static var undoBannerMinHeight: CGFloat {
    if #available(iOS 26.0, *) {
      return 52
    } else {
      return 0
    }
  }

  /// Extra top padding applied when `AccountFilterBar` is the topmost view in the `.insetGrouped`
  /// dashboard section so the `26pt` section corner mask on iOS 26+ never clips the capsule pill.
  static var accountFilterTopClearance: CGFloat {
    if #available(iOS 26.0, *) {
      return 10
    } else {
      return 0
    }
  }
}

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
      in: RoundedRectangle(cornerRadius: DashboardCardStyle.cornerRadius, style: .continuous)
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
        in: tileShape
      )
      .overlay {
        tileBorder
      }
      .contentShape(tileShape)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(category.title), \(count)")
    .accessibilityValue(selectionAccessibilityValue)
  }

  private var tileShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: DashboardCardStyle.cornerRadius, style: .continuous)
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
      tileShape
        .strokeBorder(category.tintColor, lineWidth: 2)
    } else {
      tileShape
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
