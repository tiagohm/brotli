// Helpers shared by the fast encoders (qualities 0 and 1).
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';

/// The bytes at the end of the window that can't be referenced
/// (`BROTLI_WINDOW_GAP`).
const windowGap = 16;

/// Stores the header of a meta-block of [length] bytes, at most 2^24, that is
/// not the last one (`BrotliStoreMetaBlockHeader`).
void storeMetaBlockHeader(int length, bool isUncompressed, BitWriter writer) {
  var nibbles = 6;

  if (length <= (1 << 16)) {
    nibbles = 4;
  } else if (length <= (1 << 20)) {
    nibbles = 5;
  }

  writer
    // ISLAST
    ..writeBits(1, 0)
    ..writeBits(2, nibbles - 4)
    ..writeBits(nibbles * 4, length - 1)
    // ISUNCOMPRESSED
    ..writeBits(1, isUncompressed ? 1 : 0);
}

/// Goes back to [startPosition] and stores `data[begin:end]` there as an
/// uncompressed meta-block (`EmitUncompressedMetaBlock`).
void emitUncompressedMetaBlock(Uint8List data, int begin, int end, int startPosition, BitWriter writer) {
  writer.rewind(startPosition);
  storeMetaBlockHeader(end - begin, true, writer);
  writer
    ..alignToByte()
    ..writeBytes(data, begin, end);
}

/// Stores an empty last meta-block (ISLAST and ISEMPTY), then pads to a byte
/// boundary.
void writeLastEmptyMetaBlock(BitWriter writer) {
  writer
    ..writeBits(1, 1)
    ..writeBits(1, 1)
    ..alignToByte();
}

/// The number of equal bytes at [s1] and [s2], up to [limit]
/// (`FindMatchLengthWithLimit`).
int findMatchLengthWithLimit(Uint8List data, int s1, int s2, int limit) {
  var matched = 0;

  while (matched < limit && data[s1 + matched] == data[s2 + matched]) {
    matched++;
  }

  return matched;
}
