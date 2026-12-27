//Copyright (C)2014-2026 Gowin Semiconductor Corporation.
//All rights reserved.
//File Title: Template file for instantiation
//Tool Version: V1.9.12.04 (64-bit)(89079)
//Device: GW5AST-138
//Device Version: C
//Part Number: GW5AST-LV138PG484AC1/I0
//Device-Package: GW5AST-138C-PBGA484A
//Created Time: Wed Oct  7 23:46:43 2026

//Change the instance name and port connections to the signal names
//--------Copy here to design--------

	Gowin_AHB_DMA your_instance_name(
		.haddr_mst(haddr_mst), //output [31:0] haddr_mst
		.hburst_mst(hburst_mst), //output [2:0] hburst_mst
		.hbusreq_mst(hbusreq_mst), //output hbusreq_mst
		.hgrant_mst(hgrant_mst), //input hgrant_mst
		.hlock_mst(hlock_mst), //output hlock_mst
		.hprot_mst(hprot_mst), //output [3:0] hprot_mst
		.hrdata_mst(hrdata_mst), //input [31:0] hrdata_mst
		.hready_mst(hready_mst), //input hready_mst
		.hresp_mst(hresp_mst), //input [1:0] hresp_mst
		.hsize_mst(hsize_mst), //output [2:0] hsize_mst
		.htrans_mst(htrans_mst), //output [1:0] htrans_mst
		.hwdata_mst(hwdata_mst), //output [31:0] hwdata_mst
		.hwrite_mst(hwrite_mst), //output hwrite_mst
		.hclk(hclk), //input hclk
		.hresetn(hresetn), //input hresetn
		.paddr(paddr), //input [31:0] paddr
		.penable(penable), //input penable
		.prdata(prdata), //output [31:0] prdata
		.pready(pready), //output pready
		.psel(psel), //input psel
		.pslverr(pslverr), //output pslverr
		.pwdata(pwdata), //input [31:0] pwdata
		.pwrite(pwrite), //input pwrite
		.pclk(pclk), //input pclk
		.presetn(presetn), //input presetn
		.dma_ack(dma_ack), //output [0:0] dma_ack
		.dma_req(dma_req), //input [0:0] dma_req
		.dma_int(dma_int) //output dma_int
	);

//--------Copy end-------------------
