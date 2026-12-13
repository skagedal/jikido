/// Jikido in a terminal: the same bells and the same sitting as the app, run
/// on the computer, so that the sound can be iterated on without a phone.
///
/// Plain Dart — no Flutter — so it runs with `fvm dart run bin/jikido.dart`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:args/command_runner.dart';

import '../audio/bell_synth.dart';
import '../bell.dart';
import '../countdown_format.dart';
import '../session.dart';
import 'speaker.dart';

typedef SpeakerFactory = Future<Speaker> Function();

/// Runs the command line in [arguments] and returns the exit code.
Future<int> runCli(
  List<String> arguments, {
  SpeakerFactory? speaker,
  StringSink? out,
}) async {
  final sink = out ?? stdout;
  final open = speaker ?? ProcessSpeaker.open;
  final runner = CommandRunner<int>(
    'jikido',
    'A Zen meditation timer, in the terminal.',
  )
    ..addCommand(SitCommand(open, sink))
    ..addCommand(PlayCommand(open, sink))
    ..addCommand(StrikeCommand(open, sink))
    ..addCommand(BellCommand(open, sink));
  try {
    return await runner.run(arguments) ?? 0;
  } on UsageException catch (error) {
    stderr.writeln(error);
    return 64;
  }
}

/// Parses `15`, `15m`, `90s`, `1h` or `1h30m`. A bare number is minutes.
Duration parseDuration(String text) {
  final trimmed = text.trim();
  final bare = int.tryParse(trimmed);
  if (bare != null) {
    return Duration(minutes: bare);
  }
  final pattern = RegExp(r'^(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?$');
  final match = pattern.firstMatch(trimmed);
  if (trimmed.isEmpty || match == null) {
    throw FormatException('Not a duration: "$text". Try 15m, 90s or 1h30m.');
  }
  int part(int group) => int.parse(match.group(group) ?? '0');
  return Duration(hours: part(1), minutes: part(2), seconds: part(3));
}

/// What every command that rings a bell has in common: which bell, how big,
/// and the seed that decides where the striker lands.
abstract class _BellCommand extends Command<int> {
  _BellCommand(this.openSpeaker, this.out) {
    argParser
      ..addOption('bell',
          abbr: 'b',
          allowed: Bell.values.map((bell) => bell.name),
          defaultsTo: Bell.inkin.name,
          help: 'Which bell.')
      ..addOption('size',
          abbr: 's',
          defaultsTo: '1.0',
          help: 'Bell size: 1.0 as it comes, smaller below, larger above. '
              'The app offers 0.6 to 2.0.')
      ..addOption('warmth',
          defaultsTo: '$defaultWarmth',
          help: 'Tilts the bell towards its low partials, as a softer striker '
              'would. 0 is the bell as measured.')
      ..addOption('room',
          defaultsTo: '$defaultRoomLevel',
          help: 'How loud the room is against the bell. 0 for the bell dry.')
      ..addOption('room-size',
          defaultsTo: '$defaultRoomSize',
          help: 'From 0 to 1: how long the room rings on.')
      ..addOption('seed',
          help: 'Seed for where the striker lands. Printed when not given, '
              'so that a sound worth keeping can be heard again.');
  }

  final SpeakerFactory openSpeaker;
  final StringSink out;

  Bell get bell => Bell.fromName(argResults!.option('bell'));

  double get size {
    final value = number('size')!;
    if (value <= 0) {
      usageException('--size must be positive.');
    }
    return value;
  }

  BellVoice get voice => bell.voiceAt(size).warmed(number('warmth')!);

  Room get room => Room(level: number('room')!, size: number('room-size')!);

  late final int seed = integer('seed') ?? Random().nextInt(1 << 31);

  double? number(String name) {
    final text = argResults!.option(name);
    if (text == null) {
      return null;
    }
    final value = double.tryParse(text);
    if (value == null) {
      usageException('--$name wants a number, not "$text".');
    }
    return value;
  }

  int? integer(String name) {
    final text = argResults!.option(name);
    if (text == null) {
      return null;
    }
    final value = int.tryParse(text);
    if (value == null) {
      usageException('--$name wants a whole number, not "$text".');
    }
    return value;
  }

  Duration duration(String name) {
    try {
      return parseDuration(argResults!.option(name)!);
    } on FormatException catch (error) {
      usageException('--$name: ${error.message}');
    }
  }
}

/// Renders one ringing and plays it, writes it, or both.
abstract class _RingCommand extends _BellCommand {
  _RingCommand(super.openSpeaker, super.out) {
    argParser
      ..addOption('output',
          abbr: 'o', valueHelp: 'file.wav', help: 'Also write a WAV file.')
      ..addFlag('play', defaultsTo: true, help: 'Play it.');
  }

  Ringing ringing(BellVoice voice, Random random);

  @override
  Future<int> run() async {
    final ringing = this.ringing(voice, Random(seed)).inRoom(room);
    out.writeln(describeRinging(name, bell, size, seed, ringing));
    final wav = wavBytes(ringing.render());

    final output = argResults!.option('output');
    if (output != null) {
      await File(output).writeAsBytes(wav);
      out.writeln('Wrote $output');
    }
    if (argResults!.flag('play')) {
      final speaker = await openSpeaker();
      final interrupt = ProcessSignal.sigint.watch().listen((_) {
        unawaited(speaker.stopAll());
      });
      try {
        await (await speaker.play(wav)).finished;
      } finally {
        await interrupt.cancel();
        await speaker.close();
      }
    }
    return 0;
  }
}

/// A plain account of what is about to ring, for comparing one try with the
/// next.
String describeRinging(
  String name,
  Bell bell,
  double size,
  int seed,
  Ringing ringing,
) {
  String s(double seconds) => '${seconds.toStringAsFixed(2)} s';
  final voice = ringing.voice;
  final lines = <String>[
    '$name: ${bell.name} at size $size, '
        '${voice.dominantHz.toStringAsFixed(0)} Hz, '
        'decay ${s(voice.dominantTau)} (sustain ${voice.sustain}), '
        'warmth ${voice.warmth}, room ${ringing.room.level} '
        '(${s(ringing.room.seconds)}), seed $seed',
  ];
  for (final strike in ringing.strikes) {
    lines.add('  ${s(strike.at).padLeft(8)}  strike, '
        'gain ${strike.gain.toStringAsFixed(2)}');
    final dampAfter = strike.dampAfter;
    if (dampAfter != null) {
      final clank = strike.clank;
      lines.add('  ${s(strike.at + dampAfter).padLeft(8)}  stopped, '
          'tau ${s(strike.dampTau)}'
          '${clank == null ? '' : ', clank ${clank.level} at '
              '${clank.hz.toStringAsFixed(0)} Hz, tau ${s(clank.tau)}'}');
    }
  }
  lines.add('  ${s(ringing.seconds).padLeft(8)}  silent');
  return lines.join('\n');
}

class PlayCommand extends Command<int> {
  PlayCommand(SpeakerFactory openSpeaker, StringSink out) {
    addSubcommand(PlayOpeningCommand(openSpeaker, out));
    addSubcommand(PlayClosingCommand(openSpeaker, out));
  }

  @override
  String get name => 'play';

  @override
  String get description =>
      'Ring the opening or the closing bell right away, with its shape '
      'adjustable.';
}

class PlayOpeningCommand extends _RingCommand {
  PlayOpeningCommand(super.openSpeaker, super.out) {
    argParser
      ..addOption('strikes', defaultsTo: '3', help: 'How many strikes.')
      ..addOption('interval',
          valueHelp: 'seconds',
          help: 'Seconds between strikes. Defaults to the bell\'s own pace, '
              'which is slower for a larger bell.')
      ..addOption('sustain',
          defaultsTo: '$openingSustain',
          help: 'How many times longer than the measured bell it rings.');
  }

  @override
  String get name => 'opening';

  @override
  String get description => 'Strikes ringing out. Opens a sitting.';

  @override
  Ringing ringing(BellVoice voice, Random random) {
    final strikes = integer('strikes')!;
    if (strikes < 1) {
      usageException('--strikes must be at least 1.');
    }
    return openingRinging(
      voice,
      random,
      OpeningShape(
        strikes: strikes,
        interval: number('interval'),
        sustain: number('sustain')!,
      ),
    );
  }
}

class PlayClosingCommand extends _RingCommand {
  PlayClosingCommand(super.openSpeaker, super.out) {
    argParser
      ..addOption('interval',
          valueHelp: 'seconds',
          help: 'Seconds between the first two strikes. Defaults to the '
              'bell\'s own pace.')
      ..addOption('close-gap',
          valueHelp: 'seconds',
          help: 'Seconds from the second strike to the stopped one. Defaults '
              'to --interval.')
      ..addOption('close-gain',
          defaultsTo: '1.0', help: 'How hard the stopped strike is struck.')
      ..addOption('damp-after',
          valueHelp: 'seconds',
          defaultsTo: '$stopAfter',
          help: 'How long the stopped strike rings before the striker comes '
              'to rest on the bell.')
      ..addOption('damp-tau',
          valueHelp: 'seconds',
          defaultsTo: '$stopTau',
          help: 'How fast the bell dies under the striker. 8× this is '
              'silence.')
      ..addOption('damp-detune',
          defaultsTo: '$stopDetune',
          help: 'How far the bell\'s pitch moves as the striker loads it, as '
              'a fraction: -0.006 is about ten cents flat.')
      ..addOption('clank',
          defaultsTo: '$defaultClankLevel',
          help: 'Level of the metallic clank as the striker comes to rest, '
              'against a strike of the bell. 0 for none.')
      ..addOption('clank-tau',
          valueHelp: 'seconds',
          defaultsTo: '$defaultClankTau',
          help: 'How long the clank lasts. 8× this is silence.')
      ..addOption('clank-hz',
          defaultsTo: defaultClankHz.toStringAsFixed(0),
          help: 'Pitch of the striker\'s lowest mode.')
      ..addOption('sustain',
          defaultsTo: '1.0',
          help: 'How many times longer than the measured bell it rings.');
  }

  @override
  String get name => 'closing';

  @override
  String get description =>
      'Strike, strike, and a strike on which the striker stays on the bell. '
      'Closes a sitting.';

  @override
  Ringing ringing(BellVoice voice, Random random) => closingRinging(
        voice,
        random,
        ClosingShape(
          interval: number('interval'),
          closeGap: number('close-gap'),
          closeGain: number('close-gain')!,
          dampAfter: number('damp-after')!,
          dampTau: number('damp-tau')!,
          dampDetune: number('damp-detune')!,
          clank: number('clank')! == 0
              ? null
              : Clank(
                  level: number('clank')!,
                  tau: number('clank-tau')!,
                  hz: number('clank-hz')!,
                ),
          sustain: number('sustain')!,
        ),
      );
}

class StrikeCommand extends _RingCommand {
  StrikeCommand(super.openSpeaker, super.out);

  @override
  String get name => 'strike';

  @override
  String get description => 'Strike the bell once.';

  @override
  Ringing ringing(BellVoice voice, Random random) =>
      singleRinging(voice, random);
}

/// Puts the terminal into single-key mode for as long as [body] runs, and
/// feeds it every key pressed.
Future<T> _withKeys<T>(
  Future<T> Function(Stream<String> keys) body,
) async {
  final bool echo;
  final bool line;
  try {
    echo = stdin.echoMode;
    line = stdin.lineMode;
    stdin
      ..echoMode = false
      ..lineMode = false;
  } on StdinException {
    // Not a terminal that can be put into single-key mode: run without keys.
    return body(const Stream<String>.empty());
  }
  try {
    return await body(stdin
        .expand((bytes) => bytes)
        .map(String.fromCharCode)
        .asBroadcastStream());
  } finally {
    stdin
      ..lineMode = line
      ..echoMode = echo;
  }
}

/// The free-play bell: strike it as often as you like.
class BellCommand extends _BellCommand {
  BellCommand(super.openSpeaker, super.out);

  @override
  String get name => 'bell';

  @override
  String get description => 'The free-play bell: space strikes, d lays the '
      'striker on it, q leaves.';

  @override
  Future<int> run() async {
    final voice = this.voice;
    final random = Random(seed);
    final speaker = await openSpeaker();
    out.writeln('${bell.label} at size $size. '
        'space: strike · d: damp · q: quit');
    final done = Completer<void>();
    final interrupt =
        ProcessSignal.sigint.watch().listen((_) => done.complete());
    try {
      await _withKeys((keys) async {
        final listening = keys.listen((key) {
          switch (key) {
            case ' ':
              unawaited(speaker.play(wavBytes(
                  singleRinging(voice, random).inRoom(room).render())));
            case 'd':
              unawaited(speaker.stopAll());
            case 'q':
              if (!done.isCompleted) {
                done.complete();
              }
          }
        });
        await done.future;
        await listening.cancel();
      });
    } finally {
      await interrupt.cancel();
      await speaker.close();
    }
    return 0;
  }
}

/// A sitting, from pressing Sit to the closing bell, timed by
/// [MeditationSession] as in the app.
class SitCommand extends _BellCommand {
  SitCommand(super.openSpeaker, super.out) {
    argParser
      ..addOption('duration',
          abbr: 'd',
          defaultsTo: '15m',
          help: 'Length of the sitting, from the opening bell to the '
              'closing one: 15m, 90s, 1h30m.')
      ..addOption('prepare',
          abbr: 'p',
          defaultsTo: '1m',
          help: 'Silence before the opening bell, for settling. 0 for none.');
  }

  @override
  String get name => 'sit';

  @override
  String get description =>
      'Sit: settle, the opening bell, silence, the closing bell. '
      'Space pauses, q ends early.';

  @override
  Future<int> run() async {
    final duration = this.duration('duration');
    final prepare = this.duration('prepare');
    final voice = this.voice;
    final random = Random(seed);
    // Rendered before the clock starts, so that each bell is on time.
    final opening =
        wavBytes(openingRinging(voice, random).inRoom(room).render());
    final closing =
        wavBytes(closingRinging(voice, random).inRoom(room).render());
    final speaker = await openSpeaker();

    var session = MeditationSession(
      beganAt: DateTime.now(),
      duration: duration,
      bell: bell,
      bellSize: size,
      prepare: prepare,
    );
    DateTime? pausedAt;
    var openingStruck = false;
    var closingStruck = false;
    final done = Completer<bool>();

    void finish(bool completed) {
      if (!done.isCompleted) {
        done.complete(completed);
      }
    }

    String status(DateTime now) {
      final paused = pausedAt != null ? '  (paused)' : '';
      return switch (session.phaseAt(pausedAt ?? now)) {
        SessionPhase.preparing => 'Settling. The bell in '
            '${formatRemaining(session.prepareRemainingAt(pausedAt ?? now))}$paused',
        SessionPhase.opening || SessionPhase.sitting =>
          '${formatRemaining(session.remainingAt(pausedAt ?? now))}$paused',
        SessionPhase.closing => 'The closing bell.',
        SessionPhase.complete => 'Done.',
      };
    }

    void tick() {
      final now = DateTime.now();
      if (pausedAt == null) {
        if (!openingStruck && session.openingBellIsDueAt(now)) {
          openingStruck = true;
          unawaited(speaker.play(opening));
        }
        if (!closingStruck && session.closingBellIsDueAt(now)) {
          closingStruck = true;
          unawaited(speaker.stopAll().then((_) => speaker.play(closing)));
        }
      }
      out.write('\r\x1B[K${status(now)}');
      if (session.phaseAt(now) == SessionPhase.complete) {
        finish(true);
      }
    }

    void togglePause() {
      final now = DateTime.now();
      final held = pausedAt;
      if (held != null) {
        session = session.delayedBy(now.difference(held));
        pausedAt = null;
      } else if (!session.closingBellIsDueAt(now)) {
        pausedAt = now;
        // As in the app: a bell ringing on into a pause would be the sitting
        // carrying on without you.
        unawaited(speaker.stopAll());
      }
      tick();
    }

    out.writeln('${bell.label} at size $size, '
        '${formatRemaining(duration)} after ${formatRemaining(prepare)} '
        'settling. space: pause · q: end');
    final interrupt =
        ProcessSignal.sigint.watch().listen((_) => finish(false));
    final ticker =
        Timer.periodic(const Duration(milliseconds: 200), (_) => tick());
    tick();
    try {
      final completed = await _withKeys((keys) async {
        final listening = keys.listen((key) {
          switch (key) {
            case ' ' || 'p':
              togglePause();
            case 'q':
              finish(false);
          }
        });
        final completed = await done.future;
        await listening.cancel();
        return completed;
      });
      out.writeln(completed ? '' : '\nEnded early.');
      return 0;
    } finally {
      ticker.cancel();
      await interrupt.cancel();
      await speaker.close();
    }
  }
}
