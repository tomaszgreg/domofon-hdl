#!/usr/bin/env python3
"""Sklada surowy plik klatek kalibracyjnych dla sface_compile.py.

Kompilator czyta surowe BGR 112x112 (tyle, ile wejscie SFace). Tutaj konwersja
z plikow obrazow, zeby w repozytorium lezaly zwykle PNG, a nie nieczytelny blok
bajtow, ktorego nikt nie obejrzy przed zatwierdzeniem.
"""
import argparse
import pathlib
import sys

import numpy as np

try:
    import cv2
except ImportError:
    cv2 = None


def wczytaj(sciezka):
    if cv2 is not None:
        obraz = cv2.imread(str(sciezka), cv2.IMREAD_COLOR)
        if obraz is None:
            raise SystemExit(f"nie moge odczytac {sciezka}")
        return cv2.resize(obraz, (112, 112), interpolation=cv2.INTER_AREA)
    # Bez OpenCV: PNG przez PIL, konwersja RGB -> BGR.
    from PIL import Image
    obraz = Image.open(sciezka).convert("RGB").resize((112, 112), Image.BILINEAR)
    return np.asarray(obraz)[:, :, ::-1].copy()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--wejscie", required=True, help="katalog z obrazami")
    ap.add_argument("--wyjscie", required=True)
    args = ap.parse_args()

    pliki = sorted(p for p in pathlib.Path(args.wejscie).iterdir()
                   if p.suffix.lower() in (".png", ".jpg", ".jpeg"))
    if not pliki:
        raise SystemExit(f"brak obrazow w {args.wejscie}")
    klatki = np.stack([wczytaj(p) for p in pliki]).astype(np.uint8)
    klatki.tofile(args.wyjscie)
    print(f"   {len(pliki)} klatek -> {args.wyjscie} ({klatki.nbytes} B)", file=sys.stderr)


if __name__ == "__main__":
    main()
