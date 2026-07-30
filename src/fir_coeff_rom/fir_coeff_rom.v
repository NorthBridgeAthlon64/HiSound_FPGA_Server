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
defparam promx9_inst_0.INIT_RAM_00 = 288'h00044000E00010000600004000400007FFFE00003FFFEFFFFBFFFFFFFFFFFFF000000000;
defparam promx9_inst_0.INIT_RAM_01 = 288'h0003BFF5FFFCBC0082000B80037001DC004400144001C0009800440002C0022000B40007;
defparam promx9_inst_0.INIT_RAM_02 = 288'h1066BD56302B8C1186FB43FFD0400213F5C8FF597FF2EFF9040026FFD180062FFDDFFE4D;
defparam promx9_inst_0.INIT_RAM_03 = 288'hFFDDC0062FFD180026FF907FF2EFF597F5C800213FD04FB43C118602B8FD563106687FFF;
defparam promx9_inst_0.INIT_RAM_04 = 288'h000B400220002C004400098001C001440044001DC0037000B80082FFCBFFF5F0003BFE4D;
defparam promx9_inst_0.INIT_RAM_05 = 288'h00003FFFFFFFFFFFFFFFFFBFFFE00003FFFE00004000400004000600010000E000440007;
defparam promx9_inst_0.INIT_RAM_06 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;
defparam promx9_inst_0.INIT_RAM_07 = 288'h000000000000000000000000000000000000000000000000000000000000000000000000;

endmodule //fir_coeff_rom
