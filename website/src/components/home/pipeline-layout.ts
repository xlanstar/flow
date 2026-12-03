import { along, type Layout } from "./choreography";

/** Geometry of the pipeline diagram, in viewBox units (1104 wide). Lanes from the top: CPU, Media Engine, GPU. */
export const cpu = 44;
export const media = 164;
export const gpu = 280;
/** Top of the tokens above the Media Engine lane, where a packet meets its surface. */
export const decodeLift = media - 48;
/** Top of the tokens above the GPU lane: in FrameReorder, or on screen. */
export const lift = gpu - 48;
/** Under VideoDecoder, clear of the GPU lane. */
export const poolTop = 222;
export const pitch = 16;
export const token = { w: 14, h: 24 };
export const demuxer = { x: 76, w: 120 };
export const meter = { x: 216, w: 64 };
export const drop = 300;
export const decoder = { x: 320, w: 124 };
/** Surfaces in `CVPixelBufferPool`: as many as Flow allocates for 1080p (lib/pipeline-sim.test.ts). */
export const poolSlots = 8;
/**
 * Where the path drops from the Media Engine lane to the GPU lane: past the pool, and short of FrameQueue, so the path
 * still runs right into it.
 */
export const handoff = 464;
export const queueRight = 744;
/**
 * `FrameQueue` slots drawn, from the head: room for every frame the simulation queues (lib/pipeline-sim.test.ts), not
 * the queue's capacity, which also takes the longest decoder delay.
 */
export const queueSlots = 16;
export const display = { x: 760, w: 140 };
export const presenter = { x: 920, w: 96 };
export const end = 1044;
/** `FrameReorder`, above the lane between VideoDecoder and FrameQueue; slots fill leftward from the next out. */
export const reorder = { x: 500, right: 604 };

export const center = (node: { x: number; w: number }) => node.x + node.w / 2;
/** Left edge of queue slot `k`, the head (k = 0) next to DisplayPipeline. */
export const queueX = (k: number) => queueRight - (k + 1) * pitch + 2;
/** Left edge of pool slot `i`, under VideoDecoder. */
export const poolX = (i: number) => decoder.x + 6 + i * pitch;
/** Left edge of `FrameReorder` slot `k`, 0 next out (rightmost, toward FrameQueue). */
export const reorderX = (k: number) => reorder.right - 4 - (k + 1) * pitch + 2;
/**
 * Spots above VideoDecoder where a packet meets its surface, taken in decode order, so frames overlapping on screen
 * stay apart.
 */
export const spots = 3;
export const spotX = (order: number) => center(decoder) - token.w / 2 + ((order % spots) - 1) * 18;

/** A packet's path: off the end of PacketQueue, down the drop, and across to its spot, at the token's centre. */
function packetPath(order: number) {
    const y = decodeLift + token.h / 2;
    return [
        { x: meter.x + meter.w, y: cpu },
        { x: drop, y: cpu },
        { x: drop, y },
        { x: spotX(order) + token.w / 2, y },
    ];
}

export const layout: Layout = {
    pool: (surface) => ({ x: poolX(surface - 1), y: poolTop }),
    spot: (order) => ({ x: spotX(order), y: decodeLift }),
    reorder: (index) => ({ x: reorderX(index), y: lift }),
    queue: (index) => ({ x: queueX(index), y: gpu - token.h / 2 }),
    current: { x: center(display) - token.w / 2, y: lift },
    packet: (order, p) => along(packetPath(order), p),
    // Across to the drop, down it, and on to the slot.
    handoff: (from, to) => [
        { x: handoff - token.w / 2, y: from.y },
        { x: handoff - token.w / 2, y: to.y },
    ],
};
