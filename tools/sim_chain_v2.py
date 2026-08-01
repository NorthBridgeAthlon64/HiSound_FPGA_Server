#!/usr/bin/env python3
"""当前版本 pdm_to_pcm.v 的位精确仿真（2026-08-01 版参数）。

链路（与 RTL 逐级对应）：
  PDM bit -> CIC(3阶,OSR=64,>>>6,sat24) -> DC阻断(24bit回绕!) -> 前置LPF(>>3)
  -> sat18(>>>1) -> 97tap FIR(真实系数,(acc>>>15)<<<7,sat32)
  -> softclip(T1=16384,SPAN=16384,SAT=24576,>T2 8:1尾至32767)
  -> 3x 后置LPF(>>2) -> 连续比率扩展器(gt=clamp(env>>>7,8,64),eg 4样点±1)
  -> pack_i2s16

测试：
  A 电平扫描：1kHz 正弦 amp 0.05..1.3 → THD+N、各级削波/回绕计数（找"大声破"）
  B 突发残留：0.5s 大声 + 1.5s 静默 → 突发后 50ms 窗输出 RMS（找"状态残留"）
  C latch 模拟：大声后接 2Hz 极限环 PDM → 输出表现（门控能否压掉）
"""
import os
import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ---- 参数（与 pdm_to_pcm.v 一致）----
OSR = 64
CIC_SHIFT = 6
FIR_IN_SHR = 1
FIR_GAIN = 7
PRE_LPF_SHIFT = 3
POST_LPF_SHIFT = 2
EXP_ATK, EXP_REL = 5, 11
EXP_UNITY_SH, EXP_FLOOR = 7, 8
EXP_SQL_CLOSE, EXP_SQL_OPEN, SQL_HOLD = 2000, 4000, 4800
FIR_TAPS = 97
FS = 48000.0


def sra(v, n):  # Verilog >>> （向负无穷取整的算术移位，numpy >> 语义相同）
    return v >> n


def wrap(v, bits):  # 二进制补码回绕
    m = 1 << bits
    return ((v + (m >> 1)) % m) - (m >> 1)


def wrap24(v):
    return wrap(v, 24)


def sat(v, lo, hi):
    return np.minimum(np.maximum(v, lo), hi)


def load_fir():
    h = []
    with open(os.path.join(ROOT, "src", "mem_init", "fir_coeff_128x18.mi")) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#"):
                v = int(line, 16) & 0x3FFFF
                h.append(v - 0x40000 if v >= 0x20000 else v)
    return np.array(h[:FIR_TAPS], dtype=np.int64)


# ---- 2 阶 ΣΔ PDM 编码器（模拟麦克风）----
def sd2_encode(x, osr=OSR):
    held = np.repeat(np.clip(x, -1.2, 1.2), osr)  # 允许轻微过载驱动
    n = len(held)
    bits = np.empty(n, dtype=np.int64)
    s1 = s2 = fb = 0.0
    for i in range(n):
        e = held[i] - fb
        s1 += 0.5 * e
        s2 += 0.5 * s1 + 0.5 * e
        b = 1 if s2 >= 0 else -1
        fb = float(b)
        bits[i] = b
    return bits


# ---- CIC：积分器累加(wrap32) + 抽取 + 梳状差分(wrap32)，>>>6，sat24 ----
def cic_decimate(bits):
    w32 = lambda v: wrap(v, 32)
    int1 = w32(np.cumsum(bits))
    int2 = w32(np.cumsum(int1))
    int3 = w32(np.cumsum(int2))
    d = int3[OSR - 1::OSR]
    d = np.concatenate([[0], d])  # z 寄存器初值 0
    c1 = w32(np.diff(d))
    c1 = np.concatenate([[0], c1])
    c2 = w32(np.diff(c1))
    c2 = np.concatenate([[0], c2])
    c3 = w32(np.diff(c2))
    return sat(sra(c3, CIC_SHIFT), -8388608, 8388607)  # cic_cap (sat24)


# ---- DC 阻断 + 前置 LPF（24bit 回绕语义；含移位死区保底修复）----
def dc_and_prelpf(cic):
    n = len(cic)
    dc = np.empty(n, dtype=np.int64)
    x1 = y1 = 0
    for i, x in enumerate(cic):
        leak = sra(y1, 8)
        if y1 > 0 and leak == 0:  # 死区保底：正残余至少 -1/样点
            leak = 1
        y = wrap24((x - x1) + (y1 - leak))
        x1, y1 = x, y
        dc[i] = y
    p = np.empty(n, dtype=np.int64)
    s = 0
    for i, x in enumerate(dc):
        stp = sra(x - s, PRE_LPF_SHIFT)
        if x > s and stp == 0:
            stp = 1
        s = wrap24(s + stp)
        p[i] = s
    return dc, p


# ---- FIR + 增益 ----
def fir_run(p, h):
    x = sat(sra(p, FIR_IN_SHR), -131072, 131071)  # sat18
    n_sat18 = int(np.sum(np.abs(sra(p, FIR_IN_SHR)) > 131071))
    acc = np.convolve(x, h).astype(np.int64)[:len(x)]
    y = acc >> 15
    y = sat(y << FIR_GAIN, -2147483648, 2147483647)  # fir_gain_sat
    return y, x, n_sat18


# ---- softclip（含 8:1 渐近尾）----
def softclip(x):
    T1, SPAN, SAT, T2 = 16384, 16384, 24576, 32768
    ax = np.abs(x)
    y = x.copy()
    m2 = (ax > T1) & (ax <= T2)
    d = ax[m2] - T1
    mag = T1 + d - ((d * d) >> 15)
    mag = np.minimum(mag, SAT)
    y[m2] = np.sign(x[m2]) * mag
    m3 = ax > T2
    mag3 = np.minimum(SAT + ((ax[m3] - T2) >> 3), 32767)
    y[m3] = np.sign(x[m3]) * mag3
    return y.astype(np.int64), int(np.sum(m3))


# ---- 3x 后置 LPF + 扩展器 + pack ----
def post_chain(fy):
    n = len(fy)
    out = np.empty(n, dtype=np.int64)
    env_hist = np.empty(n, dtype=np.int64)
    gt_hist = np.empty(n, dtype=np.int64)
    l1 = l2 = l3 = 0
    env = 0
    eg = EXP_FLOOR
    tick = 0
    sql_cnt = 0
    sc, _ = softclip(fy)
    for i in range(n):
        t = sc[i]
        l1 = wrap24(l1 + sra(t - l1, POST_LPF_SHIFT))
        l2 = wrap24(l2 + sra(l1 - l2, POST_LPF_SHIFT))
        c = wrap24(l3 + sra(l2 - l3, POST_LPF_SHIFT))
        l3 = c
        mx = abs(c)
        if mx > env:
            env = env + sra(mx - env, EXP_ATK)
        else:
            dec = sra(env - mx, EXP_REL)
            if dec == 0:
                dec = 1
            env = env - dec
        gt = env >> EXP_UNITY_SH
        gt = 64 if gt > 64 else (EXP_FLOOR if gt < EXP_FLOOR else gt)
        # 硬静噪：env<CLOSE 累计 HOLD 样点 → gt=0 真零；env>OPEN 解锁
        if env >= EXP_SQL_OPEN:
            sql_cnt = 0
        elif env < EXP_SQL_CLOSE and sql_cnt < SQL_HOLD:
            sql_cnt += 1
        if sql_cnt >= SQL_HOLD:
            gt = 0
        tick = (tick + 1) & 3
        if tick == 3:
            eg += 1 if eg < gt else (-1 if eg > gt else 0)
        ge = sat((c * eg) >> 6, -8388608, 8388607)
        out[i] = sat(ge, -32768, 32767)
        env_hist[i] = env
        gt_hist[i] = gt
    return out, env_hist, gt_hist


def thd_plus_n(sig, fund=1000.0):
    sig = sig.astype(np.float64)
    w = np.hanning(len(sig))
    P = np.abs(np.fft.rfft(sig * w)) ** 2
    f = np.fft.rfftfreq(len(sig), 1 / FS)
    b = np.argmin(np.abs(f - fund))
    m = np.zeros_like(P, bool)
    m[max(0, b - 2):b + 3] = True
    pf = P[m].sum()
    pn = P.sum() - pf - P[0]
    return np.sqrt(pn / pf) * 100 if pf > 0 else 0.0


def run(bits):
    cic = cic_decimate(bits)
    dc, p = dc_and_prelpf(cic)
    h = load_fir()
    fy, x18, n_sat18 = fir_run(p, h)
    out, env, gt = post_chain(fy)
    n_cicsat = int(np.sum(np.abs(cic) >= 8388607))
    _, n_tail = softclip(fy)
    return dict(cic=cic, dc=dc, p=p, x18=x18, fy=fy, out=out,
                env=env, gt=gt, n_sat18=n_sat18, n_cicsat=n_cicsat, n_tail=n_tail)


def main():
    print("=" * 72)
    print("A. 电平扫描（1kHz 正弦 0.3s，经 ΣΔ->PDM 全链路）")
    print("-" * 72)
    print(f"{'amp':>5} {'out_rms':>9} {'THD+N':>7} {'sat18':>6} {'cicSAT':>6} {'tail':>5} {'fy_max':>8}")
    for a in [0.05, 0.2, 0.5, 0.8, 1.0, 1.15, 1.3]:
        t = np.arange(int(FS * 0.3)) / FS
        sig = a * np.sin(2 * np.pi * 1000 * t)
        r = run(sd2_encode(sig))
        o = r['out'][96:]
        rms = 20 * np.log10(np.sqrt(np.mean(o.astype(float) ** 2)) / 32768 + 1e-9)
        thd = thd_plus_n(o)
        print(f"{a:5.2f} {rms:8.1f}dB {thd:6.2f}% {r['n_sat18']:6d} {r['n_cicsat']:6d} "
              f"{r['n_tail']:5d} {int(np.max(np.abs(r['fy']))):8d}")

    print("=" * 72)
    print("B. 突发残留（0.5s amp=1.0 大声 + 1.5s 静默）")
    print("-" * 72)
    t1 = np.arange(int(FS * 0.5)) / FS
    sig = np.concatenate([np.sin(2 * np.pi * 800 * t1), np.zeros(int(FS * 1.5))])
    r = run(sd2_encode(sig))
    o = r['out']
    for k in range(10):
        seg = o[int(FS * (0.5 + 0.05 * k)):int(FS * (0.55 + 0.05 * k))]
        rms = np.sqrt(np.mean(seg.astype(float) ** 2))
        print(f"  突发后 {k*50:3d}~{k*50+50:3d}ms: 输出 RMS={rms:8.1f}  env={r['env'][int(FS*(0.52+0.05*k))]:8d}")

    print("=" * 72)
    print("C. latch 模拟（0.3s 大声后，麦克风输出 2Hz 极限环：密度 0.5±0.45 方波）")
    print("-" * 72)
    t_a = np.arange(int(FS * 0.3)) / FS
    loud = np.sin(2 * np.pi * 800 * t_a)
    n_latch = int(FS * 1.0)
    sq = np.sign(np.sin(2 * np.pi * 2.0 * np.arange(n_latch) / FS))
    latch_density = 0.9 * sq  # 极限环：±0.9 的大幅密度摆动（等效低频砰砰）
    bits_loud = sd2_encode(loud)
    bits_latch = np.repeat((latch_density > 0).astype(np.int64) * 2 - 1, OSR)
    bits = np.concatenate([bits_loud, bits_latch])
    r = run(bits)
    o = r['out'][int(FS * 0.3):]
    seg_rms = [np.sqrt(np.mean(o[k * 480:(k + 1) * 480].astype(float) ** 2))
               for k in range(len(o) // 480)]
    print("  latch 期间每 10ms 输出 RMS:", [f"{v:.0f}" for v in seg_rms[:20]])
    print(f"  latch 期间 env 范围: {int(r['env'][int(FS*0.3):].min())} ~ {int(r['env'][int(FS*0.3):].max())}")
    print(f"  latch 期间 gt  范围: {int(r['gt'][int(FS*0.3):].min())} ~ {int(r['gt'][int(FS*0.3):].max())}")

    print("=" * 72)
    print("D. 关键中间量级（amp=1.0 稳态）")
    t = np.arange(int(FS * 0.3)) / FS
    r = run(sd2_encode(np.sin(2 * np.pi * 1000 * t)))
    for k in ['cic', 'dc', 'p', 'x18', 'fy', 'out']:
        v = r[k][96:]
        print(f"  {k:4s}: max|.|={int(np.max(np.abs(v))):9d}  rms={np.sqrt(np.mean(v.astype(float)**2)):9.1f}")


if __name__ == "__main__":
    main()
