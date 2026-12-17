#!/usr/bin/env python3
"""Synthesises the soft chime packs into Resources/chime-<pack>-<event>.wav.

Deterministic, stdlib only. 44.1 kHz, 16-bit, mono, peak about -9 dBFS, each file under 1.2 s.
Run from anywhere: python3 scripts/make-chimes.py
"""
import math
import os
import struct
import wave

RATE = 44100
PEAK = 0.35  # about -9 dBFS
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources")

# partials: (frequency ratio, amplitude, decay multiplier); attack and decay in seconds.
PACKS = {
    "soft": dict(partials=[(1.0, 1.0, 1.0)], attack=0.040, tau=0.30),
    "bells": dict(partials=[(1.0, 1.0, 1.0), (2.0, 0.35, 0.6), (3.0, 0.12, 0.35)], attack=0.012, tau=0.32),
    "wood": dict(partials=[(1.0, 1.0, 1.0), (4.0, 0.30, 0.25)], attack=0.010, tau=0.085),
    "air": dict(
        partials=[(1.0, 0.6, 1.0), (1.004, 0.5, 1.0), (0.996, 0.5, 1.0), (2.0, 0.08, 0.7)],
        attack=0.060,
        tau=0.28,
    ),
}

# (frequency Hz, start s)
EVENTS = {
    "input": [(659.26, 0.00), (880.00, 0.17)],  # two rising notes
    "done": [(784.00, 0.00), (659.26, 0.16), (523.25, 0.32)],  # resolved, descending
    "warning": [(440.00, 0.00), (440.00, 0.24)],  # two soft taps
}

FADE_OUT = 0.060


def note(buf, pack, freq, start):
    tau = pack["tau"]
    length = min(tau * 5.5, 1.1 - start)
    n = int(length * RATE)
    s0 = int(start * RATE)
    for i in range(n):
        t = i / RATE
        env = min(1.0, t / pack["attack"])
        env = 0.5 - 0.5 * math.cos(math.pi * env)  # smooth attack
        tail = length - t
        if tail < FADE_OUT:  # tail goes to exactly zero
            env *= 0.5 - 0.5 * math.cos(math.pi * max(tail, 0.0) / FADE_OUT)
        v = 0.0
        for ratio, amp, dmul in pack["partials"]:
            v += amp * math.sin(2 * math.pi * freq * ratio * t) * math.exp(-t / (tau * dmul))
        buf[s0 + i] += v * env


def render(pack, notes):
    total = int(1.2 * RATE)
    buf = [0.0] * total
    for freq, start in notes:
        note(buf, pack, freq, start)
    peak = max(abs(x) for x in buf)
    scale = PEAK / peak
    last = max(i for i, x in enumerate(buf) if abs(x) > 1e-9)
    buf = buf[: last + 2]
    return [int(round(max(-1.0, min(1.0, x * scale)) * 32767)) for x in buf]


def main():
    os.makedirs(OUT, exist_ok=True)
    for pname, pack in PACKS.items():
        for ename, notes in EVENTS.items():
            samples = render(pack, notes)
            path = os.path.join(OUT, f"chime-{pname}-{ename}.wav")
            with wave.open(path, "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(RATE)
                w.writeframes(struct.pack("<%dh" % len(samples), *samples))
            print(path, f"{len(samples) / RATE:.2f}s")


if __name__ == "__main__":
    main()
