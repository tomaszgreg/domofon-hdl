# Rejestry Wrappera

Ten plik opisuje wrapper `domofon_edge_accel_mm`. Interfejs rejestrowy jest
prostym slave Avalon-MM 32-bit. `avs_address` jest adresem slowa, a offsety w
tabeli sa podane jako offsety bajtowe widziane przez software.

| Offset | Nazwa | R/W | Opis |
| --- | --- | --- | --- |
| `0x00` | `CONTROL` | R/W | bit0 `enable`, bit1 `irq_enable`, bit2 `bgr_order` |
| `0x04` | `STATUS` | R/W1C | bit0 `busy`, bit1 `done`, bit2 `error`; zapis `1` do bit1/bit2 czysci flagi |
| `0x08` | `FRAME_SIZE` | R/W | `[15:0] width`, `[31:16] height` |
| `0x0c` | `FACE_ROI_XY` | R/W | `[15:0] x`, `[31:16] y` |
| `0x10` | `FACE_ROI_WH` | R/W | `[15:0] w`, `[31:16] h` |
| `0x14` | `LIGHT_ROI_XY` | R/W | `[15:0] x`, `[31:16] y` |
| `0x18` | `LIGHT_ROI_WH` | R/W | `[15:0] w`, `[31:16] h` |
| `0x1c` | `EDGE_THRESHOLD` | R/W | prog Sobel magnitude |
| `0x20` | `SRC_ADDR_LO` | R/W | adres bufora wejsciowego |
| `0x24` | `SRC_ADDR_HI` | R/W | adres bufora wejsciowego |
| `0x28` | `EDGE_ADDR_LO` | R/W | adres bufora edge map |
| `0x2c` | `EDGE_ADDR_HI` | R/W | adres bufora edge map |
| `0x30` | `GRAY_ADDR_LO` | R/W | opcjonalny adres bufora gray |
| `0x34` | `GRAY_ADDR_HI` | R/W | opcjonalny adres bufora gray |
| `0x38` | `SRC_STRIDE` | R/W | bajty na linie bufora wejsciowego, 0 oznacza `width*4` |
| `0x3c` | `EDGE_STRIDE` | R/W | bajty na linie edge map, 0 oznacza pakowanie ciagle |
| `0x40` | `LAP_COUNT` | R | liczba probek Laplacian w ROI |
| `0x48` | `LAP_SUM_LO` | R | suma Laplacian, dolne bity |
| `0x4c` | `LAP_SUM_HI` | R | suma Laplacian, gorne bity |
| `0x50` | `LAP_SUMSQ_LO` | R | suma kwadratow Laplacian, dolne bity |
| `0x54` | `LAP_SUMSQ_HI` | R | suma kwadratow Laplacian, gorne bity |
| `0x58` | `LIGHT_COUNT` | R | liczba pikseli ROI swiatla |
| `0x60` | `LIGHT_SUM_LO` | R | suma jasnosci ROI, dolne bity |
| `0x64` | `LIGHT_SUM_HI` | R | suma jasnosci ROI, gorne bity |
| `0x68` | `CYCLE_COUNTER` | R | licznik cykli zegara `clk`, wolny, do pomiaru czasu na sprzecie |
| `0x6c` | `FRAME_START_CYCLE` | R | wartosc `CYCLE_COUNTER` zatrzaśnięta na `frame_start_accept` |
| `0x70` | `LAST_PIXEL_CYCLE` | R | wartosc `CYCLE_COUNTER` zatrzaśnięta na kazdym przyjętym pikselu |

`enable` uzbraja akcelerator. Przetwarzanie faktycznie startuje na pierwszym
zaakceptowanym `startofpacket` strumienia pikseli. `busy` jest ustawiane od SOP
do `frame_done`, a `done` pozostaje ustawione do skasowania przez zapis do
`STATUS`.

Rejestry `SRC_ADDR_*`, `EDGE_ADDR_*`, `GRAY_ADDR_*` i stride sa czescia
kontraktu software, ale aktualny RTL nie wykonuje jeszcze dostepow master do
pamieci. W pierwszej integracji to mSGDMA czyta i zapisuje bufory, a wrapper
dostaje/publikuje tylko strumienie.

## Obliczenia po stronie CPU

Sharpness zgodny z OpenCV mozna policzyc z wynikow:

```text
mean = lap_sum / lap_count
variance = lap_sumsq / lap_count - mean * mean
```

Dla porownania z `faceSharpness` nalezy ustalic tolerancje, bo OpenCV uzywa
konkretnej definicji obramowania i typu `CV64F`.

## Edge map

Wejscie strumieniowe systemowego wrappera ma 32 bity na piksel. Bity `[23:0]`
niosą BGR/RGB zgodnie z `bgr_order`, a bity `[31:24]` sa ignorowane. To pasuje
do mSGDMA i buforow BGRx/RGBx; jesli zrodlem jest ciasne BGR24, software albo
osobny adapter musi przepakowac klatke.

Pierwszy wrapper strumieniowy pakuje `edge_flag` po 8 pikseli na bajt. Dla
rdzenia 3x3 poprawne krawedzie sa generowane dla wewnetrznych pikseli, a brzeg
obrazu powinien byc traktowany przez software jako zero. Dla 1920x1080
minimalny bufor 1-bit edge mapy to okolo 260 KiB, jesli zapisujemy tylko bity.

Jesli uzywamy DDR FPGA na DE25-Nano, rejestry adresowe moga wskazywac bufor w
tej przestrzeni zamiast w pamieci HPS/CMA. Driver po stronie HPS nadal powinien
raportowac czasy:

- `phone_fpga_submit_ms`,
- `phone_fpga_wait_ms`,
- `phone_fpga_total_ms`.

## LPDDR4B bring-up (PIO, poza `domofon_edge_accel_mm`)

Osobny od powyzszego wrappera. Trzy `altera_avalon_pio` w `peripheral_subsys`
(patrz `hdl/scripts/attach_lpddr4b_pios_to_peripheral_subsys.tcl`),
sterujace `domofon_lpddr4b_bringup_master` (`hdl/rtl/domofon_lpddr4b_bringup_master.sv`)
podlaczonym do `emif_io96b_lpddr4` przez natywny AXI4 (patrz
`hdl/scripts/create_lpddr4b_subsys.tcl`). Adresy sa lokalne wobec
`peripheral_subsys` (przez `pb_cpu_0`, ten sam most co `led_pio`/`dipsw_pio`/
`button_pio` na `0x10060`-`0x10080`) — zweryfikowane na sprzecie jako
`h2f_lw_fizyczny_bazowy (0x20000000) + adres_lokalny` (potwierdzone przez
`domofon-fpga-regs@20020000` w drzewie urzadzen, ktore pokrywa
`domofon_edge_accel_mm`'owe `0x20000`-`0x20500`). **Brak wezla UIO/device-tree
dla tych trzech PIO** — dostep tylko przez `/dev/mem` (patrz
`prototyp/cmd/lpddr4btest`), nie przez `/dev/uio0`.

| Adres lokalny | Nazwa | Kierunek | Opis |
| --- | --- | --- | --- |
| `0x10090` | `LPDDR4B_CTRL_PIO` | W (1 bit) | Zbocze narastajace uruchamia nowy przebieg testu zapis/odczyt w `domofon_lpddr4b_bringup_master` |
| `0x100a0` | `LPDDR4B_STATUS_PIO` | R (4 bity) | bit0 `cal_ready` (= `s0_axi4_ctrl_ready_reset_n`, synchronizowany), bit1 `test_done`, bit2 `test_pass`, bit3 nieuzywany |
| `0x100b0` | `LPDDR4B_MISMATCH_PIO` | R (32 bity) | Liczba niezgodnosci z ostatniego przebiegu testu; wazna dopiero po `test_done=1` |

Test wewnetrzny (`domofon_lpddr4b_bringup_master`): 64 sekwencyjne
pojedyncze-beat zapisy (256-bit/32-bajtowe slowa, wzorzec zalezny od
indeksu), potem 64 odczyty z porownaniem. Zweryfikowane na sprzecie
2026-07-14: `cal_ready=1`, `test_pass=1`, `mismatch_count=0`.
