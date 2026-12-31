import CryptoKit
import Foundation
import SwiftUI

/// In-memory summary of a dismissed cleanup suggestion matched during the current scan.
struct IgnoredCleanupItem: Equatable, Identifiable, Sendable {
  let digest: String
  let category: CleanupCategory
  let title: String
  let subtitle: String

  var id: String {
    digest
  }
}

/// Persists non-reversible SHA-256 hashes of dismissed cleanup suggestions in `UserDefaults` so
/// intentional exceptions (such as carrier short codes or separate homonym cards) stay ignored
/// across launches without storing contact PII on disk.
struct IgnoredSuggestionsStore: @unchecked Sendable {
  private enum Keys {
    static let ignoredDigests = "cleandial.cleanup.ignoredSuggestionDigests"
  }

  private let userDefaults: UserDefaults

  init(userDefaults: UserDefaults = .standard) {
    self.userDefaults = userDefaults
  }

  private static let hexLookupTable: [UInt8] = Array("0123456789abcdef".utf8)

  static func hexString(from digest: SHA256.Digest) -> String {
    var hexBytes = [UInt8]()
    hexBytes.reserveCapacity(64)
    for byte in digest {
      hexBytes.append(hexLookupTable[Int(byte >> 4)])
      hexBytes.append(hexLookupTable[Int(byte & 0x0F)])
    }

    return String(decoding: hexBytes, as: UTF8.self)
  }

  static func makeDigest(
    category: CleanupCategory,
    targetID: String,
    signature: String
  ) -> String {
    let payload = "cleandial.ignore.v1|\(category.rawValue)|\(targetID)|\(signature)"
    return hexString(from: SHA256.hash(data: Data(payload.utf8)))
  }

  func loadDigests() -> Set<String> {
    guard let stored = userDefaults.stringArray(forKey: Keys.ignoredDigests) else {
      return []
    }

    var valid: Set<String> = []
    for entry in stored {
      let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if trimmed.count == 64 {
        valid.insert(trimmed)
      }
    }

    return valid
  }

  func saveDigests(_ digests: Set<String>) {
    let sorted = digests.sorted()
    userDefaults.set(sorted, forKey: Keys.ignoredDigests)
  }

  @discardableResult
  func addDigest(_ digest: String) -> Set<String> {
    var current = loadDigests()
    let normalized = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if normalized.count == 64 {
      current.insert(normalized)
      saveDigests(current)
    }

    return current
  }

  @discardableResult
  func removeDigest(_ digest: String) -> Set<String> {
    var current = loadDigests()
    let normalized = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    current.remove(normalized)
    saveDigests(current)
    return current
  }

  func clearAll() {
    userDefaults.removeObject(forKey: Keys.ignoredDigests)
  }
}

// MARK: - Ignored Suggestions Management Sheet

struct IgnoredItemsSheet: View {
  let activeIgnoredItems: [IgnoredCleanupItem]
  let totalStoredCount: Int
  let onRestoreItem: (String) -> Void
  let onRestoreAll: () -> Void

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        if activeIgnoredItems.isEmpty && totalStoredCount == 0 {
          Section {
            VStack(spacing: 10) {
              Image(systemName: "eye.slash")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

              Text("No Ignored Suggestions")
                .font(.headline)

              Text("Swipe left on any suggestion and tap Keep As-Is to exclude it from your Health Score.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
          }
        } else {
          if !activeIgnoredItems.isEmpty {
            Section("Ignored in Current View (\(activeIgnoredItems.count))") {
              ForEach(activeIgnoredItems) { item in
                HStack(spacing: 12) {
                  Image(systemName: item.category.systemImage)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(item.category.tintColor, in: Circle())
                    .accessibilityHidden(true)

                  VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                      .font(.subheadline.weight(.semibold))
                      .lineLimit(1)

                    Text("\(item.category.title) • \(item.subtitle)")
                      .font(.caption)
                      .monospacedDigit()
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }

                  Spacer(minLength: 8)

                  Button("Restore") {
                    onRestoreItem(item.digest)
                  }
                  .font(.caption.weight(.semibold))
                  .buttonStyle(.bordered)
                  .buttonBorderShape(.capsule)
                }
                .padding(.vertical, 2)
              }
            }
          }

          Section {
            Button(role: .destructive) {
              onRestoreAll()
              dismiss()
            } label: {
              HStack {
                Image(systemName: "arrow.counterclockwise")
                Text("Restore All Ignored Suggestions (\(totalStoredCount))")
                  .monospacedDigit()
              }
            }
          } footer: {
            Text(
              "Clean Dial stores only non-reversible SHA-256 hashes for ignored items so contact details are never written to preferences."
            )
          }
        }
      }
      .listStyle(.insetGrouped)
      .navigationTitle("Ignored Suggestions")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
  }
}
