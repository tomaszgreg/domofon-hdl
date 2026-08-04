#!/usr/bin/env python3
"""Lower YuNet's ONNX graph to the CNN engine's linear descriptor model.

Phase 1 of moving detection onto the FPGA: no quantisation, no blob yet --
just answer, from the graph itself, the questions the blob format depends on:

  * what does the backbone look like as a straight sequence of engine ops,
  * how many activation buffers must be live at once, and how big,
  * which ops the engine does not have yet.

Shapes are propagated here rather than taken from onnx.shape_inference:
inference leaves 171 of YuNet's intermediate tensors without value_info
(and silently drops ~10 convs entirely at 640x360), which makes any
liveness answer built on it meaningless -- an earlier attempt reported
"2 live tensors" purely because it could not see the rest.

Usage: yunet_lower.py --model face_detection_yunet_2023mar.onnx [--h 360 --w 640]
"""

import argparse
import onnx
from onnx import numpy_helper

# engine layer kinds (docs/cnn_engine_format.md §2); 3..5 are the proposed
# additions YuNet needs
KIND_PW, KIND_DW, KIND_FC = 0, 1, 2
KIND_MAXPOOL, KIND_RESIZE, KIND_ADD = 3, 4, 5
KIND_NAME = {0: "PW", 1: "DW", 2: "FC", 3: "MAXPOOL", 4: "RESIZE", 5: "ADD"}

CIN_TILE, COUT_TILE = 32, 16

# ops that are output-side layout work, left on the CPU
HEAD_OPS = {"Transpose", "Reshape", "Sigmoid", "Softmax", "Concat"}


def attr(node, name, default=None):
    for a in node.attribute:
        if a.name == name:
            if a.ints:
                return list(a.ints)
            if a.type == onnx.AttributeProto.INT:
                return a.i
            if a.type == onnx.AttributeProto.FLOAT:
                return a.f
    return default


def lower(model_path, in_h, in_w):
    g = onnx.load(model_path).graph
    inits = {i.name: numpy_helper.to_array(i) for i in g.initializer}

    # shape[tensor] = (C, H, W); batch is always 1 here
    shape = {g.input[0].name: (3, in_h, in_w)}
    ops = []            # lowered engine ops, in execution order
    unsupported = []    # ops the engine cannot do and that are not head work
    reached_heads = False

    for n in g.node:
        if n.op_type in HEAD_OPS:
            reached_heads = True
            continue
        if reached_heads:
            # everything after the first head op is CPU-side too
            continue

        if n.op_type == "Conv":
            W = inits[n.input[1]]
            oc, icg, kh, kw = W.shape
            group = attr(n, "group", 1) or 1
            strides = attr(n, "strides", [1, 1])
            s = strides[0]
            ci, hi, wi = shape[n.input[0]]
            pads = attr(n, "pads", [0, 0, 0, 0])
            ph, pw = pads[0], pads[1]
            ho = (hi + 2 * ph - kh) // s + 1
            wo = (wi + 2 * pw - kw) // s + 1
            shape[n.output[0]] = (oc, ho, wo)
            if group > 1:
                kind = KIND_DW
            elif kh == 1 and kw == 1:
                kind = KIND_PW
            elif ci == 1 and oc == 1:
                # A dense 3x3 with one channel in and one out IS a depthwise
                # 3x3 -- group=1=ci=co. Routing it to the DW core avoids
                # needing an im2col expansion the engine cannot do anywhere
                # except the input layer. YuNet's six single-channel head
                # convs are all this shape; without it they were lowered to
                # PW with im2col-ordered weights that nothing ever expanded,
                # so the core read the previous layer's raw output as if it
                # were 9 channels.
                kind = KIND_DW
            else:
                kind = KIND_PW          # dense 3x3 -> PW over im2col patches
            ops.append(dict(kind=kind, node=n,
                            dense3x3=(group == 1 and kh == 3 and kind == KIND_PW),
                            ci=ci, hi=hi, wi=wi, co=oc, ho=ho, wo=wo, stride=s,
                            src=n.input[0], dst=n.output[0]))

        elif n.op_type == "Relu":
            # folded into the producing layer's requant (clamp at 0)
            shape[n.output[0]] = shape[n.input[0]]
            if ops:
                ops[-1]["relu"] = True
                ops[-1]["dst"] = n.output[0]
                shape[n.output[0]] = (ops[-1]["co"], ops[-1]["ho"], ops[-1]["wo"])

        elif n.op_type == "MaxPool":
            k = attr(n, "kernel_shape", [2, 2])
            s = attr(n, "strides", [2, 2])
            ci, hi, wi = shape[n.input[0]]
            ho, wo = hi // s[0], wi // s[1]
            shape[n.output[0]] = (ci, ho, wo)
            ops.append(dict(kind=KIND_MAXPOOL, node=n, k=k[0], stride=s[0],
                            ci=ci, hi=hi, wi=wi, co=ci, ho=ho, wo=wo,
                            src=n.input[0], dst=n.output[0]))

        elif n.op_type == "Resize":
            ci, hi, wi = shape[n.input[0]]
            ho, wo = hi * 2, wi * 2
            shape[n.output[0]] = (ci, ho, wo)
            ops.append(dict(kind=KIND_RESIZE, node=n, ci=ci, hi=hi, wi=wi,
                            co=ci, ho=ho, wo=wo, stride=1,
                            src=n.input[0], dst=n.output[0]))

        elif n.op_type == "Add":
            a, b = n.input[0], n.input[1]
            ci, hi, wi = shape[a]
            shape[n.output[0]] = (ci, hi, wi)
            ops.append(dict(kind=KIND_ADD, node=n, ci=ci, hi=hi, wi=wi,
                            co=ci, ho=hi, wo=wi, stride=1,
                            src=a, src2=b, dst=n.output[0]))

        else:
            unsupported.append(n.op_type)
            if n.input and n.input[0] in shape:
                shape[n.output[0]] = shape[n.input[0]]

    return ops, shape, unsupported


def buf_bytes(c, h, w):
    """NHWC with channels padded to the engine's 32-channel word."""
    return ((c + 31) // 32) * 32 * h * w


def allocate(ops):
    """Liveness-based buffer allocation over the lowered op list."""
    last_use = {}
    for i, o in enumerate(ops):
        for key in ("src", "src2"):
            if o.get(key):
                last_use[o[key]] = i
    produced = {o["dst"]: i for i, o in enumerate(ops)}
    # a tensor consumed by nothing in the backbone feeds the heads: keep it
    for t, i in produced.items():
        last_use.setdefault(t, len(ops))

    live, peak, peak_at = {}, 0, -1
    for i, o in enumerate(ops):
        live[o["dst"]] = buf_bytes(o["co"], o["ho"], o["wo"])
        tot = sum(live.values())
        if tot > peak:
            peak, peak_at = tot, i
        for t in list(live):
            if last_use.get(t, -1) <= i:
                del live[t]
    return peak, peak_at, len(ops)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--h", type=int, default=360)
    ap.add_argument("--w", type=int, default=640)
    args = ap.parse_args()

    ops, shape, unsupported = lower(args.model, args.h, args.w)

    print(f"=== lowered backbone: {len(ops)} engine ops at {args.w}x{args.h} ===")
    counts, padded, real = {}, 0, 0
    for o in ops:
        counts[o["kind"]] = counts.get(o["kind"], 0) + 1
        if o["kind"] in (KIND_PW, KIND_DW):
            n = o["node"]
            kh = 3 if (o["kind"] == KIND_DW or o.get("dense3x3")) else 1
            if o["kind"] == KIND_DW:
                real += o["ci"] * kh * kh * o["ho"] * o["wo"]
                padded += ((o["ci"] + 31) // 32 * 32) * kh * kh * o["ho"] * o["wo"]
            else:
                icg = o["ci"] * (kh * kh)
                real += o["co"] * icg * o["ho"] * o["wo"]
                padded += (((o["co"] + COUT_TILE - 1) // COUT_TILE) * COUT_TILE) * \
                          (((icg + CIN_TILE - 1) // CIN_TILE) * CIN_TILE) * o["ho"] * o["wo"]
    for k in sorted(counts):
        print(f"  {KIND_NAME[k]:8s} {counts[k]}")
    if unsupported:
        print(f"  NIEOBSLUGIWANE: {sorted(set(unsupported))}")

    print(f"\nMAC realne  {real/1e6:8.1f}M")
    print(f"MAC z dopelnieniem {padded/1e6:8.1f}M   narzut {100*(padded/real-1):.0f}%")

    peak, at, n = allocate(ops)
    print(f"\nszczyt zywych aktywacji: {peak/1024:.0f} KB (przy op {at}/{n})")


if __name__ == "__main__":
    main()
