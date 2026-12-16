// The static dictionary as the encoder searches it, ported from
// c/enc/encoder_dict.c and c/enc/dictionary_hash.c of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:typed_data';

import '../decoder/dictionary.dart';
import 'hash.dart';

const _numHashBuckets = 32768;
const _minWordLength = 4;
const _maxWordLength = 24;

/// The static dictionary words, and a hash table of their first 4 bytes
/// (`BrotliEncoderDictionary` for the default dictionary).
final class EncoderDictionary {
  EncoderDictionary._(this.data, this.hashTableWords, this.hashTableLengths);

  /// The words, as unsigned bytes.
  final Uint8List data;

  /// For each bucket of [hashTableLengths], the index of a word.
  final Uint16List hashTableWords;

  /// For each bucket, the length of the word in [hashTableWords], or 0.
  final Uint8List hashTableLengths;

  int offsetByLength(int length) => dictionaryOffsets[length];

  int sizeBitsByLength(int length) => dictionarySizeBits[length];

  /// The dictionary transforms of a word that drop its last 0 to 9 bytes:
  /// for each cut, its transform index, 6 bits each
  /// (`kCutoffTransforms`).
  static const cutoffTransformsCount = 10;

  // 0x071B520ADA2D3200 as two halves, as integers this large are not exact on
  // JavaScript.
  static const _cutoffTransformsHigh = 0x071B520A;
  static const _cutoffTransformsLow = 0xDA2D3200;

  /// The transform of a word whose last [cut] bytes are dropped.
  static int cutoffTransform(int cut) {
    final shift = cut * 6;

    if (shift + 6 <= 32) {
      return (_cutoffTransformsLow >>> shift) & 0x3F;
    }

    if (shift >= 32) {
      return (_cutoffTransformsHigh >>> (shift - 32)) & 0x3F;
    }

    // Bits 30 to 35.
    return ((_cutoffTransformsLow >>> shift) | (_cutoffTransformsHigh << (32 - shift))) & 0x3F;
  }

  /// The default dictionary, built once.
  static final EncoderDictionary instance = _build();

  static EncoderDictionary _build() {
    final data = Uint8List.view(dictionaryData.buffer, dictionaryData.offsetInBytes, dictionaryData.length);
    final words = Uint16List(_numHashBuckets);
    final lengths = Uint8List(_numHashBuckets);
    final frozen = base64.decode(_frozenIndex);
    var globalIndex = 0;

    // As `BrotliEncoderInitDictionaryHash`: longest words first, later words
    // first within a length, and a word is kept in a bucket once "frozen".
    for (var length = _maxWordLength; length >= _minWordLength; length--) {
      final lengthLessThan8 = length < 8 ? 1 : 0;
      final n = 1 << dictionarySizeBits[length];
      final offset = dictionaryOffsets[length];

      for (var i = 0; i < n; i++) {
        final j = n - 1 - i;
        final key = hash32(data, offset + length * j, 14);
        final index = (key << 1) + lengthLessThan8;

        if ((lengths[index] & 0x80) == 0) {
          final isFinal = (frozen[globalIndex >> 3] & (1 << (globalIndex & 7))) != 0;

          words[index] = j;
          lengths[index] = length + (isFinal ? 0x80 : 0);
        }

        globalIndex++;
      }
    }

    for (var i = 0; i < _numHashBuckets; i++) {
      lengths[i] &= 0x7F;
    }

    return EncoderDictionary._(data, words, lengths);
  }
}

/// `frozen_idx` of c/enc/dictionary_hash.c: a bit per word, in the order of
/// [EncoderDictionary._build], set when the word must stay in its bucket.
const _frozenIndex =
    'AAAIpCA4H78kBIBRRISRgQAAABwACAEBQAMBAAAAAAAEQAECgACEMQAAAAAAAAAAEQAAAAEAJJgAAAAAgAgAAIAAAAgAAEAAAAAAAAAAAAAIAAAAAQBAhQAgAACAAQAAAAAEBAQgEIIAgAgAAAAAAEAAQACgAJQ1AAAAAACAAIIAAAAIAAAAAAAwAAAAAAAAIAEggQAMAAEAAAAAAAAAEAAAABAgAAAAAAAAAAABAAAIAAACAAAAAAAgAAAAAkKAAAAQAAAAAEABBoAIAMAYIAAACASAgAKgAKAAQAAAAgAAAAAAAAAAACABAABAAAAAAAAAIABCAAIABAAIAAIAACEIAAAACACAogSAAAIhAKAACABAAKAAgQQAACAAACAAAgAAAAAAAIAAAAAAAEAKAAAAACBAAAAAAAAQABAQAABQAgAAAAAIAAAQAAgAAAAIQIAAAAAI0AAAAAAAAAAgAAAAAAAAIAAIAIAAAAABAAAAEAgBiAAAJABACQABIAgAQECDEOAgBAAEBaAAgwAEYAAAuMAAsc1gAAAAAAIAIAAAAAAAAAAAQAAAgAAACAAAAAABBAABAAAABAAAAAAAAAQAAEBFAAAIAkIgQAAAAAAAAQCAEQAAAAAAAAAAAAAMABAAAASAQAAAAAAAAAAA4AAIAACCEECAAkAAAACAAsBAAEEAAAAQAAAAIAQCAkwAAAAESDSDLEwAAAAAQAEQlAQAEApAAAIAAQCAQEQAAAAAAECQAAgAAgAAAAAAAANAAAAAAAGAAAAgQgAAACgAEgAAAAAAIQAAIAAAIACABECRjAAAAIAAAgAAFABQJgAAIAAgQAQEAAQAAACBBAAAkBEgghCEGIYAAEACBTIIwiEBRHUBCCChNgCCIgAAAECAAAACAAAAACABAAAAAw4AAAAAABAEAAAAAAAAAABgARgSAAGAGABAAAQAEIAAQAAAAEAACAAAAAAAQoAAAAAAAAAAAAAAAAAAAAAQAEACAAAAAAYACAgCAEAAAAAAgAICDEAAQAAIAIAgAAAKAAAgAIAgIQiIAGBAAAAAAABABBAECAAAABAAAgAAAYAAQBAAAAAAAAAAAAgAAAIAEAAEAAgAAAAAABQAAAAAAQAAAAAAAAAAAAAACIgAAAAAAAgAAAAAAAIAAABAAAABAAIAAAAAAAAAAACAAAAAAAQAAAAAQQAAAAAAAAAAAAAEAAAAAAAAAAAAAAACgAAAAAgCAACAABACAAAEACAAAAEEQEAABAABABAAIEQEBEEKABQlEgGUACCAAwgAQAAAAAAAAAQAEAGAAAAAgBAAAAAAAYAAAIBAgEAAggCkCAAAAUCAABIAApYACAAAQABRAAAQgAIIJCCBBJANAAADCAEAAgAAQAAFAAEiASACEICAgAAAAAIABBIIDCIgwAZA4CEAAIlIQAAYCICAABAAIICAhAgAABAAQAAABAAAEAAEgEAAAAEABEAgkIICgADAAEBSQAEggIACAFQAIAAsGEhQIBAAACwQYEABSIMAAAAQAAClAIECMTBAQAxAsEBUCIAUQNWIaAEpD1OqAAApAUBAAMFAQAgAgAAAQAhACAEQAAgAAAIBgBxUjWEAAEQAAIEIABAIIABAAAAAGAAAAMAACIAAAAAAAEAAAQAAAAAoAYBAAAQCIAAAAAAAAAAAAAAAAIAgCAAgAAAAEBEAAgQAACGAAgAAAACBAAIAAAAkACACAAAAAAAAIAAAAAAEAAAAAAAAAAQgQAAAAAAAACAAACCAAAAAAAAAAAAAAIAQAAAAAAAAAAEAiAAAGMCAAwAREgIAQgAEGAAJ0KcAkBRAAIJAAAIQiAhKIACoAEEgCAwBAwFAtAMAQAAIAAAgQQAEEAQQRCBAJCAYIQGAAAAIACBAUQABChMIAAAEBZAAAAiAAAAEAAAAAAAAAQAAAAgAAAAAAFABAAAhACBCBAIAASsCAAAEIBAAQAADIAACQEB0AEE0QAARQMBgCAoIAgQAEUAABAAABIAAAAkAAIICAMAAMIBAAGAAQAABECAAASAGgAIgAAwAADAgCAAAgAASAAAcGCkQBSAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAQAAABAAAAAAQAAAAAAIAAAAABCAAAAAEAAAAAAAAAgAAAAAAAAAAAAAAAAAIQAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
