#!/usr/bin/env python3
"""Bit-exact Python model of the PDM->I2S DSP chain in pdm_to_pcm.v.

Replicates (signed shifts, saturations, CIC decimation timing, FIR with the
real on-disk coefficients, post-LPF, I2S pack) so before/after optimization
metrics are trustworthy. Two limiters selectable:
  clipper='compress16'  -> current buggy soft-limiter (baseline)
  clipper='softclip'    -> proposed piecewise-quadratic soft-limiter (fix)

Two injection modes:
  inject='pdm'         -> float audio -> 2nd-order sigma-delta -> full chain
  inject='cic'          -> inject signed sine directly at cic_cap (isolates
                           downstream nonlinearity for clean THD measurement)

Metrics: RMS, THD+N, noise floor, clipping-sample count, |dy| step stats.
Run:  python tools/sim_pdm_chain.py
"""
import os
import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MEM = os.path.join(ROOT, "src", "mem_init")

# ---- design parameters (mirror pdm_to_pcm.v localparams) ----
OSR = 64
CIC_W = 32
CIC_SHIFT = 6
FIR_IN_SHR = 3
FIR_GAIN = 7
PRE_LPF_SHIFT = 2
POST_LPF_SHIFT = 1
FIR_TAPS = 97
FS_OUT = 48000.0


# ---------------- signed helpers (Verilog semantics) ----------------
def sra(v, n):
    """Verilog >>> : arithmetic shift right, trunc toward -inf (signed)."""
    if v >= 0:
        return v >> n
    return -((-v) >> n)


def sat(v, lo, hi):
    return lo if v < lo else (hi if v > hi else v)


def sat24(x):
    return sat(x, -8388608, 8388607)


def sat18(x):
    return sat(x, -131072, 131071)


def sat32(x):
    return sat(x, -2147483648, 2147483647)


# ---------------- FIR coefficients ----------------
def _to_s18(v):
    v &= 0x3FFFF
    return v - 0x40000 if v >= 0x20000 else v


def load_fir():
    h = []
    with open(os.path.join(MEM, "fir_coeff_128x18.mi")) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#"):
                h.append(_to_s18(int(line, 16)))
    return np.array(h[:FIR_TAPS], dtype=np.int64)


# ---------------- limiters ----------------
def compress16(x):
    """Bit-exact model of pdm_to_pcm.v compress16 (BUGGY: 4 fold-backs)."""
    v = int(x)
    a = v if v >= 0 else -v
    if a > 524287:
        v = sra(v, 5)
    elif a > 131071:
        v = sra(v, 3)
    elif a > 49151:
        v = sra(v, 2)
    elif a > 28672:
        v = sra(v, 1)

    def knee(v, thr, sh):
        if v > thr:
            return thr + sra(v - thr, sh)
        if v < -thr:
            return -thr - sra((-v) - thr, sh)
        return v

    v = knee(v, 12288, 1)
    v = knee(v, 20480, 2)
    v = knee(v, 28672, 3)
    return sat(v, -32768, 32767)


def softclip(x):
    """Proposed piecewise-quadratic soft-limiter.

    Linear for |x|<=T1; quadratic (slope 1->0) on [T1,T2]; hard-saturate above.
    Continuous value AND derivative, monotonic, no fold-back.
    T1=24575 (~-2.5dBFS), T2-T1=16384(=2^14), saturates at 32767.
    """
    T1 = 24575
    SPAN = 16384  # 2^14
    T2 = T1 + SPAN
    x = int(x)
    ax = x if x >= 0 else -x
    if ax <= T1:
        y = x
    elif ax <= T2:
        d = ax - T1            # [0, 16384]
        d2 = d * d             # <= 2^28
        mag = T1 + d - (d2 >> 15)
        y = mag if x >= 0 else -mag
    else:
        y = 32767 if x >= 0 else -32768
    return sat(y, -32768, 32767)


CLIPPERS = {"compress16": compress16, "softclip": softclip}


# ---------------- sigma-delta PDM encoder ----------------
def sd2_encode(x, osr=OSR):
    """2nd-order CIFB sigma-delta -> ±1 PDM bitstream at osr*len(x) rate.

    Conservative/stable gains; produces realistic shaped quantization noise.
    x: float in [-1, 1].
    """
    n = len(x) * osr
    # upsample by zero-order hold (the input is held over osr PDM cycles)
    held = np.repeat(np.clip(x, -1.0, 1.0), osr)
    bits = np.empty(n, dtype=np.int8)
    s1 = 0.0
    s2 = 0.0
    fb = 0.0
    # gains (stable CIFB, one noise-zero pair, ~OSR^? SNR growth)
    c1, c2, a = 0.5, 0.5, 0.5
    for i in range(n):
        e = held[i] - fb
        s1 += c1 * e
        s2 += c2 * s1 + a * e
        bit = 1 if s2 >= 0 else -1
        fb = 1.0 if bit > 0 else -1.0
        bits[i] = bit
    return bits  # ±1


# ---------------- DSP chain ----------------
def cic_decimate(pdm_bits, osr=OSR):
    """3-stage CIC + decimate by osr. Returns cic_cap (int32 array at Fs_out)."""
    pdm = pdm_bits.astype(np.int64)
    int1 = np.int64(0); int2 = np.int64(0); int3 = np.int64(0)
    z1 = np.int64(0); z2 = np.int64(0); z3 = np.int64(0)
    out = []
    cnt = 0
    for b in pdm:
        s = np.int64(b)  # pdm_s = b ? +1 : -1  (b already ±1)
        new1 = int1 + s
        new2 = int2 + int1
        new3 = int3 + int2
        if cnt == osr - 1:
            c1 = int3 - z1
            c2 = c1 - z2
            c3 = c2 - z3
            cap = sat24(sra(c3, CIC_SHIFT))
            z1 = int3; z2 = c1; z3 = c2
            out.append(cap)
            cnt = 0
        else:
            cnt += 1
        int1, int2, int3 = new1, new2, new3
    return np.array(out, dtype=np.int64)


def dc_remove(cic):
    """DC-blocking IIR: dc=(x-x1)+(y1-y1>>8)."""
    x1 = 0; y1 = 0
    out = np.empty_like(cic)
    for i, x in enumerate(cic):
        y = (int(x) - x1) + (y1 - sra(y1, 8))
        x1 = int(x); y1 = y
        out[i] = y
    return out


def pre_lpf(dc):
    s = POST_LPF_SHIFT  # placeholder; uses PRE_LPF_SHIFT
    s = PRE_LPF_SHIFT
    y = 0
    out = np.empty_like(dc)
    for i, x in enumerate(dc):
        y = y + sra(int(x) - y, s)
        out[i] = y
    return out


def fir_filter(x, h):
    """Symmetric FIR + gain, matching fir_gain_sat: y=sat32((sum>>15)<<7)."""
    N = len(h)
    pad = np.zeros(N - 1, dtype=np.int64)
    xp = np.concatenate([pad, x.astype(np.int64)])
    # direct convolution (mathematically == the fold MAC; sat18 rarely trips)
    acc = np.zeros(len(x), dtype=np.int64)
    for k in range(len(x)):
        seg = xp[k:k + N][::-1]
        acc[k] = int(np.sum(seg * h))
    y = np.array([sat32(sra(int(a), 15) << FIR_GAIN) for a in acc], dtype=np.int64)
    return y


def post_lpf(y, clipper_fn, shifts=POST_LPF_SHIFT):
    """4-stage one-pole post-LPF + clipper + pack_i2s16."""
    l1 = l2 = l3 = l4 = 0
    out = np.empty(len(y), dtype=np.int64)
    for i, v in enumerate(y):
        t = clipper_fn(int(v))
        a = l1 + sra(t - l1, shifts)
        b = l2 + sra(a - l2, shifts)
        c = l3 + sra(b - l3, shifts)
        d = l4 + sra(c - l4, shifts)
        l1, l2, l3, l4 = a, b, c, d
        out[i] = sat(d, -32768, 32767)  # int16 value (pack_i2s16 low byte = 0)
    return out


def run_chain(audio_float, clipper="compress16", inject="pdm"):
    """End-to-end. Returns int16 PCM output array at Fs_out."""
    fn = CLIPPERS[clipper]
    if inject == "pdm":
        pdm = sd2_encode(audio_float)
        cic = cic_decimate(pdm)
    elif inject == "cic":
        # inject directly at cic_cap: scale float [-1,1] to CIC full-scale
        cic = np.round(audio_float * 4096.0).astype(np.int64)
    else:
        raise ValueError(inject)
    dc = dc_remove(cic)
    p = pre_lpf(dc)
    s18 = np.array([sat18(sra(int(v), FIR_IN_SHR)) for v in p], dtype=np.int64)
    h = load_fir()
    fy = fir_filter(s18, h)
    pcm = post_lpf(fy, fn)
    return pcm


# ---------------- metrics ----------------
def thd_plus_n(sig, fs=FS_OUT, fund=1000.0):
    sig = sig.astype(np.float64)
    n = len(sig)
    w = np.hanning(n)
    X = np.fft.rfft(sig * w)
    P = np.abs(X) ** 2
    freqs = np.fft.rfftfreq(n, 1.0 / fs)
    fbin = np.argmin(np.abs(freqs - fund))
    # fundamental +/- 2 bins (window spread)
    fund_mask = np.zeros_like(P, dtype=bool)
    fund_mask[max(0, fbin - 2):fbin + 3] = True
    p_fund = P[fund_mask].sum()
    p_noise = P.sum() - p_fund  # excludes fundamental band, includes DC->skip DC
    p_noise -= P[0]  # drop DC
    if p_fund <= 0:
        return 0.0, -999.0
    thd = np.sqrt(p_noise / p_fund) * 100.0
    return thd, 20 * np.log10(thd / 100.0 + 1e-12)


def noise_floor(sig):
    return 20 * np.log10(np.sqrt(np.mean(sig.astype(np.float64) ** 2)) + 1e-9) \
        - 20 * np.log10(32768.0)


def clip_stats(sig):
    s = np.asarray(sig)
    n_sat = int(np.sum((s >= 32767) | (s <= -32768)))
    dy = np.diff(s.astype(np.int64))
    big = int(np.sum(np.abs(dy) > 1000))
    return n_sat, big, int(np.max(np.abs(dy)))


# ---------------- test signals ----------------
def tone(freq, dur_s, amp, fs=FS_OUT):
    t = np.arange(int(fs * dur_s)) / fs
    return amp * np.sin(2 * np.pi * freq * t)


def main():
    h = load_fir()
    print(f"FIR: taps={len(h)} sum={int(h.sum())} dc_gain={int(h.sum())/32768:.4f}x")
    print(f"  loop gain in->fir_y = x * {int(h.sum())}/256 = {int(h.sum())/256:.3f}x\n")

    amps = [0.1, 0.5, 0.8, 0.95, 1.0, 1.15]
    rows = []
    for clipper in ("compress16", "softclip"):
        print(f"=== clipper={clipper} ===")
        for a in amps:
            # inject directly at cic_cap for clean THD isolation
            sig = tone(1000.0, 0.3, a)
            out = run_chain(sig, clipper=clipper, inject="cic")
            # drop 2 FIR-group-delay warmup (97 taps ~ 1ms)
            out = out[64:]
            rms = np.sqrt(np.mean(out.astype(np.float64) ** 2))
            rms_db = 20 * np.log10(rms / 32768 + 1e-9)
            thd, thd_db = thd_plus_n(out)
            n_sat, n_big, maxdy = clip_stats(out)
            rows.append((clipper, a, rms_db, thd, n_sat, n_big, maxdy))
            print(f"  amp={a:.2f}  rms={rms_db:6.2f}dBFS  THD+N={thd:5.2f}%  "
                  f"sat={n_sat:4d}  bigjump(>1000)={n_big:4d}  max|dy|={maxdy:5d}")

    # noise floor: idle input through full SD+CIC chain
    print("\n=== noise floor (idle, full SD+CIC chain) ===")
    for clipper in ("compress16", "softclip"):
        sig = np.zeros(int(FS_OUT * 0.3))
        out = run_chain(sig, clipper=clipper, inject="pdm")[64:]
        print(f"  {clipper:10s} idle rms = {noise_floor(out):6.2f} dBFS")

    # voice-band verification: 300-3400 bandlimited noise (speech proxy)
    print("\n=== voice-band gain (300-3400Hz speech proxy, amp=0.5) ===")
    for clipper in ("compress16", "softclip"):
        rng = np.random.default_rng(7)
        white = rng.standard_normal(int(FS_OUT * 0.5))
        # bandlimit 300-3400
        X = np.fft.rfft(white)
        f = np.fft.rfftfreq(len(white), 1 / FS_OUT)
        X[(f < 300) | (f > 3400)] = 0
        vb = np.fft.irfft(X, n=len(white))
        vb = 0.5 * vb / (np.max(np.abs(vb)) + 1e-9)
        out = run_chain(vb, clipper=clipper, inject="pdm")[64:]
        # measure energy in 300-3400 (should be preserved) vs >3400 (hiss)
        O = np.fft.rfft(out.astype(np.float64)); f = np.fft.rfftfreq(len(out), 1 / FS_OUT)
        P = np.abs(O) ** 2
        e_voice = P[(f >= 300) & (f <= 3400)].sum()
        e_hiss = P[(f > 3400) & (f <= 20000)].sum()
        print(f"  {clipper:10s} voice(300-3400)={10*np.log10(e_voice+1e-9):6.1f}dB  "
              f"hiss(3400-20k)={10*np.log10(e_hiss+1e-9):6.1f}dB  "
              f"ratio={10*np.log10((e_voice+1e-9)/(e_hiss+1e-9)):5.1f}dB")

    # save comparison plot
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        fig, ax = plt.subplots(2, 1, figsize=(9, 7))
        # transfer functions
        xs = np.arange(-70000, 70000, 8)
        ax[0].plot(xs, [compress16(int(x)) for x in xs], label="compress16 (buggy)", lw=1)
        ax[0].plot(xs, [softclip(int(x)) for x in xs], label="softclip (fix)", lw=1)
        ax[0].set_title("Limiter transfer function")
        ax[0].set_xlabel("fir_y (in)"); ax[0].set_ylabel("out (int16)")
        ax[0].legend(); ax[0].grid(True, alpha=0.3)
        # 1kHz @ amp=1.0 output waveform snippet
        sig = tone(1000.0, 0.02, 1.0)
        for clipper, style in (("compress16", "r-"), ("softclip", "g-")):
            out = run_chain(sig, clipper=clipper, inject="cic")[64:64 + 200]
            ax[1].plot(out, style, label=clipper, lw=1)
        ax[1].set_title("1 kHz @ amp=1.0 output (200 samples)")
        ax[1].set_xlabel("sample"); ax[1].legend(); ax[1].grid(True, alpha=0.3)
        fig.tight_layout()
        out_png = os.path.join(ROOT, "tools", "limiters_compare.png")
        fig.savefig(out_png, dpi=110)
        print(f"\nsaved plot: {out_png}")
    except Exception as e:
        print(f"(plot skipped: {e})")


if __name__ == "__main__":
    main()
