def to_s(v):
    return v - 0x40000 if v >= 0x20000 else v

mi = []
with open(r"D:\GowinProject\TangNano4k\Project\HiSound_Server\src\mem_init\fir_coeff_128x18.mi") as f:
    for line in f:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        mi.append(to_s(int(line, 16)))

got = []
with open(r"D:\GowinProject\TangNano4k\Project\HiSound_Server\src\mem_init\fir_coeff_init_ram.txt") as f:
    for line in f:
        h = line.split("288'h")[1].rstrip(";\n")
        bits = int(h, 16)
        for i in range(16):
            got.append(to_s((bits >> (i * 18)) & 0x3FFFF))

print("mi vs init", mi == got)
print("center", mi[48], got[48])
for i, (a, b) in enumerate(zip(mi, got)):
    if a != b:
        print("mismatch", i, a, b)
        break
else:
    print("all match")
