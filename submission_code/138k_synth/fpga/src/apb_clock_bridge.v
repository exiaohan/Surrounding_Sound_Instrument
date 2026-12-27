// One outstanding APB transfer; bundled request/response remain stable until
// their toggle has crossed two flops. ACCESS is never abandoned on wait states.
module apb_clock_bridge(
 input sclk,input sresetn,input ssel,input sen,input swrite,
 input [7:0] saddr,input [31:0] swdata,input [3:0] sstrb,
 output [31:0] srdata,output sready,output serr,
 input dclk,input dresetn,output dsel,output den,output dwrite,
 output [7:0] daddr,output [31:0] dwdata,output [3:0] dstrb,
 input [31:0] drdata,input dready,input derr
);
reg req,ack,pending,complete;
reg [7:0] address;reg [31:0] data,response;reg [3:0] strobe;
reg writing,response_error;reg [1:0] req_sync,ack_sync,state;
reg [31:0] local_response;reg local_error;
assign sready=complete;assign srdata=local_response;assign serr=complete && local_error;
assign dsel=state!=0;assign den=state==2;
assign daddr=address;assign dwdata=data;assign dstrb=strobe;assign dwrite=writing;
always @(posedge sclk or negedge sresetn) begin
 if(!sresetn) begin req<=0;pending<=0;complete<=0;ack_sync<=0;address<=0;data<=0;strobe<=0;writing<=0;local_response<=0;local_error<=0;end
 else begin
  ack_sync<={ack_sync[0],ack};
  if(!pending && !complete && ssel && sen) begin
   address<=saddr;data<=swdata;strobe<=sstrb;writing<=swrite;req<=!req;pending<=1;
  end
  if(pending && ack_sync[1]==req) begin pending<=0;complete<=1;local_response<=response;local_error<=response_error;end
  if(complete && ssel && sen) complete<=0;
 end
end
always @(posedge dclk or negedge dresetn) begin
 if(!dresetn) begin req_sync<=0;ack<=0;state<=0;response<=0;response_error<=0;end
 else begin
  req_sync<={req_sync[0],req};
  case(state)
   0: if(req_sync[1]!=ack) state<=1;
   1: state<=2;
   2: if(dready) begin response<=drdata;response_error<=derr;ack<=req_sync[1];state<=0;end
  endcase
 end
end
endmodule
