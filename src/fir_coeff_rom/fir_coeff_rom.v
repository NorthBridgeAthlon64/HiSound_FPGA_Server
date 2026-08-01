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
/* Lowpass CIC-comp f_cap=3.6k f_stop=5.2k PASS_GAIN=1.3 from tools/gen_fir_coeff_mi.py */
defparam promx9_inst_0.INIT_RAM_00 = 288'hFFFFFFFFCFFFEFFFFBFFFF40000000080002000080001000000000000000000000000000;
defparam promx9_inst_0.INIT_RAM_01 = 288'hFFE5FFF45FFD23FF82FFF34000B000B000300008800100000BFFFCFFFF40000000080002;
defparam promx9_inst_0.INIT_RAM_02 = 288'h0748C181F043F0093700927FD4DFEB13FA89FEFD7FE24000F001A7008A401E0004740040;
defparam promx9_inst_0.INIT_RAM_03 = 288'h0047401E0008A401A7000F3FE24FEFD7FA89FEB13FD4D009240937043F0181F0748C1EF1;
defparam promx9_inst_0.INIT_RAM_04 = 288'h000080000FFFF7FFFC000080010000880030000B0000BFFF37FF82FFD23FF45FFE5C0040;
defparam promx9_inst_0.INIT_RAM_05 = 288'h000000000000000000000000001000080002000080000FFFF7FFFBFFFEFFFFCFFFFC0002;
defparam promx9_inst_0.INIT_RAM_06 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;
defparam promx9_inst_0.INIT_RAM_07 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;

endmodule //fir_coeff_rom
