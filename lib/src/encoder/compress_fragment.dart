// Quality 0: one-pass compression of an input fragment, ported from
// c/enc/compress_fragment.c of the reference encoder. When a backward match is
// found, the command and literal codes are emitted immediately, with prefix
// codes built from the previous fragment.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';
import 'fragment.dart';
import 'hash.dart';
import 'hasher.dart' show matchLengthWithin;

/// The state kept between the fragments of a stream (`BrotliOnePassArena`).
final class OnePassArena {
  OnePassArena() {
    cmdDepth.setAll(0, _defaultCommandDepths);
    cmdBits.setAll(0, _defaultCommandBits);
    cmdCode.setAll(0, _defaultCommandCode);
    cmdCodeNumBits = _defaultCommandCodeNumBits;
  }

  final litDepth = Uint8List(256);
  final litBits = Uint16List(256);

  /// Command and distance prefix codes (64 symbols each, back to back) used
  /// for the next block. The command prefix code is over a smaller alphabet:
  ///  - 0 to 15: insert length code 0, copy length code 0 to 15, same
  ///    distance;
  ///  - 16 to 39: insert length code 0, copy length code 0 to 23;
  ///  - 40 to 63: insert length code 0 to 23, copy length code 0.
  final cmdDepth = Uint8List(128);
  final cmdBits = Uint16List(128);
  final cmdHisto = Uint32List(128);

  /// The compressed form of the command and distance prefix codes for the
  /// next block.
  final cmdCode = Uint8List(512 + 8);
  int cmdCodeNumBits = 0;

  final tree = HuffmanTreePool(2 * 256 + 1);
  final histogram = Uint32List(256);
  final tmpDepth = Uint8List(numCommandSymbols);
  final tmpBits = Uint16List(64);
}

const _maxDistance = (1 << 18) - 16;

const _cmdHistoSeed = [
  0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 1, 1, //
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, //
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, //
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, //
  1, 1, 1, 1, 0, 0, 0, 0, //
];

/// The hash of the 5 bytes at [p] (`Hash`).
///
/// Where [hasWideLoads], 8 bytes are read, here and in [_isMatch], which the
/// margin kept at the end of the input leaves room for.
int _hash(Uint8List data, ByteData view, int p, int tableBits) => hasWideLoads
    ? ((view.getUint64(p, Endian.little) << 24) * hashMul32) >>> (64 - tableBits)
    : hash5(data, p, tableBits);

/// Whether the 5 bytes at [p1] and [p2] are equal (`IsMatch`).
bool _isMatch(Uint8List data, ByteData view, int p1, int p2) => hasWideLoads
    ? ((view.getUint64(p1, Endian.little) ^ view.getUint64(p2, Endian.little)) << 24) == 0
    : data[p1] == data[p2] &&
          data[p1 + 1] == data[p2 + 1] &&
          data[p1 + 2] == data[p2 + 2] &&
          data[p1 + 3] == data[p2 + 3] &&
          data[p1 + 4] == data[p2 + 4];

/// Builds a literal prefix code from the statistics of `data[start:start+
/// size]` before LZ77, and stores it. For long inputs, a sample is used, and
/// every literal gets a nonzero depth. Returns the estimated compression
/// ratio, in millibytes per byte (`BuildAndStoreLiteralPrefixCode`).
int _buildAndStoreLiteralPrefixCode(OnePassArena s, Uint8List data, int start, int size, BitWriter writer) {
  final histogram = s.histogram..fillRange(0, 256, 0);
  int histogramTotal;

  if (size < (1 << 15)) {
    for (var i = 0; i < size; i++) {
      histogram[data[start + i]]++;
    }

    histogramTotal = size;

    for (var i = 0; i < 256; i++) {
      // The first 11 samples weigh 3, for the balancing effect of LZ77.
      final h = histogram[i];
      final adjust = 2 * (h < 11 ? h : 11);
      histogram[i] = h + adjust;
      histogramTotal += adjust;
    }
  } else {
    const sampleRate = 29;

    for (var i = 0; i < size; i += sampleRate) {
      histogram[data[start + i]]++;
    }

    histogramTotal = (size + sampleRate - 1) ~/ sampleRate;

    for (var i = 0; i < 256; i++) {
      // 1 is added to avoid zero depths, as this is only a sample.
      final h = histogram[i];
      final adjust = 1 + 2 * (h < 11 ? h : 11);
      histogram[i] = h + adjust;
      histogramTotal += adjust;
    }
  }

  buildAndStoreHuffmanTreeFast(s.tree, histogram, histogramTotal, 8, s.litDepth, s.litBits, writer);

  var literalRatio = 0;

  for (var i = 0; i < 256; i++) {
    if (histogram[i] != 0) {
      literalRatio += histogram[i] * s.litDepth[i];
    }
  }

  return (literalRatio * 125) ~/ histogramTotal;
}

/// Builds the command and distance prefix codes from `cmdHisto` and stores
/// them (`BuildAndStoreCommandPrefixCode`).
void _buildAndStoreCommandPrefixCode(OnePassArena s, BitWriter writer) {
  final histogram = s.cmdHisto;
  final depth = s.cmdDepth;
  final bits = s.cmdBits;
  final tmpDepth = s.tmpDepth..fillRange(0, numCommandSymbols, 0);
  final tmpBits = s.tmpBits;

  createHuffmanTree(histogram, 0, 64, 15, s.tree, depth, 0);
  createHuffmanTree(histogram, 64, 64, 14, s.tree, depth, 64);

  // The symbols are in a different order than in the full alphabet, which
  // saves some branches when emitting commands.
  tmpDepth
    ..setRange(0, 24, depth)
    ..setRange(24, 32, depth, 40)
    ..setRange(32, 40, depth, 24)
    ..setRange(40, 48, depth, 48)
    ..setRange(48, 56, depth, 32)
    ..setRange(56, 64, depth, 56);
  convertBitDepthsToSymbols(tmpDepth, 0, 64, tmpBits, 0);
  bits
    ..setRange(0, 24, tmpBits)
    ..setRange(24, 32, tmpBits, 32)
    ..setRange(32, 40, tmpBits, 48)
    ..setRange(40, 48, tmpBits, 24)
    ..setRange(48, 56, tmpBits, 40)
    ..setRange(56, 64, tmpBits, 56);
  convertBitDepthsToSymbols(depth, 64, 64, bits, 64);

  // The depths of the full command alphabet.
  tmpDepth
    ..fillRange(0, 64, 0)
    ..setRange(0, 8, depth)
    ..setRange(64, 72, depth, 8)
    ..setRange(128, 136, depth, 16)
    ..setRange(192, 200, depth, 24)
    ..setRange(384, 392, depth, 32);

  for (var i = 0; i < 8; i++) {
    tmpDepth[128 + 8 * i] = depth[40 + i];
    tmpDepth[256 + 8 * i] = depth[48 + i];
    tmpDepth[448 + 8 * i] = depth[56 + i];
  }

  storeHuffmanTree(tmpDepth, 0, numCommandSymbols, s.tree, writer);
  storeHuffmanTree(depth, 64, 64, s.tree, writer);
}

/// Requires `insertLength < 6210`.
void _emitInsertLen(int insertLength, Uint8List depth, Uint16List bits, Uint32List histo, BitWriter writer) {
  if (insertLength < 6) {
    final code = insertLength + 40;
    writer.writeBits(depth[code], bits[code]);
    histo[code]++;
  } else if (insertLength < 130) {
    final tail = insertLength - 2;
    final nbits = log2FloorNonZero(tail) - 1;
    final prefix = tail >> nbits;
    final code = (nbits << 1) + prefix + 42;
    writer.writeBits2(depth[code], bits[code], nbits, tail - (prefix << nbits));
    histo[code]++;
  } else if (insertLength < 2114) {
    final tail = insertLength - 66;
    final nbits = log2FloorNonZero(tail);
    final code = nbits + 50;
    writer.writeBits2(depth[code], bits[code], nbits, tail - (1 << nbits));
    histo[code]++;
  } else {
    writer.writeBits2(depth[61], bits[61], 12, insertLength - 2114);
    histo[61]++;
  }
}

void _emitLongInsertLen(int insertLength, Uint8List depth, Uint16List bits, Uint32List histo, BitWriter writer) {
  if (insertLength < 22594) {
    writer.writeBits2(depth[62], bits[62], 14, insertLength - 6210);
    histo[62]++;
  } else {
    writer.writeBits2(depth[63], bits[63], 24, insertLength - 22594);
    histo[63]++;
  }
}

void _emitCopyLen(int copyLength, Uint8List depth, Uint16List bits, Uint32List histo, BitWriter writer) {
  if (copyLength < 10) {
    writer.writeBits(depth[copyLength + 14], bits[copyLength + 14]);
    histo[copyLength + 14]++;
  } else if (copyLength < 134) {
    final tail = copyLength - 6;
    final nbits = log2FloorNonZero(tail) - 1;
    final prefix = tail >> nbits;
    final code = (nbits << 1) + prefix + 20;
    writer.writeBits2(depth[code], bits[code], nbits, tail - (prefix << nbits));
    histo[code]++;
  } else if (copyLength < 2118) {
    final tail = copyLength - 70;
    final nbits = log2FloorNonZero(tail);
    final code = nbits + 28;
    writer.writeBits2(depth[code], bits[code], nbits, tail - (1 << nbits));
    histo[code]++;
  } else {
    writer.writeBits2(depth[39], bits[39], 24, copyLength - 2118);
    histo[39]++;
  }
}

void _emitCopyLenLastDistance(int copyLength, Uint8List depth, Uint16List bits, Uint32List histo, BitWriter writer) {
  if (copyLength < 12) {
    writer.writeBits(depth[copyLength - 4], bits[copyLength - 4]);
    histo[copyLength - 4]++;
  } else if (copyLength < 72) {
    final tail = copyLength - 8;
    final nbits = log2FloorNonZero(tail) - 1;
    final prefix = tail >> nbits;
    final code = (nbits << 1) + prefix + 4;
    writer.writeBits2(depth[code], bits[code], nbits, tail - (prefix << nbits));
    histo[code]++;
  } else if (copyLength < 136) {
    final tail = copyLength - 8;
    final code = (tail >> 5) + 30;
    writer.writeBits2(depth[code], bits[code], 5, tail & 31);
    writer.writeBits(depth[64], bits[64]);
    histo[code]++;
    histo[64]++;
  } else if (copyLength < 2120) {
    final tail = copyLength - 72;
    final nbits = log2FloorNonZero(tail);
    final code = nbits + 28;
    writer.writeBits2(depth[code], bits[code], nbits, tail - (1 << nbits));
    writer.writeBits(depth[64], bits[64]);
    histo[code]++;
    histo[64]++;
  } else {
    writer.writeBits2(depth[39], bits[39], 24, copyLength - 2120);
    writer.writeBits(depth[64], bits[64]);
    histo[39]++;
    histo[64]++;
  }
}

void _emitDistance(int distance, Uint8List depth, Uint16List bits, Uint32List histo, BitWriter writer) {
  final d = distance + 3;
  final nbits = log2FloorNonZero(d) - 1;
  final prefix = (d >> nbits) & 1;
  final offset = (2 + prefix) << nbits;
  final code = 2 * (nbits - 1) + prefix + 80;
  writer.writeBits2(depth[code], bits[code], nbits, d - offset);
  histo[code]++;
}

void _emitLiterals(Uint8List data, int start, int length, Uint8List depth, Uint16List bits, BitWriter writer) {
  var j = 0;

  if (hasWideLoads) {
    // Three literals, of at most 15 bits each, in a write.
    for (; j + 3 <= length; j += 3) {
      final l0 = data[start + j];
      final l1 = data[start + j + 1];
      final l2 = data[start + j + 2];
      final depth0 = depth[l0];
      final depth1 = depth0 + depth[l1];

      writer.writeBits(depth1 + depth[l2], bits[l0] | (bits[l1] << depth0) | (bits[l2] << depth1));
    }
  }

  for (; j < length; j++) {
    final literal = data[start + j];
    writer.writeBits(depth[literal], bits[literal]);
  }
}

/// Whether the next block should be added to the current meta-block, judging
/// by a sample of its literals and their current depths (`ShouldMergeBlock`).
bool _shouldMergeBlock(OnePassArena s, Uint8List data, int start, int length, Uint8List depths) {
  const sampleRate = 43;
  final histo = s.histogram..fillRange(0, 256, 0);

  for (var i = 0; i < length; i += sampleRate) {
    histo[data[start + i]]++;
  }

  final total = (length + sampleRate - 1) ~/ sampleRate;
  var r = (fastLog2(total) + 0.5) * total + 200;

  for (var i = 0; i < 256; i++) {
    r -= histo[i] * (depths[i] + fastLog2(histo[i]));
  }

  return r >= 0.0;
}

/// Acceptable loss for an uncompressible speedup: 2%.
const _minRatio = 980;

bool _shouldUseUncompressedMode(int metablockStart, int nextEmit, int insertLength, int literalRatio) {
  final compressed = nextEmit - metablockStart;

  if (compressed * 50 > insertLength) {
    return false;
  }

  return literalRatio > _minRatio;
}

void _compressFragmentFastImpl(
  OnePassArena s,
  Uint8List data,
  int input,
  int inputSize,
  bool isLast,
  Int32List table,
  int tableBits,
  BitWriter writer,
) {
  final view = wideView(data);
  final cmdDepth = s.cmdDepth;
  final cmdBits = s.cmdBits;
  final cmdHisto = s.cmdHisto;
  final litDepth = s.litDepth;
  final litBits = s.litBits;

  // The first byte that is not covered by a previous copy. Bytes between it
  // and the start of the next copy, or the end of the input, are emitted as
  // literals.
  var nextEmit = input;
  // The start of the first block, for positions and distances.
  final baseIp = input;

  const firstBlockSize = 3 << 15;
  const mergeBlockSize = 1 << 16;
  const inputMarginBytes = windowGap;
  const minMatchLength = 5;

  var metablockStart = input;
  var blockSize = inputSize < firstBlockSize ? inputSize : firstBlockSize;
  var totalBlockSize = blockSize;
  // The position of the MLEN field of the meta-block header, to update it if
  // the meta-block is extended.
  var mlenPosition = writer.position + 3;

  storeMetaBlockHeader(blockSize, false, writer);
  // No block splits, no contexts.
  writer.writeBits(13, 0);

  var literalRatio = _buildAndStoreLiteralPrefixCode(s, data, input, blockSize, writer);

  // The pre-compressed command and distance prefix codes.
  var i = 0;

  for (; i + 7 < s.cmdCodeNumBits; i += 8) {
    writer.writeBits(8, s.cmdCode[i >> 3]);
  }

  writer.writeBits(s.cmdCodeNumBits & 7, s.cmdCode[s.cmdCodeNumBits >> 3]);

  emitCommands:
  while (true) {
    // The command and distance histograms of this block, to build the prefix
    // codes of the next one.
    cmdHisto.setAll(0, _cmdHistoSeed);

    var ip = input;
    var lastDistance = -1;
    final ipEnd = input + blockSize;
    var isNextBlock = false;

    if (blockSize >= inputMarginBytes) {
      // For the last block, keep a 16-byte margin so that all distances are
      // at most window size - 16. For the others, a margin of 5 bytes is
      // enough not to copy past the block.
      final lengthLimit = blockSize - minMatchLength < inputSize - windowGap
          ? blockSize - minMatchLength
          : inputSize - windowGap;
      final ipLimit = input + lengthLimit;
      var nextHash = _hash(data, view, ++ip, tableBits);

      search:
      while (true) {
        // Step 1: look for a 5-byte match. After 32 bytes without a match,
        // look at every other byte, after 32 more, at every third byte, etc.
        var skip = 32;
        var nextIp = ip;
        var candidate = 0;

        trawl:
        while (true) {
          var hash = 0;

          do {
            hash = nextHash;

            final bytesBetweenHashLookups = skip++ >> 5;

            ip = nextIp;
            nextIp = ip + bytesBetweenHashLookups;

            if (nextIp > ipLimit) {
              break search;
            }

            nextHash = _hash(data, view, nextIp, tableBits);
            candidate = ip - lastDistance;

            if (_isMatch(data, view, ip, candidate) && candidate < ip) {
              table[hash] = ip - baseIp;
              break;
            }

            candidate = baseIp + table[hash];
            table[hash] = ip - baseIp;
          } while (!_isMatch(data, view, ip, candidate));

          // An unreachable candidate: keep searching.
          if (ip - candidate > _maxDistance) {
            continue trawl;
          }

          break;
        }

        // Step 2: emit the match and the literals before it, then look for a
        // match right after it.
        {
          final base = ip;
          final matched = 5 + matchLengthWithin(data, view, candidate + 5, ip + 5, ipEnd - ip - 5);
          final distance = base - candidate;
          final insert = base - nextEmit;

          ip += matched;

          if (insert < 6210) {
            _emitInsertLen(insert, cmdDepth, cmdBits, cmdHisto, writer);
          } else if (_shouldUseUncompressedMode(metablockStart, nextEmit, insert, literalRatio)) {
            emitUncompressedMetaBlock(data, metablockStart, base, mlenPosition - 3, writer);
            inputSize -= base - input;
            input = base;
            nextEmit = input;
            isNextBlock = true;
            break search;
          } else {
            _emitLongInsertLen(insert, cmdDepth, cmdBits, cmdHisto, writer);
          }

          _emitLiterals(data, nextEmit, insert, litDepth, litBits, writer);

          if (distance == lastDistance) {
            writer.writeBits(cmdDepth[64], cmdBits[64]);
            cmdHisto[64]++;
          } else {
            _emitDistance(distance, cmdDepth, cmdBits, cmdHisto, writer);
            lastDistance = distance;
          }

          _emitCopyLenLastDistance(matched, cmdDepth, cmdBits, cmdHisto, writer);

          nextEmit = ip;

          if (ip >= ipLimit) {
            break search;
          }

          candidate = _updateTable(data, view, ip, baseIp, table, tableBits);
        }

        while (_isMatch(data, view, ip, candidate)) {
          // Another match, with no literals before it.
          final base = ip;
          final matched = 5 + matchLengthWithin(data, view, candidate + 5, ip + 5, ipEnd - ip - 5);

          if (ip - candidate > _maxDistance) {
            break;
          }

          ip += matched;
          lastDistance = base - candidate;
          _emitCopyLen(matched, cmdDepth, cmdBits, cmdHisto, writer);
          _emitDistance(lastDistance, cmdDepth, cmdBits, cmdHisto, writer);

          nextEmit = ip;

          if (ip >= ipLimit) {
            break search;
          }

          candidate = _updateTable(data, view, ip, baseIp, table, tableBits);
        }

        nextHash = _hash(data, view, ++ip, tableBits);
      }
    }

    if (!isNextBlock) {
      // emit_remainder
      input += blockSize;
      inputSize -= blockSize;
      blockSize = inputSize < mergeBlockSize ? inputSize : mergeBlockSize;

      // Continue this meta-block instead of emitting the last insert-only
      // command?
      if (inputSize > 0 &&
          totalBlockSize + blockSize <= (1 << 20) &&
          _shouldMergeBlock(s, data, input, blockSize, litDepth)) {
        // The current and the new sizes both have 5 nibbles.
        totalBlockSize += blockSize;
        writer.updateBits(20, totalBlockSize - 1, mlenPosition);
        continue emitCommands;
      }

      // The remaining bytes, as literals.
      if (nextEmit < ipEnd) {
        final insert = ipEnd - nextEmit;

        if (insert < 6210) {
          _emitInsertLen(insert, cmdDepth, cmdBits, cmdHisto, writer);
          _emitLiterals(data, nextEmit, insert, litDepth, litBits, writer);
        } else if (_shouldUseUncompressedMode(metablockStart, nextEmit, insert, literalRatio)) {
          emitUncompressedMetaBlock(data, metablockStart, ipEnd, mlenPosition - 3, writer);
        } else {
          _emitLongInsertLen(insert, cmdDepth, cmdBits, cmdHisto, writer);
          _emitLiterals(data, nextEmit, insert, litDepth, litBits, writer);
        }
      }

      nextEmit = ipEnd;
    }

    // next_block: with more data, write a new meta-block header and prefix
    // codes, and continue emitting commands.
    if (inputSize > 0) {
      metablockStart = input;
      blockSize = inputSize < firstBlockSize ? inputSize : firstBlockSize;
      totalBlockSize = blockSize;
      mlenPosition = writer.position + 3;
      storeMetaBlockHeader(blockSize, false, writer);
      writer.writeBits(13, 0);
      literalRatio = _buildAndStoreLiteralPrefixCode(s, data, input, blockSize, writer);
      _buildAndStoreCommandPrefixCode(s, writer);
      continue emitCommands;
    }

    break;
  }

  if (!isLast) {
    // Update the command and distance prefix codes for the next fragment,
    // and their compressed form.
    s.cmdCode[0] = 0;

    final codeWriter = BitWriter(s.cmdCode);

    _buildAndStoreCommandPrefixCode(s, codeWriter);
    s.cmdCodeNumBits = codeWriter.position;
  }
}

/// Updates the hash table with some positions within the last copy, then
/// returns the candidate for the current position.
int _updateTable(Uint8List data, ByteData view, int ip, int baseIp, Int32List table, int tableBits) {
  table[_hash(data, view, ip - 3, tableBits)] = ip - baseIp - 3;
  table[_hash(data, view, ip - 2, tableBits)] = ip - baseIp - 2;
  table[_hash(data, view, ip - 1, tableBits)] = ip - baseIp - 1;

  final curHash = _hash(data, view, ip, tableBits);
  final candidate = baseIp + table[curHash];

  table[curHash] = ip - baseIp;

  return candidate;
}

/// Compresses `data[input:input+inputSize]` as one or more complete
/// meta-blocks (`BrotliCompressFragmentFast`). If [isLast], an empty last
/// meta-block follows.
///
/// [table] must be zeroed, and its length an odd power of two from 2^9 to
/// 2^15.
void compressFragmentFast(
  OnePassArena s,
  Uint8List data,
  int input,
  int inputSize,
  bool isLast,
  Int32List table,
  BitWriter writer,
) {
  final initialPosition = writer.position;
  final tableBits = log2FloorNonZero(table.length);

  if (inputSize == 0) {
    writeLastEmptyMetaBlock(writer);
    return;
  }

  _compressFragmentFastImpl(s, data, input, inputSize, isLast, table, tableBits, writer);

  // If the output is larger than a single uncompressed block, rewrite it.
  if (writer.position - initialPosition > 31 + (inputSize << 3)) {
    emitUncompressedMetaBlock(data, input, input + inputSize, initialPosition, writer);
  }

  if (isLast) {
    writeLastEmptyMetaBlock(writer);
  }
}

const _defaultCommandDepths = [
  0, 4, 4, 5, 6, 6, 7, 7, 7, 7, 7, 8, 8, 8, 8, 8, //
  0, 0, 0, 4, 4, 4, 4, 4, 5, 5, 6, 6, 6, 6, 7, 7, //
  7, 7, 10, 10, 10, 10, 10, 10, 0, 4, 4, 5, 5, 5, 6, 6, //
  7, 8, 8, 9, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, //
  5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
  6, 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 5, 4, 4, 4, 4, //
  4, 4, 4, 5, 5, 5, 5, 5, 5, 6, 6, 7, 7, 7, 8, 10, //
  12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, //
];

const _defaultCommandBits = [
  0, 0, 8, 9, 3, 35, 7, 71, //
  39, 103, 23, 47, 175, 111, 239, 31, //
  0, 0, 0, 4, 12, 2, 10, 6, //
  13, 29, 11, 43, 27, 59, 87, 55, //
  15, 79, 319, 831, 191, 703, 447, 959, //
  0, 14, 1, 25, 5, 21, 19, 51, //
  119, 159, 95, 223, 479, 991, 63, 575, //
  127, 639, 383, 895, 255, 767, 511, 1023, //
  14, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
  27, 59, 7, 39, 23, 55, 30, 1, 17, 9, 25, 5, 0, 8, 4, 12, //
  2, 10, 6, 21, 13, 29, 3, 19, 11, 15, 47, 31, 95, 63, 127, 255, //
  767, 2815, 1791, 3839, 511, 2559, 1535, 3583, 1023, 3071, 2047, 4095, //
];

const _defaultCommandCode = [
  0xff, 0x77, 0xd5, 0xbf, 0xe7, 0xde, 0xea, 0x9e, 0x51, 0x5d, 0xde, 0xc6, //
  0x70, 0x57, 0xbc, 0x58, 0x58, 0x58, 0xd8, 0xd8, 0x58, 0xd5, 0xcb, 0x8c, //
  0xea, 0xe0, 0xc3, 0x87, 0x1f, 0x83, 0xc1, 0x60, 0x1c, 0x67, 0xb2, 0xaa, //
  0x06, 0x83, 0xc1, 0x60, 0x30, 0x18, 0xcc, 0xa1, 0xce, 0x88, 0x54, 0x94, //
  0x46, 0xe1, 0xb0, 0xd0, 0x4e, 0xb2, 0xf7, 0x04, 0x00, //
];

const _defaultCommandCodeNumBits = 448;
