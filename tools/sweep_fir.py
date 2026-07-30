#!/usr/bin/env python3
"""Sweep FIR passband to choose f_cap: voice presence vs high-freq hiss trade-off.

Synthesizes 97-tap CIC-comp FIRs (same algorithm as gen_fir_coeff_mi.py) for a
set of f_cap values, runs the softclip chain with each, and measures:
  - voice band  300-3400 Hz energy (should stay high)
  - presence    3400-6500 Hz energy (consonant clarity / "air")
  - hiss band    6500-20000 Hz energy (should stay low)
  - 1 kHz THD+N @ amp=0.5 (distortion, must not regress)
Also reports stopband attenuation of the FIR itself at the first alias (48k - 6k).
"""
import os
import numpy as np
from scipy.signal import firwin2

import sim_pdm_chain as M

FS = M.FS_OUT
R = 64.0
NCIC = 3.0
NTAPS = 97
HCOMP_CAP = 1.15


def design_fir(f_cap, f_stop, pass_gain=1.0):
    nfft = 2048
    f = np.linspace(0, FS / 2, nfft, endpoint=False)
    f[0] = 1e-6

    def sinc(x):
        return np.sin(np.pi * x) / (np.pi * x)

    Hcic = (sinc(f / FS) / sinc(f / (R * FS))) ** NCIC
    Hcic = np.clip(Hcic, 1e-6, None)
    Hcomp = 1.0 / Hcic
    boost = np.zeros_like(f)
    for i, fi in enumerate(f):
        g = min(Hcomp[i], HCOMP_CAP) * pass_gain
        if fi <= f_cap:
            boost[i] = g
        elif fi < f_stop:
            t = (fi - f_cap) / (f_stop - f_cap)
            boost[i] = g * (1.0 - t)
        else:
            boost[i] = 0.0
    freqs = np.linspace(0, 1.0, 256)
    desired = np.interp(freqs * (FS / 2), f, boost)
    desired[0] = pass_gain
    b = firwin2(NTAPS, freqs, desired, window=("kaiser", 8.0))
    b = b * (pass_gain / np.sum(b))
    q15 = np.clip(np.round(b * 32768).astype(int), -32768, 32767)
    s = int(q15.sum())
    if s != 0:
        q15 = np.clip(np.round(q15 * (32768 / float(s))).astype(int), -32768, 32767)
    return q15


def band_energy(out, lo, hi):
    O = np.fft.rfft(out.astype(np.float64))
    f = np.fft.rfftfreq(len(out), 1 / FS)
    P = np.abs(O) ** 2
    return 10 * np.log10(P[(f >= lo) & (f <= hi)].sum() + 1e-9)


def fir_response(h):
    # magnitude at 1k, 3.4k, 6k, and first-alias ~42k-ish (out of band)
    w = np.fft.rfft(h, n=8192)
    mag = np.abs(w)
    fr = np.fft.rfftfreq(8192, 1 / FS)
    return {fr_target: 20 * np.log10(mag[np.argmin(np.abs(fr - fr_target))] + 1e-9)
            for fr_target in (1000, 3400, 6000, 8000, 12000)}


def main():
    # speech proxy: 300-3400 bandlimited noise ( voiced content )
    rng = np.random.default_rng(7)
    white = rng.standard_normal(int(FS * 0.5))
    X = np.fft.rfft(white)
    f = np.fft.rfftfreq(len(white), 1 / FS)
    X[(f < 300) | (f > 3400)] = 0
    vb = np.fft.irfft(X, n=len(white))
    vb = 0.5 * vb / (np.max(np.abs(vb)) + 1e-9)

    # a cleaner "presence" test: 5 kHz tone (sibilant-ish region)
    t = np.arange(int(FS * 0.3)) / FS
    sib = 0.2 * np.sin(2 * np.pi * 5000 * t)

    print(f"{'f_cap':>6} {'f_stop':>7} | {'voice':>7} {'pres3400-6500':>14} "
          f"{'hiss6500-20k':>13} {'1k THD%':>9} | {'FIR@3.4k':>9} {'@6k':>7} {'@8k':>7}")
    print("-" * 90)
    rows = []
    for f_cap, f_stop in [(3200, 5200), (4500, 6500), (5500, 7500), (6000, 8000)]:
        h = design_fir(f_cap, f_stop)
        # monkey-patch M.load_fir to return our design
        M.load_fir = lambda hh=h: np.array(hh, dtype=np.int64)
        out_vb = M.run_chain(vb, clipper="softclip", inject="pdm")[64:]
        ev = band_energy(out_vb, 300, 3400)
        ep = band_energy(out_vb, 3400, 6500)
        eh = band_energy(out_vb, 6500, 20000)
        out_t = M.run_chain(M.tone(1000.0, 0.3, 0.5), clipper="softclip", inject="cic")[64:]
        thd, _ = M.thd_plus_n(out_t)
        fr = fir_response(h)
        print(f"{f_cap:>6} {f_stop:>7} | {ev:>7.1f} {ep:>14.1f} {eh:>13.1f} {thd:>9.2f} | "
              f"{fr[3400]:>8.1f}dB {fr[6000]:>6.1f}dB {fr[8000]:>6.1f}dB")
        rows.append((f_cap, f_stop, ev, ep, eh, thd, fr[6000]))

    print("\nReading guide:")
    print(" - voice(300-3400): higher = louder voiced content (want stable/high)")
    print(" - pres(3400-6500): higher = consonant clarity/air (want some)")
    print(" - hiss(6500-20k):  higher = high-freq noise (want low)")
    print(" - FIR@6k/8k: stopband attenuation; <6kHz fir @6k is in transition")


if __name__ == "__main__":
    main()
