// ========================================
// PDM→PCM 多级抽取架构（参照 pdmmic-example）
//   第1级：4级CIC ×16抽取 → 192kHz
//   第2级：1阶IIR抗混叠 + ×4下采样 → 48kHz
//   第3级：2级HPF(DC阻断) → 4级LPF → softclip → expander
// BYPASS_FIR=1：旁路模式（FIR 暂不用）
// BYPASS_FIR=0：bclk 域 CIC+DC → FAST_CLK 域 97-tap 对称 FIR
//
// 时钟：PDM_CLK=bclk=pll/32；FAST_CLK=pll_4x
// RESET 低有效
// ========================================
module PDM_TO_PCM (
    input  wire        PDM_CLK,   // bclk ~3.072MHz
    input  wire        FAST_CLK,  // pll_4x_g ~98.3MHz
    input  wire        PDM_DATA,
    input  wire        RESET,
    output reg  [23:0] PCM_L,
    output reg  [23:0] PCM_R,
    output reg         PCM_VALID,
    // 静噪后关麦时钟：麦线活动是沙沙 aggressor（全零数据+时钟开=有沙；时钟关=死寂）
    // 关麦期间周期性短探声，避免永远听不到人声
    output reg         MIC_CLK_EN
);

    localparam integer BYPASS_FIR   = 1;   // 通声旁路：CIC+DC+LPF（FIR 暂不用）
    localparam integer TEST_SINE    = 0;
    localparam integer OSR_CIC     = 16;  // 第1级CIC抽取（3.072M→192k）
    localparam integer OSR_POST    = 4;   // 第2级下采样（192k→48k）
    localparam integer OSR         = OSR_CIC * OSR_POST; // 总抽取=64
    localparam integer CIC_W       = 32;
    localparam integer CIC_SHIFT   = 4;   // 4级CIC: gain=16^4=2^16, >>4归一化到2^12
    localparam integer FIR_IN_SHR  = 1;
    localparam integer FIR_GAIN    = 7;
    // 旁路：GAIN+1 提人声；softclip 防爆；轻扩展器压安静沙沙（无硬静噪、无关麦时钟）
    localparam integer BYPASS_GAIN = 4;  // ×16（旧版×64过大→中等音量也软限幅→失真）
    localparam integer LPF_SHIFT   = 3;   // 3 级 IIR；越小越闷
    localparam integer PRE_LPF_SHIFT  = 3;
    localparam integer POST_LPF_SHIFT = 2;
    // ---- 轻量连续比率扩展器（旁路路径启用）----
    // unity@4096；地板 16≈−12dB（勿用 8/−18dB，易把人声压没）
    // EXP_SQL_EN 必须 0：硬静噪会锁死人声且杀不掉耦合沙沙
    localparam integer EXP_EN       = 1;
    localparam integer EXP_UNITY_SH = 6;   // unity = 64<<6 = 4096
    localparam integer EXP_FLOOR    = 16;  // −14.5dB 地板（再压安静沙沙；人声被压则改回 16）
    localparam integer EXP_ATK      = 9;   // ≈21ms 攻击（旧版5=667μs太快→包络追波形→滋滋声）
    localparam integer EXP_REL      = 12;  // ≈85ms 释放（旧版8=5.3ms太快→增益抖动）
    localparam integer EXP_SQL_EN   = 0;   // 禁止硬静噪 gt=0
    localparam integer EXP_SQL_CLOSE = 2000;
    localparam integer EXP_SQL_OPEN  = 4000;
    localparam integer SQL_HOLD      = 4800;
    localparam integer GATE_MIC_CLK  = 0;  // 禁止关麦时钟（会啸叫）
    localparam integer PROBE_PERIOD  = 9600;
    localparam integer PROBE_ON      = 2400;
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

    // 单调软限幅（平滑，不折叠，不平顶）：
    //   |x|≤T1        线性（人声区不动）；
    //   T1..T2        二次膝（斜率 1→0 平滑过渡）；
    //   >T2           8:1 渐近尾（SAT+超出量/8，升至 32767 满幅才真封顶）。
    // 旧版 >T2 直接钉死 SAT=24576 → 大声输入平顶削波 → 破音源。
    // 尾部保留波形走向，大声只被压缩不失真；满幅 32767 与 pack 饱和一致。
    function automatic signed [31:0] softclip;
        input signed [31:0] x;
        reg signed [31:0] ax, d, e, mag, y;
        reg        [31:0] d2;
        localparam signed [31:0] T1   = 32'sd16384;
        localparam signed [31:0] SPAN = 32'sd16384; // 2^14
        localparam signed [31:0] T2   = 32'sd32768; // = T1+SPAN
        localparam signed [31:0] SAT  = 32'sd24576; // = T1+SPAN-(SPAN^2>>15)
        begin
            ax = (x >= 0) ? x : -x;
            if (ax <= T1) begin
                y = x;
            end else if (ax <= T2) begin
                d   = ax - T1;
                d2  = d * d;
                mag = T1 + d - (d2 >> 15);
                if (mag > SAT) mag = SAT;
                y = (x >= 0) ? mag : -mag;
            end else begin
                e   = ax - T2;
                mag = SAT + (e >>> 3);          // 8:1 渐近尾
                if (mag > 32'sd32767) mag = 32'sd32767;
                y = (x >= 0) ? mag : -mag;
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

    // -------- PDM 采样：双沿独立中窗锁存 --------
    // IM72D128V01：DATA1(LR=GND)下降沿驱动、DATA2(LR=VDD)上升沿驱动；
    // tDV≤100ns，对面沿后 tHZ=5~30ns 高阻。半周期=16快拍≈163ns。
    // SMP_OFF=10 时有效延迟≈9拍(92ns)压在tDV极限，微抖即入高阻→爆鸣声
    // 降至4拍(≈31ns有效延迟)，留70ns裕量，稳固落在数据有效窗内
    localparam integer SMP_OFF_RISE = 4; // DATA2 窗前部（避开高阻区）
    localparam integer SMP_OFF_FALL = 4; // DATA1 窗前部
    localparam integer TEST_PDM_MUTE = 0;
    reg [1:0] pdm_clk_sr, pdm_di_sr;
    reg [4:0] smp_cnt_r, smp_cnt_f;
    reg       pend_r, pend_f;
    reg       bit_rise, bit_fall;
    reg       sil_tog;
    always @(posedge FAST_CLK or negedge RESET) begin
        if (!RESET) begin
            pdm_clk_sr <= 2'b00; pdm_di_sr <= 2'b00;
            smp_cnt_r <= 5'd0; smp_cnt_f <= 5'd0;
            pend_r <= 1'b0; pend_f <= 1'b0;
            bit_rise <= 1'b0; bit_fall <= 1'b0;
            sil_tog <= 1'b0;
        end else begin
            pdm_clk_sr <= {pdm_clk_sr[0], PDM_CLK};
            pdm_di_sr  <= {pdm_di_sr[0], PDM_DATA};

            if (pdm_clk_sr == 2'b01) begin // 上升沿 → 采 DATA2
                smp_cnt_r <= 5'd0;
                pend_r    <= 1'b1;
            end else if (pend_r) begin
                if (smp_cnt_r == SMP_OFF_RISE[4:0]) begin
                    bit_rise <= (TEST_PDM_MUTE != 0) ? sil_tog : pdm_di_sr[1];
                    pend_r   <= 1'b0;
                    if (TEST_PDM_MUTE != 0) sil_tog <= ~sil_tog;
                end else
                    smp_cnt_r <= smp_cnt_r + 5'd1;
            end

            if (pdm_clk_sr == 2'b10) begin // 下降沿 → 采 DATA1
                smp_cnt_f <= 5'd0;
                pend_f    <= 1'b1;
            end else if (pend_f) begin
                if (smp_cnt_f == SMP_OFF_FALL[4:0]) begin
                    bit_fall <= (TEST_PDM_MUTE != 0) ? sil_tog : pdm_di_sr[1];
                    pend_f   <= 1'b0;
                end else
                    smp_cnt_f <= smp_cnt_f + 5'd1;
            end
        end
    end

    // bit_rise=DATA2(LR=VDD)，bit_fall=DATA1(LR=GND)；左右反了用 SWAP_LR
    wire signed [1:0] pdm_rise_s = bit_rise ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_fall_s = bit_fall ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_l_s = pdm_rise_s;
    wire signed [1:0] pdm_r_s = pdm_fall_s;

    // -------- CIC + DC @ bclk --------
    reg [5:0] cnt;
    reg signed [CIC_W-1:0] int1_l, int2_l, int3_l, int4_l;
    reg signed [CIC_W-1:0] comb_z1_l, comb_z2_l, comb_z3_l, comb_z4_l;
    reg signed [CIC_W-1:0] int1_r, int2_r, int3_r, int4_r;
    reg signed [CIC_W-1:0] comb_z1_r, comb_z2_r, comb_z3_r, comb_z4_r;
    wire signed [CIC_W-1:0] comb1_l = int4_l - comb_z1_l;
    wire signed [CIC_W-1:0] comb2_l = comb1_l - comb_z2_l;
    wire signed [CIC_W-1:0] comb3_l = comb2_l - comb_z3_l;
    wire signed [CIC_W-1:0] comb4_l = comb3_l - comb_z4_l;
    wire signed [CIC_W-1:0] comb1_r = int4_r - comb_z1_r;
    wire signed [CIC_W-1:0] comb2_r = comb1_r - comb_z2_r;
    wire signed [CIC_W-1:0] comb3_r = comb2_r - comb_z3_r;
    wire signed [CIC_W-1:0] comb4_r = comb3_r - comb_z4_r;

    reg signed [23:0] cic_cap_l, cic_cap_r;
    reg               cic_ready;      // 192kHz CIC输出脉冲
    reg               proc_ready;     // 48kHz 抗混叠后有效脉冲
    // 多级抽取：CIC@192kHz → 抗混叠IIR → 4x下采样 → HPF/LPF@48kHz
    reg [1:0] post_cnt;              // 第2级下采样计数器(0..3)
    reg signed [23:0] aa_l, aa_r;    // 抗混叠IIR(192kHz域)
    // 2 级级联 DC 阻断/高通，滚降 40dB/dec，有效压制 50Hz 工频及低频噪声
    // >>6: fc≈120Hz, 50Hz 衰减约 -7dB/级(共 -14dB)
    reg signed [23:0] dc_x1_l, dc_y1_l, dc_x2_l, dc_y2_l;
    reg signed [23:0] dc_x1_r, dc_y1_r, dc_x2_r, dc_y2_r;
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

    // 扩展器状态：env 包络；eg 增益（上电置地板，开门靠包络攻击）；eg_tick 步进分频
    reg signed [23:0] env;
    reg [6:0] eg;
    reg [1:0] eg_tick;
    reg [12:0] sql_cnt;   // 硬静噪保持计数：env 持续低于关门阈值的样点数
    reg [13:0] probe_cnt; // 关麦期间探声相位计数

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
    // 静音 50ms 同时让 DC blocker(τ≈5ms) 收敛，解除即干净音频。
    // ★静音计时器在独立 always（非主复位域）：板上存在毛刺复位(实机复现)，
    //   若毛刺就清零 mute_cnt → 永久静音。现要求 RESET 连续拉低 ≥1024 拍
    //   (≈333µs，真实上电/切源)才重新武装静音；毛刺对静音无影响。
    localparam [17:0] MUTE_CYCLES = 18'd153600; // 50ms @ 3.072MHz；=0 可整体关闭
    reg [17:0] mute_cnt;
    reg [9:0]  rl_cnt; // RESET 连续拉低计数（去抖）
    wire muted = (MUTE_CYCLES != 0) && (mute_cnt != MUTE_CYCLES);

    always @(posedge PDM_CLK) begin
        if (!RESET) begin
            if (rl_cnt != 10'd1023) rl_cnt <= rl_cnt + 10'd1;
        end else begin
            if (rl_cnt == 10'd1023)
                mute_cnt <= 18'd0;          // 持续复位 → 重新武装静音
            else if (muted)
                mute_cnt <= mute_cnt + 18'd1;
            rl_cnt <= 10'd0;
        end
    end
    reg signed [23:0] pcm_l_n, pcm_r_n;

    // ---- 自测试音：1kHz 正弦 LUT，48 点 @48kHz，幅度 12000（-8.7dBFS）----
    reg  [5:0]  test_idx;
    function signed [15:0] sine_lut(input [5:0] i);
        case (i)
            6'd0 : sine_lut = 16'sd0;      6'd1 : sine_lut = 16'sd1566;
            6'd2 : sine_lut = 16'sd3106;   6'd3 : sine_lut = 16'sd4592;
            6'd4 : sine_lut = 16'sd6000;   6'd5 : sine_lut = 16'sd7305;
            6'd6 : sine_lut = 16'sd8485;   6'd7 : sine_lut = 16'sd9520;
            6'd8 : sine_lut = 16'sd10392;  6'd9 : sine_lut = 16'sd11087;
            6'd10: sine_lut = 16'sd11591;  6'd11: sine_lut = 16'sd11897;
            6'd12: sine_lut = 16'sd12000;  6'd13: sine_lut = 16'sd11897;
            6'd14: sine_lut = 16'sd11591;  6'd15: sine_lut = 16'sd11087;
            6'd16: sine_lut = 16'sd10392;  6'd17: sine_lut = 16'sd9520;
            6'd18: sine_lut = 16'sd8485;   6'd19: sine_lut = 16'sd7305;
            6'd20: sine_lut = 16'sd6000;   6'd21: sine_lut = 16'sd4592;
            6'd22: sine_lut = 16'sd3106;   6'd23: sine_lut = 16'sd1566;
            6'd24: sine_lut = 16'sd0;      6'd25: sine_lut = -16'sd1566;
            6'd26: sine_lut = -16'sd3106;  6'd27: sine_lut = -16'sd4592;
            6'd28: sine_lut = -16'sd6000;  6'd29: sine_lut = -16'sd7305;
            6'd30: sine_lut = -16'sd8485;  6'd31: sine_lut = -16'sd9520;
            6'd32: sine_lut = -16'sd10392; 6'd33: sine_lut = -16'sd11087;
            6'd34: sine_lut = -16'sd11591; 6'd35: sine_lut = -16'sd11897;
            6'd36: sine_lut = -16'sd12000; 6'd37: sine_lut = -16'sd11897;
            6'd38: sine_lut = -16'sd11591; 6'd39: sine_lut = -16'sd11087;
            6'd40: sine_lut = -16'sd10392; 6'd41: sine_lut = -16'sd9520;
            6'd42: sine_lut = -16'sd8485;  6'd43: sine_lut = -16'sd7305;
            6'd44: sine_lut = -16'sd6000;  6'd45: sine_lut = -16'sd4592;
            6'd46: sine_lut = -16'sd3106;  default: sine_lut = -16'sd1566;
        endcase
    endfunction

    always @(posedge PDM_CLK or negedge RESET) begin
        if (!RESET) begin
            cnt <= 0;
            PCM_L <= 0; PCM_R <= 0; PCM_VALID <= 0;
            int1_l <= 0; int2_l <= 0; int3_l <= 0; int4_l <= 0;
            int1_r <= 0; int2_r <= 0; int3_r <= 0; int4_r <= 0;
            comb_z1_l <= 0; comb_z2_l <= 0; comb_z3_l <= 0; comb_z4_l <= 0;
            comb_z1_r <= 0; comb_z2_r <= 0; comb_z3_r <= 0; comb_z4_r <= 0;
            cic_cap_l <= 0; cic_cap_r <= 0; cic_ready <= 0; proc_ready <= 0;
            post_cnt <= 0; aa_l <= 0; aa_r <= 0;
            dc_x1_l <= 0; dc_y1_l <= 0; dc_x2_l <= 0; dc_y2_l <= 0;
            dc_x1_r <= 0; dc_y1_r <= 0; dc_x2_r <= 0; dc_y2_r <= 0;
            lpf1_l <= 0; lpf1_r <= 0; lpf2_l <= 0; lpf2_r <= 0;
            lpf3_l <= 0; lpf3_r <= 0; lpf4_l <= 0; lpf4_r <= 0;
            pre_lpf_l <= 0; pre_lpf_r <= 0;
            pcm_l_n <= 0; pcm_r_n <= 0;
            samp_req <= 0; samp_l <= 0; samp_r <= 0; fir_busy_b <= 0;
            skid_valid <= 0; skid_l <= 0; skid_r <= 0;
            fir_y_bl <= 0; fir_y_br <= 0;
            done_meta <= 0; done_sync <= 0; done_d <= 0;
            env <= 0; eg <= 7'd12; eg_tick <= 0;
            sql_cnt <= 0; probe_cnt <= 0;
            MIC_CLK_EN <= 1'b1;
            test_idx <= 0;
        end else begin
            PCM_VALID <= 1'b0;
            cic_ready <= 1'b0;

            int1_l <= int1_l + {{(CIC_W-2){pdm_l_s[1]}}, pdm_l_s};
            int2_l <= int2_l + int1_l;
            int3_l <= int3_l + int2_l;
            int4_l <= int4_l + int3_l;
            int1_r <= int1_r + {{(CIC_W-2){pdm_r_s[1]}}, pdm_r_s};
            int2_r <= int2_r + int1_r;
            int3_r <= int3_r + int2_r;
            int4_r <= int4_r + int3_r;

            if (cnt == OSR_CIC - 1) begin
                cnt <= 6'd0;
                comb_z1_l <= int4_l; comb_z2_l <= comb1_l; comb_z3_l <= comb2_l; comb_z4_l <= comb3_l;
                comb_z1_r <= int4_r; comb_z2_r <= comb1_r; comb_z3_r <= comb2_r; comb_z4_r <= comb3_r;
                cic_cap_l <= sat24(comb4_l >>> CIC_SHIFT);
                cic_cap_r <= sat24(comb4_r >>> CIC_SHIFT);
                cic_ready <= 1'b1;   // 192kHz 单周期脉冲
            end else
                cnt <= cnt + 6'd1;

            // === 第2级：抗混叠IIR + 4x下采样 (192kHz → 48kHz) ===
            // 参照 pdmmic-example 多级抽取架构，CIC×16→HB→HB→FIR
            // GW1NSR无DSP：用1阶IIR(fc≈30kHz@192k)近似半带抗混叠
            // proc_ready 在每4个CIC输出时脉冲一次，驱动后续48kHz处理链
            if (cic_ready) begin
                aa_l <= aa_l + ((cic_cap_l - aa_l) >>> 2);
                aa_r <= aa_r + ((cic_cap_r - aa_r) >>> 2);
                cic_ready <= 1'b0;
                if (post_cnt == OSR_POST - 1) begin
                    post_cnt   <= 2'd0;
                    proc_ready <= 1'b1;  // 48kHz：aa_l/r 已稳定有效
                end else begin
                    post_cnt   <= post_cnt + 2'd1;
                    proc_ready <= 1'b0;
                end
            end else begin
                proc_ready <= 1'b0;
            end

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
                reg signed [23:0] dc2_l, dc2_r;  // 第2级HPF输出
                reg signed [23:0] leak_l, leak_r, step_l, step_r;
                reg signed [31:0] by_l, by_r;
                reg signed [23:0] a_l, a_r, b_l, b_r, c_l, c_r, d_l, d_r;
                reg signed [17:0] s18_l, s18_r;
                reg signed [31:0] s_l, s_r;
                reg signed [23:0] t_l, t_r;
                reg signed [23:0] p_l, p_r;
                reg signed [23:0] ax_l, ax_r, mx, env_n, ge_l, ge_r;
                reg signed [23:0] dec;
                reg        [6:0]  gt;
                reg        [23:0] gtw;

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

                    // ---- 连续比率扩展：包络更新 → 连续目标增益 → 斜坡 → 应用 ----
                    if (EXP_EN != 0) begin
                        ax_l = (c_l >= 0) ? c_l : -c_l;
                        ax_r = (c_r >= 0) ? c_r : -c_r;
                        mx = (ax_l > ax_r) ? ax_l : ax_r;
                        if (mx > env) begin
                            env_n = env + ((mx - env) >>> EXP_ATK);
                        end else begin
                            // 移位死区消除：(env-mx)<2^EXP_REL 时移位结果为 0，
                            // 包络会卡死在 底噪+2048 → 说话后沙沙永不消失。
                            // 步进保底 1，包络才能回落到真实底噪（≈43ms 收尾）。
                            dec = (env - mx) >>> EXP_REL;
                            if (dec == 24'd0) dec = 24'd1;
                            env_n = env - dec;
                        end
                        env <= env_n;
                        gtw = env_n >>> EXP_UNITY_SH;
                        if (gtw > 24'd64)         gt = 7'd64;
                        else if (gtw < EXP_FLOOR) gt = EXP_FLOOR;
                        else                      gt = gtw[6:0];
                        // 硬静噪：包络 <CLOSE 累计 HOLD 样点后锁存静噪，
                        // 直到 >OPEN（语音回来）才解锁；gt=0 → 输出真零，
                        // 下游 AGC/信号检测失去"活动"依据，必然释放 → 绝对安静
                        if (EXP_SQL_EN != 0) begin
                            if (env_n >= EXP_SQL_OPEN) begin
                                sql_cnt   <= 13'd0;
                                probe_cnt <= 14'd0;
                            end else if (sql_cnt >= SQL_HOLD) begin
                                gt = 7'd0;
                                if (GATE_MIC_CLK != 0) begin
                                    if (probe_cnt >= PROBE_PERIOD - 1)
                                        probe_cnt <= 14'd0;
                                    else
                                        probe_cnt <= probe_cnt + 14'd1;
                                end
                            end else if (env_n < EXP_SQL_CLOSE) begin
                                sql_cnt <= sql_cnt + 13'd1;
                            end
                        end
                        MIC_CLK_EN <= 1'b1; // 存档结论：关麦时钟会啸叫
                        eg_tick <= eg_tick + 2'd1;
                        if (eg_tick == 2'd3) begin
                            if (eg < gt)      eg <= eg + 7'd1;
                            else if (eg > gt) eg <= eg - 7'd1;
                        end
                        ge_l = sat24((c_l * $signed({1'b0, eg})) >>> 6);
                        ge_r = sat24((c_r * $signed({1'b0, eg})) >>> 6);
                    end else begin
                        ge_l = c_l;
                        ge_r = c_r;
                    end
                    if (SWAP_LR != 0) begin
                        pcm_l_n = pack_i2s16({{8{ge_r[23]}}, ge_r});
                        pcm_r_n = pack_i2s16({{8{ge_l[23]}}, ge_l});
                    end else begin
                        pcm_l_n = pack_i2s16({{8{ge_l[23]}}, ge_l});
                        pcm_r_n = pack_i2s16({{8{ge_r[23]}}, ge_r});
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

                // 2) 再处理抗混叠后样点（用 busy_nxt，避免同拍竞态）
                if (proc_ready) begin
                    // === 2级级联高通滤波器（DC阻断 + 低频噪声压制）===
                    // H(z) = [(1-z⁻¹)/(1-63/64·z⁻¹)]²  fc≈120Hz/级
                    // 50Hz 衰减 -14dB，100Hz -3dB，有效压制工频及<550Hz底噪
                    // 第1级：y1 = (x - x1_prev) + y1_prev - y1_prev/64
                    leak_l = dc_y1_l >>> 6;
                    if (dc_y1_l > 24'sd0 && leak_l == 24'sd0) leak_l = 24'sd1;
                    leak_r = dc_y1_r >>> 6;
                    if (dc_y1_r > 24'sd0 && leak_r == 24'sd0) leak_r = 24'sd1;
                    dc_l = (aa_l - dc_x1_l) + (dc_y1_l - leak_l);
                    dc_r = (aa_r - dc_x1_r) + (dc_y1_r - leak_r);
                    dc_x1_l <= aa_l; dc_y1_l <= dc_l;
                    dc_x1_r <= aa_r; dc_y1_r <= dc_r;
                    // 第2级：级联加倍滚降至 40dB/dec
                    leak_l = dc_y2_l >>> 6;
                    if (dc_y2_l > 24'sd0 && leak_l == 24'sd0) leak_l = 24'sd1;
                    leak_r = dc_y2_r >>> 6;
                    if (dc_y2_r > 24'sd0 && leak_r == 24'sd0) leak_r = 24'sd1;
                    dc2_l = (dc_l - dc_x2_l) + (dc_y2_l - leak_l);
                    dc2_r = (dc_r - dc_x2_r) + (dc_y2_r - leak_r);
                    dc_x2_l <= dc_l; dc_y2_l <= dc2_l;
                    dc_x2_r <= dc_r; dc_y2_r <= dc2_r;

                    if (BYPASS_FIR != 0) begin
                        a_l = lpf1_l + ((dc2_l - lpf1_l) >>> LPF_SHIFT);
                        a_r = lpf1_r + ((dc2_r - lpf1_r) >>> LPF_SHIFT);
                        b_l = lpf2_l + ((a_l - lpf2_l) >>> LPF_SHIFT);
                        b_r = lpf2_r + ((a_r - lpf2_r) >>> LPF_SHIFT);
                        c_l = lpf3_l + ((b_l - lpf3_l) >>> LPF_SHIFT);
                        c_r = lpf3_r + ((b_r - lpf3_r) >>> LPF_SHIFT);
                        // 第 4 级再砍一层高频沙沙
                        d_l = lpf4_l + ((c_l - lpf4_l) >>> LPF_SHIFT);
                        d_r = lpf4_r + ((c_r - lpf4_r) >>> LPF_SHIFT);
                        lpf1_l <= a_l; lpf1_r <= a_r;
                        lpf2_l <= b_l; lpf2_r <= b_r;
                        lpf3_l <= c_l; lpf3_r <= c_r;
                        lpf4_l <= d_l; lpf4_r <= d_r;
                        by_l = softclip({{8{d_l[23]}}, d_l} <<< BYPASS_GAIN);
                        by_r = softclip({{8{d_r[23]}}, d_r} <<< BYPASS_GAIN);
                        t_l = by_l[23:0];
                        t_r = by_r[23:0];
                        if (EXP_EN != 0) begin
                            ax_l = (t_l >= 0) ? t_l : -t_l;
                            ax_r = (t_r >= 0) ? t_r : -t_r;
                            mx = (ax_l > ax_r) ? ax_l : ax_r;
                            if (mx > env)
                                env_n = env + ((mx - env) >>> EXP_ATK);
                            else begin
                                dec = (env - mx) >>> EXP_REL;
                                if (dec == 24'd0) dec = 24'd1;
                                env_n = env - dec;
                            end
                            env <= env_n;
                            gtw = env_n >>> EXP_UNITY_SH;
                            if (gtw > 24'd64)         gt = 7'd64;
                            else if (gtw < EXP_FLOOR) gt = EXP_FLOOR;
                            else                      gt = gtw[6:0];
                            eg_tick <= eg_tick + 2'd1;
                            if (eg_tick == 2'd3) begin
                                if (eg < gt)      eg <= eg + 7'd1;
                                else if (eg > gt) eg <= eg - 7'd1;
                            end
                            ge_l = sat24((t_l * $signed({1'b0, eg})) >>> 6);
                            ge_r = sat24((t_r * $signed({1'b0, eg})) >>> 6);
                        end else begin
                            ge_l = t_l;
                            ge_r = t_r;
                        end
                        MIC_CLK_EN <= 1'b1;
                        if (SWAP_LR != 0) begin
                            PCM_L <= pack_i2s16({{8{ge_r[23]}}, ge_r});
                            PCM_R <= pack_i2s16({{8{ge_l[23]}}, ge_l});
                        end else begin
                            PCM_L <= pack_i2s16({{8{ge_l[23]}}, ge_l});
                            PCM_R <= pack_i2s16({{8{ge_r[23]}}, ge_r});
                        end
                        PCM_VALID <= ~muted;
                    end else begin
                        // 前置 LPF 再进 FIR，先砍一层高频沙沙
                        // 同型移位死区保底：正向差值<2^SHIFT 时步进为 0 会残留直流
                        step_l = (dc2_l - pre_lpf_l) >>> PRE_LPF_SHIFT;
                        if ((dc2_l > pre_lpf_l) && step_l == 24'sd0) step_l = 24'sd1;
                        step_r = (dc2_r - pre_lpf_r) >>> PRE_LPF_SHIFT;
                        if ((dc2_r > pre_lpf_r) && step_r == 24'sd0) step_r = 24'sd1;
                        p_l = pre_lpf_l + step_l;
                        p_r = pre_lpf_r + step_r;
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

            // ---- 自测试音：连续 1kHz 正弦（配合顶层四相引脚隔离作时间标记）----
            if (TEST_SINE != 0 && proc_ready) begin
                test_idx  <= (test_idx == 6'd47) ? 6'd0 : test_idx + 6'd1;
                PCM_L     <= {sine_lut(test_idx), 8'b0};
                PCM_R     <= {sine_lut(test_idx), 8'b0};
                PCM_VALID <= ~muted;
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
