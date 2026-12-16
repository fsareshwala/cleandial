import PhoneNumberKit
import SwiftUI

struct FormatTypePicker: View {
  @Binding var selectedFormatType: PhoneNumberFormat

  var body: some View {
    Picker("Format Type", selection: $selectedFormatType) {
      ForEach(PhoneNumberFormat.allOptions, id: \.self) { formatType in
        Text(formatType.displayName)
          .tag(formatType)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .onChange(of: selectedFormatType) { _, newValue in
      FirebaseAnalyticsLogger.shared.log(.formatTypeSelected(newValue))
    }
  }
}

#Preview {
  FormatTypePicker(selectedFormatType: .constant(.international))
    .padding()
}
