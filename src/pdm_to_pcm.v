// ========================================
// PDM→PCM
// BYPASS_FIR=1：bclk 域 CIC+DC+LPF（已验证：人声+轻沙）
// BYPASS_FIR=0：bclk 域 CIC+DC → FAST_CLK 域 97-tap 对称 FIR
//   FIR 每抽头：ADDR → CAPT(锁存) → MAC，跑在 pll_4x(~98MHz)，避免 bclk 上抢拍错位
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

    // 0=快钟 FIR（低通 CIC 补偿，压沙沙）；1=旁路（3 阶 IIR，人声+轻沙）
    localparam integer BYPASS_FIR   = 0;
    localparam integer MONO_FALLING = 1;

    localparam integer OSR         = 64;
    localparam integer CIC_W       = 32;
    // FIR/旁路统一 CIC_SHIFT=6（与通声旁路同前端）
    localparam integer CIC_SHIFT   = 6;
    // 旁路是 <<< BYPASS_GAIN；FIR 后 << FIR_GAIN 对齐响度（勿再 >>PCM_DIV，否则正常说话无声）
    localparam integer FIR_GAIN    = 5;
    localparam integer BYPASS_GAIN = 5;
    localparam integer LPF_SHIFT   = 3;
    localparam integer SWAP_LR     = 0;
    localparam integer FIR_TAPS    = 97;
    localparam integer FIR_HALF    = 48;

    localparam [2:0] ST_IDLE  = 3'd0;
    localparam [2:0] ST_WRITE = 3'd1;
    localparam [2:0] ST_ADDR  = 3'd2;
    localparam [2:0] ST_CAPT  = 3'd3;
    localparam [2:0] ST_MAC   = 3'd4;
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

    // -------- PDM DDR --------
    reg pdm_fall;
    always @(negedge PDM_CLK or negedge RESET) begin
        if (!RESET) pdm_fall <= 1'b0;
        else        pdm_fall <= PDM_DATA;
    end
    wire signed [1:0] pdm_rise_s = PDM_DATA ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_fall_s = pdm_fall ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_l_s = MONO_FALLING ? pdm_fall_s : pdm_rise_s;
    wire signed [1:0] pdm_r_s = pdm_fall_s;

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

    // bclk → fast handshake
    reg               samp_req;
    reg signed [17:0] samp_l, samp_r;
    reg               fir_busy_b; // bclk view: ignore new samp while FIR busy

    // fast → bclk result
    reg               fir_done_f;
    reg signed [31:0] fir_y_l, fir_y_r;
    reg               done_meta, done_sync, done_d;

    // -------- FIR @ FAST_CLK --------
    reg [2:0] fir_st;
    reg [5:0] tap_addr;
    reg       mac_ce, ram_we, mac_first_r;
    reg [6:0] wptr, newest, rd_idx0, rd_idx1, coeff_ad;
    reg signed [17:0] wr_l, wr_r, a_l_r, a_r_r, b_r;
    reg               req_meta, req_sync, req_d;

    wire signed [17:0] x_l0, x_l1, x_r0, x_r1, h_coeff;
    wire [53:0] mac_dout_l_u, mac_dout_r_u;
    wire signed [53:0] mac_dout_l = $signed(mac_dout_l_u);
    wire signed [53:0] mac_dout_r = $signed(mac_dout_r_u);
    wire [54:0] mac_caso_l, mac_caso_r;

    wire at_center = (rd_idx0 == rd_idx1);
    wire signed [18:0] pre_l =
        at_center ? {x_l0[17], x_l0} : ($signed(x_l0) + $signed(x_l1));
    wire signed [18:0] pre_r =
        at_center ? {x_r0[17], x_r0} : ($signed(x_r0) + $signed(x_r1));

    wire signed [53:0] mac_c_l = mac_first_r ? 54'sd0 : mac_dout_l;
    wire signed [53:0] mac_c_r = mac_first_r ? 54'sd0 : mac_dout_r;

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
    always @(posedge PDM_CLK or negedge RESET) begin
        if (!RESET) begin
            cnt <= 0;
            PCM_L <= 0; PCM_R <= 0; PCM_VALID <= 0;
            int1_l <= 0; int2_l <= 0; int3_l <= 0;
            int1_r <= 0; int2_r <= 0; int3_r <= 0;
            comb_z1_l <= 0; comb_z2_l <= 0; comb_z3_l <= 0;
            comb_z1_r <= 0; comb_z2_r <= 0; comb_z3_r <= 0;
            cic_cap_l <= 0; cic_cap_r <= 0; cic_ready <= 0;
            dc_x1_l <= 0; dc_y1_l <= 0; dc_x1_r <= 0; dc_y1_r <= 0;
            lpf1_l <= 0; lpf1_r <= 0; lpf2_l <= 0; lpf2_r <= 0;
            lpf3_l <= 0; lpf3_r <= 0;
            samp_req <= 0; samp_l <= 0; samp_r <= 0; fir_busy_b <= 0;
            done_meta <= 0; done_sync <= 0; done_d <= 0;
        end else begin
            PCM_VALID <= 1'b0;
            cic_ready <= 1'b0;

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

            // sync fir_done
            done_meta <= fir_done_f;
            done_sync <= done_meta;
            done_d    <= done_sync;
            if (done_sync != done_d)
                fir_busy_b <= 1'b0;

            if (cic_ready) begin
                begin : dc_kick
                    reg signed [23:0] dc_l, dc_r;
                    reg signed [31:0] by_l, by_r;
                    reg signed [23:0] a_l, a_r, b_l, b_r, c_l, c_r;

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
                        PCM_VALID <= 1'b1;
                    end else if (!fir_busy_b) begin
                        samp_l     <= sat18({{8{dc_l[23]}}, dc_l});
                        samp_r     <= sat18({{8{dc_r[23]}}, dc_r});
                        samp_req   <= ~samp_req;
                        fir_busy_b <= 1'b1;
                    end
                end
            end

            // take FIR result
            if (BYPASS_FIR == 0 && (done_sync != done_d)) begin
                if (SWAP_LR != 0) begin
                    PCM_L <= pack_i2s16(fir_y_r); PCM_R <= pack_i2s16(fir_y_l);
                end else begin
                    PCM_L <= pack_i2s16(fir_y_l); PCM_R <= pack_i2s16(fir_y_r);
                end
                PCM_VALID <= 1'b1;
            end
        end
    end

    // ===== FAST_CLK FIR =====
    always @(posedge FAST_CLK or negedge RESET) begin
        if (!RESET) begin
            fir_st <= ST_IDLE; tap_addr <= 0;
            mac_ce <= 0; ram_we <= 0; mac_first_r <= 0;
            wptr <= 0; newest <= 0;
            rd_idx0 <= 0; rd_idx1 <= 0; coeff_ad <= 0;
            wr_l <= 0; wr_r <= 0;
            a_l_r <= 0; a_r_r <= 0; b_r <= 0;
            req_meta <= 0; req_sync <= 0; req_d <= 0;
            fir_done_f <= 0; fir_y_l <= 0; fir_y_r <= 0;
        end else begin
            mac_ce <= 1'b0;
            ram_we <= 1'b0;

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
                    fir_st   <= ST_ADDR;
                end
                ST_ADDR: begin
                    rd_idx0  <= wrap_sub(newest, {1'b0, tap_addr});
                    rd_idx1  <= wrap_sub(newest, 7'd96 - {1'b0, tap_addr});
                    coeff_ad <= {1'b0, tap_addr};
                    fir_st   <= ST_CAPT;
                end
                ST_CAPT: begin
                    a_l_r       <= sat18_19(pre_l);
                    a_r_r       <= sat18_19(pre_r);
                    b_r         <= h_coeff;
                    mac_first_r <= (tap_addr == 6'd0);
                    fir_st      <= ST_MAC;
                end
                ST_MAC: begin
                    mac_ce <= 1'b1;
                    if (tap_addr == FIR_HALF[5:0])
                        fir_st <= ST_WAIT;
                    else begin
                        tap_addr <= tap_addr + 6'd1;
                        fir_st   <= ST_ADDR;
                    end
                end
                ST_WAIT: fir_st <= ST_OUT;
                ST_OUT: begin
                    fir_y_l    <= (mac_dout_l >>> 15) <<< FIR_GAIN;
                    fir_y_r    <= (mac_dout_r >>> 15) <<< FIR_GAIN;
                    fir_done_f <= ~fir_done_f;
                    fir_st     <= ST_IDLE;
                end
                default: fir_st <= ST_IDLE;
            endcase
        end
    end

endmodule
