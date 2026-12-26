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
              Image(systemName: previewButtonIcon)
                .font(.system(size: 10, weight: .semibold))
              Text(previewButtonLabel)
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

  private var previewButtonIcon: String {
    if group.customization.isDefault {
      return "slider.horizontal.3"
    } else {
      return "checkmark.seal.fill"
    }
  }

  private var previewButtonLabel: String {
    if group.customization.isDefault {
      return "Preview"
    } else {
      return "Customized"
    }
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

// MARK: - Interactive Duplicate Merge Preview & Customization Sheet

struct DuplicateGroupDetailSheet: View {
  let group: DuplicateGroup
  let isLoading: Bool
  let hasPendingMergeConfirmation: Bool
  let onUpdateCustomization: (DuplicateMergeCustomization) -> Void
  let onPrepareMergeConfirmation: () -> Bool
  let onCancelMergeConfirmation: () -> Void
  let onConfirmMerge: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var showingConfirmation = false

  var body: some View {
    NavigationStack {
      List {
        mergedResultSection
        if showsCustomizationPickersSection {
          winnerCustomizationSection
        }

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

        if !group.customization.isDefault {
          ToolbarItem(placement: .primaryAction) {
            Button("Reset") {
              onUpdateCustomization(DuplicateMergeCustomization())
            }
          }
        }
      }
      .safeAreaInset(edge: .bottom) {
        mergeSingleGroupBar
      }
      .onChange(of: hasPendingMergeConfirmation) { _, hasPending in
        if !hasPending && showingConfirmation {
          showingConfirmation = false
        }
      }
      .onChange(of: group.confirmationSignature) { _, _ in
        if showingConfirmation {
          showingConfirmation = false
        }
      }
      .confirmationDialog(
        "Merge \(group.cardCount) Cards for \(group.mergedPreview.displayName)?",
        isPresented: $showingConfirmation,
        titleVisibility: .visible
      ) {
        Button("Merge Contacts", role: .destructive) {
          guard hasPendingMergeConfirmation else {
            return
          }

          onConfirmMerge()
          dismiss()
        }

        Button("Cancel", role: .cancel) {
          onCancelMergeConfirmation()
        }
      } message: {
        Text(
          "Selected phone numbers, emails, addresses, photos, and details will be combined onto the primary contact, and \(group.cardCount - 1) redundant card(s) will be removed. Notes on the primary card are preserved."
        )
      }
    }
  }

  private var distinctNamedSourceCards: [DuplicateSourceCardSummary] {
    return Self.makeDistinctNamedSourceCards(from: group.sourceSummaries)
  }

  static func makeDistinctNamedSourceCards(
    from summaries: [DuplicateSourceCardSummary]
  ) -> [DuplicateSourceCardSummary] {
    var seenNames: Set<String> = []
    var unique: [DuplicateSourceCardSummary] = []
    for summary in summaries {
      guard let candidateName = summary.selectableName else {
        continue
      }

      let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(candidateName)
      if !trimmed.isEmpty && !seenNames.contains(trimmed) {
        seenNames.insert(trimmed)
        unique.append(summary)
      }
    }

    return unique
  }

  static func resolvedPreferredNameCardID(
    from summaries: [DuplicateSourceCardSummary],
    preferredNameSourceID: String?
  ) -> String? {
    let distinctCards = makeDistinctNamedSourceCards(from: summaries)
    guard distinctCards.count >= 2, let preferredID = preferredNameSourceID else {
      return nil
    }

    if distinctCards.contains(where: { return $0.id == preferredID }) {
      return preferredID
    }

    guard
      let chosenSummary = summaries.first(where: { return $0.id == preferredID }),
      let rawName = chosenSummary.selectableName
    else {
      return nil
    }

    let trimmed = CountryCodeResolver.trimInvisibleAndWhitespace(rawName)
    guard !trimmed.isEmpty else {
      return nil
    }

    return distinctCards.first { card in
      return CountryCodeResolver.trimInvisibleAndWhitespace(card.selectableName ?? "") == trimmed
    }?.id
  }

  static func resolvedPreferredPhotoCardID(
    from summaries: [DuplicateSourceCardSummary],
    preferredPhotoSourceID: String?
  ) -> String? {
    let photoCards = makePhotoBearingSourceCards(from: summaries)
    guard
      photoCards.count >= 2,
      let preferredID = preferredPhotoSourceID,
      photoCards.contains(where: { return $0.id == preferredID })
    else {
      return nil
    }

    return preferredID
  }

  struct IndexedPhotoSourceCard: Identifiable, Equatable {
    let cardNumber: Int
    let summary: DuplicateSourceCardSummary

    var id: String {
      return summary.id
    }

    var menuTitle: String {
      return "Card \(cardNumber): \(summary.displayName)"
    }
  }

  static func makePhotoBearingSourceCards(
    from summaries: [DuplicateSourceCardSummary]
  ) -> [IndexedPhotoSourceCard] {
    var result: [IndexedPhotoSourceCard] = []
    for (index, summary) in summaries.enumerated() where summary.hasPhoto {
      result.append(IndexedPhotoSourceCard(cardNumber: index + 1, summary: summary))
    }

    return result
  }

  static func resolveActivePhotoCard(
    from summaries: [DuplicateSourceCardSummary],
    preferredPhotoSourceID: String?
  ) -> IndexedPhotoSourceCard? {
    let photoCards = makePhotoBearingSourceCards(from: summaries)
    if let preferredID = preferredPhotoSourceID,
      let match = photoCards.first(where: { $0.id == preferredID })
    {
      return match
    }

    if let primaryPhoto = photoCards.first(where: { $0.summary.isPrimarySurvivor }) {
      return primaryPhoto
    }

    return photoCards.first
  }

  static func activePhotoLabel(
    from summaries: [DuplicateSourceCardSummary],
    preferredPhotoSourceID: String?
  ) -> String {
    if let active = resolveActivePhotoCard(
      from: summaries,
      preferredPhotoSourceID: preferredPhotoSourceID
    ) {
      return active.menuTitle
    }

    return "Automatic"
  }

  private var photoBearingSourceCards: [IndexedPhotoSourceCard] {
    return Self.makePhotoBearingSourceCards(from: group.sourceSummaries)
  }

  private var showsCustomizationPickersSection: Bool {
    if distinctNamedSourceCards.count >= 2 || photoBearingSourceCards.count >= 2 {
      return true
    } else {
      return false
    }
  }

  private var includedContactPointCount: Int {
    let phoneCount = group.mergedPreview.phones.filter(\.isIncluded).count
    let emailCount = group.mergedPreview.emails.filter(\.isIncluded).count
    return phoneCount + emailCount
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
          monospaced: true,
          canToggleOff: !phone.isIncluded || includedContactPointCount > 1,
          onToggle: {
            togglePhoneInclusion(phone)
          }
        )
      }

      ForEach(group.mergedPreview.emails) { email in
        mergedFieldRow(
          icon: "envelope.fill",
          item: email,
          monospaced: false,
          canToggleOff: !email.isIncluded || includedContactPointCount > 1,
          onToggle: {
            toggleEmailInclusion(email)
          }
        )
      }

      ForEach(group.mergedPreview.addresses) { address in
        mergedFieldRow(
          icon: "mappin.and.ellipse",
          item: address,
          monospaced: false,
          canToggleOff: true,
          onToggle: {
            toggleAddressInclusion(address)
          }
        )
      }
    } header: {
      Text("Resulting Merged Contact")
    } footer: {
      Text(
        "Tap any phone, email, or address above to include or exclude it from the merged contact. Notes on the primary card are kept; iOS does not allow apps without a restricted notes entitlement to transfer notes from removed cards."
      )
    }
  }

  private var winnerCustomizationSection: some View {
    let activeNameID = Self.resolvedPreferredNameCardID(
      from: group.sourceSummaries,
      preferredNameSourceID: group.customization.preferredNameSourceID
    )
    let activePhotoID = Self.resolvedPreferredPhotoCardID(
      from: group.sourceSummaries,
      preferredPhotoSourceID: group.customization.preferredPhotoSourceID
    )

    return Section("Customize Winning Details") {
      if distinctNamedSourceCards.count >= 2 {
        Menu {
          Button {
            var next = group.synchronizedCustomization()
            next.preferredNameSourceID = nil
            onUpdateCustomization(next)
          } label: {
            if activeNameID == nil {
              Label("Automatic (\(defaultNameLabel))", systemImage: "checkmark")
            } else {
              Text("Automatic (\(defaultNameLabel))")
            }
          }

          ForEach(distinctNamedSourceCards) { card in
            if let selectableName = card.selectableName {
              Button {
                var next = group.synchronizedCustomization()
                next.preferredNameSourceID = card.id
                onUpdateCustomization(next)
              } label: {
                if activeNameID == card.id {
                  Label(selectableName, systemImage: "checkmark")
                } else {
                  Text(selectableName)
                }
              }
            }
          }
        } label: {
          HStack {
            Label("Winning Name", systemImage: "textformat")
              .foregroundStyle(Color.primary)
            Spacer()
            Text(group.mergedPreview.displayName)
              .font(.subheadline)
              .foregroundStyle(Color.secondary)
              .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
              .font(.caption.weight(.semibold))
              .foregroundStyle(Color(uiColor: .tertiaryLabel))
          }
        }
      }

      if photoBearingSourceCards.count >= 2 {
        Menu {
          Button {
            var next = group.synchronizedCustomization()
            next.preferredPhotoSourceID = nil
            onUpdateCustomization(next)
          } label: {
            if activePhotoID == nil {
              Label("Automatic (\(defaultPhotoCardLabel))", systemImage: "checkmark")
            } else {
              Text("Automatic (\(defaultPhotoCardLabel))")
            }
          }

          ForEach(photoBearingSourceCards) { entry in
            Button {
              var next = group.synchronizedCustomization()
              next.preferredPhotoSourceID = entry.id
              onUpdateCustomization(next)
            } label: {
              if activePhotoID == entry.id {
                Label(entry.menuTitle, systemImage: "checkmark")
              } else {
                Text(entry.menuTitle)
              }
            }
          }
        } label: {
          HStack {
            Label("Winning Photo", systemImage: "person.crop.square")
              .foregroundStyle(Color.primary)
            Spacer()
            Text(activePhotoCardLabel)
              .font(.subheadline)
              .foregroundStyle(Color.secondary)
              .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
              .font(.caption.weight(.semibold))
              .foregroundStyle(Color(uiColor: .tertiaryLabel))
          }
        }
      }
    }
  }

  private var defaultNameLabel: String {
    return group.mergedPreview.automaticDisplayName
  }

  private var defaultPhotoCardLabel: String {
    return Self.activePhotoLabel(
      from: group.sourceSummaries,
      preferredPhotoSourceID: nil
    )
  }

  private var activePhotoCardLabel: String {
    return Self.activePhotoLabel(
      from: group.sourceSummaries,
      preferredPhotoSourceID: group.customization.preferredPhotoSourceID
    )
  }

  private var sourceCardsSection: some View {
    Section {
      ForEach(group.sourceSummaries) { card in
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(card.displayName)
              .font(.subheadline.weight(.semibold))

            Spacer()

            if card.isPrimarySurvivor {
              Text("Primary Card")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.green.opacity(0.14), in: Capsule())
            } else {
              Button {
                var next = group.synchronizedCustomization()
                next.preferredSurvivorID = card.id
                onUpdateCustomization(next)
              } label: {
                Text("Make Primary")
                  .font(.caption2.weight(.semibold))
                  .foregroundStyle(.purple)
                  .padding(.horizontal, 8)
                  .padding(.vertical, 3)
                  .background(Color.purple.opacity(0.14), in: Capsule())
              }
              .buttonStyle(.borderless)
            }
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
    } header: {
      Text("Source Cards (\(group.cardCount))")
    } footer: {
      Text(
        "Tap Make Primary on another card if you want to keep that card's contact identifier and notes."
      )
    }
  }

  static func customizationAfterTogglingPhone(
    _ item: MergedPreviewValue,
    in group: DuplicateGroup
  ) -> DuplicateMergeCustomization? {
    var next = group.synchronizedCustomization()
    let includedCount =
      group.mergedPreview.phones.filter(\.isIncluded).count
      + group.mergedPreview.emails.filter(\.isIncluded).count
    if item.isIncluded {
      guard includedCount > 1 else {
        return nil
      }

      next.excludedPhoneKeys.insert(item.selectionKey)
    } else {
      next.excludedPhoneKeys.remove(item.selectionKey)
    }

    return next
  }

  static func customizationAfterTogglingEmail(
    _ item: MergedPreviewValue,
    in group: DuplicateGroup
  ) -> DuplicateMergeCustomization? {
    var next = group.synchronizedCustomization()
    let includedCount =
      group.mergedPreview.phones.filter(\.isIncluded).count
      + group.mergedPreview.emails.filter(\.isIncluded).count
    if item.isIncluded {
      guard includedCount > 1 else {
        return nil
      }

      next.excludedEmailKeys.insert(item.selectionKey)
    } else {
      next.excludedEmailKeys.remove(item.selectionKey)
    }

    return next
  }

  static func customizationAfterTogglingAddress(
    _ item: MergedPreviewValue,
    in group: DuplicateGroup
  ) -> DuplicateMergeCustomization {
    var next = group.synchronizedCustomization()
    if item.isIncluded {
      next.excludedAddressKeys.insert(item.selectionKey)
    } else {
      next.excludedAddressKeys.remove(item.selectionKey)
    }

    return next
  }

  private func togglePhoneInclusion(_ item: MergedPreviewValue) {
    guard let next = Self.customizationAfterTogglingPhone(item, in: group) else {
      return
    }

    onUpdateCustomization(next)
  }

  private func toggleEmailInclusion(_ item: MergedPreviewValue) {
    guard let next = Self.customizationAfterTogglingEmail(item, in: group) else {
      return
    }

    onUpdateCustomization(next)
  }

  private func toggleAddressInclusion(_ item: MergedPreviewValue) {
    let next = Self.customizationAfterTogglingAddress(item, in: group)
    onUpdateCustomization(next)
  }

  @ViewBuilder
  private var mergeSingleGroupBar: some View {
    let button = Button {
      if onPrepareMergeConfirmation() {
        showingConfirmation = true
      }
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
    .disabled(isLoading)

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
    monospaced: Bool,
    canToggleOff: Bool,
    onToggle: @escaping () -> Void
  ) -> some View {
    Button(action: onToggle) {
      HStack(spacing: 10) {
        Image(systemName: icon)
          .font(.caption)
          .foregroundStyle(fieldIconColor(for: item))
          .frame(width: 20)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 1) {
          if monospaced {
            Text(item.value)
              .font(.subheadline)
              .monospacedDigit()
              .strikethrough(!item.isIncluded)
              .foregroundStyle(fieldTextColor(for: item))
          } else {
            Text(item.value)
              .font(.subheadline)
              .strikethrough(!item.isIncluded)
              .foregroundStyle(fieldTextColor(for: item))
          }

          if !item.label.isEmpty {
            Text(item.label)
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
        }

        Spacer()

        if item.isNewlyCombined && item.isIncluded {
          Text("Combined")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.purple)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.purple.opacity(0.14), in: Capsule())
        }

        SelectionIndicatorView(isSelected: item.isIncluded)
          .opacity(toggleOpacity(canToggleOff: canToggleOff))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(item.isIncluded && !canToggleOff)
  }

  private func fieldIconColor(for item: MergedPreviewValue) -> Color {
    if item.isIncluded {
      return .purple
    } else {
      return .secondary
    }
  }

  private func fieldTextColor(for item: MergedPreviewValue) -> Color {
    if item.isIncluded {
      return .primary
    } else {
      return .secondary
    }
  }

  private func toggleOpacity(canToggleOff: Bool) -> Double {
    if canToggleOff {
      return 1.0
    } else {
      return 0.45
    }
  }
}
