# SFace na FPGA — plan silnika CNN dla Agilex 5 ("DLA bez DLA")

Cel: zdjąć z HPS rozpoznawanie twarzy (SFace, dziś ~150-270ms/klatkę na CPU)
i przy okazji zbudować OGÓLNY, deskryptorowy silnik CNN w fabric — tak, żeby
kolejne sieci (docelowo YuNet) były kwestią nowej tablicy deskryptorów i wag
w LPDDR4B, nie nowego RTL.

## 1. Model (z analizy ONNX, 2026-07-18)

`face_recognition_sface_2021dec.onnx`: MobileNet-v1-style backbone.

- Wejście `1x3x112x112`, wyjście `fc1: 1x128` (embedding, porównywany kosinusowo).
- 27x Conv (na przemian depthwise 3x3 i pointwise 1x1), 29x BatchNorm
  (do zwinięcia w wagi offline), 27x PReLU (per-kanałowe alpha), 1x Gemm
  (50176->128; 6.4M z 9.67M wszystkich parametrów!), Dropout=no-op.
- **574 MMAC/inferencję**; rozkład: ~92% MAC-ów to pointwise 1x1 (czyli
  mnożenie macierz x wektor per piksel — idealne pod tablicę DSP),
  depthwise to ~3%, Gemm 1%.
- Największa aktywacja: 803KB int8 (wczesne warstwy 112x112); od warstwy 7
  wszystko <=200KB.
- Stride'y tylko 1 i 2, kernel tylko 3x3 (dw) i 1x1 (pw). Trzy prymitywy
  wystarczą na CAŁĄ sieć: PW-conv, DW-conv, PReLU+requant. Gemm = PW-conv
  1x1 na "obrazie" 1x1x50176.

## 2. Arytmetyka: int8 z per-kanałową kwantyzacją

- Wagi: int8 per-kanał (symetrycznie), BN zwinięte przed kwantyzacją.
  9.7MB — mieszczą się w LPDDR4B setki razy.
- Aktywacje: int8 per-tensor (skala per warstwa, kalibrowana offline).
- Akumulacja int32, requant (mnożnik+shift per kanał) + PReLU w jednym
  kroku wyjściowym.
- DSP Agilex 5 w trybie tensor/int8 daje wielokrotne MAC-i int8 na blok;
  nawet w zwykłym trybie 18x19 dwa int8 MAC-i na blok są trywialne.
- **Bramka go/no-go (Faza 0)**: symulacja int8 w numpy vs fp32
  (onnxruntime) na realnych twarzach — mierzymy kosinus embeddingów
  fp32<->int8 oraz przesunięcie score'ów par twarzy względem progu 0.45.
  Kryterium: |delta score| < 0.02 przy medianie. Fallback: int16
  (DSP native, 2x pamięć wag, nadal ~5MB... wciąż trywialne dla LPDDR4B).

## 3. Architektura silnika

Deskryptorowa maszyna warstw — "program" sieci leży w pamięci:

```
LPDDR4B:  [tablica deskryptorów warstw][wagi wszystkich warstw][bufor A][bufor B]
fabric:   sekwencer -> {DW unit | PW unit} -> PReLU/requant -> writer
HPS:      CSR start/status przez lwhps2fpga (jak edge-accel), wejście/wyjście
          przez udmabuf (crop 112x112 in, embedding 128B out)
```

- **Deskryptor warstwy** (~32B): typ (dw/pw/fc), wymiary, stride, adresy
  wag/wejścia/wyjścia w LPDDR4B, skale requant, flaga PReLU. Sekwencer
  czyta deskryptory po kolei aż do "end" — dokładnie to, co robi DLA,
  minus kompilator (tablicę generuje skrypt z ONNX).
- **PW unit** (serce, ~92% pracy): tablica MAC int8 Cout_tile x Cin_tile
  (start: 32x32 = 1024 MAC; ~64-100 DSP w trybie tensor). Aktywacje
  streamowane per piksel z LPDDR4B (lub z małego cache M20K dla warstw
  <=200KB), wagi tile'owane z prefetchem (double-buffer w M20K).
  574MMAC / 1024MAC @ 250MHz ~= 2.2ms/inferencję teoretycznie;
  realnie z narzutami DDR celujemy <10ms.
- **DW unit**: 3 bufory linii (M20K) + 9-MAC na kanał, tile po kanałach.
  Mało pracy (3% MAC-ów), prostota > wydajność.
- **Ping-pong aktywacji w LPDDR4B**: warstwa czyta z A, pisze do B, swap.
  Zero wymagań na wielkie bufory M20K (803KB największa aktywacja).
- Budżet M20K: wagi-tile double-buffer (~8), linie DW (~6), FIFO
  streamingu (~6), deskryptory/CSR (~2) => ~22 z 43 wolnych. Bez ruszania
  efifo. DSP: ~64-100 z 370 wolnych. ALM: dużo zapasu (61% wolne).

## 4. Integracja z systemem

- LPDDR4B port s0_axi4: dziś wisi na nim bringup master — dojdzie
  arbitraż (lub mux CSR: bringup tylko do testów). Silnik potrzebuje
  jednego read/write mastera AXI4 z burstami.
- Wejście: Go wpisuje wyrównany crop 112x112x3 (po AlignCrop na HPS —
  zostaje na CPU, koszt ~1ms) do udmabuf, silnik sam kopiuje do LPDDR4B
  (albo F2SDRAM read przez istniejący tor). Wyjście: 128xint32/fp — CSR
  albo zapis do udmabuf.
- Go: `fpgaaccel.SFaceInfer(crop) -> [128]float32` za flagą
  `--fpga-sface`; `recognize()` w face.go wybiera backend. Shadow-mode
  (oba tory + porównanie score) na czas walidacji — wzorzec z toru
  phone-edge się sprawdził.

## 5. Weryfikacja

1. Faza 0: harness kwantyzacji (host, python) — go/no-go na int8.
2. Golden wektory per warstwa z harnessu -> TB Questa porównuje wyjście
   każdej warstwy bit w bit (int8 deterministyczne).
3. Fit/timing (M20K!), potem sprzęt: A/B embeddingi FPGA vs OpenCV fp32
   na nagraniu — rozkład score'ów jak przy walidacji autoryzacji.
4. Regresje jak zwykle: hough, lpddr4btest, live.

## 6. Kolejność robót

1. [Faza 0] Harness int8 + generator tablicy deskryptorów/wag z ONNX.
2. [Faza 1] RTL: sekwencer + PW unit + requant/PReLU (DW później,
   pierwsze testy na samych warstwach PW).
3. [Faza 2] DW unit + Gemm-as-PW + pełna sieć w TB.
4. [Faza 3] AXI master LPDDR4B + arbitraż z bringup masterem + CSR/qsys.
5. [Faza 4] Go driver + shadow mode + walidacja sprzętowa + przełączenie.

Ryzyka: (a) jakość int8 — mierzalna w Fazie 0 zanim powstanie linijka
RTL; (b) przepustowość LPDDR4B przy streamingu aktywacji — ale 2x803KB
na warstwę przy GB/s sekwencyjnego DDR to pojedyncze ms; (c) M20K — plan
mieści się w wolnych 43, a efifo/2 daje rezerwę 32; (d) arbitraż AXI na
s0_axi4 — najmniej znany element, izolowany w Fazie 3.
