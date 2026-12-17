// Quality 1: two-pass compression of an input fragment, ported from
// c/enc/compress_fragment_two_pass.c of the reference encoder. The first pass
// saves the backward matches and literals in buffers, the second one emits
// them with prefix codes built from their actual histograms.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';
import 'fragment.dart';
import 'hash.dart';
import 'hasher.dart' show matchLengthWithin;

/// The size of the blocks of the second pass
/// (`kCompressFragmentTwoPassBlockSize`).
const twoPassBlockSize = 1 << 17;

/// The buffers of the two-pass encoder (`BrotliTwoPassArena`).
final class TwoPassArena {
  final litHisto = Uint32List(256);
  final litDepth = Uint8List(256);
  final litBits = Uint16List(256);
  final cmdHisto = Uint32List(128);
  final cmdDepth = Uint8List(128);
  final cmdBits = Uint16List(128);
  final tmpTree = HuffmanTreePool(2 * 256 + 1);
  final tmpDepth = Uint8List(numCommandSymbols);
  final tmpBits = Uint16List(64);

  /// The commands of a block: a code in the low 8 bits, and its extra bits
  /// above.
  Uint32List commands = Uint32List(0);

  /// The literals of a block.
  Uint8List literals = Uint8List(0);
}

const _maxDistance = (1 << 18) - 16;

/// Whether the [length] (4 or 6) bytes at [p1] and [p2] are equal (`IsMatch`).
///
/// Where [hasWideLoads], 8 bytes are read at both, which the margin kept at
/// the end of the input leaves room for, as for the hashes.
bool _isMatch(Uint8List data, ByteData view, int p1, int p2, int length) {
  if (hasWideLoads) {
    return ((view.getUint64(p1, Endian.little) ^ view.getUint64(p2, Endian.little)) << (64 - 8 * length)) == 0;
  }

  if (data[p1] != data[p2] ||
      data[p1 + 1] != data[p2 + 1] ||
      data[p1 + 2] != data[p2 + 2] ||
      data[p1 + 3] != data[p2 + 3]) {
    return false;
  }

  return length == 4 || (data[p1 + 4] == data[p2 + 4] && data[p1 + 5] == data[p2 + 5]);
}

/// The hash of the [minMatch] (4 or 6) bytes at [p] (`Hash`).
int _hash(Uint8List data, ByteData view, int p, int minMatch, int tableBits) => hasWideLoads
    ? ((view.getUint64(p, Endian.little) << (64 - 8 * minMatch)) * hashMul32) >>> (64 - tableBits)
    : hash4or6(data, p, minMatch, tableBits);

/// Builds the command and distance prefix codes from `cmdHisto` and stores
/// them (`BuildAndStoreCommandPrefixCode`).
void _buildAndStoreCommandPrefixCode(TwoPassArena s, BitWriter writer) {
  final depth = s.cmdDepth;
  final bits = s.cmdBits;
  final tmpDepth = s.tmpDepth..fillRange(0, numCommandSymbols, 0);
  final tmpBits = s.tmpBits;

  createHuffmanTree(s.cmdHisto, 0, 64, 15, s.tmpTree, depth, 0);
  createHuffmanTree(s.cmdHisto, 64, 64, 14, s.tmpTree, depth, 64);

  // The symbols are in a different order than in the full alphabet, which
  // saves some branches when emitting commands.
  tmpDepth
    ..setRange(0, 24, depth, 24)
    ..setRange(24, 32, depth)
    ..setRange(32, 40, depth, 48)
    ..setRange(40, 48, depth, 8)
    ..setRange(48, 56, depth, 56)
    ..setRange(56, 64, depth, 16);
  convertBitDepthsToSymbols(tmpDepth, 0, 64, tmpBits, 0);
  bits
    ..setRange(0, 8, tmpBits, 24)
    ..setRange(8, 16, tmpBits, 40)
    ..setRange(16, 24, tmpBits, 56)
    ..setRange(24, 48, tmpBits)
    ..setRange(48, 56, tmpBits, 32)
    ..setRange(56, 64, tmpBits, 48);
  convertBitDepthsToSymbols(depth, 64, 64, bits, 64);

  // The depths of the full command alphabet.
  tmpDepth
    ..fillRange(0, 64, 0)
    ..setRange(0, 8, depth, 24)
    ..setRange(64, 72, depth, 32)
    ..setRange(128, 136, depth, 40)
    ..setRange(192, 200, depth, 48)
    ..setRange(384, 392, depth, 56);

  for (var i = 0; i < 8; i++) {
    tmpDepth[128 + 8 * i] = depth[i];
    tmpDepth[256 + 8 * i] = depth[8 + i];
    tmpDepth[448 + 8 * i] = depth[16 + i];
  }

  storeHuffmanTree(tmpDepth, 0, numCommandSymbols, s.tmpTree, writer);
  storeHuffmanTree(depth, 64, 64, s.tmpTree, writer);
}

/// Appends commands to a buffer.
final class _Commands {
  _Commands(this.buffer);

  final Uint32List buffer;
  int length = 0;

  void add(int code, [int extra = 0]) {
    buffer[length++] = code | (extra << 8);
  }

  void insertLen(int insertLength) {
    if (insertLength < 6) {
      add(insertLength);
    } else if (insertLength < 130) {
      final tail = insertLength - 2;
      final nbits = log2FloorNonZero(tail) - 1;
      final prefix = tail >> nbits;
      add((nbits << 1) + prefix + 2, tail - (prefix << nbits));
    } else if (insertLength < 2114) {
      final tail = insertLength - 66;
      final nbits = log2FloorNonZero(tail);
      add(nbits + 10, tail - (1 << nbits));
    } else if (insertLength < 6210) {
      add(21, insertLength - 2114);
    } else if (insertLength < 22594) {
      add(22, insertLength - 6210);
    } else {
      add(23, insertLength - 22594);
    }
  }

  void copyLen(int copyLength) {
    if (copyLength < 10) {
      add(copyLength + 38);
    } else if (copyLength < 134) {
      final tail = copyLength - 6;
      final nbits = log2FloorNonZero(tail) - 1;
      final prefix = tail >> nbits;
      add((nbits << 1) + prefix + 44, tail - (prefix << nbits));
    } else if (copyLength < 2118) {
      final tail = copyLength - 70;
      final nbits = log2FloorNonZero(tail);
      add(nbits + 52, tail - (1 << nbits));
    } else {
      add(63, copyLength - 2118);
    }
  }

  void copyLenLastDistance(int copyLength) {
    if (copyLength < 12) {
      add(copyLength + 20);
    } else if (copyLength < 72) {
      final tail = copyLength - 8;
      final nbits = log2FloorNonZero(tail) - 1;
      final prefix = tail >> nbits;
      add((nbits << 1) + prefix + 28, tail - (prefix << nbits));
    } else if (copyLength < 136) {
      final tail = copyLength - 8;
      add((tail >> 5) + 54, tail & 31);
      add(64);
    } else if (copyLength < 2120) {
      final tail = copyLength - 72;
      final nbits = log2FloorNonZero(tail);
      add(nbits + 52, tail - (1 << nbits));
      add(64);
    } else {
      add(63, copyLength - 2120);
      add(64);
    }
  }

  void distance(int distance) {
    final d = distance + 3;
    final nbits = log2FloorNonZero(d) - 1;
    final prefix = (d >> nbits) & 1;
    final offset = (2 + prefix) << nbits;
    add(2 * (nbits - 1) + prefix + 80, d - offset);
  }
}

/// The first pass: finds the commands and literals of `data[input:input+
/// blockSize]` (`CreateCommands`). Returns the number of literals.
int _createCommands(
  Uint8List data,
  ByteData view,
  int input,
  int blockSize,
  int inputSize,
  int baseIp,
  Int32List table,
  int tableBits,
  int minMatch,
  Uint8List literals,
  _Commands commands,
) {
  var ip = input;
  final ipEnd = input + blockSize;
  // The first byte that is not covered by a previous copy.
  var nextEmit = input;
  var lastDistance = -1;
  var numLiterals = 0;
  final literalsView = wideView(literals);

  if (blockSize >= windowGap) {
    // For the last block, keep a 16-byte margin so that all distances are at
    // most window size - 16. For the others, a margin of `minMatch` bytes is
    // enough not to copy past the block.
    final lengthLimit = blockSize - minMatch < inputSize - windowGap ? blockSize - minMatch : inputSize - windowGap;
    final ipLimit = input + lengthLimit;
    var nextHash = _hash(data, view, ++ip, minMatch, tableBits);

    search:
    while (true) {
      // Step 1: look for a match. After 32 bytes without a match, look at
      // every other byte, after 32 more, at every third byte, etc.
      var skip = 32;
      var nextIp = ip;
      var candidate = 0;

      trawl:
      while (true) {
        var h = 0;

        do {
          h = nextHash;

          final bytesBetweenHashLookups = skip++ >> 5;

          ip = nextIp;
          nextIp = ip + bytesBetweenHashLookups;

          if (nextIp > ipLimit) {
            break search;
          }

          nextHash = _hash(data, view, nextIp, minMatch, tableBits);
          candidate = ip - lastDistance;

          if (_isMatch(data, view, ip, candidate, minMatch) && candidate < ip) {
            table[h] = ip - baseIp;
            break;
          }

          candidate = baseIp + table[h];
          table[h] = ip - baseIp;
        } while (!_isMatch(data, view, ip, candidate, minMatch));

        // An unreachable candidate: keep searching.
        if (ip - candidate > _maxDistance) {
          continue trawl;
        }

        break;
      }

      // Step 2: save the match and the literals before it, then look for a
      // match right after it.
      {
        final base = ip;
        final matched =
            minMatch + matchLengthWithin(data, view, candidate + minMatch, ip + minMatch, ipEnd - ip - minMatch);
        final distance = base - candidate;
        final insert = base - nextEmit;

        ip += matched;
        commands.insertLen(insert);

        if (hasWideLoads && insert <= 16) {
          // Most runs of literals are short. 16 bytes are copied, which both
          // lists have: the input by its margin, the literals by their slack.
          literalsView
            ..setUint64(numLiterals, view.getUint64(nextEmit, Endian.little), Endian.little)
            ..setUint64(numLiterals + 8, view.getUint64(nextEmit + 8, Endian.little), Endian.little);
        } else {
          literals.setRange(numLiterals, numLiterals + insert, data, nextEmit);
        }

        numLiterals += insert;

        if (distance == lastDistance) {
          commands.add(64);
        } else {
          commands.distance(distance);
          lastDistance = distance;
        }

        commands.copyLenLastDistance(matched);

        nextEmit = ip;

        if (ip >= ipLimit) {
          break search;
        }

        // Unlike the update after the next matches, the third position uses
        // the hash of the first one, as in C.
        candidate = _updateTable(data, view, ip, baseIp, table, tableBits, minMatch, true);
      }

      while (ip - candidate <= _maxDistance && _isMatch(data, view, ip, candidate, minMatch)) {
        // Another match, with no literals before it.
        final base = ip;
        final matched =
            minMatch + matchLengthWithin(data, view, candidate + minMatch, ip + minMatch, ipEnd - ip - minMatch);

        ip += matched;
        lastDistance = base - candidate;
        commands
          ..copyLen(matched)
          ..distance(lastDistance);

        nextEmit = ip;

        if (ip >= ipLimit) {
          break search;
        }

        candidate = _updateTable(data, view, ip, baseIp, table, tableBits, minMatch, false);
      }

      nextHash = _hash(data, view, ++ip, minMatch, tableBits);
    }
  }

  // The remaining bytes, as literals.
  if (nextEmit < ipEnd) {
    final insert = ipEnd - nextEmit;

    commands.insertLen(insert);
    literals.setRange(numLiterals, numLiterals + insert, data, nextEmit);
    numLiterals += insert;
  }

  return numLiterals;
}

/// Updates the hash table with some positions within the last copy, then
/// returns the candidate for the current position.
///
/// With 4-byte matches, the first update after literals stores the hash of
/// `ip - 3` for `ip - 1`, where the next ones use the hash of `ip - 1`: the
/// reference encoder does so, and the output must be the same.
int _updateTable(
  Uint8List data,
  ByteData view,
  int ip,
  int baseIp,
  Int32List table,
  int tableBits,
  int minMatch,
  bool afterLiterals,
) {
  int hash(int p) => _hash(data, view, p, minMatch, tableBits);
  int curHash;

  if (minMatch == 4) {
    curHash = hash(ip);
    table[hash(ip - 3)] = ip - baseIp - 3;
    table[hash(ip - 2)] = ip - baseIp - 2;
    table[hash(afterLiterals ? ip - 3 : ip - 1)] = ip - baseIp - 1;
  } else {
    table[hash(ip - 5)] = ip - baseIp - 5;
    table[hash(ip - 4)] = ip - baseIp - 4;
    table[hash(ip - 3)] = ip - baseIp - 3;
    curHash = hash(ip);
    table[hash(ip - 2)] = ip - baseIp - 2;
    table[hash(ip - 1)] = ip - baseIp - 1;
  }

  final candidate = baseIp + table[curHash];

  table[curHash] = ip - baseIp;

  return candidate;
}

const _numExtraBits = [
  0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, //
  6, 7, 8, 9, 10, 12, 14, 24, 0, 0, 0, 0, 0, 0, 0, 0, //
  1, 1, 2, 2, 3, 3, 4, 4, 0, 0, 0, 0, 0, 0, 0, 0, //
  1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24, //
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
  1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, //
  9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16, //
  17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 24, //
];

const _insertOffset = [
  0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, //
  34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594, //
];

/// The second pass: stores the prefix codes, then the commands and literals
/// (`StoreCommands`).
void _storeCommands(
  TwoPassArena s,
  Uint8List literals,
  int numLiterals,
  Uint32List commands,
  int numCommands,
  BitWriter writer,
) {
  s.litHisto.fillRange(0, 256, 0);
  s.cmdDepth.fillRange(0, 128, 0);
  s.cmdBits.fillRange(0, 128, 0);
  s.cmdHisto.fillRange(0, 128, 0);

  for (var i = 0; i < numLiterals; i++) {
    s.litHisto[literals[i]]++;
  }

  buildAndStoreHuffmanTreeFast(s.tmpTree, s.litHisto, numLiterals, 8, s.litDepth, s.litBits, writer);

  for (var i = 0; i < numCommands; i++) {
    s.cmdHisto[commands[i] & 0xFF]++;
  }

  s.cmdHisto[1] += 1;
  s.cmdHisto[2] += 1;
  s.cmdHisto[64] += 1;
  s.cmdHisto[84] += 1;
  _buildAndStoreCommandPrefixCode(s, writer);

  final cmdDepth = s.cmdDepth;
  final cmdBits = s.cmdBits;
  final litDepth = s.litDepth;
  final litBits = s.litBits;
  var literal = 0;

  for (var i = 0; i < numCommands; i++) {
    final command = commands[i];
    final code = command & 0xFF;
    final extra = command >> 8;

    if (hasWideLoads) {
      // At most 15 and 24 bits.
      final depth = cmdDepth[code];

      writer.writeBits(depth + _numExtraBits[code], cmdBits[code] | (extra << depth));
    } else {
      writer
        ..writeBits(cmdDepth[code], cmdBits[code])
        ..writeBits(_numExtraBits[code], extra);
    }

    if (code < 24) {
      final end = literal + _insertOffset[code] + extra;

      if (hasWideLoads) {
        // Three literals, of at most 15 bits each, in a write.
        for (; literal + 3 <= end; literal += 3) {
          final l0 = literals[literal];
          final l1 = literals[literal + 1];
          final l2 = literals[literal + 2];
          final depth0 = litDepth[l0];
          final depth1 = depth0 + litDepth[l1];

          writer.writeBits(depth1 + litDepth[l2], litBits[l0] | (litBits[l1] << depth0) | (litBits[l2] << depth1));
        }
      }

      for (; literal < end; literal++) {
        final l = literals[literal];
        writer.writeBits(litDepth[l], litBits[l]);
      }
    }
  }
}

/// Acceptable loss for an uncompressible speedup: 2%.
const _minRatio = 0.98;
const _sampleRate = 43;

/// Whether to compress the block, or store it uncompressed, given the number
/// of literals left after LZ77 and the entropy of a sample of the input
/// (`ShouldCompress`).
bool _shouldCompress(TwoPassArena s, Uint8List data, int input, int inputSize, int numLiterals) {
  final corpusSize = inputSize.toDouble();

  if (numLiterals < _minRatio * corpusSize) {
    return true;
  }

  final maxTotalBitCost = corpusSize * 8 * _minRatio / _sampleRate;
  final histo = s.litHisto..fillRange(0, 256, 0);

  for (var i = 0; i < inputSize; i += _sampleRate) {
    histo[data[input + i]]++;
  }

  return bitsEntropy(histo, 256) < maxTotalBitCost;
}

/// Compresses `data[input:input+inputSize]` as one or more complete
/// meta-blocks (`BrotliCompressFragmentTwoPass`). If [isLast], an empty last
/// meta-block follows.
///
/// [table] must be zeroed, and its length a power of two from 2^8 to 2^17.
void compressFragmentTwoPass(
  TwoPassArena s,
  Uint8List data,
  int input,
  int inputSize,
  bool isLast,
  Int32List table,
  BitWriter writer,
) {
  final initialPosition = writer.position;
  final tableBits = log2FloorNonZero(table.length);
  final minMatch = tableBits <= 15 ? 4 : 6;
  final baseIp = input;
  final bufferSize = inputSize < twoPassBlockSize ? inputSize : twoPassBlockSize;

  // The literals have room for the 16 bytes that `_createCommands` copies at
  // once.
  if (s.literals.length < bufferSize + 16) {
    s
      ..literals = Uint8List(bufferSize + 16)
      ..commands = Uint32List(bufferSize);
  }

  final view = wideView(data);

  var start = input;
  var remaining = inputSize;

  while (remaining > 0) {
    final blockSize = remaining < twoPassBlockSize ? remaining : twoPassBlockSize;
    final commands = _Commands(s.commands);
    final numLiterals = _createCommands(
      data,
      view,
      start,
      blockSize,
      remaining,
      baseIp,
      table,
      tableBits,
      minMatch,
      s.literals,
      commands,
    );

    if (_shouldCompress(s, data, start, blockSize, numLiterals)) {
      storeMetaBlockHeader(blockSize, false, writer);
      // No block splits, no contexts.
      writer.writeBits(13, 0);
      _storeCommands(s, s.literals, numLiterals, s.commands, commands.length, writer);
    } else {
      // Few backward references, and literals of nearly 8 bits of entropy:
      // an uncompressed block is about 3 times faster.
      emitUncompressedMetaBlock(data, start, start + blockSize, writer.position, writer);
    }

    start += blockSize;
    remaining -= blockSize;
  }

  // If the output is larger than a single uncompressed block, rewrite it.
  if (writer.position - initialPosition > 31 + (inputSize << 3)) {
    emitUncompressedMetaBlock(data, input, input + inputSize, initialPosition, writer);
  }

  if (isLast) {
    writeLastEmptyMetaBlock(writer);
  }
}
