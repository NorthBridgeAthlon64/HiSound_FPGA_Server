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
/* Lowpass CIC-comp f_cap=4k f_stop=6.5k from tools/gen_fir_coeff_mi.py */
defparam promx9_inst_0.INIT_RAM_00 = 288'h000100004000080000000000000000000000000000000000000000000000000000000000;
defparam promx9_inst_0.INIT_RAM_01 = 288'hFFF77FFFF00013FFF6FFFAFFFF00000800150007400170001FFFF8FFFC3FFF2FFFE40000;
defparam promx9_inst_0.INIT_RAM_02 = 288'h068BC13C002D280340FF65BFB25FEE2FFD92FFF4C014D006B00134001BBFFD3FFE5FFFAB;
defparam promx9_inst_0.INIT_RAM_03 = 288'hFFE5FFFD3001B80134006B0014DFFF4FFD92FEE2FFB25FF658034002D2813C0068BC1C96;
defparam promx9_inst_0.INIT_RAM_04 = 288'hFFFE7FFF2FFFC3FFF80001C00170007400150000BFFF0FFFAFFFF600013FFFFFFF77FFAB;
defparam promx9_inst_0.INIT_RAM_05 = 288'h000000000000000000000000000000000000000000000000000000000080004000100000;
defparam promx9_inst_0.INIT_RAM_06 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;
defparam promx9_inst_0.INIT_RAM_07 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;

endmodule //fir_coeff_rom
