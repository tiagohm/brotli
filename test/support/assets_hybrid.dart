// Runs on the Dart VM (spawned with `spawnHybridUri`), so that tests running
// in a browser can read the files in `test/assets`.

import 'dart:convert';
import 'dart:io';

import 'package:stream_channel/stream_channel.dart';

void hybridMain(StreamChannel<Object?> channel, Object? message) {
  final names = (message! as List<Object?>).cast<String>();

  channel.sink.add({
    for (final name in names)
      name: base64.encode(File('test/assets/$name').readAsBytesSync()),
  });

  channel.sink.close();
}
