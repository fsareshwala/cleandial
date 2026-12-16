import SwiftUI

struct SelectionIndicatorView: View {
  let isSelected: Bool

  var body: some View {
    if isSelected {
      Image(systemName: "checkmark.circle.fill")
        .font(.title3)
        .foregroundStyle(Color.accentColor)
    } else {
      Image(systemName: "circle")
        .font(.title3)
        .foregroundStyle(Color(uiColor: .tertiaryLabel))
    }
  }
}

#Preview {
  HStack(spacing: 16) {
    SelectionIndicatorView(isSelected: true)
    SelectionIndicatorView(isSelected: false)
  }
}
