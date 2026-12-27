`timescale 1ns/1ps
module tb_pcm_playout_gap;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst_n = 0;
    reg [32:0] fifo[0:7];
    integer rd_ptr = 0, wr_ptr = 0, count = 0;
    wire [32:0] head = count != 0 ? fifo[rd_ptr & 7] : 33'd0;
    wire m_valid = count != 0;
    wire m_ready, stream_active;
    wire [31:0] pcm_l, pcm_r, underrun_count;
    wire pcm_valid, pcm_gap, underrun;
    wire [2:0] level = count[2:0];
    integer consumed = 0, checked_gaps = 0, underrun_markers = 0, errors = 0;
    reg took_sample, took_underrun;
    reg expected_gap[$];

    pcm_playout #(.CLK_HZ(4),.SAMPLE_RATE(1),.PREFILL_FRAMES(2),.LEVEL_WIDTH(3)) dut(
        .clk(clk),.rst_n(rst_n),.m_data(head[31:0]),.m_gap(head[32]),
        .m_valid(m_valid),.m_ready(m_ready),.fifo_level(level),
        .pcm_l(pcm_l),.pcm_r(pcm_r),.pcm_valid(pcm_valid),.pcm_gap(pcm_gap),
        .underrun(underrun),.stream_active(stream_active),.underrun_count(underrun_count));

    always @(posedge clk) begin
        took_sample = rst_n && m_ready;
        took_underrun = rst_n && dut.running && dut.frame_tick && !m_valid;
        if (!rst_n) begin rd_ptr <= 0; wr_ptr <= 0; count <= 0; end
        else if (took_sample) begin rd_ptr <= rd_ptr + 1; count <= count - 1; end
        #1;
        if (rst_n && pcm_valid) begin
            if (took_sample) begin
                if (expected_gap.size() == 0) $fatal(1,"unexpected played sample");
                if (pcm_gap !== expected_gap[0]) begin
                    $display("FAIL: playout gap expected %b got %b",expected_gap[0],pcm_gap);
                    errors = errors + 1;
                end
                void'(expected_gap.pop_front());
                consumed = consumed + 1;
                checked_gaps = checked_gaps + pcm_gap;
            end else if (took_underrun) begin
                if (pcm_gap !== 1'b1) begin
                    $display("FAIL: underrun zero sample missing one-shot gap"); errors = errors + 1;
                end
                underrun_markers = underrun_markers + pcm_gap;
            end else if (pcm_gap !== 1'b0) begin
                $display("FAIL: gap repeated on startup/idle zero output"); errors = errors + 1;
            end
        end
    end

    task automatic push(input bit marker, input bit output_gap, input [15:0] left);
        begin
            @(negedge clk);
            fifo[wr_ptr & 7] = {marker,16'h0000,left};
            wr_ptr = wr_ptr + 1;
            count = count + 1;
            expected_gap.push_back(output_gap);
        end
    endtask

    initial begin
        repeat (3) @(negedge clk); rst_n = 1;
        push(1'b1,1'b1,16'h1001); push(1'b0,1'b0,16'h1002);
        wait (consumed == 2);
        wait (underrun_count != 0);
        repeat (8) @(negedge clk);
        if (pcm_gap) $fatal(1,"gap repeated during empty recovery wait");
        push(1'b0,1'b1,16'h2001); push(1'b0,1'b0,16'h2002);
        wait (consumed == 4);
        repeat (4) @(negedge clk);
        if (checked_gaps != 2 || underrun_markers != 1 || errors != 0 || expected_gap.size() != 0)
            $fatal(1,"playout marker count mismatch sample_gaps=%0d underrun_gaps=%0d errors=%0d",
                checked_gaps,underrun_markers,errors);
        $display("PASS tb_pcm_playout_gap startup, underrun tick once, idle zero clean, recovery once");
        $finish;
    end
    initial begin #10000; $fatal(1,"tb_pcm_playout_gap timeout"); end
endmodule
