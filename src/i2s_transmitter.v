// ========================================
// I2S 发送：PCM → 串行（Fs 由外部 FSCLK）
// 默认按 16bit 出数（取 PCM[23:8]），兼容 Hi3863 等常见从模式 16bit 收
// 格式：32bit 槽 = 1bit I2S 延迟 + 16bit 数据 + 填充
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

    localparam integer DATA_BITS = 16; // 改 24 可回 24bit 模式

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

    // 16bit：把有效声样放到 [23:8]，低 8 位清零，便于按 16/24 收都能对齐 MSB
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
                I2S_DATA <= 1'b0;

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

                // 边沿已送 1bit 延迟；本拍 bit_cnt=0 起送 DATA_BITS 个 MSB
                if (bit_cnt < DATA_BITS[4:0])
                    I2S_DATA <= shift_reg[23 - bit_cnt];
                else
                    I2S_DATA <= 1'b0;
            end
        end
    end

endmodule
