module i2s_clk_top(
    input wire clk_24_576,      //24.576MHz晶振（48KHz系列）
    input wire clk_22_5792,     //22.5792MHz晶振（44.1KHz系列）
    input wire sample_sel_3863, //采样率选择：0=48KHz, 1=44.1KHz
    input wire sample_sel_switch,
    //I2S输入（ADC用）
    output wire mclk0,           //主时钟
    output wire bclk0,           //位时钟
    output wire fsclk0,          //帧时钟
    input wire di0,

    //I2S输入（ADC-RJ12）
    output wire bclk1,
    output wire fsclk1,
    output wire do1,
    input wire di1,

    //PDM输入（PDM麦克风）
    output wire pdm_clk,
    input wire pdm_di,

    //SPI从机（MCU→FPGA单向控制）
    input wire SPI_SCK,
    input wire SPI_DI,
    input wire SPI_CSn,
    //数据选择器可以由外部开关与3863软GPIO双重控制，下面可由与或分配优先级
    //与：软硬件有一个拉高即可；或：软硬件都拉高才可以。两种模式下，硬件开关仲裁权均更高  
    input wire[1:0] dev_cs_bin_switch,

    //I2S输出（Hi3863）
    output wire bclk2,
    output wire fsclk2,
    output wire do2

);
    //高电平有效
    wire reset;

    //采样率选择
    wire sample_sel;
    
    //PLL输出
    wire pll_4x_48k, locked_48k;
    wire pll_4x_44k1, locked_44k1;
    
    //MUX 输出
    wire pll_4x, locked;
    
    //时钟生成输出
    wire mclk, bclk, fsclk;
    wire pll_4x_g;
    wire cnt_reset;

    // SPI从机：MCU→FPGA单向控制（预留DDS频率/配置下发）
    // SPI_SCK 为独立时钟域，与 I2S 时钟(bclk/pll_4x)完全隔离
    // spi_slave 全部逻辑在 SCK 域运行，输出经 CDC 同步到 bclk 域
    wire [7:0] spi_rx_data;
    wire       spi_rx_valid;

    spi_slave u_spi (
        .SCLK     (SPI_SCK),
        .MOSI     (SPI_DI),
        .MISO     (),
        .SS       (SPI_CSn),
        .rx_data  (spi_rx_data),
        .rx_valid (spi_rx_valid)
    );

    // CDC：独立SPI域(SCK) → I2S域(bclk)，2-FF同步 + 边沿检测
    reg spi_valid_meta, spi_valid_sync, spi_valid_d;
    reg [7:0] spi_rx_sync;   // SPI接收数据同步到bclk域，预留DDS等用途
    always @(posedge bclk or negedge locked) begin
        if (!locked) begin
            spi_valid_meta <= 1'b0;
            spi_valid_sync <= 1'b0;
            spi_valid_d    <= 1'b0;
            spi_rx_sync    <= 8'd0;
        end else begin
            spi_valid_meta <= spi_rx_valid;
            spi_valid_sync <= spi_valid_meta;
            spi_valid_d    <= spi_valid_sync;
            if (spi_valid_sync && !spi_valid_d)
                spi_rx_sync <= spi_rx_data;
        end
    end

    // cs：00=ADC 01=RJ12 10=PDM 11=Reset（与 mux4 一致）
    // 仅由硬件开关控制，与SPI无关
    wire [1:0] cs_bin = dev_cs_bin_switch;
    wire       en_adc  = (cs_bin == 2'b00);
    wire       en_rj12 = (cs_bin == 2'b01);
    wire       en_pdm  = (cs_bin == 2'b10);
    wire       en_host = (cs_bin != 2'b11);

    // PDM → PCM → I2S
    wire [23:0] pcm_l, pcm_r;
    wire        pcm_valid;
    wire        i2s_pdm_do;
    wire        mic_clk_en;
    wire        pdm_rst_n = locked & ~cnt_reset & en_pdm;

    //PLL封装（双PLL并行干活）
    i2s_pll_wrapper u_pll (
        .clk_24_576    (clk_24_576),
        .clk_22_5792   (clk_22_5792),
        .reset         (reset),

        .pll_4x_48k    (pll_4x_48k),
        .locked_48k    (locked_48k),

        .pll_4x_44k1   (pll_4x_44k1),
        .locked_44k1   (locked_44k1)
    );

    //时钟mux2
    i2s_clk_mux2 u_mux (
        .pll_4x_48k    (pll_4x_48k),
        .locked_48k    (locked_48k),
        .pll_4x_44k1   (pll_4x_44k1),
        .locked_44k1   (locked_44k1),
        .sample_sel    (sample_sel),

        .pll_4x        (pll_4x),
        .locked        (locked)
    );

    //时钟切换检测，cnt_reset 复位计数器
    i2s_dual_pll_sync u_sync (
        .clk           (pll_4x),
        .sample_sel    (sample_sel),
        .reset         (reset),
        .cnt_reset     (cnt_reset)
    );

    //I2S时钟分频生成器（内部仍常开；仅关断未选中通路的 IO 翻转）
    i2s_clk_gen u_clkgen (
        .pll_4x        (pll_4x),
        .locked        (locked),
        .reset         (cnt_reset),
        .mclk          (mclk),
        .bclk          (bclk),
        .fsclk         (fsclk),
        .pll_4x_g      (pll_4x_g)
    );

    // --- 按 cs 门控各路时钟：未选中则输出拉低，减少外设/IO 耗电 ---
    // ADC
    assign mclk0  = en_adc  ? mclk  : 1'b0;
    assign bclk0  = en_adc  ? bclk  : 1'b0;
    assign fsclk0 = en_adc  ? fsclk : 1'b0;

    // RJ12
    assign do1    = 0;//之前是do2，为了省电就置为0
    assign bclk1  = en_rj12 ? bclk  : 1'b0;
    assign fsclk1 = en_rj12 ? fsclk : 1'b0;

    // ==================== 诊断模式：四相引脚隔离 ====================
    // 上电后每 ~5.5s 自动进一相，逐根放开引脚；第 3 相起 SD 输出 1kHz 正弦作时间标记
    //   相0(0~5.5s)    ：全部静止 bclk2=fsclk2=do2=pdm_clk=0 → 有沙=电源/地传导
    //   相1(5.5~11s)   ：+bclk2/fsclk2 翻转                  → 有沙=I2S 时钟串扰
    //   相2(11~16.4s)  ：+pdm_clk 翻转                       → 有沙=PDM_CLK 耦合
    //   相3(16.4~21.8s)：+do2 输出 1kHz 正弦（时间标记）      → 只在此时有沙=SD 数据耦合
    localparam integer PIN_DIAG = 0;   // 诊断已完成：沙沙=下游AGC被信号泵起
    reg [25:0] ph_cnt;
    always @(posedge bclk or negedge locked) begin
        if (!locked) ph_cnt <= 26'd0;
        else         ph_cnt <= ph_cnt + 26'd1;
    end
    wire [1:0] phase   = ph_cnt[25:24];
    wire       diag_en = (PIN_DIAG != 0);
    wire       ph_clk  = ~diag_en | (phase >= 2'd1);
    wire       ph_pdm  = ~diag_en | (phase >= 2'd2);
    wire       ph_sd   = ~diag_en | (phase >= 2'd3);

    // PDM 时钟：LUT 门控；静噪后由 MIC_CLK_EN 关断（灭麦线 aggressor）
    assign pdm_clk = (en_pdm & ph_pdm & mic_clk_en) ? bclk : 1'b0;

    PDM_TO_PCM u_pdm2pcm (
        .PDM_CLK    (bclk),
        .FAST_CLK   (pll_4x_g),
        .PDM_DATA   (pdm_di),
        .RESET      (pdm_rst_n),
        .PCM_L      (pcm_l),
        .PCM_R      (pcm_r),
        .PCM_VALID  (pcm_valid),
        .MIC_CLK_EN (mic_clk_en)
    );

    I2S_TRANSMITTER u_i2s_tx (
        .BCLK      (bclk),
        .FSCLK     (fsclk),
        .RESET     (pdm_rst_n),
        .PCM_L     (pcm_l),
        .PCM_R     (pcm_r),
        .I2S_DATA  (i2s_pdm_do),
        .READY     ()             // 帧间隙握手，PDM_TO_PCM 未用
    );

    // Hi3863：有音频源时开，Reset(11) 时关
    assign bclk2 = (en_host & ph_clk) ? bclk  : 1'b0;
    assign fsclk2 = (en_host & ph_clk) ? fsclk : 1'b0;
    assign sample_sel = sample_sel_switch && sample_sel_3863;

    //ADC、RJ12、PDM、Reset对接mux4
    wire mux4_do;
    i2s_data_mux4 mux4(
        .cs_bin(cs_bin),
        .di0(di0),        // ADC (00)
        .di1(di1),        // RJ12 (01)
        .di2(i2s_pdm_do), // PDM (10)
        .do(mux4_do),
        .reset(reset)     // Reset (11)
    );
    assign do2 = ph_sd ? mux4_do : 1'b0;

endmodule
