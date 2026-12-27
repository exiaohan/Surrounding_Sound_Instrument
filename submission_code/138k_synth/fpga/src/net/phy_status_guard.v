// Reject reserved speed codes (including an undriven MDIO read of FFFF).
module phy_status_guard(input clk,input reset,input ready,input rdvalid,
 input [4:0] regad,input [15:0] rddata,output reg speed100_valid);
always @(posedge clk or posedge reset)begin
 if(reset)speed100_valid<=0;
 else if(rdvalid && regad==5'h1a)speed100_valid<=(rddata[5:4]==2'b01);
 else if(!ready)speed100_valid<=0;
end
endmodule
