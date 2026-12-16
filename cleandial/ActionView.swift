import SwiftUI

struct ActionView: View {
  let message: String
  let button: String
  let action: () -> Void

  var body: some View {
    ScrollView {
      MessageView(message: message)
        .padding(.vertical, 32)
    }
    .safeAreaInset(edge: .bottom) {
      Button(action: { action() }) {
        Text(button)
          .font(.headline)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .padding()
      .background(.ultraThinMaterial)
    }
  }
}

#Preview {
  ActionView(message: "message", button: "button", action: {})
}
