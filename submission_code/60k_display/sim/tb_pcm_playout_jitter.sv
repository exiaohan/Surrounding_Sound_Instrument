`timescale 1ns/1ps

// Long-run packetized PCM playout test.  A 100 kHz simulation clock keeps the
// 44.1 kHz cadence and 15 ms packet-arrival excursions practical to simulate.
module tb_pcm_playout_jitter_case #(
    parameter integer PRODUCER_PPM = 100,
    parameter integer EXPECT_MODE = 2,
    parameter integer PREFILL = 768,
    parameter integer LOW_WATERMARK = 512,
    parameter integer HIGH_WATERMARK = 1024,
    parameter integer FIFO_DEPTH = 2048,
    parameter integer LEVEL_WIDTH = (FIFO_DEPTH > 2048) ? 13 : 12
) (
    input wire clk,
    output reg done = 1'b0
);
    localparam integer CLK_HZ = 100000;
    localparam integer SAMPLE_RATE = 44100;
    localparam integer TEST_CYCLES = 27000000; // 270 simulated seconds

    reg rst_n = 1'b0;
    reg push = 1'b0;
    reg [31:0] push_data = 0;
    reg producer_pause = 1'b0;
    reg [31:0] fifo [0:FIFO_DEPTH-1];
    integer rd_ptr = 0;
    integer wr_ptr = 0;
    integer fifo_count = 0;
    integer cycle_count = 0;
    integer packet_index = 0;
    integer frame_in_packet = 0;
    integer packet_active = 0;
    integer next_sequence = 0;
    integer expected_sequence = 0;
    integer written_frames = 0;
    integer played_frames = 0;
    integer slow_seen = 0;
    integer fast_seen = 0;
    integer minimum_fifo = FIFO_DEPTH;
    integer maximum_fifo = 0;
    integer minimum_active_fifo = FIFO_DEPTH;
    integer maximum_active_fifo = 0;
    integer run_minimum_fifo;
    integer run_maximum_fifo;
    integer run_played_frames;
    integer restart_target_frames;
    integer test_failed = 0;
    integer old_count;
    integer old_ready;
    reg [31:0] old_data;
    reg [31:0] expected_l;
    reg [31:0] expected_r;
    reg [31:0] underrun_before;

    wire [LEVEL_WIDTH-1:0] fifo_level = fifo_count[LEVEL_WIDTH-1:0];
    wire [31:0] m_data = (fifo_count != 0) ? fifo[rd_ptr & (FIFO_DEPTH-1)] : 32'd0;
    wire m_valid = (fifo_count != 0);
    wire m_ready;
    wire [31:0] pcm_l, pcm_r;
    wire pcm_valid, underrun, stream_active;
    wire [31:0] underrun_count;

    pcm_playout #(
        .CLK_HZ(CLK_HZ), .SAMPLE_RATE(SAMPLE_RATE),
        .PREFILL_FRAMES(PREFILL), .LEVEL_WIDTH(LEVEL_WIDTH), .PHASE_WIDTH(32),
        .ADAPTIVE_RATE(1), .RATE_ADJUST(8),
        .LOW_WATERMARK(LOW_WATERMARK), .HIGH_WATERMARK(HIGH_WATERMARK),
        .WATERMARK_HYSTERESIS(64)
    ) dut (
        .clk(clk), .rst_n(rst_n), .m_data(m_data), .m_valid(m_valid),
        .m_ready(m_ready), .fifo_level(fifo_level),
        .pcm_l(pcm_l), .pcm_r(pcm_r), .pcm_valid(pcm_valid),
        .underrun(underrun), .stream_active(stream_active),
        .underrun_count(underrun_count)
    );

    function automatic integer jitter_cycles(input integer index);
        integer phase;
        begin
            // The phase offset reaches 15 ms, but changes by only 15 clocks
            // per 128-frame datagram. This models bounded transit jitter
            // without unrealistically doubling the sender's packet rate.
            phase = index % 200;
            if (phase <= 100) jitter_cycles = phase * 15;
            else jitter_cycles = (200 - phase) * 15;
        end
    endfunction

    function automatic [63:0] packet_deadline(input integer index);
        reg [63:0] numerator;
        reg [63:0] denominator;
        reg [63:0] ppm_scale;
        begin
            numerator = index * 64'd128 * CLK_HZ * 64'd1000000;
            // Keep signed integer-to-unsigned promotion out of the divisor.
            ppm_scale = (PRODUCER_PPM < 0) ? 64'd999900 : 64'd1000100;
            denominator = SAMPLE_RATE * ppm_scale;
            packet_deadline = numerator / denominator + jitter_cycles(index);
        end
    endfunction

    // Each UDP datagram contributes 128 consecutive stereo frames.  Its
    // departure schedule has the requested +/-100 ppm long-term drift and a
    // bounded, zero-mean arrival-time excursion of up to 15 ms.
    always @(negedge clk) begin
        push = 1'b0;
        if (rst_n && !producer_pause) begin
            if (!packet_active && cycle_count >= packet_deadline(packet_index)) begin
                packet_active = 1;
                frame_in_packet = 0;
            end
            if (packet_active) begin
                push = 1'b1;
                push_data = {16'hA55A ^ next_sequence[15:0], next_sequence[15:0]};
                next_sequence = next_sequence + 1;
                frame_in_packet = frame_in_packet + 1;
                if (frame_in_packet == 128) begin
                    packet_active = 0;
                    packet_index = packet_index + 1;
                end
            end
        end
    end

    always @(posedge clk) begin
        cycle_count = cycle_count + 1;
        old_count = fifo_count;
        old_ready = m_ready;
        old_data = m_data;
        if (!rst_n) begin
            rd_ptr <= 0;
            wr_ptr <= 0;
            fifo_count <= 0;
        end else begin
            if (push && fifo_count == FIFO_DEPTH && !m_ready)
                $fatal(1, "PPM %0d PREFILL=%0d LOW=%0d HIGH=%0d: simulated FIFO overflow cycle=%0d packet=%0d mode=%0d rate=%0d", PRODUCER_PPM, PREFILL, LOW_WATERMARK, HIGH_WATERMARK, cycle_count, packet_index, dut.rate_mode, dut.effective_rate);
            if (push) begin
                fifo[wr_ptr & (FIFO_DEPTH-1)] <= push_data;
                wr_ptr <= wr_ptr + 1;
                written_frames = written_frames + 1;
            end
            if (m_ready) begin
                if (old_count == 0)
                    $fatal(1, "PPM %0d: read accepted from empty FIFO", PRODUCER_PPM);
                if (old_data[15:0] !== expected_sequence[15:0])
                    $fatal(1, "PPM %0d: frame order mismatch at %0d: got %04x expected %04x",
                        PRODUCER_PPM, expected_sequence, old_data[15:0], expected_sequence[15:0]);
                rd_ptr <= rd_ptr + 1;
                expected_sequence = expected_sequence + 1;
                played_frames = played_frames + 1;
            end
            fifo_count <= fifo_count + push - m_ready;
            if (fifo_count < minimum_fifo) minimum_fifo = fifo_count;
            if (fifo_count > maximum_fifo) maximum_fifo = fifo_count;
            if (stream_active) begin
                if (fifo_count < minimum_active_fifo) minimum_active_fifo = fifo_count;
                if (fifo_count > maximum_active_fifo) maximum_active_fifo = fifo_count;
            end
            if (dut.effective_rate < SAMPLE_RATE-8 || dut.effective_rate > SAMPLE_RATE+8)
                $fatal(1, "PPM %0d: adaptive cadence exceeded +/-8 frames/s", PRODUCER_PPM);
            if (dut.rate_mode == 1) slow_seen = 1;
            if (dut.rate_mode == 2) fast_seen = 1;
        end
        #1;
        if (rst_n && pcm_valid) begin
            if (old_ready) begin
                expected_l = {old_data[15:0], 16'b0};
                expected_r = {old_data[31:16], 16'b0};
                if (pcm_l !== expected_l || pcm_r !== expected_r)
                    $fatal(1, "PPM %0d: PCM output changed/reordered a source sample", PRODUCER_PPM);
            end else if (pcm_l !== 0 || pcm_r !== 0) begin
                $fatal(1, "PPM %0d: idle/underrun output was not silence", PRODUCER_PPM);
            end
        end
    end

    initial begin
        repeat (4) @(negedge clk);
        rst_n = 1'b1;

        while (cycle_count < TEST_CYCLES) @(negedge clk);
        $display("TRACE PPM=%0d frames=%0d fifo_min=%0d fifo_max=%0d active_min=%0d active_max=%0d slow=%0d fast=%0d mode=%0d underruns=%0d",
            PRODUCER_PPM, played_frames, minimum_fifo, maximum_fifo, minimum_active_fifo,
            maximum_active_fifo, slow_seen, fast_seen, dut.rate_mode, underrun_count);
        if (!stream_active || underrun || underrun_count != 0)
            $fatal(1, "PPM %0d: 270-second clock-drift run underrun", PRODUCER_PPM);
        run_minimum_fifo = minimum_active_fifo;
        run_maximum_fifo = maximum_active_fifo;
        run_played_frames = played_frames;
        if ((EXPECT_MODE == 1 && !slow_seen) || (EXPECT_MODE == 2 && !fast_seen))
            $fatal(1, "PPM %0d: expected adaptive watermark mode never engaged", PRODUCER_PPM);

        // Stop the sender, drain every queued frame, and check that an empty
        // running stream emits silence, counts one underrun event, and waits
        // for PREFILL_FRAMES before restarting.
        @(negedge clk); producer_pause = 1'b1;
        while (fifo_count != 0) @(negedge clk);
        while (underrun_count == 0) @(negedge clk);
        if (underrun_count != 1 || stream_active || !underrun)
            $fatal(1, "PPM %0d: empty-FIFO event counter/state is wrong", PRODUCER_PPM);
        underrun_before = underrun_count;
        @(negedge clk); producer_pause = 1'b0;
        while (!stream_active) @(negedge clk);
        if (fifo_count < PREFILL)
            $fatal(1, "PPM %0d: restarted before FIFO prefill", PRODUCER_PPM);
        restart_target_frames = played_frames + 4;
        while (played_frames < restart_target_frames) @(negedge clk);
        repeat (100) @(negedge clk);
        if (underrun_count != underrun_before || fifo_count >= FIFO_DEPTH)
            $fatal(1, "PPM %0d: recovery failed or FIFO overflowed", PRODUCER_PPM);

        $display("PASS tb_pcm_playout_jitter PPM=%0d run_frames=%0d run_fifo_min=%0d run_fifo_max=%0d deliberate_stop_underrun_events=%0d recovery_fifo=%0d slow=%0d fast=%0d",
            PRODUCER_PPM, run_played_frames, run_minimum_fifo, run_maximum_fifo, underrun_count, fifo_count, slow_seen, fast_seen);
        done = 1'b1;
    end
endmodule

// Candidate larger-buffer configuration, run independently of the legacy
// 768/512/1024 cases so both configurations remain regression-covered.
module tb_pcm_playout_jitter_quality;
    reg clk = 1'b0;
    always #5 clk = ~clk;
    wire fast_done, slow_done;
    tb_pcm_playout_jitter_case #(.PRODUCER_PPM(100), .EXPECT_MODE(2),
        .PREFILL(1664), .LOW_WATERMARK(1280), .HIGH_WATERMARK(2048),
        .FIFO_DEPTH(4096), .LEVEL_WIDTH(13)) fast_case (
        .clk(clk), .done(fast_done));
    tb_pcm_playout_jitter_case #(.PRODUCER_PPM(-100), .EXPECT_MODE(1),
        .PREFILL(1664), .LOW_WATERMARK(1280), .HIGH_WATERMARK(2048),
        .FIFO_DEPTH(4096), .LEVEL_WIDTH(13)) slow_case (
        .clk(clk), .done(slow_done));
    initial begin
        wait(fast_done && slow_done);
        $display("PASS tb_pcm_playout_jitter_quality candidate 4096/1664/1280/2048, both +/-100ppm 270-second packet-jitter runs");
        $finish;
    end
    initial begin
        #400000000;
        $fatal(1, "tb_pcm_playout_jitter_quality timeout");
    end
endmodule

// Exercise one 32 ms ingress blackout followed by a 2x source rate. The test
// checks FIFO headroom, recovery to the original occupancy, and every sample
// in order across the gap and catch-up interval.
module tb_pcm_playout_gap_recovery;
    localparam integer CLK_HZ = 100000;
    localparam integer SAMPLE_RATE = 44100;
    localparam integer FIFO_DEPTH = 4096;
    localparam integer PREFILL = 1664;
    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst_n = 1'b0;
    reg push = 1'b0;
    reg [31:0] push_data = 0;
    reg [31:0] fifo [0:FIFO_DEPTH-1];
    integer rd_ptr = 0, wr_ptr = 0, fifo_count = 0;
    integer source_phase = 0, source_rate = SAMPLE_RATE;
    integer cycle_count = 0, written_frames = 0, played_frames = 0;
    integer expected_sequence = 0, minimum_fifo = FIFO_DEPTH, maximum_fifo = 0;
    integer gap_start_played, gap_start_fifo, gap_end_fifo, recovered = 0;
    integer minimum_active_fifo = FIFO_DEPTH, maximum_active_fifo = 0;
    integer old_count;
    reg [31:0] old_data;
    wire [12:0] fifo_level = fifo_count[12:0];
    wire [31:0] m_data = fifo_count != 0 ? fifo[rd_ptr & (FIFO_DEPTH-1)] : 32'd0;
    wire m_valid = fifo_count != 0;
    wire m_ready;
    wire [31:0] pcm_l, pcm_r;
    wire pcm_valid, underrun, stream_active;
    wire [31:0] underrun_count;

    pcm_playout #(.CLK_HZ(CLK_HZ), .SAMPLE_RATE(SAMPLE_RATE),
        .PREFILL_FRAMES(PREFILL), .LEVEL_WIDTH(13), .PHASE_WIDTH(32),
        .ADAPTIVE_RATE(1), .RATE_ADJUST(8), .LOW_WATERMARK(1280),
        .HIGH_WATERMARK(2048), .WATERMARK_HYSTERESIS(64)) dut (
        .clk(clk), .rst_n(rst_n), .m_data(m_data), .m_valid(m_valid),
        .m_ready(m_ready), .fifo_level(fifo_level), .pcm_l(pcm_l), .pcm_r(pcm_r),
        .pcm_valid(pcm_valid), .underrun(underrun), .stream_active(stream_active),
        .underrun_count(underrun_count));

    always @(negedge clk) begin
        push = 1'b0;
        if (rst_n && source_rate != 0) begin
            source_phase = source_phase + source_rate;
            if (source_phase >= CLK_HZ) begin
                source_phase = source_phase - CLK_HZ;
                push = 1'b1;
                push_data = {16'hA55A ^ written_frames[15:0], written_frames[15:0]};
            end
        end
    end

    always @(posedge clk) begin
        cycle_count = cycle_count + 1;
        old_count = fifo_count;
        old_data = m_data;
        if (!rst_n) begin
            rd_ptr <= 0;
            wr_ptr <= 0;
            fifo_count <= 0;
        end else begin
            if (push) begin
                if (fifo_count == FIFO_DEPTH && !m_ready)
                    $fatal(1, "32ms recovery: FIFO overflow");
                fifo[wr_ptr & (FIFO_DEPTH-1)] <= push_data;
                wr_ptr <= wr_ptr + 1;
                written_frames = written_frames + 1;
            end
            if (m_ready) begin
                if (old_count == 0) $fatal(1, "32ms recovery: read from empty FIFO");
                if (old_data[15:0] !== expected_sequence[15:0])
                    $fatal(1, "32ms recovery: order mismatch got=%0d expected=%0d", old_data[15:0], expected_sequence);
                rd_ptr <= rd_ptr + 1;
                expected_sequence = expected_sequence + 1;
                played_frames = played_frames + 1;
            end
            fifo_count <= fifo_count + push - m_ready;
            if (fifo_count < minimum_fifo) minimum_fifo = fifo_count;
            if (fifo_count > maximum_fifo) maximum_fifo = fifo_count;
            if (stream_active && fifo_count < minimum_active_fifo) minimum_active_fifo = fifo_count;
            if (stream_active && fifo_count > maximum_active_fifo) maximum_active_fifo = fifo_count;
            if (fifo_count >= PREFILL && played_frames > gap_start_played + 500 && source_rate == 2*SAMPLE_RATE) recovered = 1;
            if (fifo_count >= FIFO_DEPTH) $fatal(1, "32ms recovery: occupancy reached full depth");
            if (underrun_count != 0) $fatal(1, "32ms recovery: unexpected underrun");
        end
    end

    initial begin
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        while (!stream_active || played_frames < 5000) @(negedge clk);
        // A 32 ms silence in ingress while playout continues at its ordinary cadence.
        gap_start_played = played_frames;
        gap_start_fifo = fifo_count;
        source_rate = 0;
        repeat (3200) @(negedge clk);
        gap_end_fifo = fifo_count;
        if (fifo_count < 200 || fifo_count > 400)
            $fatal(1, "32ms gap headroom unexpected: fifo=%0d start=%0d", fifo_count, gap_start_fifo);
        source_rate = 2*SAMPLE_RATE;
        // Recovery should replenish the approximately 1411 frames lost during the gap.
        while (!recovered && played_frames < gap_start_played + 7000) @(negedge clk);
        if (!recovered) $fatal(1, "2x catch-up did not restore PREFILL occupancy");
        source_rate = SAMPLE_RATE;
        repeat (1000) @(negedge clk);
        if (fifo_count < PREFILL-80 || fifo_count > PREFILL+80)
            $fatal(1, "2x catch-up did not restore occupancy: fifo=%0d", fifo_count);
        if (underrun_count != 0 || !stream_active)
            $fatal(1, "32ms recovery: stream failed during gap/recovery");
        $display("PASS tb_pcm_playout_gap_recovery start_fifo=%0d gap_end_fifo=%0d final_fifo=%0d frames=%0d written=%0d min=%0d max=%0d underruns=%0d",
            gap_start_fifo, gap_end_fifo, fifo_count,
            played_frames, written_frames, minimum_active_fifo, maximum_active_fifo, underrun_count);
        $finish;
    end
    initial begin
        #20000000;
        $fatal(1, "tb_pcm_playout_gap_recovery timeout");
    end
endmodule

module tb_pcm_playout_jitter;
    reg clk = 1'b0;
    always #5 clk = ~clk;
    wire fast_done;
    wire slow_done;

    tb_pcm_playout_jitter_case #(.PRODUCER_PPM(100), .EXPECT_MODE(2)) fast_case (
        .clk(clk), .done(fast_done)
    );
    tb_pcm_playout_jitter_case #(.PRODUCER_PPM(-100), .EXPECT_MODE(1)) slow_case (
        .clk(clk), .done(slow_done)
    );

    initial begin
        wait(fast_done && slow_done);
        $display("PASS tb_pcm_playout_jitter both +/-100 ppm 270-second runs, packet jitter, sample order, underflow and prefill recovery");
        $finish;
    end

    initial begin
        #400000000;
        $fatal(1, "tb_pcm_playout_jitter timeout");
    end
endmodule
