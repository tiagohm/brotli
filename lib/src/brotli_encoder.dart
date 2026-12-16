import 'dart:convert';
import 'dart:typed_data';

import 'encoder/encode.dart';

/// A [Converter] that compresses data with
/// [Brotli](https://www.rfc-editor.org/rfc/rfc7932).
///
/// ```dart
/// final compressed = const BrotliEncoder().convert(utf8.encode(text));
///
/// // Or compress a stream:
/// await File('data.txt')
///     .openRead()
///     .transform(const BrotliEncoder())
///     .pipe(File('data.txt.br').openWrite());
/// ```
///
/// The [quality] levels from 0 to 9 are supported for now. The output is the
/// same as the one of the reference C encoder, `libbrotlienc`, with the same
/// parameters.
final class BrotliEncoder extends Converter<List<int>, List<int>> {
  /// Creates a Brotli encoder.
  ///
  /// See [quality] and [windowBits].
  const BrotliEncoder({this.quality = defaultQuality, this.windowBits = defaultWindowBits});

  /// The lowest [quality] level.
  static const minQuality = 0;

  /// The highest [quality] level supported.
  static const maxQuality = 9;

  /// The default [quality] level.
  static const defaultQuality = 1;

  /// The smallest [windowBits].
  static const minWindowBits = 10;

  /// The largest [windowBits].
  static const maxWindowBits = 24;

  /// The default [windowBits], as in the reference encoder.
  static const defaultWindowBits = 22;

  /// The compression level: higher levels compress better, but more slowly.
  ///
  /// Brotli defines levels from 0 to 11, but only 0 to 9 are supported for
  /// now. Levels 0 and 1 compress each block on its own, in one or two passes.
  /// From level 2, references reach back across the whole window, and each
  /// level searches further for them; from level 4, the data is split into
  /// blocks with codes of their own, and from level 5 literals are coded by
  /// context.
  final int quality;

  /// The base-2 logarithm of the window size, from [minWindowBits] to
  /// [maxWindowBits].
  ///
  /// The input is compressed in blocks of up to `1 << windowBits` bytes, and
  /// a decoder needs a buffer of that size. At levels 0 and 1, references
  /// reach back at most 256 KiB (minus 16 bytes), whatever the window, and
  /// streams declare a window of at least 18 bits.
  final int windowBits;

  /// Compresses [input] into a complete Brotli stream.
  ///
  /// Throws an [UnsupportedError] if [quality] is a Brotli level that is not
  /// supported yet, and a [RangeError] if [quality] or [windowBits] is out of
  /// range.
  @override
  Uint8List convert(List<int> input) {
    _checkParameters();

    final data = input is Uint8List ? input : Uint8List.fromList(input);

    return encodeBytes(data, 0, data.length, quality: quality, windowBits: windowBits);
  }

  /// Starts a chunked compression, whose output goes to [sink].
  ///
  /// At levels 0 and 1, the returned sink buffers the input and compresses it
  /// in blocks of `1 << windowBits` bytes, so the output is the same however
  /// the input is split. From level 2, the input goes to the window of the
  /// encoder as it is added, and the output is the one of the reference
  /// encoder given the same chunks: it guesses the size of the input from the
  /// first block, which only matters from 1 MiB. Call
  /// [BrotliEncoderSink.flush] to compress what was added and make it
  /// decodable right away, as for messages sent over a connection.
  ///
  /// Throws as [convert] for unsupported parameters.
  @override
  BrotliEncoderSink startChunkedConversion(Sink<List<int>> sink) {
    _checkParameters();
    return BrotliEncoderSink._(sink, this);
  }

  void _checkParameters() {
    RangeError.checkValueInInterval(quality, 0, 11, 'quality');

    if (quality > maxQuality) {
      throw UnsupportedError(
        'Brotli quality $quality is not supported yet: only levels '
        '$minQuality to $maxQuality are',
      );
    }

    RangeError.checkValueInInterval(windowBits, minWindowBits, maxWindowBits, 'windowBits');
  }
}

/// The sink of a chunked compression with a [BrotliEncoder].
///
/// At levels 0 and 1, input is buffered until a block of `1 << windowBits`
/// bytes is complete, then compressed; from level 2, the encoder keeps it in
/// its window. [flush] compresses the input added so far right away, and
/// [close] ends the stream.
final class BrotliEncoderSink implements ByteConversionSink {
  BrotliEncoderSink._(this._sink, BrotliEncoder encoder)
    : _encoder = createStreamEncoder(quality: encoder.quality, windowBits: encoder.windowBits),
      _isBuffered = encoder.quality < 2,
      _blockSize = 1 << encoder.windowBits;

  final Sink<List<int>> _sink;
  final StreamEncoder _encoder;

  /// Whether the input is buffered in blocks (levels 0 and 1): the other
  /// levels have a window of their own.
  final bool _isBuffered;
  final int _blockSize;

  /// The input not compressed yet. It grows up to the block size.
  var _buffer = Uint8List(0);
  var _buffered = 0;
  var _isClosed = false;

  @override
  void add(List<int> chunk) => addSlice(chunk, 0, chunk.length, false);

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    _checkNotClosed();
    RangeError.checkValidRange(start, end, chunk.length);

    if (!_isBuffered) {
      if (start < end) {
        if (chunk is Uint8List) {
          _compress(chunk, start, end, EncoderOperation.process);
        } else {
          _compress(Uint8List.fromList(chunk.sublist(start, end)), 0, end - start, EncoderOperation.process);
        }
      }

      if (isLast) {
        close();
      }

      return;
    }

    // Whole blocks are compressed in place, when nothing is buffered.
    if (_buffered == 0 && chunk is Uint8List) {
      while (end - start >= _blockSize) {
        _compress(chunk, start, start + _blockSize, EncoderOperation.process);
        start += _blockSize;
      }
    }

    while (start < end) {
      final count = end - start < _blockSize - _buffered ? end - start : _blockSize - _buffered;

      _reserve(_buffered + count);
      _buffer.setRange(_buffered, _buffered + count, chunk, start);
      _buffered += count;
      start += count;

      if (_buffered == _blockSize) {
        _compress(_buffer, 0, _blockSize, EncoderOperation.process);
        _buffered = 0;
      }
    }

    if (isLast) {
      close();
    }
  }

  /// Compresses the input added so far, and pads the output to a byte
  /// boundary, so that a decoder can output all of it.
  ///
  /// Each flush ends a meta-block, so flushing often hurts compression.
  void flush() {
    _checkNotClosed();
    _compress(_buffer, 0, _buffered, EncoderOperation.flush);
    _buffered = 0;
  }

  /// Compresses the buffered input, ends the stream, and closes the output
  /// sink. Closing again does nothing.
  ///
  /// If the output sink threw while compressing, the stream is incomplete:
  /// [add] and [flush] then throw a [StateError], and [close] only closes the
  /// output sink.
  @override
  void close() {
    if (_isClosed) {
      return;
    }

    _isClosed = true;

    // After a failure of the output sink, the stream can't be ended.
    if (!_encoder.hasFailed) {
      _compress(_buffer, 0, _buffered, EncoderOperation.finish);
    }

    _buffered = 0;
    _buffer = Uint8List(0);
    _sink.close();
  }

  void _compress(Uint8List data, int start, int end, EncoderOperation op) {
    _encoder.compress(data, start, end, op, _sink.add);
  }

  void _reserve(int size) {
    if (_buffer.length >= size) {
      return;
    }

    var capacity = _buffer.isEmpty ? 4096 : _buffer.length * 2;

    while (capacity < size) {
      capacity *= 2;
    }

    if (capacity > _blockSize) {
      capacity = _blockSize;
    }

    _buffer = Uint8List(capacity)..setRange(0, _buffered, _buffer);
  }

  void _checkNotClosed() {
    if (_isClosed) {
      throw StateError('Cannot add data to a closed sink');
    }

    if (_encoder.hasFailed) {
      throw StateError('Cannot add data after the output sink failed');
    }
  }
}
