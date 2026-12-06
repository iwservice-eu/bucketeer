# Bucketeer — poprawki po przeglądzie UI nr 2

Data: 2026-12-06 · Dotyczy: `docs/design/ui-review-2.md` (3 × P1, 7 × P2, 14 × P3).
Zrzuty: `build/screenshots/fixes-2/` — `before-*` (build sprzed poprawek, binarka z 13:58), `after-*` (bieżący `build/Bucketeer.app`). Tylko okna Bucketeer (`screencapture -l <id okna>`). Sufiks `-1`/`-2` = arkusz lub okno pomocnicze z tego samego uruchomienia; `-0` = okno główne.

Weryfikacja: `swift build` ✓, `swift test` ✓ (208 testów w 6 przebiegach, 0 błędów; 2 nowe asercje i 1 nowy test w `TransferUITests`), `scripts/bundle-app.sh debug` ✓ (z ikoną), aplikacja w sandboksie (`open --env BUCKETEER_DEV_SECRETS=1`) przeciw Silo (127.0.0.1:19000) i środowisku SSH (`docker compose --profile ssh up -d`: 127.0.0.1:12222 → ssh-inner → silo:9000), sterowana hookami `BUCKETEER_DEBUG_*`. Pełna ścieżka przez tunel działa: arkusz pierwszego połączenia dla obu hostów, `SSH 1`, `SSH 2`, `S3: 10 buckets at silo:9000`, dodanie konta, zakładka `SSH Tunnel` w Settings (`Connected via 127.0.0.1 +1`).

Nie klikałem w UI (brak możliwości) — przejście ręczne z sekcji 6 przeglądu nadal czeka na człowieka. Klawisze alertu konfliktu (Return / Esc → `Cancel`) sprawdzone na tej samej konfiguracji `NSAlert` w osobnym programie testowym z wstrzykniętymi zdarzeniami klawiatury, nie w samej aplikacji.

Skutki uboczne uruchomień (dane testowe, nie kod): w aplikacji jest teraz drugie konto `Silo via SSH` (tunel przez kontenery SSH) — potrzebne do zrzutów N3-3/N3-4/N3-6; w buckecie `ui-demo` na Silo jest obiekt `fixes2-upload.bin` (24 MB zer, po teście pierścienia postępu), a w historii Transfers dwa ukończone wpisy uploadu.

Nowe hooki debug: `"tickTunnelAfter": <s>` i `"moreOptions": true` w `BUCKETEER_DEBUG_ADD_ACCOUNT_JSON` (zaznaczenie checkboxa tunelu po czasie / rozwinięta grupa), `BUCKETEER_DEBUG_HOSTKEY_SHEET=details` (arkusz klucza, po 3 s `Show Details`), `BUCKETEER_DEBUG_SETTINGS_ACCOUNT=<nazwa>` (zaznaczone konto w Settings ▸ Accounts).

---

## P1

| ID | Status | Co zrobiono | Pliki | Zrzuty |
|---|---|---|---|---|
| N1-1 | **naprawione** | (1) Po zaznaczeniu `Connect through SSH tunnel`, po `+` i po zmianie zaznaczenia w tabeli formularz przewija się (`ScrollViewReader`, `scrollTo` kotwicy na ostatnim wierszu pól hosta, `anchor: .bottom`; bez animacji przy Reduce Motion) i fokus trafia do `SSH Host`. Tworzenie pierwszego hosta przeniesione z settera checkboxa do `onChange`, więc działa też, gdy tunel włączy kod. (2) `Session Token`, `Default Bucket` i — przy endpoincie HTTP — `Certificate` są w zwiniętej grupie `More Options` dla wszystkich typów kont. Zamiast `DisclosureGroup` (w `Form` gubiła kolumnę etykiet — pola rozjeżdżały się, widać na wcześniejszej próbie) jest wiersz z szewronem w kolumnie kontrolek, a pola są zwykłymi wierszami formularza. (3) `.scrollIndicators(.visible)` nie wystarczyło — macOS i tak chowa nakładkowy pasek; przy tunelu `ScrollView` dostaje stały pasek (styl legacy, `PersistentScroller`) i 16 pt odstępu od niego. Po teście (lista etapów pod formularzem) formularz ma 450 zamiast 520 pt, żeby arkusz mieścił się w oknie 680 pt (wcześniej stopka wychodziła poza okno). | `Accounts/AddAccountSheet.swift`, `Accounts/SSHTunnelEditor.swift`, `Accounts/SSHDebugHooks.swift`, `Components/Components.swift` | `before-addaccount-ssh-1` → `after-addaccount-ssh-1` (stan po zaznaczeniu checkboxa: przewinięte, fokus w `SSH Host`), `after-addaccount-moreoptions-dark-1` |
| N1-2 | **naprawione** | Alert jako `NSAlert` (arkusz): tytuł `The lifecycle rules of “<bucket>” changed on the server.`, tekst z przeglądu, przyciski `Cancel` · `Reload from Server` · `Overwrite` (`hasDestructiveAction`). `Cancel` odpowiada na Return i Esc (NSAlert daje przyciskowi „Cancel” tylko Esc — Return ustawiony jawnie, Esc obsłużony lokalnym monitorem klawiatury na czas arkusza; helper `SafeDefaultAlert`). Pozostałe dwa przyciski bez skrótów. `Reload from Server` = przeładowanie i odrzucenie szkicu, `Overwrite` = arkusz podsumowania zapisu (jak wcześniej). | `BucketSettings/BucketSettingsWindow.swift`, `Components/Components.swift` | `before-lifecycle-conflict-2` → `after-lifecycle-conflict-2` |
| N1-3 | **naprawione (wpięcie)** | `scripts/bundle-app.sh`: kopiuje `Resources/AppIcon/AppIcon.icns` do `Contents/Resources/AppIcon.icns` i ustawia `CFBundleIconFile`/`CFBundleIconName = AppIcon`; gdy jest `AppIcon.icon`, kompiluje go `actool` (polecenie z 18.5 specyfikacji) do `Assets.car` — `.icns` w paczce zostaje projektanta, nie wygenerowany przez `actool`. Gdy pliku nie ma lub `actool` zawiedzie — ostrzeżenie i paczka bez ikony / bez `Assets.car` (log: `build/actool.log`). **Odstępstwo od 18.5:** skrypt nie kończy się błędem przy braku ikony (decyzja zespołu — build ma działać także bez zasobów projektanta). Ikony nie tworzyłem. Sprawdzone: render ikony paczki przez `NSWorkspace.icon(forFile:)` po `lsregister -f` pokazuje nową ikonę. Docka / ⌘Tab nie fotografowałem (tylko okna Bucketeer); arkusze alertów na tym systemie nie pokazują ikony aplikacji. | `scripts/bundle-app.sh` | `after-app-icon-finder` |

## P2

| ID | Status | Co zrobiono | Pliki | Zrzuty |
|---|---|---|---|---|
| N2-1 | **naprawione** | Przyczyna nie była w braku `setContentSize`: `fittingSize` hosta mierzył `Grid` z zawijanym tekstem ~30 pt za nisko (270 zamiast 300 pt) i SwiftUI ściskało padding. Jeden wspólny `SheetSizing.host` dla `SheetPresenter` (SSH: pierwsze połączenie, zmieniony klucz, passphrase) i `SheetHost` (transfery): treść `fixedSize(vertical:)` raportuje swoją wysokość (`onGeometryChange`), a okno arkusza dopasowuje się — na starcie i przy zmianie (`Show Details`), górna krawędź zostaje, bez animacji przy Reduce Motion. Równe 20 pt z każdej strony; odciski w 2 liniach zamiast 3. Arkusz passphrase — ten sam kod, bez zrzutu (brak klucza z hasłem w środowisku testowym). | `Accounts/SSHPrompts.swift`, `Transfers/TransferPrompts.swift`, `App/BucketeerApp.swift` | `before-hostkey-1` → `after-hostkey-1`, `after-hostkey-dark-1`, `after-hostkey-details-1`, `after-ssh-firstconnect-2` |
| N2-2 | **naprawione** | Gdy widać listę etapów, stopka pokazuje tylko ikonę i `Connected` / `Connection failed`, bez drugiego `Show Details`. Bez tunelu — jak wcześniej. | `Accounts/AddAccountSheet.swift` | `before-ssh-test-fail-1` → `after-ssh-test-fail-1`, `after-ssh-test-success-1` |
| N2-3 | **naprawione** | Przy postępie glif `.system(size: 10, weight: .semibold)` w środku pierścienia (ok. 4 pt odstępu), bez postępu normalny rozmiar; zmiana rozmiaru bez animacji. | `Transfers/TransferViews.swift` | `before-toolbar-ring-zoom` → `after-toolbar-ring-zoom` (`*-toolbar-uploading-0` — całe okno) |
| N2-4 | **naprawione** | `Replace` ma `hasDestructiveAction`, gdy `conflict.isRemote && versioned != true`. `Keep Both` domyślny, `Stop` pod Esc — bez zmian. | `Transfers/TransferPrompts.swift` | — (arkusz wymaga konfliktu w trakcie zadania; bez zrzutu) |
| N2-5 | **naprawione** | Teksty dosłownie z przeglądu (folder poniżej progu, duża operacja — rename i move); pojedynczy obiekt w arkuszu dużej operacji: `S3 renames by copying the object and deleting the original.` Ikona: `folder` w kolorze secondary zamiast `questionmark.circle`; wariant nieodwracalny bez zmian (trójkąt). | `Browser/ItemCounter.swift`, `Transfers/TransferPresentation.swift`, `Browser/BrowserSheets.swift`, test w `TransferUITests` | `before-rename-folder-1` → `after-rename-folder-1` |
| N2-6 | **naprawione** | `UploadOptionsForm(style: .columns / .grouped)`. W Bucket Settings ▸ General: etykiety bez dwukropków, `Storage Class` i `Encryption` (`LabeledContent`, `.labelsHidden().fixedSize()`) przy prawej krawędzi. Arkusze `Upload with Options` / `Change Upload Options` i zakładka Uploads w Settings — jak wcześniej. | `Browser/BrowserSheets.swift`, `BucketSettings/BucketSettingsWindow.swift` | `before-bsettings-general-1` → `after-bsettings-general-1` |
| N2-7 | **naprawione** | `Resume All` w banerze bez `.defaultAction`, wyróżniony `.borderedProminent`; pozycja `Window ▸ Resume All Transfers` zostaje. | `Transfers/TransferViews.swift` | `before-transfers-interrupted-1` → `after-transfers-interrupted-1` |

## P3

| ID | Status | Co zrobiono | Pliki |
|---|---|---|---|
| N3-1 | **naprawione** | Ukończona zmiana nazwy: `Renamed to “<nowa nazwa>”` (test jednostkowy). | `Transfers/TransferPresentation.swift`, `Tests/BucketeerAppTests/TransferUITests.swift` |
| N3-2 | **naprawione** | `.secondary` tylko na tekście; `Change…` w kolorze akcentu. | `Transfers/TransferPrompts.swift` |
| N3-3 | **naprawione** | Odcisk monospace w pierwszej linii (bez łamania), `Trusted 6 Dec 2026` pod spodem (`.caption`, secondary), `Forget` wyrównany do pierwszej linii. Zrzut: `after-settings-ssh-tab-1`. | `Accounts/SSHTunnelEditor.swift` |
| N3-4 | **naprawione** | Bez etykiety `Test:` (`LabeledContent("")`). Zrzut: `after-settings-ssh-tab-1`. | `Settings/AccountsSettings.swift` |
| N3-5 | **naprawione** | `Drag to reorder` od dwóch hostów (`after-addaccount-ssh-1` — brak, `after-settings-ssh-tab-1` — jest). | `Accounts/SSHTunnelEditor.swift` |
| N3-6 | **naprawione** | Na ekranie 1× nie sprawdzałem (brak takiego ekranu) — przyjąłem wariant zapasowy: w sidebarze `network` bez plakietki; w `Status:` w Settings i w arkuszu pierwszego połączenia symbol z tarczą zostaje. | `Browser/SidebarView.swift` (`before-` / `after-sidebar-tunnel-glyph`) |
| N3-7 | **naprawione** | „Ukończono z błędami”: `.orange`. | `Transfers/TransferViews.swift` |
| N3-8 | **naprawione** | Znaki zerowej szerokości tylko po `/ - . _`; segment dłuższy niż linia nadal łamie się po znakach (zawijanie słów). Kopiowany tekst bez nich (test jednostkowy). `s3://ui-demo/` / `README.md`. | `Inspector/InspectorView.swift` (`before-` / `after-main-uri-0`) |
| N3-9 | **częściowo** | Usunięty `.roundedBorder` — pola w stylu domyślnym. Wygląd się nie zmienił: na tym systemie SwiftUI rysuje pola w inspektorze jako szare wypełnione przy stylu domyślnym, `.roundedBorder` i `.squareBorder` (sprawdzone wszystkie trzy), a `NSComboBox` `Content-Type` zostaje biały z obwódką. Ujednolicenie wymagałoby własnego rysowania pola albo combo — **do decyzji projektanta**. | `Inspector/InspectorView.swift` (`before-` / `after-metadata-0`) |
| N3-10 | **naprawione** | Checkbox `Automatically check for updates` wyłączony i odznaczony (stała `false`, zapisane ustawienie nietknięte), `Check Now` wyłączony. | `Settings/SettingsView.swift` (`before-` / `after-settings-general-1`) |
| N3-11 | **naprawione** | Pusta tabela bez naprzemiennych teł; opis `Folders on this Mac that you’ve allowed Bucketeer to use.` | `Settings/SettingsView.swift` (`before-` / `after-settings-advanced-1`) |
| N3-12 | **naprawione** | `Save to Bucket…` jako `.borderedProminent` tylko przy `model.isDirty`, inaczej `.bordered` (wyłączony). | `BucketSettings/BucketSettingsWindow.swift` |
| N3-13 | **naprawione** | Placeholder combo (`Bucket Default`, `alias/…`) czcionką systemową (`placeholderAttributedString`), monospace tylko dla wpisanej wartości. | `Components/Components.swift` (`after-bsettings-general-1`) |
| N3-14 | **naprawione (z kodu)** | Okno Transfers: Spacja = Pause/Resume zaznaczonych zadań, ⌘. = Stop, → / ← = rozwiń / zwiń; klik w ikonę, nazwę lub linię statusu zadania z błędem otwiera szczegóły (okrągłe przyciski i akcje zachowują własne kliknięcia). Klawiszy nie naciskałem — do przejścia ręcznego. | `Transfers/TransfersWindow.swift`, `Transfers/TransferViews.swift` |

## Decyzje z przeglądu — zachowane

Sidebar płaski (2.1), zakładki Bucket Settings po prawej (2.2), nakładka pól dużych operacji w Settings ▸ General z komentarzem w kodzie (2.3; przy większym tekście nie sprawdzałem), krótki podtytuł i 640 pt okna Transfers (2.4), decyzje z 2.5 (własny arkusz usuwania, kolejność toolbara, puste Help, styl arkusza zmienionego klucza, `Keep Both` pierwszy i domyślny) — bez zmian. Wszystkie wcześniej przyjęte odstępstwa — bez zmian.

## Do decyzji projektanta

1. **N3-9** — pola tekstowe w inspektorze i combo `Content-Type` nadal wyglądają inaczej; bez własnego rysowania nie da się ich ujednolicić na macOS 27.
2. **N1-1** — stały pasek przewijania (styl legacy) w arkuszu konta z tunelem, bo `.scrollIndicators(.visible)` nie pokazuje paska nakładkowego. Pasek jest tylko przy włączonym tunelu.
3. **N1-3** — `bundle-app.sh` nie kończy się błędem bez ikony (spec 18.5 mówi, że ma); zostawiamy ostrzeżenie.
4. **N3-6** — przyjąłem `network` bez sprawdzenia na ekranie 1×.
