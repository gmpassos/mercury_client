import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:swiss_knife/swiss_knife.dart';

import 'http_client.dart';

/// HttpClientRequester implementation for VM [dart:io].
class HttpClientRequesterIO extends HttpClientRequester {
  /// The `dart:io` clients, keyed by their `connectionTimeout` (`null`: no
  /// limit), created on demand by [_ioClientFor].
  ///
  /// One per connection timeout, instead of setting a shared client's
  /// `connectionTimeout` per request: `dart:io` reads it later (when it
  /// connects, and on each redirect), so concurrent requests of clients with
  /// different timeouts sharing this requester (see `HttpClient.withBaseURL`)
  /// would get each other's. Few in practice: one per distinct
  /// [HttpClient.requestTimeout] in use.
  final Map<Duration?, io.HttpClient> _ioClientsByConnectionTimeoutCache = {};

  /// The user agent of every client of [_ioClientsByConnectionTimeoutCache]
  /// (see [_setupMercuryUserAgent]), also set on those created later.
  late String _userAgent;

  late final String _initialUserAgent;

  HttpClientRequesterIO() {
    var ioClient = _ioClientFor(null);
    _initialUserAgent = ioClient.userAgent?.trim() ?? '';
    _setupMercuryUserAgent();
  }

  /// The `dart:io` client whose connection attempts are bounded by
  /// [connectionTimeout] (`null`: no limit), created (with the current
  /// [_userAgent]) on the first use of that timeout.
  io.HttpClient _ioClientFor(Duration? connectionTimeout) =>
      _ioClientsByConnectionTimeoutCache.putIfAbsent(connectionTimeout, () {
        var ioClient = io.HttpClient()..connectionTimeout = connectionTimeout;
        // Not yet initialized for the first client (the constructor's).
        if (_ioClientsByConnectionTimeoutCache.isNotEmpty) {
          ioClient.userAgent = _userAgent;
        }
        // After `close`, as the other clients: its requests fail (as a
        // single shared client's would), and nothing is left open.
        if (_closed) {
          ioClient.close();
        }
        return ioClient;
      });

  @override
  bool setupUserAgent(String? userAgent) {
    _setupMercuryUserAgent(userAgent);
    return true;
  }

  @override
  void stdout(Object? o) => io.stdout.writeln(o);

  @override
  void stderr(Object? o) => io.stderr.writeln(o);

  void _setupMercuryUserAgent([String? userAgent]) {
    if (userAgent == null) {
      var dartAgent = _initialUserAgent;
      var mercuryAgent = 'mercury_client';
      userAgent = dartAgent.isNotEmpty
          ? '$dartAgent ($mercuryAgent)'
          : mercuryAgent;
    }

    _userAgent = userAgent;
    for (var ioClient in _ioClientsByConnectionTimeoutCache.values) {
      ioClient.userAgent = userAgent;
    }
  }

  /// Set by [close]: clients created afterwards by [_ioClientFor] are closed
  /// too.
  bool _closed = false;

  @override
  void close() {
    _closed = true;
    for (var ioClient in _ioClientsByConnectionTimeoutCache.values) {
      ioClient.close();
    }
  }

  @override
  Future<HttpResponse> doHttpRequest(
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
  ) async {
    var uri = Uri.parse(request.requestURL);

    if (log) {
      this.log('REQUEST: $request > URI: $uri');
    }

    var requestTimeout = client.effectiveRequestTimeout;

    // Also bounds the connection: a connection attempt still running after
    // the `timeout` below can't be cancelled (no request opened yet), and
    // without it would last until the OS's connect timeout. Set per request,
    // since this requester can be shared by clients (see
    // `HttpClient.withBaseURL`), by a `dart:io` client of its own (see
    // [_ioClientsByConnectionTimeoutCache]).
    //
    // Longer than the `timeout` below, so the two never race: an equal one
    // could expire first (its timer may start first), and `dart:io` throws a
    // `SocketException` ("HTTP connection timed out") instead of the
    // timeout response.
    var ioClient = _ioClientFor(
      requestTimeout != null ? requestTimeout + _connectionTimeoutMargin : null,
    );

    var attempt = _IORequestAttempt();

    if (requestTimeout == null) {
      return _doHttpRequestImpl(
        ioClient,
        client,
        request,
        uri,
        progressListener,
        log,
        attempt,
      );
    }

    try {
      return await _doHttpRequestImpl(
        ioClient,
        client,
        request,
        uri,
        progressListener,
        log,
        attempt,
      ).timeout(requestTimeout);
    } on TimeoutException catch (timeoutError) {
      // Stops the attempt still running (`timeout` doesn't): its connection
      // is closed, and its response (if any) is never processed.
      attempt.abort(timeoutError);
      return _timeoutResponse(
        client,
        request,
        requestTimeout,
        timeoutError,
        log,
      );
    }
  }

  /// How much the `connectionTimeout` exceeds the [HttpClient.requestTimeout]
  /// (see [doHttpRequest]): enough for the request's timer, started a moment
  /// after the connection's, to always expire first.
  static const _connectionTimeoutMargin = Duration(seconds: 1);

  /// The response of a request that timed out ([HttpClient.requestTimeout]),
  /// as in the browser: an error response of status `0`, with an
  /// [HttpError.isTimeout].
  HttpResponse _timeoutResponse(
    HttpClient client,
    HttpRequest request,
    Duration requestTimeout,
    TimeoutException timeoutError,
    bool log,
  ) {
    if (log) {
      logError('REQUEST: $request > timeout: $requestTimeout', timeoutError);
    }

    var message = '$timeoutError';
    return HttpResponse(
      request.method,
      request.url,
      request.requestURL,
      0,
      HttpBody.from(message),
      error: HttpError(
        request.url,
        request.requestURL,
        0,
        message,
        timeoutError,
      ),
      jsonDecoder: client.jsonDecoder,
    );
  }

  /// Sends [request] with [ioClient] and reads its response, for
  /// [doHttpRequest] (which bounds it with the [HttpClient.requestTimeout]).
  /// The [attempt] gets the request and the reading of the response body, to
  /// stop them on a timeout.
  Future<HttpResponse> _doHttpRequestImpl(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri uri,
    ProgressListener? progressListener,
    bool log,
    _IORequestAttempt attempt,
  ) async {
    var req = await _request(ioClient, client, request, uri);
    attempt.request = req;
    // Timed out while connecting: the request opened late is not sent.
    if (attempt.isAborted) {
      req.abort(attempt.abortError);
      throw attempt.abortError!;
    }

    var response = await req.close();

    return _processResponse(
      client,
      request,
      uri,
      response,
      progressListener,
      log,
      attempt,
    );
  }

  Future<HttpResponse> _processResponse(
    HttpClient client,
    HttpRequest request,
    Uri requestURI,
    io.HttpClientResponse response,
    ProgressListener? progressListener,
    bool log,
    _IORequestAttempt attempt,
  ) async {
    var contentType = response.headers.contentType;

    // Not called anymore after a timeout (the caller already got it).
    if (progressListener != null) {
      var listener = progressListener;
      progressListener = (request, loaded, total, ratio, upload) {
        if (!attempt.isAborted) listener(request, loaded, total, ratio, upload);
      };
    }

    var body = await _decodeBody(
      request,
      response,
      contentType,
      progressListener,
      attempt,
    );

    var responseHeaders = await _decodeHeaders(response);

    // Timed out after the body was read: the caller already got the timeout,
    // so none of the side effects below (`client.authorization`,
    // `responseProcessor`).
    if (attempt.isAborted) throw attempt.abortError!;

    var redirects = response.redirects.map((e) => e.location).toList();

    var resp = HttpResponse(
      request.method,
      request.url,
      requestURI.toString(),
      response.statusCode,
      body,
      responseHeaderGetter: (key) => responseHeaders[key.toLowerCase()],
      request: response,
      redirects: redirects,
      jsonDecoder: client.jsonDecoder,
    );

    if (log) {
      this.log('RESPONSE: $resp');
    }

    var responseHeaderWithToken = client.responseHeaderWithToken;

    if (responseHeaderWithToken != null) {
      var accessToken = resp.getResponseHeader(responseHeaderWithToken);
      if (accessToken != null && accessToken.isNotEmpty) {
        client.authorization = Authorization.fromCredential(
          BearerCredential(accessToken),
        );
      }
    }

    var responseProcessor = client.responseProcessor;

    if (responseProcessor != null) {
      try {
        responseProcessor(client, response, resp);
      } catch (e) {
        print(e);
      }
    }

    return resp;
  }

  ////////////////////////////////

  Future<HttpBody?> _decodeBody(
    HttpRequest request,
    io.HttpClientResponse response,
    io.ContentType? contentType,
    ProgressListener? progressListener,
    _IORequestAttempt attempt,
  ) async {
    var mimeType = contentType != null
        ? MimeType.parse(contentType.toString())
        : null;
    var statusCode = response.statusCode;

    var irrelevantContent = (statusCode >= 300 && statusCode < 600);

    if (mimeType != null && _isTextBody(mimeType)) {
      String? s = await _decodeBodyAsString(
        request,
        response,
        mimeType,
        progressListener,
        attempt,
      );

      if (statusCode == 204 || (irrelevantContent && s.isEmpty)) {
        s = null;
      }

      return HttpBody.from(s, mimeType);
    }

    Uint8List? bytes = await _decodeBodyAsBytes(
      request,
      response,
      progressListener,
      attempt,
    );

    if (statusCode == 204 || (irrelevantContent && bytes.isEmpty)) {
      bytes = null;
    }

    return HttpBody.from(bytes, mimeType);
  }

  /// Reads the body bytes, in chunks (not copied), calling [progressListener]
  /// with the bytes loaded and the `Content-Length` (`null` if unknown).
  Future<Uint8List> _decodeBodyAsBytes(
    HttpRequest request,
    io.HttpClientResponse response,
    ProgressListener? progressListener,
    _IORequestAttempt attempt,
  ) async {
    var bytes = BytesBuilder(copy: false);

    var onProgress = _bodyProgress(request, response, progressListener);

    await attempt.readBody(response, (chunk) {
      bytes.add(chunk);
      onProgress?.call(chunk.length);
    });

    return bytes.takeBytes();
  }

  /// Decodes the body while it's read (not all its bytes and then the text).
  /// The [progressListener] gets the bytes loaded (not characters).
  Future<String> _decodeBodyAsString(
    HttpRequest request,
    io.HttpClientResponse response,
    MimeType mimeType,
    ProgressListener? progressListener,
    _IORequestAttempt attempt,
  ) async {
    var decoder = contentTypeToDecoder(mimeType);

    var text = StringBuffer();
    var decoderSink = decoder.startChunkedConversion(
      StringConversionSink.fromStringSink(text),
    );

    var onProgress = _bodyProgress(request, response, progressListener);

    await attempt.readBody(response, (chunk) {
      decoderSink.add(chunk);
      onProgress?.call(chunk.length);
    });

    decoderSink.close();
    return text.toString();
  }

  /// A callback for each body chunk read (its length) calling
  /// [progressListener] with the bytes loaded so far and the
  /// `Content-Length` (`null` if unknown). `null` without a
  /// [progressListener]. Used by [_decodeBodyAsBytes] and
  /// [_decodeBodyAsString].
  static void Function(int chunkLength)? _bodyProgress(
    HttpRequest request,
    io.HttpClientResponse response,
    ProgressListener? progressListener,
  ) {
    if (progressListener == null) return null;

    var contentLength = response.contentLength;
    var total = contentLength >= 0 ? contentLength : null;
    var loaded = 0;

    return (chunkLength) {
      loaded += chunkLength;
      try {
        var ratio = total != null && total > 0 ? loaded / total : null;
        progressListener(request, loaded, total, ratio, false);
      } catch (ex, st) {
        print(ex);
        print(st);
      }
    };
  }

  Future<Map<String, String>> _decodeHeaders(io.HttpClientResponse r) async {
    var headers = <String, String>{};

    // A header with many values is joined with `, ` (as a browser does),
    // except `Set-Cookie`: a cookie (its `Expires` date) can have a `, `, so
    // only its first value.
    r.headers.forEach((key, values) {
      headers[key] = values.length == 1 || key == io.HttpHeaders.setCookieHeader
          ? (values.isNotEmpty ? values[0] : '')
          : values.join(', ');
    });

    return headers;
  }

  ////////////////////////////////

  Future<io.HttpClientRequest> _request(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri uri,
  ) async {
    var method = request.method;

    switch (method) {
      case HttpMethod.GET:
        return _requestGET(ioClient, client, request, uri);
      case HttpMethod.POST:
        return _requestPOST(ioClient, client, request, uri);
      case HttpMethod.PUT:
        return _requestPUT(ioClient, client, request, uri);
      case HttpMethod.PATCH:
        return _requestPATCH(ioClient, client, request, uri);
      case HttpMethod.DELETE:
        return _requestDELETE(ioClient, client, request, uri);
      case HttpMethod.HEAD:
        return _requestHEAD(ioClient, client, request, uri);
      case HttpMethod.OPTIONS:
        return _requestOPTIONS(ioClient, client, request, uri);
    }
  }

  Future<io.HttpClientRequest> _requestOPTIONS(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.openUrl('OPTIONS', url);
    _putRequestHeaders(request, req);
    return req;
  }

  Future<io.HttpClientRequest> _requestGET(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.getUrl(url);
    _putRequestHeaders(request, req);
    return req;
  }

  Future<io.HttpClientRequest> _requestPOST(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.postUrl(url);
    _putRequestHeaders(request, req);
    _putSendData(request, req);
    return req;
  }

  Future<io.HttpClientRequest> _requestPUT(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.putUrl(url);
    _putRequestHeaders(request, req);
    _putSendData(request, req);
    return req;
  }

  Future<io.HttpClientRequest> _requestPATCH(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.patchUrl(url);
    _putRequestHeaders(request, req);
    _putSendData(request, req);
    return req;
  }

  Future<io.HttpClientRequest> _requestDELETE(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.deleteUrl(url);
    _putRequestHeaders(request, req);
    _putSendData(request, req);
    return req;
  }

  Future<io.HttpClientRequest> _requestHEAD(
    io.HttpClient ioClient,
    HttpClient client,
    HttpRequest request,
    Uri url,
  ) async {
    var req = await ioClient.headUrl(url);
    _putRequestHeaders(request, req);
    return req;
  }

  ////////////////////////////////

  void _putSendData(HttpRequest request, io.HttpClientRequest req) {
    var sendData = request.sendData;
    if (sendData is HttpBlob) sendData = sendData.blob;

    if (sendData != null) {
      if (sendData is Uint8List) {
        req.add(sendData);
      } else if (sendData is TypedData) {
        req.add(
          sendData.buffer.asUint8List(
            sendData.offsetInBytes,
            sendData.lengthInBytes,
          ),
        );
      } else if (sendData is List<int>) {
        req.add(sendData);
      } else if (sendData is ByteBuffer) {
        req.add(sendData.asUint8List());
      } else {
        req.write(sendData);
      }
    }
  }

  void _putRequestHeaders(HttpRequest request, io.HttpClientRequest req) {
    var requestHeaders = request.requestHeaders;
    if (requestHeaders != null && requestHeaders.isNotEmpty) {
      for (var header in requestHeaders.keys) {
        var val = requestHeaders[header];
        if (val != null) {
          req.headers.add(header, val, preserveHeaderCase: true);
        }
      }
    }
  }
}

/// One [HttpClientRequesterIO.doHttpRequest] call: its request and response,
/// to stop it when it times out ([abort]).
///
/// A `Future.timeout` only stops waiting: without [abort] the request would
/// keep running, reading its body (calling the `progressListener`) and then
/// processing its response (`client.authorization`, `responseProcessor`)
/// after the caller already got the timeout.
class _IORequestAttempt {
  /// The request opened (`null` while connecting).
  io.HttpClientRequest? request;

  /// The subscription reading the response body ([readBody]), to cancel it
  /// on [abort]: that closes its connection.
  ///
  /// Set as soon as the response headers are received: the response's
  /// processing reaches [readBody] synchronously (in the same microtask), so
  /// a timeout (a timer) can't fire between them.
  StreamSubscription<List<int>>? _bodySubscription;

  /// Completes when the body read by [readBody] is done, with an error on
  /// [abort] (the reading stops, it doesn't wait for a body never read).
  Completer<void>? _bodyCompleter;

  /// The error of [abort] (`null` if not aborted).
  Object? abortError;

  bool get isAborted => abortError != null;

  /// Reads the [response] body, calling [onChunk] for each chunk. Stopped
  /// (completes with the [abortError]) on [abort].
  Future<void> readBody(
    io.HttpClientResponse response,
    void Function(List<int> chunk) onChunk,
  ) {
    var completer = _bodyCompleter = Completer<void>();

    late final StreamSubscription<List<int>> subscription;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (completer.isCompleted) return;
      completer.completeError(error, stackTrace);
    }

    subscription = response.listen(
      (chunk) {
        try {
          onChunk(chunk);
        } catch (e, s) {
          // E.g. a malformed text: an error of the body (as an error of the
          // stream would be), not an uncaught one.
          subscription.cancel();
          fail(e, s);
        }
      },
      onError: fail,
      onDone: () {
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );
    _bodySubscription = subscription;

    return completer.future;
  }

  /// Stops this attempt: closes the connection of a response whose body is
  /// arriving (cancelling the reading of its body), or aborts the [request]
  /// not answered yet. (Still connecting: the request opened later is
  /// aborted by `_doHttpRequestImpl`.)
  void abort(Object error) {
    if (isAborted) return;
    abortError = error;

    var bodySubscription = _bodySubscription;
    if (bodySubscription != null) {
      // Cancelling a body not fully read closes its connection.
      bodySubscription.cancel();
      var bodyCompleter = _bodyCompleter;
      if (bodyCompleter != null && !bodyCompleter.isCompleted) {
        bodyCompleter.completeError(error);
      }
    } else {
      request?.abort(error);
    }
  }
}

HttpClientRequester createHttpClientRequesterImpl() {
  return HttpClientRequesterIO();
}

Uri getHttpClientRuntimeUriImpl() {
  return Uri(scheme: 'http', host: 'localhost', port: 80);
}

class HttpBlobIO extends HttpBlob<TypedData> {
  HttpBlobIO(super.blob, super.mimeType);

  @override
  int size() => blob.lengthInBytes;

  @override
  Future<ByteBuffer> readByteBuffer() async {
    var blob = this.blob;
    if (blob.offsetInBytes == 0 &&
        blob.lengthInBytes == blob.buffer.lengthInBytes) {
      return blob.buffer;
    }
    return Uint8List.fromList(
      blob.buffer.asUint8List(blob.offsetInBytes, blob.lengthInBytes),
    ).buffer;
  }
}

/// Whether a response body of [mimeType] is decoded as a [String]: a text
/// type, or another type with a `charset` (e.g. `application/x-custom;
/// charset=utf-8`). A `charset` doesn't make an image (other than SVG), an
/// audio, a video or a font a text: it's kept as bytes.
bool _isTextBody(MimeType mimeType) {
  if (mimeType.isStringType) return true;
  // (SVG is a string type.)
  if (mimeType.charset == null) return false;
  return !(mimeType.isImage ||
      mimeType.isAudio ||
      mimeType.isVideo ||
      mimeType.isFont);
}

/// Creates a [HttpBlobIO] from [content]: a [TypedData], or a [List] of
/// parts ([HttpBlobIO], [String] (UTF-8), [ByteBuffer], [TypedData] or a
/// [List] of bytes).
HttpBlob? createHttpBlobImpl(Object? content, MimeType? mimeType) {
  if (content == null) return null;
  if (content is HttpBlob) return content;
  if (content is TypedData) return HttpBlobIO(content, mimeType);

  // A list of bytes is one part (as in the browser).
  var parts = content is List && !_isBytes(content) ? content : [content];
  if (parts.length == 1 && parts.first is TypedData) {
    return HttpBlobIO(parts.first as TypedData, mimeType);
  }

  var bytes = BytesBuilder(copy: false);
  for (var part in parts) {
    if (part is HttpBlob) part = part.blob;

    if (part is TypedData) {
      bytes.add(
        part.buffer.asUint8List(part.offsetInBytes, part.lengthInBytes),
      );
    } else if (part is ByteBuffer) {
      bytes.add(part.asUint8List());
    } else if (part is List && _isBytes(part)) {
      bytes.add(part.cast<int>());
    } else if (part != null) {
      bytes.add(utf8.encode('$part'));
    }
  }

  return HttpBlobIO(bytes.takeBytes(), mimeType);
}

bool isHttpBlobImpl(Object? o) => o is HttpBlob;

/// A [List<int>], or a (non-empty) list of only [int]s.
bool _isBytes(List list) =>
    list is List<int> || (list.isNotEmpty && list.every((e) => e is int));
