// Independent PMOD MIDI UART, 115200 8N1 at a 50 MHz APB clock.
// 256-byte RX FIFO in distributed RAM; no new BSRAM or M1 IP regeneration.
// 00 ID, 04 DATA (RX bit8=valid / TX low byte), 08 STATUS,
// 0c RX level, 10 divider, 14 write bit0=flush RX/errors, bit1=clear counts,
// 18 overflow count, 1c framing count, 20 RX count, 24 TX count,
// 28 pin/state monitor: bit0=synchronized RX, bit1=TX, bits6:4=RX FSM.
module apb_midi_uart #(
 parameter CLK_HZ=50000000, parameter BAUD=115200, parameter FIFO_BITS=8
)(
 input pclk,input presetn,input rx,output tx,
 input psel,input penable,input pwrite,input [7:0] paddr,
 input [3:0] pstrb,input [31:0] pwdata,
 output reg [31:0] prdata,output pready,output pslverr
);
localparam DIV=(CLK_HZ+BAUD/2)/BAUD;
localparam COUNT_BITS=$clog2(DIV+1);
localparam DEPTH=1<<FIFO_BITS;
localparam IDLE=0,START=1,BITS=2,STOP=3,WAIT_HIGH=4;
(* async_reg="true" *) reg [1:0] rx_sync;
always @(posedge pclk or negedge presetn)
 if(!presetn)rx_sync<=2'b11;else rx_sync<={rx_sync[0],rx};
reg [2:0] rx_state;
reg [COUNT_BITS-1:0] rx_timer;
reg [2:0] rx_bit;
reg [7:0] rx_shift,rx_byte;
reg rx_valid,rx_error;
always @(posedge pclk)begin
 if(!presetn)begin
  rx_state<=IDLE;rx_timer<=0;rx_bit<=0;rx_shift<=0;
  rx_byte<=0;rx_valid<=0;rx_error<=0;
 end else begin
  rx_valid<=0;rx_error<=0;
  case(rx_state)
   IDLE:if(!rx_sync[1])begin rx_timer<=DIV/2-1;rx_state<=START;end
   START:if(rx_timer!=0)rx_timer<=rx_timer-1'b1;
    else if(rx_sync[1])rx_state<=IDLE;
    else begin rx_timer<=DIV-1;rx_bit<=0;rx_state<=BITS;end
   BITS:if(rx_timer!=0)rx_timer<=rx_timer-1'b1;
    else begin
     rx_shift[rx_bit]<=rx_sync[1];rx_timer<=DIV-1;
     if(rx_bit==7)rx_state<=STOP;else rx_bit<=rx_bit+1'b1;
    end
   STOP:if(rx_timer!=0)rx_timer<=rx_timer-1'b1;
    else if(rx_sync[1])begin rx_byte<=rx_shift;rx_valid<=1;rx_state<=IDLE;end
    else begin rx_error<=1;rx_state<=WAIT_HIGH;end
   WAIT_HIGH:if(rx_sync[1])rx_state<=IDLE;
   default:rx_state<=IDLE;
  endcase
 end
end
(* syn_ramstyle="distributed_ram" *) reg [7:0] fifo[0:DEPTH-1];
reg [FIFO_BITS-1:0] rd_ptr,wr_ptr;
reg [FIFO_BITS:0] level;
reg overflow,framing;
reg [31:0] overflow_count,framing_count,rx_count,tx_count;
reg tx_busy;
reg [9:0] tx_shift;
reg [3:0] tx_bit;
reg [COUNT_BITS-1:0] tx_timer;
assign tx=tx_busy?tx_shift[0]:1'b1;
wire access=psel&&penable;
assign pready=1'b1;
wire legal_read=paddr==0||paddr==4||paddr==8||paddr==12||paddr==16||
                paddr==24||paddr==28||paddr==32||paddr==36||paddr==40;
assign pslverr=access&&(paddr[1:0]!=0||
 (pwrite?(pstrb!=4'hf||(paddr!=4&&paddr!=20)||(paddr==4&&tx_busy)):!legal_read));
wire wr=access&&pwrite&&!pslverr;
wire pop=access&&!pwrite&&!pslverr&&paddr==4&&level!=0;
wire flush=wr&&paddr==20&&pwdata[0];
wire clear_counts=wr&&paddr==20&&pwdata[1];
wire push=rx_valid&&(level!=DEPTH||pop)&&!flush;
always @*begin
 prdata=0;
 case(paddr)
  0:prdata=32'h4d553032; // MU02 adds the synchronized pin/state monitor
  4:prdata=level!=0?{23'd0,1'b1,fifo[rd_ptr]}:32'd0;
  8:prdata={28'd0,framing,overflow,tx_busy,(level!=0)};
  12:prdata=level;
  16:prdata=DIV;
  24:prdata=overflow_count;
  28:prdata=framing_count;
  32:prdata=rx_count;
  36:prdata=tx_count;
  40:prdata={25'd0,rx_state,2'd0,tx,rx_sync[1]};
 endcase
end
// Unreset memory with independent read/write ports infers distributed RAM.
always @(posedge pclk)if(presetn&&push)fifo[wr_ptr]<=rx_byte;
always @(posedge pclk)begin
 if(!presetn)begin
  rd_ptr<=0;wr_ptr<=0;level<=0;overflow<=0;framing<=0;
  overflow_count<=0;framing_count<=0;rx_count<=0;tx_count<=0;
 end else begin
  if(clear_counts)begin overflow_count<=0;framing_count<=0;rx_count<=0;tx_count<=0;end
  else begin
   if(rx_valid)rx_count<=rx_count+1'b1;
   if(rx_valid&&!push&&!flush)overflow_count<=overflow_count+1'b1;
   if(rx_error)framing_count<=framing_count+1'b1;
   if(wr&&paddr==4)tx_count<=tx_count+1'b1;
  end
  if(flush)begin rd_ptr<=0;wr_ptr<=0;level<=0;overflow<=0;framing<=0;end
  else begin
   if(pop)rd_ptr<=rd_ptr+1'b1;
   if(push)wr_ptr<=wr_ptr+1'b1;
   case({push,pop})
    2'b10:level<=level+1'b1;
    2'b01:level<=level-1'b1;
   endcase
   if(rx_valid&&!push)overflow<=1;
   if(rx_error)framing<=1;
  end
 end
end
always @(posedge pclk)begin
 if(!presetn)begin tx_busy<=0;tx_shift<=10'h3ff;tx_bit<=0;tx_timer<=0;end
 else if(tx_busy)begin
  if(tx_timer!=0)tx_timer<=tx_timer-1'b1;
  else begin
   tx_timer<=DIV-1;tx_shift<={1'b1,tx_shift[9:1]};
   if(tx_bit==9)tx_busy<=0;else tx_bit<=tx_bit+1'b1;
  end
 end else if(wr&&paddr==4)begin
  tx_shift<={1'b1,pwdata[7:0],1'b0};tx_timer<=DIV-1;tx_bit<=0;tx_busy<=1;
 end
end
endmodule
