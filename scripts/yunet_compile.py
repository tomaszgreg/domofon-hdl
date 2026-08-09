#!/usr/bin/env python3
"""YuNet -> CNN engine blob (format v2) + per-layer goldens.

Mirrors sface_compile.py's arithmetic exactly -- same pick_m_shift, same
per-channel requant, same int8 range -- so the engine's existing requant
core needs no change. What is new is everything the graph forced:

  * three op kinds with no MACs (maxpool 2x2/2, resize nearest 2x, add),
  * byte offsets instead of a 4-way buffer select, because YuNet's feature
    pyramid has 9 multi-consumer tensors that will not fit an A/B ping-pong,
  * a scale constraint: an element-wise int8 add is only meaningful if both
    operands share a scale, so the two layers feeding each Add are forced
    onto a common output scale rather than each picking its own.

Input is 640x384. YuNet downsamples 32x and 360 (what the CPU path gets
after resizing a 16:9 frame to width 640) is not divisible by 32 -- at that
height the pyramid mismatches and cv2.dnn refuses. See
docs/cnn_engine_format.md §v2.

Usage:
  yunet_compile.py --model <onnx> --out yunet_blob.bin [--golden DIR]
                   [--h 384 --w 640] [--calib IMG ...]
"""

import argparse
import json
import os
import struct
import sys

import numpy as np
import onnx
from onnx import numpy_helper

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from yunet_lower import (lower, KIND_PW, KIND_DW, KIND_MAXPOOL, KIND_RESIZE,
                         KIND_ADD, KIND_NAME, buf_bytes)
from yunet_ref import conv2d, maxpool2x2, resize_nearest2x, attr

CIN_TILE, COUT_TILE = 32, 16
INT8_MAX = 127


def ceil_to(x, m):
    return ((x + m - 1) // m) * m


def pick_m_shift(r, signed=False):
    """Identical to sface_compile.pick_m_shift -- the engine's requant core
    expects exactly this (m, shift) encoding."""
    sign = -1 if r < 0 else 1
    r = abs(r)
    if r < 2.0 ** -40:
        return 0, 1
    shift = 0
    while r * (1 << shift) < (1 << 14):
        shift += 1
        if shift > 46:
            return 0, 1
    m = int(round(r * (1 << shift)))
    if m >= (1 << 15):
        m //= 2
        shift -= 1
    assert (1 << 13) <= m < (1 << 15) and shift >= 1, (r, m, shift)
    if sign < 0:
        assert signed
        m = -m
    return m, shift


# ----------------------------------------------------------------------
# fp32 pass over the LOWERED op list, collecting per-tensor ranges
# ----------------------------------------------------------------------
def fp_forward(model_path, ops, x, ranges=None):
    g = onnx.load(model_path).graph
    inits = {i.name: numpy_helper.to_array(i) for i in g.initializer}
    vals = {ops[0]["src"]: x}

    for o in ops:
        if o["kind"] in (KIND_PW, KIND_DW):
            n = o["node"]
            W = inits[n.input[1]].astype(np.float32)
            b = (inits[n.input[2]].astype(np.float32) if len(n.input) > 2
                 else np.zeros(W.shape[0], np.float32))
            pads = attr(n, "pads", [0, 0, 0, 0])
            grp = attr(n, "group", 1) or 1
            y = conv2d(vals[o["src"]], W, b, o["stride"], pads[0], grp)
            if o.get("relu"):
                y = np.maximum(y, 0)
        elif o["kind"] == KIND_MAXPOOL:
            y = maxpool2x2(vals[o["src"]])
        elif o["kind"] == KIND_RESIZE:
            y = resize_nearest2x(vals[o["src"]])
        elif o["kind"] == KIND_ADD:
            y = vals[o["src"]] + vals[o["src2"]]
        else:
            raise NotImplementedError(o["kind"])
        vals[o["dst"]] = y
        if ranges is not None:
            r = float(np.abs(y).max())
            ranges[o["dst"]] = max(ranges.get(o["dst"], 0.0), r)
    return vals


# ----------------------------------------------------------------------
# scale assignment, with the Add constraint
# ----------------------------------------------------------------------
def assign_scales(ops, ranges, in_scale):
    """scale[tensor] = value of one int8 step.

    An element-wise int8 add is only meaningful if both operands share a
    scale, so each Add unifies its two producers onto max(range) -- pushed
    back into the producing layers' requant rather than fixed up at add time.
    """
    scale = {ops[0]["src"]: in_scale}
    for o in ops:
        scale[o["dst"]] = ranges[o["dst"]] / INT8_MAX

    # unify per Add: both inputs and the output share one scale
    for o in ops:
        if o["kind"] != KIND_ADD:
            continue
        group = [o["src"], o["src2"], o["dst"]]
        s = max(scale[t] for t in group)
        for t in group:
            scale[t] = s

    # maxpool / resize cannot change scale (max and copy of int8 values)
    for o in ops:
        if o["kind"] in (KIND_MAXPOOL, KIND_RESIZE):
            scale[o["dst"]] = scale[o["src"]]
    # ...and the Add unification above may have moved a scale that a
    # maxpool/resize then has to match; iterate until stable
    for _ in range(len(ops)):
        changed = False
        for o in ops:
            if o["kind"] in (KIND_MAXPOOL, KIND_RESIZE):
                if scale[o["dst"]] != scale[o["src"]]:
                    s = max(scale[o["dst"]], scale[o["src"]])
                    scale[o["dst"]] = scale[o["src"]] = s
                    changed = True
            elif o["kind"] == KIND_ADD:
                s = max(scale[o["src"]], scale[o["src2"]], scale[o["dst"]])
                for t in (o["src"], o["src2"], o["dst"]):
                    if scale[t] != s:
                        scale[t] = s
                        changed = True
        if not changed:
            break
    else:
        raise RuntimeError("scale unification did not converge")
    return scale


def quantize(model_path, ops, scale):
    g = onnx.load(model_path).graph
    inits = {i.name: numpy_helper.to_array(i) for i in g.initializer}
    q = []
    for o in ops:
        if o["kind"] not in (KIND_PW, KIND_DW):
            q.append(dict(op=o))
            continue
        n = o["node"]
        W = inits[n.input[1]].astype(np.float64)
        b = (inits[n.input[2]].astype(np.float64) if len(n.input) > 2
             else np.zeros(W.shape[0]))
        s_in, s_out = scale[o["src"]], scale[o["dst"]]

        # per-output-channel weight scale
        OC = W.shape[0]
        wmax = np.abs(W.reshape(OC, -1)).max(axis=1)
        wmax[wmax == 0] = 1e-12
        s_w = wmax / INT8_MAX
        Wq = np.clip(np.round(W / s_w.reshape(-1, *([1] * (W.ndim - 1)))),
                     -INT8_MAX, INT8_MAX).astype(np.int8)
        bias = np.round(b / (s_in * s_w)).astype(np.int64)

        r = (s_in * s_w) / s_out
        m_pos, sh_pos, m_neg, sh_neg = [], [], [], []
        for c in range(OC):
            mp, sp = pick_m_shift(r[c])
            m_pos.append(mp); sh_pos.append(sp)
            if o.get("relu"):
                m_neg.append(0); sh_neg.append(1)      # ReLU: negatives -> 0
            else:
                m_neg.append(mp); sh_neg.append(sp)    # identity
        q.append(dict(op=o, Wq=Wq, bias=bias,
                      m_pos=np.array(m_pos), sh_pos=np.array(sh_pos),
                      m_neg=np.array(m_neg), sh_neg=np.array(sh_neg),
                      out_scale=s_out))
    return q


def _requant_ch(acc, m, sh):
    t = acc * m[:, None, None]
    t = (t + (np.int64(1) << (sh[:, None, None] - 1))) >> sh[:, None, None]
    return np.clip(t, -INT8_MAX, INT8_MAX)


def int_forward(qops, x_q, goldens=None):
    """Bit-exact integer pipeline, NCHW int64 carriers."""
    vals = {qops[0]["op"]["src"]: x_q.astype(np.int64)}
    for L in qops:
        o = L["op"]
        x = vals[o["src"]]
        if o["kind"] == KIND_MAXPOOL:
            C, H, W = x.shape
            H2, W2 = H // 2, W // 2
            y = x[:, :H2 * 2, :W2 * 2].reshape(C, H2, 2, W2, 2).max(axis=(2, 4))
        elif o["kind"] == KIND_RESIZE:
            y = np.repeat(np.repeat(x, 2, axis=1), 2, axis=2)
        elif o["kind"] == KIND_ADD:
            y = np.clip(x + vals[o["src2"]], -INT8_MAX, INT8_MAX)
        else:
            Wq, stride = L["Wq"], o["stride"]
            n = o["node"]
            pads = attr(n, "pads", [0, 0, 0, 0])
            p = pads[0]
            C, H, W = x.shape
            if o["kind"] == KIND_DW:
                xp = np.pad(x, ((0, 0), (p, p), (p, p)))
                OH, OW = o["ho"], o["wo"]
                acc = np.zeros((C, OH, OW), dtype=np.int64)
                Wd = Wq.reshape(C, 3, 3)
                for kh in range(3):
                    for kw in range(3):
                        acc += Wd[:, kh, kw][:, None, None] * \
                            xp[:, kh:kh + OH * stride:stride, kw:kw + OW * stride:stride]
            else:
                OC, ICG, KH, KW = Wq.shape
                xp = np.pad(x, ((0, 0), (p, p), (p, p))) if p else x
                OH, OW = o["ho"], o["wo"]
                cols = np.empty((ICG * KH * KW, OH * OW), dtype=np.int64)
                idx = 0
                for c in range(ICG):
                    for kh in range(KH):
                        for kw in range(KW):
                            cols[idx] = xp[c, kh:kh + stride * OH:stride,
                                           kw:kw + stride * OW:stride].reshape(-1)
                            idx += 1
                acc = (Wq.astype(np.int64).reshape(OC, -1) @ cols).reshape(OC, OH, OW)
            acc += L["bias"][:, None, None]
            assert np.abs(acc).max() < (1 << 31), f"acc overflow at {o['dst']}"
            y = np.where(acc >= 0,
                         _requant_ch(acc, L["m_pos"], L["sh_pos"]),
                         _requant_ch(acc, L["m_neg"], L["sh_neg"]))
        vals[o["dst"]] = y
        if goldens is not None:
            goldens.append((o["dst"], y.copy()))
    return vals


# ----------------------------------------------------------------------
# buffer allocation: first-fit over liveness, inside one activation buffer
# ----------------------------------------------------------------------
def allocate(ops, reuse=True):
    """Liveness-based first-fit. reuse=False disables hole reuse so every
    tensor keeps its own region -- 14.8MB instead of 3.75MB, but then every
    layer's golden survives to the end and the testbench can check all 61
    instead of only the last writer of each buffer. Verification mode, not
    production."""
    last = {}
    for i, o in enumerate(ops):
        for k in ("src", "src2"):
            if o.get(k):
                last[o[k]] = i
    for o in ops:
        last.setdefault(o["dst"], len(ops))

    free = []                       # list of (off, size) holes
    placed = {}                     # tensor -> (off, size)
    high = 0
    live = {}
    for i, o in enumerate(ops):
        size = ceil_to(buf_bytes(o["co"], o["ho"], o["wo"]), 64)
        off = None
        for j, (fo, fs) in enumerate(free if reuse else []):
            if fs >= size:
                off = fo
                if fs > size:
                    free[j] = (fo + size, fs - size)
                else:
                    free.pop(j)
                break
        if off is None:
            off, high = high, high + size
        placed[o["dst"]] = (off, size)
        live[o["dst"]] = i
        for t in list(live):
            if last.get(t, -1) <= i and t != o["dst"]:
                if reuse:
                    free.append(placed[t])
                del live[t]
        free.sort()
    return placed, high


def emit_blob(qops, placed, in_scale, act_bytes, in_c, in_h, in_w, out_names):
    payload = bytearray()

    def align(n):
        while len(payload) % n:
            payload.append(0)

    descs = []
    for L in qops:
        o = L["op"]
        w_addr = p_addr = 0
        if o["kind"] in (KIND_PW, KIND_DW):
            align(64)
            w_addr = len(payload)
            if o["kind"] == KIND_DW:
                # rows padded to the core's 32-channel tile: it reads a full
                # tile regardless of how many channels are real, and emitting
                # only the real ones left it reading whatever followed in the
                # blob. SFace never showed this -- its DW layers are 32/64/...
                # channels, always a whole number of tiles.
                C = L["Wq"].shape[0]
                Cp = ceil_to(C, CIN_TILE)
                Wp = np.zeros((Cp, 16), dtype=np.int8)
                Wp[:C, :9] = L["Wq"].reshape(C, 9)
                payload.extend(Wp.tobytes())
            else:
                # dense 3x3 and 1x1 alike become [OC][IC*KH*KW] in im2col
                # channel order (ky,kx,c) -- same convention the engine's
                # expander produces for SFace's first layer
                OC, ICG, KH, KW = L["Wq"].shape
                Wm = L["Wq"].transpose(0, 2, 3, 1).reshape(OC, KH * KW * ICG)
                ocp, icp = ceil_to(OC, COUT_TILE), ceil_to(Wm.shape[1], CIN_TILE)
                Wp = np.zeros((ocp, icp), dtype=np.int8)
                Wp[:OC, :Wm.shape[1]] = Wm
                tiles = Wp.reshape(ocp // COUT_TILE, COUT_TILE,
                                   icp // CIN_TILE, CIN_TILE).transpose(0, 2, 1, 3)
                payload.extend(tiles.tobytes())
            align(64)
            p_addr = len(payload)
            # same padding rule for the per-channel requant params: the DW
            # core loads a 32-entry tile, the PW core a 16-entry oc tile.
            n_real = L["Wq"].shape[0]
            n_par = (ceil_to(n_real, CIN_TILE) if o["kind"] == KIND_DW
                     else ceil_to(n_real, COUT_TILE))
            for c in range(n_par):
                if c < n_real:
                    payload.extend(struct.pack("<iHhBB6x", int(L["bias"][c]),
                                               int(L["m_pos"][c]), int(L["m_neg"][c]),
                                               int(L["sh_pos"][c]), int(L["sh_neg"][c])))
                else:
                    # padding channel: bias 0, multiplier 0 -> requant emits 0,
                    # which is what the golden has there
                    payload.extend(struct.pack("<iHhBB6x", 0, 0, 0, 1, 1))
        descs.append((L, w_addr, p_addr))

    n = len(descs)
    hdr_and_descs = 64 + n * 64
    desc_bytes = bytearray()
    for L, w_addr, p_addr in descs:
        o = L["op"]
        src_off = 0 if o["src"] not in placed else placed[o["src"]][0]
        src_sel = 2 if o["src"] not in placed else 0        # 2 = input buffer
        dst_off = placed[o["dst"]][0]
        src2_off = placed[o["src2"]][0] if o.get("src2") else 0
        kh = 3 if (o["kind"] == KIND_DW or o.get("dense3x3")) else 1
        # pad only means anything to the DW core; a dense 3x3 lowered to PW
        # over im2col patches has its padding baked into the expansion
        pad = 1 if o["kind"] == KIND_DW else 0
        if o.get("dense3x3"):
            # already expanded onto the output grid, so the core sees a
            # 1:1 pointwise layer
            d_ih, d_iw, d_st = o["ho"], o["wo"], 1
        else:
            d_ih, d_iw, d_st = o["hi"], o["wi"], o["stride"]
        fields = [o["kind"], o["ci"], d_ih, d_iw, o["co"], o["ho"], o["wo"],
                  d_st,
                  (w_addr + hdr_and_descs) if o["kind"] in (KIND_PW, KIND_DW) else 0,
                  (p_addr + hdr_and_descs) if o["kind"] in (KIND_PW, KIND_DW) else 0,
                  src_sel, 0, pad, src_off, dst_off, src2_off]
        desc_bytes.extend(struct.pack("<16I", *fields))

    blob_size = hdr_and_descs + len(payload)
    header = struct.pack("<4I3II f I 24x",
                         0x4E4E4344, 2, n, blob_size,
                         in_c, in_h, in_w, len(out_names),
                         in_scale, act_bytes)
    assert len(header) == 64
    return bytes(header) + bytes(desc_bytes) + bytes(payload)


def head_map(model_path, ops):
    """Map each ONNX graph output (cls_8, obj_16, bbox_32, kps_8, ...) to the
    engine op that produces it.

    The lowering stops at the first head op, so the tensor the CPU-side
    Transpose/Reshape/Sigmoid chain consumes is what the engine actually
    leaves in the activation buffer. Walking back from the named output to
    the producing Conv is the only reliable way round: cls and obj are both
    1-channel at every scale, so shape alone cannot tell them apart -- and
    they do NOT appear in the order the channel counts suggest (the graph
    emits cls, bbox, obj, kps).
    """
    g = onnx.load(model_path).graph
    produced_by = {o: n for n in g.node for o in n.output}
    conv_out = {n.output[0] for n in g.node if n.op_type == "Conv"}

    def back(t, depth=0):
        if t in conv_out:
            return t
        if t not in produced_by or depth > 12:
            return None
        for i in produced_by[t].input:
            r = back(i, depth + 1)
            if r:
                return r
        return None

    by_dst = {o["dst"]: o for o in ops}
    heads = {}
    for out in g.output:
        t = back(out.name)
        if t is None or t not in by_dst:
            continue
        heads[out.name] = (t, by_dst[t])
    return heads


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--golden")
    ap.add_argument("--h", type=int, default=384)
    ap.add_argument("--w", type=int, default=640)
    ap.add_argument("--calib", nargs="*", default=[])
    ap.add_argument("--golden-image",
                    help="frame to build the goldens from; use a real 16:9 camera "
                         "frame with --golden-letterbox")
    ap.add_argument("--golden-letterbox", action="store_true",
                    help="build the golden frame the way production does "
                         "(aspect-preserving resize plus black rows) instead of "
                         "stretching it; calibration and the blob are untouched")
    ap.add_argument("--no-buffer-reuse", action="store_true",
                    help="kazdy tensor dostaje wlasny obszar (14.8MB) -- pozwala testbenchowi sprawdzic wszystkie warstwy zamiast tylko ostatniego zapisu do bufora")
    args = ap.parse_args()

    ops, _, unsupported = lower(args.model, args.h, args.w)
    if unsupported:
        sys.exit(f"nieobslugiwane operacje w backbone: {sorted(set(unsupported))}")
    print(f"lowered: {len(ops)} operacji silnika przy {args.w}x{args.h}")

    # --- calibration ---
    import cv2
    frames = []
    for p in args.calib:
        im = cv2.imread(p)
        if im is None:
            sys.exit(f"nie wczytano {p}")
        frames.append(cv2.resize(im, (args.w, args.h)))
    if not frames:
        rng = np.random.default_rng(0)
        for k in range(3):
            frames.append(rng.integers(0, 256, (args.h, args.w, 3), dtype=np.uint8))
        print("UWAGA: brak obrazow kalibracyjnych, uzywam szumu -- zakresy beda zle")

    ranges = {}
    for im in frames:
        x = im.astype(np.float32).transpose(2, 0, 1)
        fp_forward(args.model, ops, x, ranges)
    in_scale = max(float(np.abs(im.astype(np.float32)).max()) for im in frames) / INT8_MAX

    scale = assign_scales(ops, ranges, in_scale)
    qops = quantize(args.model, ops, scale)

    # --- int8 pass on the first frame, and how far it drifts from fp32 ---
    #
    # --golden-letterbox changes ONLY this frame, never the calibration set, so
    # in_scale and every per-layer scale -- and therefore the blob -- come out
    # byte-identical to a normal run. That is the point: it lets the testbench
    # exercise the geometry production actually feeds (aspect-preserving resize
    # plus black rows at the bottom) against the very blob production runs,
    # rather than the stretched frame the calibration path builds.
    if args.golden_letterbox:
        # --golden-image matters here: the calibration set is already 640x384,
        # so letterboxing it produces zero black rows and tests nothing new.
        # Point this at a real 16:9 camera frame to get the 640x360 + 24 rows
        # production actually feeds.
        src = cv2.imread(args.golden_image or args.calib[0])
        if src is None:
            sys.exit(f"nie wczytano obrazu wzorcowego {args.golden_image}")
        h_fit = int(round(src.shape[0] * (args.w / src.shape[1])))
        h_fit = min(h_fit, args.h)
        box = np.zeros((args.h, args.w, 3), np.uint8)
        box[:h_fit] = cv2.resize(src, (args.w, h_fit))
        print(f"goldeny z letterboxa: {args.w}x{h_fit} + {args.h - h_fit} czarnych wierszy")
        x0 = box.astype(np.float32).transpose(2, 0, 1)
    else:
        x0 = frames[0].astype(np.float32).transpose(2, 0, 1)
    xq = np.clip(np.round(x0 / in_scale), -INT8_MAX, INT8_MAX).astype(np.int8)
    goldens = []
    ivals = int_forward(qops, xq, goldens)
    fvals = fp_forward(args.model, ops, x0)

    print(f"\n{'op':>3} {'kind':8} {'ksztalt':>16} {'cos':>7}")
    worst = 1.0
    for i, (name, y) in enumerate(goldens):
        f = fvals[name].reshape(-1).astype(np.float64)
        q = y.reshape(-1).astype(np.float64) * scale[name]
        c = float(f @ q / (np.linalg.norm(f) * np.linalg.norm(q) + 1e-12))
        worst = min(worst, c)
        if i < 6 or i >= len(goldens) - 4:
            print(f"{i:3d} {KIND_NAME[ops[i]['kind']]:8s} {str(y.shape):>16} {c:7.4f}")
    print(f"\nnajgorsze cos(fp32, int8) w backbone: {worst:.4f}")

    placed, act_bytes = allocate(ops, reuse=not args.no_buffer_reuse)
    print(f"bufor aktywacji: {act_bytes/1024:.0f} KB, {len(placed)} tensorow")

    blob = emit_blob(qops, placed, in_scale, act_bytes, 3, args.h, args.w,
                     [o["dst"] for o in ops[-1:]])
    with open(args.out, "wb") as f:
        f.write(blob)
    print(f"blob: {args.out}, {len(blob)} bajtow, {len(ops)} deskryptorow")

    # Head metadata for the host side. The blob header records only one
    # output (ops[-1]), which is enough for SFace's single embedding but
    # useless for a detector with 12 heads -- and the int8 scales live
    # nowhere on disk at all, so without this file the host cannot
    # dequantise anything it reads back.
    heads = head_map(args.model, ops)
    meta = {"in_w": args.w, "in_h": args.h, "in_scale": in_scale,
            "act_bytes": act_bytes, "heads": {}}
    for name, (tensor, o) in sorted(heads.items()):
        off, _ = placed[tensor]
        meta["heads"][name] = {
            "off": off, "c": o["co"], "h": o["ho"], "w": o["wo"],
            "tiles": (o["co"] + 31) // 32,
            "stride": args.w // o["wo"],
            "scale": float(scale[tensor]),
        }
    meta_path = os.path.splitext(args.out)[0] + "_heads.json"
    with open(meta_path, "w") as f:
        json.dump(meta, f, indent=2, sort_keys=True)
    print(f"metadane glowic: {meta_path}, {len(meta['heads'])} wyjsc")
    if len(meta["heads"]) != 12:
        print(f"UWAGA: oczekiwano 12 glowic, znaleziono {len(meta['heads'])}")

    if args.golden:
        os.makedirs(args.golden, exist_ok=True)
        xq.transpose(1, 2, 0).astype(np.int8).tofile(
            os.path.join(args.golden, "input_int8.bin"))

        # The compact form the fabric expander reads: 4 bytes per pixel
        # (3 channels + one pad), which is what CNNQuantizeInputCompact builds
        # on the host and what the pre-processor writes. Emitted here so the
        # golden set is self-contained -- compact_yunet.bin used to appear from
        # nowhere, and a testbench fed a compact image from a DIFFERENT run than
        # its goldens would fail in a way that looks exactly like an engine bug.
        hwc = xq.transpose(1, 2, 0).astype(np.int8)
        compact = np.zeros((hwc.shape[0], hwc.shape[1], 4), np.int8)
        compact[:, :, :3] = hwc
        compact.tofile(os.path.join(args.golden, "compact_yunet.bin"))

        # im2col-expanded input, NHWC with the 27 (ky,kx,c) channels padded
        # to 32. The engine's own expander is hardcoded to SFace's 112x112
        # (XP_W/XP_H in domofon_cnn_engine.sv), so until that is
        # parameterised the testbench feeds the expanded tensor directly.
        # NOT how production should work: expanded is 7.9MB at 640x384
        # against 0.7MB compact, which is exactly why the FPGA-side
        # expander exists.
        # im2col is built on the OUTPUT grid, not the input one: the PW core
        # has no stride -- it consumes activation-buffer pixels 1:1 -- so a
        # strided dense conv has to be strided here instead. SFace's first
        # layer is stride 1 so this never came up; YuNet's is stride 2, and
        # expanding on the input grid produced a 384x640 tensor for a layer
        # whose golden is 192x320.
        H, W = args.h, args.w
        st = ops[0]["stride"]
        OH, OW = ops[0]["ho"], ops[0]["wo"]
        pad = np.zeros((3, H + 2, W + 2), dtype=np.int8)
        pad[:, 1:H + 1, 1:W + 1] = xq
        exp = np.zeros((OH, OW, 32), dtype=np.int8)
        for ky in range(3):
            for kx in range(3):
                for c in range(3):
                    exp[:, :, (ky * 3 + kx) * 3 + c] = \
                        pad[c, ky:ky + st * OH:st, kx:kx + st * OW:st]
        exp.tofile(os.path.join(args.golden, "input_im2col.bin"))
        print(f"wejscie im2col: {exp.nbytes/1024/1024:.1f} MB (32 kanaly NHWC)")
        for i, (name, y) in enumerate(goldens):
            c, h, w = y.shape
            cp = ceil_to(c, CIN_TILE)
            g = np.zeros((h, w, cp), dtype=np.int8)
            g[:, :, :c] = y.transpose(1, 2, 0).astype(np.int8)
            g.tofile(os.path.join(args.golden, f"layer{i:02d}_out.bin"))
        print(f"goldeny: {args.golden}/layer00..{len(goldens)-1:02d}_out.bin (NHWC, kanaly do 32)")


if __name__ == "__main__":
    main()
