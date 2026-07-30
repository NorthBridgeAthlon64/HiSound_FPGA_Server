//Copyright (C)2014-2026 Gowin Semiconductor Corporation.
//All rights reserved.
//File Title: Template file for instantiation
//Tool Version: V1.9.12.02_SP1 (64-bit)
//IP Version: 1.0
//Part Number: GW1NSR-LV4CQN48PC7/I6
//Device: GW1NSR-4C
//Created Time: Thu Jul 30 17:46:14 2026

//Change the instance name and port connections to the signal names
//--------Copy here to design--------

    fir_ram your_instance_name(
        .dout(dout), //output [17:0] dout
        .clka(clka), //input clka
        .cea(cea), //input cea
        .reseta(reseta), //input reseta
        .clkb(clkb), //input clkb
        .ceb(ceb), //input ceb
        .resetb(resetb), //input resetb
        .oce(oce), //input oce
        .ada(ada), //input [6:0] ada
        .din(din), //input [17:0] din
        .adb(adb) //input [6:0] adb
    );

//--------Copy end-------------------
