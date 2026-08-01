# HiSound_Server timing constraints (Gowin)
# 输入晶振 + 明确约束 pll_4x / bclk 到真实频率。
# 目的：阻止工具把内部 bclk 错误按 50MHz 分析（报告里 bclk_int 出现 setup 违例）。

create_clock -name clk_24_576 -period 40.690 [get_ports {clk_24_576}]
create_clock -name clk_22_5792 -period 44.290 [get_ports {clk_22_5792}]

# 快钟：DCS 输出后的 pll_4x，目标 98.304MHz
create_clock -name pll_4x -period 10.172 [get_nets {pll_4x}]

# 慢钟：bclk = pll_4x / 32 = 3.072MHz
create_clock -name bclk -period 325.521 [get_nets {bclk}]

# 快/慢钟之间按 CDC 处理（设计已有握手）
set_clock_groups -asynchronous -group {pll_4x} -group {bclk}

# 低频选择/片选 IO 不约束
set_false_path -from [get_ports {sample_sel_switch sample_sel_3863}]
set_false_path -from [get_ports {dev_cs_bin_switch[*] dev_cs_bin_3863[*]}]
