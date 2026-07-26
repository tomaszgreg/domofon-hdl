#!/usr/bin/env python3
# gen_synthetic_cnn_blob.py -- builds small, hand-constructed blobs (NOT via
# sface_compile.py/onnx) to bit-exact-test domofon_cnn_engine's
# sequencer/addressing logic -- specifically the parts changed this session
# that never got a dedicated testbench: dw_byteoff_r's running-counter
# tile-boundary reset (dw_tile_tog), the counter narrowing (dw_npix,
# feed_pix, blk/n_blocks), and dv_icp's split multiply (S_DERIVE1B/1C).
#
# IMPORTANT engine semantics this generator's structure depends on: ONE
# `start` pulse runs the WHOLE blob (all n_layers descriptors, doc
# cnn_engine_format.md: "Sekwencer wykonuje deskryptory 0..n_layers-1 i
# ustawia done") and cfg_bufa/cfg_bufb/cfg_bufin/cfg_bufout are fixed for
# that entire run -- they are NOT reprogrammed per layer. So to keep
# multiple layers' outputs independently inspectable within one run, each
# layer in a group must use a DIFFERENT selector (bufA vs bufB vs bufOut)
# rather than relying on ping-pong reuse of the same address.
#
# Trick: every layer uses a "selector" weight matrix (exactly one nonzero
# weight = 1 per output) and identity requant params (m=2^14, sh=14, which
# makes out=clamp(round(acc*2^14/2^14),...)=clamp(acc,...) exactly, since
# acc*2^14 is already an exact multiple of 2^14 and the rounding term is
# exactly half an LSB). This makes the GOLDEN model trivial direct-indexing
# (no need to reimplement conv/quantization math to cross-check), while the
# engine still has to do all the real sequencing/addressing work to
# reproduce it -- if addressing is wrong, the mismatch shows up immediately
# against this simple reference.
#
# Three independent runs (each its own blob, own start/done cycle):
#   Group A (n_layers=2): L0, L1 -- both DW in_c=8 (single-tile), back to
#     back, src=bufin(IN_R0) for both, dst=bufA(A_R0)/bufB(A_R1)
#     respectively (different selectors so they don't overwrite each
#     other). This is the exact edge case dw_tile_tog's toggle (not a
#     cur_tile value compare) exists to handle: two single-tile DW layers
#     in a row both have cur_tile==0.
#   Group B (n_layers=1): L2 -- DW in_c=40 (multi-tile, in_tiles=2),
#     src=bufin(IN_R1), dst=bufA(A_R2). Exercises dw_byteoff_r's
#     tile-boundary reset (cur_tile<<5) mid-layer.
#   Group C (n_layers=2): L3, L4 -- L3 is PW in_c=40 (in_tiles=2),
#     out_c=64 (oc_tiles=4, exact multiple of 32 -- see note below),
#     src=bufin(IN_R1), dst=bufB(B_R0), 16 pixels (2 blocks of 8,
#     exercises n_blocks=2/P_BLK looping). L4 is FC in_c=64, in_h=4,in_w=4
#     (flat=1024, in_tiles=32), out_c=8, src=bufB(B_R0) -- reads L3's REAL
#     output (a genuine chain within one run), dst=bufout(OUT_R).
#     Exercises dv_icp's split multiply and the FC "flat contiguous read"
#     path.
#
# L3's out_c is deliberately an exact multiple of 32 (64, not e.g. 48):
# FC's activation read reuses the same P_ACT_RD/P_ACT_W loop as PW, but
# with n_pix_total=1 and in_tiles=flat_size/32 -- i.e. it reads in_tiles
# CONSECUTIVE 32B words as one contiguous stream, which only coincides with
# "all channels of pixel 0, then pixel 1, ..." if the source layer's
# out_cpad has no padding gap (out_c already a multiple of 32). PW itself
# reads per-pixel with an explicit in_cpad stride (unaffected by padding),
# so this constraint is FC-specific.
#
# Usage: python3 gen_synthetic_cnn_blob.py <output_dir>
# Writes: mem_image.hex (full initial memory: all 3 blobs + inputs,
# $readmemh-loadable, one 32B word per line as 64 hex chars), golden.txt
# (expected contents of every layer's output region, as
# "LAYER addr_hex y x ch value" lines), runs.txt (per-group
# blob_base/cfg_bufin/cfg_bufa/cfg_bufb/cfg_bufout to program before each
# group's start pulse).

import struct
import sys
import os

def ceil32(n):
    return ((n + 31) // 32) * 32

# ---------------------------------------------------------------------
# address plan (byte offsets, all within a small simulation address space)
# ---------------------------------------------------------------------
GROUP_A_BLOB = 0x00000000
GROUP_B_BLOB = 0x00002000
GROUP_C_BLOB = 0x00004000

BUFIN_BASE  = 0x00010000
BUFA_BASE   = 0x00020000
BUFB_BASE   = 0x00030000
BUFOUT_BASE = 0x00040000

IN_R0 = BUFIN_BASE + 0x0000   # L0/L1 shared input: 16px * 32B (8ch->32 pad) = 512B
IN_R1 = BUFIN_BASE + 0x1000   # L2/L3 shared input: 16px * 64B (40ch->64 pad) = 1024B
A_R0  = BUFA_BASE  + 0x0000   # L0 output: 16px * 32B = 512B
A_R1  = BUFB_BASE  + 0x0000   # L1 output (uses bufB slot): 16px * 32B = 512B
A_R2  = BUFA_BASE  + 0x1000   # L2 output: 16px * 64B = 1024B
B_R0  = BUFB_BASE  + 0x1000   # L3 output: 16px * 64B (64ch, exact) = 1024B
OUT_R = BUFOUT_BASE + 0x0000  # L4 output: 8 x i32 = 32B

MEM_TOP = 0x00050000  # everything fits comfortably under this

mem = bytearray(MEM_TOP)

def w32(addr, val):
    struct.pack_into('<I', mem, addr, val & 0xFFFFFFFF)

def w8(addr, val):
    mem[addr] = val & 0xFF

def wi8(addr, val):
    mem[addr] = val & 0xFF

def s8(v):
    v &= 0xFF
    return v - 256 if v >= 128 else v

def write_chparam(addr, bias=0):
    w32(addr + 0, bias)
    struct.pack_into('<H', mem, addr + 4, 16384)          # m_pos (u16)
    struct.pack_into('<h', mem, addr + 6, 16384)          # m_neg (i16)
    w8(addr + 8, 14)                                       # shift_pos
    w8(addr + 9, 14)                                       # shift_neg
    for i in range(10, 16):
        w8(addr + i, 0)

CHPARAM_SIZE = 16

def write_dw_weights(addr, in_c):
    in_tiles = ceil32(in_c) // 32
    for tile in range(in_tiles):
        for beat in range(16):
            for half in range(2):
                ch = tile * 32 + beat * 2 + half
                row_base = addr + tile * 512 + beat * 32 + half * 16
                taps = [0] * 9
                if ch < in_c:
                    taps[4] = 1
                for t in range(9):
                    wi8(row_base + t, taps[t])
                for pad in range(9, 16):
                    w8(row_base + pad, 0)
    return in_tiles * 512

def write_pwfc_weights(addr, in_c, out_c):
    in_tiles = ceil32(in_c) // 32
    oc_tiles = (out_c + 15) // 16
    off = 0
    for oct_ in range(oc_tiles):
        for ict in range(in_tiles):
            tile_base = addr + off
            for row in range(16):
                oc = oct_ * 16 + row
                row_base = tile_base + row * 32
                sel_ic = (oc % in_c) if oc < out_c else -1
                for byte in range(32):
                    ic = ict * 32 + byte
                    val = 1 if (sel_ic == ic and ic < in_c) else 0
                    wi8(row_base + byte, val)
            off += 512
    return oc_tiles * in_tiles * 512

def write_descriptor(addr, kind, in_c, in_h, in_w, out_c, out_h, out_w,
                      stride, waddr, paddr, src_sel, dst_sel):
    w32(addr + 0, kind)
    w32(addr + 4, in_c)
    w32(addr + 8, in_h)
    w32(addr + 12, in_w)
    w32(addr + 16, out_c)
    w32(addr + 20, out_h)
    w32(addr + 24, out_w)
    w32(addr + 28, stride)
    w32(addr + 32, waddr)
    w32(addr + 36, paddr)
    w32(addr + 40, src_sel)
    w32(addr + 44, dst_sel)
    for off in (48, 52, 56, 60):
        w32(addr + off, 0)

def write_header(blob_base, n_layers, blob_size):
    w32(blob_base + 0x00, 0x4E4E4344)
    w32(blob_base + 0x04, 1)
    w32(blob_base + 0x08, n_layers)
    w32(blob_base + 0x0C, blob_size)
    w32(blob_base + 0x10, 0)
    w32(blob_base + 0x14, 0)
    w32(blob_base + 0x18, 0)
    w32(blob_base + 0x1C, 0)
    struct.pack_into('<f', mem, blob_base + 0x20, 1.0)
    w32(blob_base + 0x24, 0)

def write_act_pixel_major(base, h, w, c, cpad, gen):
    for y in range(h):
        for x in range(w):
            pix = y * w + x
            pbase = base + pix * cpad
            for ch in range(c):
                wi8(pbase + ch, gen(y, x, ch))
            for ch in range(c, cpad):
                wi8(pbase + ch, 0)

def read_act_pixel_major(base, h, w, c, cpad):
    out = {}
    for y in range(h):
        for x in range(w):
            pix = y * w + x
            pbase = base + pix * cpad
            for ch in range(c):
                out[(y, x, ch)] = s8(mem[pbase + ch])
    return out

def clamp127(v):
    return max(-127, min(127, v))

def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else '.'
    os.makedirs(outdir, exist_ok=True)

    HDR_SIZE = 64
    DESC_SIZE = 64

    # ---- Group A: L0, L1 (both DW in_c=8, single-tile, back to back) ----
    l0_in_c = l1_in_c = 8
    l0_h = l0_w = 4
    ga_desc_base = GROUP_A_BLOB + HDR_SIZE
    off = ga_desc_base + 2 * DESC_SIZE
    l0_waddr = off - GROUP_A_BLOB
    off += write_dw_weights(off, l0_in_c)
    l0_paddr = off - GROUP_A_BLOB
    for ch in range(l0_in_c):
        write_chparam(off + ch * CHPARAM_SIZE)
    off += l0_in_c * CHPARAM_SIZE
    l1_waddr = off - GROUP_A_BLOB
    off += write_dw_weights(off, l1_in_c)
    l1_paddr = off - GROUP_A_BLOB
    for ch in range(l1_in_c):
        write_chparam(off + ch * CHPARAM_SIZE)
    off += l1_in_c * CHPARAM_SIZE
    ga_blob_size = off - GROUP_A_BLOB

    write_descriptor(ga_desc_base + 0 * DESC_SIZE, 1, l0_in_c, l0_h, l0_w,
                      l0_in_c, l0_h, l0_w, 1, l0_waddr, l0_paddr, 2, 0)  # src=bufin,dst=bufA
    write_descriptor(ga_desc_base + 1 * DESC_SIZE, 1, l1_in_c, l0_h, l0_w,
                      l1_in_c, l0_h, l0_w, 1, l1_waddr, l1_paddr, 2, 1)  # src=bufin,dst=bufB
    write_header(GROUP_A_BLOB, 2, ga_blob_size)

    # ---- Group B: L2 (DW in_c=40, multi-tile) ----
    l2_in_c = 40
    gb_desc_base = GROUP_B_BLOB + HDR_SIZE
    off = gb_desc_base + 1 * DESC_SIZE
    l2_waddr = off - GROUP_B_BLOB
    off += write_dw_weights(off, l2_in_c)
    l2_paddr = off - GROUP_B_BLOB
    for ch in range(l2_in_c):
        write_chparam(off + ch * CHPARAM_SIZE)
    off += l2_in_c * CHPARAM_SIZE
    gb_blob_size = off - GROUP_B_BLOB

    write_descriptor(gb_desc_base + 0 * DESC_SIZE, 1, l2_in_c, l0_h, l0_w,
                      l2_in_c, l0_h, l0_w, 1, l2_waddr, l2_paddr, 2, 0)  # src=bufin,dst=bufA
    write_header(GROUP_B_BLOB, 1, gb_blob_size)

    # ---- Group C: L3 (PW in_c=40,out_c=64), L4 (FC in_c=64) ----
    l3_in_c, l3_out_c = 40, 64
    l3_h = l3_w = 4
    l4_in_c = 64
    l4_h = l4_w = 4
    l4_out_c = 8
    l4_flat = l4_in_c * l4_h * l4_w

    gc_desc_base = GROUP_C_BLOB + HDR_SIZE
    off = gc_desc_base + 2 * DESC_SIZE
    l3_waddr = off - GROUP_C_BLOB
    off += write_pwfc_weights(off, l3_in_c, l3_out_c)
    l3_paddr = off - GROUP_C_BLOB
    for ch in range(l3_out_c):
        write_chparam(off + ch * CHPARAM_SIZE)
    off += l3_out_c * CHPARAM_SIZE
    l4_waddr = off - GROUP_C_BLOB
    off += write_pwfc_weights(off, l4_flat, l4_out_c)
    l4_paddr = off - GROUP_C_BLOB
    for ch in range(l4_out_c):
        write_chparam(off + ch * CHPARAM_SIZE, bias=0)
    off += l4_out_c * CHPARAM_SIZE
    gc_blob_size = off - GROUP_C_BLOB

    write_descriptor(gc_desc_base + 0 * DESC_SIZE, 0, l3_in_c, l3_h, l3_w,
                      l3_out_c, l3_h, l3_w, 1, l3_waddr, l3_paddr, 2, 1)  # src=bufin,dst=bufB
    write_descriptor(gc_desc_base + 1 * DESC_SIZE, 2, l4_in_c, l4_h, l4_w,
                      l4_out_c, 1, 1, 1, l4_waddr, l4_paddr, 1, 3)  # src=bufB,dst=bufout
    write_header(GROUP_C_BLOB, 2, gc_blob_size)

    # ---- inputs ----
    def in0_gen(y, x, ch):
        return ((y * 4 + x) * 8 + ch) % 100 - 50
    write_act_pixel_major(IN_R0, 4, 4, l0_in_c, ceil32(l0_in_c), in0_gen)

    def in1_gen(y, x, ch):
        return ((y * 4 + x) * 40 + ch) % 97 - 48
    write_act_pixel_major(IN_R1, 4, 4, l2_in_c, ceil32(l2_in_c), in1_gen)

    # ---- golden per-layer outputs (identity passthrough / selector) ----
    in0 = read_act_pixel_major(IN_R0, 4, 4, l0_in_c, ceil32(l0_in_c))
    l0_golden = {k: clamp127(v) for k, v in in0.items()}
    l1_golden = dict(l0_golden)

    in1 = read_act_pixel_major(IN_R1, 4, 4, l2_in_c, ceil32(l2_in_c))
    l2_golden = {k: clamp127(v) for k, v in in1.items()}

    l3_golden = {}
    for y in range(l3_h):
        for x in range(l3_w):
            for oc in range(l3_out_c):
                ic = oc % l3_in_c
                l3_golden[(y, x, oc)] = clamp127(in1[(y, x, ic)])

    l4_golden = {oc: l3_golden[(0, 0, oc)] for oc in range(l4_out_c)}

    with open(os.path.join(outdir, 'golden.txt'), 'w') as f:
        for (y, x, ch), v in sorted(l0_golden.items()):
            f.write(f"L0 {A_R0:08x} {y} {x} {ch} {v}\n")
        for (y, x, ch), v in sorted(l1_golden.items()):
            f.write(f"L1 {A_R1:08x} {y} {x} {ch} {v}\n")
        for (y, x, ch), v in sorted(l2_golden.items()):
            f.write(f"L2 {A_R2:08x} {y} {x} {ch} {v}\n")
        for (y, x, ch), v in sorted(l3_golden.items()):
            f.write(f"L3 {B_R0:08x} {y} {x} {ch} {v}\n")
        for oc, v in sorted(l4_golden.items()):
            f.write(f"L4 {OUT_R:08x} 0 0 {oc} {v}\n")

    with open(os.path.join(outdir, 'runs.txt'), 'w') as f:
        f.write(f"GROUP_A blob={GROUP_A_BLOB:08x} bufin={IN_R0:08x} bufa={A_R0:08x} bufb={A_R1:08x} bufout=00000000\n")
        f.write(f"GROUP_B blob={GROUP_B_BLOB:08x} bufin={IN_R1:08x} bufa={A_R2:08x} bufb=00000000 bufout=00000000\n")
        f.write(f"GROUP_C blob={GROUP_C_BLOB:08x} bufin={IN_R1:08x} bufa=00000000 bufb={B_R0:08x} bufout={OUT_R:08x}\n")

    assert MEM_TOP % 32 == 0
    with open(os.path.join(outdir, 'mem_image.hex'), 'w') as f:
        for wa in range(0, MEM_TOP, 32):
            word = mem[wa:wa+32]
            hexstr = ''.join(f'{b:02x}' for b in reversed(word))
            f.write(hexstr + '\n')

    # raw byte-for-byte dump for the Go hardware test tool (cmd/cnnsynthtest)
    # -- same address space as mem_image.hex, just without the SV hex
    # encoding, written starting at address 0 for len(mem) bytes.
    with open(os.path.join(outdir, 'mem_dump.bin'), 'wb') as f:
        f.write(mem)

    print("wrote mem_image.hex, mem_dump.bin, golden.txt, runs.txt to", outdir)

if __name__ == '__main__':
    main()
