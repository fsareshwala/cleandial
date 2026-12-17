import SwiftUI

// MARK: - Smart Invalid Contact Row (1-Tap Inline Repair + Keep/Edit)

struct SmartInvalidContactRowView: View {
  let item: InvalidNumberItem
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
