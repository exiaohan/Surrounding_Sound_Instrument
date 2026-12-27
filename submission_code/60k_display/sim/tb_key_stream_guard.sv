`timescale 1ns/1ps
module tb_key_stream_guard;
    localparam integer GRACE = 8;
    reg clk = 0;
    always #10 clk = ~clk;

    reg reset = 1;
    reg stream_active = 0;
    reg [127:0] key_bits = 0;
    wire [127:0] guarded_key_bits;
    integer failures = 0;

    key_stream_guard #(.GRACE_CYCLES(GRACE)) dut (
        .clk(clk), .reset(reset), .stream_active(stream_active),
        .key_bits(key_bits), .guarded_key_bits(guarded_key_bits)
    );

    task tick;
        begin @(posedge clk); #1; end
    endtask

    task expect_keys(input [127:0] expected, input [255:0] label_text);
        begin
            if (guarded_key_bits !== expected) begin
                $display("FAIL %0s: got=%032x expected=%032x", label_text,
                         guarded_key_bits, expected);
                failures = failures + 1;
            end
        end
    endtask

    initial begin
        repeat (2) tick();
        reset = 0;
        tick();
        expect_keys(0, "reset/idle");

        // First active sample publishes the full 128-bit map immediately.
        @(negedge clk); key_bits = 128'h00000000000000000000000080000021;
        stream_active = 1;
        tick();
        expect_keys(128'h00000000000000000000000080000021, "first active");

        // A single underrun pauses playout, but the key map survives the
        // complete grace window. Activity returning restarts the watchdog.
        @(negedge clk); stream_active = 0;
        repeat (GRACE-1) tick();
        expect_keys(128'h00000000000000000000000080000021, "short underrun");
        @(negedge clk); stream_active = 1;
        tick();
        expect_keys(128'h00000000000000000000000080000021, "activity resumed");

        // Note-off is forwarded immediately even while playout is inactive.
        @(negedge clk); stream_active = 0; key_bits = 0;
        tick();
        expect_keys(0, "immediate note-off");

        // A new key update while inactive is also forwarded, then a sustained
        // no-stream interval clears it on exactly the GRACE-th idle edge.
        @(negedge clk); stream_active = 1;
        tick();
        @(negedge clk); stream_active = 0;
        key_bits = 128'h00000000000000000000000000000008;
        tick();
        expect_keys(128'h8, "inactive key update");
        repeat (GRACE-2) tick();
        expect_keys(128'h8, "before timeout");
        tick();
        expect_keys(0, "timeout clears keys");
        repeat (GRACE+2) tick();
        expect_keys(0, "timeout remains cleared");

        // A same-valued retained key map is restored once stream playback
        // resumes after a true timeout.
        @(negedge clk); stream_active = 1;
        tick();
        expect_keys(128'h8, "new active session");

        @(negedge clk); reset = 1;
        tick();
        expect_keys(0, "reset clears");

        if (failures == 0) $display("PASS tb_key_stream_guard grace, restart, immediate key update, timeout, reset");
        else $fatal(1, "tb_key_stream_guard failures=%0d", failures);
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "tb_key_stream_guard timeout");
    end
endmodule
