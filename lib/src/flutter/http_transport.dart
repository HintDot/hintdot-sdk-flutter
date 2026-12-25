import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/host.dart';

/// Sends with `dart:io`'s [HttpClient]: no HTTP package in what an app ships.
final class HttpTransport implements HintDotTransport {
  /// A transport that gives up on a request after [timeout].
  HttpTransport({this.timeout = const Duration(seconds: 30)});

  /// The longest a request may take, connection included.
  final Duration timeout;

  late HttpClient _client = _open();

  HttpClient _open() => HttpClient()..connectionTimeout = timeout;

  @override
  void renew() {
    /* Not forced: it closes the idle connections and lets a request on the wire finish. */
    _client.close();
    _client = _open();
  }

  @override
  Future<HttpResult> post(String url, String body) async {
    try {
      final request = await _client.postUrl(Uri.parse(url)).timeout(timeout);
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(body));
      final response = await request.close().timeout(timeout);
      /* The body names the events the server refused (Dispatcher logs them). */
      final answer = await response.transform(utf8.decoder).join().timeout(timeout);
      final retryAfter = int.tryParse(response.headers.value('retry-after') ?? '');
      return HttpResult(response.statusCode, retryAfter == null ? null : Duration(seconds: retryAfter), answer);
    } on Object {
      /* No answer: offline, refused, timed out. The policy retries a 0 with backoff. */
      return const HttpResult(0);
    }
  }
}
