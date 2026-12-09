import Foundation
import MachO

/// What validation reads from an arm64 macOS dylib: its install name, the dylibs it loads, its minimum macOS, and its
/// exports; and its UUID, which crash reports name it by. Reads only the header, load commands, and export trie; a
/// universal file is read at its arm64 slice.
struct MachOImage {
    /// LC_ID_DYLIB.
    var installName: String?
    /// LC_UUID.
    var uuid: UUID?
    /// Paths of every dylib load command (load, weak, reexport, lazy, upward).
    var dependencies: [String] = []
    /// From LC_BUILD_VERSION or LC_VERSION_MIN_MACOSX; `nil` if the image has neither.
    var minimumSystem: OperatingSystemVersion?
    private let data: Data
    /// The export trie's byte range in `data`.
    private var exportTrie: Range<Int>?

    private static let dylibCommands: Set<UInt32> = [
        UInt32(LC_LOAD_DYLIB), LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, UInt32(LC_LAZY_LOAD_DYLIB), LC_LOAD_UPWARD_DYLIB,
    ]

    /// - Parameter path: For errors, relative to the bundle.
    init(contentsOf url: URL, path: String) throws(ModuleFormatError) {
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw .invalidBinary(path: path, reason: error.localizedDescription)
        }
        let fail = { (reason: String) in ModuleFormatError.invalidBinary(path: path, reason: reason) }
        guard let slice = Self.arm64Slice(in: data) else { throw fail("no arm64 Mach-O") }
        guard let header = data.load(mach_header_64.self, at: slice), header.magic == MH_MAGIC_64,
              Self.isArm64(header.cputype, header.cpusubtype)
        else { throw fail("not an arm64 Mach-O") }
        guard header.filetype == MH_DYLIB else { throw fail("not a dylib") }

        var offset = slice + MemoryLayout<mach_header_64>.size
        let end = offset + Int(header.sizeofcmds)
        guard end <= data.count else { throw fail("truncated load commands") }
        for _ in 0..<header.ncmds {
            guard let command = data.load(load_command.self, at: offset), command.cmdsize >= 8,
                  offset + Int(command.cmdsize) <= end
            else { throw fail("malformed load commands") }
            try read(command.cmd, at: offset..<offset + Int(command.cmdsize), slice: slice, fail: fail)
            offset += Int(command.cmdsize)
        }
    }

    /// Whether the export trie has `symbol`, a C name with its leading `_`.
    func exports(_ symbol: String) -> Bool {
        guard let trie = exportTrie else { return false }
        let name = Array(symbol.utf8)
        var node = trie.lowerBound
        var matched = 0
        // Each step matches a non-empty edge, so it ends within `name.count` steps.
        while matched < name.count {
            guard let (child, length) = edge(from: node, matching: name[matched...], in: trie) else { return false }
            node = child
            matched += length
        }
        var cursor = node
        return data.uleb128(at: &cursor, in: trie).map { $0 != 0 } ?? false
    }

    /// Reads the load command `kind` in `range`.
    private mutating func read(_ kind: UInt32, at range: Range<Int>, slice: Int, fail: (String) -> ModuleFormatError) throws(ModuleFormatError) {
        switch kind {
        case UInt32(LC_ID_DYLIB):
            guard let name = dylibName(in: range) else { throw fail("malformed LC_ID_DYLIB") }
            installName = name
        case _ where Self.dylibCommands.contains(kind):
            guard let name = dylibName(in: range) else { throw fail("malformed dylib load command") }
            dependencies.append(name)
        case UInt32(LC_UUID):
            guard let command = command(uuid_command.self, in: range) else { throw fail("malformed LC_UUID") }
            uuid = UUID(uuid: command.uuid)
        case UInt32(LC_BUILD_VERSION):
            guard let build = command(build_version_command.self, in: range) else { throw fail("malformed LC_BUILD_VERSION") }
            guard build.platform == UInt32(PLATFORM_MACOS) else { throw fail("not built for macOS") }
            minimumSystem = Self.version(build.minos)
        case UInt32(LC_VERSION_MIN_MACOSX):
            guard let minimum = command(version_min_command.self, in: range) else { throw fail("malformed LC_VERSION_MIN_MACOSX") }
            minimumSystem = Self.version(minimum.version)
        case LC_DYLD_EXPORTS_TRIE:
            guard let trie = command(linkedit_data_command.self, in: range) else { throw fail("malformed export trie") }
            exportTrie = try trieRange(slice: slice, offset: trie.dataoff, size: trie.datasize, fail: fail)
        case LC_DYLD_INFO_ONLY, UInt32(LC_DYLD_INFO):
            guard let info = command(dyld_info_command.self, in: range) else { throw fail("malformed LC_DYLD_INFO") }
            if info.export_size > 0 {
                exportTrie = try trieRange(slice: slice, offset: info.export_off, size: info.export_size, fail: fail)
            }
        default:
            break
        }
    }

    /// The child of the trie node at `node` whose edge `rest` starts with, and the edge's length; `nil` if none.
    private func edge(from node: Int, matching rest: ArraySlice<UInt8>, in trie: Range<Int>) -> (child: Int, length: Int)? {
        var cursor = node
        guard let terminalSize = data.uleb128(at: &cursor, in: trie), terminalSize < trie.count else { return nil }
        cursor += Int(terminalSize)
        guard cursor < trie.upperBound else { return nil }
        let childCount = data[cursor]
        cursor += 1
        for _ in 0..<childCount {
            let edgeStart = cursor
            while cursor < trie.upperBound, data[cursor] != 0 { cursor += 1 }
            guard cursor < trie.upperBound else { return nil }
            let edge = data[edgeStart..<cursor]
            cursor += 1
            guard let child = data.uleb128(at: &cursor, in: trie), child < trie.count else { return nil }
            if !edge.isEmpty, rest.starts(with: edge) { return (trie.lowerBound + Int(child), edge.count) }
        }
        return nil
    }

    /// The offset of the arm64 slice: 0 for a thin file.
    private static func arm64Slice(in data: Data) -> Int? {
        guard let magic = data.load(UInt32.self, at: 0) else { return nil }
        switch UInt32(bigEndian: magic) {
        case FAT_MAGIC:
            guard let header = data.load(fat_header.self, at: 0) else { return nil }
            for index in 0..<Int(UInt32(bigEndian: header.nfat_arch)) {
                let at = MemoryLayout<fat_header>.size + index * MemoryLayout<fat_arch>.size
                guard let arch = data.load(fat_arch.self, at: at) else { return nil }
                if isArm64(cpu_type_t(bigEndian: arch.cputype), cpu_subtype_t(bigEndian: arch.cpusubtype)) {
                    return Int(UInt32(bigEndian: arch.offset))
                }
            }
            return nil
        case FAT_MAGIC_64:
            guard let header = data.load(fat_header.self, at: 0) else { return nil }
            for index in 0..<Int(UInt32(bigEndian: header.nfat_arch)) {
                let at = MemoryLayout<fat_header>.size + index * MemoryLayout<fat_arch_64>.size
                guard let arch = data.load(fat_arch_64.self, at: at) else { return nil }
                if isArm64(cpu_type_t(bigEndian: arch.cputype), cpu_subtype_t(bigEndian: arch.cpusubtype)) {
                    return Int(exactly: UInt64(bigEndian: arch.offset))
                }
            }
            return nil
        default:
            return 0
        }
    }

    /// Plain arm64, which an arm64 process loads; not arm64e.
    private static func isArm64(_ type: cpu_type_t, _ subtype: cpu_subtype_t) -> Bool {
        type == CPU_TYPE_ARM64 && UInt32(bitPattern: subtype) & ~CPU_SUBTYPE_MASK == UInt32(CPU_SUBTYPE_ARM64_ALL)
    }

    /// `xxxx.yy.zz` in nibbles, as load commands encode versions.
    private static func version(_ encoded: UInt32) -> OperatingSystemVersion {
        OperatingSystemVersion(
            majorVersion: Int(encoded >> 16), minorVersion: Int(encoded >> 8 & 0xFF), patchVersion: Int(encoded & 0xFF)
        )
    }

    /// The command struct `T` at the start of `range`; `nil` if the command is shorter.
    private func command<T>(_ type: T.Type, in range: Range<Int>) -> T? {
        range.count >= MemoryLayout<T>.size ? data.load(type, at: range.lowerBound) : nil
    }

    /// The NUL-terminated name of a dylib command in `range`.
    private func dylibName(in range: Range<Int>) -> String? {
        guard let dylib = command(dylib_command.self, in: range) else { return nil }
        let start = range.lowerBound + Int(dylib.dylib.name.offset)
        guard start < range.upperBound, let end = data[start..<range.upperBound].firstIndex(of: 0) else { return nil }
        return String(decoding: data[start..<end], as: UTF8.self)
    }

    private func trieRange(slice: Int, offset: UInt32, size: UInt32, fail: (String) -> ModuleFormatError) throws(ModuleFormatError) -> Range<Int> {
        let start = slice + Int(offset)
        guard start + Int(size) <= data.count else { throw fail("export trie outside the file") }
        return start..<start + Int(size)
    }
}

extension Data {
    /// A `T` at byte `offset`, unaligned; `nil` past the end.
    fileprivate func load<T>(_ type: T.Type, at offset: Int) -> T? {
        guard offset >= 0, offset + MemoryLayout<T>.size <= count else { return nil }
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
    }

    /// An unsigned LEB128 at `cursor` within `range`, advancing `cursor` past it.
    fileprivate func uleb128(at cursor: inout Int, in range: Range<Int>) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while cursor < range.upperBound, shift < 64 {
            let byte = self[cursor]
            cursor += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
