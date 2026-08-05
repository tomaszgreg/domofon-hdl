#!/usr/bin/env python3
"""Bit-exact software model of domofon_pixel_core's edge detector.

Exists so the edge path can be studied on saved frames in under a second
instead of a 40-minute Quartus build plus a reflash. Every constant here is
transcribed from rtl/domofon_pixel_core.sv; `--verify` checks the result
against a bitmap dumped off the hardware (houghcompare -dump-edges) and is
the only thing that makes the rest of the file trustworthy.

Pipeline, per rtl/domofon_pixel_core.sv:

  window   w[r][c], r = y-2..y, c = x-2..x, centre (x-1, y-1)
  gx       -w00 +w02 -2*w10 +2*w12 -w20 +w22        (standard Sobel X)
  gy       -w00 -2*w01 -w02 +w20 +2*w21 +w22        (standard Sobel Y)
  sobel    |gx| + |gy|                              (not the L2 norm)
  thr      cfg[15:0] + (cfg[31:16] * w11) >> 8      (luma-scaled, v2)
  edge     sobel >= thr
  valid    x >= 2 and y >= 2, i.e. a 1px border is never classified

Usage:
  edge_model.py --image frame.png --threshold 200 --verify ref.bin
  edge_model.py --image frame.png --threshold 32 --coeff 288 --save out.pgm
"""

import argparse
import numpy as np


def gray_from_bgr(path):
    """The host sends CvtColor(BGR2GRAY) output as one byte per pixel, so the
    model has to start from exactly that, not from the PNG's own channels."""
    import cv2
    img = cv2.imread(path, cv2.IMREAD_COLOR)
    if img is None:
        raise SystemExit(f"nie wczytano {path}")
    return cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)


def sobel_and_threshold(gray, base, coeff):
    """Returns (edge_flags, sobel_magnitude, threshold), all shaped like gray.

    Widths are the RTL's, not Python's, because two of them can actually
    overflow at legal parameter values:

      w..        8-bit unsigned   (the Y plane, never widened to float here)
      sx..      13-bit signed     ($signed({5'd0, w}))
      gx, gy    13-bit signed     max |4*255| = 1020, fits
      sobel_sum 14-bit unsigned   max 2040, fits
      product   24-bit unsigned   cfg[31:16] * w11, max 16,711,425
      thr       16-bit unsigned   base + product>>8 -- WRAPS: at base 65535
                                  and coeff 65535 the sum is 130,815

    The 1px border stays False: the core only asserts filter_valid from
    x >= 2, y >= 2, and the centre it reports is (x-1, y-1).
    """
    if gray.dtype != np.uint8:
        raise SystemExit("luma musi byc uint8 -- model odwzorowuje 8-bitowa sciezke, nie float")
    if not (0 <= base <= 0xffff and 0 <= coeff <= 0xffff):
        raise SystemExit("base i coeff to pola 16-bitowe (0..65535)")
    g = gray.astype(np.int32)
    w00, w01, w02 = g[:-2, :-2], g[:-2, 1:-1], g[:-2, 2:]
    w10, w11, w12 = g[1:-1, :-2], g[1:-1, 1:-1], g[1:-1, 2:]
    w20, w21, w22 = g[2:, :-2], g[2:, 1:-1], g[2:, 2:]

    gx = -w00 + w02 - 2 * w10 + 2 * w12 - w20 + w22
    gy = -w00 - 2 * w01 - w02 + w20 + 2 * w21 + w22
    assert gx.min() >= -4096 and gx.max() <= 4095, "gx poza 13 bitami ze znakiem"
    assert gy.min() >= -4096 and gy.max() <= 4095, "gy poza 13 bitami ze znakiem"
    sobel = (np.abs(gx) + np.abs(gy)).astype(np.uint32)
    assert sobel.max() <= 0x3fff, "sobel_sum poza 14 bitami"

    # product is 24-bit, >>8 truncates (no rounding), then the 16-bit add wraps.
    product = (np.uint32(coeff) * w11.astype(np.uint32)) & 0xffffff
    thr = (np.uint32(base) + (product >> 8)) & 0xffff

    edge = np.zeros(gray.shape, dtype=bool)
    mag = np.zeros(gray.shape, dtype=np.uint32)
    tmap = np.zeros(gray.shape, dtype=np.uint32)
    edge[1:-1, 1:-1] = sobel >= thr
    mag[1:-1, 1:-1] = sobel
    tmap[1:-1, 1:-1] = thr
    return edge, mag, tmap


def pack_bitmap(edge):
    """1 bit per pixel, row-major, LSB first, bytesPerRow = (W+7)//8 --
    the layout WalkSegment's edgeAt() indexes."""
    h, w = edge.shape
    bpr = (w + 7) // 8
    out = np.zeros((h, bpr), dtype=np.uint8)
    for x in range(w):
        out[:, x >> 3] |= (edge[:, x].astype(np.uint8) << (x & 7))
    return out.reshape(-1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True)
    ap.add_argument("--threshold", type=int, default=200, help="cfg[15:0], the fixed base")
    ap.add_argument("--coeff", type=int, default=0, help="cfg[31:16], threshold added per luma unit in 1/256ths")
    ap.add_argument("--verify", help="hardware bitmap to compare against, bit for bit")
    ap.add_argument("--save", help="write the edge map as a PGM for eyeballing")
    ap.add_argument("--stats", action="store_true")
    args = ap.parse_args()

    gray = gray_from_bgr(args.image)
    edge, mag, thr = sobel_and_threshold(gray, args.threshold, args.coeff)
    packed = pack_bitmap(edge)
    print(f"{gray.shape[1]}x{gray.shape[0]}, krawedzi: {int(edge.sum())}")

    if args.verify:
        ref = np.fromfile(args.verify, dtype=np.uint8)
        if len(ref) != len(packed):
            print(f"ROZMIAR SIE NIE ZGADZA: model {len(packed)}B, sprzet {len(ref)}B")
        else:
            diff = np.unpackbits(packed ^ ref).sum()
            total = int(edge.size)
            if diff == 0:
                print(f"ZGODNOSC BIT W BIT ({total} pikseli)")
            else:
                print(f"ROZNICA: {diff} bitow z {total} ({100.0*diff/total:.4f}%)")
                m = np.unpackbits((packed ^ ref).reshape(gray.shape[0], -1), axis=1)[:, :gray.shape[1]]
                ys, xs = np.nonzero(m)
                print(f"  pierwsze rozbieznosci: {list(zip(xs[:6].tolist(), ys[:6].tolist()))}")
                print(f"  zakres y: {ys.min()}..{ys.max()}, zakres x: {xs.min()}..{xs.max()}")

    if args.stats:
        print(f"sobel: mediana {int(np.median(mag[1:-1,1:-1]))}, p99 {int(np.percentile(mag[1:-1,1:-1],99))}, maks {int(mag.max())}")
        print(f"prog:  min {int(thr[1:-1,1:-1].min())}, mediana {int(np.median(thr[1:-1,1:-1]))}, maks {int(thr.max())}")

    if args.save:
        with open(args.save, "wb") as f:
            f.write(b"P5\n%d %d\n255\n" % (gray.shape[1], gray.shape[0]))
            f.write((edge.astype(np.uint8) * 255).tobytes())
        print(f"zapisano {args.save}")


if __name__ == "__main__":
    main()
