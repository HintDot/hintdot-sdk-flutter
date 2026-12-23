import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'feedback.dart';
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
/// the oldest files losing their events first, all but the essential ones ([isEssential]). Nothing is written before the first event. File I/O is
/// synchronous and small (appends of a few lines), so the queue is used from one isolate only.
///
/// A file that cannot be deleted stays on disk and in the queue's view of it, so a reopened queue
/// sees what this one saw. A batch the queue is done with (sent, dropped) is never returned again: a
/// `.done` marker beside it says so after a restart, and the deletion is retried later. A copy (a
/// kept batch, a split half) whose original is still on disk is never sent: the original is.
final class EventQueue {
  /// A queue in [directory], created on the first write. Tests pass a [deleteFile] that fails for
  /// chosen files, as a file another process holds open.
  EventQueue(this._directory, this._clock, this._log, this._random,
      {int maxBytes = defaultMaxBytes, void Function(File file)? deleteFile})
      : _maxBytes = maxBytes,
        _deleteFile = deleteFile ?? _deleteIfThere;

  /// Events per file: the most the server accepts in one batch.
  static const maxEventsPerFile = 100;

  /// The size cap of the folder, 10 MB.
  static const defaultMaxBytes = 10 * 1024 * 1024;

  /// Files older than this are dropped. The server rejects events older than 31 days.
  static const maxAge = Duration(days: 30);

  static const _currentName = 'current.ndjson';
  static const _extension = '.ndjson';

  /* Marks a batch that holds only essential events after the size cap made room from it. */
  static const _keptSuffix = '-k';

  /* Beside a batch the queue is done with but could not delete: it is never sent again. */
  static const _doneExtension = '.done';

  final String _directory;
  final HintDotClock _clock;
  final HintDotLog _log;
  final Random _random;
  final int _maxBytes;
  final void Function(File file) _deleteFile;
  final List<String> _pending = [];
  int _pendingBytes = 0;

  /* Batches the queue is done with whose file is still on disk. */
  final Set<String> _done = {};

  List<_Sealed>? _sealedFiles;
  int _currentLines = 0;
  int _currentBytes = 0;
  bool _currentEndsCleanly = true;

  /// True for the events the size cap never drops (`session_start`, `session_end` and a user's `feedback`):
  /// retention and session length are built from them, a message is what the user chose to send, and they are a few
  /// small lines a session.
  static bool isEssential(String? name) =>
      name == 'session_start' || name == 'session_end' || name == FeedbackRules.eventName;

  /// Queues one event line. When the folder would grow past the size cap, the oldest sealed batches
  /// lose their other events first, keeping the essential ones ([isEssential]). An [essential]
  /// event never makes room. Either is always queued: past the cap when only essential events and
  /// the batch being filled are left.
  void append(String json, {required bool essential}) {
    final sealed = _load();
    final size = utf8.encode(json).length + 1;
    if (!essential) {
      _makeRoom(sealed, size);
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
    final name = '${UuidV7.create(_sealTime(sealed), _random)}$_extension';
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
  /// readable line are deleted on the way. Also null, keeping the file, when the oldest one cannot
  /// be read: the next attempt tries it again. Files the queue is done with but could not delete
  /// are deleted on the way when they can be.
  QueuedFile? oldest() {
    final sealed = _load();
    _sweep(sealed);
    for (;;) {
      final file = sealed.where((f) => _isLive(sealed, f.name)).firstOrNull;
      if (file == null) {
        return null;
      }
      final name = file.name;
      final made = UuidV7.timeOf(name);
      if (made != null && _clock.utcNow.difference(made) > maxAge) {
        _log.warn('Dropped queued events older than ${maxAge.inDays} days ($name).');
        _retire(sealed, name);
        continue;
      }
      final lines = _readLines(name);
      if (lines == null) {
        return null;
      }
      if (lines.isEmpty) {
        _retire(sealed, name);
        continue;
      }
      return QueuedFile(name, lines);
    }
  }

  /// Deletes a sent or rejected batch. One already gone is ignored. One that cannot be deleted is
  /// never returned again, also after a restart unless its marker cannot be written either. Its
  /// deletion is retried by [oldest].
  void delete(QueuedFile file) {
    _retire(_load(), file.name);
  }

  /// Replaces a batch the server found too large with its two halves, in the same place of the
  /// order. [SplitOutcome.singleEvent], leaving the file, when it holds a single event.
  /// [SplitOutcome.failed], leaving the file and no half to be sent beside it, when a half could not
  /// be written or the file could not be deleted.
  SplitOutcome split(QueuedFile file) {
    final sealed = _load();
    if (file.lines.length < 2) {
      return SplitOutcome.singleEvent;
    }
    if (!_deleteCopies(sealed, file.name)) {
      return SplitOutcome.failed;
    }
    final stem = _stem(file.name);
    final half = file.lines.length ~/ 2;
    /* Both halves are written before the original goes: a kill in between leaves the original the one copy. */
    final firstName = '$stem-a$_extension';
    final secondName = '$stem-b$_extension';
    if (!_tryAddSealed(sealed, firstName, file.lines.sublist(0, half))) {
      return SplitOutcome.failed;
    }
    if (!_tryAddSealed(sealed, secondName, file.lines.sublist(half))) {
      /* The original stays the one copy: a first half beside it would be sent twice. */
      _deleteName(sealed, firstName);
      return SplitOutcome.failed;
    }
    if (!_deleteName(sealed, file.name)) {
      /* The original stays the one copy. A half left on disk is not sent while the original is there. */
      _deleteName(sealed, firstName);
      _deleteName(sealed, secondName);
      return SplitOutcome.failed;
    }
    return SplitOutcome.split;
  }

  /// Deletes every queued event, buffered or on disk: the user said no. A file that cannot be
  /// deleted is never sent: a batch is marked done, the batch being filled is emptied.
  void clear() {
    _pending.clear();
    _pendingBytes = 0;
    final sealed = _load();
    _currentLines = 0;
    _currentBytes = 0;
    _currentEndsCleanly = true;
    final current = File(_path(_currentName));
    if (current.existsSync() && !_tryDelete(current)) {
      _emptyCurrent(current);
    }
    for (final file in sealed.toList()) {
      _retire(sealed, file.name);
    }
  }

  /// Deletes every queued event as [clear] does, then queues again, in their order, the lines [keep] accepts: first
  /// those of [older] (lines already taken out of the queue, older than all it holds, as a refused batch), then the
  /// queue's own. A batch that cannot be read loses its lines with it.
  void clearKeeping(bool Function(String line) keep, Iterable<String> older) {
    final sealed = _load();
    final kept = [
      ...older.where(keep),
      for (final file in sealed)
        if (_isLive(sealed, file.name)) ...?_readLines(file.name)?.where(keep),
      if (_currentLines > 0) ...?_readLines(_currentName)?.where(keep),
      ..._pending.where(keep),
    ];
    clear();
    for (final line in kept) {
      append(line, essential: true);
    }
  }

  /// True when a sealed batch waits to be sent. Does not read the files.
  bool hasSealed() {
    final sealed = _load();
    return sealed.any((file) => _isLive(sealed, file.name));
  }

  /// The number of events queued to be sent, buffered ones included. Reads the folder.
  int count() {
    final sealed = _load();
    var count = _currentLines + _pending.length;
    for (final file in sealed) {
      if (_isLive(sealed, file.name)) {
        count += _readLines(file.name)?.length ?? 0;
      }
    }
    return count;
  }

  String _path(String name) => '$_directory${Platform.pathSeparator}$name';

  /*
   * The time a new batch is named by: a millisecond after the newest waiting batch at the earliest. Two UUIDs of
   * one millisecond sort at random, and a burst of events can seal many batches in one, so the folder would no
   * longer sort by age: the size cap would drop a random batch and the sending would mix the order.
   */
  DateTime _sealTime(List<_Sealed> sealed) {
    final now = _clock.utcNow;
    final newest = sealed.isEmpty ? null : UuidV7.timeOf(sealed.last.name);
    if (newest == null) {
      return now;
    }
    /* Names hold whole milliseconds: a later microsecond of the newest one's millisecond is still that millisecond. */
    final next = newest.add(const Duration(milliseconds: 1));
    return now.isBefore(next) ? next : now;
  }

  /*
   * Drops the other events of the oldest batches until `size` more bytes fit. A batch keeps its essential lines
   * under its name plus _keptSuffix, so it sorts where it was and is not read again. Stops when only kept batches
   * are left: the next sealed batch of other events makes room again. Stops too, leaving the batch whole, when it
   * cannot be read, its kept lines cannot be written or it cannot be deleted. Only the batches to be sent count.
   */
  void _makeRoom(List<_Sealed> sealed, int size) {
    while (_totalBytes(sealed) + size > _maxBytes) {
      final oldest = sealed
          .where((file) => _isLive(sealed, file.name) && !file.name.endsWith('$_keptSuffix$_extension'))
          .firstOrNull;
      if (oldest == null) {
        return;
      }
      final lines = _readLines(oldest.name);
      if (lines == null) {
        return;
      }
      final kept = lines.where(_isEssentialLine).toList();
      if (kept.isEmpty) {
        _log.warn('The event queue is full (${_maxBytes ~/ 1024} KB): dropped its oldest batch ${oldest.name}.');
        _retire(sealed, oldest.name);
        continue;
      }
      if (!_deleteCopies(sealed, oldest.name)) {
        return;
      }
      /* The kept lines are written before the batch goes: a kill in between leaves the batch the one copy. */
      final keptName = '${_stem(oldest.name)}$_keptSuffix$_extension';
      if (!_tryAddSealed(sealed, keptName, kept)) {
        return;
      }
      if (!_deleteName(sealed, oldest.name)) {
        /* The batch stays the one copy. A kept copy left on disk is not sent while the batch is there. */
        _deleteName(sealed, keptName);
        return;
      }
      if (kept.length < lines.length) {
        _log.warn('The event queue is full (${_maxBytes ~/ 1024} KB): dropped ${lines.length - kept.length} '
            'event(s) of its oldest batch ${oldest.name}, kept its session starts and ends.');
      }
    }
  }

  static bool _isEssentialLine(String line) {
    final event = jsonDecode(line);
    return event is Map && isEssential(event['name'] as String?);
  }

  int _totalBytes(List<_Sealed> sealed) => sealed.fold(
      _currentBytes + _pendingBytes, (sum, file) => _isLive(sealed, file.name) ? sum + file.bytes : sum);

  /* The batch's readable lines. Null when the file cannot be read, which is not an empty batch. */
  List<String>? _readLines(String name) {
    List<String> raw;
    try {
      raw = File(_path(name)).readAsLinesSync();
    } on FileSystemException catch (e) {
      if (FileSystemEntity.typeSync(_path(name)) == FileSystemEntityType.notFound) {
        return [];
      }
      _log.warn('Could not read queued batch $name, keeping it: ${e.message}');
      return null;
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

  /* Writes a batch of its own. False, leaving no file of that name, when it cannot be written. */
  bool _tryAddSealed(List<_Sealed> sealed, String name, List<String> lines) {
    final text = '${lines.join('\n')}\n';
    final file = File(_path(name));
    try {
      file.writeAsStringSync(text, flush: true);
    } on FileSystemException catch (e) {
      _log.warn('Could not write queued batch $name, keeping the original: ${e.message}');
      _tryDelete(file);
      return false;
    }
    _insert(sealed, _Sealed(name, utf8.encode(text).length));
    return true;
  }

  static void _insert(List<_Sealed> sealed, _Sealed file) {
    sealed.removeWhere((f) => f.name == file.name);
    var at = 0;
    while (at < sealed.length && sealed[at].name.compareTo(file.name) < 0) {
      at++;
    }
    sealed.insert(at, file);
  }

  static String _stem(String name) => name.substring(0, name.length - _extension.length);

  /* True when the batch is to be sent: the queue is not done with it and it is no copy of a batch on disk. */
  bool _isLive(List<_Sealed> sealed, String name) => !_done.contains(name) && !_hasOriginal(sealed, name);

  /*
   * True for a kept copy or a split half whose original (or the original's original) is still indexed. Only a
   * failed deletion, or a kill between writing the copy and deleting the original, leaves both.
   */
  static bool _hasOriginal(List<_Sealed> sealed, String name) {
    for (var parent = _parentOf(name); parent != null; parent = _parentOf(parent)) {
      if (_isIndexed(sealed, parent)) {
        return true;
      }
    }
    return false;
  }

  /* The batch a kept copy or a split half was made from, or null for a sealed batch. */
  static String? _parentOf(String name) {
    final stem = _stem(name);
    if (stem.length < 3 || stem[stem.length - 2] != '-') {
      return null;
    }
    final suffix = stem[stem.length - 1];
    return suffix == 'a' || suffix == 'b' || suffix == _keptSuffix[1]
        ? '${stem.substring(0, stem.length - 2)}$_extension'
        : null;
  }

  static bool _isCopyOf(String name, String original) {
    for (var parent = _parentOf(name); parent != null; parent = _parentOf(parent)) {
      if (parent == original) {
        return true;
      }
    }
    return false;
  }

  static bool _isIndexed(List<_Sealed> sealed, String name) => sealed.any((file) => file.name == name);

  /*
   * Deletes the copies made from a batch that were left on disk, so that new copies can take their names and none
   * comes alive when the batch goes. False when one cannot be deleted.
   */
  bool _deleteCopies(List<_Sealed> sealed, String name) {
    /* The deepest copies first: a copy of a copy never outlives the copy it was made from. */
    final copies = sealed.where((file) => _isCopyOf(file.name, name)).toList()
      ..sort((a, b) => b.name.length.compareTo(a.name.length));
    for (final copy in copies) {
      if (!_deleteName(sealed, copy.name)) {
        return false;
      }
    }
    return true;
  }

  /*
   * Done with a batch: sent, dropped or cleared. Deletes it with the copies left beside it, or, when that fails,
   * keeps it out of sending under a marker that a restart reads, and _sweep tries again.
   */
  void _retire(List<_Sealed> sealed, String name) {
    if (_deleteCopies(sealed, name) && _deleteName(sealed, name)) {
      return;
    }
    if (_done.add(name)) {
      _writeDoneMarker(name);
    }
  }

  /* Deletes the files the queue is done with, and the copies whose original is still there. */
  void _sweep(List<_Sealed> sealed) {
    for (final file in sealed.toList()) {
      if (_isIndexed(sealed, file.name) && (_done.contains(file.name) || _hasOriginal(sealed, file.name))) {
        if (_deleteCopies(sealed, file.name)) {
          _deleteName(sealed, file.name);
        }
      }
    }
  }

  /* Deletes a batch and its marker. False, keeping it indexed, when the batch file cannot be deleted. */
  bool _deleteName(List<_Sealed> sealed, String name) {
    if (!_tryDelete(File(_path(name)))) {
      return false;
    }
    sealed.removeWhere((file) => file.name == name);
    if (_done.remove(name)) {
      _tryDelete(_doneMarker(name));
    }
    return true;
  }

  File _doneMarker(String name) => File(_path('${_stem(name)}$_doneExtension'));

  void _writeDoneMarker(String name) {
    try {
      _doneMarker(name).writeAsStringSync('', flush: true);
    } on FileSystemException catch (e) {
      _log.warn('Could not mark queued batch $name done, it will be sent again after a restart: ${e.message}');
    }
  }

  /* The batch being filled could not be deleted: empty it so that its events are not sent. */
  void _emptyCurrent(File current) {
    try {
      current.writeAsStringSync('', flush: true);
    } on FileSystemException catch (e) {
      _log.warn('Could not empty $_currentName, its events stay queued: ${e.message}');
      try {
        _loadCurrent(current);
      } on FileSystemException {
        /* Unreadable too: the next event starts a fresh line, and the read skips what it cannot parse. */
        _currentEndsCleanly = false;
      }
    }
  }

  /* False when the file is still there. A file already gone counts as deleted. */
  bool _tryDelete(File file) {
    try {
      _deleteFile(file);
      return true;
    } on FileSystemException catch (e) {
      _log.warn('Could not delete ${file.path}: ${e.message}');
      return false;
    }
  }

  static void _deleteIfThere(File file) {
    if (file.existsSync()) {
      file.deleteSync();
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
    final markers = <File>[];
    for (final entity in dir.listSync()) {
      if (entity is! File) {
        continue;
      }
      if (entity.path.endsWith(_doneExtension)) {
        markers.add(entity);
        continue;
      }
      if (!entity.path.endsWith(_extension)) {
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
    for (final marker in markers) {
      final markerName = marker.uri.pathSegments.last;
      final name = '${markerName.substring(0, markerName.length - _doneExtension.length)}$_extension';
      if (_isIndexed(sealed, name)) {
        _done.add(name);
      } else {
        _tryDelete(marker);
      }
    }
    _sweep(sealed);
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

/// What [EventQueue.split] did with a batch.
enum SplitOutcome {
  /// The batch was replaced with its two halves.
  split,

  /// The batch holds one event and cannot be split. It was left as it is.
  singleEvent,

  /// A half could not be written. The batch was left as it is, with no half beside it.
  failed,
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
