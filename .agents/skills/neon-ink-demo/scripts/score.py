# /// script
# dependencies = ["numpy>=1.26"]
# ///
"""Render the original Aurora synth arrangement, with a two-bar ending."""
import argparse
import wave

import numpy as np

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("output", help="New stereo WAV path")
parser.add_argument("--seconds", type=int, choices=range(8, 122, 2), default=26, metavar="EVEN")
parser.add_argument("--variation", type=int, choices=range(4), default=0)
args = parser.parse_args()
rate = 48000
mix = np.zeros((args.seconds * rate, 2))
rng = np.random.default_rng(77)


def sine(cycles):
    return np.sin(2 * np.pi * cycles)


def note(start, duration, midi, volume, kind="pluck", pan=0):
    i = round(start * rate)
    t = np.arange(min(round(rate * duration), len(mix) - i)) / rate
    phase = t * 440 * 2 ** ((midi - 69) / 12)
    noise = rng.normal(size=len(t))
    wavelet = sine(phase) + .26 * sine(2 * phase) + .1 * sine(3 * phase)
    if kind == "pluck":
        wavelet = (wavelet + .21 * sine(4.01 * phase) * np.exp(-13*t)) * np.exp(-5*t)
    elif kind == "pad":
        wavelet += .8 * sine(.996 * phase) + .55 * sine(1.003 * phase)
        wavelet *= np.minimum(1, t*4) * np.exp(-.72*t)
    elif kind == "bass":
        wavelet = np.tanh(1.5 * wavelet) * np.exp(-2*t)
    elif kind == "kick":
        wavelet = sine(49*t - 2.25 * np.exp(-42*t)) * np.exp(-10*t)
    elif kind == "snare":
        wavelet = (noise * .65 + sine(184*t) * .5) * np.exp(-21*t)
    elif kind == "hat":
        wavelet = np.diff(noise, prepend=0) * np.exp(-53*t)
    wavelet *= volume * np.minimum(1, t*500) * np.minimum(1, (duration-t)*18)
    mix[i:i+len(t)] += wavelet[:, None] * np.sqrt([1-pan, 1+pan])


# At 120 BPM each bar lasts two seconds. Leave the final bar for decay.
chords = [(38, [57, 61, 64, 66]), (33, [56, 59, 61, 64]),
          (40, [56, 59, 62, 66]), (37, [52, 56, 59, 64])]
patterns = [(0,2,3,1,2,0,3,2), (2,0,1,3,2,1,0,1),
            (1,2,0,2,3,1,2,0), (3,1,2,0,1,2,0,2)]
last = args.seconds // 2 - 2
for bar in range(last + 1):
    start = bar * 2
    root, chord = chords[bar % 4] if bar != last else (33, [57, 61, 64, 71])
    sparse = bar in (0, last) or bar % 8 == 7
    for j, pitch in enumerate(chord):
        note(start + j*.023, 3.7, pitch, .052, "pad", j*.4-.6)
    for k, j in enumerate(patterns[args.variation]):
        if sparse and k % 3:
            continue
        beat = start + k*.25
        note(beat, 1.4, chord[j]+12, .134 if k % 3 == 0 else .074, pan=.38*(-1)**k)
        note(beat+.375, 1.3, chord[j]+12, .033, pan=-.65*(-1)**k)
    for offset in ([0] if bar in (0, last) else [0, .75, 1.25]):
        note(start+offset, .7, root+12 if offset == 1.25 else root, .26, "bass")
    if sparse:
        note(start, .5, 0, .45, "kick")
        continue
    for offset in ([0, .75, 1, 1.75] if bar % 2 else [0, .75, 1.5]):
        note(start+offset, .45, 0, .45, "kick")
    for offset in [.5, 1.5]:
        note(start+offset, .26, 0, .21, "snare")
    for j in range(8):
        note(start+j*.25, .12, 0, .03 if j % 2 else .014, "hat", .3*(-1)**j)

for i, pitch in enumerate([69, 76, 81]):
    note(args.seconds-3+i*.125, 2.6, pitch, .11, "pad", i*.5-.5)
mix[-rate:] *= np.linspace(1, 0, rate)[:, None]
with open(args.output, "xb") as output, wave.open(output, "wb") as wav:
    wav.setparams((2, 2, rate, 0, "NONE", ""))
    wav.writeframes((np.tanh(mix * 1.28) * 28500).astype("<i2").tobytes())
