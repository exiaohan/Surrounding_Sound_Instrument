module net_clock(input ref_clk,input resetn,output clk125,output clk25,output locked);
wire raw_lock,rst;wire [5:0] icp;wire [2:0] lpf;
Net_PLL_STAGE stage(.clkin(ref_clk),.reset(rst),.lock(raw_lock),
 .clkout0(clk125),.clkout1(clk25),.clkout2(),.icpsel(icp),.lpfres(lpf),
 .lpfcap(2'b00),.enclk0(1'b1),.enclk1(1'b1),.enclk2(1'b0));
PLL_INIT #(.CLK_PERIOD(20),.MULTI_FAC(20)) init(
 .CLKIN(ref_clk),.I_RST(!resetn),.PLLLOCK(raw_lock),.O_RST(rst),
 .ICPSEL(icp),.LPFRES(lpf),.O_LOCK(locked));
endmodule
