/// The bell, synthesized.
///
/// This is a port of `tool/synthesize_bells.py`, which is the reference
/// implementation and carries the full account of where the numbers come
/// from. The short version: a struck bowl bell is a sum of exponentially
/// decaying inharmonic partials, and the values in [partials] and
/// [dominantQ] are measured from recordings of real inkin and rin bells.
///
/// The app synthesizes on the device rather than playing a bundled recording
/// so that every strike can differ a little from the last. Three strikes of
/// the same sample in a row is the one thing that gives a synthetic bell
/// away, and the fix is not noise: it is that a real striker never lands in
/// quite the same place twice. [BellStrike.contact] is that place, and
/// everything else about a strike's character follows from it.
///
/// Nothing in here touches a plugin, so it all runs under `flutter test`.
library;

import 'dart:math';
import 'dart:typed_data';

/// One partial of the bell, as a pair of modes.
class Partial {
  const Partial({
    required this.ratio,
    required this.amplitude,
    required this.decay,
    required this.beatHz,
  });

  /// Frequency as a multiple of the hum mode.
  final double ratio;

  /// Level relative to the partial that carries the pitch.
  final double amplitude;

  /// Decay time as a fraction of the pitch partial's.
  final double decay;

  /// Hz between the two modes of the pair, whose interference is the warble.
  final double beatHz;
}

/// Measured from a traditional inkin, a flattop inkin, a portable inkin and
/// two rin bowls, which agree to within a couple of percent.
///
/// The partial at 2.70 is the one heard as the bell's pitch, and it is more
/// than ten times the hum. That is the whole shape of an inkin: modelling the
/// hum as the loudest partial gives something far darker than any real one.
const List<Partial> partials = <Partial>[
  Partial(ratio: 1.000, amplitude: 0.08, decay: 1.00, beatHz: 1.7),
  Partial(ratio: 2.700, amplitude: 1.00, decay: 1.00, beatHz: 4.5),
  Partial(ratio: 4.930, amplitude: 0.12, decay: 0.19, beatHz: 6.5),
  Partial(ratio: 7.670, amplitude: 0.02, decay: 0.06, beatHz: 8.0),
];

/// Index into [partials] of the one that carries the pitch.
const int dominantIndex = 1;

/// Quality factor of the pitch partial: `tau = Q / (pi * f)`.
///
/// Holding this constant is what makes one size control physical. A bigger
/// bell of the same shape sounds lower and rings longer in proportion, and a
/// constant Q says exactly that. Measured 20300 on a struck inkin, 3245 Hz
/// ringing with a decay time of 1.99 s.
///
/// A modelling choice rather than a law: three rin bowls measured 11700,
/// 17300 and 24100. What holding it constant buys is a size control that
/// behaves like a bell from one number instead of two.
const double dominantQ = 20300;

/// A hand laid on the bowl: how fast the bell dies under it. Real damped
/// strikes fall 20 dB in 0.05-0.17 s. This is what the free-play bell's damp
/// does.
const double dampedTau = 0.05;

/// The closing's last strike: the striker brought down onto the bell and left
/// there. The bell stops almost at once, and what is heard is the strike, a
/// metallic clank as the ringing metal meets the resting striker, and then
/// nothing. See `STOP_AFTER` in the Python reference.
const double stopAfter = 0.015;
const double stopTau = 0.03;

/// How far the balance of partials is tilted towards the low ones; see
/// [BellVoice.warmth].
///
/// As measured, the pitch partial of an inkin is all there is to hear after
/// the first half second: a near-pure tone at 3.2 kHz, where the ear is most
/// sensitive, for the whole of the ring. A tilt of 1.0 lifts the hum about
/// 9 dB against it and takes the upper partials down a little, which is
/// what a softer striker does to a real bell.
const double defaultWarmth = 1.0;

const int sampleRate = 32000;

/// How many decay times a bell left to ring is rendered for: 60 dB down,
/// which is where a real one fades into the room. An inkin rings on for
/// fourteen seconds, and stopping much short of that is heard as the bell
/// being muted rather than dying away.
final double ringOutTaus = log(1000);

/// The longest ring worth rendering.
///
/// A keisu rings out over a minute and a half, and at the largest size over
/// three. Holding that many samples in memory for a bell that is 40 dB down
/// before the last of it has played is not worth the megabytes, so the tail
/// stops here and the fade takes it the rest of the way.
const double maxTailSeconds = 60.0;

/// The fade at the end of a rendering covers this much of the tail. Long
/// enough that a tail cut short by [maxTailSeconds] still dies away rather
/// than stopping; for one that has rung out there is nothing left to fade.
const double fadeFraction = 0.25;

/// A tiny linear congruential generator.
///
/// The synthesizer needs a repeatable spray of numbers for the mode phases
/// and the contact noise, and it uses this rather than [Random] so that it
/// agrees with the Python reference implementation: Dart's `Random` and
/// Python's Mersenne Twister do not produce the same sequence, and a model
/// that cannot be compared across the two cannot be kept in step with them.
class Noise {
  Noise(int seed) : _state = seed & 0xFFFFFFFF;

  int _state;

  /// The next value, in [0, 1).
  double unit() {
    _state = (_state * 1664525 + 1013904223) & 0xFFFFFFFF;
    return _state / 4294967296.0;
  }

  /// The next value, in [-1, 1).
  double signed() => unit() * 2.0 - 1.0;
}

/// The noise seed a strike at [contact] uses.
///
/// Varying the contact point varies the phases and the contact noise along
/// with the mode balance, so one number is all a caller has to choose to get
/// a different strike.
int contactSeed(double contact) =>
    (contact.abs() * 1000003).toInt() & 0xFFFFFFFF;

/// A bell, as the synthesizer sees it.
class BellVoice {
  const BellVoice({
    required this.dominantHz,
    this.sustain = 1.0,
    this.warmth = defaultWarmth,
  });

  /// The pitch you hear, in Hz — the frequency of `partials[dominantIndex]`.
  final double dominantHz;

  /// How much longer than [dominantQ] says the bell rings: a multiplier on
  /// every decay time, which is the same as a multiplier on Q.
  final double sustain;

  /// Spectral tilt: each partial's level is scaled by its ratio to the pitch
  /// partial, raised to minus this. Zero is the bell as measured.
  final double warmth;

  /// The level of [partial] in this voice, after [warmth].
  double levelOf(Partial partial) =>
      partial.amplitude *
      pow(partial.ratio / partials[dominantIndex].ratio, -warmth);

  double get humHz => dominantHz / partials[dominantIndex].ratio;

  /// Decay time of the pitch partial, from the constant-Q rule.
  double get dominantTau => sustain * dominantQ / (pi * dominantHz);

  /// This bell made larger ([size] > 1) or smaller ([size] < 1).
  ///
  /// Frequency goes inversely with size, and because Q is held constant the
  /// ring time follows on its own — which is why there is one control here
  /// and not two.
  BellVoice scaled(double size) => BellVoice(
      dominantHz: dominantHz / size, sustain: sustain, warmth: warmth);

  /// This bell ringing [sustain] times as long.
  BellVoice sustained(double sustain) =>
      BellVoice(dominantHz: dominantHz, sustain: sustain, warmth: warmth);

  /// This bell with a different [warmth].
  BellVoice warmed(double warmth) =>
      BellVoice(dominantHz: dominantHz, sustain: sustain, warmth: warmth);

  @override
  bool operator ==(Object other) =>
      other is BellVoice &&
      other.dominantHz == dominantHz &&
      other.sustain == sustain &&
      other.warmth == warmth;

  @override
  int get hashCode => Object.hash(dominantHz, sustain, warmth);
}

/// The striker coming to rest on a ringing bell: its own short ring, and
/// the bell chattering against it as it is stopped.
class Clank {
  const Clank({
    this.level = defaultClankLevel,
    this.tau = defaultClankTau,
    this.hz = defaultClankHz,
  });

  /// Relative to a strike of the bell.
  final double level;

  /// Decay time of the clank's lowest mode, in seconds.
  final double tau;

  /// Lowest mode of the striker, in Hz.
  final double hz;
}

const double defaultClankLevel = 0.5;
const double defaultClankTau = 0.04;

/// A small metal rod, the inkin's striker, held in the hand.
const double defaultClankHz = 2400;

/// Modes of a free bar, which is what a striker held near one end is near
/// enough to: the ratios are the textbook ones, the levels a choice.
const List<double> _strikerRatios = <double>[1.0, 2.756, 5.404, 8.933];
const List<double> _strikerLevels = <double>[1.0, 0.6, 0.35, 0.2];

/// One strike within a sequence.
class BellStrike {
  const BellStrike({
    required this.at,
    this.gain = 1.0,
    this.dampAfter,
    this.dampTau = dampedTau,
    this.clank,
    this.contact = 0.0,
  });

  /// Seconds from the start of the sequence.
  final double at;

  final double gain;

  /// Seconds after this strike at which the bell is damped, or null to let it
  /// ring out.
  final double? dampAfter;

  /// How fast the bell dies once damped.
  final double dampTau;

  /// The sound of what damps it, starting as it does. Only heard if
  /// [dampAfter] is set.
  final Clank? clank;

  /// Where on the rim the bell was struck, as a phase in turns.
  final double contact;
}

/// Renders a single strike into a buffer of [length] samples.
///
/// Deterministic: the same voice, length and contact always give the same
/// samples. Variation between strikes comes from the caller choosing a
/// different [contact], which is the physical variable anyway.
Float64List renderStrike(
  BellVoice voice,
  int length,
  double contact, {
  int rate = sampleRate,
}) {
  final out = Float64List(length);
  final noise = Noise(contactSeed(contact));
  final nyquist = rate * 0.45;
  final tau0 = voice.dominantTau;

  for (final partial in partials) {
    final frequency = voice.humHz * partial.ratio;
    if (frequency >= nyquist) {
      continue;
    }
    final tau = tau0 * partial.decay;

    // The two modes of the pair, and how the strike divides its energy
    // between them. Where the bell is struck decides which comes out on top.
    //
    // The weaker is kept between 15% and 45% of the stronger. That is the
    // 1-2.5 dB of envelope ripple measured on the real bells, and the bound
    // matters in both directions: two modes of equal level beat all the way
    // down to silence, which sounds like a tremolo pedal rather than a bell,
    // and one mode alone sounds dead.
    final theta = 2.0 * pi * contact * partial.ratio;
    final weaker = 0.15 + 0.30 * cos(theta).abs();
    final split = sin(theta) < 0
        ? <double>[weaker, 1.0]
        : <double>[1.0, weaker];
    final norm = sqrt(split[0] * split[0] + split[1] * split[1]);

    for (var mode = 0; mode < 2; mode++) {
      final detuned = frequency + (mode - 0.5) * partial.beatHz;
      final level = voice.levelOf(partial) * split[mode] / norm;

      // An exponentially decaying sinusoid is a rotation and a shrink applied
      // over and over, so it costs two multiplies a sample rather than a
      // sin() and an exp().
      final shrink = exp(-1.0 / (tau * rate));
      final omega = 2.0 * pi * detuned / rate;
      final stepRe = shrink * cos(omega);
      final stepIm = shrink * sin(omega);

      final phase = 2.0 * pi * noise.unit();
      var re = cos(phase);
      var im = sin(phase);
      for (var n = 0; n < length; n++) {
        out[n] += level * im;
        final nextRe = re * stepRe - im * stepIm;
        im = re * stepIm + im * stepRe;
        re = nextRe;
      }
    }
  }

  // The striker hitting the metal: a very short burst of noise, differenced
  // to tilt it towards the high end where contact noise actually lives.
  const noiseTau = 0.006;
  final noiseLength = min(length, (rate * noiseTau * 8).toInt());
  var previous = 0.0;
  for (var n = 0; n < noiseLength; n++) {
    final sample = noise.signed();
    out[n] += 0.10 * (sample - previous) * exp(-n / (noiseTau * rate));
    previous = sample;
  }

  // A couple of milliseconds of attack ramp removes the click that a hard
  // onset would otherwise put at the start.
  final attack = (rate * 0.002).toInt();
  for (var n = 0; n < min(attack, length); n++) {
    out[n] *= n / attack;
  }

  return out;
}

/// Renders the striker coming to rest on [voice], into [length] samples.
Float64List renderClank(
  BellVoice voice,
  Clank clank,
  int length,
  double contact, {
  int rate = sampleRate,
}) {
  final out = Float64List(length);
  final noise = Noise(contactSeed(contact) ^ 0x5bd1e995);
  final nyquist = rate * 0.45;

  // The striker's own ring. Higher modes of a bar die faster.
  for (var k = 0; k < _strikerRatios.length; k++) {
    final frequency = clank.hz * _strikerRatios[k];
    if (frequency >= nyquist) {
      continue;
    }
    final tau = clank.tau / sqrt(_strikerRatios[k]);
    final shrink = exp(-1.0 / (tau * rate));
    final omega = 2.0 * pi * frequency / rate;
    final stepRe = shrink * cos(omega);
    final stepIm = shrink * sin(omega);
    final phase = 2.0 * pi * noise.unit();
    var re = cos(phase);
    var im = sin(phase);
    final end = min(length, (tau * 8 * rate).toInt());
    for (var n = 0; n < end; n++) {
      out[n] += _strikerLevels[k] * im;
      final nextRe = re * stepRe - im * stepIm;
      im = re * stepIm + im * stepRe;
      re = nextRe;
    }
  }

  // The bell chattering against the striker: bright noise that comes in
  // bursts, once each cycle of the bell's pitch, as the rim swings into the
  // rod and away again.
  final chatter = min(length, (clank.tau * 8 * rate).toInt());
  var previous = 0.0;
  for (var n = 0; n < chatter; n++) {
    final sample = noise.signed();
    final swing = max(0.0, sin(2.0 * pi * voice.dominantHz * n / rate));
    out[n] += 0.6 * (sample - previous) * swing * exp(-n / (clank.tau * rate));
    previous = sample;
  }

  final attack = (rate * 0.001).toInt();
  for (var n = 0; n < length; n++) {
    out[n] *= clank.level * (n < attack ? n / attack : 1.0);
  }
  return out;
}

/// Renders a sequence of strikes, tails overlapping as on a real bell.
Float64List renderSequence(
  BellVoice voice,
  List<BellStrike> strikes, {
  required double tailSeconds,
  int rate = sampleRate,
  bool normalize = true,
}) {
  final last = strikes.map((s) => s.at).reduce(max);
  final total = ((last + tailSeconds) * rate).toInt();
  final out = Float64List(total);

  for (final strike in strikes) {
    final offset = (strike.at * rate).toInt();
    final rendered = renderStrike(voice, total - offset, strike.contact,
        rate: rate);
    for (var n = 0; n < rendered.length; n++) {
      out[offset + n] += strike.gain * rendered[n];
    }
  }

  // Damping is applied to the mix, and after every strike has been added,
  // because a hand laid on the bowl stops the whole bell — including whatever
  // is still ringing from the strike before. Damping a strike's own buffer
  // instead leaves the previous one sounding on underneath, which in a
  // two-strike closing is very nearly the entire sound.
  for (final strike in strikes) {
    final dampAfter = strike.dampAfter;
    if (dampAfter != null) {
      _damp(out, ((strike.at + dampAfter) * rate).toInt(), strike.dampTau,
          rate);
    }
  }

  // The clank is what does the damping, so it is not damped itself.
  for (final strike in strikes) {
    final dampAfter = strike.dampAfter;
    final clank = strike.clank;
    if (dampAfter != null && clank != null) {
      final offset = ((strike.at + dampAfter) * rate).toInt();
      if (offset < total) {
        final rendered =
            renderClank(voice, clank, total - offset, strike.contact, rate: rate);
        for (var n = 0; n < rendered.length; n++) {
          out[offset + n] += strike.gain * rendered[n];
        }
      }
    }
  }

  // Fade the end so the buffer cannot stop on a discontinuity, or on a bell
  // still audibly ringing. One that was stopped is silent by the end already,
  // and a long fade would reach back into the stopping.
  final fadeSeconds = _endsStopped(strikes)
      ? 0.01
      : max(0.5, tailSeconds * fadeFraction);
  final fade = min((rate * fadeSeconds).toInt(), total);
  for (var n = 0; n < fade; n++) {
    out[total - fade + n] *= 1.0 - n / fade;
  }

  if (normalize) {
    var peak = 0.0;
    for (final value in out) {
      peak = max(peak, value.abs());
    }
    if (peak > 0) {
      final scale = 0.89 / peak; // Leave a little headroom below full scale.
      for (var n = 0; n < total; n++) {
        out[n] *= scale;
      }
    }
  }
  return out;
}

/// Whether the last thing that happens in [strikes] is the bell being stopped.
bool _endsStopped(List<BellStrike> strikes) {
  final lastStrike = strikes.map((s) => s.at).reduce(max);
  return strikes.any((strike) =>
      strike.dampAfter != null && strike.at + strike.dampAfter! >= lastStrike);
}

/// Stops the bell: everything from [fromSample] dies fast.
void _damp(Float64List samples, int fromSample, double tau, int rate) {
  final decay = exp(-1.0 / (tau * rate));
  var gain = 1.0;
  for (var n = max(0, fromSample); n < samples.length; n++) {
    samples[n] *= gain;
    gain *= decay;
  }
}

/// How long a sequence takes, from the first strike to silence.
///
/// A damped ending changes this completely, which is why it is worth
/// computing rather than assuming: a keisu left to ring needs half a minute,
/// and the same keisu stopped by the hand needs half a second. The sitting is
/// not over until this has elapsed.
double sequenceSeconds(BellVoice voice, List<BellStrike> strikes) {
  final lastStrike = strikes.map((s) => s.at).reduce(max);
  // A damping only ends the sequence if nothing is struck after it. Eight
  // time constants is 70 dB down, which is silence.
  final silences = <double>[
    for (final strike in strikes)
      if (strike.dampAfter != null && strike.at + strike.dampAfter! >= lastStrike)
        strike.at +
            strike.dampAfter! +
            max(strike.dampTau, strike.clank?.tau ?? 0) * 8,
  ];
  if (silences.isNotEmpty) {
    return silences.reduce(max);
  }
  return lastStrike + min(voice.dominantTau * ringOutTaus, maxTailSeconds);
}

/// Seconds between strikes, at the closing's pace.
///
/// The recordings sit at 1.4-1.8 s, but those are demonstrations rather than
/// zazen. At 2.4 s each strike is given room to be its own. A bigger bell is
/// given longer still, because the ring it is leaving room for is longer.
double strikeInterval(BellVoice voice) =>
    2.4 * max(1.0, sqrt(3245.0 / voice.dominantHz));

/// A bell and what is struck on it: everything needed to render a sequence
/// or to know how long it lasts.
class Ringing {
  const Ringing(this.voice, this.strikes);

  final BellVoice voice;
  final List<BellStrike> strikes;

  /// From the first strike to silence.
  double get seconds => sequenceSeconds(voice, strikes);

  Float64List render({int rate = sampleRate, bool normalize = true}) {
    final last = strikes.map((s) => s.at).reduce(max);
    return renderSequence(voice, strikes,
        tailSeconds: seconds - last, rate: rate, normalize: normalize);
  }
}

/// How the opening is rung.
class OpeningShape {
  const OpeningShape({
    this.strikes = 3,
    this.interval,
    this.sustain = openingSustain,
  });

  final int strikes;

  /// Seconds between strikes, or null for [openingInterval].
  final double? interval;

  /// Multiplier on the bell's decay times; see [BellVoice.sustain].
  final double sustain;

  double intervalFor(BellVoice voice) => interval ?? openingInterval(voice);
}

/// The opening is unhurried: each strike is left to bloom before the next,
/// at a little over half again the closing's pace.
double openingInterval(BellVoice voice) => strikeInterval(voice) * 1.6;

/// The opening rings well past the measured bell — twice its decay time — so
/// that it carries on into the first minutes of the sitting rather than
/// being over before anyone has settled.
const double openingSustain = 2.0;

/// Three strikes, ringing out. This opens a period of zazen.
Ringing openingRinging(
  BellVoice voice,
  Random random, [
  OpeningShape shape = const OpeningShape(),
]) {
  final interval = shape.intervalFor(voice);
  const gains = <double>[0.94, 1.0, 0.90];
  return Ringing(voice.sustained(voice.sustain * shape.sustain), <BellStrike>[
    for (var i = 0; i < shape.strikes; i++)
      BellStrike(
        at: i * interval,
        gain: gains[i % gains.length],
        contact: random.nextDouble(),
      ),
  ]);
}

/// How the closing is rung.
class ClosingShape {
  const ClosingShape({
    this.interval,
    this.closeGap,
    this.closeGain = 1.0,
    this.dampAfter = stopAfter,
    this.dampTau = stopTau,
    this.clank = const Clank(),
    this.sustain = 1.0,
  });

  /// Seconds between the two ringing strikes, or null for [strikeInterval].
  final double? interval;

  /// Seconds from the second strike to the stopped one, or null for the
  /// same as [interval].
  final double? closeGap;

  final double closeGain;
  final double dampAfter;
  final double dampTau;

  /// The striker coming to rest, or null for a silent stop.
  final Clank? clank;

  final double sustain;

  double intervalFor(BellVoice voice) => interval ?? strikeInterval(voice);

  double closeGapFor(BellVoice voice) => closeGap ?? intervalFor(voice);
}

/// Strike, strike, and a third strike on which the striker stays on the
/// bell. This closes a period of zazen.
///
/// The striker is not lifted away after the last strike, so the ring is
/// stopped with a short metallic clank rather than allowed to fade. It is
/// how a period ends in a zendo, and it is unmistakable: the sitting is
/// over, not fading out.
Ringing closingRinging(
  BellVoice voice,
  Random random, [
  ClosingShape shape = const ClosingShape(),
]) {
  final interval = shape.intervalFor(voice);
  return Ringing(voice.sustained(voice.sustain * shape.sustain), <BellStrike>[
    BellStrike(at: 0, gain: 1.0, contact: random.nextDouble()),
    BellStrike(at: interval, gain: 0.95, contact: random.nextDouble()),
    BellStrike(
      at: interval + shape.closeGapFor(voice),
      gain: shape.closeGain,
      dampAfter: shape.dampAfter,
      dampTau: shape.dampTau,
      clank: shape.clank,
      contact: random.nextDouble(),
    ),
  ]);
}

/// A single strike, for the free-play bell.
Ringing singleRinging(BellVoice voice, Random random) => Ringing(
    voice, <BellStrike>[BellStrike(at: 0, gain: 1.0, contact: random.nextDouble())]);

/// How long the opening rings for. The contact points do not affect the
/// timing, only the sound, so it does not matter which ones these are.
double openingSeconds(BellVoice voice) =>
    openingRinging(voice, Random(0)).seconds;

/// How long the closing rings for. Much shorter than [openingSeconds],
/// because it ends under the hand rather than fading.
double closingSeconds(BellVoice voice) =>
    closingRinging(voice, Random(0)).seconds;

/// Wraps samples in a 16-bit mono WAV, which is what the player wants.
Uint8List wavBytes(Float64List samples, {int rate = sampleRate}) {
  final dataBytes = samples.length * 2;
  final bytes = ByteData(44 + dataBytes);

  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      bytes.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little); // PCM header length
  bytes.setUint16(20, 1, Endian.little); // uncompressed
  bytes.setUint16(22, 1, Endian.little); // mono
  bytes.setUint32(24, rate, Endian.little);
  bytes.setUint32(28, rate * 2, Endian.little); // bytes per second
  bytes.setUint16(32, 2, Endian.little); // bytes per frame
  bytes.setUint16(34, 16, Endian.little); // bits per sample
  ascii(36, 'data');
  bytes.setUint32(40, dataBytes, Endian.little);

  for (var n = 0; n < samples.length; n++) {
    final clamped = samples[n].clamp(-1.0, 1.0);
    bytes.setInt16(44 + n * 2, (clamped * 32767.0).toInt(), Endian.little);
  }
  return bytes.buffer.asUint8List();
}
