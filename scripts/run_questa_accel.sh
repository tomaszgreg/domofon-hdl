#!/usr/bin/env bash
# Uruchamia bench akceleratora (tb_domofon_edge_accel_gray) -- ten, ktory
# przechodzi przez CSR, wiec sprawdza sciezke odczytu rejestrow.
#
# Powstal, bo receptura tego benchu istniala WYLACZNIE w build/questa_gray,
# czyli w katalogu ignorowanym przez gita. Byla przy tym nieaktualna: nie
# kompilowala wersji x4, ktore domofon_edge_accel_mm instancjonuje od czasu
# przejscia na cztery piksele na takt, wiec bench nie dawal sie uruchomic w
# ogole -- "Module 'domofon_edge_stream_wrapper_x4' is not defined". Odkryte
# 17 sierpnia 2026 przy weryfikacji zatrzasku statystyk.
#
# Kolejnosc plikow ma znaczenie: preproc_pkg musi byc pierwszy, a moduly
# przed tymi, ktore je instancjonuja.
set -uo pipefail

cd "$(dirname "$0")/.."
HDL="$(pwd -P)"
DIR="$HDL/build/questa_accel"

export SALT_LICENSE_SERVER="${SALT_LICENSE_SERVER:-;/home/togr/.altera.quartus/questa_lic.dat}"
command -v vsim >/dev/null 2>&1 || source scripts/quartus_env.sh
command -v vsim >/dev/null 2>&1 \
  || { echo "run_questa_accel: brak vsim; ustaw ALTERA_PRO_ROOT" >&2; exit 1; }

mkdir -p "$DIR"; cd "$DIR"

# Wzorzec odniesienia. Nie jest wytworem -- nic go nie generuje, wiec lezy w
# sim/ jako zrodlo. Wczesniej istnial wylacznie w build/questa_gray, czyli w
# katalogu ignorowanym, przez co benchu nie dalo sie uruchomic z klonu.
cp "$HDL/sim/golden_edge.txt" . || { echo "brak sim/golden_edge.txt" >&2; exit 1; }

# Biblioteka work jest kasowana za kazdym razem. Nieaktualna work potrafi dac
# wynik identyczny z poprzednim i wyglada to jak "zmiana bez wplywu"; nieznany
# plusarg jest przy okazji ignorowany bez slowa.
cat > compile.do <<'EOF'
transcript file transcript.log
if {[file exists work]} { vdel -lib work -all }
vlib work
vmap work work
vlog -sv -work work ../../rtl/preproc_pkg.sv
vlog -sv -work work ../../rtl/domofon_pixel_core.sv
vlog -sv -work work ../../rtl/domofon_pixel_filter.sv
vlog -sv -work work ../../rtl/domofon_pixel_core_x4.sv
vlog -sv -work work ../../rtl/domofon_hough_voter.sv
vlog -sv -work work ../../rtl/domofon_edge_stream_wrapper.sv
vlog -sv -work work ../../rtl/domofon_edge_stream_wrapper_x4.sv
vlog -sv -work work ../../rtl/domofon_cnn_preproc.sv
vlog -sv -work work ../../rtl/domofon_cnn_preproc_x4.sv
vlog -sv -work work ../../rtl/domofon_edge_accel_mm.sv
vlog -sv -work work ../../sim/tb_domofon_edge_accel_gray.sv
quit -f
EOF

vsim -c -do compile.do > compile.log 2>&1
rc=$?
if [ $rc -ne 0 ] || grep -q "^\*\* Error" compile.log; then
  echo "run_questa_accel: kompilacja nieudana"; grep "^\*\* Error" compile.log | head -5; exit 1
fi

vsim -c work.tb_domofon_edge_accel_gray -do "run -all; quit -f" > run.log 2>&1
echo "-- wynik:"
grep -iE "PASS|FAIL|\*\* Error|Fatal" run.log | head -5
grep -q "PASS" run.log || { echo "run_questa_accel: bench NIE przeszedl (log: $DIR/run.log)"; exit 1; }
