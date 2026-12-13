#!/usr/bin/env python3
"""Synthesizes the bell assets in `assets/audio/`.

Jikido ships generated bell sounds rather than recordings, so that the audio
is redistributable and reproducible.

This is also the reference implementation of the bell model. The app
synthesizes its bells on the device, in Dart, so that each strike can differ
a little from the last; `lib/src/audio/bell_synth.dart` is a port of what is
here and the two are kept in step by `test/bell_synth_test.dart`. What this
script still renders on its own is the closing-bell notification, which has
to be a file on disk for the operating system to play when Jikido is not
running.

## The model

A struck bowl bell is a sum of exponentially decaying inharmonic partials.
The numbers below are measured from recordings of real inkin and rin bells
rather than guessed; see `PARTIALS` and `DOMINANT_Q` for what was measured
and how it is used.

Two things about a real bell matter more than they might seem to:

Each partial is really a *pair* of modes a few Hz apart, because no bowl is
perfectly circular. The interference between them is the slow warble that
keeps a bell from sounding like an organ pipe. Which of the pair is louder
depends on where the bell is struck, so it changes from strike to strike.

The upper partials die away very fast — the third partial of an inkin is
gone in a third of a second while the second is still ringing after two.
That collapse from a bright clang to a pure tone is most of what makes the
attack sound like metal.

Run from the `jikido/` directory:

    python3 tool/synthesize_bells.py

Only the standard library is used, so there is nothing to install.
"""

from __future__ import annotations

import cmath
import math
import os
import random
import struct
import wave
from dataclasses import dataclass

# The partials of a bowl bell, measured from the recordings in
# ~/icloud/projects/jikido-bells: a traditional inkin, a flattop inkin, a
# portable inkin and two rin bowls, which agree to within a couple of percent.
#
# Ratios are relative to the hum mode, amplitudes relative to the *second*
# partial, and that is the whole point: the partial at 2.70 is the one you
# hear as the bell's pitch, and it is more than ten times the hum. Modelling
# the hum as the loudest partial — which is the obvious thing to do, and what
# this script used to do — produces something far darker and duller than any
# real inkin.
#
# `decay` is each partial's decay time as a fraction of the second partial's.
# Measured: 0.34 s against 1.99 s, and 0.10 s against 1.99 s. A partial an
# octave up dies in a fifth of the time, not four fifths.
@dataclass(frozen=True)
class Partial:
    ratio: float
    amplitude: float
    decay: float
    # Hz between the two modes of the pair. Measured from the ripple on the
    # decay envelope: 2.8 Hz on one bell, 5.6 Hz on two others.
    beat_hz: float


PARTIALS = [
    Partial(ratio=1.000, amplitude=0.08, decay=1.00, beat_hz=1.7),
    Partial(ratio=2.700, amplitude=1.00, decay=1.00, beat_hz=4.5),
    Partial(ratio=4.930, amplitude=0.12, decay=0.19, beat_hz=6.5),
    Partial(ratio=7.670, amplitude=0.02, decay=0.06, beat_hz=8.0),
]

# The partial that carries the pitch, as an index into PARTIALS.
DOMINANT = 1

# Quality factor of the pitch partial: tau = Q / (pi * f).
#
# This is what makes one size knob physical. A bigger bell of the same shape
# sounds lower and rings longer, in proportion, and a constant Q is exactly
# that relationship. Measured 20300 on a struck inkin (3245 Hz ringing with
# tau 1.99 s); the same constant puts a keisu at tau 12 s, which is the
# half-minute of ring a real one has.
#
# It is a modelling choice, not a law. Three rin bowls measured 11700, 17300
# and 24100, so wall thickness and alloy move Q about independently of size.
# What holding it constant buys is a size control that behaves like a bell —
# lower and longer together — from one number instead of two.
DOMINANT_Q = 20300

# A hand laid on the bowl: how fast the bell dies under it. Real damped
# strikes fall 20 dB in 0.05-0.17 s.
DAMPED_TAU = 0.05

# The closing's last strike: the striker brought down onto the bell and left
# there. The bell stops almost at once, and what is heard is the strike, a
# metallic clank as the ringing metal meets the resting striker, and then
# nothing.
#
# `STOP_TAU` is the decay time of the pitch partial under the striker. A stop
# is not a fader: the striker takes the high partials faster than the low
# ones, so each partial's decay time goes inversely with its frequency and the
# hum lingers a moment after the rest. And the striker's mass loads the rim,
# so the bell sinks `STOP_DETUNE` in pitch as it is stopped, the change eased
# in over `STOP_RAMP` rather than happening at one sample.
STOP_AFTER = 0.015
STOP_TAU = 0.03
STOP_DETUNE = -0.006
STOP_RAMP = 0.006

# The clank, by default: its level against a strike of the bell, the decay
# time of its lowest mode, and that mode's pitch — a small metal rod, the
# inkin's striker, held in the hand.
CLANK_LEVEL = 0.5
CLANK_TAU = 0.04
CLANK_HZ = 2400.0

# Modes of a free bar, which is what a striker held near one end is near
# enough to: the ratios are the textbook ones, the levels a choice.
STRIKER_RATIOS = (1.0, 2.756, 5.404, 8.933)
STRIKER_LEVELS = (1.0, 0.6, 0.35, 0.2)

# How far the balance of partials is tilted towards the low ones. As
# measured, the pitch partial of an inkin is all there is to hear after the
# first half second: a near-pure tone at 3.2 kHz, where the ear is most
# sensitive, for the whole of the ring. A tilt of 1.0 lifts the hum about
# 9 dB against it and takes the upper partials down a little, which is what
# a softer striker does to a real bell. Zero is the bell as measured.
WARMTH = 1.0

# The opening rings well past the measured bell — twice its decay time — so
# that it carries on into the first minutes of the sitting, and its strikes
# come at a little over half again the closing's pace.
OPENING_SUSTAIN = 2.0
OPENING_PACE = 1.6

SAMPLE_RATE = 32000

# How many decay times a bell left to ring is rendered for: 60 dB down, which
# is where a real one fades into the room. An inkin rings on for fourteen
# seconds, and stopping much short of that is heard as the bell being muted
# rather than dying away.
RING_OUT_TAUS = math.log(1000)

# The longest ring worth rendering. A keisu rings out over a minute and a
# half, and at the largest size over three, for a bell that is 40 dB down
# before the last of it has played.
MAX_TAIL_SECONDS = 60.0

# The fade at the end of a rendering covers this much of the tail. Long enough
# that a tail cut short by `MAX_TAIL_SECONDS` still dies away rather than
# stopping; for one that has rung out there is nothing left to fade.
FADE_FRACTION = 0.25


class Noise:
    """A tiny linear congruential generator.

    The synthesizer needs a repeatable spray of numbers for the mode phases
    and the contact noise. It uses this rather than `random` so that the Dart
    port on the device produces the identical waveform: Python's Mersenne
    Twister and Dart's `Random` do not agree, and a model that cannot be
    compared across the two implementations cannot be kept in step with them.

    Integer arithmetic throughout, masked to 32 bits, so both languages
    compute the same sequence exactly.
    """

    def __init__(self, seed: int) -> None:
        self.state = seed & 0xFFFFFFFF

    def unit(self) -> float:
        """The next value, in [0, 1)."""
        self.state = (self.state * 1664525 + 1013904223) & 0xFFFFFFFF
        return self.state / 4294967296.0

    def signed(self) -> float:
        """The next value, in [-1, 1)."""
        return self.unit() * 2.0 - 1.0


def contact_seed(contact: float) -> int:
    """The noise seed a strike at `contact` uses. Varying the contact point
    varies the phases and the contact noise along with the mode balance, so
    one number is all a caller has to choose to get a different strike."""
    return int(abs(contact) * 1_000_003) & 0xFFFFFFFF


@dataclass(frozen=True)
class Voice:
    """A bell, as the synthesizer sees it."""

    name: str
    # The pitch you hear, in Hz — the frequency of PARTIALS[DOMINANT].
    dominant_hz: float
    # A multiplier on every decay time, which is the same as one on Q.
    sustain: float = 1.0
    # Spectral tilt: each partial's level is scaled by its ratio to the pitch
    # partial, raised to minus this.
    warmth: float = WARMTH

    def level_of(self, partial: "Partial") -> float:
        """The level of `partial` in this voice, after `warmth`."""
        return partial.amplitude * (
            partial.ratio / PARTIALS[DOMINANT].ratio) ** -self.warmth

    @property
    def hum_hz(self) -> float:
        return self.dominant_hz / PARTIALS[DOMINANT].ratio

    @property
    def dominant_tau(self) -> float:
        """Decay time of the pitch partial, from the constant-Q rule."""
        return self.sustain * DOMINANT_Q / (math.pi * self.dominant_hz)

    def scaled(self, size: float) -> "Voice":
        """This bell made larger (`size` > 1) or smaller (`size` < 1).

        Frequency goes inversely with size, and because Q is held constant
        the ring time follows on its own — which is why there is one knob
        here and not two.
        """
        return Voice(name=self.name, dominant_hz=self.dominant_hz / size,
                     sustain=self.sustain, warmth=self.warmth)

    def sustained(self, sustain: float) -> "Voice":
        """This bell ringing `sustain` times as long."""
        return Voice(name=self.name, dominant_hz=self.dominant_hz,
                     sustain=sustain, warmth=self.warmth)


# The default sizes. The inkin's pitch is the one measured from the single
# struck inkin recording, which is also where the flattop inkin of the
# monastery-store demonstration sits; the keisu is set where a large standing
# bowl sits, and inherits its half-minute of ring from the constant Q.
VOICES = [
    Voice(name="inkin", dominant_hz=3245.0),
    Voice(name="keisu", dominant_hz=500.0),
]


@dataclass(frozen=True)
class Stop:
    """The bell being stopped, as seen from one strike's rendering."""

    after: float          # seconds after the strike's onset
    tau: float            # decay time of the pitch partial once stopped
    detune: float = 0.0   # fractional change in frequency once stopped

    def tau_at(self, voice: "Voice", frequency: float, ringing_tau: float) -> float:
        """Decay time of a partial at `frequency` once stopped, never longer
        than it rang for before."""
        return min(ringing_tau, self.tau * voice.dominant_hz / frequency)


@dataclass(frozen=True)
class Clank:
    """The striker coming to rest on a ringing bell: a few quick bounces as it
    settles, each a tick of contact noise that sets the striker's own modes
    ringing briefly."""

    level: float = CLANK_LEVEL
    tau: float = CLANK_TAU
    hz: float = CLANK_HZ


@dataclass(frozen=True)
class Strike:
    """One strike within a sequence."""

    at: float                   # seconds from the start of the sequence
    gain: float = 1.0
    # Seconds after this strike at which the bell is damped, or None to let
    # it ring out.
    damp_after: float | None = None
    # How fast the bell dies once damped.
    damp_tau: float = DAMPED_TAU
    # Fractional change in the bell's frequencies once damped.
    damp_detune: float = 0.0
    # The sound of what damps it, starting as it does.
    clank: Clank | None = None
    # Where on the rim the bell was struck, as a phase in turns. It decides
    # the balance within each mode pair, and so how the warble sits. Varying
    # it is what keeps three strikes from sounding like one strike pasted
    # three times.
    contact: float = 0.0


def render_strike(
    voice: Voice,
    length: int,
    contact: float,
    sample_rate: int = SAMPLE_RATE,
    stop: Stop | None = None,
) -> list[float]:
    """Renders a single strike of `voice` into a buffer of `length` samples.

    Deterministic: the same voice, length and contact always give the same
    samples. Variation between strikes comes from the caller choosing a
    different `contact`, which is the physical variable anyway — where the
    striker lands on the rim.
    """
    noise = Noise(contact_seed(contact))
    out = [0.0] * length
    nyquist = sample_rate * 0.45
    tau0 = voice.dominant_tau
    stop_start = length if stop is None else int(stop.after * sample_rate)
    ramp = max(1, int(STOP_RAMP * sample_rate))

    for partial in PARTIALS:
        frequency = voice.hum_hz * partial.ratio
        if frequency >= nyquist:
            continue
        tau = tau0 * partial.decay

        # The two modes of the pair, and how the strike divides its energy
        # between them. Where the bell is struck decides which of the pair
        # comes out on top, so the split varies from strike to strike, and
        # the warble varies with it.
        #
        # The weaker of the pair is kept between 15% and 45% of the stronger.
        # That is the 1-2.5 dB of envelope ripple measured on the real bells,
        # and the bound matters in both directions: two modes of equal level
        # beat all the way down to silence, which sounds like a tremolo pedal
        # rather than a bell, and one mode alone sounds dead.
        theta = 2.0 * math.pi * contact * partial.ratio
        weaker = 0.15 + 0.30 * abs(math.cos(theta))
        split = (weaker, 1.0) if math.sin(theta) < 0 else (1.0, weaker)
        norm = math.hypot(*split)

        for mode, weight in enumerate(split):
            detuned = frequency + (mode - 0.5) * partial.beat_hz
            level = voice.level_of(partial) * weight / norm
            # An exponentially decaying sinusoid is a geometric sequence in
            # the complex plane, so it can be generated with one complex
            # multiply per sample instead of a sin() and an exp().
            shrink = math.exp(-1.0 / (tau * sample_rate))
            omega = 2.0 * math.pi * detuned / sample_rate
            step = complex(shrink * math.cos(omega), shrink * math.sin(omega))
            # Once stopped, the same rotation with a faster shrink and a
            # slightly different angle, eased in over STOP_RAMP.
            stopped_shrink = shrink if stop is None else math.exp(
                -1.0 / (stop.tau_at(voice, frequency, tau) * sample_rate))
            stopped_omega = omega * (1.0 + (stop.detune if stop else 0.0))
            phasor = cmath.exp(complex(0.0, 2.0 * math.pi * noise.unit()))
            for n in range(length):
                out[n] += level * phasor.imag
                if stop_start <= n < stop_start + ramp:
                    t = (n - stop_start + 1) / ramp
                    s = shrink + (stopped_shrink - shrink) * t
                    w = omega + (stopped_omega - omega) * t
                    step = complex(s * math.cos(w), s * math.sin(w))
                phasor *= step

    # The striker hitting the metal: a very short burst of noise, differenced
    # to tilt it towards the high end where contact noise actually lives.
    noise_tau = 0.006
    noise_length = min(length, int(sample_rate * noise_tau * 8))
    previous = 0.0
    for n in range(noise_length):
        sample = noise.signed()
        out[n] += 0.10 * (sample - previous) * math.exp(-n / (noise_tau * sample_rate))
        previous = sample

    # A couple of milliseconds of attack ramp removes the click that a hard
    # onset would otherwise put at the start.
    attack = int(sample_rate * 0.002)
    for n in range(min(attack, length)):
        out[n] *= n / attack

    return out


def render_clank(
    clank: Clank,
    length: int,
    contact: float,
    sample_rate: int = SAMPLE_RATE,
) -> list[float]:
    """Renders the striker coming to rest.

    The striker's modes are resonators driven by the impacts, rather than
    sinusoids switched on: a few milliseconds of noise going into a resonator
    comes out with the small irregularities of real metal, where a perfect
    decaying sine sounds like a synthesizer.
    """
    noise = Noise(contact_seed(contact) ^ 0x5BD1E995)
    out = [0.0] * length
    nyquist = sample_rate * 0.45

    # The impacts: the striker landing, then bouncing a few times, each
    # smaller and sooner than the last, as it settles onto the rim.
    impact_tau = 0.0012
    impact_length = int(impact_tau * 8 * sample_rate)
    impacts = [0.0] * min(length, int(0.04 * sample_rate))
    at = 0
    strength = 1.0
    for _ in range(4):
        for m in range(impact_length):
            if at + m >= len(impacts):
                break
            impacts[at + m] += strength * noise.signed() * math.exp(
                -m / (impact_tau * sample_rate))
        at += int((0.002 + 0.004 * noise.unit()) * sample_rate * strength) + 1
        strength *= 0.45
    energy = sum(value * value for value in impacts)
    norm = 1.0 / math.sqrt(energy) if energy > 0 else 0.0

    for ratio, level in zip(STRIKER_RATIOS, STRIKER_LEVELS):
        frequency = clank.hz * ratio
        if frequency >= nyquist:
            continue
        # Higher modes of a bar die faster.
        tau = clank.tau / math.sqrt(ratio)
        r = math.exp(-1.0 / (tau * sample_rate))
        omega = 2.0 * math.pi * frequency / sample_rate
        a1 = 2.0 * r * math.cos(omega)
        a2 = -r * r
        drive = level * math.sin(omega) * norm
        y1 = y2 = 0.0
        for n in range(min(length, len(impacts) + int(tau * 8 * sample_rate))):
            x = impacts[n] if n < len(impacts) else 0.0
            y = a1 * y1 + a2 * y2 + drive * x
            out[n] += y
            y2, y1 = y1, y

    # The ticks themselves, differenced towards the high end.
    previous = 0.0
    for n, value in enumerate(impacts):
        out[n] += 0.15 * (value - previous)
        previous = value

    return [value * clank.level for value in out]


@dataclass(frozen=True)
class Room:
    """The room the bell is struck in.

    A bell is never heard dry. When the striker stops it, the room carries on
    for a second or so, and that is most of what makes a stop sound like a
    bell being stopped rather than a recording being muted.

    This is Jezar's Freeverb, mono: eight damped feedback combs in parallel
    and four allpasses in series.
    """

    level: float = 0.5     # how loud the room is against the bell
    size: float = 0.5      # 0 to 1: how long it rings
    damping: float = 0.3   # 0 to 1: how fast it loses its highs

    @property
    def feedback(self) -> float:
        return 0.7 + 0.28 * self.size

    @property
    def seconds(self) -> float:
        """Seconds for the room to fall 60 dB, on its longest comb."""
        if self.level <= 0:
            return 0.0
        return COMB_LENGTHS[-1] / 44100.0 * 3.0 / -math.log10(self.feedback)


# Freeverb's delay lengths, in samples at 44.1 kHz.
COMB_LENGTHS = (1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617)
ALLPASS_LENGTHS = (556, 441, 341, 225)


def apply_room(samples: list[float], room: Room,
               sample_rate: int = SAMPLE_RATE) -> None:
    """Adds `room` to `samples`, in place."""
    if room.level <= 0:
        return

    def scaled(length: int) -> int:
        return max(1, round(length * sample_rate / 44100.0))

    feedback = room.feedback
    damping = room.damping
    wet = [0.0] * len(samples)
    for length in COMB_LENGTHS:
        buffer = [0.0] * scaled(length)
        index = 0
        store = 0.0
        for n, value in enumerate(samples):
            output = buffer[index]
            store = output * (1.0 - damping) + store * damping
            buffer[index] = value * 0.015 + store * feedback
            wet[n] += output
            index = (index + 1) % len(buffer)
    for length in ALLPASS_LENGTHS:
        buffer = [0.0] * scaled(length)
        index = 0
        for n, value in enumerate(wet):
            delayed = buffer[index]
            wet[n] = delayed - value
            buffer[index] = value + delayed * 0.5
            index = (index + 1) % len(buffer)
    for n in range(len(samples)):
        samples[n] += room.level * 3.0 * wet[n]


def _ends_stopped(strikes: list[Strike]) -> bool:
    """Whether the last thing that happens is the bell being stopped."""
    last_strike = max(strike.at for strike in strikes)
    return any(strike.damp_after is not None
               and strike.at + strike.damp_after >= last_strike
               for strike in strikes)


def render_sequence(
    voice: Voice,
    strikes: list[Strike],
    tail_seconds: float,
    sample_rate: int = SAMPLE_RATE,
    normalize: bool = True,
    room: Room = Room(),
) -> list[float]:
    """Renders a sequence of strikes, tails overlapping as on a real bell."""
    last = max(strike.at for strike in strikes)
    total = int((last + tail_seconds) * sample_rate)
    out = [0.0] * total

    # A stop stops the whole bell — including whatever is still ringing from
    # the strikes before it — so every strike is rendered with the first stop
    # that falls after it. Stopping only the strike that brought it leaves the
    # one before sounding on underneath, which in a closing is very nearly the
    # entire sound.
    stops = sorted(((s.at + s.damp_after, s) for s in strikes
                    if s.damp_after is not None), key=lambda pair: pair[0])

    for strike in strikes:
        offset = int(strike.at * sample_rate)
        stop = next((Stop(after=time - strike.at, tau=by.damp_tau,
                          detune=by.damp_detune)
                     for time, by in stops if time >= strike.at), None)
        rendered = render_strike(voice, total - offset, strike.contact,
                                 sample_rate, stop)
        for n, value in enumerate(rendered):
            out[offset + n] += strike.gain * value

    # The clank is what does the damping, so it is not damped itself.
    for strike in strikes:
        if strike.damp_after is not None and strike.clank is not None:
            offset = int((strike.at + strike.damp_after) * sample_rate)
            if offset < total:
                rendered = render_clank(strike.clank, total - offset,
                                        strike.contact, sample_rate)
                for n, value in enumerate(rendered):
                    out[offset + n] += strike.gain * value

    apply_room(out, room, sample_rate)

    # Fade the end so the file cannot stop on a discontinuity, or on a bell
    # still audibly ringing. One that was stopped is silent by the end
    # already, and a long fade would reach back into the stopping.
    fade_seconds = 0.01 if _ends_stopped(strikes) else max(
        0.5, tail_seconds * FADE_FRACTION)
    fade = min(int(sample_rate * fade_seconds), total)
    for n in range(fade):
        out[total - fade + n] *= 1.0 - n / fade

    if normalize:
        peak = max(abs(value) for value in out)
        if peak > 0:
            scale = 0.89 / peak  # Leave a little headroom below full scale.
            out = [value * scale for value in out]
    return out


def opening(voice: Voice, interval: float, rng: random.Random) -> list[Strike]:
    """Three strikes, ringing out. This opens a period of zazen.

    Render them on `voice.sustained(OPENING_SUSTAIN)`, at
    `strike_interval(voice) * OPENING_PACE`.
    """
    return [
        Strike(at=i * interval,
               gain=gain,
               contact=rng.uniform(0.0, 1.0))
        for i, gain in enumerate((0.94, 1.0, 0.90))
    ]


def closing(voice: Voice, interval: float, rng: random.Random) -> list[Strike]:
    """Strike, strike, and a third strike on which the striker stays on the
    bell. This closes a period of zazen.

    The striker is not lifted away after the last strike, so the ring is
    stopped with a short metallic clank rather than allowed to fade.
    It is how a period ends in a zendo, and it is unmistakable: the sitting
    is over, not fading out.
    """
    return [
        Strike(at=0.0, gain=1.0, contact=rng.uniform(0.0, 1.0)),
        Strike(at=interval, gain=0.95, contact=rng.uniform(0.0, 1.0)),
        Strike(at=2 * interval, gain=1.0, damp_after=STOP_AFTER,
               damp_tau=STOP_TAU, damp_detune=STOP_DETUNE, clank=Clank(),
               contact=rng.uniform(0.0, 1.0)),
    ]


def _longest_stopped_tau(voice: Voice, tau: float) -> float:
    """The longest any partial rings on for once the bell is stopped."""
    stop = Stop(after=0.0, tau=tau)
    return max(stop.tau_at(voice, voice.hum_hz * p.ratio,
                           voice.dominant_tau * p.decay) for p in PARTIALS)


def sequence_seconds(voice: Voice, strikes: list[Strike],
                     room: Room = Room()) -> float:
    """How long a sequence takes, from the first strike to silence.

    A damped ending changes this completely, which is the reason it is worth
    computing rather than assuming: a keisu left to ring needs half a minute
    of tail, and the same keisu stopped by the hand needs half a second. The
    app uses this to know when a sitting is actually over, and the notification
    asset needs it to stay under the 30 seconds iOS will accept.
    """
    last_strike = max(strike.at for strike in strikes)
    # A damping only ends the sequence if nothing is struck after it. Eight
    # time constants is 70 dB down, which is silence.
    silences = [strike.at + strike.damp_after + STOP_RAMP
                + max(_longest_stopped_tau(voice, strike.damp_tau),
                      strike.clank.tau if strike.clank else 0.0) * 8
                for strike in strikes
                if strike.damp_after is not None
                and strike.at + strike.damp_after >= last_strike]
    if silences:
        return max(silences) + room.seconds
    return last_strike + min(voice.dominant_tau * RING_OUT_TAUS + room.seconds,
                             MAX_TAIL_SECONDS)


def strike_interval(voice: Voice) -> float:
    """Seconds between strikes.

    The recordings sit at 1.4-1.8 s, but those are demonstrations rather than
    zazen. Struck this close together the strikes run into one gesture; at
    2.4 s each is given room to be its own. The opening is slower still; see
    `OPENING_PACE`. A bigger bell is given longer still, because the ring it
    is leaving room for is longer.
    """
    return 2.4 * max(1.0, (3245.0 / voice.dominant_hz) ** 0.5)


def write_wav(path: str, sample_rate: int, samples: list[float]) -> None:
    frames = bytearray()
    for value in samples:
        clamped = max(-1.0, min(1.0, value))
        frames += struct.pack("<h", int(clamped * 32767.0))
    with wave.open(path, "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(sample_rate)
        handle.writeframes(bytes(frames))
    print(f"{path}: {len(samples) / sample_rate:.1f}s, {len(frames) / 1024:.0f} KiB")


def write_keepalive(path: str) -> None:
    """Writes the near-silent loop that holds the audio session open.

    It is not digital silence: a handful of platforms optimise away buffers
    that are entirely zero, and the whole point of this file is to keep the
    audio pipeline demonstrably busy. At -84 dBFS and 40 Hz it is inaudible.
    """
    sample_rate = 8000
    length = sample_rate * 10
    amplitude = 2.0 / 32767.0
    samples = [
        amplitude * math.sin(2.0 * math.pi * 40.0 * n / sample_rate) for n in range(length)
    ]
    write_wav(path, sample_rate, samples)


# Where the notification bell has to be written.
#
# Both, and not `assets/audio`. A notification sound has to be a platform
# resource — Flutter assets are not visible to the notification system, and
# nothing copies between the two — and the two platforms want it in different
# places under different naming rules. Android resolves `R.raw.inkin` out of
# `res/raw`, iOS asks `UNNotificationSound` for `inkin.wav` in the bundle root.
#
# Writing them here is not a step in the README any more. That is a thing that
# goes wrong quietly: the app rings one bell and the notification rings a
# stale one, in the case the user is by definition not present for.
PLATFORM_DESTINATIONS = [
    os.path.join("android", "app", "src", "main", "res", "raw"),
    os.path.join("ios", "Runner"),
]


def main() -> None:
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

    # The notification bell: what the operating system plays if Jikido has
    # been killed and the app is not there to ring the closing bell itself.
    # It is the only bell that still has to be a file, and it is always the
    # default size — the app cannot hand a customized bell to the OS, and
    # this is a backstop for a case the user is not there for anyway.
    #
    # It is deliberately not written to `assets/audio` as well. The app
    # synthesizes what it rings, so a Flutter asset copy would be read by
    # nothing and bundled into the app for nothing.
    for voice in VOICES:
        rng = random.Random(20250809)  # Reproducible output.
        interval = strike_interval(voice)
        strikes = closing(voice, interval, rng)
        samples = render_sequence(
            voice,
            strikes,
            tail_seconds=sequence_seconds(voice, strikes) - max(s.at for s in strikes),
        )
        for destination in PLATFORM_DESTINATIONS:
            target = os.path.join(root, destination)
            os.makedirs(target, exist_ok=True)
            write_wav(os.path.join(target, f"{voice.name}.wav"), SAMPLE_RATE, samples)

    # The keep-alive loop is the one sound that really is a Flutter asset: the
    # app plays it itself, and the notification system never sees it.
    audio = os.path.join(root, "assets", "audio")
    os.makedirs(audio, exist_ok=True)
    write_keepalive(os.path.join(audio, "keepalive.wav"))


if __name__ == "__main__":
    main()
