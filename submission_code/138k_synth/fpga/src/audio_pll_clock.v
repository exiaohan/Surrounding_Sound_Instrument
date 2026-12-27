// Exact nominal ratio from the board's 50 MHz reference; no fabric DDS.
// Each stage multiplies21 and divides31.25 (fraction code2/8).
// 50 -> 33.6 -> 22.5792 MHz. The transmitter divides by8 for BCLK.
module audio_pll_clock(input ref_clk,input resetn,
 output audio_clk,output [1:0] locked);
wire intermediate,raw_lock0,raw_lock1,rst0,rst1;
wire [5:0] icp0,icp1;
wire [2:0] lpf0,lpf1;
Audio_PLL_STAGE #(.INPUT_MHZ("50")) stage0(
 .clkin(ref_clk),.reset(rst0),.lock(raw_lock0),.clkout0(intermediate),
 .clkout1(),.clkout2(),.icpsel(icp0),.lpfres(lpf0),.lpfcap(2'b00),
 .enclk0(1'b1),.enclk1(1'b0),.enclk2(1'b0));
PLL_INIT #(.CLK_PERIOD(20),.MULTI_FAC(21)) init0(
 .CLKIN(ref_clk),.I_RST(!resetn),.PLLLOCK(raw_lock0),
 .O_RST(rst0),.ICPSEL(icp0),.LPFRES(lpf0),.O_LOCK(locked[0]));
Audio_PLL_STAGE #(.INPUT_MHZ("33.6")) stage1(
 .clkin(intermediate),.reset(rst1),.lock(raw_lock1),.clkout0(audio_clk),
 .clkout1(),.clkout2(),.icpsel(icp1),.lpfres(lpf1),.lpfcap(2'b00),
 .enclk0(1'b1),.enclk1(1'b0),.enclk2(1'b0));
// Stage2 is held reset until the vendor calibration of stage1 completes.
// Both calibration state machines run from the always-on50 MHz reference.
PLL_INIT #(.CLK_PERIOD(20),.MULTI_FAC(21)) init1(
 .CLKIN(ref_clk),.I_RST(!resetn || !locked[0]),.PLLLOCK(raw_lock1),
 .O_RST(rst1),.ICPSEL(icp1),.LPFRES(lpf1),.O_LOCK(locked[1]));
endmodule
