// Register the physical Host bus at 100MHz. Ownership is held from SETUP
// through the last ACCESS wait; CPU and RX requests alternate when both wait.
module apb_sd_fast_arbiter(
 input clk,input resetn,input bypass,
 input csel,input cen,input cwrite,input [7:0] caddr,input [31:0] cwdata,input [3:0] cstrb,
 output [31:0] crdata,output cready,output cerr,
 input dsel,input den,input [7:0] daddr,output [31:0] drdata,output dready,output derr,
 output reg psel,output reg penable,output reg pwrite,output reg [7:0] paddr,
 output reg [31:0] pwdata,output reg [3:0] pstrb,
 input [31:0] prdata,input pready,input pslverr
);
reg owner_cpu,last_cpu;
wire choose_cpu=csel && (!dsel || !last_cpu);
assign crdata=prdata;assign drdata=prdata;
assign cready=psel && penable && owner_cpu && pready;
assign dready=psel && penable && !owner_cpu && pready;
assign cerr=cready && pslverr;assign derr=dready && pslverr;
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin psel<=0;penable<=0;pwrite<=0;paddr<=0;pwdata<=0;pstrb<=0;owner_cpu<=0;last_cpu<=0;end
 else if(!psel) begin
  if(csel || dsel) begin
   owner_cpu<=choose_cpu;psel<=1;penable<=0;
   paddr<=choose_cpu ? caddr : daddr;pwrite<=choose_cpu && cwrite;
   pwdata<=cwdata;pstrb<=choose_cpu ? cstrb : 4'hf;
  end
 end else if(!penable) begin
  // The source may still be in SETUP on the grant edge.
  if(owner_cpu ? cen : den) penable<=1;
 end else if(pready) begin last_cpu<=owner_cpu;psel<=0;penable<=0;end
end
endmodule
