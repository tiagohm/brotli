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

  /// `BrotliEncoderCompressStream`, with each segment and its operation.
  Uint8List compressStream(List<(Uint8List, int)> segments, int quality, int windowBits) {
    const capacity = 1 << 16;
    final state = _create(nullptr, nullptr, nullptr);
    final arena = _Arena();
    final output = BytesBuilder();

    try {
      // BROTLI_PARAM_QUALITY and BROTLI_PARAM_LGWIN.
      _setParameter(state, 1, quality);
      _setParameter(state, 2, windowBits);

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

      return output.takeBytes();
    } finally {
      arena.free();
      _destroy(state);
    }
  }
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
