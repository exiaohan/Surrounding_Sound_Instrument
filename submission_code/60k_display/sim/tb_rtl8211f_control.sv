`timescale 1ns/1ps
module tb_rtl8211f_control;
  reg clk=0, arst_n=0;
  always #10 clk=~clk;
  wire phy_rst_n; wire [4:0] phyad,regad; wire [15:0] wrdata;
  wire wren,rden; reg [15:0] rddata=0; reg rdvalid=0,busy=0;
  wire s1000,s10,duplex,link,ready;
  reg [15:0] next_status=16'h001C; // link + full duplex + 100M
  reg suppress_reply=0;
  reg suppress_busy=0;
  integer errors=0, writes=0, reads=0, fake_count=0;
  integer busy_timer=0, read_timer=0;
  integer reset_events=0;
  reg previous_phy_rst_n=0;
  reg [4:0] exp_reg[0:4]; reg [15:0] exp_data[0:4];
  rtl8211f_control #(.CLK_HZ(1000),.RESET_HOLD_CYCLES(4),.SETTLE_CYCLES(5),
    .MIIM_TIMEOUT_CYCLES(40),.POLL_INTERVAL_CYCLES(8)) dut(
    .sys_clk50(clk),.arst_n(arst_n),.phy_rst_n(phy_rst_n),.miim_phyad(phyad),
    .miim_regad(regad),.miim_wrdata(wrdata),.miim_wren(wren),.miim_rden(rden),
    .miim_rddata(rddata),.miim_rddata_valid(rdvalid),.miim_busy(busy),
    .speedis1000(s1000),.speedis10(s10),.duplex_status(duplex),.link_up(link),.ready(ready));

  always @(posedge clk) begin
    if (previous_phy_rst_n && !phy_rst_n) reset_events=reset_events+1;
    previous_phy_rst_n <= phy_rst_n;
    rdvalid <= 0;
    if (busy_timer != 0 && !suppress_busy) begin
      busy_timer <= busy_timer-1;
      if (busy_timer == 1) busy <= 0;
    end
    if (suppress_busy) busy <= 1;
    if (read_timer != 0) begin
      read_timer <= read_timer-1;
      if (read_timer == 1 && !suppress_reply) begin rddata <= next_status; rdvalid <= 1; end
    end
    if (wren) begin
      if (phyad !== 1) begin $display("FAIL PHYAD %0d",phyad); errors=errors+1; end
      if (writes < 5) begin
        if (regad !== exp_reg[writes] || wrdata !== exp_data[writes]) begin
          $display("FAIL write[%0d] reg=%h data=%h expected reg=%h data=%h",writes,regad,wrdata,exp_reg[writes],exp_data[writes]); errors=errors+1;
        end
      end
      writes=writes+1;
      if (!suppress_reply && !suppress_busy) begin busy<=1; busy_timer<=3; end
    end
    if (rden) begin
      if (regad !== 5'h1A || phyad !== 1) begin $display("FAIL read addr phy=%0d reg=%h",phyad,regad); errors=errors+1; end
      reads=reads+1;
      if (!suppress_reply) read_timer<=3;
    end
  end
  task wait_cycles(input integer n); integer x; begin for(x=0;x<n;x=x+1) begin @(posedge clk); #1; end end endtask

  initial begin
    exp_reg[0]=5'h1F; exp_data[0]=16'h0000;
    exp_reg[1]=5'h04; exp_data[1]=16'h0101;
    exp_reg[2]=5'h09; exp_data[2]=16'h0000;
    exp_reg[3]=5'h00; exp_data[3]=16'h1200;
    exp_reg[4]=5'h1F; exp_data[4]=16'h0A43;
    wait_cycles(3); arst_n=1;
    wait_cycles(60);
    if (!phy_rst_n || !ready || !link || s1000 || duplex || s10) begin
      $display("FAIL initial reset/config/status rst=%b ready=%b link=%b 1g=%b 10=%b duplex=%b",phy_rst_n,ready,link,s1000,s10,duplex); errors=errors+1;
    end
    if (writes<5 || reads<1) begin $display("FAIL missing MIIM transactions writes=%0d reads=%0d",writes,reads); errors=errors+1; end
    // Check status decoding of unexpected partner modes as well.
    next_status=16'h002C; wait_cycles(24);
    if (!ready || !link || !s1000 || s10 || duplex) begin $display("FAIL 1G status decode"); errors=errors+1; end
    next_status=16'h000C; wait_cycles(24);
    if (!ready || !link || s1000 || !s10 || duplex) begin $display("FAIL 10M full-duplex status decode"); errors=errors+1; end
    // The MAC-facing status uses 1 for half duplex, opposite to PHY bit 3.
    next_status=16'h0024; wait_cycles(24);
    if (!ready || !link || !s1000 || !duplex) begin $display("FAIL half-duplex polarity"); errors=errors+1; end
    // Link-down clears all negotiated mode flags.
    next_status=16'h0000; wait_cycles(24);
    if (!ready || link || s1000 || s10 || duplex) begin $display("FAIL link-down status"); errors=errors+1; end
    // Withhold an MDIO response; bounded timeout must assert PHY reset and retry.
    suppress_reply=1; wait_cycles(65);
    if (reset_events==0 || ready || link) begin $display("FAIL timeout did not restart PHY resets=%0d ready=%b link=%b",reset_events,ready,link); errors=errors+1; end
    suppress_reply=0; next_status=16'h001C; wait_cycles(100);
    if (!phy_rst_n || !ready || !link || s1000 || s10 || duplex) begin $display("FAIL retry did not recover"); errors=errors+1; end
    // A MIIM core busy forever must also hit the operation timeout.
    suppress_busy=1; wait_cycles(55);
    if (reset_events<2) begin $display("FAIL stuck-busy MIIM did not trigger retry"); errors=errors+1; end
    suppress_busy=0; busy=0; wait_cycles(100);
    if (!phy_rst_n || !ready) begin $display("FAIL recovery after stuck busy"); errors=errors+1; end
    if (errors==0) $display("PASS tb_rtl8211f_control writes=%0d reads=%0d",writes,reads);
    else $display("FAILURES %0d",errors);
    $finish;
  end
endmodule


