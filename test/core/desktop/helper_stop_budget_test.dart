import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:flutter_test/flutter_test.dart';

const _sessionId = '0123456789abcdef0123456789abcdef';

/// How much a stop may overshoot the deadline it was given.
const _slack = Duration(milliseconds: 300);

void main() {
  test('a stop that answers in time returns the Helper answer', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.answerAfter = const Duration(milliseconds: 50);

    final watch = Stopwatch()..start();
    final response = await helper.client().stop(_sessionId);
    watch.stop();

    expect(response.stopped, isTrue);
    expect(watch.elapsed, lessThan(HelperClient.stopTimeout));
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
    expect(error.delivered, isFalse);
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
    expect(helper.requests, isEmpty);
  });

  test('a connect that outlives the budget is reported as unsent', () async {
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
    expect(error.phase, 'connecting');
    expect(error.delivered, isFalse);
  });

  // The Helper accepts the connection and then says nothing.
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
    expect(error.phase, anyOf('connecting', 'awaitingHeaders'));
    expect(error.delivered, isFalse);
    expect(helper.requests, hasLength(1));
  });

  // Only the body outruns the budget; a cancellation can land mid-write,
  // so either stage past the headers is accepted.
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
    expect(error.phase, anyOf('awaitingHeaders', 'readingBody'));
    expect(error.delivered, isTrue);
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

    expect(error.phase, anyOf('connecting', 'awaitingHeaders'));
    expect(helper.completed, isEmpty);
    await helper.finished;
    expect(helper.completed, hasLength(1));
    expect(helper.sawDisconnectBeforeDone, isFalse);
  });

  test('a Helper refusal stays a refusal, not a timeout', () async {
    final helper = await _HelperServer.start();
    addTearDown(helper.close);
    helper.status = HttpStatus.conflict;
    helper.body = {'sessionId': _sessionId, 'reason': 'sessionMismatch'};

    final error = await _stopError(helper.client(), _sessionId);

    expect(error.code, 'sessionMismatch');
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

extension on HelperException {
  String get phase => (details as Map)['phase'] as String;

  bool get delivered => (details as Map)['delivered'] as bool;

  int get budget => (details as Map)['budgetMs'] as int;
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

  /// Requests whose handler finished, and whether the client was already gone.
  final List<String> completed = [];
  bool sawDisconnectBeforeDone = false;
  Completer<void>? _finished;
  Future<void> get finished => (_finished ??= Completer<void>()).future;

  Duration answerAfter = Duration.zero;
  bool holdReply = true;
  bool trickle = false;
  int status = HttpStatus.ok;
  Map<String, Object?> body = const {'sessionId': _sessionId, 'stopped': true};

  String get uri => 'http://${_server.address.host}:${_server.port}';

  HelperClient client() => HelperClient(baseUrl: uri);

  Future<void> close() => _server.close(force: true);

  Future<void> _serve() async {
    await for (final request in _server) {
      unawaited(_answer(request));
    }
  }

  /// The delay starts on arrival, so a later cancellation cannot rewind it.
  Future<void> _answer(HttpRequest request) async {
    await request.drain<void>();
    requests.add(request.uri.path);
    if (answerAfter > Duration.zero) {
      await Future<void>.delayed(answerAfter);
    }
    // On the wire only now, whatever a buffer accepted earlier.
    if (holdReply) {
      await request.response.flush();
    }
    final response = request.response;
    try {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      if (trickle) {
        response.contentLength = 65536;
        for (var sent = 0; sent < 4096; sent++) {
          response.write(' ');
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } else {
        response.write(jsonEncode(body));
      }
      await response.close();
    } on IOException {
      // The client left first; the work above still ran to completion.
      sawDisconnectBeforeDone = true;
    }
    completed.add(request.uri.path);
    _finished?.complete();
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
