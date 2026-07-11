# Architektura Akceleratora

## Zakres pierwszej wersji

Pierwsza wersja akceleratora obejmuje operacje, ktore w prototypie sa
wywolywane dla kazdej analizowanej klatki i maja regularny charakter
strumieniowy:

- `grayFrame` z `internal/auth/face.go`,
- `faceSharpness` z `internal/auth/face.go`,
- mapa krawedzi uzywana przez detektor telefonu w `internal/auth/phone.go`,
- metryka sredniej jasnosci ROI dla testu reakcji na swiatlo.

Na tym etapie YuNet, SFace, ORB i logika sesji zostaja po stronie CPU. To
zmniejsza ryzyko projektu i pozwala szybko sprawdzic zysk z FPGA.

## Tor danych

```text
decoded frame in memory
        |
        v
   DMA / stream
        |
        v
 RGB/BGR -> gray -> 3x3 window
        |             |
        |             +--> Sobel magnitude / edge bit
        |             |
        |             +--> Laplacian sum/sum_sq for face ROI
        |
        +--> mean gray for light ROI
```

CPU pozostaje wlascicielem decyzji wysokiego poziomu:

- tracker twarzy,
- progi autoryzacji,
- stabilizacja detekcji telefonu,
- rozpoznanie tozsamosci,
- odpowiedz API.

Reset `rst_n` w rdzeniu MVP jest aktywny nisko, ale probkowany synchronicznie
do `clk`. To jest celowe: adresy buforow linii inferowanych jako RAM nie powinny
byc sterowane przez rejestry z asynchronicznym czyszczeniem w docelowym Agilex 5.

Domyslny constraint MVP to 100 MHz. Przy jednym pikselu na cykl daje to zapas
dla 1080p30. Cel 200 MHz zostaje sensowny dla kolejnej iteracji, ale wymaga
dodatkowego potokowania sciezki okna 3x3, Sobela/Laplaciana i akumulacji.

## Wykorzystanie DSP

Bloki DSP w Agilex 5 powinny zostac uzyte przede wszystkim dla:

- `gray = (77*R + 150*G + 29*B) >> 8`,
- `laplacian * laplacian` dla wariancji ostrosci,
- przyszlych iloczynow skalarnych dla geometrii linii,
- przyszlego cosine similarity embeddingow SFace.

Sobel i Laplacian 3x3 sa glownie add/sub, ale akumulacja kwadratow i pozniejsze
rdzenie geometrii dobrze wypelniaja DSP.

## Podzial etapow

### Etap A: pixel core

Wejscie to strumien pikseli w kolejnosci row-major. Wyjscia:

- gray,
- sobel magnitude,
- edge flag,
- sum/sum_sq/count Laplacian dla ROI.

### Etap B: wrapper systemowy

Wrapper dodaje:

- rejestry Avalon-MM,
- deskryptory buforow DMA,
- status `busy/done/error`,
- przerwanie konca klatki.

Pierwszy wrapper strumieniowy to `domofon_edge_stream_wrapper`. Opakowuje
`domofon_pixel_core` w prosty tor:

```text
Avalon/AXI stream BGR/RGB pixels
        |
        v
domofon_pixel_core
        |
        +--> packed 1-bit edge map stream
        +--> lap/light counters
```

Wyjscie edge map jest pakowane po 8 pikseli na bajt. Rdzen `pixel_core`
generuje krawedzie dla wewnetrznego okna 3x3, wiec software powinien traktowac
brzeg obrazu jako zera albo rozpakowac mape do bufora z ramka zerowa.

Na DE25-Nano mozemy uzyc dwoch wariantow buforowania:

- bufor HPS/CMA: najprostszy do pierwszego drivera, jedna kopia z `gocv.Mat`
  do bufora DMA;
- DDR FPGA: lepszy dla pozniejszego toru zero-copy/duzych buforow, mSGDMA czyta
  i zapisuje w przestrzeni DDR FPGA, a HPS wymienia tylko deskryptory/status.

W obu wariantach kontrakt software pozostaje podobny: fizyczny adres klatki
wejsciowej, adres edge map, konfiguracja progow/ROI i status konca ramki.

`domofon_edge_accel_mm` jest pierwszym topem systemowym dla Platform Designer.
Laczy `domofon_edge_stream_wrapper` z:

- slave Avalon-MM dla rejestrow konfiguracji i statusu,
- sink Avalon-ST dla pikseli BGR/RGB z DMA,
- source Avalon-ST dla spakowanej 1-bit mapy krawedzi,
- wyjsciem `irq`, aktywnym gdy `done && irq_enable`.

Rejestry adresow i stride sa przechowywane w bloku, ale sam obecny RTL nie jest
jeszcze masterem pamieci. Pierwszy wariant integracji powinien uzyc mSGDMA:
software programuje deskryptory mSGDMA, a rejestry akceleratora trzymaja
konfiguracje obrazu, ROI i progow.

### Etap C: detekcja telefonu

Dwie mozliwe sciezki:

- FPGA liczy edge map, CPU nadal robi `HoughLinesP`,
- FPGA liczy ograniczony Hough/top-N linii i CPU dostaje segmenty.

Druga sciezka jest docelowa, ale pierwsza jest lepsza jako szybki kamien
milowy.

### Etap D: geometria linii

Przeniesienie fragmentow z `phone_native.cpp`:

- merge linii,
- odrzucenie tla,
- filtrowanie kontekstu wzgledem twarzy,
- wykrycie pary rownoleglych krawedzi telefonu.

### Etap E: vector match SFace

Opcjonalny rdzen MAC dla cosine similarity miedzy embeddingiem twarzy a
wzorcami. Inferencja modeli nadal moze zostac w OpenCV, a FPGA przyspieszy
porownywanie wielu wzorcow.
