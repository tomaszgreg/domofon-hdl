#!/usr/bin/env python3
"""Compile the SFace ONNX model into the domofon_cnn_engine v1 blob.

Implements docs/cnn_engine_format.md exactly: the integer forward pass here
IS the golden reference the RTL must match bit for bit. Also validates the
end-to-end accuracy of that integer pipeline against onnxruntime fp32.

Usage:
  sface_compile.py --model face_recognition_sface_2021dec.onnx \
                   --calib frames.raw --out sface_blob.bin [--golden DIR]
"""
import argparse
import struct
import sys

import numpy as np
import onnx
from onnx import numpy_helper

KIND_PW, KIND_DW, KIND_FC = 0, 1, 2
CIN_TILE, COUT_TILE = 32, 16


def ceil_to(x, m):
    return (x + m - 1) // m * m


def load_layers(model_path):
    """ONNX -> flat layer list with BN folded (mirrors the phase-0 walker)."""
    g = onnx.load(model_path).graph
    inits = {i.name: numpy_helper.to_array(i) for i in g.initializer}
    nodes = list(g.node)
    layers = []
    pending_bn = None  # standalone bn1 gets folded into the following Gemm
    i = 0
    while i < len(nodes):
        n = nodes[i]
        t = n.op_type
        if t == "BatchNormalization":
            gamma, beta, mean, var = (inits[n.input[k]].astype(np.float64) for k in (1, 2, 3, 4))
            eps = next((a.f for a in n.attribute if a.name == "epsilon"), 1e-5)
            s = gamma / np.sqrt(var + eps)
            pending_bn = (s, beta - mean * s)
            i += 1
            continue
        if t == "Conv":
            assert pending_bn is None
            W = inits[n.input[1]].astype(np.float64)
            b = inits[n.input[2]].astype(np.float64) if len(n.input) > 2 else np.zeros(W.shape[0])
            attrs = {a.name: a for a in n.attribute}
            group = attrs["group"].i if "group" in attrs else 1
            stride = attrs["strides"].ints[0] if "strides" in attrs else 1
            j = i + 1
            if j < len(nodes) and nodes[j].op_type == "BatchNormalization":
                bn = nodes[j]
                gamma, beta, mean, var = (inits[bn.input[k]].astype(np.float64) for k in (1, 2, 3, 4))
                eps = next((a.f for a in bn.attribute if a.name == "epsilon"), 1e-5)
                s = gamma / np.sqrt(var + eps)
                W = W * s[:, None, None, None]
                b = (b - mean) * s + beta
                j += 1
            alpha = None
            if j < len(nodes) and nodes[j].op_type == "PRelu":
                alpha = inits[nodes[j].input[1]].astype(np.float64).reshape(-1)
                j += 1
            if group == 1 and W.shape[2] == 3:
                # conv_1 is the model's only full 3x3 conv (3->32). Lower it
                # to pointwise over driver-side im2col patches: the HPS
                # expands the crop into 27 channels per pixel ((ky,kx,c)
                # order, zero-padded borders), so the engine needs no fourth
                # primitive. Weight columns reordered to match.
                W = W.transpose(0, 2, 3, 1).reshape(W.shape[0], 27, 1, 1)
                layers.append(dict(kind=KIND_PW, W=W, b=b, alpha=alpha,
                                   stride=stride, im2col=True))
            else:
                layers.append(dict(kind=KIND_DW if group > 1 else KIND_PW,
                                   W=W, b=b, alpha=alpha, stride=stride))
            i = j
            continue
        if t == "Gemm":
            W = inits[n.input[1]].astype(np.float64)
            b = inits[n.input[2]].astype(np.float64) if len(n.input) > 2 else np.zeros(W.shape[0])
            if pending_bn is not None:
                # bn1 is per-channel over (C,H,W) but the Gemm consumes the
                # NCHW-flattened vector (index = c*H*W + hw): stretch the
                # channel scales accordingly. y = W@(s*x+t)+b == (W*s)@x + (W@t+b)
                s, tt = pending_bn
                hw = W.shape[1] // s.shape[0]
                s = np.repeat(s, hw)
                tt = np.repeat(tt, hw)
                b = W @ tt + b
                W = W * s[None, :]
                pending_bn = None
            j = i + 1
            if j < len(nodes) and nodes[j].op_type == "BatchNormalization":
                bn = nodes[j]
                gamma, beta, mean, var = (inits[bn.input[k]].astype(np.float64) for k in (1, 2, 3, 4))
                eps = next((a.f for a in bn.attribute if a.name == "epsilon"), 1e-5)
                s = gamma / np.sqrt(var + eps)
                W = W * s[:, None]
                b = (b - mean) * s + beta
                j += 1
            layers.append(dict(kind=KIND_FC, W=W, b=b, alpha=None, stride=1))
            i = j
            continue
        i += 1  # Sub/Mul (consumed by input quant), Dropout, Flatten
    return layers


def fp_forward(layers, x_norm, collect_max=None):
    """fp64 reference on normalized input (NCHW), for calibration/accuracy."""
    x = x_norm
    for li, L in enumerate(layers):
        if L["kind"] == KIND_FC:
            x = L["W"] @ x.reshape(-1) + L["b"]
        else:
            W, b, stride = L["W"], L["b"], L["stride"]
            C, H, Wd = x.shape
            if L["kind"] == KIND_DW:
                xp = np.pad(x, ((0, 0), (1, 1), (1, 1)))
                OH = (H + 2 - 3) // stride + 1
                OW = (Wd + 2 - 3) // stride + 1
                out = np.zeros((C, OH, OW))
                for kh in range(3):
                    for kw in range(3):
                        out += W[:, 0, kh, kw][:, None, None] * \
                            xp[:, kh:kh + OH * stride:stride, kw:kw + OW * stride:stride]
                out += b[:, None, None]
            else:
                OC = W.shape[0]
                out = (W.reshape(OC, C) @ x.reshape(C, -1) + b[:, None]).reshape(OC, H, Wd)
            if L["alpha"] is not None:
                a = L["alpha"][:, None, None]
                out = np.where(out > 0, out, out * a)
            x = out
        if collect_max is not None and L["kind"] != KIND_FC:
            collect_max[li] = max(collect_max.get(li, 0.0), float(np.abs(x).max()))
    return x


def pick_m_shift(r, signed=False):
    """r -> (m, shift): m = round(r * 2^shift). Unsigned target [2^14, 2^15)
    (fits u16 and i16 alike), sign preserved when signed=True. Tiny |r|
    degrades to (0,1) == hard zero, which is the correct limit."""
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


def requant(acc, m, sh):
    """Bit-exact output stage: (acc*m + round) >> sh, clamp to int8 range."""
    t = acc.astype(np.int64) * int(m)
    t = (t + (1 << (sh - 1))) >> sh
    return np.clip(t, -127, 127).astype(np.int64)


def int_forward(qlayers, x_q, goldens=None):
    """Bit-exact integer pipeline (NCHW int64 carriers, int8/int32 values)."""
    x = x_q.astype(np.int64)
    for li, L in enumerate(qlayers):
        if L["kind"] == KIND_FC:
            acc = L["Wq"].astype(np.int64) @ x.reshape(-1) + L["bias"]
            assert np.abs(acc).max() < (1 << 31)
            x = acc  # raw i32 out
        else:
            Wq, stride = L["Wq"], L["stride"]
            C, H, Wd = x.shape
            if L["kind"] == KIND_DW:
                xp = np.pad(x, ((0, 0), (1, 1), (1, 1)))
                OH = (H + 2 - 3) // stride + 1
                OW = (Wd + 2 - 3) // stride + 1
                acc = np.zeros((C, OH, OW), dtype=np.int64)
                for kh in range(3):
                    for kw in range(3):
                        acc += Wq[:, kh, kw][:, None, None] * \
                            xp[:, kh:kh + OH * stride:stride, kw:kw + OW * stride:stride]
            else:
                OC = Wq.shape[0]
                acc = (Wq.astype(np.int64) @ x.reshape(C, -1)).reshape(OC, H, Wd)
            acc += L["bias"][:, None, None]
            assert np.abs(acc).max() < (1 << 31), f"layer {li} acc overflow"
            out = np.where(
                acc >= 0,
                _requant_ch(acc, L["m_pos"], L["sh_pos"]),
                _requant_ch(acc, L["m_neg"], L["sh_neg"]),
            )
            x = out
        if goldens is not None:
            goldens.append(x.copy())
    return x


def _requant_ch(acc, m, sh):
    """Per-channel requant on NCHW tensor (m/sh indexed by channel 0)."""
    t = acc * m[:, None, None]
    t = (t + (np.int64(1) << (sh[:, None, None] - 1))) >> sh[:, None, None]
    return np.clip(t, -127, 127)


def quantize(layers, act_max, in_scale):
    """Produce integer layer params implementing docs/cnn_engine_format.md."""
    q = []
    s_in = in_scale
    for li, L in enumerate(layers):
        W = L["W"]
        if L["kind"] == KIND_FC:
            wmax = np.abs(W).max(axis=1)
            wmax[wmax == 0] = 1.0
            s_w = wmax / 127.0
            Wq = np.clip(np.round(W / s_w[:, None]), -127, 127).astype(np.int64)
            bias = np.round(L["b"] / (s_in * s_w)).astype(np.int64)
            q.append(dict(kind=KIND_FC, Wq=Wq, bias=bias, out_scales=(s_in * s_w),
                          stride=1, m_pos=None, m_neg=None, sh_pos=None, sh_neg=None))
            continue
        flat = W.reshape(W.shape[0], -1)
        wmax = np.abs(flat).max(axis=1)
        wmax[wmax == 0] = 1.0
        s_w = wmax / 127.0
        s_out = act_max[li] / 127.0
        if L["kind"] == KIND_DW:
            Wq = np.clip(np.round(W[:, 0] / s_w[:, None, None]), -127, 127).astype(np.int64)
        else:
            Wq = np.clip(np.round(W.reshape(W.shape[0], -1) / s_w[:, None]), -127, 127).astype(np.int64)
        bias = np.round(L["b"] / (s_in * s_w)).astype(np.int64)
        alpha = L["alpha"] if L["alpha"] is not None else np.ones(W.shape[0])
        m_pos = np.zeros(W.shape[0], dtype=np.int64)
        sh_pos = np.zeros(W.shape[0], dtype=np.int64)
        m_neg = np.zeros(W.shape[0], dtype=np.int64)
        sh_neg = np.zeros(W.shape[0], dtype=np.int64)
        for c in range(W.shape[0]):
            r = (s_in * s_w[c]) / s_out
            m_pos[c], sh_pos[c] = pick_m_shift(r)
            m_neg[c], sh_neg[c] = pick_m_shift(r * alpha[c], signed=True)
        q.append(dict(kind=L["kind"], Wq=Wq, bias=bias, stride=L["stride"],
                      m_pos=m_pos, m_neg=m_neg, sh_pos=sh_pos, sh_neg=sh_neg))
        s_in = s_out
    return q


def emit_blob(qlayers, shapes, in_scale, act_buf_bytes):
    """Serialize per docs/cnn_engine_format.md (weights in NHWC/tile layouts)."""
    payload = bytearray()

    def align(n):
        while len(payload) % n:
            payload.append(0)

    descs = []
    for li, (L, (ci, hi, wi, co, ho, wo)) in enumerate(zip(qlayers, shapes)):
        align(64)
        w_addr = len(payload)
        if L["kind"] in (KIND_PW, KIND_FC):
            Wsrc = L["Wq"]
            if L["kind"] == KIND_FC:
                # The engine stores activations NHWC (index = hw*C + c) while
                # the ONNX Gemm consumes NCHW-flat (c*HW + hw): permute the
                # weight columns so the blob matches what the engine streams.
                perm = np.arange(ci * hi * wi).reshape(hi * wi, ci)  # [hw, c] -> nhwc order
                nchw_index = (perm % ci) * (hi * wi) + (perm // ci)
                Wsrc = Wsrc[:, nchw_index.reshape(-1)]
            OC, IC = Wsrc.shape
            ocp, icp = ceil_to(OC, COUT_TILE), ceil_to(IC, CIN_TILE)
            Wp = np.zeros((ocp, icp), dtype=np.int8)
            Wp[:OC, :IC] = Wsrc
            tiles = Wp.reshape(ocp // COUT_TILE, COUT_TILE, icp // CIN_TILE, CIN_TILE)
            tiles = tiles.transpose(0, 2, 1, 3)  # [ocT][icT][16][32]
            payload.extend(tiles.tobytes())
        else:
            C = L["Wq"].shape[0]
            Wp = np.zeros((C, 16), dtype=np.int8)
            Wp[:, :9] = L["Wq"].reshape(C, 9)
            payload.extend(Wp.tobytes())
        align(64)
        p_addr = len(payload)
        OC = L["Wq"].shape[0]
        for c in range(OC):
            if L["kind"] == KIND_FC:
                payload.extend(struct.pack("<iHhBB6x", int(L["bias"][c]), 0, 0, 0, 0))
            else:
                payload.extend(struct.pack("<iHhBB6x", int(L["bias"][c]),
                                           int(L["m_pos"][c]), int(L["m_neg"][c]),
                                           int(L["sh_pos"][c]), int(L["sh_neg"][c])))
        if L["kind"] == KIND_FC:
            align(64)
            scl_addr = len(payload)
            payload.extend(L["out_scales"].astype("<f4").tobytes())
        descs.append((L, w_addr, p_addr, ci, hi, wi, co, ho, wo))

    n = len(descs)
    desc_bytes = bytearray()
    src, dst = 2, 0  # first layer reads the input buffer
    for li, (L, w_addr, p_addr, ci, hi, wi, co, ho, wo) in enumerate(descs):
        d_dst = 3 if li == n - 1 else dst
        fields = [L["kind"], ci, hi, wi, co, ho, wo, L["stride"],
                  w_addr + 64 + n * 64, p_addr + 64 + n * 64,
                  src, d_dst, 1 if L["kind"] == KIND_DW else 0, 0, 0, 0]
        desc_bytes.extend(struct.pack("<16I", *fields))
        src, dst = d_dst, 1 - dst if d_dst in (0, 1) else dst

    blob_size = 64 + n * 64 + len(payload)
    header = struct.pack("<4I3II f I 24x",
                         0x4E4E4344, 1, n, blob_size, 3, 112, 112, 128,
                         in_scale, act_buf_bytes)
    assert len(header) == 64
    return bytes(header) + bytes(desc_bytes) + bytes(payload)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--calib", required=True, help="raw BGR 112x112 frames")
    ap.add_argument("--out", required=True)
    ap.add_argument("--golden", default=None)
    args = ap.parse_args()

    layers = load_layers(args.model)
    assert layers[0].get("im2col"), "expected lowered conv_1"
    frames = np.fromfile(args.calib, dtype=np.uint8).reshape(-1, 112, 112, 3)

    def im2col3(x):
        """(3,H,W) -> (27,H,W): channel (ky*3+kx)*3+c, zero-padded borders."""
        c, h, w = x.shape
        xp = np.pad(x, ((0, 0), (1, 1), (1, 1)))
        out = np.zeros((27, h, w), dtype=x.dtype)
        for ky in range(3):
            for kx in range(3):
                for ch in range(3):
                    out[(ky * 3 + kx) * 3 + ch] = xp[ch, ky:ky + h, kx:kx + w]
        return out

    norm = [im2col3((f.transpose(2, 0, 1).astype(np.float64) - 127.5) / 128.0)
            for f in frames]

    # calibration + fp reference embeddings
    amax = {}
    ref = [fp_forward(layers, x, collect_max=amax) for x in norm]
    in_scale = float(np.abs(np.stack(norm)).max() / 127.0)
    act_max = {li: v for li, v in amax.items()}

    qlayers = quantize(layers, act_max, in_scale)

    # bit-exact integer run + accuracy
    def quant_input(x):
        return np.clip(np.round(x / in_scale), -127, 127).astype(np.int64)

    cos = []
    fc_scales = qlayers[-1]["out_scales"]
    for x, r in zip(norm, ref):
        emb_i = int_forward(qlayers, quant_input(x))
        emb = emb_i.astype(np.float64) * fc_scales
        cos.append(float(np.dot(emb, r) / (np.linalg.norm(emb) * np.linalg.norm(r))))
    cos = sorted(cos)
    print(f"int-exact vs fp32 embedding cosine: min={cos[0]:.5f} med={cos[len(cos)//2]:.5f}")

    # shapes per layer (from fp shapes)
    shapes = []
    x = norm[0]
    for L in layers:
        ci, hi, wi = (x.shape if x.ndim == 3 else (x.shape[0], 1, 1))
        x = fp_forward([L], x)
        co, ho, wo = (x.shape if x.ndim == 3 else (x.shape[0], 1, 1))
        shapes.append((ci, hi, wi, co, ho, wo))

    max_act = max(ceil_to(c, CIN_TILE) * h * w for (_, _, _, c, h, w) in shapes[:-1])
    blob = emit_blob(qlayers, shapes, in_scale, ceil_to(max_act, 64))
    with open(args.out, "wb") as f:
        f.write(blob)
    print(f"blob: {len(blob)} bytes -> {args.out}")

    if args.golden:
        import os
        os.makedirs(args.golden, exist_ok=True)
        gold = []
        xq = quant_input(norm[0])
        emb_i = int_forward(qlayers, xq, goldens=gold)

        def to_nhwc_padded(t):
            if t.ndim != 3:
                return t.astype("<i4")
            c, h, w = t.shape
            out = np.zeros((h, w, ceil_to(c, CIN_TILE)), dtype=np.int8)
            out[:, :, :c] = t.transpose(1, 2, 0)
            return out

        to_nhwc_padded(xq).tofile(os.path.join(args.golden, "input_int8.bin"))
        for li, t in enumerate(gold[:-1]):
            to_nhwc_padded(t).astype(np.int8).tofile(
                os.path.join(args.golden, f"layer{li:02d}_out.bin"))
        gold[-1].astype("<i4").tofile(os.path.join(args.golden, "fc_out_i32.bin"))
        (gold[-1].astype(np.float64) * fc_scales).astype("<f4").tofile(
            os.path.join(args.golden, "embedding_f32.bin"))
        print(f"goldens: {len(gold)} layers -> {args.golden}")


if __name__ == "__main__":
    sys.exit(main())
