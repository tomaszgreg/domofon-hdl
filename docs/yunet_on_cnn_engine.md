# YuNet on the CNN engine — what it actually needs

Analysis done 2026-07-27 against `face_detection_yunet_2023mar.onnx`, at
tag `cnn-sface-60ms` (SFace 60.0ms on hardware). Static analysis of the
ONNX graph plus the measured throughput of the existing engine — no YuNet
has been compiled or run yet, so every number here is an estimate with its
basis stated.

## Why this matters

The CNN engine is no longer the bottleneck for 10fps. Live server logs
measure YuNet on CPU at **133-244ms per frame** against SFace's 60ms on
FPGA (`analyze=142-256ms`, `detect=133-244ms`, `recog=0` with no face in
frame). Moving detection to the FPGA is now worth more than any remaining
SFace optimization.

## What the engine supports today

A **linear chain** of three layer kinds — PW (1x1 conv), DW (grouped 3x3),
FC — over four buffers (A/B ping-pong, IN, OUT), with BatchNorm and PReLU
folded into the weights by `scripts/sface_compile.py`. Exactly one dense
3x3 conv is supported, and only as the first layer, lowered to PW over
im2col patches (`im2col=True`; the FPGA-side expander handles the 3-channel
input specially).

## What YuNet is

53 Conv, 15 Relu, 6 Sigmoid, 12 Transpose, 12 Reshape, 4 MaxPool, 2 Resize,
2 Add. **12 outputs** across 3 scales, **9 tensors with more than one
consumer**.

Splitting the graph at every op the engine cannot do gives **7 conv-only
segments**:

| seg | convs | MACs | broken by |
|-----|------:|-----:|-----------|
| 0 | 3 | 85.2M | MaxPool |
| 1 | 8 | 131.5M | MaxPool |
| 2 | 4 | 59.8M | MaxPool |
| 3 | 4 | 15.0M | MaxPool |
| 4 | 6 | 5.6M | Resize |
| 5 | 2 | 7.5M | Resize |
| 6 | 26 | 39.7M | Transpose (detection heads) |

Segments 0-3 hold **85% of the MACs** and are separated only by MaxPool.

## The good news: the missing ops are all the trivial cases

- **MaxPool** — all four are 2x2, stride 2, no padding. The DW core already
  runs a sliding window with stride 1 or 2 over a 3-row row buffer; a 2x2
  max is strictly simpler than a 3x3 conv and reuses that machinery.
- **Resize** — both are nearest-neighbour 2x upsample. Pure addressing:
  each input pixel lands in 4 output positions. Could fold into the
  write-back of the producing layer.
- **Add** — element-wise, both operands the same shape. Needs a *second*
  source select in the descriptor; the format already carries `src`/`dst`,
  so this is a field, not a redesign.

None of these need MACs. This is **not** a graph-engine rewrite — it is
three cheap primitives plus one descriptor field.

Sigmoid (6x) sits on the head outputs and can stay on the CPU; the heads
also feed Transpose/Reshape, which are CPU-side layout work already.

## CORRECTION (2026-07-27, same day)

**The 174% padding figure below is wrong, and so is the recommendation
built on it.** It came from modelling dense 3x3 convs as "pad the input
channel count to 32, then multiply by 9" -- which for the 3-channel input
layer gave 10.7x waste. im2col does not work that way: it expands to
3*9 = 27 channels and *that* is what gets padded to 32, i.e. 1.19x.

Recomputed with a proper graph walk (`scripts/yunet_lower.py`, which also
propagates shapes itself because onnx.shape_inference silently drops ~10
convs at 640x360 -- the old 172.2M real-MAC figure was an undercount):

| | real MACs | padded MACs | overhead |
|---|---:|---:|---:|
| YuNet 640x360 | **193.2M** | **255.3M** | **32%** |

At the engine's measured 12.6 M padded-MAC/ms (post-DW-pipelining) that is
**~20ms**, not the 48-90ms estimated below. Per-layer overhead still
applies -- 61 engine ops vs SFace's 28, and smaller -- so treat 20ms as the
compute floor, but tile granularity is NOT the obstacle it was claimed to
be. The 100% overheads that do exist are on the 16-channel layers padded to
32, and those layers are cheap.

Everything below this line is kept for the reasoning trail; read the
numbers in it as superseded.

## Estimated cost — and why it is a floor, not a prediction

Measured engine throughput on SFace: 672.5M padded-MAC / 61.3ms =
**11.0 M padded-MAC/ms** (now ~12.6 after the DW pipelining).

YuNet's problem is not MAC count — it has *half* SFace's real MACs — but
**tile padding**:

| | real MACs | padded MACs | overhead |
|---|---:|---:|---:|
| SFace 112x112 | 567.7M | 672.5M | 18.5% |
| YuNet 640x360 | 172.2M | ~530M | **174%** |

YuNet's channel counts (3, 16, 24, 48, 64) sit badly on the engine's
16-output x 32-input tile grid, so the array spends most of its cycles
multiplying zeros. At the measured rate that is **~48ms** for 640x360.

Treat that as a floor:
- 53 convs vs SFace's 27, and much smaller ones, so per-layer overhead
  (weight re-stream per pixel block, 17-cycle param load per oc tile,
  per-tile activation streaming) amortises far worse. Note that after the
  DW pipelining, per-tile overhead — not the per-pixel loop — is already
  what dominates SFace's deep layers.
- 13% of YuNet's MACs are dense 3x3, needing im2col expansion the engine
  currently only does for one layer.

Realistically **60-90ms** without engine changes aimed at small layers.

## Recommendation

1. **Attack the tile granularity first.** It is worth more than any
   remaining SFace optimization: 174% overhead means most of the array is
   idle on YuNet-shaped layers. Halving it beats doubling the array.
2. Then add MaxPool (reusing the DW row buffer), Resize, and the second
   source select for Add. That gets segments 0-5 — 88% of the MACs — into
   one FPGA pass.
3. Leave the heads (segment 6) and Sigmoid/Transpose/Reshape on the CPU
   initially; 39.7M MACs is 12% of the work.

## The alternative worth pricing first

Running YuNet on CPU *in parallel* with SFace on FPGA was raised as
possibly better than putting both on the FPGA. The measured numbers now
favour moving it: CPU YuNet at 133-244ms dominates any parallel schedule,
whereas 10fps needs the whole pipeline inside 100ms. But parallel-on-FPGA
has its own cost — the two would contend for the same engine and the same
LPDDR4B port — so a serial FPGA schedule (YuNet then SFace) is the honest
comparison: ~48-90ms + 60ms is still over budget until the padding problem is
addressed.
