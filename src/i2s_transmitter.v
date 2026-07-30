// ========================================
// I2S 发送：24bit PCM → 串行（Fs 由外部 FSCLK 决定）
// 格式：32bit 槽 = 1bit 延迟 + 24bit 数据 + 7bit 填充
// LRCK 从模式：FSCLK 由 top（i2s_clk_gen）提供
// BCLK/FSCLK 同源同沿翻转时，FSCLK 先经 posedge 采样再在 negedge 使用
// RESET 低有效
// ========================================
module I2S_TRANSMITTER (
    input  wire        BCLK,
    input  wire        FSCLK,
    input  wire        RESET,
    input  wire [23:0] PCM_L,
    input  wire [23:0] PCM_R,
    input  wire        PCM_VALID,
    output reg         I2S_DATA
);

    reg        fsclk_safe;    // posedge 采样，避开与 BCLK 同沿翻转
    reg        fsclk_d;
    reg [4:0]  bit_cnt;
    reg [23:0] shift_reg;
    reg [23:0] current_l;
    reg [23:0] current_r;
    reg [23:0] pending_l;
    reg [23:0] pending_r;
    reg        pending_valid;

    wire fsclk_edge = (fsclk_safe != fsclk_d);

    always @(posedge BCLK or negedge RESET) begin
        if (!RESET)
            fsclk_safe <= 1'b0;
        else
            fsclk_safe <= FSCLK;
    end

    always @(negedge BCLK or negedge RESET) begin
        if (!RESET) begin
            bit_cnt       <= 5'd0;
            fsclk_d       <= 1'b0;
            I2S_DATA      <= 1'b0;
            shift_reg     <= 24'd0;
            current_l     <= 24'd0;
            current_r     <= 24'd0;
            pending_l     <= 24'd0;
            pending_r     <= 24'd0;
            pending_valid <= 1'b0;
        end else begin
            fsclk_d <= fsclk_safe;

            if (PCM_VALID) begin
                pending_l     <= PCM_L;
                pending_r     <= PCM_R;
                pending_valid <= 1'b1;
            end

            if (fsclk_edge) begin
                bit_cnt  <= 5'd0;
                I2S_DATA <= 1'b0;

                if (fsclk_safe == 1'b0) begin
                    // 左声道半帧
                    if (pending_valid) begin
                        current_l     <= pending_l;
                        current_r     <= pending_r;
                        pending_valid <= 1'b0;
                        shift_reg     <= pending_l;
                    end else begin
                        shift_reg <= current_l;
                    end
                end else begin
                    shift_reg <= current_r;
                end
            end else begin
                if (bit_cnt != 5'd31)
                    bit_cnt <= bit_cnt + 1'b1;

                if (bit_cnt < 5'd24)
                    I2S_DATA <= shift_reg[23 - bit_cnt];
                else
                    I2S_DATA <= 1'b0;
            end
        end
    end

endmodule
