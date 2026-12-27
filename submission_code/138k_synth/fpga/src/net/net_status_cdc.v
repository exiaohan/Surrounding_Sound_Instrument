// Quasi-static 1ms snapshots, bundled handshake into the APB status domain.
module net_status_cdc(input sclk,input dclk,input resetn,input [127:0] source,
 output reg [127:0] dest);
wire sr,dr;
reset_sync u_source_reset(.clk(sclk),.async_reset(!resetn),.reset(sr));
reset_sync u_dest_reset(.clk(dclk),.async_reset(!resetn),.reset(dr));
reg [127:0] held;reg request,ack;reg [16:0] timer;
(* async_reg="true" *) reg [1:0] as,rs;
reg [1:0] settle;reg seen;
always @(posedge sclk or posedge sr)begin
 if(sr)begin held<=0;request<=0;as<=0;timer<=0;end
 else begin
  as<={as[0],ack};
  if(timer==124999)begin
   timer<=0;
   if(as[1]==request)begin held<=source;request<=~request;end
  end else timer<=timer+1'b1;
 end
end
always @(posedge dclk or posedge dr)begin
 if(dr)begin rs<=0;settle<=0;seen<=0;ack<=0;dest<=0;end
 else begin
  rs<={rs[0],request};
  if(rs[1]!=seen)begin
   if(settle==2)begin dest<=held;seen<=rs[1];ack<=rs[1];settle<=0;end
   else settle<=settle+1'b1;
  end else settle<=0;
 end
end
endmodule
