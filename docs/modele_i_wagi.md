# Modele i wagi: skąd się biorą i jak je odtworzyć

## Co jest czym

| plik | rola | skąd |
|---|---|---|
| `face_detection_yunet_2023mar.onnx` | wykrywanie twarzy | OpenCV Zoo, pobierany po sumie kontrolnej |
| `face_recognition_sface_2021dec.onnx` | rozpoznawanie twarzy | OpenCV Zoo, pobierany po sumie kontrolnej |
| `sface_blob.bin` | te same wagi skompilowane dla silnika CNN w tkaninie | `scripts/sface_compile.py` |
| `yunet_blob.bin` + `yunet_blob_heads.json` | jak wyżej, dla detekcji | `scripts/yunet_compile.py` |

Modele `.onnx` są używane przez ścieżkę programową (procesor) **oraz** jako
wejście kompilatorów. Bloby są używane, gdy liczy tkanina — a to stan docelowy:
bez nich analiza klatki rośnie ze 77 do 141 ms.

Wszystkie pięć plików instaluje receptura `meta-domofon/recipes-domofon/domofon-models`.
Jest osobna od `domofon`, bo tamta używa `externalsrc`, a ta klasa wyłącza
pobieranie i rozpakowywanie — modeli z sieci nie dałoby się tam ściągnąć.

## Odtworzenie z czystego klona

    ./scripts/build_blobs.sh

Skrypt pobiera oba modele po **niezmiennym commicie** OpenCV Zoo, sprawdza sumy
SHA-256, składa klatki kalibracyjne, uruchamia oba kompilatory i porównuje wynik
z plikami wgrywanymi na płytkę.

## Po co jest kalibracja (i po co NIE jest)

Silnik w tkaninie liczy na liczbach całkowitych 8-bitowych, a model ma wagi
zmiennoprzecinkowe. Kompilator musi znać zakresy wartości pośrednich w każdej
warstwie, więc przepuszcza przez sieć garść obrazów i zapisuje z nich **maksima**.

Kalibracja **nie uczy sieci niczyjej twarzy i nie tworzy wzorców autoryzacji**.
Wzorce powstają osobno, ze zdjęć robionych w aplikacji, i leżą w `patterns/` na
płytce. Z obrazów kalibracyjnych zostaje kilkadziesiąt liczb, nie obrazy.

Zestaw kalibracyjny musi jednak **wywoływać w sieci podobne zakresy co prawdziwe
twarze**, bo inaczej przeliczniki są źle dobrane. Zmierzone 18 września 2026 na
dwunastu wyrównanych twarzach z kamery — zgodność wektora cech z wersją
zmiennoprzecinkową:

| zestaw kalibracyjny | min | mediana | max |
|---|---|---|---|
| syntetyczny (`models/calib`, w repozytorium) | 0,919 | **0,940** | 0,954 |
| prawdziwe twarze z kamery | 0,993 | **0,995** | 0,996 |

To ma znaczenie, bo wzorce autoryzacji bywają zapisywane przez ścieżkę
programową (pełna precyzja), a porównywane z wektorami z tkaniny. Im gorsza
kalibracja, tym mniejszy margines przy progu dopasowania.

### Dlatego dwa tryby

**Sprawdzenie łańcucha** — zestaw syntetyczny z repozytorium, bez zdjęć
kogokolwiek, odtwarzalny co do bajtu:

    ./scripts/build_blobs.sh

**Produkcja** — własne klatki twarzy z kamery, trzymane lokalnie, poza
repozytorium:

    KALIBRACJA=~/kalibracja-domofon ./scripts/build_blobs.sh

Klatki przygotowuje się z nagrania albo z kamery; wystarczy kilkanaście
wyrównanych wycinków 112×112. Zestaw syntetyczny odtwarza się poleceniem
`scripts/make_synthetic_calib.py`.

## Czego NIE da się odtworzyć

Blob wgrany do 18 września 2026 powstał z kalibracji, której już nie ma — ani
zestaw syntetyczny, ani obrazy z `build/` nie dają go bajt w bajt. Od tej daty
prowenencja jest zapisana: skrypt, zestaw i sumy kontrolne są w repozytorium.
