import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:flutter_test/flutter_test.dart';

const _sessionId = '0123456789abcdef0123456789abcdef';

/// How much a stop may overshoot the deadline it was given.
const _slack = Duration(milliseconds: 300);

/// Builds a real HttpClient without consulting any mock the test binding may
/// have installed as [HttpOverrides.global].
final class _RealHttpOverrides extends HttpOverrides {
  _RealHttpOverrides._();

  static final instance = _RealHttpOverrides._();

  // Calling the base implementation bypasses any mock installed globally;
  // calling HttpClient() here would recurse into this same override.
  @override
  // ignore: unnecessary_overrides
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context);
}

void main() {
  test('the injected adapter reaches the local HttpServer', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    final overrides = HttpOverrides.current;

    final response = await helper.canary();

    expect(response.statusCode, HttpStatus.ok);
    expect(response.data, contains('stopped'));
    expect(helper.requests, contains('/canary'));
    expect(helper.statuses, contains(HttpStatus.ok));
    expect(helper.failures, isEmpty);
    expect(HttpOverrides.current, same(overrides));
  });

  test('a stop that answers in time returns the Helper answer', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.answerAfter = const Duration(milliseconds: 50);

    final watch = Stopwatch()..start();
    final response = await helper.client().stop(_sessionId);
    watch.stop();

    expect(response.stopped, isTrue);
    expect(watch.elapsed, lessThan(HelperClient.stopTimeout));
    expect(helper.requests, contains('/stop'));
    expect(helper.statuses, [HttpStatus.ok]);
    expect(helper.failures, isEmpty);
  });

  test('a stop with no budget left never reaches the Helper', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: Duration.zero,
    );
    watch.stop();

    expect(watch.elapsed, lessThan(_slack));
    expect(error.phase, 'notSent');
    expect(error.delivery, 'notAttempted');
    expect(helper.requests, isEmpty);
  });

  test('a stop below the connect reserve sends nothing', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(milliseconds: 200),
    );
    watch.stop();

    expect(watch.elapsed, lessThan(_slack));
    expect(error.phase, 'notSent');
    expect(error.delivery, 'notAttempted');
    expect(helper.requests, isEmpty);
  });

  test('an immediate transport failure is not a deadline', () async {
    const cause = SocketException('helper socket closed');
    final client = HelperClient(
      dio: _failingDio(cause),
      baseUrl: 'http://127.0.0.1:1',
    );

    final watch = Stopwatch()..start();
    final error = await _stopError(
      client,
      _sessionId,
      timeout: const Duration(seconds: 2),
    );
    watch.stop();

    expect(error.code, 'transportError');
    expect(error.message, isNot(contains('did not stop')));
    expect(error.phase, 'awaitingHeaders');
    expect(error.delivery, 'unknown');
    expect(error.budget, 2000);
    expect(error.elapsedMs, lessThan(2000));
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(error.cause, same(cause));
    expect(error.hasCause, isTrue);
  });

  test('a transport that never answers is reported as unknown', () async {
    final client = HelperClient(
      dio: _stalledDio(const Duration(seconds: 5)),
      baseUrl: 'http://127.0.0.1:1',
    );

    final watch = Stopwatch()..start();
    final error = await _stopError(
      client,
      _sessionId,
      timeout: const Duration(seconds: 1),
    );
    watch.stop();

    _expectEndedAt(watch.elapsed, const Duration(seconds: 1));
    expect(error.phase, 'awaitingHeaders');
    expect(error.delivery, 'unknown');
  });

  // The Helper accepts the connection and then says nothing. The client
  // cannot see the server-side request count, so unknown is all it may claim.
  test('a Helper that goes quiet costs the whole budget, no more', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.answerAfter = const Duration(seconds: 5);

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(seconds: 1),
    );
    watch.stop();

    _expectEndedAt(watch.elapsed, const Duration(seconds: 1));
    expect(helper.requests, hasLength(1));
    expect(error.phase, 'awaitingHeaders');
    expect(error.delivery, 'unknown');
    expect(error.hasCause, isFalse);
  });

  test('a real deadline is still reported as exhaustion', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.answerAfter = const Duration(seconds: 5);

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(milliseconds: 400),
    );
    watch.stop();

    _expectEndedAt(watch.elapsed, const Duration(milliseconds: 400));
    expect(error.message, contains('within 400 ms'));
    expect(error.budget, 400);
    expect(error.hasCause, isFalse);
  });

  // Only the body outruns the budget; the headers already confirmed delivery.
  test('a body that trickles past the budget ends the stop on time', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.trickle = true;

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(seconds: 1),
    );
    watch.stop();

    _expectEndedAt(watch.elapsed, const Duration(seconds: 1));
    expect(helper.statuses, [HttpStatus.ok]);
    expect(error.phase, 'readingBody');
    expect(error.delivery, 'confirmed');
    expect(error.hasCause, isFalse);
  });

  test('a budget above the Helper cap is still the Helper cap', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.answerAfter = const Duration(seconds: 8);

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(seconds: 10),
    );
    watch.stop();

    expect(error.code, 'transportError');
    expect(error.budget, HelperClient.stopTimeout.inMilliseconds);
    expect(error.delivery, 'unknown');
    expect(error.hasCause, isFalse);
    _expectEndedAt(watch.elapsed, HelperClient.stopTimeout);
  }, timeout: const Timeout(Duration(seconds: 30)));

  // The Helper keeps its own clock: a client giving up cancels nothing.
  test('the Helper finishes a stop the client gave up on', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.answerAfter = const Duration(seconds: 2);

    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(milliseconds: 600),
    );

    expect(error.phase, 'awaitingHeaders');
    expect(error.delivery, 'unknown');
    expect(helper.completed, isEmpty);
    await helper.finished;
    expect(helper.completed, hasLength(1));
    expect(helper.failures, isEmpty);
    expect(helper.statuses, [HttpStatus.ok]);
  });

  // Dio's cancel stops the local read but leaves the socket open, so a later
  // server write can block. The client still knows the body had started.
  test('a timed-out body is still confirmed delivered', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.trickle = true;
    helper.trickleChunks = 16;
    helper.trickleChunkSize = 1024;

    final watch = Stopwatch()..start();
    final error = await _stopError(
      helper.client(),
      _sessionId,
      timeout: const Duration(milliseconds: 600),
    );
    watch.stop();

    _expectEndedAt(watch.elapsed, const Duration(milliseconds: 600));
    expect(helper.statuses, [HttpStatus.ok]);
    expect(error.phase, 'readingBody');
    expect(error.delivery, 'confirmed');
  });

  test('a Helper failure code survives a stop', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.status = HttpStatus.conflict;
    helper.body = {
      'code': 'coreStopFailed',
      'message': 'Helper could not stop the Core',
    };

    final error = await _stopError(helper.client(), _sessionId);

    expect(error.code, 'coreStopFailed');
    expect(helper.statuses, [HttpStatus.conflict]);
  });

  test('a Helper refusal stays a refusal, not a timeout', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.status = HttpStatus.conflict;
    helper.body = {'sessionId': _sessionId, 'reason': 'sessionMismatch'};

    final error = await _stopError(helper.client(), _sessionId);

    expect(error.code, 'sessionMismatch');
    expect(helper.requests, contains('/stop'));
    expect(helper.statuses, [HttpStatus.conflict]);
    expect(helper.failures, isEmpty);
  });
}

void _expectEndedAt(Duration elapsed, Duration budget) {
  expect(elapsed, greaterThanOrEqualTo(budget));
  expect(elapsed, lessThan(budget + _slack));
}

Future<HelperException> _stopError(
  HelperClient client,
  String sessionId, {
  Duration? timeout,
}) async {
  try {
    await client.stop(sessionId, timeout: timeout);
    fail('the stop should not have succeeded');
  } on HelperException catch (error) {
    return error;
  }
}

/// A transport that never connects, and that ignores the timeouts Dio sets.
Dio _stalledDio(Duration connectDelay) {
  return Dio()
    ..httpClientAdapter = _Adapter((options) async {
      await Future<void>.delayed(connectDelay);
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.connectionTimeout,
      );
    });
}

/// A transport that fails before any response headers exist.
Dio _failingDio(Exception error) {
  return Dio()..httpClientAdapter = _Adapter((_) async => throw error);
}

extension on HelperException {
  String get phase => (details as Map)['phase'] as String;

  String get delivery => (details as Map)['delivery'] as String;

  int get budget => (details as Map)['budgetMs'] as int;

  int get elapsedMs => (details as Map)['elapsedMs'] as int;

  bool get hasCause => (details as Map).containsKey('error');

  Object? get cause => (details as Map)['error'];
}

/// A Helper stand-in on a real socket: nothing here fakes time.
final class _HelperServer {
  _HelperServer(this._server) {
    unawaited(_serve());
  }

  static Future<_HelperServer> start() async {
    return _HelperServer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
  }

  final HttpServer _server;
  final List<String> requests = [];
  final List<int> statuses = [];
  final List<Dio> _dios = [];
  final List<HttpClient> _httpClients = [];

  /// Requests whose handler finished, and whether the client was already gone.
  final List<String> completed = [];
  final List<Object> failures = [];
  bool sawDisconnectBeforeDone = false;
  Completer<void>? _finished;
  Future<void> get finished => (_finished ??= Completer<void>()).future;

  Duration answerAfter = Duration.zero;
  bool holdReply = true;
  bool trickle = false;
  int trickleChunks = 4096;
  int trickleChunkSize = 1;
  int status = HttpStatus.ok;
  Map<String, Object?> body = const {'sessionId': _sessionId, 'stopped': true};

  String get uri => 'http://${_server.address.host}:${_server.port}';

  HelperClient client() => HelperClient(dio: _newDio(), baseUrl: uri);

  Future<Response<String>> canary() {
    return _newDio().get<String>(
      '$uri/canary',
      options: Options(responseType: ResponseType.plain),
    );
  }

  /// Every adapter gets its own real HttpClient, so no Linux Helper socket
  /// connection factory from HelperClient's default Dio can be involved.
  Dio _newDio() {
    final dio = Dio();
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = _RealHttpOverrides.instance.createHttpClient(null);
        _httpClients.add(client);
        return client;
      },
    );
    _dios.add(dio);
    return dio;
  }

  Future<void> closeClients() async {
    for (final dio in _dios) {
      dio.close(force: true);
    }
    for (final client in _httpClients) {
      client.close(force: true);
    }
    _dios.clear();
    _httpClients.clear();
  }

  Future<void> close() async {
    await closeClients();
    await _server.close(force: true);
  }

  Future<void> _serve() async {
    await for (final request in _server) {
      unawaited(_answer(request));
    }
  }

  /// The delay starts on arrival, so a later cancellation cannot rewind it.
  Future<void> _answer(HttpRequest request) async {
    final path = request.uri.path;
    try {
      await request.drain<void>();
      requests.add(path);
      if (answerAfter > Duration.zero) {
        await Future<void>.delayed(answerAfter);
      }
      final response = request.response;
      // A flush commits the headers; set them first so the client sees the
      // status and content type this handler chose, not the defaults.
      response.statusCode = status;
      statuses.add(status);
      response.headers.contentType = ContentType.json;
      if (trickle) {
        response.contentLength = trickleChunks * trickleChunkSize;
      }
      // On the wire only now, whatever a buffer accepted earlier.
      if (holdReply) {
        await response.flush();
      }
      if (trickle) {
        for (var sent = 0; sent < trickleChunks; sent++) {
          response.write(' ' * trickleChunkSize);
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } else {
        response.write(jsonEncode(body));
      }
      await response.close();
    } on IOException {
      // Writing to a client that left is expected; the handler's own work has
      // still finished. Anything else is a failure of the fixture itself.
      sawDisconnectBeforeDone = true;
    } catch (error) {
      failures.add(error);
    } finally {
      completed.add(path);
      if (_finished != null && !_finished!.isCompleted) {
        _finished!.complete();
      }
    }
  }
}

final class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final Future<ResponseBody> Function(RequestOptions) respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) {
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}
