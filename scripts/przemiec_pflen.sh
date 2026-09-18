#!/usr/bin/env bash
# Przemiata PF_LEN (dlugosc paczki prefetcha odczytu) w benchu memstall.
#
# DLACZEGO WLASNIE TEN BENCH: tb_domofon_cnn_engine_yunet steruje portem
# silnika BEZPOSREDNIO -- nie ma w nim ani domofon_cnn_axi, ani prefetcha, ani
# opoznienia pamieci. Wszystkie liczby, ktore z niego wychodza, opisuja silnik
# przy pamieci odpowiadajacej w nastepnym takcie, wiec do oceny prefetcha nie
# nadaje sie w ogole. tb_domofon_cnn_memstall instancjonuje caly stos i
# odbiornik o zadanym opoznieniu (+LAT w taktach AXI, 40 ~= obieg do EMIF przy
# 310 MHz).
#
# OKNO MUSI BYC DLUGIE: +WIN=1 (domyslne) NIE zawiera odczytow aktywacji, czyli
# 82% ruchu -- PF_LEN 16 i 32 wychodzily wtedy na identyczne 310 559 cykli.
# Identyczny wynik dwoch konfiguracji prawie zawsze znaczy "parametr nie
# zadzialal", a nie "zmiana bez wplywu". Stad +WIN=10.
#
# Co sprawdzamy: ar_busy dopuszcza JEDNA transakcje odczytu w locie, wiec na
# kazdej granicy paczki silnik placi pelne opoznienie od nowa.
#
# PF_LEN nie jest plusargiem ani parametrem przekazywanym przez top, wiec
# zmieniamy wartosc domyslna w RTL-u miedzy przebiegami i przywracamy na koncu
# (trap EXIT).
set -uo pipefail

HDL="$(cd "$(dirname "$0")/.." && pwd)"
AXI="$HDL/rtl/domofon_cnn_axi.sv"
DIR="$HDL/build/questa_memstall"
LOG="${WYNIKI:-$HDL/build}/pflen-$(date +%Y%m%d-%H%M)"; mkdir -p "$LOG"

cd "$HDL"
command -v vsim >/dev/null 2>&1 || source scripts/quartus_env.sh
command -v vsim >/dev/null 2>&1 || { echo "BRAK vsim -- sprawdz ALTERA_PRO_ROOT"; exit 1; }

ORYG=$(grep -oE "parameter int PF_LEN = [0-9]+" "$AXI" | grep -oE "[0-9]+$")
echo "== PF_LEN w repozytorium: $ORYG (przywroce na koncu)"
przywroc() { sed -i -E "s/parameter int PF_LEN = [0-9]+/parameter int PF_LEN = $ORYG/" "$AXI"; }
trap przywroc EXIT

mkdir -p "$DIR"
# Bench czyta blob i wejscie z katalogu biezacego; blobow nie ma w repozytorium,
# buduje je scripts/build_blobs.sh.
cp -n "$HDL/build/questa_cnn_realsface_full/sface_blob.bin" "$DIR/" 2>/dev/null
cp -n "$HDL/build/xp40/yunet_blob.bin" "$DIR/" 2>/dev/null
for f in build/xp40/input_int8.bin build/xpstr40/input_int8.bin; do
  [ -f "$HDL/$f" ] && cp -n "$HDL/$f" "$DIR/input_int8.bin" 2>/dev/null && break
done
ls "$DIR"/*.bin 2>/dev/null | sed 's|.*/|   dane: |'

for PF in 16 32 64; do
  echo
  echo "===== PF_LEN=$PF  ($(date +%H:%M:%S))"
  sed -i -E "s/parameter int PF_LEN = [0-9]+/parameter int PF_LEN = $PF/" "$AXI"
  grep -oE "parameter int PF_LEN = [0-9]+" "$AXI" | sed 's/^/   /'
  ( cd "$DIR" && cat > compile.do <<'EOF'
transcript file transcript.log
if {[file exists work]} { vdel -lib work -all }
vlib work
vmap work work
vlog -sv -work work ../../rtl/domofon_cnn_requant.sv
vlog -sv -work work ../../rtl/domofon_cnn_pw_mac_lane.sv
vlog -sv -work work ../../rtl/domofon_cnn_pw_core.sv
vlog -sv -work work ../../rtl/domofon_cnn_dw_mac_lane.sv
vlog -sv -work work ../../rtl/domofon_cnn_dw_core.sv
vlog -sv -work work ../../rtl/domofon_cnn_engine.sv
vlog -sv -work work ../../rtl/domofon_cnn_mem_cdc.sv
vlog -sv -work work ../../rtl/domofon_cnn_axi.sv
vlog -sv -work work ../../rtl/preproc_pkg.sv
vlog -sv -work work ../../rtl/domofon_cnn_preproc.sv
vlog -sv -work work ../../rtl/domofon_cnn_preproc_writer.sv
vlog -sv -work work ../../rtl/domofon_cnn_top.sv
vlog -sv -work work ../../sim/tb_domofon_cnn_memstall.sv
quit -f
EOF
    vsim -c -do compile.do > "$LOG/pf$PF-compile.log" 2>&1
    rc=$?
    if [ $rc -ne 0 ] || grep -q "^\*\* Error" "$LOG/pf$PF-compile.log"; then
      echo "   KOMPILACJA NIEUDANA"; grep "^\*\* Error" "$LOG/pf$PF-compile.log" | head -n 3 | sed 's/^/   /'; continue
    fi
    vsim -c work.tb_domofon_cnn_memstall -do "run -all; quit -f" +LAT=40 +WIN=10 +YUNET +BLOB=yunet_blob.bin \
      > "$LOG/pf$PF-run.log" 2>&1 )
  echo "   EXIT=$?"
  grep -E "calosc|czekanie na AR|w locie|beaty wyniku|aktywacji" "$LOG/pf$PF-run.log" \
    2>/dev/null | head -n 6 | sed 's/^/   /'
done

echo
echo "PFLEN=gotowe ; logi: $LOG"
