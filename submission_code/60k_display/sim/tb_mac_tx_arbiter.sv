`timescale 1ns/1ps
module tb_mac_tx_arbiter;
  reg clk=0, rst_n=0;
  always #5 clk=~clk;
  reg arp_enable=1, mon_enable=1;
  reg [1:0] arp_pos=0, mon_pos=0;
  reg tx_ready=0;
  reg [15:0] lfsr=16'hace1;
  wire [7:0] arp_data,mon_data,tx_data;
  wire arp_valid,arp_last,arp_ready,mon_valid,mon_last,mon_ready;
  wire tx_valid,tx_last;
  assign arp_valid=rst_n && arp_enable;
  assign mon_valid=rst_n && mon_enable;
  assign arp_data=8'ha0 + arp_pos;
  assign mon_data=8'hb0 + mon_pos;
  assign arp_last=(arp_pos==2);
  assign mon_last=(mon_pos==2);
  mac_tx_arbiter dut(.clk(clk),.rst_n(rst_n),.arp_data(arp_data),.arp_valid(arp_valid),
    .arp_last(arp_last),.arp_ready(arp_ready),.mon_data(mon_data),.mon_valid(mon_valid),
    .mon_last(mon_last),.mon_ready(mon_ready),.tx_data(tx_data),.tx_valid(tx_valid),
    .tx_last(tx_last),.tx_ready(tx_ready));

  integer arp_frames=0,mon_frames=0,out_pos=0,frame_source=-1,cycles=0;
  reg [7:0] held_data;
  reg held_last, stall_seen=0;
  always @(posedge clk) begin
    if(!rst_n) begin
      arp_pos<=0; mon_pos<=0; arp_frames<=0; mon_frames<=0;
      out_pos<=0; frame_source<=-1; lfsr<=16'hace1;
    end else begin
      lfsr <= {lfsr[14:0],lfsr[15]^lfsr[13]^lfsr[12]^lfsr[10]};
      if(arp_ready && arp_valid) arp_pos <= arp_last ? 0 : arp_pos+1'b1;
      if(mon_ready && mon_valid) mon_pos <= mon_last ? 0 : mon_pos+1'b1;
      if(tx_valid && !tx_ready) begin
        if(stall_seen && ({tx_data,tx_last} !== {held_data,held_last}))
          $fatal(1,"output changed under backpressure");
        held_data<=tx_data; held_last<=tx_last; stall_seen<=1;
      end else if(tx_valid && tx_ready) begin
        stall_seen<=0;
        if(frame_source==-1) begin
          if(tx_data==8'ha0) frame_source<=0;
          else if(tx_data==8'hb0) frame_source<=1;
          else $fatal(1,"invalid first byte %02x",tx_data);
        end
        if(frame_source==0 || (frame_source==-1 && tx_data==8'ha0)) begin
          if(tx_data !== (8'ha0 + out_pos)) $fatal(1,"ARP byte mismatch pos=%0d data=%02x",out_pos,tx_data);
        end else if(frame_source==1 || (frame_source==-1 && tx_data==8'hb0)) begin
          if(tx_data !== (8'hb0 + out_pos)) $fatal(1,"MON byte mismatch pos=%0d data=%02x",out_pos,tx_data);
        end
        if(tx_last !== (out_pos==2)) $fatal(1,"last mismatch pos=%0d",out_pos);
        if(tx_last) begin
          if(frame_source==0 || (frame_source==-1 && tx_data==8'ha2)) arp_frames<=arp_frames+1;
          else mon_frames<=mon_frames+1;
          frame_source<=-1; out_pos<=0;
        end else out_pos<=out_pos+1;
      end
    end
  end

  initial begin
    repeat(3) @(posedge clk); rst_n=1; tx_ready=1;
    // Accept the first two bytes, then hold the terminal byte for several cycles.
    wait(arp_pos==2); @(negedge clk); tx_ready=0;
    wait(tx_valid && tx_last); #1; held_data=tx_data; held_last=tx_last;
    repeat(5) begin
      @(posedge clk); #1;
      if(!tx_valid || !tx_last || tx_data!==held_data) $fatal(1,"terminal-byte stall was not stable");
    end
    @(negedge clk); tx_ready=1;
    // Continue with deterministic pseudo-random MAC backpressure.
    repeat(1800) begin
      @(negedge clk); tx_ready=lfsr[0] | lfsr[3];
    end
    tx_ready=1;
    repeat(20) @(posedge clk);
    if(arp_frames<30 || mon_frames<30 || (arp_frames-mon_frames)>1 || (mon_frames-arp_frames)>1)
      $fatal(1,"round-robin starvation/fairness failure arp=%0d mon=%0d",arp_frames,mon_frames);
    $display("PASS continuous simultaneous sources with random backpressure arp=%0d mon=%0d",arp_frames,mon_frames);

    // Reset while traffic is pending, then verify the arbitration state restarts cleanly.
    @(negedge clk); rst_n=0; tx_ready=0;
    repeat(3) @(posedge clk);
    @(negedge clk); rst_n=1;
    wait(tx_valid); #1;
    if(tx_data!==8'ha0) $fatal(1,"reset did not restore initial ARP preference");
    $display("PASS reset clears grant and restores initial preference");
    $finish;
  end
  initial begin #50000; $fatal(1,"timeout"); end
endmodule
