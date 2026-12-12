# Prompt dla agenta na komputerze z grą (32 GB RAM)

Skopiuj wszystko poniżej linii i wklej agentowi (Claude Code) na komputerze z grą.

---

Uruchom analizę silnika Stonehearth w Ghidrze skryptem z repo `stonehearth-utils`.

1. W repo `stonehearth-utils`: `git fetch origin` i `git checkout ghidra-engine-analysis`.
   Jeśli mam niezacommitowane zmiany, nie ruszaj ich: zapytaj mnie, zanim cokolwiek zrobisz.
2. Sprawdź, czy gra Stonehearth jest zamknięta. Jeśli jest uruchomiona, zatrzymaj się i poproś,
   żebym ją zamknął. Nie zamykaj jej sam.
3. Uruchom w tle (trwa godzinę lub dłużej):
   `powershell -ExecutionPolicy Bypass -File engine_analysis\analyze_engine.ps1`
   Skrypt sam znajdzie grę w bibliotece Steam. Jeśli jej nie znajdzie, zapytaj mnie o folder
   i podaj go przez `-GameDir "<folder ze Stonehearth>"`.
   Skrypt pobiera Ghidrę 12.2 i JDK 25 do `%USERPROFILE%\re\tools` i sprawdza ich sumy SHA-256.
4. Gdy skrypt skończy, napisz mi krótko:
   - ile trwała analiza,
   - ile klas jest w `%USERPROFILE%\re\out\classes_all.tsv` i `classes_topology.tsv`,
   - ile odwołań jest w `%USERPROFILE%\re\out\topology_refs\refs.tsv` i ile funkcji zdekompilowano,
   - ścieżkę i rozmiar `%USERPROFILE%\re\transfer\stonehearth_ghidra.zip`.
5. Jeśli w logu pojawi się „ran out of memory”, uruchom skrypt ponownie z `-MaxMem 24G`.
   Przy innym błędzie nie próbuj na ślepo: pokaż mi ostatnie linie z `%USERPROFILE%\re\logs`.

Zasady:
- Nic z `%USERPROFILE%\re` (projekt, zdekompilowany kod, wyniki, kopia DLL) nie może trafić do repo,
  na GitHub ani do żadnej usługi w chmurze. To kod gry, zostaje lokalnie.
- Nie commituj i nie pushuj niczego w ramach tego zadania.
- Plik `stonehearth_ghidra.zip` przeniosę na laptopa sam (dysk lub sieć lokalna).
