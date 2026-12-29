import Foundation
import PlaybackWorkload

// One iteration of a Playback scenario per process, started by `Iteration.spawn` (docs/benchmark.md#infrastructure).
await exit(Iteration.work(CommandLine.arguments))
