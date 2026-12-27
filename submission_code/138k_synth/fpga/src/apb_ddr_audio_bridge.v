// Official DMA mode1 DDR->audio, mode2 SD RX FIFO->DDR. Hardware PCM CRC + full readback.
module apb_ddr_audio_bridge #(parameter CAPACITY_BYTES=32'h40000000,parameter ASYNC_SD=0)(
 input sd_clk,input sd_resetn,
 input pclk,input presetn,input psel,input penable,input pwrite,
 input [7:0] paddr,input [3:0] pstrb,input [31:0] pwdata,
 output reg [31:0] prdata,output pready,output pslverr,
 input init_done,input pll_lock,output dma_enable,
 input [31:0] haddr,input [1:0] htrans,input hwrite,input [2:0] hsize,input [31:0] hwdata,
 output [31:0] hrdata,output hready,output [1:0] hresp,
 output audio_valid,output [31:0] audio_data,input audio_ready,
 output sd_psel,output sd_penable,output [7:0] sd_paddr,
 input [31:0] sd_prdata,input sd_pready,input sd_pslverr,
 output reg request,output reg request_write,output reg [28:0] request_addr,
 output reg [255:0] request_data,input acknowledge,input [255:0] response_data
);
localparam ADDRESS_BITS=$clog2(CAPACITY_BYTES);
`define CRC32_WORD_IN_MODULE
`include "crc32_word.vh"
`undef CRC32_WORD_IN_MODULE
reg [1:0] init_sync,lock_sync,ack_sync,mode,owner;
reg busy,manual_read;
reg [31:0] cpu_addr,load_next_addr,write_bursts,error_code;
reg [3:0] pack_count;
reg [255:0] pack,readback,cache;
reg cache_valid;reg [31:0] cache_addr;
reg active,data_write,error_phase;reg [31:0] data_addr;reg [2:0] data_size;
reg [2:0] sd_state,verify_state;
reg sd_valid,sd_error;reg [31:0] sd_word;
reg bulk_mode;
wire bulk_busy,bulk_filled,bulk_fault,bulk_enabled,bulk_valid;
wire [13:0] bulk_level,bulk_received,bulk_consumed;
wire [31:0] bulk_word;wire bulk_psel,bulk_penable;wire [7:0] bulk_paddr;
reg [1:0] crc_cfg;
reg [31:0] load_crc,load_words,verify_crc,verify_words,verify_target,verify_addr,verify_base;
// Words still to check; ==1 on the last word (replaces a 32-bit add+compare on the CE path).
reg [31:0] verify_left;
reg [255:0] verify_data;reg [2:0] verify_index;reg verify_match;
wire verify_busy=verify_state!=0 && verify_state!=4;
wire access=psel && penable;
wire cpu_busy=busy || manual_read || pack_count==8 || sd_state!=0 || bulk_busy || verify_busy;
wire full_word=pstrb==4'hf && paddr[1:0]==0;
assign dma_enable=mode!=0;
wire valid_read=paddr==0 || paddr==4 || paddr==8 || paddr==8'h14 ||
 paddr==8'h18 || paddr==8'h1c || paddr==8'h20 ||
 (paddr>=8'h24 && paddr<=8'h3c && paddr[1:0]==0) ||
 (paddr>=8'h40 && paddr<=8'h74 && paddr[1:0]==0);
wire valid_write=(paddr==4 && (pwdata==0 ||
 (pwdata==1 && !cpu_busy && pack_count==0 && init_sync[1]) ||
 (pwdata==2 && !cpu_busy && init_sync[1]))) ||
 (paddr==8 && mode==0 && !cpu_busy && pack_count==0 && pwdata[4:0]==0 && pwdata<=CAPACITY_BYTES-32) ||
 (paddr==8'h0c && mode!=1 && !busy && !manual_read && !verify_busy && !active &&
 init_sync[1] && pack_count<8 && cpu_addr<=CAPACITY_BYTES-32) ||
 (paddr==8'h10 && pwdata==1 && mode==0 && !cpu_busy && pack_count==0 && init_sync[1] && cpu_addr<=CAPACITY_BYTES-32) ||
 (paddr==8'h24 && pwdata<=7 && !cpu_busy && !active && (!pwdata[2] || (mode==0 && pack_count==0))) ||
 (paddr==8'h30 && mode==0 && !cpu_busy && pack_count==0 && pwdata!=0 &&
 pwdata==load_words && pwdata<=(CAPACITY_BYTES-4096)/4) ||
 (paddr==8'h60 && (pwdata==0 || (pwdata<=8064 && mode==2 && !cpu_busy && !active && bulk_level==0))) ||
 // Hardware CRC verify start: any 32-byte line at or after the 4 KiB descriptor area.
 (paddr==8'h74 && mode==0 && !cpu_busy && pwdata[4:0]==0 && pwdata[31:12]!=0);
assign pready=1'b1;
assign pslverr=access && (paddr[1:0]!=0 || (pwrite ? (!full_word || !valid_write) : !valid_read));
wire write_apb=access && pwrite && !pslverr;
// These writes have complete local acceptance rules. Keep unrelated address,
// CRC/count and bulk-arm validation out of DMA reset/audio/RAM enable paths.
wire stop_dma=access && pwrite && full_word && paddr==4 && pwdata==0;
wire bulk_start=write_apb && paddr==8'h60 && pwdata!=0;
wire bulk_cancel=stop_dma || (access && pwrite && full_word && paddr==8'h60 && pwdata==0);
wire is_ddr=data_addr>=32'h80000000 && data_addr<32'h80000000+CAPACITY_BYTES;
wire is_audio=data_addr==32'h60000110;
wire is_sd=data_addr==32'h60000050;
wire sd_read_valid=bulk_mode ? bulk_valid : sd_valid;
wire sd_read_error=bulk_mode ? (bulk_fault || (bulk_filled && bulk_level==0)) : sd_error;
wire bad=active && (data_size!=2 || data_addr[1:0]!=0 ||
 (data_write ? !(mode==1 ? is_audio : mode==2 && is_ddr && data_addr==load_next_addr) :
 !(is_ddr || (mode==2 && is_sd))) || (is_sd && sd_read_error));
wire hit=cache_valid && cache_addr=={data_addr[31:5],5'b0};
wire load_ready=init_sync[1] && !busy && !manual_read && !verify_busy && pack_count<8;
assign hresp=bad ? 2'b01 : 2'b00;
assign hready=!dma_enable || !active || (bad ? error_phase :
 (data_write ? (mode==1 ? audio_ready : load_ready) : (is_sd ? sd_read_valid : hit)));
wire [31:0] bulk_pcm=crc_cfg[1] ? {bulk_word[7:0],bulk_word[15:8],bulk_word[23:16],bulk_word[31:24]} : bulk_word;
assign hrdata=is_sd ? (bulk_mode ? bulk_pcm : sd_word) : cache>>(data_addr[4:2]*32);
assign audio_valid=mode==1 && !stop_dma && active && data_write && !bad;
assign audio_data=hwdata;
wire load_write=mode==2 && !stop_dma && active && data_write && !bad && hready;
wire cpu_word=access && pwrite && full_word && paddr==8'h0c && mode!=1 && !busy &&
 !manual_read && !verify_busy && !active && init_sync[1] && pack_count<8 && cpu_addr<=CAPACITY_BYTES-32;
wire [31:0] input_word=load_write ? hwdata : pwdata;
wire [31:0] next_verify_crc=crc_word(verify_crc,verify_data>>(verify_index*32));
wire legacy_psel,legacy_penable,legacy_ready,legacy_error;
wire [7:0] legacy_paddr;wire [31:0] legacy_data;wire host_bulk_mode;
assign sd_psel=host_bulk_mode ? bulk_psel : legacy_psel;
assign sd_penable=host_bulk_mode ? bulk_penable : legacy_penable;
assign sd_paddr=host_bulk_mode ? bulk_paddr : legacy_paddr;
generate if(ASYNC_SD) begin: fast_sd
 reg [1:0] bulk_mode_sync;
 always @(posedge sd_clk or negedge sd_resetn) begin
  if(!sd_resetn) bulk_mode_sync<=0;
  else bulk_mode_sync<={bulk_mode_sync[0],bulk_mode};
 end
 assign host_bulk_mode=bulk_mode_sync[1];
 apb_clock_bridge legacy_cdc(
  .sclk(pclk),.sresetn(presetn),.ssel(sd_state!=0),.sen(sd_state==2 || sd_state==4),
  .swrite(1'b0),.saddr((sd_state==1 || sd_state==2) ? 8'h54 : 8'h50),.swdata(32'b0),.sstrb(4'hf),
  .srdata(legacy_data),.sready(legacy_ready),.serr(legacy_error),
  .dclk(sd_clk),.dresetn(sd_resetn),.dsel(legacy_psel),.den(legacy_penable),.dwrite(),
  .daddr(legacy_paddr),.dwdata(),.dstrb(),.drdata(sd_prdata),.dready(sd_pready),.derr(sd_pslverr));
sd_rx_bulk_async u_sd_bulk(.clk(pclk),.resetn(presetn),.rx_clk(sd_clk),.rx_resetn(sd_resetn),.start(bulk_start),.cancel(bulk_cancel),.words(pwdata[13:0]),
 .busy(bulk_busy),.filled(bulk_filled),.fault(bulk_fault),.enabled(bulk_enabled),
 .level(bulk_level),.received(bulk_received),.consumed(bulk_consumed),
 .word_valid(bulk_valid),.word_data(bulk_word),.pop(bulk_mode && active && !data_write && is_sd && !bad && hready),
 .psel(bulk_psel),.penable(bulk_penable),.paddr(bulk_paddr),
 .prdata(sd_prdata),.pready(sd_pready),.pslverr(sd_pslverr));
end else begin: synchronous_test
 assign host_bulk_mode=bulk_mode;
 assign legacy_psel=sd_state!=0;
 assign legacy_penable=sd_state==2 || sd_state==4;
 assign legacy_paddr=(sd_state==1 || sd_state==2) ? 8'h54 : 8'h50;
 assign legacy_data=sd_prdata;assign legacy_ready=sd_pready;assign legacy_error=sd_pslverr;
sd_rx_bulk_buffer u_sd_bulk(.clk(pclk),.resetn(presetn),.start(bulk_start),.cancel(bulk_cancel),.words(pwdata[13:0]),
 .busy(bulk_busy),.filled(bulk_filled),.fault(bulk_fault),.enabled(bulk_enabled),
 .level(bulk_level),.received(bulk_received),.consumed(bulk_consumed),
 .word_valid(bulk_valid),.word_data(bulk_word),.pop(bulk_mode && active && !data_write && is_sd && !bad && hready),
 .psel(bulk_psel),.penable(bulk_penable),.paddr(bulk_paddr),
 .prdata(sd_prdata),.pready(sd_pready),.pslverr(sd_pslverr));
end endgenerate
always @* begin
 case(paddr)
 8'h00: prdata=32'h44445234;
 8'h04: prdata=mode;
 8'h08: prdata=cpu_addr;
 8'h14: prdata={20'b0,pack_count,3'b0,(pack_count!=0),dma_enable,lock_sync[1],cpu_busy,init_sync[1]};
 8'h18: prdata=write_bursts;
 8'h1c: prdata=error_code;
 8'h20: prdata=CAPACITY_BYTES;
 8'h24: prdata=crc_cfg;
 8'h28: prdata=~load_crc;
 8'h2c: prdata=load_words;
 8'h30: prdata=verify_target;
 8'h34: prdata=verify_words;
 8'h38: prdata=~verify_crc;
 8'h3c: prdata={29'b0,verify_match,(verify_state==4),verify_busy};
 8'h60: prdata={18'b0,bulk_received};
 8'h64: prdata={2'b0,bulk_level,12'b0,bulk_enabled,bulk_fault,bulk_filled,bulk_busy};
 8'h68: prdata={18'b0,bulk_received};
 8'h6c: prdata={18'b0,bulk_consumed};
 8'h70: prdata=8192;
 8'h74: prdata=verify_base;
 default: prdata=(paddr>=8'h40 && paddr<=8'h5c) ? (readback>>((paddr[4:2])*32)) : 0;
 endcase
end
always @(posedge pclk or negedge presetn) begin
 if(!presetn) begin
  init_sync<=0;lock_sync<=0;ack_sync<=0;mode<=0;
  request<=0;request_write<=0;request_addr<=0;request_data<=0;
  busy<=0;manual_read<=0;owner<=0;cpu_addr<=0;load_next_addr<=32'h80000000;pack_count<=0;
  pack<=0;readback<=0;cache<=0;cache_valid<=0;cache_addr<=0;
  write_bursts<=0;error_code<=0;active<=0;data_addr<=0;data_write<=0;data_size<=0;error_phase<=0;
  sd_state<=0;sd_valid<=0;sd_error<=0;sd_word<=0;
  bulk_mode<=0;
  crc_cfg<=0;load_crc<=32'hffffffff;load_words<=0;
  verify_state<=0;verify_crc<=32'hffffffff;verify_words<=0;verify_target<=0;verify_left<=0;
  verify_addr<=4096;verify_base<=4096;verify_data<=0;verify_index<=0;verify_match<=0;
 end else begin
  init_sync<={init_sync[0],init_done};lock_sync<={lock_sync[0],pll_lock};ack_sync<={ack_sync[0],acknowledge};
  if(bulk_start) bulk_mode<=1;
  else if(bulk_mode && !bulk_enabled && !bulk_busy && !bulk_fault) bulk_mode<=0;
  if(!dma_enable || stop_dma) begin active<=0;error_phase<=0;end
  else if(hready) begin
   active<=htrans[1];data_addr<=haddr;data_write<=hwrite;data_size<=hsize;error_phase<=0;sd_error<=0;
  end else if(bad) error_phase<=1;
  if(bad) error_code<=1;
  if(active && !data_write && is_sd && hready) sd_valid<=0;
  // Stop drains APB ACCESS already issued; never abandon a slave wait state.
  case(sd_state)
  0: begin
   if(mode!=2 || stop_dma || bulk_mode || bulk_start) begin sd_valid<=0;sd_error<=0;end
   else if(active && !data_write && is_sd && !bad && !sd_valid) sd_state<=1;
  end
  1: sd_state<=2;
  2: if(legacy_ready) begin
   if(legacy_error) begin sd_error<=1;sd_state<=0;end
   else if(mode!=2 || stop_dma) sd_state<=0;
   else if(legacy_data[1]) sd_state<=1;
   else sd_state<=3;
  end
  3: sd_state<=4;
  4: if(legacy_ready) begin
   sd_state<=0;
   if(legacy_error) sd_error<=1;
   else if(mode==2 && !stop_dma) begin
    sd_word<=crc_cfg[1] ? {legacy_data[7:0],legacy_data[15:8],legacy_data[23:16],legacy_data[31:24]} : legacy_data;
    sd_valid<=1;
   end
  end
  endcase
  if(busy && ack_sync[1]==request) begin
   busy<=0;
   case(owner)
   0: begin pack_count<=0;cpu_addr<=cpu_addr+32;write_bursts<=write_bursts+1;end
   1: begin readback<=response_data;cpu_addr<=cpu_addr+32;end
   2: begin cache<=response_data;cache_addr<=32'h80000000|{request_addr,2'b0};cache_valid<=dma_enable && !stop_dma;end
   3: if(verify_state==2 && !stop_dma) begin verify_data<=response_data;verify_index<=0;verify_state<=3;end
   endcase
  end
  if(!busy && init_sync[1]) begin
   if(pack_count==8 && mode!=1) begin
    request_data<=pack;request_addr<=cpu_addr>>2;request_write<=1;request<=~request;busy<=1;owner<=0;cache_valid<=0;
   end else if(manual_read && mode==0) begin
    request_addr<=cpu_addr>>2;request_write<=0;request<=~request;busy<=1;owner<=1;manual_read<=0;
   end else if(verify_state==1) begin
    request_addr<=verify_addr>>2;request_write<=0;request<=~request;busy<=1;owner<=3;verify_state<=2;
   end else if(dma_enable && active && !bad && !data_write && is_ddr && !hit) begin
    // Native addresses count 32-bit words; retain every byte-offset bit.
    request_addr<={{(31-ADDRESS_BITS){1'b0}},data_addr[ADDRESS_BITS-1:5],3'b0};request_write<=0;request<=~request;busy<=1;owner<=2;
   end
  end
  if(verify_state==3 && !stop_dma) begin
   verify_crc<=next_verify_crc;verify_words<=verify_words+1;verify_left<=verify_left-1;
   if(verify_left==1) begin verify_match<=next_verify_crc==load_crc;verify_state<=4;end
   else if(verify_index==7) begin verify_addr<=verify_addr+32;verify_state<=1;end
   else verify_index<=verify_index+1;
  end
  if(load_write || cpu_word) begin
   pack[pack_count*32+:32]<=input_word;pack_count<=pack_count+1;load_next_addr<=load_next_addr+4;cache_valid<=0;
   if(crc_cfg[0]) begin load_crc<=crc_word(load_crc,input_word);load_words<=load_words+1;end
  end
  if(write_apb) case(paddr)
  8'h04: begin
   mode<=pwdata[1:0];
   if(pwdata==0) begin cache_valid<=0;error_code<=0;verify_state<=0;manual_read<=0;if(!busy) pack_count<=0;end
  end
  8'h08: begin cpu_addr<=pwdata;load_next_addr<=32'h80000000+pwdata;cache_valid<=0;end
  8'h10: manual_read<=1;
  8'h24: begin
   crc_cfg<=pwdata[1:0];
   if(pwdata[2]) begin load_crc<=32'hffffffff;load_words<=0;verify_state<=0;verify_words<=0;verify_match<=0;end
  end
  8'h30: begin verify_target<=pwdata;verify_left<=pwdata;verify_words<=0;verify_crc<=32'hffffffff;verify_addr<=verify_base;verify_match<=0;verify_state<=1;end
  8'h74: verify_base<=pwdata;
  endcase
 end
end
endmodule
