# Bucketeer — przegląd UI nr 2 (po poprawkach, SSH i transfery)

Data: 2026-12-06 · Recenzent: projektant UX/UI (autor `ux-spec.md`, `mockups.html`, `ui-review-1.md`)
Zakres: weryfikacja `ui-fixes-1.md`, nowe UI tunelu SSH i transferów, decyzje na pytania inżynierów.
Materiał: `Sources/BucketeerApp/**`, zrzuty `build/screenshots/fixes-1/`, `ssh/`, `transfers/` oraz trzy własne zrzuty z bieżącego `build/Bucketeer.app` w `build/screenshots/review-2/` (tylko okna Bucketeer).

**Jak sprawdzałem i czego nie sprawdziłem**

- Uruchomiłem bieżący build (binarka z 13:58, żadne źródło nie jest od niej nowsze) przez hooki debug i obejrzałem: okno główne, arkusz Add Account z tunelem i nieudanym testem, arkusz zmienionego klucza hosta. Resztę oceniam ze zrzutów inżynierów i z kodu.
- Część zrzutów w `ssh/` i `transfers/` pochodzi sprzed poprawek (widać stare ikony toolbara, `3 kB`). Tam, gdzie zrzut i kod się różnią, przyjmuję kod.
- **Nie widziałem na żywo:** stanów tunelu `Connecting` / `Reconnecting` / `Failed` (popover w sidebarze, baner), pól `Private Key` i `SSH Agent`, arkusza passphrase, przeciągania (obwódki celu, spring-loading, file promises), popovera Transfers z aktywnym zadaniem, wiersza błędu transferu, paska i plakietki w Docku. Te elementy oceniam wyłącznie z kodu.
- Nie klikałem w UI (brak takiej możliwości). VoiceOver, Reduce Motion, Reduce Transparency, Increase Contrast, większy tekst, ⌘Q z niezapisanymi regułami i uchwyty kolumn — nadal niesprawdzone na żywo przez nikogo. To jest warunek w werdykcie.
- System testowy to **macOS 27.3** (`sw_vers`), SDK 27.2. Specyfikacja opisuje wygląd macOS 26. Nie mam jak porównać z macOS 26 ani 15.

---

## 1. Werdykt

**Od strony projektu MVP nie jest jeszcze gotowe. Brakuje 3 poprawek P1 i jednego przejścia ręcznego; po nich mogę je zamknąć bez kolejnego pełnego przeglądu.**

Stan ogólny jest dobry. Aplikacja wygląda jak aplikacja macOS: szklane kapsuły toolbara, pas toolbara równo z kolumnami, czytelne potwierdzenia, okno Transfers zgodne z projektem. Z 41 ustaleń pierwszego przeglądu przyjmuję 38.

Blokują trzy rzeczy:

1. **Arkusz konta z tunelem SSH chowa pola hosta pod przewijaniem** (N1-1). Po zaznaczeniu `Connect through SSH tunnel` nie widać pola, w które trzeba wpisać adres hosta.
2. **Alert konfliktu reguł lifecycle: domyślny przycisk kasuje edycje użytkownika** (N1-2). To moja wina w połowie — nazwę `Review Changes` podałem w specyfikacji; implementacja robi pod nią „przeładuj i odrzuć”.
3. **Aplikacja nie ma ikony** (N1-3). W Docku i alertach jest systemowa zaślepka.

Warunek dodatkowy: jedno ręczne przejście myszą i z VoiceOver (lista w sekcji 6). Poprawki P2-15/16/17 zostały napisane, ale nikt ich nie zobaczył w działaniu.

**Liczby**

| | Liczba |
|---|---|
| Poprzednie ustalenia przyjęte | 38 z 41 |
| Poprzednie ustalenia otwarte ponownie | 3 (P1-6 → N1-2; P3-14 → N2-6; P2-18 zostaje jako P3, po MVP) |
| Nowe ustalenia | **P1: 3 · P2: 7 · P3: 14** |

---

## 2. Decyzje na pytania inżynierów

### 2.1 Sidebar płaski, na pełną wysokość — **akceptuję, nic nie zmieniać**

- Potwierdzam obserwację na własnym zrzucie (`review-2/main-light-0.png`): sidebar na pełną wysokość, cienka linia, przełącznik sidebara i światła nad nim.
- System to macOS 27.3, nie 26. Tabela w 17.1 specyfikacji („pływający szklany panel”) opisuje macOS 26. Skoro minimalna aplikacja z samym `NavigationSplitView` wygląda tu tak samo, to jest to wygląd systemu dla tej konfiguracji.
- Obowiązuje zasada z 17.1: **nie rysujemy chrome'u sami.** Nie podrabiać pływającego panelu (żadnych `padding` + `glassEffect` + zaokrągleń wokół `List`, żadnego `backgroundExtensionEffect` „żeby wyglądało jak w makiecie”). Własny panel rozjechałby się z systemem przy każdej jego zmianie.
- W `SidebarView.swift:48–51` jest tylko `.listStyle(.sidebar)`, szerokość kolumny i `.safeAreaInset` — tak ma zostać.
- Do zrobienia po mojej stronie: poprawię 17.1 i makietę [M1] na „sidebar taki, jak rysuje go system”.
- Do zrobienia przy okazji (nie blokuje MVP): uruchomić ten sam build raz na macOS 26 i raz na macOS 15 i dołożyć po jednym zrzucie okna głównego. Nie wiem, jak build wygląda na tych systemach — nikt tego nie sprawdził.

### 2.2 Bucket Settings — zakładki po prawej (`.primaryAction`) — **akceptuję**

Tytuł `<bucket> — Bucket Settings` jest ważniejszy niż wyśrodkowanie zakładek (`after-bsettings-general.png`). Zostaje.

### 2.3 Settings ▸ General — pola dużych operacji w nakładce — **akceptuję warunkowo**

Wygląd jest poprawny (`after-settings-general.png`). Warunek: sprawdzić wiersz przy większym tekście systemowym i w oknie o minimalnej szerokości; jeśli pola nachodzą na tekst, wiersz ma się łamać po `objects or`. W kodzie zostawić komentarz, dlaczego jest nakładka.

### 2.4 Okno Transfers — krótki podtytuł, min. szerokość 640 pt — **akceptuję**

Prędkość jest w wierszach i w popoverze, to wystarczy (`after-transfers-minwidth-dark.png`).

### 2.5 Pozostałe decyzje z `ui-fixes-1.md`

| Temat | Decyzja |
|---|---|
| P1-7: własny arkusz zamiast `NSAlert` | Akceptuję. Wygląda i zachowuje się jak alert krytyczny (`after-delete-folder-light.png`). |
| P3-4: kolejność `Transfers · Inspector · Search` | Akceptuję. Przełącznik inspektora w toolbarze kolumny inspektora jest lepszy niż w specyfikacji. Poprawię 3.3. |
| P3-7: puste menu Help | Akceptuję do czasu powstania strony zgłoszeń. |
| Arkusz zmienionego klucza bez czerwonej ramki | Akceptuję styl (żółty trójkąt, czerwonawa ramka odcisków). Arkusz jest jednak przycięty — N2-1. |
| Arkusz konfliktu nazw: `Keep Both` pierwszy i domyślny | Akceptuję (specyfikacja miała `Replace` pierwszy). Bezpieczny wybór jako domyślny jest lepszy. Poprawię 5.5. |

---

## 3. Weryfikacja poprzednich ustaleń

„Z kodu” = przyjęte na podstawie kodu, bez obejrzenia w działaniu.

### P1

| ID | Wynik | Uwagi |
|---|---|---|
| P1-1 | **Przyjęte** | Szkło toolbara i nowe kontrolki widoczne. Sidebar — decyzja 2.1. |
| P1-2 | **Przyjęte** | Pas równo z kolumną w liście, kolumnach, z inspektorem i bez (`after-main-noinspector-light.png`). |
| P1-3 | **Przyjęte** | Tytuł widoczny, zakładki po prawej. |
| P1-4 | **Przyjęte** | Podsumowanie przypięte nad stopką (`after-rule-editor.png`). Przewijanie sekcji `Noncurrent versions` w niskim oknie przyjmuję — zdanie „co się stanie” jest zawsze widoczne. |
| P1-5 | **Przyjęte** | Arkusz `Save… / Don’t Save / Cancel` poprawny (`after-unsaved-close.png`). Ścieżka ⌘Q tylko z kodu — do przejścia ręcznego. |
| P1-6 | **Otwarte ponownie → N1-2** | Kolejność i role poprawione, ale domyślny `Review Changes` odrzuca edycje użytkownika. |
| P1-7 | **Przyjęte** | `Cancel` domyślny, `Delete` czerwony. |
| P1-8 | **Przyjęte** | Checkbox usunięty. |

### P2

| ID | Wynik | Uwagi |
|---|---|---|
| P2-1 | Przyjęte | |
| P2-2 | Przyjęte | `after-big-loading.png`: postęp tylko w status barze. |
| P2-3 | Przyjęte | Nic nie jest obcięte, także w trybie wersji. |
| P2-4 | Przyjęte | |
| P2-5 | Przyjęte | Drobiazg w N3-9. |
| P2-6 | Przyjęte | |
| P2-7 | Przyjęte | Łamanie w środku słowa — N3-8. |
| P2-8 | Przyjęte | Stan wciśnięty czytelny (`after-versions-dark.png`). |
| P2-9 | Przyjęte, z kodu | Menu nie oglądałem w działaniu. |
| P2-10 | Przyjęte | |
| P2-11 | Przyjęte | Drobiazgi w N3-10, N3-11. |
| P2-12 | Przyjęte | |
| P2-13 | Przyjęte | |
| P2-14 | Przyjęte, z kodu | Brak zrzutu. |
| P2-15 | Przyjęte warunkowo, z kodu | Uchwytów kolumn nikt nie przeciągnął myszą — lista w sekcji 6. |
| P2-16 | Przyjęte warunkowo, z kodu | 4 użycia `accessibilityReduce…` w kodzie; bez testu na żywo. |
| P2-17 | Przyjęte warunkowo, z kodu | Bez testu z VoiceOver. |
| P2-18 | **Zostaje otwarte jako P3, po MVP** | Brak skalowania ikony 16 pt i reakcji na zmianę rozmiaru tekstu w locie. Nie blokuje. |
| P2-19 | Przyjęte | |

### P3

P3-1 … P3-13 — **przyjęte** (P3-4 i P3-7 z decyzjami z 2.5; P3-12 w 3 z 4 punktów, czwarty był nieaktualny).
P3-14 — **otwarte ponownie → N2-6**: sekcja `Upload Defaults` ma nadal dwukropki i popup `Encryption` wisi na środku wiersza (`after-bsettings-general.png`).

Odstępstwa z sekcji 4 pierwszego przeglądu — zachowane, bez uwag.

---

## 4. Nowe ustalenia

### P1

#### N1-1 · Add Account z tunelem SSH — pola hosta schowane pod przewijaniem
- **Źle:** `review-2/ssh-sheet-fail-0.png`, `ssh/05-test-connection-stages.png`. Po włączeniu tunelu formularz trafia do `ScrollView` o stałej wysokości 520 pt (`AddAccountSheet.swift:286–315`). Widoczny obszar kończy się na tabeli `Jump Hosts`. Pola zaznaczonego hosta — `SSH Host`, `Port`, `User`, `Authentication`, hasło / klucz / agent, `Host Key` — są poniżej, a paski przewijania macOS są domyślnie ukryte. Użytkownik zaznacza checkbox, widzi wiersz `New Host` i nie ma gdzie wpisać adresu.
- **Ma być** (wszystkie trzy punkty):
  1. Po zaznaczeniu checkboxa, po `+` i po zmianie zaznaczenia w tabeli: przewinąć do pól hosta (`ScrollViewReader`, `scrollTo` kotwicy na `SSHHopFields`, `anchor: .bottom`) i ustawić fokus w polu `SSH Host` (`SSHTunnelEditor.swift:136`).
  2. Zwolnić miejsce: `Session Token`, `Default Bucket` i `Certificate` (gdy endpoint to HTTP — kontrolka jest wtedy i tak wyłączona) przenieść do zwiniętej grupy `DisclosureGroup("More Options")`, także dla MinIO / S3-compatible. To ok. 130 pt — tabela i pola hosta z hasłem mieszczą się wtedy bez przewijania.
  3. Na `ScrollView` dodać `.scrollIndicators(.visible)`, żeby przy dłuższym wariancie (klucz, agent) było widać, że jest ciąg dalszy.
- **Dlaczego:** sekcja 9.7 — pola hosta są częścią tego samego formularza (master–detail), a nie ukrytym drugim ekranem. Tunel to główna nowa funkcja tego wydania.

#### N1-2 · Lifecycle — w alercie konfliktu domyślny przycisk odrzuca edycje użytkownika
- **Źle:** `after-lifecycle-conflict.png`, `BucketSettingsWindow.swift:436–447`. `Review Changes` jest domyślny (Return) i wykonuje `model.load(force: true)`, czyli kasuje lokalny szkic. Nazwa obiecuje przegląd, a nie ma czego przeglądać — reguły użytkownika znikają. Drugi przycisk nadpisuje cudze zmiany. Oba wybory coś niszczą, a jeden z nich jest pod Return.
- **Ma być:**
  - Tytuł: `The lifecycle rules of “<bucket>” changed on the server.`
  - Tekst: `Someone changed them after you opened this window. Reload from Server discards your edits. Overwrite replaces the server’s rules with yours.`
  - Przyciski: `Cancel` (domyślny, Return i Esc) · `Reload from Server` · `Overwrite` (`role: .destructive`). Żaden z dwóch ostatnich nie ma skrótu.
- **Dlaczego:** zasada 4 i sekcja 14.2 — przycisk, który niszczy pracę, nie jest domyślny. Prawdziwe „Review” (porównanie reguł) to funkcja po MVP; poprawię 8.1 w specyfikacji.

#### N1-3 · Brak ikony aplikacji
- **Źle:** `transfers/07-quit-alert.png` — w alercie jest systemowa zaślepka. W `build/Bucketeer.app/Contents/Resources` są tylko pakiety zależności, w `Info.plist` nie ma klucza ikony. Ta sama zaślepka jest w Docku, w ⌘Tab, w powiadomieniach i na pasku postępu transferów w Docku.
- **Ma być:** ikona wg sekcji 18 (koncepcja A — Handle & Layers). Podział pracy:
  - projektant: plik Icon Composer (`AppIcon.icon`) + wariant `.icns` dla macOS 15 — **tego pliku jeszcze nie dostarczyłem, to moje zadanie**;
  - inżynier: `scripts/bundle-app.sh` kopiuje ikonę do `Contents/Resources` i ustawia `CFBundleIconFile` / `CFBundleIconName`; skrypt kończy się błędem, gdy ikony nie ma.
- **Dlaczego:** bez ikony build nie nadaje się do pokazania testerom; plakietka błędów i pasek postępu w Docku (6.1) rysują się na zaślepce.

### P2

#### N2-1 · Arkusze SSH (klucz hosta) — treść przycięta w pionie
- **Źle:** `review-2/hostkey-0.png` (bieżący build), `after-hostkey-light-1.png`, `after-hostkey-dark-1.png`. Okno arkusza ma 500 × 270 pt. Odstęp pod przyciskami to ok. 5 pt, nad tytułem ok. 12 pt, po bokach 20 pt (`.padding(20)`, `SSHPrompts.swift:230`). Arkusz jest o ok. 25 pt za niski, treść dotyka krawędzi.
- **Przyczyna (prawdopodobna):** `SheetPresenter.show` (`SSHPrompts.swift:39–52`) tworzy panel 480 × 200 i polega na `sizingOptions = [.preferredContentSize]`; wysokość zawijanych tekstów jest liczona przed ustaleniem szerokości. `SheetHost.present` (`TransferPrompts.swift:250–253`) robi dodatkowo `setContentSize(hosting.view.fittingSize)` i jego arkusze są poprawne.
- **Ma być:** przed `beginSheet` wywołać `hosting.view.layoutSubtreeIfNeeded()` i `panel.setContentSize(hosting.view.fittingSize)`; po `Show Details` (arkusz rośnie) rozmiar musi się zaktualizować. Najprościej: jeden wspólny prezenter zamiast dwóch (`SheetPresenter` i `SheetHost`). Sprawdzić wszystkie trzy arkusze: pierwsze połączenie, zmieniony klucz, passphrase — równe 20 pt z każdej strony.

#### N2-2 · Add Account — wynik testu podany dwa razy, w stopce ucięty
- **Źle:** `review-2/ssh-sheet-fail-0.png`: lista etapów mówi `SSH 1: 127.0.0.1:1 refused the connection  Show Details`, a stopka powtarza `127.0.0.1:1 refu…  Show Details`. Przy sukcesie stopka pokazuje `Connected through 2 SSH ho…` (`ssh/05-test-connection-stages.png`). `AddAccountSheet.swift:420–437`.
- **Ma być:** gdy lista etapów jest widoczna (`!stages.isEmpty`), stopka pokazuje tylko ikonę i krótkie `Connected` / `Connection failed`, bez drugiego `Show Details`. Pełny komunikat i szczegóły zostają w liście etapów. Bez tunelu (brak listy) — jak teraz.
- **Dlaczego:** jedna informacja w jednym miejscu; ucięty komunikat błędu wygląda jak usterka.

#### N2-3 · Toolbar — pierścień postępu nachodzi na glif Transfers
- **Źle:** `transfers/05-main-uploading.png` (powiększenie): strzałki `arrow.up.arrow.down` dotykają pierścienia 22 pt i wychodzą poza niego. `TransferViews.swift:19–31`.
- **Ma być:** gdy `summary.fractionCompleted != nil`, glif mniejszy — `.font(.system(size: 10, weight: .semibold))` (lub `.imageScale(.small)`), wyśrodkowany w pierścieniu z min. 3 pt odstępu. Bez postępu glif w normalnym rozmiarze. Zmiana rozmiaru bez animacji przy Reduce Motion.
- **Dlaczego:** sekcja 17.2 — pierścień jest treścią ikony; ma być czytelny w 24 pt.

#### N2-4 · Konflikt nazw — `Replace` nie jest oznaczony jako nieodwracalny
- **Źle:** `TransferPrompts.swift:36–40`. W buckecie niewersjonowanym tekst mówi `If you replace it, the old one can’t be recovered.`, ale `Replace` wygląda tak samo jak `Skip`.
- **Ma być:** gdy `conflict.isRemote && versioned != true`: `replaceButton.hasDestructiveAction = true`. `Keep Both` zostaje domyślny, `Stop` pod Esc. Przy pobieraniu na Maca i w buckecie wersjonowanym — bez zmian.
- **Dlaczego:** tabela 5.6 — nadpisanie w buckecie niewersjonowanym jest jedyną niecofalną odpowiedzią w tym arkuszu.

#### N2-5 · Zmiana nazwy / przeniesienie folderu — żargon i zła ikona
- **Źle:** `transfers/14-rename-folder-confirm.png`: `This copies and then deletes 6 objects. It may take a while and isn’t atomic.` z pomarańczowym znakiem zapytania. Teksty: `ItemCounter.swift:170, 173`, `TransferPresentation.swift:337, 346`; ikona `BrowserSheets.swift:261`.
- **Ma być:**
  - poniżej progu: `S3 renames a folder by copying its 6 objects and deleting the originals. If it’s interrupted, some objects stay under the old name.`
  - duża operacja: `This is a large operation. S3 renames a folder by copying every object and deleting the original. If it’s interrupted, some objects stay under the old name.` (dla Move: `moves items by copying…`, `…stay in the old location.`)
  - ikona: `folder` / `arrow.right.circle` w kolorze secondary albo brak ikony; `questionmark.circle` usunąć.
- **Dlaczego:** „atomic” to słowo zespołu. Użytkownik ma wiedzieć, co zobaczy po przerwaniu.

#### N2-6 · Bucket Settings ▸ General ▸ Upload Defaults — rozjechany wiersz (dawne P3-14)
- **Źle:** `after-bsettings-general.png`: popup `Encryption` stoi na środku wiersza, combo `Storage Class` przy prawej krawędzi; etykiety z dwukropkami w formularzu grupowanym. Wspólny `UploadOptionsForm` (`BrowserSheets.swift:385–399`) jest pisany pod arkusz kolumnowy.
- **Ma być:** `UploadOptionsForm` dostaje parametr stylu. W formularzu grupowanym: etykiety bez dwukropków, obie kontrolki w `LabeledContent` z `.labelsHidden().fixedSize()`, wyrównane do prawej krawędzi. W arkuszach (`Upload with Options`, `Change Upload Options`) — jak teraz.

#### N2-7 · Okno Transfers — Return wznawia wszystkie transfery
- **Źle:** `TransferViews.swift:170–171`: `Resume All` w banerze ma `.keyboardShortcut(.defaultAction)`. Baner jest w niemodalnym oknie i w popoverze, więc Return naciśnięty przy zaznaczonym wierszu wznawia wszystkie przerwane zadania, także wielogigabajtowe.
- **Ma być:** bez skrótu; wyróżnienie przez `.buttonStyle(.borderedProminent)`. Skrót zostaje w menu (`Window ▸ Resume All Transfers`).
- **Dlaczego:** sekcja 6.8 — przerwane transfery „nie startują same”; przypadkowy Return to prawie to samo.

### P3

- **N3-1 · Ukończona zmiana nazwy w Transfers.** Wiersz mówi `photos — 6 items` / `Renamed` (`transfers/19-popover.png`). Ma być `Renamed to “photos-renamed”` — tekst już istnieje dla zadania w toku (`TransferPresentation.swift:82`), użyć go też w `completedLine` (`:184–185`).
- **N3-2 · Arkusz dużej operacji, link `Change…`.** Jest szary jak otaczający tekst (`transfers/13b-…png`), bo dziedziczy `.foregroundStyle(.secondary)` (`TransferPrompts.swift:161–168`). Styl secondary nałożyć tylko na `Text`, link zostaje w kolorze akcentu.
- **N3-3 · `Host Key` w ustawieniach konta.** Odcisk i `— trusted 6 Dec 2026` są jednym tekstem monospace i łamią się w środku daty (`ssh/07-settings-ssh-tunnel-tab.png`, `SSHTunnelEditor.swift:175–178`). Ma być: odcisk monospace w pierwszej linii, `Trusted 6 Dec 2026` pod spodem jako `.caption` secondary, `Forget` wyrównany do pierwszej linii.
- **N3-4 · Etykieta `Test:`** przed przyciskiem `Test Connection` (`AccountsSettings.swift:307`). Usunąć etykietę (`LabeledContent("")`), jak w zakładce `Account`, gdzie przycisk stoi przy `Status:`.
- **N3-5 · `Drag to reorder`** widoczne przy jednym hoście (`SSHTunnelEditor.swift:110`). Pokazywać od dwóch hostów.
- **N3-6 · Glif tunelu w sidebarze.** `network.badge.shield.half.filled` w rozmiarze nagłówka sekcji jest plamą (`ssh/04-after-add.png`). Sprawdzić przy 100% na ekranie 1×; jeśli nieczytelny — `network` bez plakietki. Ten sam symbol w `Status:` w Settings może zostać.
- **N3-7 · Ikona „ukończono z błędami”.** `.yellow` na białym tle (`TransferViews.swift:263`) nie ma kontrastu. Użyć `.orange` — jak pozostałe ostrzeżenia w tym pliku.
- **N3-8 · Inspektor, `S3 URI`.** Łamie się w środku nazwy: `…/READM` / `E.md` (`review-2/main-light-0.png`). Preferować łamanie po `/`, `-`, `.`, `_` (znak zerowej szerokości po tych znakach w tekście wyświetlanym; kopiowany tekst bez nich), łamanie po dowolnym znaku tylko, gdy segment nie mieści się w linii.
- **N3-9 · Inspektor ▸ Metadata.** Pola tekstowe mają szare wypełnienie, combo `Content-Type` białe z obwódką (`after-metadata-light.png`). Ujednolicić — wszystkie pola w domyślnym stylu systemowym.
- **N3-10 · Settings ▸ General.** `Automatically check for updates` jest zaznaczony i aktywny, choć pod spodem stoi `Automatic updates aren’t available in this version yet.` (`SettingsView.swift:76`). Wyłączyć checkbox i `Check Now` do czasu wdrożenia aktualizacji.
- **N3-11 · Settings ▸ Advanced ▸ Folder Access.** `No folders yet` leży na krawędzi pasków naprzemiennych wierszy (`after-settings-advanced.png`, `SettingsView.swift:227`) — w pustym stanie wyłączyć naprzemienne tła. Opis `Folders outside the sandbox…` (`:211`) → `Folders on this Mac that you’ve allowed Bucketeer to use.`
- **N3-12 · `Save to Bucket…` bez zmian.** W trybie ciemnym wyłączony przycisk `.borderedProminent` wygląda na aktywny obok szarego `Revert` (`after-bsettings-lifecycle-dark.png`, `BucketSettingsWindow.swift:596–599`). Styl prominent tylko, gdy `model.isDirty`; inaczej `.bordered`.
- **N3-13 · Placeholder `Bucket Default` czcionką monospace** w combo `Storage Class` (`transfers/20-upload-options-sheet.png`, `after-bsettings-general.png`). Placeholder zwykłą czcionką systemową; monospace tylko dla wpisanej nazwy klasy.
- **N3-14 · Okno Transfers z klawiatury.** Zaznaczony wiersz reaguje tylko na ⌫ (`TransfersWindow.swift:138–142`). Dodać: Spacja = Pause/Resume zaznaczonego zadania, ⌘. = Stop, → / ← = rozwiń / zwiń. Klik w wiersz z błędem ma otwierać szczegóły (dziś tylko klik w linię statusu, `TransferViews.swift:216`) — sekcja 6.3.

---

## 5. Ocena nowych obszarów

### Tunel SSH

| Element | Wynik | Uwagi |
|---|---|---|
| Sekcja w arkuszu konta | Do poprawy | N1-1, N2-2. Treść zgodna z 9.7: tabela `Jump Hosts`, `Route: This Mac → … → silo:9000`, podpowiedź pod `Endpoint`, ramka `Encrypted by SSH up to “ssh-inner”, unencrypted from there to the endpoint.` — ta ostatnia jest lepsza niż w specyfikacji. |
| Uwierzytelnianie hosta | Dobrze, z kodu | `Password` / `Private Key` / `SSH Agent`, wybór agenta, stan agenta, `Use Key`, `Needs access…` z `Locate…` / `Grant Access…` — zgodne z 9.7 i 9.8. Nie widziałem na żywo. |
| Arkusz pierwszego połączenia | Dobrze | `ssh/02-…png`: teksty dosłownie ze specyfikacji, żaden przycisk nie jest domyślny, `Jump host 1 of 2`. Odstępy sprawdzić przy N2-1. |
| Arkusz zmienionego klucza | Dobrze, przycięty | N2-1. `Stay Disconnected` domyślny i pod Esc, `Replace Trusted Key…` z drugim potwierdzeniem. Tekst pomija `paused N transfers` ze specyfikacji — przyjmuję. |
| Test Connection | Dobrze | Etapy osobno, `not tested` po pierwszym błędzie, `Show Details` przy błędzie (`review-2/ssh-sheet-fail-0.png`). |
| Settings ▸ Accounts ▸ SSH Tunnel | Dobrze | N3-3, N3-4. `Status: Connected via 127.0.0.1 +1`, `MinIO · via SSH tunnel` na liście. |
| Sidebar i podtytuł okna | Dobrze, częściowo z kodu | Szary glif, podtytuł `ui-demo — via 127.0.0.1 +1`, czerwony trójkąt przy błędzie (`ssh/08-…png`). Spinner, popover błędu i baner `Reconnecting…` — tylko z kodu. |

### Transfery

| Element | Wynik | Uwagi |
|---|---|---|
| Ikona w toolbarze | Do poprawy | N2-3. Plakietka pauzy po przerwaniu jest czytelna (`after-big-loading.png`). |
| Popover | Dobrze | `transfers/19-popover.png`: nagłówek, `Pause All`, `Clear`, lupy, `Show Transfers Window`. Z aktywnym zadaniem nie widziałem. |
| Okno Transfers | Dobrze | `after-transfers-window.png`: filtr, wiersze `To ui-demo/exports — part 1 of 7 — 14,1 MB of 52,4 MB — 2 MB/s — about 19 seconds`, stopka z linkiem do ustawień. N2-7, N3-1, N3-7, N3-14. |
| Baner przerwanych transferów | Dobrze | Tekst ze specyfikacji, `Review` / `Resume All`; notka w status barze okna głównego. N2-7. |
| Arkusz konfliktu | Dobrze | N2-4. Teksty zależne od wersjonowania poprawne (`transfers/18-…png`). |
| Arkusz dużej operacji | Dobrze | `at least 66.501…` rośnie na żywo, spinner, trzy liczby, notka o kosztach. N3-2. |
| Upload with Options | Dobrze | `transfers/20-…png`. N3-13. |
| Alert przy zamykaniu | Dobrze | Tekst ze specyfikacji; N1-3 (ikona). |
| Drag & drop | Nieocenione na żywo | W kodzie są: obwódka akcentu celu, spring-loading, file promises, zasady Move / Copy z 12.3. |
| Dock, powiadomienia | Nieocenione na żywo | W kodzie są (`TransferAppIntegration.swift`). |

---

## 6. Przejście ręczne przed zamknięciem MVP

Jedna osoba, ok. 30 minut, na bieżącym buildzie. Wynik dopisać do `ui-fixes-2.md`.

1. Widok kolumn: przeciągnięcie uchwytu, dwuklik, ⌥-dwuklik (P2-15).
2. ⌘Q i ⌘W z niezapisanymi regułami lifecycle: `Save…`, `Don’t Save`, `Cancel` (P1-5).
3. VoiceOver: tabela obiektów (akcje rotora), arkusz reguły, okno Transfers, arkusze klucza hosta (P2-17).
4. Reduce Motion i Reduce Transparency: pigułka `Deleted … Undo`, pierścień Transfers (P2-16).
5. Tunel: zerwanie połączenia w trakcie (zatrzymać kontener SSH) — spinner, baner `Reconnecting…`, czerwony trójkąt z popoverem, `Reconnect`.
6. Add Account z kluczem prywatnym i z agentem — po N1-1 wszystkie pola osiągalne bez szukania.
7. Przeciągnięcie plików z Findera na tabelę, wiersz folderu i bucket w sidebarze; przeciągnięcie obiektu do Findera.
8. Zrzut okna głównego na macOS 26 i macOS 15 (decyzja 2.1) — nie blokuje.

---

## 7. Co zmieniam w specyfikacji

- 17.1 i [M1]: sidebar taki, jak rysuje go system (2.1).
- 3.3: przełącznik inspektora w toolbarze kolumny inspektora.
- 5.5: `Keep Both` pierwszy i domyślny; `Replace` destrukcyjny w buckecie niewersjonowanym.
- 8.1: alert konfliktu — `Cancel` / `Reload from Server` / `Overwrite` (N1-2).
- 9.2: grupa `More Options` w arkuszu konta (N1-1).
- 9.7: styl arkusza zmienionego klucza bez czerwonej obwódki arkusza.
- 18: dostarczenie pliku ikony (N1-3).
