# Bring-up MVP

## 1. Srodowisko Quartus/Questa

Projekt zaklada instalacje:

```text
~/altera_pro/26.1
```

Aktywacja narzedzi:

```bash
cd /home/togr/domofon/hdl
source scripts/quartus_env.sh
```

Skrypt powinien pokazac sciezki do:

- `quartus_sh`,
- `qsys-script`,
- `vsim`.

Ten skrypt jest przeznaczony do `source`, ale nie ustawia trybu `set -e`.
Dzieki temu nie zmienia zachowania Twojej interaktywnej powloki.

## 2. Symulacja RTL w Questa

```bash
cd /home/togr/domofon/hdl
bash scripts/run_questa.sh
```

Symulacja tworzy katalog:

```text
build/questa/
```

Oczekiwany wynik:

- testbench wypisuje kilka probek `filter`,
- pojawia sie `frame_done`,
- `lap_count` jest wiekszy od zera,
- `light_count` dla testu 5x5 wynosi 25.

## 3. Opcjonalnie: Verilator

Na maszynie z Verilatorem:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_verilator.sh
```

Oczekiwany wynik:

- testbench wypisuje kilka probek `filter`,
- pojawia sie `frame_done`,
- `lap_count` jest wiekszy od zera,
- `light_count` dla testu 5x5 wynosi 25.

Verilator nie jest czescia standardowej instalacji Quartusa. Jest niezaleznym
narzedziem open-source, przydatnym do szybkiego lintu i CI.

## 4. Analysis & Elaboration w Quartus

Pierwszy test Quartusa bez pelnego place & route:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_quartus_analysis.sh
```

W Quartus Pro 26.1 skrypt uzywa `quartus_syn --analysis_and_elaboration`.
Starszy `quartus_map` nie jest juz wspierany w tym flow.

Jesli terminal jest uruchamiany w trybie "zamknij po zakonczeniu", zapisz log:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_quartus_analysis.sh > build/quartus_analysis.log 2>&1
```

Skrypt tworzy projekt w:

```text
build/quartus/
```

Domyslny numer ukladu jest wziety z lokalnego GHRD:

```text
A5EB013BB23BE4SCS
```

Jesli chcesz uzyc innego ukladu Agilex 5, nadpisz go przez:

```bash
export QUARTUS_DEVICE=twoj_part_number
bash scripts/run_quartus_analysis.sh
```

## 5. Pelna kompilacja bez GUI

Pelny flow Quartusa bez uruchamiania GUI:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_quartus_compile.sh
```

Skrypt wykonuje:

```text
quartus_sh -t scripts/create_quartus_project.tcl
quartus_syn
quartus_fit
quartus_asm
quartus_sta
```

Porty top-level sa oznaczone jako `VIRTUAL_PIN`, bo to jest kompilacja
blokowa rdzenia, a nie finalny top dla plytki. Finalny projekt GHRD/Platform
Designer powinien juz miec prawdziwe zegary, reset release, interconnect i
pinout plytki.

Domyslny SDC uzywa zegara 100 MHz (`10.000 ns`). To wystarcza dla MVP przy
jednym pikselu na cykl i klatkach 1080p30. Jesli zmienisz SDC na 200 MHz
(`5.000 ns`), aktualna wersja rdzenia moze nie zamknac timingu bez dodatkowego
potokowania.

## 6. Porownanie z prototypem

Pierwszy golden-model powinien porownac trzy wartosci:

- grayscale z `gocv.CvtColor(..., ColorBGRToGray)`,
- Sobel magnitude dla mapy krawedzi telefonu,
- wariancje Laplacian dla ROI twarzy.

W prototypie interesujace pola timingowe sa publikowane w `/auth/status`:

- `gray_ms`,
- `sharpness_ms`,
- `phone_edge_map_ms`,
- `phone_line_detect_ms`,
- `phone_background_drop_ms`,
- `phone_context_filter_ms`,
- `phone_pair_detect_ms`.

## 7. Integracja systemowa

Minimalna integracja z SoC powinna miec trzy warstwy:

1. wrapper RTL z AXI4-Lite i strumieniem pikseli,
2. userspace driver albo prosty dostep przez UIO,
3. backend Go z fallbackiem CPU.

Backend Go powinien byc wlaczany jawnie flaga, np.:

```text
--fpga-preproc=/dev/uio0
```

Bez tej flagi aplikacja ma dzialac dokladnie tak jak teraz.

## 8. Kryterium przejscia dalej

Do etapu detekcji linii warto przejsc dopiero, gdy:

- RTL przechodzi testbench,
- roznice metryk mieszczą sie w ustalonej tolerancji,
- `gray_ms + sharpness_ms + phone_edge_map_ms` spada na realnej klatce 1080p,
- aplikacja nadal poprawnie blokuje autoryzacje przy telefonie.
