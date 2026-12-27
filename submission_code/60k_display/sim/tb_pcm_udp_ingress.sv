`timescale 1ns/1ps

module tb_pcm_udp_ingress;
    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst_n = 1'b0;
    reg [7:0] payload_data = 8'h00;
    reg payload_valid = 1'b0;
    wire payload_ready;
    reg [15:0] payload_length = 16'd0;
    reg payload_last = 1'b0;
    reg finish_payload = 1'b1;
    wire [31:0] pcm_data;
    wire pcm_valid;
    wire pcm_gap;
    reg pcm_ready = 1'b1;
    wire pcm_last;
    wire [31:0] key_bits0, key_bits1, key_bits2;
    wire key_tgl, seq_gap;
    wire [31:0] seq_gap_count;

    reg [7:0] packet [0:1099];
    reg [31:0] expected_pcm[$];
    reg expected_last[$];
    reg expected_gap[$];
    reg expect_gap_next = 1'b0;
    integer packet_bytes = 0;
    integer output_count = 0;
    integer failures = 0;
    reg stall_d = 1'b0;
    reg [31:0] stall_data;
    reg stall_last;
    reg stall_gap;

    pcm_udp_ingress dut (
        .clk(clk), .rst_n(rst_n),
        .payload_data(payload_data), .payload_valid(payload_valid),
        .payload_ready(payload_ready), .payload_length(payload_length),
        .payload_last(payload_last), .pcm_data(pcm_data),
        .pcm_valid(pcm_valid), .pcm_ready(pcm_ready), .pcm_last(pcm_last), .pcm_gap(pcm_gap),
        .key_bits0(key_bits0), .key_bits1(key_bits1), .key_bits2(key_bits2),
        .key_tgl(key_tgl), .seq_gap(seq_gap), .seq_gap_count(seq_gap_count)
    );

    always @(negedge rst_n) begin
        expected_pcm.delete();
        expected_last.delete();
        expected_gap.delete();
        stall_d = 1'b0;
    end

    always @(posedge clk) begin
        if (rst_n) begin
            if (stall_d && (!pcm_valid || pcm_data !== stall_data || pcm_last !== stall_last || pcm_gap !== stall_gap)) begin
                $display("FAIL: PCM output changed while stalled at %0t", $time);
                failures = failures + 1;
            end
            stall_d <= pcm_valid && !pcm_ready;
            if (pcm_valid && !pcm_ready) begin
                stall_data <= pcm_data;
                stall_last <= pcm_last;
                stall_gap <= pcm_gap;
            end
            if (pcm_valid && pcm_ready) begin
                if (expected_pcm.size() == 0) begin
                    $display("FAIL: unexpected PCM word %08x", pcm_data);
                    failures = failures + 1;
                end else begin
                    if (pcm_data !== expected_pcm[0]) begin
                        $display("FAIL: expected PCM %08x got %08x", expected_pcm[0], pcm_data);
                        failures = failures + 1;
                    end
                    if (pcm_last !== expected_last[0]) begin
                        $display("FAIL: pcm_last expected %b got %b", expected_last[0], pcm_last);
                        failures = failures + 1;
                    end
                    if (pcm_gap !== expected_gap[0]) begin
                        $display("FAIL: pcm_gap expected %b got %b seq=%0d mismatch=%b seen=%b remaining=%0d",
                            expected_gap[0], pcm_gap, dut.packet_seq, dut.packet_seq_mismatch,
                            dut.seq_seen, expected_gap.size());
                        failures = failures + 1;
                    end
                    void'(expected_pcm.pop_front());
                    void'(expected_last.pop_front());
                    void'(expected_gap.pop_front());
                end
                output_count = output_count + 1;
            end
        end else begin
            stall_d <= 1'b0;
        end
    end

    function automatic [31:0] sample_for(input integer index);
        reg [15:0] left_sample, right_sample;
        begin
            case (index % 4)
            0: begin left_sample = 16'h8000; right_sample = 16'h7FFF; end
            1: begin left_sample = 16'hFB2E; right_sample = 16'hFFFF; end
            2: begin left_sample = 16'h1234; right_sample = 16'h8001; end
            default: begin left_sample = 16'h0000; right_sample = 16'hFF80; end
            endcase
            sample_for = {right_sample, left_sample};
        end
    endfunction

    task automatic expect_samples(input integer count);
        integer n;
        reg [31:0] value;
        begin
            for (n = 0; n < count; n = n + 1) begin
                value = sample_for(n);
                expected_pcm.push_back(value);
                expected_last.push_back(n == count-1);
                expected_gap.push_back((n == 0) && expect_gap_next);
            end
            expect_gap_next = 1'b0;
        end
    endtask

    task automatic build_packet(
        input [31:0] sequence_number,
        input integer sample_count,
        input bit keys_valid,
        input integer corrupt_header
    );
        integer n;
        reg [31:0] value;
        begin
            for (n = 0; n < 1100; n = n + 1) packet[n] = 8'h00;
            packet[0] = 8'h50; packet[1] = 8'h43;
            packet[2] = 8'h4D; packet[3] = 8'h31;
            packet[4] = sequence_number[7:0];
            packet[5] = sequence_number[15:8];
            packet[6] = sequence_number[23:16];
            packet[7] = sequence_number[31:24];
            packet[8] = 8'h44; packet[9] = 8'hAC;
            packet[10] = 8'h00; packet[11] = 8'h00;
            packet[12] = sample_count[7:0];
            packet[13] = sample_count[15:8];
            packet[14] = keys_valid ? 8'h01 : 8'h00;
            packet[15] = 8'h00;
            packet[16] = 8'h01; packet[17] = 8'h00;
            packet[18] = 8'h00; packet[19] = 8'h80;
            packet[20] = 8'h78; packet[21] = 8'h56;
            packet[22] = 8'h34; packet[23] = 8'h12;
            packet[24] = 8'hEF; packet[25] = 8'hCD;
            packet[26] = 8'hAB; packet[27] = 8'h00;
            packet_bytes = 32 + sample_count * 4;
            for (n = 0; n < sample_count; n = n + 1) begin
                value = sample_for(n);
                packet[32 + 4*n + 0] = value[7:0];
                packet[32 + 4*n + 1] = value[15:8];
                packet[32 + 4*n + 2] = value[23:16];
                packet[32 + 4*n + 3] = value[31:24];
            end
            case (corrupt_header)
            1: packet[0] = 8'h58;             // magic
            2: packet[8] = 8'h45;             // unsupported sample rate
            3: packet[14] = 8'h02;            // reserved flag bit
            4: packet[27] = 8'h01;            // reserved key bit 108..115
            5: packet[31] = 8'h01;            // reserved header byte
            default: begin end
            endcase
        end
    endtask

    task automatic send_range(
        input integer count,
        input [15:0] announced_length
    );
        integer n;
        begin
            for (n = 0; n < count; n = n + 1) begin
                @(negedge clk);
                payload_data = packet[n];
                payload_length = announced_length;
                payload_last = finish_payload && (n == count-1);
                payload_valid = 1'b1;
                do @(posedge clk); while (!payload_ready);
                #1;
            end
            @(negedge clk);
            payload_valid = 1'b0;
            payload_last = 1'b0;
        end
    endtask

    // Leave valid asserted after the final handshake so the next task can
    // replace the payload on the immediately following falling edge.
    task automatic send_range_adjacent(
        input integer count,
        input [15:0] announced_length
    );
        integer n;
        begin
            for (n = 0; n < count; n = n + 1) begin
                @(negedge clk);
                payload_data = packet[n];
                payload_length = announced_length;
                payload_last = finish_payload && (n == count-1);
                payload_valid = 1'b1;
                do @(posedge clk); while (!payload_ready);
                #1;
            end
        end
    endtask

    task automatic wait_outputs;
        integer timeout;
        begin
            timeout = 0;
            while ((expected_pcm.size() != 0 || pcm_valid) && timeout < 2000) begin
                @(negedge clk);
                timeout = timeout + 1;
            end
            if (timeout >= 2000) begin
                $display("FAIL: timeout waiting for PCM output state=%0d hdr=%0d bytes=%0d frames=%0d valid=%b exp=%0d out=%0d",
                         dut.state, dut.header_index, dut.data_bytes_left,
                         dut.frames_left, pcm_valid, expected_pcm.size(), output_count);
                failures = failures + 1;
            end
            repeat (3) @(negedge clk);
        end
    endtask

    integer before_count;
    integer n;
    reg [31:0] held_word;
    reg held_last;
    initial begin
        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(negedge clk);

        // Three samples, signed corner cases, keys committed at packet end.
        build_packet(32'd10, 3, 1'b1, 0);
        expect_samples(3);
        send_range_adjacent(packet_bytes, packet_bytes[15:0]);
        // A malformed next packet starts on the very next RX cycle, when the
        // prior packet's staged key commit is published. It must not replace
        // or cancel that completed packet's snapshot.
        build_packet(32'd11, 2, 1'b1, 1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (key_tgl !== 1'b1 || key_bits0 !== 32'h80000001 ||
            key_bits1 !== 32'h12345678 || key_bits2 !== 32'h00ABCDEF) begin
            $display("FAIL: adjacent malformed packet corrupted staged key commit");
            failures = failures + 1;
        end

        // Keys-valid clear leaves keyboard state untouched; contiguous seq.
        build_packet(32'd11, 2, 1'b0, 0);
        expect_samples(2);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (key_tgl !== 1'b1) begin $display("FAIL: key toggle changed without keys-valid"); failures++; end

        // Sequence gap is sticky/counting but the later packet still streams.
        expect_gap_next = 1'b1;
        build_packet(32'd13, 3, 1'b0, 0);
        expect_samples(3);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (!seq_gap || seq_gap_count != 1) begin
            $display("FAIL: sequence gap not recorded"); failures++;
        end

        // Invalid headers and mismatched UDP length must not leak samples.
        before_count = output_count;
        for (n = 1; n <= 5; n = n + 1) begin
            build_packet(32'd14, 2, 1'b1, n);
            send_range(packet_bytes, packet_bytes[15:0]);
            repeat (5) @(negedge clk);
        end
        build_packet(32'd14, 2, 1'b0, 0);
        send_range(packet_bytes, packet_bytes[15:0] + 16'd4);
        repeat (8) @(negedge clk);
        build_packet(32'd14, 0, 1'b0, 0);
        send_range(packet_bytes, packet_bytes[15:0]);
        build_packet(32'd14, 249, 1'b1, 0);
        send_range(packet_bytes, packet_bytes[15:0]);
        repeat (8) @(negedge clk);
        if (output_count != before_count) begin
            $display("FAIL: malformed header/length leaked PCM"); failures++;
        end
        if (key_tgl !== 1'b1 || key_bits0 !== 32'h80000001 ||
            key_bits1 !== 32'h12345678 || key_bits2 !== 32'h00ABCDEF ||
            seq_gap_count != 1) begin
            $display("FAIL: malformed packet changed committed keys/sequence state");
            failures++;
        end

        // A premature last byte cannot complete/leak its partial PCM sample.
        build_packet(32'd14, 2, 1'b0, 0);
        before_count = output_count;
        send_range(36, packet_bytes[15:0]);
        repeat (5) @(negedge clk);
        if (output_count != before_count || pcm_valid) begin
            $display("FAIL: premature payload_last leaked a sample"); failures++;
        end

        // Backpressure holds sample and last stable, then the stream resumes.
        build_packet(32'd14, 2, 1'b0, 0);
        expect_samples(2);
        pcm_ready = 1'b0;
        fork
            send_range(packet_bytes, packet_bytes[15:0]);
            begin
                wait (pcm_valid);
                held_word = pcm_data;
                held_last = pcm_last;
                repeat (6) @(negedge clk);
                if (!pcm_valid || pcm_data !== held_word || pcm_last !== held_last) begin
                    $display("FAIL: stalled PCM beat did not hold stable"); failures++;
                end
                pcm_ready = 1'b1;
            end
        join
        wait_outputs();
        if (seq_gap_count !== 32'd1) begin
            $display("FAIL: malformed/truncated sequence was committed before the complete packet");
            failures++;
        end

        // Reset clears a partial sample, keys, sequence history, and sticky gap.
        pcm_ready = 1'b0;
        build_packet(32'd15, 2, 1'b1, 0);
        finish_payload = 1'b0;
        send_range(36, packet_bytes[15:0]);
        finish_payload = 1'b1;
        if (!pcm_valid) begin
            $display("FAIL: partial-reset setup did not produce a held sample"); failures++;
        end
        if (key_tgl !== 1'b1 || key_bits0 !== 32'h80000001 ||
            key_bits1 !== 32'h12345678 || key_bits2 !== 32'h00ABCDEF) begin
            $display("FAIL: keys were committed before final payload byte"); failures++;
        end
        @(negedge clk); rst_n = 1'b0;
        repeat (3) @(negedge clk);
        if (pcm_valid || key_tgl || key_bits0 != 0 || seq_gap || seq_gap_count != 0) begin
            $display("FAIL: reset did not clear ingress state"); failures++;
        end
        rst_n = 1'b1;
        pcm_ready = 1'b1;
        repeat (4) @(negedge clk);
        build_packet(32'd2, 1, 1'b1, 0);
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (seq_gap || seq_gap_count != 0 || key_tgl !== 1'b1) begin
            $display("FAIL: sequence/key state did not restart cleanly after reset"); failures++;
        end

        // A client restart is a real discontinuity; the following sequence is contiguous.
        expect_gap_next = 1'b1;
        build_packet(32'd500, 1, 1'b0, 0);
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (!seq_gap || seq_gap_count !== 32'd1) begin
            $display("FAIL: client restart discontinuity was not counted"); failures++;
        end
        build_packet(32'd501, 1, 1'b0, 0);
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (seq_gap_count !== 32'd1) begin
            $display("FAIL: contiguous sequence after restart was counted as a gap"); failures++;
        end

        // uint32 sequence rollover from FFFFFFFF to 0 is contiguous.
        expect_gap_next = 1'b1;
        build_packet(32'hFFFF_FFFF, 1, 1'b0, 0);
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (seq_gap_count !== 32'd2) begin
            $display("FAIL: deliberate jump to FFFFFFFF was not counted"); failures++;
        end
        build_packet(32'd0, 1, 1'b0, 0);
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (seq_gap_count !== 32'd2) begin
            $display("FAIL: uint32 sequence rollover was counted as a gap"); failures++;
        end

        // Exercise saturation without sending billions of packets.
        @(negedge clk);
        dut.seq_gap_count = 32'hFFFF_FFFE;
        expect_gap_next = 1'b1;
        build_packet(32'd2, 1, 1'b0, 0); // expected 1: increment to saturation
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (seq_gap_count !== 32'hFFFF_FFFF || !seq_gap) begin
            $display("FAIL: sequence gap counter did not saturate at FFFFFFFF"); failures++;
        end
        expect_gap_next = 1'b1;
        build_packet(32'd4, 1, 1'b0, 0); // expected 3: remain saturated
        expect_samples(1);
        send_range(packet_bytes, packet_bytes[15:0]);
        wait_outputs();
        if (seq_gap_count !== 32'hFFFF_FFFF || !seq_gap) begin
            $display("FAIL: saturated sequence gap counter wrapped or cleared"); failures++;
        end

        // Reset between the final byte and the staged commit edge must cancel
        // the pending snapshot; no key state may appear after reset release.
        build_packet(32'd5, 1, 1'b1, 0);
        expect_samples(1);
        send_range_adjacent(packet_bytes, packet_bytes[15:0]);
        if (key_tgl !== 1'b1 || key_bits0 !== 32'h80000001 ||
            key_bits1 !== 32'h12345678 || key_bits2 !== 32'h00ABCDEF) begin
            $display("FAIL: keyed packet committed without the required pipeline edge"); failures++;
        end
        rst_n = 1'b0;
        repeat (3) @(negedge clk);
        if (key_tgl !== 1'b0 || key_bits0 !== 32'd0 || key_bits1 !== 32'd0 || key_bits2 !== 32'd0) begin
            $display("FAIL: reset did not cancel pending key snapshot"); failures++;
        end
        rst_n = 1'b1;
        repeat (3) @(negedge clk);
        if (key_tgl !== 1'b0 || key_bits0 !== 32'd0 || key_bits1 !== 32'd0 || key_bits2 !== 32'd0) begin
            $display("FAIL: stale key snapshot escaped after reset release"); failures++;
        end

        if (failures == 0)
            $display("PASS: pcm_udp_ingress protocol, gaps, stalls, reset");
        else
            $fatal(1, "pcm_udp_ingress failures=%0d", failures);
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "pcm_udp_ingress watchdog timeout");
    end
endmodule
