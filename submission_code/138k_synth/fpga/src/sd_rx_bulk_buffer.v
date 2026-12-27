// Extend the official 4KiB RX FIFO with 32KiB synchronous BSRAM staging.
// Drain exactly the requested words while the card receives; DMA consumes only
// after the firmware has checked data CRC and stopped CMD18. Cancel drains an
// APB transfer already in SETUP/ACCESS before relinquishing the physical bus.
module sd_rx_bulk_buffer #(parameter DEPTH_BITS=13)(
 input clk,input resetn,input start,input cancel,input [13:0] words,
 output busy,output filled,output reg fault,output reg enabled,
 output [13:0] level,output [13:0] received,output [13:0] consumed,
 output word_valid,output [31:0] word_data,input pop,
 output psel,output penable,output [7:0] paddr,
 input [31:0] prdata,input pready,input pslverr
);
localparam DEPTH=1<<DEPTH_BITS;
reg [31:0] memory[0:DEPTH-1];
reg [DEPTH_BITS-1:0] wp,rp;
reg [13:0] target,count,reads,used;
reg [2:0] state;
reg valid,pending;
reg [31:0] front;
wire push=state==4 && pready && !pslverr && enabled && !cancel && !start;
wire take=pop && valid && !cancel && !start;
wire fetch=enabled && used!=0 && !valid && !pending && !cancel && !start && !push;
assign busy=state!=0;
assign filled=enabled && !fault && count==target;
assign level=used;assign received=count;assign consumed=reads;
assign word_valid=valid && enabled && !fault;
assign word_data=front;
assign psel=state!=0;
assign penable=state==2 || state==4;
assign paddr=state==1 || state==2 ? 8'h54 : 8'h50;
// No reset on RAM/data output; explicit valid bits protect uninitialized data.
always @(posedge clk) begin
 if(push) memory[wp]<=prdata;
 if(fetch) front<=memory[rp];
end
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  enabled<=0;fault<=0;target<=0;count<=0;reads<=0;used<=0;
  wp<=0;rp<=0;state<=0;valid<=0;pending<=0;
 end else begin
  pending<=fetch;
  if(pending) valid<=1;
  if(take) begin valid<=0;rp<=rp+1'b1;reads<=reads+1'b1;end
  if(push) begin wp<=wp+1'b1;count<=count+1'b1;end
  case({push,take})
   2'b10: used<=used+1'b1;
   2'b01: used<=used-1'b1;
   default: begin end
  endcase
  case(state)
   0: if(enabled && !fault && count<target && used<DEPTH && !cancel && !start) state<=1;
   1: state<=2;
   2: if(pready) begin
    if(pslverr) begin fault<=1;enabled<=0;state<=0;end
    else if(!enabled || cancel) state<=0;
    else if(prdata[1]) state<=1;
    else state<=3;
   end
   3: state<=4;
   4: if(pready) begin
    state<=0;
    if(pslverr) begin fault<=1;enabled<=0;end
   end
  endcase
  if(start || cancel) begin
   enabled<=start;fault<=0;target<=start ? words : 0;
   count<=0;reads<=0;used<=0;wp<=0;rp<=0;valid<=0;pending<=0;
   // 'start' is accepted only while idle. Cancel retains state until ACCESS
   // completes, including a SETUP that was presented in the cancel cycle.
  end
 end
end
endmodule
