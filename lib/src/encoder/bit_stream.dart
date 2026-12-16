// Meta-block storage of the general encoder, ported from
// c/enc/brotli_bit_stream.c of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';
import 'command.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';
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

  void add(int symbol) {
    data[symbol]++;
    totalCount++;
  }

  void clear() {
    data.fillRange(0, data.length, 0);
    totalCount = 0;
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
  List<int> literalDepth,
  List<int> literalBits,
  List<int> commandDepth,
  List<int> commandBits,
  List<int> distanceDepth,
  List<int> distanceBits,
  BitWriter writer,
) {
  var pos = startPosition;

  for (var i = 0; i < numCommands; i++) {
    final commandCode = commands.cmdPrefix[i];

    writer.writeBits(commandDepth[commandCode], commandBits[commandCode]);
    _storeCommandExtra(commands, i, writer);

    for (var j = commands.insertLen[i]; j != 0; j--) {
      final literal = input[pos & mask];
      writer.writeBits(literalDepth[literal], literalBits[literal]);
      pos++;
    }

    final copyLength = commands.copyLength(i);

    pos += copyLength;

    if (copyLength != 0 && commandCode >= 128) {
      final distanceCode = commands.distPrefix[i] & 0x3FF;

      writer
        ..writeBits(distanceDepth[distanceCode], distanceBits[distanceCode])
        ..writeBits(commands.distPrefix[i] >> 10, commands.distExtra[i]);
    }
  }
}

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
      staticCommandCodeDepth,
      staticCommandCodeBits,
      staticDistanceCodeDepth,
      staticDistanceCodeBits,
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
