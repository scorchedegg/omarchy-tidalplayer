#!/usr/bin/env python3
"""Lightweight 16-band PipeWire audio spectrum fallback (zero third-party deps).

Used only if `cava` is not installed. Streams 16 semicolon-separated levels
(0..100) to stdout at ~40 Hz, matching the cava raw ASCII format.
"""

from __future__ import annotations

import math
import signal
import struct
import subprocess
import sys

RATE = 16000
BLOCK = 400  # 25 ms -> 40 fps
BANDS = 16
# Log-spaced center frequencies from 55 Hz to 6800 Hz (within 8 kHz Nyquist).
FREQS = [55.0 * ((6800.0 / 55.0) ** (i / (BANDS - 1))) for i in range(BANDS)]
COEFFS = [2.0 * math.cos(2.0 * math.pi * f / RATE) for f in FREQS]
WINDOW = [0.5 - 0.5 * math.cos(2.0 * math.pi * n / (BLOCK - 1)) for n in range(BLOCK)]


def main() -> int:
    proc = subprocess.Popen(
        [
            "pw-cat",
            "--record",
            "--raw",
            "--rate",
            str(RATE),
            "--channels",
            "1",
            "--format",
            "s16",
            "--latency",
            "25ms",
            "-P",
            "stream.capture.sink=true",
            "-",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )

    def _stop(_signum: int, _frame: object) -> None:
        proc.terminate()
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    assert proc.stdout is not None
    nbytes = BLOCK * 2
    unpack = struct.Struct(f"<{BLOCK}h").unpack
    smoothed = [0.0] * BANDS
    peak_env = 0.08

    try:
        while True:
            raw = proc.stdout.read(nbytes)
            if len(raw) < nbytes:
                break
            samples = [s * w / 32768.0 for s, w in zip(unpack(raw), WINDOW)]
            mags = []
            frame_max = 0.0
            for idx, coeff in enumerate(COEFFS):
                s0 = 0.0
                s1 = 0.0
                s2 = 0.0
                for x in samples:
                    s0 = x + coeff * s1 - s2
                    s2 = s1
                    s1 = s0
                power = s1 * s1 + s2 * s2 - coeff * s1 * s2
                # Slight treble lift to match perceptual loudness across bands.
                mag = math.sqrt(max(0.0, power)) / (BLOCK * 0.5) * (1.0 + idx * 0.14)
                mags.append(mag)
                if mag > frame_max:
                    frame_max = mag

            # Gentle automatic gain control so quiet and loud tracks both animate.
            if frame_max > peak_env:
                peak_env = peak_env * 0.82 + frame_max * 0.18
            else:
                peak_env = max(0.03, peak_env * 0.992)

            out = []
            for i, mag in enumerate(mags):
                norm = min(1.0, (mag / max(peak_env, 1e-4)) ** 0.78)
                if norm > smoothed[i]:
                    smoothed[i] = smoothed[i] * 0.35 + norm * 0.65
                else:
                    smoothed[i] = smoothed[i] * 0.78 + norm * 0.22
                out.append(str(int(smoothed[i] * 100.0)))
            sys.stdout.write(";".join(out) + ";\n")
            sys.stdout.flush()
    except (BrokenPipeError, KeyboardInterrupt):
        pass
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            proc.kill()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
