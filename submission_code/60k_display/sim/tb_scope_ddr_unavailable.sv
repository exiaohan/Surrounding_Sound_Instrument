`timescale 1ns/1ps
module tb_scope_ddr_unavailable;
  reg clk=0; always #3.333 clk=~clk;
  reg reset=1, blank=1, frame_start=0, samp_we=0;
  reg [15:0] samp_l=0, samp_r=0;
  wire [15:0] wav_l,wav_r,lis_new,lis_old;
  wire req_valid,req_write,ddr_error,ddr_ready;
  wire [27:0] req_addr; wire [127:0] req_wdata; wire [15:0] req_wmask;
  wire dbg_busy;
  integer i, env_writes=0, waited=0;

  scope_buffers #(.USE_DDR(1)) dut (
    .clk(clk),.reset(reset),.blank(blank),.frame_start(frame_start),
    .samp_we(samp_we),.samp_l(samp_l),.samp_r(samp_r),
    .wav_addr(10'd0),.wav_l(wav_l),.wav_r(wav_r),
    .lis_addr(13'd0),.lis_new(lis_new),.lis_old(lis_old),
    .lis_scan_valid(1'b0),.lis_scan_row_start(1'b0),
    .lis_scan_row(9'd0),.lis_scan_col(5'd0),
    .ddr_calibration_ready(1'b0),.ddr_calibration_good(1'b0),
    .ddr_bitmap_ready(ddr_ready),.ddr_bitmap_error(ddr_error),
    .ddr_req_valid(req_valid),.ddr_req_ready(1'b0),.ddr_req_write(req_write),
    .ddr_req_addr(req_addr),.ddr_req_wdata(req_wdata),.ddr_req_wmask(req_wmask),
    .ddr_rsp_valid(1'b0),.ddr_rsp_data(128'd0),.dbg_busy(dbg_busy)
  );

  always @(posedge clk) begin
    if (!reset && dut.env_we && dut.fsm_wr) env_writes <= env_writes+1;
  end

  task push(input [15:0] l,input [15:0] r);
    begin
      @(negedge clk); samp_l=l; samp_r=r; samp_we=1;
      @(negedge clk); samp_we=0; repeat(3) @(negedge clk);
    end
  endtask

  initial begin
    repeat(4) @(negedge clk); reset=0;
    for(i=0;i<2048;i=i+1) begin
      if(i[0]) push(16'd20000,16'hb1e0);
      else     push(16'hb1e0,16'd20000);
    end
    @(negedge clk); frame_start=1;
    @(negedge clk); frame_start=0;
    while(dut.fst!=dut.S_DONE && waited<30000) begin
      @(negedge clk); waited=waited+1;
    end
    if(dut.fst!=dut.S_DONE) $fatal(1,"wave envelope FSM stalled without DDR");
    if(env_writes!=640) $fatal(1,"expected 640 envelope writes, got %0d",env_writes);
    if(dut.env_l[0]===16'd0 || dut.env_l[1]===16'd0)
      $fatal(1,"wave envelope was not populated");
    if(req_valid) $fatal(1,"unavailable DDR issued a request");
    if(ddr_ready || ddr_error) $fatal(1,"unexpected DDR status ready=%b error=%b",ddr_ready,ddr_error);
    $display("PASS unavailable DDR still updates waveform columns=%0d cycles=%0d",env_writes,waited);
    $finish;
  end
  initial begin #200000000; $fatal(1,"timeout"); end
endmodule
