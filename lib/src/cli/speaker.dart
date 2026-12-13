import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Plays WAV bytes through whatever command-line player the machine has.
///
/// Several can play at once, so that strikes overlap as on a real bell.
abstract class Speaker {
  /// Starts playing [wav], and returns once playback has started.
  Future<Playback> play(Uint8List wav);

  /// Stops everything that is playing.
  Future<void> stopAll();

  /// Stops everything and cleans up.
  Future<void> close();
}

/// A sound that has started playing.
class Playback {
  const Playback(this.finished);

  /// Completes when the sound has finished or been stopped.
  final Future<void> finished;
}

/// A [Speaker] that runs `afplay` on macOS, or the first of `paplay`, `aplay`
/// and `ffplay` found elsewhere, on a temporary file per sound.
class ProcessSpeaker implements Speaker {
  ProcessSpeaker._(this._command, this._arguments, this._directory);

  final String _command;
  final List<String> _arguments;
  final Directory _directory;
  final Set<Process> _playing = <Process>{};
  int _count = 0;

  static Future<ProcessSpeaker> open() async {
    final player = await _findPlayer();
    final directory = await Directory.systemTemp.createTemp('jikido');
    return ProcessSpeaker._(player.$1, player.$2, directory);
  }

  static Future<(String, List<String>)> _findPlayer() async {
    final candidates = <(String, List<String>)>[
      ('afplay', <String>[]),
      ('paplay', <String>[]),
      ('aplay', <String>['-q']),
      ('ffplay', <String>['-nodisp', '-autoexit', '-loglevel', 'quiet']),
    ];
    for (final candidate in candidates) {
      final found = await Process.run('which', <String>[candidate.$1]);
      if (found.exitCode == 0) {
        return candidate;
      }
    }
    throw StateError(
        'No audio player found: install one of afplay, paplay, aplay or '
        'ffplay, or use --output to write a WAV file instead.');
  }

  @override
  Future<Playback> play(Uint8List wav) async {
    final file = File('${_directory.path}/bell-${_count++}.wav');
    await file.writeAsBytes(wav);
    final process =
        await Process.start(_command, <String>[..._arguments, file.path]);
    _playing.add(process);
    return Playback(process.exitCode.then((_) {
      _playing.remove(process);
      if (file.existsSync()) {
        file.deleteSync();
      }
    }));
  }

  @override
  Future<void> stopAll() async {
    final playing = _playing.toList();
    for (final process in playing) {
      process.kill();
    }
    await Future.wait(playing.map((process) => process.exitCode));
  }

  @override
  Future<void> close() async {
    await stopAll();
    if (_directory.existsSync()) {
      await _directory.delete(recursive: true);
    }
  }
}
