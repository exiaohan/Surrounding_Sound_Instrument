`timescale 1ns/1ps
module tb_arp_reply;
  reg clk=0, rst_n=0;
  always #5 clk=~clk;
  reg [7:0] rx_data=0; reg rx_valid=0, rx_last=0, rx_error=0;
  wire [7:0] tx_data; wire tx_valid, tx_last; reg tx_ready=0;
  arp_reply dut(.clk(clk),.rst_n(rst_n),.rx_data(rx_data),.rx_valid(rx_valid),
    .rx_last(rx_last),.rx_error(rx_error),.tx_data(tx_data),.tx_valid(tx_valid),
    .tx_last(tx_last),.tx_ready(tx_ready));
  reg [7:0] frame[0:59], expected[0:59];
  integer got=0, failures=0;
  always @(posedge clk) if (rst_n && tx_valid && tx_ready) begin
    if (tx_data !== expected[got]) begin
      $display("FAIL byte %0d got %02x expected %02x",got,tx_data,expected[got]); failures=failures+1;
    end
    if (tx_last !== (got==59)) begin $display("FAIL tx_last at %0d",got); failures=failures+1; end
    got=got+1;
  end
  task tick; begin @(posedge clk); #1; end endtask
  task send_frame(input integer n, input integer err_at);
    integer j;
    begin
      for(j=0;j<n;j=j+1) begin
        @(negedge clk); rx_valid=1; rx_data=frame[j]; rx_error=(j==err_at); rx_last=(j==n-1);
        @(posedge clk); #1;
      end
      @(negedge clk); rx_valid=0; rx_last=0; rx_error=0; rx_data=0;
    end
  endtask
  task expect_silence(input integer cycles);
    integer j;
    begin for(j=0;j<cycles;j=j+1) begin tick(); if(tx_valid) begin $display("FAIL unexpected reply"); failures=failures+1; end end end
  endtask
  integer k;
  initial begin
    for(k=0;k<60;k=k+1) begin frame[k]=0; expected[k]=0; end
    // Broadcast ARP request from 02:11:22:33:44:55 / 192.168.1.10.
    frame[0]=8'hff; frame[1]=8'hff; frame[2]=8'hff; frame[3]=8'hff; frame[4]=8'hff; frame[5]=8'hff;
    frame[6]=8'h02; frame[7]=8'h11; frame[8]=8'h22; frame[9]=8'h33; frame[10]=8'h44; frame[11]=8'h55;
    frame[12]=8'h08; frame[13]=8'h06; frame[14]=0; frame[15]=1; frame[16]=8'h08; frame[17]=0;
    frame[18]=6; frame[19]=4; frame[20]=0; frame[21]=1;
    frame[22]=8'h02; frame[23]=8'h11; frame[24]=8'h22; frame[25]=8'h33; frame[26]=8'h44; frame[27]=8'h55;
    frame[28]=192; frame[29]=168; frame[30]=1; frame[31]=10;
    frame[32]=0; frame[33]=0; frame[34]=0; frame[35]=0; frame[36]=0; frame[37]=0;
    frame[38]=192; frame[39]=168; frame[40]=1; frame[41]=60;
    // Expected Ethernet + ARP reply, followed by minimum-frame padding.
    for(k=0;k<6;k=k+1) begin expected[k]=frame[6+k]; expected[6+k]=8'h00; end
    expected[6]=2; expected[11]=8'h60;
    expected[12]=8'h08; expected[13]=8'h06; expected[14]=0; expected[15]=1;
    expected[16]=8'h08; expected[17]=0; expected[18]=6; expected[19]=4; expected[20]=0; expected[21]=2;
    expected[22]=2; expected[27]=8'h60; expected[28]=192; expected[29]=168; expected[30]=1; expected[31]=60;
    for(k=0;k<6;k=k+1) expected[32+k]=frame[22+k];
    for(k=0;k<4;k=k+1) expected[38+k]=frame[28+k];

    repeat(3) tick(); rst_n=1; repeat(2) tick();
    send_frame(60,-1);
    // Deliberate backpressure: byte and last must remain stable until accepted.
    got=0; tx_ready=0; repeat(5) begin tick(); if(!tx_valid || tx_data!==expected[0]) begin $display("FAIL stalled first byte"); failures=failures+1; end end
    for(k=0;k<60;k=k+1) begin
      @(negedge clk); tx_ready=(k%4 != 1); #1;
      if(!tx_ready) begin
        if(!tx_valid || tx_data!==expected[k] || tx_last!==(k==59)) begin $display("FAIL stall stability %0d",k); failures=failures+1; end
        @(negedge clk); tx_ready=1;
      end
      @(posedge clk); #1;
    end
    @(negedge clk); tx_ready=0; repeat(3) tick();
    if(got!=60) begin $display("FAIL reply length %0d",got); failures=failures+1; end
    // Unsupported opcode, truncation, explicit receive error all produce nothing.
    frame[21]=2; send_frame(60,-1); expect_silence(5); frame[21]=1;
    send_frame(41,-1); expect_silence(5);
    send_frame(60,30); expect_silence(5);
    // Reset clears an in-progress receive and any queued transmit.
    @(negedge clk); rx_valid=1; rx_last=0; rx_data=frame[0]; tick();
    @(negedge clk); rst_n=0; rx_valid=0; repeat(2) tick(); rst_n=1; expect_silence(5);
    if(failures==0) $display("PASS tb_arp_reply"); else $display("FAILURES %0d",failures);
    $finish;
  end
endmodule
