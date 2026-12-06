/// Incremental CRC-32 (IEEE 802.3) used for download integrity tracking.
///
/// Feeding data in pieces produces the same result as hashing it at once:
/// `crc32Update(crc32Update(0, a), b) == crc32Update(0, a + b)`.
///
/// Slicing-by-8: eight bytes per step through eight lookup tables, about
/// four times faster than the classic one-byte loop (this runs on every
/// downloaded byte when `verifyOnResume` is on, and again when resuming).
library;

import 'dart:typed_data';

final Uint32List _tables = _buildTables();

Uint32List _buildTables() {
  final t = Uint32List(8 * 256);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var j = 0; j < 8; j++) {
      c = (c & 1) == 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    }
    t[i] = c;
  }
  for (var k = 1; k < 8; k++) {
    for (var i = 0; i < 256; i++) {
      final prev = t[(k - 1) * 256 + i];
      t[k * 256 + i] = (prev >>> 8) ^ t[prev & 0xFF];
    }
  }
  return t;
}

/// Folds [bytes] into a running CRC-32. Start with `crc = 0`.
int crc32Update(int crc, List<int> bytes) {
  final t = _tables;
  var c = crc ^ 0xFFFFFFFF;
  final n = bytes.length;
  var i = 0;
  if (bytes is Uint8List) {
    final b = bytes;
    while (i + 8 <= n) {
      final a =
          c ^ (b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24));
      c = t[1792 + (a & 0xFF)] ^
          t[1536 + ((a >>> 8) & 0xFF)] ^
          t[1280 + ((a >>> 16) & 0xFF)] ^
          t[1024 + (a >>> 24)] ^
          t[768 + b[i + 4]] ^
          t[512 + b[i + 5]] ^
          t[256 + b[i + 6]] ^
          t[b[i + 7]];
      i += 8;
    }
  }
  for (; i < n; i++) {
    c = t[(c ^ bytes[i]) & 0xFF] ^ (c >>> 8);
  }
  return c ^ 0xFFFFFFFF;
}
