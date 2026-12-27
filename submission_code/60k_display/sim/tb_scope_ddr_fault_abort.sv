`timescale 1ns/1ps
module tb_scope_ddr_fault_abort;
  reg clk=0; always #3.333 clk=~clk;
  reg reset=1, blank=1, frame_start=0, samp_we=0;
  reg calibration_ready=1, calibration_good=1;
  reg [15:0] samp_l=0, samp_r=0;
  wire [15:0] wav_l,wav_r,lis_new,lis_old;
  wire ready,error,req_valid,req_write; wire [27:0] req_addr;
  wire [127:0] req_wdata; wire [15:0] req_wmask;
  wire dbg_busy,frame_published;
  reg req_ready=0,rsp_valid=0; reg [127:0] rsp_data=0;
  reg busy=0,hold_write=0; integer hold_index=0,delay_count=0;
  reg [127:0] held_data=0; reg [15:0] held_mask=16'hffff;
  reg [127:0] mem[0:2699];
  integer i,b,plots=0,waited=0;

  scope_buffers #(.USE_DDR(1)) dut (
    .clk(clk),.reset(reset),.blank(blank),.frame_start(frame_start),
    .samp_we(samp_we),.samp_l(samp_l),.samp_r(samp_r),
    .wav_addr(10'd0),.wav_l(wav_l),.wav_r(wav_r),
    .lis_addr(13'd0),.lis_new(lis_new),.lis_old(lis_old),
    .lis_scan_valid(1'b0),.lis_scan_row_start(1'b0),
    .lis_scan_row(9'd0),.lis_scan_col(5'd0),
    .ddr_calibration_ready(calibration_ready),.ddr_calibration_good(calibration_good),
    .ddr_bitmap_ready(ready),.ddr_bitmap_error(error),
    .ddr_req_valid(req_valid),.ddr_req_ready(req_ready),.ddr_req_write(req_write),
    .ddr_req_addr(req_addr),.ddr_req_wdata(req_wdata),.ddr_req_wmask(req_wmask),
    .ddr_rsp_valid(rsp_valid),.ddr_rsp_data(rsp_data),
    .dbg_busy(dbg_busy)
  );
  assign frame_published = dut.ddr_frame_published;

  always @(posedge clk) begin
    req_ready<=!busy;
    rsp_valid<=0;
    if(req_valid && req_ready) begin
      busy<=1; hold_write<=req_write; hold_index<=req_addr/8;
      held_data<=req_wdata; held_mask<=req_wmask; delay_count<=2;
    end else if(busy) begin
      if(delay_count!=0) delay_count<=delay_count-1;
      else begin
        if(hold_write)
          for(b=0;b<16;b=b+1)
            if(!held_mask[b]) mem[hold_index][b*8 +: 8]<=held_data[b*8 +: 8];
        rsp_data<=mem[hold_index]; rsp_valid<=1; busy<=0;
      end
    end
    if(dut.ddr_plot_done) plots<=plots+1;
  end

  task push_sample;
    begin
      @(negedge clk); samp_we=1; samp_l=16'sd8192; samp_r=16'sd4096;
      @(negedge clk); samp_we=0; repeat(3) @(negedge clk);
    end
  endtask

  initial begin
    for(i=0;i<2700;i=i+1) mem[i]=0;
    repeat(4) @(negedge clk); reset=0;
    repeat(2048) push_sample();
    @(negedge clk); frame_start=1;
    @(negedge clk); frame_start=0;
    wait(dut.ddr_point_phase && plots>=3);
    @(negedge clk); calibration_ready=0;
    while(dut.fst!=dut.S_DONE && waited<100) begin
      @(negedge clk); waited=waited+1;
    end
    repeat(3) @(negedge clk);
    if(dut.fst!=dut.S_DONE) $fatal(1,"DDR loss did not release shared scope FSM");
    if(!error || dut.ddr_frame_done_pending || frame_published)
      $fatal(1,"partial Lissajous plane was not aborted error=%b pending=%b published=%b",
             error,dut.ddr_frame_done_pending,frame_published);
    if(plots<3) $fatal(1,"fault injection occurred before partial plotting");
    $display("PASS DDR fault abort retained unpublished plane after plots=%0d",plots);
    $finish;
  end
  initial begin #5000000; $fatal(1,"timeout"); end
endmodule
