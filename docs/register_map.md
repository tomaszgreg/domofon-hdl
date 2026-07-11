# Plan Rejestrow Wrappera

Ten plik opisuje docelowy wrapper AXI4-Lite. Obecny `domofon_pixel_core` jest
czystym rdzeniem strumieniowym i jeszcze nie implementuje tych rejestrow.

| Offset | Nazwa | R/W | Opis |
| --- | --- | --- | --- |
| `0x00` | `CONTROL` | R/W | bit0 `start`, bit1 `irq_enable`, bit2 `bgr_order` |
| `0x04` | `STATUS` | R | bit0 `busy`, bit1 `done`, bit2 `error` |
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
| `0x38` | `SRC_STRIDE` | R/W | bajty na linie bufora wejsciowego, 0 oznacza `width*3` |
| `0x3c` | `EDGE_STRIDE` | R/W | bajty na linie edge map, 0 oznacza pakowanie ciagle |
| `0x40` | `LAP_COUNT` | R | liczba probek Laplacian w ROI |
| `0x48` | `LAP_SUM_LO` | R | suma Laplacian, dolne bity |
| `0x4c` | `LAP_SUM_HI` | R | suma Laplacian, gorne bity |
| `0x50` | `LAP_SUMSQ_LO` | R | suma kwadratow Laplacian, dolne bity |
| `0x54` | `LAP_SUMSQ_HI` | R | suma kwadratow Laplacian, gorne bity |
| `0x58` | `LIGHT_COUNT` | R | liczba pikseli ROI swiatla |
| `0x60` | `LIGHT_SUM_LO` | R | suma jasnosci ROI, dolne bity |
| `0x64` | `LIGHT_SUM_HI` | R | suma jasnosci ROI, gorne bity |

## Obliczenia po stronie CPU

Sharpness zgodny z OpenCV mozna policzyc z wynikow:

```text
mean = lap_sum / lap_count
variance = lap_sumsq / lap_count - mean * mean
```

Dla porownania z `faceSharpness` nalezy ustalic tolerancje, bo OpenCV uzywa
konkretnej definicji obramowania i typu `CV64F`.

## Edge map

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
