# Bucketeer — specyfikacja UX/UI

Natywny klient macOS dla dowolnego magazynu zgodnego z protokołem S3 (Amazon S3, MinIO, Cloudflare R2, Backblaze B2, Wasabi, Ceph…). Dokument projektowy, bez kodu.
Teksty interfejsu są po angielsku (dokładnie tak, jak mają trafić do aplikacji); opis po polsku.
Makiety: [`mockups.html`](mockups.html) — numery sekcji makiet są przywoływane jako **[M1]…[M13]**.

- Platforma: minimum macOS 15 Sequoia. **Wyglądem bazowym jest Liquid Glass z macOS 26 Tahoe** — projektujemy pod niego, a macOS 15 dostaje automatyczny fallback na standardowe materiały (sekcja 17).
- Stos: Swift 6, SwiftUI + AppKit tam, gdzie SwiftUI nie wystarcza (sekcja 16).
- Dystrybucja: Developer ID, poza Mac App Store. **App Sandbox włączony od początku** (+ hardened runtime, notarization) — przepływy dostępu do folderów w 9.8. Aktualizacje przez Sparkle. Bez telemetrii. UI wyłącznie po angielsku (String Catalog przygotowany pod późniejszą lokalizację).
- Inspiracja funkcjonalna: S3 Browser (Windows). Bierzemy **funkcje**, nie układ.
- **Celem jest zgodność z protokołem S3, nie z konkretnymi dostawcami.** Typ konta ustawia tylko wartości domyślne; dostępność funkcji wynika z odpowiedzi API (sekcja 13).

---

## 1. Zasady projektowe

1. **Finder jest wzorcem mentalnym, nie konsola AWS ani S3 Browser.** Użytkownik Maca umie już: sidebar z lokalizacjami, lista z kolumnami, pasek ścieżki, ⌘↑/⌘↓, Return = zmiana nazwy, ⌘⌫ = usuń, Spacja = podgląd, ⌘I = informacje. Każde odstępstwo musi mieć powód wynikający z natury S3 (i jest opisane w tym dokumencie).
2. **Jedno okno, trzy kolumny.** Sidebar (konta → buckety) · treść (obiekty bieżącego prefiksu) · inspektor (szczegóły zaznaczenia). Nic nie jest przyklejone na stałe na dole okna.
3. **Uczciwość wobec modelu S3.** Nie udajemy systemu plików tam, gdzie to wprowadza w błąd: „folder” to prefiks, zmiana nazwy to kopia + usunięcie, edycja metadanych to przepisanie obiektu, usunięcie w buckecie bez wersjonowania jest nieodwracalne. UI mówi o tym krótko w miejscu, w którym ma to konsekwencje — nie w dokumentacji.
4. **Potwierdzenia proporcjonalne do nieodwracalności.** Jeśli operację da się cofnąć (bucket wersjonowany) — nie pytamy, dajemy Undo. Jeśli nie — alert z konkretną liczbą obiektów, przycisk destrukcyjny nigdy nie jest domyślny. Kto woli pytanie zawsze, włącza `Always confirm deletes` w Settings ▸ General.
5. **Protokół, nie dostawca.** Aplikacja mówi czystym S3 i nie zawiera tabel „co umie AWS, a co MinIO”. Każdemu serwerowi oferujemy to samo; jeśli czegoś nie obsługuje, dowiadujemy się tego z jego odpowiedzi (`NotImplemented`, `MethodNotAllowed`, konkretne kody błędów), zapamiętujemy per konto + bucket i pokazujemy jasny komunikat z surowym błędem pod `Show Details`.
6. **Ostrzeżenia bezpieczeństwa: raz wyraźnie, potem cicho i stale.** Zgoda na HTTP jest udzielana świadomie w jednym miejscu; później stan jest zawsze widoczny (jak „Not Secure” w Safari), ale nigdy nie przerywa pracy.
7. **Duże liczby są normą.** 100 tys.+ obiektów w prefiksie, tysiące plików w jednym transferze — każdy ekran ma zdefiniowany stan „częściowo załadowane” i nigdy nie blokuje wątku UI.
8. **Klawiatura i VoiceOver są pełnoprawne.** Każda akcja jest w pasku menu (to on jest źródłem prawdy o funkcjach i skrótach), menu kontekstowe i toolbar to tylko skróty do niego.

### Czego świadomie NIE przenosimy z S3 Browser (i dlaczego)

| S3 Browser (Windows) | Bucketeer | Uzasadnienie |
|---|---|---|
| Dolny panel z zakładkami Tasks / Permissions / Headers / Tags / Properties / Preview / Versions / Event log | Inspektor po prawej (Info / Metadata / Versions) + osobne okno Transfers + okno Bucket Settings | Na Macu szczegóły zaznaczenia to inspektor (Finder, Xcode, Keynote). Dolny panel zabiera wysokość liście, która jest główną treścią, i miesza trzy różne rzeczy: właściwości obiektu, kolejkę zadań i log. |
| Drzewo bucketów + prefiksów w lewym panelu | Sidebar pokazuje tylko konta, buckety i ulubione; prefiksy nawiguje się w liście i pasku ścieżki | Drzewo prefiksów wymaga listowania każdego poziomu (koszt, opóźnienia, 100k węzłów). Sidebar na Macu to lista *miejsc*, nie drzewo plików. |
| Menu „Accounts” w pasku menu + modalny menedżer kont | Settings ▸ Accounts (wzorzec Mail / Internet Accounts) + arkusz „Add Account” | Konta to konfiguracja, a miejsce konfiguracji na Macu to Settings (⌘,). Przełączanie kont nie jest potrzebne — wszystkie są jednocześnie widoczne w sidebarze. |
| Modalne okna „Edit … Configuration” z surowymi polami | Okno Bucket Settings z zakładkami; reguły lifecycle w arkuszu z podsumowaniem w języku naturalnym | Reguła lifecycle potrafi skasować dane — użytkownik ma przeczytać zdanie „co się stanie”, a nie XML. XML jest dostępny jako podgląd. |
| Kolejka zadań zawsze widoczna | Przycisk w toolbarze z pierścieniem postępu → popover; pełne okno na żądanie (⌥⌘L) | Wzorzec Safari Downloads. Transfer jest w tle; widzieć trzeba tylko, *że trwa* i *czy coś się nie udało*. |
| Checkbox „Use SSL/TLS”, osobne pola host/port | Jedno pole Endpoint przyjmujące URL ze schematem | Mniej pól, mniej niespójnych kombinacji. Schemat `http://` sam uruchamia ścieżkę ostrzeżenia. |
| Potwierdzenie przy każdym usunięciu | Domyślnie tylko gdy nieodwracalne; opcja `Always confirm deletes` | Patrz zasada 4. |
| Paski narzędzi z tekstowymi przyciskami dla wszystkiego | Krótki toolbar (8 pozycji), reszta w menu | HIG: toolbar zawiera najczęstsze akcje; kompletność zapewnia pasek menu. |

---

## 2. Architektura informacji

```
Aplikacja
├── Okno główne (Browser) — wiele okien i kart (⌘N, ⌘T; natywne karty okien)
│   ├── Sidebar
│   │   ├── Favorites            (przypięte buckety / prefiksy, przeciągalne)
│   │   ├── <Konto 1>            (nagłówek sekcji = nazwa konta + typ; zwijana)
│   │   │   └── buckety…
│   │   ├── <Konto 2> …
│   │   └── [post-MVP] Synced Folders
│   ├── Treść
│   │   ├── Toolbar (wstecz/dalej, tytuł+podtytuł, akcje, Transfers, szukajka, inspektor)
│   │   ├── Path bar (okruszki: konto › bucket › prefiks › …)
│   │   ├── [warunkowo] baner trybu / ostrzeżenia
│   │   ├── Tabela obiektów
│   │   └── Status bar (liczba elementów, zaznaczenie, stan ładowania)
│   └── Inspektor (⌘I): Info · Metadata · Versions  [post-MVP: Permissions, Preview]
├── Okno Transfers (⌥⌘L) — pojedyncze, pomocnicze; + popover z toolbara
├── Okno Bucket Settings (⇧⌘I) — jedno na bucket
│   ├── General · Versioning · Lifecycle
│   └── [post-MVP] Permissions (ACL, Policy) · CORS
├── Settings (⌘,): General · Accounts · Transfers · Advanced
└── Arkusze: Add Account, Import AWS Profiles, Trust Certificate, SSH Host Key, New Bucket,
             Go to Path, Edit Lifecycle Rule, Conflict, alerty potwierdzeń
```

Decyzje:

- **Sidebar jest płaski: sekcja = konto, wiersz = bucket.** Nie ma „aktywnego konta”. Dzięki temu kopiowanie między kontami to zwykłe przeciągnięcie na inny bucket w sidebarze lub do drugiego okna/karty.
- **Konfiguracja bucketa jest w osobnym oknie, nie w inspektorze.** Inspektor dotyczy *zaznaczenia w liście* (obiekt/obiekty). Ustawienia bucketa (wersjonowanie, lifecycle, później policy/CORS) są rzadkie, mają własny cykl „edytuj → zapisz” i potrzebują miejsca. Okno ma tytuł `<bucket> — Bucket Settings`, więc można mieć otwarte dwa obok siebie i porównać.
- **Karty okien** (systemowe, `NSWindow` tabbing) zastępują „dwa panele” z klientów w stylu Commander. Dwa okna obok siebie + drag & drop robią to samo, zgodnie z platformą.
- **Miejsce na post-MVP** jest zarezerwowane: sekcja sidebara, zakładki inspektora i okna Bucket Settings, pozycje menu (sekcja 15).

---

## 3. Okno główne [M1]

### 3.1 Układ

`NavigationSplitView` (2 kolumny) + `.inspector`. Domyślny rozmiar 1160×680, minimalny 720×420. Sidebar 200–320 pt (domyślnie 226), inspektor 260–360 pt (domyślnie 272). Przy szerokości okna < 900 pt inspektor zwija się automatycznie (stan zapamiętywany per okno). Stan okien odtwarzany po ponownym uruchomieniu (state restoration: konto, bucket, prefiks, sortowanie, szerokości kolumn).

### 3.2 Sidebar

- Styl `.sidebar` (materiał systemowy, wyróżnienie zaznaczenia systemowe).
- **Favorites** — przypięte buckety i prefiksy. Dodawanie: przeciągnięcie folderu/bucketa do sekcji albo `File ▸ Add to Favorites` (⌃⌘T, jak w Finderze). Etykieta: `bucket / ostatni-segment`.
- **Sekcja konta** — nagłówek: nazwa konta, po prawej dyskretnie typ (`AWS` / `MinIO` / `S3`) — to tylko etykieta presetu, z którego konto powstało, nie przełącznik funkcji. Zwijana. Obok nazwy opcjonalne glify stanu:
  - `lock.open.fill` — połączenie nieszyfrowane: pomarańczowy dla hostów zdalnych, szary dla loopbacku / sieci prywatnej / tunelu SSH (sekcja 9.4),
  - szary glif tunelu — konto łączy się przez tunel SSH (sekcja 9.7); podczas zestawiania zamiast niego mały spinner,
  - `exclamationmark.triangle` — błąd poświadczeń / brak połączenia (kliknięcie → popover z przyczyną i przyciskiem naprawy),
  - `person.badge.clock` — sesja SSO wygasła; wtedy zamiast bucketów wiersz-akcja `Sign In to Load Buckets…`.
- **Wiersz bucketa** — ikona bucketa, nazwa (obcinana w środku: `acme-logs-…-central-1`, pełna w tooltipie), z prawej glif `clock.arrow.circlepath` gdy wersjonowanie jest włączone. Region pokazujemy w podtytule okna, nie w sidebarze (mniej szumu).
- Konto bez uprawnienia `s3:ListAllMyBuckets`: w sekcji placeholder `Can’t list buckets` + przycisk `Add Bucket by Name…`. Buckety dodane ręcznie są zapamiętywane per konto.
- Dolna krawędź sidebara: `+` (menu: `New Bucket…`, `Add Bucket by Name…`, `Add Account…`).
- Menu kontekstowe bucketa: `Open in New Tab`, `Open in New Window`, — , `Bucket Settings…`, `Add to Favorites`, `Copy S3 URI`, `Copy Bucket Name`, — , `Refresh`, — , `Delete Bucket…`.
- Menu kontekstowe konta: `Refresh Buckets`, `New Bucket…`, `Add Bucket by Name…`, — , `Account Settings…` (otwiera Settings ▸ Accounts na tym koncie), `Sign Out` (tylko SSO).
- Filtr bucketów: gdy konto ma > 20 bucketów, na górze sidebara pojawia się pole `Filter Buckets` (systemowe `.searchable` w sidebarze).

### 3.3 Toolbar

Od lewej: przełącznik sidebara · Back/Forward · **tytuł** (nazwa bieżącego prefiksu lub bucketa) z **podtytułem** (`bucket — region`, albo ostrzeżenie `Not Encrypted — host:port`) · elastyczny odstęp · **przełącznik widoku** (`List` | `Columns`, ⌘1 / ⌘2) · `Upload` · `Download` · `New Folder` · `Delete` · `More` (menu: Copy S3 URI, Show Versions, Bucket Settings…, Refresh) · **Transfers** · pole szukania · przełącznik inspektora.

- Toolbar jest konfigurowalny (`Customize Toolbar…`), domyślny zestaw jak wyżej. Tryb „Icon Only” domyślnie; etykiety dostępne.
- **Grupowanie (macOS 26):** pozycje tworzą szklane grupy — `[Back · Forward]` · tytuł · `[List | Columns]` · `[Upload · Download · New Folder · Delete · More]` · `[Transfers]` · szukajka · `[Inspector]`. Grupy rozdzielamy `ToolbarSpacer(.fixed)`; Transfers jest osobno, bo to status, nie akcja na zaznaczeniu. Żadna pozycja nie dostaje tintu poza stanami „włączone” (Inspector, Show Versions). Na macOS 15 te same pozycje renderują się jako zwykłe przyciski toolbara.
- `Download` i `Delete` są wyszarzone bez zaznaczenia.
- W trybie Show Versions do toolbara dochodzi podświetlony przycisk `Show Versions` (stan włączony) — [M5].
- Przycisk **Transfers**: w spoczynku ikona `arrow.up.arrow.down`; podczas transferów pierścień postępu (zagregowany %) wokół ikony; czerwona kropka, gdy są nieobsłużone błędy. Klik → popover (sekcja 6).

### 3.4 Pasek ścieżki (okruszki)

Umieszczony **pod toolbarem, nie na dole okna** (odstępstwo od Findera; technicznie to nie-szklany pasek w treści, pod którym nic się nie przewija): w S3 pełny klucz jest podstawową informacją i głównym sposobem nawigacji w górę, a w Finderze path bar jest opcjonalnym dodatkiem. Można go ukryć (`View ▸ Hide Path Bar`, ⌥⌘P).

- Segmenty: konto › bucket › prefiks… Klik = przejście. Długie ścieżki zwijają środkowe segmenty do `…` (menu z ukrytymi segmentami).
- Każdy segment jest celem upuszczania (drop = przenieś/kopiuj/wyślij do tego prefiksu) i źródłem przeciągania (jak proxy icon).
- Menu kontekstowe segmentu: `Copy S3 URI`, `Copy Path`, `Open in New Tab`.
- `Go ▸ Go to Path…` (⇧⌘G) otwiera arkusz z polem tekstowym akceptującym `s3://bucket/prefix/`, `bucket/prefix`, URL HTTP(S) do obiektu lub sam prefiks względny; z autouzupełnianiem prefiksów (Tab). To zastępuje „edytowalny pasek adresu” z Windows.

### 3.5 Tabela obiektów

- Dwa widoki: **lista** (⌘1, domyślny) i **kolumny** (⌘2) — przełącznik segmentowy w toolbarze oraz `View ▸ as List` / `as Columns`; wybór pamiętany per okno/karta. Ten podrozdział opisuje listę, widok kolumn — 3.9. Widoku ikon nie ma: obiekty S3 nie mają miniatur bez pobrania.
- Kolumny domyślne: **Name** (ikona wg UTType z rozszerzenia; foldery systemową ikoną folderu) · **Size** · **Last Modified** · **Storage Class**. Opcjonalne (menu kontekstowe nagłówka): `Kind`, `ETag`, `Owner` (ukryty, gdy serwer go nie zwraca), w trybie wersji: `Version ID`.
- Foldery (wspólne prefiksy) zawsze na górze przy sortowaniu po nazwie; `Size` i `Last Modified` folderu to `--` (S3 tego nie zna; nie liczymy w tle bez prośby — `File ▸ Calculate Size` liczy na żądanie i pokazuje wynik w inspektorze).
- Rozmiary w formacie systemowym (`ByteCountFormatStyle`, jednostki dziesiętne jak Finder); daty względne dla „Today/Yesterday”, format wg ustawień systemu; liczby tabelaryczne (monospaced digits).
- Wiersze naprzemienne, wysokość wg systemowego „Sidebar icon size/Table row size” (S/M/L).
- Zaznaczanie: klik, ⇧-klik, ⌘-klik, ⌘A (zaznacza **załadowane** elementy; gdy lista niepełna — status bar pokazuje `Select All 2,000+…` z akcją „Load All and Select”), przeciąganie zaznaczenia, type-select (pisanie liter przeskakuje do nazwy; gdy lista niepełna, type-select uruchamia zapytanie z prefiksem po 300 ms).
- Dwuklik / ⌘↓ / ⌘O: folder → wejście; obiekt → **pobranie do pamięci podręcznej aplikacji (w kontenerze sandboxa) i otwarcie w domyślnej aplikacji** (z postępem w wierszu; pliki powyżej 100 MB najpierw pytają `Download and Open “x” (2.3 GB)?`). **Bez zapisu zwrotnego:** kopia w cache jest oznaczona jako tylko do odczytu, więc edytor sam zaproponuje „Save As”; aplikacja nie śledzi zmian i niczego nie wysyła z powrotem. Cache jest czyszczony przy zamykaniu aplikacji i ma limit rozmiaru (Settings ▸ Advanced). Obiekt zarchiwizowany → komunikat z 4.1. Return = zmiana nazwy (jak Finder).
- Spacja: w MVP przełącza inspektor na zaznaczonym obiekcie; post-MVP Quick Look.
- Pusty obszar tabeli jest celem upuszczania (upload do bieżącego prefiksu).

### 3.6 Sortowanie, filtrowanie, duże listy

S3 zwraca klucze stronami (do 1000) w porządku leksykograficznym UTF-8 i nie umie sortować ani szukać „contains” po stronie serwera. To determinuje projekt:

**Ładowanie**
- Pierwsza strona natychmiast; kolejne **automatycznie przy przewijaniu** w pobliże końca (2 strony zapasu). Na końcu listy wiersz `Loading more items…` ze spinnerem.
- Status bar: `2,000 items loaded` + link `Load All` (gdy lista niepełna) → wczytuje wszystko w tle z licznikiem `Loading… 48,000 items` i przyciskiem stop (⌘.). Po zakończeniu: `112,304 items`.
- Twardy limit pamięci nie istnieje, ale przy > 500 tys. elementów pokazujemy jednorazowy baner informacyjny: `This folder has a very large number of items. Filtering by prefix is faster.` z przyciskiem `Filter…`.
- Wyniki listowania są cache'owane per (konto, bucket, prefiks) do końca sesji; `View ▸ Refresh` (⌘R) unieważnia. Powrót (⌘[) nigdy nie ładuje od nowa i przywraca pozycję przewijania i zaznaczenie.

**Sortowanie**
- Sortowanie po **Name** (rosnąco) jest porządkiem serwera — działa od razu, także na liście niepełnej.
- Sortowanie po innej kolumnie lub malejąco na liście niepełnej: sortujemy to, co załadowane, i pokazujemy **baner** pod paskiem ścieżki: `Sorted 2,000 loaded items. Load all items to sort the entire folder.` `[Load All]`. Bez banera wynik byłby cicho błędny („największy plik” wcale nie byłby największy).

**Filtrowanie / wyszukiwanie** — pole w toolbarze (⌘F), placeholder `Filter “<folder>”`:
- Domyślnie filtruje **„contains”, bez rozróżniania wielkości liter, po załadowanych elementach** — natychmiast, lokalnie.
- Gdy lista jest niepełna, pod polem pojawia się pasek zakresu (scope bar, jak w Finderze): `Loaded Items` | `Entire Folder`. `Entire Folder` uruchamia dociągnięcie całego prefiksu w tle i filtruje strumieniowo, pokazując postęp `Searching… 34,000 items checked`.
- Sugestia tokenu: jeśli wpisany tekst może być początkiem nazwy, menu podpowiedzi pola oferuje `Names starting with “2026-12”` → token **Starts with** = zapytanie serwerowe z `prefix=` (szybkie nawet przy milionach kluczy). To jedyny wydajny filtr w S3 i dlatego jest promowany.
- Wyszukiwanie rekurencyjne (w podfolderach) — poza MVP; pole tego nie udaje.
- Brak wyników: stan `No Results for “x”` z dopiskiem `Searched N loaded items. This folder has more.` i przyciskiem `Search Entire Folder` — [M8].

### 3.7 Status bar

Wyśrodkowany tekst jak w Finderze: `N items` / `K of N selected — rozmiar` / stany ładowania. Ukrywalny (`View ▸ Hide Status Bar`, ⌘/). Gdy ukryty, stan ładowania przechodzi do wiersza końcowego tabeli.

### 3.8 Stany ekranu treści [M8]

Wszystkie jako `ContentUnavailableView`: symbol, tytuł, jedno zdanie, maks. jedna akcja główna + opcjonalny link.

| Stan | Tytuł | Opis | Akcja |
|---|---|---|---|
| Brak kont (pierwsze uruchomienie) | `No Accounts` | `Add an S3 account to browse your buckets.` | `Add Account…`, link `Import from ~/.aws…` |
| Nic nie wybrano w sidebarze | `Select a Bucket` | — | — |
| Konto bez bucketów | `No Buckets` | `Create a bucket to start storing objects.` | `New Bucket…` |
| Pusty prefiks | `Folder Is Empty` | `Drag files here from Finder, or choose File ▸ Upload.` | — |
| Ładowanie pierwszej strony | (brak zaślepki przez pierwsze 300 ms; potem wyśrodkowany `ProgressView` + `Loading…`) | | |
| Brak uprawnień do listowania | `You Don’t Have Access` | `This account isn’t allowed to list “<bucket>” (AccessDenied on s3:ListBucket).` | `Try Again`, link `Show Details` (kod błędu, request ID, do skopiowania) |
| Brak sieci / serwer nieosiągalny | `Can’t Reach <host>` | `The server isn’t responding. Bucketeer will reconnect automatically.` | `Try Again` |
| Offline (system bez sieci) | `You’re Offline` | `Showing items loaded earlier.` gdy jest cache — wtedy lista zostaje, a nad nią baner; zaślepka tylko gdy cache pusty | — |
| Błędne / wygasłe poświadczenia | `Sign-In Required` / `Access Key Rejected` | `The access key for “<konto>” was rejected (InvalidAccessKeyId).` | `Open Account Settings…` / `Sign In…` |
| Bucket nie istnieje (usunięty z zewnątrz) | `Bucket Not Found` | | `Remove from Sidebar` |
| Zły region (301) | obsługiwany automatycznie — wykrywamy region bucketa i ponawiamy; użytkownik nic nie widzi | | |
| Niezaufany certyfikat | arkusz zaufania (sekcja 9.5) | | |
| Funkcja nieobsługiwana przez serwer | `<Feature> Isn’t Available` | `“<host>” doesn’t support lifecycle rules (NotImplemented).` | link `Show Details` (surowa odpowiedź) — sekcja 13 |
| Tunel SSH zerwany | `SSH Tunnel Disconnected` | `Couldn’t reconnect to “<ssh host>”.` + lista z cache zostaje pod banerem, jeśli jest | `Reconnect`, link `Show Details` — sekcja 9.7 |

Zasady błędów:
- Błąd **listowania w trakcie** (np. po 12 stronach) nie czyści listy: zostaje to, co załadowane, a wiersz końcowy zamienia się w `Couldn’t load more items. [Retry]`.
- Błędy **operacji na zaznaczeniu** (403 na Delete itp.) — alert tylko dla operacji jednoelementowych; operacje wsadowe raportują w oknie Transfers/Activity z podsumowaniem `3 of 120 items couldn’t be deleted` (sekcja 6.6).
- Komunikaty: najpierw ludzkie zdanie, potem w nawiasie kod S3 (`AccessDenied`), szczegóły (request ID, endpoint, HTTP status) pod `Show Details`. Nigdy sam surowy XML.
- Tryb offline: akcje modyfikujące są wyłączone; transfery przechodzą w `Waiting for network` i wznawiają się same.

### 3.9 Widok kolumn (⌘2) [M12]

Przeglądarka kolumnowa w stylu Findera nad prefiksami. Dobra do szybkiego schodzenia w głąb struktury; lista pozostaje widokiem do sortowania i pracy na dużych zbiorach.

**Struktura**
- Kolumna = jeden poziom prefiksu. Pierwsza kolumna to korzeń bucketa wybranego w sidebarze (konta i buckety nie są kolumnami). Klik w folder otwiera jego zawartość w następnej kolumnie; kolumny na prawo od klikniętej znikają.
- Wiersz: ikona + nazwa (+ strzałka dla folderów, plakietka `Archived`, w trybie wersji licznik wersji). Rozmiar, daty i klasa są w inspektorze, status barze i tooltipie wiersza.
- **Nie ma kolumny podglądu.** Jej rolę pełni inspektor (⌘I) — jedno miejsce na szczegóły w obu widokach, edytowalne, bez dublowania. Zaznaczenie pliku nie dodaje kolumny.
- Dwa rodzaje podświetlenia: szare = ścieżka prowadząca do aktywnej kolumny; akcent = zaznaczenie, którego dotyczą akcje i inspektor. Zaznaczanie wielu elementów działa w obrębie jednej kolumny.
- Szerokości kolumn zmienialne (dwuklik w separator = dopasuj do najdłuższej nazwy; ⌥ = wszystkie naraz); przy głębokich ścieżkach przewijanie poziome, a pasek ścieżki nadal pokazuje całość.

**Duże prefiksy i stronicowanie**
- Każda kolumna ładuje się **niezależnie i leniwie**: pierwsza strona od razu, kolejne przy przewijaniu tej kolumny. Otwarcie poziomu to jedno listowanie — koszt taki sam jak wejście do folderu w liście; nic nie jest listowane „na zapas”.
- Stopka kolumny pokazuje stan: `6 items` albo `2,000 loaded · Load More · Load All` (ze spinnerem w trakcie). Błąd ładowania pokazuje się w tej kolumnie (`Couldn’t load. Retry`), nie zasłaniając pozostałych.
- **Sortowanie tylko po nazwie** (porządek serwera) — dzięki temu częściowo załadowana kolumna jest zawsze poprawna. `View ▸ Sort By` poza `Name` jest wyszarzone z podpowiedzią `Switch to List view to sort by size or date.`
- Type-select w kolumnie niepełnej uruchamia zapytanie z prefiksem (jak w 3.5) i przewija do wyniku.
- Pole filtra dotyczy **aktywnej kolumny** (placeholder `Filter “images”`), z tym samym paskiem zakresu `Loaded Items | Entire Folder`.
- Wyniki są cache'owane per prefiks tak samo jak w liście; przełączenie widoku nie powoduje ponownego listowania i zachowuje lokalizację oraz zaznaczenie.

**Tryb Show Versions w kolumnach**
- Ten sam baner trybu. Usunięte obiekty (bieżący = delete marker) pojawiają się w swojej kolumnie wyszarzone z plakietką `Deleted`; obiekty z historią mają licznik (`3`).
- Zaznaczenie obiektu otwiera dodatkową **kolumnę wersji**: lista wersji i delete markerów od najnowszej (data, plakietka `Current`, glif markera). Menu kontekstowe i skróty identyczne jak w liście (7.3); zaznaczenie wersji steruje inspektorem.

**Inspektor, status bar, operacje**
- Inspektor działa identycznie (zaznaczenie w aktywnej kolumnie; wiele elementów; folder; nic → podsumowanie prefiksu aktywnej kolumny).
- Status bar: `1 selected — 1.2 MB · images: 2,000+ items` (dotyczy aktywnej kolumny).
- `New Folder`, `Rename` w miejscu, `Paste`, upload — w prefiksie aktywnej kolumny.
- Drag & drop: upuszczenie na wiersz folderu albo na tło kolumny (= prefiks tej kolumny); spring-loading otwiera kolejną kolumnę. Przeciąganie między kolumnami tego samego bucketa = Move (⌥ = Copy).
- Klawiatura: ↑/↓ w kolumnie, →/← między kolumnami, ⌘↑ poziom wyżej, ↩ zmiana nazwy, Spacja = inspektor.
- Stany: pusta kolumna `No Items`; brak dostępu / funkcja niedostępna — komunikat w kolumnie z `Show Details`.

---

## 4. Inspektor [M1]

Przełączany ⌘I lub przyciskiem w toolbarze; `.inspector` po stronie trailing. Trzy zakładki (segmented control): **Info · Metadata · Versions**.

### 4.1 Info

- Nagłówek: ikona typu, nazwa (zaznaczalna), rozmiar · data.
- **General**: Kind, Size (dokładnie w bajtach), Modified (pełna data z sekundami), ETag (monospace, przycisk kopiowania przy najechaniu; dla multipart dopisek `multipart, 148 parts`), S3 URI (kopiowalny), [post-MVP] URL / Presigned URL.
- **Storage**: Storage Class — *edytowalne* (**combo box**: dowolny tekst + podpowiedzi standardowych klas S3 i wartości widzianych już na tym koncie; zmiana = CopyObject na siebie). **Nazwy klas:** znane wartości pokazujemy czytelnie (`Standard`, `Standard-IA`, `Glacier Instant Retrieval`…) w tabeli, kolumnach i inspektorze, z surową nazwą API w tooltipie (`GLACIER_IR`); wartości nieznane (np. zdalne tiery) pokazujemy surowo. Combo w edytorze lifecycle pokazuje nazwy surowe z czytelną etykietą obok (8.3).
- **Encryption** (tylko odczyt dla istniejącego obiektu) [M12]: `None` · `SSE-S3 (AES-256)` · `SSE-KMS` z wierszami `KMS Key` (alias, ID lub ARN — obcięty w środku, pełny w tooltipie, kopiowalny) i `Bucket Key: On/Off` · `SSE-C (customer-provided key)` z notką `Can’t be downloaded — customer keys aren’t supported yet.` Wybór szyfrowania dotyczy uploadu (6.7); zmiana szyfrowania istniejącego obiektu — post-MVP.
- **Version**: `Version ID` lub `Versioning off`.
- **Archived**: obiekt w klasie archiwalnej bez aktywnego przywrócenia (rozpoznawany po klasie z listingu i nagłówku `x-amz-restore`) ma plakietkę `Archived` w liście i kolumnach oraz wiersz `Status: Archived — must be restored before download`. Próba pobrania lub otwarcia → alert [M13] `“x” is archived and can’t be downloaded yet` — `It’s stored in <class> and has to be restored first. Bucketeer can’t restore archived objects yet — use your provider’s console or CLI.` + `Show Details` (`InvalidObjectState`). W zadaniach wsadowych takie elementy są pomijane i raportowane zbiorczo (`12 archived items were skipped`). Restore — post-MVP.
- Obiekt Lock / Legal hold: tylko odczyt, jeśli obecne.

### 4.2 Metadata

- **HTTP Headers** (edytowalne pola): Content-Type (combo box z podpowiedziami typów MIME), Cache-Control, Content-Disposition, Content-Encoding, Content-Language, Expires.
- **User Metadata** (`x-amz-meta-*`): tabela klucz/wartość z `+`/`−` pod spodem (wzorzec macOS). Prefiks `x-amz-meta-` jest dodawany automatycznie i nie jest pokazywany. Walidacja: klucze ASCII małymi literami, łączny rozmiar ≤ 2 KB (licznik `1.1 KB of 2 KB` pojawia się powyżej 75%).
- **Tags**: tabela klucz/wartość, limit narzuca serwer — typowo 10. Tagi zapisują się osobnym wywołaniem (PutObjectTagging) — bez przepisywania obiektu.

### 4.3 Model edycji — jawne `Apply`

Odstępstwo od typowego na Macu „zapis natychmiastowy”: zmiana nagłówków/metadanych/klasy w S3 to **CopyObject obiektu na siebie** — kosztuje, trwa (dla > 5 GB wymaga multipart copy), w buckecie wersjonowanym tworzy nową wersję, a dla obiektów zarchiwizowanych bywa niemożliwa (serwer odpowie błędem, który pokażemy). Dlatego:
- Zmiany są buforowane; u dołu inspektora `Revert` i `Apply` (aktywne po zmianie; ⌘S w inspektorze = Apply).
- Pod przyciskami jedno zdanie kontekstowe, gdy ma znaczenie: `Applying creates a new version.` / `Applying rewrites the object (2.3 GB) on the server.`
- Opuszczenie zaznaczenia z niezastosowanymi zmianami: arkusz `Apply changes to “x”?` — `Apply` / `Discard` / `Cancel`.
- Operacja jest widoczna w Transfers jako zadanie serwerowe i jest cofalna w buckecie wersjonowanym.

### 4.4 Wiele zaznaczonych / folder / nic

- Wiele obiektów: nagłówek `12 items`, łączny rozmiar; pola wspólne pokazują wartość lub placeholder `Multiple Values`; edycja stosuje się do wszystkich (z licznikiem w potwierdzeniu `Apply to 12 objects?`).
- Folder: nazwa, S3 URI, `Calculate Size` (liczy obiekty i sumę; anulowalne).
- Nic nie zaznaczono: podsumowanie bieżącego bucketa/prefiksu (region, wersjonowanie, liczba załadowanych elementów) + przycisk `Bucket Settings…`.
- Brak uprawnień (403 na HeadObject / GetObjectTagging): sekcja pokazuje `Not available — access denied` zamiast pustych pól; reszta inspektora działa.

### 4.5 Versions (zakładka inspektora)

Lista wersji zaznaczonego obiektu (data, rozmiar, znacznik `Current`, delete markery), z tymi samymi akcjami co w trybie Show Versions (sekcja 7). To szybka droga „pokaż historię tego jednego pliku” bez przełączania całej listy w tryb wersji. W buckecie bez wersjonowania: `Versioning is off for this bucket.` + link `Versioning Settings…`.

---

## 5. Operacje na obiektach

### 5.1 Usuwanie — zależne od wersjonowania [M8]

| Sytuacja | Zachowanie |
|---|---|
| Bucket **wersjonowany**, ⌘⌫ | Domyślnie bez pytania (z włączonym `Always confirm deletes`: alert `Delete “x”?` — `You can restore it from its versions.`). Tworzy delete marker(y). `Edit ▸ Undo Delete` (⌘Z) usuwa markery. Krótka informacja w status barze: `Deleted 3 items — Undo`. |
| Bucket **niewersjonowany** lub wersjonowanie **zawieszone**, ⌘⌫ | Alert: `Delete “x”?` / `Delete 3 folders and 1,842 objects from “bucket”?` — `This bucket isn’t versioned. Deleted objects can’t be recovered.` Przyciski: `Delete` (destrukcyjny, nie domyślny), `Cancel` (domyślny, Esc). |
| Usunięcie folderu | Przed alertem liczymy obiekty pod prefiksem (do 2 s pokazujemy `Counting items…` w alercie; potem liczba lub `more than 10,000 objects`). |
| `Delete Version Permanently…` (⌥⌘⌫, tryb wersji) | Zawsze alert, niezależnie od ustawień: `Permanently delete this version of “x”?` |
| `Delete All Versions…` (⌥⌘⌫ na obiekcie poza trybem wersji) | Alert z liczbą wersji; nieodwracalne. |
| Bucket z MFA Delete | Trwałe usuwanie wersji wyłączone z wyjaśnieniem `This bucket requires MFA Delete, which Bucketeer doesn’t support.` |

**Ustawienie `Always confirm deletes`** (Settings ▸ General, domyślnie wyłączone) [M7]: po włączeniu każde usunięcie pyta, także w buckecie wersjonowanym; Undo działa bez zmian. W drugą stronę regulacji nie ma — nie istnieje opcja „nie pytaj ponownie” dla operacji nieodwracalnych. Nie ma „Kosza” — S3 go nie ma, a udawanie go własnym prefiksem byłoby niespodzianką kosztową. (Wersjonowanie + lifecycle noncurrent to właściwy „kosz”; aplikacja podpowiada to w Bucket Settings ▸ Versioning.)

Usuwanie wsadowe wykonuje się jako zadanie w tle (DeleteObjects po 1000), widoczne w Transfers; można je przerwać (to, co usunięte, zostaje usunięte — komunikat mówi o tym wprost: `Stopped. 4,000 of 12,400 objects were already deleted.`).

### 5.2 Kopiowanie, przenoszenie, zmiana nazwy

- `Copy` (⌘C) + `Paste` (⌘V) = kopia po stronie serwera (CopyObject / multipart copy > 5 GB). `Move Item Here` (⌥⌘V) = przeniesienie — dokładnie jak w Finderze (bez ⌘X dla plików).
- Schowek niesie też reprezentację tekstową (S3 URI), więc wklejenie w Terminalu daje `s3://bucket/key`.
- Między kontami/dostawcami: kopia przez klienta (pobierz → wyślij strumieniowo), oznaczona w Transfers jako `Copying via this Mac`. Pierwszy raz jednorazowa informacja w popoverze, bez modala.
- `Rename` (Return): edycja w miejscu, zaznaczona nazwa bez rozszerzenia. Zmiana nazwy **folderu** = kopia + usunięcie wszystkich obiektów pod prefiksem: przed startem arkusz `Rename folder “a” to “b”?` — `This copies and then deletes 1,842 objects. It may take a while and isn’t atomic.` `[Rename] [Cancel]`. Dla pojedynczego obiektu < 5 GB bez pytania. Powyżej progu dużych operacji zamiast tego arkusza pokazujemy arkusz z 5.7.
- `Duplicate` (⌘D): kopia obok z sufiksem ` copy`.
- Znaki w nazwach: `/` w nazwie przy Rename jest dozwolony i tworzy „podfolder” — pole pokazuje podpowiedź `“/” creates a folder`. Nazwy z końcowym `/` o zerowym rozmiarze traktujemy jako znaczniki folderów.

### 5.3 Nowy folder

`File ▸ New Folder` (⇧⌘N): nowy wiersz w trybie edycji nazwy (jak Finder). Technicznie tworzy obiekt-znacznik `prefix/` o zerowym rozmiarze — zachowanie konfigurowalne w Settings ▸ Advanced (`Create folder marker objects`: włączone domyślnie; wyłączone = folder istnieje tylko w UI do czasu wysłania pierwszego pliku, oznaczony kursywą).

### 5.4 Nowy bucket

Arkusz `New Bucket`: Name (walidacja reguł nazewnictwa na żywo, komunikat pod polem), Account (popup, domyślnie bieżące), Region (combo box, domyślnie region konta — wysyłany jako `LocationConstraint`; puste = domyślny serwera), `Enable versioning` (checkbox). Ostrzeżenie inline dla nazw z kropkami, gdy konto używa virtual-hosted + HTTPS: `Names with dots can’t use virtual-hosted HTTPS; path-style will be used.`

`Delete Bucket…`: alert wymagający przepisania nazwy bucketa (jedyne miejsce z takim potwierdzeniem). Niepusty bucket: `“x” isn’t empty (about 12,400 objects).` z opcją `Empty and Delete…` (osobne, wyraźne zadanie w tle).

### 5.5 Konflikty nazw [M8]

Przy uploadzie/kopiowaniu/przenoszeniu na istniejący klucz — arkusz w stylu Findera: `An item named “x” already exists in “folder”.` Przyciski: `Replace` · `Keep Both` (sufiks ` 2`) · `Skip` · `Stop`; checkbox `Apply to all (N conflicts)`. Dopisek zależny od bucketa: wersjonowany — `The current version will be kept as a previous version.`; niewersjonowany — `…the old one can’t be recovered.` Domyślne zachowanie ustawialne w Settings ▸ Transfers (`Ask` / `Replace` / `Skip` / `Keep Both`). Wykrywanie konfliktów: HeadObject przed wysyłką (lub `If-None-Match: *` tam, gdzie serwer honoruje zapis warunkowy).

### 5.6 Undo — co jest cofalne

| Operacja | Undo? | Jak |
|---|---|---|
| Delete w buckecie wersjonowanym | Tak | Usunięcie delete markerów |
| Rename / Move (ten sam bucket lub między bucketami) | Tak | Operacja odwrotna (jeśli źródło nie zostało w międzyczasie nadpisane) |
| New Folder | Tak | Usunięcie znacznika (jeśli nadal pusty) |
| Copy / Duplicate / Upload **bez** nadpisania | Tak | Usunięcie utworzonych obiektów (nazwa: `Undo Copy of 12 Items`) |
| Edycja metadanych / tagów | Tak | Ponowne zapisanie poprzednich wartości |
| Nadpisanie w buckecie wersjonowanym | Tak | Przywrócenie poprzedniej wersji |
| Nadpisanie w buckecie niewersjonowanym | Nie | — (uprzedza o tym arkusz konfliktu) |
| Delete w buckecie niewersjonowanym; Delete Version | Nie | — (uprzedza alert) |
| Zmiany konfiguracji bucketa (wersjonowanie, lifecycle) | Nie przez ⌘Z | `Revert` przed zapisem; po zapisie — ręcznie |

Stos Undo jest per okno, czyszczony przy zamknięciu okna. Pozycja menu zawsze nazywa operację (`Undo Delete of “x”`). Jeśli cofnięcie nie jest już możliwe (obiekt zmieniony z zewnątrz), pokazujemy alert z wyjaśnieniem zamiast cichej porażki.

### 5.7 Ostrzeżenie o dużej operacji [M13]

- **Próg:** domyślnie 10 000 obiektów lub 100 GB, ustawiany w Settings ▸ General (`Warn above [10,000] objects or [100] GB`). Progu nie da się wyłączyć, można go podnieść.
- **Dotyczy:** usuwania, kopiowania, przenoszenia, zmiany nazwy folderu, pobierania, wysyłania, `Empty and Delete…`, zbiorczej zmiany metadanych. Nie dotyczy `Load All` (ma własny baner i stop).
- **Arkusz** (jeden, zamiast zwykłego potwierdzenia — nigdy dwa po sobie): tytuł nazywa operację (`Rename folder “logs-2025” to “archive-2025”?`), zdanie wyjaśnienia, a pod nim trzy liczby: `Objects`, `Total size`, `Estimated requests` (z rozbiciem w nawiasie: `copy, delete, list`). Notka: `Your storage provider may charge for requests. You can pause or stop it in Transfers.` + link `Change…` do progu. Przyciski: `Cancel` i czasownik operacji; dla operacji nieodwracalnych przycisk jest destrukcyjny i nie jest domyślny, a tekst zawiera zdanie o nieodwracalności z 5.1.
- **Szacunek żądań:** listowanie = obiekty / 1000; kopia = 1 na obiekt (dla obiektów > 5 GB: liczba części + 2); usuwanie = obiekty / 1000 (wsadowo); przeniesienie/zmiana nazwy = kopia + usuwanie; upload/download = 1 na obiekt lub liczba części. Pokazujemy `≈` i zaokrąglamy. **Nie pokazujemy kwot** — nie znamy cennika serwera.
- **Liczenie:** wymaga listowania. Arkusz pojawia się, gdy tylko licznik przekroczy próg, z wartościami `at least 10,000…` rosnącymi na żywo i spinnerem; użytkownik może potwierdzić bez czekania na pełny wynik albo poczekać.
- Poniżej progu obowiązują zwykłe reguły potwierdzeń (5.1, 5.2).

---

## 6. Transfery [M4]

### 6.1 Dlaczego nie dolny panel

Transfer to proces w tle. Stały panel zabiera miejsce liście przez 95% czasu, w którym nic się nie dzieje. Wzorzec platformy: Safari Downloads (popover z toolbara) + okno postępu Findera. Użytkownik potrzebuje trzech poziomów szczegółowości i każdy ma swoje miejsce:

1. **Że coś trwa / że coś padło** → pierścień postępu w toolbarze każdego okna, pasek postępu i plakietka z liczbą błędów na ikonie w Docku.
2. **Co trwa i ile jeszcze** → popover z toolbara (ostatnie i aktywne zadania).
3. **Pełna kontrola** → okno Transfers (⌥⌘L, `Window ▸ Transfers`).

### 6.2 Model: zadanie (job) → elementy

- Jedno przeciągnięcie / jedno polecenie = **jedno zadanie**. Zadanie z jednym plikiem to jeden wiersz. Zadanie z folderem lub wieloma plikami to wiersz zbiorczy z trójkątem rozwijania (elementy ładowane leniwie; przy 18 tys. plików rozwijanie pokazuje najpierw błędy, potem aktywne, potem resztę — wirtualizowana lista).
- Typy zadań: Upload, Download, Copy/Move (serwerowe lub „via this Mac”), Delete (wsadowe), Apply Metadata — wszystkie długie operacje trafiają w jedno miejsce.
- Stany: `Waiting` → `Preparing` (liczenie/listowanie: `counting items…`) → `Transferring` → `Completed` | `Paused` | `Failed` | `Stopped` | `Waiting for network` | `Needs attention` (konflikt nazw czeka na decyzję).

### 6.3 Wiersz zadania

- Ikona (kierunek / folder / stan), nazwa, cienki pasek postępu, linia statusu: `1.43 GB of 2.31 GB — 18.2 MB/s — about 50 seconds`. W oknie dodatkowo cel/źródło i dla multipart `part 91 of 148`.
- Przyciski okrągłe po prawej (jak Safari): `pause`/`resume`, `stop` (x); po zakończeniu lupa `Show in Finder` (download) lub `Show in Bucket` (upload); po błędzie `retry`.
- Błąd: czerwona linia z ludzkim komunikatem (`Access Denied — you can’t write to “acme-backups”`); klik w wiersz → popover ze szczegółami (kod, request ID, przycisk `Copy Details`).
- Menu kontekstowe: `Pause`/`Resume`, `Stop`, `Retry`, `Show in Finder`, `Show in Bucket`, `Copy S3 URI`, `Remove from List`.
- Zadanie zbiorcze z częściowymi błędami kończy się stanem `Completed with 2 errors` (żółty), z akcją `Retry Failed`.

### 6.4 Popover

Nagłówek `Transfers` + `Pause All`/`Resume All` + `Clear` (usuwa zakończone). Do ~6 wierszy, przewijany; stopka: `3 active · 24.6 MB/s` i `Show Transfers Window`. Pusty: `No Transfers`. Popover otwiera się automatycznie **tylko** przy pierwszym transferze w życiu aplikacji (nauka, gdzie to jest) — potem nigdy sam.

### 6.5 Okno Transfers

Pojedyncze okno pomocnicze (nie karta). Toolbar: tytuł + podtytuł zbiorczy, filtr segmentowy `All · Active · Failed · Done`, `Pause All`, menu `More` (`Retry All Failed`, `Clear Completed`, `Transfer Settings…`). Lista jak wyżej z rozwijaniem. Stopka: bieżąca współbieżność i limit prędkości (klik → Settings ▸ Transfers), `Retry All Failed`.

### 6.6 Zachowanie

- **Multipart**: automatycznie powyżej progu (domyślnie 16 MB); rozmiar części `Automatic` (dobierany tak, by zmieścić się w 10 000 części), współbieżność części osobno od współbieżności plików.
- **Pause/Resume**: upload — zatrzymuje po bieżących częściach, zachowuje `UploadId` i listę części; download — zapis do `nazwa.download` (pakiet jak w Safari) i wznowienie przez `Range`. Jeśli obiekt źródłowy zmienił ETag — wznowienie zaczyna od zera z adnotacją.
- **Trwałość**: kolejka, historia i stan multipart są zapisywane; zachowanie po ponownym uruchomieniu — 6.8.
- **Retry**: automatyczny z wykładniczym backoffem (domyślnie 3 próby na element/część) dla błędów sieciowych, 5xx i throttlingu (`SlowDown` dodatkowo zmniejsza współbieżność na czas zadania); błędy 4xx (uprawnienia, brak klucza) nie są ponawiane automatycznie.
- **Sieć**: utrata sieci → `Waiting for network`, zerwany tunel SSH → `Waiting for tunnel`; wznowienie automatyczne. Uśpienie Maca jest blokowane (power assertion) tylko podczas aktywnych transferów.
- **Zamykanie aplikacji** przy aktywnych transferach: alert `Transfers are in progress.` — `Quitting pauses 3 transfers. They can be resumed next time you open Bucketeer.` `[Quit] [Cancel]`.
- **Zatrzymanie uploadu multipart** wykonuje AbortMultipartUpload (sprzątamy po sobie). Osierocone uploady (z awarii lub innych narzędzi) są widoczne w Bucket Settings ▸ General ▸ `Incomplete Uploads: 4 (1.2 GB)` `[Clean Up…]` — z sugestią reguły lifecycle.
- **Integralność**: sprawdzanie sum (CRC/MD5 — wg tego, co serwer przyjmuje i zwraca) — włączone domyślnie.
- **Powiadomienia**: systemowe powiadomienie po zakończeniu zadania, tylko gdy aplikacja nie jest na pierwszym planie; błędy zawsze. Dock: pasek postępu na ikonie, plakietka z liczbą nieobsłużonych błędów, podskok ikony raz przy zakończeniu w tle.
- **Download — dokąd**: `Download` (⇧⌘D) → folder z ustawień (domyślnie `~/Downloads`, dostępny w piaskownicy bez pytania); `Download To…` (⌥⇧⌘D) → `NSOpenPanel`. Każdy inny folder docelowy wymaga zgody użytkownika, którą **zapamiętujemy** (zakładka security-scoped, 9.8), żeby wznawialne pobierania przetrwały restart. Struktura folderów zachowana.
- **Upload**: `Upload…` (⌘U) → `NSOpenPanel` (pliki i foldery, wielokrotny wybór); `Upload with Options…` (⌥⌘U, albo ⌥ przy upuszczaniu) → arkusz opcji (6.7). Pakiety (`.app`, `.pages`) wysyłane jako foldery — z pytaniem przy pierwszym razie. Dla źródeł uploadu (wybranych lub upuszczonych) tworzymy zakładki security-scoped na czas życia zadania, żeby wznowienie po restarcie nie wymagało ponownego wskazywania plików.

### 6.7 Opcje uploadu i szyfrowanie [M13]

**Skąd bierze się ustawienie (od najsłabszego do najmocniejszego):**
1. **Domyślne serwera/bucketa** — nie wysyłamy żadnych nagłówków; decyduje konfiguracja bucketa. To ustawienie fabryczne (`Bucket Default`).
2. **Domyślne konta** — Settings ▸ Accounts ▸ zakładka `Uploads`.
3. **Domyślne bucketa** — Bucket Settings ▸ General ▸ `Upload Defaults`. Zapisane lokalnie w aplikacji (to nie jest konfiguracja serwera — podpis: `Used by Bucketeer on this Mac only.`).
4. **Jednorazowo** — `Upload with Options…` (⌥⌘U): arkusz przed wysyłką, z checkboxem `Remember as default for “<bucket>”`.

Zwykły upload (⌘U, drag & drop, ⌘V) używa po cichu ustawienia efektywnego; wiersz zadania w Transfers pokazuje je w szczegółach (`SSE-KMS · alias/prod-assets`).

**Kontrolki (wszędzie te same):**
- `Storage Class` — combo box jak w 8.3, z pozycją `Bucket Default`.
- `Encryption` — popup: `Bucket Default` · `SSE-S3 (AES-256)` · `SSE-KMS`.
- Dla SSE-KMS: `KMS Key` — combo box z wolnym tekstem (ARN, ID lub alias) i listą `Recently used with this account`; puste = domyślny klucz KMS serwera. Checkbox `Use S3 Bucket Key`. **Nie odpytujemy API KMS** (zasada „tylko protokół S3”), więc nie ma listy kluczy do wyboru — klucz weryfikuje serwer przy wysyłce.
- SSE-C — post-MVP.

**Błędy:** odrzucenie klucza lub trybu (`KMS.NotFoundException`, `AccessDenied` na kluczu, `InvalidArgument`, `NotImplemented`) pokazuje się na zadaniu ludzkim zdaniem + `Show Details`. Pierwszy taki błąd **wstrzymuje całe zadanie** (`Paused — the server rejected the encryption settings`) z akcjami `Change Options…` i `Retry` — nie produkujemy tysiąca identycznych błędów. `NotImplemented` jest zapamiętywany dla konta (sekcja 13) i opcja SSE-KMS dostaje wyjaśnienie pod kontrolką.

**Kopie po stronie serwera** (copy, move, rename, zmiana metadanych) **zachowują szyfrowanie obiektu źródłowego** — jawnie wysyłamy te same parametry, bo inaczej CopyObject zastosowałby domyślne bucketa i po cichu zmienił klucz.

### 6.8 Po ponownym uruchomieniu — przerwane transfery [M13]

- Historia i kolejka przetrwają zamknięcie i awarię aplikacji (zakres historii wg `Remove finished items`).
- Niedokończone zadania wracają jako `Interrupted` (wstrzymane) i **nie startują same**, chyba że włączono `Resume transfers on launch`.
- Sygnalizacja bez modala: ikona Transfers w toolbarze ze znaczkiem pauzy, w status barze okna głównego `3 transfers were interrupted — Resume All`, a w oknie i popoverze Transfers baner `3 transfers were interrupted when Bucketeer quit. Finished parts were kept.` `[Review] [Resume All]`. Baner znika po wznowieniu lub usunięciu zadań.
- **Wznowienie uploadu multipart:** sprawdzamy, czy plik lokalny się nie zmienił (rozmiar + data modyfikacji) i czy `UploadId` nadal istnieje (ListParts); dosyłamy tylko brakujące części. Wiersz: `Interrupted — 1.43 GB of 2.31 GB · 91 of 148 parts already on the server`.
  - Plik lokalny zmieniony → `Can’t resume — the local file changed since the upload started` + `Start Over`.
  - `NoSuchUpload` (np. sprzątnięty przez regułę lifecycle) → automatyczny start od zera z adnotacją `Restarted — the unfinished upload was removed on the server`.
  - Brak dostępu do źródła → `Needs access to the source file` + `Locate…`.
- **Wznowienie pobierania:** z pakietu `.download` przez `Range`, jeśli ETag obiektu się nie zmienił; inaczej od zera z adnotacją.
- **Utracony dostęp do folderu docelowego** (zgoda cofnięta, folder przeniesiony, zakładka nieaktualna): `Needs access — Bucketeer can’t write to “<path>” any more` z przyciskami `Grant Access…` i `Choose Another Folder…`. Odmontowany wolumin to osobny, samonaprawiający się stan: `Waiting for “Archive” to be connected`.
- `Resume All` wznawia wszystko, co nie wymaga decyzji; pozycje wymagające uwagi zostają z własnymi przyciskami, a baner zmienia się na `2 transfers need your attention`.

---

## 7. Wersjonowanie

### 7.1 Ustawienie na buckecie — Bucket Settings ▸ Versioning

- Stan pokazany słownie, nie przełącznikiem: `Versioning: Enabled` / `Suspended` / `Off (never enabled)`, z opisem skutków w jednym akapicie.
- Akcja jako **przycisk z potwierdzeniem**, nie toggle: `Enable Versioning…` / `Suspend Versioning…` / `Resume Versioning…`. Powód: toggle sugeruje błahą, symetryczną zmianę; tymczasem wersjonowania nie da się wyłączyć (tylko zawiesić), a włączenie zmienia koszty i semantykę usuwania.
- Arkusz włączenia: `Enable versioning for “x”?` — `Every overwrite and delete will keep the previous version. Versioning can be suspended later, but not turned off. Storage costs grow unless you add a lifecycle rule for old versions.` `[Enable] [Cancel]` + checkbox `Also add a rule to delete old versions after [30] days` (tworzy szkic reguły w Lifecycle — nie zapisuje go sam).
- Tylko odczyt: `MFA Delete: Enabled/Disabled` — pokazywane tylko wtedy, gdy odpowiedź GetBucketVersioning zawiera ten element. Jeśli serwer odrzuci zmianę stanu (np. bucket z Object Lock nie pozwala zawiesić wersjonowania), pokazujemy jego błąd w arkuszu (`The server didn’t allow this change.` + `Show Details`) i zapamiętujemy to dla bucketa: przycisk staje się wyłączony z tym samym wyjaśnieniem.
- Brak uprawnień (403 na GetBucketVersioning): `Versioning status isn’t available — access denied.`; tryb Show Versions pozostaje dostępny do próby.

### 7.2 Tryb „Show Versions” [M5]

- `View ▸ Show Versions` — skrót **⇧⌘.** (świadoma analogia do „pokaż ukryte pliki” w Finderze: wersje to ukryta warstwa tej samej listy). Stan per okno/karta; nie jest zapamiętywany między bucketami.
- Wyłączony (wyszarzony z podpowiedzią) w bucketach, w których wersjonowanie nigdy nie było włączone.
- Po włączeniu:
  - **Baner zakresu** pod paskiem ścieżki: `Showing all versions and delete markers` `[Done]`. Tryb zmienia znaczenie Delete, więc musi być stale widoczny.
  - Tabela staje się **konspektem** (outline): wiersz = klucz, z trójkątem rozwijania i dopiskiem `— 3 versions`; dzieci = wersje, od najnowszej. Klucze z jedną wersją nie mają trójkąta. ⌥-klik w trójkąt rozwija wszystkie.
  - Kolumny: Name · Version ID (monospace, obcinany w środku) · Last Modified · Size (+ opcjonalnie Storage Class).
  - Wersja bieżąca ma plakietkę `Current`. `Version ID = null` (obiekty sprzed włączenia) pokazujemy jako `null`, zgodnie z API.
  - **Delete marker** to osobny wiersz z ikoną przerywanego okręgu i nazwą `Delete Marker`. Klucz, którego bieżącą „wersją” jest marker, jest wyszarzony i ma plakietkę `Deleted` (nie polegamy na samym kolorze).
  - Foldery nadal działają jako nawigacja; pojawiają się też foldery zawierające wyłącznie usunięte obiekty (wyszarzone).
- Stronicowanie: ListObjectVersions, te same reguły co w 3.6 (wersje jednego klucza mogą przyjść na dwóch stronach — grupa dociąga się do końca, zanim pokażemy liczbę wersji).

### 7.3 Akcje na wersjach

| Akcja | Gdzie | Zachowanie |
|---|---|---|
| `Restore This Version` | wersja niebieżąca | Kopiuje wybraną wersję jako nową bieżącą (CopyObject z `versionId`). Nic nie ginie; bez potwierdzenia; cofalne. |
| `Remove Delete Marker` (menu: `Undelete`) | delete marker będący bieżącym | Usuwa marker → poprzednia wersja znów jest bieżąca. Bez potwierdzenia; nie niszczy danych. |
| `Download This Version` | każda wersja z danymi | Nazwa pliku: `name (2026-12-02 19.40).ext`. |
| `Delete Version Permanently…` (⌥⌘⌫) | każda wersja / marker | Alert (5.1). Nieodwracalne. |
| `Delete` (⌘⌫) na wierszu klucza w trybie wersji | klucz | Jak poza trybem: dodaje delete marker (cofalne). |
| `Copy Version ID` | każda wersja | — |

„Restore” celowo **nie** usuwa nowszych wersji (tak robi część narzędzi) — to byłaby destrukcja ukryta pod przyjazną nazwą.

---

## 8. Lifecycle [M6]

### 8.1 Bucket Settings ▸ Lifecycle — lista reguł

- Tabela: `On` (checkbox) · `Name` (ID reguły) · `What it does` — **zdanie w języku naturalnym** generowane z reguły (`app/ → Glacier IR after 30 days, delete after 365 days`).
- Pod tabelą `+` / `−` / `⋯` (Duplicate, Move Up/Down — kolejność tylko porządkowa, `Export XML…`, `Import XML…`).
- Dwuklik / Return = edycja w arkuszu. Pusta lista: `No Lifecycle Rules` — `Rules automatically move or delete objects as they age.` `[Add Rule…]` oraz gotowe szablony w menu przycisku: `Delete old versions after 30 days`, `Abort incomplete uploads after 7 days`, `Expire objects under a prefix…`.
- **Model zapisu: szkic + jawne `Save to Bucket…`.** PutBucketLifecycleConfiguration zastępuje całą konfigurację naraz i skutki (kasowanie danych) są odroczone i nieodwracalne — autosave jest tu niedopuszczalny. Stopka okna: `Unsaved changes — 1 rule edited` · `Revert` · `Save to Bucket…`.
- `Save to Bucket…` pokazuje arkusz-podsumowanie: lista zmian (`Added`, `Changed`, `Removed`) w formie zdań, a jeśli którakolwiek aktywna reguła usuwa dane — wyróżniony akapit: `These rules will permanently delete objects. Deletion happens automatically on the server and can’t be undone.` `[Save] [Cancel]`.
- Zamknięcie okna z niezapisanymi zmianami: standardowy arkusz `Save / Don’t Save / Cancel`.
- **Reguły nieobsługiwane przez edytor** (elementy XML, których UI nie zna — np. z nowszego API albo rozszerzenia konkretnego serwera): wiersz z plakietką `Custom` — tylko podgląd XML, włącz/wyłącz, usuń. Przy zapisie są przenoszone bez zmian (round-trip). Nigdy nie gubimy po cichu pól, których nie rozumiemy.
- Współbieżna zmiana z zewnątrz: przed zapisem porównujemy z aktualną konfiguracją; jeśli się różni — alert:
  - Tytuł: `The lifecycle rules of “<bucket>” changed on the server.`
  - Tekst: `Someone changed them after you opened this window. Reload from Server discards your edits. Overwrite replaces the server’s rules with yours.`
  - Przyciski: `Cancel` (domyślny — Return i Esc; wraca do szkicu, nic nie zmienia) · `Reload from Server` (porzuca szkic i wczytuje reguły z serwera) · `Overwrite` (`role: .destructive`). `Reload from Server` i `Overwrite` nie mają skrótów — oba coś niszczą, więc żaden nie może być pod Return (zasada 4, sekcja 14.2).
  - Przycisku `Review Changes` nie ma: porównanie reguł lokalnych z serwerowymi to funkcja po MVP; do tego czasu nie obiecujemy przeglądu, którego nie ma.

### 8.2 Edytor reguły (arkusz)

Sekcje (GroupBox), każda akcja to checkbox z polami w tej samej linii — reguła czyta się jak zdania:

1. **Name** + przełącznik `Enabled`.
2. **Applies to**: ( ) `All objects in the bucket` · (•) `Objects matching:` → `Prefix` (pole, monospace; podpowiedź z istniejących prefiksów), `Tags` (tokeny `key = value`, `Add Tag`), `Size` (popup: `Any size` / `Larger than…` / `Smaller than…` / `Between…`).
3. **Current versions**:
   - ☐ `Move to [storage class] after [N] days` — **storage class to combo box** (opis w 8.3); przycisk `+` dodaje kolejne przejście (kaskada).
   - ☐ `Delete after [N] days` (popup: `days since creation` / `on date…`). W buckecie wersjonowanym etykieta zmienia się na `Expire (add delete marker) after [N] days` — bo to faktycznie robi.
4. **Noncurrent versions**:
   - ☐ `Move to [storage class] after [N] days` (ten sam combo box)
   - ☐ `Permanently delete after [N] days, keeping the newest [K] versions`
   - ☐ `Remove expired delete markers`
5. **Cleanup**: ☐ `Abort incomplete multipart uploads after [N] days`.
6. **Podsumowanie** — ramka informacyjna z pełnym zdaniem: `Objects under app/ tagged env=prod move to Glacier Instant Retrieval 30 days after creation and are permanently deleted after 365 days.` Słowa „permanently deleted” pogrubione.
7. Stopka: link `View XML` (popover tylko do odczytu z przyciskiem Copy) · `Cancel` · `Done` (wraca do listy; nic nie zapisuje na serwerze).

Walidacja po stronie aplikacji obejmuje **tylko to, co wynika ze schematu S3 i ze stanu bucketa**, nigdy reguły biznesowe konkretnego dostawcy:
- przynajmniej jedna akcja; unikalna nazwa; N ≥ 1; data w poprawnym formacie; niepusta nazwa klasy przy zaznaczonym przejściu;
- `Remove expired delete markers` wyklucza się z `Delete after N days` w tej samej regule (to ten sam element XML) — wyszarzenie z wyjaśnieniem;
- sekcja **Noncurrent versions** w buckecie, w którym wersjonowanie nigdy nie było włączone (wiemy to z GetBucketVersioning): wyłączona z tekstem `Versioning has never been enabled on “x”, so there are no noncurrent versions.` + link `Versioning Settings…`;
- ostrzeżenie (nie błąd) o nakładaniu: `Overlaps with rule “cleanup-uploads” (same prefix).`

Wszystko inne (minimalne okresy przejść, dozwolone kierunki klas, łączenie filtra tagów z konkretnymi akcjami, liczba przejść w regule, nieznana klasa) **ocenia serwer przy zapisie** — patrz 8.3.

### 8.3 Jeden edytor dla każdego serwera [M6]

- **Storage class = combo box.** Wolny tekst (monospace, nazwy w formie API, np. `GLACIER_IR`) + lista podpowiedzi w dwóch grupach: `Seen on this server` (klasy zaobserwowane w listingach i regułach tego konta — tak pojawiają się np. zdalne tiery MinIO w rodzaju `COLD-HDD`) oraz `Standard S3 storage classes` (`STANDARD_IA`, `ONEZONE_IA`, `INTELLIGENT_TIERING`, `GLACIER_IR`, `GLACIER`, `DEEP_ARCHIVE`, z czytelną nazwą obok). Pod polem: `Type any storage class or tier name your server accepts. The server validates it when you save.`
- Dzięki temu tiery MinIO i klasy innych implementacji „po prostu działają” jako nazwy klas — bez admin API, bez osobnego trybu edytora, bez plakietki dostawcy.
- **Błąd przy `Save to Bucket…`**: jeśli serwer odrzuci konfigurację, pokazujemy arkusz `The server didn’t accept these rules` — `“<host>” rejected the lifecycle configuration. Nothing was changed on the bucket.` z rozwijanym `Details` (operacja, status HTTP, `Code`, `Message`, `RequestId` — dosłownie z odpowiedzi, do zaznaczenia) oraz `Copy Details` i `Edit Rules`. Szkic zostaje nietknięty. Jeśli komunikat serwera wskazuje ID reguły, ta reguła dostaje na liście znacznik ostrzeżenia.
- **Lifecycle w ogóle nieobsługiwany** (`NotImplemented` / `MethodNotAllowed` na GetBucketLifecycleConfiguration): zakładka pokazuje stan `Lifecycle Isn’t Available` z `Show Details` [M8]; wynik jest zapamiętany dla konta + bucketa (sekcja 13).
- `NoSuchLifecycleConfiguration` to nie błąd, tylko pusta lista.
- Nieznane elementy w istniejących regułach → reguły `Custom` (round-trip, 8.1).

---

## 9. Konta i połączenia [M3] [M10] [M11]

### 9.1 Gdzie

- Lista i edycja: **Settings ▸ Accounts** (lista po lewej, szczegóły po prawej, `+`/`−` pod listą) — [M7].
- Dodawanie: arkusz `Add Account` — z Settings, z menu `File ▸ Add Account…`, z `+` w sidebarze i ze stanu pustego. Arkusz jest przyczepiony do okna, z którego go wywołano.

### 9.2 Arkusz Add Account — przebieg

**Krok 1 — typ konta** [M3]: `Amazon S3` · `MinIO` · `Other S3-Compatible` · `Import from ~/.aws…` (z licznikiem znalezionych profili). `[Cancel] [Continue]`. Podtytuł arkusza mówi wprost: `The type only sets defaults (endpoint, addressing style, region). Every account speaks the same S3 API.` Typ to **preset wartości domyślnych** — po utworzeniu konta wszystkie pola są edytowalne, a funkcje aplikacji nie zależą od typu.

| Preset | Endpoint | Addressing (Automatic) | Region | Układ formularza |
|---|---|---|---|---|
| Amazon S3 | standardowy AWS (pole ukryte w Advanced) | virtual-hosted | `us-east-1`, regiony bucketów wykrywane | klucze na wierzchu, reszta w Advanced |
| MinIO | wymagany, pełny URL | path-style | `us-east-1` | endpoint na wierzchu; Region / Addressing / Certificate widoczne |
| Other S3-Compatible | wymagany, pełny URL | path-style (bezpieczny wybór; przełączalny) | puste → `us-east-1`; podpowiedź `auto` dla R2 | jak MinIO + combo `Region` z wolnym tekstem |

**Krok 2 — formularz** (wspólny, różni się tylko tym, co jest zwinięte):
- `Name`, `Endpoint` (pełny URL: `https://minio.example.com` lub `http://host:9000`; wpisanie samego hosta dokleja `https://`), `Access Key ID`, `Secret Access Key` (secure field; wklejenie pary w formacie CSV z konsoli rozpoznawane automatycznie), `Session Token` (opcjonalne, w Advanced).
- `Region`, `Addressing Style` (9.3), `Certificate` (9.5), `Default Bucket` (dla kluczy bez ListBuckets).
- `SSH Tunnel` — checkbox odsłaniający pola tunelu (9.7).

**Import from ~/.aws**
- Tabela profili z `~/.aws/config` i `~/.aws/credentials`: checkbox · Profile · Type (`Access keys` / `IAM Identity Center (SSO)` / `Assume role` / `credential_process`) · Region.
- **Profile zawsze pozostają powiązane z plikiem.** Aplikacja czyta profil przy każdym użyciu (rotacja kluczy i `aws sso login` z terminala działają dalej); kluczy **nie kopiujemy do Keychain** i nie ma takiej opcji. Pod tabelą: `Profiles stay linked to ~/.aws. Bucketeer reads them when needed and never copies the keys.` Kto chce niezależnej kopii, dodaje zwykłe konto `Amazon S3` z kluczami.
- W Settings ▸ Accounts konto z profilu pokazuje zamiast pól kluczy: `Credentials: AWS profile “staging” (~/.aws)` + `Reveal in Finder`. Zniknięcie profilu z pliku → glif błędu na koncie i `Profile “staging” was not found in ~/.aws.`
- SSO: logowanie przez przeglądarkę (`Sign In…` → otwiera domyślną przeglądarkę, w aplikacji arkusz `Waiting for sign-in in your browser…` z kodem urządzenia i `Cancel`). Wygasła sesja → glif na koncie + wiersz `Sign In to Load Buckets…`; nigdy modal znienacka.
- **Assume role jest w MVP:** profil z `role_arn` + `source_profile` (także łańcuch przez kilka profili; honorujemy `external_id`, `role_session_name`, `duration_seconds`, `region`). Aplikacja sama wywołuje STS AssumeRole poświadczeniami profilu źródłowego i odświeża sesję przed wygaśnięciem. Kolumna Type pokazuje `Assume role via “base”`. STS i SSO to jedyne miejsca, w których wychodzimy poza protokół S3 — są warunkiem użycia profili AWS, nie funkcją przeglądarki.
- **Poza MVP, widoczne jako wyszarzone z powodem:** profil z `mfa_serial` (`Requires MFA — not supported yet`), `credential_process` (`Uses credential_process — not supported yet`), `web_identity_token_file`. Jeśli powiązany profil zacznie ich wymagać później (plik się zmienił), konto pokazuje ten sam tekst jako błąd z `Show Details`.
- **Piaskownica:** odczyt `~/.aws` wymaga jednorazowej zgody użytkownika — przebieg w 9.8.

**Wspólne**
- `Test Connection` — wynik w stopce arkusza: `Connected — 12 buckets` (zielony znaczek) lub ludzki opis błędu z `Show Details`; z tunelem SSH dwa etapy osobno (9.7). `Add Account` nie wymaga testu, ale wykonuje go sam przy zapisie; nieudany test → `Add Anyway` / `Go Back`.
- Sekrety (klucz tajny, hasło SSH, passphrase klucza) wyłącznie w Keychain (login keychain, elementy per konto, widoczne w Keychain Access jako `Bucketeer: <nazwa konta>`). Pole sekretu po zapisaniu nigdy nie jest odczytywane do UI — tylko `Change…`.
- Przycisk `?` (help) otwiera stronę pomocy dla danego kroku.

**Settings ▸ Accounts — szczegóły konta w czterech zakładkach** [M7]: `Account` (nazwa, endpoint, poświadczenia, default bucket, status + Test Connection) · `Connection` (region, addressing style, HTTP/certyfikat) · `SSH Tunnel` · `Uploads` (domyślna klasa storage i szyfrowanie — 6.7). Wzorzec z Mail (Account Information / Server Settings). W arkuszu dodawania wszystko jest w jednym formularzu z progresywnym odsłanianiem, bo tam liczy się jeden przebieg „wypełnij → Test → Add”; w ustawieniach konto ma już stan (zaufany certyfikat, klucz hosta SSH, status tunelu), który potrzebuje miejsca i nie powinien wydłużać głównej zakładki.

### 9.3 Addressing Style

Popup: `Automatic` · `Path-style` · `Virtual-hosted-style`. Pod spodem **zawsze żywy podgląd tego, co faktycznie zostanie użyte**: `Automatic uses path-style for this server: http://s3.example.net:9000/bucket/key`. Reguły Automatic zależą od endpointu, nie od „dostawcy”: endpoint w domenie AWS → virtual-hosted; każdy inny endpoint → path; virtual-hosted + nazwa bucketa z kropką + HTTPS → path dla tego bucketa (certyfikat wildcard nie obejmuje kropek). Przycisk `?` z popoverem wyjaśniającym różnicę w trzech zdaniach. Wybór `Virtual-hosted-style` dla adresu IP → błąd walidacji inline (`Virtual-hosted style needs a DNS name, not an IP address.`).

### 9.4 Plain HTTP — ostrzeżenie wyraźne, ale nie natrętne [M2] [M3]

Założenie: HTTP do lokalnego MinIO to codzienność dewelopera, nie anomalia. Nie karzemy za to modalami, ale też nie pozwalamy o tym zapomnieć.

**Moment zgody (raz, w arkuszu konta):**
- Wpisanie endpointu `http://…` pokazuje pod polem **ramkę ostrzegawczą** (żółta, trójkąt): **`This connection is not encrypted`** — `Data and request details are sent in the clear and can be read or modified by others on the network. Use only on networks you trust.` oraz checkbox `Allow unencrypted connection (HTTP) for this account`. Dopóki nie zaznaczony — `Add Account` jest wyłączony. Checkbox *jest* potwierdzeniem; nie ma dodatkowego alertu.
- Treść jest rzetelna technicznie: przy SigV4 klucz tajny nie jest przesyłany, ale treść obiektów, nazwy, nagłówki i tokeny sesji — tak. Popover mówi to wprost (`Your secret key itself is not transmitted.`), bez straszenia na wyrost.
- **HTTP jest dozwolone do dowolnego hosta — zawsze za zgodą** (checkbox). Nie ma twardej blokady adresów publicznych.
- **Loopback** (`localhost`, `127.0.0.1`, `::1`): zamiast ostrzeżenia neutralna notka `Unencrypted connection to this Mac.`, checkbox zaznaczony z góry. Ruch nie opuszcza komputera — ostrzeganie byłoby szumem uczącym ignorowania ostrzeżeń.
- **Sieć prywatna** (adresy RFC 1918, link-local, `.local`): ta sama neutralna, szara notka — `Unencrypted connection on your local network.` — ale checkbox zgody trzeba zaznaczyć samemu, bo ruch opuszcza komputer.
- **Przez tunel SSH**: neutralna notka `Encrypted by SSH up to “<ssh host>”, unencrypted from there to the endpoint.`
- Preset `Amazon S3` ze standardowym endpointem nie ma pola endpointu, więc i ścieżki HTTP; pojawia się ona dopiero po wpisaniu własnego endpointu `http://` w Advanced.

**Potem — stałe, pasywne wskaźniki (jak „Not Secure” w Safari):**
- pomarańczowa otwarta kłódka przy nazwie konta w sidebarze i w pierwszym segmencie paska ścieżki,
- podtytuł okna: `Not Encrypted — s3.example.net:9000` (zamiast `bucket — region`),
- w Settings ▸ Accounts: wiersz konta `MinIO · Not Encrypted` i mała ramka w szczegółach.
- Kłódka jest przyciskiem: popover z wyjaśnieniem i `Connection Settings…`.
- Żadnych banerów na całą szerokość, żadnych alertów przy starcie, żadnego „Don’t show again”. Dla loopbacku, sieci prywatnej i tunelu SSH wskaźniki są szare, nie pomarańczowe.

**ATS**: połączenia HTTP wymagają wyjątku App Transport Security — technicznie to decyzja zespołu, ale UX zakłada, że działa dla dowolnego hosta wskazanego przez użytkownika.

### 9.5 Certyfikat self-signed [M3]

- Przy pierwszym połączeniu z niezaufanym certyfikatem — arkusz (wzorzec Safari/Mail): `Bucketeer can’t verify the identity of “minio.internal”` + powód (`self-signed` / `expired` / `name mismatch` / `unknown issuer`), skrót danych certyfikatu, `Show Certificate` (systemowy panel certyfikatu), `Cancel`, `Trust for This Account`.
- Zaufanie = **przypięcie odcisku certyfikatu do konta** (nie globalne wyłączenie weryfikacji, nie dodanie do systemowego Keychain jako zaufanego roota). Zmiana certyfikatu na serwerze → arkusz ponownie, z dopiskiem `The certificate for this server has changed.`
- Checkbox `Trust this server’s self-signed certificate` w ustawieniach konta odzwierciedla ten stan i pozwala go cofnąć (`Trusted: SHA-256 3A:9F:… — expires 14 Mar 2027` `[Show…] [Stop Trusting]`). Dla HTTP wyszarzony: `Not applicable to HTTP connections.`
- Zaufany self-signed nie generuje stałych wskaźników (połączenie jest szyfrowane); tylko informacja w ustawieniach konta.

### 9.6 Usuwanie konta

`−` w Settings ▸ Accounts: alert `Remove “x”?` — `The access keys will be deleted from your keychain. Buckets and objects aren’t affected.` (dla konta z profilu `~/.aws`: `The profile in ~/.aws isn’t changed.`) Jeśli są aktywne transfery konta: `…and 2 transfers will be stopped.`

### 9.7 Tunel SSH (jump hosts) [M10]

Każdy typ konta może łączyć się przez jeden lub kilka hostów SSH — typowo do MinIO/Silo/Ceph dostępnego tylko z sieci wewnętrznej.

**Założenia techniczne (nie rozbudowywać w UI):**
- Tunel to dynamiczne przekierowanie (SOCKS) przez połączenie SSH. Oryginalna nazwa hosta S3, walidacja certyfikatu TLS i adresowanie virtual-hosted działają bez zmian. Dlatego **nie pytamy o port lokalny**, a pole `Endpoint` pozostaje prawdziwym endpointem S3 — takim, jak widzi go ostatni host SSH.
- Implementacja na **wbudowanej bibliotece SSH** (bez `/usr/bin/ssh`). Konsekwencje dla UX: `~/.ssh/config` i `known_hosts` nie są czytane; wszystko, czego tunel potrzebuje, jest w ustawieniach konta.

**Gdzie:** w arkuszu konta sekcja `SSH Tunnel` — checkbox `Connect through SSH tunnel` odsłaniający pola w tym samym formularzu (`Test Connection` obejmuje wszystkie etapy). W Settings ▸ Accounts — osobna zakładka `SSH Tunnel` (uzasadnienie w 9.2).

**Łańcuch hostów (ProxyJump)**
- Tabela `Jump Hosts`: `#` · `Host` · `User` · `Sign-in`, z `+` / `−` pod spodem i zmianą kolejności przeciąganiem. Jeden wiersz to zwykły tunel; kolejne tworzą łańcuch — każde następne połączenie SSH idzie przez poprzednie.
- Pod tabelą zawsze czytelna trasa: `Route: This Mac → bastion.example.com → gw.internal → minio.internal:9000`.
- Pola poniżej dotyczą **zaznaczonego hosta** (master–detail w jednym formularzu). Każdy host ma własne: adres i port, użytkownika, uwierzytelnianie i zaufany klucz hosta.
- Nazwy kolejnych hostów i endpointu S3 są rozwiązywane z perspektywy hosta poprzedniego (podpowiedź pod `Endpoint`: `Resolved from the SSH host, so internal names like minio.internal work.`).
- Bez sztywnego limitu długości łańcucha; powyżej 3 hostów notka o czasie zestawiania.

**Pola hosta**
- `SSH Host` + `Port` (domyślnie 22), `User`.
- `Authentication`: kontrolka segmentowa `Password` | `Private Key` | `SSH Agent`.
  - **Password:** secure field; zapis w Keychain.
  - **Private Key:** `Key File` (ścieżka monospace + `Choose…` → `NSOpenPanel` startujący w `~/.ssh`, z plikami ukrytymi) oraz `Passphrase` (opcjonalne) z `Remember in Keychain`. Plik klucza nie jest kopiowany — pamiętamy zakładkę security-scoped do pliku (9.8). Bez zapamiętanego passphrase pytamy o nie raz na sesję.
  - **SSH Agent:** popup `Agent`: `System Agent` (gniazdo z `SSH_AUTH_SOCK`) · `1Password` (gniazdo agenta 1Password) · `Other Socket…` (wskazanie pliku gniazda). Obok stan: `3 keys available` / `Agent not running` / `Locked — unlock 1Password`. Pierwsze użycie gniazda wymaga zgody na dostęp do jego folderu (9.8). Opcjonalne pole `Use key` (popup z komentarzami kluczy z agenta; domyślnie `Any`), żeby nie wyczerpać limitu prób na serwerze.
- `Host Key`: `Not verified yet — you’ll be asked on first connection.` albo `ED25519 SHA256:k3Jx…UvM — trusted 6 Dec 2026` z `Forget` (w Settings).

**Poza MVP:** import aliasów z `~/.ssh/config` oraz uwierzytelnianie keyboard-interactive / kody 2FA. Jeśli serwer zażąda keyboard-interactive, pokazujemy jasny błąd: `“bastion.example.com” asks for a verification code, which isn’t supported yet.` + `Show Details`.

**Weryfikacja klucza hosta (TOFU, per konto i per host w łańcuchu)**
- Pierwsze połączenie z każdym hostem: arkusz `Connect to “bastion.example.com” for the first time?` — `Bucketeer hasn’t seen this SSH host before. Compare the fingerprint with one you got from your administrator before continuing.` Dane: host:port, typ klucza, pełny odcisk SHA256 (monospace, zawijany, zaznaczalny). Przyciski: `Copy Fingerprint` · `Cancel` · `Trust and Connect`. Żaden nie jest domyślny — Return niczego nie zatwierdza.
- W łańcuchu arkusze pojawiają się po kolei, z dopiskiem `Jump host 2 of 2, reached through bastion.example.com`. Anulowanie na dowolnym etapie przerywa całość.
- Zaufane klucze są zapisane przy koncie (nie globalnie).
- **Zmiana klucza:** głośny arkusz ostrzegawczy (czerwona ikona i obwódka) `The SSH host key for “bastion.example.com” has changed` — `Someone may be intercepting this connection, or the server was reinstalled. Bucketeer has disconnected and paused N transfers. Don’t continue unless you know why the key changed.` Pokazuje `Expected` / `Received` / `Trusted on`. Przyciski: `Stay Disconnected` (domyślny) · `Show Details` · `Replace Trusted Key…` (destrukcyjny, z drugim potwierdzeniem). Do czasu decyzji konto jest w stanie `Failed`, bez automatycznych ponowień.

**Test Connection — każdy etap osobno**
- Sukces: `SSH 1: connected to bastion.example.com as deploy` / `SSH 2: connected to gw.internal as ops (agent key “work-laptop”)` / `S3: 4 buckets at minio.internal:9000`. Przy jednym hoście etykieta to po prostu `SSH:`.
- Etapy po pierwszym nieudanym nie są uruchamiane (`not tested`).
- Błędy etapu SSH: `can’t reach <host>:22 (timed out)` · `connection refused` · `the server rejected the password for “deploy”` · `the server rejected the key for “deploy”` · `wrong passphrase for id_ed25519` · `can’t read key file …` / `needs access to …` (9.8) · `the agent has no keys — is 1Password unlocked?` · `<host> accepted none of the 3 agent keys for “ops”` · `<host> asks for a verification code, which isn’t supported yet` · `<host 1> refused to forward to <host 2>:22` · `host key not trusted` (anulowany arkusz).
- Błędy etapu S3: `<last host> refused to forward to minio.internal:9000` (podpowiedź: `The SSH server may not allow TCP forwarding.`) · `can’t resolve minio.internal from the SSH host` · zwykłe błędy S3/TLS.
- Każdy błąd ma `Show Details` z surowym komunikatem.

**Wskaźnik i stany tunelu**
- Wskaźnik jest celowo **dyskretny i szary** — tunel to fakt o trasie, nie ostrzeżenie: glif tunelu przy nazwie konta w sidebarze (tooltip / VoiceOver `Connected through SSH tunnel bastion.example.com`; dla łańcucha `…through 2 SSH hosts`), podtytuł okna `bucket — via bastion.example.com` (łańcuch: `via bastion.example.com +1`), wiersz konta w Settings `MinIO · via SSH tunnel`.

| Stan | Sidebar | Treść okna |
|---|---|---|
| `Connecting` | spinner zamiast glifu | podtytuł `Connecting via bastion.example.com…` (w łańcuchu `… (2 of 2)`); lista w zwykłym stanie ładowania |
| `Connected` | szary glif tunelu | normalnie |
| `Reconnecting` | spinner | lista z cache zostaje, akcje modyfikujące wyłączone; baner `Reconnecting SSH tunnel… (attempt 2)`; transfery `Waiting for tunnel` |
| `Failed` | czerwony trójkąt (klik → popover z przyczyną, nazwą hosta, na którym się nie udało, i `Reconnect`) | baner nad listą z cache albo stan `SSH Tunnel Disconnected` z `Reconnect` i `Show Details` |

- **Zachowanie:** tunel zestawiany leniwie przy pierwszym użyciu konta, jeden na konto, współdzielony przez okna i transfery; keepalive; zamykany po dłuższej bezczynności bez aktywnych transferów. Zerwanie dowolnego ogniwa zrywa cały łańcuch → automatyczne ponowienia całości z rosnącym odstępem (1, 2, 5, 15, 30 s; razem ok. 2 min), natychmiast po wybudzeniu Maca lub zmianie sieci; potem `Failed` i ręczne `Reconnect` (`Go ▸ Reconnect`). Błędy uwierzytelnienia, zablokowany agent i zmiana klucza hosta **nie** są ponawiane automatycznie. Po odzyskaniu tunelu transfery wznawiają się same.

### 9.8 Piaskownica: dostęp do folderów [M11]

Aplikacja działa w App Sandbox, więc sama nie przeczyta `~/.aws`, `~/.ssh`, gniazda agenta SSH ani nie zapisze poza `~/Downloads` i własnym kontenerem. Każdy taki dostęp to **jednorazowa, zapamiętana zgoda użytkownika** (zakładka security-scoped). Zasada UX: najpierw wyjaśnij *po co*, potem pokaż panel systemowy już ustawiony na właściwy folder, a potem nigdy więcej nie pytaj — chyba że dostęp przepadł.

**Kiedy prosimy**

| Potrzeba | Moment | Co wskazuje użytkownik |
|---|---|---|
| Import profili AWS / konto powiązane z `~/.aws` | wybór `Import from ~/.aws…` | folder `~/.aws` (odczyt profili + zapis cache SSO) |
| Plik klucza SSH | `Choose…` przy `Key File` | sam plik klucza (panel startuje w `~/.ssh`) — zwykły wybór pliku, bez arkusza wyjaśniającego |
| Agent SSH (`System Agent`, `1Password`, `Other Socket…`) | pierwszy wybór agenta | folder zawierający gniazdo agenta |
| Folder pobierania inny niż `~/Downloads` | `Download To…` lub zmiana `Save downloads to` | folder docelowy — zwykły wybór, zgoda zapamiętana |
| Źródła uploadu | wybór w panelu lub upuszczenie | nic dodatkowego — dostęp wynika z gestu; zakładki tworzymy sami na czas zadania |

**Arkusz wyjaśniający** (przed panelem, tylko dla folderów „systemowych”: `.aws`, gniazdo agenta): tytuł `Allow Bucketeer to read your AWS profiles`; tekst `Bucketeer runs in a sandbox and can’t open the .aws folder by itself. In the next step the folder is already selected — just click Grant Access.`; trzy punkty: co czytamy, co zapisujemy (cache SSO), czego nie robimy (`Never copies your keys or edits your profiles`); stopka `Remembered until you remove it in Settings ▸ Advanced ▸ Folder Access.` Przyciski: `Not Now` · `Choose Folder…` (domyślny).

**Panel systemowy:** `NSOpenPanel` z katalogiem startowym ustawionym na docelowy folder (dla `.aws` — katalog domowy z widocznymi plikami ukrytymi i zaznaczonym `.aws`), komunikatem `Select the “.aws” folder to let Bucketeer read your AWS profiles.` i przyciskiem `Grant Access`. Wybór innego folderu niż oczekiwany: sprawdzamy zawartość i w razie braku plików `config`/`credentials` pokazujemy `This folder doesn’t contain AWS profiles. Choose Again / Cancel`.

**Odmowa (`Not Now` / `Cancel`):** nic się nie psuje — import pokazuje stan `Bucketeer needs access to ~/.aws to list your profiles.` z przyciskiem `Grant Access…`; nie ponawiamy pytania samoczynnie.

**Utrata dostępu** (folder przeniesiony/usunięty, zakładka nieaktualna, uprawnienia zresetowane):
- Konto w sidebarze dostaje pomarańczowy trójkąt i tekst `Needs Access` w miejscu bucketów, z przyciskiem `Grant Access…`.
- Settings ▸ Accounts: ramka `Needs access to ~/.aws` — `Bucketeer can no longer read the profile “staging” — the folder was moved or the permission was reset. Your buckets and the profile itself are unchanged.` + `Grant Access…`.
- To samo dla klucza SSH (`Needs access to the key file id_ed25519` + `Locate…`) i agenta (`Needs access to the SSH agent`).
- Transfery — 6.8.
- Jeśli zakładkę da się odświeżyć bez udziału użytkownika (plik tylko zmienił nazwę/położenie w obrębie woluminu), robimy to po cichu.

**Zarządzanie: Settings ▸ Advanced ▸ `Folder Access`** — tabela `Folder` · `Used for` (np. `AWS profiles · 2 accounts`, `SSH key files · 1 account`, `SSH agent · 1 account`, `Downloads · 1 paused transfer`) · `Status` (`Granted` / `Needs access`), z przyciskami `Grant Access…`, `Remove`, `Show in Finder`. Notka: `Removing a folder doesn’t delete anything. Accounts or transfers that use it will ask again.` Usunięcie zgody używanej przez aktywny transfer pyta o potwierdzenie.

**Czego nie robimy:** nie prosimy o Full Disk Access, nie prosimy o cały katalog domowy „na zapas”, nie kopiujemy plików poświadczeń do kontenera.

---

## 10. Settings (⌘,) [M7]

Scena `Settings` z zakładkami w toolbarze okna.

**General**
- `New windows open:` `Last location` / `Favorites` / konkretny bucket
- `Default view:` `List` / `Columns`
- `Dates:` `Relative` / `Absolute`; `Sizes:` `Decimal (like Finder)` / `Binary (GiB)`
- **`Always confirm deletes`** (checkbox, domyślnie wyłączony) z opisem: `When off, deleting in a versioned bucket doesn’t ask — it only adds a delete marker and can be undone with ⌘Z. Deletes that can’t be undone always ask.` (5.1)
- **`Large operations:`** `Warn above [10,000] objects or [100] GB` + opis `Shows object count, size and estimated requests before starting.` (5.7)
- **`Updates:`** `Automatically check for updates` (checkbox, domyślnie włączony) + `Check Now`; pod spodem `Last checked: Today, 08:12`. Aktualizacje obsługuje Sparkle (standardowe okno z notatkami wydania; także `Bucketeer ▸ Check for Updates…`).
- Dwuklik na pliku zawsze pobiera do cache i otwiera (3.5) — bez ustawienia. Pytanie o niezapisane zmiany w inspektorze jest zawsze włączone.

**Accounts** — sekcja 9 (lista kont + zakładki `Account` · `Connection` · `SSH Tunnel` · `Uploads`).

**Transfers** — [M7]
- `Save downloads to:` (popup: `Downloads`, `Ask for each download`, `Other…` — inny folder to zapamiętana zgoda, 9.8)
- `Simultaneous transfers:` 1–16 plików (domyślnie 4); `Parts per large file:` 1–16 (domyślnie 4)
- `Use multipart above:` (16 MB); `Part size:` `Automatic` / wartości
- `Limit upload speed` / `Limit download speed` (checkbox + pole MB/s)
- `When a transfer fails:` `Retry 3 times` / `Don’t retry` / `Retry 10 times`
- `If an item already exists:` `Ask` / `Replace` / `Skip` / `Keep Both`
- `Check checksums after transfer`
- `Remove finished items:` `Manually` / `After one day` / `After one week` (historia przetrwa restart — 6.8)
- `Resume transfers on launch` (domyślnie wyłączone); `Notify when transfers finish in the background`

**Advanced**
- **`Folder Access`** — tabela zgód na foldery poza piaskownicą (9.8) [M11]
- `Create folder marker objects`
- `Guess Content-Type from file extension` (włączone)
- `Cache for opened files:` limit rozmiaru (domyślnie 2 GB) + `Clear Now`
- `Page size for listings:` 1000
- `Request timeout`, `Use system proxy` (włączone)
- `Diagnostics:` `Log requests` + `Show Log in Finder` (log w kontenerze aplikacji; zastępuje „Event log” z S3 Browser). **Brak telemetrii** — aplikacja nie wysyła żadnych danych o użyciu ani raportów awarii.
- `Forget discovered server limitations` (czyści cache z sekcji 13)
- `Reset All Warnings`

---

## 11. Pasek menu, skróty, menu kontekstowe

### 11.1 Pasek menu

**Bucketeer**
- About Bucketeer
- Settings… `⌘,`
- Check for Updates…
- Services ▸
- Hide Bucketeer `⌘H` · Hide Others `⌥⌘H` · Show All
- Quit Bucketeer `⌘Q`

**File**
- New Window `⌘N`
- New Tab `⌘T`
- New Folder `⇧⌘N`
- New Bucket… `⌥⌘N`
- Add Account…
- —
- Open `⌘O` (także `⌘↓`)
- Open in New Tab `⌃⌘O`
- —
- Upload… `⌘U`
- Upload with Options… `⌥⌘U`
- Download `⇧⌘D` (w trybie wersji i na zaznaczonej wersji: `Download This Version`)
- Download To… `⌥⇧⌘D`
- —
- Get Info `⌘I`
- Rename `↩` (wyświetlane bez skrótu w menu, jak w Finderze)
- Duplicate `⌘D`
- Calculate Size
- Add to Favorites `⌃⌘T`
- —
- Delete `⌘⌫`
- Delete Version Permanently… / Delete All Versions… `⌥⌘⌫` (zależnie od trybu)
- —
- Close Window `⌘W` (z ⌥: Close All)

**Edit**
- Undo ‹nazwa operacji› `⌘Z`
- Redo `⇧⌘Z`
- —
- Cut `⌘X` (tylko pola tekstowe)
- Copy `⌘C`
- Paste `⌘V`
- Move Item Here `⌥⌘V`
- Select All `⌘A`
- —
- Copy S3 URI `⌥⌘C`
- Copy Object URL `⌃⌘C`
- Copy Name
- [post-MVP] Copy Presigned URL… `⇧⌘C`
- —
- Find `⌘F` (fokus na polu filtra)

**View**
- as List `⌘1`
- as Columns `⌘2`
- —
- Show/Hide Sidebar `⌃⌘S`
- Show/Hide Inspector `⌥⌘I`
- Show/Hide Path Bar `⌥⌘P`
- Show/Hide Status Bar `⌘/`
- —
- Show Versions `⇧⌘.`
- —
- Sort By ▸ Name `⌃⌥⌘1` · Size `⌃⌥⌘2` · Last Modified `⌃⌥⌘3` · Storage Class `⌃⌥⌘4` · — · Ascending / Descending
- Columns ▸ (checkboxy kolumn)
- —
- Refresh `⌘R`
- Load All Items `⌥⌘R`
- Stop Loading `⌘.`
- —
- Customize Toolbar…
- Enter Full Screen `⌃⌘F` (z klawiszem fn: `fn F`)

**Go**
- Back `⌘[`
- Forward `⌘]`
- Enclosing Folder `⌘↑`
- —
- Go to Path… `⇧⌘G`
- Reconnect (aktywne, gdy konto lub tunel SSH jest rozłączone)
- —
- Favorites ▸ (lista; bez skrótów — `⌘1`/`⌘2` należą do przełącznika widoku)
- Accounts ▸ ‹konto› ▸ ‹buckety›
- Recent Locations ▸

**Bucket**
- Bucket Settings… `⇧⌘I`
- Versioning… (otwiera zakładkę)
- Lifecycle Rules… (otwiera zakładkę)
- [post-MVP] Permissions… · CORS…
- —
- Add Bucket by Name…
- Refresh Buckets `⇧⌘R`
- —
- Delete Bucket…

**Window**
- Minimize `⌘M` · Zoom
- —
- Transfers `⌥⌘L`
- Pause All Transfers / Resume All Transfers
- —
- Show Previous Tab `⌃⇧⇥` · Show Next Tab `⌃⇥` · Move Tab to New Window · Merge All Windows
- —
- Bring All to Front
- ‹lista okien›

**Help**
- Search (systemowe)
- Bucketeer Help
- Keyboard Shortcuts
- S3 Compatibility Notes
- Report an Issue…

`Get Info` (⌘I) otwiera inspektor i ustawia w nim fokus; `⌥⌘I` tylko przełącza jego widoczność — jak para ⌘I / ⌥⌘I w Finderze.

Skróty `⇧⌘.` (Show Versions), `⇧⌘D` (Download / Download This Version) oraz `⌘1`/`⌘2` (widoki) są zatwierdzone; sprawdzone pod kątem kolizji wewnątrz aplikacji i ze standardowymi skrótami systemowymi menu (jedyną kolizją były wcześniejsze `⌘1…⌘9` dla ulubionych — usunięte).

### 11.2 Skróty w tabeli (poza menu)

| Klawisz | Działanie |
|---|---|
| ↑ ↓, ⇧↑ ⇧↓ | Zaznaczanie / rozszerzanie zaznaczenia |
| → ← | Lista w trybie wersji: rozwiń / zwiń grupę. Widok kolumn: następna / poprzednia kolumna |
| ⌘↓ / ⌘↑ | Wejdź / wyjdź poziom wyżej |
| ↩ | Zmień nazwę |
| Spacja | Inspektor (post-MVP: Quick Look) |
| ⇥ / ⇧⇥ | Sidebar → tabela → inspektor → pole filtra |
| litery | Type-select |
| Esc | Anuluj edycję nazwy / wyczyść filtr / zamknij popover |
| ⌘. | Zatrzymaj ładowanie / bieżącą operację pierwszoplanową |
| ⌥ przy przeciąganiu | Kopiuj zamiast przenieść |

### 11.3 Menu kontekstowe

**Obiekt / zaznaczenie:**
`Open` · `Download` · `Download To…` · — · `Get Info` · `Rename` · `Duplicate` · — · `Copy` · `Copy S3 URI` · `Copy Object URL` · [post-MVP `Copy Presigned URL…`, `Quick Look`] · — · `Show Versions` (dla tego obiektu → inspektor ▸ Versions) · — · `Delete`

**Folder:** jak wyżej + `Open in New Tab` · `Add to Favorites` · `Calculate Size`; bez `Duplicate` dla folderów > 1000 obiektów (wyszarzone z podpowiedzią — użyj Copy/Paste, co tworzy zadanie w Transfers).

**Puste tło tabeli:** `New Folder` · `Upload…` · `Paste` · — · `Refresh` · `Show Versions` · — · `Get Info` (bucketa/prefiksu) · `Bucket Settings…`

**Wersja (tryb wersji):** [M5] `Restore This Version` · `Download This Version` · `Get Info` · — · `Copy Version ID` · `Copy S3 URI` · — · `Delete Version Permanently…`

**Delete marker:** `Remove Delete Marker` · `Copy Version ID`

**Nagłówek tabeli:** lista kolumn (checkboxy) · `Size Columns to Fit` · `Reset Columns`

Zasada: menu kontekstowe nie zawiera niczego, czego nie ma w pasku menu; pozycje niedostępne są wyszarzone (nie znikają), z wyjątkiem pozycji specyficznych dla trybu.

---

## 12. Drag & drop

### 12.1 Z Findera do aplikacji (upload)

| Cel | Efekt |
|---|---|
| Puste tło tabeli | Upload do bieżącego prefiksu; cała tabela dostaje obwódkę akcentu |
| Wiersz folderu | Upload do tego folderu; wiersz podświetlony; **spring-loading** (zatrzymanie nad folderem ~1 s otwiera go) |
| Bucket w sidebarze | Upload do korzenia bucketa (spring-loading otwiera bucket) |
| Ulubiony prefiks w sidebarze | Upload do tego prefiksu |
| Segment paska ścieżki | Upload do tego poziomu |
| Ikona w Docku | Upload do lokalizacji aktywnego okna — z arkuszem potwierdzającym cel (`Upload 3 items to “bucket/prefix”?`), bo cel nie jest widoczny w chwili upuszczania |

Kursor z zielonym `+` (kopia). Plakietka z liczbą elementów. Upuszczenie na wiersz pliku = traktowane jak upuszczenie na tło (nie „nadpisz ten plik”). Cel bez prawa zapisu (znane z wcześniejszego 403) odrzuca drop z animacją powrotu.

### 12.2 Z aplikacji do Findera (download)

- **File promises** (`NSFilePromiseProvider`): Finder natychmiast tworzy pozycję docelową z paskiem postępu, aplikacja dostarcza treść; zadanie widoczne w Transfers. Foldery są obiecywane jako foldery (rekurencyjne listowanie w fazie `Preparing`).
- Przeciągnięcie do aplikacji przyjmującej pliki (Mail, Slack, edytor): to samo — plik dostarczany po pobraniu.
- Przeciągnięcie do pola tekstowego / Terminala: wstawia S3 URI (reprezentacja tekstowa). ⌥ nie zmienia tu nic.
- Bardzo duże zaznaczenia (> 10 000 obiektów lub > 50 GB): po upuszczeniu arkusz potwierdzający rozmiar.

### 12.3 Wewnątrz aplikacji

| Skąd → dokąd | Domyślnie | Z ⌥ |
|---|---|---|
| Ten sam bucket (folder, okruszek, ulubione) | **Move** | Copy |
| Inny bucket tego samego konta | **Copy** (jak między woluminami w Finderze) | — (⌘ wymusza Move) |
| Inne konto / dostawca | **Copy** (`via this Mac`) | — (⌘ wymusza Move) |
| Do sekcji Favorites | Dodaje ulubione (nic nie kopiuje) | — |

Kursor pokazuje operację (`+` dla kopii). Przenoszenie folderów > 1000 obiektów pyta jak przy Rename (5.2). Wszystko cofalne wg tabeli 5.6. Między oknami i kartami działa tak samo (przeciągnięcie nad kartę aktywuje ją).

### 12.4 Inne

- Przeciąganie bucketów/folderów w sidebarze zmienia kolejność ulubionych; buckety w sekcji konta są sortowane alfabetycznie (bez ręcznej kolejności).
- Wklejenie plików skopiowanych w Finderze (⌘V) = upload — równoważnik klawiaturowy drag & drop (istotne dla dostępności).

---

## 13. Zgodność z protokołem i wykrywanie możliwości

### 13.1 Zasada

Bucketeer implementuje **protokół S3**, a nie integracje z dostawcami. W kodzie i w UI nie ma macierzy „AWS vs MinIO vs R2”, nie ma wywołań API administracyjnych żadnego serwera (w szczególności admin API MinIO) i żaden widok nie rozgałęzia się po typie konta. Typ konta wybrany przy tworzeniu to wyłącznie preset pól (9.2).

### 13.2 Skąd wiemy, co działa

Wyłącznie z odpowiedzi S3:

| Sygnał z serwera | Interpretacja | Co widzi użytkownik |
|---|---|---|
| `501 NotImplemented`, `405 MethodNotAllowed`, `400` z kodem typu `NotImplemented` / `XNotImplemented` / `MalformedXML` na *poprawne* żądanie odczytu konfiguracji | Serwer nie obsługuje tej funkcji | Stan `<Feature> Isn’t Available` — `“<host>” doesn’t support <feature> (<Code>).` + `Show Details` |
| `403 AccessDenied` | Funkcja istnieje, ten klucz nie ma prawa | `Your access key isn’t allowed to <czynność>.` + `Show Details`; to **nie** jest „brak funkcji” |
| `404 NoSuch…Configuration` | Funkcja jest, konfiguracja pusta | Normalny pusty stan |
| Błąd walidacji przy zapisie (`InvalidArgument`, `InvalidStorageClass`, `InvalidRequest`, `InvalidBucketState`…) | Serwer nie przyjmuje tej konkretnej konfiguracji | Arkusz `The server didn’t accept…` z surowym błędem; szkic zostaje |
| Brak pola w odpowiedzi (np. `Owner`, `MfaDelete`, suma kontrolna) | Serwer tego nie zwraca | Pole/kolumna po prostu się nie pojawia |

`Show Details` zawsze pokazuje surowe dane: operację, status HTTP, `Code`, `Message`, `RequestId`, endpoint — z `Copy Details`. Najpierw ludzkie zdanie, potem prawda z serwera.

### 13.3 Cache wykrytych ograniczeń

- Klucz: **konto + bucket + operacja** (dla operacji na poziomie konta — konto + operacja). Trwały między uruchomieniami.
- Skutek w UI: przy kolejnych wejściach nie wysyłamy żądania skazanego na błąd — zakładka/sekcja od razu pokazuje stan „Isn’t Available” z tym samym komunikatem, datą wykrycia i przyciskiem `Check Again`. Pozycje menu zależne od funkcji są wyszarzone (menu nie zmienia struktury).
- Unieważnienie: `Check Again` w miejscu, zmiana endpointu konta, `Forget discovered server limitations` w Settings ▸ Advanced, oraz automatycznie po 7 dniach (serwery są aktualizowane).
- `AccessDenied` cache'ujemy tylko na czas sesji — uprawnienia zmieniają się częściej niż możliwości serwera.

### 13.4 Reguły prezentacji

1. **Oferuj wszystkim to samo.** Żadnego ukrywania „bo to MinIO”. Pierwsze użycie funkcji na danym buckecie jest sondą.
2. **Znane ograniczenie → wyłącz i wyjaśnij jednym zdaniem pod kontrolką** (nie tylko w tooltipie), z `Show Details` i `Check Again`.
3. **Stan bucketa to nie „możliwość dostawcy”.** Rzeczy wynikające z danych, które mamy z protokołu (wersjonowanie nigdy niewłączone → sekcja noncurrent wyłączona; wersjonowanie zawieszone → inne teksty alertów), nadal sterują UI bez pytania serwera drugi raz.
4. **Podpowiedzi zamiast list zamkniętych.** Wszędzie, gdzie wartości różnią się między implementacjami (storage class, region), kontrolką jest combo box z wolnym tekstem i podpowiedziami: standard S3 + wartości widziane na tym koncie.
5. **Nie zgaduj z nagłówka `Server` ani z nazwy hosta.** Jedynym wyjątkiem jest reguła adresowania Automatic (domena AWS → virtual-hosted), bo dotyczy kształtu URL-a, a nie funkcji, i jest jawnie przełączalna.

### 13.5 Co z tego wynika dla ekranów

- **Lifecycle:** jeden edytor, klasy jako combo box, błędy serwera przy zapisie (8.3).
- **Wersjonowanie:** brak obsługi → zakładka `Versioning Isn’t Available`; `Show Versions` wyszarzone z podpowiedzią.
- **Tagi / metadane w inspektorze:** sekcja, której operacja zwróciła `NotImplemented`, pokazuje `Not supported by this server` zamiast pól.
- **Region przy tworzeniu bucketa:** combo box; pusty = domyślny serwera.
- **Sumy kontrolne, zapis warunkowy, DeleteObjects wsadowe:** jeśli serwer odrzuci nowszy wariant żądania, cicho przechodzimy na starszy, równoważny (np. pojedyncze DeleteObject) i zapamiętujemy to; użytkownik widzi najwyżej wolniejszą operację.
- **Serwery referencyjne:** zgodność testujemy regularnie na **AWS S3** i **Silo** (pgsty/silo — społecznościowy fork MinIO). Komunikaty, wykrywanie ograniczeń i ciche przejścia na starszy wariant żądania muszą działać poprawnie na obu; pozostałe implementacje obsługuje ten sam mechanizm wykrywania, bez gwarancji.

---

## 14. Dostępność, tryb ciemny, ruch

### 14.1 VoiceOver

- Tabela: wiersz czytany jako `<nazwa>, <folder | rodzaj>, <rozmiar>, modified <data>, <klasa>`; w trybie wersji `version from <data>, current | delete marker`. Nagłówki kolumn ogłaszają stan sortowania.
- Każdy przycisk-ikona ma etykietę (`Upload`, `Transfers, 3 active, 62 percent`), a toolbar item Transfers dodatkowo wartość dostępności aktualizowaną nie częściej niż co 5 s.
- Glify stanu mają etykiety tekstowe: kłódka → `Connection not encrypted`; zegar przy buckecie → `Versioning enabled`; tunel → `Connected through SSH tunnel <host>`; zmiany stanu tunelu są ogłaszane (`SSH tunnel reconnecting`, `SSH tunnel connected`).
- Zdarzenia ogłaszane (`AccessibilityNotification.Announcement`): zakończenie ładowania listy (`Loaded 2,000 items, more available`), zakończenie/porażka transferu, wynik usuwania, wejście w tryb wersji.
- Akcje niestandardowe wiersza (rotor Actions): Download, Rename, Delete, Get Info, Restore This Version — żeby nie wymagać menu kontekstowego.
- Wiersz transferu: `product-tour.mp4, uploading, 62 percent, 50 seconds remaining`; przyciski `Pause`, `Stop` jako akcje wiersza.
- Okruszki są grupą `Path` z elementami-przyciskami; każdy ma etykietę z pozycją (`images, folder, level 4 of 4`).
- Arkusz reguły lifecycle: podsumowanie w języku naturalnym jest elementem statycznym czytanym po każdej zmianie pola (grzecznie — `polite`), dzięki czemu użytkownik VoiceOver słyszy skutek reguły.

- Widok kolumn: każda kolumna jest listą z etykietą `<prefix>, column 3 of 4`; zmiana kolumny ogłasza jej nazwę i liczbę elementów; stopka stronicowania jest przyciskiem (`Load more items`).
- Stany dostępu: `Needs Access` na koncie i w transferze to przycisk z etykietą opisującą skutek (`Grant access to the .aws folder`).

### 14.2 Tylko klawiatura

- Wszystko osiągalne bez myszy: Full Keyboard Access honorowany; kolejność Tab jak w 11.2; widoczny systemowy pierścień fokusu.
- Drag & drop ma równoważniki: Copy/Paste/Move Item Here, ⌘V dla plików z Findera, `Upload…`, `Download To…`.
- Rozwijanie grup wersji strzałkami; `+`/`−` w tabelach metadanych osiągalne Tabem; arkusze: Return = przycisk domyślny, Esc = Cancel, ⌘⌫ / ⌘D = przycisk destrukcyjny/Don’t Save (konwencja systemowa).
- Przycisk destrukcyjny nigdy nie jest domyślny (Return nie usuwa).

### 14.3 Tekst, kontrast, kolor

- macOS nie ma Dynamic Type w rozumieniu iOS — odpowiedniki: (a) wyłącznie style tekstu systemowego (`.body`, `.callout`, `.caption`), żadnych sztywnych rozmiarów, dzięki czemu działa systemowe ustawienie rozmiaru tekstu (Accessibility ▸ Display ▸ Text Size) tam, gdzie system je stosuje; (b) wysokość wierszy tabeli i rozmiar ikon sidebara podążają za ustawieniem systemowym S/M/L; (c) układy nie obcinają tekstu przy 130% — formularze na `Form`/`Grid`, kolumny tabel z minimalnymi szerokościami i obcinaniem w środku z pełną wartością w tooltipie i inspektorze.
- Kolory wyłącznie semantyczne (`labelColor`, `secondaryLabelColor`, `separatorColor`, akcent systemowy użytkownika). Kontrast ≥ 4.5:1 dla tekstu; wspierane **Increase Contrast** (mocniejsze separatory, obramowania ramek ostrzeżeń) i **Reduce Transparency** (sidebar nieprzezroczysty).
- **Nigdy sam kolor**: błąd = ikona + tekst; „Deleted” = plakietka + wyszarzenie; HTTP = glif kłódki + tekst w podtytule; stan reguły lifecycle = checkbox; postęp wstrzymany = szary pasek + słowo `Paused`. Test: UI czytelne w skali szarości (Color Filters ▸ Grayscale).
- **Differentiate Without Color**: ikony stanu transferu różnią się kształtem (strzałka / pauza / trójkąt / znaczek).

### 14.4 Ograniczenie ruchu

Przy **Reduce Motion** (oraz w odniesieniu do efektów Liquid Glass — sekcja 17): pierścień postępu aktualizuje się skokowo, bez animacji obrotu; nieokreślony postęp jako statyczny `ProgressView` z tekstem; brak animacji wsuwania wierszy i rozwijania grup (zmiana natychmiastowa/crossfade); brak podskoku ikony w Docku. Sheety i popovery — systemowe (system sam je upraszcza).

### 14.5 Tryb ciemny

- Pełne wsparcie przez kolory semantyczne i materiały; żadnych własnych hexów w widokach poza zestawem zasobów z wariantami light/dark/high-contrast dla: koloru ostrzeżenia (ramka HTTP), plakietek.
- Ikony typów plików systemowe (`NSWorkspace.icon(for: UTType)`) — wyglądają poprawnie w obu trybach.
- Ramka ostrzegawcza w dark mode: tło pomarańczowe o niskiej alfie + jaśniejszy tekst, nie żółty prostokąt.
- Zaznaczony wiersz w nieaktywnym oknie: systemowe szare wyróżnienie (nie akcent).
- Makiety [M1–M10] pokazują oba tryby (przełącznik `Appearance` u góry strony lub ustawienie systemu).

---

## 15. Post-MVP — zarezerwowane miejsca

| Funkcja | Gdzie w IA | Szkic |
|---|---|---|
| **File Provider (Finder)** | Sidebar: sekcja `In Finder` / per-bucket przełącznik w Bucket Settings ▸ General: `Show in Finder sidebar`; Settings: nowa zakładka `Finder` | Bucket jako lokalizacja w sidebarze Findera (`Bucketeer — acme-prod-assets`). Statusy synchronizacji systemowe (chmurka, postęp). W aplikacji glif „w Finderze” przy buckecie + `Show in Finder`. Konflikty i limity (duże buckety → tylko on-demand, bez enumeracji całości). |
| **Presigned URLs** | `Edit ▸ Copy Presigned URL…` (⇧⌘C), menu kontekstowe, inspektor ▸ Info | Popover: `Expires in` (popup 15 min / 1 h / 1 day / 7 days / Custom), `Method` (GET/PUT), `Copy Link` + systemowy Share. Ostrzeżenie dla kont HTTP i dla poświadczeń tymczasowych (URL wygaśnie razem z sesją). |
| **Quick Look** | Spacja, `File ▸ Quick Look` (⌘Y), zakładka `Preview` w inspektorze | Pobranie zakresu/całości do cache z postępem w panelu QL; limit rozmiaru auto-podglądu (np. 50 MB) z przyciskiem `Download and Preview`. |
| **ACL i Bucket Policy** | Bucket Settings ▸ `Permissions`; inspektor ▸ zakładka `Permissions` (obiekt) | Policy: edytor JSON z walidacją i podsumowaniem `Public: Yes/No`; ACL: tabela grantee/uprawnienie; Block Public Access (AWS). Dostępność wykrywana z odpowiedzi serwera (sekcja 13). |
| **CORS** | Bucket Settings ▸ `CORS` | Lista reguł + arkusz (origins, methods, headers, max-age) — ten sam wzorzec „szkic + Save to Bucket…” co Lifecycle. |
| **Folder Sync** | Sidebar: sekcja `Synced Folders`; `File ▸ New Sync…`; zadania w Transfers | Para: folder lokalny ↔ prefiks; kierunek (upload / download / dwustronny), podgląd zmian (dry-run) przed wykonaniem, harmonogram. |
| Archive Restore | Inspektor ▸ Storage; menu kontekstowe; alert „is archived” dostaje przycisk `Restore…` | Arkusz: tier (Expedited/Standard/Bulk), liczba dni; status przywracania w inspektorze. |
| AWS: MFA i `credential_process` | Import profili; arkusz kodu MFA przy łączeniu | W MVP widoczne jako nieobsługiwane (9.2). |
| SSE-C | Opcje uploadu; pobieranie obiektów SSE-C | Klucz klienta w Keychain per bucket. |
| SSH: import z `~/.ssh/config`, keyboard-interactive / 2FA | Zakładka SSH Tunnel | W MVP jasny komunikat „not supported yet” (9.7). |
| Lokalizacja | cała aplikacja | String Catalog od początku; generator zdań lifecycle i formaty liczb/dat lokalizowalne. |

---

## 16. Komponenty SwiftUI / AppKit per ekran

| Ekran / element | SwiftUI | AppKit wymagany / zalecany | Uwagi |
|---|---|---|---|
| Okno główne | `WindowGroup`, `NavigationSplitView`, `.inspector`, `.toolbar`, `.navigationTitle/.navigationSubtitle`, `.searchable` + `.searchScopes` | Karty okien: `NSWindow.tabbingMode` (działa automatycznie z `WindowGroup`); state restoration | Podtytuł „Not Encrypted” w kolorze ostrzeżenia może wymagać własnego `ToolbarItem(.principal)` |
| Sidebar | `List(selection:)` + `Section` + `DisclosureGroup`, `.listStyle(.sidebar)`, `.dropDestination`, `.contextMenu` | Spring-loading przy dropie nie jest dostępny w SwiftUI `List` → jeśli wymagany w sidebarze: `NSOutlineView` | Do decyzji technicznej: czy spring-loading w sidebarze jest w MVP |
| Tabela obiektów | (`Table` wystarcza tylko do ~10⁴ wierszy) | **`NSTableView`** (view-based, `NSTableViewDiffableDataSource` lub ręczny data source) w `NSViewRepresentable`; w trybie wersji **`NSOutlineView`** | Powody: 100k+ wierszy bez spadku wydajności, type-select, edycja nazwy w miejscu, file promises, spring-loaded folders, drop na konkretny wiersz, zapamiętywanie kolumn (`autosaveName`), menu nagłówka |
| Drag do Findera | `Transferable`/`.draggable` nie wspiera dobrze obietnic plików dla dużych/leniwych pobrań | **`NSFilePromiseProvider`** + `NSFilePromiseProviderDelegate`; `NSPasteboardWriting` dla S3 URI | Kluczowe dla „Finder od razu pokazuje postęp” |
| Drop z Findera | `.dropDestination(for: URL.self)` dla tła i sidebara | `NSTableView` drag destination (walidacja per wiersz, podświetlenie wiersza) | — |
| Pasek ścieżki | `HStack` z `Button`/`Menu`, `.dropDestination` | Alternatywa: `NSPathControl` (gotowe zachowania, ale trudniej o drop/overflow wg projektu) | Rekomendacja: własny SwiftUI, wzorowany na NSPathControl |
| Status bar | `HStack` w `.safeAreaInset(edge: .bottom)` | — | — |
| Stany puste / błędy | `ContentUnavailableView` | — | — |
| Inspektor | `.inspector`, `Form`/`Grid`, `Picker(.segmented)`, `LabeledContent`, `TextField`, `Table` (małe tabele klucz/wartość) | Combo box Content-Type: `NSComboBox` w `NSViewRepresentable` (SwiftUI nie ma combo boxa) | Tabele metadanych są małe → SwiftUI `Table` z edycją w komórkach wystarczy |
| Popover Transfers | `.popover` na toolbar item, `List` | Pierścień postępu w toolbar item: własny `View` (Canvas) — prosto; Dock: **`NSDockTile`** (pasek postępu + badge) | — |
| Okno Transfers | `Window` (pojedyncze), `List`/`OutlineGroup` | Przy zadaniach z 10⁴+ elementów: `NSOutlineView` z leniwymi dziećmi | Power assertion: IOKit/`ProcessInfo.beginActivity` |
| Powiadomienia | — | `UNUserNotificationCenter` | — |
| Add Account / Import | `.sheet`, `Form`, `SecureField`, `Picker`, `DisclosureGroup` | `NSOpenPanel` (dostęp do `~/.aws` w piaskownicy), `ASWebAuthenticationSession` lub `NSWorkspace.open` dla SSO; Keychain (Security.framework) | — |
| Tunel SSH | pola w `Form`, `Picker(.segmented)`, arkusze klucza hosta jako `.sheet` | `NSOpenPanel` (plik klucza, `showsHiddenFiles`, start w `~/.ssh`); Keychain dla hasła/passphrase; arkusz zmiany klucza hosta jako `NSAlert(.critical)` z accessory view, jeśli `.sheet` nie da wystarczająco „głośnej” formy | Wbudowana biblioteka SSH (bez `/usr/bin/ssh`), SOCKS przez tunel; wybór biblioteki to decyzja techniczna |
| Widok kolumn | — | **`NSBrowser`** (lub własny zestaw `NSTableView` w poziomym `NSScrollView`, jeśli NSBrowser nie pozwoli na stopkę stronicowania per kolumna) w `NSViewRepresentable` | Leniwe kolumny, spring-loading, drag & drop per wiersz i per kolumna; współdzieli model danych i cache z listą |
| Piaskownica / dostęp do folderów | arkusz wyjaśniający `.sheet`; lista zgód `Table` | **`NSOpenPanel`** (`directoryURL`, `message`, `prompt = "Grant Access"`, `showsHiddenFiles`); zakładki security-scoped (`URL.bookmarkData(options: .withSecurityScope)`, `startAccessingSecurityScopedResource`) | Dostęp do gniazda agenta SSH z piaskownicy wymaga weryfikacji technicznej (pytanie otwarte) |
| Aktualizacje | `CommandGroup(after: .appInfo)` z `Check for Updates…`; checkbox w Settings | **Sparkle 2** (konfiguracja dla aplikacji w piaskownicy: usługi XPC) | Bez telemetrii — profil systemu w Sparkle wyłączony |
| Lokalizacja | String Catalog (`.xcstrings`), `LocalizedStringResource`, formatery systemowe | — | W MVP tylko angielski; żadnego sklejania zdań z fragmentów |
| Combo box (storage class, region, Content-Type) | — | **`NSComboBox`** w `NSViewRepresentable` — jeden wspólny komponent z grupowanymi podpowiedziami | SwiftUI nie ma combo boxa |
| Certyfikat | `.sheet` | **`SFCertificatePanel` / `SFCertificateView`** (SecurityInterface) dla „Show Certificate”; `URLSessionDelegate` do przypinania | — |
| Bucket Settings | `Window(id:for:)` / `WindowGroup(for: BucketID.self)`, `TabView` (styl toolbarowy), `Table`, `.sheet` | — | Jeden egzemplarz okna na bucket (`handlesExternalEvents`/wartość okna) |
| Edytor reguły lifecycle | `.sheet`, `Form`, `GroupBox`, `Toggle(.checkbox)`, wspólny combo box (storage class), `Picker`, `TextField(value:format:)`, `Stepper` | Pole tokenów tagów: **`NSTokenField`** (SwiftUI nie ma odpowiednika) lub własny układ „pigułek” | Podgląd XML: `Text` monospace w `ScrollView` w `.popover` |
| Settings | `Settings { TabView { … } }`, `Form`, `.formStyle(.grouped)` lub klasyczny układ z etykietami po prawej | Lista kont z `+`/`−`: SwiftUI `List` + własny pasek przycisków (wzorzec „gradient buttons”) | — |
| Alerty | `.alert`, `.confirmationDialog` | **`NSAlert`** gdy potrzebne: pole tekstowe (potwierdzenie nazwy bucketa), checkbox „Apply to all” (accessory view), więcej niż 3 przyciski, `hasDestructiveAction` | Arkusz konfliktu → NSAlert z accessory view |
| Menu | `.commands { CommandGroup / CommandMenu }`, `.keyboardShortcut`, `FocusedValue` do włączania pozycji wg zaznaczenia | Dynamiczne tytuły (`Undo Delete of “x”`) i walidacja: `UndoManager` + `NSMenuItemValidation` tam, gdzie `FocusedValue` nie wystarcza | — |
| Go to Path | `.sheet` + `TextField` z podpowiedziami | Autouzupełnianie Tabem: `NSTextField` + completion delegate | — |
| Quick Look (post-MVP) | `.quickLookPreview` | `QLPreviewPanel` dla zachowania Spacji w `NSTableView` | — |

---

## 17. Liquid Glass (macOS 26) i fallback macOS 15

**Decyzja:** wyglądem bazowym jest Liquid Glass z macOS 26 Tahoe; minimalny system to macOS 15. Makiety pokazują wariant macOS 26.

### 17.1 Co dostajemy ze standardowych komponentów (bez własnego kodu wyglądu)

| Element | macOS 26 (Liquid Glass) | macOS 15 (fallback, automatyczny) |
|---|---|---|
| Sidebar (`NavigationSplitView` + `.listStyle(.sidebar)`) | taki, jak rysuje go system dla tej konfiguracji okna — bez własnego kodu wyglądu (patrz uwaga pod tabelą) | klasyczny sidebar z materiałem vibrancy, pełna wysokość, separator |
| Toolbar | pozycje w szklanych kapsułach, automatyczne grupowanie; brak tła paska | jednolity pasek tytułu/toolbar z cienką linią |
| Grupowanie pozycji toolbara | `ToolbarItemGroup` + `ToolbarSpacer` (API od macOS 26 — użycie pod `#available`) | te same pozycje; odstępy przez `Spacer`/kolejność |
| Krawędź przewijania | *scroll edge effect* — treść miękko znika pod toolbarem zamiast linii | twarda linia separatora |
| Pole szukania (`.searchable`) | szklana kapsuła w toolbarze | standardowe pole |
| Inspektor (`.inspector`) | panel przy krawędzi okna, zgodny z nowymi promieniami | standardowy inspektor |
| Arkusze, alerty, popovery, menu | szkło, większe promienie, alerty wyrównane do lewej z przyciskami w rzędzie | klasyczne arkusze i wyśrodkowane alerty |
| Kontrolki (przyciski, popupy, segmenty, przełączniki) | nowe, bardziej zaokrąglone kształty i wysokości | klasyczne |
| Narożniki | koncentryczne — promienie elementów wynikają z promienia kontenera | stałe promienie systemowe |

**Sidebar — uwaga.** Wcześniejsza wersja tej tabeli i makieta [M1] obiecywały „pływający szklany panel z własnymi zaokrągleniami”. Na systemie testowym (macOS 27.3) standardowy `NavigationSplitView` z `.listStyle(.sidebar)` rysuje sidebar płaski, na pełną wysokość okna, z cienką linią i z przełącznikiem sidebara oraz światłami nad nim — tak samo w pustej aplikacji wzorcowej. Obowiązuje wygląd systemowy: nie podrabiamy pływającego panelu (`padding` + `glassEffect` + zaokrąglenia wokół `List`, `backgroundExtensionEffect`). W kodzie sidebara zostaje wyłącznie `.listStyle(.sidebar)`, szerokość kolumny i `.safeAreaInset`. Makieta [M1] pokazuje wariant pływający i w tym punkcie nie jest wzorcem.

Zasada: **nie rysujemy chrome'u sami.** Żadnych własnych teł toolbara/sidebara, żadnych `.background(.ultraThinMaterial)` pod systemowymi paskami (na macOS 26 dałoby to „szkło na szkle”), żadnych sztywnych promieni tam, gdzie system liczy je koncentrycznie (`ConcentricRectangle` / `containerShape` pod `#available(macOS 26, *)`, w fallbacku zwykły `RoundedRectangle`).

### 17.2 Decyzje projektowe wynikające ze szkła

- **Szkło tylko w warstwie nawigacji i kontrolek** (sidebar, toolbar, popover Transfers, arkusze). Warstwa treści — tabela, inspektor, formularze, ramki ostrzeżeń — jest nieprzezroczysta. Tabela z 100 tys. wierszy pod półprzezroczystą warstwą byłaby nieczytelna i kosztowna.
- **Pasek ścieżki, baner trybu wersji i status bar nie są szklane** — to elementy treści. Leżą bezpośrednio pod toolbarem; scroll edge effect dotyczy tabeli pod nimi.
- **Kolor w toolbarze oszczędnie:** tint tylko dla stanów włączonych (Inspector, Show Versions) i dla jednego przycisku głównego w arkuszach. Pierścień postępu Transfers używa koloru akcentu jako treść ikony, nie jako tint szkła.
- **Stany ostrzegawcze nie polegają na szkle:** `Not Encrypted`, błąd tunelu, czerwona kropka Transfers to nieprzezroczyste glify + tekst — muszą być czytelne na każdej tapecie i w trybie Clear.
- **Ikony w sidebarze i toolbarze:** wyłącznie SF Symbols w domyślnym renderowaniu (monochrome/hierarchical); system dobiera wagę i kontrast na szkle.
- Okna pomocnicze (Transfers, Bucket Settings, Settings) korzystają ze standardowych scen — dostają nowe promienie okien i toolbarów bez pracy po naszej stronie.

### 17.3 Własne użycie szkła — każde oznaczone i warunkowe

Jedyne miejsca, gdzie rozważamy własny `glassEffect`, wszystkie pod `if #available(macOS 26, *)`, z podanym fallbackiem:

| Miejsce | macOS 26 | macOS 15 |
|---|---|---|
| Pływająca „pigułka” postępu ładowania (`Loading… 48,000 items` + stop) nad tabelą podczas Load All | `.glassEffect(.regular, in: .capsule)` | `.background(.regularMaterial, in: Capsule())` |
| Tymczasowa pigułka potwierdzenia z Undo (`Deleted 3 items — Undo`) u dołu tabeli | `.glassEffect(.regular.interactive(), in: .capsule)` w `GlassEffectContainer` | `.regularMaterial` + cień |
| Wskaźnik celu upuszczania na całej tabeli | bez szkła w obu wersjach (obwódka akcentu) | — |

Jeśli w testach okaże się, że pigułki konkurują z toolbarem, wracają do status baru — żadna funkcja od nich nie zależy.

### 17.4 Dostępność szkła

- **Reduce Transparency** → system zamienia szkło na nieprzezroczyste tła; nasze własne efekty z 17.3 respektują to przez `accessibilityReduceTransparency` (fallback jak dla macOS 15).
- **Increase Contrast** → system dodaje obramowania; nasze glify stanu mają wtedy wariant wypełniony.
- **Reduce Motion** → brak animacji morfowania szkła w naszych efektach.
- Systemowe ustawienie wyglądu szkła (Clear / Tinted) nie wymaga pracy — o ile nie nadpisujemy teł.

### 17.5 Testy wyglądu

Każdy ekran sprawdzamy w macierzy: macOS 26 jasny / ciemny / Reduce Transparency / Increase Contrast oraz macOS 15 jasny / ciemny. Kryterium: brak własnych teł pod paskami, brak tekstu o kontraście < 4.5:1 na szkle nad jasną i ciemną treścią.

---

## 18. Ikona aplikacji [M9]

### 18.1 Wybrana koncepcja: A — Handle & Layers (zaakceptowana, dostarczona)

Cienki pałąk nad trzema zwężającymi się, zaokrąglonymi płytami: naczynie zbudowane z przechowywanych obiektów. Czytelna od 16 do 1024 px, a trzy płyty + pałąk to naturalne warstwy dla Liquid Glass. Oryginalny, geometryczny znak; kolor tła (błękit `#5AD4FF` → granat `#0B5FE6`) celowo neutralny wobec pomarańczu AWS i czerwieni MinIO.

**Krzywe końcowe** (zmiana względem szkicu z makiety [M9]):

- **Pałąk jest szeroki, nie wąski.** Wąski, wysoki łuk osadzony w środku krawędzi czytał się jak koszyk albo kłódka. Końce pałąka siedzą teraz przy samych końcach górnej płyty (jak ucho wiadra), a łuk jest półelipsą wyższą niż półokrąg (stosunek wysokości do połowy szerokości 1,1) o cienkim obrysie — 30 j. przy płycie o wysokości 76–112 j.
- **Płyty zwężają się skokowo i mają skośne boki**: szerokości 596 → 476 → 344 j., każda węższa u dołu niż u góry (o 16 / 40 / 40 j.). Górna płyta jest najcieńsza (76 j.) — to krawędź naczynia; dwie dolne mają po 112 j. Odstępy 28 j.
- Znak zajmuje 58% szerokości i 61% wysokości płótna, środek optyczny 12 j. powyżej środka płótna.
- Jednostki: płótno Icon Composer 1024 × 1024 (pełny spad). Jedynym źródłem geometrii jest słownik `MASTER` w `Resources/AppIcon/tools/build_icon.py`.

**Odrzucone:** B „Bucket / Key” (kontener, ukośnik, obiekt) — zbyt podobna do znaków edytorów i terminali, zlewa się przy 16–32 px; C „Drop-In” (obiekt wpadający do otwartego pierścienia) — słabszy związek z nazwą, przerwa w pierścieniu zamyka się w małych rozmiarach.

### 18.2 Dostarczone pliki — `Resources/AppIcon/`

| Plik | Co to jest | Układ współrzędnych |
|---|---|---|
| `background.svg`, `background-dark.svg` | gradient tła, pełny spad, bez maski | płótno Icon Composer 1024 |
| `vessel.svg` | trzy płyty (`slab-rim` 100%, `slab-middle` 80%, `slab-bottom` 60%), biały | płótno Icon Composer 1024 |
| `handle.svg` | pałąk jako zamknięty kształt (nie obrys), biały | płótno Icon Composer 1024 |
| `AppIcon.icon/` | dokument Icon Composer: `icon.json` + `Assets/` (`handle.svg`, `slab-rim.svg`, `slab-middle.svg`, `slab-bottom.svg`) | płótno Icon Composer 1024 |
| `AppIcon-1024.svg` | spłaszczony kompozyt, wygląd klasyczny (jasny): kształt ikony, cień, znak | siatka klasyczna: korpus 824 px w płótnie 1024 |
| `AppIcon-1024-dark.svg`, `-tinted.svg`, `-clear.svg` | kompozyty referencyjne pozostałych wyglądów (nie trafiają do aplikacji; właściwe warianty generuje system z `AppIcon.icon`) | siatka klasyczna |
| `AppIcon.iconset/`, `AppIcon.icns` | bitmapy 16–1024 px (10 plików, z `@2x`) i gotowy plik `.icns` | siatka klasyczna |
| `preview.png` | arkusz kontrolny: 1024 / 128 / 32 / 16 px na jasnym i ciemnym tle, powiększenia rysunków 16 i 32 px, sześć wyglądów Liquid Glass z `ictool` | — |
| `tools/build_icon.py`, `tools/render.swift` | generator wszystkich powyższych plików (`python3 Resources/AppIcon/tools/build_icon.py`) | — |

Warstwy dla Icon Composer są na pełnym płótnie (system sam nakłada kształt ikony). Siatka klasyczna to ta sama grafika przeskalowana ×824/1024 względem środka, na korpusie o ciągłych narożnikach (promień 185,4 px) z marginesem 100 px na cień.

### 18.3 `AppIcon.icon` (macOS 26 i nowsze)

Plik napisany ręcznie (bez GUI Icon Composer), sprawdzony narzędziami z Xcode — patrz 18.6.

| Kolejność (od wierzchu) | Grupa › warstwa | Ustawienia w `icon.json` |
|---|---|---|
| 1 | **Handle** › `handle` | `glass: true`; cień `neutral` 0,5; `specular: true`; translucencja wyłączona |
| 2 | **Vessel** › `slab-rim` | `glass: true`; krycie 100% |
| 2 | **Vessel** › `slab-middle` | `glass: true`; krycie 80% |
| 2 | **Vessel** › `slab-bottom` | `glass: true`; krycie 60% |
| tło | wypełnienie dokumentu | gradient liniowy pionowy `#5AD4FF → #0B5FE6` (ustawienie dokumentu, nie bitmapa) |

- W `icon.json` pierwsza grupa na liście jest na wierzchu. Grupa Vessel ma te same ustawienia cienia i odblasku co Handle.
- **Warianty wyglądu** są w tym samym pliku przez `fill-specializations` z `appearance: dark`: tło `#35383F → #0D0E11`, wszystkie cztery warstwy w kolorze `#5AD4FF` z tym samym stopniowaniem krycia. *Clear* i *Tinted* generuje system; w renderach `ictool` trzy poziomy krycia płyt pozostają odróżnialne we wszystkich sześciu wyglądach. W *TintedDark* znak jest ciemny na ciemnym tle — to zachowanie systemu dla tego wyglądu, nie korygujemy go.
- Translucencja warstw jest wyłączona: biały znak ma zostać czytelny na jasnym końcu gradientu. Do ewentualnego strojenia w GUI Icon Composer, gdy będzie dostępne — nie blokuje wydania.
- Tylko platforma macOS (`supported-platforms.squares: ["macOS"]`).

### 18.4 `AppIcon.icns` (macOS 15 i zapas)

- Wygląd klasyczny: korpus o ciągłych narożnikach z gradientem, delikatny połysk od góry, jasna krawędź u góry i ciemna u dołu, cień pod korpusem (czarny 30%, przesunięcie 10, rozmycie 20 w jednostkach płótna 1024), miękki granatowy cień pod każdą płytą i pałąkiem.
- Płyty mają tu kolory kryjące zamiast krycia (`#FFFFFF`, `#D9EEFF`, `#B4D8FC`), żeby cień nie prześwitywał przez płytę.
- **Małe rozmiary są rysowane osobno** (hinting), nie skalowane z 1024:

| Rozmiar w pikselach | Korpus | Rysunek |
|---|---|---|
| 16 | 14 px (margines 1 px) | płyty 2 / 2 / 1,5 px wysokości, szerokości 10 / 8 / 6 px, odstępy 1 px, proste boki; pałąk 1,2 px |
| 32 | 26 px (margines 3 px) | górna płyta 2 px, dolne po 3 px, szerokości 16 / 12 / 8 px, odstępy 1 px; pałąk 1,5 px |
| 64 | 52 px (margines 6 px) | geometria główna, pałąk pogrubiony z 30 do 40 j. |
| 128–1024 | 824/1024 płótna | geometria główna |

  Krawędzie płyt przy 16 i 32 px leżą na całych pikselach; cienie i jasna krawędź korpusu są tam osłabione.
- `icon_16x16@2x.png` i `icon_32x32.png` to ten sam rysunek 32 px; analogicznie pozostałe pary.

### 18.5 Wpięcie w build (zadanie inżyniera)

- Teraz (`scripts/bundle-app.sh`): skopiować `Resources/AppIcon/AppIcon.icns` do `Contents/Resources/` i ustawić `CFBundleIconFile = AppIcon`. Skrypt ma kończyć się błędem, gdy pliku nie ma.
- Wygląd Liquid Glass wymaga skompilowania `AppIcon.icon` przez `actool` do `Assets.car` oraz klucza `CFBundleIconName = AppIcon`. `actool` jest tylko w pełnym Xcode (nie w Command Line Tools). Polecenie, które przeszło u mnie bez błędów i ostrzeżeń:
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun actool Resources/AppIcon/AppIcon.icon --compile <katalog> --app-icon AppIcon --platform macosx --minimum-deployment-target 15.0 --output-partial-info-plist <plik.plist>`
  Wynik: `Assets.car`, zapasowy `AppIcon.icns` wygenerowany przez `actool` oraz plist z oboma kluczami.
- Do czasu wpięcia `Assets.car` aplikacja na macOS 26+ pokazuje klasyczny `AppIcon.icns` (system może go umieścić na własnej podkładce). To akceptowalne dla buildów testowych.
- Do rozstrzygnięcia przy wpinaniu `Assets.car`: który plik `.icns` trafia do paczki — mój (z osobnymi rysunkami 16 i 32 px) czy generowany przez `actool` ze szkła. Preferuję mój; porównać oba na macOS 15 przy 16 i 32 px.

### 18.6 Co zostało sprawdzone, a co nie

Sprawdzone:
- `ictool` (z `Icon Composer.app` w Xcode) renderuje `AppIcon.icon` dla platformy macOS we wszystkich sześciu wyglądach (`Default`, `Dark`, `ClearLight`, `ClearDark`, `TintedLight`, `TintedDark`) — wyniki są w `preview.png`.
- Każdy użyty klucz `icon.json` faktycznie działa: zmiana `specular`, `shadow`, `translucency`, `glass`, `opacity`, `fill-specializations` i `image-name` zmienia render. Ma to znaczenie, bo `ictool` po cichu ignoruje nieznane klucze i brakujące pliki warstw.
- `actool` kompiluje `AppIcon.icon` bez błędów i ostrzeżeń.
- `iconutil -c icns` tworzy `AppIcon.icns`; odwrotna konwersja zwraca 10 obrazów o właściwych wymiarach.
- Obejrzane bitmapy: 1024, 256, 128, 64, 32 i 16 px na jasnym i ciemnym tle, 16 i 32 px także w powiększeniu do pikseli.

Nie sprawdzone:
- Dokument nie był otwierany w GUI Icon Composer.
- Ikona nie była oglądana w działającej aplikacji: Dock, ⌘Tab, alerty, powiadomienia, pasek postępu i plakietka w Docku.
- Wygląd `AppIcon.icns` na prawdziwym macOS 15.
- Tłumaczenie filtrów SVG: `AppIcon-1024*.svg` mają cienie jako filtry SVG (widoczne w przeglądarce i edytorze wektorowym), a bitmapy `.icns` dostają równoważne cienie z CoreGraphics, bo rasteryzer systemowy filtrów nie obsługuje. Różnice są możliwe na poziomie pojedynczych pikseli cienia.

Zaległe: makieta [M9] w `mockups.html` i miniatury ikony w makietach alertów nadal pokazują szkic z wąskim łukiem — wzorcem jest `Resources/AppIcon/preview.png`. Ikona dokumentu `.download` i ikona powiadomień (wersja monochromatyczna tego samego znaku) nie są jeszcze przygotowane.

---

## 19. Pytania otwarte do właściciela produktu

Wszystkie wcześniejsze pytania zostały rozstrzygnięte i wdrożone w tej wersji (ikona A, piaskownica, assume-role, agent SSH i ProxyJump, HTTP w sieci prywatnej, nazwy klas storage, widok kolumn, obiekty zarchiwizowane, dwuklik, próg dużych operacji, szyfrowanie uploadu, Sparkle / brak telemetrii / tylko angielski, trwała historia transferów, serwery referencyjne AWS S3 i Silo, skróty).

Nowe, wynikające z tych decyzji:

1. **Agent SSH w piaskownicy — ryzyko techniczne.** Projekt zakłada, że dostęp do gniazda agenta (systemowego i 1Password) da się uzyskać zapamiętaną zgodą na jego folder. Połączenie z gniazdem Unix spoza kontenera z aplikacji w piaskownicy wymaga potwierdzenia prototypem. Jeśli się nie da: czy dopuszczamy wyjątek w uprawnieniach (temporary-exception), czy agent wypada z MVP?
2. **Zakres zgody na `~/.aws`.** Logowanie SSO zapisuje cache tokenów w `~/.aws/sso/cache`, więc prosimy o dostęp do odczytu i zapisu całego folderu. Czy to akceptowalne, czy wolimy trzymać tokeny SSO we własnym kontenerze (wtedy `aws sso login` z terminala i aplikacja nie współdzielą sesji)?
3. **Domyślne ustawienia uploadu per bucket są lokalne** (zapisane w aplikacji na tym Macu, nie na serwerze). Czy to wystarcza, czy oczekiwany jest eksport/import ustawień między komputerami?
4. **Kopie serwerowe zachowują szyfrowanie źródła** (zamiast stosować domyślne bucketa docelowego). Czy tak ma być także przy kopiowaniu do *innego* bucketa, gdzie klucz KMS źródła może być niedostępny — czy wtedy domyślne bucketa docelowego?
5. **Widok kolumn bez kolumny podglądu** — szczegóły są wyłącznie w inspektorze. Czy to akceptowalne odstępstwo od Findera, czy przy ukrytym inspektorze ostatnia kolumna ma pokazywać skrót informacji?
6. **Próg dużych operacji nie ma wyłącznika** (można go tylko podnieść). Czy dopuścić całkowite wyłączenie ostrzeżenia?
7. **Assume-role: czas sesji i odświeżanie.** Przy długich transferach sesja roli wygasa (domyślnie 1 h). Projekt zakłada ciche odświeżanie w tle; czy przy niepowodzeniu odświeżenia transfery mają się wstrzymać (`Waiting for sign-in`) — tak jak dla SSO?
