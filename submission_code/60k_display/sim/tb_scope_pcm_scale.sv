`timescale 1ns/1ps
module tb_scope_pcm_scale;
    reg clk = 1'b0;
    reg reset = 1'b1;
    reg blank = 1'b1;
    reg frame_start = 1'b0;
    reg samp_we = 1'b0;
    reg [15:0] samp_l = 16'd0, samp_r = 16'd0;
    reg [9:0] wav_addr = 10'd0;
    reg [12:0] lis_addr = 13'd0;
    wire [15:0] wav_l, wav_r, lis_new, lis_old;
    wire dbg_busy;
    integer n, j, setbits, exp_x0, exp_x1, exp_y, exp_word;
    integer lis_min_y, lis_max_y, lis_y, lis_x, lis_word;
    integer bitmap_fd, bitmap_pixel;
    integer row_run, max_top_run, max_bottom_run;
    integer ramp_off, expected_rd;
    integer checked_ring_reads = 0;
    integer cycle_count = 0, frame_begin_cycle, frame_finish_cycle, max_frame_cycles = 0;
    reg ramp_monitor = 1'b0;
    reg [15:0] exp_mask;
    real tau;
    reg signed [15:0] vl, vr;
    reg signed [15:0] prev_l_end, prev_r_end;
    reg have_prev_end = 1'b0;
    function signed [15:0] round_axis_ref(input signed [15:0] value, input [3:0] shift);
        reg [16:0] magnitude;
        reg [16:0] rounded_magnitude;
        begin
            magnitude = value[15] ? (17'd0 - {1'b0, value[15:0]}) : {1'b0, value[15:0]};
            rounded_magnitude = (magnitude + (17'd1 << (shift - 1'b1))) >> shift;
            round_axis_ref = value[15] ? -$signed(rounded_magnitude[15:0]) :
                                         $signed(rounded_magnitude[15:0]);
        end
    endfunction
    always #5 clk = ~clk;
    always @(posedge clk) cycle_count <= cycle_count + 1;
    always @(posedge clk) begin
        if (reset || frame_start) begin
            have_prev_end <= 1'b0;
        end else if (dut.fst == dut.S_EN_E) begin
            if (have_prev_end &&
                (dut.acc_lmax < prev_l_end || dut.acc_lmin > prev_l_end ||
                 dut.acc_rmax < prev_r_end || dut.acc_rmin > prev_r_end))
                $fatal(1, "adjacent envelope column omitted prior endpoint at col=%0d", dut.ecol);
            prev_l_end <= dut.slq;
            prev_r_end <= dut.srq;
            have_prev_end <= 1'b1;
        end
        if (ramp_monitor && dut.fst == dut.S_EN_C) begin
            expected_rd = (dut.ws + (dut.ecol * 2) + dut.esub) & 2047;
            if (dut.rd_idx !== expected_rd[10:0])
                $fatal(1, "envelope address sequence mismatch col=%0d sub=%0d got=%0d expected=%0d",
                       dut.ecol, dut.esub, dut.rd_idx, expected_rd);
            if (dut.rd_l !== dut.ring_l[expected_rd] || dut.rd_r !== dut.ring_r[expected_rd])
                $fatal(1, "ring capture was stale at address %0d", expected_rd);
            checked_ring_reads = checked_ring_reads + 1;
        end
    end
    scope_buffers dut (
        .clk(clk), .reset(reset), .blank(blank), .frame_start(frame_start),
        .samp_we(samp_we), .samp_l(samp_l), .samp_r(samp_r),
        .wav_addr(wav_addr), .wav_l(wav_l), .wav_r(wav_r),
        .lis_addr(lis_addr), .lis_new(lis_new), .lis_old(lis_old),
        .lis_scan_valid(1'b0), .lis_scan_row_start(1'b0),
        .lis_scan_row(9'd0), .lis_scan_col(5'd0),
        .ddr_calibration_ready(1'b0), .ddr_calibration_good(1'b0),
        .ddr_bitmap_ready(), .ddr_bitmap_error(),
        .ddr_req_valid(), .ddr_req_ready(1'b0), .ddr_req_write(),
        .ddr_req_addr(), .ddr_req_wdata(), .ddr_req_wmask(),
        .ddr_rsp_valid(1'b0), .ddr_rsp_data(128'd0),
        .dbg_busy(dbg_busy)
    );
    task push_sample(input signed [15:0] l, input signed [15:0] r);
        begin
            @(negedge clk); samp_l = l; samp_r = r; samp_we = 1'b1;
            @(negedge clk); samp_we = 1'b0;
            repeat (3) @(negedge clk);
        end
    endtask
    task process_frame;
        begin
            @(negedge clk); frame_begin_cycle = cycle_count; frame_start = 1'b1;
            @(negedge clk); frame_start = 1'b0;
            wait (dut.fst == dut.S_DONE);
            frame_finish_cycle = cycle_count;
            if ((frame_finish_cycle - frame_begin_cycle) > 99000)
                $fatal(1, "scope update exceeded the 99k-cycle blank budget: %0d clocks",
                       frame_finish_cycle - frame_begin_cycle);
            if ((frame_finish_cycle - frame_begin_cycle) > max_frame_cycles)
                max_frame_cycles = frame_finish_cycle - frame_begin_cycle;
            repeat (2) @(negedge clk);
            blank = 1'b0;
            wait (dut.fst == dut.S_IDLE);
            @(negedge clk); blank = 1'b1;
        end
    endtask
    task force_plane_write(input [12:0] address, input [15:0] value);
        reg saved_plane;
        begin
            saved_plane = dut.plane_sel;
            @(negedge clk);
            force dut.fsm_active = 1'b1;
            force dut.plane_sel = 1'b1;
            force dut.lis_we = 1'b1;
            force dut.lis_wa = address;
            force dut.lis_wd = value;
            @(posedge clk); #1;
            release dut.lis_we;
            release dut.lis_wa;
            release dut.lis_wd;
            release dut.plane_sel;
            release dut.fsm_active;
            dut.plane_sel = saved_plane;
            @(negedge clk);
        end
    endtask
    initial begin
        repeat (4) @(negedge clk);
        reset = 1'b0;
        if ($signed(dut.sat8(16'sd32767)) != 127 ||
            $signed(dut.sat8(-16'sd32768)) != -128 ||
            $signed(dut.sat8(16'sd12000)) != 46 ||
            $signed(dut.sat8(-16'sd12000)) != -47)
            $fatal(1, "PCM16 envelope scaling/sign/saturation mismatch");
        if (dut.lis_y_axis(16'sd32767, 4'd0) != 18'sd65534 ||
            dut.lis_y_axis(-16'sd32768, 4'd0) != -18'sd65536)
            $fatal(1, "gsh=0 vertical doubled-sample guard overflowed");
        // The exact 90 s board-test tone pair, reduced to one complete ring.
        for (n = 0; n < 2048; n = n + 1) begin
            tau = 6.283185307179586 * n / 100.0;
            vl = $rtoi(12000.0 * $sin(tau * 440.0 / 44100.0 * 100.0));
            vr = $rtoi(12000.0 * $sin(tau * 659.255 / 44100.0 * 100.0));
            push_sample(vl, vr);
        end
        process_frame();
        if (dut.gsh != 4'd8 || dut.pk_snap < 16'd11990 || dut.pk_snap > 16'd12000)
            $fatal(1, "12000-count stereo tone selected unexpected Liss gain: gsh=%0d peak=%0d",
                   dut.gsh, dut.pk_snap);
        if (dut.laddr(13'sd240, 13'sd204) != 13'd4095 ||
            dut.laddr(13'sd256, 13'sd204) != 13'd4096 ||
            dut.laddr(13'sd304, 13'sd359) != 13'd7199)
            $fatal(1, "dense Liss address mapping failed at bank/plane boundaries");
        lis_min_y = 360;
        lis_max_y = -1;
        for (lis_y = 0; lis_y < 360; lis_y = lis_y + 1) begin
            for (lis_x = 0; lis_x < 320; lis_x = lis_x + 1) begin
                lis_word = lis_y * 20 + (lis_x >> 4);
                if ((lis_word < 4096 ? dut.lis_p1_lo[lis_word] : dut.lis_p1_hi[lis_word-4096])
                    & (16'd1 << (lis_x & 15))) begin
                    if (lis_y < lis_min_y) lis_min_y = lis_y;
                    if (lis_y > lis_max_y) lis_max_y = lis_y;
                end
            end
        end
        if (lis_min_y > 92 || lis_max_y < 268)
            $fatal(1, "12000-count Lissajous vertically clipped/flattened: rows %0d..%0d",
                   lis_min_y, lis_max_y);
        max_top_run = 0;
        max_bottom_run = 0;
        row_run = 0;
        for (lis_x = 0; lis_x <= 320; lis_x = lis_x + 1) begin
            if (lis_x < 320) begin
                lis_word = lis_min_y * 20 + (lis_x >> 4);
                bitmap_pixel = ((lis_word < 4096 ? dut.lis_p1_lo[lis_word] :
                                 dut.lis_p1_hi[lis_word-4096]) &
                                (16'd1 << (lis_x & 15))) ? 1 : 0;
            end else bitmap_pixel = 0;
            if (bitmap_pixel != 0) row_run = row_run + 1;
            else begin
                if (row_run > max_top_run) max_top_run = row_run;
                row_run = 0;
            end
        end
        row_run = 0;
        for (lis_x = 0; lis_x <= 320; lis_x = lis_x + 1) begin
            if (lis_x < 320) begin
                lis_word = lis_max_y * 20 + (lis_x >> 4);
                bitmap_pixel = ((lis_word < 4096 ? dut.lis_p1_lo[lis_word] :
                                 dut.lis_p1_hi[lis_word-4096]) &
                                (16'd1 << (lis_x & 15))) ? 1 : 0;
            end else bitmap_pixel = 0;
            if (bitmap_pixel != 0) row_run = row_run + 1;
            else begin
                if (row_run > max_bottom_run) max_bottom_run = row_run;
                row_run = 0;
            end
        end
        if (max_top_run > 12 || max_bottom_run > 8)
            $fatal(1, "12000-count Liss peak row too flat: top=%0d bottom=%0d pixels",
                   max_top_run, max_bottom_run);
        bitmap_fd = $fopen("lissajous_12000.pgm", "w");
        if (bitmap_fd == 0) $fatal(1, "cannot create Lissajous bitmap diagnostic");
        $fwrite(bitmap_fd, "P2\n640 360\n255\n");
        for (lis_y = 0; lis_y < 360; lis_y = lis_y + 1) begin
            for (lis_x = 0; lis_x < 320; lis_x = lis_x + 1) begin
                lis_word = lis_y * 20 + (lis_x >> 4);
                bitmap_pixel = ((lis_word < 4096 ? dut.lis_p1_lo[lis_word] :
                                 dut.lis_p1_hi[lis_word-4096]) &
                                (16'd1 << (lis_x & 15))) ? 255 : 0;
                $fwrite(bitmap_fd, "%0d %0d ", bitmap_pixel, bitmap_pixel);
            end
            $fwrite(bitmap_fd, "\n");
        end
        $fclose(bitmap_fd);
        $display("PASS 12000-count Liss gain=%0d peak=%0d, rows=%0d..%0d, peak runs=%0d/%0d pixels",
                 dut.gsh, dut.pk_snap, lis_min_y, lis_max_y, max_top_run, max_bottom_run);
        for (j = 0; j < 640; j = j + 1) begin
            if ($signed(dut.env_l[j][15:8]) > 47 ||
                $signed(dut.env_l[j][7:0]) < -47 ||
                $signed(dut.env_r[j][15:8]) > 47 ||
                $signed(dut.env_r[j][7:0]) < -47)
                $fatal(1, "12000-count waveform escaped expected envelope at column %0d", j);
        end
        setbits = 0;
        for (j = 0; j < 4096; j = j + 1)
            setbits = setbits + $countones(dut.lis_p1_lo[j]);
        if (setbits < 32) $fatal(1, "continuous-tone Lissajous plane is empty");
        for (j = 0; j < 4096; j = j + 1)
            if ((^dut.lis_p1_lo[j]) === 1'bx)
                $fatal(1, "uninitialized Lissajous word %0d", j);
        for (j = 0; j < 4096; j = j + 1)
            if ((^dut.lis_p1_hi[j]) === 1'bx)
                $fatal(1, "uninitialized Lissajous high-bank word %0d", j);
        // Full-scale extrema must remain signed and in range.
        for (n = 0; n < 2048; n = n + 1)
            push_sample((n[0] ? -16'sd32768 : 16'sd32767),
                        (n[0] ?  16'sd32767 : -16'sd32768));
        process_frame();
        if ($signed(dut.env_l[0][15:8]) != 127 ||
            $signed(dut.env_l[0][7:0]) != -128 ||
            $signed(dut.env_r[0][15:8]) != 127 ||
            $signed(dut.env_r[0][7:0]) != -128)
            $fatal(1, "full-scale PCM16 envelope clipped or wrapped");

        // A silent frame must clear the newly selected plane and produce no
        // center-dot writes; the prior frame remains isolated in the other.
        force_plane_write(13'd7199, 16'hFFFF);
        for (n = 0; n < 2048; n = n + 1) push_sample(16'sd0, 16'sd0);
        process_frame();
        for (j = 0; j < 4096; j = j + 1)
            if (dut.lis_p1_lo[j] !== 16'd0)
                $fatal(1, "silent-frame stale Lissajous pixel at low word %0d", j);
        for (j = 0; j < 4096; j = j + 1)
            if (dut.lis_p1_hi[j] !== 16'd0)
                $fatal(1, "silent-frame stale Lissajous pixel at high word %0d", j);

        // Exercise repeated same-word pixels through the real FSM and inferred
        // RAM templates. The points differ by one pixel at the active AGC gain.
        for (n = 0; n < 2048; n = n + 1)
            push_sample((n[0] ? 16'sd6024 : 16'sd5000), 16'sd5000);
        process_frame();
        exp_x0 = 160 + round_axis_ref(16'sd5000, dut.gsh);
        exp_x1 = 160 + round_axis_ref(16'sd6024, dut.gsh);
        exp_y = 180 - round_axis_ref(16'sd5000, dut.gsh - 4'd1);
        if ((exp_x0 >> 4) != (exp_x1 >> 4))
            $fatal(1, "test vectors no longer target one Lissajous word at AGC shift %0d", dut.gsh);
        exp_word = exp_y * 20 + (exp_x0 >> 4);
        exp_mask = (16'd1 << (exp_x0 & 15)) | (16'd1 << (exp_x1 & 15));
        if (exp_word < 4096) begin
            if ((dut.lis_p0_lo[exp_word] & exp_mask) != exp_mask)
                $fatal(1, "real Lissajous same-word bits lost: word=%0d mask=%h actual=%h",
                       exp_word, exp_mask, dut.lis_p0_lo[exp_word]);
        end else begin
            if ((dut.lis_p0_hi[exp_word-4096] & exp_mask) != exp_mask)
                $fatal(1, "real Lissajous same-word bits lost: word=%0d mask=%h actual=%h",
                       exp_word, exp_mask, dut.lis_p0_hi[exp_word-4096]);
        end

        // Deterministic circular-ramp vector. Its most recent rising trigger
        // in the safe scan interval is offset 300 from wptr_snapshot-1664;
        // the 1280-sample plot window ends at wptr_snapshot-85. The final
        // address of the full-ring AGC scan carries the unique L peak.
        for (n = 0; n < 2048; n = n + 1) begin
            ramp_off = (n + 2048 - 384) & 2047;
            vl = (n * 4) - 4000;
            if (n == 683) vl = -25000;
            vr = ((ramp_off < 100) || ((ramp_off >= 200) && (ramp_off < 300)))
                 ? -16'sd5000 : 16'sd5000;
            push_sample(vl, vr);
        end
        if (dut.wptr != 0) $fatal(1, "ramp test expects ring pointer at zero");
        checked_ring_reads = 0;
        ramp_monitor = 1'b1;
        process_frame();
        ramp_monitor = 1'b0;
        if (dut.wptr_snap != 0 || dut.ws != 11'd684)
            $fatal(1, "safe trigger/window origin mismatch snap=%0d ws=%0d", dut.wptr_snap, dut.ws);
        if (dut.ws + 11'd1279 != 11'd1963)
            $fatal(1, "1280-sample plot window crossed the live write pointer");
        if (checked_ring_reads != 2048)
            $fatal(1, "full-ring address/data checks incomplete: %0d", checked_ring_reads);
        if (dut.pk_l != 16'd25000 || dut.pk_snap != 16'd25000)
            $fatal(1, "last full-ring sample was omitted from AGC peak: pk_l=%0d snap=%0d",
                   dut.pk_l, dut.pk_snap);
        for (j = 1; j < 640; j = j + 1)
            if ($signed(dut.env_l[j][15:8]) < $signed(dut.env_l[j-1][15:8]) ||
                $signed(dut.env_l[j][7:0]) < $signed(dut.env_l[j-1][7:0]))
                $fatal(1, "ramp waveform reversed at column %0d", j);

        // Exercise real inferred-bank write ports at the low/high split and
        // the final word in row 359; repeated writes retain prior bits as RMW.
        force_plane_write(13'd4095, 16'd0);
        force_plane_write(13'd4096, 16'd0);
        force_plane_write(13'd7199, 16'd0);
        force_plane_write(13'd4095, 16'h0001);
        force_plane_write(13'd4095, 16'h8001);
        force_plane_write(13'd4096, 16'h0001);
        force_plane_write(13'd4096, 16'h8001);
        force_plane_write(13'd7199, 16'h0001);
        force_plane_write(13'd7199, 16'h8001);
        if (dut.lis_p1_lo[4095] !== 16'h8001 ||
            dut.lis_p1_hi[0] !== 16'h8001 ||
            dut.lis_p1_hi[3103] !== 16'h8001)
            $fatal(1, "dense Liss bank/RMW boundary write failed");

        $display("PASS scope scale/overlap, dense Liss address/banks/RMW, safe window, read alignment, final AGC peak, max frame=%0d clocks",
                 max_frame_cycles);
        $finish;
    end
    initial begin
        #200000000;
        $fatal(1, "timeout");
    end
endmodule
