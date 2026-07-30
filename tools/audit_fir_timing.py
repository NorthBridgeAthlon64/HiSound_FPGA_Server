#!/usr/bin/env python3
"""Audit FIR cycle budget, ROM symmetry, INIT vs MI."""
def to_s(v):
    return v - 0x40000 if v >= 0x20000 else v

mi = []
with open(r"D:\GowinProject\TangNano4k\Project\HiSound_Server\src\mem_init\fir_coeff_128x18.mi") as f:
    for line in f:
        line = line.strip()
        if line and not line.startswith("#"):
            mi.append(to_s(int(line, 16)))

sym_ok = all(mi[i] == mi[96 - i] for i in range(97))
got = []
with open(r"D:\GowinProject\TangNano4k\Project\HiSound_Server\src\mem_init\fir_coeff_init_ram.txt") as f:
    for line in f:
        h = line.split("288'h")[1].rstrip(";\n")
        bits = int(h, 16)
        for i in range(16):
            got.append(to_s((bits >> (i * 18)) & 0x3FFFF))

# FSM: WRITE + 49*(ADDR+LAT+CAPT+MAC+HOLD+ACC) + OUT+DONE
cycles = 1 + 49 * 6 + 2
budget = 64 * 32  # bclk period in pll clocks
print(f"ROM_symmetric={sym_ok} center={mi[48]}")
print(f"MI_vs_INIT={mi == got}")
print(f"FIR_cycles~={cycles} budget={budget} margin={budget - cycles}")
print(f"ok_throughput={cycles < budget}")
