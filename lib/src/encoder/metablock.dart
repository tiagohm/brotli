// Greedy meta-block splitting of qualities 4 to 9, ported from
// c/enc/metablock.c and c/enc/metablock_inc.h of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_stream.dart';
import 'block_splitter.dart';
import 'command.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';

const maxNumberOfBlockTypes = 256;
const literalContextBits = 6;
const distanceContextBits = 2;

/// A histogram of literals, commands or distances, which can be copied and
/// merged (`HistogramLiteral`, `HistogramCommand`, `HistogramDistance`).
extension HistogramMerge on Histogram {
  void copyFrom(Histogram other) {
    data.setAll(0, other.data);
    totalCount = other.totalCount;
    bitCost = other.bitCost;
  }

  /// `HistogramAddHistogram`.
  void addHistogram(Histogram other) {
    totalCount += other.totalCount;

    for (var i = 0; i < data.length; i++) {
      data[i] += other.data[i];
    }
  }
}

/// The types and lengths of the blocks of a category (`BlockSplit`).
final class BlockSplit {
  int numTypes = 0;
  int numBlocks = 0;
  Uint8List types = Uint8List(0);
  Uint32List lengths = Uint32List(0);

  void reserve(int size) {
    if (types.length < size) {
      types = Uint8List(size)..setAll(0, types);
      lengths = Uint32List(size)..setAll(0, lengths);
    }
  }
}

/// The block splits and histograms of a meta-block (`MetaBlockSplit`).
final class MetaBlockSplit {
  final literalSplit = BlockSplit();
  final commandSplit = BlockSplit();
  final distanceSplit = BlockSplit();

  /// For each literal block type and context, its histogram, or empty for
  /// one histogram per block type.
  Uint32List literalContextMap = Uint32List(0);
  Uint32List distanceContextMap = Uint32List(0);

  List<Histogram> literalHistograms = const [];
  List<Histogram> commandHistograms = const [];
  List<Histogram> distanceHistograms = const [];
}

/// `BlockSplitter`: splits a category greedily, starting a new block type
/// when merging with the last two would cost more than [_splitThreshold] bits.
final class _BlockSplitter {
  _BlockSplitter(
    this._alphabetSize,
    this._histogramSize,
    this._minBlockSize,
    this._splitThreshold,
    int numSymbols,
    this._split,
    void Function(List<Histogram> histograms) setHistograms,
  ) : _targetBlockSize = _minBlockSize {
    final maxNumBlocks = numSymbols ~/ _minBlockSize + 1;
    // One more histogram than block types, for the current one when the
    // meta-block is too large.
    final maxNumTypes = maxNumBlocks < maxNumberOfBlockTypes + 1 ? maxNumBlocks : maxNumberOfBlockTypes + 1;

    _split
      ..reserve(maxNumBlocks)
      ..numBlocks = maxNumBlocks;
    _histograms = List.generate(maxNumTypes, (_) => Histogram(_histogramSize));
    _histogramsSize = maxNumTypes;
    setHistograms(_histograms);
    _setHistograms = setHistograms;
    _combined = [Histogram(_histogramSize), Histogram(_histogramSize)];
  }

  /// The number of symbols whose entropy is computed.
  final int _alphabetSize;

  /// The size of the histograms (larger for distances).
  final int _histogramSize;
  final int _minBlockSize;
  final double _splitThreshold;
  final BlockSplit _split;
  late final List<Histogram> _histograms;
  late final void Function(List<Histogram> histograms) _setHistograms;
  late int _histogramsSize;
  late final List<Histogram> _combined;

  var _numBlocks = 0;
  int _targetBlockSize;
  var _blockSize = 0;
  var _currentHistogram = 0;
  final _lastHistogram = [0, 0];
  final _lastEntropy = [0.0, 0.0];
  var _mergeLastCount = 0;

  /// `BlockSplitterAddSymbol`.
  void addSymbol(int symbol) {
    _histograms[_currentHistogram].add(symbol);
    _blockSize++;

    if (_blockSize == _targetBlockSize) {
      finishBlock(isFinal: false);
    }
  }

  /// `BlockSplitterFinishBlock`: emits the current block with a new type, or
  /// with the type of the second last block, or merges it with the last one.
  void finishBlock({required bool isFinal}) {
    final split = _split;
    final histograms = _histograms;

    if (_blockSize < _minBlockSize) {
      _blockSize = _minBlockSize;
    }

    if (_numBlocks == 0) {
      // The first block.
      split.lengths[0] = _blockSize;
      split.types[0] = 0;
      _lastEntropy[0] = bitsEntropy(histograms[0].data, _alphabetSize);
      _lastEntropy[1] = _lastEntropy[0];
      _numBlocks++;
      split.numTypes++;
      _currentHistogram++;

      if (_currentHistogram < _histogramsSize) {
        histograms[_currentHistogram].clear();
      }

      _blockSize = 0;
    } else if (_blockSize > 0) {
      final entropy = bitsEntropy(histograms[_currentHistogram].data, _alphabetSize);
      final combinedEntropy = [0.0, 0.0];
      final diff = [0.0, 0.0];

      for (var j = 0; j < 2; j++) {
        _combined[j]
          ..copyFrom(histograms[_currentHistogram])
          ..addHistogram(histograms[_lastHistogram[j]]);
        combinedEntropy[j] = bitsEntropy(_combined[j].data, _alphabetSize);
        diff[j] = combinedEntropy[j] - entropy - _lastEntropy[j];
      }

      if (split.numTypes < maxNumberOfBlockTypes && diff[0] > _splitThreshold && diff[1] > _splitThreshold) {
        // A new block type.
        split.lengths[_numBlocks] = _blockSize;
        split.types[_numBlocks] = split.numTypes;
        _lastHistogram[1] = _lastHistogram[0];
        _lastHistogram[0] = split.numTypes & 0xFF;
        _lastEntropy[1] = _lastEntropy[0];
        _lastEntropy[0] = entropy;
        _numBlocks++;
        split.numTypes++;
        _currentHistogram++;

        if (_currentHistogram < _histogramsSize) {
          histograms[_currentHistogram].clear();
        }

        _blockSize = 0;
        _mergeLastCount = 0;
        _targetBlockSize = _minBlockSize;
      } else if (diff[1] < diff[0] - 20.0) {
        // The type of the second last block.
        split.lengths[_numBlocks] = _blockSize;
        split.types[_numBlocks] = split.types[_numBlocks - 2];

        final t = _lastHistogram[0];
        _lastHistogram[0] = _lastHistogram[1];
        _lastHistogram[1] = t;

        histograms[_lastHistogram[0]].copyFrom(_combined[1]);
        _lastEntropy[1] = _lastEntropy[0];
        _lastEntropy[0] = combinedEntropy[1];
        _numBlocks++;
        _blockSize = 0;
        histograms[_currentHistogram].clear();
        _mergeLastCount = 0;
        _targetBlockSize = _minBlockSize;
      } else {
        // Merged with the last block.
        split.lengths[_numBlocks - 1] += _blockSize;
        histograms[_lastHistogram[0]].copyFrom(_combined[0]);
        _lastEntropy[0] = combinedEntropy[0];

        if (split.numTypes == 1) {
          _lastEntropy[1] = _lastEntropy[0];
        }

        _blockSize = 0;
        histograms[_currentHistogram].clear();

        if (++_mergeLastCount > 1) {
          _targetBlockSize += _minBlockSize;
        }
      }
    }

    if (isFinal) {
      _histogramsSize = split.numTypes;
      split.numBlocks = _numBlocks;
      _setHistograms(histograms.sublist(0, _histogramsSize));
    }
  }
}

/// `ContextBlockSplitter`: [_BlockSplitter] for literals with contexts, with a
/// histogram for each block type and context.
final class _ContextBlockSplitter {
  _ContextBlockSplitter(
    this._numContexts,
    this._minBlockSize,
    this._splitThreshold,
    int numSymbols,
    this._split,
    this._setHistograms,
  ) : _maxBlockTypes = maxNumberOfBlockTypes ~/ _numContexts,
      _targetBlockSize = _minBlockSize,
      _lastEntropy = Float64List(2 * _numContexts) {
    final maxNumBlocks = numSymbols ~/ _minBlockSize + 1;
    // One more histogram than block types, for the current one when the
    // meta-block is too large.
    final maxNumTypes = maxNumBlocks < _maxBlockTypes + 1 ? maxNumBlocks : _maxBlockTypes + 1;

    _split
      ..reserve(maxNumBlocks)
      ..numBlocks = maxNumBlocks;
    _histogramsSize = maxNumTypes * _numContexts;
    _histograms = List.generate(_histogramsSize, (_) => Histogram(numLiteralSymbols));
    _setHistograms(_histograms);
    _combined = List.generate(2 * _numContexts, (_) => Histogram(numLiteralSymbols));
  }

  final int _numContexts;
  final int _maxBlockTypes;
  final int _minBlockSize;
  final double _splitThreshold;
  final BlockSplit _split;
  final void Function(List<Histogram> histograms) _setHistograms;
  late final List<Histogram> _histograms;
  late int _histogramsSize;
  late final List<Histogram> _combined;

  var _numBlocks = 0;
  int _targetBlockSize;
  var _blockSize = 0;
  var _currentHistogram = 0;
  final _lastHistogram = [0, 0];
  final Float64List _lastEntropy;
  var _mergeLastCount = 0;

  /// `ContextBlockSplitterAddSymbol`.
  void addSymbol(int symbol, int context) {
    _histograms[_currentHistogram + context].add(symbol);
    _blockSize++;

    if (_blockSize == _targetBlockSize) {
      finishBlock(isFinal: false);
    }
  }

  /// `ContextBlockSplitterFinishBlock`, deciding on the total entropy over
  /// all contexts.
  void finishBlock({required bool isFinal}) {
    final split = _split;
    final numContexts = _numContexts;
    final lastEntropy = _lastEntropy;
    final histograms = _histograms;

    if (_blockSize < _minBlockSize) {
      _blockSize = _minBlockSize;
    }

    if (_numBlocks == 0) {
      // The first block.
      split.lengths[0] = _blockSize;
      split.types[0] = 0;

      for (var i = 0; i < numContexts; i++) {
        lastEntropy[i] = bitsEntropy(histograms[i].data, numLiteralSymbols);
        lastEntropy[numContexts + i] = lastEntropy[i];
      }

      _numBlocks++;
      split.numTypes++;
      _currentHistogram += numContexts;

      if (_currentHistogram < _histogramsSize) {
        for (var i = 0; i < numContexts; i++) {
          histograms[_currentHistogram + i].clear();
        }
      }

      _blockSize = 0;
    } else if (_blockSize > 0) {
      // Try merging the histograms of the current block type with those of
      // the last and second last ones.
      final entropy = Float64List(numContexts);
      final combinedEntropy = Float64List(2 * numContexts);
      final diff = [0.0, 0.0];

      for (var i = 0; i < numContexts; i++) {
        final current = _currentHistogram + i;

        entropy[i] = bitsEntropy(histograms[current].data, numLiteralSymbols);

        for (var j = 0; j < 2; j++) {
          final jx = j * numContexts + i;

          _combined[jx]
            ..copyFrom(histograms[current])
            ..addHistogram(histograms[_lastHistogram[j] + i]);
          combinedEntropy[jx] = bitsEntropy(_combined[jx].data, numLiteralSymbols);
          diff[j] += combinedEntropy[jx] - entropy[i] - lastEntropy[jx];
        }
      }

      if (split.numTypes < _maxBlockTypes && diff[0] > _splitThreshold && diff[1] > _splitThreshold) {
        // A new block type.
        split.lengths[_numBlocks] = _blockSize;
        split.types[_numBlocks] = split.numTypes;
        _lastHistogram[1] = _lastHistogram[0];
        _lastHistogram[0] = split.numTypes * numContexts;

        for (var i = 0; i < numContexts; i++) {
          lastEntropy[numContexts + i] = lastEntropy[i];
          lastEntropy[i] = entropy[i];
        }

        _numBlocks++;
        split.numTypes++;
        _currentHistogram += numContexts;

        if (_currentHistogram < _histogramsSize) {
          for (var i = 0; i < numContexts; i++) {
            histograms[_currentHistogram + i].clear();
          }
        }

        _blockSize = 0;
        _mergeLastCount = 0;
        _targetBlockSize = _minBlockSize;
      } else if (diff[1] < diff[0] - 20.0) {
        // The type of the second last block.
        split.lengths[_numBlocks] = _blockSize;
        split.types[_numBlocks] = split.types[_numBlocks - 2];

        final t = _lastHistogram[0];
        _lastHistogram[0] = _lastHistogram[1];
        _lastHistogram[1] = t;

        for (var i = 0; i < numContexts; i++) {
          histograms[_lastHistogram[0] + i].copyFrom(_combined[numContexts + i]);
          lastEntropy[numContexts + i] = lastEntropy[i];
          lastEntropy[i] = combinedEntropy[numContexts + i];
          histograms[_currentHistogram + i].clear();
        }

        _numBlocks++;
        _blockSize = 0;
        _mergeLastCount = 0;
        _targetBlockSize = _minBlockSize;
      } else {
        // Merged with the last block.
        split.lengths[_numBlocks - 1] += _blockSize;

        for (var i = 0; i < numContexts; i++) {
          histograms[_lastHistogram[0] + i].copyFrom(_combined[i]);
          lastEntropy[i] = combinedEntropy[i];

          if (split.numTypes == 1) {
            lastEntropy[numContexts + i] = lastEntropy[i];
          }

          histograms[_currentHistogram + i].clear();
        }

        _blockSize = 0;

        if (++_mergeLastCount > 1) {
          _targetBlockSize += _minBlockSize;
        }
      }
    }

    if (isFinal) {
      _histogramsSize = split.numTypes * numContexts;
      split.numBlocks = _numBlocks;
      _setHistograms(histograms.sublist(0, _histogramsSize));
    }
  }
}

/// `BrotliBuildMetaBlockGreedy`: splits the literals, commands and distances
/// of the meta-block into blocks, greedily. With more than one literal
/// context, [staticContextMap] maps the 64 contexts to [numContexts].
MetaBlockSplit buildMetaBlockGreedy(
  Uint8List ringBuffer,
  int pos,
  int mask,
  int prevByte,
  int prevByte2,
  List<int> contextLookup,
  int contextLookupOffset,
  int numContexts,
  List<int>? staticContextMap,
  Commands commands,
  int numCommands,
) {
  final mb = MetaBlockSplit();
  var numLiterals = 0;

  for (var i = 0; i < numCommands; i++) {
    numLiterals += commands.insertLen[i];
  }

  _BlockSplitter? literalBlocks;
  _ContextBlockSplitter? contextLiteralBlocks;

  if (numContexts == 1) {
    literalBlocks = _BlockSplitter(
      numLiteralSymbols,
      numLiteralSymbols,
      512,
      400,
      numLiterals,
      mb.literalSplit,
      (histograms) => mb.literalHistograms = histograms,
    );
  } else {
    contextLiteralBlocks = _ContextBlockSplitter(
      numContexts,
      512,
      400,
      numLiterals,
      mb.literalSplit,
      (histograms) => mb.literalHistograms = histograms,
    );
  }

  final commandBlocks = _BlockSplitter(
    numCommandSymbols,
    numCommandSymbols,
    1024,
    500,
    numCommands,
    mb.commandSplit,
    (histograms) => mb.commandHistograms = histograms,
  );
  final distanceBlocks = _BlockSplitter(
    64,
    numHistogramDistanceSymbols,
    512,
    100,
    numCommands,
    mb.distanceSplit,
    (histograms) => mb.distanceHistograms = histograms,
  );

  for (var i = 0; i < numCommands; i++) {
    commandBlocks.addSymbol(commands.cmdPrefix[i]);

    for (var j = commands.insertLen[i]; j != 0; j--) {
      final literal = ringBuffer[pos & mask];

      if (literalBlocks != null) {
        literalBlocks.addSymbol(literal);
      } else {
        final context =
            contextLookup[contextLookupOffset + prevByte] | contextLookup[contextLookupOffset + 256 + prevByte2];
        contextLiteralBlocks!.addSymbol(literal, staticContextMap![context]);
      }

      prevByte2 = prevByte;
      prevByte = literal;
      pos++;
    }

    final copyLength = commands.copyLength(i);

    pos += copyLength;

    if (copyLength != 0) {
      prevByte2 = ringBuffer[(pos - 2) & mask];
      prevByte = ringBuffer[(pos - 1) & mask];

      if (commands.cmdPrefix[i] >= 128) {
        distanceBlocks.addSymbol(commands.distPrefix[i] & 0x3FF);
      }
    }
  }

  if (literalBlocks != null) {
    literalBlocks.finishBlock(isFinal: true);
  } else {
    contextLiteralBlocks!.finishBlock(isFinal: true);
  }

  commandBlocks.finishBlock(isFinal: true);
  distanceBlocks.finishBlock(isFinal: true);

  if (numContexts > 1) {
    // `MapStaticContexts`.
    final numTypes = mb.literalSplit.numTypes;
    final contextMap = Uint32List(numTypes << literalContextBits);

    for (var i = 0; i < numTypes; i++) {
      final offset = i * numContexts;

      for (var j = 0; j < (1 << literalContextBits); j++) {
        contextMap[(i << literalContextBits) + j] = offset + staticContextMap![j];
      }
    }

    mb.literalContextMap = contextMap;
  }

  return mb;
}

/// `BrotliOptimizeHistograms`.
void optimizeHistograms(int numDistanceCodes, MetaBlockSplit mb) {
  final goodForRle = Uint8List(numCommandSymbols);

  for (final histogram in mb.literalHistograms) {
    optimizeHuffmanCountsForRle(numLiteralSymbols, histogram.data, goodForRle);
  }

  for (final histogram in mb.commandHistograms) {
    optimizeHuffmanCountsForRle(numCommandSymbols, histogram.data, goodForRle);
  }

  for (final histogram in mb.distanceHistograms) {
    optimizeHuffmanCountsForRle(numDistanceCodes, histogram.data, goodForRle);
  }
}

/// `ComputeDistanceCost`: the cost of the distances of [commands] with
/// [newParams], or null if one of them is too far for them.
double? _computeDistanceCost(
  Commands commands,
  int numCommands,
  DistanceParams origParams,
  DistanceParams newParams,
  Histogram tmp,
) {
  final equalParams =
      origParams.postfixBits == newParams.postfixBits && origParams.numDirectCodes == newParams.numDirectCodes;
  var extraBits = 0.0;

  tmp.clear();

  for (var i = 0; i < numCommands; i++) {
    if (commands.copyLength(i) != 0 && commands.cmdPrefix[i] >= 128) {
      int distPrefix;

      if (equalParams) {
        distPrefix = commands.distPrefix[i];
      } else {
        final distance = commands.restoreDistanceCode(i, origParams);

        if (distance > newParams.maxDistance) {
          return null;
        }

        (distPrefix, _) = prefixEncodeCopyDistance(distance, newParams.numDirectCodes, newParams.postfixBits);
      }

      tmp.add(distPrefix & 0x3FF);
      extraBits += distPrefix >> 10;
    }
  }

  return populationCost(tmp) + extraBits;
}

/// `BlockSplitIterator`.
final class _BlockSplitIterator {
  _BlockSplitIterator(this._split) : _length = _split.numBlocks == 0 ? 0 : _split.lengths[0];

  final BlockSplit _split;
  var _idx = 0;
  int type = 0;
  int _length;

  void next() {
    if (_length == 0) {
      _idx++;
      type = _split.types[_idx];
      _length = _split.lengths[_idx];
    }

    _length--;
  }
}

/// `BrotliBuildMetaBlock` (qualities 10 and 11): chooses the distance
/// parameters, splits the literals, commands and distances into blocks, and
/// clusters their histograms by context. Returns the split and the distance
/// parameters, for which the distances of [commands] are recomputed.
(MetaBlockSplit, DistanceParams) buildMetaBlock(
  Uint8List ringBuffer,
  int pos,
  int mask,
  int quality,
  DistanceParams origParams,
  int prevByte,
  int prevByte2,
  Commands commands,
  int numCommands,
  int literalContextMode,
  List<int> contextLookup,
) {
  // Histogram ids must fit in a byte.
  const maxNumberOfHistograms = 256;
  const maxNpostfix = 3;
  final mb = MetaBlockSplit();
  final tmp = Histogram(numHistogramDistanceSymbols);
  var params = origParams;
  var bestDistCost = 1e99;
  var checkOrig = true;
  var ndirectMsb = 0;

  for (var npostfix = 0; npostfix <= maxNpostfix; npostfix++) {
    for (; ndirectMsb < 16; ndirectMsb++) {
      final ndirect = ndirectMsb << npostfix;
      final newParams = DistanceParams(npostfix, ndirect);

      if (npostfix == origParams.postfixBits && ndirect == origParams.numDirectCodes) {
        checkOrig = false;
      }

      final distCost = _computeDistanceCost(commands, numCommands, origParams, newParams, tmp);

      if (distCost == null || distCost > bestDistCost) {
        break;
      }

      bestDistCost = distCost;
      params = newParams;
    }

    if (ndirectMsb > 0) {
      ndirectMsb--;
    }

    ndirectMsb ~/= 2;
  }

  if (checkOrig) {
    final distCost = _computeDistanceCost(commands, numCommands, origParams, origParams, tmp)!;

    if (distCost < bestDistCost) {
      params = origParams;
    }
  }

  // `RecomputeDistancePrefixes`.
  if (origParams.postfixBits != params.postfixBits || origParams.numDirectCodes != params.numDirectCodes) {
    for (var i = 0; i < numCommands; i++) {
      if (commands.copyLength(i) != 0 && commands.cmdPrefix[i] >= 128) {
        final (prefix, extra) = prefixEncodeCopyDistance(
          commands.restoreDistanceCode(i, origParams),
          params.numDirectCodes,
          params.postfixBits,
        );

        commands.distPrefix[i] = prefix;
        commands.distExtra[i] = extra;
      }
    }
  }

  splitBlock(commands, numCommands, ringBuffer, pos, mask, quality, mb.literalSplit, mb.commandSplit, mb.distanceSplit);

  // `BrotliBuildHistogramsWithContext`.
  final literalHistograms = List.generate(
    mb.literalSplit.numTypes << literalContextBits,
    (_) => Histogram(numLiteralSymbols),
  );
  final distanceHistograms = List.generate(
    mb.distanceSplit.numTypes << distanceContextBits,
    (_) => Histogram(numHistogramDistanceSymbols),
  );
  final commandHistograms = List.generate(mb.commandSplit.numTypes, (_) => Histogram(numCommandSymbols));
  final literalIt = _BlockSplitIterator(mb.literalSplit);
  final commandIt = _BlockSplitIterator(mb.commandSplit);
  final distanceIt = _BlockSplitIterator(mb.distanceSplit);
  final lookupOffset = literalContextMode << 9;

  for (var i = 0; i < numCommands; i++) {
    commandIt.next();
    commandHistograms[commandIt.type].add(commands.cmdPrefix[i]);

    for (var j = commands.insertLen[i]; j != 0; j--) {
      literalIt.next();

      final context =
          (literalIt.type << literalContextBits) +
          (contextLookup[lookupOffset + prevByte] | contextLookup[lookupOffset + 256 + prevByte2]);
      final literal = ringBuffer[pos & mask];

      literalHistograms[context].add(literal);
      prevByte2 = prevByte;
      prevByte = literal;
      pos++;
    }

    final copyLength = commands.copyLength(i);

    pos += copyLength;

    if (copyLength != 0) {
      prevByte2 = ringBuffer[(pos - 2) & mask];
      prevByte = ringBuffer[(pos - 1) & mask];

      if (commands.cmdPrefix[i] >= 128) {
        distanceIt.next();
        distanceHistograms[(distanceIt.type << distanceContextBits) + commands.distanceContext(i)].add(
          commands.distPrefix[i] & 0x3FF,
        );
      }
    }
  }

  mb
    ..commandHistograms = commandHistograms
    ..literalContextMap = Uint32List(mb.literalSplit.numTypes << literalContextBits)
    ..distanceContextMap = Uint32List(mb.distanceSplit.numTypes << distanceContextBits);

  final literalOut = List.generate(literalHistograms.length, (_) => Histogram(numLiteralSymbols));
  final numLiteralHistograms = clusterHistograms(
    literalHistograms,
    maxNumberOfHistograms,
    literalOut,
    mb.literalContextMap,
  );
  final distanceOut = List.generate(distanceHistograms.length, (_) => Histogram(numHistogramDistanceSymbols));
  final numDistanceHistograms = clusterHistograms(
    distanceHistograms,
    maxNumberOfHistograms,
    distanceOut,
    mb.distanceContextMap,
  );

  mb
    ..literalHistograms = literalOut.sublist(0, numLiteralHistograms)
    ..distanceHistograms = distanceOut.sublist(0, numDistanceHistograms);

  return (mb, params);
}
