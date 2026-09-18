#!/usr/bin/env bash
# Odtwarza wagi dla silnika CNN z modeli ONNX.
#
# Wyniki (sface_blob.bin, yunet_blob.bin, yunet_blob_heads.json) sa wersjonowane
# w warstwie Yocto, bo obraz musi je miec, a kompilacja wymaga pythona z onnx --
# czego w Yocto nie ma. Ten skrypt jest droga ODTWORZENIA tamtych plikow: modele
# przychodza z sieci po sumie kontrolnej, kalibracja lezy w repozytorium, wiec
# wynik zalezy wylacznie od rzeczy, ktore da sie sklonowac.
#
#   ./scripts/build_blobs.sh [katalog-wyjsciowy]
#
# Na koniec porownuje sumy z tymi, ktore sa wgrywane na plytke, i mowi wprost,
# czy wyszlo bajt w bajt.
set -euo pipefail

KATALOG_SKRYPTU="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$KATALOG_SKRYPTU/.." && pwd)"
WY="${1:-$REPO/build/blobs}"
MODELE="$WY/modele"
# Domyslnie zestaw syntetyczny z repozytorium -- zadnych zdjec, odtwarzalny co do
# bajtu. Do PRODUKCJI podstaw wlasne klatki twarzy z kamery:
#   KALIBRACJA=/sciezka/do/moich/klatek ./scripts/build_blobs.sh
# Zmierzone 18 wrzesnia 2026, zgodnosc wektora cech z wersja zmiennoprzecinkowa
# na dwunastu wyrownanych twarzach: syntetyczny 0,940; prawdziwe twarze 0,995.
KALIB="${KALIBRACJA:-$REPO/models/calib}"
WARSTWA="$REPO/../yocto/meta-domofon/recipes-domofon/domofon-models/files"

ZOO_REV=47534e27c9851bb1128ccc0102f1145e27f23f98
ZOO=https://media.githubusercontent.com/media/opencv/opencv_zoo/$ZOO_REV/models

YUNET_SHA=8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4
SFACE_SHA=0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79

mkdir -p "$MODELE" "$WY"

pobierz() {
    local plik=$1 adres=$2 suma=$3
    if [ -f "$MODELE/$plik" ] && echo "$suma  $MODELE/$plik" | sha256sum -c --status; then
        echo "-- $plik: juz jest, suma zgodna"
        return
    fi
    echo "-- pobieram $plik"
    curl -fsSL --retry 3 -o "$MODELE/$plik" "$adres"
    # Suma sprawdzana ZAWSZE: cichy podmieniony model dalby bloby, ktore
    # wygladaja poprawnie i rozpoznaja kogos innego.
    echo "$suma  $MODELE/$plik" | sha256sum -c --status \
        || { echo "BLAD: $plik ma inna sume niz oczekiwana" >&2; exit 1; }
}

pobierz face_detection_yunet_2023mar.onnx "$ZOO/face_detection_yunet/face_detection_yunet_2023mar.onnx" "$YUNET_SHA"
pobierz face_recognition_sface_2021dec.onnx "$ZOO/face_recognition_sface/face_recognition_sface_2021dec.onnx" "$SFACE_SHA"

[ -d "$KALIB" ] || { echo "BLAD: brak katalogu kalibracji $KALIB" >&2; exit 1; }

echo "-- skladam klatki kalibracyjne SFace z $KALIB"
python3 "$KATALOG_SKRYPTU/make_sface_calib.py" --wejscie "$KALIB" --wyjscie "$WY/sface_calib.raw"

echo "-- kompiluje SFace"
python3 "$KATALOG_SKRYPTU/sface_compile.py" \
    --model "$MODELE/face_recognition_sface_2021dec.onnx" \
    --calib "$WY/sface_calib.raw" \
    --out "$WY/sface_blob.bin"

echo "-- kompiluje YuNet"
python3 "$KATALOG_SKRYPTU/yunet_compile.py" \
    --model "$MODELE/face_detection_yunet_2023mar.onnx" \
    --out "$WY/yunet_blob.bin" \
    --calib "$KALIB"/*.png

echo
echo "== porownanie z wagami wgrywanymi na plytke"
for plik in sface_blob.bin yunet_blob.bin yunet_blob_heads.json; do
    if [ ! -f "$WY/$plik" ]; then
        printf "  %-24s BRAK WYNIKU\n" "$plik"
        continue
    fi
    nowy=$(sha256sum "$WY/$plik" | cut -d' ' -f1)
    if [ -f "$WARSTWA/$plik" ]; then
        stary=$(sha256sum "$WARSTWA/$plik" | cut -d' ' -f1)
        if [ "$nowy" = "$stary" ]; then
            printf "  %-24s bajt w bajt jak w warstwie\n" "$plik"
        else
            printf "  %-24s ROZNI SIE od warstwy\n" "$plik"
            printf "  %-24s   zbudowany: %s\n" "" "${nowy:0:16}"
            printf "  %-24s   w warstwie: %s\n" "" "${stary:0:16}"
        fi
    else
        printf "  %-24s %s (w warstwie brak)\n" "$plik" "${nowy:0:16}"
    fi
done
echo
echo "Wynik w $WY. Aby wgrac go do obrazu, skopiuj pliki do:"
echo "  $WARSTWA"
