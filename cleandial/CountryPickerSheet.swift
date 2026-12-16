import SwiftUI

// MARK: - Single Country Picker Sheet

struct CountryPickerSheet: View {
  let title: String
  let selectedRegionCode: String
  let prioritizedRegionCodes: [String]
  var allowedRegionCodes: Set<String>? = nil
  let onSelect: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var searchText = ""

  var body: some View {
    NavigationStack {
      List {
        if trimmedQuery.isEmpty && !prioritizedOptions.isEmpty {
          Section("Active Countries") {
            ForEach(prioritizedOptions) { option in
              countryRow(for: option)
            }
          }
        }

        Section(allCountriesSectionTitle) {
          if filteredOptions.isEmpty {
            Text("No compatible countries match your search.")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          } else {
            ForEach(filteredOptions) { option in
              countryRow(for: option)
            }
          }
        }
      }
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .searchable(
        text: $searchText,
        placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Country, ISO code, or +code"
      )
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            dismiss()
          }
        }
      }
    }
  }

  private var trimmedQuery: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var allCountriesSectionTitle: String {
    if trimmedQuery.isEmpty {
      return "All Countries"
    } else {
      return "Matches"
    }
  }

  private var availableCatalogOptions: [CountryOption] {
    guard let allowedRegionCodes else {
      return CountryCatalog.allOptions
    }

    return CountryCatalog.allOptions.filter { option in
      return allowedRegionCodes.contains(option.regionCode)
    }
  }

  private var prioritizedOptions: [CountryOption] {
    var results: [CountryOption] = []
    var seen: Set<String> = []
    for code in prioritizedRegionCodes {
      let upper = code.uppercased()
      if let allowedRegionCodes, !allowedRegionCodes.contains(upper) {
        continue
      }

      if !seen.contains(upper), let option = CountryCatalog.option(for: upper) {
        seen.insert(upper)
        results.append(option)
      }
    }

    return results
  }

  private var filteredOptions: [CountryOption] {
    let query = trimmedQuery.lowercased()
    let baseOptions = availableCatalogOptions
    guard !query.isEmpty else {
      return baseOptions
    }

    let strippedPlusQuery = query.replacingOccurrences(of: "+", with: "")
    return baseOptions.filter { option in
      if option.localizedName.lowercased().contains(query) {
        return true
      }

      if option.regionCode.lowercased().contains(query) {
        return true
      }

      if !strippedPlusQuery.isEmpty && String(option.callingCode).hasPrefix(strippedPlusQuery) {
        return true
      }

      return false
    }
  }

  private func countryRow(for option: CountryOption) -> some View {
    Button {
      onSelect(option.regionCode)
      dismiss()
    } label: {
      HStack(spacing: 12) {
        Text(option.flagEmoji)
          .font(.title3)

        Text(option.localizedName)
          .font(.body)
          .foregroundStyle(Color.primary)

        Spacer()

        Text("+\(option.callingCode)")
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(Color.secondary)

        if option.regionCode == selectedRegionCode.uppercased() {
          Image(systemName: "checkmark")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.accentColor)
        }
      }
    }
  }
}

// MARK: - Active Countries Pool Sheet

struct ActiveCountriesSheet: View {
  let defaultRegionCode: String
  let detectedRegions: [(regionCode: String, count: Int)]
  let pinnedRegionCodes: [String]
  let onTogglePin: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var searchText = ""

  var body: some View {
    NavigationStack {
      List {
        if trimmedQuery.isEmpty {
          Section {
            if let defaultOption = CountryCatalog.option(for: defaultRegionCode) {
              activeCountryRow(
                option: defaultOption,
                badgeText: "Default"
              )
            }

            ForEach(detectedOnlyOptions) { entry in
              activeCountryRow(
                option: entry.option,
                badgeText: "Detected (\(entry.count))"
              )
            }

            ForEach(pinnedOnlyOptions) { option in
              activeCountryRow(
                option: option,
                badgeText: "Pinned"
              )
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                  onTogglePin(option.regionCode)
                } label: {
                  Label("Remove", systemImage: "trash")
                }
              }
            }
          } header: {
            Text("Candidate Country Pool")
          } footer: {
            Text(
              "Clean Dial automatically includes your default country and countries already present in your address book. Pin extra countries below if you have local numbers from another country with no + prefix yet."
            )
          }
        }

        Section("Pin Additional Countries") {
          ForEach(filteredPinOptions) { option in
            Button {
              onTogglePin(option.regionCode)
            } label: {
              HStack(spacing: 12) {
                Text(option.flagEmoji)
                  .font(.title3)

                Text(option.localizedName)
                  .foregroundStyle(Color.primary)

                Spacer()

                Text("+\(option.callingCode)")
                  .font(.subheadline)
                  .monospacedDigit()
                  .foregroundStyle(Color.secondary)

                if pinnedSet.contains(option.regionCode) {
                  Image(systemName: "pin.fill")
                    .font(.subheadline)
                    .foregroundStyle(.teal)
                }
              }
            }
          }
        }
      }
      .navigationTitle("Active Countries")
      .navigationBarTitleDisplayMode(.inline)
      .searchable(
        text: $searchText,
        placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Search countries to pin"
      )
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
  }

  private struct DetectedOptionEntry: Identifiable {
    let option: CountryOption
    let count: Int

    var id: String {
      option.regionCode
    }
  }

  private var trimmedQuery: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var pinnedSet: Set<String> {
    Set(pinnedRegionCodes.map { $0.uppercased() })
  }

  private var detectedOnlyOptions: [DetectedOptionEntry] {
    let defaultUpper = defaultRegionCode.uppercased()
    var items: [DetectedOptionEntry] = []
    for entry in detectedRegions {
      let code = entry.regionCode.uppercased()
      if code != defaultUpper, let option = CountryCatalog.option(for: code) {
        items.append(DetectedOptionEntry(option: option, count: entry.count))
      }
    }

    return items
  }

  private var pinnedOnlyOptions: [CountryOption] {
    let defaultUpper = defaultRegionCode.uppercased()
    let detectedSet = Set(detectedRegions.map { $0.regionCode.uppercased() })
    var items: [CountryOption] = []
    for code in pinnedRegionCodes {
      let upper = code.uppercased()
      if upper != defaultUpper && !detectedSet.contains(upper),
        let option = CountryCatalog.option(for: upper)
      {
        items.append(option)
      }
    }

    return items
  }

  private var filteredPinOptions: [CountryOption] {
    let defaultUpper = defaultRegionCode.uppercased()
    let detectedSet = Set(detectedRegions.map { $0.regionCode.uppercased() })
    let currentPinned = pinnedSet
    let query = trimmedQuery.lowercased()
    let strippedPlus = query.replacingOccurrences(of: "+", with: "")

    return CountryCatalog.allOptions.filter { option in
      if option.regionCode == defaultUpper {
        return false
      }

      if detectedSet.contains(option.regionCode) && !currentPinned.contains(option.regionCode) {
        return false
      }

      if query.isEmpty {
        return true
      }

      if option.localizedName.lowercased().contains(query) {
        return true
      }

      if option.regionCode.lowercased().contains(query) {
        return true
      }

      if !strippedPlus.isEmpty && String(option.callingCode).hasPrefix(strippedPlus) {
        return true
      }

      return false
    }
  }

  private func activeCountryRow(
    option: CountryOption,
    badgeText: String
  ) -> some View {
    HStack(spacing: 12) {
      Text(option.flagEmoji)
        .font(.title3)

      VStack(alignment: .leading, spacing: 1) {
        Text(option.localizedName)
          .font(.body)
        Text("+\(option.callingCode)")
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }

      Spacer()

      Text(badgeText)
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(.teal)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.teal.opacity(0.14), in: Capsule())
    }
  }
}
