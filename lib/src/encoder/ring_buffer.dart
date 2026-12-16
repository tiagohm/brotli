// The input ring buffer of the general encoder, ported from
// c/enc/ringbuffer.h of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:math';
import 'dart:typed_data';

/// `1 << windowBits` bytes of input, written at `position % size`.
///
/// The buffer also holds a copy of the first `tailSize` bytes after the last
/// one, so that reads may run past the end, and 7 bytes of slack for hashing.
/// In C, it also holds a copy of the last two bytes before the first one,
/// which is not used here.
final class RingBuffer {
  RingBuffer(int windowBits, int tailBits)
    : size = 1 << windowBits,
      mask = (1 << windowBits) - 1,
      tailSize = 1 << tailBits,
      totalSize = (1 << windowBits) + (1 << tailBits);

  static const _slack = 7;

  final int size;
  final int mask;
  final int tailSize;
  final int totalSize;

  /// The number of bytes allocated (besides the slack).
  var _curSize = 0;

  /// The position to write at, with bit 31 set after the first lap.
  int pos = 0;

  /// The data.
  Uint8List buffer = Uint8List(0);

  void _initBuffer(int length) {
    final data = Uint8List(length + _slack);

    if (buffer.isNotEmpty) {
      data.setRange(0, min(buffer.length, data.length), buffer);
    }

    buffer = data;
    _curSize = length;

    for (var i = 0; i < _slack; i++) {
      buffer[_curSize + i] = 0;
    }
  }

  void _writeTail(Uint8List bytes, int start, int n) {
    final maskedPos = pos & mask;

    if (maskedPos < tailSize) {
      // Fill the tail with the beginning of the data.
      final p = size + maskedPos;
      final count = min(n, tailSize - maskedPos);
      buffer.setRange(p, p + count, bytes, start);
    }
  }

  /// Pushes `bytes[start:start+n]` (`RingBufferWrite`).
  void write(Uint8List bytes, int start, int n) {
    if (pos == 0 && n < tailSize) {
      // The first write, if shorter than a block: no need for the whole
      // buffer yet.
      pos = n;
      _initBuffer(pos);
      buffer.setRange(0, n, bytes, start);
      return;
    }

    if (_curSize < totalSize) {
      // Allocate the whole buffer.
      _initBuffer(totalSize);
      // The last two bytes are zero; the first byte of the tail might be read
      // by the "best_len++" optimization when the buffer is full.
      buffer[size - 2] = 0;
      buffer[size - 1] = 0;
      buffer[size] = 241;
    }

    final maskedPos = pos & mask;

    _writeTail(bytes, start, n);

    if (maskedPos + n <= size) {
      buffer.setRange(maskedPos, maskedPos + n, bytes, start);
    } else {
      // Split into two writes: the end of the buffer, including the tail,
      // then its beginning.
      final first = min(n, totalSize - maskedPos);
      buffer.setRange(maskedPos, maskedPos + first, bytes, start);

      final rest = n - (size - maskedPos);
      buffer.setRange(0, rest, bytes, start + (size - maskedPos));
    }

    final notFirstLap = pos >= 0x80000000;
    var newPos = (pos & 0x7FFFFFFF) + (n & 0x7FFFFFFF);

    // Wrap, but keep the "not the first lap" bit (without `|`, which is
    // signed on JavaScript).
    if (notFirstLap && newPos < 0x80000000) {
      newPos += 0x80000000;
    }

    pos = newPos;
  }
}
