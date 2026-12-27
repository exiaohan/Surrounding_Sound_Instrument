`timescale 1ns/1ps
module tb_udp_status_tx;
  reg clk=0, rst_n=0;
  always #4 clk=~clk;
  reg [31:0] rx_count=32'h12345678, gap_count=32'h01020304, underruns=32'hA0B0C0D0;
  reg [15:0] fifo=16'h2345;
  reg [7:0] flags=8'h1B;
  reg [15:0] ready_lfsr=16'hACE1;
  wire [7:0] mon_data; wire mon_valid,mon_last; reg mon_ready=0;
  udp_status_tx #(.CLK_HZ(1000),.PERIOD_MS(10)) mon(
    .clk(clk),.rst_n(rst_n),.rx_packet_count(rx_count),.seq_gap_count(gap_count),
    .playout_underrun_count(underruns),.fifo_level(fifo),.rx_queue_drop_count(32'd0),.status_flags(flags),
    .tx_data(mon_data),.tx_valid(mon_valid),.tx_last(mon_last),.tx_ready(mon_ready));

  reg [7:0] arp_data=0; reg arp_valid=0,arp_last=0;
  wire arp_ready; reg [7:0] mon2_data=0; reg mon2_valid=0,mon2_last=0;
  wire mon2_ready; wire [7:0] mac_data; wire mac_valid,mac_last; reg mac_ready=0;
  mac_tx_arbiter arb(.clk(clk),.rst_n(rst_n),.arp_data(arp_data),.arp_valid(arp_valid),
    .arp_last(arp_last),.arp_ready(arp_ready),.mon_data(mon2_data),.mon_valid(mon2_valid),
    .mon_last(mon2_last),.mon_ready(mon2_ready),.tx_data(mac_data),.tx_valid(mac_valid),
    .tx_last(mac_last),.tx_ready(mac_ready));

  reg [7:0] captured[0:73];
  reg [7:0] initial_captured[0:147];
  reg [7:0] recovery_captured[0:147];
  reg [7:0] reset_captured[0:73];
  integer errors=0, n=0, i, cycles;
  reg [31:0] checksum_sum;
  reg [7:0] hold_byte;
  reg mon_stalled=0;
  reg [7:0] mon_hold_data;
  reg mon_hold_last;
  reg [7:0] arb_expected[0:5];
  integer arb_got=0;
  reg recovery_mode=0, recovery_gap_pending=0, recovery_gap_seen=0;
  reg last_stall_test=0, reset_mode=0;
  integer recovery_count=0, recovery_cycle=0, recovery_last_accept_cycle=-1;
  integer reset_count=0;
  integer saw_empty_push=0, saw_one_push_pop=0, saw_full_pop=0, saw_full_hold=0;
  integer saw_all_three_full=0;

  always @(posedge clk) begin
    if (rst_n) begin
      if (!mon.fifo_head_valid && !mon.fifo_tail_valid && mon.queue_push && !mon.fifo_pop)
        saw_empty_push=saw_empty_push+1;
      if (mon.fifo_head_valid && !mon.fifo_tail_valid && mon.queue_push && mon.fifo_pop)
        saw_one_push_pop=saw_one_push_pop+1;
      if (mon.fifo_head_valid && mon.fifo_tail_valid && mon.fifo_pop && !mon.queue_push)
        saw_full_pop=saw_full_pop+1;
      if (mon.fifo_head_valid && mon.fifo_tail_valid && !mon_ready)
        saw_full_hold=saw_full_hold+1;
      if (mon.prefetch_valid && mon.fifo_head_valid && mon.fifo_tail_valid && !mon_ready)
        saw_all_three_full=saw_all_three_full+1;
    end
    if (rst_n && mon_valid && mon_ready) begin
      if (recovery_mode) begin
        if (recovery_count < 148) begin
          if ((recovery_count % 74) == 0 && recovery_count == 74 && !recovery_gap_seen) begin
            $display("ERROR missing idle cycle between recovered frames"); errors=errors+1;
          end
          if ((recovery_count % 74) != 0 &&
              !((recovery_count % 74) == 73 && last_stall_test) &&
              recovery_cycle != recovery_last_accept_cycle+1) begin
            $display("ERROR valid bubble within recovered frame at byte %0d",recovery_count%74); errors=errors+1;
          end
          recovery_captured[recovery_count]=mon_data;
          if (mon_last !== ((recovery_count%74)==73)) begin
            $display("ERROR recovery last at byte %0d",recovery_count%74); errors=errors+1;
          end
          recovery_last_accept_cycle=recovery_cycle;
          recovery_count=recovery_count+1;
          if (mon_last) begin recovery_gap_pending=1; recovery_gap_seen=0; end
        end
      end else if (reset_mode) begin
        if (reset_count < 74) begin
          reset_captured[reset_count]=mon_data;
          if (mon_last !== (reset_count==73)) begin
            $display("ERROR reset-frame last at byte %0d",reset_count); errors=errors+1;
          end
          reset_count=reset_count+1;
        end
      end else if (n < 74) begin
        captured[n]=mon_data;
        if (mon_last !== (n==73)) begin $display("ERROR monitor last at %0d",n); errors=errors+1; end
        n=n+1;
      end else begin $display("ERROR extra monitor byte"); errors=errors+1; end
    end
    if (rst_n && mon_valid && !mon_ready) begin
      if(mon_stalled && ({mon_data,mon_last} !== {mon_hold_data,mon_hold_last})) begin
        $display("ERROR monitor changed while MAC ready was low"); errors=errors+1;
      end
      mon_stalled=1; mon_hold_data=mon_data; mon_hold_last=mon_last;
    end else mon_stalled=0;
    if (recovery_mode) begin
      recovery_cycle=recovery_cycle+1;
      if (recovery_gap_pending && !(mon_valid && mon_ready && mon_last)) begin
        if (mon_valid) begin $display("ERROR no valid-low cycle after frame EOF"); errors=errors+1; end
        else begin recovery_gap_pending=0; recovery_gap_seen=1; end
      end
    end
    if (rst_n && mac_valid && mac_ready) begin
      if (arb_got>5 || mac_data !== arb_expected[arb_got]) begin
        $display("ERROR arb byte %0d got %02x",arb_got,mac_data); errors=errors+1;
      end
      if (mac_last !== ((arb_got==2)||(arb_got==4))) begin $display("ERROR arb last at %0d",arb_got); errors=errors+1; end
      arb_got=arb_got+1;
    end
  end

  task automatic check_frame;
    integer j;
    begin
      if (n != 74) begin $display("ERROR status frame length %0d",n); errors=errors+1; end
      if ({captured[0],captured[1],captured[2],captured[3],captured[4],captured[5]} !== 48'hFFFFFFFFFFFF) begin
        $display("ERROR destination MAC"); errors=errors+1;
      end
      if ({captured[6],captured[7],captured[8],captured[9],captured[10],captured[11]} !== 48'h020000000060) begin
        $display("ERROR source MAC"); errors=errors+1;
      end
      if ({captured[14],captured[15]} !== 16'h4500 || {captured[16],captured[17]} !== 16'd60 ||
          {captured[20],captured[21]} !== 16'h4000 || {captured[22],captured[23]} !== 16'h4011) begin
        $display("ERROR IPv4 header fields"); errors=errors+1;
      end
      checksum_sum=0;
      for(j=14;j<34;j=j+2) checksum_sum=checksum_sum+{captured[j],captured[j+1]};
      checksum_sum=(checksum_sum[15:0]+checksum_sum[31:16]);
      checksum_sum=(checksum_sum[15:0]+checksum_sum[31:16]);
      if(checksum_sum[15:0]!==16'hFFFF) begin $display("ERROR IPv4 checksum %04x",checksum_sum[15:0]); errors=errors+1; end
      if ({captured[34],captured[35]} !== 16'd5005 || {captured[36],captured[37]} !== 16'd5005 ||
          {captured[38],captured[39]} !== 16'd40 || {captured[40],captured[41]} !== 16'd0) begin
        $display("ERROR UDP header fields"); errors=errors+1;
      end
      if ({captured[42],captured[43],captured[44],captured[45]} !== 32'h4D4F4E31 ||
          captured[46] !== 8'd1 || captured[47] !== 8'h1B ||
          {captured[50],captured[51],captured[52],captured[53]} !== 32'h12345678 ||
          {captured[54],captured[55],captured[56],captured[57]} !== 32'h01020304 ||
          {captured[58],captured[59],captured[60],captured[61]} !== 32'hA0B0C0D0 ||
          {captured[62],captured[63]} !== 16'h2345) begin
        $display("ERROR payload snapshot/layout"); errors=errors+1;
      end
      for(j=64;j<74;j=j+1) if(captured[j]!==0) begin $display("ERROR reserved payload byte %0d",j-42); errors=errors+1; end
    end
  endtask

  // Independent packet oracle: construct the protocol fields directly and
  // compute the IPv4 checksum here; this deliberately does not call or mirror
  // the DUT's frame_byte lookup/mux implementation.
  task automatic compare_full_packet;
    input integer frame_id;
    input [15:0] seq_value;
    input [7:0] flags_value;
    input [31:0] rx_value, gap_value, underrun_value;
    input [15:0] fifo_value;
    reg [7:0] expected[0:73];
    reg [7:0] actual;
    reg [31:0] sum;
    reg [15:0] ip_checksum;
    integer j, mismatches;
    begin
      for(j=0;j<74;j=j+1) expected[j]=8'h00;
      for(j=0;j<6;j=j+1) expected[j]=8'hFF;
      expected[6]=8'h02; expected[7]=8'h00; expected[8]=8'h00;
      expected[9]=8'h00; expected[10]=8'h00; expected[11]=8'h60;
      expected[12]=8'h08; expected[13]=8'h00;
      expected[14]=8'h45; expected[15]=8'h00;
      expected[16]=8'h00; expected[17]=8'd60;
      expected[18]=seq_value[15:8]; expected[19]=seq_value[7:0];
      expected[20]=8'h40; expected[21]=8'h00;
      expected[22]=8'h40; expected[23]=8'h11;
      expected[26]=8'hC0; expected[27]=8'hA8; expected[28]=8'h01; expected[29]=8'h3C;
      expected[30]=8'hFF; expected[31]=8'hFF; expected[32]=8'hFF; expected[33]=8'hFF;
      expected[34]=8'h13; expected[35]=8'h8D; expected[36]=8'h13; expected[37]=8'h8D;
      expected[38]=8'h00; expected[39]=8'd40;
      expected[40]=8'h00; expected[41]=8'h00;
      expected[42]=8'h4D; expected[43]=8'h4F; expected[44]=8'h4E; expected[45]=8'h31;
      expected[46]=8'd1; expected[47]=flags_value;
      expected[48]=seq_value[15:8]; expected[49]=seq_value[7:0];
      expected[50]=rx_value[31:24]; expected[51]=rx_value[23:16];
      expected[52]=rx_value[15:8]; expected[53]=rx_value[7:0];
      expected[54]=gap_value[31:24]; expected[55]=gap_value[23:16];
      expected[56]=gap_value[15:8]; expected[57]=gap_value[7:0];
      expected[58]=underrun_value[31:24]; expected[59]=underrun_value[23:16];
      expected[60]=underrun_value[15:8]; expected[61]=underrun_value[7:0];
      expected[62]=fifo_value[15:8]; expected[63]=fifo_value[7:0];
      // Reserved UDP payload bytes 22..31 are already zero.
      sum=0;
      for(j=14;j<34;j=j+2) sum=sum+{expected[j],expected[j+1]};
      sum=(sum[15:0]+sum[31:16]);
      sum=(sum[15:0]+sum[31:16]);
      ip_checksum=~sum[15:0];
      expected[24]=ip_checksum[15:8]; expected[25]=ip_checksum[7:0];

      mismatches=0;
      for(j=0;j<74;j=j+1) begin
        case(frame_id)
          0: actual=initial_captured[j];
          1: actual=initial_captured[74+j];
          2: actual=recovery_captured[j];
          3: actual=recovery_captured[74+j];
          4: actual=reset_captured[j];
          default: actual=8'hXX;
        endcase
        if(actual !== expected[j]) begin
          $display("ERROR full packet %0d byte %0d got %02x expected %02x",frame_id,j,actual,expected[j]);
          mismatches=mismatches+1;
        end
      end
      if(mismatches==0) $display("PASS independent full packet %0d: 74/74 bytes",frame_id);
      else errors=errors+mismatches;
    end
  endtask

  initial begin
    repeat(3) @(posedge clk); @(negedge clk); rst_n=1;
    // First frame arrives on the configured interval. Hold it under backpressure
    // while source counters change: the emitted snapshot must remain immutable.
    wait(mon_valid===1'b1); #1;
    hold_byte=mon_data;
    rx_count=0; gap_count=0; underruns=0; fifo=0; flags=0;
    repeat(4) begin @(posedge clk); #1; if(!mon_valid || mon_data!==hold_byte) begin $display("ERROR monitor stall stability"); errors=errors+1; end end
    n=0; @(negedge clk); mon_ready=1;
    wait(n==74); @(negedge clk); mon_ready=0; check_frame();
    for(i=0;i<74;i=i+1) initial_captured[i]=captured[i];

    // A second frame uses a different counter snapshot. Emulate sparse MAC
    // ready pulses (long gaps as seen with 10/100-Mbit pacing) and verify the
    // complete frame still drains without changing a stalled byte.
    rx_count=32'hDEADBEEF; gap_count=32'h55667788; underruns=32'h00000009;
    fifo=16'h00A5; flags=8'h05;
    wait(mon_valid===1'b1); n=0; cycles=0; ready_lfsr=16'hACE1;
    // This frame has already captured DEADBEEF; prepare the following frame.
    rx_count=32'hABCDEF01; gap_count=32'h10203040; underruns=32'h00000003;
    fifo=16'h0102; flags=8'h25;
    while(n<74) begin
      @(negedge clk); mon_ready=ready_lfsr[0] | ready_lfsr[2];
      ready_lfsr={ready_lfsr[0]^ready_lfsr[2]^ready_lfsr[3]^ready_lfsr[5],ready_lfsr[15:1]};
      cycles=cycles+1;
    end
    @(negedge clk); mon_ready=0;
    if({captured[48],captured[49]}!==16'd2 || captured[47]!==8'h05 ||
       {captured[50],captured[51],captured[52],captured[53]}!==32'hDEADBEEF ||
       {captured[54],captured[55],captured[56],captured[57]}!==32'h55667788 ||
       {captured[58],captured[59],captured[60],captured[61]}!==32'h00000009 ||
       {captured[62],captured[63]}!==16'h00A5) begin
      $display("ERROR second-frame counters were not snapshotted"); errors=errors+1;
    end
    for(i=0;i<74;i=i+1) initial_captured[74+i]=captured[i];
    compare_full_packet(0,16'd1,8'h1B,32'h12345678,32'h01020304,32'hA0B0C0D0,16'h2345);
    compare_full_packet(1,16'd2,8'h05,32'hDEADBEEF,32'h55667788,32'h00000009,16'h00A5);

    // Arbiter: monitor owns the frame, a later ARP request waits until EOF;
    // then ARP is selected and backpressure preserves its byte.
    @(negedge clk); mon2_valid=1; mon2_data=8'hA0; mon2_last=0; mac_ready=1;
    @(posedge clk); // select monitor source; first byte remains held
    @(negedge clk); arp_valid=1; arp_data=8'hB0; arp_last=0;
    @(posedge clk); // accept A0
    @(negedge clk); mon2_data=8'hA1; mon2_last=0;
    @(posedge clk); // accept A1
    @(negedge clk); mon2_data=8'hA2; mon2_last=1;
    @(posedge clk); // accept A2 and release grant
    @(negedge clk); mon2_valid=0; mon2_last=0; mac_ready=0;
    @(posedge clk); // grant waiting ARP
    repeat(3) begin @(posedge clk); #1; if(!mac_valid || mac_data!==8'hB0 || mac_last) begin $display("ERROR ARP stall hold"); errors=errors+1; end end
    @(negedge clk); mac_ready=1;
    @(posedge clk); // accept B0
    @(negedge clk); arp_data=8'hB1; arp_last=1;
    @(posedge clk); // accept B1
    @(negedge clk); arp_valid=0; arp_last=0; mac_ready=0;
    if(arb_got!=5) begin $display("ERROR arb accepted bytes %0d",arb_got); errors=errors+1; end

    // Stop the MAC for longer than two status periods. The current frame may
    // fill the two-byte queue and pause, while due remains pending. Once ready
    // returns, both complete frames must drain with no intra-frame valid bubble,
    // a valid-low frame boundary, consecutive sequence numbers, and good IP
    // checksums. Change counters during the stall to distinguish the snapshots.
    @(negedge clk); mon_ready=0;
    wait(mon_valid===1'b1);
    repeat(30) @(negedge clk);
    if (!(mon.fifo_head_valid && mon.fifo_tail_valid && mon.prefetch_valid && mon.source_active)) begin
      $display("ERROR long stall did not hold prefetch+head+tail full with active producer"); errors=errors+1;
    end
    hold_byte=mon.pos;
    repeat(3) begin
      @(posedge clk); #1;
      if(mon.pos!==hold_byte) begin $display("ERROR producer position moved while queue full"); errors=errors+1; end
    end
    rx_count=32'h13579BDF; gap_count=32'h2468ACE0; underruns=32'h00000007;
    fifo=16'h0304; flags=8'hA2;
    recovery_mode=1; recovery_count=0; recovery_cycle=0; recovery_last_accept_cycle=-1;
    @(negedge clk); mon_ready=1;
    // Deliberately stop on the first frame's last byte. It must remain valid
    // and unchanged until the MAC accepts it, then the next frame starts only
    // after the required valid-low boundary cycle.
    wait(mon_valid===1'b1 && mon_last===1'b1);
    @(negedge clk); mon_ready=0; last_stall_test=1; hold_byte=mon_data;
    repeat(4) begin
      @(posedge clk); #1;
      if(!mon_valid || !mon_last || mon_data!==hold_byte) begin
        $display("ERROR final-byte stall stability"); errors=errors+1;
      end
    end
    @(negedge clk); mon_ready=1;
    wait(recovery_count==148);
    @(negedge clk); mon_ready=0; recovery_mode=0; last_stall_test=0;
    if ({recovery_captured[48],recovery_captured[49]} !== 16'd3 ||
        recovery_captured[47] !== 8'h25 ||
        {recovery_captured[50],recovery_captured[51],recovery_captured[52],recovery_captured[53]} !== 32'hABCDEF01 ||
        {recovery_captured[54],recovery_captured[55],recovery_captured[56],recovery_captured[57]} !== 32'h10203040 ||
        {recovery_captured[58],recovery_captured[59],recovery_captured[60],recovery_captured[61]} !== 32'h00000003 ||
        {recovery_captured[62],recovery_captured[63]} !== 16'h0102) begin
      $display("ERROR recovered frame 1 sequence/snapshot"); errors=errors+1;
    end
    if ({recovery_captured[122],recovery_captured[123]} !== 16'd4 ||
        recovery_captured[121] !== 8'hA2 ||
        {recovery_captured[124],recovery_captured[125],recovery_captured[126],recovery_captured[127]} !== 32'h13579BDF ||
        {recovery_captured[128],recovery_captured[129],recovery_captured[130],recovery_captured[131]} !== 32'h2468ACE0 ||
        {recovery_captured[132],recovery_captured[133],recovery_captured[134],recovery_captured[135]} !== 32'h00000007 ||
        {recovery_captured[136],recovery_captured[137]} !== 16'h0304) begin
      $display("ERROR recovered frame 2 sequence/snapshot"); errors=errors+1;
    end
    compare_full_packet(2,16'd3,8'h25,32'hABCDEF01,32'h10203040,32'h00000003,16'h0102);
    compare_full_packet(3,16'd4,8'hA2,32'h13579BDF,32'h2468ACE0,32'h00000007,16'h0304);
    for(i=0;i<2;i=i+1) begin
      checksum_sum=0;
      for(cycles=14;cycles<34;cycles=cycles+2)
        checksum_sum=checksum_sum+{recovery_captured[i*74+cycles],recovery_captured[i*74+cycles+1]};
      checksum_sum=checksum_sum[15:0]+checksum_sum[31:16];
      checksum_sum=checksum_sum[15:0]+checksum_sum[31:16];
      if(checksum_sum[15:0]!==16'hFFFF) begin
        $display("ERROR recovered frame %0d IPv4 checksum",i); errors=errors+1;
      end
    end
    if(saw_empty_push==0 || saw_one_push_pop==0 || saw_full_pop==0 || saw_full_hold==0 || saw_all_three_full==0) begin
      $display("ERROR FIFO coverage empty=%0d one-both=%0d full-pop=%0d full-hold=%0d all-three=%0d",
        saw_empty_push,saw_one_push_pop,saw_full_pop,saw_full_hold,saw_all_three_full); errors=errors+1;
    end

    // Reset with all three elastic stages occupied. No pre-reset byte may
    // escape; the first post-reset packet must restart at sequence 1.
    @(negedge clk); mon_ready=0;
    wait(mon_valid===1'b1);
    repeat(30) @(negedge clk);
    if (!(mon.fifo_head_valid && mon.fifo_tail_valid && mon.prefetch_valid && mon.source_active)) begin
      $display("ERROR reset coverage did not fill prefetch+head+tail"); errors=errors+1;
    end
    @(negedge clk); rst_n=0; recovery_mode=0; reset_mode=0;
    rx_count=32'hCAFEBABE; gap_count=32'h31415926; underruns=32'h0000000A;
    fifo=16'h5AA5; flags=8'h5C;
    #1;
    if (mon_valid!==1'b0 || mon_data!==8'h00 || mon_last!==1'b0) begin
      $display("ERROR pre-reset byte leaked after reset"); errors=errors+1;
    end
    repeat(3) @(posedge clk);
    @(negedge clk); rst_n=1; reset_mode=1; reset_count=0; mon_ready=1;
    wait(reset_count==74);
    @(negedge clk); mon_ready=0; reset_mode=0;
    if ({reset_captured[48],reset_captured[49]} !== 16'd1) begin
      $display("ERROR sequence did not restart at 1 after reset"); errors=errors+1;
    end
    compare_full_packet(4,16'd1,8'h5C,32'hCAFEBABE,32'h31415926,32'h0000000A,16'h5AA5);

    if(errors==0) $display("PASS tb_udp_status_tx frames=5 full_packet_bytes=370 reset_full_fifo=1");
    else $display("FAIL tb_udp_status_tx errors=%0d",errors);
    $finish;
  end
  initial begin
    arb_expected[0]=8'hA0; arb_expected[1]=8'hA1; arb_expected[2]=8'hA2;
    arb_expected[3]=8'hB0; arb_expected[4]=8'hB1;
    #200000; $display("ERROR timeout"); $finish;
  end
endmodule
