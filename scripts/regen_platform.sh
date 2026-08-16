#!/usr/bin/env bash
# Odtwarza build/platform -- dwa podsystemy Platform Designera, ktore
# golden_top.qsf z GHRD czyta sciezkami bezwzglednymi, a ktorych nikt nie
# wersjonuje (build/ jest w .gitignore).
#
# Zmierzone 17 sierpnia 2026: po skasowaniu build/platform i tym skrypcie
# pelna kompilacja GHRD dala 40 349 ALM i zegary 111,11 / 200,28 / 322,58 MHz
# -- zgodnie z punktem odniesienia co do cyfry.
#
# TRZY RZECZY, KTORE MUSZA BYC TAK, A NIE INACZEJ
#
# 1. build/platform trzeba SKASOWAC przed regeneracja. Generator, ktory
#    zastanie istniejace katalogi, nadaje kolejny numer zamiast czystej nazwy.
#    Tak narosly warianty _0 .. _10: z 630 plikow w starym katalogu 515 bylo
#    numerowanymi duplikatami, a golden_top.qsf wskazywal na _10, czyli na
#    jedenaste pokolenie -- nazwy istniejace wylacznie na jednej maszynie.
#
# 2. build/platform NIE MOZE byc w --search-path. Podsystemy podbieraja sobie
#    wtedy instancje: akcelerator wygenerowal sie pod ip/domofon_edge_subsystem
#    zamiast pod ip/domofon_dma_subsystem i kompilacja padla na
#    "Instance soc_inst|domofon_dma|accel instantiates undefined entity".
#
# 3. Podsystemu brzegowego NIE odtwarzamy. golden_top.qsf nie odwoluje sie do
#    niego ani razu, jego odcisk listy portow pochodzi sprzed CNN, preprocesora
#    i Hougha ("declares port cnn_blob_base which is missing in entity accel"),
#    a jego obecnosc powoduje punkt 2. Skrypt run_qsys_edge_subsystem.sh
#    zostaje w repozytorium, ale do budowy nie sluzy.
#
# Pozostale run_qsys_*.sh (attach_dma, remove_ocm, repair_ghrd_f2sdram,
# update_cnn_ctrl) nie dotycza tego katalogu -- przeksztalcaja qsys_top.qsys
# w GHRD, ktory jest wersjonowanym zrodlem i ich skutki juz w sobie niesie.
set -uo pipefail

QUARTUS="${QUARTUS_ROOT:-/home/togr/altera_pro/26.1/quartus}"
export PATH="$QUARTUS/bin:$QUARTUS/sopc_builder/bin:$PATH"

cd "$(dirname "$0")/.."
HDL="$(pwd -P)"
PLAT="$HDL/build/platform"

command -v qsys-generate >/dev/null \
  || { echo "regen: brak qsys-generate; ustaw QUARTUS_ROOT" >&2; exit 1; }

echo "== kasuje build/platform (patrz punkt 1 w naglowku)"
rm -rf "$PLAT"

failed=()
for s in run_qsys_dma_subsystem run_qsys_lpddr4b_subsys; do
  echo "== $s.sh"
  bash "scripts/$s.sh" >/dev/null 2>&1 || failed+=("$s.sh")
done

for q in "$PLAT"/*.qsys; do
  [ -e "$q" ] || continue
  echo "== qsys-generate $(basename "$q")"
  qsys-generate "$q" --synthesis=VERILOG \
    --search-path="$HDL/ip,$HDL/ip/domofon_edge_accel_mm,$HDL/ip/domofon_lpddr4b_subsys,\$" \
    --quartus-project=build/quartus/domofon_pixel_core.qpf \
    --rev=domofon_pixel_core >/dev/null 2>&1 || failed+=("$(basename "$q")")
done

echo
if [ ${#failed[@]} -gt 0 ]; then
  printf 'regen: NIE POWIODLO SIE dla %d pozycji:\n' "${#failed[@]}"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
echo "regen: gotowe, $(find "$PLAT" -type f | wc -l) plikow w build/platform"
echo "       (dla porownania: stary katalog mial 630, w tym 515 numerowanych duplikatow)"
