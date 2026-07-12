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

Nowy top systemowy mozna sprawdzic tym samym skryptem:

```bash
cd /home/togr/domofon/hdl
QUARTUS_TOP_LEVEL_ENTITY=domofon_edge_accel_mm bash scripts/run_quartus_analysis.sh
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

1. wrapper RTL z Avalon-MM i strumieniem pikseli,
2. userspace driver albo prosty dostep przez UIO,
3. backend Go z fallbackiem CPU.

Backend Go powinien byc wlaczany jawnie flaga, np.:

```text
--fpga-mode=shadow --fpga-device=/dev/uio0
```

Bez tej flagi aplikacja ma dzialac dokladnie tak jak teraz.

Pierwszy krok Platform Designer bez GUI generuje maly subsystem z naszym IP i
eksportowanymi interfejsami:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_qsys_edge_subsystem.sh
```

Wynik:

```text
build/platform/domofon_edge_subsystem.qsys
```

Ten subsystem jest przeznaczony do wpiecia w finalny projekt HPS/GHRD:

- `csr` do lightweight HPS bridge albo UIO,
- `pixels_in` do zrodla strumienia z mSGDMA read,
- `edge_out` do mSGDMA write,
- `irq` do przerwania HPS.

Kolejny subsystem zawiera juz dwa mSGDMA i laczy tor:

```text
dma_read.mm_read -> dma_read.st_source -> accel.pixels_in
accel.edge_out -> dma_write.st_sink -> dma_write.mm_write
```

Generowanie:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_qsys_dma_subsystem.sh
```

Wynik:

```text
build/platform/domofon_dma_subsystem.qsys
```

Domyslnie subsystem wlacza programowalne bursty mSGDMA bez zmiany formatu pikseli:

```text
DOMOFON_DMA_BURST_ENABLE=1
DOMOFON_DMA_MAX_BURST_COUNT=16
DOMOFON_DMA_PROGRAMMABLE_BURST_ENABLE=1
DOMOFON_DMA_READ_DATA_WIDTH=32
DOMOFON_DMA_WRITE_DATA_WIDTH=8
```

Przy takim bitstreamie userspace moze zmieniac burst count w deskryptorach bez
ponownej kompilacji Quartusa, np. `--fpga-read-burst 16 --fpga-write-burst 16`
w `intercom-server` albo `-read-burst 16 -write-burst 16` w `dmatest`. Wartosc
0 zostawia pola burst count wyzerowane i jest kompatybilna ze starym
bitstreamem.

Do ostroznych testow szerokosci magistrali nadal mozna nadpisac parametry
srodowiskowe, np. najpierw tylko:

```bash
DOMOFON_DMA_READ_DATA_WIDTH=64 bash scripts/run_qsys_dma_subsystem.sh
```

Do finalnego HPS/GHRD trzeba podlaczyc:

- `dma_read_csr`, `dma_read_descriptor`, `dma_write_csr`,
  `dma_write_descriptor` i `accel_csr` do lekkiego mostka HPS,
- `dma_read_mm` i `dma_write_mm` do HPS SDRAM albo DDR FPGA,
- `dma_read_irq` i `dma_write_irq` do HPS interrupt receiver.

Skrypt `scripts/attach_dma_to_parent.tcl` wpina ten subsystem do wskazanego
systemu Platform Designer bez GUI. Jest parametryczny, bo nazwy interfejsow w
GHRD/HPS zaleza od wersji projektu nadrzednego.

Przyklad dla systemu z interfejsami podobnymi do przykladow Agilex 5:

```bash
cd /home/togr/domofon/hdl
export DOMOFON_ATTACH_CLK=csr_clk.out_clk
export DOMOFON_ATTACH_RESET=csr_rst.out_reset
export DOMOFON_ATTACH_CSR_MASTER=agx5_hps.lwhps2fpga
export DOMOFON_ATTACH_MEM_SLAVE=f2sdram_adapter_256.axi4_sub
export DOMOFON_ATTACH_IRQ_RECEIVER=agx5_hps.fpga2hps_interrupt_irq0
bash scripts/run_qsys_attach_dma.sh path/to/parent.qsys build/platform/parent_with_domofon.qsys
```

Domyslna mapa pod lekkim mostkiem HPS:

```text
0x20000  dma_read_csr
0x20020  dma_read_descriptor
0x20040  dma_write_csr
0x20060  dma_write_descriptor
0x20400  accel_csr
```

Domyslne numery przerwan na `DOMOFON_ATTACH_IRQ_RECEIVER`:

```text
2  dma_read_irq
3  dma_write_irq
```

`accel_irq` nie jest eksportowany w MVP subsystemu. Do pierwszego uruchomienia
wystarcza status CSR akceleratora plus przerwania DMA.

Numery przerwan DMA mozna nadpisac zmiennymi:

```bash
export DOMOFON_ATTACH_READ_IRQ_NUMBER=4
export DOMOFON_ATTACH_WRITE_IRQ_NUMBER=5
```

Jesli adapter DDR w projekcie nadrzednym nie jest mapowany od zera, baze dla
masterow DMA mozna ustawic osobno:

```bash
export DOMOFON_ATTACH_READ_MEM_BASE=0x00000000
export DOMOFON_ATTACH_WRITE_MEM_BASE=0x00000000
```

W GHRD DE25-Nano nie podpinamy DMA bezposrednio do
`subsys_hps.f2sdram_adapter_axi4_sub`, bo po zaladowaniu systemu w Qsys 26.1 ten
eksport potrafi nie byc widoczny jako interfejs. Uzywamy juz istniejacego
posredniego wejscia:

```bash
export DOMOFON_ATTACH_MEM_SLAVE=ext_hps_f2sdram_master.windowed_slave
```

Po udanym attachu w GHRD przygotuj projekt Quartusa tak, zeby zmodyfikowany
system byl widziany jako oryginalny `qsys_top`:

```bash
cd /home/togr/domofon/hdl
quartus_sh -t scripts/prepare_ghrd_domofon_project.tcl /home/togr/domofon/GHRD /home/togr/domofon/hdl
```

Skrypt robi trzy rzeczy:

- kopiuje `qsys_top_domofon.qsys` na `qsys_top.qsys`, zostawiajac pierwszy
  backup jako `qsys_top.before-domofon.qsys`,
- usuwa dodatkowy wpis `QSYS_FILE qsys_top_domofon.qsys` z `golden_top.qsf`,
- dodaje sciezki IP i RTL akceleratora do projektu `golden_top`,
- luzuje stary wymog `package require -exact qsys 24.3` w lokalnym
  `custom_ip/f2sdram_adapter`, zeby komponent katalogowal sie pod Quartus 26.1.

Nastepny krok to generacja IP w kontekscie projektu GHRD:

Jesli `quartus_ipgenerate` raportuje, ze `f2sdram_adapter` nie ma interfejsow,
napraw instancje HPS-subsystemu przez Qsys Tcl:

```bash
cd /home/togr/domofon/hdl
bash scripts/run_qsys_repair_ghrd_f2sdram.sh
```

Ten krok wymienia pusty `altera_generic_component` na prawdziwy komponent
`custom_ip/f2sdram_adapter` i dopina w `qsys_top.qsys` jego clock/reset do
`clk_100` oraz `rst_in`. Ustawia tez `associatedClock` i `associatedReset` dla
`agilex_hps.fpga2hps_interrupt_irq0/1` w `hps_subsys.qsys` oraz dla
`subsys_hps.f2h_irq0_in/1_in` w `qsys_top.qsys`.

Skrypt wstawia tez jawny `domofon_irq_mapper` jako lokalny komponent
`domofon_irq_vector_mapper`, zamiast polegac na automatycznym mapperze Qsysa.
Mapowanie IRQ pozostaje takie samo: `dipsw=0`, `button=1`, `dma_read=2`,
`dma_write=3`. Wyjscie `sender` jest w opisie IP zadeklarowane jako
`INDIVIDUAL_REQUESTS`, a skrypt usuwa `irqNumber` z polaczenia do HPS, zeby Qsys
nie dodal drugiego, automatycznego mappera.

```bash
cd /home/togr/domofon/GHRD
quartus_ipgenerate --generate_project_ip_files --synthesis=verilog --clear_ip_generation_dirs golden_top -c golden_top
```

Po tym dopiero warto powtorzyc analysis/elaboration projektu GHRD.

## 8. Kryterium przejscia dalej

Do etapu detekcji linii warto przejsc dopiero, gdy:

- RTL przechodzi testbench,
- roznice metryk mieszczą sie w ustalonej tolerancji,
- `gray_ms + sharpness_ms + phone_edge_map_ms` spada na realnej klatce 1080p,
- aplikacja nadal poprawnie blokuje autoryzacje przy telefonie.
