# Bucketeer — plan implementacji

Stan na 2026-12-06. Źródła wymagań: [design/ux-spec.md](design/ux-spec.md), [design/mockups.html](design/mockups.html).

## 1. Założenia techniczne

| Obszar | Decyzja | Uzasadnienie |
|---|---|---|
| Język | Swift 6, strict concurrency | Natywny standard, aktory dla transferów |
| UI | SwiftUI + AppKit (NSTableView / NSBrowser tam, gdzie lista ma 100k+ elementów, file promises) | Zgodnie ze specyfikacją Fable |
| Minimalny system | macOS 15, Liquid Glass na macOS 26 (`#available`) | Decyzja właściciela produktu |
| Klient S3 | **Własny, lekki klient na URLSession + SigV4** (zamiast AWS SDK for Swift) | Pełna kontrola nad transportem: proxy SOCKS przez tunel SSH, przypinanie certyfikatów self-signed, HTTP bez TLS, wznawianie multipart. Zasada „zgodność z protokołem S3, nie z dostawcami” — potrzebujemy tylko API S3, STS (assume-role) i SSO portal. |
| SSH | Wbudowana biblioteka (sandbox wyklucza `/usr/bin/ssh`). Start: **swift-nio-ssh** + lokalny serwer SOCKS5 na 127.0.0.1 | Czysty Swift, łatwy ProxyJump (zagnieżdżone kanały). Ryzyko: brak kluczy RSA → plan B: libssh2. |
| Sekrety | Keychain | |
| Sandbox | Włączony od początku, security-scoped bookmarks dla `~/.aws`, `~/.ssh`, folderów pobierania | Decyzja właściciela produktu |
| Testy | Swift Testing; integracyjne na **Silo** (`pgsty/silo`) w Dockerze i opcjonalnie na AWS | |
| Aktualizacje | Sparkle (etap 7) | |
| Build | SwiftPM (`Package.swift`) + skrypt pakujący `.app` z entitlements; projekt Xcode (XcodeGen) w etapie 7 | Na tym Macu nie ma jeszcze Xcode — patrz „Blokery” |

## 2. Moduły

```
Package.swift
Sources/
  BucketeerCore/        modele, błędy, SigV4, klient S3 (REST + XML), wykrywanie możliwości serwera
  BucketeerAccounts/    konta, Keychain, parser ~/.aws, SSO, STS assume-role, bookmarks (etap 1)
  BucketeerTransfer/    silnik transferów: kolejka-aktor, multipart, wznawianie, historia (etap 3)
  BucketeerSSH/         tunel SSH, ProxyJump, agent, SOCKS5 (etap 6)
  BucketeerApp/         aplikacja SwiftUI (okna, sidebar, lista, kolumny, inspektor, ustawienia)
Tests/
  BucketeerCoreTests/          testy jednostkowe (bez sieci)
  BucketeerIntegrationTests/   testy na Silo / AWS, uruchamiane tylko z BUCKETEER_IT=1
scripts/                       bundle-app.sh, silo.sh
docker-compose.yml             Silo do testów
```

## 3. Etapy

Po każdym etapie z UI: **review Fable** (zgodność z HIG i specyfikacją) przed przejściem dalej.

| # | Etap | Zakres | Gotowe, gdy |
|---|---|---|---|
| 0 | Fundament | Pakiet, SigV4 (testy na wektorach AWS), klient S3: ListBuckets, ListObjectsV2 (prefiks/delimiter/paging), Head/Get/Put/Delete/Copy, błędy S3, path-style/virtual-host/Auto, HTTP; Silo w Dockerze; szkielet aplikacji | `swift test` zielony, testy integracyjne zielone na Silo, aplikacja startuje |
| 1 | Konta i poświadczenia | Model konta (3 typy), Keychain, arkusz dodawania konta, parser `~/.aws` (powiązanie z plikiem), SSO (device flow + cache), assume-role z profilu, sandbox: bookmarks + ekrany „Grant Access”, HTTP z zgodą, certyfikat self-signed (przypięcie odcisku) | Dodanie konta AWS/Silo/importowanego profilu działa w sandboxie |
| 2 | Przeglądanie | Okno główne (sidebar, toolbar, pasek ścieżki), lista na NSTableView z doładowywaniem, filtr, widok kolumnowy, inspektor (Info/Metadata), stany puste/błędy, ulubione | Przeglądanie bucketu ze 100k obiektów jest płynne |
| 3 | Transfery | Silnik (multipart, równoległość, retry, checksumy, limity), trwała historia + wznawianie po restarcie, popover i okno Transfers, drag & drop z/do Findera (file promises), dwuklik = pobierz i otwórz | Przerwany upload 5 GB wznawia się po restarcie aplikacji |
| 4 | Operacje na obiektach | Usuwanie (z Undo w bucketach wersjonowanych, „Always confirm deletes”), kopiuj/przenieś/zmień nazwę, nowy folder, ostrzeżenie o dużych operacjach, edycja metadanych (Apply), SSE-S3/SSE-KMS przy uploadzie | Wszystkie operacje z menu działają na AWS i Silo |
| 5 | Wersjonowanie i lifecycle | Show Versions (lista i kolumny), restore/delete wersji, włączanie/zawieszanie wersjonowania, okno Bucket Settings, edytor reguł lifecycle z combo klas storage, błędy serwera przy zapisie | Reguły zapisują się i odczytują bez strat (także „Custom”) |
| 6 | Łączność | Tunel SSH (hasło, klucz, agent), ProxyJump, TOFU kluczy hosta, ostrzeżenie o zmianie klucza, stany tunelu, Test Connection etapami | Silo za bastionem w Dockerze działa przez łańcuch 2 hostów |
| 7 | Wykończenie i dystrybucja | Projekt Xcode, ikona (Icon Composer), pełne menu i skróty, dostępność, Liquid Glass, Sparkle, podpis Developer ID, notaryzacja | Notaryzowany DMG z działającą aktualizacją |

Etapy 1 i 6 (SSH) oraz 3 i 5 są w dużej mierze niezależne — można je prowadzić w osobnych sesjach po ustabilizowaniu etapu 0.

## 4. Decyzje dla otwartych pytań z rewizji 3 (domyślne, do zmiany przez właściciela produktu)

1. **SSH agent w sandboxie:** wyjątek w entitlements (`temporary-exception`) na ścieżki gniazd agenta — dozwolone przy Developer ID. Weryfikacja prototypem w etapie 6; jeśli się nie uda, agent przechodzi po MVP.
2. **`~/.aws`:** odczyt i zapis (wspólny cache SSO z `aws sso login`) — spójne z „powiązaniem z plikiem”.
3. **Domyślne ustawienia uploadu per bucket:** lokalne, na tym Macu.
4. **Kopia do innego bucketu:** szyfrowanie wg domyślnych ustawień bucketu docelowego (nie źródła); w obrębie tego samego bucketu — zachowane jak w źródle.
5. **Widok kolumn bez podglądu:** akceptujemy (inspektor zastępuje podgląd).
6. **Ostrzeżenie o dużych operacjach:** można wyłączyć checkboxem w Settings ▸ General.
7. **Assume-role:** nieudane odświeżenie sesji wstrzymuje transfery tego konta (jak SSO) z akcją „Sign In Again / Retry”.

## 5. Blokery i ryzyka

- **Brak Xcode na tym Macu.** Etapy 0–6 da się rozwijać z SwiftPM i narzędziami wiersza poleceń (sprawdzone: SwiftUI, `glassEffect`, Swift Testing). Xcode jest potrzebny najpóźniej w etapie 7 (Icon Composer, katalogi zasobów, archiwizacja, notaryzacja) i wygodny wcześniej (podgląd, debugger, Instruments).
- **Konto Apple Developer** — potrzebne do podpisu Developer ID i notaryzacji (etap 7). Wcześniej podpis ad-hoc.
- **swift-nio-ssh bez RSA** — jeśli użytkownicy mają klucze RSA, potrzebny libssh2 (budowanie C + OpenSSL w sandboxie).
- **NSTableView/NSBrowser w SwiftUI** — wydajność przy 100k+ wierszy wymaga AppKit przez `NSViewRepresentable`.
