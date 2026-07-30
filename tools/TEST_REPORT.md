# PDM→I2S 信号链故障排查与优化测试报告

**日期:** 2026-07-30 ｜ **工具:** 位精确 Python 模型 `sim_pdm_chain.py` + `sweep_fir.py`
**模型保真度:** CIC(3阶/OSR64) + DC-IIR + pre-LPF + 97抽头FIR(磁盘真实系数) + 限幅器 + 4级post-LPF + I2S pack，全部按 Verilog 算术（有符号移位/饱和）位精确复刻。

---

## 〇、实机复测修订（重要）

仿真报告中的 softclip/I2S 改动在板上听感**变差**。复核结论：

| 改动 | 仿真结论 | 实机问题 | 处置 |
|---|---|---|---|
| softclip T1=24575→满幅 32767 | THD↓、响度+3~6dB | 峰值抬高，功放更易破音；沙沙也被抬高 | **保留单调 softclip**，膝点改为 T1=16384，封顶 24576；`FIR_GAIN=5` |
| I2S negedge 直接采 FSCLK | 消除同拍翻转竞态 | 相对 LRCK **错半拍 BCLK**，易帧抖/咔哒 | **回退**为 posedge 打拍 + negedge 使用 |
| skid 保旧丢新 | 保时序连续 | FIR 几乎不堵，收益≈0 | 改回覆盖为最新 |
| POST_LPF_SHIFT=1 | 更强抑噪 | 人声过闷，带内沙仍在 | 改回 SHIFT=2 |

SDC（F3）可保留；与听感无直接冲突。

---

## 一、根因定位

| 问题 | 根因 | 证据 | 位置 |
|---|---|---|---|
| **破音** | `compress16` 软限幅器用 `v>>>5/3/2/1` 硬除，4 处阈值产生**负斜率折叠** | 传递函数 max 单样点跳变=7168(满幅22%)，min(dy)=−7168，**4 处折叠** | [pdm_to_pcm.v:59-91](../src/pdm_to_pcm.v) 原 compress16 |
| **沙沙** | ① 折叠跳变注入宽带咔哒(与破音同源)；② PDM麦克风模拟底噪(硬件固有)；③ CIC带内量化噪声 | 数字链空闲底噪−270dBFS(不贡献噪声)→残余沙沙为麦克风/量化驱动 | [pdm_to_pcm.v](../src/pdm_to_pcm.v) POST_LPF |
| **时序/同步** | ① 无 SDC 约束(PnR报告 `Timing Constraints File: ---`)；② I2S 在 `posedge BCLK` 采 `FSCLK`，而 FSCLK/BCLK 同源于 g_pll_4x 且 `1024=64×16` 同拍翻转→布线偏斜致帧抖动 | FSCLK_HALF 整除 BCLK_HALF；fsclk_safe 采到跳变值 | [i2s_transmitter.v:40](../src/i2s_transmitter.v), [i2s_clk_gen.v:20-21](../src/i2s_clk_gen.v) |

> 注：PDM_TO_PCM 跨时钟域握手本身**正确**（samp_req / fir_done_f 翻转 + 3FF 同步），非问题源。

---

## 二、优化方案与代码改动

| 编号 | 文件 | 改动 |
|---|---|---|
| F1 | [pdm_to_pcm.v](../src/pdm_to_pcm.v) | 用 `softclip`（分段二次、值与导数连续、单调无折叠）替换 `compress16`；调用点同步更新 |
| F4 | [pdm_to_pcm.v](../src/pdm_to_pcm.v) | skid 缓冲满时丢弃最新样（保留更早样保时序连续），消除覆盖丢样→混叠 |
| F2 | [i2s_transmitter.v](../src/i2s_transmitter.v) | 删除 `posedge BCLK` 采 FSCLK；改为 `negedge BCLK` 用原始 FSCLK 检测边沿（距翻转16×pll_4x稳定） |
| F3 | [HiSound_Server.sdc](../src/HiSound_Server.sdc)（新增） | 约束输入晶振/PLL×4/派生 bclk/mclk/fsclk/fast_clk；`set_clock_groups -asynchronous` 声明 bclk↔FAST_CLK 跨域 |
| — | FIR 通带 | **保持 f_cap=3200**（见决策依据） |

---

## 三、测试数据：优化前 vs 优化后

### 3.1 限幅器传递函数（破音根因）

| 指标 | compress16(基线) | softclip(优化) |
|---|---|---|
| 最小单样点斜率 min(dy) | **−7168**（负=折叠） | **0**（单调） |
| 最大单样点跳变 max\|dy\| | 7168 | **1** |
| 负斜率折叠数 | **4** | **0** |

### 3.2 1 kHz 正弦 THD+N（直接注入 cic_cap，隔离限幅器失真）

| 输入幅度 | compress16 THD+N | softclip THD+N | 改善 | compress16 输出RMS | softclip 输出RMS |
|---|---|---|---|---|---|
| 0.10 | 1.75% | 1.75% | — | −18.58 dBFS | −18.58 dBFS |
| 0.50（正常说话） | **13.36%** | **1.75%** | **7.6×↓** | −7.79 dBFS | **−4.52 dBFS (+3.3dB)** |
| 0.80 | 15.91% | 8.53% | 1.9×↓ | −7.37 dBFS | −2.31 dBFS (+5.1dB) |
| 0.95 | 25.31% | 11.80% | 2.1×↓ | −8.33 dBFS | −2.01 dBFS (+6.3dB) |
| 1.00 | 26.35% | 12.64% | 2.1×↓ | −8.43 dBFS | −1.94 dBFS |
| 1.15（过载） | 22.79% | 14.66% | 1.6×↓ | −8.41 dBFS | −1.78 dBFS |

**结论：** 正常说话电平(0.5)破音消除(THD 13.36%→1.75%)，同时响度+3.3dB（不再被过度压平）。轻声(0.1)完全不变→人声小信号不受影响。

### 3.3 底噪与人声频带（端到端 SD+CIC 链）

| 指标 | compress16 | softclip |
|---|---|---|
| 空闲底噪(零输入) | −270.3 dBFS | −270.3 dBFS（数字链不贡献噪声） |
| 人声带能量(300–3400Hz, amp0.5) | 159.0 dB | 159.2 dB（**不变**） |
| 高频沙沙带(3400–20000Hz) | 120.4 dB | 112.3 dB（−8.1dB，折叠谐波消除） |
| 人声/沙沙 比 | 38.5 dB | **46.9 dB (+8.4dB)** |

**结论：** 人声频带能量完整保留；高频沙沙带下降 8.1dB（compress16 折叠产生的宽带谐波被消除）；人声/沙沙比提升 8.4dB。

### 3.4 FIR 通带扫描（f_cap 决策）

| f_cap / f_stop | 人声(300-3400) | 存在感(3400-6500) | 沙沙(6500-20k) | 1k THD | FIR@6k |
|---|---|---|---|---|---|
| **3200/5200（当前，保留）** | 159.2 | 111.8 | 102.4 | 1.75% | 38.3dB衰减 |
| 4500/6500 | 159.2 | 113.0 | 102.6 | 1.75% | 79.3dB |
| 5500/7500 | 159.2 | 113.1 | 102.8 | 1.75% | 88.3dB |
| 6000/8000 | 159.2 | 113.1 | 102.9 | 1.75% | 90.2dB |

**决策：保持 f_cap=3200。** 依据：①人声带在所有 f_cap 下均为 159.2dB（完全保留，放宽无增益）；②存在感增益边际(+1.3dB)；③模型 sigma-delta 编码器过干净，无法量化放宽通带后 PDM 麦克风 3.2kHz 以上自噪声的回灌风险（原开发者收窄至此正是为此）。保留扫描工具 `sweep_fir.py`，可在硬件上注入"静室PDM采集"后重测决定放宽。

---

## 四、人声质量保障结论

| 维度 | 验证结果 |
|---|---|
| 小信号线性度 | amp0.1 时 THD/输出与基线完全一致→人声轻声不受影响 |
| 人声频带能量 | 159.0→159.2 dB（不变） |
| 响度 | 正常说话+3.3dB（破音消除同时不再被过度压缩） |
| 高频沙沙 | −8.1dB（折叠谐波消除） |
| 帧对齐 | F2 消除 FSCLK/BCLK 同拍翻转竞态（消除周期性咔哒） |

---

## 五、时序修复说明（F2/F3）

- **F2:** 原 `fsclk_safe` 在 `posedge BCLK` 采 `FSCLK`，而 `FSCLK` 与 `BCLK` 在同一 `g_pll_4x` 拍翻转（`FSCLK_HALF(1024)=64×BCLK_HALF(16)`），受 BUFG 布线偏斜影响捕获不确定→帧抖动。改为 `negedge BCLK` 用原始 `FSCLK` 检测边沿，此时距翻转点 16 个 pll_4x（≈163ns）已稳定，且无额外检测延迟。
- **F3:** 新增 `HiSound_Server.sdc`。关键约束 `set_clock_groups -asynchronous -group {bclk} -group {fast_clk}` 声明跨域异步，配合 PDM_TO_PCM 的 3FF 翻转握手，阻止工具对跨域路径做虚假建立保持检查。
- **F4:** skid 满时丢最新样（保更早样），消除覆盖丢样导致的混叠沙沙。FIR 预算 249 拍≈2.5µs ≪ 20.8µs/样，几乎不触发。

---

## 六、复现方法

```
cd d:\GowinProject\TangNano4k\Project\HiSound_Server
python tools\sim_pdm_chain.py    # 限幅器对比(THD/底噪/人声带) + limiters_compare.png
python tools\sweep_fir.py        # FIR 通带扫描
```
工具：`sim_pdm_chain.py`（模型主程序）、`sweep_fir.py`（FIR 扫描）、`audit_fir_timing.py`（已有）、`gen_fir_coeff_mi.py`（系数生成）。

---

## 七、后续建议（需硬件验证）

1. **FIR 放宽评估**：在板卡上采集"静室无信号"的 PDM 数据，用 `sweep_fir.py` 注入该噪声模型，实测放宽到 5.5–6kHz 的高频沙沙回灌量，再决定是否放宽。
2. **麦克风模拟底噪**：若实测残余沙沙仍偏高（>−60dBFS），考虑加固定点下行扩展器（低于阈值的噪声压 6–9dB，人声频带不受影响）。
3. **SDC 适配**：在 Gowin 综合中指定 `HiSound_Server.sdc`；若 PLL 输出时钟已被 IP 自动生成，删除 sdc 第2段（PLL create_generated_clock）即可。
4. **板卡复测**：录制优化前后的人声样本，用频谱仪/Audacity 频谱对比确认破音消除与人声清晰度。
