// The encoder of qualities 2 and up, ported from the general path of
// `BrotliEncoderCompressStream` in c/enc/encode.c of the reference encoder:
// the input goes through a ring buffer, its backward references are found
// with a hasher, and meta-blocks are written once enough of them gather.
//
// ignore_for_file: public_member_api_docs

import 'dart:math';
import 'dart:typed_data';

import 'backward_references.dart';
import 'bit_stream.dart';
import 'bit_writer.dart';
import 'command.dart';
import 'encode.dart';
import 'fast_log.dart';
import 'hasher.dart';
import 'ring_buffer.dart';

/// Below it, there is no block splitting (`MIN_QUALITY_FOR_BLOCK_SPLIT`).
const _minQualityForBlockSplit = 4;

/// The largest number of literals and commands kept before a meta-block is
/// written, without block splitting (`MAX_NUM_DELAYED_SYMBOLS`).
const _maxNumDelayedSymbols = 0x2FFF;

const _maxInputBlockBits = 24;

const _two30 = 0x40000000;

/// `WrapPosition`: positions wrap every 2 GiB after the first 3 GiB.
int _wrapPosition(int position) {
  final gb = position ~/ _two30;

  if (gb <= 2) {
    return position;
  }

  return position % _two30 + ((gb - 1) % 2 + 1) * _two30;
}

/// Compresses a stream at a quality from 2 to 9.
final class GeneralEncoder implements StreamEncoder {
  GeneralEncoder({required this.quality, required this.windowBits, this.sizeHint = 0})
    : assert(quality >= 2 && quality <= 9),
      lgblock = _computeLgBlock(quality, windowBits),
      dist = DistanceParams(0, 0) {
    final rbBits = 1 + (windowBits > lgblock ? windowBits : lgblock);

    _ringBuffer = RingBuffer(rbBits, lgblock);
    _maxMetablockSize = 1 << min(rbBits, _maxInputBlockBits);

    final (bytes, bits) = encodeWindowBits(windowBits);

    _lastBytes = bytes;
    _lastBytesBits = bits;
    _distanceCache.setAll(0, const [4, 11, 15, 16]);
    _savedDistanceCache.setRange(0, 4, _distanceCache);
  }

  final int quality;
  final int windowBits;

  /// The expected size of the input, 0 if unknown (`BROTLI_PARAM_SIZE_HINT`).
  int sizeHint;

  /// The base-2 logarithm of the input block size.
  final int lgblock;
  final DistanceParams dist;

  late final RingBuffer _ringBuffer;
  late final int _maxMetablockSize;
  Hasher? _hasher;
  var _isHasherPrepared = false;

  /// The positions in the input: of the end of the input added, of the end
  /// of the input processed by the hasher, and of the end of the last
  /// meta-block.
  var _inputPos = 0;
  var _lastProcessedPos = 0;
  var _lastFlushPos = 0;

  // The last two bytes of the last meta-block, for the context of the next
  // one (used from quality 4).
  // ignore: unused_field
  var _prevByte = 0;
  // ignore: unused_field
  var _prevByte2 = 0;

  final _commands = Commands();
  final _references = BackwardReferencesState();
  final _distanceCache = Int32List(16);
  final _savedDistanceCache = Int32List(4);
  final _arena = MetaBlockArena();

  /// The bits after the last full byte of output.
  var _lastBytes = 0;
  var _lastBytesBits = 0;

  var _isLastBlockEmitted = false;
  var _isFinished = false;
  var _hasFailed = false;

  @override
  bool get isFinished => _isFinished;

  @override
  bool get hasFailed => _hasFailed;

  int get _inputBlockSize => 1 << lgblock;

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
      _compressStream(data, start, end, operation, onOutput);
    } catch (_) {
      _hasFailed = true;
      rethrow;
    }
  }

  void _compressStream(
    Uint8List data,
    int start,
    int end,
    EncoderOperation operation,
    void Function(Uint8List bytes) onOutput,
  ) {
    var next = start;
    var available = end - start;

    while (true) {
      final unprocessed = _inputPos - _lastProcessedPos;
      final remainingBlockSize = unprocessed >= _inputBlockSize ? 0 : _inputBlockSize - unprocessed;

      if (remainingBlockSize != 0 && available != 0) {
        final count = min(remainingBlockSize, available);

        _copyInputToRingBuffer(data, next, count);
        next += count;
        available -= count;
        continue;
      }

      if (remainingBlockSize == 0 || operation != EncoderOperation.process) {
        final isLast = available == 0 && operation == EncoderOperation.finish;
        final forceFlush = available == 0 && operation == EncoderOperation.flush;

        _updateSizeHint(available);
        _encodeData(isLast, forceFlush, onOutput);

        if (forceFlush) {
          _injectBytePaddingBlock(onOutput);
          return;
        }

        if (isLast) {
          _isFinished = true;
          return;
        }

        continue;
      }

      return;
    }
  }

  /// `UpdateSizeHint`: with no hint, the input added so far, and pending.
  void _updateSizeHint(int available) {
    if (sizeHint == 0) {
      sizeHint = min(_inputPos - _lastProcessedPos + available, _two30);
    }
  }

  /// `CopyInputToRingBuffer`.
  void _copyInputToRingBuffer(Uint8List data, int start, int count) {
    final ringBuffer = _ringBuffer;

    ringBuffer.write(data, start, count);
    _inputPos += count;

    // On the first lap, clear the 7 bytes after the data, so that hashing,
    // which reads up to 8 bytes, never depends on stale ones.
    if (ringBuffer.pos <= ringBuffer.mask) {
      ringBuffer.buffer.fillRange(ringBuffer.pos, ringBuffer.pos + 7, 0);
    }
  }

  /// `UpdateLastProcessedPos`: returns whether the position wrapped.
  bool _updateLastProcessedPos() {
    final wrappedLastProcessedPos = _wrapPosition(_lastProcessedPos);
    final wrappedInputPos = _wrapPosition(_inputPos);

    _lastProcessedPos = _inputPos;
    return wrappedInputPos < wrappedLastProcessedPos;
  }

  /// `InjectBytePaddingBlock`.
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

  /// `ChooseHasher`, then `HasherSetup`.
  Hasher _setupHasher(Uint8List data, int position, int inputSize, bool isLast) {
    var hasher = _hasher;

    if (hasher == null) {
      hasher = switch (quality) {
        2 => QuicklyHasher.h2(),
        3 => QuicklyHasher.h3(),
        _ => throw UnsupportedError('Brotli quality $quality is not supported yet'),
      };
      _hasher = hasher;
      _isHasherPrepared = false;
    }

    if (!_isHasherPrepared) {
      hasher.prepare(position == 0 && isLast, inputSize, data);
      _isHasherPrepared = true;
    }

    return hasher;
  }

  /// `ExtendLastCommand`: extends the last copy with the input added since,
  /// when it continues it. Returns the new number of bytes and position.
  (int, int) _extendLastCommand(int bytes, int wrappedLastProcessedPos) {
    final commands = _commands;
    final last = _references.numCommands - 1;
    final data = _ringBuffer.buffer;
    final mask = _ringBuffer.mask;
    final maxBackwardDistance = (1 << windowBits) - 16;
    final lastCopyLength = commands.copyLen[last] & 0x1FFFFFF;
    final lastProcessedPos = _lastProcessedPos - lastCopyLength;
    final maxDistance = lastProcessedPos < maxBackwardDistance ? lastProcessedPos : maxBackwardDistance;
    final commandDistance = _distanceCache[0];
    final distanceCode = commands.restoreDistanceCode(last, dist);

    if (distanceCode < numDistanceShortCodes || distanceCode - (numDistanceShortCodes - 1) == commandDistance) {
      if (commandDistance <= maxDistance) {
        while (bytes != 0 &&
            data[wrappedLastProcessedPos & mask] == data[(wrappedLastProcessedPos - commandDistance) & mask]) {
          commands.copyLen[last]++;
          bytes--;
          wrappedLastProcessedPos++;
        }
      }

      // The copy length is at most the meta-block size: expressible. Unlike
      // `CommandCopyLenCode`, the high bits are not sign-extended here.
      final copyLen = commands.copyLen[last];
      commands.cmdPrefix[last] = lengthCode(
        commands.insertLen[last],
        (copyLen & 0x1FFFFFF) + (copyLen >> 25),
        (commands.distPrefix[last] & 0x3FF) == 0,
      );
    }

    return (bytes, wrappedLastProcessedPos);
  }

  /// `EncodeData`: processes the input added, and writes a meta-block if it's
  /// the last one, if flushing, or if enough was gathered.
  void _encodeData(bool isLast, bool forceFlush, void Function(Uint8List bytes) onOutput) {
    final delta = _inputPos - _lastProcessedPos;
    var bytes = delta;
    var wrappedLastProcessedPos = _wrapPosition(_lastProcessedPos);
    final ringBuffer = _ringBuffer;

    if (delta == 0) {
      if (ringBuffer.buffer.isEmpty) {
        // No input at all.
        if (isLast) {
          // A complete stream: ISLAST and ISEMPTY.
          _lastBytes |= 3 << _lastBytesBits;
          _lastBytesBits += 2;

          final output = Uint8List((_lastBytesBits + 7) >> 3);

          output[0] = _lastBytes;

          if (output.length > 1) {
            output[1] = _lastBytes >> 8;
          }

          onOutput(output);
        }

        return;
      }

      if (!isLast && !forceFlush) {
        return;
      }
    }

    if (_isLastBlockEmitted) {
      throw StateError('The stream is already finished');
    }

    if (isLast) {
      _isLastBlockEmitted = true;
    }

    final data = ringBuffer.buffer;
    final mask = ringBuffer.mask;
    final commands = _commands;
    final references = _references;

    // At most 1 command per 2 bytes, plus room to merge with the next block.
    final newSize = references.numCommands + bytes ~/ 2 + 1;

    if (newSize > commands.capacity) {
      commands.reserve(newSize + bytes ~/ 4 + 16, references.numCommands);
    }

    final hasher = _setupHasher(data, wrappedLastProcessedPos, bytes, isLast)
      ..stitchToPreviousBlock(bytes, wrappedLastProcessedPos, data, mask);

    if (references.numCommands != 0 && references.lastInsertLength == 0) {
      (bytes, wrappedLastProcessedPos) = _extendLastCommand(bytes, wrappedLastProcessedPos);
    }

    createBackwardReferences(
      bytes,
      wrappedLastProcessedPos,
      data,
      mask,
      quality,
      windowBits,
      dist,
      hasher,
      _distanceCache,
      commands,
      references,
    );

    final maxLength = _maxMetablockSize;
    final maxLiterals = maxLength ~/ 8;
    final maxCommands = maxLength ~/ 8;
    final processedBytes = _inputPos - _lastFlushPos;
    // If the largest next block doesn't fit in the meta-block, write it now.
    final nextInputFitsMetablock = processedBytes + _inputBlockSize <= maxLength;
    // Without block splitting, write as soon as there are enough symbols.
    final shouldFlush =
        quality < _minQualityForBlockSplit && references.numLiterals + references.numCommands >= _maxNumDelayedSymbols;

    if (!isLast &&
        !forceFlush &&
        !shouldFlush &&
        nextInputFitsMetablock &&
        references.numLiterals < maxLiterals &&
        references.numCommands < maxCommands) {
      // Merge with the next block.
      if (_updateLastProcessedPos()) {
        _isHasherPrepared = false;
      }

      return;
    }

    // The last command, with only insertions.
    if (references.lastInsertLength > 0) {
      commands.initInsert(references.numCommands++, references.lastInsertLength);
      references.numLiterals += references.lastInsertLength;
      references.lastInsertLength = 0;
    }

    if (!isLast && _inputPos == _lastFlushPos) {
      // No new input, and not the end: nothing to do.
      return;
    }

    final metablockSize = _inputPos - _lastFlushPos;
    final storage = Uint8List(2 * metablockSize + 503 + 8);
    final writer = BitWriter(storage, _lastBytesBits);

    storage[0] = _lastBytes & 0xFF;
    storage[1] = _lastBytes >> 8;

    _writeMetaBlockInternal(data, mask, _lastFlushPos, metablockSize, isLast, writer);

    _lastBytes = writer.partialByte;
    _lastBytesBits = writer.position & 7;
    _lastFlushPos = _inputPos;

    if (_updateLastProcessedPos()) {
      _isHasherPrepared = false;
    }

    if (_lastFlushPos > 0) {
      _prevByte = data[(_lastFlushPos - 1) & mask];
    }

    if (_lastFlushPos > 1) {
      _prevByte2 = data[(_lastFlushPos - 2) & mask];
    }

    references
      ..numCommands = 0
      ..numLiterals = 0;
    // For an uncompressed meta-block, the distance cache is restored.
    _savedDistanceCache.setRange(0, 4, _distanceCache);

    final outBytes = writer.position >> 3;

    if (outBytes > 0) {
      onOutput(storage.sublist(0, outBytes));
    }
  }

  /// `WriteMetaBlockInternal`.
  void _writeMetaBlockInternal(Uint8List data, int mask, int lastFlushPos, int bytes, bool isLast, BitWriter writer) {
    final wrappedLastFlushPos = _wrapPosition(lastFlushPos);
    final references = _references;

    if (bytes == 0) {
      // ISLAST and ISEMPTY.
      writer
        ..writeBits(2, 3)
        ..alignToByte();
      return;
    }

    if (!_shouldCompress(data, mask, lastFlushPos, bytes, references.numLiterals, references.numCommands)) {
      // The last update of the distance cache is not used.
      _distanceCache.setRange(0, 4, _savedDistanceCache);
      storeUncompressedMetaBlock(isLast, data, wrappedLastFlushPos, mask, bytes, writer);
      return;
    }

    final lastBytes = writer.buffer[0] | (writer.buffer[1] << 8);
    final lastBytesBits = writer.position;

    if (quality <= 2) {
      storeMetaBlockFast(
        _arena,
        data,
        wrappedLastFlushPos,
        bytes,
        mask,
        isLast,
        dist,
        _commands,
        references.numCommands,
        writer,
      );
    } else if (quality < _minQualityForBlockSplit) {
      storeMetaBlockTrivial(
        _arena,
        data,
        wrappedLastFlushPos,
        bytes,
        mask,
        isLast,
        dist,
        _commands,
        references.numCommands,
        writer,
      );
    } else {
      throw UnsupportedError('Brotli quality $quality is not supported yet');
    }

    if (bytes + 4 < (writer.position >> 3)) {
      // Larger than the input: restore the distance cache and the last bits,
      // and store it uncompressed.
      _distanceCache.setRange(0, 4, _savedDistanceCache);
      writer.buffer
        ..[0] = lastBytes
        ..[1] = lastBytes >> 8;
      writer.position = lastBytesBits;
      storeUncompressedMetaBlock(isLast, data, wrappedLastFlushPos, mask, bytes, writer);
    }
  }
}

/// `ShouldCompress`: whether the meta-block is worth compressing, judging by
/// its commands and the entropy of a sample of its literals.
bool _shouldCompress(Uint8List data, int mask, int lastFlushPos, int bytes, int numLiterals, int numCommands) {
  if (bytes <= 2) {
    return false;
  }

  if (numCommands < (bytes >> 8) + 2 && numLiterals > 0.99 * bytes) {
    const sampleRate = 13;
    const minEntropy = 7.92;
    const invSampleRate = 1.0 / 13.0;
    final histogram = Uint32List(256);
    final bitCostThreshold = bytes * minEntropy * invSampleRate;
    final t = (bytes + sampleRate - 1) ~/ sampleRate;
    var pos = lastFlushPos & 0xFFFFFFFF;

    for (var i = 0; i < t; i++) {
      histogram[data[pos & mask]]++;
      pos = (pos + sampleRate) & 0xFFFFFFFF;
    }

    if (bitsEntropy(histogram, 256) > bitCostThreshold) {
      return false;
    }
  }

  return true;
}

/// `ComputeLgBlock`.
int _computeLgBlock(int quality, int windowBits) {
  if (quality < _minQualityForBlockSplit) {
    return 14;
  }

  if (quality >= 9 && windowBits > 16) {
    return min(18, windowBits);
  }

  return 16;
}
