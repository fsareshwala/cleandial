import SwiftUI

enum Sheet: String, Identifiable {
  case about

  var id: String {
    rawValue
  }

  @ViewBuilder
  var view: some View {
    switch self {
    case .about:
      AboutView()
    }
  }
}
