/// Seek precision.
public enum SeekMode: String, Sendable, Hashable {
    /// Land on the keyframe at or before the target; fast, for scrubbing.
    case keyframe
    /// Decode from the previous keyframe and show the frame at the target.
    case exact
}
