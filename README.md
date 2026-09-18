# Domofon HDL

Projekt HDL dla akceleratora FPGA toru analizy obrazu z `domofon/prototyp`.
Platforma: Agilex 5 (`A5EB013BB23BE4SCS`), plytka DE25-Nano.

Na plytce pracuja **trzy niezalezne bloki obliczeniowe**:

1. **tor pikselowy** -- skala szarosci, okno 3x3, Sobel, Laplacian i
   statystyki ostrosci w ROI, po **4 piksele na takt**;
2. **Hough generacji 2** -- 15 rownoleglych pasow theta z akumulatorem w
   M20K; zrzucany w calosci zamiast strumienia trafien;
3. **silnik CNN** -- wykonuje calą siec z bloba w LPDDR4B; napedza SFace
   (rozpoznawanie) i YuNet (detekcja), z preprocesorem budujacym wejscie
   detektora wprost ze strumienia I420.

Wszystkie trzy dziela jeden wrapper Avalon-MM (`domofon_edge_accel_mm`) i
jego mape rejestrow, opisana w `docs/register_map.md`.

## Struktura

```text
docs/
  register_map.md        mapa rejestrow wrappera -- 56 rejestrow, sprawdzona z RTL
  architecture.md        etapy toru pikselowego
  cnn_engine_format.md   format bloba wag
  yunet_on_cnn_engine.md YuNet na tym samym silniku
  sface_cnn_engine_plan.md   plan i metoda dla SFace
  cnn_v1_timing_retro.md retrospektywa zamykania czasowego v1
  bringup.md             uruchamianie na plytce
constraints/             SDC
ip/                      opisy IP dla Platform Designer
sim/                     testbenche
rtl/
  -- tor pikselowy
  domofon_pixel_core.sv        rdzen strumieniowy, 1 px/takt
  domofon_pixel_core_x2.sv     ten sam rdzen, 2 px/takt
  domofon_pixel_core_x4.sv     ten sam rdzen, 4 px/takt (produkcyjny)
  domofon_pixel_filter.sv      arytmetyka 3x3 wyjeta z rdzenia, wspolna dla x4
  domofon_edge_stream_wrapper.sv     wrapper edge-map pod DMA
  domofon_edge_stream_wrapper_x4.sv  wersja x4 + kolejka kandydatow Hougha
  domofon_hough_voter.sv       voter Hougha gen 2, akumulator w BRAM
  -- silnik CNN
  domofon_cnn_top.sv           wszystko CNN, co siedzi w golden_top
  domofon_cnn_engine.sv        sekwencer warstw + rdzenie obliczeniowe
  domofon_cnn_pw_core.sv       splot punktowy 1x1 (+ mac_lane, mac_hex16)
  domofon_cnn_dw_core.sv       splot glebokosciowy 3x3 (+ mac_lane, mac_octet)
  domofon_cnn_requant.sv       stopien wyjsciowy: skalowanie i obciecie
  domofon_cnn_axi.sv           port pamieci silnika na AXI4 do LPDDR4B
  domofon_cnn_mem_cdc.sv       mostek miedzy domenami zegara dla tego portu
  domofon_cnn_preproc.sv       I420 -> skwantowane int8 wejscie detektora
  domofon_cnn_preproc_x4.sv    ten sam preprocesor, caly beat na takt
  domofon_cnn_preproc_writer.sv    sciezka wyjsciowa preprocesora
  -- pozostale
  domofon_edge_accel_mm.sv     top Avalon-MM/ST, mapa rejestrow, arbitraz
  domofon_lpddr4b_bringup_master.sv  master AXI4 do weryfikacji drugiego kanalu
  preproc_pkg.sv               stale i funkcje pomocnicze
scripts/
  regen_lpddr4b_ip.sh        odtwarza wytwory IP kontrolera LPDDR4B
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

## IP kontrolera LPDDR4B: zrodla kontra wytwory

`ip/domofon_lpddr4b_subsys/src` trzyma **piec zrodel** --
`EMIF_Qsys_reference.qsys` i cztery `.ip`. Pozostale **209 plikow** (Verilog,
`.qip`, `.cmp`, `.sdc`, `.vhd`, `.hex`, katalogi `synth/`) to wytwory i nie sa
wersjonowane:

```bash
bash scripts/regen_lpddr4b_ip.sh      # ~1 min, po klonie
```

Zmierzone 16 sierpnia 2026 na drzewie zawierajacym tylko te piec zrodel:
odtworzone **209 z 209**, z czego **197 bit w bit**. Rozniace sie 12 to
`.html`, `.xml` i `.sopcinfo` -- one zapisuja w sobie **bezwzgledna sciezke
katalogu generacji**, wiec w repozytorium rozjezdzaja sie u kazdego, kto ma
klon gdzie indziej. Buildowi nie sa potrzebne: pelna kompilacja GHRD bez nich
dala 0 bledow i te same 40 349 ALM.

**Uwaga na nazwe skryptu.** `run_qsys_lpddr4b_subsys.sh` **nie** generuje
niczego -- uruchamia `qsys-script`, ktory tworzy definicje systemu w
`build/platform`. Generatorem jest `qsys-generate` i wola go dopiero
`regen_lpddr4b_ip.sh`.

`golden_top.qsf` w GHRD wskazuje na cztery `.qip` z tego katalogu sciezka
bezwzgledna, wiec **regeneracja musi sie odbyc przed budowa GHRD**.

## build/platform: dwa podsystemy, ktorych nikt nie wersjonuje

`build/` jest w `.gitignore`, a `golden_top.qsf` czyta stamtad osiem `.qip`
sciezkami bezwzglednymi. Swiezy klon musi wiec odtworzyc ten katalog:

```bash
bash scripts/regen_platform.sh       # ~4 min, przed budowa GHRD
```

Zmierzone 17 sierpnia 2026: po skasowaniu `build/platform` i tym skrypcie
pelna kompilacja GHRD dala **40 349 ALM** i zegary **111,11 / 200,28 /
322,58 MHz** -- zgodnie z punktem odniesienia co do cyfry.

Skrypt odtwarza **dwa** podsystemy, nie trzy. Podsystem brzegowy jest martwy:
`golden_top.qsf` nie odwoluje sie do niego ani razu, jego odcisk listy portow
pochodzi sprzed CNN, preprocesora i Hougha, a jego obecnosc powoduje, ze
akcelerator generuje sie pod cudza sciezka i kompilacja pada na `Instance
soc_inst|domofon_dma|accel instantiates undefined entity`. Szczegoly w
naglowku skryptu -- razem z powodem, dla ktorego `build/platform` **nie moze**
znalezc sie w `--search-path`.

## Gdzie ladują wytwory i czy da sie to przestawic

Ida **obok pliku zrodlowego** `.qsys`/`.ip` i nie ma na to flagi:
`qsys-generate` jej nie posiada, a przypisania projektu
`ENABLE_GENERATION_OUTPUT_DIRECTORY` / `GENERATION_OUTPUT_DIRECTORY`
(istnieja w `libda_flng_tcl.so`, w zadnym pliku tekstowym instalacji ich nie
ma) sprawdzone 17 sierpnia 2026 **nie zadzialaly** -- wytwory wyladowaly tam
gdzie zwykle, bez potwierdzenia i bez skargi w logu.

Dzwignia jest wiec polozenie **zrodel**. Zmierzone tego samego dnia: `.ip`
skopiowany do `build/` generuje sie w `build/`, a powstaly `.qip` odwoluje sie
wylacznie wzglednie (10 odwolan przez `$::quartus(qip_path)`, zero sciezek
bezwzglednych) -- czyli wytwory sa przenosne.

## Cztery pulapki, ktore kosztowaly najwiecej

**Arytmetyka w indeksie tablicy zabija wnioskowanie M20K.** Bufory bankowe
musza miec proste liczniki jako wskazniki; wyrazenie w indeksie zamienia
pamiec blokowa na rejestry -- zmierzone 16k wobec 147k rejestrow.

**Parametr, ktory jest parametrem tylko z nazwy.** `PF_LEN` mial wskazniki
zapisane na sztywno jako 5 bitow indeksowane `[3:0]` w czterech miejscach;
zmiana wartosci nic nie robila. Sprawdzaj, czy szerokosci wynikaja z
`$clog2`, zanim uwierzysz, ze cos jest konfigurowalne.

**Budzet nie jest wstrzymaniem.** Sygnal gotowosci moze zalezec tylko od
warunkow, ktore SAME wracaja (pelny FIFO wraca, bo sie oprozznia). Warunek,
ktory w obrebie klatki nie wraca, zamienia gotowosc w zakleszczenie --
patrz `HOUGH_MAX_VOTES` w `docs/register_map.md`.

**Dwie sieci, dwa benche -- zawsze oba.** Silnik prowadzi YuNet i SFace, a ich
ksztalty ledwo sie pokrywaja: 10 sierpnia 2026 dziewiec commitow zweryfikowanych
wylacznie benchem YuNeta zostawilo regresje, przez ktora rozpoznawanie twarzy
nie pasowalo do nikogo przez dobe. **`tb_domofon_cnn_engine_yunet` 61/61 nie
mowi nic o SFace.** Do tego kazdy bench kompiluj od zera (`vdel -all` w
`compile.do`): nieaktualna biblioteka `work` przyjmuje nieznany plusarg bez
slowa, wiec identyczny wynik dwoch konfiguracji znaczy zwykle "parametr nie
zadzialal", a nie "zmiana bez wplywu".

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
2. Dodac komponent Platform Designer dla `domofon_edge_accel_mm`. (zrobione)
3. Polaczyc wrapper z mSGDMA i buforem DDR FPGA na DE25-Nano przez
   `ext_hps_f2sdram_master`/`f2sdram_adapter`. (zrobione, qsys_top kompiluje
   sie od poczatku do konca bez bledow)
4. Wpiac backend FPGA do `internal/auth` jako opcjonalny akcelerator shadow.
   (zrobione "na sucho" w `internal/fpgaaccel` + `internal/auth/phone.go`,
   tryb `shadow`/`phone-edge`; nieprzetestowane na prawdziwym sprzecie -- patrz
   uwagi ponizej)
5. Rozszerzyc tor telefonu o Hough/linie albo o strumieniowy eksport edge map.

### Do zweryfikowania na pierwszym uruchomieniu sprzetu (krok 4)

`internal/fpgaaccel` zaklada UIO (`uio_pdrv_genirq`) dla rejestrow
`domofon_edge_accel_mm`/mSGDMA i `u-dma-buf` dla buforow ramki -- oba juz
wymienione w `packagegroup-domofon-accel.bb`, ale bez napisanego jeszcze
device-tree overlay. Do potwierdzenia po dopisaniu overlay:

- Czy UIO mapuje offset 0 dokladnie na adres qsys `0x20000` (tak zaklada
  `regionBase` w `internal/fpgaaccel/regs.go`), czy inaczej -- jesli inaczej,
  zmienic tylko ta jedna stala.
- Kolejnosc/format zapisu deskryptora mSGDMA (8 slow 32-bit, slowo kontrolne
  ostatnie) -- wyprowadzone wprost z `read_signal_breakout.v`/
  `write_signal_breakout.v` w SDK Quartusa, ale nigdy nie przetestowane na
  realnym transferze.
- `defaultFPGAEdgeThreshold` w `phone.go` to wartosc startowa, nieskalibrowana
  -- do tego wlasnie sluzy krok 1 z tej listy.

## Narzedzia

Domyslny flow jest przygotowany pod Quartus Pro / Questa FSE 26.1 w:

```bash
~/altera_pro/26.1
```

Jesli instalacja jest gdzie indziej, ustaw:

```bash
export ALTERA_PRO_ROOT=/sciezka/do/altera_pro/26.1
```

## Co zmierzono jako nieopłacalne (17 sierpnia 2026)

Zapisane, żeby nikt nie zaczynał tych wątków od zera. Wszystkie liczby z
pomiaru, nie z oszacowania. Droga, która do tych wniosków doprowadziła —
czternaście buildów z kosztami w ALM i Fmax oraz stanowisko pomiarowe — jest
w [`docs/proby_optymalizacji_2026-08.md`](docs/proby_optymalizacji_2026-08.md).

**Zegary są wyczerpane.** A/B na powtarzalnej pętli: 100/180 → 110/198 MHz dało
−4,3% czasu detekcji, a 110 → 115,8 MHz **nic**. Silnik jest głodzony, nie za
wolny — czeka na pamięć, a czekania szybszy zegar nie skraca. Obecna nastawa to
5% pod Fmax, świadomie: przy 1% zapas na kontrolerze pamięci spadał do 0,001 ns
i zamknięcie zależało od ziarna fittera.

**Arbitraż portu pamięci nie ma czego oddać.** Model kosztu płytkowego (61
warstw, R²=0,998) daje zwrotom kierunku 6,2 ms z 59,7 — i to jest sufit przy
zwrotach zredukowanych do zera. Arbitraż już pakuje po **46 operacji na zwrot**.
Realnie do wzięcia 2–4 ms, za zmianę w najdelikatniejszej części projektu.

**Grupowanie zapisów w małych warstwach zakleszcza silnik.** Próba cofnięta:
strumień odczytu nie ruszy, dopóki kolejka zapisów nie zejdzie, więc trzymanie
paczki przez całą warstwę zatrzymuje maxpool na `M_STR`. Szczegóły i dlaczego
zawężenie flagi też nie pomoże — w historii repozytorium.

**Prefetch: `PF_LEN` 32 → 64 daje +2,8%** przepustowości silnika, zmierzone na
obu sieciach w `tb_domofon_cnn_memstall` (okno 10 ms, LAT=40; okno domyślne 1 ms
NIE zawiera odczytów aktywacji, czyli 82% ruchu). To jedyna niewykorzystana
pozycja w tkaninie. Wielotransakcyjne czytanie przestało być opłacalne, bo
dłuższa paczka zabrała mu przedmiot ataku.

**Największa pozycja to cykle strukturalne: 63% czasu silnika** — własne
przestępowanie automatu przez stany. Nie tyka ich żadna z powyższych dróg.
