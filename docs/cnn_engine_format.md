# domofon_cnn_engine — format bloba i arytmetyka (v1)

Kontrakt między: `hdl/scripts/sface_compile.py` (generator), RTL
(`domofon_cnn_engine`), TB (golden wektory) i driverem Go. Wszystko
little-endian. Blob ładowany jest pod stały offset w LPDDR4B; wszystkie
adresy w blobie są bajtowymi offsetami względem jego początku.

## 1. Blob

```
+0x00  header (64B)
+0x40  tablica deskryptorów: n_layers x 64B
 ...   bloki parametrów warstw (wagi int8 + parametry per-kanał), align 64B
```

Header (u32, LE):
| off | pole | znaczenie |
|-----|------|-----------|
| 0x00 | magic | 0x4E4E4344 ("DCNN") |
| 0x04 | version | 1 |
| 0x08 | n_layers | 28 dla SFace |
| 0x0C | blob_size | bajty, całość |
| 0x10 | input_c/h/w | 3 x u32: 3,112,112 |
| 0x1C | output_len | 128 |
| 0x20 | input_scale_num | patrz §3 (f32 jako bity) |
| 0x24 | act_buf_bytes | wymagany rozmiar bufora ping-pong (>= max aktywacji) |

## 2. Deskryptor warstwy (64B = 16 x u32)

| idx | pole | opis |
|-----|------|------|
| 0 | kind | 0=pointwise(1x1, group=1), 1=depthwise(3x3), 2=fc, **3=maxpool 2x2/2, 4=resize nearest 2x, 5=add** |
| 1 | in_c | |
| 2 | in_h | |
| 3 | in_w | |
| 4 | out_c | |
| 5 | out_h | |
| 6 | out_w | |
| 7 | stride | 1 lub 2 (tylko dw; pw/fc = 1) |
| 8 | weights_addr | offset wag int8 |
| 9 | chparams_addr | offset parametrów per-kanał (§4) |
| 10 | src_sel | 0=buf A, 1=buf B, 2=bufor wejściowy (crop) |
| 11 | dst_sel | 0=buf A, 1=buf B, 3=bufor wyjściowy (embedding) |
| 12 | pad | 1 dla dw (padding 1 px zerami W SKALI int8, tj. wartością 0), 0 dla pw/fc |
| 13 | src_off | **v2**: bajtowy offset dodawany do bazy `src_sel` (0 w v1) |
| 14 | dst_off | **v2**: bajtowy offset dodawany do bazy `dst_sel` (0 w v1) |
| 15 | src2_off | **v2, tylko kind=5 (add)**: offset drugiego argumentu; jego `sel` = `src_sel` |

### v2 — rozszerzenie pod YuNet (2026-07-27)

SFace jest liniowym łańcuchem nad ping-pongiem A/B, więc `src_sel`/`dst_sel`
w zupełności wystarczały. YuNet ma piramidę cech: 9 tensorów z więcej niż
jednym konsumentem i połączenia pomijające, których nie da się ułożyć w dwa
bufory. Zamiast rozbudowywać tablicę buforów (a więc i CSR-y), deskryptor
dostaje **bajtowe offsety** — kompilator sam rozmieszcza wszystkie
aktywacje wewnątrz jednego dużego bufora, znając czasy życia tensorów.
Adres = `baza(sel) + off`, co po stronie RTL jest jednym dodawaniem.

Nowe rodzaje warstw nie liczą MAC-ów:

| kind | operacja | uwagi |
|------|----------|-------|
| 3 | maxpool 2x2, krok 2, bez dopełnienia | wszystkie 4 w YuNecie są tego kształtu; wykorzystuje bufor wierszy rdzenia DW |
| 4 | resize nearest 2x | czyste adresowanie: piksel wejsciowy trafia w 4 wyjsciowe |
| 5 | add element-wise | drugi argument przez `src2_off` |

Wejście YuNeta: **640x384**, nie 640x360. Model skaluje w dół 32x (konwolucja
stride 2 + cztery maxpoole), a 360 przez 32 się nie dzieli -- przy 360
piramida cech ma niezgodność kształtów (64,45,80) vs (64,44,80) i `cv2.dnn`
wprost odmawia. `FaceDetectorYN` to dopełnia po cichu i zwraca poprawne
wykrycia, ale ścieżka FPGA robi to jawnie.

Sekwencer wykonuje deskryptory 0..n_layers-1 i ustawia `done`.

## 3. Kwantyzacja

- Aktywacje: int8 per-tensor, symetrycznie; skala warstwy s_l wybrana
  przez generator (kalibracja max-abs). Zakres [-127,127].
- Wejście: driver Go liczy `q = clamp(round(((p-127.5)/128)/s_0))` dla
  każdego bajtu BGR (s_0 = input_scale z headera). Sub/Mul z ONNX są tym
  samym skonsumowane poza silnikiem.
- Wagi: int8 per-kanał-wyjściowy, symetrycznie.
- Akumulacja: int32 (pw: suma po in_c; dw: 9 tapów; fc: suma po 50176).
- bn1 (samodzielny BN przed FC) jest zwinięty w wagi/bias FC przez
  generator; BN po conv/FC zwinięte w wagi. Dropout/Flatten = no-op.

## 4. Requant + PReLU (per kanał wyjściowy, 16B/kanał)

| off | pole | typ |
|-----|------|-----|
| 0 | bias | i32 (w skali akumulatora: round(b / (s_in * s_w_ch))) |
| 4 | m_pos | u16 (zawsze >= 0) |
| 6 | m_neg | **i16** (PReLU ma w tym modelu ujemne i >1 nachylenia; do 580/1024 kanałów ujemnych) |
| 8 | shift_pos | u8 (1..47) |
| 9 | shift_neg | u8 (1..47) |
| 10-15 | rez. | 0 |

Mnożnik znormalizowany do [2^13, 2^15) co do modułu — mnożenie w RTL to
signed 32 x 17, wynik 48-bit; przesunięcie ARYTMETYCZNE z zaokrągleniem
przez dodanie 1<<(sh-1) PRZED przesunięciem (także dla ujemnych t).
m=0/sh=1 oznacza twarde zero (dopuszczalny przypadek graniczny).

Definicja WYNIKU (bit w bit, tak liczy generator, golden i RTL):

```
acc  = suma(int8*int8) + bias                      # i32/i48
m,sh = (acc >= 0) ? (m_pos, shift_pos) : (m_neg, shift_neg)
t    = acc * m                                     # i48
out  = clamp( (t + (1 << (sh-1))) >> sh , -127, 127 )  # round-half-up, arytm. >>
```

- m_pos/sh_pos koduje s_in*s_w_ch/s_out; m_neg/sh_neg dodatkowo x alpha_ch
  (PReLU zwinięte w gałąź ujemną). Warstwa bez PReLU (FC): m_neg=m_pos,
  sh_neg=sh_pos.
- Wyjątek FC/embedding: wyjście NIE jest kwantyzowane do int8 — RTL
  zapisuje surowe `acc+bias` (i32, 128 x 4B) do bufora wyjściowego;
  driver mnoży przez f32 `s_fc = s_in_fc * s_w_ch` per kanał. Kosinus
  jest niezmienniczy na skalę, ale per-kanałowe s_w wymagają wektora 128
  skal — generator dopisuje go NA KOŃCU bloba (128 x f32,
  `chparams_addr` FC wskazuje bias+skale wg §4 z m=0).

## 5. Układ wag

- pw/fc (macierz OC x IC): kafle `[ceil(OC/16)][ceil(IC/32)][16][32]`
  int8; wiersz kafla = 32 kolejne wejścia dla jednego kanału wyj.
  Krawędziowe kafle dopełnione zerami. (Geometria tablicy MAC: 16 kanałów
  wyj. x 32 wejścia = 512 MAC int8.)
- dw: `[C][12]` int8 — 9 tapów (kh-major) + 3B zera, stride 12B... UWAGA:
  wyrównane do 16B: `[C][16]`, tapy 0-8, reszta 0.
- Aktywacje w buforach A/B: NCHW, C-major (kanał po kanale, wiersz po
  wierszu), int8, bez paddingu między wierszami; wyjątek pw: patrz niżej.

Uwaga dla pw: jednostka PW czyta wejście "pikselami" (wektor in_c na
piksel). Dla układu NCHW oznacza to kroki co in_h*in_w — dla uproszczenia
RTL v1 aktywacje przechowujemy w układzie **NHWC** (piksel-major: dla
każdego piksela wszystkie kanały kolejno, padding kanałów do
wielokrotności 32 zerami). dw czyta NHWC równie wygodnie (tap = przesu-
nięcie o (dy*in_w+dx)*ceil32(in_c)). Generator i golden liczą w NHWC.

## 6. Golden wektory (TB)

`sface_compile.py --golden <dir>`: dla jednego wejścia zapisuje
`input_int8.bin` (NHWC, po kwantyzacji), `layerNN_out.bin` (int8 NHWC po
każdej warstwie), `fc_out_i32.bin` oraz `embedding_f32.bin`. TB porównuje
wyjście każdej warstwy bit w bit.
