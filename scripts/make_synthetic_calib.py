#!/usr/bin/env python3
"""Generuje syntetyczny zestaw kalibracyjny -- bez zdjec kogokolwiek.

Ziarno jest stale, wiec zestaw odtwarza sie co do bajtu. Sluzy do sprawdzenia,
ze caly lancuch (model -> kompilator -> blob) dziala z czystego klona.

UWAGA co do jakosci: zmierzone 18 wrzesnia 2026 na dwunastu wyrownanych twarzach
z kamery, zgodnosc wektora cech z wersja zmiennoprzecinkowa wynosi:

    ten zestaw                        mediana 0,993
    prawdziwe twarze z kamery         mediana 0,995
    szum i gradienty (pierwsze podejscie)  mediana 0,940

Czyli zestaw bez zdjec kogokolwiek wystarcza do produkcji. Wlasne klatki mozna
podstawic przez KALIBRACJA=... w build_blobs.sh, ale nie trzeba.
"""
import argparse
import pathlib

import cv2
import numpy as np


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--wyjscie", default=str(pathlib.Path(__file__).resolve().parent.parent / "models" / "calib"))
    ap.add_argument("--ile", type=int, default=10)
    args = ap.parse_args()

    kat = pathlib.Path(args.wyjscie)
    kat.mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(20260918)
    for i in range(args.ile):
        # Obraz ma NAsladowac statystyke wyrownanej twarzy 112x112, a nie byc
        # ladny: plama w odcieniu skory, ciemniejsze oczodoly i usta, cien
        # kierunkowy, lagodne rozmycie. Szum i gradienty (pierwsze podejscie)
        # dawaly zgodnosc 0,940; ten zestaw daje 0,993 przy 0,995 dla prawdziwych
        # twarzy -- zmierzone 18 wrzesnia 2026 na dwunastu wyrownanych wycinkach.
        obraz = np.full((112, 112, 3), 60 + int(rng.integers(0, 90)), np.uint8)
        skora = np.array([120 + rng.integers(-25, 25), 150 + rng.integers(-25, 25), 190 + rng.integers(-30, 30)])
        cv2.ellipse(obraz, (56, 60), (34 + int(rng.integers(-4, 5)), 44 + int(rng.integers(-5, 6))),
                    0, 0, 360, tuple(int(v) for v in skora), -1)
        for dx in (-14, 14):
            cv2.ellipse(obraz, (56 + dx, 48), (8, 5), 0, 0, 360, tuple(int(v * 0.45) for v in skora), -1)
        cv2.ellipse(obraz, (56, 84), (12, 5), 0, 0, 360, tuple(int(v * 0.6) for v in skora), -1)
        cv2.ellipse(obraz, (56, 66), (5, 11), 0, 0, 360, tuple(int(v * 0.85) for v in skora), -1)
        y, x = np.mgrid[0:112, 0:112].astype(np.float32)
        cien = 0.75 + 0.25 * ((x if i % 2 else 111 - x) / 111.0)
        obraz = np.clip(obraz * cien[..., None], 0, 255).astype(np.uint8)
        obraz = cv2.GaussianBlur(obraz, (0, 0), 1.1 + 0.5 * float(rng.random()))
        obraz = np.clip(obraz.astype(np.int16) + rng.normal(0, 4, obraz.shape), 0, 255).astype(np.uint8)
        cv2.imwrite(str(kat / f"f{i:02d}.png"), obraz)
    print(f"   {args.ile} obrazow -> {kat}")


if __name__ == "__main__":
    main()
