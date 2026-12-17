// The block splitting and histogram clustering of qualities 10 and 11,
// ported from c/enc/block_splitter.c, c/enc/block_splitter_inc.h,
// c/enc/cluster.c, c/enc/cluster_inc.h and c/enc/bit_cost_inc.h of the
// reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_stream.dart';
import 'command.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';
import 'hash.dart';
import 'metablock.dart';

const _codeLengthCodes = 18;
const _repeatZeroCodeLength = 17;

/// `BrotliPopulationCost`: the estimated number of bits to store the
/// symbols of [histogram] and its Huffman code.
double populationCost(Histogram histogram) {
  const oneSymbolHistogramCost = 12.0;
  const twoSymbolHistogramCost = 20.0;
  const threeSymbolHistogramCost = 28.0;
  const fourSymbolHistogramCost = 37.0;
  final data = histogram.data;
  final dataSize = data.length;
  var count = 0;
  final s = [0, 0, 0, 0, 0];

  if (histogram.totalCount == 0) {
    return oneSymbolHistogramCost;
  }

  for (var i = 0; i < dataSize; i++) {
    if (data[i] > 0) {
      s[count] = i;
      count++;

      if (count > 4) {
        break;
      }
    }
  }

  if (count == 1) {
    return oneSymbolHistogramCost;
  }

  if (count == 2) {
    return twoSymbolHistogramCost + histogram.totalCount;
  }

  if (count == 3) {
    final histo0 = data[s[0]];
    final histo1 = data[s[1]];
    final histo2 = data[s[2]];
    final histomax = histo0 > histo1 ? (histo0 > histo2 ? histo0 : histo2) : (histo1 > histo2 ? histo1 : histo2);

    return threeSymbolHistogramCost + (2 * (histo0 + histo1 + histo2) - histomax);
  }

  if (count == 4) {
    final histo = [for (var i = 0; i < 4; i++) data[s[i]]];

    // Sort, largest first.
    for (var i = 0; i < 4; i++) {
      for (var j = i + 1; j < 4; j++) {
        if (histo[j] > histo[i]) {
          final t = histo[j];
          histo[j] = histo[i];
          histo[i] = t;
        }
      }
    }

    final h23 = histo[2] + histo[3];
    final histomax = h23 > histo[0] ? h23 : histo[0];

    return fourSymbolHistogramCost + (3 * h23 + 2 * (histo[0] + histo[1]) - histomax);
  }

  // The entropy of the histogram, with a simplified histogram of the code
  // length codes, which uses the zero repeat code 17, but not the non-zero
  // repeat code 16.
  var bits = 0.0;
  var maxDepth = 1;
  final depthHisto = Uint32List(_codeLengthCodes);
  final log2total = fastLog2(histogram.totalCount);

  for (var i = 0; i < dataSize;) {
    if (data[i] > 0) {
      // -log2(P(symbol)) = log2(total_count) - log2(count(symbol)).
      final log2p = log2total - fastLog2(data[i]);
      // The bit depth, rounded.
      var depth = (log2p + 0.5).toInt();

      bits += data[i] * log2p;

      if (depth > 15) {
        depth = 15;
      }

      if (depth > maxDepth) {
        maxDepth = depth;
      }

      depthHisto[depth]++;
      i++;
    } else {
      // A run of zeros: some 0 and 17 code length codes.
      var reps = 1;

      for (var k = i + 1; k < dataSize && data[k] == 0; k++) {
        reps++;
      }

      i += reps;

      if (i == dataSize) {
        // The last zeros are implicit.
        break;
      }

      if (reps < 3) {
        depthHisto[0] += reps;
      } else {
        reps -= 2;

        while (reps > 0) {
          depthHisto[_repeatZeroCodeLength]++;
          // The 3 extra bits of code 17.
          bits += 3;
          reps >>= 3;
        }
      }
    }
  }

  // The cost of storing the code length codes, and their entropy.
  bits += 18 + 2 * maxDepth;
  bits += bitsEntropy(depthHisto, _codeLengthCodes);

  return bits;
}

/// Pairs of histograms to merge (`HistogramPair`), with the best first.
final class _Pairs {
  _Pairs(int capacity)
    : idx1 = Uint32List(capacity),
      idx2 = Uint32List(capacity),
      costCombo = Float64List(capacity),
      costDiff = Float64List(capacity);

  final Uint32List idx1;
  final Uint32List idx2;
  final Float64List costCombo;
  final Float64List costDiff;

  void copy(int to, int from) {
    idx1[to] = idx1[from];
    idx2[to] = idx2[from];
    costCombo[to] = costCombo[from];
    costDiff[to] = costDiff[from];
  }

  void set(int to, int i1, int i2, double combo, double diff) {
    idx1[to] = i1;
    idx2[to] = i2;
    costCombo[to] = combo;
    costDiff[to] = diff;
  }

  /// `HistogramPairIsLess` of the pair at [i] and the given one.
  bool isLess(int i, int i1, int i2, double diff) {
    if (costDiff[i] != diff) {
      return costDiff[i] > diff;
    }

    return idx2[i] - idx1[i] > i2 - i1;
  }
}

/// `ClusterCostDiff`: the entropy reduction of the context map when
/// combining two clusters.
double _clusterCostDiff(int sizeA, int sizeB) {
  final sizeC = sizeA + sizeB;
  return sizeA * fastLog2(sizeA) + sizeB * fastLog2(sizeB) - sizeC * fastLog2(sizeC);
}

/// `BrotliCompareAndPushToQueue`: queues the pair of `out[idx1]` and
/// `out[idx2]` if combining them reduces the bit cost enough. Returns the
/// new number of pairs.
int _compareAndPushToQueue(
  List<Histogram> out,
  Histogram tmp,
  Uint32List clusterSize,
  int idx1,
  int idx2,
  int maxNumPairs,
  _Pairs pairs,
  int numPairs,
) {
  var isGoodPair = false;
  var costCombo = 0.0;

  if (idx1 == idx2) {
    return numPairs;
  }

  if (idx2 < idx1) {
    final t = idx2;
    idx2 = idx1;
    idx1 = t;
  }

  var costDiff = 0.5 * _clusterCostDiff(clusterSize[idx1], clusterSize[idx2]);

  costDiff -= out[idx1].bitCost;
  costDiff -= out[idx2].bitCost;

  if (out[idx1].totalCount == 0) {
    costCombo = out[idx2].bitCost;
    isGoodPair = true;
  } else if (out[idx2].totalCount == 0) {
    costCombo = out[idx1].bitCost;
    isGoodPair = true;
  } else {
    final threshold = numPairs == 0 ? 1e99 : (0.0 > pairs.costDiff[0] ? 0.0 : pairs.costDiff[0]);

    tmp
      ..copyFrom(out[idx1])
      ..addHistogram(out[idx2]);

    final cost = populationCost(tmp);

    if (cost < threshold - costDiff) {
      costCombo = cost;
      isGoodPair = true;
    }
  }

  if (isGoodPair) {
    costDiff += costCombo;

    if (numPairs > 0 && pairs.isLess(0, idx1, idx2, costDiff)) {
      // Replace the top of the queue.
      if (numPairs < maxNumPairs) {
        pairs.copy(numPairs, 0);
        numPairs++;
      }

      pairs.set(0, idx1, idx2, costCombo, costDiff);
    } else if (numPairs < maxNumPairs) {
      pairs.set(numPairs, idx1, idx2, costCombo, costDiff);
      numPairs++;
    }
  }

  return numPairs;
}

/// `BrotliHistogramCombine`: merges the histograms of [clusters] while it
/// reduces the bit cost, or while there are more than [maxClusters], and
/// maps [symbols] to the merged ones. Returns the number of clusters left.
int _histogramCombine(
  List<Histogram> out,
  Histogram tmp,
  Uint32List clusterSize,
  Uint32List symbols,
  Uint32List clusters,
  _Pairs pairs,
  int numClusters,
  int symbolsSize,
  int maxClusters,
  int maxNumPairs,
) {
  var costDiffThreshold = 0.0;
  var minClusterSize = 1;
  var numPairs = 0;

  // The pair with the largest bit cost reduction is first.
  for (var idx1 = 0; idx1 < numClusters; idx1++) {
    for (var idx2 = idx1 + 1; idx2 < numClusters; idx2++) {
      numPairs = _compareAndPushToQueue(
        out,
        tmp,
        clusterSize,
        clusters[idx1],
        clusters[idx2],
        maxNumPairs,
        pairs,
        numPairs,
      );
    }
  }

  while (numClusters > minClusterSize) {
    if (pairs.costDiff[0] >= costDiffThreshold) {
      costDiffThreshold = 1e99;
      minClusterSize = maxClusters;
      continue;
    }

    // The best pair, from the top of the heap.
    final bestIdx1 = pairs.idx1[0];
    final bestIdx2 = pairs.idx2[0];

    out[bestIdx1]
      ..addHistogram(out[bestIdx2])
      ..bitCost = pairs.costCombo[0];
    clusterSize[bestIdx1] += clusterSize[bestIdx2];

    for (var i = 0; i < symbolsSize; i++) {
      if (symbols[i] == bestIdx2) {
        symbols[i] = bestIdx1;
      }
    }

    for (var i = 0; i < numClusters; i++) {
      if (clusters[i] == bestIdx2) {
        clusters.setRange(i, numClusters - 1, clusters, i + 1);
        break;
      }
    }

    numClusters--;

    // Remove the pairs of the merged histograms.
    var copyToIdx = 0;

    for (var i = 0; i < numPairs; i++) {
      final i1 = pairs.idx1[i];
      final i2 = pairs.idx2[i];

      if (i1 == bestIdx1 || i2 == bestIdx1 || i1 == bestIdx2 || i2 == bestIdx2) {
        continue;
      }

      if (pairs.isLess(0, i1, i2, pairs.costDiff[i])) {
        // Replace the top of the queue.
        final frontIdx1 = pairs.idx1[0];
        final frontIdx2 = pairs.idx2[0];
        final frontCombo = pairs.costCombo[0];
        final frontDiff = pairs.costDiff[0];

        pairs
          ..set(0, i1, i2, pairs.costCombo[i], pairs.costDiff[i])
          ..set(copyToIdx, frontIdx1, frontIdx2, frontCombo, frontDiff);
      } else {
        pairs.copy(copyToIdx, i);
      }

      copyToIdx++;
    }

    numPairs = copyToIdx;

    // Pairs with the merged histogram.
    for (var i = 0; i < numClusters; i++) {
      numPairs = _compareAndPushToQueue(out, tmp, clusterSize, bestIdx1, clusters[i], maxNumPairs, pairs, numPairs);
    }
  }

  return numClusters;
}

/// `BrotliHistogramBitCostDistance`: the bit cost of moving [histogram] to
/// [candidate].
double _histogramBitCostDistance(Histogram histogram, Histogram candidate, Histogram tmp) {
  if (histogram.totalCount == 0) {
    return 0.0;
  }

  tmp
    ..copyFrom(histogram)
    ..addHistogram(candidate);
  return populationCost(tmp) - candidate.bitCost;
}

/// `BrotliHistogramRemap`: the best of [out] for each of [input], and [out]
/// rebuilt from them.
void _histogramRemap(
  List<Histogram> input,
  int inSize,
  Uint32List clusters,
  int numClusters,
  List<Histogram> out,
  Histogram tmp,
  Uint32List symbols,
) {
  for (var i = 0; i < inSize; i++) {
    var bestOut = i == 0 ? symbols[0] : symbols[i - 1];
    var bestBits = _histogramBitCostDistance(input[i], out[bestOut], tmp);

    for (var j = 0; j < numClusters; j++) {
      final curBits = _histogramBitCostDistance(input[i], out[clusters[j]], tmp);

      if (curBits < bestBits) {
        bestBits = curBits;
        bestOut = clusters[j];
      }
    }

    symbols[i] = bestOut;
  }

  // Rebuild each of [out] from its histograms.
  for (var i = 0; i < numClusters; i++) {
    out[clusters[i]].clear();
  }

  for (var i = 0; i < inSize; i++) {
    out[symbols[i]].addHistogram(input[i]);
  }
}

/// `BrotliHistogramReindex`: renumbers [symbols] in the order of their
/// first occurrence, and moves [out] accordingly. Returns their number.
int _histogramReindex(List<Histogram> out, Uint32List symbols, int length) {
  const invalidIndex = 0xFFFFFFFF;
  final newIndex = Uint32List(length)..fillRange(0, length, invalidIndex);
  var nextIndex = 0;

  for (var i = 0; i < length; i++) {
    if (newIndex[symbols[i]] == invalidIndex) {
      newIndex[symbols[i]] = nextIndex++;
    }
  }

  final tmp = <Histogram>[];

  nextIndex = 0;

  for (var i = 0; i < length; i++) {
    if (newIndex[symbols[i]] == nextIndex) {
      tmp.add(Histogram(out[symbols[i]].data.length)..copyFrom(out[symbols[i]]));
      nextIndex++;
    }

    symbols[i] = newIndex[symbols[i]];
  }

  for (var i = 0; i < nextIndex; i++) {
    out[i].copyFrom(tmp[i]);
  }

  return nextIndex;
}

/// `BrotliClusterHistograms`: merges [input] into at most [maxHistograms]
/// histograms, written to [out], with the index of the merged one of each
/// in [histogramSymbols]. Returns their number.
int clusterHistograms(List<Histogram> input, int maxHistograms, List<Histogram> out, Uint32List histogramSymbols) {
  final inSize = input.length;
  final clusterSize = Uint32List(inSize)..fillRange(0, inSize, 1);
  final clusters = Uint32List(inSize);
  var numClusters = 0;
  const maxInputHistograms = 64;
  // All pairs, for the first pass.
  const pairsCapacity = maxInputHistograms * maxInputHistograms ~/ 2;
  var pairs = _Pairs(pairsCapacity + 1);
  final tmp = Histogram(input.isEmpty ? 0 : input[0].data.length);

  for (var i = 0; i < inSize; i++) {
    out[i]
      ..copyFrom(input[i])
      ..bitCost = populationCost(input[i]);
    histogramSymbols[i] = i;
  }

  for (var i = 0; i < inSize; i += maxInputHistograms) {
    final numToCombine = inSize - i < maxInputHistograms ? inSize - i : maxInputHistograms;

    for (var j = 0; j < numToCombine; j++) {
      clusters[numClusters + j] = i + j;
    }

    numClusters += _histogramCombine(
      out,
      tmp,
      clusterSize,
      Uint32List.sublistView(histogramSymbols, i),
      Uint32List.sublistView(clusters, numClusters),
      pairs,
      numToCombine,
      numToCombine,
      maxHistograms,
      pairsCapacity,
    );
  }

  // For the second pass, a limited number of pairs: then only the best
  // pair is searched.
  final maxNumPairs = 64 * numClusters < (numClusters ~/ 2) * numClusters
      ? 64 * numClusters
      : (numClusters ~/ 2) * numClusters;

  if (pairs.idx1.length < maxNumPairs + 1) {
    pairs = _Pairs(maxNumPairs + 1);
  }

  // Collapse similar histograms.
  numClusters = _histogramCombine(
    out,
    tmp,
    clusterSize,
    histogramSymbols,
    clusters,
    pairs,
    numClusters,
    inSize,
    maxHistograms,
    maxNumPairs,
  );

  // The best final histogram of each input one.
  _histogramRemap(input, inSize, clusters, numClusters, out, tmp, histogramSymbols);

  // The context map in canonical form.
  return _histogramReindex(out, histogramSymbols, inSize);
}

const _maxLiteralHistograms = 100;
const _maxCommandHistograms = 50;
const _literalBlockSwitchCost = 28.1;
const _commandBlockSwitchCost = 13.5;
const _distanceBlockSwitchCost = 14.6;
const _literalStrideLength = 70;
const _commandStrideLength = 40;
const _distanceStrideLength = 40;
const _symbolsPerLiteralHistogram = 544;
const _symbolsPerCommandHistogram = 530;
const _symbolsPerDistanceHistogram = 544;
const _minLengthForBlockSplitting = 128;
const _iterMulForRefining = 2;
const _minItersForRefining = 100;
const _histogramsPerBatch = 64;

/// `MyRand`.
int _myRand(Uint32List seed) => seed[0] = mul32(seed[0], 16807);

/// `BitCost`.
double _bitCost(int count) => count == 0 ? -2.0 : fastLog2(count);

/// The block splitting of one category (`SplitByteVector` and its helpers)
/// over histograms of [_dataSize] symbols.
final class _ByteVectorSplitter {
  _ByteVectorSplitter(this._dataSize);

  final int _dataSize;

  List<Histogram> _newHistograms(int count) => List.generate(count, (_) => Histogram(_dataSize));

  /// `InitialEntropyCodes`.
  void _initialEntropyCodes(List<int> data, int length, int stride, int numHistograms, List<Histogram> histograms) {
    final seed = Uint32List(1)..[0] = 7;
    final blockLength = length ~/ numHistograms;

    for (var i = 0; i < numHistograms; i++) {
      histograms[i].clear();
    }

    for (var i = 0; i < numHistograms; i++) {
      var pos = length * i ~/ numHistograms;

      if (i != 0) {
        pos += _myRand(seed) % blockLength;
      }

      if (pos + stride >= length) {
        pos = length - stride - 1;
      }

      histograms[i].addVector(data, pos, stride);
    }
  }

  /// `RefineEntropyCodes`: adds random samples to the histograms in turn.
  void _refineEntropyCodes(
    List<int> data,
    int length,
    int stride,
    int numHistograms,
    List<Histogram> histograms,
    Histogram tmp,
  ) {
    var iters = _iterMulForRefining * length ~/ stride + _minItersForRefining;
    final seed = Uint32List(1)..[0] = 7;

    iters = (iters + numHistograms - 1) ~/ numHistograms * numHistograms;

    for (var iter = 0; iter < iters; iter++) {
      tmp.clear();

      // `RandomSample`.
      var pos = 0;
      var sampleStride = stride;

      if (stride >= length) {
        sampleStride = length;
      } else {
        pos = _myRand(seed) % (length - stride + 1);
      }

      tmp.addVector(data, pos, sampleStride);
      histograms[iter % numHistograms].addHistogram(tmp);
    }
  }

  /// `FindBlocks`: the histogram of each symbol, with a cost for each
  /// switch. Returns the number of blocks.
  int _findBlocks(
    List<int> data,
    int length,
    double blockSwitchBitcost,
    int numHistograms,
    List<Histogram> histograms,
    Float64List insertCost,
    Float64List cost,
    Uint8List switchSignal,
    Uint8List blockId,
  ) {
    final alphabetSize = _dataSize;
    final bitmapLength = (numHistograms + 7) >> 3;
    var numBlocks = 1;

    // A single histogram: a single block type.
    if (numHistograms <= 1) {
      blockId.fillRange(0, length, 0);
      return 1;
    }

    // The cost of each symbol for each histogram: 2 + log2(total) for those
    // missing, -log2(count / total) otherwise.
    insertCost.fillRange(0, alphabetSize * numHistograms, 0);

    for (var i = 0; i < numHistograms; i++) {
      insertCost[i] = fastLog2(histograms[i].totalCount);
    }

    // Backwards, to use row 0 as temporary storage.
    for (var i = alphabetSize; i != 0;) {
      i--;

      for (var j = 0; j < numHistograms; j++) {
        insertCost[i * numHistograms + j] = insertCost[j] - _bitCost(histograms[j].data[i]);
      }
    }

    // After each step, cost[k] is how much more it costs to reach the symbol
    // with histogram k than with the best one, capped at the block switch
    // cost, where tracing back switches.
    cost.fillRange(0, numHistograms, 0);
    switchSignal.fillRange(0, length * bitmapLength, 0);

    for (var byteIx = 0; byteIx < length; byteIx++) {
      final ix = byteIx * bitmapLength;
      final insertCostIx = data[byteIx] * numHistograms;
      var minCost = 1e99;
      var blockSwitchCost = blockSwitchBitcost;
      const prologueLength = 2000;
      const multiplier = 0.07 / 2000;

      for (var k = 0; k < numHistograms; k++) {
        // The symbol with histogram k.
        cost[k] += insertCost[insertCostIx + k];

        if (cost[k] < minCost) {
          minCost = cost[k];
          blockId[byteIx] = k;
        }
      }

      // More blocks at the beginning.
      if (byteIx < prologueLength) {
        blockSwitchCost *= 0.77 + multiplier * byteIx;
      }

      for (var k = 0; k < numHistograms; k++) {
        cost[k] -= minCost;

        if (cost[k] >= blockSwitchCost) {
          cost[k] = blockSwitchCost;
          switchSignal[ix + (k >> 3)] |= 1 << (k & 7);
        }
      }
    }

    // Trace back from the last symbol, switching where marked.
    var byteIx = length - 1;
    var ix = byteIx * bitmapLength;
    var curId = blockId[byteIx];

    while (byteIx > 0) {
      final mask = 1 << (curId & 7);

      byteIx--;
      ix -= bitmapLength;

      if ((switchSignal[ix + (curId >> 3)] & mask) != 0) {
        if (curId != blockId[byteIx]) {
          curId = blockId[byteIx];
          numBlocks++;
        }
      }

      blockId[byteIx] = curId;
    }

    return numBlocks;
  }

  /// `RemapBlockIds`: renumbers the block ids by first occurrence. Returns
  /// their number.
  int _remapBlockIds(Uint8List blockIds, int length, Uint16List newId, int numHistograms) {
    const invalidId = 256;
    var nextId = 0;

    newId.fillRange(0, numHistograms, invalidId);

    for (var i = 0; i < length; i++) {
      if (newId[blockIds[i]] == invalidId) {
        newId[blockIds[i]] = nextId++;
      }
    }

    for (var i = 0; i < length; i++) {
      blockIds[i] = newId[blockIds[i]];
    }

    return nextId;
  }

  /// `BuildBlockHistograms`.
  void _buildBlockHistograms(
    List<int> data,
    int length,
    Uint8List blockIds,
    int numHistograms,
    List<Histogram> histograms,
  ) {
    for (var i = 0; i < numHistograms; i++) {
      histograms[i].clear();
    }

    for (var i = 0; i < length; i++) {
      histograms[blockIds[i]].add(data[i]);
    }
  }

  /// `ClusterBlocks`: merges the histograms of the blocks into at most 256
  /// block types.
  void _clusterBlocks(List<int> data, int length, int numBlocks, Uint8List blockIds, BlockSplit split) {
    final histogramSymbols = Uint32List(numBlocks);
    final sizes = Uint32List(_histogramsPerBatch);
    final newClusters = Uint32List(_histogramsPerBatch);
    final symbols = Uint32List(_histogramsPerBatch);
    final remap = Uint32List(_histogramsPerBatch);
    final blockLengths = Uint32List(numBlocks);
    final allHistograms = <Histogram>[];
    final clusterSizes = <int>[];
    var numClusters = 0;
    final histograms = _newHistograms(numBlocks < _histogramsPerBatch ? numBlocks : _histogramsPerBatch);
    var maxNumPairs = _histogramsPerBatch * _histogramsPerBatch ~/ 2;
    var pairs = _Pairs(maxNumPairs + 1);
    var pos = 0;
    final tmp = Histogram(_dataSize);
    final tmp2 = Histogram(_dataSize);

    // The block lengths, from the runs of block ids.
    var blockIdx = 0;

    for (var i = 0; i < length; i++) {
      blockLengths[blockIdx]++;

      if (i + 1 == length || blockIds[i] != blockIds[i + 1]) {
        blockIdx++;
      }
    }

    // Cluster the blocks in batches first.
    for (var i = 0; i < numBlocks; i += _histogramsPerBatch) {
      final numToCombine = numBlocks - i < _histogramsPerBatch ? numBlocks - i : _histogramsPerBatch;

      for (var j = 0; j < numToCombine; j++) {
        final blockLength = blockLengths[i + j];
        final histogram = histograms[j]..clear();

        for (var k = 0; k < blockLength; k++) {
          histogram.add(data[pos++]);
        }

        histogram.bitCost = populationCost(histogram);
        newClusters[j] = j;
        symbols[j] = j;
        sizes[j] = 1;
      }

      final numNewClusters = _histogramCombine(
        histograms,
        tmp,
        sizes,
        symbols,
        newClusters,
        pairs,
        numToCombine,
        numToCombine,
        _histogramsPerBatch,
        maxNumPairs,
      );

      for (var j = 0; j < numNewClusters; j++) {
        allHistograms.add(Histogram(_dataSize)..copyFrom(histograms[newClusters[j]]));
        clusterSizes.add(sizes[newClusters[j]]);
        remap[newClusters[j]] = j;
      }

      for (var j = 0; j < numToCombine; j++) {
        histogramSymbols[i + j] = numClusters + remap[symbols[j]];
      }

      numClusters += numNewClusters;
    }

    // The final clustering.
    maxNumPairs = 64 * numClusters < (numClusters ~/ 2) * numClusters
        ? 64 * numClusters
        : (numClusters ~/ 2) * numClusters;

    if (pairs.idx1.length < maxNumPairs + 1) {
      pairs = _Pairs(maxNumPairs + 1);
    }

    final clusters = Uint32List(numClusters);

    for (var i = 0; i < numClusters; i++) {
      clusters[i] = i;
    }

    final numFinalClusters = _histogramCombine(
      allHistograms,
      tmp,
      Uint32List.fromList(clusterSizes),
      histogramSymbols,
      clusters,
      pairs,
      numClusters,
      numBlocks,
      maxNumberOfBlockTypes,
      maxNumPairs,
    );

    // The final histogram of each block.
    const invalidIndex = 0xFFFFFFFF;
    final newIndex = Uint32List(numClusters)..fillRange(0, numClusters, invalidIndex);
    var nextIndex = 0;

    pos = 0;

    for (var i = 0; i < numBlocks; i++) {
      tmp.clear();

      for (var j = 0; j < blockLengths[i]; j++) {
        tmp.add(data[pos++]);
      }

      // Among equally good histograms, the last one used.
      var bestOut = i == 0 ? histogramSymbols[0] : histogramSymbols[i - 1];
      var bestBits = _histogramBitCostDistance(tmp, allHistograms[bestOut], tmp2);

      for (var j = 0; j < numFinalClusters; j++) {
        final curBits = _histogramBitCostDistance(tmp, allHistograms[clusters[j]], tmp2);

        if (curBits < bestBits) {
          bestBits = curBits;
          bestOut = clusters[j];
        }
      }

      histogramSymbols[i] = bestOut;

      if (newIndex[bestOut] == invalidIndex) {
        newIndex[bestOut] = nextIndex++;
      }
    }

    // The final block split: blocks of the same type next to each other are
    // merged.
    split.reserve(numBlocks);

    var curLength = 0;
    blockIdx = 0;
    var maxType = 0;

    for (var i = 0; i < numBlocks; i++) {
      curLength += blockLengths[i];

      if (i + 1 == numBlocks || histogramSymbols[i] != histogramSymbols[i + 1]) {
        final id = newIndex[histogramSymbols[i]] & 0xFF;

        split.types[blockIdx] = id;
        split.lengths[blockIdx] = curLength;

        if (id > maxType) {
          maxType = id;
        }

        curLength = 0;
        blockIdx++;
      }
    }

    split
      ..numBlocks = blockIdx
      ..numTypes = maxType + 1;
  }

  /// `SplitByteVector`: splits `data[0:length]` into blocks of similar
  /// statistics.
  void split(
    List<int> data,
    int length,
    int symbolsPerHistogram,
    int maxHistograms,
    int samplingStrideLength,
    double blockSwitchCost,
    int quality,
    BlockSplit split,
  ) {
    // At first, a histogram per so many symbols, at most [maxHistograms].
    var numHistograms = length ~/ symbolsPerHistogram + 1;

    if (numHistograms > maxHistograms) {
      numHistograms = maxHistograms;
    }

    // No input.
    if (length == 0) {
      split.numTypes = 1;
      return;
    }

    if (length < _minLengthForBlockSplitting) {
      split
        ..reserve(split.numBlocks + 1)
        ..numTypes = 1
        ..types[split.numBlocks] = 0
        ..lengths[split.numBlocks] = length
        ..numBlocks += 1;
      return;
    }

    final histograms = _newHistograms(numHistograms);
    final tmp = Histogram(_dataSize);

    // Good entropy codes.
    _initialEntropyCodes(data, length, samplingStrideLength, numHistograms, histograms);
    _refineEntropyCodes(data, length, samplingStrideLength, numHistograms, histograms, tmp);

    // A good path through the symbols with them.
    final blockIds = Uint8List(length);
    var numBlocks = 0;
    final bitmapLength = (numHistograms + 7) >> 3;
    final insertCost = Float64List(_dataSize * numHistograms);
    final cost = Float64List(numHistograms);
    final switchSignal = Uint8List(length * bitmapLength);
    final newId = Uint16List(numHistograms);
    final iters = quality < 11 ? 3 : 10;

    for (var i = 0; i < iters; i++) {
      numBlocks = _findBlocks(
        data,
        length,
        blockSwitchCost,
        numHistograms,
        histograms,
        insertCost,
        cost,
        switchSignal,
        blockIds,
      );
      numHistograms = _remapBlockIds(blockIds, length, newId, numHistograms);
      _buildBlockHistograms(data, length, blockIds, numHistograms, histograms);
    }

    _clusterBlocks(data, length, numBlocks, blockIds, split);
  }
}

/// `BrotliSplitBlock`: the block splits of the literals, commands and
/// distances of a meta-block.
void splitBlock(
  Commands commands,
  int numCommands,
  Uint8List data,
  int pos,
  int mask,
  int quality,
  BlockSplit literalSplit,
  BlockSplit commandSplit,
  BlockSplit distanceSplit,
) {
  // The literals, contiguous (`CopyLiteralsToByteArray`).
  var literalsCount = 0;

  for (var i = 0; i < numCommands; i++) {
    literalsCount += commands.insertLen[i];
  }

  final literals = Uint8List(literalsCount);
  var literalPos = 0;
  var fromPos = pos & mask;

  for (var i = 0; i < numCommands; i++) {
    var insertLength = commands.insertLen[i];

    if (fromPos + insertLength > mask) {
      final headSize = mask + 1 - fromPos;

      literals.setRange(literalPos, literalPos + headSize, data, fromPos);
      fromPos = 0;
      literalPos += headSize;
      insertLength -= headSize;
    }

    if (insertLength > 0) {
      literals.setRange(literalPos, literalPos + insertLength, data, fromPos);
      literalPos += insertLength;
    }

    fromPos = (fromPos + insertLength + commands.copyLength(i)) & mask;
  }

  // Literal histograms may have 256 symbols, but less than half of that is
  // allowed, for context modeling.
  _ByteVectorSplitter(numLiteralSymbols).split(
    literals,
    literalsCount,
    _symbolsPerLiteralHistogram,
    _maxLiteralHistograms,
    _literalStrideLength,
    _literalBlockSwitchCost,
    quality,
    literalSplit,
  );

  // The command prefixes.
  final insertAndCopyCodes = Uint16List(numCommands)..setRange(0, numCommands, commands.cmdPrefix);

  _ByteVectorSplitter(numCommandSymbols).split(
    insertAndCopyCodes,
    numCommands,
    _symbolsPerCommandHistogram,
    _maxCommandHistograms,
    _commandStrideLength,
    _commandBlockSwitchCost,
    quality,
    commandSplit,
  );

  // The distance prefixes, contiguous.
  final distancePrefixes = Uint16List(numCommands);
  var j = 0;

  for (var i = 0; i < numCommands; i++) {
    if (commands.copyLength(i) != 0 && commands.cmdPrefix[i] >= 128) {
      distancePrefixes[j++] = commands.distPrefix[i] & 0x3FF;
    }
  }

  _ByteVectorSplitter(numHistogramDistanceSymbols).split(
    distancePrefixes,
    j,
    _symbolsPerDistanceHistogram,
    _maxCommandHistograms,
    _distanceStrideLength,
    _distanceBlockSwitchCost,
    quality,
    distanceSplit,
  );
}
