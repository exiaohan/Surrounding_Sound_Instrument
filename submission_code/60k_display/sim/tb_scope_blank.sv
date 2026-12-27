`timescale 1ns/1ps
module tb_scope_blank;
    reg clk = 1'b0;
    reg reset = 1'b1;
    reg blank = 1'b0;
    reg frame_start = 1'b0;
    reg samp_we = 1'b0;
    reg [15:0] samp_l = 16'd0;
    reg [15:0] samp_r = 16'd0;
    reg [9:0] wav_addr = 10'd0;
    reg [12:0] lis_addr = 13'd0;
    wire [15:0] wav_l, wav_r, lis_new, lis_old;
    wire dbg_busy;

    always #5 clk = ~clk;

    scope_buffers dut (
        .clk(clk), .reset(reset), .blank(blank), .frame_start(frame_start),
        .samp_we(samp_we), .samp_l(samp_l), .samp_r(samp_r),
        .wav_addr(wav_addr), .wav_l(wav_l), .wav_r(wav_r),
        .lis_addr(lis_addr), .lis_new(lis_new), .lis_old(lis_old),
        .lis_scan_valid(1'b0), .lis_scan_row_start(1'b0),
        .lis_scan_row(9'd0), .lis_scan_col(5'd0),
        .ddr_calibration_ready(1'b0), .ddr_calibration_good(1'b0),
        .ddr_bitmap_ready(), .ddr_bitmap_error(),
        .ddr_req_valid(), .ddr_req_ready(1'b0), .ddr_req_write(),
        .ddr_req_addr(), .ddr_req_wdata(), .ddr_req_wmask(),
        .ddr_rsp_valid(1'b0), .ddr_rsp_data(128'd0),
        .dbg_busy(dbg_busy)
    );

    initial begin
        repeat (3) @(negedge clk);
        reset = 1'b0;

        // Start from an active clear state with pending write data. The FSM
        // must abort, while the blank-qualified write port must stay closed.
        @(negedge clk);
        dut.fst = dut.S_CLR;
        dut.fsm_active = 1'b1;
        dut.clr_i = 13'd1;
        dut.plane_sel = 1'b0;
        dut.lis_we = 1'b1;
        dut.lis_wa = 13'd1;
        dut.lis_wd = 16'hbeef;

        @(posedge clk); #1;
        if (dut.fst !== dut.S_IDLE)
            $fatal(1, "scope FSM did not abort at active video");
        repeat (2) @(posedge clk); #1;
        if (dut.lis_p0_lo[1] !== 16'd0)
            $fatal(1, "Lissajous RAM wrote outside blank");
        if (!dbg_busy)
            $fatal(1, "blank overrun diagnostic did not set");

        $display("PASS scope FSM hard stop and blank-qualified memory writes");
        $finish;
    end

    initial begin
        #50000;
        $fatal(1, "timeout");
    end
endmodule
