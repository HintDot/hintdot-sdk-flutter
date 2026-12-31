import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'anonymous_id.dart';
import 'dispatcher.dart';
import 'error_filter.dart';
import 'event_queue.dart';
import 'event_rules.dart';
import 'feedback.dart';
import 'hang_mark.dart';
import 'hintdot_config.dart';
import 'hintdot_event.dart';
import 'host.dart';
import 'process_exit.dart';
import 'session_tracker.dart';
import 'stack_frame.dart';
import 'stack_parser.dart';
import 'state_store.dart';
import 'uuid_v7.dart';

/// The engine-free SDK: consent, sessions, screens, automatic events, the disk queue and sending
/// (the same client as the Unity SDK's `HintDotClient`). The Flutter layer owns one instance and forwards the app's lifecycle to it.
///
/// Call [start] once, then [tick] about every second, and [setActive] as the app goes to the
/// background and back. Calls before [start] or after [quit] are ignored.
///
/// A launch in the background (a silent push, a background fetch) opens no session: the first one
/// opens when the app first comes to the front, so work the user never saw is not a visit.
///
/// Full mode collects nothing until the user answers [setConsent]: events before the answer are
/// dropped, nothing is kept in memory, written to disk or sent. `true` makes a new install id and
/// starts a session with it. `false` deletes the id and its queue after an earlier `true`, and stops
/// collecting. Anonymous mode collects from [start] without an identifier, whatever the answer.
/// [setOptOut] with `true` stops all collection in either mode.
///
/// Never throws for bad input or I/O: problems go to [HintDotHost.log]. One isolate only.
final class HintDotClient {
  /// A client. Throws [ArgumentError] when the key, the endpoint or the data folder is empty.
  HintDotClient(this._config, this._host) : _log = _host.log {
    if (_config.apiKey.isEmpty || _config.endpoint.isEmpty) {
      throw ArgumentError('An API key and an endpoint are required.');
    }
    if (_host.dataDirectory.isEmpty) {
      throw ArgumentError('A data folder is required.');
    }
    directory = [_host.dataDirectory, 'hintdot', keyHash(_config.apiKey)].join(Platform.pathSeparator);
    _store = StateStore(directory, _log);
    _hangMark = HangMark(directory);
    queue = EventQueue('$directory${Platform.pathSeparator}queue', _host.clock, _log, _host.random);
    var endpoint = _config.endpoint;
    while (endpoint.endsWith('/')) {
      endpoint = endpoint.substring(0, endpoint.length - 1);
    }
    _dispatcher = Dispatcher(
      queue,
      _host.transport,
      _host.clock,
      _log,
      _host.random,
      DispatcherSettings(
        url: '$endpoint$ingestPath',
        apiKey: _config.apiKey,
        sdk: _config.sdk,
        interval: _config.debug ? debugSendInterval : sendInterval,
        dataEpoch: _onDataEpoch,
        dataEpochChanged: _onDataEpochChanged,
        knownDataEpoch: () => _collecting ? _state.dataEpoch : null,
      ),
    );
    _parser = StackParser(inAppIncludes: _config.inAppIncludes, inAppExcludes: _config.inAppExcludes);
  }

  /// The ingestion path under [HintDotConfig.endpoint].
  static const ingestPath = '/v1/events';

  /// How often the open session is saved for recovery after a kill.
  static const saveInterval = Duration(seconds: 10);

  /// How often queued events are sent in a release build.
  static const sendInterval = Duration(seconds: 30);

  /// How often queued events are sent in a debug build.
  static const debugSendInterval = Duration(seconds: 2);

  /// The longest an active session goes without an event before a `heartbeat`: the server counts
  /// a session silent after 90 seconds with no event.
  static const heartbeatInterval = Duration(seconds: 30);

  /// The event that opens a screen (`SdkEventNames.SCREEN_VIEW`).
  static const screenViewEvent = 'screen_view';

  /// The event that says how often an error came again in its session: the error's `event_id` as
  /// `error_event_id` and the total so far as `repeats`. The server keeps it apart from the app's events.
  static const errorRepeatEvent = 'error_repeat';

  /// How often [errorRepeatEvent] is sent while errors go on. Also when the app leaves the front and at the
  /// session's end, so a killed app loses at most this much of the count.
  static const repeatInterval = Duration(minutes: 1);

  /// The event of a freeze the app came back from, with `duration_ms`.
  static const freezeEvent = 'freeze';

  /// How long a freeze the app came back from must have lasted to be reported.
  static const freezeFrom = Duration(seconds: 2);

  /// The longest gap between two checks of the freeze watch that still proves the process was running. Over it the
  /// process may have been suspended, and the silence says nothing.
  static const maxCheckGap = Duration(milliseconds: 1500);

  /// The most [freezeEvent] events a session sends. Further freezes are not reported.
  static const maxFreezesPerSession = 20;

  /// The most calls a launch in the background keeps until the app first comes to the front. Later
  /// ones are dropped with one warning.
  static const maxHeld = 1000;

  final HintDotConfig _config;
  final HintDotHost _host;
  final HintDotLog _log;
  final SessionTracker _tracker = SessionTracker();
  final ErrorFilter _errors = ErrorFilter();
  final List<void Function()> _beforeFront = [];
  bool _beforeFrontWarned = false;
  bool _waitingForFront = false;
  late final StateStore _store;
  late final HangMark _hangMark;
  bool _watching = false;
  int _freezes = 0;
  late final Dispatcher _dispatcher;
  late final StackParser _parser;

  /// This app key's folder: `state.json` and `queue/`.
  late final String directory;

  /// The queue, for diagnostics and tests.
  late final EventQueue queue;

  SdkState _state = SdkState();
  bool _started = false;
  bool _closed = false;
  DateTime _lastSave = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  DateTime _lastEmit = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  DateTime _lastRepeats = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  String _screen = '';
  int _screenEngagedAt = 0;
  final LogTail _logTail = LogTail();

  /* When this run's last messages were sent, for FeedbackRules.maxPerMinute. */
  final Queue<DateTime> _feedbackSent = Queue();
  bool _feedbackLimitWarned = false;

  /// The user's stored consent answer.
  HintDotConsent get consent => _state.consent;

  /// True while the user has opted out of all collection ([setOptOut]).
  bool get optedOut => _state.optedOut;

  /// The screen the user is on, as the last [screenView] named it. Empty before the first.
  String get screen => _screen;

  /// Loads the stored state and, unless the user opted out, said no, or has not answered in full
  /// mode, ends a session the previous run left
  /// open (`reason: recovered`, with the `cause` the system's record or the freeze watch gives,
  /// `unknown` without either: the OS kills a backgrounded app without a word)
  /// and starts a new one, with `first_launch` on an install's first. [active] is whether the app is
  /// in the front now: when it is not, all of that waits for the first [setActive] with `true`.
  /// Idempotent.
  void start({bool active = true}) {
    if (_started) {
      return;
    }
    _started = true;
    _state = _store.load();
    if (!active) {
      _tracker.setActive(false, _host.clock.utcNow);
    }
    if (!_collecting) {
      queue.clear();
      _hangMark.clear();
      return;
    }
    _begin(_host.clock.utcNow);
    _syncWatch();
  }

  /// The app did not answer for [duration] from [since] (UTC) and answers again. [checkGap] is the longest the watch
  /// itself did not run meanwhile. Queues a [freezeEvent] for a freeze of [freezeFrom] or more, at most
  /// [maxFreezesPerSession] a session. Ignored when the process was suspended ([maxCheckGap]), when the silence timed the
  /// session out or began before it, and while nothing is collected.
  void freeze(DateTime since, Duration duration, Duration checkGap) {
    final current = _tracker.current;
    if (!_open ||
        !_collecting ||
        current == null ||
        duration < freezeFrom ||
        duration >= SessionTracker.timeout ||
        checkGap > maxCheckGap ||
        since.isBefore(current.startedAt) ||
        _freezes >= maxFreezesPerSession) {
      return;
    }
    _freezes++;
    _emit(freezeEvent, {'duration_ms': duration.inMilliseconds}, since, current.id, _tracker.nextSeq());
  }

  /// Queues a custom event. Dropped with a warning when it breaks the server's rules, silently while
  /// the user has opted out. [props] is copied. Before the app first comes to the front the event is
  /// held in memory and queued, timed then, when it does: lost if it never does.
  void track(String name, [Map<String, Object?>? props]) {
    if (!_open || !_collecting) {
      return;
    }
    final check = EventRules.check(name, props);
    if (check.props == null) {
      _log.warn(check.problem!);
      return;
    }
    final checked = check.props!;
    if (_waitingForFront) {
      _holdUntilFront(() => _trackLocked(name, checked, _host.clock.utcNow));
      return;
    }
    _trackLocked(name, checked, _host.clock.utcNow);
  }

  /// The user opened the screen [name]. Sends `screen_view` only when the name differs from the
  /// current screen, so going back to a screen is a view of it but a rebuild is not. The event
  /// carries the screen left (`previous_screen`) and the foreground time spent on it
  /// (`previous_engaged_ms`). Every later event carries [name] as its `screen_name`. A name over
  /// [EventRules.maxScreenName] characters is cut with a warning. An empty one is ignored. While
  /// nothing is collected (a refusal, an opt-out) the name is only remembered: the session a later
  /// yes or opt-in opens starts on the screen on display.
  void screenView(String name) {
    if (!_open) {
      return;
    }
    var screen = name.trim();
    if (screen.isEmpty || screen == _screen) {
      return;
    }
    if (screen.length > EventRules.maxScreenName) {
      _log.warn("Screen name '$screen' is longer than ${EventRules.maxScreenName} characters; it was cut.");
      screen = EventRules.cut(screen, EventRules.maxScreenName);
      if (screen == _screen) {
        return;
      }
    }
    if (!_collecting || _waitingForFront) {
      _screen = screen;
      return;
    }
    final now = _host.clock.utcNow;
    _ensureSession(now);
    final previous = _screen;
    final engaged = _tracker.engagedMs;
    final spent = engaged - _screenEngagedAt;
    _screen = screen;
    _screenEngagedAt = engaged;
    _trackLocked(screenViewEvent, {
      if (previous.isNotEmpty) 'previous_screen': previous,
      if (previous.isNotEmpty) 'previous_engaged_ms': spent < 0 ? 0 : spent,
    }, now);
  }

  /// Queues an `error` event for an uncaught error: its stack parsed into `frames`
  /// ([StackParser]), once per type and first in-app frame per session ([ErrorFilter]), at most
  /// [ErrorFilter.maxPerSession] distinct ones. The type and message are cut to
  /// [EventRules.maxValueLength], the stack to [EventRules.maxStackLength]. Ignored when
  /// [HintDotConfig.reportErrors] is off. Before the app first comes to the front it is held as
  /// [track] holds an event.
  void reportError(String type, String message, String stack) {
    if (!_config.reportErrors || !_open || !_collecting) {
      return;
    }
    if (_waitingForFront) {
      _holdUntilFront(() => reportError(type, message, stack));
      return;
    }
    final now = _host.clock.utcNow;
    _ensureSession(now);
    final sent = EventRules.cut(stack, EventRules.maxStackLength);
    final frames = _parser.parse(sent);
    final cutType = EventRules.cut(type, EventRules.maxValueLength);
    final cutMessage = EventRules.cut(message, EventRules.maxValueLength);
    final error = _errors.admit(cutType, cutMessage, frames, now);
    if (error == null) {
      return;
    }
    error.eventId = _trackLocked('error', {'message': cutMessage, 'type': cutType}, now, stack: sent, frames: frames);
  }

  /// Sends a message the user wrote in the app's own form, with the category the user picked. It goes with the next
  /// [tick], without waiting for the send interval: a user often leaves right after writing.
  ///
  /// With the user's consent, or in anonymous mode, it is an event of the open session like any other: it carries
  /// the install id or the anonymous id, the session and the next number in it, and waits in the queue on disk while
  /// offline. Without consent (full mode before the answer, after a "no", after [setOptOut]) it is still sent,
  /// because the user asked to send it, but as the message alone: no install id, anonymous id, session or session
  /// number, and nothing else is collected because of it. Such a message is held in memory only, never on disk, and
  /// a failed send is tried again while the app runs.
  ///
  /// [attachDetails] is the user's answer to the form's "Attach technical details" check, off unless the user ticks
  /// it. On, the message carries the app's last log lines ([addLogLine]), every absolute path cut to its file name.
  /// Without consent it also adds the app's version, build, platform and framework.
  ///
  /// Checked here, each with a warning: an empty or blank text is not sent, one over
  /// [FeedbackRules.maxTextLength] characters is sent cut, properties that break [EventRules] are left out, and more
  /// than [FeedbackRules.maxPerMinute] messages a minute are dropped.
  void sendFeedback(String text,
      {HintDotFeedbackCategory? category, Map<String, Object?>? props, bool attachDetails = false}) {
    if (!_open) {
      return;
    }
    final message = FeedbackRules.text(text);
    if (message == null) {
      _log.warn('A feedback message without text is not sent.');
      return;
    }
    if (message.cut) {
      _log.warn('A feedback message is longer than ${FeedbackRules.maxTextLength} characters: it is sent cut.');
    }
    final now = _host.clock.utcNow;
    if (!FeedbackRules.admit(_feedbackSent, now)) {
      if (!_feedbackLimitWarned) {
        _log.warn('More than ${FeedbackRules.maxPerMinute} feedback messages in a minute: further ones are dropped.');
        _feedbackLimitWarned = true;
      }
      return;
    }
    _feedbackLimitWarned = false;
    final clean = FeedbackRules.props(category, props);
    if (clean.problem != null) {
      _log.warn(clean.problem!);
    }
    final log = attachDetails ? _logTail.text : '';
    if (_collecting) {
      void emit() {
        final at = _host.clock.utcNow;
        _ensureSession(at);
        final current = _tracker.current!;
        _emit(FeedbackRules.eventName, clean.props, at, current.id, _tracker.nextSeq(), log: log, text: message.text);
        _dispatcher.flush();
      }

      if (_waitingForFront) {
        _holdUntilFront(emit);
        return;
      }
      emit();
      return;
    }
    _dispatcher.hold(HintDotEvent(
      eventId: UuidV7.create(now, _host.random),
      name: FeedbackRules.eventName,
      clientTime: now,
      sessionId: null,
      seq: 0,
      appVersion: attachDetails ? _config.appVersion : null,
      appBuild: attachDetails ? _config.appBuild : '',
      screenName: attachDetails ? _screen : '',
      platform: attachDetails ? _config.platform : null,
      engine: attachDetails ? _config.engine : '',
      engineVersion: attachDetails ? _config.engineVersion : '',
      props: clean.props,
      log: log,
      text: message.text,
    ).toJson());
  }

  /// Keeps one line of the app's log in memory for a message that attaches it ([sendFeedback]): the last
  /// [LogTail.maxLength] characters, every absolute path cut to its file name. Never written to disk or sent
  /// otherwise.
  void addLogLine(String line) => _logTail.add(line);

  /// Records the user's answer. It is stored, so later launches keep it. In full mode `true` gives
  /// the install a new id and starts its first session, with `session_start` and `first_launch`:
  /// nothing from before the answer is sent. After an earlier `false` it is a new install the same
  /// way. `false` deletes the id with every queued event and the open session after an earlier
  /// `true`, sends nothing (no `session_end`) and stops collecting, on later launches too. In anonymous mode the answer is stored and changes nothing sent. Repeating the
  /// current answer does nothing, and so does any answer while the user has opted out ([setOptOut]).
  void setConsent(bool granted) {
    final answer = granted ? HintDotConsent.granted : HintDotConsent.denied;
    if (!_open || _state.optedOut || _state.consent == answer) {
      return;
    }
    final now = _host.clock.utcNow;
    if (_config.mode == HintDotMode.anonymous) {
      _state.consent = answer;
      _store.save(_state);
      return;
    }
    if (!granted) {
      /* Refused or withdrawn: nothing queued leaves the device, and nothing more is collected. */
      _tracker.end();
      _dropBeforeFront();
      queue.clear();
      _dispatcher.reset();
      _state = SdkState()
        ..consent = HintDotConsent.denied
        ..version = _state.version
        ..build = _state.build;
      _store.save(_state);
      _syncWatch();
      return;
    }
    /* Nothing was collected before the answer or after a "no": the install and its first session start now. */
    _state
      ..consent = HintDotConsent.granted
      ..installId = UuidV7.create(now, _host.random)
      ..anonId = null
      ..anonWeek = null
      ..firstLaunchSent = false
      ..sessionCount = 0;
    if (!_tracker.active) {
      /* In the background _begin waits for the front and saves nothing: the answer must outlive a kill. */
      _save();
    }
    _begin(now);
    _syncWatch();
  }

  /// The user's "do not count me", for an app's settings or privacy screen rather than the consent
  /// dialog: the objection anonymous mode must allow. In full mode a `false` answer to [setConsent]
  /// already stops collecting. `true` deletes the queue, the install id, the consent
  /// answer and the open session without sending a `session_end`, and stops all collection, on later
  /// launches too. `false` starts again with a new session, as on a first launch with no answer.
  /// Repeating the current choice does nothing.
  void setOptOut(bool optedOut) {
    if (!_open || _state.optedOut == optedOut) {
      return;
    }
    if (optedOut) {
      _tracker.end();
      _dropBeforeFront();
      queue.clear();
      _dispatcher.reset();
      _state = SdkState()
        ..optedOut = true
        ..version = _state.version
        ..build = _state.build;
      _store.save(_state);
      _syncWatch();
      return;
    }
    _state.optedOut = false;
    _store.save(_state);
    if (_collecting) {
      _begin(_host.clock.utcNow);
    }
    _syncWatch();
  }

  /// The app went to the background (`false`) or came back (`true`). Going away queues a
  /// `heartbeat` with `focused: false`, saves the session and the queue and sends at once, because
  /// the OS may kill a backgrounded app without a word. Coming back after 30 minutes ends the old
  /// session and starts a new one, and what waits is sent on a new connection without the rest of a pause after a
  /// request that got no answer. The first `true` after a launch in the background opens the
  /// launch's first session. Completes when that send is answered.
  Future<void> setActive(bool active) async {
    if (!_open) {
      return;
    }
    if (active && !_tracker.active) {
      _host.transport.renew();
      _dispatcher.resume();
    }
    final now = _host.clock.utcNow;
    if (!_collecting) {
      /* No session to time: only where the app is, for the session a later yes or opt-in opens. */
      _tracker.setActive(active, now);
      return;
    }
    final wasActive = _tracker.active;
    final quietSince = _tracker.setActive(active, now);
    if (quietSince != null) {
      _endSession('timeout', quietSince);
    }
    if (_waitingForFront) {
      if (active) {
        _begin(now);
        _syncWatch();
      }
      return;
    }
    _syncWatch();
    if (active && _tracker.current == null) {
      _startSession(now);
      _dispatcher.flush();
    } else if (!active && _tracker.current != null) {
      if (wasActive) {
        _queueRepeats(_tracker.current!.id, now);
        _heartbeat(false, now);
      }
      _saveSession(now);
      queue.persist();
      _dispatcher.flush();
      await _dispatcher.tick();
    } else if (active && !wasActive) {
      _heartbeat(true, now);
    }
  }

  /// The periodic tick: times the session out, saves it every [saveInterval], sends a `heartbeat`
  /// when the active session queued nothing for [heartbeatInterval], writes the queue and sends
  /// when a send is due. While nothing is collected it sends only a message held in memory ([sendFeedback]).
  /// Completes when a started send is answered.
  Future<void> tick() async {
    if (!_open) {
      return;
    }
    if (!_collecting) {
      /* Only a message held in memory (sendFeedback) may go. */
      await _dispatcher.tick(heldOnly: true);
      return;
    }
    final now = _host.clock.utcNow;
    final quietSince = _tracker.advance(now);
    if (quietSince != null) {
      _endSession('timeout', quietSince);
    }
    /* In use with no session open: the app's data was deleted on the server and its session went with it. */
    if (_tracker.active && _tracker.current == null && !_waitingForFront) {
      _startSession(now);
    }
    if (_tracker.current != null && now.difference(_lastSave) >= saveInterval) {
      _saveSession(now);
    }
    if (_tracker.current != null && now.difference(_lastRepeats) >= repeatInterval) {
      _queueRepeats(_tracker.current!.id, now);
    }
    if (_tracker.active && _tracker.current != null && now.difference(_lastEmit) >= heartbeatInterval) {
      _heartbeat(true, now);
    }
    queue.persist();
    await _dispatcher.tick();
  }

  /// Makes the next [tick] send without waiting for the interval.
  void flush() => _dispatcher.flush();

  /// The app is closing: queues `session_end` (`reason: quit`) and writes the queue. The next
  /// launch sends it: a request already on the wire finishes, no new one starts. Later calls are ignored.
  void quit() {
    if (!_started || _closed) {
      return;
    }
    _closed = true;
    _syncWatch();
    if (_tracker.current != null) {
      final now = _host.clock.utcNow;
      final quietSince = _tracker.advance(now);
      _endSession(quietSince != null ? 'timeout' : 'quit', quietSince ?? now);
    }
    queue.persist();
    _dispatcher.close();
  }

  /// A short, stable name for [apiKey]'s folder: FNV-1a, 64 bits, as hex. One folder per key, so
  /// two apps' queues never mix. Not a secret.
  static String keyHash(String apiKey) {
    var hash = 0xcbf29ce484222325;
    for (final unit in apiKey.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
  }

  /* Full mode collects nothing before the answer or after a "no". */
  bool get _collecting =>
      !_state.optedOut && !(_config.mode == HintDotMode.full && _state.consent != HintDotConsent.granted);

  void _save() {
    _store.save(_state);
  }

  bool get _open => _started && !_closed;

  /* The watch runs while the app is in front and collects. Off, it deletes its mark. */
  void _syncWatch() {
    final on = _open && _collecting && _tracker.active && !_waitingForFront;
    if (on != _watching) {
      _watching = on;
      _host.watchHangs?.call(on, _hangMark.path);
    }
  }

  /* The session the last run left open, with what the system and the freeze watch say of its end. */
  Map<String, Object?> _recoveredEndProps(SessionSnapshot left) {
    final stalled = _hangMark.stalledSince(left);
    final cause = ExitCause.of(ProcessExit.find(_host.recentExits, left), stalled: stalled != null);
    return {
      ..._sessionEndProps(left, left.lastActivity, 'recovered'),
      'cause': cause.cause,
      if (cause.anr) 'anr': true,
      if (cause.foreground case final foreground?) 'foreground': foreground,
      if (stalled != null && cause.cause == 'hang') 'stalled_at': HintDotEvent.iso(stalled),
    };
  }

  /* The launch's start, deferred while the app is in the background (see the class doc). */
  void _begin(DateTime now) {
    if (!_tracker.active) {
      _waitingForFront = true;
      return;
    }
    _waitingForFront = false;
    final left = _state.session;
    if (left != null) {
      /* Killed in the background or crashed: the session ends where it was last saved. */
      _emit('session_end', _recoveredEndProps(left), left.lastActivity, left.id, left.nextSeq, screen: '');
      _state.session = null;
    }
    _hangMark.clear();
    _startSession(now);
    final version = _state.version;
    final build = _state.build;
    if (version != null && (version != _config.appVersion || (build ?? '') != _config.appBuild)) {
      _trackLocked(
          'app_update',
          {
            'previous_version': version,
            'previous_build': build ?? '',
            'changed': version != _config.appVersion ? 'version' : 'rebuild',
          },
          now);
    }
    _state.version = _config.appVersion;
    _state.build = _config.appBuild;
    _save();
    final held = List.of(_beforeFront);
    _dropBeforeFront();
    for (final call in held) {
      call();
    }
    _dispatcher.flush();
  }

  /* A call made in the background before the first session: it runs when the app comes to the front. */
  void _holdUntilFront(void Function() call) {
    if (_beforeFront.length >= maxHeld) {
      if (!_beforeFrontWarned) {
        _log.warn('The app is in the background and $maxHeld events wait for it to open: later ones are dropped.');
        _beforeFrontWarned = true;
      }
      return;
    }
    _beforeFront.add(call);
  }

  void _dropBeforeFront() {
    _beforeFront.clear();
    _beforeFrontWarned = false;
  }

  /*
   * engaged_ms is the session's foreground time so far, counted up to now by the caller. A session whose
   * session_end never arrives (the user left and never opened the app again) has its time up to the last one.
   */
  void _heartbeat(bool focused, DateTime now) {
    final current = _tracker.current;
    if (current == null) {
      return;
    }
    _emit('heartbeat', {'focused': focused, 'engaged_ms': current.engagedMs}, now, current.id, _tracker.nextSeq());
    _dispatcher.flush();
  }

  /*
   * Queues how often each error of the session came again, for those that did since the last time: the total, so a
   * lost event is made good by the next one. It takes no number in the session and does not put the heartbeat off,
   * since the server stores it apart from the session's events and would take the session for silent.
   */
  void _queueRepeats(String sessionId, DateTime now) {
    _lastRepeats = now;
    for (final error in _errors.takeRepeats()) {
      final event = HintDotEvent(
        eventId: UuidV7.create(now, _host.random),
        name: errorRepeatEvent,
        clientTime: error.lastAt,
        installId: _state.installId,
        anonId: _anonIdFor(error.lastAt),
        sessionId: sessionId,
        seq: 0,
        appVersion: null,
        platform: null,
        errorEventId: error.eventId,
        repeats: error.repeats,
      );
      queue.append(event.toJson(), essential: false);
    }
  }

  /* Queues an event of the open session, a new one when none is. Returns its id. */
  String _trackLocked(String name, Map<String, Object?> props, DateTime now,
      {String stack = '', List<StackFrame> frames = const []}) {
    _ensureSession(now);
    final current = _tracker.current!;
    return _emit(name, props, now, current.id, _tracker.nextSeq(), stack: stack, frames: frames);
  }

  void _ensureSession(DateTime now) {
    final quietSince = _tracker.advance(now);
    if (quietSince != null) {
      _endSession('timeout', quietSince);
    }
    if (_tracker.current == null) {
      _startSession(now);
    }
  }

  void _startSession(DateTime now) {
    _tracker.begin(UuidV7.create(now, _host.random), now);
    _errors.reset();
    _lastRepeats = now;
    _freezes = 0;
    Map<String, Object?> device;
    try {
      device = Map.of(_host.deviceProps());
    } on Object catch (e) {
      _log.warn('Could not read the device properties: $e');
      device = {};
    }
    if (_state.installId != null) {
      _state.sessionCount++;
    }
    final check = EventRules.check('session_start', device);
    if (check.problem != null) {
      _log.warn(check.problem!);
    }
    final current = _tracker.current!;
    _emit('session_start', check.props ?? {}, now, current.id, _tracker.nextSeq());
    _saveSession(now);
    if (_screen.isNotEmpty) {
      /* The screen still on display opens the new session, so "where are they now" knows it. */
      _screenEngagedAt = 0;
      _emit(screenViewEvent, {}, now, current.id, _tracker.nextSeq());
    }
    /*
     * At the install's first session, or its first since the app's data was deleted (_onDataEpoch). Marked sent only
     * after the session is stored: a kill between the two sends it again in session 2, never loses it.
     */
    if (_state.installId != null && !_state.firstLaunchSent) {
      _emit('first_launch', {}, now, current.id, _tracker.nextSeq());
      _state.firstLaunchSent = true;
      _save();
    }
  }

  /*
   * The server named the app's data epoch. Another than the kept one means the app's data was deleted there, so what
   * the device keeps because the server had it goes: the session count, the first_launch mark and the open session,
   * whose session_start is gone (no session_end, it would be a row with no start). The next session starts at the next
   * tick, event or return to the front, as the install's first. The install id, consent and version stay. The first
   * epoch an install learns is only kept: whether a deletion came before cannot be told. Not collecting, nothing is
   * kept: the answer was to a message sent without consent, or came after a "no" or an opt-out.
   */
  void _onDataEpoch(int epoch) {
    if (!_open || !_collecting || _state.dataEpoch == epoch) {
      return;
    }
    if (_state.dataEpoch != null) {
      _startAgain();
    }
    _state.dataEpoch = epoch;
    _save();
  }

  /*
   * The server refused a batch made for the kept data epoch (409 DATA_EPOCH_CHANGED), as the app's data was deleted
   * there, and [refused] holds its lines. Everything queued was made for that data too, so it goes, and the install
   * starts again from the new epoch. The users' messages stay, those of the refused batch first: one may have been
   * written offline after the deletion, and the server, judging each by its time, drops the others. A batch built
   * before the new epoch was kept is refused too: its messages are queued again and nothing else changes.
   */
  void _onDataEpochChanged(int epoch, List<String> refused) {
    if (!_open || !_collecting) {
      return;
    }
    if (_state.dataEpoch == epoch) {
      for (final line in refused.where(_isMessage)) {
        queue.append(line, essential: true);
      }
      return;
    }
    _startAgain();
    queue.clearKeeping(_isMessage, refused);
    _state.dataEpoch = epoch;
    _save();
  }

  /* True for a queued line of a user's message ([FeedbackRules.eventName]). */
  static bool _isMessage(String line) {
    try {
      final parsed = jsonDecode(line);
      return parsed is Map && parsed['name'] == FeedbackRules.eventName;
    } on FormatException {
      return false;
    }
  }

  /* What the device keeps because the server had it goes, as _onDataEpoch says. */
  void _startAgain() {
    _state
      ..firstLaunchSent = false
      ..sessionCount = 0
      ..session = null;
    _tracker.end();
  }

  void _endSession(String reason, DateTime at) {
    final ended = _tracker.end();
    if (ended == null) {
      return;
    }
    _queueRepeats(ended.id, _host.clock.utcNow);
    _emit('session_end', _sessionEndProps(ended, at, reason), at, ended.id, ended.nextSeq);
    _state.session = null;
    _save();
  }

  void _saveSession(DateTime now) {
    _state.session = _tracker.current?..processId = _host.processId;
    _save();
    _lastSave = now;
  }

  String _emit(String name, Map<String, Object?> props, DateTime at, String sessionId, int seq,
      {String stack = '', List<StackFrame> frames = const [], String? screen, String log = '', String? text}) {
    final event = HintDotEvent(
      eventId: UuidV7.create(_host.clock.utcNow, _host.random),
      name: name,
      clientTime: at,
      installId: _state.installId,
      anonId: _anonIdFor(at),
      sessionId: sessionId,
      seq: seq,
      appVersion: _config.appVersion,
      appBuild: _config.appBuild,
      screenName: screen ?? _screen,
      platform: _config.platform,
      engine: _config.engine,
      engineVersion: _config.engineVersion,
      sessionNum: _state.installId != null ? _state.sessionCount : 0,
      props: props,
      stack: stack,
      frames: frames,
      log: log,
      text: text,
    );
    _lastEmit = _host.clock.utcNow;
    queue.append(event.toJson(), essential: EventQueue.isEssential(name));
    return event.eventId;
  }

  /*
   * The anonymous id for an event at `at`. Null with an install id. A new id at the start of each UTC
   * week (the period of the server's anonymisation salt), never for an older week: a session
   * recovered from last week or a clock set back keeps the current id rather than making another.
   */
  String? _anonIdFor(DateTime at) {
    if (_state.installId != null) {
      return null;
    }
    final week = anonymousWeekOf(at);
    if (_state.anonId == null || week.compareTo(_state.anonWeek ?? '') > 0) {
      _state.anonId = UuidV7.create(_host.clock.utcNow, _host.random);
      _state.anonWeek = week;
      _store.save(_state);
    }
    return _state.anonId;
  }

  /* duration_ms spans session_start to session_end. engaged_ms is the part the app was in front. */
  static Map<String, Object?> _sessionEndProps(SessionSnapshot ended, DateTime at, String reason) {
    final duration = at.difference(ended.startedAt).inMilliseconds;
    final span = duration < 0 ? 0 : duration;
    return {
      'duration_ms': span,
      'engaged_ms': ended.engagedMs < span ? ended.engagedMs : span,
      'reason': reason,
    };
  }
}
