import PhoneNumberKit
import SwiftUI

// MARK: - Country Configuration Rows

struct CountryCodesConfigRows: View {
  let defaultRegionCode: String
  let activeRegionCodes: [String]
  let onTapDefaultCountry: () -> Void
  let onTapActiveCountries: () -> Void

  var body: some View {
    Button(action: onTapDefaultCountry) {
      HStack(spacing: 10) {
        Image(systemName: "flag.fill")
          .font(.subheadline)
          .foregroundStyle(.teal)
          .frame(width: 24)
          .accessibilityHidden(true)

        Text("Default Country")
          .foregroundStyle(Color.primary)

        Spacer(minLength: 8)

        Text(defaultCountryDisplay)
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(Color.secondary)
          .lineLimit(1)

        Image(systemName: "chevron.up.chevron.down")
          .font(.caption.weight(.semibold))
          .foregroundStyle(Color(uiColor: .tertiaryLabel))
      }
    }

    Button(action: onTapActiveCountries) {
      HStack(spacing: 10) {
        Image(systemName: "globe")
          .font(.subheadline)
          .foregroundStyle(.teal)
          .frame(width: 24)
          .accessibilityHidden(true)

        Text("Active Countries")
          .foregroundStyle(Color.primary)

        Spacer(minLength: 8)

        Text(activeCountriesSummary)
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(Color.secondary)
          .lineLimit(1)

        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(Color(uiColor: .tertiaryLabel))
      }
    }
  }

  private var defaultCountryDisplay: String {
    if let option = CountryCatalog.option(for: defaultRegionCode) {
      return option.fullDisplayName
    }

    return defaultRegionCode
  }

  private var activeCountriesSummary: String {
    let preview = activeRegionCodes.prefix(3).map { code -> String in
      let flag = CountryCatalog.flagEmoji(for: code)
      return "\(flag) \(code)"
    }
    let joined = preview.joined(separator: " · ")
    let extraCount = activeRegionCodes.count - preview.count
    if extraCount > 0 {
      return "\(joined) +\(extraCount)"
    } else {
      return joined
    }
  }
}

// MARK: - Needs Review Row (Inline 1-Tap Candidate Pills)

struct NeedsReviewCountryCodeRowView: View {
  let item: CountryCodeItem
  let preferredFormat: PhoneNumberFormat
  let onSelectCountry: (String) -> Void
  let onTapMoreCountries: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      ContactAvatarView(
        initials: item.contact.initials,
        colorIndex: item.contact.avatarColorIndex
      )

      VStack(alignment: .leading, spacing: 5) {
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

        if item.isChecked {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
              proposedNumberText
              rawStrikethroughText
            }

            VStack(alignment: .leading, spacing: 1) {
              proposedNumberText
              rawStrikethroughText
            }
          }
        } else {
          HStack(spacing: 6) {
            Text(item.contact.phoneNumber)
              .font(.subheadline)
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .lineLimit(1)

            Text("• Pick country")
              .font(.caption.weight(.medium))
              .foregroundStyle(.orange)
          }
        }

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(item.candidates.prefix(3)) { candidate in
              candidatePill(for: candidate)
            }

            Button(action: onTapMoreCountries) {
              Text("Other…")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.borderless)
          }
        }
      }

      Spacer(minLength: 4)

      Image(systemName: "questionmark.circle.fill")
        .font(.title3)
        .foregroundStyle(.orange.opacity(0.85))
        .accessibilityHidden(true)
    }
    .padding(.vertical, 4)
  }

  private var proposedNumberText: some View {
    Text(item.formattedReplacement(preferredFormat: preferredFormat))
      .font(.subheadline.weight(.medium))
      .monospacedDigit()
      .foregroundStyle(.primary)
      .lineLimit(1)
  }

  private var rawStrikethroughText: some View {
    Text(item.contact.phoneNumber)
      .font(.caption)
      .monospacedDigit()
      .strikethrough()
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }

  private func candidatePill(for candidate: CountryCodeCandidate) -> some View {
    let isActiveSelection: Bool
    if item.isChecked && item.selectedCandidate.regionCode == candidate.regionCode {
      isActiveSelection = true
    } else {
      isActiveSelection = false
    }

    let flag = CountryCatalog.flagEmoji(for: candidate.regionCode)
    let pillText = "\(flag) +\(candidate.callingCode)"

    return Button {
      onSelectCountry(candidate.regionCode)
    } label: {
      if isActiveSelection {
        Text(pillText)
          .font(.caption.weight(.semibold))
          .monospacedDigit()
          .foregroundStyle(.white)
          .padding(.horizontal, 10)
          .padding(.vertical, 4)
          .background(.teal, in: Capsule())
      } else {
        Text(pillText)
          .font(.caption.weight(.semibold))
          .monospacedDigit()
          .foregroundStyle(.teal)
          .padding(.horizontal, 10)
          .padding(.vertical, 4)
          .background(Color.teal.opacity(0.14), in: Capsule())
      }
    }
    .buttonStyle(.borderless)
  }
}

// MARK: - Ready to Add Row (High Confidence + Override Pill)

struct ReadyCountryCodeRowView: View {
  let item: CountryCodeItem
  let preferredFormat: PhoneNumberFormat
  let onToggleCheck: () -> Void
  let onTapOverrideCountry: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      ContactAvatarView(
        initials: item.contact.initials,
        colorIndex: item.contact.avatarColorIndex
      )

      VStack(alignment: .leading, spacing: 4) {
        Button(action: onToggleCheck) {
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

            ViewThatFits(in: .horizontal) {
              HStack(spacing: 6) {
                proposedNumberText
                rawStrikethroughText
              }

              VStack(alignment: .leading, spacing: 1) {
                proposedNumberText
                rawStrikethroughText
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityValue(selectionAccessibilityValue)
        .accessibilityAddTraits(selectionAccessibilityTraits)

        HStack(spacing: 6) {
          Button(action: onTapOverrideCountry) {
            HStack(spacing: 3) {
              Text(countryBadgeLabel)
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
              Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(.teal)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.teal.opacity(0.14), in: Capsule())
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Change country for \(item.contact.name)")

          Text(item.selectedCandidate.reason)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }

      Spacer(minLength: 4)

      Button(action: onToggleCheck) {
        SelectionIndicatorView(isSelected: item.isChecked)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Toggle \(item.contact.name)")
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

  private var countryBadgeLabel: String {
    let code = item.selectedCandidate.regionCode
    let flag = CountryCatalog.flagEmoji(for: code)
    return "\(flag) +\(item.selectedCandidate.callingCode)"
  }

  private var proposedNumberText: some View {
    Text(item.formattedReplacement(preferredFormat: preferredFormat))
      .font(.subheadline.weight(.medium))
      .monospacedDigit()
      .foregroundStyle(.primary)
      .lineLimit(1)
  }

  private var rawStrikethroughText: some View {
    Text(item.contact.phoneNumber)
      .font(.caption)
      .monospacedDigit()
      .strikethrough()
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }
}
