import FlowModuleFormat
import Foundation

/// A `.flowmodule` file: a zip whose root is the bundle (`Contents/…`).
enum ModuleArchive {
    /// An entry of the zip's central directory.
    struct Entry: Equatable {
        var name: String
        var isSymbolicLink: Bool
    }

    /// Zips `bundle`'s contents into `archive`, replacing a file there; without resource forks, extended attributes,
    /// and ACLs, which a `.flowmodule` does not carry.
    static func create(from bundle: URL, at archive: URL) throws(ToolError) {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: archive.path, isDirectory: &isDirectory) {
            // Never a directory given by mistake as the output (`--output .`).
            guard !isDirectory.boolValue else { throw ToolError("\(archive.path) is a directory") }
            do {
                try FileManager.default.removeItem(at: archive)
            } catch {
                throw ToolError("cannot replace \(archive.path): \(error.localizedDescription)")
            }
        }
        try Tool.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", bundle.path, archive.path])
    }

    /// Extracts `archive` into the empty or missing `directory` with `ditto -x -k`, after rejecting entries that are
    /// absolute, have a `..` component, repeat another entry, or sit under a symlink entry, which ditto would write
    /// through the link. Names are compared as APFS does by default, ignoring case and Unicode normalization. The
    /// extracted tree's symlinks are checked by `ModuleBundle.validate`.
    static func extract(_ archive: URL, to directory: URL) throws(ToolError) {
        let entries = try entries(of: archive)
        let rejection = { (name: String) in ToolError("\(archive.lastPathComponent): \(ModuleFormatError.unsafePath(name))") }
        let links = entries.filter(\.isSymbolicLink).map { pathKey($0.name) + "/" }
        var keys: Set<String> = []
        for entry in entries {
            do {
                try StagingPath.checkEntry(entry.name)
            } catch {
                throw ToolError("\(archive.lastPathComponent): \(error)")
            }
            let key = pathKey(entry.name)
            guard !key.isEmpty, keys.insert(key).inserted, !links.contains(where: { key.hasPrefix($0) }) else { throw rejection(entry.name) }
        }
        try Tool.run("/usr/bin/ditto", ["-x", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", archive.path, directory.path])
    }

    /// `name` as the file system compares it: without empty and `.` components, case folded, canonically decomposed.
    static func pathKey(_ name: String) -> String {
        name.split(separator: "/").filter { $0 != "." }
            .map { $0.folding(options: .caseInsensitive, locale: nil).decomposedStringWithCanonicalMapping }
            .joined(separator: "/")
    }

    /// The central directory's entries.
    static func entries(of archive: URL) throws(ToolError) -> [Entry] {
        let data: Data
        do {
            data = try Data(contentsOf: archive, options: .mappedIfSafe)
        } catch {
            throw ToolError("cannot read \(archive.path): \(error.localizedDescription)")
        }
        guard let entries = Self.entries(in: data) else { throw ToolError("\(archive.lastPathComponent) is not a zip archive flow-module reads") }
        return entries
    }

    /// `nil` unless `data` is a zip whose central directory accounts for every byte: local records back to back from
    /// the start, each named as in the central directory, then the central directory, then the end record without a
    /// comment. So no entry is hidden from these checks, whichever records the extractor reads. Zip64 is not read: a
    /// module stays far below 4 GB.
    static func entries(in data: Data) -> [Entry]? {
        let recordSize = 22
        let end = data.count - recordSize
        guard end >= 0, data.uint32(at: end) == 0x0605_4B50, data.uint16(at: end + 20) == 0,
              let count = data.uint16(at: end + 10), let size = data.uint32(at: end + 12), let start = data.uint32(at: end + 16),
              count != 0xFFFF, size != 0xFFFF_FFFF, start != 0xFFFF_FFFF, Int(start) + Int(size) == end
        else { return nil }
        var entries: [Entry] = []
        var offset = Int(start)
        var localOffset = 0
        for _ in 0..<count {
            let headerSize = 46
            guard offset + headerSize <= end, data.uint32(at: offset) == 0x0201_4B50, let flags = data.uint16(at: offset + 8),
                  let compressedSize = data.uint32(at: offset + 20), let nameLength = data.uint16(at: offset + 28),
                  let extraLength = data.uint16(at: offset + 30), let commentLength = data.uint16(at: offset + 32),
                  let attributes = data.uint32(at: offset + 38), data.uint32(at: offset + 42) == UInt32(localOffset)
            else { return nil }
            let nameStart = offset + headerSize
            let nameEnd = nameStart + Int(nameLength)
            guard nameEnd <= end, compressedSize != 0xFFFF_FFFF else { return nil }
            let name = data[data.startIndex + nameStart..<data.startIndex + nameEnd]

            let localNameStart = localOffset + 30
            guard data.uint32(at: localOffset) == 0x0403_4B50, data.uint16(at: localOffset + 26) == nameLength,
                  let localExtraLength = data.uint16(at: localOffset + 28), localNameStart + Int(nameLength) <= Int(start),
                  data[data.startIndex + localNameStart..<data.startIndex + localNameStart + Int(nameLength)] == name
            else { return nil }
            localOffset = localNameStart + Int(nameLength) + Int(localExtraLength) + Int(compressedSize)
            // A data descriptor follows the data, with or without its signature.
            if flags & 0x8 != 0 { localOffset += data.uint32(at: localOffset) == 0x0807_4B50 ? 16 : 12 }
            guard localOffset <= Int(start) else { return nil }

            // st_mode in the high 16 bits, as Unix zippers write it; a link is a link whatever the zipper's system.
            let mode = attributes >> 16
            entries.append(Entry(name: String(decoding: name, as: UTF8.self), isSymbolicLink: mode & UInt32(S_IFMT) == UInt32(S_IFLNK)))
            offset = nameEnd + Int(extraLength) + Int(commentLength)
        }
        guard offset == end, localOffset == Int(start) else { return nil }
        return entries
    }
}

extension Data {
    /// Little endian, as zip stores numbers; `nil` past the end.
    fileprivate func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    fileprivate func uint32(at offset: Int) -> UInt32? {
        guard let low = uint16(at: offset), let high = uint16(at: offset + 2) else { return nil }
        return UInt32(low) | UInt32(high) << 16
    }
}
