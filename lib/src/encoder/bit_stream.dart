// Meta-block storage of the general encoder, ported from
// c/enc/brotli_bit_stream.c of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';
import 'command.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';
import 'hash.dart';
import 'metablock.dart';
import 'tables.dart';

const numLiteralSymbols = 256;
const numHistogramDistanceSymbols = 544;

/// The distance alphabet for npostfix = 0 and ndirect = 0, with large windows.
const maxSimpleDistanceAlphabetSize = 140;

const _maxHuffmanTreeSize = 2 * numCommandSymbols + 1;

/// A histogram of symbols, and their total.
final class Histogram {
  Histogram(int size) : data = Uint32List(size);

  final Uint32List data;
  int totalCount = 0;

  /// The estimated cost of the histogram in bits, for clustering.
  double bitCost = double.infinity;

  void add(int symbol) {
    data[symbol]++;
    totalCount++;
  }

  /// `HistogramAddVector`.
  void addVector(Uint16List values, int start, int count) {
    for (var i = start; i < start + count; i++) {
      data[values[i]]++;
    }

    totalCount += count;
  }

  void clear() {
    data.fillRange(0, data.length, 0);
    totalCount = 0;
    bitCost = double.infinity;
  }
}

/// `BrotliEncodeMlen`, as (bits, number of bits, MNIBBLES - 4).
(int, int, int) _encodeMlen(int length) {
  final lg = length == 1 ? 1 : log2FloorNonZero(length - 1) + 1;
  final mnibbles = (lg < 16 ? 16 : lg + 3) ~/ 4;

  return (length - 1, mnibbles * 4, mnibbles - 4);
}

/// `StoreCompressedMetaBlockHeader`.
void storeCompressedMetaBlockHeader(bool isFinalBlock, int length, BitWriter writer) {
  // ISLAST, then ISEMPTY.
  writer.writeBits(1, isFinalBlock ? 1 : 0);

  if (isFinalBlock) {
    writer.writeBits(1, 0);
  }

  final (lengthBits, numLengthBits, nibblesBits) = _encodeMlen(length);

  writer
    ..writeBits(2, nibblesBits)
    ..writeBits(numLengthBits, lengthBits);

  if (!isFinalBlock) {
    // ISUNCOMPRESSED.
    writer.writeBits(1, 0);
  }
}

/// `BrotliStoreUncompressedMetaBlockHeader`.
void _storeUncompressedMetaBlockHeader(int length, BitWriter writer) {
  final (lengthBits, numLengthBits, nibblesBits) = _encodeMlen(length);

  writer
    // An uncompressed meta-block can't be the last one.
    ..writeBits(1, 0)
    ..writeBits(2, nibblesBits)
    ..writeBits(numLengthBits, lengthBits)
    // ISUNCOMPRESSED.
    ..writeBits(1, 1);
}

/// `JumpToByteBoundary`.
void jumpToByteBoundary(BitWriter writer) => writer.alignToByte();

/// `StoreCommandExtra`.
void _storeCommandExtra(Commands commands, int i, BitWriter writer) {
  final copyLenCode = commands.copyLengthCodeOf(i);
  final insertLength = commands.insertLen[i];
  final insertCode = insertLengthCode(insertLength);
  final copyCode = copyLengthCode(copyLenCode);
  final insertNumExtra = insertExtra[insertCode];
  final insertExtraValue = insertLength - insertBase[insertCode];
  final copyExtraValue = copyLenCode - copyBase[copyCode];

  if (hasWideLoads) {
    writer.writeBits(insertNumExtra + copyExtra[copyCode], insertExtraValue | (copyExtraValue << insertNumExtra));
    return;
  }

  // Up to 24 + 24 bits: written in two parts, as JavaScript shifts are 32-bit.
  writer
    ..writeBits(insertNumExtra, insertExtraValue)
    ..writeBits(copyExtra[copyCode], copyExtraValue);
}

/// `BuildHistograms`.
void _buildHistograms(
  Uint8List input,
  int startPosition,
  int mask,
  Commands commands,
  int numCommands,
  Histogram literals,
  Histogram commandHistogram,
  Histogram distances,
) {
  var pos = startPosition;

  for (var i = 0; i < numCommands; i++) {
    commandHistogram.add(commands.cmdPrefix[i]);

    for (var j = commands.insertLen[i]; j != 0; j--) {
      literals.add(input[pos & mask]);
      pos++;
    }

    final copyLength = commands.copyLength(i);

    pos += copyLength;

    if (copyLength != 0 && commands.cmdPrefix[i] >= 128) {
      distances.add(commands.distPrefix[i] & 0x3FF);
    }
  }
}

/// `StoreDataWithHuffmanCodes`.
void _storeDataWithHuffmanCodes(
  Uint8List input,
  int startPosition,
  int mask,
  Commands commands,
  int numCommands,
  Uint8List literalDepth,
  Uint16List literalBits,
  Uint8List commandDepth,
  Uint16List commandBits,
  Uint8List distanceDepth,
  Uint16List distanceBits,
  BitWriter writer,
) {
  final cmdPrefix = commands.cmdPrefix;
  final insertLen = commands.insertLen;
  final distPrefix = commands.distPrefix;
  var pos = startPosition;

  for (var i = 0; i < numCommands; i++) {
    final commandCode = cmdPrefix[i];

    writer.writeBits(commandDepth[commandCode], commandBits[commandCode]);
    _storeCommandExtra(commands, i, writer);

    final end = pos + insertLen[i];

    if (hasWideLoads) {
      // Three literals, of at most 15 bits each, in a write.
      for (; pos + 3 <= end; pos += 3) {
        final l0 = input[pos & mask];
        final l1 = input[(pos + 1) & mask];
        final l2 = input[(pos + 2) & mask];
        final depth0 = literalDepth[l0];
        final depth1 = depth0 + literalDepth[l1];

        writer.writeBits(
          depth1 + literalDepth[l2],
          literalBits[l0] | (literalBits[l1] << depth0) | (literalBits[l2] << depth1),
        );
      }
    }

    for (; pos < end; pos++) {
      final literal = input[pos & mask];
      writer.writeBits(literalDepth[literal], literalBits[literal]);
    }

    final copyLength = commands.copyLength(i);

    pos += copyLength;

    if (copyLength != 0 && commandCode >= 128) {
      final prefix = distPrefix[i];
      final distanceCode = prefix & 0x3FF;

      writer
        ..writeBits(distanceDepth[distanceCode], distanceBits[distanceCode])
        ..writeBits(prefix >> 10, commands.distExtra[i]);
    }
  }
}

// The static codes, as the lists of the codes built for a meta-block, so that
// [_storeDataWithHuffmanCodes] reads lists of a single type.
final _staticCommandCodeDepth = Uint8List.fromList(staticCommandCodeDepth);
final _staticCommandCodeBits = Uint16List.fromList(staticCommandCodeBits);
final _staticDistanceCodeDepth = Uint8List.fromList(staticDistanceCodeDepth);
final _staticDistanceCodeBits = Uint16List.fromList(staticDistanceCodeBits);

/// `StoreSimpleHuffmanTree`.
void storeSimpleHuffmanTree(Uint8List depths, List<int> symbols, int numSymbols, int maxBits, BitWriter writer) {
  // 1 means a simple Huffman code.
  writer
    ..writeBits(2, 1)
    ..writeBits(2, numSymbols - 1);

  // Sort by depth.
  for (var i = 0; i < numSymbols; i++) {
    for (var j = i + 1; j < numSymbols; j++) {
      if (depths[symbols[j]] < depths[symbols[i]]) {
        final t = symbols[j];
        symbols[j] = symbols[i];
        symbols[i] = t;
      }
    }
  }

  for (var i = 0; i < numSymbols; i++) {
    writer.writeBits(maxBits, symbols[i]);
  }

  if (numSymbols == 4) {
    // Tree select.
    writer.writeBits(1, depths[symbols[0]] == 1 ? 1 : 0);
  }
}

/// `BuildAndStoreHuffmanTree`: builds a Huffman code of
/// `histogram[0:histogramLength]` into [depth] and [bits], and stores it.
void buildAndStoreHuffmanTree(
  Uint32List histogram,
  int histogramLength,
  int alphabetSize,
  HuffmanTreePool tree,
  Uint8List depth,
  Uint16List bits,
  BitWriter writer,
) {
  var count = 0;
  final s4 = [0, 0, 0, 0];

  for (var i = 0; i < histogramLength; i++) {
    if (histogram[i] != 0) {
      if (count < 4) {
        s4[count] = i;
      } else if (count > 4) {
        break;
      }

      count++;
    }
  }

  var maxBits = 0;

  for (var counter = alphabetSize - 1; counter != 0; counter >>= 1) {
    maxBits++;
  }

  if (count <= 1) {
    writer
      ..writeBits(4, 1)
      ..writeBits(maxBits, s4[0]);
    depth[s4[0]] = 0;
    bits[s4[0]] = 0;
    return;
  }

  depth.fillRange(0, histogramLength, 0);
  createHuffmanTree(histogram, 0, histogramLength, 15, tree, depth, 0);
  convertBitDepthsToSymbols(depth, 0, histogramLength, bits, 0);

  if (count <= 4) {
    storeSimpleHuffmanTree(depth, s4, count, maxBits, writer);
  } else {
    storeHuffmanTree(depth, 0, histogramLength, tree, writer);
  }
}

/// The buffers of a meta-block (`MetablockArena`).
final class MetaBlockArena {
  final literalHistogram = Histogram(numLiteralSymbols);
  final commandHistogram = Histogram(numCommandSymbols);
  final distanceHistogram = Histogram(numHistogramDistanceSymbols);
  final literalDepth = Uint8List(numLiteralSymbols);
  final literalBits = Uint16List(numLiteralSymbols);
  final commandDepth = Uint8List(numCommandSymbols);
  final commandBits = Uint16List(numCommandSymbols);
  final distanceDepth = Uint8List(numHistogramDistanceSymbols);
  final distanceBits = Uint16List(numHistogramDistanceSymbols);
  final tree = HuffmanTreePool(_maxHuffmanTreeSize);
}

/// `BrotliStoreMetaBlockTrivial`: a meta-block with a Huffman code for each
/// alphabet, and no block splits nor contexts (quality 3).
void storeMetaBlockTrivial(
  MetaBlockArena arena,
  Uint8List input,
  int startPosition,
  int length,
  int mask,
  bool isLast,
  DistanceParams dist,
  Commands commands,
  int numCommands,
  BitWriter writer,
) {
  storeCompressedMetaBlockHeader(isLast, length, writer);

  arena.literalHistogram.clear();
  arena.commandHistogram.clear();
  arena.distanceHistogram.clear();
  _buildHistograms(
    input,
    startPosition,
    mask,
    commands,
    numCommands,
    arena.literalHistogram,
    arena.commandHistogram,
    arena.distanceHistogram,
  );

  writer.writeBits(13, 0);

  buildAndStoreHuffmanTree(
    arena.literalHistogram.data,
    numLiteralSymbols,
    numLiteralSymbols,
    arena.tree,
    arena.literalDepth,
    arena.literalBits,
    writer,
  );
  buildAndStoreHuffmanTree(
    arena.commandHistogram.data,
    numCommandSymbols,
    numCommandSymbols,
    arena.tree,
    arena.commandDepth,
    arena.commandBits,
    writer,
  );
  buildAndStoreHuffmanTree(
    arena.distanceHistogram.data,
    maxSimpleDistanceAlphabetSize,
    dist.alphabetSizeMax,
    arena.tree,
    arena.distanceDepth,
    arena.distanceBits,
    writer,
  );
  _storeDataWithHuffmanCodes(
    input,
    startPosition,
    mask,
    commands,
    numCommands,
    arena.literalDepth,
    arena.literalBits,
    arena.commandDepth,
    arena.commandBits,
    arena.distanceDepth,
    arena.distanceBits,
    writer,
  );

  if (isLast) {
    jumpToByteBoundary(writer);
  }
}

/// `BrotliStoreMetaBlockFast`: like [storeMetaBlockTrivial], with static
/// codes for commands and distances when there are few commands, and Huffman
/// codes built with [buildAndStoreHuffmanTreeFast] otherwise (quality 2).
void storeMetaBlockFast(
  MetaBlockArena arena,
  Uint8List input,
  int startPosition,
  int length,
  int mask,
  bool isLast,
  DistanceParams dist,
  Commands commands,
  int numCommands,
  BitWriter writer,
) {
  final numDistanceSymbols = dist.alphabetSizeMax;
  final distanceAlphabetBits = log2FloorNonZero(numDistanceSymbols - 1) + 1;

  storeCompressedMetaBlockHeader(isLast, length, writer);
  writer.writeBits(13, 0);

  if (numCommands <= 128) {
    final histogram = Uint32List(numLiteralSymbols);
    var pos = startPosition;
    var numLiterals = 0;

    for (var i = 0; i < numCommands; i++) {
      for (var j = commands.insertLen[i]; j != 0; j--) {
        histogram[input[pos & mask]]++;
        pos++;
      }

      numLiterals += commands.insertLen[i];
      pos += commands.copyLength(i);
    }

    buildAndStoreHuffmanTreeFast(arena.tree, histogram, numLiterals, 8, arena.literalDepth, arena.literalBits, writer);

    // `StoreStaticCommandHuffmanTree`: 0x0092624416307003 in 56 bits, then 3
    // zero bits.
    writer
      ..writeBits(32, 0x16307003)
      ..writeBits(24, 0x926244)
      ..writeBits(3, 0)
      // `StoreStaticDistanceHuffmanTree`.
      ..writeBits(28, 0x0369DC03);

    _storeDataWithHuffmanCodes(
      input,
      startPosition,
      mask,
      commands,
      numCommands,
      arena.literalDepth,
      arena.literalBits,
      _staticCommandCodeDepth,
      _staticCommandCodeBits,
      _staticDistanceCodeDepth,
      _staticDistanceCodeBits,
      writer,
    );
  } else {
    arena.literalHistogram.clear();
    arena.commandHistogram.clear();
    arena.distanceHistogram.clear();
    _buildHistograms(
      input,
      startPosition,
      mask,
      commands,
      numCommands,
      arena.literalHistogram,
      arena.commandHistogram,
      arena.distanceHistogram,
    );
    buildAndStoreHuffmanTreeFast(
      arena.tree,
      arena.literalHistogram.data,
      arena.literalHistogram.totalCount,
      8,
      arena.literalDepth,
      arena.literalBits,
      writer,
    );
    buildAndStoreHuffmanTreeFast(
      arena.tree,
      arena.commandHistogram.data,
      arena.commandHistogram.totalCount,
      10,
      arena.commandDepth,
      arena.commandBits,
      writer,
    );
    buildAndStoreHuffmanTreeFast(
      arena.tree,
      arena.distanceHistogram.data,
      arena.distanceHistogram.totalCount,
      distanceAlphabetBits,
      arena.distanceDepth,
      arena.distanceBits,
      writer,
    );
    _storeDataWithHuffmanCodes(
      input,
      startPosition,
      mask,
      commands,
      numCommands,
      arena.literalDepth,
      arena.literalBits,
      arena.commandDepth,
      arena.commandBits,
      arena.distanceDepth,
      arena.distanceBits,
      writer,
    );
  }

  if (isLast) {
    jumpToByteBoundary(writer);
  }
}

/// `BrotliStoreUncompressedMetaBlock`: `input[position:position+length]`
/// (wrapping at the end of the ring buffer), stored as is.
void storeUncompressedMetaBlock(
  bool isFinalBlock,
  Uint8List input,
  int position,
  int mask,
  int length,
  BitWriter writer,
) {
  var maskedPos = position & mask;

  _storeUncompressedMetaBlockHeader(length, writer);
  jumpToByteBoundary(writer);

  if (maskedPos + length > mask + 1) {
    final length1 = mask + 1 - maskedPos;

    writer.writeBytes(input, maskedPos, maskedPos + length1);
    length -= length1;
    maskedPos = 0;
  }

  writer.writeBytes(input, maskedPos, maskedPos + length);

  // An uncompressed meta-block can't be the last one: add an empty one.
  if (isFinalBlock) {
    writer
      ..writeBits(1, 1)
      ..writeBits(1, 1);
    jumpToByteBoundary(writer);
  }
}

/// The ranges of the block length prefix codes (`_kBrotliPrefixCodeRanges`),
/// as offset and number of extra bits.
const _blockLengthOffsets = [
  1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, //
  8433, 16625, //
];
const _blockLengthExtraBits = [2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24];
const _numBlockLengthSymbols = 26;
const _maxBlockTypeSymbols = 256 + 2;
const _maxContextMapSymbols = 256 + 16;
const _literalContextBits = 6;
const _distanceContextBits = 2;

/// `BlockLengthPrefixCode`.
int _blockLengthPrefixCode(int length) {
  var code = length >= 177 ? (length >= 753 ? 20 : 14) : (length >= 41 ? 7 : 0);

  while (code < _numBlockLengthSymbols - 1 && length >= _blockLengthOffsets[code + 1]) {
    code++;
  }

  return code;
}

/// `BlockTypeCodeCalculator`.
final class _BlockTypeCodeCalculator {
  var _lastType = 1;
  var _secondLastType = 0;

  /// `NextBlockTypeCode`.
  int next(int type) {
    final typeCode = type == _lastType + 1
        ? 1
        : type == _secondLastType
        ? 0
        : type + 2;

    _secondLastType = _lastType;
    _lastType = type;
    return typeCode;
  }
}

/// `StoreVarLenUint8`: a number from 0 to 255.
void _storeVarLenUint8(int n, BitWriter writer) {
  if (n == 0) {
    writer.writeBits(1, 0);
  } else {
    final nbits = log2FloorNonZero(n);

    writer
      ..writeBits(1, 1)
      ..writeBits(3, nbits)
      ..writeBits(nbits, n - (1 << nbits));
  }
}

/// The codes of the block switches of a category (`BlockSplitCode`).
final class _BlockSplitCode {
  final calculator = _BlockTypeCodeCalculator();
  final typeDepths = Uint8List(_maxBlockTypeSymbols);
  final typeBits = Uint16List(_maxBlockTypeSymbols);
  final lengthDepths = Uint8List(_numBlockLengthSymbols);
  final lengthBits = Uint16List(_numBlockLengthSymbols);

  /// `StoreBlockSwitch`.
  void storeBlockSwitch(int blockLength, int blockType, bool isFirstBlock, BitWriter writer) {
    final typeCode = calculator.next(blockType);

    if (!isFirstBlock) {
      writer.writeBits(typeDepths[typeCode], typeBits[typeCode]);
    }

    final lengthCode = _blockLengthPrefixCode(blockLength);

    writer
      ..writeBits(lengthDepths[lengthCode], lengthBits[lengthCode])
      ..writeBits(_blockLengthExtraBits[lengthCode], blockLength - _blockLengthOffsets[lengthCode]);
  }
}

/// The encoding of one category: literals, commands or distances
/// (`BlockEncoder`).
final class _BlockEncoder {
  _BlockEncoder(this._histogramLength, this._split) : _blockLength = _split.numBlocks == 0 ? 0 : _split.lengths[0];

  final int _histogramLength;
  final BlockSplit _split;
  final _code = _BlockSplitCode();
  var _blockIndex = 0;
  int _blockLength;
  var _entropyIndex = 0;
  Uint8List _depths = Uint8List(0);
  Uint16List _bits = Uint16List(0);

  /// `BuildAndStoreBlockSwitchEntropyCodes` (`BuildAndStoreBlockSplitCode`).
  void buildAndStoreBlockSwitchEntropyCodes(HuffmanTreePool tree, BitWriter writer) {
    final split = _split;
    final numTypes = split.numTypes;
    final typeHistogram = Uint32List(_maxBlockTypeSymbols);
    final lengthHistogram = Uint32List(_numBlockLengthSymbols);
    final calculator = _BlockTypeCodeCalculator();

    for (var i = 0; i < split.numBlocks; i++) {
      final typeCode = calculator.next(split.types[i]);

      if (i != 0) {
        typeHistogram[typeCode]++;
      }

      lengthHistogram[_blockLengthPrefixCode(split.lengths[i])]++;
    }

    _storeVarLenUint8(numTypes - 1, writer);

    if (numTypes > 1) {
      buildAndStoreHuffmanTree(
        typeHistogram,
        numTypes + 2,
        numTypes + 2,
        tree,
        _code.typeDepths,
        _code.typeBits,
        writer,
      );
      buildAndStoreHuffmanTree(
        lengthHistogram,
        _numBlockLengthSymbols,
        _numBlockLengthSymbols,
        tree,
        _code.lengthDepths,
        _code.lengthBits,
        writer,
      );
      _code.storeBlockSwitch(split.lengths[0], split.types[0], true, writer);
    }
  }

  /// `BuildAndStoreEntropyCodes`: a Huffman code for each histogram.
  void buildAndStoreEntropyCodes(List<Histogram> histograms, int alphabetSize, HuffmanTreePool pool, BitWriter writer) {
    final tableSize = histograms.length * _histogramLength;

    _depths = Uint8List(tableSize);
    _bits = Uint16List(tableSize);

    for (var i = 0; i < histograms.length; i++) {
      final ix = i * _histogramLength;

      buildAndStoreHuffmanTree(
        histograms[i].data,
        _histogramLength,
        alphabetSize,
        pool,
        Uint8List.sublistView(_depths, ix),
        Uint16List.sublistView(_bits, ix),
        writer,
      );
    }
  }

  void _nextBlock(BitWriter writer, int contextShift) {
    final blockIndex = ++_blockIndex;
    final blockLength = _split.lengths[blockIndex];
    final blockType = _split.types[blockIndex];

    _blockLength = blockLength;
    _entropyIndex = contextShift < 0 ? blockType * _histogramLength : blockType << contextShift;
    _code.storeBlockSwitch(blockLength, blockType, false, writer);
  }

  /// `StoreSymbol`.
  void storeSymbol(int symbol, BitWriter writer) {
    if (_blockLength == 0) {
      _nextBlock(writer, -1);
    }

    _blockLength--;

    final ix = _entropyIndex + symbol;
    writer.writeBits(_depths[ix], _bits[ix]);
  }

  /// `StoreSymbolWithContext`.
  void storeSymbolWithContext(int symbol, int context, Uint32List contextMap, BitWriter writer, int contextBits) {
    if (_blockLength == 0) {
      _nextBlock(writer, contextBits);
    }

    _blockLength--;

    final histogramIndex = contextMap[_entropyIndex + context];
    final ix = histogramIndex * _histogramLength + symbol;
    writer.writeBits(_depths[ix], _bits[ix]);
  }
}

/// `StoreTrivialContextMap`: a context map where the histogram is the block
/// type.
void _storeTrivialContextMap(int numTypes, int contextBits, HuffmanTreePool tree, BitWriter writer) {
  _storeVarLenUint8(numTypes - 1, writer);

  if (numTypes > 1) {
    final repeatCode = contextBits - 1;
    final repeatBits = (1 << repeatCode) - 1;
    final alphabetSize = numTypes + repeatCode;
    final histogram = Uint32List(_maxContextMapSymbols);
    final depths = Uint8List(_maxContextMapSymbols);
    final bits = Uint16List(_maxContextMapSymbols);

    // RLEMAX.
    writer
      ..writeBits(1, 1)
      ..writeBits(4, repeatCode - 1);
    histogram[repeatCode] = numTypes;
    histogram[0] = 1;

    for (var i = contextBits; i < alphabetSize; i++) {
      histogram[i] = 1;
    }

    buildAndStoreHuffmanTree(histogram, alphabetSize, alphabetSize, tree, depths, bits, writer);

    for (var i = 0; i < numTypes; i++) {
      final code = i == 0 ? 0 : i + contextBits - 1;

      writer
        ..writeBits(depths[code], bits[code])
        ..writeBits(depths[repeatCode], bits[repeatCode])
        ..writeBits(repeatCode, repeatBits);
    }

    // IMTF (inverse move-to-front).
    writer.writeBits(1, 1);
  }
}

/// `MoveToFrontTransform`.
void _moveToFrontTransform(Uint32List input, int size, Uint32List output) {
  if (size == 0) {
    return;
  }

  var maxValue = input[0];

  for (var i = 1; i < size; i++) {
    if (input[i] > maxValue) {
      maxValue = input[i];
    }
  }

  final mtf = Uint8List(256);

  for (var i = 0; i <= maxValue; i++) {
    mtf[i] = i;
  }

  final mtfSize = maxValue + 1;

  for (var i = 0; i < size; i++) {
    var index = 0;

    while (index < mtfSize && mtf[index] != input[i]) {
      index++;
    }

    output[i] = index;

    final value = mtf[index];

    for (var k = index; k != 0; k--) {
      mtf[k] = mtf[k - 1];
    }

    mtf[0] = value;
  }
}

/// `RunLengthCodeZeros`: replaces the runs of zeros of `v[0:inSize]` by a
/// prefix code of their length (low 9 bits) and extra bits, and shifts the
/// other values by the largest prefix, at most [maxRunLengthPrefix]. Returns
/// the number of symbols and the largest prefix.
(int, int) _runLengthCodeZeros(int inSize, Uint32List v, int maxRunLengthPrefix) {
  var maxReps = 0;

  for (var i = 0; i < inSize;) {
    var reps = 0;

    for (; i < inSize && v[i] != 0; i++) {}

    for (; i < inSize && v[i] == 0; i++) {
      reps++;
    }

    if (reps > maxReps) {
      maxReps = reps;
    }
  }

  var maxPrefix = maxReps > 0 ? log2FloorNonZero(maxReps) : 0;

  if (maxPrefix > maxRunLengthPrefix) {
    maxPrefix = maxRunLengthPrefix;
  }

  var outSize = 0;

  for (var i = 0; i < inSize;) {
    if (v[i] != 0) {
      v[outSize++] = v[i] + maxPrefix;
      i++;
    } else {
      var reps = 1;

      for (var k = i + 1; k < inSize && v[k] == 0; k++) {
        reps++;
      }

      i += reps;

      while (reps != 0) {
        if (reps < (2 << maxPrefix)) {
          final runLengthPrefix = log2FloorNonZero(reps);
          final extraBits = reps - (1 << runLengthPrefix);

          v[outSize++] = runLengthPrefix + (extraBits << 9);
          break;
        } else {
          final extraBits = (1 << maxPrefix) - 1;

          v[outSize++] = maxPrefix + (extraBits << 9);
          reps -= (2 << maxPrefix) - 1;
        }
      }
    }
  }

  return (outSize, maxPrefix);
}

/// `EncodeContextMap`.
void _encodeContextMap(
  Uint32List contextMap,
  int contextMapSize,
  int numClusters,
  HuffmanTreePool tree,
  BitWriter writer,
) {
  _storeVarLenUint8(numClusters - 1, writer);

  if (numClusters == 1) {
    return;
  }

  final rleSymbols = Uint32List(contextMapSize);

  _moveToFrontTransform(contextMap, contextMapSize, rleSymbols);

  final (numRleSymbols, maxRunLengthPrefix) = _runLengthCodeZeros(contextMapSize, rleSymbols, 6);
  final histogram = Uint32List(_maxContextMapSymbols);
  final depths = Uint8List(_maxContextMapSymbols);
  final bits = Uint16List(_maxContextMapSymbols);

  for (var i = 0; i < numRleSymbols; i++) {
    histogram[rleSymbols[i] & 0x1FF]++;
  }

  final useRle = maxRunLengthPrefix > 0;

  writer.writeBits(1, useRle ? 1 : 0);

  if (useRle) {
    writer.writeBits(4, maxRunLengthPrefix - 1);
  }

  buildAndStoreHuffmanTree(
    histogram,
    numClusters + maxRunLengthPrefix,
    numClusters + maxRunLengthPrefix,
    tree,
    depths,
    bits,
    writer,
  );

  for (var i = 0; i < numRleSymbols; i++) {
    final rleSymbol = rleSymbols[i] & 0x1FF;
    final extraBitsValue = rleSymbols[i] >> 9;

    writer.writeBits(depths[rleSymbol], bits[rleSymbol]);

    if (rleSymbol > 0 && rleSymbol <= maxRunLengthPrefix) {
      writer.writeBits(rleSymbol, extraBitsValue);
    }
  }

  // Use move-to-front.
  writer.writeBits(1, 1);
}

/// `BrotliStoreMetaBlock`: a meta-block with block splits, context maps and
/// a Huffman code per histogram (qualities 4 and up).
void storeMetaBlock(
  Uint8List input,
  int startPosition,
  int length,
  int mask,
  int prevByte,
  int prevByte2,
  bool isLast,
  DistanceParams dist,
  int literalContextMode,
  Int32List contextLookup,
  Commands commands,
  int numCommands,
  MetaBlockSplit mb,
  BitWriter writer,
) {
  var pos = startPosition;
  final numDistanceSymbols = dist.alphabetSizeMax;
  final numEffectiveDistanceSymbols = dist.alphabetSizeLimit;
  final lookupOffset = literalContextMode << 9;
  final tree = HuffmanTreePool(_maxHuffmanTreeSize);

  storeCompressedMetaBlockHeader(isLast, length, writer);

  final literalEncoder = _BlockEncoder(numLiteralSymbols, mb.literalSplit);
  final commandEncoder = _BlockEncoder(numCommandSymbols, mb.commandSplit);
  final distanceEncoder = _BlockEncoder(numEffectiveDistanceSymbols, mb.distanceSplit);

  literalEncoder.buildAndStoreBlockSwitchEntropyCodes(tree, writer);
  commandEncoder.buildAndStoreBlockSwitchEntropyCodes(tree, writer);
  distanceEncoder.buildAndStoreBlockSwitchEntropyCodes(tree, writer);

  writer
    ..writeBits(2, dist.postfixBits)
    ..writeBits(4, dist.numDirectCodes >> dist.postfixBits);

  for (var i = 0; i < mb.literalSplit.numTypes; i++) {
    writer.writeBits(2, literalContextMode);
  }

  if (mb.literalContextMap.isEmpty) {
    _storeTrivialContextMap(mb.literalHistograms.length, _literalContextBits, tree, writer);
  } else {
    _encodeContextMap(mb.literalContextMap, mb.literalContextMap.length, mb.literalHistograms.length, tree, writer);
  }

  if (mb.distanceContextMap.isEmpty) {
    _storeTrivialContextMap(mb.distanceHistograms.length, _distanceContextBits, tree, writer);
  } else {
    _encodeContextMap(mb.distanceContextMap, mb.distanceContextMap.length, mb.distanceHistograms.length, tree, writer);
  }

  literalEncoder.buildAndStoreEntropyCodes(mb.literalHistograms, numLiteralSymbols, tree, writer);
  commandEncoder.buildAndStoreEntropyCodes(mb.commandHistograms, numCommandSymbols, tree, writer);
  distanceEncoder.buildAndStoreEntropyCodes(mb.distanceHistograms, numDistanceSymbols, tree, writer);

  for (var i = 0; i < numCommands; i++) {
    commandEncoder.storeSymbol(commands.cmdPrefix[i], writer);
    _storeCommandExtra(commands, i, writer);

    if (mb.literalContextMap.isEmpty) {
      for (var j = commands.insertLen[i]; j != 0; j--) {
        literalEncoder.storeSymbol(input[pos & mask], writer);
        pos++;
      }
    } else {
      for (var j = commands.insertLen[i]; j != 0; j--) {
        final context = contextLookup[lookupOffset + prevByte] | contextLookup[lookupOffset + 256 + prevByte2];
        final literal = input[pos & mask];

        literalEncoder.storeSymbolWithContext(literal, context, mb.literalContextMap, writer, _literalContextBits);
        prevByte2 = prevByte;
        prevByte = literal;
        pos++;
      }
    }

    final copyLength = commands.copyLength(i);

    pos += copyLength;

    if (copyLength != 0) {
      prevByte2 = input[(pos - 2) & mask];
      prevByte = input[(pos - 1) & mask];

      if (commands.cmdPrefix[i] >= 128) {
        final distanceCode = commands.distPrefix[i] & 0x3FF;

        if (mb.distanceContextMap.isEmpty) {
          distanceEncoder.storeSymbol(distanceCode, writer);
        } else {
          distanceEncoder.storeSymbolWithContext(
            distanceCode,
            commands.distanceContext(i),
            mb.distanceContextMap,
            writer,
            _distanceContextBits,
          );
        }

        writer.writeBits(commands.distPrefix[i] >> 10, commands.distExtra[i]);
      }
    }
  }

  if (isLast) {
    jumpToByteBoundary(writer);
  }
}
