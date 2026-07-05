module i2s_data_mux4(
//00:di0, 01:di1, 10:di2, 11:reset
    input wire[1:0] cs_bin,
    input wire di0,
    input wire di1,
    input wire di2,
    output wire do,
    output wire reset //高电平有效
);

    wire [1:0] out_io;


    assign do = (cs_bin == 2'd0) ? di0 :
                (cs_bin == 2'd1) ? di1 :
                (cs_bin == 2'd2) ? di2 :
                1'b0;  // 默认值

    assign reset = (cs_bin == 2'd3) ? 1'b1 : 1'b0;

endmodule