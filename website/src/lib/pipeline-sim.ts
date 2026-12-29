import type { EngineDefaults } from "./engine";

/**
 * 1080p 23.976p H.264 on the 120 Hz built-in display of an M4 Max; the queue rules and limits come from the engine.
 * Content follows the benchmark's `bench-1080p24-h264.mp4` (x264, 8 Mb/s, two B frames). Timings were measured on that
 * machine: VideoToolbox with `VTVideoDecoder`'s session settings, decoding in the engine's bursts; GPU time and
 * presentation latency from Flow's statistics while playing on screen; demux from the `play-1080p24-h264` benchmark.
 */
export const timing = {
    fps: 24000 / 1001,
    /** The display's maximum; `FramePacing` runs it at 5 refreshes a frame (docs/architecture/engine.md#clock-and-av-sync). */
    refresh: 120,
    refreshesPerFrame: 5,
    /** Simulation step, in seconds. */
    step: 0.00025,
    /** Of one decoded surface: 1920×1080 NV12 in an IOSurface (`decodedSurfaceBytes ÷ decodedSurfaces`). */
    frameBytes: 3_136_384,
    /** Keyframe interval within a scene, in frames (x264 `-g 240`). */
    gop: 240,
    /** Frames per mini-GOP: an anchor (I or P) and the two B frames before it. */
    miniGop: 3,
    /**
     * `FrameReorder`'s reorder depth, from the SPS (`max_num_reorder_frames`): B1 and B2 follow P3 in decode order but
     * precede it in display order.
     */
    reorderDepth: 2,
    /** History kept for the charts, in seconds. */
    history: 2,
};

/** Uniform in [0, 1) from integers. Integer math only: prerender (JSC) and the browser (V8) must agree to the bit. */
function random(n: number, salt: number): number {
    let h = Math.imul(n ^ Math.imul(salt + 1, 0x9e37_79b1), 0x85eb_ca6b);
    h ^= h >>> 13;
    h = Math.imul(h, 0xc2b2_ae35);
    h ^= h >>> 16;
    return (h >>> 0) / 2 ** 32;
}

export type FrameType = "I" | "P" | "B";

export interface Frame {
    /** IOSurface number, from 1; the same surface carries the frame from decoder to display. */
    surface: number;
    /** Display index, the POC here; its PTS is `frame / fps`. */
    frame: number;
    /** Decode index: the order packets come from the demuxer and go to VideoToolbox. */
    order: number;
    /** Starts at each I frame (an IDR or IRAP), where POC may restart; frames of an earlier epoch are complete. */
    epoch: number;
    type: FrameType;
    bytes: number;
}

interface Scene {
    start: number;
    /** Bitrate relative to 8 Mb/s. */
    complexity: number;
}

export type Thread = "demux" | "decode" | "render";

export type Place = "pool" | "decoding" | "reorder" | "queued" | "current";

/** Numbered from 1 in order, so a reader can replay every change since the last it saw. */
export type PipelineEvent = { seq: number } & (
    | { kind: "submit"; frame: number; order: number; type: FrameType }
    /** `index` is the FrameQueue slot for `queued`, and the `FrameReorder` slot (first out at 0) for `reorder`. */
    | { kind: "surface"; surface: number; place: Place; frame: number; order: number; type: FrameType; index: number }
);

/**
 * The video path of docs/architecture/engine.md#batched-wakeups and #clock-and-av-sync: Demux fills `PacketQueue` to the readahead
 * and sleeps until it drains to the low water; Video decode does the same for `FrameQueue`, counting frames inside
 * VideoToolbox; Render wakes once per frame (24p on 120 Hz is 5:5 pacing), takes the latest frame due, and holds it on
 * a GPU slot. Surfaces return to the pool when the next frame replaces them, never copied.
 *
 * The content varies like a real file: scenes of different bitrate and a keyframe at each cut and every `gop` frames.
 * VideoToolbox pipelines: frames overlap inside it, each out about 1–2 ms after its submit (6 ms for a keyframe), in
 * decode order.
 *
 * Packets come in decode order, as x264 writes two B frames: I0 P3 B1 B2 P6 B4 B5. VideoToolbox outputs in decode order, so
 * `FrameReorder` (docs/architecture/engine.md#decoding, `FlowVideoToolbox`) holds frames in display order and pushes the
 * first once it is decoded and either of an earlier epoch or more than `reorderDepth` frames wait (the DPB's bumping).
 * Held frames are not in flight: the decoder may take more packets meanwhile.
 */
export class PipelineSim {
    /** Seconds since start. */
    time = 0;
    packets = 0;
    readonly awake: Record<Exclude<Thread, "render">, boolean> = { demux: true, decode: false };
    readonly wakes: Record<Thread, number> = { demux: 0, decode: 0, render: 0 };
    /** The last step each producer was awake, for drawing bursts shorter than a display frame. */
    readonly lastAwake: Record<Exclude<Thread, "render">, number> = { demux: -Infinity, decode: -Infinity };
    /**
     * Inside VideoToolbox, in decode order; one decodes at a time, from `startAt`, when it takes a surface from the pool
     * (0 until then).
     */
    readonly decoding: (Frame & { submitAt: number; startAt: number; doneAt: number })[] = [];
    /** `FrameReorder`'s slots in display order, decoded or not: every frame announced and not yet pushed. */
    readonly reorder: (Frame & { decoded: boolean })[] = [];
    /** `FrameQueue`, head first. */
    readonly queue: Frame[] = [];
    current: Frame | undefined;
    /** Free surfaces, reused first in, first out. */
    readonly pool: number[] = [];
    /** Surfaces created so far. */
    surfaces = 0;
    /** When each GPU slot's frame completes. */
    readonly slots: number[];
    lastRender = -Infinity;
    shown = 0;
    dropped = 0;
    /** Frames not drawn because every slot was busy. */
    skipped = 0;
    packetBytes = 0;
    pixelBytes = 0;
    /** Of the frame last shown, in seconds. */
    gpuTime = 0;
    /**
     * `PresentationLatencyEstimator`, how late frames reach the screen after their target refresh: 0 as measured, since
     * the display link presents each at the refresh it targets.
     */
    readonly presentLatency = 0;
    /** `FrameQueue` depth after each change, for the chart. */
    readonly depths: { time: number; depth: number }[] = [{ time: 0, depth: 0 }];
    /** Each decoded frame, for the chart. */
    readonly decodes: { time: number; latency: number; type: FrameType }[] = [];
    /** The latest changes, for drawing them in order; older ones are dropped. */
    readonly events: PipelineEvent[] = [];
    private seq = 0;

    private steps = 0;
    private renders = 0;
    private demuxBusy = 0;
    private decodeBusy = 0;
    private refilling = true;
    /** Frames to demux next, in decode order, and the decode index of the next. */
    private readonly upcoming: number[] = [];
    private lastAnchor = -1;
    private nextOrder = 0;
    private epoch = -1;
    private latestEpoch = -1;
    private readonly packetFrames: Frame[] = [];
    private clockStart: number | undefined;
    private readonly scenes: Scene[] = [];

    constructor(readonly engine: EngineDefaults) {
        this.slots = Array.from({ length: engine.maxFramesInFlight }, () => 0);
    }

    /** Runs every step up to `to` seconds. */
    advance(to: number) {
        while ((this.steps + 1) * timing.step <= to + 1e-9) {
            this.steps++;
            this.time = this.steps * timing.step;
            this.tick();
        }
        const old = this.time - timing.history;
        while (this.depths.length > 1 && this.depths[1]!.time < old) this.depths.shift();
        while (this.decodes[0] && this.decodes[0].time < old) this.decodes.shift();
        while (this.events.length > 64) this.events.shift();
    }

    /** Average bitrate of the packets queued and decoding, in bits per second. */
    get bitrate(): number {
        const frames = [...this.decoding, ...this.reorder, ...this.queue, ...this.packetFrames.slice(0, 24)];
        if (frames.length === 0) return 0;
        return (frames.reduce((sum, f) => sum + f.bytes, 0) / frames.length) * 8 * timing.fps;
    }

    private scene(frame: number): Scene {
        while (this.scenes.length === 0 || this.scenes.at(-1)!.start <= frame) {
            const k = this.scenes.length;
            // 1.7–5 s, as far apart as the file's keyframes.
            const start = k === 0 ? 0 : this.scenes.at(-1)!.start + 40 + Math.floor(random(k, 1) * 80);
            this.scenes.push({ start, complexity: 0.8 + 0.5 * random(k, 2) });
        }
        return this.scenes.findLast((s) => s.start <= frame)!;
    }

    private isKey(frame: number): boolean {
        return (frame - this.scene(frame).start) % timing.gop === 0;
    }

    /** I at each cut and every `gop` frames; P every `miniGop` frames and just before an I, so no B spans a keyframe. */
    private frameType(frame: number): FrameType {
        if (this.isKey(frame)) return "I";
        const anchor = (frame - this.scene(frame).start) % timing.miniGop === 0 || this.isKey(frame + 1);
        return anchor ? "P" : "B";
    }

    /** The next packet in decode order: an anchor, then the B frames before it. */
    private nextPacket(): Frame {
        if (this.upcoming.length === 0) {
            let anchor = this.lastAnchor + 1;
            while (this.frameType(anchor) === "B") anchor++;
            this.upcoming.push(anchor);
            for (let f = this.lastAnchor + 1; f < anchor; f++) this.upcoming.push(f);
            this.lastAnchor = anchor;
        }
        const frame = this.upcoming.shift()!;
        const type = this.frameType(frame);
        if (type === "I") this.epoch++;
        // The file's averages, about 8 Mb/s: a keyframe five times a P frame, a B frame under half of one.
        const size = { I: 274_000, P: 57_000, B: 26_000 }[type];
        const bytes = Math.round(size * this.scene(frame).complexity * (0.8 + 0.4 * random(frame, 3)));
        return { surface: 0, frame, order: this.nextOrder++, epoch: this.epoch, type, bytes };
    }

    /**
     * VideoToolbox from submit to output, if nothing were ahead: about 1 ms plus 65 MB/s of bitstream, more when the
     * decoder wakes from idle at the start of a burst.
     */
    private latency({ frame, bytes }: Frame, idle: boolean): number {
        const r = random(frame, 6);
        return 0.0008 + bytes / 65_000_000 + 0.0006 * r * r + (idle ? 0.0008 : 0);
    }

    /** `VTDecompressionSessionDecodeFrame` blocks the Video decode thread this long: 0.65 ms median, 1.5 ms p90. */
    private submitTime({ frame }: Frame): number {
        const r = random(frame, 9);
        return 0.00025 + 0.0016 * r * r;
    }

    private tick() {
        const { engine } = this;
        const now = this.time;
        const depth = this.queue.length;
        // VideoToolbox takes a surface from the pool as it starts a frame.
        for (const f of this.decoding) {
            if (f.surface === 0 && f.startAt <= now) {
                f.surface = this.pool.shift() ?? ++this.surfaces;
                this.moved(f, "decoding");
            }
        }
        // Its output callback hands the frame to FrameReorder, which pushes whatever is ready into FrameQueue.
        while (this.decoding[0] && this.decoding[0].doneAt <= now) {
            const { submitAt: _, startAt, doneAt, ...frame } = this.decoding.shift()!;
            const slot = this.reorder.find((s) => s.frame === frame.frame)!;
            slot.surface = frame.surface;
            slot.decoded = true;
            this.moved(frame, "reorder");
            this.decodes.push({ time: doneAt, latency: doneAt - startAt, type: frame.type });
            // A push wakes nobody; without one, the count the decoder may reach went down.
            if (!this.emitReady() && this.queue.length <= engine.frameLowWater) this.wake("decode");
        }
        if (this.awake.demux && this.demuxBusy <= now) {
            if (this.packets < engine.packetReadahead) {
                const packet = this.nextPacket();
                this.packetFrames.push(packet);
                if (this.packets++ === 0) this.wake("decode");
                this.packetBytes += packet.bytes;
                // From the page cache: a few tens of microseconds a packet.
                this.demuxBusy = now + 0.000012 + packet.bytes / 2_000_000_000;
            } else this.awake.demux = false;
        }
        if (this.awake.decode && this.decodeBusy <= now) {
            const held = this.queue.length + this.decoding.length;
            if (this.queue.length <= engine.frameLowWater) this.refilling = true;
            if (this.refilling && held < engine.frameHighWater && this.packets > 0) {
                if (--this.packets <= engine.packetLowWater) this.wake("demux");
                const packet = this.packetFrames.shift()!;
                // It starts at once, overlapping the frames ahead, and outputs after them.
                const ahead = this.decoding.at(-1)?.doneAt;
                const own = now + this.latency(packet, ahead === undefined);
                const doneAt = ahead === undefined ? own : Math.max(own, ahead + 0.0001);
                this.decoding.push({ ...packet, submitAt: now, startAt: now, doneAt });
                this.announce(packet);
                const { frame, order, type } = packet;
                this.events.push({ seq: ++this.seq, kind: "submit", frame, order, type });
                this.decodeBusy = now + this.submitTime(packet);
            } else {
                if (held >= engine.frameHighWater) this.refilling = false;
                this.awake.decode = false;
            }
        }
        if (this.awake.demux) this.lastAwake.demux = now;
        if (this.awake.decode) this.lastAwake.decode = now;
        const due = this.renders / timing.fps;
        if (now >= due) {
            this.renders++;
            this.render(due);
        }
        if (this.queue.length !== depth) this.depths.push({ time: now, depth: this.queue.length });
    }

    /** The latest event number; a reader starting now skips everything before. */
    get lastSeq(): number {
        return this.seq;
    }

    /** `FrameReorder.announce`: a slot in display order, before VideoToolbox gets the packet. */
    private announce(packet: Frame) {
        this.latestEpoch = Math.max(this.latestEpoch, packet.epoch);
        const index = this.reorder.findIndex(
            (s) => s.epoch > packet.epoch || (s.epoch === packet.epoch && s.frame > packet.frame),
        );
        this.reorder.splice(index < 0 ? this.reorder.length : index, 0, { ...packet, decoded: false });
    }

    /** `FrameReorder.emitReady`: pushes frames no later packet can precede; whether any went. */
    private emitReady(): boolean {
        let pushed = false;
        while (this.reorder[0]?.decoded) {
            const first = this.reorder[0];
            if (first.epoch >= this.latestEpoch && this.reorder.length <= timing.reorderDepth) break;
            this.reorder.shift();
            const { decoded: _, ...frame } = first;
            this.queue.push(frame);
            this.moved(frame, "queued");
            pushed = true;
        }
        return pushed;
    }

    /** A surface's slot where it is now: FrameQueue counts from the head, FrameReorder from the next out. */
    slotOf(surface: number): number {
        const queued = this.queue.findIndex((f) => f.surface === surface);
        return queued >= 0
            ? queued
            : Math.max(
                  this.reorder.findIndex((f) => f.surface === surface),
                  0,
              );
    }

    private moved(frame: Frame, place: Place) {
        const { surface, order, type } = frame;
        const index = place === "queued" || place === "reorder" ? this.slotOf(surface) : 0;
        this.events.push({ seq: ++this.seq, kind: "surface", surface, place, frame: frame.frame, order, type, index });
    }

    private release(frame: Frame) {
        this.pool.push(frame.surface);
        this.moved(frame, "pool");
    }

    private wake(thread: Exclude<Thread, "render">) {
        if (this.awake[thread]) return;
        this.awake[thread] = true;
        this.wakes[thread]++;
    }

    private render(at: number) {
        this.wakes.render++;
        this.lastRender = at;
        if (this.clockStart === undefined) {
            if (this.queue.length === 0) return;
            this.clockStart = at;
        }
        // The media time when this frame reaches the screen, with a quarter refresh of hysteresis at the boundary.
        const due = at - this.clockStart + 1 / timing.fps / timing.refreshesPerFrame / 4;
        let selected: Frame | undefined;
        while (this.queue[0] && this.queue[0].frame / timing.fps <= due) {
            if (selected) {
                this.dropped++;
                this.release(selected);
            }
            selected = this.queue.shift();
        }
        if (!selected) return;
        if (this.queue.length <= this.engine.frameLowWater) this.wake("decode");
        const slot = this.slots.findIndex((done) => done <= at);
        if (slot < 0) {
            this.skipped++;
            this.release(selected);
            return;
        }
        // NV12 to the window's drawable in one pass: 95–190 µs, 160 µs on average.
        const r = random(this.shown, 7);
        this.gpuTime = 0.000095 + 0.000095 * r * (2 - r);
        this.slots[slot] = at + this.gpuTime;
        if (this.current) this.release(this.current);
        this.current = selected;
        this.moved(selected, "current");
        this.shown++;
        this.pixelBytes += timing.frameBytes;
    }
}
