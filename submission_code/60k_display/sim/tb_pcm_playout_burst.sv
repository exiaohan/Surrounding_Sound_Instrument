`timescale 1ns/1ps
module tb_pcm_playout_burst #(
    parameter integer SIM_CLK_HZ = 100000,
    parameter integer SAMPLE_RATE = 44100,
    parameter integer FIFO_DEPTH = 4096,
    parameter integer PREFILL_FRAMES = 1664,
    parameter integer LOW_WATERMARK = 1280,
    parameter integer HIGH_WATERMARK = 2048,
    parameter integer JITTER_GUARD = 0,
    parameter integer LOW_GUARD = 896,
    parameter integer HIGH_GUARD = 2944,
    parameter integer LOW_GUARD_EXIT = LOW_GUARD + 448,
    parameter integer HIGH_GUARD_EXIT = HIGH_GUARD - 640,
    parameter integer LOW_GUARD2 = 0,
    parameter integer MAX_TRACE = 32,
    parameter integer PRODUCER_PPM = 100,
    parameter integer TRACE_INSERT_PACKET = 400,
    parameter integer RUN_SECONDS = 8,
    parameter integer FIFO_LEVEL_WIDTH = 13
);
    reg clk = 1'b0;
    // Use a 20 ns period for the actual 50 MHz confirmation. The default
    // reduced clock remains cycle-scaled for fast jitter exploration.
    always #((SIM_CLK_HZ == 50000000) ? 10 : 5) clk = ~clk;

    reg rst_n = 1'b0;
    reg [31:0] fifo [0:FIFO_DEPTH-1];
    integer rd_ptr = 0, wr_ptr = 0, fifo_count = 0;
    integer cycle_count = 0, packet_index = 0, frame_in_packet = 0;
    integer packet_active = 0, next_packet_cycle = 0;
    integer trace_count = 0, trace_intervals [0:MAX_TRACE-1];
    // Per-packet latency: cycle at which the packet's first frame is played
    // minus the cycle at which that frame was pushed.
    integer push_cycle [0:8191];
    integer lat_max = 0, lat_sum_hi = 0, lat_count = 0;
    integer lat_hist [0:15];          // 10 ms bins at SIM_CLK_HZ
    integer lat_bin, lat_now, hist_i;
    integer guard_cycles = 0;
    // +ALLOW_DROP=1 (full-capture replay): a packet that does not fit drops
    // whole, as the RX frame queue does once PCM backpressure fills it.
    integer allow_drop = 0, dropped_packets = 0, packet_drop = 0;
    reg dropped_pkt [0:8191];
    reg [1023:0] trace_path;
    reg push = 1'b0;
    reg [31:0] push_data = 0;
    integer next_sequence = 0, expected_sequence = 0;
    integer played_samples = 0, written_samples = 0;
    integer minimum_active_fifo = FIFO_DEPTH, maximum_active_fifo = 0;
    integer gap_markers = 0, consecutive_underruns = 0;
    integer trace_underflows = 0;
    integer prefill_seen = 0, trace_started = 0, trace_finished = 0;
    integer trace_start_fifo = -1, trace_end_fifo = -1, trace_fifo_delta = 0;
    integer trace_start_pending = 0, trace_complete_pending = 0, recovery_check = 0;
    integer trace_start_written = -1, trace_end_written = -1;
    integer trace_start_played = -1, trace_end_played = -1;
    integer trace_start_cycle = -1, trace_end_cycle = -1;
    reg [63:0] normal_interval_remainder = 0;
    reg [63:0] interval_numerator, interval_denominator, normal_interval;
    reg [31:0] source_rate_ppm;
    integer old_count, old_ready, old_running, old_tick;
    reg [31:0] old_data;
    reg expect_gap = 1'b1;
    reg [FIFO_LEVEL_WIDTH-1:0] fifo_level;
    wire [31:0] m_data = (fifo_count != 0) ? fifo[rd_ptr & (FIFO_DEPTH-1)] : 32'd0;
    wire m_valid = (fifo_count != 0);
    wire m_ready;
    wire [31:0] pcm_l, pcm_r, underrun_count;
    wire pcm_valid, pcm_gap, underrun, stream_active;

    always @* fifo_level = fifo_count;

    pcm_playout #(
        .CLK_HZ(SIM_CLK_HZ), .SAMPLE_RATE(SAMPLE_RATE),
        .PREFILL_FRAMES(PREFILL_FRAMES), .LEVEL_WIDTH(FIFO_LEVEL_WIDTH),
        .PHASE_WIDTH(32), .ADAPTIVE_RATE(1), .RATE_ADJUST(8),
        .LOW_WATERMARK(LOW_WATERMARK), .HIGH_WATERMARK(HIGH_WATERMARK),
        .WATERMARK_HYSTERESIS(64), .JITTER_GUARD(JITTER_GUARD),
        .LOW_GUARD(LOW_GUARD), .HIGH_GUARD(HIGH_GUARD),
        .LOW_GUARD_EXIT(LOW_GUARD_EXIT), .HIGH_GUARD_EXIT(HIGH_GUARD_EXIT),
        .LOW_GUARD2(LOW_GUARD2)
    ) dut (
        .clk(clk), .rst_n(rst_n), .m_data(m_data), .m_gap(1'b0),
        .m_valid(m_valid), .m_ready(m_ready), .fifo_level(fifo_level),
        .pcm_l(pcm_l), .pcm_r(pcm_r), .pcm_valid(pcm_valid),
        .pcm_gap(pcm_gap), .underrun(underrun), .stream_active(stream_active),
        .underrun_count(underrun_count)
    );

    task automatic fail(input [8*200-1:0] message);
        begin
            $display("FAIL %0s cycle=%0d packet=%0d fifo=%0d underruns=%0d",
                     message, cycle_count, packet_index, fifo_count, underrun_count);
            $display("DEBUG ready=%0d running=%0d tick=%0d valid=%0d pcm_gap=%0d pcm_l=%08x pcm_r=%08x mvalid=%0d expect_gap=%0d",
                     old_ready, old_running, old_tick, pcm_valid, pcm_gap,
                     pcm_l, pcm_r, m_valid, expect_gap);
            $fatal(1);
        end
    endtask

    initial begin
        if (!$value$plusargs("TRACE_INTERVALS=%s", trace_path))
            $fatal(1, "missing +TRACE_INTERVALS path");
        if (!$value$plusargs("TRACE_COUNT=%d", trace_count))
            $fatal(1, "missing +TRACE_COUNT");
        if (!$value$plusargs("RECOVERY_CHECK=%d", recovery_check))
            recovery_check = 0;
        if (!$value$plusargs("ALLOW_DROP=%d", allow_drop))
            allow_drop = 0;
        for (hist_i = 0; hist_i < 8192; hist_i = hist_i + 1) dropped_pkt[hist_i] = 1'b0;
        if (trace_count < 1 || trace_count > MAX_TRACE)
            $fatal(1, "TRACE_COUNT must be in [1,MAX_TRACE]");
        for (hist_i = 0; hist_i < 16; hist_i = hist_i + 1) lat_hist[hist_i] = 0;
        $readmemh(trace_path, trace_intervals);
        if (SIM_CLK_HZ <= 0 || RUN_SECONDS <= 0 ||
            PREFILL_FRAMES >= FIFO_DEPTH || HIGH_WATERMARK >= FIFO_DEPTH ||
            PRODUCER_PPM <= -1000000)
            $fatal(1, "invalid test parameters");
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (RUN_SECONDS * SIM_CLK_HZ) @(negedge clk);
        $display("TRACE_RESULT dropped_packets=%0d ppm=%0d prefill=%0d low=%0d high=%0d guard=%0d written=%0d played=%0d fifo_min=%0d fifo_max=%0d underflows=%0d trace_underflows=%0d gap_markers=%0d trace_started=%0d trace_finished=%0d packets=%0d trace_start_fifo=%0d trace_end_fifo=%0d trace_fifo_delta=%0d trace_start_written=%0d trace_end_written=%0d trace_start_played=%0d trace_end_played=%0d trace_start_cycle=%0d trace_end_cycle=%0d",
            dropped_packets, PRODUCER_PPM, PREFILL_FRAMES, LOW_WATERMARK, HIGH_WATERMARK,
            JITTER_GUARD, written_samples, played_samples,
            minimum_active_fifo, maximum_active_fifo, underrun_count, trace_underflows,
            gap_markers, trace_started, trace_finished, packet_index,
            trace_start_fifo, trace_end_fifo, trace_fifo_delta,
            trace_start_written, trace_end_written,
            trace_start_played, trace_end_played,
            trace_start_cycle, trace_end_cycle);
        $display("LATENCY_RESULT packets=%0d max_ms_x10=%0d guard_pct_x100=%0d hist10ms=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d",
            lat_count, $rtoi(lat_max * 1.0e4 / SIM_CLK_HZ),
            $rtoi(guard_cycles * 1.0e4 / (RUN_SECONDS * 1.0 * SIM_CLK_HZ)),
            lat_hist[0], lat_hist[1], lat_hist[2], lat_hist[3], lat_hist[4], lat_hist[5],
            lat_hist[6], lat_hist[7], lat_hist[8], lat_hist[9], lat_hist[10], lat_hist[11],
            lat_hist[12], lat_hist[13], lat_hist[14], lat_hist[15]);
        if (!trace_started || !trace_finished)
            fail("historical interval fragment did not complete");
        if (played_samples == 0 || gap_markers != (underrun_count * 2) + 1)
            fail("sample/gap accounting mismatch");
        // The +/-128 frame level-return check describes fixed-rate playback.
        // With JITTER_GUARD the 2x stage deliberately drains the catch-up
        // backlog, so only the no-underrun part applies.
        if (recovery_check && (trace_underflows != 0 || trace_start_fifo < 0 ||
            trace_end_fifo < 0 ||
            (JITTER_GUARD == 0 && (trace_fifo_delta < -128 || trace_fifo_delta > 128))))
            fail("recovered trace must have no underrun and end within 128 frames of start level");
        $display("PASS sample order, stereo mapping, gap alignment, and no FIFO overflow");
        if (recovery_check)
            $display("PASS recovery trace had no underflow and FIFO delta stayed within +/-128 frames");
        $finish;
    end

    // Packet starts follow the captured 38 ms outage and following catch-up
    // burst once, then resume an exact fractional +/-100 ppm 128-frame pace.
    always @(negedge clk) begin
        push = 1'b0;
        if (rst_n) begin
            if (!packet_active && cycle_count >= next_packet_cycle) begin
                packet_active = 1;
                frame_in_packet = 0;
                packet_drop = allow_drop && (fifo_count + 128 > FIFO_DEPTH);
                dropped_pkt[(next_sequence >> 7) & 8191] = packet_drop;
                if (packet_drop) dropped_packets = dropped_packets + 1;
                if (packet_index == TRACE_INSERT_PACKET && !trace_started) begin
                    trace_started = 1;
                end
            end
            if (packet_active) begin
                push = !packet_drop;
                push_data = {16'hA55A ^ next_sequence[15:0], next_sequence[15:0]};
                next_sequence = next_sequence + 1;
                frame_in_packet = frame_in_packet + 1;
                if (frame_in_packet == 128) begin
                    packet_active = 0;
                    packet_index = packet_index + 1;
                    if (packet_index == TRACE_INSERT_PACKET + 2)
                        trace_start_pending = 1;
                    if (packet_index == TRACE_INSERT_PACKET + trace_count + 1)
                        trace_complete_pending = 1;

                    source_rate_ppm = 1000000 + PRODUCER_PPM;
                    interval_denominator = 64'd44100 * source_rate_ppm;
                    interval_numerator = 128 * SIM_CLK_HZ * 64'd1000000 + normal_interval_remainder;
                    normal_interval = interval_numerator / interval_denominator;
                    normal_interval_remainder = interval_numerator % interval_denominator;
                    if (packet_index > TRACE_INSERT_PACKET &&
                        packet_index <= TRACE_INSERT_PACKET + trace_count) begin
                        next_packet_cycle = cycle_count +
                            trace_intervals[packet_index - TRACE_INSERT_PACKET - 1] - 128;
                    end else begin
                        next_packet_cycle = cycle_count + normal_interval - 128;
                    end
                end
            end
        end
    end

    always @(posedge clk) begin
        cycle_count = cycle_count + 1;
        old_count = fifo_count;
        old_ready = m_ready;
        old_running = dut.running;
        old_tick = dut.frame_tick;
        old_data = m_data;

        if (!rst_n) begin
            rd_ptr <= 0;
            wr_ptr <= 0;
            fifo_count <= 0;
            expect_gap = 1'b1;
        end else begin
            if (push && fifo_count == FIFO_DEPTH && !m_ready)
                fail("FIFO overflow while accepting packet catch-up");
            if (push) begin
                if (frame_in_packet == 1)
                    push_cycle[(next_sequence - 1) >> 7 & 8191] = cycle_count;
                fifo[wr_ptr & (FIFO_DEPTH-1)] <= push_data;
                wr_ptr <= wr_ptr + 1;
                written_samples = written_samples + 1;
            end
            if (m_ready) begin
                while ((expected_sequence & 127) == 0 &&
                       dropped_pkt[(expected_sequence >> 7) & 8191]) begin
                    dropped_pkt[(expected_sequence >> 7) & 8191] = 1'b0;
                    expected_sequence = expected_sequence + 128;
                end
                if (old_count == 0)
                    fail("playout accepted a sample from an empty FIFO");
                if (old_data[15:0] !== expected_sequence[15:0] ||
                    old_data[31:16] !== (16'hA55A ^ expected_sequence[15:0]))
                    fail("stereo sample order or channel mapping changed");
                if ((expected_sequence & 127) == 0) begin
                    lat_now = cycle_count - push_cycle[(expected_sequence >> 7) & 8191];
                    if (lat_now > lat_max) lat_max = lat_now;
                    lat_bin = $rtoi(lat_now * 100.0 / SIM_CLK_HZ);
                    if (lat_bin > 15) lat_bin = 15;
                    lat_hist[lat_bin] = lat_hist[lat_bin] + 1;
                    lat_count = lat_count + 1;
                end
                expected_sequence = expected_sequence + 1;
                played_samples = played_samples + 1;
                rd_ptr <= rd_ptr + 1;
            end
            fifo_count <= fifo_count + push - m_ready;
            if (old_running && dut.rate_mode >= 3) guard_cycles = guard_cycles + 1;
            if (old_running) begin
                if (old_count < minimum_active_fifo) minimum_active_fifo = old_count;
                if (old_count > maximum_active_fifo) maximum_active_fifo = old_count;
            end
            if (old_count >= PREFILL_FRAMES) prefill_seen = 1;
            if (old_running && old_tick && !m_valid) begin
                consecutive_underruns = consecutive_underruns + 1;
                if (trace_started && !trace_finished)
                    trace_underflows = trace_underflows + 1;
                expect_gap = 1'b1;
            end
            #1;
            if (trace_start_pending && trace_start_fifo < 0) begin
                trace_start_fifo = fifo_count;
                trace_start_written = written_samples;
                trace_start_played = played_samples;
                trace_start_cycle = cycle_count;
                trace_start_pending = 0;
            end
            if (trace_complete_pending && !trace_finished) begin
                trace_end_fifo = fifo_count;
                trace_end_written = written_samples;
                trace_end_played = played_samples;
                trace_end_cycle = cycle_count;
                trace_fifo_delta = trace_end_fifo - trace_start_fifo;
                trace_finished = 1;
                trace_complete_pending = 0;
            end
            if (pcm_valid) begin
                if (old_ready) begin
                    if (pcm_l !== {old_data[15:0],16'b0} ||
                        pcm_r !== {old_data[31:16],16'b0})
                        fail("PCM output mismatch");
                    if (pcm_gap !== expect_gap)
                        fail("PCM gap marker did not align with startup/recovery sample");
                    if (pcm_gap) gap_markers = gap_markers + 1;
                    expect_gap = 1'b0;
                end else if (old_running && old_tick && !m_valid) begin
                    if (pcm_l !== 0 || pcm_r !== 0 || pcm_gap !== 1'b1)
                        fail("underflow must emit one silent gap-marked tick");
                    gap_markers = gap_markers + 1;
                end else begin
                    if (pcm_l !== 0 || pcm_r !== 0 || pcm_gap !== 1'b0)
                        fail("idle cadence must emit unmarked silence");
                end
            end
        end
    end

    initial begin
        #(RUN_SECONDS * SIM_CLK_HZ * ((SIM_CLK_HZ == 50000000) ? 20 : 10) + 1000);
        $fatal(1, "watchdog timeout");
    end
endmodule
