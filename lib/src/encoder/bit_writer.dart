// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'hash.dart';

/// Writes bits to a byte buffer, least significant bit first, as
/// `BrotliWriteBits` of the reference C encoder.
///
/// As in C, the bytes after the current one hold no data: each write clears
/// the bytes it moves into, so a position can be moved back ([rewind]) and
/// written again.
final class BitWriter {
  BitWriter(this.buffer, [this.position = 0]) : _view = wideView(buffer);

  /// The output. It must have room for everything written, plus 8 bytes.
  final Uint8List buffer;

  /// [wideView] of [buffer], to write 8 bytes at once.
  final ByteData _view;

  /// The number of bits written.
  int position;

  /// Writes the [count] low bits of [bits], which must be less than
  /// `1 << count`, with [count] at most 48.
  void writeBits(int count, int bits) {
    // The paths below differ for bits past `count`: one writes them, the
    // other doesn't when `count` is 0.
    assert(count >= 0 && count <= 48 && bits >= 0 && bits < _powerOfTwo(count), '$bits does not fit in $count bits');

    if (hasWideLoads) {
      // As `BrotliWriteBits` in C: the bits go after those of the current
      // byte, and the 7 bytes after it are written too, which clears them.
      final index = position >> 3;
      final offset = position & 7;

      _view.setUint64(index, (offset == 0 ? 0 : buffer[index]) | (bits << offset), Endian.little);
      position += count;
      return;
    }

    if (count == 0) {
      return;
    }

    // At most 24 bits at once, so that shifting them into the current byte
    // fits in 31 bits, as JavaScript bitwise operators require.
    while (count > 24) {
      _write(24, bits & 0xFFFFFF);
      bits = bits ~/ 0x1000000;
      count -= 24;
    }

    _write(count, bits);
  }

  /// [writeBits] of [bits1], then of [bits2]: at once where a write takes
  /// that many bits, with [count1] + [count2] at most 48.
  void writeBits2(int count1, int bits1, int count2, int bits2) {
    if (hasWideLoads) {
      writeBits(count1 + count2, bits1 | (bits2 << count1));
    } else {
      writeBits(count1, bits1);
      writeBits(count2, bits2);
    }
  }

  void _write(int count, int bits) {
    final index = position >> 3;
    final offset = position & 7;
    // A byte that is entered for the first time holds no data yet.
    final value = (offset == 0 ? 0 : buffer[index]) | (bits << offset);

    // At most 31 bits: as `BrotliWriteBits` in C, the following bytes are
    // written too, which clears them.
    buffer
      ..[index] = value
      ..[index + 1] = value >> 8
      ..[index + 2] = value >> 16
      ..[index + 3] = value >> 24;
    position += count;
  }

  /// Moves back to [newPosition], dropping what was written after it.
  void rewind(int newPosition) {
    final offset = newPosition & 7;
    buffer[newPosition >> 3] &= (1 << offset) - 1;
    position = newPosition;
  }

  /// Rewrites [count] bits (at most 24) at [bitPosition], before the current
  /// position, keeping the bits around them (`UpdateBits` in C).
  void updateBits(int count, int bits, int bitPosition) {
    while (count > 0) {
      final index = bitPosition >> 3;
      final unchanged = bitPosition & 7;
      final changed = count < 8 - unchanged ? count : 8 - unchanged;
      final total = unchanged + changed;
      final mask = ~((1 << total) - 1) | ((1 << unchanged) - 1);
      final kept = buffer[index] & mask;
      final value = bits & ((1 << changed) - 1);

      buffer[index] = (value << unchanged) | kept;
      count -= changed;
      bits >>= changed;
      bitPosition += changed;
    }
  }

  /// Pads with zeros to the next byte boundary.
  void alignToByte() {
    position = (position + 7) & ~7;
  }

  /// Appends `data[start:end]` at the current position, which must be at a
  /// byte boundary.
  void writeBytes(Uint8List data, int start, int end) {
    final index = position >> 3;

    buffer.setRange(index, index + end - start, data, start);
    position += (end - start) << 3;
    // As in C, the byte after the copy is cleared.
    buffer[position >> 3] = 0;
  }

  /// The byte holding the bits written after the last full byte, or 0.
  int get partialByte => (position & 7) == 0 ? 0 : buffer[position >> 3];
}

/// 2^[exponent], up to 2^48, without shifting past 31 bits, for JavaScript.
int _powerOfTwo(int exponent) => exponent < 24 ? 1 << exponent : (1 << 24) * (1 << (exponent - 24));
