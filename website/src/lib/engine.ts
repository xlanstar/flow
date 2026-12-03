/** Engine defaults the home page's pipeline simulation runs with; read from the Swift sources at build time. */
export interface EngineDefaults {
    frameHighWater: number;
    frameLowWater: number;
    packetReadahead: number;
    packetLowWater: number;
    /** `FrameSubmitter.maxFramesInFlight`: frames on the GPU at once. */
    maxFramesInFlight: number;
}

/** The Swift files, relative to the repo root. */
export const engineSources = {
    configuration: "Packages/Core/Sources/Kernel/FlowEngine/EngineConfiguration.swift",
    submitter: "Modules/Metal/Sources/FlowMetal/FrameSubmitter.swift",
};

/** Throws when a default is missing or not an integer, so the site never shows stale numbers. */
export function parseEngineDefaults(configuration: string, submitter: string): EngineDefaults {
    const read = (source: string, file: string, declaration: string) => {
        const match = new RegExp(`\\b${declaration} = (\\d+)\\s*$`, "m").exec(source);
        if (!match) throw new Error(`${file} has no \`${declaration} = <integer>\``);
        return Number(match[1]);
    };
    const engine = (name: string) => read(configuration, engineSources.configuration, `public var ${name}`);
    return {
        frameHighWater: engine("videoFrameHighWater"),
        frameLowWater: engine("videoFrameLowWater"),
        packetReadahead: engine("packetReadahead"),
        packetLowWater: engine("packetLowWater"),
        maxFramesInFlight: read(submitter, engineSources.submitter, "static let maxFramesInFlight"),
    };
}
