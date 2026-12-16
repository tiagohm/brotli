// ignore_for_file: public_member_api_docs

import 'dart:math';
import 'dart:typed_data';

/// The compressed input of a decoder.
///
/// It's either the whole input, given at once and already [closed], or a
/// stream of chunks [add]ed while decoding. Positions are absolute offsets in
/// the compressed stream.
final class InputStream {
  /// An input holding all of [data], which is read in place.
  InputStream(List<int> data) : _data = data, _end = data.length, closed = true;

  /// An input that grows as chunks are [add]ed, until it is [closed].
  InputStream.streaming() : _data = Uint8List(0), _end = 0, closed = false;

  List<int> _data;

  /// Absolute position of `_data[0]`.
  var _base = 0;

  /// Number of bytes of [_data] that hold input.
  int _end;

  /// Index in [_data] of the next byte to read.
  var _index = 0;

  /// Whether no more chunks will be [add]ed.
  bool closed;

  /// Absolute position of the first byte that must be kept, because the
  /// decoder may come back to it. Bytes before it are dropped as chunks are
  /// [add]ed.
  int keepFrom = 0;

  /// Absolute position of the next byte to read.
  int get position => _base + _index;

  set position(int value) {
    assert(value >= keepFrom && value <= _base + _end);
    _index = value - _base;
  }

  /// Number of bytes available to [read].
  int get pending => _end - _index;

  /// Number of input bytes held in memory.
  int get retained => _end;

  /// Copies up to [length] bytes into [dst] at [offset], and returns how many
  /// were copied, which is 0 if none is available.
  int read(Int8List dst, int offset, int length) {
    final count = min(length, _end - _index);

    if (count <= 0) {
      return 0;
    }

    dst.setRange(offset, offset + count, _data, _index);
    _index += count;

    return count;
  }

  /// Appends `chunk[start:end]` to the input.
  void add(List<int> chunk, int start, int end) {
    final length = end - start;

    if (length == 0) {
      return;
    }

    if (_end + length > _data.length) {
      // Drop the bytes that are no longer needed, then grow if needed.
      final drop = keepFrom - _base;
      final kept = _end - drop;
      final needed = kept + length;
      final data = needed <= _data.length
          ? _data
          : Uint8List(max(needed, 2 * _data.length));

      data.setRange(0, kept, _data, drop);
      _data = data;
      _base += drop;
      _index -= drop;
      _end = kept;
    }

    _data.setRange(_end, _end + length, chunk, start);
    _end += length;
  }
}
