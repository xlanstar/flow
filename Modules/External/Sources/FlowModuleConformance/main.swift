import Foundation

// flow-module-conformance (docs/architecture/modules.md#sdk): exits 0 when no scenario failed, 64 for an invalid
// invocation, 1 otherwise.
await exit(runConformance(Array(CommandLine.arguments.dropFirst())))
