import SwiftUI

// MARK: - Duplicate Group Row

struct DuplicateGroupRowView: View {
  let group: DuplicateGroup
  let onToggleCheck: () -> Void
  let onTapPreview: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      ContactAvatarView(
        initials: group.mergedPreview.initials,
        colorIndex: group.mergedPreview.avatarColorIndex
      )

      VStack(alignment: .leading, spacing: 4) {
        Button(action: onToggleCheck) {
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
              Text(group.mergedPreview.displayName)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

              Text("\(group.cardCount) cards")
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.purple)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.purple.opacity(0.14), in: Capsule())
                .lineLimit(1)
            }

            Text(group.mergedPreview.conciseSummary)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityValue(selectionAccessibilityValue)
        .accessibilityAddTraits(selectionAccessibilityTraits)

        HStack(spacing: 6) {
          Button(action: onTapPreview) {
            HStack(spacing: 3) {
              Image(systemName: "eye")
                .font(.system(size: 10, weight: .semibold))
              Text("Preview")
                .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.purple)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.purple.opacity(0.14), in: Capsule())
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Preview merged card for \(group.mergedPreview.displayName)")

          Text(group.reason)
            .font(.caption)
            .foregroundStyle(reasonColor)
            .lineLimit(1)
        }
      }

      Spacer(minLength: 4)

      Button(action: onToggleCheck) {
        SelectionIndicatorView(isSelected: group.isChecked)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Toggle \(group.mergedPreview.displayName)")
      .accessibilityValue(selectionAccessibilityValue)
      .accessibilityAddTraits(selectionAccessibilityTraits)
    }
    .padding(.vertical, 3)
  }

  private var selectionAccessibilityValue: String {
    if group.isChecked {
      return "Selected"
    } else {
      return "Not selected"
    }
  }

  private var selectionAccessibilityTraits: AccessibilityTraits {
    if group.isChecked {
      return .isSelected
    } else {
      return []
    }
  }

  private var reasonColor: Color {
    if group.needsReview {
      return .orange
    } else {
      return .secondary
    }
  }
}

// MARK: - Side-by-Side Duplicate Merge Preview Sheet

struct DuplicateGroupDetailSheet: View {
  let group: DuplicateGroup
  let onMergeGroup: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var showingConfirmation = false

  var body: some View {
    NavigationStack {
      List {
        mergedResultSection
        sourceCardsSection
      }
      .listStyle(.insetGrouped)
      .navigationTitle("Merge Preview")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") {
            dismiss()
          }
        }
      }
      .safeAreaInset(edge: .bottom) {
        mergeSingleGroupBar
      }
      .confirmationDialog(
        "Merge \(group.cardCount) Cards for \(group.mergedPreview.displayName)?",
        isPresented: $showingConfirmation,
        titleVisibility: .visible
      ) {
        Button("Merge Contacts", role: .destructive) {
          onMergeGroup()
          dismiss()
        }

        Button("Cancel", role: .cancel) {
        }
      } message: {
        Text(
          "All unique phone numbers, emails, addresses, photos, and accessible details will be combined onto the primary contact, and \(group.cardCount - 1) redundant card(s) will be removed. Notes on the primary card are preserved."
        )
      }
    }
  }

  private var mergedResultSection: some View {
    Section {
      HStack(spacing: 12) {
        ContactAvatarView(
          initials: group.mergedPreview.initials,
          colorIndex: group.mergedPreview.avatarColorIndex
        )

        VStack(alignment: .leading, spacing: 2) {
          Text(group.mergedPreview.displayName)
            .font(.headline)

          if let org = group.mergedPreview.organizationSummary {
            Text(org)
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }

          HStack(spacing: 6) {
            if group.mergedPreview.hasPhoto {
              metadataPill(text: "Photo kept", systemImage: "photo")
            }

            if let bday = group.mergedPreview.birthdaySummary {
              metadataPill(text: bday, systemImage: "gift")
            }

            if group.mergedPreview.extraFieldsCount > 0 {
              metadataPill(
                text: "+\(group.mergedPreview.extraFieldsCount) more",
                systemImage: "plus.circle"
              )
            }
          }
        }
      }
      .padding(.vertical, 2)

      ForEach(group.mergedPreview.phones) { phone in
        mergedFieldRow(
          icon: "phone.fill",
          item: phone,
          monospaced: true
        )
      }

      ForEach(group.mergedPreview.emails) { email in
        mergedFieldRow(
          icon: "envelope.fill",
          item: email,
          monospaced: false
        )
      }

      ForEach(group.mergedPreview.addresses) { address in
        mergedFieldRow(
          icon: "mappin.and.ellipse",
          item: address,
          monospaced: false
        )
      }
    } header: {
      Text("Resulting Merged Contact")
    } footer: {
      Text(
        "Items badged 'Combined' are brought over from duplicate cards. Notes on the primary card are kept; iOS does not allow apps without a restricted notes entitlement to transfer notes from removed cards."
      )
    }
  }

  private var sourceCardsSection: some View {
    Section("Source Cards (\(group.cardCount))") {
      ForEach(group.sourceSummaries) { card in
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(card.displayName)
              .font(.subheadline.weight(.semibold))

            Spacer()

            Text(sourceRoleBadgeText(for: card))
              .font(.caption2.weight(.semibold))
              .foregroundStyle(sourceRoleBadgeColor(for: card))
              .padding(.horizontal, 8)
              .padding(.vertical, 2)
              .background(sourceRoleBadgeColor(for: card).opacity(0.14), in: Capsule())
          }

          if let org = card.organizationSummary {
            Text(org)
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          ForEach(card.phoneSummaries, id: \.self) { phone in
            Label(phone, systemImage: "phone")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }

          ForEach(card.emailSummaries, id: \.self) { email in
            Label(email, systemImage: "envelope")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          ForEach(card.addressSummaries, id: \.self) { addr in
            Label(addr, systemImage: "mappin")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          if !card.metadataBadges.isEmpty {
            HStack(spacing: 6) {
              ForEach(card.metadataBadges, id: \.self) { badge in
                Text(badge)
                  .font(.caption2.weight(.medium))
                  .foregroundStyle(.secondary)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
              }
            }
          }
        }
        .padding(.vertical, 4)
      }
    }
  }

  @ViewBuilder
  private var mergeSingleGroupBar: some View {
    let button = Button {
      showingConfirmation = true
    } label: {
      Label {
        Text("Merge These \(group.cardCount) Cards")
          .font(.headline)
          .monospacedDigit()
      } icon: {
        Image(systemName: "person.2.fill")
          .font(.headline)
      }
      .frame(maxWidth: .infinity, minHeight: 28)
    }
    .tint(.purple)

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

  private func metadataPill(text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
      .font(.caption2.weight(.medium))
      .foregroundStyle(.purple)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color.purple.opacity(0.12), in: Capsule())
  }

  @ViewBuilder
  private func mergedFieldRow(
    icon: String,
    item: MergedPreviewValue,
    monospaced: Bool
  ) -> some View {
    HStack(spacing: 10) {
      Image(systemName: icon)
        .font(.caption)
        .foregroundStyle(.purple)
        .frame(width: 20)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 1) {
        if monospaced {
          Text(item.value)
            .font(.subheadline)
            .monospacedDigit()
        } else {
          Text(item.value)
            .font(.subheadline)
        }

        if !item.label.isEmpty {
          Text(item.label)
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      Spacer()

      if item.isNewlyCombined {
        Text("Combined")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.purple)
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Color.purple.opacity(0.14), in: Capsule())
      }
    }
  }

  private func sourceRoleBadgeText(for card: DuplicateSourceCardSummary) -> String {
    if card.isPrimarySurvivor {
      return "Primary Card"
    } else {
      return "Will Merge"
    }
  }

  private func sourceRoleBadgeColor(for card: DuplicateSourceCardSummary) -> Color {
    if card.isPrimarySurvivor {
      return .green
    } else {
      return .purple
    }
  }
}
