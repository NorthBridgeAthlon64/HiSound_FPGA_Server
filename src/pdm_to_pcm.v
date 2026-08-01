// ========================================
// PDM→PCM
// BYPASS_FIR=1：bclk 域 CIC+DC+LPF（对照）
// BYPASS_FIR=0：bclk 域 CIC+DC → FAST_CLK 域 97-tap 对称 FIR
//
// 时钟：PDM_CLK=bclk=pll/32；FAST_CLK=pll_4x；每 PCM 样点 = 64*bclk = 2048*fast
// FIR 流水线：ADDR→LAT→CAPT(锁存x/h)→MAC(CE)→HOLD→ACC(锁存dout到acc)
//   C 只接 acc；HOLD 错开 OUT_REG 同沿，避免 acc 采到脏数据
// CDC：samp 握手 + 1 深 skid；fir_y 先锁存再翻 done，bclk 域再二次锁存
// 后处理：softclip → 后置 LPF → I2S pack
// RESET 低有效
// ========================================
module PDM_TO_PCM (
    input  wire        PDM_CLK,   // bclk ~3.072MHz
    input  wire        FAST_CLK,  // pll_4x_g ~98.3MHz
    input  wire        PDM_DATA,
    input  wire        RESET,
    output reg  [23:0] PCM_L,
    output reg  [23:0] PCM_R,
    output reg         PCM_VALID
);

    localparam integer BYPASS_FIR   = 0;
    localparam integer OSR         = 64;
    localparam integer CIC_W       = 32;
    localparam integer CIC_SHIFT   = 6;
    // 增益：GAIN=4 会把人声压到沙沙以下（需大喊）。恢复已能听清人声的基线 6；
    // 大声破音用 softclip 处理，不再用把 GAIN 打到 4 的方式。
    localparam integer FIR_IN_SHR  = 1;
    localparam integer FIR_GAIN    = 6;
    localparam integer BYPASS_GAIN = 5;
    localparam integer LPF_SHIFT   = 3;
    localparam integer PRE_LPF_SHIFT  = 3;
    localparam integer POST_LPF_SHIFT = 2;
    localparam integer SWAP_LR     = 0;
    localparam integer FIR_TAPS    = 97;
    localparam integer FIR_HALF    = 48;

    // ADDR→LAT→CAPT→MAC→HOLD→ACC，约 1+49*6+2 = 297 ≪ 2048
    // HOLD：避开 OUT_REG 与 acc 同沿采样竞态（否则 FIR≈0 → 静音）
    localparam [3:0] ST_IDLE  = 4'd0;
    localparam [3:0] ST_WRITE = 4'd1;
    localparam [3:0] ST_ADDR  = 4'd2;
    localparam [3:0] ST_LAT   = 4'd3;
    localparam [3:0] ST_CAPT  = 4'd4;
    localparam [3:0] ST_MAC   = 4'd5;
    localparam [3:0] ST_HOLD  = 4'd6;
    localparam [3:0] ST_ACC   = 4'd7;
    localparam [3:0] ST_OUT   = 4'd8;
    localparam [3:0] ST_DONE  = 4'd9;

    function automatic signed [23:0] sat24;
        input signed [31:0] x;
        begin
            if (x > 32'sd8388607)       sat24 = 24'sh7FFFFF;
            else if (x < -32'sd8388608) sat24 = 24'sh800000;
            else                        sat24 = x[23:0];
        end
    endfunction

    // 单调二次软限幅（平滑，不折叠）：之前 SAT=18432 的线性过渡太陡，
    // 正常人声峰值落在压缩区 → 一说话就出沙沙谐波。这里只压极端峰值。
    // T1=16384 起压；二次段终点=24576；再大封顶。
    function automatic signed [31:0] softclip;
        input signed [31:0] x;
        reg signed [31:0] ax, d, mag, y;
        reg        [31:0] d2;
        localparam signed [31:0] T1   = 32'sd16384;
        localparam signed [31:0] SPAN = 32'sd16384; // 2^14
        localparam signed [31:0] SAT  = 32'sd24576; // = T1+SPAN-(SPAN^2>>15)
        begin
            ax = (x >= 0) ? x : -x;
            if (ax <= T1) begin
                y = x;
            end else if (ax <= T1 + SPAN) begin
                d   = ax - T1;
                d2  = d * d;
                mag = T1 + d - (d2 >> 15);
                if (mag > SAT) mag = SAT;
                y = (x >= 0) ? mag : -mag;
            end else begin
                y = (x >= 0) ? SAT : -SAT;
            end
            softclip = y;
        end
    endfunction

    function automatic [23:0] pack_i2s16;
        input signed [31:0] x;
        reg signed [31:0] v;
        begin
            // 后置 LPF 后已接近 int16，这里只做最终饱和
            v = x;
            if (v > 32'sd32767)       v = 32'sd32767;
            else if (v < -32'sd32768) v = -32'sd32768;
            pack_i2s16 = {v[15:0], 8'b0};
        end
    endfunction

    function automatic signed [31:0] fir_gain_sat;
        input signed [53:0] mac;
        reg signed [53:0] y;
        begin
            y = (mac >>> 15) <<< FIR_GAIN;
            if (y > 54'sd2147483647)       fir_gain_sat = 32'sh7FFFFFFF;
            else if (y < -54'sd2147483648) fir_gain_sat = -32'sh80000000;
            else                           fir_gain_sat = y[31:0];
        end
    endfunction

    function automatic signed [17:0] sat18;
        input signed [31:0] x;
        begin
            if (x > 32'sd131071)       sat18 = 18'sh1FFFF;
            else if (x < -32'sd131072) sat18 = 18'sh20000;
            else                       sat18 = x[17:0];
        end
    endfunction

    function automatic signed [17:0] sat18_19;
        input signed [18:0] x;
        begin
            if (x > 19'sd131071)       sat18_19 = 18'sh1FFFF;
            else if (x < -19'sd131072) sat18_19 = 18'sh20000;
            else                       sat18_19 = x[17:0];
        end
    endfunction

    function automatic [6:0] wrap_sub;
        input [6:0] base;
        input [6:0] off;
        begin
            if (base >= off) wrap_sub = base - off;
            else             wrap_sub = base + FIR_TAPS[6:0] - off;
        end
    endfunction

    wire rst_a = ~RESET;

    // -------- PDM 采样：FAST_CLK 过采样 + 中窗锁存 --------
    // IM72D128V01 (Table 8/6)：DATA1(LR=GND)下降沿驱动、DATA2(LR=VDD)上升沿驱动；
    // tDV(沿→数据有效)最大 100ns，对面沿后 tHZ=5~30ns 即高阻。
    // 任何"沿上直采"都落在两麦交接间隙(一个已放、一个未驱动)→垃圾比特=沙沙源。
    // 做法(参考 H7/Amaranth)：2FF 同步进 FAST_CLK + 边沿检测后第 SMP_OFF 拍锁存。
    // 半周期=16 快拍(162.8ns)；有效窗=[沿+115ns(含IO延迟), 对面沿+5ns]。
    // SMP_OFF=14 → 实际采样≈沿+145ns，双侧余量均 ≥20ns。
    localparam integer SMP_OFF = 14;
    reg [1:0] pdm_clk_sr, pdm_di_sr;
    reg [5:0] smp_cnt;
    reg       bit_rise, bit_fall; // 上升沿后/下降沿后中窗锁存的比特
    always @(posedge FAST_CLK or negedge RESET) begin
        if (!RESET) begin
            pdm_clk_sr <= 2'b00; pdm_di_sr <= 2'b00;
            smp_cnt <= 6'd63; bit_rise <= 1'b0; bit_fall <= 1'b0;
        end else begin
            pdm_clk_sr <= {pdm_clk_sr[0], PDM_CLK};
            pdm_di_sr  <= {pdm_di_sr[0], PDM_DATA};
            if (pdm_clk_sr == 2'b01 || pdm_clk_sr == 2'b10)
                smp_cnt <= 6'd0;
            else if (smp_cnt != 6'd63)
                smp_cnt <= smp_cnt + 6'd1;
            if (smp_cnt == SMP_OFF) begin
                if (pdm_clk_sr[1]) bit_rise <= pdm_di_sr[1]; // 高半周期中窗
                else               bit_fall <= pdm_di_sr[1]; // 低半周期中窗
            end
        end
    end

    // bit_rise/bit_fall 每 PDM 周期只翻一次，距 bclk 任意沿 ≥100ns，读取无竞态。
    // 立体声通道映射(IM72D128V01)：bit_rise=DATA2(LR=VDD 麦)，bit_fall=DATA1(LR=GND 麦)。
    // 实物左右若反，置 SWAP_LR=1 即可（在 PCM 输出级交换）。
    wire signed [1:0] pdm_rise_s = bit_rise ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_fall_s = bit_fall ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_l_s = pdm_rise_s; // DATA2 (LR=VDD)
    wire signed [1:0] pdm_r_s = pdm_fall_s; // DATA1 (LR=GND)

    // -------- CIC + DC @ bclk --------
    reg [5:0] cnt;
    reg signed [CIC_W-1:0] int1_l, int2_l, int3_l;
    reg signed [CIC_W-1:0] comb_z1_l, comb_z2_l, comb_z3_l;
    reg signed [CIC_W-1:0] int1_r, int2_r, int3_r;
    reg signed [CIC_W-1:0] comb_z1_r, comb_z2_r, comb_z3_r;
    wire signed [CIC_W-1:0] comb1_l = int3_l - comb_z1_l;
    wire signed [CIC_W-1:0] comb2_l = comb1_l - comb_z2_l;
    wire signed [CIC_W-1:0] comb3_l = comb2_l - comb_z3_l;
    wire signed [CIC_W-1:0] comb1_r = int3_r - comb_z1_r;
    wire signed [CIC_W-1:0] comb2_r = comb1_r - comb_z2_r;
    wire signed [CIC_W-1:0] comb3_r = comb2_r - comb_z3_r;

    reg signed [23:0] cic_cap_l, cic_cap_r;
    reg               cic_ready;
    reg signed [23:0] dc_x1_l, dc_y1_l, dc_x1_r, dc_y1_r;
    reg signed [23:0] lpf1_l, lpf1_r, lpf2_l, lpf2_r, lpf3_l, lpf3_r;
    reg signed [23:0] lpf4_l, lpf4_r;
    reg signed [23:0] pre_lpf_l, pre_lpf_r;

    reg               samp_req;
    reg signed [17:0] samp_l, samp_r;
    reg               fir_busy_b;
    // busy 时新样点进 skid，避免丢样 → 混叠沙沙
    reg               skid_valid;
    reg signed [17:0] skid_l, skid_r;

    reg               fir_done_f;
    reg signed [31:0] fir_y_l, fir_y_r;
    reg signed [31:0] fir_y_bl, fir_y_br; // bclk 域二次锁存（配合同步后的 done 使用）
    reg               done_meta, done_sync, done_d;

    // -------- FIR @ FAST_CLK --------
    reg [3:0] fir_st;
    reg [5:0] tap_addr;
    reg       ram_we, mac_ce_r, mac_first_r;
    reg [6:0] wptr, newest, rd_idx0, rd_idx1, coeff_ad;
    reg signed [17:0] wr_l, wr_r, a_l_r, a_r_r, b_r;
    reg signed [53:0] acc_l, acc_r; // 显式累加器，切断 dout→C 组合环
    reg               req_meta, req_sync, req_d;

    wire signed [17:0] x_l0, x_l1, x_r0, x_r1, h_coeff;
    wire [53:0] mac_dout_l_u, mac_dout_r_u;
    wire signed [53:0] mac_dout_l = $signed(mac_dout_l_u);
    wire signed [53:0] mac_dout_r = $signed(mac_dout_r_u);
    wire [54:0] mac_caso_l, mac_caso_r;

    // CAPT 置 CE，MAC 拍真正乘加；ACC 拍再采 dout
    wire mac_ce = mac_ce_r;

    wire at_center = (rd_idx0 == rd_idx1);
    wire signed [18:0] pre_l =
        at_center ? {x_l0[17], x_l0} : ($signed(x_l0) + $signed(x_l1));
    wire signed [18:0] pre_r =
        at_center ? {x_r0[17], x_r0} : ($signed(x_r0) + $signed(x_r1));

    // C 只来自已锁存的 acc，首抽头清零
    wire signed [53:0] mac_c_l = mac_first_r ? 54'sd0 : acc_l;
    wire signed [53:0] mac_c_r = mac_first_r ? 54'sd0 : acc_r;

    fir_ram u_z_l0 (
        .dout(x_l0), .clka(FAST_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(FAST_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_l), .adb(rd_idx0));
    fir_ram u_z_l1 (
        .dout(x_l1), .clka(FAST_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(FAST_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_l), .adb(rd_idx1));
    fir_ram u_z_r0 (
        .dout(x_r0), .clka(FAST_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(FAST_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_r), .adb(rd_idx0));
    fir_ram u_z_r1 (
        .dout(x_r1), .clka(FAST_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(FAST_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_r), .adb(rd_idx1));

    fir_coeff_rom u_h (
        .dout(h_coeff), .clk(FAST_CLK), .oce(1'b1), .ce(1'b1),
        .reset(rst_a), .ad(coeff_ad));

    fir_mac_multalu u_mac_l (
        .dout(mac_dout_l_u), .caso(mac_caso_l),
        .a(a_l_r), .b(b_r), .c(mac_c_l),
        .ce(mac_ce), .clk(FAST_CLK), .reset(rst_a));
    fir_mac_multalu u_mac_r (
        .dout(mac_dout_r_u), .caso(mac_caso_r),
        .a(a_r_r), .b(b_r), .c(mac_c_r),
        .ce(mac_ce), .clk(FAST_CLK), .reset(rst_a));

    // ===== bclk domain =====
    // 关键：FIR 完成分支先算 pcm_n（组合），再统一寄存到 PCM_*。
    // 否则 fir_y→softclip→LPF→pack 在 3.072MHz 域被错误按 50MHz 约束时会违例。
    // 上电/使能静音：IM72D128V01 需 3ms idle tone + 20ms 建立(±0.5dB)；
    // RESET 释放后静音 50ms，期间 PCM_VALID=0（I2S 侧保持发 0）。
    // 50ms 同时让 DC blocker(τ≈5ms) 充分收敛，解除静音即干净音频。
    // 诊断：=0 时 muted 恒 0（与 044738e 完全等价），用于隔离"全静音"根因
    localparam [17:0] MUTE_CYCLES = 18'd0; // 50ms @ 3.072MHz 时取 18'd153600
    reg [17:0] mute_cnt;
    wire muted = (mute_cnt != MUTE_CYCLES);
    reg signed [23:0] pcm_l_n, pcm_r_n;
    always @(posedge PDM_CLK or negedge RESET) begin
        if (!RESET) begin
            cnt <= 0; mute_cnt <= 0;
            PCM_L <= 0; PCM_R <= 0; PCM_VALID <= 0;
            int1_l <= 0; int2_l <= 0; int3_l <= 0;
            int1_r <= 0; int2_r <= 0; int3_r <= 0;
            comb_z1_l <= 0; comb_z2_l <= 0; comb_z3_l <= 0;
            comb_z1_r <= 0; comb_z2_r <= 0; comb_z3_r <= 0;
            cic_cap_l <= 0; cic_cap_r <= 0; cic_ready <= 0;
            dc_x1_l <= 0; dc_y1_l <= 0; dc_x1_r <= 0; dc_y1_r <= 0;
            lpf1_l <= 0; lpf1_r <= 0; lpf2_l <= 0; lpf2_r <= 0;
            lpf3_l <= 0; lpf3_r <= 0; lpf4_l <= 0; lpf4_r <= 0;
            pre_lpf_l <= 0; pre_lpf_r <= 0;
            pcm_l_n <= 0; pcm_r_n <= 0;
            samp_req <= 0; samp_l <= 0; samp_r <= 0; fir_busy_b <= 0;
            skid_valid <= 0; skid_l <= 0; skid_r <= 0;
            fir_y_bl <= 0; fir_y_br <= 0;
            done_meta <= 0; done_sync <= 0; done_d <= 0;
        end else begin
            PCM_VALID <= 1'b0;
            cic_ready <= 1'b0;
            if (muted) mute_cnt <= mute_cnt + 18'd1;

            int1_l <= int1_l + {{(CIC_W-2){pdm_l_s[1]}}, pdm_l_s};
            int2_l <= int2_l + int1_l;
            int3_l <= int3_l + int2_l;
            int1_r <= int1_r + {{(CIC_W-2){pdm_r_s[1]}}, pdm_r_s};
            int2_r <= int2_r + int1_r;
            int3_r <= int3_r + int2_r;

            if (cnt == OSR - 1) begin
                cnt <= 6'd0;
                comb_z1_l <= int3_l; comb_z2_l <= comb1_l; comb_z3_l <= comb2_l;
                comb_z1_r <= int3_r; comb_z2_r <= comb1_r; comb_z3_r <= comb2_r;
                cic_cap_l <= sat24(comb3_l >>> CIC_SHIFT);
                cic_cap_r <= sat24(comb3_r >>> CIC_SHIFT);
                cic_ready <= 1'b1;
            end else
                cnt <= cnt + 6'd1;

            done_meta <= fir_done_f;
            done_sync <= done_meta;
            done_d    <= done_sync;
            // 数据通路：done 同步后再锁存一次，避免读 fir_y 过渡态
            if (done_sync != done_d) begin
                fir_y_bl <= fir_y_l;
                fir_y_br <= fir_y_r;
            end

            begin : fir_sched
                reg busy_nxt;
                reg kick_now;
                reg signed [17:0] kick_l, kick_r;
                reg signed [23:0] dc_l, dc_r;
                reg signed [31:0] by_l, by_r;
                reg signed [23:0] a_l, a_r, b_l, b_r, c_l, c_r, d_l, d_r;
                reg signed [17:0] s18_l, s18_r;
                reg signed [31:0] s_l, s_r;
                reg signed [23:0] t_l, t_r;
                reg signed [23:0] p_l, p_r;

                busy_nxt = fir_busy_b;
                kick_now = 1'b0;
                kick_l = samp_l;
                kick_r = samp_r;

                // 1) 先处理 FIR 完成（出数 + 排空 skid）
                if (BYPASS_FIR == 0 && (done_sync != done_d)) begin
                    s_l = softclip(fir_y_bl);
                    s_r = softclip(fir_y_br);
                    t_l = s_l[23:0];
                    t_r = s_r[23:0];
                    // 3 级后置 LPF：压沙沙；SHIFT=2 比 SHIFT=1 少闷人声
                    a_l = lpf1_l + ((t_l - lpf1_l) >>> POST_LPF_SHIFT);
                    a_r = lpf1_r + ((t_r - lpf1_r) >>> POST_LPF_SHIFT);
                    b_l = lpf2_l + ((a_l - lpf2_l) >>> POST_LPF_SHIFT);
                    b_r = lpf2_r + ((a_r - lpf2_r) >>> POST_LPF_SHIFT);
                    c_l = lpf3_l + ((b_l - lpf3_l) >>> POST_LPF_SHIFT);
                    c_r = lpf3_r + ((b_r - lpf3_r) >>> POST_LPF_SHIFT);
                    lpf1_l <= a_l; lpf1_r <= a_r;
                    lpf2_l <= b_l; lpf2_r <= b_r;
                    lpf3_l <= c_l; lpf3_r <= c_r;

                    if (SWAP_LR != 0) begin
                        pcm_l_n = pack_i2s16({{8{c_r[23]}}, c_r});
                        pcm_r_n = pack_i2s16({{8{c_l[23]}}, c_l});
                    end else begin
                        pcm_l_n = pack_i2s16({{8{c_l[23]}}, c_l});
                        pcm_r_n = pack_i2s16({{8{c_r[23]}}, c_r});
                    end
                    PCM_L <= pcm_l_n;
                    PCM_R <= pcm_r_n;
                    PCM_VALID <= ~muted;

                    if (skid_valid) begin
                        kick_now   = 1'b1;
                        kick_l     = skid_l;
                        kick_r     = skid_r;
                        skid_valid <= 1'b0;
                        busy_nxt   = 1'b1;
                    end else
                        busy_nxt = 1'b0;
                end

                // 2) 再处理新 CIC 样点（用 busy_nxt，避免同拍竞态）
                if (cic_ready) begin
                    dc_l = (cic_cap_l - dc_x1_l) + (dc_y1_l - (dc_y1_l >>> 8));
                    dc_r = (cic_cap_r - dc_x1_r) + (dc_y1_r - (dc_y1_r >>> 8));
                    dc_x1_l <= cic_cap_l; dc_y1_l <= dc_l;
                    dc_x1_r <= cic_cap_r; dc_y1_r <= dc_r;

                    if (BYPASS_FIR != 0) begin
                        a_l = lpf1_l + ((dc_l - lpf1_l) >>> LPF_SHIFT);
                        a_r = lpf1_r + ((dc_r - lpf1_r) >>> LPF_SHIFT);
                        b_l = lpf2_l + ((a_l - lpf2_l) >>> LPF_SHIFT);
                        b_r = lpf2_r + ((a_r - lpf2_r) >>> LPF_SHIFT);
                        c_l = lpf3_l + ((b_l - lpf3_l) >>> LPF_SHIFT);
                        c_r = lpf3_r + ((b_r - lpf3_r) >>> LPF_SHIFT);
                        lpf1_l <= a_l; lpf1_r <= a_r;
                        lpf2_l <= b_l; lpf2_r <= b_r;
                        lpf3_l <= c_l; lpf3_r <= c_r;
                        by_l = {{8{c_l[23]}}, c_l} <<< BYPASS_GAIN;
                        by_r = {{8{c_r[23]}}, c_r} <<< BYPASS_GAIN;
                        if (SWAP_LR != 0) begin
                            PCM_L <= pack_i2s16(by_r); PCM_R <= pack_i2s16(by_l);
                        end else begin
                            PCM_L <= pack_i2s16(by_l); PCM_R <= pack_i2s16(by_r);
                        end
                        PCM_VALID <= ~muted;
                    end else begin
                        // 前置 LPF 再进 FIR，先砍一层高频沙沙
                        p_l = pre_lpf_l + ((dc_l - pre_lpf_l) >>> PRE_LPF_SHIFT);
                        p_r = pre_lpf_r + ((dc_r - pre_lpf_r) >>> PRE_LPF_SHIFT);
                        pre_lpf_l <= p_l;
                        pre_lpf_r <= p_r;
                        s18_l = sat18({{8{p_l[23]}}, p_l} >>> FIR_IN_SHR);
                        s18_r = sat18({{8{p_r[23]}}, p_r} >>> FIR_IN_SHR);
                        if (!busy_nxt) begin
                            kick_now = 1'b1;
                            kick_l   = s18_l;
                            kick_r   = s18_r;
                            busy_nxt = 1'b1;
                        end else begin
                            // 忙则覆盖 skid（保留最新）；FIR≪样点周期，满 skid 几乎不发生
                            skid_l     <= s18_l;
                            skid_r     <= s18_r;
                            skid_valid <= 1'b1;
                        end
                    end
                end

                if (kick_now) begin
                    samp_l   <= kick_l;
                    samp_r   <= kick_r;
                    samp_req <= ~samp_req;
                end
                fir_busy_b <= busy_nxt;
            end
        end
    end

    // ===== FAST_CLK FIR =====
    // 流水线（每抽头）：
    //   ADDR 给 RAM/ROM 地址
    //   LAT  等 1 拍读出稳定
    //   CAPT 锁存 x、h，并预约 CE
    //   MAC  CE=1，ALU 计算 a*b+C → 本拍末 OUT_REG 更新
    //   HOLD 空一拍，让 dout 稳定（禁止与 OUT_REG 同沿采 acc）
    //   ACC  把稳定 dout 锁进 acc，供下一抽头 C 使用
    always @(posedge FAST_CLK or negedge RESET) begin
        if (!RESET) begin
            fir_st <= ST_IDLE; tap_addr <= 0;
            ram_we <= 0; mac_ce_r <= 0; mac_first_r <= 0;
            wptr <= 0; newest <= 0;
            rd_idx0 <= 0; rd_idx1 <= 0; coeff_ad <= 0;
            wr_l <= 0; wr_r <= 0;
            a_l_r <= 0; a_r_r <= 0; b_r <= 0;
            acc_l <= 0; acc_r <= 0;
            req_meta <= 0; req_sync <= 0; req_d <= 0;
            fir_done_f <= 0; fir_y_l <= 0; fir_y_r <= 0;
        end else begin
            ram_we   <= 1'b0;
            mac_ce_r <= 1'b0;

            req_meta <= samp_req;
            req_sync <= req_meta;
            req_d    <= req_sync;

            case (fir_st)
                ST_IDLE: begin
                    if (BYPASS_FIR == 0 && (req_sync != req_d)) begin
                        wr_l   <= samp_l;
                        wr_r   <= samp_r;
                        newest <= wptr;
                        fir_st <= ST_WRITE;
                    end
                end
                ST_WRITE: begin
                    ram_we <= 1'b1;
                    if (wptr == FIR_TAPS - 1) wptr <= 7'd0;
                    else                      wptr <= wptr + 7'd1;
                    tap_addr <= 6'd0;
                    acc_l    <= 54'sd0;
                    acc_r    <= 54'sd0;
                    fir_st   <= ST_ADDR;
                end
                ST_ADDR: begin
                    rd_idx0  <= wrap_sub(newest, {1'b0, tap_addr});
                    rd_idx1  <= wrap_sub(newest, 7'd96 - {1'b0, tap_addr});
                    coeff_ad <= {1'b0, tap_addr};
                    fir_st   <= ST_LAT;
                end
                ST_LAT: fir_st <= ST_CAPT;
                ST_CAPT: begin
                    // RAM/ROM 数据已稳，锁存后再进 ALU
                    a_l_r       <= sat18_19(pre_l);
                    a_r_r       <= sat18_19(pre_r);
                    b_r         <= h_coeff;
                    mac_first_r <= (tap_addr == 6'd0);
                    mac_ce_r    <= 1'b1;
                    fir_st      <= ST_MAC;
                end
                ST_MAC: begin
                    // 本拍 CE=1；dout 在进入下一拍的沿上更新
                    fir_st <= ST_HOLD;
                end
                ST_HOLD: begin
                    // dout 已在进入本拍时更新，整拍保持稳定
                    fir_st <= ST_ACC;
                end
                ST_ACC: begin
                    // 与 OUT_REG 更新沿错开，采稳定值
                    acc_l <= mac_dout_l;
                    acc_r <= mac_dout_r;
                    if (tap_addr == FIR_HALF[5:0])
                        fir_st <= ST_OUT;
                    else begin
                        tap_addr <= tap_addr + 6'd1;
                        fir_st   <= ST_ADDR;
                    end
                end
                ST_OUT: begin
                    fir_y_l <= fir_gain_sat(acc_l);
                    fir_y_r <= fir_gain_sat(acc_r);
                    fir_st  <= ST_DONE;
                end
                ST_DONE: begin
                    fir_done_f <= ~fir_done_f;
                    fir_st     <= ST_IDLE;
                end
                default: fir_st <= ST_IDLE;
            endcase
        end
    end

endmodule
