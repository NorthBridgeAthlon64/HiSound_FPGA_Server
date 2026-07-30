// ========================================
// PDM→PCM（对齐 STM32H7 DFSDM 回环链路，双麦 DDR）
// ① 单线 PDM_DATA：上升沿 = 左麦，下降沿 = 右麦（SWAP_LR=1 可对调）
// ② 每通道 3 阶 CIC，OSR=64（≈ DFSDM Sinc3/FOSR64）
// ③ 1-pole DC blocker（~40 Hz @48 kHz）：y = x-x1 + (1-1/256)*y1
// ④ 97 抽头 Q15 FIR：CIC 通带补偿 + 语音段抬升（系数同 H7 AppRx）
// ⑤ 数字增益 + 24bit 饱和 → PCM_L / PCM_R
// PDM_CLK 与 I2S BCLK 在 BD 中同源。RESET 低有效。
// ========================================
module PDM_TO_PCM (
    input  wire        PDM_CLK,
    input  wire        PDM_DATA,
    input  wire        RESET,
    output reg  [23:0] PCM_L,
    output reg  [23:0] PCM_R,
    output reg         PCM_VALID
);

    localparam integer OSR           = 64;
    localparam integer CIC_OUT_SHIFT = 6;
    // 贴近 H7 RightBitShift=2；过响/削波时只调此值
    localparam integer GAIN_SHIFT    = 2;
    // 1：交换 L/R 输出（板级 SELECT 反了时用）
    localparam integer SWAP_LR       = 0;

    localparam integer FIR_TAPS   = 97;
    localparam integer FIR_MACS   = 2;
    localparam integer FIR_CYCLES = (FIR_TAPS + FIR_MACS - 1) / FIR_MACS; // 49

    // H7 AppRx.c s_fir_h[] — CIC compensate + speech presence
    function automatic signed [15:0] fir_coeff;
        input integer idx;
        begin
            case (idx)
                0: fir_coeff = 16'sd0;       1: fir_coeff = 16'sd0;
                2: fir_coeff = -16'sd1;      3: fir_coeff = -16'sd1;
                4: fir_coeff = -16'sd1;      5: fir_coeff = -16'sd2;
                6: fir_coeff = -16'sd2;      7: fir_coeff = 16'sd0;
                8: fir_coeff = -16'sd2;      9: fir_coeff = 16'sd1;
                10: fir_coeff = 16'sd4;     11: fir_coeff = 16'sd1;
                12: fir_coeff = 16'sd6;     13: fir_coeff = 16'sd4;
                14: fir_coeff = 16'sd14;    15: fir_coeff = 16'sd17;
                16: fir_coeff = 16'sd7;     17: fir_coeff = 16'sd45;
                18: fir_coeff = 16'sd34;    19: fir_coeff = 16'sd11;
                20: fir_coeff = 16'sd68;    21: fir_coeff = 16'sd38;
                22: fir_coeff = 16'sd28;    23: fir_coeff = 16'sd81;
                24: fir_coeff = 16'sd68;    25: fir_coeff = 16'sd119;
                26: fir_coeff = 16'sd55;    27: fir_coeff = 16'sd46;
                28: fir_coeff = 16'sd130;   29: fir_coeff = -16'sd209;
                30: fir_coeff = -16'sd161;  31: fir_coeff = 16'sd14;
                32: fir_coeff = -16'sd435;  33: fir_coeff = -16'sd137;
                34: fir_coeff = 16'sd98;    35: fir_coeff = -16'sd186;
                36: fir_coeff = 16'sd38;    37: fir_coeff = -16'sd447;
                38: fir_coeff = -16'sd210;  39: fir_coeff = -16'sd667;
                40: fir_coeff = -16'sd2616; 41: fir_coeff = 16'sd132;
                42: fir_coeff = -16'sd764;  43: fir_coeff = -16'sd4849;
                44: fir_coeff = 16'sd4486;  45: fir_coeff = 16'sd2787;
                46: fir_coeff = -16'sd10909;47: fir_coeff = 16'sd16794;
                48: fir_coeff = 16'sd32767; 49: fir_coeff = 16'sd16794;
                50: fir_coeff = -16'sd10909;51: fir_coeff = 16'sd2787;
                52: fir_coeff = 16'sd4486;  53: fir_coeff = -16'sd4849;
                54: fir_coeff = -16'sd764;  55: fir_coeff = 16'sd132;
                56: fir_coeff = -16'sd2616; 57: fir_coeff = -16'sd667;
                58: fir_coeff = -16'sd210;  59: fir_coeff = -16'sd447;
                60: fir_coeff = 16'sd38;    61: fir_coeff = -16'sd186;
                62: fir_coeff = 16'sd98;    63: fir_coeff = -16'sd137;
                64: fir_coeff = -16'sd435;  65: fir_coeff = 16'sd14;
                66: fir_coeff = -16'sd161;  67: fir_coeff = -16'sd209;
                68: fir_coeff = 16'sd130;   69: fir_coeff = 16'sd46;
                70: fir_coeff = 16'sd55;    71: fir_coeff = 16'sd119;
                72: fir_coeff = 16'sd68;    73: fir_coeff = 16'sd81;
                74: fir_coeff = 16'sd28;    75: fir_coeff = 16'sd38;
                76: fir_coeff = 16'sd68;    77: fir_coeff = 16'sd11;
                78: fir_coeff = 16'sd34;    79: fir_coeff = 16'sd45;
                80: fir_coeff = 16'sd7;     81: fir_coeff = 16'sd17;
                82: fir_coeff = 16'sd14;    83: fir_coeff = 16'sd4;
                84: fir_coeff = 16'sd6;     85: fir_coeff = 16'sd1;
                86: fir_coeff = 16'sd4;     87: fir_coeff = 16'sd1;
                88: fir_coeff = -16'sd2;    89: fir_coeff = 16'sd0;
                90: fir_coeff = -16'sd2;    91: fir_coeff = -16'sd2;
                92: fir_coeff = -16'sd1;    93: fir_coeff = -16'sd1;
                94: fir_coeff = -16'sd1;    95: fir_coeff = 16'sd0;
                96: fir_coeff = 16'sd0;
                default: fir_coeff = 16'sd0;
            endcase
        end
    endfunction

    function automatic signed [23:0] sat24;
        input signed [31:0] x;
        begin
            if (x > 32'sd8388607)
                sat24 = 24'sh7FFFFF;
            else if (x < -32'sd8388608)
                sat24 = 24'sh800000;
            else
                sat24 = x[23:0];
        end
    endfunction

    function automatic [6:0] fir_prev;
        input [6:0] idx;
        begin
            if (idx == 7'd0)
                fir_prev = FIR_TAPS - 1;
            else
                fir_prev = idx - 7'd1;
        end
    endfunction

    // -------- DDR：下降沿采右麦，上升沿域使用 --------
    reg pdm_r_ne;
    always @(negedge PDM_CLK or negedge RESET) begin
        if (!RESET)
            pdm_r_ne <= 1'b0;
        else
            pdm_r_ne <= PDM_DATA;
    end

    wire signed [1:0] pdm_l_s = PDM_DATA ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_r_s = pdm_r_ne ? 2'sd1 : -2'sd1;

    // -------- 双通道 3 阶 CIC --------
    reg [5:0] cnt;

    reg signed [47:0] int1_l, int2_l, int3_l;
    reg signed [47:0] comb_z1_l, comb_z2_l, comb_z3_l;
    reg signed [47:0] int1_r, int2_r, int3_r;
    reg signed [47:0] comb_z1_r, comb_z2_r, comb_z3_r;

    wire signed [47:0] comb1_l = int3_l - comb_z1_l;
    wire signed [47:0] comb2_l = comb1_l - comb_z2_l;
    wire signed [47:0] comb3_l = comb2_l - comb_z3_l;
    wire signed [47:0] comb1_r = int3_r - comb_z1_r;
    wire signed [47:0] comb2_r = comb1_r - comb_z2_r;
    wire signed [47:0] comb3_r = comb2_r - comb_z3_r;

    // -------- 1-pole DC + FIR --------
    reg signed [31:0] dc_x1_l, dc_y1_l;
    reg signed [31:0] dc_x1_r, dc_y1_r;

    reg signed [31:0] fir_z_l [0:FIR_TAPS-1];
    reg signed [31:0] fir_z_r [0:FIR_TAPS-1];
    reg [6:0]         fir_w_l;
    reg [6:0]         fir_w_r;

    reg               fir_busy;
    reg [5:0]         fir_step;
    reg [6:0]         fir_tap;      // next coeff index (0..96)
    reg [6:0]         fir_idx_l;    // delay-line read ptr (newest first)
    reg [6:0]         fir_idx_r;
    reg signed [63:0] fir_acc_l;
    reg signed [63:0] fir_acc_r;

    // CIC 抽取结果寄存；下一拍做 DC 并启动 FIR
    reg signed [31:0] cic_cap_l;
    reg signed [31:0] cic_cap_r;
    reg               cic_ready;

    integer i;

    always @(posedge PDM_CLK or negedge RESET) begin
        if (!RESET) begin
            cnt       <= 6'd0;
            PCM_L     <= 24'd0;
            PCM_R     <= 24'd0;
            PCM_VALID <= 1'b0;
            int1_l <= 48'sd0; int2_l <= 48'sd0; int3_l <= 48'sd0;
            int1_r <= 48'sd0; int2_r <= 48'sd0; int3_r <= 48'sd0;
            comb_z1_l <= 48'sd0; comb_z2_l <= 48'sd0; comb_z3_l <= 48'sd0;
            comb_z1_r <= 48'sd0; comb_z2_r <= 48'sd0; comb_z3_r <= 48'sd0;
            dc_x1_l <= 32'sd0; dc_y1_l <= 32'sd0;
            dc_x1_r <= 32'sd0; dc_y1_r <= 32'sd0;
            fir_w_l <= 7'd0; fir_w_r <= 7'd0;
            fir_busy <= 1'b0;
            fir_step <= 6'd0;
            fir_tap  <= 7'd0;
            fir_idx_l <= 7'd0;
            fir_idx_r <= 7'd0;
            fir_acc_l <= 64'sd0;
            fir_acc_r <= 64'sd0;
            cic_cap_l <= 32'sd0;
            cic_cap_r <= 32'sd0;
            cic_ready <= 1'b0;
            for (i = 0; i < FIR_TAPS; i = i + 1) begin
                fir_z_l[i] <= 32'sd0;
                fir_z_r[i] <= 32'sd0;
            end
        end else begin
            PCM_VALID <= 1'b0;
            cic_ready <= 1'b0;

            // --- CIC integrators ---
            int1_l <= int1_l + {{46{pdm_l_s[1]}}, pdm_l_s};
            int2_l <= int2_l + int1_l;
            int3_l <= int3_l + int2_l;
            int1_r <= int1_r + {{46{pdm_r_s[1]}}, pdm_r_s};
            int2_r <= int2_r + int1_r;
            int3_r <= int3_r + int2_r;

            if (cnt == OSR - 1) begin
                cnt <= 6'd0;

                comb_z1_l <= int3_l;
                comb_z2_l <= comb1_l;
                comb_z3_l <= comb2_l;
                comb_z1_r <= int3_r;
                comb_z2_r <= comb1_r;
                comb_z3_r <= comb2_r;

                cic_cap_l <= comb3_l >>> CIC_OUT_SHIFT;
                cic_cap_r <= comb3_r >>> CIC_OUT_SHIFT;
                cic_ready <= 1'b1;
            end else begin
                cnt <= cnt + 6'd1;
            end

            // --- DC + push FIR delay + start MAC engine ---
            if (cic_ready) begin
                begin : dc_kick
                    reg signed [31:0] dc_l, dc_r;

                    dc_l = (cic_cap_l - dc_x1_l) + (dc_y1_l - (dc_y1_l >>> 8));
                    dc_r = (cic_cap_r - dc_x1_r) + (dc_y1_r - (dc_y1_r >>> 8));
                    dc_x1_l <= cic_cap_l;
                    dc_y1_l <= dc_l;
                    dc_x1_r <= cic_cap_r;
                    dc_y1_r <= dc_r;

                    fir_z_l[fir_w_l] <= dc_l;
                    fir_z_r[fir_w_r] <= dc_r;
                    fir_idx_l <= fir_w_l;
                    fir_idx_r <= fir_w_r;

                    if (fir_w_l == FIR_TAPS - 1)
                        fir_w_l <= 7'd0;
                    else
                        fir_w_l <= fir_w_l + 7'd1;
                    if (fir_w_r == FIR_TAPS - 1)
                        fir_w_r <= 7'd0;
                    else
                        fir_w_r <= fir_w_r + 7'd1;

                    fir_acc_l <= 64'sd0;
                    fir_acc_r <= 64'sd0;
                    fir_tap   <= 7'd0;
                    fir_step  <= 6'd0;
                    fir_busy  <= 1'b1;
                end
            end else if (fir_busy) begin
                // 2 MAC / cycle / channel（49 拍内完成，落入 OSR=64 窗口）
                begin : fir_mac_step
                    reg [6:0] idx_l0, idx_l1, idx_r0, idx_r1;
                    reg [6:0] tap0, tap1;
                    reg signed [63:0] acc_l, acc_r;
                    reg signed [31:0] y_l, y_r, g_l, g_r;
                    reg signed [23:0] o_l, o_r;

                    tap0   = fir_tap;
                    tap1   = fir_tap + 7'd1;
                    idx_l0 = fir_idx_l;
                    idx_r0 = fir_idx_r;
                    acc_l  = fir_acc_l;
                    acc_r  = fir_acc_r;

                    acc_l = acc_l + $signed(fir_z_l[idx_l0]) * $signed(fir_coeff(tap0));
                    acc_r = acc_r + $signed(fir_z_r[idx_r0]) * $signed(fir_coeff(tap0));

                    idx_l1 = fir_prev(idx_l0);
                    idx_r1 = fir_prev(idx_r0);

                    if (tap1 < FIR_TAPS) begin
                        acc_l = acc_l + $signed(fir_z_l[idx_l1]) * $signed(fir_coeff(tap1));
                        acc_r = acc_r + $signed(fir_z_r[idx_r1]) * $signed(fir_coeff(tap1));
                        fir_idx_l <= fir_prev(idx_l1);
                        fir_idx_r <= fir_prev(idx_r1);
                        fir_tap   <= tap1 + 7'd1;
                    end else begin
                        fir_idx_l <= idx_l1;
                        fir_idx_r <= idx_r1;
                        fir_tap   <= tap1;
                    end

                    fir_acc_l <= acc_l;
                    fir_acc_r <= acc_r;

                    if (fir_step == FIR_CYCLES - 1) begin
                        fir_busy <= 1'b0;
                        y_l = acc_l >>> 15;
                        y_r = acc_r >>> 15;
                        g_l = y_l <<< GAIN_SHIFT;
                        g_r = y_r <<< GAIN_SHIFT;
                        o_l = sat24(g_l);
                        o_r = sat24(g_r);
                        if (SWAP_LR != 0) begin
                            PCM_L <= o_r;
                            PCM_R <= o_l;
                        end else begin
                            PCM_L <= o_l;
                            PCM_R <= o_r;
                        end
                        PCM_VALID <= 1'b1;
                    end else begin
                        fir_step <= fir_step + 6'd1;
                    end
                end
            end
        end
    end

endmodule
