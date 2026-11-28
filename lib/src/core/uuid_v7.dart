import 'dart:math';

/// UUID version 7 (RFC 9562): a millisecond timestamp, then random bits, so ids sort by time.
abstract final class UuidV7 {
  /// A new id for [utcNow].
  static String create(DateTime utcNow, Random random) {
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    final millis = utcNow.millisecondsSinceEpoch;
    for (var i = 0; i < 6; i++) {
      bytes[i] = (millis >> (8 * (5 - i))) & 0xFF;
    }
    bytes[6] = (bytes[6] & 0x0F) | 0x70;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-'
        '${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  /// The time an id (or a file name that starts with one) was made at. Null when it is not one.
  static DateTime? timeOf(String uuid) {
    if (uuid.length < 13 || uuid[8] != '-') {
      return null;
    }
    final millis = int.tryParse(uuid.substring(0, 8) + uuid.substring(9, 13), radix: 16);
    return millis == null ? null : DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
  }
}
