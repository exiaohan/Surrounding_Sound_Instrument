`timescale 1ns/1ps

// Replay packet arrival times captured during the 100M full-song test. Both
// cases use the production PCM playout, two-word elastic stage, and async FIFO.
// The frame parser is modeled as a single in-flight payload: a new frame that
// starts before all PCM words of the previous frame enter the elastic stage is
// dropped, matching udp_payload_rx's one-frame store-and-forward contract.
module tb_pcm_jitter_trace;
    reg sys_clk = 1'b0;
    reg reset_n = 1'b0;
    reg trace_active = 1'b0;
    reg packet_arrival = 1'b0;
    reg [31:0] packet_sequence = 0;
    reg [8:0] packet_frames = 0;
    reg trace_end = 1'b0;
    string trace_path;
    reg [8*512-1:0] line;
    integer fd, scan_count, packet_count;
    integer seq_tmp, frames_tmp, delay_ns;
    real timestamp_tmp, previous_timestamp;
    reg have_previous;

    wire baseline_busy, guarded_busy;
    always #5000 sys_clk = ~sys_clk; // 100 kHz simulation system clock

    pcm_trace_case #(.GUARD(0)) baseline (
        .clk(sys_clk), .reset_n(reset_n), .trace_active(trace_active),
        .packet_arrival(packet_arrival), .packet_sequence(packet_sequence),
        .packet_frames(packet_frames), .trace_end(trace_end),
        .parser_busy(baseline_busy));
    pcm_trace_case #(.GUARD(1)) guarded (
        .clk(sys_clk), .reset_n(reset_n), .trace_active(trace_active),
        .packet_arrival(packet_arrival), .packet_sequence(packet_sequence),
        .packet_frames(packet_frames), .trace_end(trace_end),
        .parser_busy(guarded_busy));

    initial begin
        if (!$value$plusargs("TRACE=%s", trace_path))
            $fatal(1, "Use +TRACE=<pcm_host_capture.jsonl>");
        repeat (8) @(posedge sys_clk);
        reset_n = 1'b1;
        // Let both FIFO clock-domain reset synchronizers release before replay.
        repeat (8) @(posedge sys_clk);
        repeat (4) begin
            baseline.pulse_rx_clock();
            guarded.pulse_rx_clock();
        end
        fd = $fopen(trace_path, "r");
        if (fd == 0) $fatal(1, "Cannot open trace %0s", trace_path);
        packet_count = 0;
        have_previous = 1'b0;
        while (!$feof(fd)) begin
            line = '0;
            scan_count = $fgets(line, fd);
            if (scan_count != 0) begin
                scan_count = $sscanf(line,
                    "{\"capture_time\":%f,\"sequence\":%d,\"frames\":%d}",
                    timestamp_tmp, seq_tmp, frames_tmp);
                if (scan_count == 3) begin
                    if (!have_previous) begin
                        previous_timestamp = timestamp_tmp;
                        have_previous = 1'b1;
                        trace_active = 1'b1;
                        #100000; // reset settle before first captured datagram
                    end else begin
                        delay_ns = $rtoi((timestamp_tmp - previous_timestamp) * 1.0e9);
                        if (delay_ns < 0) $fatal(1, "Trace timestamps went backwards");
                        #(delay_ns);
                        previous_timestamp = timestamp_tmp;
                    end
                    packet_sequence = seq_tmp;
                    packet_frames = frames_tmp;
                    packet_arrival = 1'b1;
                    #1;
                    packet_arrival = 1'b0;
                    packet_count = packet_count + 1;
                end
            end
        end
        $fclose(fd);
        if (packet_count != 79140)
            $fatal(1, "Unexpected trace length: %0d packets (expected 79140)", packet_count);
        trace_active = 1'b0;
        trace_end = 1'b1;
        #1;
        trace_end = 1'b0;
        wait (!baseline_busy && !guarded_busy);
        // Capture test-window underruns before draining the final buffered tail.
        $display("CASE_RESULT,baseline,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d",
            baseline.completed_packets, baseline.dropped_packets,
            baseline.underruns_at_end, baseline.total_underruns,
            baseline.max_fifo_level, baseline.min_fifo_level,
            baseline.full_clock_samples, baseline.guard_low_samples,
            baseline.guard_high_samples);
        $display("CASE_RESULT,guarded,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d",
            guarded.completed_packets, guarded.dropped_packets,
            guarded.underruns_at_end, guarded.total_underruns,
            guarded.max_fifo_level, guarded.min_fifo_level,
            guarded.full_clock_samples, guarded.guard_low_samples,
            guarded.guard_high_samples);
        // Continue the RX clock after the last packet so any words waiting in
        // the elastic boundary can cross into the async FIFO as it drains.
        while (baseline.stage.count != 0 || guarded.stage.count != 0 ||
               baseline.fifo_write_frames != baseline.total_frames ||
               guarded.fifo_write_frames != guarded.total_frames) begin
            baseline.pulse_rx_clock();
            guarded.pulse_rx_clock();
        end
        wait (baseline.read_frames == baseline.total_frames &&
              guarded.read_frames == guarded.total_frames);
        #100;
        // This recorded trace intentionally reproduces a failing baseline.
        // The guard must complete every captured packet/frame without changing
        // data or order. Keep the baseline failure visible, but do not turn it
        // into a testbench failure when the guarded case passes.
        if (baseline.dropped_packets == 0 || baseline.order_errors == 0 ||
            baseline.underruns_at_end == 0)
            $fatal(1, "Baseline did not reproduce the recorded jitter failure");
        if (guarded.completed_packets != packet_count || guarded.dropped_packets != 0 ||
            guarded.total_frames != 10129816 ||
            guarded.total_frames != guarded.fifo_write_frames ||
            guarded.fifo_write_frames != guarded.read_frames ||
            guarded.read_frames != guarded.total_frames || guarded.order_errors != 0)
            $fatal(1, "Guarded PCM integrity failed packets=%0d/%0d dropped=%0d frames=%0d written=%0d read=%0d errors=%0d",
                guarded.completed_packets, packet_count, guarded.dropped_packets,
                guarded.total_frames, guarded.fifo_write_frames,
                guarded.read_frames, guarded.order_errors);
        $display("TRACE_REPLAY_PASS packets=%0d baseline_dropped=%0d baseline_underruns=%0d baseline_order_errors=%0d guarded_packets=%0d guarded_dropped=%0d guarded_frames=%0d guarded_order_errors=%0d",
            packet_count, baseline.dropped_packets, baseline.total_underruns,
            baseline.order_errors, guarded.completed_packets,
            guarded.dropped_packets, guarded.read_frames, guarded.order_errors);
        $finish;
    end

    initial begin
        #(64'd260000000000); // 260 s; capture lasts 229.7 s
        $fatal(1, "Full-song trace replay timeout");
    end
endmodule

module pcm_trace_case #(
    parameter integer GUARD = 0,
    parameter integer MAX_PACKETS = 80000
) (
    input wire clk,
    input wire reset_n,
    input wire trace_active,
    input wire packet_arrival,
    input wire [31:0] packet_sequence,
    input wire [8:0] packet_frames,
    input wire trace_end,
    output reg parser_busy = 1'b0
);
    reg rx_clk = 1'b0;
    reg ingress_valid = 1'b0;
    reg [32:0] ingress_word = 0;
    wire ingress_ready;
    wire [32:0] stage_word;
    wire stage_valid, fifo_write_ready;
    wire [32:0] fifo_word;
    wire fifo_valid, playout_ready;
    wire [12:0] fifo_level;
    wire [31:0] pcm_l, pcm_r, underrun_count;
    wire pcm_valid, pcm_gap, underrun, stream_active;
    wire [31:0] discard_data;
    integer expected_sequence [0:MAX_PACKETS-1];
    integer expected_frames [0:MAX_PACKETS-1];
    integer expected_packets = 0;
    integer expected_packet_read = 0;
    integer expected_frame_read = 0;
    integer completed_packets = 0;
    integer dropped_packets = 0;
    integer total_frames = 0;
    integer fifo_write_frames = 0;
    integer stage_accept_frames = 0;
    integer read_frames = 0;
    integer order_errors = 0;
    integer consume_count = 0;
    integer total_underruns = 0;
    integer underruns_at_end = 0;
    integer max_fifo_level = 0;
    integer min_fifo_level = 8191;
    integer full_clock_samples = 0;
    integer guard_low_samples = 0;
    integer guard_high_samples = 0;
    integer previous_sequence = -1;
    integer accepted_gap;

    pcm_elastic_buffer2 #(.DATA_WIDTH(33)) stage (
        .clk(rx_clk), .rst_n(reset_n), .s_data(ingress_word),
        .s_valid(ingress_valid), .s_ready(ingress_ready),
        .m_data(stage_word), .m_valid(stage_valid), .m_ready(fifo_write_ready));
    stream_async_fifo #(.ADDR_BITS(12), .DATA_WIDTH(33)) fifo (
        .wr_clk(rx_clk), .rd_clk(clk), .arst_n(reset_n),
        .s_data(stage_word), .s_valid(stage_valid), .s_ready(fifo_write_ready),
        .m_data(fifo_word), .m_valid(fifo_valid), .m_ready(playout_ready),
        .rd_occupancy(fifo_level));
    pcm_playout #(.CLK_HZ(100000), .SAMPLE_RATE(44100),
        .PREFILL_FRAMES(1664), .LEVEL_WIDTH(13), .ADAPTIVE_RATE(1),
        .RATE_ADJUST(8), .LOW_WATERMARK(1280), .HIGH_WATERMARK(2048),
        .WATERMARK_HYSTERESIS(64), .JITTER_GUARD(GUARD),
        .LOW_GUARD(896), .HIGH_GUARD(2944)) playout (
        .clk(clk), .rst_n(reset_n), .m_data(fifo_word[31:0]),
        .m_gap(fifo_word[32]), .m_valid(fifo_valid), .m_ready(playout_ready),
        .fifo_level(fifo_level), .pcm_l(pcm_l), .pcm_r(pcm_r),
        .pcm_valid(pcm_valid), .pcm_gap(pcm_gap), .underrun(underrun),
        .stream_active(stream_active), .underrun_count(underrun_count));

    task automatic pulse_rx_clock;
        begin
            rx_clk = 1'b1;
            #10;
            rx_clk = 1'b0;
            #10;
        end
    endtask

    function [31:0] pcm_pattern(input integer seq, input integer frame_index);
        begin pcm_pattern = {seq[15:0], frame_index[15:0]}; end
    endfunction

    task automatic submit_word(input [32:0] value);
        reg ready_before;
        integer old_consumes;
        begin
            ingress_word = value;
            ingress_valid = 1'b1;
            while (1) begin
                if (ingress_ready) begin
                    ready_before = ingress_ready;
                    pulse_rx_clock();
                    if (ready_before) begin
                        stage_accept_frames = stage_accept_frames + 1;
                        ingress_valid = 1'b0;
                        disable submit_word;
                    end
                end else if (fifo_write_ready) begin
                    pulse_rx_clock();
                end else begin
                    old_consumes = consume_count;
                    wait (consume_count != old_consumes);
                    #1;
                    repeat (3) pulse_rx_clock();
                end
            end
        end
    endtask

    task automatic process_packet(input integer seq, input integer frames,
                                  input integer has_gap);
        integer f;
        reg [31:0] sample_word;
        begin
            // PHY frame reception, store-and-forward validation, then payload
            // decode. This fixed 100 us overhead is conservative vs 100M wire time.
            #100000;
            for (f = 0; f < frames; f = f + 1) begin
                sample_word = pcm_pattern(seq, f);
                submit_word({((f == 0) && has_gap), sample_word});
            end
            completed_packets = completed_packets + 1;
            parser_busy = 1'b0;
        end
    endtask

    always @(posedge packet_arrival) begin
        if (reset_n) begin
            if (parser_busy) begin
                dropped_packets = dropped_packets + 1;
            end else begin
                if (expected_packets >= MAX_PACKETS)
                    $fatal(1, "Expected packet scoreboard capacity exceeded");
                expected_sequence[expected_packets] = packet_sequence;
                expected_frames[expected_packets] = packet_frames;
                expected_packets = expected_packets + 1;
                total_frames = total_frames + packet_frames;
                accepted_gap = (previous_sequence >= 0) &&
                               (packet_sequence != previous_sequence + 1);
                previous_sequence = packet_sequence;
                parser_busy = 1'b1;
                fork
                    process_packet(packet_sequence, packet_frames, accepted_gap);
                join_none
            end
        end
    end

    always @(posedge trace_end) begin
        underruns_at_end = underrun_count;
    end

    always @(posedge clk) begin
        if (reset_n) begin
            if (fifo_valid && playout_ready) begin
                reg [31:0] expected_word;
                if (expected_packet_read >= expected_packets) begin
                    order_errors = order_errors + 1;
                end else begin
                    expected_word = pcm_pattern(expected_sequence[expected_packet_read],
                                                expected_frame_read);
                    if (fifo_word[31:0] !== expected_word) begin
                        if (order_errors < 8)
                            $display("ORDER_MISMATCH guard=%0d rd=%0d pktidx=%0d seq=%0d frame=%0d got=%08x expected=%08x level=%0d",
                                GUARD, read_frames, expected_packet_read,
                                expected_sequence[expected_packet_read], expected_frame_read,
                                fifo_word[31:0], expected_word, fifo_level);
                        order_errors = order_errors + 1;
                    end
                    #1;
                    if (pcm_l !== {expected_word[15:0], 16'b0} ||
                        pcm_r !== {expected_word[31:16], 16'b0})
                        order_errors = order_errors + 1;
                    expected_frame_read = expected_frame_read + 1;
                    if (expected_frame_read >= expected_frames[expected_packet_read]) begin
                        expected_frame_read = 0;
                        expected_packet_read = expected_packet_read + 1;
                    end
                end
                read_frames = read_frames + 1;
                consume_count = consume_count + 1;
            end
            if (trace_active) begin
                if (fifo_level < min_fifo_level) min_fifo_level = fifo_level;
                if (fifo_level > max_fifo_level) max_fifo_level = fifo_level;
                if (fifo_level >= 4096) full_clock_samples = full_clock_samples + 1;
                if (playout.rate_mode == 3'd3) guard_low_samples = guard_low_samples + 1;
                if (playout.rate_mode == 3'd4) guard_high_samples = guard_high_samples + 1;
            end
            total_underruns = underrun_count;
        end
    end

    // Count only words committed into the production asynchronous FIFO.
    always @(posedge rx_clk) begin
        if (reset_n && stage_valid && fifo_write_ready)
            fifo_write_frames = fifo_write_frames + 1;
    end
endmodule
