`timescale 1ns/1ps
module tb_hdmi_link;
    reg sys_clk = 0;
    reg external_reset = 1;
    reg gsr_i = 0;
    reg pixel_clk = 0;
    reg reset_phase_clk = 0;
    reg serial_clk = 0;
    wire pixel_reset;
    wire [13:0] hp, vp, px, py;
    wire vsync, hsync, den, line_start;
    reg [23:0] rgb;
    wire [1:0] tclk, td0, td1, td2;
    real target_pixel_mhz = 150.0;
    real target_serial_mhz = 750.0;
    real pix_period0, pix_period1, ser_period0, ser_period1;
    real pixel_mhz_meas, serial_mhz_meas;
    integer frame_de = 0, frame_hsync = 0, frame_vsync = 0;
    integer frame_count = 0;
    integer active_pixels = 0, hs_total = 0, vs_total = 0;
    integer last_active = 0, last_hs = 0, last_vs = 0;
    reg frame_started = 0;
    reg symbol_match;
    GSR GSR(.GSRI(gsr_i));
    integer diff_checks = 0;
    integer bit_sample_count = 0;
    reg [511:0] serial_bits;
    reg [9:0] expected_symbol;
    integer j, k, found_symbol;
    integer fclk_rises_per_pixel = 0;
    integer run_serial_count = 0;

    always #10 sys_clk = ~sys_clk;
    always #(500.0/target_pixel_mhz) pixel_clk = ~pixel_clk;
    // Ideal physical CLKOUT2 reset clock: delay only rising edges by 100 ps.
    // The falling edge stays aligned with pixel_clk, matching duty trim.
    always @(posedge pixel_clk) begin
        #0.100 reset_phase_clk = 1'b1;
        #3.233 reset_phase_clk = 1'b0;
    end
    always #(500.0/target_serial_mhz) serial_clk = ~serial_clk;
    // Ideal testbench clocks isolate DVI/TMDS/OSER10 behavior from PLLA.
    // PLL mapping/configuration is checked statically by run_hdmi_sim.ps1; no PLL silicon claim is made here.
    reset_sync pixel_reset_sync(.clk(pixel_clk), .async_reset(external_reset), .reset(pixel_reset));
    video_timing_ctrl timing(.pixel_clock(pixel_clk), .reset(pixel_reset), .ext_sync(1'b0),
        .timing_h_pos(hp), .timing_v_pos(vp), .pixel_x(px), .pixel_y(py),
        .video_vsync(vsync), .video_hsync(hsync), .video_den(den), .video_line_start(line_start));

    // Simulation-only color bars exercise real TMDS encoders and OSER10 lanes.
    always @* begin
        if (!den) rgb = 24'h000000;
        else case (px[10:8])
            3'd0: rgb = 24'hffffff;
            3'd1: rgb = 24'hffff00;
            3'd2: rgb = 24'h00ffff;
            3'd3: rgb = 24'h00ff00;
            3'd4: rgb = 24'hff00ff;
            3'd5: rgb = 24'hff0000;
            3'd6: rgb = 24'h0000ff;
            default: rgb = 24'h000000;
        endcase
    end

    dvi_tx_top dvi(.pixel_clock(pixel_clk), .ddr_bit_clock(serial_clk), .reset_phase_clock(reset_phase_clk), .reset(pixel_reset),
        .den(den), .hsync(hsync), .vsync(vsync), .pixel_data(rgb),
        .tmds_clk(tclk), .tmds_d0(td0), .tmds_d1(td1), .tmds_d2(td2));

    initial begin
        if ($value$plusargs("PIXEL_MHZ=%f", target_pixel_mhz) == 0) target_pixel_mhz = 150;
        if ($value$plusargs("SERIAL_MHZ=%f", target_serial_mhz) == 0) target_serial_mhz = 750;
        serial_bits = 0;
        #100 gsr_i = 1;
        #100;
        if (target_pixel_mhz <= 0 || target_serial_mhz <= 0) $fatal(1, "invalid expected clock frequency");
        external_reset = 0;
        $display("IDEAL_CLOCKS pixel target=%0.3f MHz serial target=%0.3f MHz (PLL is not instantiated in this timing test)", target_pixel_mhz, target_serial_mhz);
        repeat (4) @(posedge pixel_clk);
        #0.01;
        if (pixel_reset !== 1'b0) $fatal(1, "pixel reset did not release after 3 pixel clocks");

        @(posedge pixel_clk); #0.01; pix_period0 = $realtime;
        repeat (20) @(posedge pixel_clk);
        #0.01; pix_period1 = $realtime;
        pixel_mhz_meas = 20000.0 / (pix_period1 - pix_period0);
        if ((pixel_mhz_meas < target_pixel_mhz*0.99) || (pixel_mhz_meas > target_pixel_mhz*1.01))
            $fatal(1, "pixel clock measured %0.3f MHz; expected %0.3f MHz", pixel_mhz_meas, target_pixel_mhz);

        @(posedge serial_clk); #0.01; ser_period0 = $realtime;
        repeat (20) @(posedge serial_clk);
        #0.01; ser_period1 = $realtime;
        serial_mhz_meas = 20000.0 / (ser_period1 - ser_period0);
        if ((serial_mhz_meas < target_serial_mhz*0.99) || (serial_mhz_meas > target_serial_mhz*1.01))
            $fatal(1, "serial clock measured %0.3f MHz; expected %0.3f MHz", serial_mhz_meas, target_serial_mhz);
        if (serial_mhz_meas < pixel_mhz_meas*4.95 || serial_mhz_meas > pixel_mhz_meas*5.05)
            $fatal(1, "serial/pixel ratio is not 5:1: %0.4f", serial_mhz_meas/pixel_mhz_meas);
        $display("CLOCK_PASS pixel=%0.3f MHz serial=%0.3f MHz ratio=%0.4f", pixel_mhz_meas, serial_mhz_meas, serial_mhz_meas/pixel_mhz_meas);

        // The phase-clocked chain asserts asynchronously and releases on exactly
        // three rising edges after the upstream pixel reset has released.
        #3 external_reset = 1;
        #0.01;
        if (pixel_reset !== 1'b1) $fatal(1, "pixel reset did not assert asynchronously");
        if (dvi.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1 ||
            dvi.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1 ||
            dvi.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1)
            $fatal(1, "serializer reset did not assert asynchronously without a pixel edge");
        external_reset = 0;
        repeat (2) begin
            @(posedge pixel_clk); #0.01;
            if (pixel_reset !== 1'b1) $fatal(1, "pixel reset released before 3 pixel edges");
        end
        @(posedge pixel_clk); #0.01;
        if (pixel_reset !== 1'b0) $fatal(1, "pixel reset did not release on its third edge");
        repeat (2) begin
            @(posedge reset_phase_clk); #0.01;
            if (dvi.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1 ||
                dvi.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1 ||
                dvi.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1)
                $fatal(1, "serializer reset released before the third phase-clock edge");
        end
        @(posedge reset_phase_clk); #0.01;
        if (dvi.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b0 ||
            dvi.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b0 ||
            dvi.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b0)
            $fatal(1, "serializer reset did not release on the third phase-clock edge");
        external_reset = 1;
        #0.01;
        if (pixel_reset !== 1'b1) $fatal(1, "second asynchronous reset assertion failed");
        if (dvi.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1 ||
            dvi.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1 ||
            dvi.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b1)
            $fatal(1, "second serializer reset assertion was not asynchronous");
        external_reset = 0;
        repeat (4) @(posedge pixel_clk);
        repeat (3) @(posedge reset_phase_clk);
        #0.01;
        if (pixel_reset !== 1'b0 || dvi.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b0 ||
            dvi.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b0 ||
            dvi.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser !== 1'b0)
            $fatal(1, "second 3-phase-edge reset release failed");
        $display("RESET_PASS asynchronous assertion and two exact 3-phase-edge releases");

        // Check stable encoded words against actual serialized output in the vendor OSER10 model.
        wait (den && hp == 14'd400 && vp == 14'd100);
        repeat (8) @(posedge pixel_clk);
        #0.01;
        expected_symbol = dvi.gen_enc[0].dvi_tx_tmds_enc_inst.tmds;
        bit_sample_count = 0;
        repeat (40) begin
            @(posedge serial_clk); #0.01; serial_bits[bit_sample_count] = td0[1]; bit_sample_count = bit_sample_count+1;
            @(negedge serial_clk); #0.01; serial_bits[bit_sample_count] = td0[1]; bit_sample_count = bit_sample_count+1;
        end
        found_symbol = 0;
        for (j=0; j<=bit_sample_count-10; j=j+1) begin
            symbol_match = 1;
            for (k=0; k<10; k=k+1)
                if (serial_bits[j+k] !== expected_symbol[k]) symbol_match = 0;
            if (symbol_match) found_symbol=1;
        end
        if (!found_symbol) $fatal(1, "OSER10 serial stream did not contain encoder symbol %010b", expected_symbol);
        $display("SERIAL_PASS OSER10 serialized TMDS symbol %010b appears on differential data lane", expected_symbol);

        // Wait for a complete default 2200x1125 timing frame and count exact DE/sync totals.
        wait (frame_count >= 1);
        if (last_active != 1920*1080) $fatal(1, "frame DE count %0d, expected 2073600", last_active);
        if (last_hs != 44*1125) $fatal(1, "frame HSYNC count %0d, expected 49500", last_hs);
        if (last_vs != 5*2200) $fatal(1, "frame VSYNC count %0d, expected 11000", last_vs);
        $display("FRAME_PASS pixels=%0d hsync=%0d vsync=%0d", last_active, last_hs, last_vs);
        if (diff_checks < 100) $fatal(1, "insufficient differential output checks: %0d", diff_checks);
        $display("DIFF_PASS checked %0d differential transitions", diff_checks);
        $display("TB_HDMI_LINK_PASS");
        $finish;
    end

    always @(posedge pixel_clk) begin
        if (pixel_reset) begin
            frame_started = 0; active_pixels = 0; hs_total = 0; vs_total = 0;
        end else begin
            if (hp == 0 && vp == 0) begin
                if (frame_started) begin
                    last_active = active_pixels; last_hs = hs_total; last_vs = vs_total;
                    frame_count = frame_count + 1;
                    $display("FRAME_BOUNDARY %0d at %0t ns", frame_count, $realtime);
                end
                frame_started = 1;
                active_pixels = 0; hs_total = 0; vs_total = 0;
            end
            if (den) active_pixels = active_pixels + 1;
            if (hsync) hs_total = hs_total + 1;
            if (vsync) vs_total = vs_total + 1;
        end
    end

    always @(posedge serial_clk) begin
        if (pixel_clk) fclk_rises_per_pixel = fclk_rises_per_pixel + 1;
    end

    always @(tclk or td0 or td1 or td2) begin
        #0.001;
        if (((^tclk) !== 1'bx) && (tclk[1] === ~tclk[0])) diff_checks = diff_checks + 1;
        if (((^td0) !== 1'bx) && (td0[1] !== ~td0[0])) $fatal(1, "TMDS lane 0 differential polarity mismatch");
        if (((^td1) !== 1'bx) && (td1[1] !== ~td1[0])) $fatal(1, "TMDS lane 1 differential polarity mismatch");
        if (((^td2) !== 1'bx) && (td2[1] !== ~td2[0])) $fatal(1, "TMDS lane 2 differential polarity mismatch");
    end

    initial begin
        #100000000;
        $fatal(1, "timeout waiting for HDMI link test completion");
    end
endmodule
