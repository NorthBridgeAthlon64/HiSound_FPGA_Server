//Copyright (C)2014-2026 Gowin Semiconductor Corporation.
//All rights reserved.
//File Title: Template file for instantiation
//Tool Version: V1.9.12.02_SP1 (64-bit)
//IP Version: 1.1
//Part Number: GW1NSR-LV4CQN48PC7/I6
//Device: GW1NSR-4C
//Created Time: Fri Aug  7 16:58:22 2026

//Change the instance name and port connections to the signal names
//--------Copy here to design--------

	i2s_dds_ii your_instance_name(
		.clk_i(clk_i), //input clk_i
		.rst_n_i(rst_n_i), //input rst_n_i
		.config_valid_i(config_valid_i), //input config_valid_i
		.config_inc_i(config_inc_i), //input [31:0] config_inc_i
		.phase_out_o(phase_out_o), //output [31:0] phase_out_o
		.data_valid_o(data_valid_o) //output data_valid_o
	);

//--------Copy end-------------------
