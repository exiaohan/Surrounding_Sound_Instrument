// APB keys/status only. Audio always travels in hardware, without MCU copies.
module apb_net_display(input pclk,input resetn,input psel,input penable,input pwrite,
 input [7:0] paddr,input [31:0] pwdata,input [3:0] pstrb,
 output reg [31:0] prdata,output pready,output pslverr,
 output reg enabled,output reg [95:0] staging,output commit,
 input [31:0] status,input [31:0] packets,input [31:0] drops,input [31:0] aborted);
wire wr=psel && penable && pwrite;
assign pready=1;assign pslverr=0;
assign commit=wr && paddr==8'h10 && pstrb[0];
integer i;
always @(posedge pclk or negedge resetn) begin
 if(!resetn)begin enabled<=1;staging<=0;end
 else if(wr)begin
  if(paddr==0 && pstrb[0])enabled<=pwdata[0];
  for(i=0;i<4;i=i+1)if(pstrb[i])case(paddr)
   8'h04:staging[8*i+:8]<=pwdata[8*i+:8];
   8'h08:staging[32+8*i+:8]<=pwdata[8*i+:8];
   8'h0c:staging[64+8*i+:8]<=pwdata[8*i+:8];
  endcase
 end
end
always @* begin
 case(paddr)
  8'h00:prdata={31'd0,enabled};8'h04:prdata=staging[31:0];
  8'h08:prdata=staging[63:32];8'h0c:prdata={8'd0,staging[87:64]};
  8'h14:prdata=status;8'h18:prdata=packets;8'h1c:prdata=drops;
  8'h20:prdata=aborted;8'h24:prdata=32'h4e455431;
  8'h28:prdata=32'hc0a8018a;8'h2c:prdata=32'hc0a8013c;
  8'h30:prdata=32'd44100;8'h34:prdata=32'd128;
  default:prdata=0;
 endcase
end
endmodule
