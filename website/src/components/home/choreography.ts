import type { FrameType, PipelineEvent, Place } from "@/lib/pipeline-sim";

export interface Point {
    x: number;
    y: number;
}

/** Where things sit in the diagram; token points are top-left corners. */
export interface Layout {
    /** A free surface's own slot in `CVPixelBufferPool`. */
    pool(surface: number): Point;
    /** Where VideoToolbox decodes the packet of decode index `order`: it meets an empty surface here. */
    spot(order: number): Point;
    /** A decoded frame held in `FrameReorder`, `index` 0 next out. */
    reorder(index: number): Point;
    queue(index: number): Point;
    current: Point;
    /** A packet's centre at `p` (0…1) on its way from PacketQueue to `spot(order)`, ending at the token's centre. */
    packet(order: number, p: number): Point;
    /** Corners a decoded frame turns on its way from its spot to `FrameReorder`, following the path between lanes. */
    handoff(from: Point, to: Point): Point[];
}

/** Where the simulation has a surface now; `undefined` for surfaces not created yet. */
export interface SurfaceState {
    place: Place;
    frame: number;
    order: number;
    type: FrameType;
    /** FrameQueue slot when `queued`; `FrameReorder` slot when `reorder`. */
    index: number;
}

export interface TokenPose {
    x: number;
    y: number;
    opacity: number;
    /** The frame's type and display number (its last two digits) once decoded into it; empty while it is empty. */
    label: FrameType | "";
    number: string;
}

export interface PacketPose {
    x: number;
    y: number;
    opacity: number;
    scale: number;
    type: FrameType;
    number: string;
}

/** The last two digits: enough to read the order nearby, and it fits a token. */
export const shortNumber = (frame: number) => String(frame % 100).padStart(2, "0");

/** Milliseconds on screen. */
export const durations = { move: 200, fade: 120, dwell: 120, merge: 200, travel: 260, gap: 70 };

const faint = 0.35;
const easeOut = (p: number) => 1 - (1 - p) ** 3;

interface Waypoint extends Point {
    place: Place;
    frame: number;
    order: number;
    type: FrameType;
}

function waypoint(layout: Layout, surface: number, s: SurfaceState): Waypoint {
    const point = {
        pool: () => layout.pool(surface),
        decoding: () => layout.spot(s.order),
        reorder: () => layout.reorder(s.index),
        queued: () => layout.queue(s.index),
        current: () => layout.current,
    }[s.place]();
    return { ...point, place: s.place, frame: s.frame, order: s.order, type: s.type };
}

interface Packet {
    frame: number;
    order: number;
    type: FrameType;
    leave: number;
    arrive: number;
    merge?: number;
}

type Action =
    /** Through `via` in order, eased over the whole way. */
    | { kind: "move"; from: Point; via: Point[]; to: Point; start: number; duration: number }
    | { kind: "fadeOut"; to: Waypoint; start: number; duration: number }
    | { kind: "fadeIn"; start: number; duration: number }
    | { kind: "merge"; start: number; duration: number }
    | { kind: "dwell"; start: number; duration: number };

/** The point a fraction `p` of the way along a polyline. */
export function along(points: Point[], p: number): Point {
    const lengths = points.slice(1).map((b, i) => Math.hypot(b.x - points[i]!.x, b.y - points[i]!.y));
    let d = p * lengths.reduce((sum, l) => sum + l, 0);
    for (const [i, length] of lengths.entries()) {
        if (d <= length || i === lengths.length - 1) {
            const [a, b] = [points[i]!, points[i + 1]!];
            const f = length === 0 ? 1 : Math.min(d / length, 1);
            return { x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f };
        }
        d -= length;
    }
    return points[0]!;
}

/**
 * One surface, replaying every place it went in order, so none is skipped however fast the simulation moved: a
 * surface reused within a millisecond still shows back in the pool. Moves are straight legs, one at a time; a surface
 * leaving the screen, or new, fades in at its pool slot instead of flying across the diagram. At the decoder it waits
 * for its packet, which shrinks into it, and takes the packet's frame type. A surface behind by more than one place
 * goes twice as fast, so it never falls far behind.
 */
class Token {
    private x: number;
    private y: number;
    private place: Place | "unused";
    private frame = -1;
    private type: FrameType = "P";
    private label: FrameType | "" = "";
    private merged = true;
    private readonly pending: Waypoint[] = [];
    private action: Action | undefined;

    constructor(
        private readonly home: Point,
        initial: Waypoint | undefined,
        private readonly handoff: Layout["handoff"],
    ) {
        const at = initial ?? home;
        this.x = at.x;
        this.y = at.y;
        this.place = initial?.place ?? "unused";
        if (initial) {
            this.frame = initial.frame;
            this.type = initial.type;
            // Prerendered mid-decode, without its packet: already merged.
            if (initial.place !== "pool") this.label = initial.type;
        }
    }

    /** Straight to `at`, for reduced motion. */
    reset(at: Waypoint | undefined) {
        this.pending.length = 0;
        this.action = undefined;
        const point = at ?? this.home;
        this.x = point.x;
        this.y = point.y;
        this.place = at?.place ?? "unused";
        this.merged = true;
        if (at) {
            this.frame = at.frame;
            this.type = at.type;
            this.label = at.place === "pool" ? "" : at.type;
        }
    }

    push(next: Waypoint) {
        const tail = this.pending.at(-1);
        // Slots move up between events; only the latest matters.
        if (tail?.place === next.place && (next.place === "queued" || next.place === "reorder")) {
            tail.x = next.x;
            tail.y = next.y;
        } else if (tail || next.place !== this.place) {
            this.pending.push(next);
        } else {
            const destination: Point = this.action?.kind === "move" ? this.action.to : { x: this.x, y: this.y };
            if (destination.x !== next.x || destination.y !== next.y) this.pending.push(next);
        }
    }

    step(now: number, packets: Map<number, Packet>): TokenPose {
        // A few actions may end within one display frame; each starts when the last ended, not at `now`.
        let time = now;
        for (let guard = 0; guard < 8; guard++) {
            if (this.action) {
                const end = this.action.start + this.action.duration;
                if (now < end) break;
                this.action = this.finish(this.action, end, packets);
                time = end;
                continue;
            }
            const started = this.next(time, now, packets);
            if (!started) break;
        }
        return this.pose(now);
    }

    private finish(action: Action, end: number, packets: Map<number, Packet>): Action | undefined {
        switch (action.kind) {
            case "move":
                this.x = action.to.x;
                this.y = action.to.y;
                return this.place === "pool" ? { kind: "dwell", start: end, duration: durations.dwell } : undefined;
            case "fadeOut":
                // Unseen: jump to the pool slot.
                this.enter(action.to);
                this.x = this.home.x;
                this.y = this.home.y;
                return { kind: "fadeIn", start: end, duration: durations.fade };
            case "fadeIn":
                return this.place === "pool" ? { kind: "dwell", start: end, duration: durations.dwell } : undefined;
            case "merge":
                this.merged = true;
                this.label = this.type;
                packets.delete(this.frame);
                return undefined;
            case "dwell":
                return undefined;
        }
    }

    private next(time: number, now: number, packets: Map<number, Packet>): boolean {
        if (this.place === "decoding" && !this.merged) {
            const packet = packets.get(this.frame);
            if (!packet) {
                this.merged = true;
                this.label = this.type;
            } else {
                if (now < packet.arrive) return false;
                const start = Math.max(time, packet.arrive);
                packet.merge = start;
                this.action = { kind: "merge", start, duration: durations.merge };
                return true;
            }
        }
        const next = this.pending.shift();
        if (!next) return false;
        const speed = this.pending.length > 0 ? 0.5 : 1;
        if (this.place === "current" || this.place === "unused") {
            // Off the screen, or new: fades out (unseen if new) and in at its pool slot.
            const to: Waypoint = next.place === "pool" ? next : { ...next, ...this.home, place: "pool" };
            if (next.place !== "pool") this.pending.unshift(next);
            this.action = { kind: "fadeOut", to, start: time, duration: this.place === "unused" ? 0 : durations.fade };
            return true;
        }
        const from = { x: this.x, y: this.y };
        const via = this.place === "decoding" && next.place === "reorder" ? this.handoff(from, next) : [];
        this.enter(next);
        if (this.x === next.x && this.y === next.y) return true;
        this.action = {
            kind: "move",
            from,
            via,
            to: next,
            start: time,
            duration: durations.move * speed,
        };
        return true;
    }

    private enter(at: Waypoint) {
        this.place = at.place;
        this.frame = at.frame;
        this.type = at.type;
        if (at.place === "pool") this.label = "";
        if (at.place === "decoding") this.merged = false;
    }

    private pose(now: number): TokenPose {
        const action = this.action;
        const progress =
            action && action.duration > 0 ? Math.min(Math.max((now - action.start) / action.duration, 0), 1) : 1;
        let { x, y } = this;
        if (action?.kind === "move") ({ x, y } = along([action.from, ...action.via, action.to], easeOut(progress)));
        let opacity: number;
        if (this.place === "unused") opacity = 0;
        else if (this.place === "pool") opacity = faint;
        else if (this.place === "decoding" && !this.merged)
            opacity = action?.kind === "merge" ? faint + (1 - faint) * progress : faint;
        else opacity = 1;
        if (action?.kind === "fadeOut") opacity = (this.place === "unused" ? 0 : 1) * (1 - progress);
        if (action?.kind === "fadeIn") opacity *= progress;
        return { x, y, opacity, label: this.label, number: this.label ? shortNumber(this.frame) : "" };
    }
}

/**
 * Replays the simulation's events as motion on screen: packets travel from PacketQueue to the decoder, where each
 * meets an empty surface from the pool and shrinks into it; surfaces visit every place in order. Pure, so it is tested
 * without a browser; `now` is milliseconds of motion, paused with the simulation.
 */
export class Choreography {
    private readonly tokens: Token[];
    private readonly packets = new Map<number, Packet>();
    private lastLeave = -Infinity;

    constructor(
        private readonly layout: Layout,
        surfaces: (SurfaceState | undefined)[],
        private seen: number,
    ) {
        this.tokens = surfaces.map(
            (s, i) => new Token(layout.pool(i + 1), s && waypoint(layout, i + 1, s), layout.handoff),
        );
    }

    /** Poses before anything moves: the prerendered markup. */
    static initial(layout: Layout, surfaces: (SurfaceState | undefined)[]): TokenPose[] {
        return new Choreography(layout, surfaces, 0).tokens.map((t) => t.step(0, new Map()));
    }

    /** `instant` puts every surface where the simulation has it, with no packets: for reduced motion. */
    update(
        events: readonly PipelineEvent[],
        surfaces: (SurfaceState | undefined)[],
        now: number,
        instant = false,
    ): { tokens: TokenPose[]; packets: PacketPose[] } {
        if (instant) {
            this.seen = events.at(-1)?.seq ?? this.seen;
            this.packets.clear();
            this.tokens.forEach((t, i) => {
                const s = surfaces[i];
                t.reset(s && waypoint(this.layout, i + 1, s));
            });
            return { tokens: this.tokens.map((t) => t.step(now, this.packets)), packets: [] };
        }
        for (const event of events) {
            if (event.seq <= this.seen) continue;
            this.seen = event.seq;
            if (event.kind === "submit") {
                // A burst is handed over within a millisecond; spaced so each packet reads.
                const leave = Math.max(now, this.lastLeave + durations.gap);
                this.lastLeave = leave;
                this.packets.set(event.frame, { ...event, leave, arrive: leave + durations.travel });
            } else {
                this.tokens[event.surface - 1]?.push(waypoint(this.layout, event.surface, event));
            }
        }
        // The queue moves up between events; follow it.
        surfaces.forEach((s, i) => {
            if (s?.place === "queued") this.tokens[i]!.push(waypoint(this.layout, i + 1, s));
        });
        const tokens = this.tokens.map((t) => t.step(now, this.packets));
        return { tokens, packets: this.packetPoses(now) };
    }

    private packetPoses(now: number): PacketPose[] {
        const poses: PacketPose[] = [];
        for (const packet of this.packets.values()) {
            if (now < packet.leave) continue;
            const p = Math.min((now - packet.leave) / durations.travel, 1);
            const scale = packet.merge === undefined ? 1 : Math.max(1 - (now - packet.merge) / durations.merge, 0);
            poses.push({
                ...this.layout.packet(packet.order, easeOut(p)),
                opacity: 1,
                scale,
                type: packet.type,
                number: shortNumber(packet.frame),
            });
        }
        return poses;
    }
}
