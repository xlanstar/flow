import Foundation
import SwiftUI

/// Recent files played on one day, a section of the welcome window's list; the section header replaces each row's time.
struct RecentFileDay: Identifiable {
    /// Days before today: 0 today, 1 yesterday, 2...6 the weekday, `earlier` for the rest.
    let id: Int
    var files: [RecentFile]

    static let earlier = 7

    var title: Text {
        switch id {
        case 0: Text("Today", bundle: #bundle)
        case 1: Text("Yesterday", bundle: #bundle)
        case Self.earlier: Text("Earlier", bundle: #bundle)
        default: Text(files[0].lastPlayed, format: .dateTime.weekday(.wide))
        }
    }

    /// Groups `files` by the day each was played, in their order.
    static func group(_ files: [RecentFile], now: Date, calendar: Calendar) -> [Self] {
        let today = calendar.startOfDay(for: now)
        var days: [Self] = []
        for file in files {
            let offset = calendar.dateComponents([.day], from: calendar.startOfDay(for: file.lastPlayed), to: today).day ?? earlier
            // A clock set back counts as today.
            let id = min(max(offset, 0), earlier)
            if let index = days.firstIndex(where: { $0.id == id }) {
                days[index].files.append(file)
            } else {
                days.append(Self(id: id, files: [file]))
            }
        }
        return days
    }
}
