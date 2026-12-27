// Three held-payload/toggle clients, arbitrated directly at native DDR clock.
// Client0 is the existing M1/DMA loader (read/write); clients1/2 are voice lanes.
// Requests cross two synchronizer flops before payload capture. Each response
// stays stable until that client posts another request. Round-robin grants.
module ddr_poly128_bridge(
 input clk,input resetn,input init_done,
 input request0,input write0,input [28:0] addr0,input [255:0] data0,
 output reg ack0,output reg [255:0] response0,
 input request1,input [28:0] addr1,output reg ack1,output reg [255:0] response1,
 input request2,input [28:0] addr2,output reg ack2,output reg [255:0] response2,
 input cmd_ready,output [2:0] cmd,output cmd_en,output reg [28:0] addr,
 input wr_ready,output reg [255:0] wr_data,output wr_en,output wr_end,
 input [255:0] rd_data,input rd_valid
);
reg [1:0] sync0,sync1,sync2,owner,next_owner;
reg [2:0] state;
reg [255:0] read_payload;
reg seen,writing,cmd_sent,data_sent;
wire pending0=sync0[1]!=ack0,pending1=sync1[1]!=ack1,pending2=sync2[1]!=ack2;
reg [1:0] grant;
// resetn is generated in HCLK and is asynchronous to DDR_USER. Assert this
// local reset immediately, but release bridge state only after two DDR clocks.
(* async_reg = "true" *) reg [1:0] native_reset_sync;
always @(posedge clk or negedge resetn) begin
 if(!resetn) native_reset_sync<=2'b00;
 else native_reset_sync<={native_reset_sync[0],1'b1};
end
wire native_resetn=native_reset_sync[1];
always @* begin
 grant=3;
 case(next_owner)
  0: if(pending0) grant=0;else if(pending1) grant=1;else if(pending2) grant=2;
  1: if(pending1) grant=1;else if(pending2) grant=2;else if(pending0) grant=0;
  2: if(pending2) grant=2;else if(pending0) grant=0;else if(pending1) grant=1;
 endcase
end
assign cmd=writing ? 3'b000 : 3'b001;
assign cmd_en=state==1 && !cmd_sent && init_done;
assign wr_en=state==1 && writing && !data_sent && init_done;
assign wr_end=wr_en;
wire complete_write=writing && (cmd_sent || (cmd_en && cmd_ready)) && (data_sent || (wr_en && wr_ready));
wire complete_read=state==4;
always @(posedge clk or negedge native_resetn) begin
 if(!native_resetn) begin
  sync0<=0;sync1<=0;sync2<=0;state<=0;owner<=0;next_owner<=0;
  seen<=0;writing<=0;cmd_sent<=0;data_sent<=0;
  ack0<=0;ack1<=0;ack2<=0;response0<=0;response1<=0;response2<=0;addr<=0;wr_data<=0;read_payload<=0;
 end else begin
  sync0<={sync0[0],request0};sync1<={sync1[0],request1};sync2<={sync2[0],request2};
  case(state)
   0: if(init_done && grant!=3) begin
    owner<=grant;cmd_sent<=0;data_sent<=0;state<=3;
    case(grant)
     0: seen<=sync0[1];
     1: seen<=sync1[1];
     2: seen<=sync2[1];
    endcase
   end
   // Registered owner isolates the round-robin/CDC comparison from the
   // 256-bit write payload mux and native command register enables.
   3: begin
    case(owner)
     0: begin writing<=write0;addr<=addr0;wr_data<=data0;end
     1: begin writing<=0;addr<=addr1;wr_data<=0;end
     2: begin writing<=0;addr<=addr2;wr_data<=0;end
    endcase
    state<=1;
   end
   1: begin
    if(cmd_en && cmd_ready) cmd_sent<=1;
    if(wr_en && wr_ready) data_sent<=1;
    if(complete_write) state<=0;
    else if(!writing && cmd_en && cmd_ready) state<=2;
   end
   2: if(rd_valid) begin read_payload<=rd_data;state<=4;end
   4: state<=0;
  endcase
  // Only client0 writes. Keep cmd/wr ready off the read-client response CEs.
  if(state==1 && complete_write) begin ack0<=seen;next_owner<=1;end
  if(complete_read) begin
   next_owner<=owner==2 ? 0 : owner+1'b1;
   case(owner)
    0: begin ack0<=seen;response0<=read_payload;end
    1: begin ack1<=seen;response1<=read_payload;end
    2: begin ack2<=seen;response2<=read_payload;end
   endcase
  end
 end
end
endmodule

// Capture the response locally after its two-stage toggle synchronizer.
module ddr_voice_response(
 input clk,input resetn,input acknowledge,input [255:0] response_data,
 output reg ack,output reg [255:0] data
);
reg [1:0] ack_sync;
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin ack_sync<=0;ack<=0;data<=0;end
 else begin
  ack_sync<={ack_sync[0],acknowledge};
  if(ack_sync[1]!=ack) begin data<=response_data;ack<=ack_sync[1];end
 end
end
endmodule
