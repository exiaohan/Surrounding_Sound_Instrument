//Copyright (C)2014-2026 Gowin Semiconductor Corporation.
//All rights reserved.
//File Title: Template file for instantiation
//Tool Version: V1.9.12.04 (64-bit)(89079)
//Device: GW5AST-138
//Device Version: C
//Part Number: GW5AST-LV138PG484AC1/I0
//Device-Package: GW5AST-138C-PBGA484A
//Created Time: Sun Nov  1 00:41:13 2026

//Change the instance name and port connections to the signal names
//--------Copy here to design--------

	Gowin_EMPU_M1_Top your_instance_name(
		.LOCKUP(LOCKUP), //output LOCKUP
		.HALTED(HALTED), //output HALTED
		.EXTINT(EXTINT), //input [3:0] EXTINT
		.JTAG_7(JTAG_7), //inout JTAG_7
		.JTAG_9(JTAG_9), //inout JTAG_9
		.UART0RXD(UART0RXD), //input UART0RXD
		.UART0TXD(UART0TXD), //output UART0TXD
		.UART1RXD(UART1RXD), //input UART1RXD
		.UART1TXD(UART1TXD), //output UART1TXD
		.APB1PADDR(APB1PADDR), //output [31:0] APB1PADDR
		.APB1PENABLE(APB1PENABLE), //output APB1PENABLE
		.APB1PWRITE(APB1PWRITE), //output APB1PWRITE
		.APB1PSTRB(APB1PSTRB), //output [3:0] APB1PSTRB
		.APB1PPROT(APB1PPROT), //output [2:0] APB1PPROT
		.APB1PWDATA(APB1PWDATA), //output [31:0] APB1PWDATA
		.APB1PSEL(APB1PSEL), //output APB1PSEL
		.APB1PRDATA(APB1PRDATA), //input [31:0] APB1PRDATA
		.APB1PREADY(APB1PREADY), //input APB1PREADY
		.APB1PSLVERR(APB1PSLVERR), //input APB1PSLVERR
		.APB1PCLK(APB1PCLK), //output APB1PCLK
		.APB1PRESET(APB1PRESET), //output APB1PRESET
		.SCLIN(SCLIN), //input SCLIN
		.SCLOUT(SCLOUT), //output SCLOUT
		.SCLOUTEN(SCLOUTEN), //output SCLOUTEN
		.SDAIN(SDAIN), //input SDAIN
		.SDAOUT(SDAOUT), //output SDAOUT
		.SDAOUTEN(SDAOUTEN), //output SDAOUTEN
		.HCLK(HCLK), //input HCLK
		.hwRstn(hwRstn) //input hwRstn
	);

//--------Copy end-------------------
