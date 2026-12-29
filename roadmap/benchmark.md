# Benchmark: not implemented

> Benchmark design that is not implemented. Section titles match [`docs/benchmark.md`](../docs/benchmark.md); when an item is done, move it there and describe it as it is.

## Structural metrics

### Zero-copy

- **Steady state**: the plan registers necessary CPU access and copies (software decoders writing into the pool, the VapourSynth boundary) as costs of crossing a runtime boundary, and their count must match exactly. The `sw` scenarios leave `cpuPixelAccess` ungated.

## Measurement

### CPU

- **Other processes**: `powermetrics` for the energy of the whole machine and the CPU of `WindowServer` (needs sudo). The GPU of `WindowServer` is already read without root (see [Compositing](../docs/benchmark.md#compositing)).

### Binary size

- **Subject**: include the DMG made by `scripts/sign.sh`.
- **FFmpeg**: a snapshot of the components enabled by configure.

## Scenarios and corpus

- **Corpus**: decoding cost depends on content, so scenarios move to downloaded real videos (see [Corpus](../docs/benchmark.md#scenarios-and-corpus)). Edge cases (VFR, very long GOPs) are generated with ffmpeg.
- **Scenarios to add**:

    | Content | Covers |
    | --- | --- |
    | 8K HEVC | PERF-03 |
    | 4K AV1 | PERF-03, dav1d at 4K |
    | 4K VP9 10-bit | VP9 hardware decoding in VideoToolbox |
    | VFR, very long GOPs | Edge cases |

## Infrastructure

- **`OffscreenPresenter`**: an on-screen mode for the gated Playback scenarios, to measure `CAMetalLayer` drawables and compositing. Only `launch` (budgets only), `compete`, and the compositing probe measure on screen.

## Abstraction tax

- Modules that are registered but disabled leave the hot path metrics equal to Minimal.
- The abstraction tax budget applies to scenarios other than Minimal.
- **External modules** (see [External modules](architecture.md#external-modules)): decoders and Display Graph nodes are already compared with direct registration (see [Abstraction tax](../docs/benchmark.md#abstraction-tax)). Also measure the continuation per frame of a frame runtime, and add a `launch` scenario with N test modules installed.

## Shader

- **Time per pass**: `ShaderBench` reads each pass's time from an `MTL4CounterHeap`, as `DisplayPassTimer` does for statistics, so node cost no longer comes from subtracting cases.
- **Gate**: `scripts/bench.sh shader` compares with the baseline on the gate machine and checks the environment (`Environment.setUp()`, `check()`).
