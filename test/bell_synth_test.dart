import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:jikido/src/audio/bell_synth.dart';

/// The synthesizer exists twice: here in Dart, for the bells the app rings,
/// and in `tool/synthesize_bells.py`, for the notification asset the OS plays
/// when the app is not running. Two implementations of one model drift apart
/// unless something holds them together, and these goldens are that.
///
/// They were produced by the Python reference and pasted in. Regenerate them
/// the same way if the model changes deliberately:
///
///     python3 -c "import sys; sys.path.insert(0, 'tool'); \
///       import synthesize_bells as sb; \
///       v = sb.Voice(name='inkin', dominant_hz=3245.0); \
///       s = sb.render_strike(v, sb.SAMPLE_RATE, contact=0.42); \
///       print([s[i] for i in (0, 1, 7, 64, 100, 1000, 5000, 12345, 20000, 31999)])"
///
/// The tolerance is there because `sin`, `cos` and `exp` are the platform's
/// and the two languages need not agree in the last bit. It is far tighter
/// than any change to the model could hide in.
void main() {
  const voice = BellVoice(dominantHz: 3245.0);
  const tolerance = 1e-9;

  test('a strike matches the Python reference sample for sample', () {
    final samples = renderStrike(voice, sampleRate, 0.42);

    const golden = <int, double>{
      0: -0.0,
      1: 0.002669625820427322,
      7: -0.00961666098268061,
      64: 0.4780904280598835,
      100: 0.05317517507272562,
      1000: 0.9036928095247722,
      5000: -0.9662513495089924,
      12345: 0.23599316758401656,
      20000: -0.6459955589892628,
      31999: -0.6616149428802998,
    };

    golden.forEach((index, expected) {
      expect(samples[index], closeTo(expected, tolerance),
          reason: 'sample $index');
    });
  });

  test('a damped sequence matches the Python reference', () {
    final strikes = <BellStrike>[
      const BellStrike(at: 0, gain: 1.0, contact: 0.11),
      const BellStrike(
          at: 0.5, gain: 0.95, dampAfter: 0.25, dampTau: 0.05, contact: 0.73),
    ];
    final samples = renderSequence(voice, strikes, tailSeconds: 0.6);

    expect(samples.length, 35200);

    const golden = <int, double>{
      0: 0.0,
      100: -0.3917584651503619,
      8000: 0.3154729328063092,
      16000: 0.19487681970879103,
      17000: 0.21691270293908343,
      20000: -0.2398020469525399,
      30000: 0.106925276393793,
      34000: -0.03322493000221108,
    };

    golden.forEach((index, expected) {
      expect(samples[index], closeTo(expected, tolerance),
          reason: 'sample $index');
    });
  });

  test('a strike stopped by the striker, clank and all, matches the Python '
      'reference', () {
    final strikes = <BellStrike>[
      const BellStrike(at: 0, gain: 1.0, contact: 0.11),
      const BellStrike(
        at: 0.5,
        gain: 1.0,
        dampAfter: 0.015,
        dampTau: 0.03,
        dampDetune: -0.006,
        clank: Clank(),
        contact: 0.73,
      ),
    ];
    final seconds = sequenceSeconds(voice, strikes);
    expect(seconds, closeTo(2.6217068523138316, tolerance));
    final samples =
        renderSequence(voice, strikes, tailSeconds: seconds - 0.5);

    expect(samples.length, 83894);

    const golden = <int, double>{
      100: -0.48400119453591445,
      16000: 0.24076215810732626,
      16300: 0.20665707740786488,
      16480: 0.06709497298335416,
      16500: -0.2949597221908097,
      16600: -0.7640848276745225,
      17000: -0.05725440399719882,
      17500: 0.04943056634018691,
      18000: 0.024607537108574887,
      20000: 0.013797554695877946,
      40000: 0.0023877956966331902,
      83893: -9.767160188731905e-10,
    };

    golden.forEach((index, expected) {
      expect(samples[index], closeTo(expected, tolerance),
          reason: 'sample $index');
    });
  });

  test('the derived quantities match the reference', () {
    expect(sequenceSeconds(voice, <BellStrike>[
      const BellStrike(at: 0, contact: 0.11),
      const BellStrike(
          at: 0.5, dampAfter: 0.25, dampTau: 0.05, contact: 0.73),
    ]), closeTo(3.288706852313832, tolerance));
    expect(strikeInterval(voice), closeTo(2.4, tolerance));
    expect(voice.dominantTau, closeTo(1.9912760214271032, tolerance));
  });

  test('the same contact gives the same strike, a different one does not', () {
    final a = renderStrike(voice, 2000, 0.42);
    final b = renderStrike(voice, 2000, 0.42);
    final c = renderStrike(voice, 2000, 0.43);

    expect(a, orderedEquals(b),
        reason: 'the synthesizer must be deterministic, or the goldens above '
            'and the Python reference mean nothing');
    expect(a, isNot(orderedEquals(c)),
        reason: 'a striker landing somewhere else must sound like it');
  });

  test('the damping stops the whole bell, not just the strike that damped it',
      () {
    // The first strike is loud and left ringing; the second is quiet and
    // damped. If damping were applied per strike rather than to the mix, the
    // first strike would ring on underneath and dominate the tail.
    final strikes = <BellStrike>[
      const BellStrike(at: 0, gain: 1.0, contact: 0.2),
      const BellStrike(
          at: 0.5, gain: 0.3, dampAfter: 0.02, dampTau: 0.05, contact: 0.6),
    ];
    final samples = renderSequence(voice, strikes, tailSeconds: 1.0,
        normalize: false);

    double rms(double from, double to) {
      var sum = 0.0;
      final a = (from * sampleRate).toInt();
      final b = (to * sampleRate).toInt();
      for (var n = a; n < b; n++) {
        sum += samples[n] * samples[n];
      }
      return sqrt(sum / (b - a));
    }

    final before = rms(0.3, 0.5);
    final after = rms(0.8, 1.0);
    // Damped per strike instead, the first strike would still be ringing here
    // at roughly 0.6 of its level — its decay time is two seconds. Damped as
    // a whole it is 35 dB down, the hum the last of it. The two outcomes are
    // nowhere near each other, so the threshold does not have to be delicate.
    expect(after, lessThan(before / 20),
        reason: 'a hand on the bowl silences the bell');
  });

  test('a bigger bell sounds lower and rings longer, in proportion', () {
    const small = BellVoice(dominantHz: 3245.0);
    final big = small.scaled(2.0);

    expect(big.dominantHz, closeTo(small.dominantHz / 2, 1e-12));
    expect(big.dominantTau, closeTo(small.dominantTau * 2, 1e-12),
        reason: 'constant Q is what ties pitch and ring together, so that '
            'size is one control rather than two');
  });

  test('the opening rings slower and longer than the closing', () {
    final random = Random(0);
    final opening = openingRinging(voice, random);
    final closing = closingRinging(voice, random);

    expect(opening.strikes[1].at, greaterThan(closing.strikes[1].at));
    expect(opening.voice.dominantTau, closeTo(2 * voice.dominantTau, 1e-12));
    expect(closing.voice, voice);
  });

  test('the closing ends under the striker, a little after the third strike',
      () {
    final closing = closingRinging(voice, Random(0),
        const ClosingShape(interval: 2, closeGap: 3, dampAfter: 0.5,
            dampTau: 0.1, clank: Clank(tau: 0.05)));

    expect(closing.strikes.map((s) => s.at), <double>[0, 2, 5]);
    // The hum is the last partial to die under the striker, its decay time
    // as much longer than the pitch partial's as its frequency is lower.
    expect(closing.seconds,
        closeTo(
            5 +
                0.5 +
                stopRamp +
                0.1 * partials[dominantIndex].ratio * 8 +
                const Room().seconds,
            1e-12));
  });

  test('warmth tilts the bell towards the hum', () {
    const measured = BellVoice(dominantHz: 3245.0, warmth: 0);
    final hum = partials.first;
    final pitch = partials[dominantIndex];

    expect(measured.levelOf(hum), hum.amplitude);
    expect(voice.levelOf(pitch), pitch.amplitude,
        reason: 'the pitch partial is the reference the tilt pivots on');
    expect(voice.levelOf(hum), greaterThan(measured.levelOf(hum)));
    expect(voice.levelOf(partials[2]), lessThan(measured.levelOf(partials[2])));
  });

  test('the WAV wrapper is a WAV', () {
    final bytes = wavBytes(renderStrike(voice, 1000, 0.1));

    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
    expect(String.fromCharCodes(bytes.sublist(36, 40)), 'data');
    expect(bytes.length, 44 + 1000 * 2);
  });
}
