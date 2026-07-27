#!/usr/bin/env python3
"""fp32 numpy reference for YuNet, validated against cv2.dnn.

This is the foundation the quantised compiler is built on: if this forward
pass does not reproduce OpenCV's outputs bit-for-bit-ish (fp32 tolerance),
nothing downstream -- ranges, quantisation, goldens -- is trustworthy.

Deliberately implements the ops the ENGINE will run (Conv/Relu/MaxPool/
Resize/Add) in the same order the lowering emits them, plus the head ops
(Transpose/Reshape/Sigmoid) that stay on the CPU, so the same code can
later be reused to produce per-layer goldens.

Usage: yunet_ref.py --model <onnx> [--image <jpg>] [--h 360 --w 640]
"""

import argparse
import numpy as np
import onnx
from onnx import numpy_helper


def attr(node, name, default=None):
    for a in node.attribute:
        if a.name == name:
            if a.ints:
                return list(a.ints)
            if a.type == onnx.AttributeProto.INT:
                return a.i
            if a.type == onnx.AttributeProto.FLOAT:
                return a.f
            if a.type == onnx.AttributeProto.STRING:
                return a.s.decode()
    return default


def conv2d(x, W, b, stride, pad, group):
    """x: (C,H,W) float32. Straightforward, correctness over speed."""
    C, H, Wd = x.shape
    OC, ICG, KH, KW = W.shape
    if pad:
        x = np.pad(x, ((0, 0), (pad, pad), (pad, pad)))
    Hp, Wp = x.shape[1], x.shape[2]
    OH = (Hp - KH) // stride + 1
    OW = (Wp - KW) // stride + 1
    out = np.empty((OC, OH, OW), dtype=np.float32)
    ocg = OC // group
    for g in range(group):
        xs = x[g * ICG:(g + 1) * ICG]
        # im2col for this group
        cols = np.empty((ICG * KH * KW, OH * OW), dtype=np.float32)
        idx = 0
        for c in range(ICG):
            for kh in range(KH):
                for kw in range(KW):
                    cols[idx] = xs[c, kh:kh + stride * OH:stride,
                                   kw:kw + stride * OW:stride].reshape(-1)
                    idx += 1
        Wg = W[g * ocg:(g + 1) * ocg].reshape(ocg, -1)
        out[g * ocg:(g + 1) * ocg] = (Wg @ cols).reshape(ocg, OH, OW)
    return out + b.reshape(-1, 1, 1)


def maxpool2x2(x):
    C, H, W = x.shape
    H2, W2 = H // 2, W // 2
    v = x[:, :H2 * 2, :W2 * 2].reshape(C, H2, 2, W2, 2)
    return v.max(axis=(2, 4))


def resize_nearest2x(x):
    return np.repeat(np.repeat(x, 2, axis=1), 2, axis=2)


def run(model_path, x):
    """x: (3,H,W) float32, already in the model's expected input scaling."""
    g = onnx.load(model_path).graph
    inits = {i.name: numpy_helper.to_array(i) for i in g.initializer}
    vals = {g.input[0].name: x}

    for n in g.node:
        t = n.op_type
        if t == "Conv":
            W = inits[n.input[1]].astype(np.float32)
            b = (inits[n.input[2]].astype(np.float32) if len(n.input) > 2
                 else np.zeros(W.shape[0], np.float32))
            pads = attr(n, "pads", [0, 0, 0, 0])
            st = attr(n, "strides", [1, 1])
            grp = attr(n, "group", 1) or 1
            vals[n.output[0]] = conv2d(vals[n.input[0]], W, b, st[0], pads[0], grp)
        elif t == "Relu":
            vals[n.output[0]] = np.maximum(vals[n.input[0]], 0)
        elif t == "MaxPool":
            vals[n.output[0]] = maxpool2x2(vals[n.input[0]])
        elif t == "Resize":
            vals[n.output[0]] = resize_nearest2x(vals[n.input[0]])
        elif t == "Add":
            vals[n.output[0]] = vals[n.input[0]] + vals[n.input[1]]
        elif t == "Sigmoid":
            vals[n.output[0]] = 1.0 / (1.0 + np.exp(-vals[n.input[0]]))
        elif t == "Transpose":
            perm = attr(n, "perm")
            v = vals[n.input[0]]
            # stored without the batch dim; ONNX perm includes it
            p = [q - 1 for q in perm if q != 0]
            vals[n.output[0]] = np.transpose(v, p)
        elif t == "Reshape":
            shape = inits[n.input[1]].tolist()
            v = vals[n.input[0]]
            tgt = [s for s in shape[1:]]           # drop batch
            vals[n.output[0]] = v.reshape(tgt)
        elif t == "Concat":
            ax = attr(n, "axis", 0)
            vals[n.output[0]] = np.concatenate(
                [vals[i] for i in n.input], axis=ax - 1 if ax > 0 else ax)
        else:
            raise NotImplementedError(f"op {t}")
    return {o.name: vals[o.name] for o in g.output}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--h", type=int, default=360)
    ap.add_argument("--w", type=int, default=640)
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()

    rng = np.random.default_rng(args.seed)
    img = rng.integers(0, 256, (args.h, args.w, 3), dtype=np.uint8)
    x = img.astype(np.float32).transpose(2, 0, 1)   # YuNet takes raw BGR

    mine = run(args.model, x)

    import cv2
    net = cv2.dnn.readNetFromONNX(args.model)
    net.setInput(cv2.dnn.blobFromImage(img))
    names = list(mine.keys())
    ref = net.forward(names)

    print(f"{'wyjscie':10} {'ksztalt':>18} {'max |roznica|':>14} {'rel':>10}")
    worst = 0.0
    for name, r in zip(names, ref):
        a = mine[name]
        r = np.asarray(r)
        if r.shape != a.shape:
            r = r.reshape(a.shape)
        d = np.abs(a - r).max()
        scale = max(np.abs(r).max(), 1e-9)
        worst = max(worst, d / scale)
        print(f"{name:10} {str(a.shape):>18} {d:14.3e} {d/scale:10.2e}")
    print(f"\nnajgorsza roznica wzgledna: {worst:.2e}")
    print("OK" if worst < 1e-4 else "ROZBIEZNOSC -- referencja fp32 niewiarygodna")


if __name__ == "__main__":
    main()
