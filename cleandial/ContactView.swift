import SwiftUI

// MARK: - Monogram Avatar

struct ContactAvatarView: View {
  let initials: String
  let colorIndex: Int
  var overrideColor: Color? = nil

  private static let palette: [Color] = [
    .blue,
    .teal,
    .green,
    .indigo,
    .purple,
    .pink,
    .orange,
    .cyan,
  ]

  var body: some View {
    Text(initials)
      .font(.system(.subheadline, design: .rounded, weight: .bold))
      .foregroundStyle(.white)
      .frame(width: 38, height: 38)
      .background(avatarColor.gradient, in: Circle())
      .accessibilityHidden(true)
  }

  private var avatarColor: Color {
    if let overrideColor {
      return overrideColor
    }

    let safeIndex = abs(colorIndex) % Self.palette.count
    return Self.palette[safeIndex]
  }
}

// MARK: - Phone Label Pill

private struct PhoneLabelBadge: View {
  let label: String

  var body: some View {
    Text(label)
      .font(.caption2.weight(.medium))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
      .lineLimit(1)
  }
}

// MARK: - Format Preview Row

struct ContactView: View {
  let isChecked: Bool
  let name: String
  let initials: String
  let avatarColorIndex: Int
  let phoneNumber: String
  let originalPhoneNumber: String
  let phoneNumberLabel: String
  let onToggle: () -> Void

  var body: some View {
    Button(action: onToggle) {
      HStack(spacing: 12) {
        ContactAvatarView(
          initials: initials,
          colorIndex: avatarColorIndex
        )

        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Text(name)
              .font(.body.weight(.semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)

            if !phoneNumberLabel.isEmpty {
              PhoneLabelBadge(label: phoneNumberLabel)
            }
          }

          ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
              proposedNumberText
              originalNumberText
            }

            VStack(alignment: .leading, spacing: 1) {
              proposedNumberText
              originalNumberText
            }
          }
        }

        Spacer(minLength: 4)

        SelectionIndicatorView(isSelected: isChecked)
      }
      .padding(.vertical, 3)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityValue(selectionAccessibilityValue)
    .accessibilityAddTraits(selectionAccessibilityTraits)
  }

  private var selectionAccessibilityValue: String {
    if isChecked {
      return "Selected"
    } else {
      return "Not selected"
    }
  }

  private var selectionAccessibilityTraits: AccessibilityTraits {
    if isChecked {
      return .isSelected
    } else {
      return []
    }
  }

  private var proposedNumberText: some View {
    Text(phoneNumber)
      .font(.subheadline.weight(.medium))
      .monospacedDigit()
      .foregroundStyle(.primary)
      .lineLimit(1)
  }

  private var originalNumberText: some View {
    Text(originalPhoneNumber)
      .font(.caption)
      .monospacedDigit()
      .strikethrough()
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }
}

// MARK: - Invalid Contact Row

struct InvalidContactRowView: View {
  let contact: Contact

  var body: some View {
    HStack(spacing: 12) {
      ContactAvatarView(
        initials: contact.initials,
        colorIndex: contact.avatarColorIndex,
        overrideColor: .orange
      )

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(contact.name)
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if !contact.phoneNumberLabel.isEmpty {
            PhoneLabelBadge(label: contact.phoneNumberLabel)
          }
        }

        Text(contact.phoneNumber)
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      Text("Edit")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.14), in: Capsule())
    }
    .padding(.vertical, 3)
    .contentShape(Rectangle())
  }
}

#Preview {
  List {
    ContactView(
      isChecked: true,
      name: "Aria Lin",
      initials: "AL",
      avatarColorIndex: 0,
      phoneNumber: "+1 415-555-0142",
      originalPhoneNumber: "4155550142",
      phoneNumberLabel: "mobile",
      onToggle: {}
    )

    ContactView(
      isChecked: false,
      name: "Priya Shah",
      initials: "PS",
      avatarColorIndex: 4,
      phoneNumber: "+44 20 7946 0958",
      originalPhoneNumber: "+442079460958",
      phoneNumberLabel: "work",
      onToggle: {}
    )
  }
  .listStyle(.insetGrouped)
}
