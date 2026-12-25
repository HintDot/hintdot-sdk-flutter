import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/hintdot_config.dart';
import 'package:hintdot_flutter/src/core/host.dart';
import 'package:hintdot_flutter/src/flutter/http_transport.dart';

import '../core/fakes.dart';

/* Scenarios N8 and N9: the real transport against a local server. */
void main() {
  late HttpServer server;
  late String url;
  final bodies = <String>[];
  final contentTypes = <String?>[];
  late Future<void> Function(HttpResponse response) answer;

  setUp(() async {
    answer = (response) async {
      response.statusCode = 202;
      await response.close();
    };
    bodies.clear();
    contentTypes.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = 'http://${server.address.host}:${server.port}/v1/events';
    server.listen((request) async {
      contentTypes.add(request.headers.contentType?.mimeType);
      bodies.add(await utf8.decoder.bind(request).join());
      await answer(request.response);
    });
  });
  tearDown(() => server.close(force: true));

  test('a request posts the JSON and returns the status', () async {
    final result = await HttpTransport().post(url, '{"events":["ü"]}');
    expect(result.status, 202);
    expect(result.retryAfter, isNull);
    expect(bodies.single, '{"events":["ü"]}', reason: 'sent as UTF-8');
    expect(contentTypes.single, 'application/json');
  });

  /* Scenario N11: the answer's body reaches the dispatcher. */
  test('the answer\'s body comes back as text', () async {
    answer = (response) async {
      response.statusCode = 202;
      response.write('{"data":{"refused":[]}}');
      await response.close();
    };
    final result = await HttpTransport().post(url, '{}');
    expect(result.body, '{"data":{"refused":[]}}');
  });

  test('the server\'s Retry-After comes back with the status', () async {
    answer = (response) async {
      response.statusCode = 429;
      response.headers.set('Retry-After', '120');
      await response.close();
    };
    final result = await HttpTransport().post(url, '{}');
    expect(result.status, 429);
    expect(result.retryAfter, const Duration(seconds: 120));
  });

  test('no server is status 0, never an exception', () async {
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = free.port;
    await free.close();
    final result = await HttpTransport(timeout: const Duration(seconds: 2)).post('http://127.0.0.1:$port/', '{}');
    expect(result.status, 0);
  });

  test('a server that does not answer in time is status 0', () async {
    answer = (response) async {
      await Future<void>.delayed(const Duration(seconds: 2));
      await response.close();
    };
    final watch = Stopwatch()..start();
    final result = await HttpTransport(timeout: const Duration(milliseconds: 300)).post(url, '{}');
    expect(result.status, 0);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  /* Scenario N17: a connection the system closed while the app slept takes the request and never answers. */
  test('back from the background the SDK does not send on a connection from before', () async {
    final temp = TempDir();
    addTearDown(temp.dispose);
    final dead = <Socket>{};
    final open = <Socket>{};
    final events = <String>[];
    final raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(raw.close);
    raw.listen((socket) {
      open.add(socket);
      final received = StringBuffer();
      utf8.decoder.bind(socket).listen((text) {
        if (dead.contains(socket)) {
          socket.destroy();
          return;
        }
        received.write(text);
        if (received.toString().endsWith('0\r\n\r\n')) {
          events.addAll(RegExp('"focused":(true|false)').allMatches(received.toString()).map((m) => m[1]!));
          received.clear();
          socket.write('HTTP/1.1 202 Accepted\r\ncontent-length: 0\r\n\r\n');
        }
      }, onError: (_) {});
      unawaited(socket.done.then((_) {}, onError: (_) {}));
    });
    final client = HintDotClient(
      HintDotConfig(
          apiKey: 'key', endpoint: 'http://127.0.0.1:${raw.port}', mode: HintDotMode.anonymous, appVersion: '1.0.0',
          appBuild: '1', platform: 'ios', sdk: 'flutter/0', engine: 'flutter', engineVersion: '3'),
      HintDotHost(transport: HttpTransport(), dataDirectory: temp.path),
    )..start();
    client.flush();
    await client.tick();
    await client.setActive(false);
    expect(events, ['false'], reason: 'sent on leaving');

    dead.addAll(open);
    await client.setActive(true);
    await client.tick();
    expect(events, ['false', 'true']);
  });
}
