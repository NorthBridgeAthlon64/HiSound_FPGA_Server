// ========================================
// PDM→PCM（对齐 Water_Communication AppRx）
// H7: DFSDM → DC → 97-tap FIR → >>PCM_DIV → I2S
//
// FIR 关键修复：Bypass RAM/ROM 组合读出不可直接进 DSP（同沿改地址会破坏
// A/B 保持时间 → 乘加错位 → 油炸声）。改为织物寄存器锁存 A/B 后再 CE。
// RESET 低有效
// ========================================
module PDM_TO_PCM (
    input  wire        PDM_CLK,
    input  wire        PDM_DATA,
    input  wire        RESET,
    output reg  [23:0] PCM_L,
    output reg  [23:0] PCM_R,
    output reg         PCM_VALID
);

    localparam integer BYPASS_FIR   = 1;
    localparam integer MONO_FALLING = 1;

    localparam integer OSR         = 64;
    localparam integer CIC_W       = 32;
    localparam integer CIC_SHIFT   = BYPASS_FIR ? 6 : 2;
    localparam integer PCM_DIV     = 6;
    // 回到稳定点：人声+可控沙沙；过强 LPF/清零自愈会导致说完变静音
    localparam integer BYPASS_GAIN = 5;
    localparam integer LPF_SHIFT   = 3;
    localparam integer SWAP_LR     = 0;
    localparam integer FIR_TAPS    = 97;
    localparam integer FIR_HALF    = 48;

    localparam [2:0] ST_IDLE  = 3'd0;
    localparam [2:0] ST_WRITE = 3'd1;
    localparam [2:0] ST_ADDR  = 3'd2;
    localparam [2:0] ST_LAT   = 3'd3;
    localparam [2:0] ST_RUN   = 3'd4;
    localparam [2:0] ST_WAIT  = 3'd5;
    localparam [2:0] ST_OUT   = 3'd6;

    function automatic signed [23:0] sat24;
        input signed [31:0] x;
        begin
            if (x > 32'sd8388607)       sat24 = 24'sh7FFFFF;
            else if (x < -32'sd8388608) sat24 = 24'sh800000;
            else                        sat24 = x[23:0];
        end
    endfunction

    function automatic [23:0] pack_i2s16;
        input signed [31:0] x;
        reg signed [31:0] v;
        begin
            v = x;
            if (v > 32'sd24576)
                v = 32'sd24576 + ((v - 32'sd24576) >>> 2);
            else if (v < -32'sd24576)
                v = -32'sd24576 - (((-v) - 32'sd24576) >>> 2);
            if (v > 32'sd32767)       v = 32'sd32767;
            else if (v < -32'sd32768) v = -32'sd32768;
            pack_i2s16 = {v[15:0], 8'b0};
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

    reg pdm_fall;
    always @(negedge PDM_CLK or negedge RESET) begin
        if (!RESET) pdm_fall <= 1'b0;
        else        pdm_fall <= PDM_DATA;
    end

    wire signed [1:0] pdm_rise_s = PDM_DATA ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_fall_s = pdm_fall ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_l_s = MONO_FALLING ? pdm_fall_s : pdm_rise_s;
    wire signed [1:0] pdm_r_s = pdm_fall_s;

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

    reg [2:0] fir_st;
    reg [5:0] tap_addr;
    reg       mac_ce, ram_we;
    reg [6:0] wptr, newest, rd_idx0, rd_idx1, coeff_ad;
    reg signed [17:0] wr_l, wr_r;

    // 锁存后再进 DSP，避免 Bypass 读口同沿改地址破坏保持时间
    reg signed [17:0] a_l_r, a_r_r, b_r;
    reg               mac_first_r;

    wire signed [17:0] x_l0, x_l1, x_r0, x_r1, h_coeff;
    wire [53:0] mac_dout_l_u, mac_dout_r_u;
    wire signed [53:0] mac_dout_l = $signed(mac_dout_l_u);
    wire signed [53:0] mac_dout_r = $signed(mac_dout_r_u);
    wire [54:0] mac_caso_l, mac_caso_r;

    // 中心抽头：两路读同一地址；用地址相等判断，勿用 tap_addr（锁存时 tap 尚未更新）
    wire at_center = (rd_idx0 == rd_idx1);
    wire signed [18:0] pre_l =
        at_center ? {x_l0[17], x_l0} : ($signed(x_l0) + $signed(x_l1));
    wire signed [18:0] pre_r =
        at_center ? {x_r0[17], x_r0} : ($signed(x_r0) + $signed(x_r1));

    wire signed [17:0] mac_a_l = a_l_r;
    wire signed [17:0] mac_a_r = a_r_r;
    wire signed [17:0] mac_b   = b_r;
    wire signed [53:0] mac_c_l = mac_first_r ? 54'sd0 : mac_dout_l;
    wire signed [53:0] mac_c_r = mac_first_r ? 54'sd0 : mac_dout_r;

    fir_ram u_z_l0 (
        .dout(x_l0), .clka(PDM_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(PDM_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_l), .adb(rd_idx0));
    fir_ram u_z_l1 (
        .dout(x_l1), .clka(PDM_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(PDM_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_l), .adb(rd_idx1));
    fir_ram u_z_r0 (
        .dout(x_r0), .clka(PDM_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(PDM_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_r), .adb(rd_idx0));
    fir_ram u_z_r1 (
        .dout(x_r1), .clka(PDM_CLK), .cea(ram_we), .reseta(rst_a),
        .clkb(PDM_CLK), .ceb(1'b1), .resetb(rst_a), .oce(1'b1),
        .ada(wptr), .din(wr_r), .adb(rd_idx1));

    fir_coeff_rom u_h (
        .dout(h_coeff), .clk(PDM_CLK), .oce(1'b1), .ce(1'b1),
        .reset(rst_a), .ad(coeff_ad));

    fir_mac_multalu u_mac_l (
        .dout(mac_dout_l_u), .caso(mac_caso_l),
        .a(mac_a_l), .b(mac_b), .c(mac_c_l),
        .ce(mac_ce), .clk(PDM_CLK), .reset(rst_a));
    fir_mac_multalu u_mac_r (
        .dout(mac_dout_r_u), .caso(mac_caso_r),
        .a(mac_a_r), .b(mac_b), .c(mac_c_r),
        .ce(mac_ce), .clk(PDM_CLK), .reset(rst_a));

    always @(posedge PDM_CLK or negedge RESET) begin
        if (!RESET) begin
            cnt <= 6'd0;
            PCM_L <= 24'd0; PCM_R <= 24'd0; PCM_VALID <= 1'b0;
            int1_l <= 0; int2_l <= 0; int3_l <= 0;
            int1_r <= 0; int2_r <= 0; int3_r <= 0;
            comb_z1_l <= 0; comb_z2_l <= 0; comb_z3_l <= 0;
            comb_z1_r <= 0; comb_z2_r <= 0; comb_z3_r <= 0;
            cic_cap_l <= 0; cic_cap_r <= 0; cic_ready <= 0;
            dc_x1_l <= 0; dc_y1_l <= 0; dc_x1_r <= 0; dc_y1_r <= 0;
            lpf1_l <= 0; lpf1_r <= 0; lpf2_l <= 0; lpf2_r <= 0;
            lpf3_l <= 0; lpf3_r <= 0;
            fir_st <= ST_IDLE; tap_addr <= 0;
            mac_ce <= 0; ram_we <= 0;
            wptr <= 0; newest <= 0;
            rd_idx0 <= 0; rd_idx1 <= 0; coeff_ad <= 0;
            wr_l <= 0; wr_r <= 0;
            a_l_r <= 0; a_r_r <= 0; b_r <= 0; mac_first_r <= 0;
        end else begin
            PCM_VALID <= 1'b0;
            cic_ready <= 1'b0;
            ram_we    <= 1'b0;
            mac_ce    <= 1'b0;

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
                // 只饱和，不清零（清零会在大声后把链路打成静音）
                cic_cap_l <= sat24(comb3_l >>> CIC_SHIFT);
                cic_cap_r <= sat24(comb3_r >>> CIC_SHIFT);
                cic_ready <= 1'b1;
            end else
                cnt <= cnt + 6'd1;

            if (cic_ready && fir_st == ST_IDLE) begin
                begin : dc_kick
                    reg signed [23:0] dc_l, dc_r;
                    reg signed [31:0] by_l, by_r;

                    dc_l = (cic_cap_l - dc_x1_l) + (dc_y1_l - (dc_y1_l >>> 8));
                    dc_r = (cic_cap_r - dc_x1_r) + (dc_y1_r - (dc_y1_r >>> 8));
                    dc_x1_l <= cic_cap_l; dc_y1_l <= dc_l;
                    dc_x1_r <= cic_cap_r; dc_y1_r <= dc_r;

                    if (BYPASS_FIR != 0) begin
                        begin : bypass_out
                            reg signed [23:0] a_l, a_r, b_l, b_r, c_l, c_r;
                            reg signed [31:0] g_l, g_r;
                            a_l = lpf1_l + ((dc_l - lpf1_l) >>> LPF_SHIFT);
                            a_r = lpf1_r + ((dc_r - lpf1_r) >>> LPF_SHIFT);
                            b_l = lpf2_l + ((a_l - lpf2_l) >>> LPF_SHIFT);
                            b_r = lpf2_r + ((a_r - lpf2_r) >>> LPF_SHIFT);
                            c_l = lpf3_l + ((b_l - lpf3_l) >>> LPF_SHIFT);
                            c_r = lpf3_r + ((b_r - lpf3_r) >>> LPF_SHIFT);
                            lpf1_l <= a_l; lpf1_r <= a_r;
                            lpf2_l <= b_l; lpf2_r <= b_r;
                            lpf3_l <= c_l; lpf3_r <= c_r;
                            g_l = {{8{c_l[23]}}, c_l} <<< BYPASS_GAIN;
                            g_r = {{8{c_r[23]}}, c_r} <<< BYPASS_GAIN;
                            by_l = g_l; by_r = g_r;
                        end
                        if (SWAP_LR != 0) begin
                            PCM_L <= pack_i2s16(by_r); PCM_R <= pack_i2s16(by_l);
                        end else begin
                            PCM_L <= pack_i2s16(by_l); PCM_R <= pack_i2s16(by_r);
                        end
                        PCM_VALID <= 1'b1;
                    end else begin
                        wr_l   <= sat18({{8{dc_l[23]}}, dc_l});
                        wr_r   <= sat18({{8{dc_r[23]}}, dc_r});
                        newest <= wptr;
                        fir_st <= ST_WRITE;
                    end
                end
            end else if (BYPASS_FIR == 0) begin
                case (fir_st)
                    ST_WRITE: begin
                        ram_we <= 1'b1;
                        if (wptr == FIR_TAPS - 1) wptr <= 7'd0;
                        else                      wptr <= wptr + 7'd1;
                        fir_st <= ST_ADDR;
                    end
                    ST_ADDR: begin
                        // 给 tap0 地址，下一拍 LAT 锁存
                        rd_idx0  <= newest;
                        rd_idx1  <= wrap_sub(newest, 7'd96);
                        coeff_ad <= 7'd0;
                        tap_addr <= 6'd0;
                        fir_st   <= ST_LAT;
                    end
                    ST_LAT: begin
                        // 锁存 tap0；预取 tap1 地址（本拍不 CE）
                        a_l_r       <= sat18_19(pre_l);
                        a_r_r       <= sat18_19(pre_r);
                        b_r         <= h_coeff;
                        mac_first_r <= 1'b1;
                        rd_idx0     <= wrap_sub(newest, 7'd1);
                        rd_idx1     <= wrap_sub(newest, 7'd95);
                        coeff_ad    <= 7'd1;
                        tap_addr    <= 6'd0;
                        fir_st      <= ST_RUN;
                    end
                    ST_RUN: begin
                        // 用已锁存的 A/B 做 MAC；同时锁存“当前地址”上的下一抽头
                        mac_ce <= 1'b1;
                        if (tap_addr == FIR_HALF[5:0]) begin
                            fir_st <= ST_WAIT;
                        end else begin
                            begin : next_tap
                                reg [5:0] nt;
                                nt = tap_addr + 6'd1;
                                a_l_r       <= sat18_19(pre_l);
                                a_r_r       <= sat18_19(pre_r);
                                b_r         <= h_coeff;
                                mac_first_r <= 1'b0;
                                tap_addr    <= nt;
                                if (nt != FIR_HALF[5:0]) begin
                                    rd_idx0  <= wrap_sub(newest, {1'b0, nt} + 7'd1);
                                    rd_idx1  <= wrap_sub(newest, 7'd96 - ({1'b0, nt} + 7'd1));
                                    coeff_ad <= {1'b0, nt} + 7'd1;
                                end
                            end
                        end
                    end
                    ST_WAIT: begin
                        fir_st <= ST_OUT;
                    end
                    ST_OUT: begin
                        begin : fir_out
                            reg signed [53:0] sh_l, sh_r;
                            reg signed [31:0] y_l, y_r;
                            sh_l = mac_dout_l >>> 15;
                            sh_r = mac_dout_r >>> 15;
                            y_l = sh_l[31:0] >>> PCM_DIV;
                            y_r = sh_r[31:0] >>> PCM_DIV;
                            if (SWAP_LR != 0) begin
                                PCM_L <= pack_i2s16(y_r); PCM_R <= pack_i2s16(y_l);
                            end else begin
                                PCM_L <= pack_i2s16(y_l); PCM_R <= pack_i2s16(y_r);
                            end
                            PCM_VALID <= 1'b1;
                            fir_st    <= ST_IDLE;
                        end
                    end
                    default: fir_st <= ST_IDLE;
                endcase
            end
        end
    end

endmodule
