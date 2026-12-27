`timescale 1ns/1ps
module tb_scope_ddr_age;
  reg clk=0; always #3.333 clk=~clk;
  reg reset=1, blank=1, frame_start=0, samp_we=0;
  reg [15:0] samp_l=0, samp_r=0;
  wire [15:0] wav_l,wav_r,lis_new,lis_old;
  wire ready,error,req_valid,req_write; wire [27:0] req_addr;
  wire [127:0] req_wdata; wire [15:0] req_wmask; wire dbg_busy;
  reg req_ready=0, rsp_valid=0; reg [127:0] rsp_data=0;

  scope_buffers #(.USE_DDR(1)) dut (
    .clk(clk),.reset(reset),.blank(blank),.frame_start(frame_start),
    .samp_we(samp_we),.samp_l(samp_l),.samp_r(samp_r),
    .wav_addr(10'd0),.wav_l(wav_l),.wav_r(wav_r),
    .lis_addr(13'd0),.lis_new(lis_new),.lis_old(lis_old),
    .lis_scan_valid(1'b0),.lis_scan_row_start(1'b0),
    .lis_scan_row(9'd0),.lis_scan_col(5'd0),
    .ddr_calibration_ready(1'b1),.ddr_calibration_good(1'b1),
    .ddr_bitmap_ready(ready),.ddr_bitmap_error(error),
    .ddr_req_valid(req_valid),.ddr_req_ready(req_ready),.ddr_req_write(req_write),
    .ddr_req_addr(req_addr),.ddr_req_wdata(req_wdata),.ddr_req_wmask(req_wmask),
    .ddr_rsp_valid(rsp_valid),.ddr_rsp_data(rsp_data),.dbg_busy(dbg_busy)
  );

  reg [127:0] mem[0:2699];
  reg busy=0, hold_write=0; integer hold_index=0, delay_count=0;
  reg [127:0] hold_data=0; reg [15:0] hold_mask=16'hffff;
  integer i, b;
  always @(posedge clk) begin
    req_ready <= !busy;
    rsp_valid <= 0;
    if (req_valid && req_ready) begin
      busy <= 1; hold_write <= req_write; hold_index <= req_addr/8;
      hold_data <= req_wdata; hold_mask <= req_wmask; delay_count <= 2;
    end else if (busy) begin
      if (delay_count != 0) delay_count <= delay_count-1;
      else begin
        if (hold_write)
          for (b=0;b<16;b=b+1)
            if (!hold_mask[b]) mem[hold_index][b*8 +: 8] <= hold_data[b*8 +: 8];
        rsp_data <= mem[hold_index]; rsp_valid <= 1; busy <= 0;
      end
    end
  end

  task push_sample;
    begin
      @(negedge clk); samp_we=1; samp_l=16'sd8192; samp_r=16'sd4096;
      @(negedge clk); samp_we=0;
      repeat(3) @(negedge clk);
    end
  endtask

  initial begin
    for(i=0;i<2700;i=i+1) mem[i]=0;
    repeat(4) @(negedge clk); reset=0;
    // Seed a non-silent waveform so the real 640-point path is exercised.
    repeat(2048) push_sample();
    @(negedge clk); frame_start=1;
    @(negedge clk); frame_start=0;
    wait(dut.fst == dut.S_PT_RD);
    if (dut.sample_age != 0) $fatal(1,"sample age did not reset at snapshot");
    @(negedge clk); blank=0;
    // Fast sample capture makes the ring-wrap guard practical to simulate;
    // the DDR backend still runs its actual clear and RMW point transactions.
    while (!dut.ddr_sample_age_error) push_sample();
    repeat(5) @(negedge clk);
    if (dut.sample_age > 11'd1407)
      $fatal(1,"age guard allowed ring to approach overwrite: %0d",dut.sample_age);
    if (dut.ddr_frame_done_pending)
      $fatal(1,"stale-snapshot work plane was marked complete");
    if (!error || !ready || dut.ddr_frame_published)
      $fatal(1,"age abort did not report error while retaining DDR service");
    $display("PASS sample-age abort at %0d captures, completed plots=%0d",
             dut.sample_age,dut.pcol);
    $finish;
  end
  initial begin #5000000; $fatal(1,"timeout"); end
endmodule
