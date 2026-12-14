/// Writes the sounds that have to exist as files.
///
/// The app synthesizes the bells it rings, so only two kinds of sound are
/// files:
///
/// - The closing-bell notification, which the operating system plays if
///   Jikido has been killed mid-sitting. A notification sound has to be a
///   platform resource, so it is written to `res/raw` for Android and to the
///   bundle root for iOS, and not to `assets/audio`, where nothing would
///   read it. It is always the default size: a customized bell cannot be
///   handed to the OS.
/// - The keep-alive loop, a Flutter asset the app plays itself.
///
/// Run from the `jikido/` directory after changing the bell model:
///
///     fvm dart run tool/synthesize_bells.dart
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:jikido/src/audio/bell_synth.dart';
import 'package:jikido/src/bell.dart';

const List<String> _notificationDirectories = <String>[
  'android/app/src/main/res/raw',
  'ios/Runner',
];

void main() {
  for (final bell in Bell.values) {
    final samples = closingRinging(
      bell.voiceAt(1.0),
      Random(20250809),
    ).render();
    for (final directory in _notificationDirectories) {
      _write('$directory/${bell.fileName}.wav', samples, sampleRate);
    }
  }
  _write('assets/audio/keepalive.wav', _keepalive(), _keepaliveRate);
}

const int _keepaliveRate = 8000;

/// Ten seconds of a 40 Hz tone at -84 dBFS: inaudible, but not digital
/// silence, which some platforms optimise away.
Float64List _keepalive() {
  const amplitude = 2.0 / 32767.0;
  return Float64List.fromList(<double>[
    for (var n = 0; n < _keepaliveRate * 10; n++)
      amplitude * sin(2 * pi * 40.0 * n / _keepaliveRate),
  ]);
}

void _write(String path, Float64List samples, int rate) {
  final file = File(path)..parent.createSync(recursive: true);
  final bytes = wavBytes(samples, rate: rate);
  file.writeAsBytesSync(bytes);
  stdout.writeln(
    '$path: ${(samples.length / rate).toStringAsFixed(1)} s, '
    '${(bytes.length / 1024).round()} KiB',
  );
}
