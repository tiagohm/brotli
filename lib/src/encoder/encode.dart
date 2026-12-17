// The streaming encoder for the fast qualities, ported from
// `BrotliEncoderCompressStreamFast` of c/enc/encode.c.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';
import 'compress_fragment.dart';
import 'compress_fragment_two_pass.dart';
import 'fast_log.dart';
import 'general_encoder.dart';

/// The smallest and largest window sizes, in bits.
const minWindowBits = 10;
const maxWindowBits = 24;

/// The largest content of a metadata block.
const maxMetadataLength = 1 << 24;

/// What to do after compressing the input of a call.
enum EncoderOperation {
  /// Nothing: more input may come.
  process,

  /// Make everything given so far decodable.
  flush,

  /// End the stream.
  finish,
}

/// Compresses a stream.
abstract interface class StreamEncoder {
  /// Whether the stream was finished.
  bool get isFinished;

  /// Whether writing the output failed, which ends the stream.
  bool get hasFailed;

  /// Compresses `data[start:end]`, then does [operation], handing the output
  /// bytes to [onOutput] (each list is newly allocated).
  ///
  /// If [onOutput] throws, the stream can't be continued: later calls throw a
  /// [StateError].
  void compress(
    Uint8List data,
    int start,
    int end,
    EncoderOperation operation,
    void Function(Uint8List bytes) onOutput,
  );

  /// Compresses the input given so far, then writes `data[start:end]`, at
  /// most [maxMetadataLength] bytes, as a metadata block
  /// (`BROTLI_OPERATION_EMIT_METADATA`).
  ///
  /// Fails as [compress].
  void emitMetadata(Uint8List data, int start, int end, void Function(Uint8List bytes) onOutput);
}

/// A stream encoder for [quality], as `BrotliEncoderCompressStream`: with
/// [sizeHint], the expected size of the input, or 0 if unknown, the
/// distance parameters of fonts if [isFont] (`BROTLI_MODE_FONT`), and the
/// raw [compoundDictionary], if not empty, attached.
///
/// As in C, qualities 0 and 1 don't use the dictionary: their output is the
/// same without it.
StreamEncoder createStreamEncoder({
  required int quality,
  required int windowBits,
  int sizeHint = 0,
  bool isFont = false,
  Uint8List? compoundDictionary,
}) => quality < 2
    ? FastEncoder(quality: quality, windowBits: windowBits)
    : GeneralEncoder(
        quality: quality,
        windowBits: windowBits,
        sizeHint: sizeHint,
        isFont: isFont,
        compoundDictionary: compoundDictionary,
      );

/// The metadata block holding `data[start:end]`, after the [lastBytesBits]
/// bits of [lastBytes] still to output (`WriteMetadataHeader`, then the
/// content).
Uint8List metadataBlock(int lastBytes, int lastBytesBits, Uint8List data, int start, int end) {
  final length = end - start;
  // The last bits and the header take at most 6 bytes, and the writer needs
  // 8 more.
  final writer = BitWriter(Uint8List(length + 14), lastBytesBits);

  writer.buffer
    ..[0] = lastBytes
    ..[1] = lastBytes >> 8;

  // ISLAST = 0, MNIBBLES = 11 (metadata), reserved = 0.
  writer
    ..writeBits(1, 0)
    ..writeBits(2, 3)
    ..writeBits(1, 0);

  if (length == 0) {
    // MSKIPBYTES = 0.
    writer.writeBits(2, 0);
  } else {
    final bits = length == 1 ? 1 : log2FloorNonZero(length - 1) + 1;
    final bytes = (bits + 7) >> 3;

    writer
      ..writeBits(2, bytes)
      ..writeBits(8 * bytes, length - 1);
  }

  writer
    ..alignToByte()
    ..writeBytes(data, start, end);

  return Uint8List.sublistView(writer.buffer, 0, writer.position >> 3);
}

/// Compresses a stream, at quality 0 or 1.
///
/// Like the reference encoder, each call to [compress] compresses its input
/// right away, in meta-blocks of at most `1 << windowBits` bytes, which
/// don't refer to the input of previous calls.
final class FastEncoder implements StreamEncoder {
  FastEncoder({required this.quality, required this.windowBits})
    : assert(quality == 0 || quality == 1),
      assert(windowBits >= minWindowBits && windowBits <= maxWindowBits) {
    // The fast qualities use at least an 18-bit window in the stream header.
    final (bytes, bits) = encodeWindowBits(windowBits > 18 ? windowBits : 18);

    _lastBytes = bytes;
    _lastBytesBits = bits;
  }

  final int quality;
  final int windowBits;

  late final OnePassArena _onePass = OnePassArena();
  late final TwoPassArena _twoPass = TwoPassArena();
  Int32List _table = Int32List(0);

  /// The bits after the last full byte of output (up to 16 for the stream
  /// header).
  var _lastBytes = 0;
  var _lastBytesBits = 0;

  /// The output of the current block. It's reused, as in C, since it's
  /// twice as large as a block.
  var _storage = Uint8List(0);

  var _isFinished = false;
  var _hasFailed = false;

  @override
  bool get isFinished => _isFinished;

  @override
  bool get hasFailed => _hasFailed;

  @override
  void compress(
    Uint8List data,
    int start,
    int end,
    EncoderOperation operation,
    void Function(Uint8List bytes) onOutput,
  ) {
    if (_isFinished) {
      throw StateError('The stream is already finished');
    }

    if (_hasFailed) {
      throw StateError('The stream failed: its output could not be written');
    }

    try {
      _compress(data, start, end, operation, onOutput);
    } catch (_) {
      _hasFailed = true;
      rethrow;
    }
  }

  @override
  void emitMetadata(Uint8List data, int start, int end, void Function(Uint8List bytes) onOutput) {
    if (_isFinished) {
      throw StateError('The stream is already finished');
    }

    if (_hasFailed) {
      throw StateError('The stream failed: its output could not be written');
    }

    // The input given so far is already compressed: write the block after it.
    final block = metadataBlock(_lastBytes, _lastBytesBits, data, start, end);

    _lastBytes = 0;
    _lastBytesBits = 0;

    try {
      onOutput(block);
    } catch (_) {
      _hasFailed = true;
      rethrow;
    }
  }

  void _compress(
    Uint8List data,
    int start,
    int end,
    EncoderOperation operation,
    void Function(Uint8List bytes) onOutput,
  ) {
    final blockSizeLimit = 1 << windowBits;
    var next = start;
    var available = end - start;

    while (available != 0 || operation != EncoderOperation.process) {
      final blockSize = available < blockSizeLimit ? available : blockSizeLimit;
      final isLastBlock = available == blockSize;
      final isLast = isLastBlock && operation == EncoderOperation.finish;
      final forceFlush = isLastBlock && operation == EncoderOperation.flush;

      if (forceFlush && blockSize == 0) {
        _injectBytePaddingBlock(onOutput);
        return;
      }

      final storage = _storageFor(blockSize);
      final writer = BitWriter(storage, _lastBytesBits);

      storage[0] = _lastBytes & 0xFF;
      storage[1] = _lastBytes >> 8;

      final table = _hashTable(blockSize);

      if (quality == 0) {
        compressFragmentFast(_onePass, data, next, blockSize, isLast, table, writer);
      } else {
        compressFragmentTwoPass(_twoPass, data, next, blockSize, isLast, table, writer);
      }

      next += blockSize;
      available -= blockSize;

      final outBytes = writer.position >> 3;

      _lastBytes = writer.partialByte;
      _lastBytesBits = writer.position & 7;

      if (outBytes > 0) {
        onOutput(storage.sublist(0, outBytes));
      }

      if (forceFlush) {
        _injectBytePaddingBlock(onOutput);
        return;
      }

      if (isLast) {
        _isFinished = true;
        return;
      }
    }
  }

  /// A buffer for the output of a block of [blockSize] bytes, which is at most
  /// `2 * blockSize + 503` bytes (plus 8 for [BitWriter]).
  Uint8List _storageFor(int blockSize) {
    final size = 2 * blockSize + 503 + 8;

    if (_storage.length < size) {
      _storage = Uint8List(size);
    }

    return _storage;
  }

  /// Ends the output at a byte boundary with an empty metadata meta-block, if
  /// needed (`InjectBytePaddingBlock`).
  void _injectBytePaddingBlock(void Function(Uint8List bytes) onOutput) {
    if (_lastBytesBits == 0) {
      return;
    }

    // ISLAST = 0, MNIBBLES = 11 (metadata), reserved = 0, MSKIPBYTES = 00.
    var seal = _lastBytes | (0x6 << _lastBytesBits);
    final sealBits = _lastBytesBits + 6;
    final bytes = Uint8List((sealBits + 7) >> 3);

    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = seal;
      seal >>= 8;
    }

    _lastBytes = 0;
    _lastBytesBits = 0;
    onOutput(bytes);
  }

  /// A zeroed hash table for a block of [inputSize] bytes (`GetHashTable`).
  Int32List _hashTable(int inputSize) {
    final maxTableSize = quality == 0 ? 1 << 15 : 1 << 17;
    var size = 256;

    while (size < maxTableSize && size < inputSize) {
      size <<= 1;
    }

    // Only odd shifts are supported by the one-pass encoder.
    if (quality == 0 && (size & 0xAAAAA) == 0) {
      size <<= 1;
    }

    if (_table.length == size) {
      _table.fillRange(0, size, 0);
    } else {
      _table = Int32List(size);
    }

    return _table;
  }
}

/// The stream header for a window of [windowBits] (`EncodeWindowBits`), as
/// its bits and their number.
(int, int) encodeWindowBits(int windowBits) {
  if (windowBits == 16) {
    return (0, 1);
  } else if (windowBits == 17) {
    return (1, 7);
  } else if (windowBits > 17) {
    return (((windowBits - 17) << 1) | 0x01, 4);
  } else {
    return (((windowBits - 8) << 4) | 0x01, 7);
  }
}

/// Compresses all of `data[start:end]` into a complete stream, as
/// `BrotliEncoderCompress` of the reference encoder.
///
/// Unlike a stream, an empty input becomes a single byte, and an output that
/// would be larger than [maxCompressedSize] is replaced by the input stored
/// without compression. With a [compoundDictionary], which
/// `BrotliEncoderCompress` doesn't take, it's the same with the dictionary
/// attached to its encoder.
Uint8List encodeBytes(
  Uint8List data,
  int start,
  int end, {
  required int quality,
  required int windowBits,
  bool isFont = false,
  Uint8List? compoundDictionary,
}) {
  final length = end - start;

  if (length == 0) {
    // An empty last meta-block, with a 16-bit window.
    return Uint8List.fromList(const [6]);
  }

  final builder = BytesBuilder(copy: false);

  // As `BrotliEncoderCompress`, which knows the size of the input.
  createStreamEncoder(
    quality: quality,
    windowBits: windowBits,
    sizeHint: length,
    isFont: isFont,
    compoundDictionary: compoundDictionary,
  ).compress(data, start, end, EncoderOperation.finish, builder.add);

  if (builder.length > maxCompressedSize(length)) {
    return _makeUncompressedStream(data, start, end);
  }

  return builder.takeBytes();
}

/// The size of [_makeUncompressedStream] for [inputSize] bytes: the largest
/// output of [encodeBytes] (`BrotliEncoderMaxCompressedSize`).
int maxCompressedSize(int inputSize) {
  if (inputSize == 0) {
    return 2;
  }

  // The stream header and an empty metadata meta-block, a header per
  // uncompressed meta-block of up to 2^24 bytes, and the last empty one.
  final numLargeBlocks = inputSize >> 14;

  return inputSize + 2 + 4 * numLargeBlocks + 3 + 1;
}

/// Stores `data[start:end]` in uncompressed meta-blocks, with the smallest
/// window (`MakeUncompressedStream`).
Uint8List _makeUncompressedStream(Uint8List data, int start, int end) {
  final output = Uint8List(maxCompressedSize(end - start));
  var size = end - start;
  var offset = start;
  // Window bits = 10, not last; then an empty metadata block, and padding.
  var length = 0;

  output[length++] = 0x21;
  output[length++] = 0x03;

  while (size > 0) {
    final chunkSize = size > (1 << 24) ? 1 << 24 : size;
    var nibbles = 0;

    if (chunkSize > (1 << 16)) {
      nibbles = chunkSize > (1 << 20) ? 2 : 1;
    }

    // MNIBBLES, MLEN - 1 and ISUNCOMPRESSED: at most 30 bits, written
    // without shifting past 31 bits.
    final bits = (nibbles << 1) | ((chunkSize - 1) << 3) | (1 << (19 + 4 * nibbles));

    output[length++] = bits;
    output[length++] = bits >> 8;
    output[length++] = bits >> 16;

    if (nibbles == 2) {
      output[length++] = bits >> 24;
    }

    output.setRange(length, length + chunkSize, data, offset);
    length += chunkSize;
    offset += chunkSize;
    size -= chunkSize;
  }

  output[length++] = 3;

  return Uint8List.sublistView(output, 0, length);
}
