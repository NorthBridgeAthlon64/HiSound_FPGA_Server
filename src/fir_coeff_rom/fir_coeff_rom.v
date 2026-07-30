//Copyright (C)2014-2026 Gowin Semiconductor Corporation.
//All rights reserved.
//File Title: IP file
//Tool Version: V1.9.12.02_SP1 (64-bit)
//IP Version: 1.0
//Part Number: GW1NSR-LV4CQN48PC7/I6
//Device: GW1NSR-4C
//Created Time: Thu Jul 30 17:49:20 2026

module fir_coeff_rom (dout, clk, oce, ce, reset, ad);

output [17:0] dout;
input clk;
input oce;
input ce;
input reset;
input [6:0] ad;

wire [17:0] promx9_inst_0_dout_w;
wire gw_gnd;

assign gw_gnd = 1'b0;

pROMX9 promx9_inst_0 (
    .DO({promx9_inst_0_dout_w[17:0],dout[17:0]}),
    .CLK(clk),
    .OCE(oce),
    .CE(ce),
    .RESET(reset),
    .AD({gw_gnd,gw_gnd,gw_gnd,ad[6:0],gw_gnd,gw_gnd,gw_gnd,gw_gnd})
);

defparam promx9_inst_0.READ_MODE = 1'b0;
defparam promx9_inst_0.BIT_WIDTH = 18;
defparam promx9_inst_0.RESET_MODE = "SYNC";
/* Lowpass CIC-comp (f_cap=6.5k f_stop=9.5k) from tools/gen_fir_coeff_mi.py */
defparam promx9_inst_0.INIT_RAM_00 = 288'h00003FFFEFFFF400000000C000200003FFFFFFFFC0000000040000000000000000000000;
defparam promx9_inst_0.INIT_RAM_01 = 288'h0007C0005FFF33FFC6FFFFC0035000BFFFFFFFF7BFFE700004000F00027FFFFFFFF40000;
defparam promx9_inst_0.INIT_RAM_02 = 288'h0AEB41451FF9B3F51BFE2280074012C80351FFF2BFDFFFFAC4001B00298004FFFFCFFFFC;
defparam promx9_inst_0.INIT_RAM_03 = 288'hFFFCC004F00298001BFFAC7FDFFFFF280351012C80074FE22BF51BFF9B014510AEB435B9;
defparam promx9_inst_0.INIT_RAM_04 = 288'hFFFF7FFFF00024000F00007FFE7FFF7BFFFF000BC0035FFFFFFFC6FFF3000050007FFFFC;
defparam promx9_inst_0.INIT_RAM_05 = 288'h000000000000000000000040000FFFFFFFFF0000000020000C0000FFFF7FFFE000000000;
defparam promx9_inst_0.INIT_RAM_06 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;
defparam promx9_inst_0.INIT_RAM_07 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;

endmodule //fir_coeff_rom
