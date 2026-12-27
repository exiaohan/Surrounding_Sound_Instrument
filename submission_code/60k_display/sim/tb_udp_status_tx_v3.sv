`timescale 1ns/1ps
module tb_udp_status_tx_v3;
  reg clk=0, rst_n=0;
  always #5 clk=~clk;
  reg [31:0] drop_count=32'h89abcdef;
  reg [15:0] level_min=16'h0a5c;
  wire [7:0] data;
  wire valid,last;
  integer n=0;
  reg [7:0] frame[0:73];
  udp_status_tx #(.CLK_HZ(1000),.PERIOD_MS(1),.TELEMETRY_VERSION(3)) dut(
    .clk(clk),.rst_n(rst_n),.rx_packet_count(32'h12345678),
    .seq_gap_count(32'h01020304),.playout_underrun_count(32'h05060708),
    .fifo_level(16'h1122),.rx_queue_drop_count(drop_count),.fifo_level_min(level_min),
    .status_flags(8'he7),.tx_data(data),.tx_valid(valid),.tx_last(last),.tx_ready(1'b1));
  always @(posedge clk) begin
    if (rst_n && valid) begin
      frame[n] = data;
      if (last !== (n==73)) $fatal(1,"last mismatch at byte %0d",n);
      n=n+1;
      // The transmitted payload must use its start-of-frame snapshot.
      if (n==2) begin drop_count=32'hdeadbeef; level_min=16'hffff; end
    end
  end
  initial begin
    repeat (3) @(posedge clk); rst_n=1;
    wait(n==74); @(posedge clk);
    if (frame[46]!==3 || frame[47]!==8'he7) $fatal(1,"MON1 v3/version flags mismatch");
    if ({frame[64],frame[65],frame[66],frame[67]}!==32'h89abcdef)
      $fatal(1,"drop counter was not coherently snapshotted");
    if ({frame[68],frame[69]}!==16'h0a5c)
      $fatal(1,"fifo_level_min was not coherently snapshotted");
    if ({frame[70],frame[71],frame[72],frame[73]}!==32'd0)
      $fatal(1,"v3 reserved bytes are nonzero");
    $display("PASS tb_udp_status_tx_v3 snapshot version=3 drops=89abcdef level_min=0a5c reserved=0");
    $finish;
  end
  initial begin #10000; $fatal(1,"timeout"); end
endmodule
