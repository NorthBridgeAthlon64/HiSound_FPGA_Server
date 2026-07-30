// ========================================
// PDM→PCM（对齐 Water_Communication AppRx）
// BYPASS_FIR=1：CIC+DC+双极点LPF+增益（无门限、不走 RAM）
// BYPASS_FIR=0：再加 97-tap FIR（需 ST_LAT 对齐 ROM）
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

    // 1=旁路（无 RAM/FIR）；0=FIR。当前现象与 RAM 无关。
    localparam integer BYPASS_FIR = 1;
    // 1=与 STM DFSDM SPI_FALLING 一致：只采下降沿，L=R 复制
    localparam integer MONO_FALLING = 1;

    localparam integer OSR        = 64;
    localparam integer CIC_W      = 28;
    localparam integer CIC_SHIFT  = BYPASS_FIR ? 6 : 2;
    // FIR 路径：AppRx PCM_DIV=6。旁路不用右移，改用 BYPASS_GAIN 左移。
    localparam integer PCM_DIV    = 6;
    // 旧可通声路径约等价 int16≈(dc<<4)；4 起步，破音再降，太小再加到 5/6
    localparam integer BYPASS_GAIN = 4;
    // 两级一阶 LPF，压裸 CIC 混叠滋滋声（无门限，安静时应有轻微底噪）
    localparam integer LPF_SHIFT  = 3;
    localparam integer SWAP_LR    = 0;
    localparam integer FIR_TAPS   = 97;
    localparam integer FIR_HALF   = 48;

    localparam [2:0] ST_IDLE  = 3'd0;
    localparam [2:0] ST_WRITE = 3'd1;
    localparam [2:0] ST_ADDR  = 3'd2;
    localparam [2:0] ST_LAT   = 3'd3;
    localparam [2:0] ST_RUN   = 3'd4;
    localparam [2:0] ST_WAIT  = 3'd5;
    localparam [2:0] ST_OUT   = 3'd6;

    function automatic [23:0] pack_i2s16;
        input signed [31:0] x;
        reg signed [31:0] v;
        begin
            v = x;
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

    // 下降沿锁存（对齐 STM FALLING）；上升沿直采（双麦 DDR）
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
    reg signed [23:0] lpf1_l, lpf1_r, lpf2_l, lpf2_r;

    reg [2:0] fir_st;
    reg [5:0] tap_addr;
    reg       mac_first, mac_ce, ram_we;
    reg [6:0] wptr, newest, rd_idx0, rd_idx1, coeff_ad;
    reg signed [17:0] wr_l, wr_r;

    wire signed [17:0] x_l0, x_l1, x_r0, x_r1, h_coeff;
    wire [53:0] mac_dout_l_u, mac_dout_r_u;
    wire signed [53:0] mac_dout_l = $signed(mac_dout_l_u);
    wire signed [53:0] mac_dout_r = $signed(mac_dout_r_u);
    wire [54:0] mac_caso_l, mac_caso_r;

    wire signed [18:0] pre_l =
        (tap_addr == FIR_HALF[5:0]) ? {x_l0[17], x_l0} : ($signed(x_l0) + $signed(x_l1));
    wire signed [18:0] pre_r =
        (tap_addr == FIR_HALF[5:0]) ? {x_r0[17], x_r0} : ($signed(x_r0) + $signed(x_r1));

    wire signed [17:0] mac_a_l = sat18_19(pre_l);
    wire signed [17:0] mac_a_r = sat18_19(pre_r);
    wire signed [53:0] mac_c_l = mac_first ? 54'sd0 : mac_dout_l;
    wire signed [53:0] mac_c_r = mac_first ? 54'sd0 : mac_dout_r;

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
        .a(mac_a_l), .b(h_coeff), .c(mac_c_l),
        .ce(mac_ce), .clk(PDM_CLK), .reset(rst_a));
    fir_mac_multalu u_mac_r (
        .dout(mac_dout_r_u), .caso(mac_caso_r),
        .a(mac_a_r), .b(h_coeff), .c(mac_c_r),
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
            fir_st <= ST_IDLE; tap_addr <= 0;
            mac_first <= 0; mac_ce <= 0; ram_we <= 0;
            wptr <= 0; newest <= 0;
            rd_idx0 <= 0; rd_idx1 <= 0; coeff_ad <= 0;
            wr_l <= 0; wr_r <= 0;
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
                cic_cap_l <= comb3_l >>> CIC_SHIFT;
                cic_cap_r <= comb3_r >>> CIC_SHIFT;
                cic_ready <= 1'b1;
            end else
                cnt <= cnt + 6'd1;

            if (cic_ready && fir_st == ST_IDLE) begin
                begin : dc_kick
                    reg signed [23:0] dc_l, dc_r, yl, yr;
                    reg signed [31:0] by_l, by_r;

                    dc_l = (cic_cap_l - dc_x1_l) + (dc_y1_l - (dc_y1_l >>> 8));
                    dc_r = (cic_cap_r - dc_x1_r) + (dc_y1_r - (dc_y1_r >>> 8));
                    dc_x1_l <= cic_cap_l; dc_y1_l <= dc_l;
                    dc_x1_r <= cic_cap_r; dc_y1_r <= dc_r;

                    if (BYPASS_FIR != 0) begin
                        // 两级 LPF → 左移增益 → sat16（无门限；不是 RAM 问题）
                        begin : bypass_lpf
                            reg signed [23:0] a_l, a_r, b_l, b_r;
                            a_l = lpf1_l + ((dc_l - lpf1_l) >>> LPF_SHIFT);
                            a_r = lpf1_r + ((dc_r - lpf1_r) >>> LPF_SHIFT);
                            b_l = lpf2_l + ((a_l - lpf2_l) >>> LPF_SHIFT);
                            b_r = lpf2_r + ((a_r - lpf2_r) >>> LPF_SHIFT);
                            lpf1_l <= a_l; lpf1_r <= a_r;
                            lpf2_l <= b_l; lpf2_r <= b_r;
                            yl = b_l; yr = b_r;
                        end
                        by_l = {{8{yl[23]}}, yl} <<< BYPASS_GAIN;
                        by_r = {{8{yr[23]}}, yr} <<< BYPASS_GAIN;
                        if (SWAP_LR != 0) begin
                            PCM_L <= pack_i2s16(by_r); PCM_R <= pack_i2s16(by_l);
                        end else begin
                            PCM_L <= pack_i2s16(by_l); PCM_R <= pack_i2s16(by_r);
                        end
                        PCM_VALID <= 1'b1;
                    end else begin
                        wr_l      <= sat18({{8{dc_l[23]}}, dc_l});
                        wr_r      <= sat18({{8{dc_r[23]}}, dc_r});
                        newest    <= wptr;
                        fir_st    <= ST_WRITE;
                        tap_addr  <= 6'd0;
                        mac_first <= 1'b1;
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
                        rd_idx0  <= newest;
                        rd_idx1  <= wrap_sub(newest, 7'd96);
                        coeff_ad <= 7'd0;
                        tap_addr <= 6'd0;
                        fir_st   <= ST_LAT;
                    end
                    ST_LAT: begin
                        // 地址已稳一拍，x/h 可读；下一拍开始连续 MAC
                        fir_st <= ST_RUN;
                    end
                    ST_RUN: begin
                        mac_ce <= 1'b1;
                        if (tap_addr == FIR_HALF[5:0]) begin
                            fir_st <= ST_WAIT;
                        end else begin
                            begin : prefetch
                                reg [5:0] nt;
                                nt = tap_addr + 6'd1;
                                tap_addr  <= nt;
                                rd_idx0   <= wrap_sub(newest, {1'b0, nt});
                                rd_idx1   <= wrap_sub(newest, 7'd96 - {1'b0, nt});
                                coeff_ad  <= {1'b0, nt};
                                mac_first <= 1'b0;
                            end
                        end
                    end
                    ST_WAIT: begin
                        fir_st <= ST_OUT;
                    end
                    ST_OUT: begin
                        begin : fir_out
                            reg signed [31:0] y_l, y_r;
                            y_l = mac_dout_l >>> (15 + PCM_DIV);
                            y_r = mac_dout_r >>> (15 + PCM_DIV);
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
