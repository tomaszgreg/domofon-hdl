"""Zloty model preprocesora wejscia detektora (domofon_cnn_preproc).

Preprocesor ma zastapic w tkaninie to, co dzis robi host dla kazdej klatki:

    I420 --cv2.cvtColor--> BGR --cv2.resize(INTER_AREA)--> 640x360 --> int8

Wolno mu byc szybszym, nie wolno mu byc innym: to wyjscie jest wejsciem
detektora, z ktorego liczona jest autoryzacja i wykrycie telefonu. Ten
skrypt jest kontraktem -- sprawdza rownowaznosc z OpenCV i wypisuje wektory
dla testbencha.

Cala arytmetyka sprowadza sie do tablic, co jest tu glowna obserwacja
projektowa:

  * konwersja koloru: kazdy skladnik zalezy od JEDNEGO bajtu (y00 od Y,
    czlony chrominancji osobno od U i od V), wiec cztery tablice po 256
    wpisow, trzy dodawania i trzy przesuniecia z nasyceniem. Zero mnozarek.
  * usrednianie 3x3 i kwantyzacja: suma dziewieciu bajtow ma 2296 mozliwych
    wartosci, wiec obie operacje skladaja sie w jedna tablice 2296-wpisowa.

Uruchomienie:
    python3 scripts/preproc_model.py                 # samosprawdzenie
    python3 scripts/preproc_model.py --dump KATALOG  # wektory dla testbencha
"""
import argparse
import math
import os

import cv2
import numpy as np

# Stale OpenCV, modules/imgproc/src/color_yuv.simd.hpp -- BT.601 zakresu
# ograniczonego. Pierwsza wersja tego modelu uzywala wspolczynnikow pelnego
# zakresu i rozjezdzala sie z OpenCV o 31 poziomow; stad ten skrypt.
CY, CUB, CUG, CVG, CVR, SHIFT = 1220542, 2116026, -409993, -852492, 1673527, 20
HALF = 1 << (SHIFT - 1)

LUT_Y = np.array([max(0, y - 16) * CY for y in range(256)], np.int64)
LUT_RV = np.array([HALF + CVR * (v - 128) for v in range(256)], np.int64)
LUT_GV = np.array([HALF + CVG * (v - 128) for v in range(256)], np.int64)
LUT_GU = np.array([CUG * (u - 128) for u in range(256)], np.int64)
LUT_BU = np.array([HALF + CUB * (u - 128) for u in range(256)], np.int64)


def _round_even(x):
    """cvRound: do najblizszej, remisy do parzystej -- jak saturate_cast."""
    f = math.floor(x)
    d = x - f
    if d > 0.5:
        return f + 1
    if d < 0.5:
        return f
    return f if f % 2 == 0 else f + 1


def _quant(v, in_scale):
    """Kwantyzator wejscia -- ta sama arytmetyka co yunetQuantLUT w Go."""
    r = round(v / in_scale)
    return max(-127, min(127, int(r)))


def sum_lut(in_scale):
    """Suma 9 bajtow -> int8. Sklada usrednienie INTER_AREA i kwantyzacje."""
    inv = np.float32(1.0 / 9.0)
    return np.array(
        [_quant(_round_even(float(np.float32(s) * inv)), in_scale) for s in range(9 * 255 + 1)],
        np.int8,
    )


def host_path(y, u, v, out_w, out_h, pad_h, in_scale):
    """Co dzis liczy host: cvtColor, resize INTER_AREA, kwantyzacja."""
    h, w = y.shape
    i420 = np.concatenate([y.ravel(), u.ravel(), v.ravel()]).reshape(h * 3 // 2, w)
    bgr = cv2.cvtColor(i420, cv2.COLOR_YUV2BGR_IYUV)
    small = cv2.resize(bgr, (out_w, out_h), interpolation=cv2.INTER_AREA)
    out = np.zeros((pad_h, out_w, 4), np.int8)
    for c in range(3):
        out[:out_h, :, c] = np.vectorize(lambda p: _quant(p, in_scale))(small[:, :, c].astype(np.int32))
    return out


def fabric_path(y, u, v, out_w, out_h, pad_h, in_scale):
    """Co ma liczyc tkanina: tablice kolorow, suma 3x3, tablica zlozona."""
    h, w = y.shape
    up = np.repeat(np.repeat(u, 2, 0), 2, 1)[:h, :w]
    vp = np.repeat(np.repeat(v, 2, 0), 2, 1)[:h, :w]
    y00 = LUT_Y[y]
    b = np.clip((y00 + LUT_BU[up]) >> SHIFT, 0, 255)
    g = np.clip((y00 + LUT_GV[vp] + LUT_GU[up]) >> SHIFT, 0, 255)
    r = np.clip((y00 + LUT_RV[vp]) >> SHIFT, 0, 255)
    bgr = np.stack([b, g, r], -1).astype(np.int32)
    sums = bgr.reshape(out_h, 3, out_w, 3, 3).sum(axis=(1, 3))
    out = np.zeros((pad_h, out_w, 4), np.int8)
    out[:out_h, :, :3] = sum_lut(in_scale)[sums]
    return out


def interleave(y, u, v):
    """Kolejnosc, w jakiej host ma wysylac klatke.

    Plaskie I420 nie da sie przetworzyc strumieniowo: U przychodzi 2MB Y
    pozniej, a trzymanie calej plaszczyzny Y w tkaninie to ~1000 M20K. Grupa
    to 3 wiersze U, 3 wiersze V i dopiero 6 wierszy Y -- chrominancja przed
    luma, zeby luma mogla przeplynac przez trzy bufory linii zamiast szesciu.
    Szesc wierszy Y to dokladnie dwa wiersze wyjsciowe po redukcji 3:1, a
    chrominancja, ktorej potrzebuja, to dokladnie te trzy wiersze.

    Po stronie hosta to same kopie: zmierzone 1,5 ms wobec 1,3 ms za plaski
    przerzut calosci.
    """
    h, w = y.shape
    cw = w // 2
    parts = []
    for gy in range(h // 6):
        parts.append(u[gy * 3:(gy + 1) * 3].ravel())
        parts.append(v[gy * 3:(gy + 1) * 3].ravel())
        parts.append(y[gy * 6:(gy + 1) * 6].ravel())
    assert sum(p.size for p in parts) == h * w + 2 * (h // 2) * cw
    return np.concatenate(parts)


def _frames(rng, w, h):
    yield "realne", (
        rng.normal(120, 35, (h, w)).clip(0, 255).astype(np.uint8),
        rng.normal(128, 12, (h // 2, w // 2)).clip(0, 255).astype(np.uint8),
        rng.normal(128, 12, (h // 2, w // 2)).clip(0, 255).astype(np.uint8),
    )
    yield "szum", (
        rng.integers(0, 256, (h, w), dtype=np.uint8),
        rng.integers(0, 256, (h // 2, w // 2), dtype=np.uint8),
        rng.integers(0, 256, (h // 2, w // 2), dtype=np.uint8),
    )
    yield "skrajne", (
        rng.choice([0, 255], (h, w)).astype(np.uint8),
        rng.choice([0, 255], (h // 2, w // 2)).astype(np.uint8),
        rng.choice([0, 255], (h // 2, w // 2)).astype(np.uint8),
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--pad-height", type=int, default=384)
    ap.add_argument("--in-scale", type=float, default=0.0186)
    ap.add_argument("--dump", metavar="KATALOG")
    args = ap.parse_args()

    w, h = args.width, args.height
    ow, oh = w // 3, h // 3
    pad = args.pad_height if args.dump is None else oh
    rng = np.random.default_rng(20260807)

    bad = 0
    for name, (y, u, v) in _frames(rng, w, h):
        a = host_path(y, u, v, ow, oh, pad, args.in_scale).astype(np.int32)
        b = fabric_path(y, u, v, ow, oh, pad, args.in_scale).astype(np.int32)
        d = np.abs(a - b)
        bad += int((d != 0).sum())
        print(f"{name:9s} {w}x{h} -> {ow}x{oh}: max roznica={d.max()}, "
              f"identycznych={100 * (d == 0).mean():.4f}%, niezgodnych={int((d != 0).sum())}")
        if args.dump:
            os.makedirs(args.dump, exist_ok=True)
            sum_lut(args.in_scale).tofile(os.path.join(args.dump, "quant_lut.bin"))
            interleave(y, u, v).tofile(os.path.join(args.dump, f"{name}_in.bin"))
            b.astype(np.int8).tofile(os.path.join(args.dump, f"{name}_out.bin"))

    if args.dump:
        print(f"wektory zapisane w {args.dump}")
    print("ZGODNE" if bad == 0 else f"NIEZGODNE: {bad} bajtow")
    raise SystemExit(0 if bad == 0 else 1)


if __name__ == "__main__":
    main()
