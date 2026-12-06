# Bucketeer — poprawki po przeglądzie UI nr 1

Data: 2026-12-06 · Dotyczy: `docs/design/ui-review-1.md` (8 × P1, 19 × P2, 14 × P3) oraz zgłoszeń inżyniera silnika transferów.
Zrzuty: `build/screenshots/fixes-1/` — `before-*` (build sprzed poprawek; `before-transfers-window`, `before-hostkey-light`, `before-big-loading` to wcześniejsze zrzuty z `build/screenshots/transfers|ssh|` bo hooki do tych ekranów nie istniały w starym buildzie), `after-*` (bieżący `build/Bucketeer.app`, sdk 27.2). Tylko okna Bucketeer (`screencapture -l`). Pliki `*-1.png` to arkusz/okno pomocnicze z tego samego uruchomienia.

Weryfikacja: `swift build` ✓, `swift test` ✓ (207 testów w 6 przebiegach, 0 błędów), `BUCKETEER_IT=1 swift test --filter SiloTransferIntegrationTests` ✓ (7/7, w tym nowy test limitu na loopbacku), `scripts/bundle-app.sh debug` ✓ (`vtool -show-build`: minos 15.0, sdk 27.2), aplikacja uruchamiana w sandboksie przeciw Silo (127.0.0.1:19000) przez hooki `BUCKETEER_DEBUG_*`. Klikania w UI nie było (brak uprawnienia Screen Recording/computer use) — przeciąganie uchwytów kolumn, VoiceOver, Reduce Motion/Transparency i ⌘Q sprawdzone tylko z kodu, nie na żywo.

Nowe hooki debug (do zrzutów): `BUCKETEER_DEBUG_HOSTKEY_SHEET=1`, `BUCKETEER_DEBUG_DIRTY_CLOSE=1`, `BUCKETEER_DEBUG_CONFLICT=1`, `BUCKETEER_DEBUG_INSPECTOR=hidden`, `BUCKETEER_DEBUG_TRANSFERS_WIDTH=<pt>` (opis w `App/BucketeerApp.swift` i `Transfers/TransferDebugHooks.swift`).

---

## P1

| ID | Status | Co zrobiono | Pliki | Zrzuty |
|---|---|---|---|---|
| P1-1 | **naprawione** | Stempel SDK w `scripts/bundle-app.sh` (vtool, sdk 27.2) — był już zrobiony; potwierdzone: szklane kapsuły toolbara, nowe kontrolki. **Pytanie projektanta o sidebar:** zbudowałem minimalną aplikację (sam `NavigationSplitView` + `List(.sidebar)`, bez `.safeAreaInset`, bez inspektora, ten sam stempel SDK) — na tym systemie (Darwin 27.3) też ma płaski sidebar na pełną wysokość z cienką linią. To zachowanie systemu, nie nasz kod; `.safeAreaInset` z paskiem `+` nie jest przyczyną. Nic nie zmieniałem. | `scripts/bundle-app.sh` (bez zmian w tej rundzie) | `after-main-light`, `after-main-dark` |
| P1-2 | **naprawione** | Pas toolbara pokrywa się z kolumną po obu stronach — w liście, kolumnach, z inspektorem i bez (`after-main-noinspector-light`). Bez żadnych `padding`/`offset` w toolbarze. Etykieta typu konta w sidebarze: `.padding(.trailing, 8)`. | `Browser/SidebarView.swift` | `before-main-light` → `after-main-light`, `after-main-noinspector-light`, `after-columns-light` |
| P1-3 | **naprawione** | `TabView` zastąpiony `Picker(.segmented)` w toolbarze; tytuł `<bucket> — Bucket Settings` widoczny. Uwaga: w `.principal` tytuł obcinał się do `ui-demo — Bucke…`, więc picker jest w `.primaryAction` (po prawej). Każda zakładka zachowuje własne przewijanie. | `BucketSettings/BucketSettingsWindow.swift` | `before-bsettings-*` → `after-bsettings-general`, `after-bsettings-lifecycle-dark` |
| P1-4 | **częściowo** | Zdanie podsumowania przeniesione **poza** `ScrollView`, przypięte nad stopką — zawsze widoczne. Min. wysokość okna 560 pt, domyślny rozmiar 760×680. Częściowo: w oknie o wysokości minimalnej (system odtwarza zapamiętaną ramkę 720×612) sekcja `Noncurrent versions` nadal wymaga przewinięcia — arkusz nie może być wyższy od okna. | `BucketSettings/RuleEditorSheet.swift`, `App/BucketeerApp.swift` | `before-rule-editor-1` → `after-rule-editor` |
| P1-5 | **naprawione** | `UnsavedChangesGuard` staje przed delegatem okna SwiftUI (przekazuje mu resztę wywołań): `windowShouldClose` → arkusz `NSAlert` `Save… / Don’t Save / Cancel`. `Save…` idzie tą samą drogą co `Save to Bucket…` (kontrola konfliktu + podsumowanie), po zapisie okno się zamyka. ⌘Q: `applicationShouldTerminate` przekierowuje do tego samego arkusza i wznawia zamykanie po decyzji. | `BucketSettings/UnsavedChangesGuard.swift` (nowy), `BucketSettingsWindow.swift`, `LifecycleModel.swift`, `App/BucketeerApp.swift` | `after-unsaved-close` |
| P1-6 | **naprawione** | Kolejność `[Review Changes] [Overwrite] [Cancel]`; `Review Changes` = `.defaultAction`, `Overwrite` = `.destructive`, `Cancel` = `.cancel`. | `BucketSettingsWindow.swift` | `after-lifecycle-conflict` |
| P1-7 | **naprawione** (bez NSAlert) | W wariancie nieodwracalnym `Cancel` jest domyślny (Return) i reaguje na Esc, `Delete` ma czerwony tekst. Arkusz zostaje własny (a nie `NSAlert`), bo czeka na policzenie obiektów do tytułu `Delete 1 folder and 10 objects…`; wygląd i klawisze jak w alercie krytycznym. | `Browser/BrowserSheets.swift` | `before-delete-folder-light` → `after-delete-folder-light` |
| P1-8 | **naprawione** | Usunięty checkbox i klucz `largeOperationWarning` (ustawienia, `AppSettings`, `ItemCounter`, mapowanie na silnik — próg jest zawsze aktywny). Wiersz `Warn above [10,000] objects or [100] GB`. Test mapowania zaktualizowany. | `Settings/SettingsView.swift`, `Model/AppSettings.swift`, `Browser/ItemCounter.swift`, `Transfers/EngineTransferService.swift`, `Tests/BucketeerAppTests/TransferUITests.swift` | `before-settings-general` → `after-settings-general`, `after-settings-general-dark` |

## P2

| ID | Status | Co zrobiono | Pliki | Zrzuty |
|---|---|---|---|---|
| P2-1 | **naprawione** | Stopka `Revert / Save to Bucket…` w `.safeAreaInset(edge: .bottom)`; pusty stan wyśrodkowany w pozostałym obszarze. | `BucketSettingsWindow.swift` | `before-bsettings-lifecycle` → `after-bsettings-lifecycle` |
| P2-2 | **naprawione** | Pigułka ładowania tylko przy ukrytym status barze; przy widocznym postęp i stop są tylko w status barze. | `Browser/ContentArea.swift` | `before-big-loading` → `after-big-loading` |
| P2-3 | **naprawione** | `.firstColumnOnlyAutoresizingStyle`, `Name` min. 180; `Size` 84, `Last Modified` 150, `Storage Class` 128, `Version ID` 170; nowa nazwa autosave (`ObjectTable.v2`) i dopasowanie `Name` do dostępnej szerokości przy każdej zmianie ramki / pokazaniu kolumny (także po odtworzeniu układu z szerszego okna). `intercellSpacing` wrócił do systemowego. W oknie 1408 pt z inspektorem i w trybie wersji nic nie jest obcięte. | `Browser/ObjectTableView.swift` | `before-main-light`, `before-versions-dark` → `after-main-light`, `after-versions-dark` |
| P2-4 | **naprawione** | `1 of 8 selected — 3 KB`; bez rozmiaru, gdy zaznaczenie go nie ma; sufiks z liczbą tylko w kolumnach (`1 selected — 1.2 MB · images: 2,000+ items`); `1 item` / `N items` przez `Format.items` (inspektor, status bar). | `Browser/BrowserState.swift`, `Model/Formatting.swift`, `Inspector/InspectorView.swift` | `after-main-light`, `after-columns-dark` |
| P2-5 | **naprawione** | Metadata: etykieta (`.caption`, secondary) nad polem na pełną szerokość, placeholdery z przykładowymi wartościami. Info: szerokość kolumny etykiet z najdłuższej etykiety (PreferenceKey), nie 92 pt. | `Inspector/InspectorView.swift` | `before-metadata-light` → `after-metadata-light` |
| P2-6 | **naprawione** | `Metadata` i `Versions` wyłączone (`selectionDisabled`), gdy zaznaczenie nie jest pojedynczym obiektem; inspektor pokazuje wtedy `Info`. | `Inspector/InspectorView.swift` | `after-columns-light`, `after-columns-dark` |
| P2-7 | **naprawione** | `S3 URI` zawija się do 3 linii z łamaniem po znakach; `ETag`/`Version ID` jednoliniowe. Przycisk kopiowania widoczny po najechaniu **i** przy fokusie klawiatury. W wariancie zawijanym kopiowanie przez przycisk lub menu kontekstowe (zaznaczanie tekstu wyłączone, żeby nie kopiować znaków łamania). | `Inspector/InspectorView.swift` | `after-main-dark`, `after-versions-dark` |
| P2-8 | **naprawione** | Stała pozycja `Toggle(.button)` `Show Versions` (systemowy stan wciśnięty), tooltip `Show/Hide Versions (⇧⌘.)`, wyłączona gdy `!canShowVersions`. | `Browser/MainWindow.swift` | `after-versions-dark` (wciśnięta), `after-main-light` (wyłączona) |
| P2-9 | **naprawione** | `.toolbar(id: "browser")` + `ToolbarItem(id:)`, `ToolbarCommands()` (`View ▸ Customize Toolbar…`), `View ▸ Columns ▸` z checkboxami wspólnymi z menu nagłówka (stan w `BrowserState.hiddenColumns`, pamiętany), ⌘↓ obsłużone w `keyDown` obu tabel, pozycja `Open (⌘↓)` usunięta. | `MainWindow.swift`, `App/Commands.swift`, `ObjectTableView.swift`, `ColumnBrowserView.swift`, `BrowserState.swift` | `after-main-light` |
| P2-10 | **naprawione** | `Upload` = `arrow.up.to.line`, `Download` = `arrow.down.to.line`. | `MainWindow.swift` | `after-main-light` |
| P2-11 | **naprawione** | Wszystkie zakładki w tym samym kolumnowym `Form` z checkboxami; popupy `.fixedSize()`; wiersz dużych operacji w kolumnie kontrolek (pola w nakładce — `Form` wyrównuje pierwsze pole tekstowe wiersza do kolumny, co przesuwało cały wiersz). Advanced: wysokość z treści, `Folder Access` jako pierwsza grupa, pusta tabela `No folders yet`, `Grant Access…` jako zwykły przycisk z menu. | `Settings/SettingsView.swift` | `before-settings-*` → `after-settings-general`, `-advanced`, `-transfers` |
| P2-12 | **naprawione** | `☐ Limit upload speed to [10] MB/s`, `☐ Limit download speed to [10] MB/s` (checkbox niesie tytuł). Steppery: etykieta + pole 40 pt + stepper + `files`/`parts`. | `Settings/SettingsView.swift` | `before-settings-transfers` → `after-settings-transfers` |
| P2-13 | **naprawione** | `Automatic updates aren’t available in this version yet.`; `“x” isn’t empty. Delete its objects first, then delete the bucket.`; tooltip `Cleaning up isn’t available in this version yet…`. Teksty o tunelach SSH zniknęły wcześniej razem z wdrożeniem tuneli. | `SettingsView.swift`, `BrowserSheets.swift`, `BucketSettingsWindow.swift` | `after-settings-general` |
| P2-14 | **naprawione** | Gdy reguły kasują dane: `Cancel` domyślny (Return), Esc = Cancel, `Save` bez skrótu. | `BucketSettingsWindow.swift` | — (arkusz po `Save to Bucket…`, bez zrzutu) |
| P2-15 | **naprawione (niesprawdzone myszą)** | Uchwyt na separatorze kolumn: przeciąganie (min. 160 pt), dwuklik = dopasuj do najdłuższej nazwy, ⌥ = wszystkie kolumny. Kolumna wersji z zaznaczeniem połączonym z `browser.selection` (inspektor, ⌥⌘⌫ działają na wersji). | `Browser/ColumnBrowserView.swift`, `BrowserState.swift` | `after-columns-dark` |
| P2-16 | **naprawione (z kodu)** | Reduce Motion: pigułka tylko `.opacity`, przewijanie kolumn bez animacji, pierścień Transfers skokowo. Reduce Transparency: pigułki z tłem `windowBackgroundColor` i obwódką `separatorColor`. | `ContentArea.swift`, `ColumnBrowserView.swift`, `Components/Components.swift`, `Transfers/TransferViews.swift` | — |
| P2-17 | **naprawione (z kodu)** | Etykiety wszystkich pól liczbowych (reguła, Settings, Versioning); akcje rotora na wierszach (`Download`, `Rename`, `Delete`, `Get Info`, `Restore This Version`); ogłoszenia: `Loaded N items, more available`, `Loaded all N items`, wynik usunięcia (także 1 element), wyjście z trybu wersji, błąd ładowania; podsumowanie reguły ogłaszane z niskim priorytetem; wiersz delete markera z nazwą klucza. | `RuleEditorSheet.swift`, `SettingsView.swift`, `BucketSettingsWindow.swift`, `ObjectTableView.swift`, `Model/Listing.swift`, `BrowserState.swift`, `BrowserOperations.swift` | — |
| P2-18 | **częściowo** | Komórki AppKit używają `NSFont.preferredFont(forTextStyle:)` (`.body`, mono `.callout`, plakietki `.caption2`), szewron kolumn ze stylu tekstu. Brakuje: ikona 16 pt nie skaluje się z wysokością wiersza i nie ma nasłuchu zmiany rozmiaru tekstu (czcionki odświeżają się przy przeładowaniu tabeli). | `ObjectTableView.swift`, `ColumnBrowserView.swift` | `after-main-light` |
| P2-19 | **naprawione** | Etykieta typu konta: `.caption` + `.secondary`, 8 pt od krawędzi. | `SidebarView.swift` | `after-main-light`, `after-main-dark` |

## P3

| ID | Status | Co zrobiono | Pliki |
|---|---|---|---|
| P3-1 | **naprawione** | `ByteCountFormatter` (`.file`, bez „Zero”): `3 KB`, `0 bytes`. | `Model/Formatting.swift` |
| P3-2 | **naprawione** | Wszystkie kolumny poza `Name` w `secondaryLabelColor`. | `ObjectTableView.swift` |
| P3-3 | **naprawione** | Wiersze-dzieci `Version from <data>`, przy `null` dopisek `(null)`. | `ObjectTableView.swift` |
| P3-4 | **częściowo** | Przełącznik inspektora przeniesiony do toolbara kolumny inspektora (gdy inspektor jest ukryty — na końcu toolbara treści, za Transfers). Pole szukania zostaje ostatnie: system zawsze stawia `.searchable(placement: .toolbar)` przy prawej krawędzi, a próba ze `ToolbarSpacer` tego nie zmieniła. Kolejność to więc `Transfers · Inspector · Search`. | `MainWindow.swift` |
| P3-5 | **naprawione** | Baner sortowania: `info.circle`. | `ContentArea.swift` |
| P3-6 | **naprawione** | Kłódka w pasku ścieżki otwiera ten sam popover co w sidebarze; nazwa konta otwiera menu z bucketami. | `ContentArea.swift`, `SidebarView.swift` |
| P3-7 | **naprawione** | Wyłączone pozycje Help usunięte (zostaje systemowe pole wyszukiwania). `Report an Issue…` wróci, gdy projekt będzie miał stronę zgłoszeń — nie wymyślałem adresu. | `App/Commands.swift` |
| P3-8 | **naprawione** | `Name` bez dwukropka; popup `KB / MB / GB` dla rozmiaru; `Overlaps with rule “<name>” (same prefix).`; podpowiedź o klasach tylko przy zaznaczonym `Move to`. | `RuleEditorSheet.swift`, `BucketSettingsWindow.swift` |
| P3-9 | **naprawione** | Lista kont w zaokrąglonej ramce z paskiem `+ / −` przyklejonym do dolnej krawędzi; bez pionowego separatora do dołu okna. | `Settings/AccountsSettings.swift` |
| P3-10 | **naprawione** | `BadgeLabel` przelicza kolory warstwy w `viewDidChangeEffectiveAppearance`. | `ObjectTableView.swift` |
| P3-11 | **naprawione** | `Filter…` zamyka baner i przenosi fokus do pola filtra. | `ContentArea.swift` |
| P3-12 | **naprawione** (3 z 4) | `Connected — 8 buckets`; wiersz `Encryption` → `Method`; pigułka `Deleted “README.md” — Undo` z `Undo` w kolorze akcentu. Liczba profili przy `Import from ~/.aws…` jest już pokazywana, gdy aplikacja ma dostęp do `~/.aws` (sandbox) — bez zmian. | `AccountsSettings.swift`, `InspectorView.swift`, `ContentArea.swift` |
| P3-13 | **naprawione** | Systemowa ikona folderu także dla bieżącego prefiksu; `cylinder` tylko dla korzenia bucketa. | `InspectorView.swift` |
| P3-14 | **częściowo** | Dwukropki usunięte z sekcji ogólnej, `S3 URI` wyrównane z innymi wartościami (zwykły zaznaczalny tekst), okno otwiera się bez fokusu w polu. Sekcja `Upload Defaults` używa wspólnego `UploadOptionsForm` (też w arkuszu uploadu) i ma jeszcze dwukropki. | `BucketSettingsWindow.swift` |

Z tabeli kontroli (sekcja 3 przeglądu): `intercellSpacing` systemowe; sztywne wysokości pasków (`26/24/22`) zamienione na `minHeight`.

## Zgłoszenia z integracji transferów

| Temat | Status | Co zrobiono | Pliki |
|---|---|---|---|
| (a) Limit uploadu przekraczany (~4 MB/s przy limicie 1–2 MB/s) | **naprawione** | Wstrzymywanie zadania (`suspend`) nie zatrzymywało bajtów już oddanych do gniazda. Upload z limitem idzie teraz przez `uploadTask(withStreamedRequest:)`: `UploadBodyPump` czyta plik w kawałkach 32 KB i oddaje je do strumienia dopiero po „zapłaceniu” w `TokenBucket` — limit dotyczy bajtów faktycznie wysyłanych. `Content-Length` ustawiany jawnie. Bez limitu ścieżka bez zmian. W aplikacji: 2 MB/s przy limicie 2 MB/s (`after-transfers-window`). | `Sources/BucketeerTransfer/TransferSession.swift` |
| (b) Postęp > rzeczywistość („52.4 MB of 52.4 MB” przy części 5 z 7) | **naprawione** | Bajty „w locie” są tymczasowe: slot z pojemnością (rozmiar części/obiektu) liczy się najwyżej w 90 %, więc część jest pełna dopiero po potwierdzeniu przez serwer. Po potwierdzeniu bajty tymczasowe są zamieniane na zatwierdzony rozmiar w jednym kroku aktora (bez spadku i bez podwójnego liczenia); `transferredBytes` przycinane do `totalBytes`. | `TransferEngine.swift` (`InFlightBoard`), `TransferEngine+Items.swift` |
| Testy | **dodane** | `inFlightBytesAreProvisionalUntilCommitted`, `uploadBodyPumpIsPacedByTheLimit`, `limitedUploadStreamsTheBodyAtTheLimit` (fake S3 — stara ścieżka przechodziła tu bez żadnego dławienia), integracyjny `uploadLimitHoldsOnLoopbackAndProgressWaitsForAcknowledgement` (Silo, 12 MiB przy 2 MiB/s: ~1,9 MiB/s, postęp nigdy nie osiąga całości przed zakończeniem). | `Tests/BucketeerTransferTests/TransferEngineTests.swift`, `SiloTransferIntegrationTests.swift` |
| Czerwona ramka arkusza „host key changed” widoczna częściowo | **naprawione** | Własna ramka usunięta (obcinały ją zaokrąglone rogi arkusza). Styl alertu krytycznego wg HIG: symbol ostrzeżenia, zwykłe tło arkusza, odciski w czerwonawej ramce z obwódką; `Stay Disconnected` domyślny, Esc = zostań rozłączony. | `Accounts/SSHPrompts.swift` | 
| Ucinanie podtytułu okna Transfers w wąskich szerokościach | **naprawione** | Podtytuł krótki (`1 active, 1 failed`, `2 paused` — prędkość jest w wierszach i popoverze), minimalna szerokość 640 pt (mieści tytuł, filtr, `Pause All`, `More` bez chowania do »). Stopka: `History is kept…` pokazywane tylko, gdy mieści się w całości. | `Transfers/TransfersWindow.swift` |

Zrzuty: `before-hostkey-light` → `after-hostkey-light-1`, `after-hostkey-dark-1`; `before-transfers-window` → `after-transfers-window`, `after-transfers-minwidth-dark`.

## Zaakceptowane odstępstwa — zachowane

Wszystkie 16 pozycji z sekcji 4 przeglądu zostały bez zmian (ikona `cylinder`, `ApplyBar` dopiero po zmianie, surowa nazwa klasy w combo, tagi jako wiersze, `Add Rule` / `New Rule`, `MinIO · localhost`, endpoint tylko do odczytu w `Account`, `Revert / Save` w koncie, kolumny na `NSTableView`, spłaszczony konspekt wersji, `Remove from Sidebar` / `Delete Version Permanently…`, przełączana nazwa `Show/Hide Versions` w menu, liczby w formacie regionu, pigułka `Deleted … Undo`, formularz grupowany w Bucket Settings ▸ General, symbole zakładek i stanów).

## Do decyzji projektanta

1. **Sidebar nie jest pływającym panelem** — to wygląd systemu na tej wersji macOS (potwierdzone na minimalnej aplikacji), nie błąd w `SidebarView`.
2. **Bucket Settings**: zakładki po prawej (`.primaryAction`), bo wyśrodkowane obcinały tytuł.
3. **Settings ▸ General, duże operacje**: pola są w nakładce, żeby wiersz trzymał się kolumny kontrolek — działa, ale to obejście zachowania `Form`.
4. **Okno Transfers**: podtytuł bez prędkości i min. szerokość 640 pt.
