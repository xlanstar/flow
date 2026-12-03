import FlowSettingsAPI
import SwiftUI

struct SettingsIssuesSection: View {
    let issues: [SettingsIssue]

    var body: some View {
        Section {
            ForEach(issues, id: \.self) { issue in
                Label {
                    Text(issue.message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .accessibilityHidden(true)
                }
            }
        } header: {
            Text("Problems in the Settings Files", bundle: #bundle)
        }
    }
}
