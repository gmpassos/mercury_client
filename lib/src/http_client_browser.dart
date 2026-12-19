import 'dart:async';
import 'dart:typed_data';

import 'package:js_interop_utils/js_interop_utils.dart';
import 'package:swiss_knife/swiss_knife.dart';
import 'package:web/web.dart' as web;

import 'http_client.dart';
import 'http_client_extension.dart';

const _forbiddenRequestHeaders = <String>{
  'Accept-Charset',
  'Accept-Encoding',
  'Access-Control-Request-Headers',
  'Access-Control-Request-Method',
  'Connection',
  'Content-Length',
  'Cookie',
  'Date',
  'DNT',
  'Expect',
  'Feature-Policy',
  'Host',
  'Keep-Alive',
  'Origin',
  'Referer',
  'TE',
  'Trailer',
  'Transfer-Encoding',
  'Upgrade',
  'Via',
};

/// [_forbiddenRequestHeaders] in lower case: a set lookup per header.
final _forbiddenRequestHeadersLC = {
  for (var h in _forbiddenRequestHeaders) h.toLowerCase(),
};

bool _isForbiddenRequestHeader(String header) =>
    _forbiddenRequestHeadersLC.contains(header.toLowerCase());

/// HttpClientRequester implementation for Browser.
class HttpClientRequesterBrowser extends HttpClientRequester {
  @override
  bool setupUserAgent(String? userAgent) => false;

  @override
  void stdout(Object? o) => web.console.log(o?.jsify());

  @override
  void stderr(Object? o) => web.console.error(o?.jsify());

  /// The `XMLHttpRequest`s sent and not settled yet (no `load`, `error`,
  /// `abort` or `timeout` event). Used by [abortPendingRequests].
  final Set<web.XMLHttpRequest> _inFlightXhrs = {};

  /// The failed requests deciding whether to retry, or waiting to be
  /// retried (a backoff delay, an authorization provider resolving a new
  /// credential): no `XMLHttpRequest` in flight ([_inFlightXhrs]), but still
  /// pending. Used by [abortPendingRequests], to stop them before the retry.
  final Set<_PendingRetry> _pendingRetries = {};

  /// Aborts the requests of this requester in flight (`XMLHttpRequest.abort`)
  /// or waiting to be retried. Each completes with an error response of
  /// status `0`, not retried.
  ///
  /// Returns the number of requests aborted.
  @override
  int abortPendingRequests() {
    var xhrs = _inFlightXhrs.toList();
    for (var xhr in xhrs) {
      xhr.abort();
    }

    var retries = _pendingRetries.toList();
    _pendingRetries.clear();
    for (var retry in retries) {
      retry.abort();
    }

    return xhrs.length + retries.length;
  }

  @override
  Future<HttpResponse> doHttpRequest(
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
  ) {
    var methodName = getHttpMethodName(request.method, HttpMethod.GET)!;
    assert(
      RegExp(r'^(?:GET|OPTIONS|POST|PUT|DELETE|PATCH|HEAD)$')
          .hasMatch(methodName),
    );

    var url = request.requestURL;
    if (log) {
      this.log('REQUEST: $request > URI: $url');
    }

    var completer = Completer<HttpResponse>();

    var xhr = web.XMLHttpRequest();
    xhr.responseType = 'arraybuffer';

    xhr.open(methodName, url, true);

    xhr.withCredentials = request.withCredentials;

    var requestTimeout = client.effectiveRequestTimeout;
    if (requestTimeout != null) {
      xhr.timeout = requestTimeout.inMilliseconds;
    }

    _inFlightXhrs.add(xhr);

    // Only one of `load`, `error`, `abort` or `timeout` should fire, but the
    // [completer] must complete only once (a second completion throws inside
    // an event listener, and the request would look pending forever).
    var settled = false;
    bool settle() {
      if (settled) return false;
      settled = true;
      _inFlightXhrs.remove(xhr);
      return true;
    }

    if (request.responseType != null) {
      xhr.responseType = request.responseType!;
    }

    if (request.mimeType != null) {
      xhr.overrideMimeType(request.mimeType!);
    }

    var requestHeaders = request.requestHeaders;
    if (requestHeaders != null) {
      for (var e in requestHeaders.entries) {
        var header = e.key;
        if (!_isForbiddenRequestHeader(header)) {
          try {
            xhr.setRequestHeader(header, e.value);
          } catch (_) {}
        }
      }
    }

    if (progressListener != null) {
      var uploadOnProgress = web.EventStreamProviders.progressEvent.forTarget(
        xhr.upload,
      );

      uploadOnProgress.listen((e) {
        try {
          progressListener(request, e.loaded, e.total, _calcLoadRatio(e), true);
        } catch (e, s) {
          print(e);
          print(s);
        }
      });

      xhr.onProgress.listen((e) {
        try {
          progressListener(
            request,
            e.loaded,
            e.total,
            _calcLoadRatio(e),
            false,
          );
        } catch (e, s) {
          print(e);
          print(s);
        }
      });
    }

    xhr.onLoad.listen((e) {
      if (!settle()) return;

      if (progressListener != null) {
        try {
          progressListener(
            request,
            e.loaded,
            e.total,
            _calcLoadRatio(e),
            false,
          );
        } catch (e, s) {
          print(e);
          print(s);
        }
      }

      var status = xhr.status;

      var accepted = status >= 200 && status < 300;
      var fileUri = status == 0; // file:// URIs have status of 0.
      var notModified = status == 304;
      // Redirect status is specified up to 307, but others have been used in
      // practice. Notably Google Drive uses 308 Resume Incomplete for
      // resumable uploads, and it's also been used as a redirect. The
      // redirect case will be handled by the browser before it gets to us,
      // so if we see it we should pass it through to the user.
      var unknownRedirect = status > 307 && status < 400;

      if (accepted || fileUri || notModified || unknownRedirect) {
        var response = _processResponse(
          client,
          request,
          request.method,
          request.url,
          xhr,
        );
        if (log) {
          this.log('RESPONSE: $response');
        }
        completer.complete(response);
      } else {
        if (log) {
          logError('REQUEST: $request > status: ${xhr.status}', e);
        }

        var errorBody = HttpBody.from(xhr.response?.dartify());
        _completeOnError(
          completer,
          client,
          request,
          progressListener,
          log,
          status,
          errorBody?.asString,
          e,
        );
      }
    });

    xhr.onError.listen((e) {
      if (!settle()) return;

      if (log) {
        logError('REQUEST: $request > status: ${xhr.status}', e);
      }
      var errorResponse = HttpBody.from(xhr.response?.dartify());
      _completeOnError(
        completer,
        client,
        request,
        progressListener,
        log,
        xhr.status,
        errorResponse?.asString,
        e,
      );
    });

    // Without these listeners an aborted (`xhr.abort()`, a page unload) or
    // timed out ([HttpClient.requestTimeout]) request never completed: only
    // `load` or `error` were listened, and neither fires for them.

    web.EventStreamProviders.timeoutEvent.forTarget(xhr).listen((e) {
      if (!settle()) return;

      var timeoutError = TimeoutException(
        'Request timeout: $request',
        requestTimeout,
      );

      if (log) {
        logError('REQUEST: $request > timeout: $requestTimeout', timeoutError);
      }

      // A network error (status `0`): retried as one.
      _completeOnError(
        completer,
        client,
        request,
        progressListener,
        log,
        0,
        null,
        timeoutError,
      );
    });

    web.EventStreamProviders.abortEvent.forTarget(xhr).listen((e) {
      if (!settle()) return;

      if (log) {
        logError('REQUEST: $request > aborted', e);
      }

      // A status `0`, not retried: the request was aborted on purpose.
      _completeOnError(
        completer,
        client,
        request,
        progressListener,
        log,
        0,
        null,
        e,
        allowRetry: false,
      );
    });

    var sendData = request.sendData;
    if (sendData != null) {
      xhr.send(_toSendData(sendData));
    } else {
      xhr.send();
    }

    return completer.future;
  }

  /// The `XMLHttpRequest.send` body for [sendData]: bytes and strings are
  /// converted directly (`toJS`), not by the generic (deep) `jsify`.
  static JSAny? _toSendData(Object sendData) {
    if (sendData is HttpBlob) return (sendData.blob as Object?).asJSAny;

    if (sendData is String) {
      return sendData.toJS;
    } else if (sendData is Uint8List) {
      return sendData.toJS;
    } else if (sendData is ByteBuffer) {
      return sendData.toJS;
    } else if (sendData is TypedData) {
      return sendData.buffer
          .asUint8List(sendData.offsetInBytes, sendData.lengthInBytes)
          .toJS;
    } else if (sendData is List<int>) {
      return Uint8List.fromList(sendData).toJS;
    }

    return sendData.asJSAny ?? sendData.jsify();
  }

  /// `null` if the total is unknown (not `lengthComputable`).
  double? _calcLoadRatio(web.ProgressEvent e) =>
      e.lengthComputable && e.total > 0 ? e.loaded / e.total : null;

  void _completeOnError(
    Completer<HttpResponse> originalRequestCompleter,
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
    int status,
    String? responseBody,
    dynamic error, {
    bool allowRetry = true,
  }) async {
    var message = responseBody ?? _errorToString(error);

    var httpError = HttpError(
      request.url,
      request.requestURL,
      status,
      message,
      error,
    );

    var requestCompleted = false;

    if (allowRetry) {
      // Pending (abortable) until retried, or until it's decided not to.
      var retry = _PendingRetry();
      _pendingRetries.add(retry);
      try {
        requestCompleted = await _checkForRetry(
          originalRequestCompleter,
          client,
          request,
          progressListener,
          log,
          status,
          httpError,
          retry,
        );
      } finally {
        _pendingRetries.remove(retry);
      }

      // Aborted ([abortPendingRequests]) before the retry was sent: completed
      // as an aborted request (not with the error that caused the retry).
      if (retry.isAborted && !originalRequestCompleter.isCompleted) {
        if (log) {
          logError('REQUEST: $request > aborted (retry)', retry.abortError);
        }

        var abortMessage = _errorToString(retry.abortError);
        originalRequestCompleter.complete(
          HttpResponse(
            request.method,
            request.url,
            request.requestURL,
            0,
            HttpBody.from(abortMessage),
            error: HttpError(
              request.url,
              request.requestURL,
              0,
              abortMessage,
              retry.abortError,
            ),
            jsonDecoder: client.jsonDecoder,
          ),
        );
        return;
      }
    }

    if (!requestCompleted && !originalRequestCompleter.isCompleted) {
      var bodyError = HttpBody.from(message);

      var response = HttpResponse(
        request.method,
        request.url,
        request.requestURL,
        status,
        bodyError,
        error: httpError,
        jsonDecoder: client.jsonDecoder,
      );

      originalRequestCompleter.complete(response);
    }
  }

  String _errorToString(Object? error) {
    if (error == null) return '';
    if (error is String) return error;
    if (error is TimeoutException) return '$error';

    if (error.asJSAny.isA<web.Event>()) {
      var event = error as web.Event;
      return '{type: ${event.type} ; target: ${event.target} ; error: $event}';
    }

    return '$error';
  }

  Future<bool> _checkForRetry(
    Completer<HttpResponse> originalRequestCompleter,
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
    int status,
    HttpError httpError,
    _PendingRetry retry,
  ) async {
    if (request.retries >= 3) {
      return false;
    }

    if (httpError.isOAuthAuthorizationError) return false;

    // A `401` and a `0` first go to the authorization provider (a `0` retried
    // by it uses the same credential: it can't tell a `401` hidden by the
    // browser, without CORS headers, from a network error). A `401` is only
    // for it; a `0` not handled by it (no provider, or a static credential)
    // is a network issue ([_checkForRetryNetworkIssue]).
    //
    // Except a timeout ([HttpError.isTimeout], a `0` of the `XMLHttpRequest`
    // `timeout` event): never a hidden `401`, only a network issue. The
    // authorization provider would resend any method (a `POST` too, maybe
    // already processed by a slow server), or turn it into a `401`.
    if ((status == 0 && !httpError.isTimeout) || status == 401) {
      var handled = await _checkForRetryAuthorizationProvider(
        originalRequestCompleter,
        client,
        request,
        progressListener,
        log,
        httpError,
        retry,
      );
      if (handled || status == 401) return handled;
    }

    return _checkForRetryNetworkIssue(
      originalRequestCompleter,
      client,
      request,
      progressListener,
      log,
      status,
      httpError,
      retry,
    );
  }

  /// The [HttpMethod]s retried after a network error (status `0`): only the
  /// safe ones. A `0` may also be a connection lost after the server
  /// processed the request: a `POST`, `PUT`, `PATCH` or `DELETE` sent again
  /// could be applied twice.
  static const networkErrorRetryMethods = {
    HttpMethod.GET,
    HttpMethod.HEAD,
    HttpMethod.OPTIONS,
  };

  Future<bool> _checkForRetryNetworkIssue(
    Completer<HttpResponse> originalRequestCompleter,
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
    int status,
    HttpError httpError,
    _PendingRetry retry,
  ) async {
    if (status == 504) {
      request.incrementRetries();
      return _retryRequest(
        originalRequestCompleter,
        client,
        request,
        progressListener,
        log,
        retry,
      );
    }

    if (status == 0 && networkErrorRetryMethods.contains(request.method)) {
      request.incrementRetries();
      // Not at once: a network error usually lasts a moment. Cut short by
      // an abort ([abortPendingRequests]): completed at once, not retried.
      await Future.any([
        Future<void>.delayed(Duration(milliseconds: 200 * request.retries)),
        retry.whenAborted,
      ]);
      return _retryRequest(
        originalRequestCompleter,
        client,
        request,
        progressListener,
        log,
        retry,
      );
    }

    return false;
  }

  Future<bool> _checkForRetryAuthorizationProvider(
    Completer<HttpResponse> originalRequestCompleter,
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
    HttpError httpError,
    _PendingRetry retry,
  ) async {
    var authorization = request.authorization;

    if (authorization != null && !authorization.isStaticCredential) {
      // Already resolved again by another rejected request: retried with it,
      // without resolving it again (that could discard a valid credential, or
      // invalidate it with a provider rotating its tokens).
      //
      // The provider (maybe asking the user, or never completing) is raced
      // against an abort ([abortPendingRequests]): an aborted request is
      // completed at once, without waiting for it. Its late result (or
      // error, ignored by `Future.any`) is then discarded.
      var current = authorization.tryResolvedCredential;
      var credential = current != null && !_isSentCredential(request, current)
          ? current
          : await Future.any<Credential?>([
              authorization.resolveCredential(client, httpError),
              retry.whenAborted.then((_) => null),
            ]);

      // Aborted while the credential was resolved: completed as aborted
      // (by `_completeOnError`).
      if (retry.isAborted) return false;

      if (credential != null) {
        request.incrementRetries();

        var authorization2 = Authorization.fromCredential(credential);
        var request2 = request.copyWithAuthorization(client, authorization2);

        return _retryRequest(
          originalRequestCompleter,
          client,
          request2,
          progressListener,
          log,
          retry,
        );
      } else {
        var bodyError = HttpBody.from(httpError.message);

        var status = httpError.status;
        if (status == 0) status = 401;

        var response = HttpResponse(
          request.method,
          request.url,
          request.requestURL,
          status,
          bodyError,
          error: httpError,
          jsonDecoder: client.jsonDecoder,
        );
        if (!originalRequestCompleter.isCompleted) {
          originalRequestCompleter.complete(response);
        }
        return true;
      }
    }

    return false;
  }

  /// Whether [request] was sent with [credential]: its `Authorization`
  /// header. A credential not in that header (in the URL or the body) can't
  /// be compared: taken as sent.
  static bool _isSentCredential(HttpRequest request, Credential credential) {
    if (!credential.usesAuthorizationHeader) return true;

    var sent = request.requestHeaders?['Authorization'];
    return sent == null || sent == credential.buildAuthorizationHeaderLine();
  }

  Future<bool> _retryRequest(
    Completer<HttpResponse> originalRequestCompleter,
    HttpClient client,
    HttpRequest request,
    ProgressListener? progressListener,
    bool log,
    _PendingRetry retry,
  ) async {
    // Aborted while waiting to be retried: not sent (completed as aborted by
    // `_completeOnError`).
    if (retry.isAborted) return false;

    // Sent now: its `XMLHttpRequest` is in flight ([_inFlightXhrs]), aborted
    // by an `abortPendingRequests` as any other (not counted twice).
    _pendingRetries.remove(retry);

    try {
      if (log) {
        this.log('RETRY: ${request.retries} ; REQUEST: $request');
      }

      var response = await doHttpRequest(
        client,
        request,
        progressListener,
        log,
      );
      if (!originalRequestCompleter.isCompleted) {
        originalRequestCompleter.complete(response);
      }
    } catch (error) {
      if (log) {
        logError('REQUEST: $request', error);
      }
      if (!originalRequestCompleter.isCompleted) {
        originalRequestCompleter.completeError(error);
      }
    }
    return true;
  }

  HttpResponse _processResponse(
    HttpClient client,
    HttpRequest request,
    HttpMethod method,
    String url,
    web.XMLHttpRequest xhr,
  ) {
    var contentType = xhr.getResponseHeader('Content-Type');
    var status = xhr.status;
    var body = xhr.response?.dartify();
    var irrelevantContent = (status >= 300 && status < 600);

    if (status == 204) {
      body = null;
    }

    var httpBody = HttpBody.from(body, MimeType.parse(contentType));

    // An empty body (also an empty `ArrayBuffer`) of a `3xx`: no body.
    if (irrelevantContent && httpBody != null && httpBody.size == 0) {
      httpBody = null;
    }

    var response = HttpResponse(
      method,
      url,
      xhr.responseURL,
      status,
      httpBody,
      responseHeaderGetter: (key) => xhr.getResponseHeader(key),
      request: xhr,
      jsonDecoder: client.jsonDecoder,
    );

    var responseHeaderWithToken = client.responseHeaderWithToken;

    if (responseHeaderWithToken != null) {
      var accessToken = response.getResponseHeader(responseHeaderWithToken);
      if (accessToken != null && accessToken.isNotEmpty) {
        client.authorization = Authorization.fromCredential(
          BearerCredential(accessToken),
        );
      }
    }

    var responseProcessor = client.responseProcessor;

    if (responseProcessor != null) {
      try {
        responseProcessor(client, xhr, response);
      } catch (e) {
        print(e);
      }
    }

    return response;
  }
}

/// A failed request of [HttpClientRequesterBrowser] that may be retried: no
/// `XMLHttpRequest` in flight to abort, so [abort] marks it, and the retry
/// is not sent (see `_retryRequest`).
class _PendingRetry {
  final Completer<void> _abortedCompleter = Completer<void>();

  /// The error of [abort] (`null` if not aborted).
  Object? abortError;

  bool get isAborted => abortError != null;

  /// Completes on [abort]: cuts short a retry backoff delay.
  Future<void> get whenAborted => _abortedCompleter.future;

  void abort() {
    if (isAborted) return;
    abortError = StateError('Request aborted (while waiting to be retried)');
    _abortedCompleter.complete();
  }
}

HttpClientRequester createHttpClientRequesterImpl() {
  return HttpClientRequesterBrowser();
}

Uri getHttpClientRuntimeUriImpl() {
  var href = Uri.parse(web.window.location.href);
  return href;
}

class HttpBlobBrowser extends HttpBlob<web.Blob> {
  HttpBlobBrowser(super.blob, super.mimeType);

  @override
  int size() => blob.size;

  @override
  Future<ByteBuffer> readByteBuffer() {
    var completer = Completer<ByteBuffer>();

    var reader = web.FileReader();

    reader.onLoadEnd.listen((e) {
      var result = reader.result;

      ByteBuffer? data;
      if (result.isA<JSArrayBuffer>()) {
        data = (result as JSArrayBuffer).toDart;
      } else if (result.isA<JSString>()) {
        data = (result as JSString).toDart.toByteBuffer(
          encoding: mimeType?.preferredStringEncoding,
        );
      } else if (result.isA<JSArray>()) {
        if (result.isA<JSUint8Array>()) {
          data = (result as JSUint8Array).toDart.buffer;
        } else if (result.isA<JSInt8Array>()) {
          data = (result as JSInt8Array).toDart.buffer;
        } else if (result.isA<JSUint8ClampedArray>()) {
          data = (result as JSUint8ClampedArray).toDart.buffer;
        } else if (result.isA<JSArray<JSNumber>>()) {
          data = Uint8List.fromList(
            (result as JSArray<JSNumber>).toDart
                .map((e) => e.toDartInt)
                .toList(),
          ).buffer;
        } else {
          data = Uint8List.fromList(
            (result as JSArray).toDart
                .map(
                  (e) => e.isA<JSNumber>() ? (e as JSNumber).toDartInt : null,
                )
                .nonNulls
                .toList(),
          ).buffer;
        }
      }
      completer.complete(data);
    });

    reader.readAsArrayBuffer(blob);

    return completer.future;
  }
}

/// Creates a [HttpBlobBrowser] from [content]: a `Blob`, or a [List] of
/// parts (`Blob`, [HttpBlob], [String], [ByteBuffer], [TypedData] or a
/// [List] of bytes). A [List] of bytes ([List<int>]) is one part.
///
/// A single `Blob` is not copied, unless [mimeType] is not its `type`: the
/// [HttpBlob.mimeType] is always the `type` of its `Blob`.
HttpBlob? createHttpBlobImpl(Object? content, MimeType? mimeType) {
  if (content == null) return null;
  if (content is HttpBlob) return content;

  if (content is! List || _isBytes(content)) {
    content = [content];
  }

  if (content.length == 1) {
    Object? single = content.first;
    if (single is HttpBlob && mimeType == null) return single;

    if (single is HttpBlob) single = single.blob;
    var jsAny = single.asJSAny;
    if (jsAny != null && jsAny.isA<web.Blob>()) {
      var blob = jsAny as web.Blob;
      if (mimeType == null) {
        return HttpBlobBrowser(blob, MimeType.parse(blob.type));
      } else if (blob.type == mimeType.toString()) {
        return HttpBlobBrowser(blob, mimeType);
      }
    }
  }

  var parts = content.map(_toBlobPart).toList().toJS;

  var blob = mimeType != null
      ? web.Blob(parts, web.BlobPropertyBag(type: mimeType.toString()))
      : web.Blob(parts);

  return HttpBlobBrowser(blob, mimeType);
}

/// Converts [part] to a `BlobPart`.
JSAny _toBlobPart(Object? part) {
  if (part is HttpBlob) part = part.blob;

  if (part is String) {
    return part.toJS;
  } else if (part is ByteBuffer) {
    return part.toJS;
  } else if (part is Uint8List) {
    return part.toJS;
  } else if (part is TypedData) {
    return part.buffer.asUint8List(part.offsetInBytes, part.lengthInBytes).toJS;
  } else if (part is List && _isBytes(part)) {
    return Uint8List.fromList(part.cast<int>()).toJS;
  }

  var jsAny = part.asJSAny;
  if (jsAny != null && jsAny.isA<web.Blob>()) return jsAny;

  return '${part ?? ''}'.toJS;
}

bool isHttpBlobImpl(Object? o) => o is HttpBlob || o.asJSAny.isA<web.Blob>();

/// A [List<int>], or a (non-empty) list of only [int]s.
bool _isBytes(List list) =>
    list is List<int> || (list.isNotEmpty && list.every((e) => e is int));
