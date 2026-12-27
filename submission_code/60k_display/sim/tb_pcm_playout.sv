`timescale 1ns/1ps
module tb_pcm_playout;
    localparam integer CLK_HZ = 1000;
    localparam integer SAMPLE_RATE = 100;
    localparam integer PREFILL = 3;

    reg clk = 0;
    reg rst_n = 0;
    always #5 clk = ~clk;

    wire [31:0] m_data;
    wire m_valid, m_ready;
    wire [10:0] fifo_level;
    reg push = 0;
    reg [31:0] push_data = 0;
    wire [31:0] pcm_l, pcm_r;
    wire pcm_valid, underrun, stream_active;

    reg [31:0] mem [0:15];
    integer rd_ptr = 0;
    integer wr_ptr = 0;
    integer count = 0;
    integer cycle_num = 0;
    integer last_pcm_cycle = -1;
    integer samples_seen = 0;
    integer real_frames_seen = 0;
    integer errors = 0;

    assign m_valid = (count != 0);
    assign fifo_level = count[10:0];
    assign m_data = m_valid ? mem[rd_ptr & 15] : 32'd0;

    pcm_playout #(
        .CLK_HZ(CLK_HZ), .SAMPLE_RATE(SAMPLE_RATE),
        .PREFILL_FRAMES(PREFILL), .LEVEL_WIDTH(11)
    ) dut (
        .clk(clk), .rst_n(rst_n), .m_data(m_data), .m_valid(m_valid),
        .m_ready(m_ready), .fifo_level(fifo_level),
        .pcm_l(pcm_l), .pcm_r(pcm_r), .pcm_valid(pcm_valid),
        .underrun(underrun), .stream_active(stream_active)
    );

    reg expected_valid = 0;
    reg [31:0] expected_word = 0;
    always @(posedge clk) begin
        if (!rst_n) begin
            rd_ptr <= 0; wr_ptr <= 0; count <= 0;
            expected_valid = 0;
            last_pcm_cycle = -1;
        end else begin
            cycle_num = cycle_num + 1;
            if (push) begin
                mem[wr_ptr & 15] <= push_data;
                wr_ptr <= wr_ptr + 1;
            end
            expected_valid = m_ready;
            if (m_ready) begin
                expected_word = m_data;
                rd_ptr <= rd_ptr + 1;
                real_frames_seen = real_frames_seen + 1;
            end
            count <= count + push - m_ready;
            #1;
            if (pcm_valid) begin
                samples_seen = samples_seen + 1;
                if (last_pcm_cycle >= 0 && cycle_num-last_pcm_cycle != 10) begin
                    $display("ERROR: PCM cadence was %0d clocks, expected 10", cycle_num-last_pcm_cycle);
                    errors = errors + 1;
                end
                last_pcm_cycle = cycle_num;
                if (expected_valid) begin
                    if (pcm_l !== {expected_word[15:0],16'b0} ||
                        pcm_r !== {expected_word[31:16],16'b0}) begin
                        $display("ERROR: PCM mapping got L=%08x R=%08x expected word=%08x", pcm_l, pcm_r, expected_word);
                        errors = errors + 1;
                    end
                end else if (pcm_l !== 0 || pcm_r !== 0) begin
                    $display("ERROR: underflow output was not silence");
                    errors = errors + 1;
                end
            end
        end
    end

    task automatic enqueue(input [31:0] value);
        begin
            @(negedge clk); push_data = value; push = 1;
            @(negedge clk); push = 0;
        end
    endtask

    task automatic wait_samples(input integer target);
        integer guard;
        begin
            guard = 0;
            while (samples_seen < target && guard < 100) begin
                @(negedge clk); guard = guard + 1;
            end
            if (samples_seen < target) $fatal(1, "timeout waiting for PCM sample %0d", target);
        end
    endtask

    task automatic wait_real_frames(input integer target);
        integer guard;
        begin
            guard = 0;
            while (real_frames_seen < target && guard < 200) begin
                @(negedge clk); guard = guard + 1;
            end
            if (real_frames_seen < target) $fatal(1, "timeout waiting for real PCM frame %0d", target);
        end
    endtask

    initial begin
        repeat (3) @(posedge clk);
        @(negedge clk); rst_n = 1;
        repeat (25) @(posedge clk);
        if (samples_seen < 2 || stream_active || m_ready)
            $fatal(1, "zero cadence was not maintained while waiting for prefill");

        // Signed endpoint and negative samples verify channel order and Q1.31
        // placement (the 16 low bits must remain zero).
        enqueue({16'h8000,16'h7FFF});
        enqueue({16'h8001,16'h8000});
        if (stream_active || m_ready) $fatal(1, "playout started below prefill threshold");
        enqueue({16'h1234,16'hFEDC});
        wait_real_frames(3);
        if (count != 0) $fatal(1, "three FIFO frames were not consumed exactly once");

        // Empty on the next scheduled tick emits one silent frame, sets sticky
        // underrun, and returns to prefill instead of free-running garbage.
        wait_samples(samples_seen + 1);
        if (!underrun || pcm_l !== 0 || pcm_r !== 0 || stream_active)
            $fatal(1, "underflow did not emit silence and return to prefill");
        begin : wait_silence_ticks
            integer old_samples;
            old_samples = samples_seen;
            repeat (20) @(posedge clk);
            #2;
            if (samples_seen < old_samples + 1 || m_ready)
                $fatal(1, "zero PCM cadence stopped during underflow prefill");
        end

        begin : resume_frames
            integer target;
            target = real_frames_seen + 3;
        enqueue({16'hFFFE,16'h0002});
        enqueue({16'h7F00,16'h8100});
        enqueue({16'h0100,16'hFF00});
            wait_real_frames(target);
        end
        if (!underrun) $fatal(1, "underrun flag was not sticky through recovery");
        begin : second_underflow
            integer guard;
            guard = 0;
            while (stream_active && guard < 20) begin @(negedge clk); guard = guard + 1; end
            if (stream_active) $fatal(1, "stream did not stop after second underflow");
        end

        // Reset clears the sticky flag, pending cadence, and outputs.
        @(negedge clk); rst_n = 0;
        repeat (2) @(posedge clk);
        #1;
        if (pcm_valid || underrun || stream_active || pcm_l !== 0 || pcm_r !== 0)
            $fatal(1, "reset did not clear playout state");
        if (errors == 0) $display("PASS tb_pcm_playout continuous 10-clock cadence, prefill, signed map, underflow/resume, reset");
        else $fatal(1, "%0d PCM playout errors", errors);
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "tb_pcm_playout timeout");
    end
endmodule
