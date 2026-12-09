# microos S3 — uwagi o zgodności (z testów Bucketeera)

Serwer: `http://192.168.0.5:9000` (`Server: microos`), 2026-12-06. Testy podpisanymi żądaniami SigV4 z BucketeerCore.

## 1. P1 — ścieżka żądania nie jest dekodowana (klucze zapisują się z `%20`)

- Klient wysyła `PUT /test-bucket/Zrzut%20ekranu%202026-07-13%20o%2021.01.11.png` (poprawne kodowanie RFC 3986 — tak robi każde SDK AWS).
- microos zapisuje klucz **dosłownie** jako `Zrzut%20ekranu%202026-07-13%20o%2021.01.11.png`. Dowód: `ListObjectsV2` z `encoding-type=url` zwraca `<Key>Zrzut%2520ekranu%25202026-07-13%2520o%252021.01.11.png</Key>`.
- Skutek: klient, który z listingu dostaje klucz `Zrzut%20ekranu…` i poprawnie go koduje (`Zrzut%2520ekranu…`), dostaje `404 NotFound` na HEAD/GET, a `DELETE` „udaje się” (204), ale nic nie usuwa — obiekt wraca po odświeżeniu.
- Poprawka: w routerze S3 percent-dekodować **ścieżkę** (bucket i klucz) przed użyciem jako nazwy obiektu. W ścieżce `+` to dosłowny plus (nie spacja). Kanoniczne URI do weryfikacji SigV4 liczyć z **surowej** (zakodowanej) ścieżki, tak jak przyszła — po dekodowaniu ponownie zakodować każdy segment RFC 3986 (bez podwójnego kodowania dla S3).
- To samo dotyczy `x-amz-copy-source` (CopyObject/UploadPartCopy): wartość jest URL-zakodowana i trzeba ją zdekodować.
- Istniejące obiekty z `%XX` w nazwie trzeba będzie przemianować albo usunąć po poprawce.

## 2. P1 — `GET /` nie implementuje ListBuckets

- Podpisane `GET /` zwraca `400 InvalidBucketName` („bad bucket or key”). Powinno zwracać `200` z `ListAllMyBucketsResult` (`<Buckets><Bucket><Name>…</Name><CreationDate>…</CreationDate></Bucket>…`, `<Owner>`).
- Niepodpisane `GET /` powinno dawać `403 AccessDenied` (tak jak reszta), a nie `InvalidBucketName`.
- Bucketeer od teraz traktuje to łagodnie („Can’t list buckets” + „Add Bucket by Name…”), ale inne klienty (aws cli, rclone, Cyberduck) zakładają, że ListBuckets działa.

## 3. P2 — drobne

- `Connection: close` w każdej odpowiedzi: brak keep-alive spowalnia listowanie i multipart (nowe TCP na każde żądanie). Warto wspierać HTTP/1.1 keep-alive.
- `EncodingType` jest deklarowany tylko gdy klient prosi o `encoding-type=url` — to poprawne; upewnić się, że wtedy kodowane są też `Prefix`, `Delimiter`, `StartAfter`, `NextKeyMarker` i `CommonPrefixes/Prefix` (jak w AWS: spacja → `+`).
- Odpowiedzi na HEAD z błędem mają `Content-Length` treści błędu — dozwolone, ale ciała nie wolno wysyłać (sprawdzić, że go nie ma).

## Co działa poprawnie

- SigV4 (nagłówkowy) dla GET/HEAD/PUT/DELETE i ListObjectsV2.
- HEAD/GET: `Content-Length`, `ETag` (= MD5 dla zwykłego PUT), `Last-Modified`, `Accept-Ranges`, `x-amz-version-id`.
- `ListObjectsV2` z `delimiter`, `max-keys`, `encoding-type=url`.
- Anonimowe żądania → `403 AccessDenied`.

---

# Release 18 — ponowny test (2026-12-06)

Zestaw 27 testów (`BucketeerCore`, SigV4, path-style) na tymczasowym buckecie `bucketeer-compat-<ts>`, usuniętym po teście. Wynik: **25/27**.

## Naprawione względem release 17

- **P1-1 dekodowanie ścieżki** — PUT/HEAD/GET/DELETE/CopyObject działają dla kluczy ze spacjami, polskimi znakami, `+`, `%`, `&`, `=`, `~`, `*`, `()`; ETag = MD5; listing zwraca dokładnie te klucze; DELETE faktycznie usuwa.
- **P1-2 ListBuckets** — podpisane `GET /` zwraca listę, nowy bucket jest na niej; niepodpisane → `403`.
- **P2 keep-alive** — 0/58 odpowiedzi z `Connection: close`.
- HEAD z błędem: `404` bez ciała. `Prefix` w ListObjectsV2 kodowany przy `encoding-type=url`.

## Działa też

CreateBucket/HeadBucket/DeleteBucket (z poprawnym `409 BucketNotEmpty`), paginacja ListObjectsV2, delimiter/CommonPrefixes ze spacją, Range GET (206), NoSuchKey, tagowanie, multipart 5+5+1 MiB (ETag `-3`, ListParts, Complete, Abort), wersjonowanie (2 wersje + delete marker), `GET ?lifecycle` → `404 NoSuchLifecycleConfiguration`.

## Nowe problemy

1. **P1 — Content-Type i `x-amz-meta-*` nie są zapisywane.** `PUT` z `Content-Type: text/x-test` i `x-amz-meta-owner: bucketeer` → HEAD zwraca `Content-Type: application/octet-stream` i żadnych `x-amz-meta-*`. Pliki pobierane z innych klientów/przeglądarki tracą typ MIME, inspektor metadanych w Bucketeerze jest pusty. (W release 17 tego nie testowałem.)
2. **P2 — ListMultipartUploads z `encoding-type=url` koduje `Key`, ale nie deklaruje `<EncodingType>url</EncodingType>`.** Klient nie wie, że ma dekodować → widzi `multi+part+%C5%BC.bin` i nie może przerwać/wznowić uploadu pod tym kluczem. Dodać `EncodingType` (jak w ListObjectsV2) i kodować też `KeyMarker`, `NextKeyMarker`, `Prefix`, `Delimiter`.
3. Nagłówek `Server` zmienił się z `microos` na `Standalone-Protection` — zamierzone (rebranding produktu).
- Problemy 1–2 przekazane do poprawki w release 19/20; ponowny test po wdrożeniu.

# Release 22 — ponowny test 2026-12-09 (urządzenie pod `http://192.168.0.6:9000`)

Wynik: **27/27**. Oba problemy z release 18 naprawione:
- `Content-Type` i `x-amz-meta-*` są zapisywane i zwracane przez HEAD.
- ListMultipartUploads z `encoding-type=url` deklaruje `EncodingType`, klucz dekoduje się poprawnie.

Keep-alive: 0/61 odpowiedzi z `Connection: close`. Usuwanie wersji `null` i delete markerów w buckecie z wersjonowaniem działa jak w AWS.
