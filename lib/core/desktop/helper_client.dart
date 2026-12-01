import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:path/path.dart' as p;
import 'package:rust_api/rust_api.dart' as rust_api;

import 'core_manifest.dart';

enum HelperReadiness { ready, notReady, manifestMissing }

final class HelperStartResponse {
  final String sessionId;
  final int pid;

  const HelperStartResponse({required this.sessionId, required this.pid});
}

final class HelperStopResponse {
  final String sessionId;
  final bool stopped;
  final String? reason;

  const HelperStopResponse({
    required this.sessionId,
    required this.stopped,
    this.reason,
  });
}

final class HelperException implements Exception {
  final String code;
  final String message;
  final Object? details;

  const HelperException({
    required this.code,
    required this.message,
    this.details,
  });

  @override
  String toString() => 'HelperException($code, $message, $details)';
}

final class HelperClient {
  final Dio _dio;
  final String Function() _expectedHelperPath;
  final Future<String> Function() _readCoreSha256;
  final String Function() _baseUrl;
  String? _coreSha256Cache;

  HelperClient({
    Dio? dio,
    String Function()? expectedHelperPath,
    Future<String> Function()? readCoreSha256,
    String? baseUrl,
  }) : _dio = _probed(dio),
       _baseUrl = baseUrl == null ? _defaultBaseUrl : (() => baseUrl),
       _expectedHelperPath = expectedHelperPath ?? _defaultHelperPath,
       _readCoreSha256 = readCoreSha256 ?? _readBundledCoreSha256;

  static Dio _probed(Dio? dio) {
    final client = dio ?? _createDio();
    final adapter = client.httpClientAdapter;
    if (adapter is! _StopProbe) {
      client.httpClientAdapter = _StopProbe(adapter);
    }
    return client;
  }

  // The bundled manifest.json is a fixed build artifact; a usable value is read
  // once. An empty result means it is unusable now, so the Helper is skipped.
  Future<String> _readCoreSha256Once() async {
    final cached = _coreSha256Cache;
    if (cached != null) {
      return cached;
    }
    String coreSha256;
    try {
      coreSha256 = await _readCoreSha256();
    } catch (_) {
      coreSha256 = '';
    }
    if (coreSha256.isNotEmpty) {
      _coreSha256Cache = coreSha256;
    }
    return coreSha256;
  }

  // The Helper protocol never leaves the machine; never route it through a
  // proxy. Linux carries it over a Unix socket the systemd unit owns, so the
  // authority in the URL is a placeholder the connection factory ignores.
  static Dio _createDio() {
    return Dio()
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient();
          client.findProxy = (uri) => 'DIRECT';
          if (Platform.isLinux) {
            client.connectionFactory = (uri, proxyHost, proxyPort) {
              return Socket.startConnect(
                InternetAddress(
                  helperSocketPath,
                  type: InternetAddressType.unix,
                ),
                0,
              );
            };
          }
          return client;
        },
      );
  }

  String get baseUrl => _baseUrl();

  static String _defaultBaseUrl() {
    return Platform.isLinux
        ? 'http://$appHelperService'
        : 'http://$localhost:${_readHelperPort()}';
  }

  /// Helpers installed before the port was published listen on [helperPort].
  static int _readHelperPort() {
    if (!Platform.isWindows) {
      return helperPort;
    }
    return rust_api.readLocalMachineDword(
          key: helperPortKey,
          value: helperPortValue,
        ) ??
        helperPort;
  }

  static Future<String> _readBundledCoreSha256() async {
    return (await CoreManifest.readCoreSha256()) ?? '';
  }

  static p.Context get _pathContext {
    return p.Context(
      style: Platform.isWindows ? p.Style.windows : p.Style.posix,
    );
  }

  static String _defaultHelperPath() {
    final context = _pathContext;
    return context.join(
      context.dirname(Platform.resolvedExecutable),
      Platform.isWindows ? '$appHelperService.exe' : appHelperService,
    );
  }

  Future<HelperReadiness> readiness({
    Duration? timeout,
    bool logFailure = true,
  }) async {
    if (timeout != null && timeout <= Duration.zero) {
      return HelperReadiness.notReady;
    }
    final cancelToken = CancelToken();
    final timeoutTimer = timeout == null
        ? null
        : Timer(
            timeout,
            () => cancelToken.cancel('helper ping deadline exceeded'),
          );
    try {
      final coreSha256 = await _readCoreSha256Once();
      if (coreSha256.isEmpty) {
        _logPingFailure('Core manifest is missing or invalid', logFailure);
        return HelperReadiness.manifestMissing;
      }
      final response = await _dio.get<Object?>(
        '$baseUrl/ping',
        queryParameters: {'coreSha256': coreSha256},
        cancelToken: cancelToken,
        options: _options(ResponseType.plain, acceptAnyStatus: true),
      );
      return response.statusCode == HttpStatus.ok
          ? _readyFromOk(response, logFailure)
          : _notReadyFromPing(response, logFailure);
    } catch (error) {
      _logPingFailure('helper ping failed: $error', logFailure);
      return HelperReadiness.notReady;
    } finally {
      timeoutTimer?.cancel();
    }
  }

  HelperReadiness _readyFromOk(Response<Object?> response, bool logFailure) {
    final protocolVersion = response.headers.value(helperProtocolVersionHeader);
    final helperPath = response.data;
    if (helperPath is! String) {
      _logPingFailure('helper ping returned invalid response', logFailure);
      return HelperReadiness.notReady;
    }
    if (protocolVersion != helperProtocolVersion) {
      _logPingFailure('helper protocol mismatch: $protocolVersion', logFailure);
      return HelperReadiness.notReady;
    }
    final matches = _pathContext.equals(
      helperPath.trim(),
      _expectedHelperPath(),
    );
    if (!matches) {
      _logPingFailure('helper executable path mismatch', logFailure);
      return HelperReadiness.notReady;
    }
    return HelperReadiness.ready;
  }

  HelperReadiness _notReadyFromPing(
    Response<Object?> response,
    bool logFailure,
  ) {
    final statusCode = response.statusCode;
    final protocolVersion = response.headers.value(helperProtocolVersionHeader);
    if (statusCode == HttpStatus.conflict) {
      final code = _mapFrom(response.data)?['code'];
      if (code == 'coreSha256Mismatch') {
        _logPingFailure('Helper Core SHA256 mismatch', logFailure);
        return HelperReadiness.notReady;
      }
      if (protocolVersion == helperProtocolVersion) {
        _logPingFailure(
          'helper could not access the Core executable',
          logFailure,
        );
        return HelperReadiness.notReady;
      }
      _logPingFailure(
        'helper returned an unrecognized conflict '
        '(protocol $protocolVersion)',
        logFailure,
      );
      return HelperReadiness.notReady;
    }
    _logPingFailure(
      'helper ping returned HTTP $statusCode '
      '(protocol $protocolVersion)',
      logFailure,
    );
    return HelperReadiness.notReady;
  }

  void _logPingFailure(String message, bool enabled) {
    if (enabled) {
      commonPrint.log(message, logLevel: LogLevel.warning);
    }
  }

  /// /start hashes the whole Core binary before spawning it, and Smart App
  /// Control adds a cloud reputation lookup inside CreateProcess; the ping
  /// budget cut those off as a transport error and hid the Helper's answer.
  static const startTimeout = Duration(seconds: 15);

  /// Covers the Helper's graceful-exit wait plus its forced kill.
  static const stopTimeout = Duration(seconds: 6);

  /// Below this a stop cannot even be written, so it is not attempted.
  static const _connectTimeout = Duration(milliseconds: 300);

  Future<HelperStartResponse> start({
    required String address,
    required String sessionId,
  }) async {
    _validateSessionId(sessionId);
    try {
      final response = await _dio.post<Object?>(
        '$baseUrl/start',
        data: {'address': address, 'sessionId': sessionId},
        options: _options(ResponseType.json, receiveTimeout: startTimeout),
      );
      final data = _responseMap(response, operation: 'start');
      final returnedSession = data['sessionId'];
      final pid = data['pid'];
      if (returnedSession != sessionId || pid is! int || pid <= 0) {
        throw const HelperException(
          code: 'invalidResponse',
          message: 'Helper returned an invalid start response',
        );
      }
      return HelperStartResponse(
        sessionId: returnedSession as String,
        pid: pid,
      );
    } on HelperException {
      rethrow;
    } on DioException catch (error) {
      throw _mapDioException(error, operation: 'start');
    } catch (error) {
      throw HelperException(
        code: 'transportError',
        message: 'Unable to start Core through Helper',
        details: error.toString(),
      );
    }
  }

  /// [timeout] is the caller's remaining budget for the whole exchange.
  Future<HelperStopResponse> stop(String sessionId, {Duration? timeout}) async {
    _validateSessionId(sessionId);
    return _StopRequest(_stopBudget(timeout), dio: _dio).run(this, sessionId);
  }

  Duration _stopBudget(Duration? timeout) {
    return timeout == null || stopTimeout < timeout ? stopTimeout : timeout;
  }

  /// The error an exchange means; null only when the stop ran out of budget.
  HelperException? _stopFailure(Object error, _StopRequest request) {
    final (cause, stackTrace) = _unwrapTransportFailure(
      error,
      StackTrace.current,
    );
    return _stopFailureFrom(cause, stackTrace, request);
  }

  /// Dio wraps an adapter failure in its own [DioException]; the socket error
  /// is what diagnostics and callers need, with the stack it was raised at.
  (Object, StackTrace) _unwrapTransportFailure(
    Object error,
    StackTrace stackTrace,
  ) {
    if (error is _TransportFailure) {
      return _unwrapTransportFailure(error.error, error.stackTrace);
    }
    if (error is DioException && error.error is _TransportFailure) {
      final inner = error.error! as _TransportFailure;
      return _unwrapTransportFailure(inner.error, inner.stackTrace);
    }
    return (error, stackTrace);
  }

  HelperException? _stopFailureFrom(
    Object error,
    StackTrace stackTrace,
    _StopRequest request,
  ) {
    if (error is _StopDeadline || error is _StopRunningOut) {
      return null;
    }
    if (error is HelperException) {
      return error;
    }
    if (error is DioException) {
      final response = error.response;
      if (response != null && response.statusCode == HttpStatus.conflict) {
        final data = _mapFrom(response.data);
        final reason = data?['reason'];
        if (reason is String) {
          return HelperException(
            code: reason,
            message: 'Helper refused to stop the requested Core session',
            details: data,
          );
        }
      }
      // Dio's stop timeouts are set from the same budget, so they are the
      // deadline even when its clock fires a few milliseconds earlier.
      if (error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.sendTimeout ||
          (error.type == DioExceptionType.cancel && request.expired)) {
        return null;
      }
      // A response is an answer, not a transport failure: keep the Helper's
      // own status/code mapping so lease decisions still see it.
      if (response != null) {
        return _mapDioException(error, operation: 'stop');
      }
    }
    return HelperException(
      code: 'transportError',
      message: 'Helper stop request failed',
      details: {
        'error': error,
        'stackTrace': stackTrace.toString(),
        'phase': request.phase.name,
        'delivery': request.delivery.name,
        'budgetMs': request.budget.inMilliseconds,
        'elapsedMs': request.elapsedMs,
      },
    );
  }

  HelperStopResponse _parseStopResponse(
    Response<Object?> response,
    String sessionId,
  ) {
    final data = _responseMap(response, operation: 'stop');
    final returnedSession = data['sessionId'];
    final stopped = data['stopped'];
    final reason = data['reason'];
    if (returnedSession != sessionId ||
        stopped is! bool ||
        (stopped && reason != null) ||
        (!stopped && reason != 'notRunning')) {
      throw const HelperException(
        code: 'invalidResponse',
        message: 'Helper returned an invalid stop response',
      );
    }
    return HelperStopResponse(
      sessionId: returnedSession as String,
      stopped: stopped,
      reason: reason as String?,
    );
  }

  Map<String, Object?> _responseMap(
    Response<Object?> response, {
    required String operation,
  }) {
    if (response.statusCode != HttpStatus.ok) {
      throw HelperException(
        code: 'unexpectedStatus',
        message: 'Helper $operation returned HTTP ${response.statusCode}',
        details: response.data,
      );
    }
    final data = _mapFrom(response.data);
    if (data == null) {
      throw HelperException(
        code: 'invalidResponse',
        message: 'Helper returned an invalid $operation response',
        details: response.data,
      );
    }
    return data;
  }

  HelperException _mapDioException(
    DioException error, {
    required String operation,
  }) {
    final data = _mapFrom(error.response?.data);
    final code = data?['code'];
    final message = data?['message'];
    if (code is String && message is String) {
      return HelperException(
        code: code,
        message: message,
        details: data?['details'],
      );
    }
    return HelperException(
      code: 'transportError',
      message: 'Helper $operation request failed',
      details: error.toString(),
    );
  }

  Map<String, Object?>? _mapFrom(Object? data) {
    if (data is String) {
      try {
        data = jsonDecode(data);
      } on FormatException {
        return null;
      }
    }
    if (data is! Map) {
      return null;
    }
    return Map<String, Object?>.from(data);
  }

  void _validateSessionId(String sessionId) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(sessionId)) {
      throw const HelperException(
        code: 'invalidSessionId',
        message: 'Core session ID must be 128-bit lowercase hexadecimal',
      );
    }
  }

  Options _options(
    ResponseType responseType, {
    bool acceptAnyStatus = false,
    Duration receiveTimeout = const Duration(seconds: 2),
    bool isStop = false,
    _StopNote? note,
  }) {
    return Options(
      responseType: responseType,
      // A stop bounds its own wait; these would fire first and misreport it.
      connectTimeout: isStop ? null : _connectTimeout,
      receiveTimeout: isStop ? stopTimeout : receiveTimeout,
      // The Helper reports readiness via non-2xx (400, 409, ...), so only
      // transport errors should surface as DioExceptions.
      validateStatus: acceptAnyStatus ? (_) => true : null,
      extra: note == null ? null : {_StopNote.key: note},
    );
  }
}

enum _StopPhase { notSent, connecting, awaitingHeaders, readingBody }

/// What the client can actually know about a stop reaching the Helper.
///
/// A socket write is not observable here. Between handing the request to the
/// adapter and seeing a reply, "unknown" is the strongest honest claim.
enum _StopDelivery { notAttempted, unknown, confirmed }

/// What became of one stop, recorded by whoever can actually observe it.
final class _StopNote {
  static const key = 'flclash.helper.stopNote';

  var adapterEntered = false;
  var headers = false;
  var classified = false;

  final Completer<void> _settled = Completer<void>();
  final Completer<void> _cut = Completer<void>();

  Future<void> get settled => _settled.future;
  Future<void> get cut => _cut.future;

  void enteredAdapter() {
    adapterEntered = true;
  }

  void receivedHeaders() {
    headers = true;
  }

  void deadlineHit() {
    if (!_cut.isCompleted) {
      _cut.complete();
    }
  }

  void stopWaiting() {
    if (!_settled.isCompleted) {
      _settled.complete();
    }
  }
}

/// One stop's share of the caller's budget, read from one monotonic clock.
/// Dio's timeouts are not an end-to-end bound, so the deadline is raced.
final class _StopRequest {
  _StopRequest(this.budget, {required Dio dio}) : _dio = dio;

  final Duration budget;
  final Dio _dio;
  final Stopwatch _watch = Stopwatch()..start();
  var phase = _StopPhase.notSent;
  var delivery = _StopDelivery.notAttempted;

  Duration get deadline {
    final left = budget - _watch.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  bool get expired => _watch.elapsed >= budget;

  int get elapsedMs => _watch.elapsedMilliseconds;

  Future<HelperStopResponse> run(HelperClient client, String sessionId) async {
    if (budget < HelperClient._connectTimeout || expired) {
      _exhausted();
    }
    final note = _StopNote();
    final cancelToken = CancelToken();
    final interceptor = InterceptorsWrapper(
      onRequest: (options, handler) {
        phase = _StopPhase.connecting;
        handler.next(options);
      },
    );
    _dio.interceptors.add(interceptor);
    final deadlineTimer = Timer(deadline, () {
      cancelToken.cancel(const _StopDeadline());
      note.deadlineHit();
    });
    try {
      final response = await _race(
        _dio.post<Object?>(
          '${client.baseUrl}/stop',
          data: {'sessionId': sessionId},
          cancelToken: cancelToken,
          options: client._options(ResponseType.json, isStop: true, note: note),
        ),
        note,
      );
      afterHeaders();
      final answer = client._parseStopResponse(response, sessionId);
      afterBody();
      return answer;
    } catch (error) {
      // A refusal is still an answer; only running out of budget says nothing.
      final mapped = client._stopFailure(error, this);
      if (mapped != null) {
        throw mapped;
      }
      _exhausted();
    } finally {
      deadlineTimer.cancel();
      _dio.interceptors.remove(interceptor);
    }
  }

  /// The deadline wins over any answer; the stage is decided once settled.
  Future<Response<Object?>> _race(
    Future<Response<Object?>> request,
    _StopNote note,
  ) async {
    final settled = Completer<Response<Object?>>();

    void classify() {
      if (!note.classified) {
        note.classified = true;
        _mark(note);
      }
    }

    unawaited(
      request.then(
        (response) {
          note.receivedHeaders();
          classify();
          if (!settled.isCompleted) {
            settled.complete(response);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          // Classify now: delaying until the socket settles leaves the stale
          // pre-adapter phase in the error the caller sees at the deadline.
          classify();
          if (!settled.isCompleted) {
            settled.completeError(error, stackTrace);
          }
        },
      ),
    );
    unawaited(
      note.cut.then((_) {
        note.settled.whenComplete(() {
          classify();
          if (!settled.isCompleted) {
            settled.completeError(const _StopRunningOut());
          }
        });
      }),
    );
    return settled.future;
  }

  void afterHeaders() {
    delivery = _StopDelivery.confirmed;
    phase = _StopPhase.readingBody;
    if (expired) {
      _exhausted();
    }
  }

  void afterBody() {
    if (expired) {
      _exhausted();
    }
  }

  /// Only a reply can confirm delivery; everything earlier is either
  /// not attempted or unknown. No socket-write claim is made here.
  void _mark(_StopNote note) {
    if (note.headers) {
      phase = _StopPhase.readingBody;
      delivery = _StopDelivery.confirmed;
    } else if (note.adapterEntered) {
      phase = _StopPhase.awaitingHeaders;
      delivery = _StopDelivery.unknown;
    } else if (phase == _StopPhase.connecting) {
      // Dio started connecting, but the adapter never took over.
      delivery = _StopDelivery.notAttempted;
    } else {
      phase = _StopPhase.notSent;
      delivery = _StopDelivery.notAttempted;
    }
  }

  Never _exhausted() => throw _exhaustedError();

  HelperException _exhaustedError() {
    return HelperException(
      code: 'transportError',
      message:
          'Helper did not stop the Core within ${budget.inMilliseconds} ms',
      details: {
        'phase': phase.name,
        'delivery': delivery.name,
        'budgetMs': budget.inMilliseconds,
        'elapsedMs': _watch.elapsedMilliseconds,
      },
    );
  }
}

final class _TransportFailure implements Exception {
  const _TransportFailure({required this.error, required this.stackTrace});

  final Object error;
  final StackTrace stackTrace;

  @override
  String toString() => 'transport failure: $error';
}

final class _StopRunningOut implements Exception {
  const _StopRunningOut();
}

final class _StopDeadline {
  const _StopDeadline();
}

/// Keeps the transport evidence a stop's failure is classified by.
final class _StopProbe implements HttpClientAdapter {
  _StopProbe(this._inner);

  final HttpClientAdapter _inner;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final note = options.extra[_StopNote.key];
    if (note is! _StopNote) {
      return _inner.fetch(options, requestStream, cancelFuture);
    }
    // The adapter owns the request now; no socket-write claim is possible.
    note.enteredAdapter();
    final settled = Completer<ResponseBody>();
    unawaited(
      _inner
          .fetch(options, requestStream, cancelFuture)
          .then(
            (body) {
              note.receivedHeaders();
              note.stopWaiting();
              if (!settled.isCompleted) {
                settled.complete(_markBody(body, note));
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              final failure = _failure(error, stackTrace, note);
              if (!settled.isCompleted) {
                settled.completeError(failure, stackTrace);
              }
            },
          ),
    );
    unawaited(
      cancelFuture?.then((_) {
        // Dio stops waiting on cancel; only the socket knows what was written.
        note.settled.whenComplete(() {
          if (!settled.isCompleted) {
            settled.completeError(
              _failure(const _StopDeadline(), StackTrace.current, note),
            );
          }
        });
      }),
    );
    return settled.future;
  }

  _TransportFailure _failure(
    Object error,
    StackTrace stackTrace,
    _StopNote note,
  ) {
    note.stopWaiting();
    return _TransportFailure(error: error, stackTrace: stackTrace);
  }

  ResponseBody _markBody(ResponseBody body, _StopNote note) {
    final chunks = body.stream;
    return ResponseBody(
      Stream<Uint8List>.multi((controller) {
        late final StreamSubscription<Uint8List> subscription;
        subscription = chunks.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
        controller.onCancel = subscription.cancel;
        controller.onPause = subscription.pause;
        controller.onResume = subscription.resume;
      }),
      body.statusCode,
      statusMessage: body.statusMessage,
      isRedirect: body.isRedirect,
      redirects: body.redirects,
      headers: body.headers,
    )..extra = body.extra;
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

final helperClient = HelperClient();
