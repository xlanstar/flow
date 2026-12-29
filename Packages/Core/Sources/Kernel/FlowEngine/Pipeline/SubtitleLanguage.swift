import FlowMedia
import Foundation

extension SubtitleSetup {
    /// The track a load plays (docs/architecture/subtitles.md#track-selection): one in the first of `languages` (canonical BCP 47,
    /// as `Locale.preferredLanguages`) any track is in, else the first track flagged default; subtitles are off otherwise.
    static func defaultNumber(in tracks: [Track], languages: [String]) -> Int? {
        var best = (rank: Int.max, number: tracks.firstIndex { $0.isDefault }.map { $0 + 1 })
        guard !languages.isEmpty else { return best.number }
        let wanted = languages.map { (code: $0.languageSubtag, language: Locale.Language(identifier: $0).maximal) }
        for (index, track) in tracks.enumerated() {
            guard let tag = language(of: track) else { continue }
            let code = tag.languageSubtag
            let language = Locale.Language(identifier: tag).maximal
            let namesVariant = code.endIndex != tag.endIndex
            for (order, wanted) in wanted.enumerated() where order * 6 < best.rank && wanted.code == code {
                // A track naming a script or region (zh-TW) must be in the script, and beats one that does not (chi);
                // naming the region too (pt-BR) beats naming another (pt-PT).
                if namesVariant, language.script != wanted.language.script { continue }
                let match = !namesVariant ? 2 : language.region == wanted.language.region ? 0 : 1
                let rank = order * 6 + match * 2 + (track.isDefault ? 0 : 1)
                if rank < best.rank { best = (rank, index + 1) }
                break
            }
        }
        return best.number
    }

    /// The track's language as canonical BCP 47 (`ger` → `de`, `en_US` → `en-US`), with the script and region its title
    /// names when the tag names neither: libavformat reads Matroska's ISO 639-2 language, not its BCP 47 one, so
    /// `zh-Hant` arrives as `chi` titled 繁體中文.
    static func language(of track: Track) -> String? {
        guard let tag = track.language.map(Locale.canonicalLanguageIdentifier) else { return nil }
        guard tag.languageSubtag.endIndex == tag.endIndex, let title = track.title.map(fold) else { return tag }
        // The scripts and regions the language has a locale for, named in English or the language (Brasil, 繁體中文)
        // but not within the language's name (日本 in 日本語).
        let locales = Locale.availableIdentifiers.map(Locale.Language.Components.init(identifier:))
            .filter { $0.languageCode?.identifier == tag }
        let scripts = Set(locales.compactMap(\.script)), regions = Set(locales.compactMap(\.region))
        let displays = ([Locale(identifier: "en")] + locales.filter { $0.region == nil }.map { Locale(languageComponents: $0) })
            .map { ($0, fold($0.localizedString(forLanguageCode: tag) ?? "")) }
        func named(_ name: (Locale) -> String?) -> Bool {
            displays.contains { display, own in name(display).map(fold).map { title.names($0) && !own.contains($0) } ?? false }
        }
        var named = (
            scripts: scripts.filter { script in named { $0.localizedString(forScriptCode: script.identifier) } },
            regions: regions.filter { region in named { $0.localizedString(forRegionCode: region.identifier) } }
        )
        // Tags (zh-TW, pt_BR) and conventions CLDR lacks (CHT, 繁中).
        let words = title.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }.map(String.init(_:))
        for word in words + conventions.filter({ title.names($0.key) }).map(\.value) {
            let components = Locale.Language.Components(identifier: Locale.canonicalLanguageIdentifier(from: word))
            guard components.languageCode?.identifier == tag else { continue }
            if let script = components.script, scripts.contains(script) { named.scripts.insert(script) }
            if let region = components.region, regions.contains(region) { named.regions.insert(region) }
        }
        // Naming two scripts (简繁双语) names none; a region implies its script.
        let implied = named.scripts.union(named.regions.compactMap { Locale.Language(identifier: "\(tag)-\($0.identifier)").script })
        guard implied.count == 1 else { return tag }
        let script = scripts.isEmpty ? nil : implied.first
        let region = named.regions.count == 1 ? named.regions.first : nil
        return ([tag] + [script?.identifier, region?.identifier].compactMap(\.self)).joined(separator: "-")
    }

    /// Fansub names for Chinese scripts.
    private static let conventions = [
        "繁": "zh-Hant", "cht": "zh-Hant", "tc": "zh-Hant", "big5": "zh-Hant", "traditional": "zh-Hant",
        "简": "zh-Hans", "簡": "zh-Hans", "chs": "zh-Hans", "sc": "zh-Hans", "gb": "zh-Hans", "gbk": "zh-Hans",
        "simplified": "zh-Hans",
    ]

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

private extension Locale.Language {
    /// `zh-Hant-TW` of `zh-Hant`: compares regions the tag leaves to its script.
    var maximal: Locale.Language { Locale.Language(identifier: maximalIdentifier) }
}

private extension String {
    /// Whether a folded title has `name` as a word: not within cased letters (Serbia in Serbian); Han, without spaces
    /// between words, anywhere.
    func names(_ name: String) -> Bool {
        var start = startIndex
        while let found = range(of: name, range: start..<endIndex) {
            let before = found.lowerBound > startIndex ? self[index(before: found.lowerBound)] : " "
            let after = found.upperBound < endIndex ? self[found.upperBound] : " "
            if !before.isCased, !after.isCased { return true }
            start = index(after: found.lowerBound)
        }
        return false
    }

    /// `zh` of `zh-Hant-TW`.
    var languageSubtag: Substring { self[..<(utf8.firstIndex(of: UInt8(ascii: "-")) ?? endIndex)] }
}
