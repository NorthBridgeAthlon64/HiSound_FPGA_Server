#!/usr/bin/env python3
"""Generate lowpass CIC-comp FIR .mi + Gowin INIT_RAM lines for fir_coeff_rom."""
import os
import numpy as np
from scipy.signal import firwin2

fs = 48000.0
R = 64.0
Ncic = 3.0
ntaps = 97
# PASS_GAIN=1.3 → +2.3dB 灵敏度；比 FIR_GAIN 6→7(×2=+6dB) 温和，
# 不会把正常语音峰值推进 softclip 压缩区
PASS_GAIN = 1.3
# 抑沙沙：人声主能量 ~0.3–4 kHz；PDM 量化噪声在 5k+ 快速上升
# f_stop 6500→5200：5.2k 以上切零，直接砍掉沙沙最重的频段；f_cap 保留 4k 人声不闷
f_cap = 3600.0
f_stop = 5200.0
HCOMP_CAP = 1.25

nfft = 2048
f = np.linspace(0, fs / 2, nfft, endpoint=False)
f[0] = 1e-6


def sinc(x):
    return np.sin(np.pi * x) / (np.pi * x)


Hcic = (sinc(f / fs) / sinc(f / (R * fs))) ** Ncic
Hcic = np.clip(Hcic, 1e-6, None)
Hcomp = 1.0 / Hcic

boost = np.zeros_like(f)
for i, fi in enumerate(f):
    g = min(Hcomp[i], HCOMP_CAP) * PASS_GAIN
    if fi <= f_cap:
        boost[i] = g
    elif fi < f_stop:
        t = (fi - f_cap) / (f_stop - f_cap)
        boost[i] = g * (1.0 - t)
    else:
        boost[i] = 0.0

freqs = np.linspace(0, 1.0, 256)
desired = np.interp(freqs * (fs / 2), f, boost)
desired[0] = PASS_GAIN
b = firwin2(ntaps, freqs, desired, window=("kaiser", 8.0))
b = b * (PASS_GAIN / np.sum(b))
q15 = np.clip(np.round(b * 32768).astype(int), -32768, 32767)
target = int(round(PASS_GAIN * 32768))
s = int(q15.sum())
if s != 0:
    q15 = np.clip(np.round(q15 * (target / float(s))).astype(int), -32768, 32767)

assert np.all(q15 == q15[::-1]), "FIR must be symmetric for fold MAC"
print(f"sum={q15.sum()} dc={q15.sum()/32768.0:.4f} center={q15[48]}")

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
mem = os.path.join(root, "src", "mem_init")
os.makedirs(mem, exist_ok=True)


def to18(v):
    return int(v) & 0x3FFFF


depth = 128
with open(os.path.join(mem, "fir_coeff_128x18.mi"), "w", newline="\n") as out:
    out.write("#File_format=Hex\n#Address_depth=128\n#Data_width=18\n")
    for i in range(depth):
        v = int(q15[i]) if i < ntaps else 0
        out.write(f"{to18(v):05X}\n")

with open(os.path.join(mem, "fir_coeff_128x16.mi"), "w", newline="\n") as out:
    out.write("#File_format=Hex\n#Address_depth=128\n#Data_width=16\n")
    for i in range(depth):
        v = int(q15[i]) if i < ntaps else 0
        out.write(f"{v & 0xFFFF:04X}\n")

words = [to18(int(q15[i]) if i < ntaps else 0) for i in range(depth)]
init_path = os.path.join(mem, "fir_coeff_init_ram.txt")
with open(init_path, "w", newline="\n") as out:
    for blk in range(8):
        bits = 0
        for i in range(16):
            bits |= words[blk * 16 + i] << (i * 18)
        out.write(f"defparam promx9_inst_0.INIT_RAM_{blk:02d} = 288'h{bits:072X};\n")

print(f"wrote {mem}")
print(f"wrote {init_path}")
