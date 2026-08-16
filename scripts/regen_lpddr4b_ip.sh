#!/usr/bin/env bash
# Odtwarza wytwory czterech instancji IP kontrolera LPDDR4B ze zrodel
# w ip/domofon_lpddr4b_subsys/src.
#
# Repozytorium trzyma tam WYLACZNIE zrodla: EMIF_Qsys_reference.qsys i cztery
# pliki .ip. Verilog, .qip, .cmp, .sdc, .vhd, .hex i katalogi synth powstaja
# tutaj -- razem 209 plikow.
#
# NIE mylic z run_qsys_lpddr4b_subsys.sh: tamten uruchamia qsys-script, ktory
# TWORZY definicje systemu w build/platform i nie produkuje zadnego wytworu.
# Generatorem jest qsys-generate, uruchamiany osobno dla kazdej instancji.
#
# Zmierzone 16 sierpnia 2026 na kopii drzewa ze zrodlami i niczym wiecej:
# odtworzone 209 z 209, z czego 197 bit w bit. Rozniace sie 12 to .html, .xml
# i .sopcinfo, ktore zapisuja w sobie bezwzgledna sciezke katalogu generacji
# -- dlatego wlasnie nie sa wersjonowane. Build ich nie potrzebuje: pelna
# kompilacja GHRD bez nich dala 0 bledow i te same 40 349 ALM.
set -uo pipefail

QUARTUS="${QUARTUS_ROOT:-/home/togr/altera_pro/26.1/quartus}"
export PATH="$QUARTUS/bin:$QUARTUS/sopc_builder/bin:$PATH"

cd "$(dirname "$0")/.."
SRC=ip/domofon_lpddr4b_subsys/src

command -v qsys-generate >/dev/null \
  || { echo "regen: brak qsys-generate; ustaw QUARTUS_ROOT" >&2; exit 1; }

# qsys-generate potrzebuje projektu Quartusa dla ustawien ukladu.
if [ ! -f build/quartus/domofon_pixel_core.qpf ]; then
  echo "== projekt Quartusa (build/quartus)"
  quartus_sh -t scripts/create_quartus_project.tcl >/dev/null \
    || { echo "regen: nie udalo sie zrobic projektu" >&2; exit 1; }
fi

failed=()
for ip in "$SRC"/*.ip; do
  echo "=== $(basename "$ip")"
  qsys-generate "$ip" --synthesis=VERILOG \
    --quartus-project=build/quartus/domofon_pixel_core.qpf \
    --rev=domofon_pixel_core || failed+=("$ip")
done

echo
if [ ${#failed[@]} -gt 0 ]; then
  printf 'regen: NIE POWIODLO SIE dla %d instancji:\n' "${#failed[@]}"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
echo "regen: gotowe, $(find "$SRC" -type f | wc -l) plikow w $SRC"
