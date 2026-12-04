import FlowMedia
import SwiftUI

/// Whether a recent file is missing, or how much is left after where it resumes; otherwise its length, or nothing once
/// watched.
struct RecentFileStatus: View {
    let file: RecentFile

    var body: some View {
        Group {
            if file.isMissing {
                Label {
                    Text("Not Found", bundle: #bundle)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
            } else if let resumePosition = file.resumePosition {
                HStack(spacing: 8) {
                    if let remaining = file.remaining {
                        Text("\(TimeFormatting.brief(remaining)) left", bundle: #bundle)
                    } else {
                        Text("Resume at \(TimeFormatting.clock(resumePosition, duration: file.duration))", bundle: #bundle)
                    }
                    // Last, so bars line up whatever the text's width.
                    if let progress = file.progress {
                        ResumeBar(progress: progress, width: PlayerDesign.recentFileProgressWidth)
                    }
                }
                .monospacedDigit()
            } else if !file.isFinished, let duration = file.duration {
                Text(TimeFormatting.clock(duration, duration: duration))
                    .monospacedDigit()
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}
