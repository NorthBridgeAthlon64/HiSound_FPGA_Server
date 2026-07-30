// ========================================
// PDM→PCM（GW1NSR-4C）
// BYPASS_FIR=1：CIC+DC+一阶LPF → PCM（无 FIR 时 CIC 旁瓣易混叠成滋滋声，
//               故加轻量 LPF，并加大增益；确认清晰后再改 BYPASS_FIR=0 开 FIR）
// BYPASS_FIR=0：BSRAM+DSP 对称 FIR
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

    localparam integer BYPASS_FIR = 1;

    localparam integer OSR        = 64;
    localparam integer CIC_W      = 28;
    localparam integer CIC_SHIFT  = 6;   // 少右移，保留幅度
    localparam integer DC_TO_PCM  = 12;  // 旁路增益：声小就加大（最大约 14）
    localparam integer LPF_SHIFT  = 2;   // y += (x-y)>>LPF_SHIFT，抑制混叠滋滋声
    localparam integer GAIN_SHIFT = 1;
    localparam integer SWAP_LR    = 0;
    localparam integer FIR_TAPS   = 97;
    localparam integer FIR_HALF   = 48;

    localparam [2:0] ST_IDLE  = 3'd0;
    localparam [2:0] ST_WRITE = 3'd1;
    localparam [2:0] ST_ADDR0 = 3'd2;
    localparam [2:0] ST_RUN   = 3'd3;
    localparam [2:0] ST_WAIT  = 3'd4;
    localparam [2:0] ST_OUT   = 3'd5;

    function automatic signed [23:0] sat24;
        input signed [31:0] x;
        begin
            if (x > 32'sd8388607)      sat24 = 24'sh7FFFFF;
            else if (x < -32'sd8388608) sat24 = 24'sh800000;
            else                        sat24 = x[23:0];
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

    reg pdm_r_ne;
    always @(negedge PDM_CLK or negedge RESET) begin
        if (!RESET) pdm_r_ne <= 1'b0;
        else        pdm_r_ne <= PDM_DATA;
    end

    wire signed [1:0] pdm_l_s = PDM_DATA ? 2'sd1 : -2'sd1;
    wire signed [1:0] pdm_r_s = pdm_r_ne ? 2'sd1 : -2'sd1;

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
    reg signed [23:0] lpf_l, lpf_r;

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
            lpf_l <= 0; lpf_r <= 0;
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
                    reg signed [23:0] dc_l, dc_r;

                    dc_l = (cic_cap_l - dc_x1_l) + (dc_y1_l - (dc_y1_l >>> 8));
                    dc_r = (cic_cap_r - dc_x1_r) + (dc_y1_r - (dc_y1_r >>> 8));
                    dc_x1_l <= cic_cap_l; dc_y1_l <= dc_l;
                    dc_x1_r <= cic_cap_r; dc_y1_r <= dc_r;

                    if (BYPASS_FIR != 0) begin
                        // 一阶 LPF 压 CIC 混叠滋滋声；DC_TO_PCM 提高响度
                        begin : bypass_out
                            reg signed [23:0] yl, yr;
                            reg signed [31:0] gl, gr;
                            yl = lpf_l + ((dc_l - lpf_l) >>> LPF_SHIFT);
                            yr = lpf_r + ((dc_r - lpf_r) >>> LPF_SHIFT);
                            lpf_l <= yl;
                            lpf_r <= yr;
                            gl = {{8{yl[23]}}, yl} <<< DC_TO_PCM;
                            gr = {{8{yr[23]}}, yr} <<< DC_TO_PCM;
                            if (SWAP_LR != 0) begin
                                PCM_L <= sat24(gr); PCM_R <= sat24(gl);
                            end else begin
                                PCM_L <= sat24(gl); PCM_R <= sat24(gr);
                            end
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
                        fir_st <= ST_ADDR0;
                    end
                    ST_ADDR0: begin
                        rd_idx0  <= newest;
                        rd_idx1  <= wrap_sub(newest, 7'd96);
                        coeff_ad <= 7'd0;
                        tap_addr <= 6'd0;
                        fir_st   <= ST_RUN;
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
                        mac_first <= 1'b0;
                        fir_st    <= ST_OUT;
                    end
                    ST_OUT: begin
                        begin : fir_out
                            reg signed [53:0] sh_l, sh_r;
                            reg signed [31:0] y_l, y_r;
                            sh_l = mac_dout_l >>> 15;
                            sh_r = mac_dout_r >>> 15;
                            y_l = sh_l[31:0] <<< GAIN_SHIFT;
                            y_r = sh_r[31:0] <<< GAIN_SHIFT;
                            if (SWAP_LR != 0) begin
                                PCM_L <= sat24(y_r); PCM_R <= sat24(y_l);
                            end else begin
                                PCM_L <= sat24(y_l); PCM_R <= sat24(y_r);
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
