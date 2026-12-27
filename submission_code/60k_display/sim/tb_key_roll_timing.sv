`timescale 1ns/1ps
module tb_key_roll_timing;
    reg clk = 1'b0;
    reg reset = 1'b1;
    reg blank = 1'b1;
    reg frame_start = 1'b0;
    reg [127:0] key_state = 128'd0;
    reg [11:0] raddr_a = 12'd0;
    reg [11:0] raddr_b = 12'd0;
    wire [127:0] key_held;
    wire [7:0] rdata_a, rdata_b, frame_no;
    wire dbg_busy;

    always #5 clk = ~clk;

    key_roll dut (
        .clk(clk), .reset(reset), .blank(blank), .frame_start(frame_start),
        .key_state(key_state), .key_held(key_held),
        .raddr_a(raddr_a), .rdata_a(rdata_a),
        .raddr_b(raddr_b), .rdata_b(rdata_b),
        .frame_no(frame_no), .dbg_busy(dbg_busy)
    );

    task pulse_frame;
        begin
            @(negedge clk); frame_start = 1'b1;
            @(negedge clk); frame_start = 1'b0;
        end
    endtask

    task next_frame;
        begin
            blank = 1'b0;
            repeat (2) @(negedge clk);
            blank = 1'b1;
            pulse_frame();
            wait (dut.fst == dut.S_DONE);
            repeat (2) @(negedge clk);
        end
    endtask

    integer i;
    initial begin
        repeat (3) @(negedge clk);
        reset = 1'b0;
        pulse_frame();
        wait (dut.fst == dut.S_DONE);
        repeat (2) @(negedge clk);

        if (!dut.init_done) $fatal(1, "history initialization did not finish");
        if (dut.win[0] !== 8'd0 || dut.win[127] !== 8'd0)
            $fatal(1, "window initialization failed");
        for (i = 0; i < 4096; i = i + 1)
            if (dut.mem_a[i] !== 8'd0 || dut.mem_b[i] !== 8'd0)
                $fatal(1, "history RAM initialization failed at %0d", i);

        key_state[0] = 1'b1;
        key_state[1] = 1'b1;
        next_frame();
        if (key_held[0] !== 1'b1 || key_held[1] !== 1'b1)
            $fatal(1, "frame key snapshot failed");
        if (dut.win[0] !== 8'h80 || dut.win[1] !== 8'h80)
            $fatal(1, "first history update failed: %h %h", dut.win[0], dut.win[1]);

        key_state[1] = 1'b0;
        next_frame();
        if (dut.win[0] !== 8'hc0 || dut.win[1] !== 8'h40)
            $fatal(1, "history shift failed: %h %h", dut.win[0], dut.win[1]);
        if (dut.mem_a[0] !== 8'hc0 || dut.mem_b[32] !== 8'h40)
            $fatal(1, "history RAM commit failed: %h %h", dut.mem_a[0], dut.mem_b[32]);
        if (dbg_busy) $fatal(1, "unexpected blank overrun");

        // Abort a pass part-way (blank ends after ~40 lanes). The next frame
        // must rotate win[] back into lane order and keep the history.
        key_state[0] = 1'b0;
        blank = 1'b0; repeat (2) @(negedge clk); blank = 1'b1;
        pulse_frame();
        repeat (130) @(negedge clk);
        blank = 1'b0;
        repeat (4) @(negedge clk);
        if (!dbg_busy || dut.ring_pos == 7'd0)
            $fatal(1, "abort scenario did not leave a part-rotated ring");
        if (!dut.init_done) $fatal(1, "abort must not force a history re-clear");
        repeat (2) @(negedge clk);
        blank = 1'b1;
        pulse_frame();
        wait (dut.fst == dut.S_DONE);
        repeat (2) @(negedge clk);
        if (dut.ring_pos !== 7'd0) $fatal(1, "ring not realigned: pos=%0d", dut.ring_pos);
        // Lane 0: c0 -> (aborted pass shifted 0 in) 60 -> 30.
        // Lane 1: 40 -> 20 -> 10. Lane 100 was never touched by the abort.
        if (dut.win[0] !== 8'h30 || dut.win[1] !== 8'h10 || dut.win[100] !== 8'h00)
            $fatal(1, "history after realign: %h %h %h", dut.win[0], dut.win[1], dut.win[100]);
        if (dut.mem_a[0] !== 8'h30) $fatal(1, "history RAM after realign: %h", dut.mem_a[0]);

        $display("PASS key_roll clear, lane history, key snapshot, and dual-port readback");
        $display("PASS key_roll aborted pass realigned without clearing history");
        $finish;
    end

    initial begin
        #200000;
        $fatal(1, "timeout");
    end
endmodule
