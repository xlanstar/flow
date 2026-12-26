import FlowPlayerAPI

/// How the Processing page and the statistics OSD read the nodes of a list's entries.
extension PlayerStatistics {
    /// The entries of `render.display-nodes` that change the picture. Those working, a node of theirs left out is a step
    /// this video does not need, such as an upscaler's second doubling.
    var runningDisplayEntries: [Int] {
        nodes.compactMap { node in
            guard node.changesPicture, case .display(_, let entry) = node.position else { return nil }
            return entry
        }
    }
}

extension PlayerStatistics.NodeStatus {
    /// The user turned its entry off.
    var isTurnedOff: Bool {
        skippedReason == Self.bypassedByUser
    }

    /// Left out other than by the user.
    var isLeftOut: Bool {
        skippedReason != nil && !isTurnedOff
    }

    /// It runs and writes the picture, not only a texture for others: a shader whose last pass is left out shows nothing.
    var changesPicture: Bool {
        pass != nil && !savesTexture
    }

    /// Mean GPU time of its pass over the frames measured since the plan was built; `nil` before one.
    var gpuTimePerFrame: Duration? {
        gpuFrames > 0 ? .nanoseconds(gpuTime / gpuFrames) : nil
    }
}
