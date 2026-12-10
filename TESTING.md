# Plan testów: skąd rośnie pamięć gry

Cel: wskazać konkretny kod (plik:linia albo usługę gry), przez który rośnie
pamięć natywna procesu Stonehearth (~18 MB/min AFK, ~35 MB/min w grze).

## Narzędzia

| Narzędzie | Co mierzy | Gdzie trafia wynik |
|---|---|---|
| `session_monitor` | pamięć procesu co 15 s; **nowe:** co 5 min mapa pamięci (prywatna, mapowana i obrazy DLL, bloki wg rozmiaru) i pamięć GPU | `logs\sessions\<start>\memory.csv`, `native.csv`, `native_sizes.csv` |
| `memory_probe` (mod) | pamięć Lua, zacięcia klatek | `stonehearth.log` |
| `sim_probe` (mod) | AI, timery, koszty, żywe obiekty `_radiant.sim`, encje wg URI | `stonehearth.log` |
| `leak_probe` (mod, **nowy**) | ślady (traces) silnika, nasłuchiwacze zdarzeń i encje **wg miejsca w kodzie**; pauza/wznowienie gry; liczniki silnika (te z debugtools „perfmon”); w UI: sterta JS, węzły DOM, widoki Ember, liczba śladów UI | `stonehearth.log` (`[leak_probe]`, `[probe_metrics]`) |
| `load_switch` (mod, **nowy**) | wyłącza pojedyncze źródła obciążenia do testów A/B | `stonehearth.log` (`[load_switch]`) |
| `analysis\analyze_session.cmd` | łączy wszystko powyżej i szereguje serie wg dopasowania do wzrostu pamięci | `analysis.txt`, `analysis.html`, `windows.csv` w folderze sesji |
| `ui_probe\ui_heap_sample.cmd` | próbkowanie sterty JS w UI: które funkcje JS trzymają pamięć | `ui_heap_<czas>.txt` w folderze sesji |
| `tools\prepare_test.cmd` | kopia zapisów, instalacja modów, wariant `load_switch`, start monitora | — |
| `tools\start_session.ps1` | uruchamia grę przez Steam, naprawia czarny ekran startowy (UI nie wczytało plików modów), wczytuje ostatni zapis przez „Continue Anyway” | — |
| `tools\run_timeline.ps1` | prowadzi sesję bez gracza: gra 45 min → pauza 30 min → pauza z oknem zminimalizowanym 20 min → gra 30 min (testy A+B+C), próbka sterty UI, pauza przy braku pamięci | `phases.csv`, `timeline.txt` |
| `tools\ui_eval.ps1` | wykonuje jedno wyrażenie JS w UI gry przez DevTools | konsola |

Żadne z narzędzi nie zamyka gry. `start_session.ps1` ją uruchamia.

## Przed każdym testem

1. Zamknij grę.
2. Uruchom `tools\prepare_test.cmd`. Wykona kopię `saved_games`, skopiuje mody,
   ustawi wariant i włączy monitor. Inny wariant: `tools\prepare_test.cmd -Variant no_hydrology`.
3. Zamknij ciężkie programy (Firefox, Roblox Studio) – dzielą z grą limit pamięci.
4. Za pierwszym razem: w menu modów gry sprawdź, czy `leak_probe` i `load_switch`
   są włączone. Przy wczytaniu zapisu wybierz **„Continue Anyway”**. „Apply Mod Changes” przełącza
   na listę modów z zapisu i wyłącza mody dodane później (`leak_probe`, `load_switch`).
5. Po wczytaniu zapisu sprawdź w `stonehearth.log`:
   - `[leak_probe] trace hooks: N installed` – jeśli N = 0, liczenie śladów silnika
     nie działa (silnik nie pozwala ich podmienić); reszta działa dalej,
   - `[sim_probe] started: ... live counts every 10m (astar, direct, ...)`,
   - `[load_switch] active: ...` – zgodne z wybranym wariantem.

## Testy (od najtańszego)

Każdy test to jedna sesja na **tym samym zapisie**. Pierwsze 15 minut jest
pomijane w analizie (ładowanie), więc sesja powinna trwać co najmniej 75 minut,
a najlepiej 2–3 godziny.

| # | Test | Jak | Co rozstrzyga |
|---|---|---|---|
| A | Bazowy | `-Variant baseline`, gra AFK na prędkości 1 przez ~90 min | punkt odniesienia + ranking z `leak_probe`/`sim_probe` |
| B | Pauza | ten sam zapis: 30 min gry, potem **30 min pauzy** (spacja), potem znowu 30 min gry | rośnie w pauzie → renderowanie/klient/UI; nie rośnie → symulacja |
| C | Pauza + zminimalizowane okno | jak B, ale w czasie pauzy okno gry zminimalizowane | rośnie w B, nie w C → renderowanie |
| D | Bez hydrologii | `-Variant no_hydrology`, jak A | wyraźnie wolniej niż A → woda (HydrologyService) |
| E | Bez sprawdzania słońca na farmach | `-Variant no_farm_sunlight`, jak A | jw. dla farm |
| F | Bez skanowania scenariuszy | `-Variant no_static_poll`, jak A | jw. dla odkrywania mapy |
| G | Wszystko wyłączone | `-Variant all_off`, jak A | jeśli nic nie zmienia → szukać gdzie indziej (AI/ścieżki) |

W trakcie dowolnej sesji, w której rośnie pamięć UI, można raz uruchomić
`ui_probe\ui_heap_sample.cmd` (domyślnie 10 min). Nie może być wtedy otwarte
inne okno DevTools na 127.0.0.1:1338.

**Po testach D–G wróć do `tools\prepare_test.cmd -Variant baseline`.** Zapis z
wyłączoną hydrologią ma zatrzymaną wodę. Kopia sprzed testu jest w
`saved_games_backup_*`.

## Po sesji

- `analysis\analyze_session.cmd` analizuje najnowszą sesję i otwiera raport w konsoli.
  Wykres jest w `analysis.html` w folderze sesji.
- `analysis\analyze_session.cmd -Compare` daje jedną linię na sesję
  (MB/min ogółem, w grze i w pauzie, wariant) do porównań A/B.

Jak czytać `analysis.txt`:
- **r_diff** blisko 1 – seria przyspiesza i zwalnia razem z pamięcią. Najmocniejszy dowód.
- **r_rate** – dla wartości „na okres” (koszty, liczba utworzonych obiektów).
- **r_level** – rośnie razem z pamięcią; pasuje do tego wszystko, co rośnie z czasem, więc służy tylko do zawężenia listy.
- **MB/jedn.** – przy liczniku obiektów: ile MB pamięci przypada na jeden obiekt.
  Wartość od kilku KB do kilku MB jest wiarygodna, a bardzo duża albo ujemna oznacza przypadkową zbieżność.
- `trace@plik:linia`, `listener@...`, `entity@...` – konkretne miejsca w kodzie gry lub modów.
- `native.*_mb` wg rozmiaru bloku i lista „rozmiary prywatnych bloków”:
  rośnie wiele małych bloków → sterta (obiekty C++); rośnie kilka dużych → bufory
  (np. siatka nawigacji, tekstury); `gpu_*` → sterownik grafiki.
