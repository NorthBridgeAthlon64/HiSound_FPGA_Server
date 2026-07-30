// ========================================
// I2S 发送：PCM → 串行（Fs 由外部 FSCLK）
// 对齐 Water_Communication：Philips I2S，16bit 左对齐（数据在槽内 MSB）
//   AppRx loop_to_i2s_word: sat16(s>>DIV) << 16  → 32bit 字的 [31:16]
//   本模块：PCM 已是 {int16, 8'b0}；32bit 槽 = 1bit 延迟 + 16bit 数据 + 填充
//
// FSCLK 采样：posedge 打一拍再在 negedge 用（与已验证通声版本一致）。
//   勿在 negedge 直接用原始 FSCLK 判边沿——会相对 LRCK 错半拍 BCLK，实机易变差。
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

    localparam integer DATA_BITS = 16;

    reg        fsclk_safe;
    reg        fsclk_d;
    reg [4:0]  bit_cnt;
    reg [23:0] shift_reg;
    reg [23:0] current_l;
    reg [23:0] current_r;
    reg [23:0] pending_l;
    reg [23:0] pending_r;
    reg        pending_valid;

    wire fsclk_edge = (fsclk_safe != fsclk_d);

    function automatic [23:0] pack16;
        input [23:0] x;
        begin
            pack16 = {x[23:8], 8'b0};
        end
    endfunction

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
                pending_l     <= pack16(PCM_L);
                pending_r     <= pack16(PCM_R);
                pending_valid <= 1'b1;
            end

            if (fsclk_edge) begin
                bit_cnt  <= 5'd0;
                I2S_DATA <= 1'b0; // Philips 1bit 延迟

                if (fsclk_safe == 1'b0) begin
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

                if (bit_cnt < DATA_BITS[4:0])
                    I2S_DATA <= shift_reg[23 - bit_cnt];
                else
                    I2S_DATA <= 1'b0;
            end
        end
    end

endmodule
