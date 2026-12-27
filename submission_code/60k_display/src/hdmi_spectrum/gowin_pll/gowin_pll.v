// GW5AT-60B PLLA: 50 MHz * 15 = 750 MHz VCO (DS981E table 3-44: 700..1400 MHz).
// Physical CLKOUT0/1/3/4 retain pixel/serial/GTX/PHY clocks.
// CLKOUT5 supplies the unchanged 75 MHz DSP; CLKOUT2 supplies reset-only
// 150 MHz with its rising edge delayed 100 ps by static duty fine trim.
// Wrapper clkout2/clkout5 keep their semantic DSP/reset output names.
module Gowin_PLL
    (lock, clkout0, clkout1, clkout2, clkout3, clkout4, clkout5, clkin);
output lock;
output clkout0;
output clkout1;
output clkout2;
output clkout3;
output clkout4;
output clkout5;
input clkin;
wire [7:0] mdrdo;
wire raw_lock, pll_reset, md_inc;
wire [1:0] md_opc;
wire [7:0] md_wdata;
wire gw_gnd = 1'b0;

// Gowin 1.9.12 PLLA initialization FSM, with the unchanged vendor ROM.
PLL_INIT #(.CLK_PERIOD(20), .MULTI_FAC(15)) u_pll_init (
    .I_RST(gw_gnd), .I_MD_CLK(clkin), .O_RST(pll_reset),
    .O_MD_INC(md_inc), .O_MD_OPC(md_opc), .O_MD_WR_DATA(md_wdata),
    .I_MD_RD_DATA(mdrdo), .I_LOCK(raw_lock), .O_LOCK(lock),
    .PLL_INIT_BYPASS(gw_gnd), .MDRDO(),
    .MDOPC(2'b00), .MDAINC(gw_gnd), .MDWDI(8'b0)
);

PLLA PLL_inst (
    .LOCK(raw_lock), .CLKOUT0(clkout0), .CLKOUT1(clkout1),
    .CLKOUT2(clkout5), .CLKOUT3(clkout3), .CLKOUT4(clkout4), .CLKOUT5(clkout2),
    .CLKOUT6(), .CLKFBOUT(), .MDRDO(mdrdo), .CLKIN(clkin),
    .CLKFB(gw_gnd), .RESET(pll_reset), .PLLPWD(gw_gnd),
    .RESET_I(gw_gnd), .RESET_O(gw_gnd), .PSSEL({gw_gnd,gw_gnd,gw_gnd}),
    .PSDIR(gw_gnd), .PSPULSE(gw_gnd), .SSCPOL(gw_gnd), .SSCON(gw_gnd),
    .SSCMDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
    .SSCMDSEL_FRAC({gw_gnd,gw_gnd,gw_gnd}), .MDCLK(clkin),
    .MDOPC(md_opc), .MDAINC(md_inc),
    .MDWDI(md_wdata)
);
defparam PLL_inst.FCLKIN = "50";
defparam PLL_inst.IDIV_SEL = 1;
defparam PLL_inst.FBDIV_SEL = 1;
defparam PLL_inst.MDIV_SEL = 15;
defparam PLL_inst.MDIV_FRAC_SEL = 0;
defparam PLL_inst.ODIV0_SEL = 5;
defparam PLL_inst.ODIV0_FRAC_SEL = 0;
defparam PLL_inst.ODIV1_SEL = 1;
defparam PLL_inst.ODIV2_SEL = 5;
defparam PLL_inst.ODIV3_SEL = 6;
defparam PLL_inst.ODIV4_SEL = 30;
defparam PLL_inst.ODIV5_SEL = 10;
defparam PLL_inst.CLKOUT0_EN = "TRUE";
defparam PLL_inst.CLKOUT1_EN = "TRUE";
defparam PLL_inst.CLKOUT2_EN = "TRUE";
defparam PLL_inst.CLKOUT3_EN = "TRUE";
defparam PLL_inst.CLKOUT4_EN = "TRUE";
defparam PLL_inst.CLKOUT5_EN = "TRUE";
defparam PLL_inst.CLKOUT6_EN = "FALSE";
defparam PLL_inst.CLKOUT5_PE_COARSE = 0;
defparam PLL_inst.CLKOUT5_PE_FINE = 0;
defparam PLL_inst.DYN_PE5_SEL = "FALSE";
// UG306 PLLA table 5-20: DIR=0 delays rising edge, STEP=2 gives 100 ps.
// Falling edge remains aligned. Only this reset-only output is trimmed.
defparam PLL_inst.CLKOUT2_PE_COARSE = 0;
defparam PLL_inst.CLKOUT2_PE_FINE = 0;
defparam PLL_inst.DYN_PE2_SEL = "FALSE";
defparam PLL_inst.CLKOUT2_DT_DIR = 1'b0;
defparam PLL_inst.CLKOUT2_DT_STEP = 2;
defparam PLL_inst.CLKFB_SEL = "INTERNAL";
defparam PLL_inst.DYN_DPA_EN = "FALSE";
defparam PLL_inst.RESET_I_EN = "FALSE";
defparam PLL_inst.RESET_O_EN = "FALSE";
defparam PLL_inst.SSC_EN = "FALSE";
defparam PLL_inst.ICP_SEL = 6'bXXXXXX;
defparam PLL_inst.LPF_RES = 3'bXXX;
defparam PLL_inst.LPF_CAP = 2'b00;
endmodule



