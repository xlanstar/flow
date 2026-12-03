import SwiftUI

/// `video.rotate` as four buttons, clockwise.
struct RotationPicker: View {
    @Binding var degrees: Int

    static let choices = [0, 90, 180, 270]

    var body: some View {
        Picker(selection: $degrees) {
            ForEach(Self.choices, id: \.self) { degrees in
                Text(verbatim: "\(degrees)°").tag(degrees)
            }
        } label: {
            Text("Rotation", bundle: #bundle)
        }
        .pickerStyle(.segmented)
        .fixedSize()
    }
}
