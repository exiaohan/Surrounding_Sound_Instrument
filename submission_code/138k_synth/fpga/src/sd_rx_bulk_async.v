// Receive at 100MHz; publish a CRC-candidate batch to the 50MHz DMA side.
// RAM is written only before complete, then read only after the completion
// crosses two flops. Firmware still checks Host CRC/CMD12 before starting DMA.
module sd_rx_bulk_async #(parameter DEPTH_BITS=13)(
 input clk,input resetn,input rx_clk,input rx_resetn,
 input start,input cancel,input [13:0] words,
 output busy,output filled,output fault,output enabled,
 output [13:0] level,output [13:0] received,output [13:0] consumed,
 output word_valid,output [31:0] word_data,input pop,
 output psel,output penable,output [7:0] paddr,
 input [31:0] prdata,input pready,input pslverr
);
reg [31:0] memory[0:(1<<DEPTH_BITS)-1];
reg command_toggle,command_start,ack,cancel_queued;
reg [13:0] target,read_count;
reg local_enabled,local_filled,completion_armed,valid,pending;
reg [DEPTH_BITS-1:0] rp;
reg [31:0] front;
reg [1:0] ack_sync,done_sync,fault_sync;
reg [1:0] command_sync;
reg rx_enabled,rx_fault,rx_done,cancel_pending;
reg rx_last;
reg [13:0] rx_target,rx_count;
reg [DEPTH_BITS-1:0] wp;
reg [2:0] state;
wire command_new=command_sync[1]!=ack;
wire push=state==4 && pready && !pslverr && rx_enabled && !command_new && !cancel_pending;
wire take=pop && valid && !cancel && !start;
wire fetch=local_filled && read_count<target && !valid && !pending && !cancel && !start;
assign busy=cancel_queued || command_toggle!=ack_sync[1] || (local_enabled && !local_filled && !fault);
assign filled=local_filled;assign enabled=local_enabled;assign fault=fault_sync[1];
assign level=local_filled ? target-read_count : 14'd0;
assign received=local_filled ? target : 14'd0;assign consumed=read_count;
assign word_valid=valid && local_enabled && local_filled && !fault;
assign word_data=front;
assign psel=state!=0;assign penable=state==2 || state==4;
assign paddr=state==1 || state==2 ? 8'h54 : 8'h50;
always @(posedge rx_clk) if(push) memory[wp]<=prdata;
always @(posedge clk) if(fetch) front<=memory[rp];
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  command_toggle<=0;command_start<=0;cancel_queued<=0;target<=0;read_count<=0;
  local_enabled<=0;local_filled<=0;completion_armed<=0;valid<=0;pending<=0;rp<=0;
  ack_sync<=0;done_sync<=0;fault_sync<=0;
 end else begin
  ack_sync<={ack_sync[0],ack};done_sync<={done_sync[0],rx_done};fault_sync<={fault_sync[0],rx_fault};
  pending<=fetch;
  if(pending) valid<=1;
  if(take) begin valid<=0;rp<=rp+1'b1;read_count<=read_count+1'b1;end
  // Arm only after observing the new batch's cleared completion. Independent
  // ack/done synchronizers may resolve in different source cycles; a stale
  // completion from the preceding batch must never publish unfilled RAM.
  if(local_enabled && command_toggle==ack_sync[1] && !done_sync[1]) completion_armed<=1;
  if(local_enabled && completion_armed && command_toggle==ack_sync[1] && done_sync[1]) local_filled<=1;
  if(cancel_queued && command_toggle==ack_sync[1]) begin
   command_toggle<=!command_toggle;command_start<=0;target<=0;cancel_queued<=0;
  end
  if(start || cancel) begin
   if(command_toggle!=ack_sync[1]) cancel_queued<=cancel;
   else begin command_toggle<=!command_toggle;command_start<=start;target<=start ? words : 0;end
   local_enabled<=start;local_filled<=0;completion_armed<=0;read_count<=0;rp<=0;valid<=0;pending<=0;
  end
 end
end
always @(posedge rx_clk or negedge rx_resetn) begin
 if(!rx_resetn) begin command_sync<=0;ack<=0;rx_enabled<=0;rx_fault<=0;rx_done<=0;rx_last<=0;
  rx_target<=0;rx_count<=0;wp<=0;state<=0;cancel_pending<=0;
 end else begin
  command_sync<={command_sync[0],command_toggle};
  // Predecode completion off the long Host-ready path. The APB FSM has at
  // least four non-push clocks between accepted data words,so this registered
  // comparison is settled before every push,including the first new batch.
  rx_last <= (rx_count+1'b1==rx_target);
  if(push) begin wp<=wp+1'b1;rx_count<=rx_count+1'b1;if(rx_last) rx_done<=1;end
  case(state)
   0: if(rx_enabled && !rx_fault && !rx_done && !command_new && !cancel_pending) state<=1;
   1: state<=2;
   2: if(pready) begin
    if(pslverr) begin rx_fault<=1;rx_enabled<=0;state<=0;end
    else if(!rx_enabled || command_new || cancel_pending) state<=0;
    else if(prdata[1]) state<=1;
    else state<=3;
   end
   3: state<=4;
   4: if(pready) begin state<=0;if(pslverr) begin rx_fault<=1;rx_enabled<=0;end end
  endcase
  if(command_new) begin
   // Freeze all new work and drain a SETUP/ACCESS that is already outstanding.
   cancel_pending<=1;rx_enabled<=0;
   if(state==0) begin
    rx_enabled<=command_start;rx_target<=target;rx_count<=0;wp<=0;
    rx_fault<=0;rx_done<=0;cancel_pending<=0;ack<=command_sync[1];
   end
  end
 end
end
endmodule
