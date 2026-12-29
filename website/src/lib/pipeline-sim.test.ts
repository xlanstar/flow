import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

import { poolSlots, queueSlots } from "@/components/home/pipeline-layout";

import { engineSources, parseEngineDefaults } from "./engine";
import { type FrameType, PipelineSim, timing } from "./pipeline-sim";

const repoRoot = path.resolve(import.meta.dir, "../../..");
const engine = parseEngineDefaults(
    readFileSync(path.join(repoRoot, engineSources.configuration), "utf8"),
    readFileSync(path.join(repoRoot, engineSources.submitter), "utf8"),
);

test("reads the engine defaults from the Swift sources", () => {
    expect(engine.frameLowWater).toBeLessThan(engine.frameHighWater);
    expect(engine.frameHighWater).toBeLessThan(queueSlots);
    expect(engine.packetLowWater).toBeLessThan(engine.packetReadahead);
    expect(engine.maxFramesInFlight).toBeGreaterThan(0);
    expect(() => parseEngineDefaults("public var videoFrameLowWater = 2", "")).toThrow("videoFrameHighWater");
});

test("keeps every queue within its limits and never copies or drops", () => {
    const sim = new PipelineSim(engine);
    for (let t = 0; t <= 30; t += 0.002) {
        sim.advance(t);
        // Frames FrameReorder held are not in flight, so they may push the queue past the high water once released:
        // why the queue also has room for the decoder's `outputDelay` (docs/architecture/engine.md#frame-budget).
        expect(sim.queue.length + sim.decoding.length).toBeLessThanOrEqual(
            engine.frameHighWater + timing.reorderDepth + 1,
        );
        // The diagram draws a queue slot for each.
        expect(sim.queue.length).toBeLessThanOrEqual(queueSlots);
        expect(sim.packets).toBeLessThanOrEqual(engine.packetReadahead);
        expect(sim.slots.filter((done) => done > sim.time).length).toBeLessThanOrEqual(engine.maxFramesInFlight);
        // Every surface is in exactly one place.
        const decoding = sim.decoding.map((f) => f.surface).filter((surface) => surface > 0);
        const held = sim.reorder.filter((f) => f.decoded).map((f) => f.surface);
        const places = [...sim.pool, ...decoding, ...held, ...sim.queue.map((f) => f.surface)];
        if (sim.current) places.push(sim.current.surface);
        expect(places.toSorted((a, b) => a - b)).toEqual(Array.from({ length: sim.surfaces }, (_, i) => i + 1));
    }
    expect(sim.dropped).toBe(0);
    expect(sim.skipped).toBe(0);
    // The diagram draws a pool slot for each.
    expect(sim.surfaces).toBeLessThanOrEqual(poolSlots);
    expect(sim.shown).toBeGreaterThanOrEqual(30 * timing.fps - 2);
});

test("wakes each producer once per batch", () => {
    const sim = new PipelineSim(engine);
    sim.advance(10);
    const before = { ...sim.wakes };
    sim.advance(20);
    const perSecond = (thread: keyof typeof before) => (sim.wakes[thread] - before[thread]) / 10;
    expect(perSecond("render")).toBeCloseTo(timing.fps, 0);
    const frameBatch = engine.frameHighWater - engine.frameLowWater;
    expect(perSecond("decode")).toBeCloseTo(timing.fps / frameBatch, 0);
    const packetBatch = engine.packetReadahead - engine.packetLowWater;
    expect(perSecond("demux")).toBeCloseTo(timing.fps / packetBatch, 0);
});

test("varies like a real file, with the timings measured on an M4 Max", () => {
    const sim = new PipelineSim(engine);
    let lowest = Infinity;
    const latencies: Record<FrameType, number[]> = { I: [], P: [], B: [] };
    const gpu: number[] = [];
    const bitrates = new Set<number>();
    let bytes = 0;
    let shown = sim.shown;
    for (let t = 1; t <= 60; t += 0.002) {
        const before = sim.time;
        sim.advance(t);
        lowest = Math.min(lowest, sim.queue.length);
        for (const d of sim.decodes) if (d.time > before) latencies[d.type].push(d.latency);
        if (sim.shown !== shown) {
            shown = sim.shown;
            gpu.push(sim.gpuTime);
            bytes += sim.current!.bytes;
        }
        bitrates.add(Math.round(sim.bitrate / 1e6));
        // Overlapping inside VideoToolbox, out in decode order.
        sim.decoding.slice(1).forEach((d, i) => expect(d.doneAt).toBeGreaterThan(sim.decoding[i]!.doneAt));
    }
    const median = (v: number[]) => v.toSorted((a, b) => a - b)[v.length >> 1]!;
    // Submit to output: about 2 ms, 6 ms for a keyframe, never near a frame's time.
    expect(median([...latencies.P, ...latencies.B])).toBeCloseTo(0.002, 3);
    expect(median(latencies.I)).toBeCloseTo(0.006, 3);
    expect(Math.max(...Object.values(latencies).flat())).toBeLessThan(0.01);
    expect(median(gpu)).toBeCloseTo(0.00016, 4);
    expect((bytes * 8 * timing.fps) / gpu.length / 1e6).toBeCloseTo(8, 0);
    expect(bitrates.size).toBeGreaterThan(3);
    expect(lowest).toBeGreaterThan(0);
    expect(sim.dropped).toBe(0);
    // As many surfaces as Flow allocates for this file (`decodedSurfaces`).
    expect(sim.surfaces).toBe(8);
});

test("records every surface move in order, the pool included", () => {
    const sim = new PipelineSim(engine);
    const seen: typeof sim.events = [];
    for (let t = 0; t <= 10; t += 0.002) {
        const last = seen.at(-1)?.seq ?? 0;
        sim.advance(t);
        seen.push(...sim.events.filter((e) => e.seq > last));
    }
    expect(seen.map((e) => e.seq)).toEqual(seen.map((_, i) => i + 1));
    // Each surface cycles pool → decoding → reorder → queued → current → pool; a packet is submitted before its frame
    // decodes.
    const next = {
        pool: "decoding",
        decoding: "reorder",
        reorder: "queued",
        queued: "current",
        current: "pool",
    } as const;
    const at = new Map<number, string>();
    const submitted = new Set<number>();
    for (const e of seen) {
        if (e.kind === "submit") {
            submitted.add(e.frame);
            continue;
        }
        const previous = at.get(e.surface);
        if (previous) expect(next[previous as keyof typeof next]).toBe(e.place);
        else expect(e.place).toBe("decoding");
        if (e.place === "decoding") expect(submitted.has(e.frame)).toBe(true);
        at.set(e.surface, e.place);
    }
});

test("packets come in decode order, and FrameReorder pushes frames in display order", () => {
    const sim = new PipelineSim(engine);
    const submitted: number[] = [];
    const queued: number[] = [];
    let seen = 0;
    let mostHeld = 0;
    for (let t = 0; t <= 30; t += 0.002) {
        sim.advance(t);
        for (const e of sim.events) {
            if (e.seq <= seen) continue;
            seen = e.seq;
            if (e.kind === "submit") submitted.push(e.frame);
            else if (e.place === "queued") queued.push(e.frame);
        }
        mostHeld = Math.max(mostHeld, sim.reorder.filter((f) => f.decoded).length);
    }
    // As x264 writes two B frames: an anchor, then the B frames before it.
    expect(submitted.slice(0, 7)).toEqual([0, 3, 1, 2, 6, 4, 5]);
    expect(queued).toEqual(queued.map((_, i) => i));
    // Some frames wait for earlier ones, but never more than the depth and the one being decoded.
    expect(mostHeld).toBeGreaterThan(0);
    expect(mostHeld).toBeLessThanOrEqual(timing.reorderDepth + 1);
    expect(sim.dropped).toBe(0);
});

test("is reproducible, so prerender and hydration agree", () => {
    const a = new PipelineSim(engine);
    const b = new PipelineSim(engine);
    a.advance(1);
    for (let t = 0; t <= 1; t += 0.0123) b.advance(t);
    b.advance(1);
    expect(b.queue).toEqual(a.queue);
    expect(b.wakes).toEqual(a.wakes);
    expect(b.decodes).toEqual(a.decodes);
    expect(b.presentLatency).toBe(a.presentLatency);
});
