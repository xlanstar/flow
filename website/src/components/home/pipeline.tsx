import type { MessageDescriptor } from "@lingui/core";
import { msg } from "@lingui/core/macro";
import { Trans, useLingui } from "@lingui/react/macro";
import { cn } from "cn";
import { PauseIcon, PlayIcon } from "lucide-react";
import { type ReactNode, useEffect, useId, useMemo, useRef, useSyncExternalStore } from "react";

import { Button } from "@/components/ui/button";
import type { EngineDefaults } from "@/lib/engine";
import { type FrameType, PipelineSim, type Thread, timing } from "@/lib/pipeline-sim";

import { Choreography, type PacketPose, type SurfaceState, type TokenPose } from "./choreography";
import {
    center,
    cpu,
    decodeLift,
    decoder,
    demuxer,
    display,
    drop,
    end,
    gpu,
    handoff,
    layout,
    lift,
    media,
    meter,
    poolSlots,
    poolTop,
    poolX,
    presenter,
    queueRight,
    queueSlots,
    queueX,
    reorder,
    token,
} from "./pipeline-layout";
import { useReveal } from "./reveal";

/** docs/architecture.md#data-flow, video only. Solid is implemented, outline is planned. */
const stages = [
    { name: "Demuxer", detail: "FFmpeg", lane: "CPU", node: true },
    { name: "PacketQueue", detail: "packets", lane: "CPU", node: false },
    { name: "VideoDecoder", detail: "VideoToolbox", lane: "Media Engine", node: true, marker: 1 },
    { name: "FrameReorder", detail: "POC order", lane: "GPU", node: false },
    { name: "FrameQueue", detail: "IOSurface", lane: "GPU", node: false },
    { name: "DisplayPipeline", detail: "Metal 4", lane: "GPU", node: true, marker: 2 },
    { name: "Presenter", detail: "vsync", lane: "GPU", node: true },
] as const;

const stage = (name: (typeof stages)[number]["name"]) => stages.find((s) => s.name === name)!;

/** Frame Graph nodes not built yet (docs/requirements.md: VID-10, AI-02, AI-04, AI-01), by width of the diagram's chips. */
const planned = [msg`Deinterlace`, msg`Denoise`, msg`Interpolate`, msg`Super resolution`];

export function Marker({ n, className }: { n: number; className?: string }) {
    return (
        <span
            aria-hidden="true"
            className={cn(
                "border-muted-foreground/60 text-muted-foreground inline-flex size-5 shrink-0 items-center justify-center rounded-full border font-mono text-[11px] tabular-nums",
                className,
            )}
        >
            {n}
        </span>
    );
}

/** From xl, the path runs as a simulation with the engine's queue rules; below, a list. */
export function Pipeline({ engine }: { engine: EngineDefaults }) {
    const reveal = useReveal<HTMLElement>();
    return (
        // Steps carries the text for screen readers at every width; the simulation is drawn only.
        <figure {...reveal}>
            <Simulation engine={engine} />
            <Steps />
        </figure>
    );
}

/** Simulated seconds per second on screen: 24p is too fast to follow. */
const slowdown = 8;
/** Where the simulation is prerendered and resumes from: steady, past the first fill. */
const start = 1;
/** Surfaces drawn; the simulation stays below (lib/pipeline-sim.test.ts). */
const tokenCount = poolSlots;
/** Packets drawn at once: a batch on its way to VideoToolbox, and a few waiting for their surfaces. */
const packetsDrawn = 6;
/** Simulated seconds the charts span: ten seconds on screen. */
const span = 10 / slowdown;
const chart = { w: 240, h: 44 };
/** Decode chart scale, in seconds: VideoToolbox's slowest frames, far within the frame time. */
const decodeScale = 0.008;

const ruler = { y: gpu + 58, spacing: 10 };
const { refreshesPerFrame } = timing;
/** Simulated seconds a thread or slot shows as busy after it was, so short bursts still show on screen. */
const linger = 0.004;
const threads: { id: Thread; name: string }[] = [
    { id: "demux", name: "Flow.Demux" },
    { id: "decode", name: "Flow.VideoDecode" },
    { id: "render", name: "Flow.Render" },
];

type Stat =
    | Thread
    | "shown"
    | "dropped"
    | "packetBytes"
    | "pixelBytes"
    | "timecode"
    | "frame"
    | "bitrate"
    | "decodeTime"
    | "gpuTime"
    | "presentLatency";

const readouts: { stat: Stat; label: MessageDescriptor }[] = [
    { stat: "timecode", label: msg`Timecode` },
    { stat: "frame", label: msg`On screen` },
    { stat: "bitrate", label: msg`Bitrate` },
    { stat: "decodeTime", label: msg`Decode time` },
    { stat: "gpuTime", label: msg`GPU` },
    { stat: "presentLatency", label: msg`Present latency` },
];

interface View {
    /** Where the simulation has each surface; the choreography draws them. */
    surfaces: (SurfaceState | undefined)[];
    /** `FrameQueue` depth over the last `span`, a step line. */
    depthPath: string;
    /** VideoToolbox time of each frame decoded over the last `span`, one bar each; keyframes apart. */
    decodePaths: Record<FrameType, string>;
    slots: boolean[];
    /** Packets in PacketQueue. */
    queuedPackets: number;
    /** Ruler offset, so a tall tick (a Render wake) crosses the now line at each wake. */
    ruler: number;
    awake: Record<Thread, boolean>;
    stats: Record<Stat, string>;
}

/** Where the simulation has each surface now, by number. */
function surfaces(sim: PipelineSim): (SurfaceState | undefined)[] {
    const states: (SurfaceState | undefined)[] = Array.from({ length: tokenCount }, () => undefined);
    for (const surface of sim.pool) states[surface - 1] = { place: "pool", frame: 0, order: 0, type: "P", index: 0 };
    for (const f of sim.decoding) if (f.surface) states[f.surface - 1] = { place: "decoding", ...f, index: 0 };
    sim.reorder.forEach((f, index) => {
        if (f.decoded) states[f.surface - 1] = { place: "reorder", ...f, index };
    });
    sim.queue.forEach((f, index) => (states[f.surface - 1] = { place: "queued", ...f, index }));
    if (sim.current) states[sim.current.surface - 1] = { place: "current", ...sim.current, index: 0 };
    return states;
}

function view(sim: PipelineSim, now: number): View {
    const current = sim.current;
    return {
        surfaces: surfaces(sim),
        depthPath: depthPath(sim, now),
        decodePaths: decodePaths(sim, now),
        slots: sim.slots.map((done) => done > now - linger),
        queuedPackets: sim.packets,
        ruler: -((now * timing.fps * refreshesPerFrame) % refreshesPerFrame) * ruler.spacing,
        awake: {
            demux: now - sim.lastAwake.demux < linger,
            decode: now - sim.lastAwake.decode < linger,
            render: now - sim.lastRender < linger,
        },
        stats: {
            demux: String(sim.wakes.demux),
            decode: String(sim.wakes.decode),
            render: String(sim.wakes.render),
            shown: String(sim.shown),
            dropped: String(sim.dropped),
            packetBytes: bytes(sim.packetBytes),
            pixelBytes: bytes(sim.pixelBytes),
            timecode: timecode(current?.frame ?? 0),
            frame: current ? `#${current.frame} · ${current.type} · ${Math.round(current.bytes / 1000)} KB` : "—",
            bitrate: `${(sim.bitrate / 1e6).toFixed(1)} Mb/s`,
            decodeTime: ms(sim.decodes.at(-1)?.latency ?? 0),
            gpuTime: `${Math.round(sim.gpuTime * 1e6)} µs`,
            presentLatency: ms(sim.presentLatency),
        },
    };
}

const chartX = (time: number, now: number) => chart.w - ((now - time) / span) * chart.w;
/** Up to the high water plus what FrameReorder may release past it. */
const depthY = (depth: number, high: number) => chart.h - 2 - (depth / (high + timing.reorderDepth)) * (chart.h - 4);
const decodeY = (seconds: number) => chart.h - Math.min(seconds / decodeScale, 1) * (chart.h - 2);

function depthPath(sim: PipelineSim, now: number): string {
    const from = now - span;
    const high = sim.engine.frameHighWater;
    const before = sim.depths.findLast((d) => d.time <= from) ?? sim.depths[0]!;
    let d = `M0 ${depthY(before.depth, high).toFixed(1)}`;
    for (const { time, depth } of sim.depths) {
        if (time > from) d += `H${chartX(time, now).toFixed(1)}V${depthY(depth, high).toFixed(1)}`;
    }
    return `${d}H${chart.w}`;
}

function decodePaths(sim: PipelineSim, now: number): Record<FrameType, string> {
    const paths: Record<FrameType, string> = { I: "", P: "", B: "" };
    for (const { time, latency, type } of sim.decodes) {
        if (time >= now - span)
            paths[type] += `M${chartX(time, now).toFixed(1)} ${chart.h}V${decodeY(latency).toFixed(1)}`;
    }
    return paths;
}

const ms = (seconds: number) => `${(seconds * 1000).toFixed(1)} ms`;

/** `HH:MM:SS:FF`, non-drop: 24 frames a timecode second at 23.976 fps. */
function timecode(frame: number): string {
    const seconds = Math.floor(frame / 24);
    return [Math.floor(seconds / 3600), Math.floor(seconds / 60) % 60, seconds % 60, frame % 24]
        .map((n) => String(n).padStart(2, "0"))
        .join(":");
}

function bytes(n: number): string {
    return n >= 1e9 ? `${(n / 1e9).toFixed(2)} GB` : `${(n / 1e6).toFixed(1)} MB`;
}

const storageKey = "pipeline-simulation";
const reducedMotion = "(prefers-reduced-motion: reduce)";
/** In memory too, for when storage is unavailable. */
let choice: boolean | undefined;
const listeners = new Set<() => void>();

function readPlaying(): boolean {
    if (choice !== undefined) return choice;
    try {
        const stored = localStorage.getItem(storageKey);
        if (stored) return stored === "playing";
    } catch {}
    return !matchMedia(reducedMotion).matches;
}

function setPlaying(playing: boolean) {
    choice = playing;
    try {
        localStorage.setItem(storageKey, playing ? "playing" : "paused");
    } catch {}
    listeners.forEach((listener) => listener());
}

/** Follows reduced motion as it changes, until the visitor chooses. */
function subscribePlaying(listener: () => void): () => void {
    const query = matchMedia(reducedMotion);
    listeners.add(listener);
    query.addEventListener("change", listener);
    return () => {
        listeners.delete(listener);
        query.removeEventListener("change", listener);
    };
}

/**
 * xl and up: CPU, Media Engine and GPU lanes, the path dropping to each in turn and never climbing back. Numbered IOSurfaces run from the pool
 * through VideoToolbox and FrameQueue to the screen and back, so the pixels are never copied; the queues fill in
 * batches between their water marks, and the ruler shows Render waking once per five refreshes. Prerendered at
 * `start`; plays only on screen, and starts paused under reduced motion.
 */
function Simulation({ engine }: { engine: EngineDefaults }) {
    const { t, i18n } = useLingui();
    const { frameHighWater, frameLowWater } = engine;
    const { refresh } = timing;
    const fullScale = ms(decodeScale);
    const frameTime = ms(1 / timing.fps);
    const root = useRef<HTMLDivElement>(null);
    const player = useRef<Player>(null);
    const id = useId();
    const initial = useMemo(() => {
        const sim = new PipelineSim(engine);
        sim.advance(start);
        const v = view(sim, start);
        return { ...v, tokens: Choreography.initial(layout, v.surfaces) };
    }, [engine]);
    // Undefined until hydrated: without JS nothing moves, so there is no button either.
    const playing = useSyncExternalStore(subscribePlaying, readPlaying, () => undefined);
    useEffect(() => {
        player.current = animate(root.current!, engine);
        return player.current.dispose;
    }, [engine]);
    useEffect(() => {
        if (playing !== undefined) player.current?.play(playing);
    }, [playing]);

    const queueLeft = queueX(queueSlots - 1);
    const branch = { from: center(display), y: gpu + 86, top: gpu + 102 };
    const chips = [
        { x: 598, w: 92 },
        { x: 706, w: 92 },
        { x: 814, w: 92 },
        { x: 922, w: 128 },
    ];
    const nodes = [
        { ...demuxer, y: cpu, ...stage("Demuxer") },
        { ...decoder, y: media, ...stage("VideoDecoder") },
        { ...display, y: gpu, ...stage("DisplayPipeline") },
        { ...presenter, y: gpu, ...stage("Presenter") },
    ];
    const now = center(presenter);
    const mark = (k: number) => queueX(k - 1) - 1;
    return (
        <div ref={root} className="hidden xl:block">
            <svg aria-hidden="true" viewBox={`0 0 1104 ${branch.top + 38}`} className="h-auto w-full">
                <g className="fill-muted-foreground font-mono text-[12px]">
                    <text x={0} y={cpu + 4}>
                        CPU
                    </text>
                    {/* Two lines, clear of the lane guide. */}
                    <text x={0} y={media - 3}>
                        Media
                        <tspan x={0} dy={14}>
                            Engine
                        </tspan>
                    </text>
                    <text x={0} y={gpu + 4}>
                        GPU
                    </text>
                </g>
                <path
                    d={`M60 ${cpu}H1104M60 ${media}H1104M60 ${gpu}H1104`}
                    className="stroke-foreground"
                    strokeOpacity={0.12}
                    strokeDasharray="2 4"
                />
                <path
                    d={`M60 ${cpu}H${drop}V${media}H${handoff}V${gpu}H${queueLeft - 8}M${queueRight + 8} ${gpu}H${end - 12}`}
                    fill="none"
                    className="stroke-foreground"
                    strokeWidth={1.5}
                />
                {nodes.map((n) => (
                    <g key={n.name}>
                        <rect x={n.x} y={n.y - 20} width={n.w} height={40} rx={20} className="fill-foreground" />
                        <text
                            x={center(n)}
                            y={n.y + 5}
                            className="fill-background text-[14px] font-medium [text-anchor:middle]"
                        >
                            {n.name}
                        </text>
                        <text
                            x={center(n)}
                            y={n.y + 44}
                            className="fill-muted-foreground font-mono text-[12px] [text-anchor:middle]"
                        >
                            {n.name === "Presenter" ? `vsync ${timing.refresh} Hz` : n.detail}
                        </text>
                    </g>
                ))}
                {/* Pulses as each frame reaches the screen. */}
                <circle
                    data-end
                    cx={end}
                    cy={gpu}
                    r={12}
                    className="fill-signal origin-center [transform-box:fill-box]"
                />

                {/* PacketQueue: a level up to the readahead, with the low water. */}
                <rect x={meter.x} y={cpu - 5} width={meter.w} height={10} rx={5} className="fill-foreground/10" />
                <rect
                    data-meter
                    x={meter.x}
                    y={cpu - 5}
                    height={10}
                    rx={5}
                    className="fill-foreground"
                    style={{ width: (meter.w * initial.queuedPackets) / engine.packetReadahead }}
                />
                <path
                    d={`M${meter.x + (meter.w * engine.packetLowWater) / engine.packetReadahead} ${cpu - 9}v18`}
                    className="stroke-muted-foreground"
                />
                <text
                    x={center(meter)}
                    y={cpu + 44}
                    className="fill-muted-foreground font-mono text-[12px] [text-anchor:middle]"
                >
                    PacketQueue
                    {/* On its own line, clear of the drop. */}
                    <tspan x={center(meter)} dy={16}>
                        <tspan data-packets>{initial.queuedPackets}</tspan>/{engine.packetReadahead}
                    </tspan>
                </text>

                {/* FrameQueue: the slots in use, with the high and low water counted from the head. */}
                {Array.from({ length: queueSlots }, (_, k) => (
                    <rect
                        key={k}
                        x={queueX(k)}
                        y={gpu - token.h / 2}
                        width={token.w}
                        height={token.h}
                        rx={3}
                        className="fill-foreground/8"
                    />
                ))}
                {[engine.frameHighWater, engine.frameLowWater].map((k) => (
                    <g key={k} className="fill-muted-foreground stroke-muted-foreground">
                        <path d={`M${mark(k)} ${gpu - 16}v32`} strokeOpacity={0.6} />
                        <text
                            x={mark(k)}
                            y={gpu - 21}
                            stroke="none"
                            className="font-mono text-[11px] [text-anchor:middle]"
                        >
                            {k}
                        </text>
                    </g>
                ))}
                <text
                    x={(queueLeft + queueRight) / 2}
                    y={gpu + 44}
                    className="fill-muted-foreground font-mono text-[12px] [text-anchor:middle]"
                >
                    {t`FrameQueue · water marks ${frameHighWater}/${frameLowWater}`}
                </text>

                {/* FrameReorder: decoded frames wait here, in display order, until no later packet can come before them. */}
                <rect
                    x={reorder.x}
                    y={lift - 4}
                    width={reorder.right - reorder.x}
                    height={token.h + 8}
                    rx={6}
                    className="fill-foreground/5"
                />
                <g className="fill-muted-foreground text-[11px]">
                    <text x={poolX(0)} y={decodeLift - 8}>
                        <Trans>Decoding</Trans>
                    </text>
                    <text x={reorder.x} y={lift - 8} className="font-mono">
                        FrameReorder · POC
                    </text>
                    <text x={center(display) - token.w / 2} y={lift - 8}>
                        <Trans>On screen</Trans>
                    </text>
                    <text x={poolX(0)} y={poolTop + token.h + 13} className="font-mono">
                        CVPixelBufferPool
                    </text>
                </g>
                {/* GPU slots: a frame holds one until the GPU completes. */}
                {initial.slots.map((busy, i) => (
                    <rect
                        key={i}
                        data-slot
                        data-busy={busy}
                        x={center(display) + 12 + i * 9}
                        y={lift + token.h / 2 - 3}
                        width={6}
                        height={6}
                        rx={1}
                        className="fill-foreground opacity-15 transition-opacity duration-300 data-[busy=true]:opacity-100 data-[busy=true]:duration-0 motion-reduce:transition-none"
                    />
                ))}

                {/* Refreshes pass the now line; the tall ones are Render's wakes. */}
                <clipPath id={`${id}-ruler`}>
                    <rect x={presenter.x} y={ruler.y - 2} width={presenter.w} height={18} />
                </clipPath>
                <g clipPath={`url(#${id}-ruler)`} className="stroke-muted-foreground">
                    <g data-ruler style={{ transform: `translateX(${initial.ruler}px)` }}>
                        {Array.from({ length: 16 }, (_, i) => i - 5).map((j) => (
                            <path
                                key={j}
                                d={`M${now + j * ruler.spacing} ${ruler.y}v${j % refreshesPerFrame === 0 ? 12 : 6}`}
                            />
                        ))}
                    </g>
                </g>
                <path d={`M${now} ${ruler.y - 3}v18`} className="stroke-foreground" strokeWidth={1.5} />

                {/* After the nodes, so a surface passes over them; moved by the choreography, frame by frame. */}
                {initial.tokens.map((pose, i) => (
                    <g key={i} data-surface style={tokenStyle(pose)}>
                        <rect width={token.w} height={token.h} rx={3} className="fill-foreground" />
                        {/* The frame's display number and type, from the packet decoded into it; empty while empty. */}
                        <text
                            data-number
                            x={token.w / 2}
                            y={11}
                            className="fill-background font-mono text-[9px] [text-anchor:middle]"
                        >
                            {pose.number}
                        </text>
                        <text
                            data-label
                            x={token.w / 2}
                            y={20}
                            className="fill-background font-mono text-[8px] [text-anchor:middle]"
                        >
                            {pose.label}
                        </text>
                    </g>
                ))}
                {/* Over the surfaces, so a packet shrinks into its own. Prerendered hidden: none is on its way. */}
                {Array.from({ length: packetsDrawn }, (_, i) => (
                    <g key={i} data-packet style={{ opacity: 0 }}>
                        <rect width={packet.w} height={packet.h} rx={2} className="fill-foreground stroke-background" />
                        {/* Type and display number: packets come in decode order, so the numbers jump. */}
                        <text
                            x={packet.w / 2}
                            y={9}
                            className="fill-background font-mono text-[8px] [text-anchor:middle]"
                        />
                    </g>
                ))}

                <g fill="none" className="stroke-muted-foreground" strokeDasharray="4 3">
                    <path d={`M${branch.from} ${gpu + 56}V${branch.y}`} />
                    <path d={`M${chips[0]!.x + chips[0]!.w / 2} ${branch.y}H${chips[3]!.x + chips[3]!.w / 2}`} />
                    {chips.map((c) => (
                        <path key={c.x} d={`M${c.x + c.w / 2} ${branch.y}V${branch.top}`} />
                    ))}
                </g>
                {chips.map((c, i) => (
                    <g key={c.x}>
                        <rect
                            x={c.x + 0.5}
                            y={branch.top + 0.5}
                            width={c.w - 1}
                            height={31}
                            rx={15.5}
                            fill="none"
                            className="stroke-foreground"
                            strokeOpacity={0.5}
                        />
                        <text
                            x={c.x + c.w / 2}
                            y={branch.top + 21}
                            className="fill-foreground text-[13px] [text-anchor:middle]"
                        >
                            {i18n._(planned[i]!)}
                        </text>
                    </g>
                ))}
                <text x={chips[0]!.x} y={branch.y - 10} className="fill-muted-foreground font-mono text-[12px]">
                    Frame Graph
                </text>
                <SvgMarker x={drop} y={(cpu + media) / 2} n={1} />
                <SvgMarker x={display.x + 20} y={lift + 10} n={2} />
                <SvgMarker x={chips[0]!.x - 26} y={branch.top + 16} n={3} />
            </svg>
            <div
                aria-hidden="true"
                className="text-muted-foreground mt-6 flex flex-col gap-2 font-mono text-xs tabular-nums"
            >
                <div className="mb-4 grid grid-cols-[auto_auto_1fr] items-end gap-x-12">
                    <Chart label={t`FrameQueue depth`} note={t`water marks ${frameHighWater}/${frameLowWater}`}>
                        {[engine.frameHighWater, engine.frameLowWater].map((k) => (
                            <path
                                key={k}
                                d={`M0 ${depthY(k, engine.frameHighWater)}H${chart.w}`}
                                className="stroke-muted-foreground"
                                strokeOpacity={0.5}
                                strokeDasharray="2 3"
                            />
                        ))}
                        <path
                            data-depth
                            d={initial.depthPath}
                            fill="none"
                            strokeWidth={1.5}
                            strokeLinejoin="round"
                            className="stroke-foreground"
                        />
                    </Chart>
                    <Chart
                        label={t`Decode time (I/P/B, dark to light)`}
                        note={t`scale ${fullScale}, frame ${frameTime}`}
                    >
                        {(["B", "P", "I"] as const).map((type) => (
                            <path
                                key={type}
                                data-decode={type}
                                d={initial.decodePaths[type]}
                                strokeWidth={3}
                                className={
                                    { I: "stroke-foreground", P: "stroke-foreground/50", B: "stroke-foreground/25" }[
                                        type
                                    ]
                                }
                            />
                        ))}
                    </Chart>
                    <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-0.5 self-center whitespace-nowrap">
                        {readouts.map(({ stat, label }) => (
                            <div key={stat} className="contents">
                                <dt>{i18n._(label)}</dt>
                                <dd data-stat={stat} className="text-foreground">
                                    {initial.stats[stat]}
                                </dd>
                            </div>
                        ))}
                    </dl>
                </div>
                <p className="flex flex-wrap gap-x-6 gap-y-1">
                    {threads.map((thread) => (
                        <span key={thread.id} className="flex items-center gap-2">
                            <span
                                data-thread={thread.id}
                                data-awake={initial.awake[thread.id]}
                                className="bg-foreground/20 data-[awake=true]:bg-foreground size-1.5 rounded-full transition-colors duration-300 data-[awake=true]:duration-0 motion-reduce:transition-none"
                            />
                            <span>
                                <Trans>
                                    {thread.name} wakes <span data-stat={thread.id}>{initial.stats[thread.id]}</span>
                                </Trans>
                            </span>
                        </span>
                    ))}
                </p>
                <p className="flex flex-wrap gap-x-6 gap-y-1">
                    <span>
                        <Trans>
                            Frames shown <span data-stat="shown">{initial.stats.shown}</span> · dropped{" "}
                            <span data-stat="dropped">{initial.stats.dropped}</span>
                        </Trans>
                    </span>
                    <span>
                        <Trans>
                            Packets through the CPU <span data-stat="packetBytes">{initial.stats.packetBytes}</span>
                        </Trans>
                    </span>
                    <span>
                        <Trans>
                            Pixels kept in IOSurfaces <span data-stat="pixelBytes">{initial.stats.pixelBytes}</span>
                        </Trans>
                    </span>
                    <span>
                        <Trans>Pixels copied 0 B</Trans>
                    </span>
                </p>
            </div>
            <div className="text-muted-foreground mt-2 flex items-center gap-2 text-xs">
                <p>
                    <Trans>
                        Simulation: 1080p 23.976p H.264 on a {refresh} Hz display, slowed down {slowdown} times. The
                        timings were measured on an M4 Max; the queue limits come from EngineConfiguration.
                    </Trans>
                </p>
                {playing !== undefined && (
                    <Button
                        variant="ghost"
                        size="icon-sm"
                        aria-label={playing ? t`Pause simulation` : t`Play simulation`}
                        onClick={() => setPlaying(!playing)}
                    >
                        {playing ? <PauseIcon /> : <PlayIcon />}
                    </Button>
                )}
            </div>
        </div>
    );
}

/** A small chart under the diagram; time runs right to left, ten seconds on screen. */
function Chart({ label, note, children }: { label: string; note: string; children: ReactNode }) {
    return (
        <div className="flex flex-col gap-2">
            <span className="flex justify-between gap-4">
                <span>{label}</span>
                <span>{note}</span>
            </span>
            <svg viewBox={`0 0 ${chart.w} ${chart.h}`} width={chart.w} height={chart.h} className="overflow-visible">
                <path d={`M0 ${chart.h}H${chart.w}`} className="stroke-border" />
                {children}
            </svg>
        </div>
    );
}

const tokenStyle = (pose: TokenPose) => ({
    transform: `translate(${pose.x}px, ${pose.y}px)`,
    opacity: String(pose.opacity),
});

const packet = { w: 20, h: 12 };

/** Scaled about its centre, as it shrinks into its surface. */
const packetStyle = (pose: PacketPose) => ({
    transform: `translate(${pose.x}px, ${pose.y}px) scale(${pose.scale}) translate(${-packet.w / 2}px, ${-packet.h / 2}px)`,
    opacity: String(pose.opacity),
});

type Player = { play: (on: boolean) => void; dispose: () => void };

/** Advances the simulation at the display's refresh rate while on screen and playing; writes the DOM directly. */
function animate(root: HTMLElement, engine: EngineDefaults): Player {
    const sim = new PipelineSim(engine);
    sim.advance(start);
    const svg = root.querySelector("svg")!;
    const tokens = [...root.querySelectorAll<SVGGElement>("[data-surface]")];
    const labels = tokens.map((t) => t.querySelector<SVGTextElement>("[data-label]")!);
    const numbers = tokens.map((t) => t.querySelector<SVGTextElement>("[data-number]")!);
    const choreography = new Choreography(layout, surfaces(sim), sim.lastSeq);
    const reduced = matchMedia(reducedMotion);
    const slots = [...root.querySelectorAll<SVGRectElement>("[data-slot]")];
    const meterFill = root.querySelector<SVGRectElement>("[data-meter]")!;
    const packets = root.querySelector<SVGTSpanElement>("[data-packets]")!;
    const rulerTicks = root.querySelector<SVGGElement>("[data-ruler]")!;
    const dots = [...root.querySelectorAll<HTMLElement>("[data-thread]")];
    const stats = [...root.querySelectorAll<HTMLElement>("[data-stat]")];
    const packetElements = [...root.querySelectorAll<SVGGElement>("[data-packet]")];
    const depth = root.querySelector<SVGPathElement>("[data-depth]")!;
    const decodeBars = [...root.querySelectorAll<SVGPathElement>("[data-decode]")];
    const endDot = root.querySelector<SVGCircleElement>("[data-end]")!;
    let shown = sim.shown;
    let now = start;
    /** Milliseconds of motion, stopped while paused, so nothing jumps on resume. */
    let clock = 0;
    let frame = 0;
    let last: number | undefined;
    let visible = false;
    let playing = false;

    const setText = (element: Element, text: string) => {
        // Text costs a layout; most frames change none.
        if (element.textContent !== text) element.textContent = text;
    };
    const paint = (v: View) => {
        const poses = choreography.update(sim.events, v.surfaces, clock, reduced.matches);
        poses.tokens.forEach((pose, i) => {
            Object.assign(tokens[i]!.style, tokenStyle(pose));
            setText(labels[i]!, pose.label);
            setText(numbers[i]!, pose.number);
        });
        packetElements.forEach((element, i) => {
            const pose = poses.packets[i];
            Object.assign(element.style, pose ? packetStyle(pose) : { opacity: "0" });
            if (pose) setText(element.lastElementChild!, `${pose.type}${pose.number}`);
        });
        slots.forEach((slot, i) => slot.setAttribute("data-busy", String(v.slots[i])));
        meterFill.style.width = `${(meter.w * v.queuedPackets) / engine.packetReadahead}px`;
        setText(packets, String(v.queuedPackets));
        depth.setAttribute("d", v.depthPath);
        decodeBars.forEach((bars) => bars.setAttribute("d", v.decodePaths[bars.dataset.decode as FrameType]));
        rulerTicks.style.transform = `translateX(${v.ruler}px)`;
        dots.forEach((dot) => (dot.dataset.awake = String(v.awake[dot.dataset.thread as Thread])));
        stats.forEach((stat) => setText(stat, v.stats[stat.dataset.stat as Stat]));
    };
    const render = (time: number) => {
        // Capped, so a long frame does not jump the simulation.
        const elapsed = Math.min(time - (last ?? time), 100);
        last = time;
        clock += elapsed;
        now += elapsed / 1000 / slowdown;
        sim.advance(now);
        paint(view(sim, now));
        if (sim.shown !== shown) {
            shown = sim.shown;
            endDot.animate([{ transform: "scale(1)" }, { transform: "scale(1.3)" }, { transform: "scale(1)" }], {
                duration: 240,
                easing: "ease-out",
            });
        }
        frame = requestAnimationFrame(render);
    };
    // Paused or off screen (including below xl, where the diagram is hidden), nothing runs.
    const update = () => {
        if (visible && playing) {
            frame ||= requestAnimationFrame(render);
        } else {
            cancelAnimationFrame(frame);
            frame = 0;
            last = undefined;
        }
    };
    const observer = new IntersectionObserver(([entry]) => {
        visible = entry!.isIntersecting;
        update();
    });
    observer.observe(svg);
    return {
        play: (on) => {
            playing = on;
            update();
        },
        dispose: () => {
            observer.disconnect();
            cancelAnimationFrame(frame);
        },
    };
}

function SvgMarker({ x, y, n }: { x: number; y: number; n: number }) {
    return (
        <g>
            <circle cx={x} cy={y} r={10} className="fill-background stroke-muted-foreground" strokeOpacity={0.6} />
            <text x={x} y={y + 4} className="fill-muted-foreground font-mono text-[11px] [text-anchor:middle]">
                {n}
            </text>
        </g>
    );
}

/** Below xl: the same path, top to bottom; from xl, only for screen readers. */
function Steps() {
    const { i18n } = useLingui();
    return (
        <ol className="relative flex flex-col gap-5 xl:sr-only">
            <span
                aria-hidden="true"
                className="bg-foreground reveal:animate-reveal-grow-y absolute top-2 bottom-2 left-[5px] w-px origin-top"
            />
            {stages.map((s, i) => {
                const last = i === stages.length - 1;
                return (
                    <li key={s.name} className="relative flex flex-col gap-3 ps-8">
                        <span className="flex items-center gap-4">
                            <span
                                aria-hidden="true"
                                className={cn(
                                    "absolute top-1 left-0 size-[11px] rounded-full border-[1.5px]",
                                    last
                                        ? "bg-signal border-signal reveal:animate-reveal-pop"
                                        : s.node
                                          ? "bg-foreground border-foreground"
                                          : "bg-background border-foreground",
                                )}
                            />
                            <span className="flex min-w-0 flex-1 flex-wrap items-baseline gap-x-2">
                                <span className="text-sm font-medium">{s.name}</span>
                                <span className="text-muted-foreground font-mono text-xs">{s.detail}</span>
                            </span>
                            {"marker" in s && <Marker n={s.marker} />}
                            <span className="text-muted-foreground w-24 shrink-0 text-end font-mono text-xs">
                                {s.lane}
                            </span>
                        </span>
                        {s.name === "DisplayPipeline" && (
                            <span className="flex flex-wrap items-center gap-2">
                                <Marker n={3} />
                                <span className="text-muted-foreground font-mono text-xs">Frame Graph</span>
                                {planned.map((name) => (
                                    <span
                                        key={name.id}
                                        className="border-foreground/50 rounded-full border px-2.5 py-0.5 text-xs"
                                    >
                                        {i18n._(name)}
                                        <span className="sr-only">
                                            {" "}
                                            <Trans>(planned)</Trans>
                                        </span>
                                    </span>
                                ))}
                            </span>
                        )}
                    </li>
                );
            })}
        </ol>
    );
}
