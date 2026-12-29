import FlowPlayerAPI
import SwiftUI

/// The statistics OSD (`window.statistics`). Reads `PlayerAPI.statistics` only while shown, once per
/// `PlayerDesign.statisticsInterval`, so hiding it leaves no work (docs/architecture/player-api.md#statistics).
struct StatisticsOverlay: View {
    let player: any PlayerAPI
    /// nil while the file opens and there is nothing to show yet.
    @State private var report: StatisticsReport?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if let report {
                // One column while it fits the window's height, then side by side.
                ViewThatFits {
                    columns(report, 1)
                    columns(report, 2)
                    columns(report, 3)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityValue(report.text)
            } else {
                Text("Loading statistics…", bundle: #bundle)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.body)
        .padding(PlayerDesign.statisticsPadding)
        .background(
            .black.opacity(reduceTransparency ? 1 : PlayerDesign.statisticsOpacity),
            in: .rect(cornerRadius: PlayerDesign.statisticsCornerRadius)
        )
        // A new file starts the counts again.
        .task(id: player.value(of: .playbackPath)) { await poll() }
        .accessibilityLabel(Text("Statistics", bundle: #bundle))
    }

    private func columns(_ report: StatisticsReport, _ count: Int) -> some View {
        HStack(alignment: .top, spacing: PlayerDesign.statisticsColumnSpacing) {
            ForEach(report.columns(count), id: \.self) { column(report.sections[$0]) }
        }
        // Overflows the window rather than truncating when no count fits.
        .fixedSize()
    }

    /// Titles, labels, and values as three multiline plain texts whose lines match: a few views per column instead of
    /// one per cell, so a tick redraws one text and the binary stays small.
    private func column(_ sections: ArraySlice<StatisticsReport.Section>) -> some View {
        var titles = ""
        var labels = ""
        var values = ""
        for section in sections {
            // An empty line between sections.
            let gap = titles.isEmpty ? "" : "\n\n"
            let blank = String(repeating: "\n", count: section.count)
            titles += gap + section.title + blank
            labels += gap + "\n" + section.labels
            values += gap + "\n" + section.values
        }
        return HStack(alignment: .top, spacing: PlayerDesign.statisticsLabelSpacing) {
            ZStack(alignment: .topLeading) {
                Text(verbatim: labels).foregroundStyle(.secondary)
                Text(verbatim: titles).font(.headline)
            }
            Text(verbatim: values)
                .monospacedDigit()
                .modifier(GrowingWidth())
        }
    }

    private func poll() async {
        report = nil
        let baseline = player.statistics
        var previous = baseline
        var current = baseline
        do {
            while true {
                let next = StatisticsReport(current, baseline: baseline, previous: previous)
                let updated = next.sections.isEmpty ? nil : next
                // Unchanged while paused: no redraw, so the window is not composited again.
                if updated != report { report = updated }
                // Opening a file takes milliseconds; the regular interval would hold the placeholder up to a second.
                try await Task.sleep(for: report == nil ? PlayerDesign.statisticsLoadingInterval : PlayerDesign.statisticsInterval)
                previous = current
                current = player.statistics
            }
        } catch {
            // Cancelled: the OSD hid or another file opened.
        }
    }
}

/// Grows only, so changing digits do not make the panel jitter.
private struct GrowingWidth: ViewModifier {
    @State private var width = 0.0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Double.self) { $0.size.width } action: { width = max(width, $0) }
            .frame(minWidth: width, alignment: .leading)
    }
}
