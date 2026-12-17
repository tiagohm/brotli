import 'dart:math';
import 'dart:typed_data';

import '../exception.dart';
import 'command_lookup.dart';
import 'dictionary.dart';
import 'input_stream.dart';
import 'lookup.dart';
import 'state.dart';
import 'transforms.dart';

// Values of `State.runningState`, as in the reference Java decoder.
const _uninitialized = 0;
const _initialized = 1;
const _blockStart = 2;
const _compressedBlockStart = 3;
const _mainLoop = 4;
const _readMetadata = 5;
const _copyUncompressed = 6;
const _insertLoop = 7;
const _copyLoop = 8;
const _useDictionary = 9;
const _finished = 10;
const _closed = 11;
const _initWrite = 12;
const _write = 13;
const _copyCompoundDictionary = 14;
const _readDistance = 15;
// Not in the Java decoder: a metadata block was read, and the output before
// it written, so `_decompress` returns to hand it over.
const _metadataDone = 16;

/// The size of the buffer for the content of a metadata block, at first.
const _initialMetadataCapacity = 1024;

/// The largest size to which the ring buffer grows ahead of what a meta-block
/// needs (see `_maybeReallocateRingBuffer`): a window of 24 bits.
const _maxBoostedRingBufferSize = 1 << 24;

const _maxHuffmanTableSize = [
  256, 402, 436, 468, 500, 534, 566, 598, //
  630, 662, 694, 726, 758, 790, 822, 854, //
  886, 920, 952, 984, 1016, 1048, 1080,
];

const _codeLengthCodeOrder = [
  1, 2, 3, 4, 0, 5, 17, 6, //
  16, 7, 8, 9, 10, 11, 12, 13, //
  14, 15,
];

const _distanceShortCodeIndexOffset = [
  0, 3, 2, 1, 0, 0, 0, 0, //
  0, 0, 3, 3, 3, 3, 3, 3, //
];

const _distanceShortCodeValueOffset = [
  0, 0, 0, 0, -1, 1, -2, 2, //
  -3, 3, -1, 1, -2, 2, -3, 3, //
];

const _fixedTable = [
  0x020000, 0x020004, 0x020003, 0x030002, //
  0x020000, 0x020004, 0x020003, 0x040001, //
  0x020000, 0x020004, 0x020003, 0x030002, //
  0x020000, 0x020004, 0x020003, 0x040005, //
];

const _blockLengthOffset = [
  1, 5, 9, 13, 17, 25, 33, 41, //
  49, 65, 81, 97, 113, 145, 177, 209, //
  241, 305, 369, 497, 753, 1265, 2289, 4337, //
  8433, 16625,
];

const _blockLengthNBits = [
  2, 2, 2, 2, 3, 3, 3, 3, //
  4, 4, 4, 4, 5, 5, 5, 5, //
  6, 6, 7, 8, 9, 10, 11, 12, //
  13, 24, //
];

int _log2floor(int i) {
  var result = -1;
  var step = 16;

  while (step > 0) {
    if ((i >>> step) != 0) {
      result += step;
      i = i >>> step;
    }

    step = step >> 1;
  }

  return result + i;
}

/// Whether integers are JavaScript numbers (dart2js), whose bitwise operators
/// only work on 32 bits. It's `false` on the Dart VM and on dart2wasm.
const _isJsNumber = identical(0, 0.0);

/// Whether copies within the ring buffer go 8 bytes at a time, through a
/// `ByteData`: on the Dart VM, where its accessors compile to single loads
/// and stores. On the web, they are slower than a loop over the bytes.
const _hasWideCopies = bool.fromEnvironment('dart.library.io');

/// Copies up to this length are done 8 bytes at a time, and longer ones with
/// `setRange` when they don't overlap: it has a fixed cost, but moves long
/// ranges much faster.
const _maxWideCopyLength = 40;

/// How many literals fit in half of the bit window: each takes 15 bits at
/// most.
const _literalsPerHalf = _halfBitness ~/ 16;

/// For each distance below 8, its smallest multiple from 8 on: what is copied
/// at such a distance repeats with that period too, once 8 bytes are copied.
const _widePeriod = [0, 8, 8, 9, 8, 10, 12, 14];

/// The bit reader uses a 64-bit accumulator where integers support it, and a
/// 32-bit one on JavaScript.
const _logBitness = _isJsNumber ? 5 : 6;

/// Whether the halves of the bit window are read from the bytes of the input
/// buffer in place: with 4 bytes each, on a little-endian host, they are
/// those bytes. Otherwise they are converted when the buffer is filled.
final _sharesInputBuffers = !_isJsNumber && Endian.host == Endian.little;
const _bitness = 1 << _logBitness;
const _capacity = 4096;
// Don't bother to replenish the buffer while
// this number of bytes is available.
const _safeguard = 36;
const _waterline = _capacity - _safeguard;
// After encountering the end of the input stream, this amount
// of zero bytes will be appended.
const _slack = 64;
const _bufferSize = _capacity + _slack;

const _byteness = _bitness ~/ 8;
const _logHalfSize = _logBitness - 4;
const _halfBitness = _bitness ~/ 2;
const _halfSize = _byteness ~/ 2;
const _halvesCapacity = _capacity ~/ _halfSize;
const _halfBufferSize = _bufferSize ~/ _halfSize;
const _halfWaterline = _waterline ~/ _halfSize;

int _calculateDistanceAlphabetSize(int npostfix, int ndirect, int maxndistbits) {
  return 16 + ndirect + 2 * (maxndistbits << npostfix);
}

int _calculateDistanceAlphabetLimit(int maxDistance, int npostfix, int ndirect) {
  if (maxDistance < ndirect + (2 << npostfix)) {
    throw const BrotliException('maxDistance is too small');
  }

  final offset = ((maxDistance - ndirect) >> npostfix) + 4;
  final ndistbits = _log2floor(offset) - 1;
  final group = ((ndistbits - 1) << 1) | ((offset >> ndistbits) & 1);

  return ((group - 1) << npostfix) + (1 << npostfix) + ndirect + 16;
}

int _decodeWindowBits(State s) {
  final largeWindowEnabled = s.isLargeWindow;

  s.isLargeWindow = 0;

  _fillBitWindow(s);

  if (_readFewBits(s, 1) == 0) {
    return 16;
  }

  var n = _readFewBits(s, 3);

  if (n != 0) {
    return 17 + n;
  }

  n = _readFewBits(s, 3);

  if (n != 0) {
    if (n == 1) {
      if (largeWindowEnabled == 0) {
        throw const BrotliException(
          'The stream uses a large window, which must be enabled with '
          '`largeWindow: true`',
        );
      }

      s.isLargeWindow = 1;

      if (_readFewBits(s, 1) == 1) {
        return -1;
      }

      n = _readFewBits(s, 6);

      if (n < 10 || n > 30) {
        return -1;
      }

      return n;
    } else {
      return 8 + n;
    }
  }

  return 17;
}

void _initState(State s, InputStream input) {
  if (s.runningState != _uninitialized) {
    throw const BrotliException('State MUST be uninitialized');
  }

  s.blockTrees = Int32List(3091);
  s.blockTrees[0] = 7;
  s.distRbIdx = 3;
  final maxDistanceAlphabetLimit = _calculateDistanceAlphabetLimit(0x7FFFFFFC, 3, 15 << 3);
  s.distExtraBits = Int8List(maxDistanceAlphabetLimit);
  s.distOffset = Int32List(maxDistanceAlphabetLimit);
  s.input = input;
  s.isStreaming = input.closed ? 0 : 1;

  _initBitReader(s);

  s.runningState = _initialized;
  _saveCheckpoint(s);
}

void _close(State s) {
  if (s.runningState == _uninitialized) {
    throw const BrotliException('State must be initialized');
  }

  if (s.runningState == _closed) {
    return;
  }

  s.runningState = _closed;

  if (s.input != null) {
    s.input = null;
  }
}

int _decodeVarLenUnsignedByte(State s) {
  _fillBitWindow(s);

  if (_readFewBits(s, 1) != 0) {
    final n = _readFewBits(s, 3);

    if (n == 0) {
      return 1;
    } else {
      return _readFewBits(s, n) + (1 << n);
    }
  }

  return 0;
}

void _decodeMetaBlockLength(State s) {
  _fillBitWindow(s);

  s.inputEnd = _readFewBits(s, 1);
  s.metaBlockLength = 0;
  s.isUncompressed = 0;
  s.isMetadata = 0;

  if ((s.inputEnd != 0) && _readFewBits(s, 1) != 0) {
    return;
  }

  final sizeNibbles = _readFewBits(s, 2) + 4;

  if (sizeNibbles == 7) {
    s.isMetadata = 1;

    if (_readFewBits(s, 1) != 0) {
      throw const BrotliException('Corrupted reserved bit');
    }

    final sizeBytes = _readFewBits(s, 2);

    if (sizeBytes == 0) {
      return;
    }

    for (var i = 0; i < sizeBytes; i++) {
      _fillBitWindow(s);

      final bits = _readFewBits(s, 8);

      if (bits == 0 && i + 1 == sizeBytes && sizeBytes > 1) {
        throw const BrotliException('Exuberant nibble');
      }

      s.metaBlockLength |= bits << (i * 8);
    }
  } else {
    for (var i = 0; i < sizeNibbles; i++) {
      _fillBitWindow(s);

      final bits = _readFewBits(s, 4);

      if (bits == 0 && i + 1 == sizeNibbles && sizeNibbles > 4) {
        throw const BrotliException('Exuberant nibble');
      }
      s.metaBlockLength |= bits << (i * 4);
    }
  }

  s.metaBlockLength++;

  // ISUNCOMPRESSED is only in meta-blocks of data (RFC 7932, section 9.2), as
  // in the reference C decoder. The Java one also reads it after the length
  // of a metadata block, which skipped the first bit of its content when no
  // padding followed the length.
  if (s.inputEnd == 0 && s.isMetadata == 0) {
    s.isUncompressed = _readFewBits(s, 1);
  }
}

int _readSymbol(Int32List tableGroup, int tableIdx, State s) {
  var offset = tableGroup[tableIdx];
  final val = _peekBits(s);
  offset += val & 0xFF;
  final bits = tableGroup[offset] >> 16;
  final sym = tableGroup[offset] & 0xFFFF;

  if (bits <= 8) {
    s.bitOffset += bits;
    return sym;
  }

  offset += sym;

  final mask = (1 << bits) - 1;
  offset += (val & mask) >>> 8;
  s.bitOffset += (tableGroup[offset] >> 16) + 8;

  return tableGroup[offset] & 0xFFFF;
}

int _readBlockLength(Int32List tableGroup, int tableIdx, State s) {
  _fillBitWindow(s);

  final code = _readSymbol(tableGroup, tableIdx, s);
  final n = _blockLengthNBits[code];

  _fillBitWindow(s);

  return _blockLengthOffset[code] + _readBits(s, n);
}

void _moveToFront(Int32List v, int index) {
  final value = v[index];

  for (; index > 0; index--) {
    v[index] = v[index - 1];
  }

  v[0] = value;
}

void _inverseMoveToFrontTransform(Int8List v, int length) {
  final mtf = Int32List(256);

  for (var i = 0; i < 256; i++) {
    mtf[i] = i;
  }

  for (var i = 0; i < length; i++) {
    final index = v[i] & 0xFF;

    v[i] = mtf[index];

    if (index != 0) {
      _moveToFront(mtf, index);
    }
  }
}

/// Reads the [numSymbols] code lengths of a Huffman code into [codeLengths],
/// and counts the codes of each length, but 0, in `State.lengthCounts`.
void _readHuffmanCodeLengths(Int32List codeLengthCodeLengths, int numSymbols, Int32List codeLengths, State s) {
  var symbol = 0;
  var prevCodeLen = 8;
  var repeat = 0;
  var repeatCodeLen = 0;
  var space = 32768;
  // Its last element is the offset of the table: 0.
  final table = s.codeLengthTable;
  final tableIdx = table.length - 1;

  _buildHuffmanTable(s, table, tableIdx, 5, codeLengthCodeLengths, 18);

  final count = s.lengthCounts..fillRange(0, 16, 0);
  // The bit reader, in local variables.
  final intBuffer = s.intBuffer;
  var accumulator = s.accumulator;
  var bitOffset = s.bitOffset;
  var halfOffset = s.halfOffset;
  var halfWaterline = s.halfWaterline;

  while (symbol < numSymbols && space > 0) {
    if (halfOffset > halfWaterline) {
      // `_readMoreInput`, which leaves the bit window as it is.
      s
        ..accumulator = accumulator
        ..bitOffset = bitOffset
        ..halfOffset = halfOffset;
      _doReadMoreInput(s);
      halfOffset = s.halfOffset;
      halfWaterline = s.halfWaterline;
    }

    if (bitOffset >= _halfBitness) {
      accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
      bitOffset -= _halfBitness;
    }

    final entry = table[(accumulator >>> bitOffset) & 31];

    bitOffset += entry >> 16;
    final codeLen = entry & 0xFFFF;

    if (codeLen < 16) {
      repeat = 0;

      codeLengths[symbol++] = codeLen;

      if (codeLen != 0) {
        prevCodeLen = codeLen;
        space -= 32768 >> codeLen;
        count[codeLen]++;
      }
    } else {
      final extraBits = codeLen - 14;
      var newLen = 0;

      if (codeLen == 16) {
        newLen = prevCodeLen;
      }

      if (repeatCodeLen != newLen) {
        repeat = 0;
        repeatCodeLen = newLen;
      }

      final oldRepeat = repeat;

      if (repeat > 0) {
        repeat -= 2;
        repeat <<= extraBits;
      }

      if (bitOffset >= _halfBitness) {
        accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
        bitOffset -= _halfBitness;
      }

      repeat += ((accumulator >>> bitOffset) & ((1 << extraBits) - 1)) + 3;
      bitOffset += extraBits;

      final repeatDelta = repeat - oldRepeat;

      if (symbol + repeatDelta > numSymbols) {
        s
          ..accumulator = accumulator
          ..bitOffset = bitOffset
          ..halfOffset = halfOffset;
        throw const BrotliException('Corrupted code length table');
      }

      codeLengths.fillRange(symbol, symbol + repeatDelta, repeatCodeLen);
      symbol += repeatDelta;

      if (repeatCodeLen != 0) {
        space -= repeatDelta << (15 - repeatCodeLen);
        count[repeatCodeLen] += repeatDelta;
      }
    }
  }

  s
    ..accumulator = accumulator
    ..bitOffset = bitOffset
    ..halfOffset = halfOffset;

  if (space != 0) {
    throw const BrotliException('Unused Huffman space');
  }

  codeLengths.fillRange(symbol, numSymbols, 0);
}

void _checkDupes(Int32List symbols, int length) {
  for (var i = 0; i < length - 1; i++) {
    for (var j = i + 1; j < length; j++) {
      if (symbols[i] == symbols[j]) {
        throw const BrotliException('Duplicate simple Huffman code symbol');
      }
    }
  }
}

/// The buffer of `State.codeLengths`, with room for [size] code lengths.
///
/// The buffers of the Huffman code reader are kept in the state: a meta-block
/// may have hundreds of codes.
Int32List _codeLengthsBuffer(State s, int size) {
  var buffer = s.codeLengths;

  if (buffer.length < size) {
    buffer = s.codeLengths = Int32List(size);
  }

  return buffer;
}

int _readSimpleHuffmanCode(int alphabetSizeMax, int alphabetSizeLimit, Int32List tableGroup, int tableIdx, State s) {
  // The symbols in the order of their codes: by length, then by value.
  var symbols = s.sortedSymbols;

  if (symbols.length < 4) {
    symbols = s.sortedSymbols = Int32List(4);
  }

  final maxBits = 1 + _log2floor(alphabetSizeMax - 1);
  final numSymbols = _readFewBits(s, 2) + 1;

  for (var i = 0; i < numSymbols; i++) {
    _fillBitWindow(s);

    final symbol = _readFewBits(s, maxBits);

    if (symbol >= alphabetSizeLimit) {
      throw const BrotliException('Symbol out of range');
    }

    symbols[i] = symbol;
  }

  _checkDupes(symbols, numSymbols);

  var histogramId = numSymbols;

  if (numSymbols == 4) {
    histogramId += _readFewBits(s, 1);
  }

  // The table is built from the symbols, which are 4 at most, instead of
  // from the lengths of the codes of the whole alphabet.
  final count = s.lengthCounts..fillRange(0, 16, 0);

  switch (histogramId) {
    case 1:
      count[1] = 1;
    case 2:
      count[1] = 2;
      _sortSymbols(symbols, 0, 2);
    case 3:
      count[1] = 1;
      count[2] = 2;
      _sortSymbols(symbols, 1, 3);
    case 4:
      count[2] = 4;
      _sortSymbols(symbols, 0, 4);
    case 5:
      count[1] = 1;
      count[2] = 1;
      count[3] = 2;
      _sortSymbols(symbols, 2, 4);
  }

  return _fillHuffmanTable(s, tableGroup, tableGroup[tableIdx], 8, numSymbols);
}

/// Sorts `symbols[start:end]`, a few of them.
void _sortSymbols(Int32List symbols, int start, int end) {
  for (var i = start + 1; i < end; i++) {
    final value = symbols[i];
    var j = i;

    for (; j > start && symbols[j - 1] > value; j--) {
      symbols[j] = symbols[j - 1];
    }

    symbols[j] = value;
  }
}

int _readComplexHuffmanCode(int alphabetSizeLimit, int skip, Int32List tableGroup, int tableIdx, State s) {
  final codeLengths = _codeLengthsBuffer(s, alphabetSizeLimit);
  final codeLengthCodeLengths = s.codeLengthCodeLengths..fillRange(0, 18, 0);
  var space = 32;
  var numCodes = 0;

  for (var i = skip; i < 18 && space > 0; i++) {
    final codeLenIdx = _codeLengthCodeOrder[i];

    _fillBitWindow(s);

    final p = _peekBits(s) & 15;
    s.bitOffset += _fixedTable[p] >> 16;
    final v = _fixedTable[p] & 0xFFFF;

    codeLengthCodeLengths[codeLenIdx] = v;

    if (v != 0) {
      space -= 32 >> v;
      numCodes++;
    }
  }

  if (space != 0 && numCodes != 1) {
    throw const BrotliException('Corrupted Huffman code histogram');
  }

  _readHuffmanCodeLengths(codeLengthCodeLengths, alphabetSizeLimit, codeLengths, s);

  return _buildCountedHuffmanTable(s, tableGroup, tableIdx, 8, codeLengths, alphabetSizeLimit);
}

int _readHuffmanCode(int alphabetSizeMax, int alphabetSizeLimit, Int32List tableGroup, int tableIdx, State s) {
  _readMoreInput(s);

  _fillBitWindow(s);

  final simpleCodeOrSkip = _readFewBits(s, 2);

  if (simpleCodeOrSkip == 1) {
    return _readSimpleHuffmanCode(alphabetSizeMax, alphabetSizeLimit, tableGroup, tableIdx, s);
  } else {
    return _readComplexHuffmanCode(alphabetSizeLimit, simpleCodeOrSkip, tableGroup, tableIdx, s);
  }
}

int _decodeContextMap(int contextMapSize, Int8List contextMap, State s) {
  _readMoreInput(s);

  final numTrees = _decodeVarLenUnsignedByte(s) + 1;

  if (numTrees == 1) {
    contextMap.fillRange(0, contextMapSize, 0);
    return numTrees;
  }

  _fillBitWindow(s);

  final useRleForZeros = _readFewBits(s, 1);
  var maxRunLengthPrefix = 0;

  if (useRleForZeros != 0) {
    maxRunLengthPrefix = _readFewBits(s, 4) + 1;
  }

  final alphabetSize = numTrees + maxRunLengthPrefix;
  final tableSize = _maxHuffmanTableSize[(alphabetSize + 31) >> 5];
  final table = Int32List(tableSize + 1);
  final tableIdx = table.length - 1;

  _readHuffmanCode(alphabetSize, alphabetSize, table, tableIdx, s);

  for (var i = 0; i < contextMapSize;) {
    _readMoreInput(s);

    _fillBitWindow(s);

    final code = _readSymbol(table, tableIdx, s);

    if (code == 0) {
      contextMap[i] = 0;
      i++;
    } else if (code <= maxRunLengthPrefix) {
      _fillBitWindow(s);

      var reps = (1 << code) + _readFewBits(s, code);

      while (reps != 0) {
        if (i >= contextMapSize) {
          throw const BrotliException('Corrupted context map');
        }

        contextMap[i] = 0;
        i++;
        reps--;
      }
    } else {
      contextMap[i] = code - maxRunLengthPrefix;
      i++;
    }
  }

  _fillBitWindow(s);

  if (_readFewBits(s, 1) == 1) {
    _inverseMoveToFrontTransform(contextMap, contextMapSize);
  }

  return numTrees;
}

int _decodeBlockTypeAndLength(State s, int treeType, int numBlockTypes) {
  // With a single block type, the block count (2^24, see
  // `_readMetablockPartition`) must not run out: there are no codes to read
  // a new block from (RFC 7932, section 9.2). The reference C decoder rejects
  // this too; the Java one reads a block switch from an empty tree.
  if (numBlockTypes <= 1) {
    throw const BrotliException('Invalid block switch');
  }

  final ringBuffers = s.rings;
  final offset = 4 + treeType * 2;

  _fillBitWindow(s);

  var blockType = _readSymbol(s.blockTrees, 2 * treeType, s);
  final result = _readBlockLength(s.blockTrees, 2 * treeType + 1, s);

  if (blockType == 1) {
    blockType = ringBuffers[offset + 1] + 1;
  } else if (blockType == 0) {
    blockType = ringBuffers[offset];
  } else {
    blockType -= 2;
  }

  if (blockType >= numBlockTypes) {
    blockType -= numBlockTypes;
  }

  ringBuffers[offset] = ringBuffers[offset + 1];
  ringBuffers[offset + 1] = blockType;

  return result;
}

void _decodeLiteralBlockSwitch(State s) {
  s.literalBlockLength = _decodeBlockTypeAndLength(s, 0, s.numLiteralBlockTypes);
  final literalBlockType = s.rings[5];
  s.contextMapSlice = literalBlockType << 6;
  s.literalTreeIdx = s.contextMap[s.contextMapSlice] & 0xFF;
  s.trivialLiteralContext = s.trivialLiteralContexts[literalBlockType];
  final contextMode = s.contextModes[literalBlockType];
  s.contextLookupOffset1 = contextMode << 9;
  s.contextLookupOffset2 = s.contextLookupOffset1 + 256;
}

void _decodeCommandBlockSwitch(State s) {
  s.commandBlockLength = _decodeBlockTypeAndLength(s, 1, s.numCommandBlockTypes);
  s.commandTreeIdx = s.rings[7];
}

void _decodeDistanceBlockSwitch(State s) {
  s.distanceBlockLength = _decodeBlockTypeAndLength(s, 2, s.numDistanceBlockTypes);
  s.distContextMapSlice = s.rings[9] << 2;
}

void _maybeReallocateRingBuffer(State s) {
  var newSize = s.maxRingBufferSize;
  // A whole input rarely decompresses to less than its size: don't grow up
  // to there in steps.
  final minimalNewSize = max(s.expectedTotalSize, s.inputLength);

  if (newSize > minimalNewSize) {
    while ((newSize >> 1) > minimalNewSize) {
      newSize >>= 1;
    }

    if ((s.inputEnd == 0) && newSize < 16384 && s.maxRingBufferSize >= 16384) {
      newSize = 16384;
    }
  }

  if (newSize <= s.ringBufferSize) {
    return;
  }

  if (s.ringBufferSize != 0 && s.inputEnd == 0) {
    // More meta-blocks may come: grow by more than what this one needs, so
    // that a stream of many small ones doesn't copy its output at each
    // doubling. Only up to the largest window of a standard stream: beyond
    // it, with a large window, that would be hundreds of megabytes more.
    // A product, as shifts are 32-bit on JavaScript.
    final boostedSize = s.ringBufferSize * 4;

    if (boostedSize <= _maxBoostedRingBufferSize) {
      newSize = max(newSize, min(boostedSize, s.maxRingBufferSize));
    }
  }

  final ringBufferSizeWithSlack = newSize + 37;
  final newBuffer = Int8List(ringBufferSizeWithSlack);

  if (s.ringBuffer.isNotEmpty) {
    newBuffer.setRange(0, s.ringBufferSize, s.ringBuffer);
  }

  s.ringBuffer = newBuffer;
  s.ringBufferData = ByteData.sublistView(newBuffer);
  s.ringBufferSize = newSize;
}

void _readNextMetablockHeader(State s) {
  if (s.inputEnd != 0) {
    s.nextRunningState = _finished;
    s.runningState = _initWrite;
    return;
  }

  s.literalTreeGroup = Int32List(0);
  s.commandTreeGroup = Int32List(0);
  s.distanceTreeGroup = Int32List(0);

  _readMoreInput(s);

  _decodeMetaBlockLength(s);

  if (s.metaBlockLength == 0 && s.isMetadata == 0) {
    return;
  }

  if (s.isUncompressed != 0 || s.isMetadata != 0) {
    _jumpToByteBoundary(s);
    s.runningState = s.isMetadata != 0 ? _readMetadata : _copyUncompressed;
  } else {
    s
      ..runningState = _compressedBlockStart
      ..headerStep = _readContextMaps;
  }

  // Don't size the ring buffer, or check the limit or allocate metadata, from
  // a length read past the input.
  _verify(s);

  if (s.isMetadata != 0) {
    if (s.keepsMetadata != 0) {
      // The buffer grows as the content is read: a header declaring 16 MiB
      // doesn't take 16 MiB before they are received.
      s
        ..metadataLength = s.metaBlockLength
        ..metadata = Uint8List(min(s.metaBlockLength, _initialMetadataCapacity));
    }

    return;
  }

  // Every meta-block declares its length, which its data must have: a
  // stream larger than the limit is rejected before it's decoded.
  s.declaredOutputLength += s.metaBlockLength;

  if (s.maxOutputLength >= 0 && s.declaredOutputLength > s.maxOutputLength) {
    throw BrotliLimitException(s.maxOutputLength);
  }

  s.expectedTotalSize += s.metaBlockLength;

  if (s.expectedTotalSize > 1 << 30) {
    s.expectedTotalSize = 1 << 30;
  }

  if (s.ringBufferSize < s.maxRingBufferSize) {
    _maybeReallocateRingBuffer(s);
  }
}

int _readMetablockPartition(State s, int treeType, int numBlockTypes) {
  var offset = s.blockTrees[2 * treeType];

  if (numBlockTypes <= 1) {
    s.blockTrees[2 * treeType + 1] = offset;
    s.blockTrees[2 * treeType + 2] = offset;
    // RFC 7932, section 9.2. The reference Java decoder uses 2^28.
    return 1 << 24;
  }

  final blockTypeAlphabetSize = numBlockTypes + 2;

  offset += _readHuffmanCode(blockTypeAlphabetSize, blockTypeAlphabetSize, s.blockTrees, 2 * treeType, s);

  s.blockTrees[2 * treeType + 1] = offset;

  const blockLengthAlphabetSize = 26;

  offset += _readHuffmanCode(blockLengthAlphabetSize, blockLengthAlphabetSize, s.blockTrees, 2 * treeType + 1, s);

  s.blockTrees[2 * treeType + 2] = offset;

  return _readBlockLength(s.blockTrees, 2 * treeType + 1, s);
}

void _calculateDistanceLut(State s, int alphabetSizeLimit) {
  final distExtraBits = s.distExtraBits;
  final distOffset = s.distOffset;
  final npostfix = s.distancePostfixBits;
  final ndirect = s.numDirectDistanceCodes;
  final postfix = 1 << npostfix;
  var bits = 1;
  var half = 0;
  var i = 16;

  for (var j = 0; j < ndirect; j++) {
    distExtraBits[i] = 0;
    distOffset[i] = j + 1;
    i++;
  }

  while (i < alphabetSizeLimit) {
    final base = ndirect + ((((2 + half) << bits) - 4) << npostfix) + 1;

    for (var j = 0; j < postfix; j++) {
      distExtraBits[i] = bits;
      distOffset[i] = base + j;
      i++;
    }

    bits = bits + half;
    half = half ^ 1;
  }
}

// Steps of `_readMetablockHuffmanCodesAndContextMaps`, in `State.headerStep`.
const _readContextMaps = 0;
const _readLiteralTrees = 1;
const _readCommandTrees = 2;
const _readDistanceTrees = 3;
const _headerRead = 4;

void _readMetablockHuffmanCodesAndContextMaps(State s) {
  // Each Huffman tree of the tree groups is a checkpoint: when streaming, the
  // trees already read are not read again if the input runs out, so a header
  // received in small chunks is not parsed again from its start every time.
  if (s.headerStep == _readContextMaps) {
    _readContextMapsAndAllocateTreeGroups(s);
    s
      ..headerStep = _readLiteralTrees
      ..treeIndex = 0;
  }

  if (s.headerStep == _readLiteralTrees) {
    _readHuffmanTreeGroup(s, s.literalTreeGroup, 256, 256);
    s
      ..headerStep = _readCommandTrees
      ..treeIndex = 0;
  }

  if (s.headerStep == _readCommandTrees) {
    _readHuffmanTreeGroup(s, s.commandTreeGroup, 704, 704);
    s
      ..headerStep = _readDistanceTrees
      ..treeIndex = 0;
  }

  if (s.headerStep == _readDistanceTrees) {
    _readHuffmanTreeGroup(s, s.distanceTreeGroup, s.distanceAlphabetSizeMax, s.distanceAlphabetSizeLimit);
    s.headerStep = _headerRead;
  }

  _calculateDistanceLut(s, s.distanceAlphabetSizeLimit);

  s.contextMapSlice = 0;
  s.distContextMapSlice = 0;
  s.contextLookupOffset1 = s.contextModes[0] * 512;
  s.contextLookupOffset2 = s.contextLookupOffset1 + 256;
  s.literalTreeIdx = s.contextMap[0] & 0xFF;
  s.trivialLiteralContext = s.trivialLiteralContexts[0];
  s.commandTreeIdx = 0;
  s.rings[4] = 1;
  s.rings[5] = 0;
  s.rings[6] = 1;
  s.rings[7] = 0;
  s.rings[8] = 1;
  s.rings[9] = 0;
}

void _readContextMapsAndAllocateTreeGroups(State s) {
  s.numLiteralBlockTypes = _decodeVarLenUnsignedByte(s) + 1;
  s.literalBlockLength = _readMetablockPartition(s, 0, s.numLiteralBlockTypes);
  s.numCommandBlockTypes = _decodeVarLenUnsignedByte(s) + 1;
  s.commandBlockLength = _readMetablockPartition(s, 1, s.numCommandBlockTypes);
  s.numDistanceBlockTypes = _decodeVarLenUnsignedByte(s) + 1;
  s.distanceBlockLength = _readMetablockPartition(s, 2, s.numDistanceBlockTypes);

  _readMoreInput(s);
  _fillBitWindow(s);

  s.distancePostfixBits = _readFewBits(s, 2);
  s.numDirectDistanceCodes = _readFewBits(s, 4) << s.distancePostfixBits;
  s.contextModes = Int8List(s.numLiteralBlockTypes);

  for (var i = 0; i < s.numLiteralBlockTypes;) {
    final limit = min(i + 96, s.numLiteralBlockTypes);

    for (; i < limit; i++) {
      _fillBitWindow(s);
      s.contextModes[i] = _readFewBits(s, 2);
    }

    if (s.halfOffset > s.halfWaterline) {
      _doReadMoreInput(s);
    }
  }

  s.contextMap = Int8List(s.numLiteralBlockTypes << 6);

  final numLiteralTrees = _decodeContextMap(s.numLiteralBlockTypes << 6, s.contextMap, s);
  // As in the reference C decoder, the literals of a block type whose 64
  // contexts share one tree are read without looking their context up. The
  // Java decoder only does it when every block type has its own single tree.
  final contextMap = s.contextMap;
  final trivialLiteralContexts = Int8List(s.numLiteralBlockTypes);

  for (var i = 0; i < s.numLiteralBlockTypes; i++) {
    final offset = i << 6;
    final tree = contextMap[offset];
    var j = 1;

    while (j < 64 && contextMap[offset + j] == tree) {
      j++;
    }

    trivialLiteralContexts[i] = j == 64 ? 1 : 0;
  }

  s.trivialLiteralContexts = trivialLiteralContexts;

  s.distContextMap = Int8List(s.numDistanceBlockTypes << 2);
  final numDistTrees = _decodeContextMap(s.numDistanceBlockTypes << 2, s.distContextMap, s);
  s.literalTreeGroup = _allocateHuffmanTreeGroup(256, numLiteralTrees);
  s.commandTreeGroup = _allocateHuffmanTreeGroup(704, s.numCommandBlockTypes);

  var distanceAlphabetSizeMax = _calculateDistanceAlphabetSize(s.distancePostfixBits, s.numDirectDistanceCodes, 24);

  var distanceAlphabetSizeLimit = distanceAlphabetSizeMax;

  if (s.isLargeWindow == 1) {
    distanceAlphabetSizeMax = _calculateDistanceAlphabetSize(s.distancePostfixBits, s.numDirectDistanceCodes, 62);
    distanceAlphabetSizeLimit = _calculateDistanceAlphabetLimit(
      0x7FFFFFFC,
      s.distancePostfixBits,
      s.numDirectDistanceCodes,
    );
  }

  s
    ..distanceAlphabetSizeMax = distanceAlphabetSizeMax
    ..distanceAlphabetSizeLimit = distanceAlphabetSizeLimit
    ..distanceTreeGroup = _allocateHuffmanTreeGroup(distanceAlphabetSizeLimit, numDistTrees);
}

void _copyUncompressedData(State s) {
  final ringBuffer = s.ringBuffer;

  if (s.metaBlockLength <= 0) {
    _reload(s);
    s.runningState = _blockStart;
    return;
  }

  var chunkLength = min(s.ringBufferSize - s.pos, s.metaBlockLength);

  if (!s.input!.closed) {
    // Copy what has been received so far.
    final available = _availableBytes(s);

    if (available == 0) {
      _suspend(s);
    }

    chunkLength = min(chunkLength, available);
  }

  _copyBytes(s, ringBuffer, s.pos, chunkLength);
  // The bytes taken from the bit window may be past the end of the input.
  _verify(s);

  s.metaBlockLength -= chunkLength;
  s.pos += chunkLength;

  if (s.pos == s.ringBufferSize) {
    s.nextRunningState = _copyUncompressed;
    s.runningState = _initWrite;
    return;
  }

  if (s.metaBlockLength > 0) {
    // Wait for the rest of the meta-block.
    return;
  }

  _reload(s);

  s.runningState = _blockStart;
}

int _writeRingBuffer(State s) {
  final toWrite = min(s.outputLength - s.outputUsed, s.ringBufferBytesReady - s.ringBufferBytesWritten);

  if (toWrite != 0) {
    final start = s.outputOffset + s.outputUsed;

    s.output.setRange(start, start + toWrite, s.ringBuffer, s.ringBufferBytesWritten);
    s.outputUsed += toWrite;
    s.ringBufferBytesWritten += toWrite;
  }

  if (s.outputUsed < s.outputLength) {
    return 1;
  }

  // The chunk is full. An empty one (see `StreamDecoder._nextChunk`) is only
  // replaced once there is output for the next one.
  return s.outputLength == 0 && s.ringBufferBytesWritten == s.ringBufferBytesReady ? 1 : 0;
}

/// A group of [n] Huffman trees: their offsets, then their tables.
Int32List _allocateHuffmanTreeGroup(int alphabetSizeLimit, int n) {
  final maxTableSize = _maxHuffmanTableSize[(alphabetSizeLimit + 31) >> 5];
  final group = Int32List(n + n * maxTableSize);

  // The first table starts after the offsets.
  if (n > 0) {
    group[0] = n;
  }

  return group;
}

/// Reads the trees of [group] from `State.treeIndex` on.
void _readHuffmanTreeGroup(State s, Int32List group, int alphabetSizeMax, int alphabetSizeLimit) {
  // Offsets come first, one per tree, and the first one is never 0.
  final n = group[0];

  while (s.treeIndex < n) {
    _saveCheckpoint(s);

    final i = s.treeIndex;
    final size = _readHuffmanCode(alphabetSizeMax, alphabetSizeLimit, group, i, s);

    if (i + 1 < n) {
      group[i + 1] = group[i] + size;
    }

    s.treeIndex = i + 1;
  }
}

int _calculateFence(State s) {
  var result = s.ringBufferSize;

  if (s.isEager != 0) {
    result = min(result, s.ringBufferBytesWritten + s.outputLength - s.outputUsed);
  }

  return result;
}

/// Decodes commands with the bit reader and the state of the hot loop in
/// local variables, which the compiler keeps in registers.
///
/// It runs the `_mainLoop`, `_insertLoop`, `_readDistance` and `_copyLoop`
/// states of [_decompress], from one of the first two, while the bit reader
/// holds all the input that they can read: `halfOffset <= halfWaterline` where
/// those states have their checkpoints. Then nothing has to be verified nor
/// saved, since at least `_safeguard` bytes of input are left at each of them,
/// more than what is read until the next one.
///
/// It returns with everything back in [s], in the state from which
/// [_decompress] must go on: the one whose checkpoint found too little input,
/// or one that this function leaves to it (a write of the ring buffer, a copy
/// that wraps around it, or a reference to a dictionary).
void _processCommands(State s, int fence) {
  final ringBuffer = s.ringBuffer;
  final ringBufferData = s.ringBufferData;
  final ringBufferMask = s.ringBufferSize - 1;
  final intBuffer = s.intBuffer;
  final halfWaterline = s.halfWaterline;
  final cmdLookup = commandLookup;
  final lookup = contextLookup;
  final rings = s.rings;
  final literalTreeGroup = s.literalTreeGroup;
  final commandTreeGroup = s.commandTreeGroup;
  final distanceTreeGroup = s.distanceTreeGroup;
  final contextMap = s.contextMap;
  final distContextMap = s.distContextMap;
  final distExtraBits = s.distExtraBits;
  final distOffset = s.distOffset;
  final distancePostfixBits = s.distancePostfixBits;
  final maxBackwardDistance = s.maxBackwardDistance;

  var accumulator = s.accumulator;
  var bitOffset = s.bitOffset;
  var halfOffset = s.halfOffset;
  var pos = s.pos;
  var metaBlockLength = s.metaBlockLength;
  var commandBlockLength = s.commandBlockLength;
  var literalBlockLength = s.literalBlockLength;
  var distanceBlockLength = s.distanceBlockLength;
  final commandTreeIdx = s.commandTreeIdx;
  final literalTreeIdx = s.literalTreeIdx;
  final trivialLiteralContext = s.trivialLiteralContext != 0;
  final contextMapSlice = s.contextMapSlice;
  final contextLookupOffset1 = s.contextLookupOffset1;
  final contextLookupOffset2 = s.contextLookupOffset2;
  final distContextMapSlice = s.distContextMapSlice;
  var distRbIdx = s.distRbIdx;
  var maxDistance = s.maxDistance;
  var insertLength = s.insertLength;
  var copyLength = s.copyLength;
  var distanceCode = s.distanceCode;
  var distance = s.distance;
  var j = s.j;
  var state = s.runningState;
  var nextState = s.nextRunningState;

  outer:
  while (true) {
    if (state == _mainLoop) {
      if (metaBlockLength <= 0) {
        state = _blockStart;
        break;
      }

      if (halfOffset > halfWaterline || commandBlockLength == 0) {
        break;
      }

      commandBlockLength--;

      if (bitOffset >= _halfBitness) {
        accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
        bitOffset -= _halfBitness;
      }

      // `_readSymbol`.
      var val = accumulator >>> bitOffset;
      final offset = commandTreeGroup[commandTreeIdx] + (val & 0xFF);
      var entry = commandTreeGroup[offset];
      final bits = entry >> 16;
      var cmdCode = entry & 0xFFFF;

      if (bits <= 8) {
        bitOffset += bits;
      } else {
        entry = commandTreeGroup[offset + cmdCode + ((val & ((1 << bits) - 1)) >>> 8)];
        bitOffset += (entry >> 16) + 8;
        cmdCode = entry & 0xFFFF;
      }

      cmdCode <<= 2;

      final insertAndCopyExtraBits = cmdLookup[cmdCode];

      insertLength = cmdLookup[cmdCode + 1];
      copyLength = cmdLookup[cmdCode + 2];
      distanceCode = cmdLookup[cmdCode + 3];

      if (insertAndCopyExtraBits != 0) {
        final insertLengthExtraBits = insertAndCopyExtraBits & 0xFF;
        final copyLengthExtraBits = insertAndCopyExtraBits >> 8;

        if (insertLengthExtraBits + copyLengthExtraBits <= _halfBitness) {
          // Both fit in what one refill leaves in the bit window.
          if (bitOffset >= _halfBitness) {
            accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
            bitOffset -= _halfBitness;
          }

          val = accumulator >>> bitOffset;
          insertLength += val & ((1 << insertLengthExtraBits) - 1);
          copyLength += (val >>> insertLengthExtraBits) & ((1 << copyLengthExtraBits) - 1);
          bitOffset += insertLengthExtraBits + copyLengthExtraBits;
        } else if (_halfBitness >= 24) {
          // Each of them fits in what a refill leaves.
          if (bitOffset >= _halfBitness) {
            accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
            bitOffset -= _halfBitness;
          }

          insertLength += (accumulator >>> bitOffset) & ((1 << insertLengthExtraBits) - 1);
          bitOffset += insertLengthExtraBits;

          if (bitOffset >= _halfBitness) {
            accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
            bitOffset -= _halfBitness;
          }

          copyLength += (accumulator >>> bitOffset) & ((1 << copyLengthExtraBits) - 1);
          bitOffset += copyLengthExtraBits;
        } else {
          s
            ..accumulator = accumulator
            ..bitOffset = bitOffset
            ..halfOffset = halfOffset;
          _fillBitWindow(s);
          insertLength += _readBits(s, insertLengthExtraBits);
          _fillBitWindow(s);
          copyLength += _readBits(s, copyLengthExtraBits);
          accumulator = s.accumulator;
          bitOffset = s.bitOffset;
          halfOffset = s.halfOffset;
        }
      }

      // Like the reference C decoder, reject the command before decoding up
      // to 16 MiB of literals that would not fit in the meta-block (the Java
      // decoder decodes and outputs them, and fails afterwards).
      if (insertLength > metaBlockLength) {
        s
          ..accumulator = accumulator
          ..bitOffset = bitOffset
          ..halfOffset = halfOffset;
        throw const BrotliException('Invalid metablock length');
      }

      j = 0;
      state = _insertLoop;
    }

    // `_insertLoop`.
    if (j < insertLength) {
      if (trivialLiteralContext) {
        final tableOffset = literalTreeGroup[literalTreeIdx];

        do {
          if (halfOffset > halfWaterline || literalBlockLength == 0) {
            break outer;
          }

          // The literals that can be read before any of these checks is due
          // again: each one takes at most 15 bits, so `_literalsPerHalf` of
          // them fit in what a refill of the bit window adds, and 2 refills
          // may be due before the first one.
          var count = insertLength - j;

          if (count > literalBlockLength) {
            count = literalBlockLength;
          }

          final halves = halfWaterline - halfOffset - 2;

          if (count > halves * _literalsPerHalf) {
            count = halves > 0 ? halves * _literalsPerHalf : 1;
          }

          // Last, and never negative: at or past the fence no literal is
          // read, and the check after them leaves for the write.
          final room = fence - pos;

          if (count > room) {
            count = room > 0 ? room : 0;
          }

          literalBlockLength -= count;
          j += count;

          for (final end = pos + count; pos < end;) {
            if (bitOffset >= _halfBitness) {
              accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
              bitOffset -= _halfBitness;
            }

            final val = accumulator >>> bitOffset;
            final offset = tableOffset + (val & 0xFF);
            var entry = literalTreeGroup[offset];
            final bits = entry >> 16;

            if (bits <= 8) {
              bitOffset += bits;
            } else {
              entry = literalTreeGroup[offset + (entry & 0xFFFF) + ((val & ((1 << bits) - 1)) >>> 8)];
              bitOffset += (entry >> 16) + 8;
            }

            ringBuffer[pos++] = entry;
          }

          if (pos >= fence) {
            nextState = _insertLoop;
            state = _initWrite;
            break outer;
          }
        } while (j < insertLength);
      } else {
        var prevByte1 = ringBuffer[(pos - 1) & ringBufferMask] & 0xFF;
        var prevByte2 = ringBuffer[(pos - 2) & ringBufferMask] & 0xFF;

        do {
          if (halfOffset > halfWaterline || literalBlockLength == 0) {
            break outer;
          }

          literalBlockLength--;

          final literalContext = lookup[contextLookupOffset1 + prevByte1] | lookup[contextLookupOffset2 + prevByte2];
          final treeIdx = contextMap[contextMapSlice + literalContext] & 0xFF;

          if (bitOffset >= _halfBitness) {
            accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
            bitOffset -= _halfBitness;
          }

          final val = accumulator >>> bitOffset;
          final offset = literalTreeGroup[treeIdx] + (val & 0xFF);
          var entry = literalTreeGroup[offset];
          final bits = entry >> 16;

          if (bits <= 8) {
            bitOffset += bits;
          } else {
            entry = literalTreeGroup[offset + (entry & 0xFFFF) + ((val & ((1 << bits) - 1)) >>> 8)];
            bitOffset += (entry >> 16) + 8;
          }

          prevByte2 = prevByte1;
          prevByte1 = entry & 0xFF;
          ringBuffer[pos++] = prevByte1;
          j++;

          if (pos >= fence) {
            nextState = _insertLoop;
            state = _initWrite;
            break outer;
          }
        } while (j < insertLength);
      }
    }

    metaBlockLength -= insertLength;

    if (metaBlockLength <= 0) {
      state = _mainLoop;
      continue;
    }

    // `_readDistance`.
    var distanceSymbol = distanceCode;

    if (distanceCode < 0) {
      distance = rings[distRbIdx];
    } else {
      if (halfOffset > halfWaterline || distanceBlockLength == 0) {
        state = _readDistance;
        break;
      }

      distanceBlockLength--;

      if (bitOffset >= _halfBitness) {
        accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
        bitOffset -= _halfBitness;
      }

      final val = accumulator >>> bitOffset;
      final offset = distanceTreeGroup[distContextMap[distContextMapSlice + distanceCode] & 0xFF] + (val & 0xFF);
      var entry = distanceTreeGroup[offset];
      final bits = entry >> 16;

      if (bits <= 8) {
        bitOffset += bits;
      } else {
        entry = distanceTreeGroup[offset + (entry & 0xFFFF) + ((val & ((1 << bits) - 1)) >>> 8)];
        bitOffset += (entry >> 16) + 8;
      }

      distanceSymbol = entry & 0xFFFF;

      if (distanceSymbol < 16) {
        distance =
            rings[(distRbIdx + _distanceShortCodeIndexOffset[distanceSymbol]) & 0x3] +
            _distanceShortCodeValueOffset[distanceSymbol];

        // A distance must be positive (RFC 7932, section 4), as in the
        // reference C decoder.
        if (distance <= 0) {
          s
            ..accumulator = accumulator
            ..bitOffset = bitOffset
            ..halfOffset = halfOffset;
          throw const BrotliException('Invalid distance');
        }
      } else {
        final extraBits = distExtraBits[distanceSymbol];

        if (_halfBitness >= 24 || extraBits <= _halfBitness) {
          // They fit in what a refill leaves.
          if (bitOffset + extraBits > _bitness) {
            accumulator = (intBuffer[halfOffset++] << _halfBitness) | (accumulator >>> _halfBitness);
            bitOffset -= _halfBitness;
          }

          distance =
              distOffset[distanceSymbol] +
              (((accumulator >>> bitOffset) & ((1 << extraBits) - 1)) << distancePostfixBits);
          bitOffset += extraBits;
        } else {
          s
            ..accumulator = accumulator
            ..bitOffset = bitOffset
            ..halfOffset = halfOffset;
          _fillBitWindow(s);
          distance = distOffset[distanceSymbol] + (_readBits(s, extraBits) << distancePostfixBits);
          accumulator = s.accumulator;
          bitOffset = s.bitOffset;
          halfOffset = s.halfOffset;
        }
      }
    }

    if (maxDistance != maxBackwardDistance && pos < maxBackwardDistance) {
      maxDistance = pos;
    } else {
      maxDistance = maxBackwardDistance;
    }

    if (distance > maxDistance) {
      // See `_readDistance` in `_decompress`.
      if (distanceSymbol > 0 && distance - maxDistance - 1 < s.cdTotalSize) {
        distRbIdx = (distRbIdx + 1) & 0x3;
        rings[distRbIdx] = distance;
      }

      state = _useDictionary;
      break;
    }

    if (distanceSymbol > 0) {
      distRbIdx = (distRbIdx + 1) & 0x3;
      rings[distRbIdx] = distance;
    }

    if (copyLength > metaBlockLength) {
      s
        ..accumulator = accumulator
        ..bitOffset = bitOffset
        ..halfOffset = halfOffset;
      throw const BrotliException('Invalid backward reference');
    }

    // `_copyLoop`.
    var src = (pos - distance) & ringBufferMask;
    final srcEnd = src + copyLength;
    final dstEnd = pos + copyLength;

    if (srcEnd >= ringBufferMask || dstEnd >= ringBufferMask) {
      j = 0;
      state = _copyLoop;
      break;
    }

    // Each loop may copy a few bytes more than asked, which the slack of the
    // ring buffer has room for. They land where the next bytes are written,
    // which no distance reaches.
    if (_hasWideCopies) {
      var dst = pos;

      if (distance < 8) {
        if (copyLength <= 8 || src > pos) {
          for (var k = 0; k < copyLength; k += 4) {
            ringBuffer[dst++] = ringBuffer[src++];
            ringBuffer[dst++] = ringBuffer[src++];
            ringBuffer[dst++] = ringBuffer[src++];
            ringBuffer[dst++] = ringBuffer[src++];
          }

          dst = dstEnd;
        } else {
          for (var k = 0; k < 8; k++) {
            ringBuffer[dst++] = ringBuffer[src++];
          }

          src = dst - _widePeriod[distance];
        }
      } else if (copyLength > _maxWideCopyLength && (srcEnd <= pos || dstEnd <= src)) {
        ringBuffer.setRange(pos, dstEnd, ringBuffer, src);
        dst = dstEnd;
      }

      if (dst < dstEnd) {
        // Most copies are short: 16 bytes at once, then the rest.
        ringBufferData.setUint64(dst, ringBufferData.getUint64(src, Endian.little), Endian.little);
        ringBufferData.setUint64(dst + 8, ringBufferData.getUint64(src + 8, Endian.little), Endian.little);

        dst += 16;
        src += 16;

        for (; dst < dstEnd; dst += 8, src += 8) {
          ringBufferData.setUint64(dst, ringBufferData.getUint64(src, Endian.little), Endian.little);
        }
      }
    } else if (copyLength < 12 || (srcEnd > pos && dstEnd > src)) {
      var dst = pos;

      for (var k = 0; k < copyLength; k += 4) {
        ringBuffer[dst++] = ringBuffer[src++];
        ringBuffer[dst++] = ringBuffer[src++];
        ringBuffer[dst++] = ringBuffer[src++];
        ringBuffer[dst++] = ringBuffer[src++];
      }
    } else {
      ringBuffer.setRange(pos, dstEnd, ringBuffer, src);
    }

    metaBlockLength -= copyLength;
    pos = dstEnd;
    state = _mainLoop;
  }

  s
    ..accumulator = accumulator
    ..bitOffset = bitOffset
    ..halfOffset = halfOffset
    ..pos = pos
    ..metaBlockLength = metaBlockLength
    ..commandBlockLength = commandBlockLength
    ..literalBlockLength = literalBlockLength
    ..distanceBlockLength = distanceBlockLength
    ..distRbIdx = distRbIdx
    ..maxDistance = maxDistance
    ..insertLength = insertLength
    ..copyLength = copyLength
    ..distanceCode = distanceCode
    ..distance = distance
    ..j = j
    ..runningState = state
    ..nextRunningState = nextState;
}

void _decompress(State s) {
  if (s.runningState == _uninitialized) {
    throw const BrotliException("Can't decompress until initialized");
  }

  if (s.runningState == _closed) {
    throw const BrotliException("Can't decompress after close");
  }

  if (s.runningState == _initialized) {
    final windowBits = _decodeWindowBits(s);

    if (windowBits == -1) {
      throw const BrotliException("Invalid 'windowBits' code");
    }

    s.maxRingBufferSize = 1 << windowBits;
    s.maxBackwardDistance = s.maxRingBufferSize - 16;
    s.runningState = _blockStart;
  }

  final lookup = contextLookup;
  final cmdLookup = commandLookup;
  var fence = _calculateFence(s);
  var ringBufferMask = s.ringBufferSize - 1;
  var ringBuffer = s.ringBuffer;

  while (s.runningState != _finished) {
    switch (s.runningState) {
      case _blockStart:
        if (s.metaBlockLength < 0) {
          throw const BrotliException('Invalid metablock length');
        }

        _saveCheckpoint(s);
        _readNextMetablockHeader(s);
        fence = _calculateFence(s);
        ringBufferMask = s.ringBufferSize - 1;
        ringBuffer = s.ringBuffer;
        continue;
      case _compressedBlockStart:
        _saveCheckpoint(s);
        _readMetablockHuffmanCodesAndContextMaps(s);
        s.runningState = _mainLoop;
        continue;
      case _mainLoop:
        if (s.halfOffset <= s.halfWaterline && s.commandBlockLength != 0) {
          _processCommands(s, fence);
          continue;
        }

        // Too little input is left in the bit reader to decode a command
        // without checking: this one is decoded step by step, from here on.
        if (s.metaBlockLength <= 0) {
          s.runningState = _blockStart;
          continue;
        }

        _checkpoint(s);

        if (s.commandBlockLength == 0) {
          _decodeCommandBlockSwitch(s);
        }

        s.commandBlockLength--;

        _fillBitWindow(s);

        final cmdCode = _readSymbol(s.commandTreeGroup, s.commandTreeIdx, s) << 2;
        final insertAndCopyExtraBits = cmdLookup[cmdCode];
        final insertLengthOffset = cmdLookup[cmdCode + 1];
        final copyLengthOffset = cmdLookup[cmdCode + 2];

        s.distanceCode = cmdLookup[cmdCode + 3];

        _fillBitWindow(s);

        final insertLengthExtraBits = insertAndCopyExtraBits & 0xFF;
        s.insertLength = insertLengthOffset + _readBits(s, insertLengthExtraBits);

        _fillBitWindow(s);

        final copyLengthExtraBits = insertAndCopyExtraBits >> 8;
        s.copyLength = copyLengthOffset + _readBits(s, copyLengthExtraBits);

        // Like the reference C decoder, reject the command before decoding up
        // to 16 MiB of literals that would not fit in the meta-block (the Java
        // decoder decodes and outputs them, and fails afterwards).
        if (s.insertLength > s.metaBlockLength) {
          throw const BrotliException('Invalid metablock length');
        }

        s.j = 0;
        s.runningState = _insertLoop;

        continue;
      case _insertLoop:
        if (s.j < s.insertLength) {
          if (s.halfOffset <= s.halfWaterline && s.literalBlockLength != 0) {
            _processCommands(s, fence);
            continue;
          }

          _checkpoint(s);

          if (s.literalBlockLength == 0) {
            _decodeLiteralBlockSwitch(s);
          }

          if (s.halfOffset <= s.halfWaterline) {
            continue;
          }
        } else if (s.halfOffset <= s.halfWaterline && (s.distanceCode < 0 || s.distanceBlockLength != 0)) {
          _processCommands(s, fence);
          continue;
        }

        if (s.trivialLiteralContext != 0) {
          while (s.j < s.insertLength) {
            _checkpoint(s);

            if (s.literalBlockLength == 0) {
              _decodeLiteralBlockSwitch(s);

              if (s.trivialLiteralContext == 0) {
                // The literals of the new block are read by the other loop.
                break;
              }
            }

            s.literalBlockLength--;

            _fillBitWindow(s);

            ringBuffer[s.pos] = _readSymbol(s.literalTreeGroup, s.literalTreeIdx, s);

            s.pos++;
            s.j++;

            if (s.pos >= fence) {
              _verify(s);
              s.nextRunningState = _insertLoop;
              s.runningState = _initWrite;
              break;
            }
          }
        } else {
          var prevByte1 = ringBuffer[(s.pos - 1) & ringBufferMask] & 0xFF;
          var prevByte2 = ringBuffer[(s.pos - 2) & ringBufferMask] & 0xFF;

          while (s.j < s.insertLength) {
            _checkpoint(s);

            if (s.literalBlockLength == 0) {
              _decodeLiteralBlockSwitch(s);

              if (s.trivialLiteralContext != 0) {
                break;
              }
            }

            final literalContext =
                lookup[s.contextLookupOffset1 + prevByte1] | lookup[s.contextLookupOffset2 + prevByte2];
            final literalTreeIdx = s.contextMap[s.contextMapSlice + literalContext] & 0xFF;

            s.literalBlockLength--;
            prevByte2 = prevByte1;

            _fillBitWindow(s);

            prevByte1 = _readSymbol(s.literalTreeGroup, literalTreeIdx, s);
            ringBuffer[s.pos] = prevByte1;
            s.pos++;
            s.j++;

            if (s.pos >= fence) {
              _verify(s);
              s.nextRunningState = _insertLoop;
              s.runningState = _initWrite;
              break;
            }
          }
        }

        if (s.runningState != _insertLoop || s.j < s.insertLength) {
          continue;
        }

        // The command, or the last literal, must be within the input.
        _verify(s);

        s.metaBlockLength -= s.insertLength;

        if (s.metaBlockLength <= 0) {
          s.runningState = _mainLoop;
          continue;
        }

        s.runningState = _readDistance;
        continue;
      case _readDistance:
        var distanceCode = s.distanceCode;

        if (distanceCode < 0) {
          s.distance = s.rings[s.distRbIdx];
        } else {
          _checkpoint(s);

          if (s.distanceBlockLength == 0) {
            _decodeDistanceBlockSwitch(s);
          }

          s.distanceBlockLength--;

          _fillBitWindow(s);

          final distTreeIdx = s.distContextMap[s.distContextMapSlice + distanceCode] & 0xFF;
          distanceCode = _readSymbol(s.distanceTreeGroup, distTreeIdx, s);

          if (distanceCode < 16) {
            final index = (s.distRbIdx + _distanceShortCodeIndexOffset[distanceCode]) & 0x3;
            s.distance = s.rings[index] + _distanceShortCodeValueOffset[distanceCode];

            // A distance must be positive (RFC 7932, section 4), as in the
            // reference C decoder. The Java one only rejects negative
            // distances: with 0, it copies what the ring buffer holds where
            // the copy goes.
            if (s.distance <= 0) {
              throw const BrotliException('Invalid distance');
            }
          } else {
            final extraBits = s.distExtraBits[distanceCode];
            int bits;

            if (s.bitOffset + extraBits <= _bitness) {
              bits = _readFewBits(s, extraBits);
            } else {
              _fillBitWindow(s);
              bits = _readBits(s, extraBits);
            }

            s.distance = s.distOffset[distanceCode] + (bits << s.distancePostfixBits);
          }

          _verify(s);
        }

        if (s.maxDistance != s.maxBackwardDistance && s.pos < s.maxBackwardDistance) {
          s.maxDistance = s.pos;
        } else {
          s.maxDistance = s.maxBackwardDistance;
        }

        if (s.distance > s.maxDistance) {
          // A copy from the compound dictionary updates the last distances as
          // one from the window does: not for distance code 0, as in the C
          // decoder. The Java decoder updates them for any code, in
          // `initializeCompoundDictionaryCopy`.
          if (distanceCode > 0 && s.distance - s.maxDistance - 1 < s.cdTotalSize) {
            s.distRbIdx = (s.distRbIdx + 1) & 0x3;
            s.rings[s.distRbIdx] = s.distance;
          }

          s.runningState = _useDictionary;
          continue;
        }

        if (distanceCode > 0) {
          s.distRbIdx = (s.distRbIdx + 1) & 0x3;
          s.rings[s.distRbIdx] = s.distance;
        }

        if (s.copyLength > s.metaBlockLength) {
          throw const BrotliException('Invalid backward reference');
        }

        s.j = 0;
        s.runningState = _copyLoop;
        continue;
      case _copyLoop:
        var src = (s.pos - s.distance) & ringBufferMask;
        var dst = s.pos;
        final copyLength = s.copyLength - s.j;
        final srcEnd = src + copyLength;
        final dstEnd = dst + copyLength;

        if ((srcEnd < ringBufferMask) && (dstEnd < ringBufferMask)) {
          if (copyLength < 12 || (srcEnd > dst && dstEnd > src)) {
            for (var k = 0; k < copyLength; k += 4) {
              ringBuffer[dst++] = ringBuffer[src++];
              ringBuffer[dst++] = ringBuffer[src++];
              ringBuffer[dst++] = ringBuffer[src++];
              ringBuffer[dst++] = ringBuffer[src++];
            }
          } else {
            ringBuffer.setRange(dst, dstEnd, ringBuffer, src);
          }

          s.j += copyLength;
          s.metaBlockLength -= copyLength;
          s.pos += copyLength;
        } else {
          for (; s.j < s.copyLength;) {
            ringBuffer[s.pos] = ringBuffer[(s.pos - s.distance) & ringBufferMask];
            s.metaBlockLength--;
            s.pos++;
            s.j++;

            if (s.pos >= fence) {
              s.nextRunningState = _copyLoop;
              s.runningState = _initWrite;
              break;
            }
          }
        }

        if (s.runningState == _copyLoop) {
          s.runningState = _mainLoop;
        }

        continue;
      case _useDictionary:
        _doUseDictionary(s, fence);
        continue;
      case _copyCompoundDictionary:
        s.pos += _copyFromCompoundDictionary(s, fence);

        if (s.pos >= fence) {
          s.nextRunningState = _copyCompoundDictionary;
          s.runningState = _initWrite;
          return;
        }

        s.runningState = _mainLoop;

        continue;
      case _readMetadata:
        if (s.keepsMetadata == 0) {
          while (s.metaBlockLength > 0) {
            _checkpoint(s);

            _fillBitWindow(s);

            _readFewBits(s, 8);
            s.metaBlockLength--;
          }

          s.runningState = _blockStart;
          continue;
        }

        final metadataLength = s.metadataLength;
        var metadata = s.metadata;

        while (s.metaBlockLength > 0) {
          _checkpoint(s);

          _fillBitWindow(s);

          // Going back to a checkpoint restores the remaining length, so the
          // bytes read again land where they were.
          final index = metadataLength - s.metaBlockLength;

          if (index == metadata.length) {
            // Doubled, up to the length of the block: it grows with the
            // input received, which ends up filling it exactly.
            metadata = Uint8List(min(2 * index, metadataLength))..setRange(0, index, metadata);
            s.metadata = metadata;
          }

          metadata[index] = _readFewBits(s, 8);
          s.metaBlockLength--;
        }

        if (metadataLength == 0) {
          // Encoders also use empty metadata blocks as padding when they
          // flush: not reported.
          s.runningState = _blockStart;
          continue;
        }

        // The last bytes may have been read past the input.
        _verify(s);

        // Write the output decoded before the metadata, so that it comes
        // first.
        s
          ..nextRunningState = _metadataDone
          ..runningState = _initWrite;
        continue;
      case _metadataDone:
        // Hand it over only once, even if decoding resumed from here.
        if (s.metadata.isNotEmpty) {
          s
            ..completedMetadata = s.metadata
            ..metadata = Uint8List(0);
        }

        s.runningState = _blockStart;
        return;
      case _copyUncompressed:
        _saveCheckpoint(s);
        _copyUncompressedData(s);
        continue;
      case _initWrite:
        s.ringBufferBytesReady = min(s.pos, s.ringBufferSize);
        s.runningState = _write;
        continue;
      case _write:
        // Never output data past the end of a meta-block, as the reference C
        // decoder: a dictionary word or copy ran past it.
        if (s.metaBlockLength < 0) {
          throw const BrotliException('Invalid metablock length');
        }

        if (_writeRingBuffer(s) == 0) {
          return;
        }

        if (s.pos >= s.maxBackwardDistance) {
          s.maxDistance = s.maxBackwardDistance;
        }

        if (s.pos >= s.ringBufferSize) {
          if (s.pos > s.ringBufferSize) {
            ringBuffer.setRange(0, s.pos - s.ringBufferSize, ringBuffer, s.ringBufferSize);
          }

          s.pos &= ringBufferMask;
          s.ringBufferBytesWritten = 0;
        }

        s.runningState = s.nextRunningState;
        // Never go back past output that was written.
        _saveCheckpoint(s);
        continue;
      default:
        throw BrotliException('Unexpected state: ${s.runningState}');
    }
  }

  if (s.runningState == _finished) {
    if (s.metaBlockLength < 0) {
      throw const BrotliException('Invalid metablock length');
    }

    _jumpToByteBoundary(s);
    _verify(s);
    // Unlike the reference Java decoder, bytes after the end of the stream
    // are ignored, as the reference C decoder and browsers do. Java only
    // rejected them when the end of the input was already buffered, so it
    // depended on how many there were.
    _checkHealth(s);
  }
}

void _attachDictionaryChunk(State s, List<int> data) {
  if (s.runningState != _uninitialized) {
    throw const BrotliException('State must be freshly initialized');
  }

  if (s.cdNumChunks == 0) {
    s.cdChunks = List.filled(16, Uint8List(0));
    s.cdChunkOffsets = Int32List(16);
    s.cdBlockBits = -1;
  }

  if (s.cdNumChunks == 15) {
    throw const BrotliException('Too many dictionary chunks');
  }

  s.cdChunks[s.cdNumChunks] = data is Uint8List ? data : Uint8List.fromList(data);
  s.cdNumChunks++;
  s.cdTotalSize += data.length;
  s.cdChunkOffsets[s.cdNumChunks] = s.cdTotalSize;
}

void _doUseDictionary(State s, int fence) {
  final data = dictionaryData;

  if (s.distance > 0x7FFFFFFC) {
    throw const BrotliException('Invalid backward reference');
  }

  final address = s.distance - s.maxDistance - 1 - s.cdTotalSize;

  if (address < 0) {
    _initializeCompoundDictionaryCopy(s, -address - 1, s.copyLength);
    s.runningState = _copyCompoundDictionary;
  } else {
    final wordLength = s.copyLength;

    if (wordLength > 31) {
      throw const BrotliException('Invalid backward reference');
    }

    final shift = dictionarySizeBits[wordLength];

    if (shift == 0) {
      throw const BrotliException('Invalid backward reference');
    }

    var offset = dictionaryOffsets[wordLength];
    final mask = (1 << shift) - 1;
    final wordIdx = address & mask;
    final transformIdx = address >>> shift;

    offset += wordIdx * wordLength;

    if (transformIdx >= rfcTransforms.numTransforms) {
      throw const BrotliException('Invalid backward reference');
    }

    final len = transformDictionaryWord(s.ringBuffer, s.pos, data, offset, wordLength, rfcTransforms, transformIdx);

    s.pos += len;
    s.metaBlockLength -= len;

    if (s.pos >= fence) {
      s.nextRunningState = _mainLoop;
      s.runningState = _initWrite;
    } else {
      s.runningState = _mainLoop;
    }
  }
}

void _initializeCompoundDictionary(State s) {
  s.cdBlockMap = Int8List(1 << 8);
  var blockBits = 8;
  // If this function is executed, then s.cdTotalSize > 0.
  while (((s.cdTotalSize - 1) >>> blockBits) != 0) {
    blockBits++;
  }

  blockBits -= 8;

  s.cdBlockBits = blockBits;
  var cursor = 0;
  var index = 0;

  while (cursor < s.cdTotalSize) {
    while (s.cdChunkOffsets[index + 1] < cursor) {
      index++;
    }

    s.cdBlockMap[cursor >>> blockBits] = index;
    cursor += 1 << blockBits;
  }
}

void _initializeCompoundDictionaryCopy(State s, int address, int length) {
  if (s.cdBlockBits == -1) {
    _initializeCompoundDictionary(s);
  }

  var index = s.cdBlockMap[address >>> s.cdBlockBits];

  while (address >= s.cdChunkOffsets[index + 1]) {
    index++;
  }

  // The whole copy must be within the dictionary. The reference Java decoder
  // has this comparison reversed (`cdTotalSize > address + length`); this
  // follows the C decoder instead.
  if (length > s.cdTotalSize - address) {
    throw const BrotliException('Invalid backward reference');
  }

  // The last distances are updated when the distance is read.
  s.metaBlockLength -= length;
  s.cdBrIndex = index;
  s.cdBrOffset = address - s.cdChunkOffsets[index];
  s.cdBrLength = length;
  s.cdBrCopied = 0;
}

int _copyFromCompoundDictionary(State s, int fence) {
  var pos = s.pos;
  final origPos = pos;

  while (s.cdBrLength != s.cdBrCopied) {
    final space = fence - pos;

    final chunkLength = s.cdChunkOffsets[s.cdBrIndex + 1] - s.cdChunkOffsets[s.cdBrIndex];
    final remChunkLength = chunkLength - s.cdBrOffset;
    var length = s.cdBrLength - s.cdBrCopied;

    if (length > remChunkLength) {
      length = remChunkLength;
    }

    if (length > space) {
      length = space;
    }

    s.ringBuffer.setRange(pos, pos + length, s.cdChunks[s.cdBrIndex], s.cdBrOffset);
    pos += length;
    s.cdBrOffset += length;
    s.cdBrCopied += length;

    if (length == remChunkLength) {
      s.cdBrIndex++;
      s.cdBrOffset = 0;
    }

    if (pos >= fence) {
      break;
    }
  }
  return pos - origPos;
}

int _getNextKey(int key, int len) {
  var step = 1 << (len - 1);

  while ((key & step) != 0) {
    step >>= 1;
  }

  return (key & (step - 1)) + step;
}

void _replicateValue(Int32List table, int offset, int step, int end, int item) {
  do {
    end -= step;
    table[offset + end] = item;
  } while (end > 0);
}

int _nextTableBitSize(Int32List count, int len, int rootBits) {
  var left = 1 << (len - rootBits);

  while (len < 15) {
    left -= count[len];
    if (left <= 0) {
      break;
    }
    len++;
    left <<= 1;
  }

  return len - rootBits;
}

/// Builds the lookup table of the Huffman code with the given [codeLengths]
/// at the offset `tableGroup[tableIdx]`, and returns its size.
int _buildHuffmanTable(
  State s,
  Int32List tableGroup,
  int tableIdx,
  int rootBits,
  Int32List codeLengths,
  int codeLengthsSize,
) {
  final count = s.lengthCounts..fillRange(0, 16, 0);

  for (var symbol = 0; symbol < codeLengthsSize; symbol++) {
    count[codeLengths[symbol]]++;
  }

  return _buildCountedHuffmanTable(s, tableGroup, tableIdx, rootBits, codeLengths, codeLengthsSize);
}

/// [_buildHuffmanTable], with the number of codes of each length, but 0,
/// already in `State.lengthCounts`.
int _buildCountedHuffmanTable(
  State s,
  Int32List tableGroup,
  int tableIdx,
  int rootBits,
  Int32List codeLengths,
  int codeLengthsSize,
) {
  var sorted = s.sortedSymbols;

  if (sorted.length < codeLengthsSize) {
    sorted = s.sortedSymbols = Int32List(codeLengthsSize);
  }

  final count = s.lengthCounts;
  // Every offset that is read is written first.
  final offset = s.lengthOffsets;

  offset[1] = 0;

  for (var len = 1; len < 15; len++) {
    offset[len + 1] = offset[len] + count[len];
  }

  for (var symbol = 0; symbol < codeLengthsSize; symbol++) {
    final len = codeLengths[symbol];

    if (len != 0) {
      sorted[offset[len]++] = symbol;
    }
  }

  return _fillHuffmanTable(s, tableGroup, tableGroup[tableIdx], rootBits, offset[15]);
}

/// Fills the lookup table of a Huffman code at [tableOffset], and returns its
/// size.
///
/// The [symbolCount] symbols of the code are in `State.sortedSymbols`, in the
/// order of their codes (by length, then by value), and the number of codes
/// of each length is in `State.lengthCounts`.
int _fillHuffmanTable(State s, Int32List tableGroup, int tableOffset, int rootBits, int symbolCount) {
  final sorted = s.sortedSymbols;
  final count = s.lengthCounts;
  var tableBits = rootBits;
  var tableSize = 1 << tableBits;
  var totalSize = tableSize;

  if (symbolCount == 1) {
    tableGroup.fillRange(tableOffset, tableOffset + totalSize, sorted[0]);
    return totalSize;
  }

  var key = 0;
  var symbol = 0;

  for (var len = 1, step = 2; len <= rootBits; len++, step <<= 1) {
    for (var n = count[len]; n > 0; n--) {
      final item = len << 16 | sorted[symbol++];

      for (var index = tableOffset + key; index < tableOffset + tableSize; index += step) {
        tableGroup[index] = item;
      }

      key = _getNextKey(key, len);
    }
  }

  final mask = totalSize - 1;
  var low = -1;
  var currentOffset = tableOffset;

  for (var len = rootBits + 1, step = 2; len <= 15; len++, step <<= 1) {
    for (; count[len] > 0; count[len]--) {
      if ((key & mask) != low) {
        currentOffset += tableSize;
        tableBits = _nextTableBitSize(count, len, rootBits);
        tableSize = 1 << tableBits;
        totalSize += tableSize;
        low = key & mask;
        tableGroup[tableOffset + low] = (tableBits + rootBits) << 16 | (currentOffset - tableOffset - low);
      }

      _replicateValue(
        tableGroup,
        currentOffset + (key >> rootBits),
        step,
        tableSize,
        (len - rootBits) << 16 | sorted[symbol++],
      );

      key = _getNextKey(key, len);
    }
  }

  return totalSize;
}

void _readMoreInput(State s) {
  if (s.halfOffset > s.halfWaterline) {
    _doReadMoreInput(s);
  }
}

void _doReadMoreInput(State s) {
  if ((s.isCareful | s.endOfStreamReached) != 0) {
    // Nothing to read: the rest of the input was not received yet (streaming,
    // until the decoder is resumed), or there is none.
    _verify(s);
    return;
  }

  final input = s.input!;
  final readOffset = s.halfOffset << _logHalfSize;
  var bytesInBuffer = _capacity - readOffset;
  // Move unused bytes to the head of the buffer.
  s.byteBuffer.setRange(0, bytesInBuffer, s.byteBuffer, readOffset);
  s.halfOffset = 0;

  while (bytesInBuffer < _capacity) {
    final spaceLeft = _capacity - bytesInBuffer;
    final len = input.read(s.byteBuffer, bytesInBuffer, spaceLeft);

    if (len <= 0) {
      if (input.closed) {
        s.endOfStreamReached = 1;
      } else {
        s.isCareful = 1;
      }

      // Either way, the buffer isn't full: check from where less than
      // `_safeguard` bytes are left that the decoder doesn't read past them.
      // Not a shift of a negative number: on JavaScript, its result is
      // unsigned.
      s.halfWaterline = bytesInBuffer > _safeguard ? (bytesInBuffer - _safeguard) >> _logHalfSize : -1;
      s.tailBytes = bytesInBuffer;
      _bytesToNibbles(s, bytesInBuffer + _halfSize - 1);
      return;
    }

    bytesInBuffer += len;
  }

  s.tailBytes = bytesInBuffer;
  _bytesToNibbles(s, bytesInBuffer);
}

// Streaming.
//
// When the input is not closed, decoding stops where it runs out of input,
// and resumes when more is added. The bit reader can't tell where the
// received input ends while reading, so the decoder saves its state at
// "checkpoints" from which it can resume, and verifies that it didn't read
// past the input before any effect that can't be undone (as writing output).
// If it did, it goes back to the last checkpoint and waits for more input.
// The reference C decoder does the same for commands, and keeps partial
// progress in sub-states elsewhere.
//
// While the bit reader holds all the input that the decoder can read before
// the next check, nothing is verified nor saved, except at the start of
// meta-block headers and when the buffer is refilled.
//
// The end of a closed input is handled by the same verifications: a decoder
// that read past it has a truncated stream, and fails before any effect of
// what it read there. The reference Java decoder goes on decoding what its
// buffer holds after the input, until some check fails or the buffer ends.

/// Thrown to stop decoding until more input is added.
final class _NeedsMoreInput implements Exception {
  const _NeedsMoreInput();
}

/// A point from which decoding can resume, in the hot loops.
void _checkpoint(State s) {
  if (s.halfOffset > s.halfWaterline) {
    _doCheckpoint(s);
  }
}

void _doCheckpoint(State s) {
  if (s.isStreaming != 0) {
    _saveCheckpoint(s);

    if (s.isCareful != 0) {
      return;
    }
  }

  _doReadMoreInput(s);
}

/// A point from which decoding can resume.
void _saveCheckpoint(State s) {
  _verify(s);

  if (s.isStreaming != 0) {
    _saveSnapshot(s);
  }
}

/// Checks that the decoder didn't read past the input: if it did, goes back
/// to the last checkpoint to wait for the rest of it, or fails if there is no
/// more.
void _verify(State s) {
  if ((s.isCareful | s.endOfStreamReached) != 0 && _unreadBits(s) < 0) {
    if (s.isCareful != 0) {
      _suspend(s);
    }

    throw const BrotliException('Truncated input');
  }
}

/// Goes back to the last checkpoint and stops decoding until more input is
/// added.
Never _suspend(State s) {
  _restoreSnapshot(s);
  throw const _NeedsMoreInput();
}

/// Number of received bits that were not read yet by the bit reader, which is
/// negative if it read past them.
int _unreadBits(State s) => (s.tailBytes - (s.halfOffset << _logHalfSize)) * 8 + (_bitness - s.bitOffset);

/// Number of received bytes that were not read yet, when reading whole bytes.
int _availableBytes(State s) => _unreadBits(s) ~/ 8 + s.input!.pending;

/// Position, in bits from the start of the input, of the next bit to read.
// Multiplications instead of shifts: on JavaScript, shifts are 32-bit only.
int _bitPosition(State s) => s.input!.position * 8 - _unreadBits(s);

void _saveSnapshot(State s) {
  final bits = _bitPosition(s);
  final snapshot = s.snapshot;

  s.snapshotBits = bits;
  s.input!.keepFrom = bits ~/ 8;

  snapshot[0] = s.runningState;
  snapshot[1] = s.nextRunningState;
  snapshot[2] = s.metaBlockLength;
  snapshot[3] = s.inputEnd;
  snapshot[4] = s.isUncompressed;
  snapshot[5] = s.isMetadata;
  snapshot[6] = s.literalBlockLength;
  snapshot[7] = s.commandBlockLength;
  snapshot[8] = s.distanceBlockLength;
  snapshot[9] = s.pos;
  snapshot[10] = s.maxDistance;
  snapshot[11] = s.distRbIdx;
  snapshot[12] = s.literalTreeIdx;
  snapshot[13] = s.commandTreeIdx;
  snapshot[14] = s.j;
  snapshot[15] = s.insertLength;
  snapshot[16] = s.contextMapSlice;
  snapshot[17] = s.distContextMapSlice;
  snapshot[18] = s.contextLookupOffset1;
  snapshot[19] = s.contextLookupOffset2;
  snapshot[20] = s.distanceCode;
  snapshot[21] = s.distance;
  snapshot[22] = s.copyLength;
  snapshot[23] = s.expectedTotalSize;
  snapshot[24] = s.isLargeWindow;
  snapshot[25] = s.headerStep;
  snapshot[26] = s.treeIndex;
  snapshot.setRange(27, 37, s.rings);
  snapshot[37] = s.trivialLiteralContext;
}

void _restoreSnapshot(State s) {
  final snapshot = s.snapshot;

  s.runningState = snapshot[0];
  s.nextRunningState = snapshot[1];
  s.metaBlockLength = snapshot[2];
  s.inputEnd = snapshot[3];
  s.isUncompressed = snapshot[4];
  s.isMetadata = snapshot[5];
  s.literalBlockLength = snapshot[6];
  s.commandBlockLength = snapshot[7];
  s.distanceBlockLength = snapshot[8];
  s.pos = snapshot[9];
  s.maxDistance = snapshot[10];
  s.distRbIdx = snapshot[11];
  s.literalTreeIdx = snapshot[12];
  s.commandTreeIdx = snapshot[13];
  s.j = snapshot[14];
  s.insertLength = snapshot[15];
  s.contextMapSlice = snapshot[16];
  s.distContextMapSlice = snapshot[17];
  s.contextLookupOffset1 = snapshot[18];
  s.contextLookupOffset2 = snapshot[19];
  s.distanceCode = snapshot[20];
  s.distance = snapshot[21];
  s.copyLength = snapshot[22];
  s.expectedTotalSize = snapshot[23];
  s.isLargeWindow = snapshot[24];
  s.headerStep = snapshot[25];
  s.treeIndex = snapshot[26];
  s.rings.setRange(0, 10, snapshot, 27);
  s.trivialLiteralContext = snapshot[37];

  _seek(s, s.snapshotBits);
}

/// Restarts the bit reader at [bitPosition], reading the input again.
void _seek(State s, int bitPosition) {
  s.input!.position = bitPosition ~/ 8;
  s.accumulator = 0;
  s.bitOffset = _bitness;
  s.halfOffset = _halvesCapacity;
  s.tailBytes = _capacity;
  s.endOfStreamReached = 0;
  s.halfWaterline = _halfWaterline;
  s.isCareful = 0;

  _prepare(s);

  s.bitOffset += bitPosition % 8;
}

/// Throws if the decoder read past the end of the input.
void _checkHealth(State s) {
  if (s.endOfStreamReached == 0) {
    return;
  }

  final byteOffset = (s.halfOffset << _logHalfSize) + ((s.bitOffset + 7) >> 3) - _byteness;

  if (byteOffset > s.tailBytes) {
    throw const BrotliException('Truncated input');
  }
}

int _readFewBits(State s, int n) {
  final val = _peekBits(s) & ((1 << n) - 1);
  s.bitOffset += n;
  return val;
}

void _doFillBitWindow(State s) {
  s.accumulator = (s.intBuffer[s.halfOffset++] << _halfBitness) | (s.accumulator >>> _halfBitness);
  s.bitOffset -= _halfBitness;
}

void _fillBitWindow(State s) {
  if (s.bitOffset >= _halfBitness) {
    _doFillBitWindow(s);
  }
}

int _peekBits(State s) {
  return (s.accumulator >>> s.bitOffset) & 0xFFFFFFFF;
}

int _readBits(State s, int n) {
  if (_halfBitness >= 24) {
    return _readFewBits(s, n);
  } else {
    return (n <= 16) ? _readFewBits(s, n) : _readManyBits(s, n);
  }
}

int _readManyBits(State s, int n) {
  final low = _readFewBits(s, 16);
  _doFillBitWindow(s);
  return low | (_readFewBits(s, n - 16) << 16);
}

void _initBitReader(State s) {
  s.byteBuffer = Int8List(_bufferSize);
  s.accumulator = 0;
  s.intBuffer = _sharesInputBuffers ? Int32List.sublistView(s.byteBuffer) : Int32List(_halfBufferSize);
  s.bitOffset = _bitness;
  s.halfOffset = _halvesCapacity;
  s.endOfStreamReached = 0;
  s.halfWaterline = _halfWaterline;
  _prepare(s);
}

void _prepare(State s) {
  _readMoreInput(s);
  _checkHealth(s);
  _doFillBitWindow(s);
  _doFillBitWindow(s);
}

void _reload(State s) {
  if (s.bitOffset == _bitness) {
    _prepare(s);
  }
}

void _jumpToByteBoundary(State s) {
  final padding = (_bitness - s.bitOffset) & 7;

  if (padding != 0) {
    final paddingBits = _readFewBits(s, padding);

    if (paddingBits != 0) {
      throw const BrotliException('Corrupted padding bits');
    }
  }
}

int _halfAvailable(State s) {
  var limit = _halvesCapacity;

  if (s.endOfStreamReached != 0 || s.isCareful != 0) {
    limit = (s.tailBytes + (_halfSize - 1)) >> _logHalfSize;
  }

  return limit - s.halfOffset;
}

void _copyBytes(State s, Int8List data, int offset, int length) {
  if ((s.bitOffset & 7) != 0) {
    throw const BrotliException('Unaligned copyBytes');
  }

  while ((s.bitOffset != _bitness) && (length != 0)) {
    data[offset++] = _peekBits(s);
    s.bitOffset += 8;
    length--;
  }

  if (length == 0) {
    return;
  }

  final copyNibbles = min(_halfAvailable(s), length >> _logHalfSize);

  if (copyNibbles > 0) {
    final readOffset = s.halfOffset << _logHalfSize;
    final delta = copyNibbles << _logHalfSize;

    for (var i = 0; i < delta; i++) {
      data[offset + i] = s.byteBuffer[readOffset + i];
    }

    offset += delta;
    length -= delta;

    s.halfOffset += copyNibbles;
  }

  if (length == 0) {
    return;
  }

  if (_halfAvailable(s) > 0) {
    _fillBitWindow(s);

    while (length != 0) {
      data[offset++] = _peekBits(s);
      s.bitOffset += 8;
      length--;
    }

    _checkHealth(s);

    return;
  }

  while (length > 0) {
    final len = s.input!.read(data, offset, length);

    if (len <= 0) {
      throw const BrotliException('Truncated input');
    }

    offset += len;
    length -= len;
  }
}

void _bytesToNibbles(State s, int byteLen) {
  if (_sharesInputBuffers) {
    return;
  }

  final byteBuffer = s.byteBuffer;
  final halfLen = byteLen >> _logHalfSize;
  final intBuffer = s.intBuffer;

  if (_logHalfSize == 2) {
    // 64-bit accumulator: each half holds 4 bytes.
    for (var i = 0, j = 0; i < halfLen; i++, j += 4) {
      intBuffer[i] =
          (byteBuffer[j] & 0xFF) |
          ((byteBuffer[j + 1] & 0xFF) << 8) |
          ((byteBuffer[j + 2] & 0xFF) << 16) |
          ((byteBuffer[j + 3] & 0xFF) << 24);
    }
  } else {
    // 32-bit accumulator: each half holds 2 bytes.
    for (var i = 0, j = 0; i < halfLen; i++, j += 2) {
      intBuffer[i] = (byteBuffer[j] & 0xFF) | ((byteBuffer[j + 1] & 0xFF) << 8);
    }
  }
}

/// Size of the chunks of decompressed output.
const _outputChunkSize = 16384;

/// Decodes Brotli-compressed input received in chunks.
///
/// Decompressed bytes are handed to the `onChunk` callback as soon as they
/// are decoded, in chunks of at most 16 KiB. Every chunk is a view on a
/// buffer that is never written again where the chunk is, so the callee may
/// keep it.
///
/// When the compound dictionary is not empty it's attached to the decoder
/// before decoding starts (see the "Shared Brotli" draft). When large windows
/// are enabled, streams using the "Large Window Brotli" extension are
/// accepted.
///
/// With `maxOutputLength`, a stream declaring more decompressed bytes is
/// rejected with a [BrotliLimitException] before they are decoded. With
/// `onMetadata`, the content of each non-empty metadata block is handed to
/// it with its position (the number of decompressed bytes before it), after
/// the output decoded before the block.
final class StreamDecoder {
  /// Creates a decoder for input that is [add]ed in chunks, then [close]d.
  StreamDecoder(
    void Function(Uint8List chunk) onChunk, {
    List<int> compoundDictionary = const [],
    bool largeWindow = false,
    int? maxOutputLength,
    void Function(Uint8List metadata, int position)? onMetadata,
  }) : this._(
         InputStream.streaming(),
         onChunk,
         compoundDictionary: compoundDictionary,
         largeWindow: largeWindow,
         maxOutputLength: maxOutputLength,
         onMetadata: onMetadata,
       );

  StreamDecoder._(
    this._input,
    this._onChunk, {
    bool wholeOutput = false,
    int inputLength = 0,
    required List<int> compoundDictionary,
    required bool largeWindow,
    required int? maxOutputLength,
    required void Function(Uint8List metadata, int position)? onMetadata,
  }) : _onMetadata = onMetadata,
       _wholeOutput = wholeOutput {
    if (compoundDictionary.isNotEmpty) {
      _attachDictionaryChunk(_s, compoundDictionary);
    }

    if (largeWindow) {
      // Read by `_decodeWindowBits` as "large window streams are allowed".
      _s.isLargeWindow = 1;
    }

    if (maxOutputLength != null) {
      // Negative values mean "no limit" in the state.
      RangeError.checkNotNegative(maxOutputLength, 'maxOutputLength');
      _s.maxOutputLength = maxOutputLength;
    }

    if (onMetadata != null) {
      _s.keepsMetadata = 1;
    }

    _s.inputLength = inputLength;
    _initState(_s, _input);
  }

  final _s = State();
  final InputStream _input;
  final void Function(Uint8List chunk) _onChunk;
  final void Function(Uint8List metadata, int position)? _onMetadata;

  /// Whether each chunk takes everything that the ring buffer holds, instead
  /// of 16 KiB: for a whole input, whose output is only handed over at the
  /// end.
  final bool _wholeOutput;
  var _chunk = Uint8List(0);
  var _emitted = 0;

  /// The number of decompressed bytes handed to `onChunk`.
  var _outputLength = 0;
  var _isDone = false;
  var _hasFailed = false;
  var _isDecoding = false;

  /// Whether the end of the compressed stream was decoded.
  ///
  /// Input added after it is ignored.
  bool get isDone => _isDone;

  /// Number of compressed bytes held in memory, for tests.
  int get retainedInput => _input.retained;

  /// Size of the buffer of the metadata block being read, for tests.
  int get retainedMetadata => _s.metadata.length;

  /// Adds `data[start:end]` to the input, and decodes as much as possible.
  ///
  /// Throws a [BrotliException] if the input is not valid Brotli data. Input
  /// added after that is ignored.
  ///
  /// Throws a [StateError] if called after [close], or from the `onChunk`
  /// callback.
  void add(List<int> data, [int start = 0, int? end]) {
    end = RangeError.checkValidRange(start, end, data.length);
    _checkCanAdd();

    if (_isDone || _hasFailed) {
      return;
    }

    _input.add(data, start, end);
    _decode();
  }

  /// Signals the end of the input, and decodes the rest of it.
  ///
  /// Throws a [BrotliException] if the input is not valid Brotli data, or
  /// ends before the end of the compressed stream. Closing again does
  /// nothing.
  ///
  /// Throws a [StateError] if called from the `onChunk` callback.
  void close() {
    if (_isDecoding) {
      throw StateError('Cannot close the decoder while it emits output');
    }

    if (_input.closed) {
      return;
    }

    _input.closed = true;
    // It can't stop for more input anymore: no need to save checkpoints.
    _s.isStreaming = 0;

    if (_isDone || _hasFailed) {
      return;
    }

    _decode();

    if (!_isDone) {
      _hasFailed = true;
      throw const BrotliException('Truncated input');
    }
  }

  void _checkCanAdd() {
    if (_isDecoding) {
      throw StateError('Cannot add input to the decoder while it emits output');
    }

    if (_input.closed) {
      throw StateError('Cannot add input to a closed decoder');
    }
  }

  void _decode() {
    final s = _s;

    _isDecoding = true;

    try {
      if (s.isCareful != 0) {
        // Read the input added since decoding stopped.
        _seek(s, _bitPosition(s));
      }

      while (true) {
        if (s.outputUsed == _chunk.length) {
          _nextChunk();
        }

        try {
          _decompress(s);
        } on _NeedsMoreInput {
          _flush();
          return;
        } on BrotliException {
          // An error after reading past the input may be caused by what was
          // read there.
          if ((s.isCareful | s.endOfStreamReached) != 0 && _unreadBits(s) < 0) {
            if (s.isCareful != 0) {
              // Wait for the actual input.
              _restoreSnapshot(s);
              _flush();
              return;
            }

            // There is no more input: whatever was found there, the stream
            // ends too early.
            throw const BrotliException('Truncated input');
          }

          rethrow;
        }

        _emit();

        final metadata = s.completedMetadata;

        if (metadata != null) {
          s.completedMetadata = null;
          _onMetadata!(metadata, _outputLength);
        }

        if (s.runningState == _finished) {
          _isDone = true;
          _close(s);
          return;
        }
      }
    } catch (_) {
      _hasFailed = true;
      rethrow;
    } finally {
      _isDecoding = false;
    }
  }

  /// Outputs everything decoded so far, while waiting for more input.
  ///
  /// It's only called at a checkpoint, before which decoding never goes back,
  /// so the bytes before it in the ring buffer are final. Otherwise they are
  /// only written when the ring buffer is full, or at the end of the stream.
  void _flush() {
    final s = _s;

    s.ringBufferBytesReady = min(s.pos, s.ringBufferSize);

    while (_writeRingBuffer(s) == 0) {
      // The chunk is full.
      _emit();
      _nextChunk();
    }

    _emit();
  }

  void _nextChunk() {
    // For a whole input, the first chunk is empty: the decoder comes back
    // with the size to allocate once it has output to write.
    _chunk = Uint8List(_wholeOutput ? _s.ringBufferBytesReady - _s.ringBufferBytesWritten : _outputChunkSize);
    _emitted = 0;
    _s
      ..output = _chunk
      ..outputOffset = 0
      ..outputLength = _chunk.length
      ..outputUsed = 0;
  }

  void _emit() {
    final used = _s.outputUsed;

    if (used > _emitted) {
      _onChunk(_emitted == 0 && used == _chunk.length ? _chunk : Uint8List.sublistView(_chunk, _emitted, used));
      _outputLength += used - _emitted;
      _emitted = used;
    }
  }
}

/// Decodes the Brotli-compressed [data] and returns the decompressed bytes.
///
/// See [StreamDecoder] for [compoundDictionary], [largeWindow],
/// [maxOutputLength] and [onMetadata].
Uint8List decodeBytes(
  List<int> data, {
  List<int> compoundDictionary = const [],
  bool largeWindow = false,
  int? maxOutputLength,
  void Function(Uint8List metadata, int position)? onMetadata,
}) {
  final builder = BytesBuilder(copy: false);

  StreamDecoder._(
    InputStream(data),
    builder.add,
    wholeOutput: true,
    inputLength: data.length,
    compoundDictionary: compoundDictionary,
    largeWindow: largeWindow,
    maxOutputLength: maxOutputLength,
    onMetadata: onMetadata,
  )._decode();

  return builder.takeBytes();
}
