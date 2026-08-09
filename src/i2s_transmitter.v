// ========================================
// I2S 发送器：基于 i2s_master 状态机 + OpenCore ready 握手
// 来源: learning_fpga/i2s_master.v (FSM) + UltranetReceiver/i2s_tx.vhd (ready协议)
// 适配：外部 BCLK/FSCLK 时钟体系
//
// 状态机（negedge BCLK）：
//   READY → START_L → SEND_L →--FSCLK↑--→ START_R → SEND_R
//     ↑                                                   ↓
//     └──────────── FSCLK↓ ──────────────────────────────┘
//
//   READY 在帧间隙提前置起 → 上游有充足时间提供下一帧数据
//   避免 PCM_VALID 与帧起始同拍造成的锁存竞态
//
// WS63: data_width=THIRTY_TWO_BIT, 24bit有效数据 + 8bit零填充
// ========================================
module I2S_TRANSMITTER (
    input  wire        BCLK,
    input  wire        FSCLK,
    input  wire        RESET,       // 低有效
    input  wire [23:0] PCM_L,
    input  wire [23:0] PCM_R,
    output reg         I2S_DATA,
    output reg         READY        // 帧间隙握手：S_READY状态置起，通知上游可送数
);

    localparam integer I2S_BIT_WIDTH = 24;

    // FSCLK 边沿检测（BCLK 正沿采样，负沿使用）
    reg        fsclk_r1, fsclk_r2;
    wire       fsclk_fall = (fsclk_r2 && !fsclk_r1);  // 1→0: 右声道结束，左声道将开
    wire       fsclk_rise = (!fsclk_r2 && fsclk_r1);  // 0→1: 左声道结束，右声道将开

    // 状态机
    localparam [2:0] S_READY    = 3'd0;  // 帧间隙，等待上游送数
    localparam [2:0] S_START_L  = 3'd1;
    localparam [2:0] S_SEND_L   = 3'd2;
    localparam [2:0] S_START_R  = 3'd3;
    localparam [2:0] S_SEND_R   = 3'd4;

    reg [2:0]                state = S_START_L;
    reg [I2S_BIT_WIDTH-1:0]  data_l_i, data_r_i;
    reg [4:0]                bit_cnt;

    // FSCLK 同步到 BCLK 正沿
    always @(posedge BCLK or negedge RESET) begin
        if (!RESET) begin
            fsclk_r1 <= 1'b0;
            fsclk_r2 <= 1'b0;
        end else begin
            fsclk_r2 <= fsclk_r1;
            fsclk_r1 <= FSCLK;
        end
    end

    // 主状态机 + 数据路径（BCLK 负沿）
    always @(negedge BCLK or negedge RESET) begin
        if (!RESET) begin
            data_l_i  <= {I2S_BIT_WIDTH{1'b0}};
            data_r_i  <= {I2S_BIT_WIDTH{1'b0}};
            I2S_DATA  <= 1'b0;
            READY     <= 1'b0;
            state     <= S_START_L;
            bit_cnt   <= 5'd0;
        end else begin
            // READY 默认低，仅在帧间隙置起
            READY <= 1'b0;

            case (state)
                // ---- 帧间隙：置 READY，等待上游送数 ----
                S_READY: begin
                    READY <= 1'b1;  // 通知 PDM_TO_PCM：可以送下一帧数据
                    state <= S_START_L;
                end

                // ---- 左声道开始：锁存数据，输出 MSB ----
                S_START_L: begin
                    data_l_i  <= PCM_L;   // READY 已给足建立时间，直接锁存
                    data_r_i  <= PCM_R;
                    I2S_DATA  <= PCM_L[I2S_BIT_WIDTH-1];
                    bit_cnt   <= bit_cnt + 5'd1;
                    state     <= S_SEND_L;
                end

                // ---- 左声道发送（24bit MSB 先出）----
                S_SEND_L: begin
                    I2S_DATA <= data_l_i[I2S_BIT_WIDTH-1];
                    data_l_i <= {data_l_i[I2S_BIT_WIDTH-2:0], 1'b0};
                    if (fsclk_rise) begin
                        bit_cnt <= 5'd0;
                        state   <= S_START_R;
                    end else begin
                        bit_cnt <= bit_cnt + 5'd1;
                    end
                end

                // ---- 右声道开始：输出 MSB ----
                S_START_R: begin
                    I2S_DATA <= data_r_i[I2S_BIT_WIDTH-1];
                    bit_cnt  <= bit_cnt + 5'd1;
                    state    <= S_SEND_R;
                end

                // ---- 右声道发送（24bit MSB 先出）----
                S_SEND_R: begin
                    I2S_DATA <= data_r_i[I2S_BIT_WIDTH-1];
                    data_r_i <= {data_r_i[I2S_BIT_WIDTH-2:0], 1'b0};
                    if (fsclk_fall) begin
                        // 右声道结束 → 进入帧间隙，通知上游准备下一帧
                        bit_cnt <= 5'd0;
                        state   <= S_READY;
                    end else begin
                        bit_cnt <= bit_cnt + 5'd1;
                    end
                end

                default: state <= S_START_L;
            endcase
        end
    end

endmodule
