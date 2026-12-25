import 'dart:convert';
import 'dart:math';

import 'event_queue.dart';
import 'hintdot_event.dart';
import 'host.dart';
import 'send_policy.dart';

/// Where and how a [Dispatcher] sends.
final class DispatcherSettings {
  /// Settings. See the fields.
  const DispatcherSettings({
    required this.url,
    required this.apiKey,
    required this.sdk,
    required this.interval,
    this.dataEpoch,
    this.dataEpochChanged,
    this.knownDataEpoch,
  });

  /// The ingestion URL, `…/v1/events`.
  final String url;

  /// The app's ingestion key.
  final String apiKey;

  /// The SDK and its version, `flutter/0.1.0`: marks the batch as an SDK's.
  final String sdk;

  /// How often to look for queued batches while nothing else asks for a send.
  final Duration interval;

  /// Told the app's data epoch (`data_epoch`, epoch milliseconds) each accepted batch's answer names. Null: not told.
  final void Function(int epoch)? dataEpoch;

  /// Told the app's data epoch and the refused batch's lines when the server refused a batch made for another epoch
  /// (HTTP 409, `DATA_EPOCH_CHANGED`): the app's data was deleted there. The batch is out of the queue by then: the
  /// listener decides what of it to queue again. Null: not told.
  final void Function(int epoch, List<String> refused)? dataEpochChanged;

  /// The app's data epoch each batch is made for, read as each envelope is built. Null, or a null answer: none named.
  final int? Function()? knownDataEpoch;
}

/// Sends the queue's batches, oldest first and one request at a time, and applies [SendPolicy]
/// to each answer, as the Unity SDK's `Dispatcher`. The envelope is built at each attempt, so
/// `sent_at` is always that attempt's device time: the server corrects the device clock from it.
final class Dispatcher {
  /// A dispatcher of [queue] through [transport].
  Dispatcher(this._queue, this._transport, this._clock, this._log, this._random, this._settings);

  final EventQueue _queue;
  final HintDotTransport _transport;
  final HintDotClock _clock;
  final HintDotLog _log;
  final Random _random;
  final DispatcherSettings _settings;

  bool _inFlight = false;
  bool _stopped = false;
  int _failures = 0;
  DateTime _nextLook = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  DateTime _backoffUntil = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /* Kept across a request in flight and a backoff, so the answer's interval cannot drop it. */
  bool _flushRequested = false;
  bool _closed = false;

  /* The running backoff follows a request without an answer (status 0), not a pause the server asked for. */
  bool _unanswered = false;

  /* The app came back to the front while the request on the wire was waiting for its answer. */
  bool _resumedInFlight = false;

  /* Events held in memory only (hold), oldest first. Each goes in a request of its own, before the queue. */
  final List<String> _held = [];

  /// The most events [hold] keeps. A further one drops the oldest.
  static const maxHeld = 50;

  /// True once the server answered 401: nothing is sent until the next launch. The queue is kept.
  bool get stopped => _stopped;

  /// True while a request is on the wire.
  bool get inFlight => _inFlight;

  /// Starts an attempt when one is due: the interval has passed or [flush] was called, no backoff
  /// runs, no request is in flight. An event held in memory ([hold]) goes first, alone. Else seals the batch
  /// being filled, so the newest events go too. Completes when the attempt's answer is applied and, when [flush]
  /// was called meanwhile, the attempt that follows it at once. Never throws. [heldOnly] sends only what [hold]
  /// keeps and leaves the queue alone.
  Future<void> tick({bool heldOnly = false}) async {
    final now = _clock.utcNow;
    if (_closed || _inFlight || _stopped || now.isBefore(_backoffUntil) || (now.isBefore(_nextLook) && !_flushRequested)) {
      return;
    }
    if (heldOnly && _held.isEmpty) {
      return;
    }
    _nextLook = now.add(_settings.interval);
    _flushRequested = false;
    final held = _held.isNotEmpty;
    final QueuedFile? file;
    if (held) {
      /* A held event has no file: the answer takes it out of memory. */
      file = QueuedFile('', [_held.first]);
    } else {
      _queue.seal();
      file = _queue.oldest();
    }
    if (file == null) {
      return;
    }
    _inFlight = true;
    HttpResult result;
    try {
      result = await _transport.post(_settings.url, _body(file, now));
    } on Object catch (e) {
      result = const HttpResult(0);
      _log.warn('Sending failed: $e');
    }
    _inFlight = false;
    _onAnswer(file, result, held: held);
    /* Asked for during the request: an app going to the background may be suspended before the timer's next tick. */
    if (_flushRequested) {
      await tick(heldOnly: heldOnly);
    }
  }

  /// Keeps one event line in memory only, never on disk, and sends it at the next [tick] that may send, before the
  /// queue. A failed send keeps it for the next try while the app runs. Past [maxHeld] the oldest is dropped with a
  /// warning.
  void hold(String json) {
    if (_held.length >= maxHeld) {
      _held.removeAt(0);
      _log.warn('More than $maxHeld events wait in memory to be sent: the oldest was dropped.');
    }
    _held.add(json);
    _flushRequested = true;
  }

  /// Makes the next [tick] that may send do so without waiting for the interval: at once, right after
  /// the answer to a request in flight, or at the end of a running backoff (the server asked for the pause).
  void flush() {
    _flushRequested = true;
  }

  /// The app came back to the front. A backoff after a request without an answer ends: the system suspends an app
  /// before it reads the answer, and on waking the request times out. A request still on the wire finishes, and
  /// without an answer the next one goes at once. The failures stay counted, so without a network the one attempt
  /// made is followed by the backoff that was due. A pause the server asked for (408, 429, 5xx) stays.
  void resume() {
    if (_inFlight) {
      _resumedInFlight = true;
    } else if (_unanswered) {
      _backoffUntil = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    } else {
      return;
    }
    _flushRequested = true;
  }

  /// Starts no request from now on: the app is closing and the queue waits for the next launch. A
  /// request already on the wire finishes and its answer is applied.
  void close() {
    _closed = true;
  }

  /// Forgets the backoff and a pending [flush]: the queue was cleared. Events held in memory stay.
  void reset() {
    _failures = 0;
    _unanswered = false;
    _backoffUntil = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    _flushRequested = false;
  }

  /// The app's data epoch a refusal names when the batch was made for another one (409 `DATA_EPOCH_CHANGED`), else null.
  static int? _changedEpoch(HttpResult result) {
    final body = result.body;
    if (result.status != 409 || body == null || body.isEmpty) return null;
    try {
      final answer = jsonDecode(body);
      if (answer is! Map || answer['code'] != 'DATA_EPOCH_CHANGED') return null;
      final args = answer['args'];
      final epoch = args is Map ? args['dataEpoch'] : null;
      return epoch is int ? epoch : null;
    } on FormatException {
      return null;
    }
  }

  /// The `data` of an accepted batch's answer. Null for a body of another shape: the batch was taken either way.
  static Map<Object?, Object?>? _answerData(String? body) {
    if (body == null || body.isEmpty) return null;
    try {
      final answer = jsonDecode(body);
      final data = answer is Map ? answer['data'] : null;
      return data is Map ? data : null;
    } on FormatException {
      return null;
    }
  }

  /// The events the server stored the batch without, named in its answer as
  /// `refused: [{index, reason, field}]`, index into the batch's events. One warning each, so a rule
  /// the device does not check (or a newer one) still shows in the console.
  void _logRefused(QueuedFile file, Map<Object?, Object?>? data) {
    final refused = data?['refused'];
    if (refused is! List) return;
    for (final entry in refused) {
      if (entry is! Map) continue;
      final index = entry['index'];
      final name = index is int && index >= 0 && index < file.lines.length ? _eventName(file.lines[index]) : null;
      final reason = entry['reason'] is String ? entry['reason'] as String : null;
      final field = entry['field'] is String ? entry['field'] as String : '';
      _log.warn('The server refused the event "${name ?? '?'}": ${reason ?? 'unknown reason'}'
          '${field.isEmpty ? '' : ' ($field)'}.');
    }
  }

  static String? _eventName(String line) {
    try {
      final event = jsonDecode(line);
      return event is Map && event['name'] is String ? event['name'] as String : null;
    } on FormatException {
      return null;
    }
  }

  void _onAnswer(QueuedFile file, HttpResult result, {required bool held}) {
    final decision = SendPolicy.decide(result, _failures + 1, _random);
    final now = _clock.utcNow;
    final resumed = _resumedInFlight;
    _resumedInFlight = false;
    _unanswered = result.status == 0;
    switch (decision.action) {
      case SendAction.delete:
        final data = _answerData(result.body);
        _logRefused(file, data);
        _remove(file, held: held);
        final epoch = data?['data_epoch'];
        if (epoch is int) {
          _settings.dataEpoch?.call(epoch);
        }
      case SendAction.drop:
        final changed = _changedEpoch(result);
        if (changed == null) {
          _log.warn('The server rejected a batch of ${file.lines.length} event(s) with HTTP '
              '${result.status}; it was dropped.');
        }
        _remove(file, held: held);
        if (changed != null) {
          _settings.dataEpochChanged?.call(changed, file.lines);
        }
      case SendAction.split:
        switch (held ? SplitOutcome.singleEvent : _queue.split(file)) {
          case SplitOutcome.split:
            break;
          case SplitOutcome.singleEvent:
            _log.warn('An event is larger than the server accepts (HTTP 413); it was dropped.');
            _remove(file, held: held);
          case SplitOutcome.failed:
            /* The batch stays whole: it is split at a later attempt, after a pause as for a failed send. */
            _failures++;
            _backoffUntil = now.add(SendPolicy.backoff(_failures, _random));
            return;
        }
      case SendAction.stop:
        _log.warn('The server does not know this API key (HTTP 401). Sending stops until the next '
            'launch; queued events are kept.');
        _stopped = true;
        return;
      case SendAction.retry:
        if (resumed && _unanswered) {
          /* Sent before the app was suspended: no word on the network now. */
          _flushRequested = true;
          return;
        }
        _failures++;
        _backoffUntil = now.add(decision.delay);
        return;
    }
    /*
     * Answered: the rest of a backlog goes at the next tick, new events at the interval. A held event took the
     * attempt a flush asked for, so the queue is looked at next too.
     */
    _failures = 0;
    _backoffUntil = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    _nextLook = held || _held.isNotEmpty || _queue.hasSealed()
        ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
        : now.add(_settings.interval);
  }

  /* Takes a sent or dropped batch away: a held event from memory, a queued batch from disk. */
  void _remove(QueuedFile file, {required bool held}) {
    if (held) {
      _held.remove(file.lines.first);
    } else {
      _queue.delete(file);
    }
  }

  String _body(QueuedFile file, DateTime now) {
    final text = StringBuffer()
      ..write('{"api_key":')
      ..write(jsonEncode(_settings.apiKey))
      ..write(',"sent_at":')
      ..write(jsonEncode(HintDotEvent.iso(now)))
      ..write(',"sdk":')
      ..write(jsonEncode(_settings.sdk));
    final epoch = _settings.knownDataEpoch?.call();
    if (epoch != null) {
      text.write(',"data_epoch":$epoch');
    }
    text
      ..write(',"events":[')
      ..writeAll(file.lines, ',')
      ..write(']}');
    return text.toString();
  }
}
