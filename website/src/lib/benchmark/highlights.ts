import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";

import { type Result, resultKey } from "./schema";

/** Metrics shown at the top of /benchmark, in order. `Launch` reads `History/Launch/`, the rest `History/`. */
export const highlights = [
    {
        target: "Playback",
        test: "play-2160p60-hevc-hdr10",
        metric: "totalCPUPercentX100",
        label: msg`4K HEVC 10-bit 60p CPU`,
    },
    {
        target: "Playback",
        test: "play-2160p60-hevc-hdr10",
        metric: "physFootprintBytes",
        label: msg`4K HEVC 10-bit 60p memory`,
    },
    { target: "Playback", test: "play-1080p24-h264", metric: "totalCPUPercentX100", label: msg`1080p H.264 24p CPU` },
    { target: "Launch", test: "cold", metric: "firstFrameMicroseconds", label: msg`4K cold launch to first frame` },
    { target: "Size", test: "Flow", metric: "totalBytes", label: msg`App size` },
] as const;

/** The label of a highlight; the page looks it up, as a server function cannot return a message. */
export function highlightLabel(highlight: Pick<Result, "target" | "test" | "metric">): MessageDescriptor {
    const key = resultKey(highlight);
    return highlights.find((h) => resultKey(h) === key)!.label;
}
