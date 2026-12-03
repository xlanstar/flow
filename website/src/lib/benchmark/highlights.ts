/** Metrics shown at the top of /benchmark, in order. `Launch` reads `History/Launch/`, the rest `History/`. */
export const highlights = [
    {
        target: "Playback",
        test: "play-2160p60-hevc-hdr10",
        metric: "totalCPUPercentX100",
        label: "4K HEVC 10-bit 60p CPU",
    },
    {
        target: "Playback",
        test: "play-2160p60-hevc-hdr10",
        metric: "physFootprintBytes",
        label: "4K HEVC 10-bit 60p 記憶體",
    },
    { target: "Playback", test: "play-1080p24-h264", metric: "totalCPUPercentX100", label: "1080p H.264 24p CPU" },
    { target: "Launch", test: "cold", metric: "firstFrameMicroseconds", label: "4K 冷啟動到首幀" },
    { target: "Size", test: "Flow", metric: "totalBytes", label: "App 大小" },
] as const;
