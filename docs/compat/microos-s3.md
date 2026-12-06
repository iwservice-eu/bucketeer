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
