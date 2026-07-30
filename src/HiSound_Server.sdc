// ========================================
// HiSound_Server.sdc — 时序约束（修复问题1：原 PnR 报告 "Timing Constraints File: ---"）
//
// 时钟结构：
//   clk_24_576(24.576M) -> pll_i2s_48k  -> pll_4x_48k(98.304M) -+
//   clk_22_5792(22.5792M)-> pll_i2s_44_1k-> pll_4x_44k1(90.3168M)+-> DCS -> pll_4x
//        -> BUFG(g_pll_4x=pll_4x_g=FAST_CLK) -> 计数器分频 -> bclk(/32) mclk(/8) fsclk(/2048)
//
// 关键：bclk 域(CIC/DC/LPF/PCM输出) 与 FAST_CLK 域(FIR 引擎) 跨时钟，由
//   PDM_TO_PCM 内 3FF 翻转握手(samp_req / fir_done_f)保证安全。声明两域异步，
//   阻止工具对跨域数据/同步器路径做虚假建立保持检查（原 unconstrained 流程的隐患）。
//
// 注意：Gowin PLL IP 通常会从被约束的输入时钟自动传播 clkout 时钟。若本文件的
//   create_generated_clock 与自动生成的同名冲突，删除下方 PLL 段即可，保留
//   分频器段与 set_clock_groups 段。引脚层级名按 i2s_clk_top.v 实例层级。
// ========================================

// ---- 1. 输入晶振（物理互斥，一次只用一路）----
create_clock -name clk_24_576  -period 40.690 [get_ports clk_24_576]   ;// 24.576 MHz
create_clock -name clk_22_5792 -period 44.289 [get_ports clk_22_5792]  ;// 22.5792 MHz
set_clock_groups -logically_exclusive -group {clk_24_576} -group {clk_22_5792}

// ---- 2. PLL 输出（×4）。若 Gowin 已自动生成可删除本段 ----
create_generated_clock -name pll_4x_48k  -multiply_by 4 -source [get_ports clk_24_576]  [get_pins u_pll/pll_48k/clkout]
create_generated_clock -name pll_4x_44k1 -multiply_by 4 -source [get_ports clk_22_5792] [get_pins u_pll/pll_44k1/clkout]
set_clock_groups -logically_exclusive -group {pll_4x_48k} -group {pll_4x_44k1}

// ---- 3. FAST_CLK = pll_4x_g = BUFG(pll_4x)，与选中 PLL 同频 ----
create_generated_clock -name fast_clk -source [get_pins u_clkgen/pll_4x_bufg/I] [get_pins u_clkgen/pll_4x_bufg/O]

// ---- 4. I2S 派生时钟（g_pll_4x 计数器分频 + BUFG）----
create_generated_clock -name bclk  -divide_by 32  -source [get_pins u_clkgen/pll_4x_bufg/O] [get_pins u_clkgen/bclk_bufg/O]
create_generated_clock -name mclk  -divide_by 8   -source [get_pins u_clkgen/pll_4x_bufg/O] [get_pins u_clkgen/mclk_bufg/O]
create_generated_clock -name fsclk -divide_by 2048 -source [get_pins u_clkgen/pll_4x_bufg/O] [get_pins u_clkgen/fsclk_bufg/O]

// ---- 5. CDC：bclk 域 <-> fast_clk(FAST_CLK) 域 异步 ----
// PDM_TO_PCM 用 samp_req(->req_meta/sync/d) 与 fir_done_f(->done_meta/sync/d) 翻转握手
// + 3FF 同步器；跨域路径不参与建立保持检查，避免假失败与亚稳态误判。
set_clock_groups -asynchronous -group {bclk} -group {fast_clk}

// ---- 6. 异步复位路径（pdm_rst_n 由 cs_bin 组合派生，异步释放）----
set_false_path -from [get_ports dev_cs_bin_3863[*]] -to [get_clocks bclk]
set_false_path -from [get_ports dev_cs_bin_switch[*]] -to [get_clocks bclk]
set_false_path -from [get_ports sample_sel_3863] -to [get_clocks fast_clk]
set_false_path -from [get_ports sample_sel_switch] -to [get_clocks fast_clk]
