# Domofon HDL

Projekt HDL dla akceleratora FPGA toru analizy obrazu z `domofon/prototyp`.
Pierwszy kamien milowy przyspiesza regularne operacje pikselowe:

- konwersja RGB/BGR do skali szarosci,
- okno 3x3 dla filtracji strumieniowej,
- mapa krawedzi Sobel dla detekcji telefonu,
- Laplacian i akumulacja statystyk ostrosci twarzy w ROI.

Docelowa platforma to Agilex 5. Rdzenie sa pisane tak, aby mnozenia i
akumulacje mogly mapowac sie na bloki DSP, a bufory linii na M20K/MLAB.

## Struktura

```text
docs/
  architecture.md       architektura etapow akceleratora
  register_map.md      plan rejestrow wrappera Avalon-MM
constraints/
  domofon_pixel_core.sdc minimalny zegar dla analizy Quartusa
ip/
  domofon_edge_accel_mm/ opis IP dla Platform Designer
rtl/
  domofon_pixel_core.sv rdzen strumieniowy MVP
  domofon_edge_stream_wrapper.sv wrapper strumieniowy edge-map pod DMA
  domofon_edge_accel_mm.sv top Avalon-MM/Avalon-ST pod Platform Designer
  preproc_pkg.sv        stale i funkcje pomocnicze
sim/
  tb_domofon_pixel_core.sv prosty testbench RTL
scripts/
  create_quartus_project.tcl generuje projekt Quartus w build/quartus
  create_edge_subsystem.tcl generuje maly system Platform Designer
  create_dma_subsystem.tcl generuje akcelerator z mSGDMA read/write
  quartus_env.sh       dodaje Quartus/Questa 26.1 do PATH
  run_qsys_edge_subsystem.sh generuje build/platform/domofon_edge_subsystem.qsys
  run_qsys_dma_subsystem.sh generuje build/platform/domofon_dma_subsystem.qsys
  run_quartus_analysis.sh Analysis & Elaboration w Quartus
  run_quartus_compile.sh pelna kompilacja bez GUI
  run_questa.sh        uruchomienie symulacji w Questa FSE
  run_verilator.sh      uruchomienie symulacji, jesli Verilator jest dostepny
```

## MVP

`domofon_pixel_core` jest czystym rdzeniem pikselowym, a
`domofon_edge_accel_mm` dodaje pierwszy wrapper systemowy pod DMA. Integracja z
systemem SoC powinna teraz dodac w Platform Designer:

- wejscie Avalon-ST z mSGDMA czytajacego bufor klatki,
- wyjscie Avalon-ST do mSGDMA zapisujacego edge map,
- Avalon-MM dla konfiguracji rozmiaru, ROI i progow,
- male FIFO wynikowe dla edge map albo listy punktow krawedziowych,
- przerwanie `done` po zakonczeniu klatki.

## Kolejne kroki

1. Porownac wynik grayscale/Sobel/Laplacian z GoCV na zapisanych klatkach.
2. Dodac komponent Platform Designer dla `domofon_edge_accel_mm`.
3. Polaczyc wrapper z mSGDMA i buforami HPS/CMA albo DDR FPGA na DE25-Nano.
4. Wpiac backend FPGA do `internal/auth` jako opcjonalny akcelerator shadow.
5. Rozszerzyc tor telefonu o Hough/linie albo o strumieniowy eksport edge map.

## Narzedzia

Domyslny flow jest przygotowany pod Quartus Pro / Questa FSE 26.1 w:

```bash
~/altera_pro/26.1
```

Jesli instalacja jest gdzie indziej, ustaw:

```bash
export ALTERA_PRO_ROOT=/sciezka/do/altera_pro/26.1
```
