import Foundation
import PlaybackWorkload

// One iteration of a Playback scenario per process, started by `Iteration.spawn` (docs/benchmark.md#基礎設施).
await exit(Iteration.work(CommandLine.arguments))
