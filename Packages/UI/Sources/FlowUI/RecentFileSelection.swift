/// The selected row of the welcome window's recent files as keys move it and rows go, as a list's selection does.
enum RecentFileSelection {
    /// ↓: the row after `selection`, or the first without one; the last stays.
    static func next(after selection: RecentFile.ID?, in rows: [RecentFile.ID]) -> RecentFile.ID? {
        guard let selection, let index = rows.firstIndex(of: selection) else { return rows.first }
        return rows[min(index + 1, rows.count - 1)]
    }

    /// ↑: the row before `selection`, or the last without one, as Finder does; the first stays.
    static func previous(before selection: RecentFile.ID?, in rows: [RecentFile.ID]) -> RecentFile.ID? {
        guard let selection, let index = rows.firstIndex(of: selection) else { return rows.last }
        return rows[max(index - 1, 0)]
    }

    /// Once the rows change: `selection` while still a row, else the row after it, as Finder does, so Delete can go on;
    /// none once the rows run out.
    static func kept(_ selection: RecentFile.ID?, from old: [RecentFile.ID], to new: [RecentFile.ID]) -> RecentFile.ID? {
        guard let selection, !new.contains(selection) else { return selection }
        return old.drop { $0 != selection }.dropFirst().first { new.contains($0) }
    }
}
