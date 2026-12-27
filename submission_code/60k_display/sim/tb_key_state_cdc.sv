`timescale 1ns/1ps
module tb_key_state_cdc;
    reg clk = 0;
    always #10 clk = ~clk;
    reg src_toggle = 0;
    reg dst_reset_n = 0;
    reg [31:0] src_bits0 = 0, src_bits1 = 0, src_bits2 = 0;
    wire [127:0] keys88, stats96;

    key_state_cdc #(.PAYLOAD_BITS(88)) cdc_keys(
        .src_toggle(src_toggle), .src_bits0(src_bits0), .src_bits1(src_bits1),
        .src_bits2(src_bits2), .dst_clk(clk), .dst_reset_n(dst_reset_n), .dst_bits(keys88));
    key_state_cdc #(.PAYLOAD_BITS(96)) cdc_stats(
        .src_toggle(src_toggle), .src_bits0(src_bits0), .src_bits1(src_bits1),
        .src_bits2(src_bits2), .dst_clk(clk), .dst_reset_n(dst_reset_n), .dst_bits(stats96));

    initial begin
        repeat (3) @(posedge clk);
        #1 dst_reset_n = 1;
        @(negedge clk);
        src_bits0 = 32'h89abcdef;
        src_bits1 = 32'h01234567;
        src_bits2 = 32'hfedcba98;
        src_toggle = 1;
        repeat (10) @(posedge clk);
        #1;
        if (keys88 !== {40'd0,24'hdcba98,32'h01234567,32'h89abcdef})
            $fatal(1, "88-bit key CDC mask changed: %032x", keys88);
        if (stats96 !== {32'd0,32'hfedcba98,32'h01234567,32'h89abcdef})
            $fatal(1, "96-bit telemetry CDC discarded high bits: %032x", stats96);

        @(negedge clk);
        src_bits0 = 32'h80000001;
        src_bits1 = 32'hffffffff;
        src_bits2 = 32'hffffffff;
        src_toggle = 0;
        repeat (10) @(posedge clk);
        #1;
        if (keys88 !== {40'd0,24'hffffff,32'hffffffff,32'h80000001})
            $fatal(1, "88-bit key CDC mask failed on second publish: %032x", keys88);
        if (stats96 !== {32'd0,32'hffffffff,32'hffffffff,32'h80000001})
            $fatal(1, "96-bit telemetry CDC second snapshot mismatch: %032x", stats96);
        $display("TB_KEY_STATE_CDC_PASS 88-bit mask and full 96-bit snapshot");
        $finish;
    end
    initial begin
        #5000;
        $fatal(1, "CDC simulation timeout");
    end
endmodule
