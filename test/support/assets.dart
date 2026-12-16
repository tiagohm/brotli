import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

/// Loads the files named [names] from `test/assets`.
///
/// Files are read by a hybrid isolate running on the Dart VM, so this works on
/// every test platform, including browsers.
Future<Map<String, Uint8List>> loadAssets(Iterable<String> names) async {
  final channel = spawnHybridUri(
    '/test/support/assets_hybrid.dart',
    message: names.toList(),
  );
  final response = (await channel.stream.first)! as Map<Object?, Object?>;

  return {
    for (final MapEntry(:key, :value) in response.entries)
      key! as String: base64.decode(value! as String),
  };
}
