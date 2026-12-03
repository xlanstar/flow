import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

import { engineSources, parseEngineDefaults } from "@/lib/engine";
import { PipelineSim, type PipelineEvent } from "@/lib/pipeline-sim";

import { Choreography, durations, type SurfaceState, type TokenPose } from "./choreography";
import { layout } from "./pipeline-layout";

const repoRoot = path.resolve(import.meta.dir, "../../../..");
const engine = parseEngineDefaults(
    readFileSync(path.join(repoRoot, engineSources.configuration), "utf8"),
    readFileSync(path.join(repoRoot, engineSources.submitter), "utf8"),
);

/** The surfaces' places, as the component reads them. */
function states(sim: PipelineSim): (SurfaceState | undefined)[] {
    const result: (SurfaceState | undefined)[] = Array.from({ length: 9 }, () => undefined);
    for (const surface of sim.pool) result[surface - 1] = { place: "pool", frame: 0, order: 0, type: "P", index: 0 };
    for (const f of sim.decoding) if (f.surface) result[f.surface - 1] = { place: "decoding", ...f, index: 0 };
    sim.reorder.forEach((f, index) => {
        if (f.decoded) result[f.surface - 1] = { place: "reorder", ...f, index };
    });
    sim.queue.forEach((f, index) => (result[f.surface - 1] = { place: "queued", ...f, index }));
    if (sim.current) result[sim.current.surface - 1] = { place: "current", ...sim.current, index: 0 };
    return result;
}

const event = (seq: number, surface: number, place: SurfaceState["place"], frame = 7): PipelineEvent => ({
    seq,
    kind: "surface",
    surface,
    place,
    frame,
    order: frame,
    type: "I",
    index: 0,
});
const near = (pose: TokenPose, point: { x: number; y: number }) =>
    Math.abs(pose.x - point.x) < 0.01 && Math.abs(pose.y - point.y) < 0.01;

test("a surface reused at once still shows back in the pool, then meets its packet at the decoder", () => {
    const surfaces: (SurfaceState | undefined)[] = [{ place: "current", frame: 6, order: 6, type: "P", index: 0 }];
    const c = new Choreography(layout, surfaces, 0);
    // Off the screen, taken by the decoder, decoded, and through FrameReorder, all before the next display frame.
    const events: PipelineEvent[] = [
        { seq: 1, kind: "submit", frame: 7, order: 7, type: "I" },
        event(2, 1, "pool"),
        event(3, 1, "decoding"),
        event(4, 1, "reorder"),
        event(5, 1, "queued"),
    ];
    const poses: TokenPose[] = [];
    let mergedAt = Infinity;
    for (let now = 0; now <= 2000; now += 8) {
        const queued = { place: "queued", frame: 7, order: 7, type: "I", index: 0 } as const;
        const frame = c.update(now === 0 ? events : [], [queued], now);
        poses.push(frame.tokens[0]!);
        const packet = frame.packets[0];
        if (packet && packet.scale < 1) mergedAt = Math.min(mergedAt, now);
    }
    const visible = poses.filter((p) => p.opacity > 0.05);
    const firstAt = (point: { x: number; y: number }) => visible.findIndex((p) => near(p, point));
    const pool = firstAt(layout.pool(1));
    const spot = firstAt(layout.spot(7));
    const reorder = firstAt(layout.reorder(0));
    const queue = firstAt(layout.queue(0));
    expect(pool).toBeGreaterThan(0);
    expect(spot).toBeGreaterThan(pool);
    expect(reorder).toBeGreaterThan(spot);
    expect(queue).toBeGreaterThan(reorder);
    // Empty until its packet shrinks into it; it carries the frame's type and number after.
    expect(visible[spot]!.label).toBe("");
    expect(visible[queue]!).toMatchObject({ label: "I", number: "07" });
    expect(mergedAt).toBeGreaterThanOrEqual(durations.travel);
    // Never seen between the screen and the pool: it fades instead.
    for (const p of visible.slice(0, pool)) expect(near(p, layout.current)).toBe(true);
});

test("with the simulation, surfaces move in straight legs and keep up with it", () => {
    const sim = new PipelineSim(engine);
    sim.advance(1);
    const c = new Choreography(layout, states(sim), sim.lastSeq);
    const tracks: TokenPose[][] = Array.from({ length: 9 }, () => []);
    // When each frame went on screen in the simulation, and when its surface reached the spot.
    const lags: number[] = [];
    let shown = { surface: sim.current!.surface, since: 0, arrived: true };
    for (let now = 0; now <= 30_000; now += 1000 / 60) {
        sim.advance(1 + now / 1000 / 8);
        const { tokens } = c.update(sim.events, states(sim), now);
        tokens.forEach((pose, i) => tracks[i]!.push(pose));
        if (sim.current!.surface !== shown.surface || !shown.arrived) {
            if (sim.current!.surface !== shown.surface)
                shown = { surface: sim.current!.surface, since: now, arrived: false };
            const pose = tokens[shown.surface - 1]!;
            if (near(pose, layout.current) && pose.opacity === 1) {
                shown.arrived = true;
                lags.push(now - shown.since);
            }
        }
    }
    // One move behind, never more, though decoding and the packets' trips take longer on screen than in time.
    expect(lags.length).toBeGreaterThan(80);
    expect(Math.max(...lags)).toBeLessThanOrEqual(durations.move + 50);
    let moves = 0;
    for (const track of tracks) {
        // A corner between legs turns once or twice, between two samples, and the next corner may turn back; an arc
        // keeps turning the same way. Signed: a streak of turns one way.
        let turning = 0;
        for (let i = 2; i < track.length; i++) {
            const [a, b, d] = [track[i - 2]!, track[i - 1]!, track[i]!];
            const [dx1, dy1, dx2, dy2] = [b.x - a.x, b.y - a.y, d.x - b.x, d.y - b.y];
            const [l1, l2] = [Math.hypot(dx1, dy1), Math.hypot(dx2, dy2)];
            if (b.opacity < 0.05 || l1 < 2 || l2 < 2) {
                turning = 0;
                continue;
            }
            moves++;
            const way = Math.sign(dx1 * dy2 - dy1 * dx2);
            const turned = (dx1 * dx2 + dy1 * dy2) / (l1 * l2) < 0.9998;
            turning = !turned ? 0 : Math.sign(turning) === way ? turning + way : way;
            expect(Math.abs(turning)).toBeLessThan(3);
        }
    }
    expect(moves).toBeGreaterThan(300);
});
