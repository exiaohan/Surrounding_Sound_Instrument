`timescale 1ns/1ps
module tb_lissajous_ddr_access;
  reg clk=0; always #5 clk=~clk;
  reg reset=1, cal_ready=0, cal_good=0;
  reg begin_frame=0, frame_complete=0; wire begin_ready;
  reg plot_valid=0; wire plot_ready, plot_done, clear_done;
  reg [12:0] plot_addr=0; reg [3:0] plot_bit=0;
  reg scan_valid=0, scan_row_start=0; reg [12:0] scan_addr=0;
  reg [8:0] scan_row=0; reg [4:0] scan_col=0;
  wire [15:0] scan_new, scan_old; wire scan_ready, scan_miss;
  wire frame_published, error; wire [27:0] plane_new_base, plane_old_base;
  wire req_valid, req_write; reg req_ready=0;
  wire [27:0] req_addr; wire [127:0] req_wdata; wire [15:0] req_wmask;
  reg rsp_valid=0; reg [127:0] rsp_data=0;
  reg drop_rsp=0;
  reg block_ready=0;

  lissajous_ddr_access #(.TIMEOUT_CYCLES(50)) dut(.*,
    .calibration_ready(cal_ready), .calibration_good(cal_good),
    .begin_frame(begin_frame), .frame_complete(frame_complete),
    .plot_valid(plot_valid), .plot_ready(plot_ready), .plot_done(plot_done),
    .clear_done(clear_done), .plot_addr(plot_addr), .plot_bit(plot_bit),
    .scan_valid(scan_valid), .scan_addr(scan_addr),
    .scan_row_start(scan_row_start), .scan_row(scan_row), .scan_col(scan_col),
    .scan_new(scan_new), .scan_old(scan_old), .scan_ready(scan_ready), .scan_miss(scan_miss),
    .frame_published(frame_published), .error(error),
    .plane_new_base(plane_new_base), .plane_old_base(plane_old_base),
    .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
    .req_addr(req_addr), .req_wdata(req_wdata), .req_wmask(req_wmask),
    .rsp_valid(rsp_valid), .rsp_data(rsp_data));

  reg [127:0] mem[0:2699];
  reg bus_busy=0; integer delay_ctr=0; reg hold_write=0; integer hold_index=0;
  reg [127:0] hold_data=0; reg [15:0] hold_mask=16'hffff;
  integer accepted=0, completed=0, accepted_snapshot=0, i, by;
  always @(posedge clk) begin
    if (reset) begin
      req_ready <= 0; rsp_valid <= 0; bus_busy <= 0; delay_ctr <= 0;
    end else begin
      req_ready <= !bus_busy && !block_ready && cal_ready && cal_good;
      rsp_valid <= 0;
      if (req_valid && req_ready && req_addr[2:0] != 3'b000)
        $fatal(1,"unaligned native x16 burst address %0d",req_addr);
      if (req_valid && req_ready && req_write && req_wmask != 16'h0000)
        $fatal(1,"full DDR write must use active-low mask 0000, got %h",req_wmask);
      if (req_valid && req_ready) begin
        bus_busy <= 1; delay_ctr <= 2 + (accepted % 5);
        hold_write <= req_write; hold_index <= req_addr/8;
        hold_data <= req_wdata; hold_mask <= req_wmask; accepted <= accepted+1;
      end else if (bus_busy) begin
        if (delay_ctr != 0) delay_ctr <= delay_ctr-1;
        else begin
          if (!drop_rsp) begin
            if (hold_write) begin
              for (by=0;by<16;by=by+1)
                if (!hold_mask[by]) mem[hold_index][by*8 +: 8] <= hold_data[by*8 +: 8];
            end
            rsp_data <= mem[hold_index]; rsp_valid <= 1;
            bus_busy <= 0; completed <= completed+1;
          end
        end
      end
    end
  end

  task pulse_begin;
    begin @(negedge clk); begin_frame=1; @(negedge clk); begin_frame=0; end
  endtask
  task plot_one(input [12:0] a, input [3:0] b);
    begin
      @(negedge clk); plot_addr=a; plot_bit=b; plot_valid=1;
      while (!plot_ready) @(negedge clk);
      @(negedge clk); plot_valid=0;
      while (!plot_done) @(negedge clk);
    end
  endtask
  task check_col(input [4:0] col, input [15:0] expected_new, input [15:0] expected_old);
    begin
      @(negedge clk); scan_col=col; scan_valid=1;
      @(posedge clk); #1;
      if (!scan_ready || scan_new !== expected_new || scan_old !== expected_old)
        $fatal(1,"row=%0d col=%0d got new=%h old=%h ready=%b expected=%h",
               scan_row,col,scan_new,scan_old,scan_ready,expected_new);
      @(negedge clk); scan_valid=0;
    end
  endtask

  task prefetch_and_check_row(input [8:0] row_id);
    integer c;
    reg [15:0] expected;
    begin
      @(negedge clk); scan_row=row_id; scan_row_start=1;
      @(negedge clk); scan_row_start=0;
      repeat(100) @(negedge clk);
      for (c=0;c<20;c=c+1) begin
        expected = 16'h4000 | (row_id << 5) | c;
        check_col(c[4:0], expected, 16'd0);
      end
    end
  endtask

  initial begin
    for (i=0;i<2700;i=i+1) mem[i]=0;
    repeat(5) @(negedge clk); reset=0;
    // Uninitialized cache storage must remain unobservable before a published
    // display plane and completed row prefetch exist.
    @(negedge clk); scan_valid=1;
    @(posedge clk); #1;
    if (scan_ready || scan_new !== 16'd0 || scan_old !== 16'd0)
      $fatal(1,"startup exposed uninitialized cache data");
    @(negedge clk); scan_valid=0;
    // Uncalibrated operation must not issue traffic or claim a ready bitmap.
    pulse_begin(); repeat(10) @(negedge clk);
    if (req_valid || dut.clear_active) $fatal(1,"traffic before calibration");
    cal_ready=1; cal_good=1;
    // Calibration can disappear while a request is asserted but not yet
    // accepted. Withdraw it and leave the FSM in a diagnosed idle state.
    block_ready=1;
    pulse_begin();
    wait(req_valid); @(negedge clk); cal_good=0;
    repeat(3) @(negedge clk);
    if (req_valid || !error || dut.state != dut.ST_IDLE || dut.clear_active)
      $fatal(1,"unaccepted calibration-loss request left a stuck FSM");
    cal_good=1; block_ready=0;
    @(negedge clk); reset=1; repeat(3) @(negedge clk); reset=0;
    repeat(3) @(negedge clk);
    pulse_begin();
    wait(clear_done); @(negedge clk);
    plot_one(13'd1,4'd3);
    plot_one(13'd1,4'd5);
    plot_one(13'd20,4'd7);
    plot_one(13'd39,4'd2);
    @(negedge clk); frame_complete=1; @(negedge clk); frame_complete=0;
    wait(frame_published); @(negedge clk);
    if (plane_new_base != 28'd14400) $fatal(1,"published base mismatch %0d",plane_new_base);
    @(negedge clk); scan_row=0; scan_row_start=1; @(negedge clk); scan_row_start=0;
    repeat(100) @(negedge clk);
    for (i=0;i<20;i=i+1) check_col(i[4:0],(i==1) ? 16'h0028 : 16'h0000,16'h0000);
    @(negedge clk); scan_row=1; scan_row_start=1; @(negedge clk); scan_row_start=0;
    repeat(100) @(negedge clk);
    for (i=0;i<20;i=i+1)
      check_col(i[4:0],(i==0) ? 16'h0080 : (i==19) ? 16'h0004 : 16'h0000,16'h0000);
    // Exercise all row-base offsets (row*20 mod 8) with unique data. This
    // checks that three aligned DDR bursts are rebased into visible columns
    // without shifting pixels at row/32-pixel column boundaries.
    for (i=2;i<8;i=i+1) begin
      for (by=0;by<20;by=by+1)
        mem[(14400 + i*20 + by)/8][((i*20 + by)%8)*16 +: 16]
          <= 16'h4000 | (i << 5) | by;
    end
    for (i=2;i<8;i=i+1) prefetch_and_check_row(i[8:0]);
    if (error) $fatal(1,"unexpected controller error");
    if (scan_miss) $fatal(1,"unexpected visible scan cache miss");
    // Publish a second work plane. The previous complete plane must now be
    // available as old while the new plane is scanned independently.
    pulse_begin(); wait(clear_done); @(negedge clk);
    plot_one(13'd2,4'd1);
    @(negedge clk); frame_complete=1; @(negedge clk); frame_complete=0;
    wait(frame_published); @(negedge clk);
    if (plane_new_base != 28'd7200 || plane_old_base != 28'd14400)
      $fatal(1,"three-plane rotation mismatch new=%0d old=%0d",plane_new_base,plane_old_base);
    @(negedge clk); scan_row=0; scan_row_start=1; @(negedge clk); scan_row_start=0;
    repeat(100) @(negedge clk);
    for (i=0;i<20;i=i+1)
      check_col(i[4:0],(i==2) ? 16'h0002 : 16'h0000,(i==1) ? 16'h0028 : 16'h0000);
    drop_rsp=1;
    pulse_begin();
    wait(error);
    if (plane_new_base != 28'd7200 || frame_published)
      $fatal(1,"timeout changed published plane");
    drop_rsp=0;
    repeat(6) @(negedge clk);
    if (req_valid) $fatal(1,"late response created a new request");
    @(negedge clk); reset=1; repeat(3) @(negedge clk); reset=0;
    pulse_begin(); wait(clear_done); @(negedge clk);
    if (error) $fatal(1,"global reset did not restore DDR access");
    pulse_begin();
    wait(dut.pending_active);
    drop_rsp=1;
    @(negedge clk); cal_good=0;
    wait(error);
    if (req_valid || frame_published)
      $fatal(1,"calibration loss did not stop the incomplete transaction");
    // The controller and engine recover together through the global reset.
    cal_good=1; drop_rsp=0;
    @(negedge clk); reset=1; repeat(3) @(negedge clk); reset=0;
    pulse_begin(); wait(clear_done); @(negedge clk);
    if (error) $fatal(1,"calibration-loss reset recovery failed");
    plot_one(13'd3,4'd4);
    @(negedge clk); frame_complete=1; @(negedge clk); frame_complete=0;
    wait(frame_published); @(negedge clk);
    if (!dut.display_valid) $fatal(1,"setup failed to publish a plane before idle-loss test");
    accepted_snapshot=accepted;
    cal_ready=0; repeat(3) @(negedge clk);
    if (!error || dut.display_valid || dut.old_valid || begin_ready)
      $fatal(1,"idle calibration loss kept potentially overwritten plane valid");
    cal_ready=1; repeat(3) @(negedge clk);
    @(negedge clk); scan_row=0; scan_row_start=1; @(negedge clk); scan_row_start=0;
    scan_valid=1; repeat(2) @(negedge clk); scan_valid=0;
    repeat(18) @(negedge clk);
    if (accepted != accepted_snapshot || scan_ready || begin_ready || scan_new!=0 || scan_old!=0)
      $fatal(1,"idle calibration recovery rescanned invalid plane or resumed without reset");
    // A system reset invalidates display roles without clearing cache payload;
    // a scan attempt immediately after reset must still fail closed.
    @(negedge clk); reset=1; repeat(3) @(negedge clk); reset=0;
    @(negedge clk); scan_valid=1;
    @(posedge clk); #1;
    if (scan_ready || scan_new !== 16'd0 || scan_old !== 16'd0)
      $fatal(1,"reset exposed stale cache data");
    @(negedge clk); scan_valid=0;
    $display("PASS accepted=%0d completed=%0d new=%h old=%h",accepted,completed,scan_new,scan_old);
    $finish;
  end
  initial begin #2000000; $fatal(1,"timeout"); end
endmodule
