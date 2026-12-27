`timescale 1ns/1ps
// Isolated static PLLA model check. This does not instantiate PLL_INIT and
// therefore does not validate PLL initialization or hardware MDRP behavior.
module tb_plla_static_duty;
    reg clkin = 1'b0;
    wire [6:0] clkout;
    wire lock;
    realtime last_rise0, last_rise1, last_rise2, last_rise3, last_rise4, last_rise5;
    realtime period0, period1, period2, period3, period4, period5;
    realtime last_c0_fall, last_c2_rise, last_c2_fall;
    realtime rise_offset, fall_offset, reset_high_width;
    integer count0=0, count1=0, count2=0, count3=0, count4=0, count5=0;

    always #10.000 clkin = ~clkin;

    PLLA #(
        .FCLKIN("50"), .IDIV_SEL(1), .FBDIV_SEL(1), .MDIV_SEL(15), .MDIV_FRAC_SEL(0),
        .ODIV0_SEL(5), .ODIV1_SEL(1), .ODIV2_SEL(5), .ODIV3_SEL(6), .ODIV4_SEL(30), .ODIV5_SEL(10), .ODIV6_SEL(8),
        .CLKOUT0_EN("TRUE"), .CLKOUT1_EN("TRUE"), .CLKOUT2_EN("TRUE"), .CLKOUT3_EN("TRUE"),
        .CLKOUT4_EN("TRUE"), .CLKOUT5_EN("TRUE"), .CLKOUT6_EN("FALSE"),
        .CLKOUT2_PE_COARSE(0), .CLKOUT2_PE_FINE(0), .DYN_PE2_SEL("FALSE"),
        .CLKOUT2_DT_DIR(1'b0), .CLKOUT2_DT_STEP(2),
        .CLKOUT5_PE_COARSE(0), .CLKOUT5_PE_FINE(0), .DYN_PE5_SEL("FALSE")
    ) dut (
        .CLKOUT0(clkout[0]), .CLKOUT1(clkout[1]), .CLKOUT2(clkout[2]), .CLKOUT3(clkout[3]),
        .CLKOUT4(clkout[4]), .CLKOUT5(clkout[5]), .CLKOUT6(clkout[6]), .CLKFBOUT(), .MDRDO(), .LOCK(lock),
        .CLKIN(clkin), .CLKFB(1'b0), .PSSEL(3'b000), .PSDIR(1'b0), .PSPULSE(1'b0),
        .SSCPOL(1'b0), .SSCON(1'b0), .SSCMDSEL(7'b0), .SSCMDSEL_FRAC(3'b0),
        .MDWDI(8'b0), .MDCLK(clkin), .MDOPC(2'b00), .MDAINC(1'b0),
        .RESET(1'b0), .PLLPWD(1'b0), .RESET_I(1'b0), .RESET_O(1'b0)
    );

    always @(posedge clkout[0]) begin
        if (count0 > 0) period0 = $realtime-last_rise0;
        last_rise0 = $realtime; count0 = count0+1;
    end
    always @(posedge clkout[1]) begin
        if (count1 > 0) period1 = $realtime-last_rise1;
        last_rise1 = $realtime; count1 = count1+1;
    end
    always @(posedge clkout[2]) begin
        if (count2 > 0) period2 = $realtime-last_rise2;
        last_rise2 = $realtime; count2 = count2+1;
        if (count2 > 1) rise_offset = last_rise2-last_rise0;
        last_c2_rise = $realtime;
    end
    always @(posedge clkout[3]) begin
        if (count3 > 0) period3 = $realtime-last_rise3;
        last_rise3 = $realtime; count3 = count3+1;
    end
    always @(posedge clkout[4]) begin
        if (count4 > 0) period4 = $realtime-last_rise4;
        last_rise4 = $realtime; count4 = count4+1;
    end
    always @(posedge clkout[5]) begin
        if (count5 > 0) period5 = $realtime-last_rise5;
        last_rise5 = $realtime; count5 = count5+1;
    end
    always @(negedge clkout[0]) last_c0_fall = $realtime;
    always @(negedge clkout[2]) begin
        last_c2_fall = $realtime;
        #0.001;
        fall_offset = last_c2_fall-last_c0_fall;
        reset_high_width = last_c2_fall-last_c2_rise;
    end

    initial begin
        #52000;
        $display("PLLA_MODEL_LOCK=%b (direct primitive test omits PLL_INIT)", lock);
        wait (count0 > 8 && count1 > 8 && count2 > 8 && count3 > 8 && count4 > 8 && count5 > 8);
        #0.010;
        if (period0 < 6.60 || period0 > 6.73) $fatal(1, "CLKOUT0 period %0.6f ns, expected 6.666667", period0);
        if (period1 < 1.30 || period1 > 1.37) $fatal(1, "CLKOUT1 period %0.6f ns, expected 1.333333", period1);
        if (period2 < 6.60 || period2 > 6.73) $fatal(1, "physical CLKOUT2 period %0.6f ns, expected 6.666667", period2);
        if (period3 < 7.95 || period3 > 8.05) $fatal(1, "CLKOUT3 period %0.6f ns, expected 8 ns", period3);
        if (period4 < 39.9 || period4 > 40.1) $fatal(1, "CLKOUT4 period %0.6f ns, expected 40 ns", period4);
        if (period5 < 13.25 || period5 > 13.42) $fatal(1, "physical CLKOUT5 period %0.6f ns, expected 13.333333", period5);
        if (rise_offset < 0.095 || rise_offset > 0.105) $fatal(1, "physical CLKOUT2 rising offset %0.6f ns, expected +0.100", rise_offset);
        if (fall_offset < -0.002 || fall_offset > 0.002) $fatal(1, "physical CLKOUT2 falling offset %0.6f ns from CLKOUT0, expected aligned", fall_offset);
        if (reset_high_width < 3.225 || reset_high_width > 3.245) $fatal(1, "physical CLKOUT2 high width %0.6f ns, expected 3.233333", reset_high_width);
        $display("PLLA_STATIC_PERIODS_PASS C0=%0.6f C1=%0.6f C2=%0.6f C3=%0.6f C4=%0.6f C5=%0.6f ns", period0,period1,period2,period3,period4,period5);
        $display("PLLA_STATIC_DUTY_PASS C2_rise_offset=%0.6f ns C2_fall_offset=%0.6f ns C2_high=%0.6f ns", rise_offset,fall_offset,reset_high_width);
        $display("TB_PLLA_STATIC_DUTY_PASS (PLLA model only; PLL_INIT/MDRP/hardware initialization not tested)");
        $finish;
    end

    initial begin
        #70000;
        $fatal(1, "PLLA static duty model watchdog timeout");
    end
endmodule
