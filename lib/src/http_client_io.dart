import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:swiss_knife/swiss_knife.dart';

import 'http_client.dart';

/// HttpClientRequester implementation for VM [dart:io].
class HttpClientRequesterIO extends HttpClientRequester {
  late final io.HttpClient _ioClient;

  late final String _initialUserAgent;

  HttpClientRequesterIO() {
    _ioClient = io.HttpClient();
    _initialUserAgent = _ioClient.userAgent?.trim() ?? '';
    _setupMercuryUserAgent();
  }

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
    if (userAgent != null) {
      _ioClient.userAgent = userAgent;
    } else {
      var dartAgent = _initialUserAgent;
      var mercuryAgent = 'mercury_client';
      _ioClient.userAgent = dartAgent.isNotEmpty
          ? '$dartAgent ($mercuryAgent)'
          : mercuryAgent;
    }
  }

  @override
  void close() {
    _ioClient.close();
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

    // Also bounds the connection (otherwise the OS's connect timeout, and a
    // connection attempt left running after the timeout): set per request,
    // since this requester can be shared by clients (see
    // `HttpClient.withBaseURL`). It races the `timeout` below: a connect
    // timing out first throws a `SocketException`, converted below.
    _ioClient.connectionTimeout = requestTimeout;

    var attempt = _IORequestAttempt();

    if (requestTimeout == null) {
      return _doHttpRequestImpl(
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
    } on io.SocketException catch (error) {
      // The `connectionTimeout` (the same duration) fired before the
      // `timeout` above: the same timeout, not a connection error.
      if (attempt.isConnecting && _isConnectionTimeout(error)) {
        var timeoutError = TimeoutException(
          'Connection timeout: ${error.message}',
          requestTimeout,
        );
        attempt.abort(timeoutError);
        return _timeoutResponse(
          client,
          request,
          requestTimeout,
          timeoutError,
          log,
        );
      }
      rethrow;
    }
  }

  /// Whether [error] is the one thrown by `dart:io`'s [io.HttpClient] when
  /// its `connectionTimeout` expires (a `SocketException` with no OS error,
  /// unlike a refused or unreachable connection).
  static bool _isConnectionTimeout(io.SocketException error) =>
      error.osError == null &&
      error.message.startsWith('HTTP connection timed out');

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

  /// Sends [request] and reads its response, for [doHttpRequest] (which
  /// bounds it with the [HttpClient.requestTimeout]). The [attempt] gets the
  /// request and the response, to stop them on a timeout.
  Future<HttpResponse> _doHttpRequestImpl(
    HttpClient client,
    HttpRequest request,
    Uri uri,
    ProgressListener? progressListener,
    bool log,
    _IORequestAttempt attempt,
  ) async {
    var req = await _request(client, request, uri);
    attempt.request = req;
    // Timed out while connecting: the request opened late is not sent.
    if (attempt.isAborted) {
      req.abort(attempt.abortError);
      throw attempt.abortError!;
    }

    var response = await req.close();
    attempt.setResponse(response);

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
    HttpClient client,
    HttpRequest request,
    Uri uri,
  ) async {
    var method = request.method;

    switch (method) {
      case HttpMethod.GET:
        return _requestGET(_ioClient, client, request, uri);
      case HttpMethod.POST:
        return _requestPOST(_ioClient, client, request, uri);
      case HttpMethod.PUT:
        return _requestPUT(_ioClient, client, request, uri);
      case HttpMethod.PATCH:
        return _requestPATCH(_ioClient, client, request, uri);
      case HttpMethod.DELETE:
        return _requestDELETE(_ioClient, client, request, uri);
      case HttpMethod.HEAD:
        return _requestHEAD(_ioClient, client, request, uri);
      case HttpMethod.OPTIONS:
        return _requestOPTIONS(_ioClient, client, request, uri);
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

  /// The response received (`null` until its headers are received).
  io.HttpClientResponse? _response;

  /// The subscription reading the [_response] body ([readBody]), to cancel
  /// it on [abort]: that closes its connection.
  StreamSubscription<List<int>>? _bodySubscription;

  /// Completes when the body read by [readBody] is done, with an error on
  /// [abort] (the reading stops, it doesn't wait for a body never read).
  Completer<void>? _bodyCompleter;

  /// The error of [abort] (`null` if not aborted).
  Object? abortError;

  bool get isAborted => abortError != null;

  /// Still connecting: no [request] opened yet.
  bool get isConnecting => request == null;

  void setResponse(io.HttpClientResponse response) {
    _response = response;
    // Aborted while the response headers were received: closes its
    // connection (a body never read would keep it open).
    if (isAborted) _discardBody(response);
  }

  /// Reads the [response] body, calling [onChunk] for each chunk. Stopped
  /// (completes with the [abortError]) on [abort].
  Future<void> readBody(
    io.HttpClientResponse response,
    void Function(List<int> chunk) onChunk,
  ) {
    var abortError = this.abortError;
    if (abortError != null) return Future.error(abortError);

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

  /// Stops this attempt: aborts the [request] not answered yet, or closes
  /// the connection of the [_response] (cancelling the reading of its body).
  void abort(Object error) {
    if (isAborted) return;
    abortError = error;

    var response = _response;
    if (response == null) {
      // (Still connecting: the request opened later is aborted by
      // `_doHttpRequestImpl`.)
      request?.abort(error);
      return;
    }

    var bodySubscription = _bodySubscription;
    if (bodySubscription != null) {
      // Cancelling a body not fully read closes its connection.
      bodySubscription.cancel();
      var bodyCompleter = _bodyCompleter;
      if (bodyCompleter != null && !bodyCompleter.isCompleted) {
        bodyCompleter.completeError(error);
      }
    } else {
      _discardBody(response);
    }
  }

  /// Closes the connection of a [response] whose body is not read: a
  /// cancelled subscription (a body not fully read) destroys it.
  static void _discardBody(io.HttpClientResponse response) {
    try {
      response.listen(null).cancel();
    } catch (_) {
      // Already listened: nothing to discard.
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
