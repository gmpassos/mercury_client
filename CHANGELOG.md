## 2.5.0

- `HttpClient`: pending requests tracking.
  - `HttpClient.pendingRequests` (all the clients) and `pendingRequestsCount`
    (an instance): a request is pending from the call until its `Future`
    completes (an asynchronous authorization, the retries and the
    interceptor included; an error thrown, also by an interceptor, never
    leaves it counted). Requests made calling the `clientRequester` directly
    are not counted.
  - `HttpClient.onPendingRequestsChanged`: a `Stream` of the count.
  - `HttpClient.whenIdle({quiet, timeout})`: completes once no request is
    pending for `quiet` (`false` if `timeout` passes first).
- `HttpClient.requestTimeout` (default `null`: no limit): a request attempt
  that times out completes with an error response of status `0`, with an
  `HttpError` whose `isTimeout` is `true`. Handled as a network error (the
  browser client retries a safe method, without asking the authorization
  provider again: a `POST` is never resent). Kept by `withBaseURL`.
  - `HttpClient.defaultRequestTimeout` (static): for the clients without a
    `requestTimeout` (`Duration.zero`: no limit). `effectiveRequestTimeout`:
    the one applied.
  - Browser: `XMLHttpRequest.timeout`.
  - VM: the connection timeout (also a timeout response, not a
    `SocketException`) and a timeout of the response. A timed out request
    is stopped (its connection closed, also while its body is arriving): no
    `progressListener` call, `responseProcessor` or token of
    `autoChangeAuthorizationToBearerToken` after the timeout. Clients with
    different timeouts sharing a requester (`withBaseURL`) keep their own
    connection timeout (a `dart:io` client per timeout).
- `HttpClientRequester.abortPendingRequests`: aborts the requests in flight
  or waiting to be retried (browser: `XMLHttpRequest.abort`; a status `0`
  error response, not retried), also one whose authorization provider is
  still resolving a new credential (not waiting for it). The other
  requesters don't abort (return `0`).
- Fixes:
  - Browser: an aborted or timed out request never completed (only the
    `load` and `error` events were listened). Its `Future` now completes, at
    most once.
- Tests:
  - Test server: a `slow` route (`?ms=n`), answered concurrently, and a
    `slow-body` route (the body's end after `?ms=n`).

## 2.4.1

- SDK: `^3.13.0`.
- Dependencies:
  - `swiss_knife: ^3.4.2`: `MimeType.parse` keeps the charset of the
    `text`/`txt` and `jpeg`/`jpg` aliases (a `contentType: 'text; charset=...'`
    now sends its charset), returns `audio/mpeg` for `mp3` and
    `application/xhtml+xml` for `xhtml`, and rejects `'/foo'`.
- Fixes:
  - A `String` body is encoded with the charset of the request `Content-Type`
    (it was always UTF-8: a `charset=ISO-8859-1` body was sent as UTF-8).
  - `HttpRequest.headerContentTypeCharset`: a `charset` without a value is
    ignored (it threw a `RangeError`).
  - VM client: a response of an image (other than SVG), audio, video or font
    with a `charset` (e.g. `image/jpeg; charset=utf-8`) is kept as bytes (it
    was decoded as a `String`, corrupting the bytes).
- Tests:
  - Test server: the `echo` JSON is UTF-8, and `bytes` accepts `?type=`.

## 2.4.0

- SDK: `>=3.13.0 <4.0.0`.
  - `dart format` (tall style).
  - Private named parameters as initializing formals (`this._error`):
    `prefer_initializing_formals` and `strict_top_level_inference` fixes.
- Dependencies:
  - `swiss_knife: ^3.3.14`, `collection: ^1.19.1`, `web: ^1.1.2`,
    `js_interop_utils: ^1.1.1`.
  - Dev: `lints: ^6.1.0`, `test: ^1.33.0`, `async: ^2.13.1`,
    `dependency_validator: ^5.1.0`, `coverage: ^1.16.0`.
- Fixes:
  - Browser client: a `401` retried with a new credential (from an
    `Authorization.fromProvider`) sent the rejected credential again:
    `HttpRequest.copyWithAuthorization` kept the previous `Authorization`
    header, applied after the new one.
    - A `POST` form retried: its parameters stay in the body (not also added
      to the URL), and `noQueryString` is kept.
  - VM client: an `OPTIONS` request threw `UnsupportedError`.
  - `BasicCredential`: the `Authorization` header uses the standard Base64
    alphabet (it used the URL-safe one: `-` and `_` instead of `+` and `/`),
    and UTF-8 (a character above `0xFF` threw an `ArgumentError`).
  - `HttpCache`:
    - An expired entry was never valid again (the stored request kept its
      old access time): every later request was sent again.
    - A response is cached per credential (`authorization`: its header, URL
      parameters or JSON body field): a response for one credential was
      returned for another.
    - A network error (status `0`) or a server error (`5xx`) is not cached.
    - The `queryParameters` and a `Map`/`List` `body` are copied: changed by
      the caller, the entry was lost.
    - `getCachedRequest`/`getCachedRequestURL`: not an expired entry.
    - A `body` without `length` (e.g. an `int`) threw computing the memory
      size.
    - `getURL` ignored the `authorization`.
  - `HttpRequester`: the `body` was lower-cased.
  - `HttpBody` and `List<int>.toByteBuffer`: a byte view
    (`Uint8List.sublistView`) returned its whole buffer.
  - A `TypedData` list is its bytes: `HttpBody` (`size`, `asByteArray`),
    `toUint8List`, and the `Content-Length` of a request (an `Int16List` has
    2 bytes per element; its elements were truncated, or counted as bytes).
  - `HttpBody.asBlob` threw (VM) or built a wrong `Blob` (browser) for a
    `ByteBuffer`, bytes or `String` body; `createHttpBlob` accepts a list of
    parts (`String`, `ByteBuffer`, `TypedData`, bytes or blobs), and a list
    of `int`s is bytes (VM and browser). A browser blob's `mimeType` is its
    `Blob` type.
  - A `ByteBuffer` or blob request body was sent as its `toString()`.
  - `HttpRequest`: no `Content-Length` with a `chunked`
    `Transfer-Encoding` (it was only set with one).
  - `PATCH` with parameters and no body: the JSON body has a `Content-Type`.
  - The `parameters` map passed to a request is no longer changed (an
    unmodifiable map threw).
  - Request URLs (and `buildURLWithQueryParameters`) keep an escaped path
    (`%2F` was sent as `/`) and repeated query parameters (`?a=1&a=2` was
    sent as `?a=2`).
  - VM client: a response header with many values is joined with `, ` (as
    in a browser), instead of only its first value (except `Set-Cookie`:
    still its first value, since an `Expires` date has a `, `).
  - Progress listeners: the `ratio` is `null` when the total is unknown (it
    was negative or `NaN`), and the VM counts bytes (not characters) of a
    text body.
  - Browser client: a `3xx` response without body could throw.
  - The `HttpError` of a JSON request has the requested URL.
- Performance (see `benchmark/HISTORY.md`):
  - VM: the response body is read in chunks (`BytesBuilder`), not one byte at
    a time: a 1MB download 4.4x faster, a 256KB upload (echoed) 3.6x.
  - `HttpCache`: entries ordered by size (`SplayTreeSet`) and a running total
    of the used memory (no sort of all entries per stored response); one map
    access per lookup; timed out entries checked at most once per second
    when over the memory limit: a miss with a memory limit 105x (JS) to 265x
    (Wasm) faster.
  - Requests: no asynchronous step for an already resolved authorization or
    without an interceptor: 30% (VM), 35% (JS) and 41% (Wasm) faster.
  - `HttpStatus` checks without allocating lists.
  - Browser: forbidden request headers looked up in a set; the request body
    converted with `toJS` (not `jsify`): a 256KB upload ~18% faster on Wasm.
  - URLs: `Uri.queryParameters` (not `queryParametersAll`) unless a parameter
    is repeated.
- Benchmarks: `benchmark/` (VM, Chrome JS and Chrome Wasm), with the results
  history in `benchmark/HISTORY.md`.
- Tests: regression tests, and integration tests (`OPTIONS`, the `401`
  retry, binary bodies, progress, many-valued headers). Coverage (VM):
  76.6% -> 92.1%.

## 2.3.3

- CI (GitHub Actions):
  - `actions/checkout`: `v3` -> `v7`.
  - `codecov/codecov-action`: `v3` -> `v7` (token passed as the `token`
    input).

## 2.3.2

- Browser client retries:
  - A network error (status `0`) is retried again, up to 3 times (after 200,
    400 and 600 ms), but only for a `GET`, `HEAD` or `OPTIONS`
    (`networkErrorRetryMethods`): a `0` may be a connection lost after the
    server processed the request, and a `POST`, `PUT`, `PATCH` or `DELETE`
    sent again could be applied twice. It was sent only to the authorization
    retry, which doesn't retry without an authorization provider (or with a
    static credential), so it was never retried.
    - With an authorization provider, a `0` of any method is still retried
      once by the authorization retry (a `401` without CORS headers is also a
      `0` in a browser).
  - A `401` with an authorization provider (`Authorization.fromProvider`):
    its retry uses a new credential. `resolveCredential` returned the cached,
    rejected one, so the provider was never called again.
  - Concurrent requests rejected (`401`) with the same credential: resolved
    again only once. A retry uses the credential already resolved again by
    another request (compared with its `Authorization` header), instead of
    discarding it and calling the provider again.
- `Authorization.resolveCredential`: a `lastError` with status `401` (a
  rejected credential) resolves it again (a resolvable `Authorization`),
  calling the provider with it.
- Fix: `HttpBody.bytesToString`: a `LATIN-1` charset decoded the bytes as
  UTF-8 (wrong characters, or an error, for bytes above `0x7F`).
- Fix: `HttpRequest.headerAccept`: read the header `Content-Accept` (always
  `null`) instead of `Accept`.
- Tests:
  - Unit tests (`mercury_client_unit_test.dart`, VM and browser): HTTP
    methods, URLs, statuses, credentials, `Authorization`, `HttpBody`,
    `HttpRequest`, extensions, `HttpClient` / `HttpCall` / `HttpCache` /
    `HttpRequester` with `HttpClientRequesterSimulation`.
  - Integration tests against the test server (`echo`, `token`,
    `504-once`): credentials as received, `autoChangeAuthorizationToBearerToken`,
    headers, `PUT` / `PATCH` / `DELETE`, interceptor, `HttpCache`, and the
    browser retries.
  - VM line coverage: 46.5% → 78.0%.

## 2.3.1

- `HttpStatus.isStatusAccessError`: now also `401` (not authenticated), `402`,
  `421`, `422`, `423`, `424`, `425`, `426` and `428`, so `isStatusError` /
  `isError` are `true` for them. A client treating only `isError` responses as
  errors took them as a successful response with no content (e.g. a `401` of
  a lost login).
  - Still not errors: `404` (an absent resource) and `429`.

## 2.3.0

- Change use of `dart:html` to package `web`.

- `HttpRequest`:
  - `sendData`: return `Object?` (instead of `dynamic`).

- swiss_knife: ^3.3.0
- web: ^1.1.0
- js_interop_utils: ^1.0.6

## 2.2.5

- `HttpClient`:
  - `requestJSON`, `getJSON`, `optionsJSON`, `postJSON`, `putJSON`:
    - Call `_jsonDecodeResponse` to handle response errors, and avoid direct call to `_jsonDecode`.
  - `_jsonDecodeResponse`: throw an `HttpError` on error status responses.

- New `WithHttpStatus`.

- `HttpError`: now extends `Error` with `WithHttpStatus`.
  - Added field `httpStatus`.

- swiss_knife: ^3.2.3
- collection: ^1.19.0

- lints: ^5.1.1
- test: ^1.25.15
- stream_channel: ^2.1.4
- async: ^2.13.0
- coverage: ^1.11.1

## 2.2.4

- `HttpBody`:
  - Optimize internal resolution of: `size`, `asString`, `asByteBuffer`, `asByteArray`.

## 2.2.3

- `HttpBody`:
  - Added `bytesToString`, to correctly convert `body` bytes using `mimeType` to determine the `Encoding`. 

- `BasicCredential.base64`:
  - Use `utf8` to decode.

- `browser.HttpRequest()`:
  - `responseType = 'arraybuffer'`

- `HttpClient`:
  - Pass parameter `responseType` to the requests.

- sdk: '>=3.3.0 <4.0.0'

- swiss_knife: ^3.2.2
- charset: ^2.0.1
- test: ^1.25.8
- coverage: ^1.9.2

## 2.2.2

- `HttpResponse`:
  - Added field `error`.

- `HttpClientRequesterBrowser`: better error handling and body/message parsing for HTTP errors. 

- swiss_knife: ^3.2.0
- test: ^1.25.2

## 2.2.1

- lints: ^3.0.0
  - Fix lints.
- swiss_knife: ^3.1.6
- coverage: ^1.7.2
- dependency_validator: ^3.2.3

## 2.2.0

- `HttpStatus`: added `isStatusRedirect`.
- `HttpResponse`: added `redirects` and `redirectToLocation`.
- Dart CI: update and optimize jobs.

- sdk: '>=3.0.0 <4.0.0'

- swiss_knife: ^3.1.5
- collection: ^1.18.0
- lints: ^2.1.1
- test: ^1.24.6
- stream_channel: ^2.1.2
- async: ^2.11.0
- coverage: ^1.6.3

## 2.1.8

- swiss_knife: ^3.1.3
- test: ^1.22.1

## 2.1.7

- `HttpClient`:
  - Added `userAgent`.
- `HttpClientRequester`: 
  - Added `setupUserAgent`.
- `HttpClientRequesterIO`:
  - `req.headers.add` with `preserveHeaderCase`:
    Some servers (like IPP printers) won't accept lower-case headers. 
- `HttpRequest`:
  - `updateContentLength`: won't set `Content-Length` if `Transfer-Encoding: chunked` is defined.
  - `sendDataAsString`: tries to decode using UTF-8 and if fails uses LATIN1.
- sdk: '>=2.18.0 <3.0.0'
- collection: ^1.17.0
- lints: ^2.0.1
- stream_channel: ^2.1.1
- async: ^2.10.0 
- dependency_validator: ^3.2.2
- coverage: ^1.6.1

## 2.1.6

- Browser implementation:
  - Ignore forbidden headers for a request.

## 2.1.5

- Improve GitHub CI.
- swiss_knife: ^3.1.1

## 2.1.4

- Added `HttpClient.jsonDecoder`.

## 2.1.3

- Fix upload of raw bytes (`Uint8List`).

## 2.1.2

- Improve `HttpRequest` handling of body headers:
  - `Content-Type` (`Mime-Type` and `charset`)
  - `sendData` (request body) as bytes.
  - `Content-Length` from `sendData`.
- Improve request logging.
- `HttpClient` request `parameters` values now can be a `Object?`.

## 2.1.1

- `parameters` now accepts `Map<String,String?>`.
- Using Dart coverage for `VM` and `Browser` tests.
- Improved tests.
- Migrated from `pedantic` to `lints`.
- lints: ^1.0.1
- swiss_knife: ^3.0.8
- dependency_validator: ^3.1.0

## 2.1.0

- Added `HttpClientInterceptor`.
- Added missing `HttpClient.requestHEAD` implementation.
- `HttpCache`: added `onStaleResponse` and `staleResponseDelay`, to allow
  use of already cached response while requesting a new response.

## 2.0.3

- Add `header` parameter to request methods.
- `HttpCache`: fix `parameter` issue to identify already cached request.
- swiss_knife: ^3.0.7

## 2.0.2

- Null Safety adjustments.

## 2.0.1

- Sound null safety compatibility.
- enum_to_string: ^2.0.1
- swiss_knife: ^3.0.6
  
## 2.0.0-nullsafety.3

- Null safety adjustments.
- swiss_knife: ^3.0.5. 

## 2.0.0-nullsafety.2

- Null Safety adjustments.
- swiss_knife: ^3.0.2
  
## 2.0.0-nullsafety.1

- Dart 2.12.0:
  - Sound null safety compatibility.
  - Update CI dart commands.
  - sdk: '>=2.12.0 <3.0.0'
- enum_to_string: ^2.0.0-nullsafety.1
- swiss_knife: ^3.0.1
- collection: ^1.15.0-nullsafety.4
  
## 1.1.19

- Better handling of body for responses of status from 400 to 599.
- Fix `_jsonDecode`: better handling of null json. 
- Dart 2.12.0+ compliant: `dartfmt` and `dartanalyzer`.
- swiss_knife: ^2.5.26

## 1.1.18

- Added `browser` test.
  - Tests now runs with `vm` and `browser` platform.
  - The browser test uses `spawnHybridUri`, to run at the same time the `TestServer` in VM.
  - The VM test run normally, running `TestServer` in the same VM of tests.
- `.github/workflows`: Now supports tests in FireFox. 
- Added dev_dependencies:
  - stream_channel: ^2.0.0
  - async: ^2.4.2

## 1.1.17

- Added parameter `queryString`.
- Added `ProgressListener`.

## 1.1.16

- `HttpRequest` and `HttpClient`: Added `noQueryString` parameter.

## 1.1.15

- `HttpClient`:
  - `baseURL` now is normalized with `trimLeft()`, since any URI can't start with spaces.
  - Added `withBasePath` and `withBaseURL`.
  - `PUT`, `PATH` and `DELETE` now accepts `queryParameters`.
- `Authorization`: credential resolution handles better exceptions when calling [authorizationProvider].
- `HttpBody`: Added `isMap` and `asMap`.
- swiss_knife: ^2.5.20

## 1.1.14

- Renamed `HttpBody` to `HttpRequestBody`.
- New class `HttpBody`, to wrap multiple types of data body.
- `HttpResponse.body` now is a `HttpBody` no a `String`.
- enum_to_string: ^1.0.14
- swiss_knife: ^2.5.19
  
## 1.1.13

- Using `encodeJSON` that accepts more dynamic trees.
- Avoid empty querystring at the end of path (`.../foo?`) for empty `queryParameters`. 
- enum_to_string: ^1.0.13
- swiss_knife: ^2.5.16

## 1.1.12

- `buildURLWithQueryParameters`:
  - avoid empty fragment in URL.
  - new parameter `removeFragment` to force null URL fragment. 
- swiss_knife: ^2.5.13

## 1.1.11

- swiss_knife: ^2.5.12
- pedantic: ^1.9.2
- test: ^1.15.3
- test_coverage: ^0.4.3

## 1.1.10

- Added `HttpResponse.bodyMimeType`.
- Change parameter name `queryParameters` to `parameters`.
- Request `parameters` now accepts variables in values: `{{var}}`.
- dartfmt.
- swiss_knife: ^2.5.10
- CI: dartanalyzer

## 1.1.9

- `HttpBody: can be generated by a `Function` that can receive `parameters`.
- `HttpCall`: Defines and performs HTTP calls.
- swiss_knife: ^2.5.5

## 1.1.8

- Refactor class Authorization: _AuthorizationStatic, _AuthorizationResolvable.
- Change field HttpClient.authorization from Credential to Authorization.
- Added HttpClient.authorizationResolutionInterceptor
- swiss_knife: ^2.5.3

## 1.1.7

- Fix HTTPS request for dart:io implementation.
- Reuse connections for dart:io implementation.
- Added example.
- Fix documentation.
- dartfmt.

## 1.1.6

- Implementation of DELETE HTTP Method.
- Added HttpClient.urlFilter: HttpClientURLFilter
- Internally use of `HttpMethod` enum when possible. Avoids use of Method as String.
- API Documentation.
- dartfmt and clean code.
- swiss_knife: ^2.4.1

## 1.1.5

- getHttpClientRuntimeUri()
- HttpRequester integrated with JSONPaging.
- HttpResponse.asJSONPaging

## 1.1.4

- HttpResponse.bodyType/isBodyTypeJSON
- BearerCredential.findToken
- fix HttpResponse.getResponseHeader()
- getHttpMethod()
- swiss_knife: ^2.3.9

## 1.1.3

- swiss_knife: ^2.3.7

## 1.1.2

- Fix HttpCache to identify requests with complex body already in cache.
- HttpError: response body as HttpError.message.
- swiss_knife: ^2.3.4

## 1.1.1

- swiss_knife: ^2.3.1

## 1.1.0

- Fix parsing of Uri path with encoded char (ex.: %20).
- Fix automatic set of application/x-www-form-urlencoded when sending POST query parameters.
- Retry request with network error.
- Fix HttpCache requests with dynamic body.
- swiss_knife: ^2.3.0

## 1.0.9

- BearerCredential.fromJSONToken

## 1.0.8

- HttpClient: fullPath parameter to indicate that the path is full (from root).
- HttpClient._buildRequestAuthorization: fix case when result is a null credential.

## 1.0.7

- JSONBodyCredential: creates a JSON body with authentication for each request.
- HttpBody: now a request body is dynamic, it can be Map and List (automatically converted to JSON) or a normal String.

## 1.0.6

- Public method buildRequestURL.
- HttpCache class: handles requests cache with entries timeout and memory limit.


## 1.0.5

- Update dependencies.
- Code analysis.

## 1.0.4

- Update dependencies.
- Code analysis.

## 1.0.3

- Add Author and License to README.

## 1.0.1

- Code analysis

## 1.0.0

- Initial version, created by Stagehand
