import SwiftUI

/// The file played last, above the others; clicking it, or Return, resumes it.
struct RecentFileHero: View {
    let file: RecentFile
    /// Return resumes it; off while a row is selected, so Return opens that row instead.
    let isDefault: Bool
    let open: (RecentFile) -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: openFile) {
            VStack(alignment: .leading, spacing: 8) {
                Text(file.url.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                RecentFileStatus(file: file)
            }
            .padding(PlayerDesign.recentFileHeroPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isHovered ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.quaternary),
                in: .rect(cornerRadius: PlayerDesign.recentFileHeroCornerRadius)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // A key equivalent comes before the list: while a row is selected, Return is the row's.
        .keyboardShortcut(isDefault ? .defaultAction : nil)
        .disabled(file.isMissing)
        .onHover { isHovered = $0 }
    }

    private func openFile() {
        open(file)
    }
}
