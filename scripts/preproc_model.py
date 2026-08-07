"""Zloty model wejscia detektora dla preprocesora w tkaninie.

Preprocesor ma zastapic to, co dzis robi host: I420 -> BGR (cv2.cvtColor),
skalowanie 3:1 (cv2.resize INTER_AREA) i kwantyzacje do int8. Wolno mu byc
szybszym, nie wolno mu byc innym -- wejscie detektora jest tym, z czego
liczona jest autoryzacja i wykrycie telefonu.

Ten skrypt pokazuje, ze cala konwersja kolorow sprowadza sie do czterech
tablic po 256 wpisow. Kazdy skladnik zalezy od jednego bajtu: y00 od Y,
czlony chrominancji od U i od V. Zadnych mnozarek, zadnych DSP -- i wynik
zgodny z OpenCV co do bajtu na kazdym sprawdzonym wzorcu.

Uruchomienie: python3 scripts/preproc_model.py
"""
import numpy as np, cv2

rng = np.random.default_rng(20260807)
W, H = 1920, 1080

# Stale OpenCV (modules/imgproc/src/color_yuv.simd.hpp), zakres ograniczony BT.601
CY, CUB, CUG, CVG, CVR, SH = 1220542, 2116026, -409993, -852492, 1673527, 20
HALF = 1 << (SH - 1)

# Wszystkie skladniki zaleza od pojedynczego bajtu -> cztery tablice po 256
LUT_Y   = np.array([max(0, y - 16) * CY for y in range(256)], dtype=np.int64)
LUT_RUV = np.array([HALF + CVR * (v - 128) for v in range(256)], dtype=np.int64)
LUT_GUV = np.array([HALF + CVG * (v - 128) for v in range(256)], dtype=np.int64)
LUT_GU  = np.array([CUG * (u - 128) for u in range(256)], dtype=np.int64)
LUT_BUV = np.array([HALF + CUB * (u - 128) for u in range(256)], dtype=np.int64)

def opencv_bgr(y, u, v):
    i420 = np.concatenate([y.reshape(-1), u.reshape(-1), v.reshape(-1)]).reshape(H*3//2, W)
    return cv2.cvtColor(i420, cv2.COLOR_YUV2BGR_IYUV)

def fabric_bgr(y, u, v):
    U = np.repeat(np.repeat(u, 2, 0), 2, 1)[:H, :W]
    V = np.repeat(np.repeat(v, 2, 0), 2, 1)[:H, :W]
    y00 = LUT_Y[y]
    r = (y00 + LUT_RUV[V]) >> SH
    g = (y00 + LUT_GUV[V] + LUT_GU[U]) >> SH
    b = (y00 + LUT_BUV[U]) >> SH
    return np.clip(np.stack([b, g, r], -1), 0, 255).astype(np.uint8)

for name, (y, u, v) in {
    "szum":     (rng.integers(0,256,(H,W),dtype=np.uint8),
                 rng.integers(0,256,(H//2,W//2),dtype=np.uint8),
                 rng.integers(0,256,(H//2,W//2),dtype=np.uint8)),
    "gradient": (np.tile(np.arange(W).astype(np.uint8),(H,1)),
                 np.full((H//2,W//2),110,np.uint8), np.full((H//2,W//2),150,np.uint8)),
    "skrajne":  (rng.choice([0,255],(H,W)).astype(np.uint8),
                 rng.choice([0,255],(H//2,W//2)).astype(np.uint8),
                 rng.choice([0,255],(H//2,W//2)).astype(np.uint8)),
    "realne":   ((rng.normal(120,35,(H,W)).clip(0,255)).astype(np.uint8),
                 (rng.normal(128,12,(H//2,W//2)).clip(0,255)).astype(np.uint8),
                 (rng.normal(128,12,(H//2,W//2)).clip(0,255)).astype(np.uint8)),
}.items():
    d = np.abs(opencv_bgr(y,u,v).astype(np.int32) - fabric_bgr(y,u,v).astype(np.int32))
    print(f"{name:9s} max roznica={d.max()}  identycznych={100*(d==0).mean():.4f}%")
