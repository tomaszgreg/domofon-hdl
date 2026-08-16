# Rejestry Wrappera

Ten plik opisuje wrapper `domofon_edge_accel_mm`. Interfejs rejestrowy jest
prostym slave Avalon-MM 32-bit. `avs_address` jest adresem slowa, a offsety w
tabeli sa podane jako offsety bajtowe widziane przez software.

| Offset | Nazwa | R/W | Opis |
| --- | --- | --- | --- |
| `0x00` | `CONTROL` | R/W | bit0 `enable`, bit1 `irq_enable`, bit2 i bit3 nieuzywane (dawne `bgr_order` i `gray input`), bit8 `soft_reset` |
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
| `0x74` | `HOUGH_CONTROL` | R/W | bit0 `enable` -- wlacza `domofon_hough_voter`; bit1 `mode_dump` -- 0=strumien rekordow trafien (legacy/walidacja), 1=dump akumulatora z BRAM (produkcyjny); tryb zatrzaskiwany na `frame_start` |
| `0x78` | `HOUGH_MAX_VOTES` | R/W | limit pikseli krawedzi przyjetych do glosowania w jednej klatce; reset domyslny 100000 (software: 200000 dla dump, 93000 dla hits -- `internal/fpgaaccel/accel.go`) |
| `0x7c` | `HOUGH_HIT_COUNT` | R | tryb hits: liczba wyemitowanych rekordow; tryb dump: laczna liczba zbinowanych glosow (45 x przyjete piksele) -- musi byc rowna sumie wszystkich binow dumpu (niezmiennik sprawdzany przez software co klatke) |
| `0x80` | `HOUGH_DROPPED_COUNT` | R | liczba pikseli krawedzi odrzuconych (pelny bufor FIFO, limit `HOUGH_MAX_VOTES`, lub piksele przybyle podczas init/dump/clear bankow) |

**Budzet wstrzymuje GLOSOWANIE, nie PRZYJMOWANIE** -- do 16 sierpnia 2026 bylo
odwrotnie i zakleszczalo klatke. `cand_ready` zalezalo od `budget_ok`, a
poniewaz budzet nie wraca w obrebie klatki, raz wyczerpany zamykal odbior
kandydatow na dobre: kolejka w `domofon_edge_stream_wrapper_x4` nie schodzila
do zera, `pipeline_done` sie nie zapalalo, voter nie dostawal konca klatki i
zrzut akumulatora nigdy nie startowal. Host widzial `dma_hough_write dispatcher
timed out` i klatke 1000 ms zamiast 80.

Teraz kandydaci ponad budzet sa odbierani i odrzucani (`push_ok` dalej pilnuje
budzetu, `HOUGH_DROPPED_COUNT` je liczy). Zweryfikowane na plytce budzetem
przycietym do 20 000 przy 91 000 krawedzi: zero zakleszczen, klatka 81-97 ms.

Uwaga na software: zacisk 93 000 dotyczy TEJ klatki w trybie hits, ale byl
zapisywany do trwalego pola akceleratora -- jedna klatka bez Hougha obnizala
budzet wszystkich pozniejszych z 200 000 na 93 000.

## Silnik CNN (`domofon_cnn_top`) i tozsamosc tkaniny

Ta czesc mapy byla nieudokumentowana do 16 sierpnia 2026, mimo ze stoi na niej
wszystko: SFace, YuNet i preprocesor. Ponizsze wprost z
`domofon_edge_accel_mm.sv` (bloki zapisu i odczytu CSR).

| adres | rejestr | dostep | znaczenie |
|---|---|---|---|
| `0x84` | `CNN_CTRL` | R/W | zapis: bit0 `start` (impuls), bit1 `mem_owner`; odczyt: bit1 `mem_owner`, bit0 zawsze 0 |
| `0x88` | `CNN_STATUS` | R | bit0 `busy`, bit1 `done`, `[7:2] layer` (numer warstwy w locie), bit8 `mem_rack_seq` |
| `0x8c` | `CNN_BLOB` | R/W | baza bloba wag w LPDDR4B |
| `0x90` | `CNN_BUFA` | R/W | bufor aktywacji A |
| `0x94` | `CNN_BUFB` | R/W | bufor aktywacji B |
| `0x98` | `CNN_BUFIN` | R/W | baza wejscia; **bit0 = 1 wlacza ekspansje im2col w tkaninie** |
| `0x9c` | `CNN_BUFOUT` | R/W | baza wyjscia (drain FC) |
| `0xa0` | `CNN_MEM_ADDR` | R/W | adres okna pamieci; **odczyt jest multipleksowany**: przy uploadzie zwraca adres uploadu, przy serii DMA adres serii, poza tym wartosc zapisana przez hosta |
| `0xa4` | `CNN_MEM_WDATA` | W | slowo do zapisania w LPDDR4B |
| `0xa8` | `CNN_MEM_CMD` | W | wyzwolenie odczytu/zapisu przez okno CSR (sciezka wolna, ~10-20 MB/s) |
| `0xac` | `CNN_MEM_RDATA` | R | slowo odczytane |
| `0xb0` | `CNN_WORDS` | R | licznik przyjetych zapisow; sluzy do sprawdzenia, czy upload doszedl |
| `0xb4` | `FPGA_ID` | R | `[31:16]` magic `0xD0F0`, `[15:0]` wersja interfejsu (obecnie 2) |
| `0xb8` | `FPGA_CAPS` | R | maska mozliwosci, patrz nizej |
| `0xbc` | `CNN_DMA_COUNT` | R/W | liczba slow do odczytania seria przez `dma_hough_write` |
| `0xc0` | `CNN_DMA_CTRL` | R/W | zapis bit0 `start`; odczyt bit1 `busy` |
| `0xc4` | `CNN_UP_COUNT` | R/W | liczba slow uploadu seria |
| `0xc8` | `CNN_UP_CTRL` | R/W | zapis bit0 `start`; odczyt bit1 `busy` |
| `0xcc` | `CNN_DMA_GROUP` | R/W | dlugosc grupy przy odczycie z przeskokiem (0 = ciagly) |
| `0xd0` | `CNN_DMA_STRIDE` | R/W | przeskok po grupie (0 = ciagly) |

`FPGA_CAPS`, bit po bicie: 0 `CNN_ENGINE`, 1 `CNN_IM2COL`, 2 `CNN_RAW_FC`,
3 `HOUGH_GEN2`, 4 `CNN_RESULT_DMA`, 5 `CNN_UPLOAD_DMA`, 6 `CNN_DMA_STRIDE`,
7 `CNN_EXPAND_ANY`, 8 `PREPROC`, 9 `SOFT_RESET`, 10 `HOUGH_QUEUE`.

**Sprawdzaj mozliwosci, nie zakladaj ich.** Starszy bitstream bez danego bitu
nie zglasza bledu -- po prostu liczy co innego i zwraca wynik wygladajacy
poprawnie. Tak raz zamienil rozpoznawanie twarzy w szum po starcie ze starego
obrazu w QSPI.

**`dma_hough_write` jest wspoldzielony** miedzy zrzut akumulatora Hougha a
odczyt wynikow CNN. W tkaninie zrodlo Hougha jest multipleksowane na
`cnn_dma_busy`:

```systemverilog
assign ast_hough_valid = cnn_dma_busy ? dma_valid_r : hough_src_valid;
```

Czyli nieposprzatany odczyt CNN zabiera ze soba kontrole telefonu. Odwrotnie
tez: `cnn_dma_state` zeruje sie WYLACZNIE na `rst_n` -- nie siega go ani reset
dispatcherow, ani `cnn_soft_rst` (ten idzie do `domofon_cnn_top`, a FSM siedzi
w module MM). Reset dispatchera pod stojacym FSM uwiezi go na dobre.

---

`enable` uzbraja akcelerator. Przetwarzanie faktycznie startuje na pierwszym
zaakceptowanym `startofpacket` strumienia pikseli. `busy` jest ustawiane od SOP
do `frame_done`, a `done` pozostaje ustawione do skasowania przez zapis do
`STATUS`.

Rejestry `SRC_ADDR_*`, `EDGE_ADDR_*`, `GRAY_ADDR_*` i stride sa czescia
kontraktu software, ale aktualny RTL nie wykonuje jeszcze dostepow master do
pamieci. W pierwszej integracji to mSGDMA czyta i zapisuje bufory, a wrapper
dostaje/publikuje tylko strumienie.

## `CONTROL` bit8 -- reset miekki

Samokasujacy sie. Software zapisuje bit i nigdy go nie czysci -- to warunek
uzytecznosci, bo wolajacym jest sciezka startowa, ktora z zalozenia nie wie,
co zostawil po sobie poprzedni proces.

Powod istnienia: serwer zabity w trakcie inferencji zostawial silnik CNN na
zawsze w stanie `busy`, a nic w tym projekcie nie potrafilo go z niego wyjac
-- plyta wymagala przeprogramowania przez JTAG. Dlatego `ResetFabric()` jest
wolane z `Open()`, nie tylko z `Close()`: reset na wejsciu sprawia, ze sposob
zakonczenia poprzedniego procesu przestaje miec znaczenie.

Co dzieje sie w tkaninie, po kolei (`domofon_cnn_top`, automat `sr_state`):

1. `SR_DRAIN` -- reset trafia najpierw wylacznie w domene `clk_cnn`, czyli
   zatrzymuje silnik. Master AXI zostaje nietkniety i konczy to, co zaczal.
2. Czekanie na `wr_idle && rd_idle`. Bursty sa jednobitowe, wiec wracaja w
   dziesiatkach cykli; 4095 cykli `clk_axi` to zabezpieczenie, nie budzet.
3. `SR_HOLD` -- dopiero teraz reset obejmuje takze domene `clk_axi`, przez
   64 cykle, po czym obie domeny wracaja razem.

Czego reset **nie** dotyka: synchronizatorow wejsciowych `clk_100 -> clk_axi`
(`start_sync` i pokrewne). Wyzerowanie ich, gdy host trzyma bit sekwencji w
gorze, przeladowuje rejestr przesuwny przy zwolnieniu i **wytwarza zbocze** --
czyli start inferencji, o ktory nikt nie prosil, na przypadkowej konfiguracji.
Z tego samego powodu obie strony kazdej pary toggle (w tym `domofon_cnn_mem_cdc`)
resetuja sie razem albo wcale. Regresja na to: `sim/tb_domofon_cnn_soft_reset.sv`.

Bit 8, bo **kazdy nizszy bit ma przeszlosc**: bit 2 oznaczal `bgr_order`,
bit 3 `gray input`, oba wycofane wraz z potokiem pikselowym v2. Reset siedzial
na bicie 3 przez dokladnie jeden commit, dopoki nie zawisla
`tb_domofon_edge_accel_gray` -- jej `configure()` nadal ustawia bit 3 dla
trybu gray, wiec kazda konfiguracja po cichu resetowala akcelerator. Obrazy
FPGA i bootloadery sa archiwizowane osobno i laczone dowolnie
(`GHRD/scripts/fpgaimg.sh`), wiec binarka sprzed v2 przeciwko temu
bitstreamowi to kombinacja, ktora sie zdarzy. Bitowi 8 nigdy nic nie
przypisano.

**Wykrywanie: `FPGA_CAPS` bit 9** (`CAP_BIT_SOFT_RESET`). Nie podbicie
`IFACE_VERSION` -- reset to nowy bit w istniejacym rejestrze i nowy rejestr,
wiec zaden istniejacy nie zmienil znaczenia ani adresu, a stary host dziala z
ta tkanina bez zmian. Podbicie wersji kazaloby mu ja odrzucic bez powodu.
Kierunek, ktory NAPRAWDE wymaga oslony, jest odwrotny: nowy sterownik na
starej tkaninie pisze bit 8 i czyta 0xe4, a tam oba sa po cichu niczym --
dlatego `ResetFabric()` testuje bit zdolnosci, zamiast zakladac.

Dodatkowo `0xe4` `HOUGH_QUEUE_DROPPED` (R, `FPGA_CAPS` bit 10): kandydaci odrzuceni przez kolejke
przed voterem w wariancie x4. Osobno od `HOUGH_DROPPED_COUNT`, bo lekarstwo
jest inne -- tamto oznacza FIFO votera albo limit glosow, to oznacza cztery
pasy wyprzedzajace drenaz jeden-na-takt.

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

**Uklad edge mapy na drucie (wazne, znalezione 2026-07-16):** wrapper pakuje
`edge_flag` po 8 na bajt WYLACZNIE dla pikseli z `filter_valid`, czyli dla
centrow 3x3 (`cx` w `[1,width-2]`, `cy` w `[1,height-2]`) w porzadku
rastrowym, **bez wyrownania wierszy i bez pikseli brzegowych** -- strumien to
skompaktowane `(width-2)x(height-2)` bitow (dla 1920x1080: 258451 bajtow,
EOP na ostatnim, czesciowym bajcie), a NIE pelna mapa row-major
`width x height`. Software odczytujacy bufor wprost jako row-major dostaje
mape scinana o ~2px na wiersz (narastajaco) -- dokladnie to psulo
`WalkSegment` do 2026-07-16. `internal/fpgaaccel/accel.go::expandEdgeMap`
rozpakowuje strumien do pelnej mapy row-major z zerowa ramka 1px; kazdy
nowy konsument bufora edge musi zrobic to samo (albo docelowo zmienic
pakowanie w RTL na pelne wiersze).

**Znane ograniczenia (do nastepnego spinu RTL):**
- tryb hits Hougha nie emituje EOP, jesli voter oproznil FIFO zanim
  przyszedl `frame_done` (rzadkie sceny) -- DMA wisi do timeoutu; tryb
  jest walidacyjny, test A/B wymaga sceny z zaleglosciami w FIFO. Fix
  (rekord-sentinel z EOP przy koncu klatki) zaplanowany na kolejny spin.
- `efifo` edge mapy (po zmniejszeniu do 131072 wpisow) w razie >10ms
  przestoju F2SDRAM moze zgubic bajty bez sygnalizacji (push przy pelnym
  FIFO jest cichy); drenaz ~380MB/s vs produkcja ~12MB/s daje ~30x zapasu.
  Licznik przepelnien w CSR zaplanowany na kolejny spin.

Jesli uzywamy DDR FPGA na DE25-Nano, rejestry adresowe moga wskazywac bufor w
tej przestrzeni zamiast w pamieci HPS/CMA. Driver po stronie HPS nadal powinien
raportowac czasy:

- `phone_fpga_submit_ms`,
- `phone_fpga_wait_ms`,
- `phone_fpga_total_ms`.

## Hough generacja 2: akumulacja w BRAM (`domofon_hough_voter`, `dma_hough_write`)

Dla kazdego piksela z `edge_flag=1` (ten sam strumien co edge map, ten sam
przebieg co Sobel -- zero dodatkowego odczytu klatki) rdzen
`domofon_hough_voter` (`hdl/rtl/domofon_hough_voter.sv`) liczy `rho` dla
45 katow theta (co 4°, 0-176°) w **5 rownoleglych torach po 9 katow**
(~9 cykli/piksel, ~200K pikseli/klatke -- pelne pokrycie kazdej realnej
sceny; generacja 1 robila 2 cykle x 90 theta szeregowo = ~11.5K pikseli,
wylacznie gora kadru) i **akumuluje glosy na miejscu w bankach M20K**
(9x1102 binow x 16 bit na tor; rho binowane po 4px: `bin = rho_biased>>2`).

Dwa tryby wyjscia (`HOUGH_CONTROL` bit1), oba przez ten sam silnik mSGDMA
(`dma_hough_write`) do bufora `udmabuf2`:

**Tryb dump (bit1=1, produkcyjny):** po `frame_done` caly akumulator
45x1102 wyplywa theta-major, dwa 16-bitowe biny na slowo 32-bit
(zdekodowane slowo: parzysty bin w dolnej polowie), 24795 slow = 99180 B,
SOP na pierwszym i EOP na ostatnim slowie -- EOP jest bezwarunkowy, wiec
klatka bez krawedzi tez konczy transfer (znika stary przypadek timeoutu
przy zerowej klatce). Kazdy bin jest zerowany w cyklu po odczycie
(clear-on-read) -- nastepna klatka startuje z czystym akumulatorem. Po
resecie banki sa zerowane automatycznie (~10K cykli) przed przyjeciem
pierwszego piksela.

**Tryb hits (bit1=0, walidacyjny wzorzec):** jeden 32-bitowy rekord na
pare (piksel,theta), rho w PELNEJ rozdzielczosci 1px:

| Bity | Pole | Opis |
| --- | --- | --- |
| `[31:21]` | -- | zarezerwowane, zawsze 0 |
| `[20:14]` | `theta_idx` | 0-44, kat = `theta_idx*4` stopni |
| `[13:0]` | `rho_biased` | `rho + 2203` (nieujemne) |

Banki akumuluja rowniez w trybie hits (po klatce czyszczone po cichu),
wiec test A/B (`houghcompare -mode ab`, wysoki prog krawedzi = zero
dropow) porownuje zbinowany strumien rekordow z dumpem tej samej klatki
bit w bit.

**Kolejnosc bajtow (wazna lekcja):** strumien Avalon-ST niesie pierwszy
symbol w starszych bitach, wiec kazde 32-bitowe slowo laduje w pamieci HPS
z odwroconymi bajtami wzgledem pakowania w RTL -- software dekoduje kazde
wyrownane slowo przez `binary.BigEndian` (`internal/fpgaaccel/accel.go`).
Poprawnosc transferu pilnowana niezmiennikiem: suma wszystkich binow
dumpu == `HOUGH_HIT_COUNT`, sprawdzane co klatke.

Peak-detection i spacer po krawedziach (wyznaczenie koncow odcinka)
pozostaja w Go (`FindPeaks`, `WalkSegment` z sonda boczna ±2px
kompensujaca 4px biny rho); koszt binowania na CPU (5-16ms/klatke w gen 1)
znika. Wzorzec DDR-jako-akumulator (RMW per glos) pozostaje odrzucony;
pelnorozdzielczy wariant kubelkowy na LPDDR4B opisany w planie jako
opcja awaryjna.

`HOUGH_MAX_VOTES` (patrz wyzej) ogranicza najgorszy przypadek: bez tego
limitu patologiczna klatka (bardzo wysoka gestosc krawedzi) moglaby
zapchac FIFO wejsciowe rdzenia glosujacego na dlugo -- rdzen NIE
backpressure'uje Sobela/Laplace'a/swiatla (celowo, zeby nie ryzykowac juz
dzialajacych sciezek), tylko po cichu odrzuca nadmiarowe glosy
(`HOUGH_DROPPED_COUNT`).

Zweryfikowane na realnej klatce z kamery (`houghcompare`, patrz
`cmd/houghcompare`): sciezka FPGA (Sobel+voting+DMA+bin+peak+walk) ~42ms
total, kontra OpenCV `HoughLinesP` ~1.3-2.4s dla porownywalnej liczby
wykrytych linii (dobrany prog OpenCV `-cv-min-votes 350`, patrz komentarz
w `cmd/houghcompare/main.go`) -- ~30-50x przyspieszenie przy podobnej
selektywnosci wyjscia, nie tylko przy "mniejszej liczbie odcinkow".

`intercom-server` ma teraz opcjonalna sciezke "shadow" uruchamiajaca ten
sam Hough-voting w tle (bez wplywu na decyzje autoryzacji) rownolegle do
istniejacej sciezki OpenCV -- flaga `--fpga-hough-buffer udmabuf2` (domyslnie
puste = wylaczone), wymaga `--fpga-mode shadow` i dziala na tym samym
przebiegu Sobela co juz istniejacy FPGA-shadow dla sharpness/light (zero
dodatkowego transferu klatki). Wyniki logowane per-klatka (`phone hough
shadow: ...`) i dostepne w `PhoneAnalyzeTiming.Hough*` (internal/auth/phone.go).
Docelowo trzecia sciezka -- binowanie/peak-detection tez na FPGA (BRAM
zamiast Go) -- jest swiadomie odlozona na potem.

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

## Preprocesor wejscia detektora (`domofon_cnn_preproc`)

Rejestry w `accel_csr`, od `0x d4` -- pierwsze wolne miejsce za blokiem CNN
(ostatni to `CNN_DMA_STRIDE` pod `0xd0`).

Preprocesor buduje w tkaninie to, co dzis liczy host dla kazdej klatki:
`cvtColor(I420->BGR)`, `resize(INTER_AREA)` do 640x360 i kwantyzacje do int8,
zapisujac wynik prosto tam, gdzie silnik go czyta. Rownowaznosc z torem hosta
jest przypieta co do bajtu przez `scripts/preproc_model.py`.

| Adres lokalny | Nazwa | Kierunek | Opis |
| --- | --- | --- | --- |
| `0xd4` | `PREPROC_CTRL` | R/W | bit0 `enable`, bit1 `lut_rewind` (zapis 1 zeruje wskaznik tablicy, samoczyszczacy) |
| `0xd8` | `PREPROC_BASE` | R/W | Adres bajtowy wyjscia w przestrzeni pamieci CNN; w praktyce `YUNET_BUF_IN + CNN_COMPACT_OFF` |
| `0xdc` | `PREPROC_LUT` | W | Jeden wpis tablicy kwantyzacji na zapis, w `writedata[7:0]`; wskaznik inkrementuje sie sam |
| `0xe0` | `PREPROC_STATUS` | R | bit0 `busy`, bit1 `wr_drained`, bit2 `geom_mismatch` |

### `PREPROC_CTRL`

`enable` jest rejestrem, nie stala -- inaczej synteza usunelaby caly blok i
build mierzylby projekt, w ktorym preprocesora nie ma.

### `PREPROC_LUT`

2296 wpisow, jeden na zapis, raz na starcie. Cztery upakowane w slowo
trzeba by bylo rozlozyc na cztery takty, czyli albo zatrzymac magistrale,
albo zalozyc, ze host nie zapisze szybciej -- przy 2296 wpisach raz przy
starcie zaden z tych kosztow sie nie zwraca.

Tablica sklada usrednienie 3x3 i kwantyzacje: suma dziewieciu bajtow ma tyle
wlasnie mozliwych wartosci. Liczy ja host, bo juz ja liczy dla siebie -- dzieki
temu odwrotnosc skali wejsciowej bloba nie wchodzi do tkaniny wcale i nie ma
drugiej definicji kwantyzatora, ktora mogla by sie rozjechac z pierwsza.
Zgodnosc obu jest sprawdzana: `TestPreprocLUTMatchesGoldenModel` w
`prototyp/internal/auth` porownuje tablice hosta z `quant_lut.bin` z
`scripts/preproc_model.py --dump`, czyli z dokladnie tymi bajtami, na ktorych
przeszedl testbench.

### `PREPROC_STATUS`

`wr_drained` jest warunkiem startu silnika, nie diagnostyka. Preprocesor
produkuje WEJSCIE detektora, wiec host nie moze uruchomic silnika, zanim
zapisy nie wyladuja. Z tego samego powodu preprocesor nigdy nie rywalizuje z
silnikiem o port pamieci: konczy, zanim tamten rusza.

`geom_mismatch` zapala sie, gdy `FRAME_SIZE` nie odpowiada geometrii, pod
ktora blok zostal zsyntezowany (1920x1080). Blok wtedy nie rusza. Geometria
jest parametrem kompilacji, bo z niej wynikaja glebokosci buforow i podzial
adresu; ciche liczenie czegokolwiek przy innym rozmiarze bylo by gorsze niz
odmowa.

## LPDDR4B (drugi kanal pamieci)

| Adres lokalny | Nazwa | Kierunek | Opis |
| --- | --- | --- | --- |
| `0x10090` | `LPDDR4B_CTRL_PIO` | W (1 bit) | Zbocze narastajace uruchamia nowy przebieg testu zapis/odczyt w `domofon_lpddr4b_bringup_master` |
| `0x100a0` | `LPDDR4B_STATUS_PIO` | R (4 bity) | bit0 `cal_ready` (= `s0_axi4_ctrl_ready_reset_n`, synchronizowany), bit1 `test_done`, bit2 `test_pass`, bit3 nieuzywany |
| `0x100b0` | `LPDDR4B_MISMATCH_PIO` | R (32 bity) | Liczba niezgodnosci z ostatniego przebiegu testu; wazna dopiero po `test_done=1` |

Test wewnetrzny (`domofon_lpddr4b_bringup_master`): 64 sekwencyjne
pojedyncze-beat zapisy (256-bit/32-bajtowe slowa, wzorzec zalezny od
indeksu), potem 64 odczyty z porownaniem. Zweryfikowane na sprzecie
2026-07-14: `cal_ready=1`, `test_pass=1`, `mismatch_count=0`.
