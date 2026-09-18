# Dziennik prób optymalizacji, sierpień 2026

Wyciąg z katalogu `~/domofon/artifacts`, który został skasowany po spisaniu tego
dokumentu. Był tam jeden katalog na każdy przebieg Quartusa: bitstream,
`u-boot-spl-dtb.hex` i `build.info` z etykietą, zasobami, Fmax każdego zegara
oraz rewizjami czterech repozytoriów. Bitstreamów nie ma w gicie (`*.sof` jest
w `.gitignore`), więc **binaria przepadły — zostały liczby i rewizje**.

Po co to trzymamy: przy działającym systemie nikt tu nie zagląda, ale przy
następnym podejściu do wydajności pierwsze pytanie brzmi „czego już
próbowaliśmy i ile to dało". Wnioski — czyli **co jest wyczerpane i dlaczego** —
są w [README, sekcja „Co zmierzono jako nieopłacalne"](../README.md). Tutaj jest
droga, która do nich doprowadziła, wraz z kosztami, których wniosek nie niesie.

## Czym mierzyliśmy, czyli dlaczego te liczby są porównywalne

Wszystkie pomiary tempa z tego okresu robione są na **jednym stanowisku**:
powtarzalna pętla testowa 167,5 s odtwarzana po RTSP/TCP z `192.168.50.114`,
serwer uruchomiony z `-r -doorbell-auth` (autoryzacja liczona w każdej klatce),
ten sam wzorzec tła w `/usr/bin/phone-edge-template.png`.

Pętlą jest **jeden konkretny plik** i bez niego żadna z tych liczb nie jest
odtwarzalna: `serwer-20260805-151617-test.mp4`, nagranie 167,5 s z tej samej
kamery, leżące w `~/domofon/nagrania` na maszynie roboczej (to ona jest
`192.168.50.114`). Podaje je mediamtx z tego samego komputera, a publikuje
ffmpeg:

    ffmpeg -re -stream_loop -1 -i serwer-20260805-151617-test.mp4 \
        -c copy -f rtsp rtsp://localhost:8554/moj_strumien

Nagranie nie jest w repozytorium — 53 MB wideo z prawdziwymi twarzami — więc
jest to jedyna kopia. Zastąpienie go innym materiałem **unieważnia porównania
z każdą liczbą z tego dokumentu**: udział klatek z twarzą, długość pętli i
moment, w którym w kadrze pojawia się telefon, są częścią wyniku.

Dwie rzeczy, bez których wyniki nie są porównywalne:

- **Okno musi obejmować całkowitą liczbę pętli** (170 s lub 334 s). Ułamkowe
  okno daje inny wynik przy każdym powtórzeniu, bo pętla nie jest jednorodna —
  udział klatek z twarzą waha się między 65% a 73% zależnie od fazy startu.
- **Tempo klatek z twarzą liczy się z odstępów** między kolejnymi takimi
  klatkami, z odrzuceniem przerw > 1 s (te oznaczają wyjście z segmentu
  z twarzą), a nie z ich liczby w oknie. Dzięki temu na wynik nie wpływa faza.

Bitstream wgrywa się **przed** pomiarem obu stanów porównania — stary bitstream
stoi na płytce tylko do momentu programowania, więc „zmierzone przed" i
„zmierzone po" muszą iść tą samą drogą.

Po zimnym starcie **nie dotykaj płytki przez minutę**: serwer wstaje 18,4 s po
boocie i wgrywa wtedy 9,8 MB wag do LPDDR4B. Ławka uruchomiona w tym oknie
wchodzi mu w transfer — tak raz „wykryliśmy" nieistniejącą regresję, 50 błędów
na 128 wartości.

Przyrządy są w repozytoriach, nie w katalogu domowym:
[`prototyp/tools/fps-twarz.sh`](../../prototyp/tools/fps-twarz.sh) liczy tempo,
[`prototyp/tools/okno-pomiarowe.sh`](../../prototyp/tools/okno-pomiarowe.sh)
rozbija analizę na etapy i **przy okazji pilnuje poprawności** — zlicza
autoryzacje w oknie (odniesienie ~7 na dwie pętle) oraz uszkodzone odczyty
ostrości z tkaniny, bo jedno i drugie znika w medianach czasów.

## Czternaście buildów

`ALM` z 46 800 dostępnych. `Fmax` w kolejności `pll_inst` / `cnn_pll`, model
Slow. Kolumna `hdl` to rewizja, z której build powstał.

| data i etykieta | co zmieniano | ALM | Fmax | hdl | wynik |
|---|---|---|---|---|---|
| 14.08 16:04 `produkcja-155ms` | stan odniesienia; SFace 128/128 w 57,8 ms, YuNet IoU 0,970 | 42 583 (91%) | 108,96 / 188,82 | `0cd3096` | punkt wyjścia |
| 14.08 16:04 `spl-bridge-0xe` | SPL z maską bridge enable `0xe`; połowa FPGA to kopia produkcyjnej, liczą się dane HPS | 42 583 (91%) | 108,96 / 188,82 | `0cd3096` | wgrane |
| 14.08 18:54 `reset-miekki` | `CONTROL` bit 3 — miękki reset silnika; recovery CNN +2,490 ns | 42 385 (91%) | 109,09 / 202,35 | `0cd3096` | wgrane |
| 14.08 19:49 `lancuch-wyciety-reset` | wycięty łańcuch debugowy + miękki reset | **37 821 (81%)** | 101,38 / 189,21 | `2de4a40` | **−4 564 ALM** |
| 14.08 23:44 `x4-tkanina` | 4 px/takt: preprocesor, rdzeń pikselowy, kolejka Hougha | 39 195 (84%) | 113,74 / 202,51 | `aa9cb9d` | wgrane |
| 15.08 00:33 `x4-dlawienie` | dławienie przez `cand_ready` votera | 39 314 (84%) | 112,21 / 188,96 | `06b212b` | wgrane |
| 15.08 07:47 `x4-voter9` | voter 9 pasów; RAM 293 bloków (82%) | 39 548 (85%) | 113,39 / 196,97 | `1435bef` | za wąski |
| 15.08 08:43 `x4-voter15` | voter 15 pasów; RAM z powrotem 281 | 40 409 (86%) | 101,73 / 200,64 | `76c16f7` | **wgrane**, tag `domofon-x4-voter15-2026-08-15` |
| 15.08 09:57 `x4-prefetch32` | prefetch 32 beaty | 39 728 (85%) | 110,51 / **210,30** | `1c7d722` | wgrane |
| 15.08 13:16 `x4-batch` | grupowanie zapisów + CAP 9/10 | 40 328 (86%) | 110,34 / 206,19 | `387afcd` | **cofnięte — zakleszcza** |
| 16.08 15:27 `hough-budzet` | voter: `cand_ready` bez `budget_ok` — budżet wstrzymuje głosowanie, nie przyjmowanie | 40 349 (86%) | 111,11 / 200,28 | `f8a8a26` | wgrane |
| 17.08 11:33 `zegary110-198-zwezenie` | 110/198 MHz, `rs_ix`/`rs_iy`/`rs_ct` na 12 bitów, zatrzask statystyk na `frame_done` | 40 522 (87%) | 116,96 / 209,91 | `0e3fc1e` | wgrane |
| 17.08 15:02 `zegary115-207-seed3` | 115,8/207,8 MHz, `SEED 3`; zapasy 0,147 / 0,209 / 0,061 ns | 40 046 (86%) | 117,80 / 217,25 | `0e3fc1e` | domknęło, ale na styk |
| 17.08 19:23 `zegary112-206-fmax5` | **Fmax−5%**: 111,905/206,410, LPDDR4B 310; zapasy 0,417 / 0,434 / 0,119 ns | 40 727 (87%) | 117,38 / 226,76 | `0e3fc1e` | **to stoi na płytce**, `release-2.1` |

Uwaga do odtwarzalności: w każdym `build.info` z 14–16 sierpnia repozytorium
GHRD jest odnotowane jako **brudne**, a build czyta jeszcze z nieversjonowanego
`hdl/build/platform`. Rekompilacja z podanej rewizji `hdl` nie daje więc
gwarancji bitstreamu bajt w bajt — dopiero trzy ostatnie pozycje (17 sierpnia)
mają wszystkie cztery repozytoria czyste.

## Co z tego wyszło w klatkach na sekundę

Stanowisko jak wyżej, okno 334 s (dwie pętle), mediany w milisekundach:

| stan | `analyze` | `preproc` | `detect` | uszkodzone odczyty ostrości |
|---|---|---|---|---|
| zegary 100/180 | 83,4 | 16,2 | 60,5 | 0 / 47 |
| zegary 110/198 | 80,2 | 15,3 | 57,9 | 0 / 34 |
| autoryzacja w każdej klatce | 81,9 | 15,3 | 57,6 | 0 / 64 |
| **+ odroczona konwersja koloru** | **80,9** | 15,3 | **56,7** | 0 / 63 |

A tempo, okno 170 s (jedna pętla):

| stan | `pll_inst` | `cnn_pll` | wszystkie kl./s | z twarzą kl./s | mediana odstępu |
|---|---|---|---|---|---|
| A — Fmax−1% | 115,8 | 207,8 | 7,93 | 7,69 | 130 ms |
| B — Fmax−5% | 111,9 | 206,4 | 7,90 | 7,75 | 129 ms |
| C — B + odroczona konwersja koloru | 111,9 | 206,4 | 8,43 | **8,09** | 124 ms |

**Obniżenie zegarów o 3,4% nie kosztowało nic mierzalnego** (0,8% różnicy przy
dwu- do trzykrotnie większym zapasie czasowym), a podniesienie 110 → 115,8 MHz
nie dało nic w drugą stronę. Cały zysk ostatniego dnia — 7,75 → 8,09 kl./s —
pochodzi ze zmiany w serwerze, nie w tkaninie: konwersja I420→BGR kosztowała
6,0–8,9 ms w każdej klatce, a kolor jest potrzebny tylko wyrównaniu wycinka dla
SFace, awaryjnej detekcji na procesorze i podglądowi JPEG. Robi się teraz na
żądanie, czyli mniej więcej w co piątej klatce.

Szczegóły metody i zabezpieczeń przed cichym błędem przy odroczonej konwersji:
[`prototyp/docs/wyniki_fps_2026-08-17.md`](../../prototyp/docs/wyniki_fps_2026-08-17.md).

## Jak zmienia się zegary, gdyby jednak zaszła potrzeba

Wniosek brzmi „nie podnoś", ale procedura nie była nigdzie spisana, a kryje
dwie pułapki. Kolejność:

1. **Zregeneruj oba PLL-e** — `ip/cnn_pll/cnn_pll.qsys` i `ip/pll.ip` — przez
   `qsys-generate --synthesis=VERILOG --quartus-project=golden_top --rev=golden_top`.
   Bez `--quartus-project` generacja psuje się po cichu.
2. **Przeczytaj logi generacji pod kątem `does not match`.** Buforowane
   częstotliwości potrafią zostać stare; pusty wynik tego `grep`-a jest jedynym
   potwierdzeniem, że nowa nastawa faktycznie weszła.
3. Skasuj `db`, `incremental_db`, `qdb`, `output_files` i kompiluj od zera
   (~45 minut).
4. **Kryterium to `Setup Summary: Pass` i `Hold Summary: Pass`, nie Fmax.**
   Fmax należy do konkretnego rozmieszczenia, więc po zmianie zegara będzie
   inną liczbą niż poprzednio i sam z siebie nic nie mówi. `Recovery: Fail`
   pochodzi z firmowego IP LPDDR4B i występuje także w buildach wgranych.

Zamknięcie czasowe zależy od ziarna fittera: nastawa 115,8/207,8 MHz domknęła
dopiero przy `SEED 3`, z zapasami 0,147 / 0,209 / 0,061 ns. To właśnie dlatego
na płytce stoi wariant 5% niżej — te same klatki na sekundę przy zapasach
0,417 / 0,434 / 0,119 ns, czyli bez zależności od ziarna.

LPDDR4B zostaje na 310 MHz świadomie.

## Symulacje: przemiatanie `PF_LEN`

Trzy przebiegi `tb_domofon_cnn_memstall`, po jednym na sieć i po jednym na
długość okna. Wynik jest w README (32 → 64 daje +2,8% i jest jedyną
niewykorzystaną pozycją w tkaninie), ale pułapka pomiarowa zasługuje na
zapamiętanie osobno:

**Okno domyślne 1 ms nie zawiera odczytów aktywacji, czyli 82% ruchu.** Przy
oknie 1 ms `PF_LEN` 16 vs 32 wychodziło nierozróżnialnie (310 559 cykli w obu
przypadkach — identyczna liczba, co samo w sobie było sygnałem, że parametr nie
działa). Dopiero okno 10 ms przy `LAT=40` pokazało różnicę: czekanie na `AR`
15,6% przy `PF_LEN=16` wobec 9,1% przy 32, przy 4,04 MB odczytów aktywacji.
Identyczny wynik dwóch konfiguracji to prawie zawsze parametr, który nie
zadziałał, a nie brak efektu.

## Czego te liczby nie mówią

Analiza zajmuje ~81 ms, a okres klatki to ~124 ms — **około 43 ms cyklu leży
poza analizą** (dekodowanie, RTSP, kolejka). Skrócenie analizy przekłada się na
tempo tylko o tyle, o ile analiza jest ograniczeniem. Jeśli te 43 ms są stałe,
zdjęcie kolejnych 13 ms z analizy da około 8,5 kl./s, nie więcej.

## Ścieżka zamknięta: przeplot preprocesora z detekcją

Planowany jako kolejna pozycja i **niewykonalny bez zmiany w RTL**. Preprocesor
pisze do LPDDR4B przez port pamięci silnika CNN i przegrywa każdy arbitraż
z trwającym wnioskowaniem (`domofon_cnn_top`: `sel_engine` ma bezwzględny
priorytet, dopóki `eng_busy`). Przebieg nałożony na detekcję cofa swoją kolejkę
wyjściową, zrzuca `ast_in_ready` i **trwale zatrzymuje deskryptor `dma_read`**:
zmierzone 32 analizy do wystąpienia, potem nieodwracalne bez ponownego wgrania
bitstreamu. To samo wyjaśnia wcześniejszą próbę, po której `analyze` skoczyło
ze 171 na 2358 ms.
