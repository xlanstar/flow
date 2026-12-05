import FlowMedia
import FlowPlayerAPI
import SwiftUI

// How a key binding's command appears in the menus; the bindings themselves come from the player.
extension InputCommand {
    /// Menu title for the built-in commands; others show the command line, which is never translated.
    func title(isPaused: Bool) -> LocalizedStringResource {
        if let seek = arguments(of: .seek), case .relative(let offset) = seek.target {
            let seconds = abs(offset.seconds)
            return offset < .zero ? .flowUI("Back \(seconds, format: .number) Seconds") : .flowUI("Forward \(seconds, format: .number) Seconds")
        }
        if let step = arguments(of: .frameStep) { return step.frames < 0 ? .flowUI("Previous Frame") : .flowUI("Next Frame") }
        if arguments.isEmpty {
            switch name {
            case CommandKey<Void>.playlistPrev.name: return .flowUI("Previous File")
            case CommandKey<Void>.playlistNext.name: return .flowUI("Next File")
            default: break
            }
        }
        if let add = arguments(of: .add) {
            let down = add.amount < 0
            switch add.property {
            case PropertyKey<Double>.audioVolume.name: return down ? .flowUI("Volume Down") : .flowUI("Volume Up")
            case PropertyKey<Int>.videoContrast.name: return down ? .flowUI("Decrease Contrast") : .flowUI("Increase Contrast")
            case PropertyKey<Int>.videoBrightness.name: return down ? .flowUI("Decrease Brightness") : .flowUI("Increase Brightness")
            case PropertyKey<Int>.videoGamma.name: return down ? .flowUI("Decrease Gamma") : .flowUI("Increase Gamma")
            case PropertyKey<Int>.videoSaturation.name: return down ? .flowUI("Decrease Saturation") : .flowUI("Increase Saturation")
            case PropertyKey<Double>.subDelay.name: return down ? .flowUI("Decrease Subtitle Delay") : .flowUI("Increase Subtitle Delay")
            case PropertyKey<Double>.subScale.name: return down ? .flowUI("Smaller Subtitles") : .flowUI("Larger Subtitles")
            case PropertyKey<Int>.subPos.name: return down ? .flowUI("Move Subtitles Up") : .flowUI("Move Subtitles Down")
            default: break
            }
        }
        if let cycle = arguments(of: .cycle) {
            switch cycle.property {
            case PropertyKey<Bool>.playbackPaused.name: return isPaused ? .flowUI("Play") : .flowUI("Pause")
            case PropertyKey<Bool>.audioMute.name: return .flowUI("Mute")
            case PropertyKey<Bool>.windowFullScreen.name: return .flowUI("Toggle Full Screen")
            case PropertyKey<Bool>.windowStatistics.name: return .flowUI("Toggle Statistics")
            case PropertyKey<Double>.playbackRate.name: return cycle.direction == .down ? .flowUI("Slower") : .flowUI("Faster")
            case PropertyKey<Int?>.subTrack.name:
                return cycle.direction == .down ? .flowUI("Previous Subtitle Track") : .flowUI("Next Subtitle Track")
            default: break
            }
        }
        return LocalizedStringResource(String.LocalizationValue(description))
    }

    /// `seek` or a backward `frame-step`: unavailable in unseekable media (`playback.seekable`).
    var changesPosition: Bool {
        arguments(of: .seek) != nil || (arguments(of: .frameStep)?.frames ?? 0) < 0
    }

    /// Changes only `window.*` properties: listed in the View menu and available without media.
    var isWindowCommand: Bool { changedProperty?.hasPrefix("window.") ?? false }

    /// Changes a `video.*` property: listed in the Video menu.
    var isVideoCommand: Bool { changedProperty?.hasPrefix("video.") ?? false }

    /// Changes a `sub.*` property: listed in the Subtitles menu, after the track picker.
    var isSubtitleCommand: Bool { changedProperty?.hasPrefix("sub.") ?? false }

    /// Listed in the Playback menu: neither a window, video, nor subtitle command.
    var isPlaybackCommand: Bool { !isWindowCommand && !isVideoCommand && !isSubtitleCommand }

    /// Adjacent menu items with different groups get a divider: the property's category (`audio`), else the command up
    /// to its first `-` (`playlist`).
    var menuGroup: String {
        guard let property = changedProperty else { return String(name.prefix { $0 != "-" }) }
        return String(property.prefix { $0 != "." })
    }
}

extension KeyboardShortcut {
    /// The binding's key as a menu key equivalent.
    init(_ chord: KeyChord) {
        let key: KeyEquivalent = switch chord.key {
        case "SPACE": .space
        case "ENTER": .return
        case "ESC": .escape
        case "TAB": .tab
        case "BS": .delete
        case "DEL": .deleteForward
        case "LEFT": .leftArrow
        case "RIGHT": .rightArrow
        case "UP": .upArrow
        case "DOWN": .downArrow
        case "HOME": .home
        case "END": .end
        case "PGUP": .pageUp
        case "PGDWN": .pageDown
        default: KeyEquivalent(chord.key.lowercased().first ?? " ")
        }
        var modifiers = EventModifiers()
        // An uppercase letter is its key with Shift, as in `KeyChord.label`; a menu would otherwise match it differently.
        if let character = chord.key.first, chord.key.count == 1, character.isLetter, character.isUppercase {
            modifiers.insert(.shift)
        }
        if chord.control { modifiers.insert(.control) }
        if chord.alt { modifiers.insert(.option) }
        if chord.shift { modifiers.insert(.shift) }
        if chord.meta { modifiers.insert(.command) }
        self.init(key, modifiers: modifiers)
    }
}
