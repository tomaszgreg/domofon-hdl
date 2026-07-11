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
