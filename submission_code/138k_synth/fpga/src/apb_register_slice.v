// Same-clock APB register slice. One complete SETUP/ACCESS is issued downstream;
// responses are held until the upstream ACCESS handshake consumes them.
// This isolates peripheral register decoders from M1's shared APB bus.
module apb_register_slice(
 input clk,input resetn,input ssel,input sen,input swrite,
 input [11:0] saddr,input [31:0] swdata,input [3:0] sstrb,
 output [31:0] srdata,output sready,output serr,
 output dsel,output den,output dwrite,
 output [11:0] daddr,output [31:0] dwdata,output [3:0] dstrb,
 input [31:0] drdata,input dready,input derr
);
localparam IDLE=0,SETUP=1,ACCESS=2,RESPONSE=3;
reg [1:0] state;
reg [11:0] address;
reg [31:0] data,response;
reg writing,error;
reg [3:0] strobe;
assign dsel=state==SETUP || state==ACCESS;
assign den=state==ACCESS;
assign daddr=address;assign dwdata=data;assign dwrite=writing;
assign dstrb=strobe;
assign sready=state==RESPONSE;assign srdata=response;
assign serr=sready && error;
always @(posedge clk) begin
 if(!resetn) begin state<=IDLE;address<=0;data<=0;response<=0;writing<=0;error<=0;strobe<=0;end
 else case(state)
  IDLE: if(ssel && sen) begin
   address<=saddr;data<=swdata;strobe<=sstrb;writing<=swrite;state<=SETUP;
  end
  SETUP: state<=ACCESS;
  ACCESS: if(dready) begin response<=drdata;error<=derr;state<=RESPONSE;end
  RESPONSE: if(ssel && sen) state<=IDLE;
 endcase
end
endmodule
