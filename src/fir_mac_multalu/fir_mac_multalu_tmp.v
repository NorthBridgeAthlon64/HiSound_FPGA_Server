//Copyright (C)2014-2026 Gowin Semiconductor Corporation.
//All rights reserved.
//File Title: Template file for instantiation
//Tool Version: V1.9.12.02_SP1 (64-bit)
//IP Version: 1.0
//Part Number: GW1NSR-LV4CQN48PC7/I6
//Device: GW1NSR-4C
//Created Time: Thu Jul 30 17:52:08 2026

//Change the instance name and port connections to the signal names
//--------Copy here to design--------

    fir_mac_multalu your_instance_name(
        .dout(dout), //output [53:0] dout
        .caso(caso), //output [54:0] caso
        .a(a), //input [17:0] a
        .b(b), //input [17:0] b
        .c(c), //input [53:0] c
        .ce(ce), //input ce
        .clk(clk), //input clk
        .reset(reset) //input reset
    );

//--------Copy end-------------------
