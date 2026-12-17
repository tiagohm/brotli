import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'brotli_encoder.dart';
import 'decoder/decode.dart';
import 'exception.dart';

/// The default [BrotliCodec] instance.
///
/// ```dart
/// final bytes = brotli.decode(compressed);
/// final compressed = brotli.encode(bytes);
/// ```
const brotli = BrotliCodec();

/// Decodes the Brotli-compressed [data] and returns the decompressed bytes.
///
/// Shorthand for `brotli.decode(data)`, useful when a local variable shadows
/// the top-level [brotli] constant.
Uint8List brotliDecode(List<int> data) => brotli.decode(data);

/// Compresses [data] with Brotli, at the default quality.
///
/// Shorthand for `brotli.encode(data)`, useful when a local variable shadows
/// the top-level [brotli] constant.
Uint8List brotliEncode(List<int> data) => brotli.encode(data);

/// A [Codec] that decompresses and compresses
/// [Brotli](https://www.rfc-editor.org/rfc/rfc7932) data.
///
/// Decoding errors are reported as a [BrotliException]. See [BrotliEncoder]
/// for the encoding levels.
final class BrotliCodec extends Codec<List<int>, List<int>> {
  /// Creates a Brotli codec.
  ///
  /// If [compoundDictionary] is not empty, it's the raw dictionary of the
  /// [encoder] and of the [decoder]: data compressed with it must be
  /// decompressed with it. The encoder only copies from it from [quality] 5:
  /// the default level, 1, doesn't use it.
  ///
  /// Set [largeWindow] to accept streams that use a large window, and
  /// [maxDecodedLength] to limit the size of the decompressed data.
  ///
  /// [quality], [windowBits] and [mode] are the parameters of the [encoder]:
  /// see [BrotliEncoder.quality], [BrotliEncoder.windowBits] and
  /// [BrotliEncoder.mode].
  const BrotliCodec({
    this.compoundDictionary = const [],
    this.largeWindow = false,
    this.maxDecodedLength,
    this.quality = BrotliEncoder.defaultQuality,
    this.windowBits = BrotliEncoder.defaultWindowBits,
    this.mode = BrotliEncoderMode.generic,
  });

  /// The compression level of the [encoder].
  ///
  /// See [BrotliEncoder.quality].
  final int quality;

  /// The window size of the [encoder], as the base-2 logarithm.
  ///
  /// See [BrotliEncoder.windowBits].
  final int windowBits;

  /// The kind of data the [encoder] is tuned for.
  ///
  /// See [BrotliEncoder.mode].
  final BrotliEncoderMode mode;

  /// The raw dictionary of the [encoder] and of the [decoder], or an empty
  /// list if none.
  ///
  /// The encoder only copies from it from [quality] 5. See
  /// [BrotliEncoder.compoundDictionary].
  final List<int> compoundDictionary;

  /// Whether streams using the "Large Window Brotli" extension are accepted.
  ///
  /// Those streams, created with `brotli --large_window`, can reference data
  /// up to 1 GiB back instead of 16 MiB, so decoding them may need a much
  /// larger buffer. Since they are not standard RFC 7932 streams, they are
  /// rejected with a [BrotliException] unless this is `true`.
  final bool largeWindow;

  /// The largest number of bytes that decoding may produce, or `null` for no
  /// limit.
  ///
  /// See [BrotliDecoder.maxDecodedLength].
  final int? maxDecodedLength;

  @override
  BrotliDecoder get decoder => BrotliDecoder(
    compoundDictionary: compoundDictionary,
    largeWindow: largeWindow,
    maxDecodedLength: maxDecodedLength,
  );

  @override
  BrotliEncoder get encoder =>
      BrotliEncoder(quality: quality, windowBits: windowBits, mode: mode, compoundDictionary: compoundDictionary);

  /// Compresses [input] into a complete Brotli stream.
  ///
  /// See [BrotliEncoder.convert].
  @override
  Uint8List encode(List<int> input) => encoder.convert(input);

  /// Decodes the Brotli-compressed [encoded] bytes.
  ///
  /// Throws a [BrotliException] if [encoded] is not valid Brotli data, and a
  /// [BrotliLimitException] if it decompresses to more than
  /// [maxDecodedLength] bytes.
  @override
  Uint8List decode(List<int> encoded) => decoder.convert(encoded);

  /// Decodes the Brotli-compressed [encoded] bytes into a [String].
  ///
  /// The decompressed bytes are interpreted using [encoding], which defaults
  /// to [utf8]. Pass [latin1] to map each byte to the character with the same
  /// code, which never fails.
  ///
  /// Throws a [BrotliException] if [encoded] is not valid Brotli data, and a
  /// [FormatException] if the decompressed bytes are not valid for
  /// [encoding].
  String decodeToString(List<int> encoded, {Encoding encoding = utf8}) => encoding.decode(decode(encoded));

  /// Decodes a stream of Brotli-compressed bytes into a [String], using
  /// [encoding] (which defaults to [utf8]) to interpret the decompressed
  /// bytes.
  Future<String> decodeStream(Stream<List<int>> data, {Encoding encoding = utf8}) =>
      encoding.decodeStream(decoder.bind(data));
}

/// A [Converter] that decompresses Brotli data.
///
/// It can be used directly, or to transform a stream:
///
/// ```dart
/// final decompressed = File('data.br').openRead().transform(brotli.decoder);
/// ```
///
/// When transforming a stream, the input is decoded as it's received:
/// decompressed bytes are emitted, in chunks of at most 16 KiB, as soon as
/// the compressed bytes they come from have arrived, including everything
/// before a flush of the encoder. The compressed input is not accumulated:
/// besides the sliding window of decompressed data (up to 16 MiB, as set by
/// the encoder), the decoder holds a few KiB of it, or up to about twice the
/// largest chunk added.
///
/// Errors are reported as soon as they're found: the sink returned by
/// [startChunkedConversion] throws a [BrotliException] from `add` or `close`,
/// and a transformed stream emits it as an error event, then ends.
final class BrotliDecoder extends Converter<List<int>, List<int>> {
  /// Creates a Brotli decoder.
  ///
  /// See [BrotliCodec.compoundDictionary], [BrotliCodec.largeWindow],
  /// [maxDecodedLength] and [onMetadata].
  const BrotliDecoder({
    this.compoundDictionary = const [],
    this.largeWindow = false,
    this.maxDecodedLength,
    this.onMetadata,
  });

  /// The raw dictionary the data was compressed with, or an empty list if
  /// none.
  ///
  /// See [BrotliEncoder.compoundDictionary].
  final List<int> compoundDictionary;

  /// Whether streams using the Large Window Brotli extension are accepted.
  ///
  /// See [BrotliCodec.largeWindow].
  final bool largeWindow;

  /// The largest number of bytes that decoding may produce, or `null` for no
  /// limit.
  ///
  /// Brotli compresses so well that a few kilobytes can decompress to
  /// gigabytes, so set it when decoding untrusted data, such as HTTP
  /// responses, to keep it from taking all the memory: a larger output is
  /// rejected with a [BrotliLimitException]. Since each part of a stream
  /// declares its length before its data, the part that would go past the
  /// limit is rejected before it's decompressed. When decoding a stream, the
  /// output emitted until then is at most [maxDecodedLength] bytes.
  ///
  /// The content of metadata blocks is not counted: it takes as much memory
  /// as the input it comes from, at most 16 MiB per block, and only with
  /// [onMetadata].
  final int? maxDecodedLength;

  /// Called with the content of each metadata block of the stream, and its
  /// position: the number of decompressed bytes before it.
  ///
  /// Brotli streams can carry metadata blocks, which decoders otherwise skip:
  /// see [BrotliEncoderSink.addMetadata]. This is called with the whole block
  /// once it's decoded, after the bytes before it have been added to the
  /// output sink. With the position, the metadata can mark places in the
  /// output, such as the end of each message, however the output is
  /// consumed: a listener of a transformed stream may receive those bytes
  /// later, since a paused stream (as in an `await for` loop) queues them.
  /// Empty metadata blocks, which encoders also write as padding when they
  /// flush, are not reported.
  ///
  /// It's called synchronously while decoding, and must not add input to the
  /// sink returned by [startChunkedConversion], nor close it. If it throws,
  /// decoding fails with that error.
  final void Function(Uint8List metadata, int position)? onMetadata;

  /// Decodes the Brotli-compressed [input] bytes.
  ///
  /// Throws a [BrotliException] if [input] is not valid Brotli data, and a
  /// [BrotliLimitException] if it decompresses to more than
  /// [maxDecodedLength] bytes.
  @override
  Uint8List convert(List<int> input) {
    _checkParameters();

    return decodeBytes(
      input,
      compoundDictionary: compoundDictionary,
      largeWindow: largeWindow,
      maxOutputLength: maxDecodedLength,
      onMetadata: onMetadata,
    );
  }

  /// Starts a chunked decompression, whose output goes to [sink].
  ///
  /// Throws a [RangeError] if [maxDecodedLength] is negative.
  @override
  ByteConversionSink startChunkedConversion(Sink<List<int>> sink) {
    _checkParameters();
    return _BrotliDecoderSink(sink, this);
  }

  void _checkParameters() {
    final maxDecodedLength = this.maxDecodedLength;

    if (maxDecodedLength != null) {
      RangeError.checkNotNegative(maxDecodedLength, 'maxDecodedLength');
    }
  }
}

final class _BrotliDecoderSink implements ByteConversionSink {
  _BrotliDecoderSink(this._sink, BrotliDecoder decoder)
    : _decoder = StreamDecoder(
        _sink.add,
        compoundDictionary: decoder.compoundDictionary,
        largeWindow: decoder.largeWindow,
        maxOutputLength: decoder.maxDecodedLength,
        onMetadata: decoder.onMetadata,
      );

  final Sink<List<int>> _sink;
  final StreamDecoder _decoder;
  var _isClosed = false;

  @override
  void add(List<int> chunk) {
    _checkNotClosed();
    _decoder.add(chunk);
  }

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    _checkNotClosed();
    _decoder.add(chunk, start, end);

    if (isLast) {
      close();
    }
  }

  @override
  void close() {
    if (_isClosed) {
      return;
    }

    _isClosed = true;

    final sink = _sink;

    if (sink is EventSink<List<int>>) {
      // When transforming a stream, report the error and still end the
      // stream: a `Stream.transform` doesn't close its output when closing
      // the sink throws. Any error, not only a BrotliException: one from
      // `onMetadata`, for instance.
      try {
        _decoder.close();
      } on Object catch (error, stackTrace) {
        sink.addError(error, stackTrace);
      }
    } else {
      _decoder.close();
    }

    sink.close();
  }

  void _checkNotClosed() {
    if (_isClosed) {
      throw StateError('Cannot add data to a closed sink');
    }
  }
}
