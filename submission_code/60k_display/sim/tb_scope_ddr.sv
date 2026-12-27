`timescale 1ns/1ps
module tb_scope_ddr;
  reg clk=0; always #3.333 clk=~clk;
  reg reset=1, blank=1, frame_start=0, samp_we=0;
  reg [15:0] samp_l=0, samp_r=0;
  reg [9:0] wav_addr=0; reg [12:0] lis_addr=0;
  wire [15:0] wav_l,wav_r,lis_new,lis_old;
  wire ddr_ready,ddr_error,req_valid,req_write; reg req_ready=0;
  wire [27:0] req_addr; wire [127:0] req_wdata; wire [15:0] req_wmask;
  reg rsp_valid=0; reg [127:0] rsp_data=0;
  wire dbg_busy;
  scope_buffers #(.USE_DDR(1)) dut (
    .clk(clk),.reset(reset),.blank(blank),.frame_start(frame_start),
    .samp_we(samp_we),.samp_l(samp_l),.samp_r(samp_r),
    .wav_addr(wav_addr),.wav_l(wav_l),.wav_r(wav_r),
    .lis_addr(lis_addr),.lis_new(lis_new),.lis_old(lis_old),
    .lis_scan_valid(1'b0),.lis_scan_row_start(1'b0),
    .lis_scan_row(9'd0),.lis_scan_col(5'd0),
    .ddr_calibration_ready(1'b1),.ddr_calibration_good(1'b1),
    .ddr_bitmap_ready(ddr_ready),.ddr_bitmap_error(ddr_error),
    .ddr_req_valid(req_valid),.ddr_req_ready(req_ready),.ddr_req_write(req_write),
    .ddr_req_addr(req_addr),.ddr_req_wdata(req_wdata),.ddr_req_wmask(req_wmask),
    .ddr_rsp_valid(rsp_valid),.ddr_rsp_data(rsp_data),.dbg_busy(dbg_busy)
  );

  reg [127:0] mem[0:2699];
  reg busy=0, hold_write=0; integer hold_index=0, wait_count=0;
  reg [127:0] hold_data=0; reg [15:0] hold_mask=16'hffff;
  integer accepted=0, completed=0, byte_no;
  integer cycles=0, frame_cycle=0, env_cycles=0, plot_completions=0;
  integer i, j, ones=0;
  reg env_done=0;
  reg [15:0] env_l_ref[0:639], env_r_ref[0:639];
  real tau;
  reg signed [15:0] vl,vr;

  always @(posedge clk) begin
    cycles <= cycles+1;
    req_ready <= !busy;
    rsp_valid <= 0;
    if (req_valid && req_ready) begin
      if (req_addr[2:0] != 0) $fatal(1,"unaligned request address %0d",req_addr);
      if (req_write && req_wmask != 16'h0000)
        $fatal(1,"Gowin write mask must be zero for full writes: %h",req_wmask);
      busy <= 1; hold_write <= req_write; hold_index <= req_addr/8;
      hold_data <= req_wdata; hold_mask <= req_wmask;
      // Model 20 pixel clocks of CDC/controller latency and a 260 ns refresh
      // pause (39 pixel clocks) once every 64 accepted commands.
      wait_count <= 20 + (((accepted & 63)==63) ? 39 : 0);
      accepted <= accepted+1;
    end else if (busy) begin
      if (wait_count != 0) wait_count <= wait_count-1;
      else begin
        if (hold_write) begin
          for (byte_no=0;byte_no<16;byte_no=byte_no+1)
            if (!hold_mask[byte_no]) mem[hold_index][byte_no*8 +: 8] <= hold_data[byte_no*8 +: 8];
        end
        rsp_data <= mem[hold_index]; rsp_valid <= 1;
        busy <= 0; completed <= completed+1;
      end
    end
    if (dut.ddr_plot_done) plot_completions <= plot_completions+1;
    if (!env_done && dut.fst == dut.S_PT_RD) begin
      env_done <= 1;
      env_cycles <= cycles-frame_cycle;
      for (j=0;j<640;j=j+1) begin
        env_l_ref[j] <= dut.env_l[j];
        env_r_ref[j] <= dut.env_r[j];
      end
    end
  end

  task push_sample(input signed [15:0] l,input signed [15:0] r);
    begin
      @(negedge clk); samp_l=l; samp_r=r; samp_we=1;
      @(negedge clk); samp_we=0; repeat(3) @(negedge clk);
    end
  endtask

  initial begin
    for(i=0;i<2700;i=i+1) mem[i]=0;
    repeat(4) @(negedge clk); reset=0;
    for(i=0;i<2048;i=i+1) begin
      tau=6.283185307179586*i/100.0;
      vl=$rtoi(12000.0*$sin(tau*440.0/44100.0*100.0));
      vr=$rtoi(12000.0*$sin(tau*659.255/44100.0*100.0));
      push_sample(vl,vr);
    end
    @(negedge clk); frame_cycle=cycles; frame_start=1;
    @(negedge clk); frame_start=0;
    wait(env_done);
    if (env_cycles > 99000) $fatal(1,"envelope missed blank budget: %0d",env_cycles);
    @(negedge clk); blank=0;
    wait(dut.ddr_frame_done_pending);
    repeat(2) @(negedge clk);
    if (plot_completions != 1920)
      $fatal(1,"expected 1920 committed interpolation points, got %0d",plot_completions);
    if (!dbg_busy) $fatal(1,"DDR build crossing blank was not reported");
    for(i=0;i<640;i=i+1) begin
      if (dut.env_l[i] !== env_l_ref[i] || dut.env_r[i] !== env_r_ref[i])
        $fatal(1,"active envelope changed during DDR point pass at %0d",i);
    end
    for(i=1800;i<2700;i=i+1) ones=ones+$countones(mem[i]);
    if (ones == 0) $fatal(1,"DDR work plane has no plotted pixels");
    if (ddr_error || !ddr_ready) $fatal(1,"unexpected DDR status ready=%b error=%b",ddr_ready,ddr_error);
    $display("PASS scope DDR envelope=%0d cycles, plots=%0d, requests=%0d, bitmap bits=%0d",
             env_cycles,plot_completions,accepted,ones);
    $finish;
  end
  initial begin #50000000; $fatal(1,"timeout"); end
endmodule
