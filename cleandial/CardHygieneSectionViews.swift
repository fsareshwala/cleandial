import SwiftUI

// MARK: - Smart Invalid Contact Row (1-Tap Inline Repair + Keep/Edit)

struct SmartInvalidContactRowView: View {
  let item: InvalidNumberItem
  var isBusy: Bool = false
  let onApplyRepair: () -> Void
  let onIgnore: () -> Void
  let onEditDetail: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      ContactAvatarView(
        initials: item.contact.initials,
        colorIndex: item.contact.avatarColorIndex,
        overrideColor: .orange
      )

      VStack(alignment: .leading, spacing: 5) {
        Button(action: onEditDetail) {
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
              Text(item.contact.name)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

              if !item.contact.phoneNumberLabel.isEmpty {
                Text(item.contact.phoneNumberLabel)
                  .font(.caption2.weight(.medium))
                  .foregroundStyle(.secondary)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                  .lineLimit(1)
              }
            }

            if let proposed = item.proposedPreview {
              ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                  Text(proposed)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                  Text(item.contact.phoneNumber)
                    .font(.caption)
                    .monospacedDigit()
                    .strikethrough()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                VStack(alignment: .leading, spacing: 1) {
                  Text(proposed)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                  Text(item.contact.phoneNumber)
                    .font(.caption)
                    .monospacedDigit()
                    .strikethrough()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
              }
            } else {
              Text(item.contact.phoneNumber)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Text(item.diagnosis)
              .font(.caption)
              .foregroundStyle(.orange)
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)

        HStack(spacing: 6) {
          if let action = item.repairAction {
            Button(action: {
              if action == .keepShortCode {
                onIgnore()
              } else {
                onApplyRepair()
              }
            }) {
              Label(action.actionButtonTitle, systemImage: action.actionSystemImage)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.orange, in: Capsule())
                .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .disabled(isBusy)
          }

          Button(action: onEditDetail) {
            Text("Edit")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
              .padding(.horizontal, 10)
              .padding(.vertical, 5)
              .background(Color.orange.opacity(0.14), in: Capsule())
          }
          .buttonStyle(.borderless)

          if item.repairAction != .keepShortCode {
            Button(action: onIgnore) {
              Text("Keep As-Is")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.borderless)
          }
        }
      }
    }
    .padding(.vertical, 4)
  }
}

// MARK: - Card Polish Row View

struct CardPolishRowView: View {
  let item: CardPolishItem
  let onToggle: () -> Void

  var body: some View {
    Button(action: onToggle) {
      HStack(alignment: .center, spacing: 12) {
        ContactAvatarView(
          initials: item.initials,
          colorIndex: item.avatarColorIndex
        )

        VStack(alignment: .leading, spacing: 4) {
          Text(item.proposedDisplayName)
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          ForEach(item.changes.prefix(3)) { change in
            HStack(spacing: 5) {
              Text(change.badge)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.indigo)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.indigo.opacity(0.14), in: Capsule())
                .lineLimit(1)

              Text("\(change.beforeSummary) → \(change.afterSummary)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
        }

        Spacer(minLength: 4)

        SelectionIndicatorView(isSelected: item.isChecked)
      }
      .padding(.vertical, 3)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityValue(selectionAccessibilityValue)
    .accessibilityAddTraits(selectionAccessibilityTraits)
  }

  private var selectionAccessibilityValue: String {
    if item.isChecked {
      return "Selected"
    } else {
      return "Not selected"
    }
  }

  private var selectionAccessibilityTraits: AccessibilityTraits {
    if item.isChecked {
      return .isSelected
    } else {
      return []
    }
  }
}

// MARK: - Incomplete & Ghost Card Row View

struct IncompleteCardRowView: View {
  let item: IncompleteCardItem
  let onToggle: () -> Void
  let onEditDetail: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      ContactAvatarView(
        initials: item.initials,
        colorIndex: item.avatarColorIndex,
        overrideColor: .pink
      )

      VStack(alignment: .leading, spacing: 4) {
        Button(action: onToggle) {
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
              Text(item.displayTitle)
                .font(.body.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)

              Text(item.kind.badgeTitle)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.pink)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.pink.opacity(0.14), in: Capsule())
                .lineLimit(1)
            }

            Text(item.detailSummary)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)

        if item.kind != .blankGhost {
          Button(action: onEditDetail) {
            Label("Edit Contact", systemImage: "pencil")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.pink)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(Color.pink.opacity(0.14), in: Capsule())
          }
          .buttonStyle(.borderless)
        }
      }

      Spacer(minLength: 4)

      Button(action: onToggle) {
        SelectionIndicatorView(isSelected: item.isChecked)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Toggle \(item.displayTitle)")
      .accessibilityValue(selectionAccessibilityValue)
      .accessibilityAddTraits(selectionAccessibilityTraits)
    }
    .padding(.vertical, 3)
  }

  private var selectionAccessibilityValue: String {
    if item.isChecked {
      return "Selected"
    } else {
      return "Not selected"
    }
  }

  private var selectionAccessibilityTraits: AccessibilityTraits {
    if item.isChecked {
      return .isSelected
    } else {
      return []
    }
  }
}
