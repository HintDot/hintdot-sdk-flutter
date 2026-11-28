import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'host.dart';
import 'uuid_v7.dart';

/// The events waiting to be sent, kept on disk so that offline use survives a kill, a crash and
/// days without a connection (the same queue as the Unity SDK's `EventQueue`).
///
/// One file is one batch: `current.ndjson` collects events, one JSON object per line, and is sealed
/// under a UUID v7 name (so the folder sorts by age) when it reaches [maxEventsPerFile] or at a
/// send attempt. A sealed file is sent as often as needed with the same lines. The server drops the
/// repeats by `event_id`.
///
/// [append] only buffers in memory. [persist] writes the buffer, and every other operation persists
/// first. A line torn by a kill is skipped on read. The folder is capped by [maxAge] and by a size,
/// the oldest files dropped first. Nothing is written before the first event. File I/O is
/// synchronous and small (appends of a few lines), so the queue is used from one isolate only.
final class EventQueue {
  /// A queue in [directory], created on the first write.
  EventQueue(this._directory, this._clock, this._log, this._random, {int maxBytes = defaultMaxBytes})
      : _maxBytes = maxBytes;

  /// Events per file: the most the server accepts in one batch.
  static const maxEventsPerFile = 100;

  /// The size cap of the folder, 10 MB.
  static const defaultMaxBytes = 10 * 1024 * 1024;

  /// Files older than this are dropped. The server rejects events older than 31 days.
  static const maxAge = Duration(days: 30);

  static const _currentName = 'current.ndjson';
  static const _extension = '.ndjson';

  final String _directory;
  final HintDotClock _clock;
  final HintDotLog _log;
  final Random _random;
  final int _maxBytes;
  final List<String> _pending = [];
  int _pendingBytes = 0;

  List<_Sealed>? _sealedFiles;
  int _currentLines = 0;
  int _currentBytes = 0;
  bool _currentEndsCleanly = true;

  /// Queues one event line. When the folder would grow past the size cap the oldest sealed files
  /// are dropped first, unless [essential] (`session_start` and `session_end`, which retention and
  /// session length are built from).
  void append(String json, {required bool essential}) {
    final sealed = _load();
    final size = utf8.encode(json).length + 1;
    if (!essential) {
      while (sealed.isNotEmpty && _totalBytes(sealed) + size > _maxBytes) {
        final oldest = sealed.first.name;
        _log.warn('The event queue is full (${_maxBytes ~/ 1024} KB): dropped its oldest batch $oldest.');
        _deleteName(oldest);
      }
    }
    _pending.add(json);
    _pendingBytes += size;
    if (_currentLines + _pending.length >= maxEventsPerFile) {
      seal();
    }
  }

  /// Writes the buffered lines to `current.ndjson`. On an I/O error they stay buffered.
  void persist() {
    if (_pending.isEmpty) {
      return;
    }
    _load();
    final text = StringBuffer();
    if (!_currentEndsCleanly) {
      text.write('\n');
    }
    for (final line in _pending) {
      text
        ..write(line)
        ..write('\n');
    }
    try {
      Directory(_directory).createSync(recursive: true);
      File(_path(_currentName)).writeAsStringSync(text.toString(), mode: FileMode.append, flush: true);
    } on FileSystemException catch (e) {
      _log.warn('Could not write queued events, keeping them in memory: ${e.message}');
      return;
    }
    _currentEndsCleanly = true;
    _currentLines += _pending.length;
    _currentBytes += _pendingBytes;
    _pending.clear();
    _pendingBytes = 0;
  }

  /// Closes `current.ndjson` as a batch of its own, if it holds any event.
  void seal() {
    final sealed = _load();
    persist();
    if (_currentLines == 0) {
      return;
    }
    final name = '${UuidV7.create(_clock.utcNow, _random)}$_extension';
    try {
      File(_path(_currentName)).renameSync(_path(name));
    } on FileSystemException catch (e) {
      _log.warn('Could not close a batch of queued events: ${e.message}');
      return;
    }
    _insert(sealed, _Sealed(name, _currentBytes));
    _currentLines = 0;
    _currentBytes = 0;
  }

  /// The oldest sealed batch, or null when none waits. Files past [maxAge] and files with no
  /// readable line are deleted on the way.
  QueuedFile? oldest() {
    final sealed = _load();
    while (sealed.isNotEmpty) {
      final file = sealed.first;
      final made = UuidV7.timeOf(file.name);
      if (made != null && _clock.utcNow.difference(made) > maxAge) {
        _log.warn('Dropped queued events older than ${maxAge.inDays} days (${file.name}).');
        _deleteName(file.name);
        continue;
      }
      final lines = _readLines(file.name);
      if (lines.isEmpty) {
        _deleteName(file.name);
        continue;
      }
      return QueuedFile(file.name, lines);
    }
    return null;
  }

  /// Deletes a sent or rejected batch. One already gone is ignored.
  void delete(QueuedFile file) {
    _load();
    _deleteName(file.name);
  }

  /// Replaces a batch the server found too large with its two halves, in the same place of the
  /// order. Returns false, leaving the file, when it holds a single event.
  bool split(QueuedFile file) {
    final sealed = _load();
    if (file.lines.length < 2) {
      return false;
    }
    final stem = file.name.substring(0, file.name.length - _extension.length);
    final half = file.lines.length ~/ 2;
    /* Both halves are written before the original goes: a kill in between resends, never loses. */
    _addSealed(sealed, '$stem-a$_extension', file.lines.sublist(0, half));
    _addSealed(sealed, '$stem-b$_extension', file.lines.sublist(half));
    _deleteName(file.name);
    return true;
  }

  /// Deletes every queued event, buffered or on disk: the user said no.
  void clear() {
    _pending.clear();
    _pendingBytes = 0;
    final dir = Directory(_directory);
    if (dir.existsSync()) {
      for (final entity in dir.listSync()) {
        if (entity is File && entity.path.endsWith(_extension)) {
          _tryDelete(entity);
        }
      }
    }
    _sealedFiles = [];
    _currentLines = 0;
    _currentBytes = 0;
    _currentEndsCleanly = true;
  }

  /// True when a sealed batch waits. Does not read the files.
  bool hasSealed() => _load().isNotEmpty;

  /// The number of events queued, buffered ones included. Reads the folder.
  int count() {
    final sealed = _load();
    var count = _currentLines + _pending.length;
    for (final file in sealed) {
      count += _readLines(file.name).length;
    }
    return count;
  }

  String _path(String name) => '$_directory${Platform.pathSeparator}$name';

  int _totalBytes(List<_Sealed> sealed) =>
      sealed.fold(_currentBytes + _pendingBytes, (sum, file) => sum + file.bytes);

  List<String> _readLines(String name) {
    List<String> raw;
    try {
      raw = File(_path(name)).readAsLinesSync();
    } on FileSystemException {
      return [];
    }
    final lines = <String>[];
    var torn = 0;
    for (final line in raw) {
      if (line.isEmpty) {
        continue;
      }
      if (!_isObject(line)) {
        torn++;
        continue;
      }
      lines.add(line);
    }
    if (torn > 0) {
      _log.warn('Skipped $torn unreadable line(s) in queued batch $name.');
    }
    return lines;
  }

  static bool _isObject(String line) {
    try {
      return jsonDecode(line) is Map;
    } on FormatException {
      return false;
    }
  }

  void _addSealed(List<_Sealed> sealed, String name, List<String> lines) {
    final text = '${lines.join('\n')}\n';
    File(_path(name)).writeAsStringSync(text, flush: true);
    _insert(sealed, _Sealed(name, utf8.encode(text).length));
  }

  static void _insert(List<_Sealed> sealed, _Sealed file) {
    var at = 0;
    while (at < sealed.length && sealed[at].name.compareTo(file.name) < 0) {
      at++;
    }
    sealed.insert(at, file);
  }

  void _deleteName(String name) {
    _tryDelete(File(_path(name)));
    _sealedFiles?.removeWhere((file) => file.name == name);
  }

  void _tryDelete(File file) {
    try {
      if (file.existsSync()) {
        file.deleteSync();
      }
    } on FileSystemException catch (e) {
      _log.warn('Could not delete ${file.path}: ${e.message}');
    }
  }

  List<_Sealed> _load() {
    final loaded = _sealedFiles;
    if (loaded != null) {
      return loaded;
    }
    final sealed = <_Sealed>[];
    _sealedFiles = sealed;
    _currentEndsCleanly = true;
    final dir = Directory(_directory);
    if (!dir.existsSync()) {
      return sealed;
    }
    for (final entity in dir.listSync()) {
      if (entity is! File || !entity.path.endsWith(_extension)) {
        continue;
      }
      final name = entity.uri.pathSegments.last;
      if (name == _currentName) {
        _loadCurrent(entity);
      } else {
        sealed.add(_Sealed(name, entity.lengthSync()));
      }
    }
    sealed.sort((a, b) => a.name.compareTo(b.name));
    return sealed;
  }

  void _loadCurrent(File file) {
    final content = file.readAsBytesSync();
    _currentBytes = content.length;
    _currentEndsCleanly = content.isEmpty || content.last == 0x0A;
    final lines = content.where((b) => b == 0x0A).length;
    /* A torn last line counts too: it takes a slot of the batch, and the read skips it. */
    _currentLines = _currentEndsCleanly ? lines : lines + 1;
  }
}

final class _Sealed {
  _Sealed(this.name, this.bytes);

  final String name;
  final int bytes;
}

/// A sealed batch read for sending.
final class QueuedFile {
  /// A batch read from [name].
  QueuedFile(this.name, this.lines);

  /// The file name inside the queue folder.
  final String name;

  /// The readable event lines, in the order they were queued. Never empty.
  final List<String> lines;
}
