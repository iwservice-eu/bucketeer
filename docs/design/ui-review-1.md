# Bucketeer — przegląd UI nr 1 (pierwsza implementacja)

Data: 2026-12-06 · Recenzent: projektant UX/UI (autor `ux-spec.md` i `mockups.html`)
Zakres: `Sources/BucketeerApp/**` oraz zrzuty z `build/screenshots/` (15 szt.) i dodatkowe z `build/screenshots/review/` (zrobione dziś z `build/Bucketeer.app`, tylko okna Bucketeer).
Poza zakresem (zaślepki, oceniam tylko ich teksty): popover/okno Transfers, drag & drop, zakładka SSH Tunnel.

Czego nie sprawdziłem: nie uruchamiałem VoiceOver, Reduce Motion, Reduce Transparency ani Increase Contrast na żywo — te punkty oceniam z kodu. Paska menu nie oglądałem w działającej aplikacji, tylko w `App/Commands.swift`.

---

## 1. Werdykt

**Struktura jest zgodna z projektem, ale build nie pokazuje Liquid Glass i ma 8 błędów P1 — do poprawki przed kolejnym przeglądem.**

Co jest dobrze: trzy kolumny, sidebar konto → buckety, pasek ścieżki pod toolbarem, `NSTableView` z naprzemiennymi wierszami, baner sortowania częściowej listy, tryb wersji z plakietkami `Current` / `Deleted`, zdania w tabeli lifecycle, wskaźnik `Not Encrypted`, combo box klas storage, kompletne menu kontekstowe. Teksty w większości są dosłownie ze specyfikacji.

Trzy rzeczy ważą najbardziej:

1. **Aplikacja działa w trybie zgodności wyglądu.** Binarka ma w `LC_BUILD_VERSION` wpis `sdk 15.0`, więc system rysuje ją po staremu: toolbar bez szklanych kapsuł, stare kontrolki. Ten sam błąd powoduje zgłoszone przez właściciela produktu przesunięcie pasa toolbara o 3–4 pt w lewo (P1-2). Wszystkie zrzuty to de facto wariant fallback, więc ocena wyglądu macOS 26 jest warunkowa.
2. **Zabezpieczenia przed utratą danych są niedokończone**: podsumowanie reguły lifecycle jest schowane pod przewijaniem, okno Bucket Settings zamyka się bez pytania o niezapisany szkic, `Overwrite` jest przyciskiem domyślnym, a próg dużych operacji da się wyłączyć.
3. **Dostępność jest zrobiona w połowie**: etykiety są, ale nie ma obsługi Reduce Motion / Reduce Transparency, akcji rotora ani większości ogłoszeń, a komórki tabeli mają sztywne rozmiary czcionek.

Liczba ustaleń: **P1: 8 · P2: 19 · P3: 14**.

---

## 2. Ustalenia

Priorytety: **P1** — łamie specyfikację lub HIG w sposób widoczny dla użytkownika; **P2** — zauważalne niedopracowanie; **P3** — drobiazg.

### P1

#### P1-1 · Cała aplikacja — brak Liquid Glass (build z `sdk 15.0`)
- **Źle:** `xcrun vtool -show-build build/Bucketeer.app/Contents/MacOS/Bucketeer` pokazuje `minos 15.0`, `sdk 15.0`. Na każdym zrzucie (`main-light.png`, `columns-light.png`, `settings-accounts.png`…) widać stary wygląd: sidebar na pełną wysokość z separatorem, ikony toolbara bez kapsuł, kwadratowe pola tekstowe, małe promienie okna. Kod używa `ToolbarSpacer` i `glassEffect` pod `#available(macOS 26.0, *)` (`MainWindow.swift:178`, `Components.swift:290`), więc kompiluje się z nowym SDK — zły jest tylko znacznik w binarce.
- **Sprawdzone doświadczalnie:** skopiowałem `Bucketeer.app` poza repozytorium, zmieniłem tylko znacznik (`xcrun vtool -set-build-version macos 15.0 27.2 -replace`), podpisałem ad hoc z tymi samymi uprawnieniami i uruchomiłem. Bez żadnej zmiany w kodzie pojawiają się szklane kapsuły toolbara, grupy zgodne z 3.3, nowe kontrolki i rozwinięte pole `Filter “images”` — zrzuty `review/glass-list-0.png`, `review/glass-cols-0.png`.
- **Ma być:** binarka oznaczona aktualnym SDK, `minos` zostaje 15.0. Trzy drogi, od najszybszej:
  1. w `scripts/bundle-app.sh`, po skopiowaniu binarki, a przed `codesign`: `xcrun vtool -set-build-version macos 15.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace -output …` (to dokładnie zrobiłem w doświadczeniu);
  2. flagi linkera w `swift build`: `-Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker <wersja SDK>`;
  3. docelowo budowanie przez `xcodebuild`, które stempluje SDK samo.
  Skrypt powinien kończyć się sprawdzeniem `vtool -show-build` i błędem, gdy `sdk` < 26. W `Info.plist` nie może być `UIDesignRequiresCompatibility`.
- **Dlaczego:** sekcja 17 — Liquid Glass jest wyglądem bazowym. Po naprawie trzeba powtórzyć zrzuty i przegląd wizualny; część uwag P2/P3 o toolbarze i sidebarze może wtedy zniknąć albo się zmienić.
- **Jeszcze do wyjaśnienia:** w przestemplowanej kopii sidebar nadal jest płaski, na pełną wysokość, z cienką linią — nie jest pływającym szklanym panelem z [M1]. Nie wiem, czy to skutek ubocznego sposobu stemplowania, czy czegoś w `SidebarView` (kandydat: `.safeAreaInset(edge: .bottom)` z paskiem `+`, `SidebarView.swift:48`). Sprawdzić na poprawnie zbudowanej binarce, zanim ktokolwiek zacznie to „naprawiać” w kodzie.

#### P1-2 · Okno główne — pas toolbara przesunięty o 3–4 pt w lewo względem kolumn (zgłoszenie właściciela produktu)
- **Źle (odtworzone i zmierzone):** świeży zrzut bieżącego builda `review/cur-list-0.png` (okno 1408×680 pt, skala 2×), to samo w `main-light.png`:
  - lewa strona: jaśniejszy pas toolbara kolumny treści zaczyna się na x = 224 pt, a kolumna treści (pasek ścieżki, tabela) na x = 227 pt, za separatorem 226–227 pt. Pas nachodzi więc **3 pt na sidebar** i przykrywa koniec etykiety `MinIO`;
  - prawa strona: pas kończy się na x = 1132 pt, a inspektor zaczyna się na x = 1136 pt — pas inspektora nachodzi **4 pt na kolumnę treści**;
  - szerokość pasa i kolumny jest ta sama, czyli cały pas tytułu/toolbara jest przesunięty w lewo; pozycje toolbara przesuwają się razem z nim. Poniżej toolbara wszystko jest na swoim miejscu.
- **Przyczyna:** nie leży w `MainWindow.swift`. `MainToolbar`, `ToolbarSpacer`, `navigationTitle` / `navigationSubtitle`, `.searchable(placement: .toolbar)` i `.inspector` są użyte standardowo; w `ContentArea`, `SidebarView` ani `InspectorView` nie ma tła, które wychodziłoby poza kolumnę (jedyne tła to banery, widok kolumn i `ApplyBar` — wszystkie wewnątrz swojej kolumny). Przyczyną jest tryb zgodności z P1-1: system rysuje stary, dzielony pasek tytułu, ale jego podziały liczy według metryk nowego układu. W przestemplowanej kopii (ten sam kod, `sdk 27.2`) separator sidebara jest na x = 225,5 pt na całej wysokości okna, a krawędź inspektora na x = 1136 pt na całej wysokości — przesunięcie znika (`review/glass-list-0.png`, `review/glass-cols-0.png`, pomiar pikseli na y = 20, 50, 52, 65, 150, 650 pt).
- **Ma być:**
  1. naprawić znacznik SDK wg P1-1 — to usuwa przesunięcie po obu stronach;
  2. **nie** kompensować w kodzie: żadnych `padding` / `offset` w `MainToolbar`, żadnych własnych teł pod toolbarem, żadnego `backgroundExtensionEffect` „na zapas” — po naprawie builda dałoby to błąd w drugą stronę;
  3. niezależnie od tego dodać odstęp etykiety typu konta w nagłówku sekcji sidebara: `.padding(.trailing, 8)` na `Text(kindLabel)` (`SidebarView.swift:149`). Także w przestemplowanej kopii `MinIO` kończy się ok. 3 pt od krawędzi sidebara (szczegóły stylu w P2-19);
  4. po naprawie dodać do testów wyglądu (17.5) kontrolę: krawędź pasa toolbara = krawędź kolumny, w widoku listy i kolumn, z inspektorem i bez.
- **Zakres sprawdzenia:** lista i kolumny, tryb jasny, inspektor widoczny. Wariantu z ukrytym inspektorem nie zmierzyłem (brak haka debug do jego ukrycia) — lewa krawędź nie zależy od inspektora, prawą trzeba potwierdzić po naprawie. Nie mam też potwierdzenia, jak ten sam build wygląda na prawdziwym macOS 15.
- **Wzorzec (macOS 26):** w Finderze i Mail toolbar nie ma własnego pasa tła — pozycje leżą w szklanych kapsułach nad treścią, a sidebar i inspektor są osobnymi panelami; nie ma więc krawędzi pasa, która mogłaby się rozminąć z kolumną. Tak wygląda przestemplowana kopia.

#### P1-3 · Bucket Settings — okno nie ma tytułu
- **Źle:** `lifecycle-empty.png`, `lifecycle-dark.png`, `review/bgeneral-0.png`: w pasku tytułu jest tylko kontrolka segmentowa `General | Versioning | Lifecycle`. `.navigationTitle("\(ref.bucket) — Bucket Settings")` (`BucketSettingsWindow.swift:45`) nie jest widoczny, bo `TabView` (`:31`) zajmuje pasek tytułu.
- **Ma być:** widoczny tytuł `<bucket> — Bucket Settings`. Zakładki jako `Picker(.segmented)` w `ToolbarItem(placement: .principal)` zamiast `TabView`, tytuł okna pozostaje. Każda zakładka zachowuje własne przewijanie.
- **Dlaczego:** sekcja 2 — tytuł pozwala mieć obok siebie okna dwóch bucketów. Bez niego nie wiadomo, do którego bucketa trafi `Save to Bucket…`.

#### P1-4 · Edit Rule — podsumowanie reguły niewidoczne, arkusz obcięty
- **Źle:** `rule-editor.png`: arkusz kończy się w połowie nagłówka `Noncurrent versions`. Ramka ze zdaniem podsumowania jest ostatnim elementem wewnątrz `ScrollView` (`RuleEditorSheet.swift:27–43`, `summary` w `:39`). Żeby ją zobaczyć, trzeba przewinąć, a nic nie sugeruje, że jest co przewijać.
- **Ma być:** podsumowanie **poza** `ScrollView`, przypięte nad stopką (`View XML · Cancel · Done`), zawsze widoczne. Okno Bucket Settings: minimalna wysokość 560 pt (teraz 440, `BucketSettingsWindow.swift:44`), żeby arkusz mieścił sekcje 1–3 bez przewijania.
- **Dlaczego:** sekcja 8.2 pkt 6 i zasada z sekcji 1 — użytkownik ma przeczytać zdanie „co się stanie”, zanim reguła zacznie kasować dane.

#### P1-5 · Bucket Settings ▸ Lifecycle — zamknięcie okna gubi niezapisany szkic
- **Źle:** `BucketSettingsWindow.swift:49` ustawia tylko `window?.isDocumentEdited`. W całym `Sources/BucketeerApp` nie ma `windowShouldClose` ani innego przechwycenia zamknięcia — ⌘W zamyka okno bez pytania.
- **Ma być:** standardowy arkusz `Save / Don’t Save / Cancel` (`NSWindowDelegate.windowShouldClose` + `NSAlert` jako arkusz okna). `Save` prowadzi przez to samo podsumowanie co `Save to Bucket…`. To samo przy ⌘Q.
- **Dlaczego:** sekcja 8.1.

#### P1-6 · Lifecycle — w alercie konfliktu przyciskiem domyślnym jest `Overwrite`
- **Źle:** `BucketSettingsWindow.swift:390–394`: kolejność `Overwrite`, `Review Changes`, `Cancel`. W alercie SwiftUI na macOS pierwszy przycisk jest domyślny, więc Return nadpisuje cudze zmiany.
- **Ma być:** `Review Changes` domyślny (`.keyboardShortcut(.defaultAction)`), `Overwrite` z `role: .destructive`, `Cancel` z `role: .cancel`. Kolejność ze specyfikacji: `[Review Changes] [Overwrite] [Cancel]`.
- **Dlaczego:** zasada 4 i sekcja 14.2 — przycisk destrukcyjny nigdy nie jest domyślny.

#### P1-7 · Potwierdzenie nieodwracalnego usunięcia — `Cancel` nie jest domyślny, `Delete` nie wygląda na destrukcyjny
- **Źle:** `delete-unversioned.png`, `review/delfolder-0.png`: `Cancel` i `Delete` wyglądają identycznie, żaden nie jest domyślny. To własny arkusz udający alert (`OperationSheet`, `BrowserSheets.swift:308–330`): w gałęzi `isIrreversible` `Cancel` ma tylko `.cancelAction`, a `role: .destructive` nie zmienia wyglądu.
- **Ma być:** `Cancel` domyślny (Return = Cancel, Esc = Cancel), `Delete` wyraźnie destrukcyjny. Najprościej: dla wariantu poniżej progu dużych operacji użyć `NSAlert` jako arkusza (`alertStyle = .critical`, `hasDestructiveAction = true` na `Delete`). Arkusz własny zostaje tylko dla wariantu 5.7 z trzema liczbami — tam `Cancel` też dostaje `.keyboardShortcut(.defaultAction)`.
- **Dlaczego:** sekcja 5.1: „`Delete` (destrukcyjny, nie domyślny), `Cancel` (domyślny, Esc)”.
- **Uwaga:** `delete-unversioned.png` jest nieaktualny (tytuł `Delete “web”?` bez liczby obiektów). Obecny build pokazuje poprawnie `Delete 1 folder and 10 objects from “ui-demo”?` (`review/delfolder-0.png`). Zrzut do podmiany.

#### P1-8 · Settings ▸ General — próg dużych operacji da się wyłączyć
- **Źle:** `settings-general-dark.png`: checkbox przed `Warn above`. `SettingsView.swift:62` — `Toggle("Warn above", isOn: $largeWarning)`.
- **Ma być:** bez checkboxa. Wiersz `Large operations:` → tekst `Warn above` + pole `[10,000]` + `objects or` + pole `[100]` + `GB`. Usunąć klucz `largeOperationWarning`.
- **Dlaczego:** sekcja 5.7: „Progu nie da się wyłączyć, można go podnieść”. Pytanie otwarte nr 6 nie zostało rozstrzygnięte, więc obowiązuje specyfikacja.

### P2

#### P2-1 · Bucket Settings ▸ Lifecycle — rozjechany pusty stan
- **Źle:** `lifecycle-empty.png`: separator i stopka `Revert / Save to Bucket…` wiszą na ok. 70% wysokości, pod nimi pusty pas (`BucketSettingsWindow.swift:344–361`).
- **Ma być:** stopka przypięta do dolnej krawędzi (`.safeAreaInset(edge: .bottom)`), `ContentUnavailableView` wyśrodkowany w pozostałym obszarze.
- **Dlaczego:** wygląda jak błąd; stopka ma być w tym samym miejscu w stanie pustym i z regułami.

#### P2-2 · Lista — pigułka `Loading…` dubluje status bar i zasłania wiersze
- **Źle:** `big-loading.png`, `big-loaded.png`: `Loading… 7.000 items ■` jest jednocześnie w pigułce nad tabelą i w status barze, a pigułka przykrywa wiersz (prześwituje „2 bytes”). `ContentArea.swift:400–411`.
- **Ma być:** pigułka tylko wtedy, gdy status bar jest ukryty (`View ▸ Hide Status Bar`). Gdy status bar jest widoczny, postęp i stop są tylko w nim.
- **Dlaczego:** sekcje 3.6, 3.7 i 17.3. Jedna informacja w jednym miejscu.
- **Przy okazji:** `big-loaded.png` nadal pokazuje ładowanie (77.000). Potrzebny zrzut stanu końcowego (`112,304 items`).

#### P2-3 · Lista — kolumna `Storage Class` obcięta przy domyślnym rozmiarze okna
- **Źle:** `main-light.png`, `big-sorted.png` (`Storage Clas`), `versions-dark.png` (`Sto`, wartości `Sta`). Szerokości 320+80+160+150 (+190 w trybie wersji) nie mieszczą się obok inspektora, a `columnAutoresizingStyle = .uniformColumnAutoresizingStyle` (`ObjectTableView.swift:29`, szerokości `:132–142`).
- **Ma być:** elastyczna tylko kolumna `Name` (`.firstColumnOnlyAutoresizingStyle`, min 180). Stałe szerokości: `Size` 84, `Last Modified` 150, `Storage Class` 128, `Version ID` 170. Po `makeNSView` wywołać `sizeLastColumnToFit()`. W oknie 1160 pt z inspektorem żadna kolumna nie może być obcięta — także w trybie wersji.
- **Dlaczego:** sekcja 14.3 (c).

#### P2-4 · Status bar i inspektor — teksty liczników
- **Źle:**
  - `delete-unversioned.png`, `review/delmarker-0.png`: `1 of 5 selected — Zero kB · 5 items` dla folderu lub usuniętego obiektu.
  - `main-light.png`: `1 of 8 selected — 3 kB · 8 items` — liczba elementów podana dwa razy (`BrowserState.swift`, `statusText`).
  - `delete-versioned.png`: inspektor `Loaded 1 items` (`InspectorView.swift:571`).
- **Ma być:** `1 of 8 selected — 3 KB`; bez rozmiaru, gdy zaznaczenie nie ma rozmiaru (`1 of 5 selected`). Sufiks z liczbą tylko w widoku kolumn (`1 selected — 1.2 MB · images: 2,000+ items`). Poprawna liczba pojedyncza: `1 item`. Odmiany przez String Catalog.
- **Dlaczego:** sekcje 3.7 i 3.9.

#### P2-5 · Inspektor ▸ Metadata — etykiety łamią się na dwie linie, placeholdery powtarzają etykietę
- **Źle:** `review/meta-0.png`: `Content-⏎Disposition`, `Content-⏎Encoding`, `Content-⏎Language`. Kolumna etykiet ma sztywne 92 pt (`InspectorView.swift:112`). Placeholder pola = nazwa nagłówka (`:388`).
- **Ma być:** w zakładce Metadata etykieta **nad** polem (`.caption`, secondary), pole na pełną szerokość. Placeholdery jako przykłady wartości: `public, max-age=3600`, `attachment; filename="report.pdf"`, `gzip`, `en`, `Thu, 31 Dec 2026 23:59:59 GMT`. W zakładce Info szerokość kolumny etykiet liczona z najdłuższej etykiety (`Grid`), nie stała.
- **Dlaczego:** sekcja 14.3 — żadnych sztywnych wymiarów tekstu. Przy większym tekście będzie gorzej.

#### P2-6 · Inspektor — zakładki nic nie robią dla folderu, wielu elementów i braku zaznaczenia
- **Źle:** `big-sorted.png`, `columns-light.png`: dla folderu, bucketa i wielu elementów `Info / Metadata / Versions` są aktywne, ale każda pokazuje to samo (`InspectorView.swift:73–80`).
- **Ma być:** segmenty `Metadata` i `Versions` wyłączone, gdy zaznaczenie nie jest pojedynczym obiektem; inspektor wraca wtedy na `Info`.
- **Dlaczego:** kontrolka, która nic nie zmienia, wygląda na zepsutą.

#### P2-7 · Inspektor — `S3 URI` obcięte do nieczytelności
- **Źle:** `main-light.png`: `s3://ui…ter.webp`; `big-sorted.png`: `s3://ui…ig/logs/`. `CopyableValue` ma `lineLimit(1)` (`InspectorView.swift:129`).
- **Ma być:** dla `S3 URI` zawijanie do 3 linii (`lineLimit(3)`, łamanie po znakach), potem obcięcie w środku. `ETag` i `Version ID` zostają jednoliniowe. Przycisk kopiowania zawsze widoczny, gdy wiersz ma fokus klawiatury — nie tylko po najechaniu (`:138`).
- **Dlaczego:** pełny klucz to podstawowa informacja w S3.

#### P2-8 · Toolbar — stan `Show Versions` niewidoczny
- **Źle:** `versions-dark.png`, `review/delmarker-0.png`: przycisk `clock.arrow.circlepath` wygląda jak zwykła akcja mimo `.borderedProminent` + `.tint` (`MainWindow.swift:183–188`). Do tego pojawia się i znika, przesuwając resztę grupy.
- **Ma być:** stała pozycja toolbara jako `Toggle(isOn: $browser.showVersions)` ze stylem `.button` — systemowy stan wciśnięty. Etykieta `Show Versions`, tooltip `Show Versions (⇧⌘.)`. Wyłączona, gdy `!canShowVersions`. Sprawdzić ponownie po P1-1.
- **Dlaczego:** sekcja 3.3 — tryb zmienia znaczenie Delete, więc musi być widoczny także w toolbarze.

#### P2-9 · Toolbar i menu View — brak `Customize Toolbar…` i `Columns ▸`, widoczny duplikat `Open (⌘↓)`
- **Źle:** `.toolbar { MainToolbar }` bez identyfikatora (`MainWindow.swift:56`), pozycje bez `id`. W `Commands.swift` nie ma `Customize Toolbar…` ani podmenu `View ▸ Columns`. W menu File jest druga pozycja o tytule `Open (⌘↓)` (`Commands.swift:44`).
- **Ma być:** `.toolbar(id: "browser")` + `ToolbarItem(id:)` dla każdej pozycji, `ToolbarCommands()` w scenie. `View ▸ Columns ▸` z checkboxami `Size`, `Last Modified`, `Storage Class`, `Kind`, `ETag`, (`Version ID` w trybie wersji) — te same co menu nagłówka tabeli. ⌘↓ obsłużyć w `keyDown` tabeli (`BrowserTableView`, `ColumnNSTableView`) i usunąć drugą pozycję menu.
- **Dlaczego:** sekcje 3.3 i 11.1; pasek menu jest źródłem prawdy.

#### P2-10 · Toolbar — `Upload` ma ikonę „Share”
- **Źle:** `square.and.arrow.up` (`MainWindow.swift:189`) to na platformach Apple symbol udostępniania.
- **Ma być:** `Upload` = `arrow.up.to.line`, `Download` = `arrow.down.to.line` (makieta [M1] ma proste strzałki).
- **Dlaczego:** HIG — nie używać standardowych symboli w innym znaczeniu.

#### P2-11 · Settings — niespójne układy, obcięta zakładka Advanced
- **Źle:**
  - `settings-general-dark.png`: wiersz `Large operations:` zaczyna się 90 pt na lewo od pozostałych; popupy rozciągnięte na całą szerokość.
  - `settings-advanced.png`: inny styl formularza (grupowany, z przełącznikami) niż General i Transfers (kolumnowy, z checkboxami). Sztywna wysokość 560 pt obcina ostatni wiersz (`Forget Discovered Server Limitations` / `Reset All Warnings`) (`SettingsView.swift:279–280`).
  - W Advanced `Log requests` jest checkboxem obok przełączników; `Grant Access…` wygląda jak tekst, nie przycisk; pusta tabela Folder Access nie ma stanu pustego.
- **Ma być:** jeden styl we wszystkich zakładkach — kolumnowy `Form` z etykietami wyrównanymi do prawej i checkboxami. Popupy z `.fixedSize()`. Wiersz dużych operacji zawijany tak, by mieścił się w kolumnie kontrolek. Advanced: wysokość z treści, bez przewijania; `Folder Access` jako pierwsza grupa z nagłówkiem, pusta tabela z tekstem `No folders yet`; `Grant Access…` jako zwykły przycisk z menu.
- **Dlaczego:** sekcja 10 i makieta [M7]; HIG — okno ustawień dopasowuje rozmiar do zakładki i nie przewija jej.

#### P2-12 · Settings ▸ Transfers — checkboxy bez etykiet, wartości w etykietach stepperów
- **Źle:** `review/transfers-0.png`. `Limit upload speed:` to etykieta wiersza + pusty checkbox (`Toggle("")`, `SettingsView.swift:139, 146`). Steppery mają wartość w etykiecie: `Simultaneous transfers: 4 files`.
- **Ma być:** checkbox z własnym tytułem: `☐ Limit upload speed to [10] MB/s`, `☐ Limit download speed to [10] MB/s`. Steppery: etykieta `Simultaneous transfers:` + pole liczbowe 40 pt + stepper + `files`; analogicznie `Parts per large file:` … `parts`.
- **Dlaczego:** VoiceOver czyta dziś „checkbox, unchecked” bez nazwy; HIG — stepper stoi przy polu z wartością.

#### P2-13 · Teksty zaślepek w języku zespołu
- **Źle:**
  - `Updates arrive with Sparkle in a later build.` (`SettingsView.swift:78`, `settings-general-dark.png`)
  - `SSH tunnels (jump hosts, password, key or agent sign-in) arrive in the next build.` (`AccountsSettings.swift:316`) i `SSH tunnels arrive in the next build.` (`AddAccountSheet.swift:272`)
  - `… Empty and Delete needs the transfer engine (next build).` (`BrowserSheets.swift:228`)
  - tooltip `Cleaning up runs in Transfers (next build)…` (`BucketSettingsWindow.swift:100`)
- **Ma być:** zdania dla użytkownika, bez „build”, „Sparkle”, „engine”:
  - `Automatic updates aren’t available in this version yet.`
  - `SSH tunnels aren’t available in this version yet.`
  - `“x” isn’t empty. Delete its objects first, then delete the bucket.`
  - `Cleaning up isn’t available in this version yet. A lifecycle rule “Abort incomplete uploads” also removes them.`
- **Dlaczego:** zaślepki trafią do testerów; komunikat ma mówić, co użytkownik może zrobić.

#### P2-14 · Lifecycle ▸ `Save to Bucket…` — `Save` domyślny także wtedy, gdy reguły kasują dane
- **Źle:** `SaveSummarySheet` (`BucketSettingsWindow.swift:650–657`): `Save` zawsze ma `.defaultAction`.
- **Ma być:** gdy `deletes == true`: `Cancel` domyślny, `Save` bez skrótu domyślnego. Gdy żadna aktywna reguła nie usuwa danych — jak teraz.
- **Dlaczego:** zasada 4. Doprecyzowuję tym samym sekcję 8.1 (w specyfikacji było tylko `[Save] [Cancel]`).

#### P2-15 · Widok kolumn — stała szerokość kolumn, kolumna wersji bez zaznaczenia
- **Źle:** `ColumnBrowserView.swift:19` — `.frame(width: 240)` bez uchwytu zmiany szerokości. Kolumna wersji to `List` bez `selection` (`:341`), więc wersja nie steruje inspektorem ani skrótami.
- **Ma być:** uchwyt na separatorze (przeciąganie; dwuklik = dopasuj do najdłuższej nazwy; ⌥ = wszystkie kolumny), min. 160 pt. Kolumna wersji z zaznaczeniem połączonym z `browser.selection`, te same skróty co w liście (⌥⌘⌫).
- **Dlaczego:** sekcja 3.9.

#### P2-16 · Dostępność — brak obsługi Reduce Motion i Reduce Transparency
- **Źle:** w całym `Sources/BucketeerApp` nie ma `accessibilityReduceMotion` ani `accessibilityReduceTransparency`. Animacje bezwarunkowe: `ContentArea.swift:426–429` (wsuwanie pigułki), `ColumnBrowserView.swift:34` (przewijanie kolumn). `floatingPill` (`Components.swift:289–296`) zawsze używa szkła lub materiału.
- **Ma być:** przy Reduce Motion — bez `.transition(.move)` (samo `.opacity`) i bez animowanego `scrollTo`. Przy Reduce Transparency — pigułki z nieprzezroczystym tłem `Color(nsColor: .windowBackgroundColor)` i obwódką `separatorColor`. Pierścień postępu Transfers (`MainWindow.swift:243`) aktualizowany skokowo.
- **Dlaczego:** sekcje 14.4 i 17.4.

#### P2-17 · VoiceOver — brakujące etykiety, akcje i ogłoszenia
- **Źle:**
  - Pola liczbowe bez nazw: `TextField("", value:)` w `RuleEditorSheet.swift:133, 137, 164, 183, 225, 230, 233, 250`, `SettingsView.swift:63, 65, 140, 147`, `BucketSettingsWindow.swift:224`.
  - Brak akcji rotora na wierszach tabeli (Download, Rename, Delete, Get Info, Restore This Version).
  - Tylko dwa ogłoszenia (`BrowserState.swift:85`, `BrowserOperations.swift:483`). Brakuje: `Loaded 2,000 items, more available`, wyniku usunięcia jednego elementu, wyjścia z trybu wersji, błędu ładowania.
  - Podsumowanie reguły lifecycle nie jest ogłaszane po zmianie pola (`RuleEditorSheet.swift:267`).
  - Wiersz `Delete Marker` dostaje etykietę bez nazwy klucza (`ObjectTableView.swift:542–544`).
- **Ma być:** `.accessibilityLabel` na każdym polu (`Days until transition`, `Objects threshold`, `Upload limit in megabytes per second`…). `accessibilityCustomActions` w `NameCellView`. Ogłoszenia wg listy z 14.1, podsumowanie reguły z priorytetem „polite”.
- **Dlaczego:** sekcja 14.1; zasada 8.

#### P2-18 · Rozmiar tekstu — sztywne czcionki w komórkach AppKit
- **Źle:** `ObjectTableView.swift:495` (`.systemFont(ofSize: NSFont.systemFontSize)`), `:577–578`, `:636`; `ColumnBrowserView.swift:295` (`pointSize: 10`).
- **Ma być:** `NSFont.preferredFont(forTextStyle: .body)` (plakietki `.caption2`, kolumny mono — `.callout` z projektem monospaced), przeliczane po zmianie ustawienia systemowego. Ikona 16 pt skalowana z wysokością wiersza (`rowSizeStyle`).
- **Dlaczego:** sekcja 14.3 (a).

#### P2-19 · Sidebar — plakietka typu konta przyklejona do krawędzi, zbyt słaby kontrast
- **Źle:** `main-light.png`, `columns-light.png`: `MinIO` kończy się 1–2 pt od prawej krawędzi sidebara. Styl `.caption2` + `.tertiary` (`SidebarView.swift:149`) nie daje kontrastu 4,5:1.
- **Ma być:** 8 pt odstępu z prawej (wyrównanie do glifu `clock.arrow.circlepath` w wierszach), `.caption` + `.secondary`. Sprawdzić ponownie po P1-1.
- **Dlaczego:** sekcja 14.3.

### P3

- **P3-1 · Jednostki.** `3 kB` (`main-light.png`) — Finder pisze `3 KB`. Użyć `ByteCountFormatter` (`countStyle = .file`) albo poprawić wynik `ByteCountFormatStyle` (`Formatting.swift:6–8`). Bez `Zero kB` — `0 bytes` (zob. P2-4).
- **P3-2 · Kolory kolumn.** `Size` jest szare, `Last Modified` i `Storage Class` czarne (`ObjectTableView.swift:579–580`). Ma być jak w Finderze: wszystkie kolumny poza `Name` w `secondaryLabelColor`.
- **P3-3 · Wiersze wersji.** W `Name` jest data, w `Last Modified` ta sama data (`versions-dark.png`). W wierszach-dzieciach `Name` = `Version from <data>`, a przy `Version ID = null` dopisek `(null)`; kolumna `Last Modified` zostaje.
- **P3-4 · Kolejność w toolbarze.** Jest `Transfers · Inspector · Search`, ma być `Transfers · Search · Inspector` (3.3). Przełącznik inspektora umieścić w toolbarze kolumny inspektora, przy prawej krawędzi okna. Sprawdzić po P1-1.
- **P3-5 · Ikona banera sortowania.** `arrow.up.arrow.down` (`ContentArea.swift:324`) to ten sam glif co Transfers. Zmienić na `info.circle`.
- **P3-6 · Pasek ścieżki, segment konta.** Jest wyłączonym przyciskiem (`ContentArea.swift:285`), a kłódka w nim nie jest klikalna. Ma być: kłódka otwiera ten sam popover co w sidebarze, a nazwa konta otwiera menu z bucketami konta.
- **P3-7 · Menu Help.** Wszystkie pozycje wyłączone (`Commands.swift:271–277`). Do czasu powstania treści zostawić tylko działające; `Report an Issue…` może otwierać stronę zgłoszeń.
- **P3-8 · Edit Rule, drobiazgi.**
  - `Name:` z dwukropkiem obok `Prefix` / `Tags` / `Size` bez dwukropka — ujednolicić (bez dwukropków w siatce, `Name` jako etykieta pola).
  - Rozmiar w gołych bajtach — dodać popup jednostek `KB / MB / GB`.
  - Ostrzeżenie o nakładaniu bez nazwy reguły (`RuleEditorSheet.swift:83`) — ma być `Overlaps with rule “<name>” (same prefix).`
  - Podpowiedź `Type any storage class…` widoczna także przy odznaczonym `Move to` — pokazywać tylko, gdy przejście jest zaznaczone.
- **P3-9 · Settings ▸ Accounts, lista.** `.listStyle(.bordered)` z ostrymi rogami i `+ / −` luzem pod listą (`settings-accounts.png`). Ma być lista w zaokrąglonej ramce z paskiem `+ / −` przyklejonym do jej dolnej krawędzi (jak tabela metadanych w inspektorze). Pionowy separator nie powinien dochodzić do dołu okna.
- **P3-10 · Plakietki w tabeli.** `BadgeLabel` zapisuje `cgColor` w chwili ustawienia (`ObjectTableView.swift:647–648`) — po zmianie jasny/ciemny w locie zostają stare kolory. Przeliczać w `viewDidChangeEffectiveAppearance` / `updateLayer`.
- **P3-11 · Baner `very large number of items`.** Przycisk `Filter…` tylko zamyka baner (`ContentArea.swift:339`). Ma przenieść fokus do pola filtra (`browser.focusSearch?()`).
- **P3-12 · Drobne teksty.**
  - `Connected · 8 buckets` → `Connected — 8 buckets` (9.2).
  - Wiersz `Import from ~/.aws…` bez liczby znalezionych profili (`add-account.png`).
  - Sekcja `Encryption` z wierszem `Encryption` (`main-light.png`) — wiersz nazwać `Method`.
  - Pigułka `Deleted “README.md”  Undo` (`delete-versioned.png`) — `Undo` szare jak tekst wyłączony; ma być w kolorze akcentu, format `Deleted “README.md” — Undo`.
- **P3-13 · Inspektor, ikony.** Dla zaznaczonego folderu jest systemowa ikona folderu (`delete-unversioned.png`), dla bieżącego prefiksu — konturowy symbol `folder` (`big-sorted.png`). Ujednolicić: systemowa ikona folderu w obu przypadkach, `cylinder` tylko dla korzenia bucketa.
- **P3-14 · Bucket Settings ▸ General.** `review/bgeneral-0.png`: dwukropki w etykietach formularza grupowanego (styl grupowany ich nie używa); `S3 URI` przesunięte w lewo względem pozostałych wartości (miejsce na ukryty przycisk kopiowania); po otwarciu okna fokus z pierścieniem ląduje w combo `Storage Class` — okno powinno otwierać się bez fokusu w polu edycji.

---

## 3. Kontrole szczegółowe

| Obszar | Wynik | Uwagi |
|---|---|---|
| **Liquid Glass** | Nie do oceny | P1-1: build w trybie zgodności, zrzuty pokazują wygląd fallback; po samej zmianie znacznika SDK szkło toolbara działa, sidebar do wyjaśnienia. W kodzie jest dobrze: brak `NSVisualEffectView` i materiałów pod systemowymi paskami; jedyne własne szkło to `floatingPill` (`Components.swift:289`), dozwolone przez 17.3. Brakuje `GlassEffectContainer` dla dwóch pigułek naraz i reakcji na Reduce Transparency (P2-16). |
| Nieprzezroczyste tła pod toolbarem / sidebarem | OK w kodzie | `ColumnBrowserView.swift:37` (`controlBackgroundColor`) i banery (`accentColor.opacity(0.08)`, `ContentArea.swift:357`) to warstwa treści. Do sprawdzenia po P1-1: czy pasek ścieżki nie tworzy twardej krawędzi pod szklanym toolbarem. |
| **Grupowanie toolbara** | Częściowo | Grupy i `ToolbarSpacer(.fixed)` zgodne z 3.3 (potwierdzone na przestemplowanej kopii, `review/glass-list-0.png`). Pas toolbara przesunięty względem kolumn — P1-2. Do poprawy: P2-8, P2-9, P2-10, P3-4. |
| **Sidebar** | Dobrze | `.listStyle(.sidebar)`, sekcja = konto, glify stanu z etykietami, menu kontekstowe zgodne z 3.2, `+` na dole, filtr powyżej 20 bucketów. Uwagi: P2-19. Brak `Sign Out` (SSO) — do dodania razem z SSO. |
| **Tabela** | Dobrze, z uwagami | Naprzemienne wiersze, `rowSizeStyle = .default`, cyfry tabelaryczne, type-select, menu nagłówka, autosave kolumn. Uwagi: P2-3, P2-18, P3-1, P3-2, P3-3. `intercellSpacing = 6×2` (`ObjectTableView.swift:31`) — wrócić do wartości systemowych. |
| **Inspektor** | Częściowo | Segmenty, sekcje, combo klasy, `Revert / Apply` ze zdaniem kontekstu, alert przy opuszczeniu zmian. Uwagi: P2-5, P2-6, P2-7, P3-13. Brak edycji dla wielu zaznaczonych (4.4) — przyjmuję jako brak funkcji w tej iteracji, nie błąd UI. |
| **Arkusze** | Dobrze, z wyjątkami | `Cancel` = Esc i przycisk domyślny = Return w: Go to Path, New Bucket, Add Bucket by Name, Add Account, Upload Options, Edit Rule, Enable Versioning. Etykiety wyrównane do prawej w New Bucket (`review/newbucket-0.png`). Wyjątki: P1-4, P1-6, P1-7, P2-14. |
| **Potwierdzenia destrukcyjne** | Do poprawy | P1-6, P1-7, P1-8, P2-14. Dobrze: `Delete Bucket` wymaga przepisania nazwy i nie ma przycisku domyślnego; `Remove “x”?` dla konta ma poprawne role i teksty. |
| **Stany puste** | Dobrze | `ContentUnavailableView` wszędzie, teksty z 3.8 dosłownie. Uwaga: P2-1. Nie znalazłem stanu `No Buckets` z `New Bucket…` dla konta bez bucketów — do potwierdzenia przez inżyniera. |
| **Tryb ciemny** | Dobrze | `versions-dark.png`, `lifecycle-dark.png`, `settings-general-dark.png`: kolory semantyczne, plakietki czytelne. Uwagi: P3-10; w `lifecycle-dark.png` wyłączony `Revert` wygląda na aktywny obok `Save to Bucket…` — sprawdzić po P1-1. |
| **Settings** | Częściowo | Scena `Settings`, zakładki z ikonami, okno dopasowuje się do zakładki. Uwagi: P1-8, P2-11, P2-12, P2-13, P3-9. Brak opcji „konkretny bucket” w `New windows open:` — do dodania później. |
| **Pasek menu** | Prawie kompletny | Zgodne z 11.1: File, Edit, View, Go, Bucket, Window. Braki: `Customize Toolbar…`, `View ▸ Columns ▸` (P2-9), `Resume All Transfers` (zaślepka), działające Help (P3-7). Nadmiar: `Open (⌘↓)` (P2-9). `Get Info` (⌘I) otwiera inspektor, ale nie przenosi fokusu (11.1). |
| **Konflikty skrótów** | Brak konfliktów | ⌘⌫, ⌘↑, ⌘↓ oddają działanie polom tekstowym (`isEditingText()`). ⌘S: Apply w inspektorze i `Save to Bucket…` są w różnych oknach. ⌘1/⌘2, ⇧⌘., ⇧⌘D, ⌃⌥⌘1–4, ⌘/, ⌥⌘P, ⌥⌘I, ⇧⌘I, ⇧⌘R, ⌥⌘R, ⌘. — bez kolizji między sobą. |
| **VoiceOver** | Częściowo | Dobre: etykiety przycisków-ikon, glifów stanu, okruszków (`images, folder, level 4 of 4`), wierszy tabeli, kolumn (`…, column 3 of 4`), `Load more items`. Braki: P2-12, P2-17. Nie testowane na żywo. |
| **Rozmiar tekstu** | Do poprawy | SwiftUI używa stylów tekstu (`.callout`, `.caption`). Sztywne: komórki AppKit (P2-18), kolumna etykiet inspektora 92 pt (P2-5), wysokości pasków 26/24/22 pt (`ContentArea.swift:257, 389`; `ColumnBrowserView.swift:90`) — zamienić na `minHeight`. |
| **Reduce Motion / Transparency** | Brak | P2-16. |

---

## 4. Odstępstwa od specyfikacji, które akceptuję

Tych rzeczy proszę **nie cofać** — po obejrzeniu implementacji uznaję je za równie dobre albo lepsze. Specyfikację zaktualizuję.

1. **Ikona bucketa = SF Symbol `cylinder`** (sidebar, inspektor, stan `Select a Bucket`) zamiast własnego glifu wiadra z makiety.
2. **`Revert / Apply` w inspektorze pojawiają się dopiero po zmianie** (`ApplyBar`), zamiast być stale widoczne jako wyłączone (4.3).
3. **Combo `Storage Class` w inspektorze pokazuje surową nazwę API** (`STANDARD`) z czytelną nazwą w tooltipie i na liście podpowiedzi. Tabela i kolumny pokazują nazwę czytelną.
4. **Tagi w filtrze reguły jako wiersze `key = value`** z `Add Tag`, zamiast pola tokenów (8.2).
5. **Przycisk `Add Rule` zamiast `Done`** dla nowej reguły i tytuł arkusza `New Rule` / `Edit Rule`.
6. **`MinIO · localhost`** jako podtytuł konta na loopbacku w Settings ▸ Accounts (specyfikacja: `MinIO · Not Encrypted`). `Not Encrypted` zostaje dla hostów zdalnych i sieci prywatnej.
7. **Endpoint tylko do odczytu w zakładce `Account`, edytowalny w `Connection`** — obok zgody na HTTP i podglądu adresowania.
8. **Jawne `Revert / Save` w szczegółach konta** zamiast zapisu natychmiastowego.
9. **Widok kolumn na zestawie `NSTableView`** zamiast `NSBrowser`, ze stopką `N items` pod każdą kolumną (16 to dopuszczała).
10. **Tryb wersji jako spłaszczony konspekt w `NSTableView`** zamiast `NSOutlineView` — pod warunkiem, że zostają ←/→ i ⌥-klik (są).
11. **`Remove from Sidebar`** w menu kontekstowym bucketa dodanego ręcznie oraz **`Delete Version Permanently…`** w menu delete markera — obie pozycje są zgodne z duchem 11.3.
12. **Przełączana nazwa `Show Versions` / `Hide Versions`** w menu View, menu `More` i menu tła.
13. **Liczby w formacie regionu systemu** (`3.000`, `2.712 bytes`) przy angielskim UI — tak działa macOS, zgodne z 3.5.
14. **Pigułka `Deleted … Undo`** nad tabelą (17.3) — zostaje, z poprawkami z P3-12 i P2-16. Pigułka ładowania — tylko wg P2-2.
15. **Bucket Settings ▸ General jako formularz grupowany** z sekcją `Upload Defaults` (po poprawkach z P3-14).
16. **Symbole zakładek i stanów**: `gearshape`, `person.crop.circle`, `arrow.up.arrow.down`, `gearshape.2` w Settings; `calendar.badge.clock`, `clock.badge.xmark`, `hand.raised`, `wifi.exclamationmark` w stanach pustych.
