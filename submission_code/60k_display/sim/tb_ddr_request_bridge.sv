`timescale 1ns/1ps
module tb_ddr_request_bridge;
  reg pixel_clk=0, mem_clk=0, arst_n=0, calibration_ready=0;
  always #3.333 pixel_clk=~pixel_clk;
  always #5 mem_clk=~mem_clk;
  reg req_valid=0, req_write=0;
  wire req_ready;
  reg [27:0] req_addr=0;
  reg [127:0] req_wdata=0;
  reg [15:0] req_wmask=0;
  wire rsp_valid; wire [127:0] rsp_data; wire fault,pixel_calibrated,mem_fault_out;
  reg cmd_ready=0,wr_data_rdy=0;
  wire cmd_en; wire [2:0] cmd; wire [27:0] addr;
  wire wr_data_en,wr_data_end; wire [127:0] wr_data; wire [15:0] wr_data_mask;
  reg [127:0] rd_data=0; reg rd_data_valid=0,rd_data_end=0;
  ddr_request_bridge #(.TIMEOUT_BITS(5)) dut(.*);
  integer cmd_count=0, data_count=0, rsp_count=0, read_count=0;
  reg [31:0] lfsr=32'h9031a55a;
  reg stall_mode=0;
  reg wr_cmd_accepted=0;
  reg cmd_was_stalled=0, data_was_stalled=0;
  reg [27:0] held_addr;
  reg [2:0] held_cmd;
  reg [127:0] held_wdata;
  reg [15:0] held_wmask;
  integer cmd_stall_cycles=0, data_stall_cycles=0;
  always @(posedge mem_clk) begin
    lfsr <= {lfsr[30:0],lfsr[31]^lfsr[21]^lfsr[1]^lfsr[0]};
    if (!arst_n) wr_cmd_accepted <= 1'b0;
    else if (wr_data_en && wr_data_rdy) wr_cmd_accepted <= 1'b0;
    else if (cmd_en && cmd_ready && cmd==3'b000) wr_cmd_accepted <= 1'b1;
    if (wr_data_en && !wr_cmd_accepted)
      $fatal(1,"write data enabled before controller accepted write command");
    if (arst_n && calibration_ready && !fault && !dut.mem_fault && cmd_was_stalled && (!cmd_en || addr!==held_addr || cmd!==held_cmd))
      $fatal(1,"command changed stalled: was=%b/%h now=%b/%h ready=%b fault=%b state=%0d",held_cmd,held_addr,cmd_en,addr,cmd_ready,fault,dut.state);
    if (arst_n && calibration_ready && !fault && !dut.mem_fault && data_was_stalled && (!wr_data_en || wr_data!==held_wdata || wr_data_mask!==held_wmask))
      $fatal(1,"write data valid/bundle changed while stalled");
    cmd_was_stalled <= cmd_en && !cmd_ready;
    data_was_stalled <= wr_data_en && !wr_data_rdy;
    if (cmd_en && !cmd_ready) cmd_stall_cycles<=cmd_stall_cycles+1;
    if (wr_data_en && !wr_data_rdy) data_stall_cycles<=data_stall_cycles+1;
    if (cmd_en && !cmd_ready) begin held_addr<=addr; held_cmd<=cmd; end
    if (wr_data_en && !wr_data_rdy) begin held_wdata<=wr_data; held_wmask<=wr_data_mask; end
    if (wr_data_en && wr_data_rdy) begin
      data_count<=data_count+1;
      if (!wr_data_end) $fatal(1,"write end missing");
      if (wr_data!==128'hdeadbeef01234567_89abcdef76543210 || wr_data_mask!==16'hff0f)
        $fatal(1,"write bundled bus data/mask mismatch");
    end
    if (cmd_en && cmd_ready) begin
      cmd_count<=cmd_count+1;
      if (cmd_count==0 && (cmd!==3'b000 || addr!==28'h100)) $fatal(1,"write command/address mismatch");
      if (cmd_count==1 && (cmd!==3'b001 || addr!==28'h108)) $fatal(1,"read command/address mismatch");
      if (cmd_count==2 && (cmd!==3'b001 || addr!==28'h110)) $fatal(1,"second read command/address mismatch");
      if (cmd==3'b001) begin
        read_count<=read_count+1;
        fork
          begin repeat (5) @(posedge mem_clk);
            @(negedge mem_clk); rd_data=128'h0123456789abcdef_fedcba9876543210; rd_data_end=1; rd_data_valid=1;
            @(negedge mem_clk); rd_data_valid=0; rd_data_end=0;
          end
        join_none
      end
    end
    if (rsp_valid) rsp_count<=rsp_count+1;
  end
  task automatic reset_dut;
    begin @(negedge pixel_clk); arst_n=0; calibration_ready=0; req_valid=0;
      repeat(5) @(posedge mem_clk); @(negedge mem_clk); arst_n=1;
      repeat(6) @(posedge mem_clk);
    end
  endtask
  task automatic submit(input bit wr,input [27:0] a,input [127:0] d,input [15:0] m);
    begin @(negedge pixel_clk); req_write=wr;req_addr=a;req_wdata=d;req_wmask=m;req_valid=1;
      do @(posedge pixel_clk); while(!req_ready);
      @(negedge pixel_clk); req_valid=0;
    end
  endtask
  task automatic wait_rsp(input integer limit);
    integer n; begin n=0; while(rsp_valid) @(posedge pixel_clk); while(!rsp_valid && n<limit) begin @(posedge pixel_clk); n=n+1; end
      if(!rsp_valid) $fatal(1,"response timeout");
    end
  endtask
  initial begin
    reset_dut();
    if(req_ready || pixel_calibrated) $fatal(1,"request accepted before calibration");
    @(negedge pixel_clk); req_valid=1; req_write=0; req_addr=28'h80;
    repeat(6) @(posedge pixel_clk);
    if(req_ready || cmd_en || wr_data_en) $fatal(1,"uncalibrated request was not gated");
    @(negedge pixel_clk); req_valid=0;
    // Independent pseudorandom backpressure on command and write data channels.
    @(negedge mem_clk); calibration_ready=1; wait(pixel_calibrated);
    fork
      begin submit(1,28'h100,128'hdeadbeef01234567_89abcdef76543210,16'hff0f); end
      begin wait_rsp(300); if(rsp_data!==0) $fatal(1,"write response payload"); end
    join
    if(data_count!=1 || cmd_count!=1) $fatal(1,"write counts data=%0d cmd=%0d",data_count,cmd_count);
    fork
      begin submit(0,28'h108,0,0); end
      begin wait_rsp(300); if(rsp_data!==128'h0123456789abcdef_fedcba9876543210) begin $fatal(1,"read bundled bus mismatch"); end end
    join
    if(read_count!=1 || rsp_count!=2) $fatal(1,"read/response counts");
    fork
      begin submit(0,28'h110,0,0); end
      begin wait_rsp(300); if(rsp_data!==128'h0123456789abcdef_fedcba9876543210) $fatal(1,"second read bundled bus mismatch"); end
    join
    if(read_count!=2 || rsp_count!=3 || cmd_count!=3) $fatal(1,"successive requests lost or duplicated");

    // Reset during a command held under backpressure; the interrupted request must not leak.
    stall_mode=1;
    fork begin submit(0,28'h200,0,0); end join
    repeat(8) @(posedge mem_clk);
    reset_dut(); repeat(8) @(posedge mem_clk);
    if(rsp_valid || fault || cmd_en || wr_data_en) $fatal(1,"reset did not clear interrupted operation");
    stall_mode=0; @(negedge mem_clk); calibration_ready=1; wait(pixel_calibrated);

    // Misaligned x16/BL8 address must raise a sticky fault and block new requests.
    fork begin submit(0,28'h203,0,0); end join
    wait(fault); repeat(5) @(posedge pixel_clk);
    if(!fault || req_ready) $fatal(1,"alignment fault did not stick/gate");

    // Reset clears the fault; a command stalled forever must trip the watchdog.
    reset_dut(); stall_mode=1; @(negedge mem_clk); calibration_ready=1; wait(pixel_calibrated);
    fork begin submit(0,28'h300,0,0); end join
    wait(fault); if(!fault) $fatal(1,"watchdog fault missing");
    if(cmd_stall_cycles==0 || data_stall_cycles==0) $fatal(1,"random backpressure stalls cmd=%0d data=%0d",cmd_stall_cycles,data_stall_cycles);
    $display("TB_DDR_REQUEST_BRIDGE_PASS cmd=%0d data=%0d reads=%0d responses=%0d cmd_stalls=%0d data_stalls=%0d",cmd_count,data_count,read_count,rsp_count,cmd_stall_cycles,data_stall_cycles);
    $finish;
  end
  initial begin
    forever begin @(negedge mem_clk);
      if(calibration_ready && !fault && !stall_mode) begin cmd_ready=lfsr[0]&lfsr[4]; wr_data_rdy=wr_cmd_accepted && (lfsr[2]&lfsr[7]); end
      else begin cmd_ready=0;wr_data_rdy=0;end
    end
  end
  initial begin #200000; $fatal(1,"global timeout"); end
endmodule









