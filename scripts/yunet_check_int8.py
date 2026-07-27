#!/usr/bin/env python3
"""Does the int8 backbone still detect the face?

Cosine similarity on feature maps is a proxy. This runs the real thing:
the engine's 61 lowered ops in int8, dequantised, then the CPU-side head
ops (Transpose/Reshape/Sigmoid) in fp32, and compares the 12 model outputs
against a pure fp32 pass -- confidence at the detection peak and where that
peak is, which is what actually decides whether a face is found.

Usage: yunet_check_int8.py --model <onnx> --calib DIR --image IMG
"""

import argparse
import glob
import os
import sys

import numpy as np
import onnx
from onnx import numpy_helper

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from yunet_lower import lower
from yunet_ref import run as fp_run, attr
from yunet_compile import fp_forward, assign_scales, quantize, int_forward, INT8_MAX


def heads_fp32(model_path, backbone_vals):
    """Run whatever the lowering left on the CPU, starting from tensors the
    backbone already produced."""
    g = onnx.load(model_path).graph
    inits = {i.name: numpy_helper.to_array(i) for i in g.initializer}
    vals = dict(backbone_vals)
    for n in g.node:
        if n.output[0] in vals:
            continue
        t = n.op_type
        if any(i not in vals and i not in inits for i in n.input if i):
            continue
        if t == "Sigmoid":
            vals[n.output[0]] = 1.0 / (1.0 + np.exp(-vals[n.input[0]]))
        elif t == "Transpose":
            perm = attr(n, "perm")
            p = [q - 1 for q in perm if q != 0]
            vals[n.output[0]] = np.transpose(vals[n.input[0]], p)
        elif t == "Reshape":
            shape = inits[n.input[1]].tolist()
            vals[n.output[0]] = vals[n.input[0]].reshape([s for s in shape[1:]])
        elif t == "Concat":
            ax = attr(n, "axis", 0)
            vals[n.output[0]] = np.concatenate([vals[i] for i in n.input],
                                               axis=ax - 1 if ax > 0 else ax)
    return {o.name: vals[o.name] for o in g.output if o.name in vals}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--calib", required=True)
    ap.add_argument("--image", required=True)
    ap.add_argument("--h", type=int, default=384)
    ap.add_argument("--w", type=int, default=640)
    args = ap.parse_args()

    import cv2
    ops, _, _ = lower(args.model, args.h, args.w)

    frames = [cv2.resize(cv2.imread(p), (args.w, args.h))
              for p in sorted(glob.glob(os.path.join(args.calib, "*.png")))]
    ranges = {}
    for im in frames:
        fp_forward(args.model, ops, im.astype(np.float32).transpose(2, 0, 1), ranges)
    in_scale = max(float(np.abs(im.astype(np.float32)).max()) for im in frames) / INT8_MAX
    scale = assign_scales(ops, ranges, in_scale)
    qops = quantize(args.model, ops, scale)

    test = cv2.resize(cv2.imread(args.image), (args.w, args.h))
    x = test.astype(np.float32).transpose(2, 0, 1)
    xq = np.clip(np.round(x / in_scale), -INT8_MAX, INT8_MAX).astype(np.int8)

    ivals = int_forward(qops, xq)
    deq = {t: v.astype(np.float32) * scale[t] for t, v in ivals.items()}

    ref = fp_run(args.model, x)
    got = heads_fp32(args.model, deq)

    print(f"{'wyjscie':10} {'ksztalt':>14} {'max fp32':>10} {'max int8':>10} {'ten sam arg':>12}")
    for name in ref:
        if name not in got:
            print(f"{name:10} BRAK -- nie wyliczone ze sciezki int8")
            continue
        a, b = np.asarray(ref[name]).reshape(-1), np.asarray(got[name]).reshape(-1)
        same = int(np.argmax(a)) == int(np.argmax(b))
        print(f"{name:10} {str(np.asarray(ref[name]).shape):>14} "
              f"{a.max():10.4f} {b.max():10.4f} {str(same):>12}")

    # detection-level check: peak of obj*cls per scale, which is what the
    # decoder thresholds on
    print()
    for s in (8, 16, 32):
        ka, kb = f"cls_{s}", f"obj_{s}"
        if ka not in got or kb not in got:
            continue
        pa = (np.asarray(ref[ka]).reshape(-1) * np.asarray(ref[kb]).reshape(-1))
        pb = (np.asarray(got[ka]).reshape(-1) * np.asarray(got[kb]).reshape(-1))
        ia, ib = int(np.argmax(pa)), int(np.argmax(pb))
        print(f"skala {s:2d}: fp32 peak={pa[ia]:.4f} @ {ia}   int8 peak={pb[ib]:.4f} @ {ib}"
              f"   {'ZGODNE' if ia == ib else 'INNA POZYCJA'}")


if __name__ == "__main__":
    main()
