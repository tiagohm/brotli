import 'dart:typed_data';

import 'input_stream.dart';

// ignore_for_file: public_member_api_docs

/// Mutable state of a single Brotli decoding session.
///
/// Fields use concrete typed-data classes on purpose: it lets the compiler
/// emit monomorphic, bounds-checked element accesses in the hot decoding loop.
final class State {
  Int8List ringBuffer = Int8List(0);

  /// A view of [ringBuffer], for copies of several bytes at once.
  ByteData ringBufferData = ByteData(0);
  Int8List contextModes = Int8List(0);
  Int8List trivialLiteralContexts = Int8List(0);
  Int8List contextMap = Int8List(0);
  Int8List distContextMap = Int8List(0);
  Int8List distExtraBits = Int8List(0);
  Uint8List output = Uint8List(0);
  Int8List byteBuffer = Int8List(0);
  Int32List intBuffer = Int32List(0);
  final Int32List rings = Int32List(10);
  Int32List blockTrees = Int32List(0);
  Int32List literalTreeGroup = Int32List(0);
  Int32List commandTreeGroup = Int32List(0);
  Int32List distanceTreeGroup = Int32List(0);
  Int32List distOffset = Int32List(0);

  // Buffers of the Huffman code reader, reused for every code.
  Int32List codeLengths = Int32List(0);
  Int32List sortedSymbols = Int32List(0);
  final Int32List codeLengthCodeLengths = Int32List(18);
  final Int32List codeLengthTable = Int32List(32 + 1);
  final Int32List lengthCounts = Int32List(16);
  final Int32List lengthOffsets = Int32List(16);

  int accumulator = 0;

  int runningState = 0;
  int nextRunningState = 0;
  int bitOffset = 0;
  int halfOffset = 0;
  int tailBytes = 0;
  int endOfStreamReached = 0;
  int metaBlockLength = 0;
  int inputEnd = 0;
  int isUncompressed = 0;
  int isMetadata = 0;
  int literalBlockLength = 0;
  int numLiteralBlockTypes = 0;
  int commandBlockLength = 0;
  int numCommandBlockTypes = 0;
  int distanceBlockLength = 0;
  int numDistanceBlockTypes = 0;
  int pos = 0;
  int maxDistance = 0;
  int distRbIdx = 0;
  int trivialLiteralContext = 0;
  int literalTreeIdx = 0;
  int commandTreeIdx = 0;
  int j = 0;
  int insertLength = 0;
  int contextMapSlice = 0;
  int distContextMapSlice = 0;
  int contextLookupOffset1 = 0;
  int contextLookupOffset2 = 0;
  int distanceCode = 0;
  int numDirectDistanceCodes = 0;
  int distancePostfixBits = 0;
  int distance = 0;
  int copyLength = 0;
  int maxBackwardDistance = 0;
  int maxRingBufferSize = 0;
  int ringBufferSize = 0;
  int expectedTotalSize = 0;

  /// The length of the compressed input when it is given at once, or 0.
  int inputLength = 0;
  int outputOffset = 0;
  int outputLength = 0;
  int outputUsed = 0;
  int ringBufferBytesWritten = 0;
  int ringBufferBytesReady = 0;
  int isEager = 0;
  int isLargeWindow = 0;

  // Compound dictionary.
  int cdNumChunks = 0;
  int cdTotalSize = 0;
  int cdBrIndex = 0;
  int cdBrOffset = 0;
  int cdBrLength = 0;
  int cdBrCopied = 0;
  List<Uint8List> cdChunks = const [];
  Int32List cdChunkOffsets = Int32List(0);
  int cdBlockBits = 0;
  Int8List cdBlockMap = Int8List(0);

  InputStream? input;

  // The largest decompressed output allowed, or -1 for no limit, and the
  // length of the output that the meta-blocks read so far declare.
  int maxOutputLength = -1;
  int declaredOutputLength = 0;

  // Metadata. When [keepsMetadata] is 1, the content of each metadata block,
  // of [metadataLength] bytes, is read into [metadata], which grows as it's
  // read, then handed over in [completedMetadata] once the output before it
  // is written.
  int keepsMetadata = 0;
  int metadataLength = 0;
  Uint8List metadata = Uint8List(0);
  Uint8List? completedMetadata;

  // Streaming. When the input is not closed, the bit reader may hold less
  // input than it was asked for: [isCareful] is then 1, and [halfWaterline]
  // is lowered to where the received input ends, so the checks past it
  // verify that the decoder didn't read past the input, and go back to the
  // last [snapshot] if it did.
  int halfWaterline = 0;
  int isStreaming = 0;
  int isCareful = 0;
  final Int32List snapshot = Int32List(38);
  int snapshotBits = 0;

  // Progress through the Huffman trees of a meta-block header.
  int headerStep = 0;
  int treeIndex = 0;
  int distanceAlphabetSizeMax = 0;
  int distanceAlphabetSizeLimit = 0;

  State() {
    rings[0] = 16;
    rings[1] = 15;
    rings[2] = 11;
    rings[3] = 4;
  }
}
