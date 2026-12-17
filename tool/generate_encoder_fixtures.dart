// Generates the fixtures of `test/encoder_test.dart` in `test/assets/encoded`:
// the outputs of the reference C encoder, which the Dart one must match byte
// for byte. They are listed in `test/support/encoder_fixtures.dart`.
//
// It loads `libbrotlienc` through FFI. Git for Windows ships one, for
// instance; on Linux and macOS, it's in the `brotli` package of most
// distributions and of Homebrew.
//
// Usage:
//
//     dart run tool/generate_encoder_fixtures.dart path/to/libbrotlienc
//
// ignore_for_file: avoid_print

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import '../test/support/encoder_fixtures.dart';

const _processOperation = 0;
const _flushOperation = 1;
const _finishOperation = 2;
const _emitMetadataOperation = 3;

const _fontMode = 2;

const _modeParameter = 0;
const _qualityParameter = 1;
const _windowBitsParameter = 2;
const _sizeHintParameter = 5;

/// `BROTLI_SHARED_DICTIONARY_RAW`.
const _rawDictionary = 0;

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('Usage: dart run tool/generate_encoder_fixtures.dart path/to/libbrotlienc');
    exitCode = 64;
    return;
  }

  final c = _BrotliEncoderLibrary(DynamicLibrary.open(args.single));
  final out = Directory('test/assets/encoded')..createSync(recursive: true);

  void write(String name, Uint8List data) {
    File('${out.path}/$name').writeAsBytesSync(data);
    print('$name: ${data.length} bytes');
  }

  print('libbrotlienc ${c.version}');

  for (final MapEntry(key: name, value: configs) in oneShotFixtures.entries) {
    final input = File('test/assets/$name.txt').readAsBytesSync();

    for (final (quality, windowBits) in configs) {
      write('$name.q$quality.w$windowBits.br', c.compress(input, quality, windowBits));
    }
  }

  for (final MapEntry(key: name, value: configs) in fontFixtures.entries) {
    final input = File('test/assets/$name.txt').readAsBytesSync();

    for (final (quality, windowBits) in configs) {
      write('$name.font.q$quality.w$windowBits.br', c.compress(input, quality, windowBits, mode: _fontMode));
    }
  }

  // A run of zeros, long enough for several meta-blocks at quality 0.
  for (final quality in zerosQualities) {
    write('zeros.q$quality.w22.br', c.compress(Uint8List(zerosLength), quality, 22));
  }

  // alice.txt, flushed after each of `flushOffsets`, then finished.
  final alice = File('test/assets/alice.txt').readAsBytesSync();
  final cuts = [0, ...flushOffsets, alice.length];

  for (final quality in flushQualities) {
    write(
      'alice.flushed.q$quality.w16.br',
      c.compressStream(
        [
          for (var i = 0; i + 1 < cuts.length; i++)
            (
              Uint8List.sublistView(alice, cuts[i], cuts[i + 1]),
              i + 2 == cuts.length ? _finishOperation : _flushOperation,
            ),
        ],
        quality,
        16,
      ),
    );
  }

  // unicode.txt, with metadata blocks at `metadataBlocks` and at the end.
  final unicode = File('test/assets/unicode.txt').readAsBytesSync();

  for (final quality in metadataQualities) {
    final segments = <(Uint8List, int)>[];
    var start = 0;

    for (final (i, (offset, length)) in metadataBlocks.indexed) {
      segments
        ..add((Uint8List.sublistView(unicode, start, offset), _processOperation))
        ..add((Uint8List.fromList(metadataContent(i, length)), _emitMetadataOperation));
      start = offset;
    }

    segments
      ..add((Uint8List.sublistView(unicode, start), _processOperation))
      ..add((Uint8List.fromList(metadataContent(metadataBlocks.length, finalMetadataLength)), _emitMetadataOperation))
      ..add((Uint8List(0), _finishOperation));

    write('unicode.metadata.q$quality.w16.br', c.compressStream(segments, quality, 16));
  }

  // Inputs compressed with a raw dictionary.
  final assets = <String, Uint8List>{};

  Uint8List asset(String name) => assets[name] ??= File('test/assets/$name.txt').readAsBytesSync();

  Uint8List dictionaryOf((String, int, int?) dictionary) {
    final (name, start, end) = dictionary;
    return Uint8List.sublistView(asset(name), start, end);
  }

  for (final MapEntry(key: name, value: fixture) in dictionaryFixtures.entries) {
    final input = asset(fixture.input);
    final dictionary = dictionaryOf(fixture.dictionary);

    for (final (quality, windowBits) in fixture.configs) {
      write(
        '$name.q$quality.w$windowBits.br',
        c.compressStream(
          [(input, _finishOperation)],
          quality,
          windowBits,
          mode: fixture.font ? _fontMode : 0,
          sizeHint: input.length,
          dictionary: dictionary,
          oneShot: true,
        ),
      );
    }
  }

  final aliceDictionary = dictionaryOf(dictionaryFixtures['alice.dict_alice']!.dictionary);

  for (final quality in dictionaryFlushQualities) {
    write(
      'alice.dict_alice.flushed.q$quality.w16.br',
      c.compressStream(
        [
          for (var i = 0; i + 1 < cuts.length; i++)
            (
              Uint8List.sublistView(alice, cuts[i], cuts[i + 1]),
              i + 2 == cuts.length ? _finishOperation : _flushOperation,
            ),
        ],
        quality,
        16,
        dictionary: aliceDictionary,
      ),
    );
  }
}

final class _BrotliEncoderLibrary {
  _BrotliEncoderLibrary(DynamicLibrary library)
    : _version = library.lookupFunction<Uint32 Function(), int Function()>('BrotliEncoderVersion'),
      _compress = library
          .lookupFunction<
            Int32 Function(Int32, Int32, Int32, IntPtr, Pointer<Uint8>, Pointer<IntPtr>, Pointer<Uint8>),
            int Function(int, int, int, int, Pointer<Uint8>, Pointer<IntPtr>, Pointer<Uint8>)
          >('BrotliEncoderCompress'),
      _create = library
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
          >('BrotliEncoderCreateInstance'),
      _destroy = library.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
        'BrotliEncoderDestroyInstance',
      ),
      _setParameter = library
          .lookupFunction<Int32 Function(Pointer<Void>, Int32, Uint32), int Function(Pointer<Void>, int, int)>(
            'BrotliEncoderSetParameter',
          ),
      _compressStream = library
          .lookupFunction<
            Int32 Function(
              Pointer<Void>,
              Int32,
              Pointer<IntPtr>,
              Pointer<Pointer<Uint8>>,
              Pointer<IntPtr>,
              Pointer<Pointer<Uint8>>,
              Pointer<IntPtr>,
            ),
            int Function(
              Pointer<Void>,
              int,
              Pointer<IntPtr>,
              Pointer<Pointer<Uint8>>,
              Pointer<IntPtr>,
              Pointer<Pointer<Uint8>>,
              Pointer<IntPtr>,
            )
          >('BrotliEncoderCompressStream'),
      _hasMoreOutput = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'BrotliEncoderHasMoreOutput',
      ),
      _isFinished = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'BrotliEncoderIsFinished',
      ),
      _prepareDictionary = library
          .lookupFunction<
            Pointer<Void> Function(Int32, IntPtr, Pointer<Uint8>, Int32, Pointer<Void>, Pointer<Void>, Pointer<Void>),
            Pointer<Void> Function(int, int, Pointer<Uint8>, int, Pointer<Void>, Pointer<Void>, Pointer<Void>)
          >('BrotliEncoderPrepareDictionary'),
      _destroyPreparedDictionary = library.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
        'BrotliEncoderDestroyPreparedDictionary',
      ),
      _attachPreparedDictionary = library
          .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
            'BrotliEncoderAttachPreparedDictionary',
          );

  final int Function() _version;
  final int Function(int, int, int, int, Pointer<Uint8>, Pointer<IntPtr>, Pointer<Uint8>) _compress;
  final Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>) _create;
  final void Function(Pointer<Void>) _destroy;
  final int Function(Pointer<Void>, int, int) _setParameter;
  final int Function(
    Pointer<Void>,
    int,
    Pointer<IntPtr>,
    Pointer<Pointer<Uint8>>,
    Pointer<IntPtr>,
    Pointer<Pointer<Uint8>>,
    Pointer<IntPtr>,
  )
  _compressStream;
  final int Function(Pointer<Void>) _hasMoreOutput;
  final int Function(Pointer<Void>) _isFinished;
  final Pointer<Void> Function(int, int, Pointer<Uint8>, int, Pointer<Void>, Pointer<Void>, Pointer<Void>)
  _prepareDictionary;
  final void Function(Pointer<Void>) _destroyPreparedDictionary;
  final int Function(Pointer<Void>, Pointer<Void>) _attachPreparedDictionary;

  String get version {
    final v = _version();
    return '${v >> 24}.${(v >> 12) & 0xFFF}.${v & 0xFFF}';
  }

  /// `BrotliEncoderCompress`.
  Uint8List compress(Uint8List input, int quality, int windowBits, {int mode = 0}) {
    final capacity = input.length * 2 + 1024;
    final arena = _Arena();

    try {
      final inputPointer = arena.copy(input);
      final outputPointer = arena<Uint8>(capacity);
      final size = arena<IntPtr>(1)..value = capacity;

      if (_compress(quality, windowBits, mode, input.length, inputPointer, size, outputPointer) == 0) {
        throw StateError('BrotliEncoderCompress failed');
      }

      return Uint8List.fromList(outputPointer.asTypedList(size.value));
    } finally {
      arena.free();
    }
  }

  /// `BrotliEncoderCompressStream`, with each segment and its operation, in
  /// [mode] (`BROTLI_PARAM_MODE`), and with the [sizeHint]
  /// (`BROTLI_PARAM_SIZE_HINT`) if not 0.
  ///
  /// A raw [dictionary], if given, is prepared and attached. With [oneShot],
  /// the output is checked as `BrotliEncoderCompress` would check it (which
  /// takes no dictionary).
  Uint8List compressStream(
    List<(Uint8List, int)> segments,
    int quality,
    int windowBits, {
    int mode = 0,
    int sizeHint = 0,
    Uint8List? dictionary,
    bool oneShot = false,
  }) {
    const capacity = 1 << 16;
    final state = _create(nullptr, nullptr, nullptr);
    final arena = _Arena();
    final output = BytesBuilder();
    var prepared = nullptr.cast<Void>();

    try {
      _setParameter(state, _qualityParameter, quality);
      _setParameter(state, _windowBitsParameter, windowBits);

      if (oneShot || mode != 0) {
        // As `BrotliEncoderCompress`, which sets the mode.
        _setParameter(state, _modeParameter, mode);
      }

      if (sizeHint != 0) {
        _setParameter(state, _sizeHintParameter, sizeHint);
      }

      if (dictionary != null) {
        // The prepared dictionary refers to the data, which must outlive it.
        prepared = _prepareDictionary(
          _rawDictionary,
          dictionary.length,
          arena.copy(dictionary),
          11,
          nullptr,
          nullptr,
          nullptr,
        );

        if (prepared == nullptr || _attachPreparedDictionary(state, prepared) == 0) {
          throw StateError('Attaching the dictionary failed');
        }
      }

      final outputBuffer = arena<Uint8>(capacity);
      final availableIn = arena<IntPtr>(1);
      final nextIn = arena<Pointer<Uint8>>(1);
      final availableOut = arena<IntPtr>(1);
      final nextOut = arena<Pointer<Uint8>>(1);

      for (final (data, operation) in segments) {
        availableIn.value = data.length;
        nextIn.value = arena.copy(data);

        // `BROTLI_OPERATION_EMIT_METADATA` takes all the metadata at once.
        do {
          availableOut.value = capacity;
          nextOut.value = outputBuffer;

          if (_compressStream(state, operation, availableIn, nextIn, availableOut, nextOut, nullptr) == 0) {
            throw StateError('BrotliEncoderCompressStream failed');
          }

          output.add(outputBuffer.asTypedList(capacity - availableOut.value));
        } while (availableIn.value != 0 || _hasMoreOutput(state) != 0);
      }

      final result = output.takeBytes();

      if (oneShot) {
        final inputLength = segments.fold(0, (length, segment) => length + segment.$1.length);

        // `BrotliEncoderCompress` would store the input instead, or have
        // handled an empty one: not worth a fixture.
        if (_isFinished(state) == 0 || inputLength == 0 || result.length > _maxCompressedSize(inputLength)) {
          throw StateError('Not the output of BrotliEncoderCompress');
        }
      }

      return result;
    } finally {
      _destroy(state);

      if (prepared != nullptr) {
        _destroyPreparedDictionary(prepared);
      }

      arena.free();
    }
  }

  /// `BrotliEncoderMaxCompressedSize`.
  static int _maxCompressedSize(int inputSize) => inputSize + 2 + 4 * (inputSize >> 14) + 3 + 1;
}

/// Memory from the C allocator, freed at once.
final class _Arena {
  static final _library = DynamicLibrary.open(
    Platform.isWindows
        ? 'msvcrt.dll'
        : Platform.isMacOS
        ? '/usr/lib/libSystem.dylib'
        : 'libc.so.6',
  );
  static final _malloc = _library.lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');
  static final _free = _library.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');

  final _pointers = <Pointer<Void>>[];

  Pointer<T> call<T extends NativeType>(int bytes) {
    final pointer = _malloc(bytes < 8 ? 8 : bytes);
    _pointers.add(pointer);
    return pointer.cast<T>();
  }

  Pointer<Uint8> copy(Uint8List data) {
    final pointer = call<Uint8>(data.length + 1);
    pointer.asTypedList(data.length).setAll(0, data);
    return pointer;
  }

  void free() {
    _pointers.forEach(_free);
    _pointers.clear();
  }
}
