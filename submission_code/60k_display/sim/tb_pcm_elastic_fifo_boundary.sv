`timescale 1ns/1ps

module tb_pcm_elastic_fifo_boundary;
    localparam integer ADDR_BITS = 12;
    localparam integer FIFO_DEPTH = 1 << ADDR_BITS;
    reg wr_clk = 1'b0;
    reg rd_clk = 1'b0;
    reg arst_n = 1'b0;
    reg [31:0] in_data = 32'd0;
    wire [32:0] tagged_in_data = {in_data[5:0] == 6'd13, in_data};
    reg in_valid = 1'b0;
    wire in_ready;
    wire [32:0] stage_data;
    wire stage_valid, stage_ready;
    wire [32:0] out_data;
    wire out_valid;
    wire [ADDR_BITS:0] occupancy;
    reg out_ready = 1'b0;

    integer errors = 0;
    integer accepted_total = 0;
    integer delivered_total = 0;
    reg [32:0] expected[$];
    reg [32:0] popped;
    integer i, producer_i, consumer_i;

    always #5 wr_clk = ~wr_clk;
    initial begin
        #1;
        forever #7 rd_clk = ~rd_clk;
    end

    pcm_elastic_buffer2 #(.DATA_WIDTH(33)) u_stage(
        .clk(wr_clk), .rst_n(arst_n),
        .s_data(tagged_in_data), .s_valid(in_valid), .s_ready(in_ready),
        .m_data(stage_data), .m_valid(stage_valid), .m_ready(stage_ready));
    stream_async_fifo #(.ADDR_BITS(ADDR_BITS), .DATA_WIDTH(33)) u_fifo(
        .wr_clk(wr_clk), .rd_clk(rd_clk), .arst_n(arst_n),
        .s_data(stage_data), .s_valid(stage_valid), .s_ready(stage_ready),
        .m_data(out_data), .m_valid(out_valid), .m_ready(out_ready),
        .rd_occupancy(occupancy));

    always @(negedge arst_n) begin
        expected.delete();
        accepted_total = 0;
        delivered_total = 0;
    end
    always @(posedge wr_clk) begin
        if (arst_n && in_valid && in_ready) begin
            expected.push_back(tagged_in_data);
            accepted_total = accepted_total + 1;
        end
    end
    always @(posedge rd_clk) begin
        if (arst_n && out_valid && out_ready) begin
            if (expected.size() == 0) begin
                $display("ERROR: unexpected output %09x at %0t", out_data, $time);
                errors = errors + 1;
            end else begin
                if (out_data !== expected[0]) begin
                    $display("ERROR: expected %09x got %09x at %0t",
                             expected[0], out_data, $time);
                    errors = errors + 1;
                end
                popped = expected.pop_front();
            end
            delivered_total = delivered_total + 1;
        end
    end

    task automatic send_one(input [31:0] value);
        begin
            @(negedge wr_clk);
            in_data = value;
            in_valid = 1'b1;
            while (!in_ready) @(negedge wr_clk);
            @(posedge wr_clk);
            @(negedge wr_clk);
            in_valid = 1'b0;
        end
    endtask

    task automatic drain_all;
        integer guard;
        begin
            out_ready = 1'b1;
            guard = 0;
            while ((expected.size() != 0 || out_valid || stage_valid) && guard < 20000) begin
                @(negedge rd_clk);
                guard = guard + 1;
            end
            if (guard >= 20000) begin
                $display("ERROR: timed out draining boundary, expected=%0d stage_count=%0d",
                         expected.size(), u_stage.count);
                errors = errors + 1;
            end
            repeat (5) @(negedge rd_clk);
            out_ready = 1'b0;
        end
    endtask

    initial begin
        repeat (4) @(negedge wr_clk);
        arst_n = 1'b1;
        repeat (6) @(negedge wr_clk);

        // All 4096 FIFO entries plus both elastic entries remain usable.
        for (i = 0; i < FIFO_DEPTH + 2; i = i + 1)
            send_one(32'hA500_0000 | i);
        repeat (8) @(negedge wr_clk);
        if (expected.size() != FIFO_DEPTH + 2 || stage_ready !== 1'b0 ||
            in_ready !== 1'b0 || out_valid !== 1'b1) begin
            $display("ERROR: combined full boundary wrong exp=%0d stage=%0d fifo_ready=%b in_ready=%b out_valid=%b",
                     expected.size(), u_stage.count, stage_ready, in_ready, out_valid);
            errors = errors + 1;
        end

        // Hold a unique extra word while full, then drain and accept it.
        @(negedge wr_clk);
        in_data = 32'hA5FF_FFFE;
        in_valid = 1'b1;
        repeat (4) @(negedge wr_clk);
        if (in_ready !== 1'b0) begin
            $display("ERROR: source was accepted while the combined boundary was full");
            errors = errors + 1;
        end
        out_ready = 1'b1;
        while (!in_ready) @(negedge wr_clk);
        @(posedge wr_clk);
        @(negedge wr_clk);
        in_valid = 1'b0;
        drain_all();
        if (expected.size() != 0 || accepted_total != delivered_total) begin
            $display("ERROR: boundary drain mismatch accepted=%0d delivered=%0d pending=%0d",
                     accepted_total, delivered_total, expected.size());
            errors = errors + 1;
        end

        // Reset with both FIFO and elastic stage populated; stale words vanish.
        out_ready = 1'b0;
        for (i = 0; i < FIFO_DEPTH + 2; i = i + 1)
            send_one(32'hB600_0000 | i);
        repeat (2) @(negedge wr_clk);
        arst_n = 1'b0;
        repeat (4) @(negedge wr_clk);
        repeat (4) @(negedge rd_clk);
        if (stage_valid || out_valid) begin
            $display("ERROR: reset did not empty/close the boundary stage");
            errors = errors + 1;
        end
        arst_n = 1'b1;
        repeat (6) @(negedge wr_clk);
        if (!in_ready || stage_valid || out_valid) begin
            $display("ERROR: reset release did not reopen an empty boundary");
            errors = errors + 1;
        end

        // Continuous source traffic with a deterministic downstream stall pattern.
        fork
            begin
                @(negedge wr_clk);
                in_valid = 1'b1;
                in_data = 32'hC000_0000;
                for (producer_i = 0; producer_i < 512; producer_i = producer_i + 1) begin
                    while (!in_ready) @(negedge wr_clk);
                    @(posedge wr_clk);
                    @(negedge wr_clk);
                    in_data = 32'hC000_0000 | (producer_i + 1);
                end
                in_valid = 1'b0;
            end
            begin
                for (consumer_i = 0; consumer_i < 1400; consumer_i = consumer_i + 1) begin
                    @(negedge rd_clk);
                    out_ready = ((consumer_i % 19) >= 3) && ((consumer_i % 53) < 48);
                end
                out_ready = 1'b1;
            end
        join
        drain_all();
        if (expected.size() != 0 || accepted_total != delivered_total) begin
            $display("ERROR: continuous stream mismatch accepted=%0d delivered=%0d pending=%0d",
                     accepted_total, delivered_total, expected.size());
            errors = errors + 1;
        end

        if (errors == 0)
            $display("PASS: pcm elastic/FIFO full-empty-reset-continuous-order accepted=%0d delivered=%0d",
                     accepted_total, delivered_total);
        else
            $fatal(1, "elastic/FIFO boundary errors=%0d", errors);
        $finish;
    end

    initial begin
        #500000;
        $fatal(1, "elastic/FIFO boundary watchdog timeout");
    end
endmodule
