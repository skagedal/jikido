import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jikido/src/cli/cli.dart';
import 'package:jikido/src/cli/speaker.dart';

class _FakeSpeaker implements Speaker {
  final List<Uint8List> played = <Uint8List>[];
  bool closed = false;

  @override
  Future<Playback> play(Uint8List wav) async {
    played.add(wav);
    return Playback(Future<void>.value());
  }

  @override
  Future<void> stopAll() async {}

  @override
  Future<void> close() async => closed = true;
}

void main() {
  group('parseDuration', () {
    test('a bare number is minutes', () {
      expect(parseDuration('20'), const Duration(minutes: 20));
    });

    test('takes hours, minutes and seconds in any combination', () {
      expect(parseDuration('90s'), const Duration(seconds: 90));
      expect(parseDuration('1h30m'), const Duration(hours: 1, minutes: 30));
      expect(parseDuration('2m15s'), const Duration(minutes: 2, seconds: 15));
      expect(parseDuration('0'), Duration.zero);
    });

    test('refuses what is not a duration', () {
      expect(() => parseDuration(''), throwsFormatException);
      expect(() => parseDuration('15 minutes'), throwsFormatException);
      expect(() => parseDuration('m'), throwsA(anything));
    });
  });

  group('play', () {
    late _FakeSpeaker speaker;
    late StringBuffer out;

    setUp(() {
      speaker = _FakeSpeaker();
      out = StringBuffer();
    });

    Future<int> run(List<String> arguments) =>
        runCli(arguments, speaker: () async => speaker, out: out);

    test('plays the closing with the shape it was given', () async {
      final code = await run(<String>[
        'play', 'closing', '--seed', '1', '--interval', '3',
        '--close-gap', '2', '--damp-after', '0.4',
      ]);

      expect(code, 0);
      expect(speaker.played, hasLength(1));
      expect(speaker.closed, isTrue);
      final lines = out.toString().split('\n');
      expect(lines.where((l) => l.contains('strike')).map((l) => l.trim()),
          <String>[
            '0.00 s  strike, gain 1.00',
            '3.00 s  strike, gain 0.95',
            '5.00 s  strike, gain 1.00',
          ]);
      expect(out.toString(), contains('5.40 s  stopped'));
    });

    test('the same seed gives the same sound', () async {
      await run(<String>['play', 'opening', '--seed', '5', '--strikes', '2']);
      await run(<String>['play', 'opening', '--seed', '5', '--strikes', '2']);

      expect(speaker.played[0], orderedEquals(speaker.played[1]));
    });

    test('writes a WAV without playing it', () async {
      final directory = await Directory.systemTemp.createTemp('jikido-test');
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/strike.wav';

      final code = await run(<String>['strike', '--no-play', '-o', path]);

      expect(code, 0);
      expect(speaker.played, isEmpty);
      final bytes = await File(path).readAsBytes();
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    });

    test('a bad number is a usage error, not a crash', () async {
      expect(await run(<String>['play', 'closing', '--damp-tau', 'soon']), 64);
      expect(speaker.played, isEmpty);
    });
  });
}
