`timescale 1ns/1ps
// Ideal-clock restart coverage for the DVI serializer reset boundary.
// This models clock stoppage and phase restart; it does not model PLLA/PLL_INIT
// or certify silicon recovery/removal timing.
module tb_hdmi_serializer_restart;
    reg pixel_clk = 1'b0;
    reg serial_clk = 1'b0;
    reg reset_phase_clk = 1'b0;
    reg pixel_enable = 1'b1;
    reg serial_enable = 1'b1;
    reg phase_enable = 1'b1;
    reg external_reset = 1'b1;
    reg gsr_i = 1'b0;
    reg den = 1'b0;
    reg hsync = 1'b1;
    reg vsync = 1'b0;
    reg [23:0] rgb = 24'd0;
    wire pixel_reset;
    wire [1:0] tmds_clk;
    wire [1:0] lane0, lane1, lane2;
    wire [9:0] sym0, sym1, sym2;
    reg [79:0] samples [0:2];
    reg [9:0] expected [0:2];
    integer lane;
    integer phase_edge_count = 0;
    GSR GSR(.GSRI(gsr_i));

    always #3.333333 pixel_clk = pixel_enable ? ~pixel_clk : 1'b0;
    always #0.666667 serial_clk = serial_enable ? ~serial_clk : 1'b0;
    // Model the physical PLLA CLKOUT2 duty trim: rising edge +100 ps,
    // falling edge aligned to pixel_clk (high width 3.233333 ns).
    initial begin
        #3.433;
        forever begin
            if (phase_enable) reset_phase_clk = 1'b1;
            else reset_phase_clk = 1'b0;
            #3.233 reset_phase_clk = 1'b0;
            #3.433;
        end
    end
    always @(posedge reset_phase_clk) phase_edge_count = phase_edge_count + 1;

    reset_sync pixel_reset_sync(.clk(pixel_clk), .async_reset(external_reset), .reset(pixel_reset));
    dvi_tx_top dut(.pixel_clock(pixel_clk), .ddr_bit_clock(serial_clk), .reset_phase_clock(reset_phase_clk), .reset(pixel_reset),
        .den(den), .hsync(hsync), .vsync(vsync), .pixel_data(rgb),
        .tmds_clk(tmds_clk), .tmds_d0(lane0), .tmds_d1(lane1), .tmds_d2(lane2));

    assign sym0 = dut.gen_enc[0].dvi_tx_tmds_enc_inst.tmds;
    assign sym1 = dut.gen_enc[1].dvi_tx_tmds_enc_inst.tmds;
    assign sym2 = dut.gen_enc[2].dvi_tx_tmds_enc_inst.tmds;

    task automatic check_all_resets(input reg expected_reset, input [255:0] tag_text);
        begin
            if (dut.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser !== expected_reset ||
                dut.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser !== expected_reset ||
                dut.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser !== expected_reset)
                $fatal(1, "%0s: per-lane serializer RESET mismatch %b%b%b expected %b",
                    tag_text,
                    dut.gen_enc[0].dvi_tx_tmds_phy_inst.reset_to_oser,
                    dut.gen_enc[1].dvi_tx_tmds_phy_inst.reset_to_oser,
                    dut.gen_enc[2].dvi_tx_tmds_phy_inst.reset_to_oser, expected_reset);
        end
    endtask

    task automatic check_release_sequence(input [255:0] tag_text);
        begin
            if (pixel_reset !== 1'b1) $fatal(1, "%0s: upstream reset not asserted before release", tag_text);
            repeat (2) begin
                @(posedge pixel_clk); #0.01;
                if (pixel_reset !== 1'b1) $fatal(1, "%0s: upstream reset released before edge 3", tag_text);
            end
            @(posedge pixel_clk); #0.01;
            if (pixel_reset !== 1'b0) $fatal(1, "%0s: upstream reset did not release on edge 3", tag_text);
            repeat (2) begin
                @(posedge reset_phase_clk); #0.01;
                check_all_resets(1'b1, tag_text);
            end
            @(posedge reset_phase_clk); #0.01;
            check_all_resets(1'b0, tag_text);
        end
    endtask

    task automatic check_recovered_control_and_serial;
        integer found;
        integer bit_index;
        integer base;
        begin
            repeat (8) @(posedge pixel_clk);
            #0.01;
            expected[0] = 10'b0010101011; // control 01: hsync=1, vsync=0
            expected[1] = 10'b1101010100; // control 00
            expected[2] = 10'b1101010100; // control 00
            if (sym0 !== expected[0] || sym1 !== expected[1] || sym2 !== expected[2])
                $fatal(1, "TMDS control-word recovery mismatch: %010b %010b %010b",
                    sym0, sym1, sym2);

            for (bit_index=0; bit_index<80; bit_index=bit_index+1) begin
                @(posedge serial_clk); #0.01;
                samples[0][bit_index] = lane0[1];
                samples[1][bit_index] = lane1[1];
                samples[2][bit_index] = lane2[1];
                @(negedge serial_clk); #0.01;
                bit_index = bit_index + 1;
                samples[0][bit_index] = lane0[1];
                samples[1][bit_index] = lane1[1];
                samples[2][bit_index] = lane2[1];
            end
            for (lane=0; lane<3; lane=lane+1) begin
                found = 0;
                for (base=0; base<=70; base=base+1) begin
                    if (samples[lane][base +: 10] === expected[lane]) found=1;
                end
                if (!found) $fatal(1, "serialized control word missing after restart on lane %0d", lane);
            end
        end
    endtask

    task automatic stop_both_clocks;
        begin
            @(negedge pixel_clk);
            pixel_enable = 1'b0;
            @(negedge serial_clk);
            serial_enable = 1'b0;
            #1;
        end
    endtask

    task automatic start_both_clocks;
        begin
            serial_enable = 1'b1;
            pixel_enable = 1'b1;
        end
    endtask

    task automatic stop_phase_clock;
        begin
            @(negedge reset_phase_clk);
            phase_enable = 1'b0;
            #0.01;
        end
    endtask

    task automatic start_phase_clock;
        begin
            phase_enable = 1'b1;
        end
    endtask

    always @(lane0 or lane1 or lane2 or tmds_clk) begin
        #0.001;
        if ((^lane0 !== 1'bx) && lane0[1] !== ~lane0[0]) $fatal(1, "lane0 differential mismatch");
        if ((^lane1 !== 1'bx) && lane1[1] !== ~lane1[0]) $fatal(1, "lane1 differential mismatch");
        if ((^lane2 !== 1'bx) && lane2[1] !== ~lane2[0]) $fatal(1, "lane2 differential mismatch");
        if ((^tmds_clk !== 1'bx) && tmds_clk[1] !== ~tmds_clk[0]) $fatal(1, "clock differential mismatch");
    end

    initial begin
        #20 gsr_i = 1'b1;
        repeat (5) @(posedge pixel_clk);
        #0.01;
        if (pixel_reset !== 1'b1) $fatal(1, "initial external reset was not active");
        external_reset = 1'b0;
        check_release_sequence("initial release");
        check_recovered_control_and_serial();

        // Gate only the reset phase clock while pixel and serial clocks keep
        // running. Async assertion must reach every OSER10 RESET immediately;
        // release of pixel_reset cannot release serializers without phase edges.
        stop_phase_clock();
        if (reset_phase_clk !== 1'b0) $fatal(1, "phase clock gate did not stop low");
        check_all_resets(1'b0, "before independently gated phase clock");
        lane = phase_edge_count;
        external_reset = 1'b1;
        #0.01;
        if (pixel_reset !== 1'b1) $fatal(1, "upstream reset did not assert asynchronously");
        check_all_resets(1'b1, "asynchronous assertion without phase edge");
        external_reset = 1'b0;
        repeat (3) @(posedge pixel_clk);
        #0.01;
        if (pixel_reset !== 1'b0) $fatal(1, "upstream pixel reset did not release while phase clock was gated");
        if (phase_edge_count != lane) $fatal(1, "gated phase clock had unexpected rising edges");
        check_all_resets(1'b1, "serializer held reset while phase clock gated");
        start_phase_clock();
        repeat (2) begin
            @(posedge reset_phase_clk); #0.01;
            check_all_resets(1'b1, "phase-clock release edge before edge 3");
        end
        @(posedge reset_phase_clk); #0.01;
        check_all_resets(1'b0, "third phase-clock release edge");
        check_recovered_control_and_serial();

        // Stop pixel and serial clocks as well, assert all resets with no
        // pixel sampling edge, then restart and revalidate framing on all lanes.
        stop_both_clocks();
        stop_phase_clock();
        if (pixel_clk !== 1'b0 || serial_clk !== 1'b0 || reset_phase_clk !== 1'b0)
            $fatal(1, "clock gates did not stop low");
        external_reset = 1'b1;
        #0.01;
        if (pixel_reset !== 1'b1) $fatal(1, "upstream reset did not assert with clocks stopped");
        check_all_resets(1'b1, "all clocks stopped asynchronous assertion");
        external_reset = 1'b0;
        start_both_clocks();
        start_phase_clock();
        check_release_sequence("all-clock restart release");
        check_recovered_control_and_serial();

        // A second reset assertion while clocks run checks sampled assertion,
        // all lanes, and another complete recovery after a short async pulse.
        #1 external_reset = 1'b1;
        #0.01;
        if (pixel_reset !== 1'b1) $fatal(1, "running-clock async assertion failed");
        check_all_resets(1'b1, "running-clock asynchronous assertion");
        @(posedge pixel_clk); #0.01;
        check_all_resets(1'b1, "running-clock assertion remains active");
        external_reset = 1'b0;
        check_release_sequence("second running-clock release");
        check_recovered_control_and_serial();

        $display("TB_HDMI_SERIALIZER_RESTART_PASS independent phase-clock gating, asynchronous all-lane assertion, three phase-edge release, stopped-clock restart, control words and serialized recovery checked");
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "serializer restart watchdog timeout");
    end
endmodule
