`timescale 1ns/1ps
module tb_pcm_cdc_gap;
    reg src_clk = 0, dst_clk = 0;
    always #7 src_clk = ~src_clk;
    always #5 dst_clk = ~dst_clk;
    reg src_reset_n = 0, dst_reset_n = 0;
    reg src_valid = 0, src_gap = 0;
    reg [31:0] src_l = 0, src_r = 0;
    wire dst_valid, dst_gap, src_overflow;
    wire [15:0] dst_l, dst_r;
    integer seen = 0, errors = 0;
    reg [32:0] expected[$];

    pcm_cdc dut(.src_clk(src_clk),.src_reset_n(src_reset_n),.src_valid(src_valid),
        .src_l(src_l),.src_r(src_r),.src_gap(src_gap),.dst_clk(dst_clk),
        .dst_reset_n(dst_reset_n),.dst_valid(dst_valid),.dst_l(dst_l),
        .dst_r(dst_r),.dst_gap(dst_gap),.src_overflow(src_overflow));

    always @(posedge dst_clk) begin
        if (dst_valid) begin
            if (expected.size() == 0) begin
                $display("FAIL: unexpected CDC output"); errors = errors + 1;
            end else begin
                if ({dst_gap,dst_l,dst_r} !== expected[0]) begin
                    $display("FAIL: CDC bundle expected %09x got %09x",
                        expected[0], {dst_gap,dst_l,dst_r}); errors = errors + 1;
                end
                void'(expected.pop_front());
            end
            seen = seen + 1;
        end else if (dst_gap !== 1'b0) begin
            $display("FAIL: dst_gap asserted without dst_valid"); errors = errors + 1;
        end
    end

    task automatic send(input bit gap, input [15:0] left, input [15:0] right);
        integer guard;
        begin
            guard = 0;
            while (dut.req_toggle != dut.ack_sync[1] && guard < 100) begin
                @(negedge src_clk); guard = guard + 1;
            end
            if (guard == 100) $fatal(1,"CDC mailbox did not become available");
            @(negedge src_clk);
            src_l = {left,16'h0}; src_r = {right,16'h0}; src_gap = gap; src_valid = 1;
            expected.push_back({gap,left,right});
            @(negedge src_clk); src_valid = 0; src_gap = 0;
            guard = 0;
            while (expected.size() != 0 && guard < 100) begin
                @(negedge dst_clk); guard = guard + 1;
            end
            if (guard == 100) $fatal(1,"CDC mailbox output timeout");
        end
    endtask

    initial begin
        repeat (4) @(negedge src_clk);
        src_reset_n = 1; dst_reset_n = 1;
        repeat (8) @(negedge dst_clk);
        send(1'b1,16'h1234,16'h5678);
        send(1'b0,16'h9abc,16'hdef0);
        send(1'b1,16'h0001,16'h8000);
        repeat (5) @(negedge dst_clk);
        if (seen != 3 || src_overflow || expected.size() != 0)
            $fatal(1,"CDC gap test count/overflow mismatch seen=%0d",seen);
        src_reset_n = 0;
        repeat (4) @(negedge src_clk);
        if (dst_valid || dst_gap) $fatal(1,"CDC reset left stale gap data");
        if (errors == 0) $display("PASS tb_pcm_cdc_gap bundled marker and dst_valid alignment");
        else $fatal(1,"CDC gap failures=%0d",errors);
        $finish;
    end
    initial begin #20000; $fatal(1,"tb_pcm_cdc_gap timeout"); end
endmodule
