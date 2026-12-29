import FlowPlayerAPI

/// Built-in key bindings, parsed with `InputBinding.list(parsing:)`.
enum InputConf {
    /// docs/getting-started.md#keyboard-shortcuts; mostly without modifiers, as in mpv and QuickTime Player.
    static let defaults = """
    SPACE cycle playback.paused
    LEFT  seek -5
    RIGHT seek 5
    ,     frame-step -1
    .     frame-step
    UP    add audio.volume 5
    DOWN  add audio.volume -5
    m     cycle audio.mute
    [     cycle playback.rate down
    ]     cycle playback.rate up
    1     add video.contrast -1
    2     add video.contrast 1
    3     add video.brightness -1
    4     add video.brightness 1
    5     add video.gamma -1
    6     add video.gamma 1
    7     add video.saturation -1
    8     add video.saturation 1
    Meta+k cycle video.rotate
    j     cycle sub.track
    J     cycle sub.track down
    z     add sub.delay -0.1
    Z     add sub.delay 0.1
    F     add sub.scale -0.1
    G     add sub.scale 0.1
    r     add sub.pos -1
    R     add sub.pos 1
    """
}

extension InputBinding {
    /// An input.conf file: one binding per line; an unquoted word starting with `#` begins a comment. A later line for the
    /// same key replaces the earlier one in place (mpv), `KEY ignore` removes it. `invalidLines` are 1-based numbers of
    /// lines that do not parse.
    ///
    /// - Parameter base: Bindings the file adds to and replaces, e.g. the defaults under a user's input.conf.
    static func list(parsing text: String, over base: [InputBinding] = []) -> (bindings: [InputBinding], invalidLines: [Int]) {
        let document = InputConfDocument(parsing: text)
        var bindings = base
        for binding in document.lines.lazy.compactMap(\.binding) {
            if binding.command == InputCommand("ignore") {
                bindings.removeAll { $0.key == binding.key }
            } else {
                bindings.bind(binding)
            }
        }
        return (bindings, document.invalidLines)
    }
}

extension [InputBinding] {
    /// Replaces the binding of the same key in place, else appends: one rule for input.conf and frontend bindings.
    mutating func bind(_ binding: InputBinding) {
        if let existing = firstIndex(where: { $0.key == binding.key }) {
            self[existing] = binding
        } else {
            append(binding)
        }
    }
}
