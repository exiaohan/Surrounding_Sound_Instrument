// Atomic 96-bit key-map snapshot. Source holds payload through the ACK return.
// New commits coalesce while busy, retaining the most recent whole snapshot.
module net_key_mailbox(input sclk,input dclk,input resetn,
 input [95:0] staging,input commit,output reg [95:0] keys);
wire sr,dr;
reset_sync u_source_reset(.clk(sclk),.async_reset(!resetn),.reset(sr));
reset_sync u_dest_reset(.clk(dclk),.async_reset(!resetn),.reset(dr));
reg [95:0] held,committed;
reg request,dirty,ack;
(* async_reg="true" *) reg [1:0] ack_sync,request_sync;
reg [1:0] settle;
reg seen;
always @(posedge sclk or posedge sr) begin
 if(sr) begin held<=0;committed<=0;request<=0;dirty<=0;ack_sync<=0;end
 else begin
  ack_sync<={ack_sync[0],ack};
  if(commit)begin committed<=staging;dirty<=1;end
  if(dirty && ack_sync[1]==request) begin held<=committed;request<=~request;dirty<=commit;end
 end
end
always @(posedge dclk or posedge dr) begin
 if(dr)begin request_sync<=0;settle<=0;seen<=0;ack<=0;keys<=0;end
 else begin
  request_sync<={request_sync[0],request};
  if(request_sync[1]!=seen) begin
   if(settle==2) begin keys<=held;seen<=request_sync[1];ack<=request_sync[1];settle<=0;end
   else settle<=settle+1'b1;
  end else settle<=0;
 end
end
endmodule
