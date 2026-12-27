`timescale 1ns/1ns
//=============================================================================
//  spectrum_peak_hold.v --- frame-locked peak markers for the 120 columns
//
//  The renderer already reads the display-height tables at dsp_addr once per
//  pixel. This block shadows that read: a 128 x 26 bit BSRAM, addressed by the
//  same dsp_addr, returns {hold_r, peak_r, hold_l, peak_l} with the same one
//  clock latency as dsp_h_l/dsp_h_r, so the renderer can treat peak_l/peak_r
//  exactly like the heights.
//
//  Update: during visible row UPDATE_ROW the renderer sweeps every column
//  left to right. On the first pixel of each column the current height and
//  the stored peak (both already on the read ports) are registered, the new
//  peak is computed one clock later and written back. Each column is
//  therefore updated exactly once per video frame (60.6 Hz), so hold and fall
//  times are fixed in frames and do not depend on FFT scheduling:
//    height >= peak : peak = height, hold = HOLD_FRAMES
//    hold   != 0    : hold - 1
//    otherwise      : peak falls FALL_PX per frame
//  Default 24 frames (~0.40 s) hold and 2 px/frame (~121 px/s) fall.
//=============================================================================
module spectrum_peak_hold #(
    parameter integer HOLD_FRAMES = 24,
    parameter integer FALL_PX     = 2,
    parameter integer UPDATE_ROW  = 0
) (
    input  wire        clk,
    input  wire        reset,
    input  wire [6:0]  rd_addr,     // renderer dsp_addr (combinational, T1)
    input  wire [13:0] pixel_x,     // renderer input pixel (one clock before
    input  wire [13:0] pixel_y,     //   the stage that drives rd_addr)
    input  wire [7:0]  h_l,         // table outputs, 1 clock after rd_addr
    input  wire [7:0]  h_r,
    output wire [7:0]  peak_l,      // aligned with h_l/h_r
    output wire [7:0]  peak_r
);
    localparam [4:0] HOLD = HOLD_FRAMES[4:0];
    localparam [7:0] FALL = FALL_PX[7:0];

    (* syn_ramstyle = "block_ram" *) reg [25:0] mem [0:127];
    integer i;
    initial for (i = 0; i < 128; i = i + 1) mem[i] = 26'd0;

    reg [25:0] rd_q;
    reg [6:0]  addr_q, last_col;
    reg        row_q, sweep_d;
    always @(posedge clk) rd_q <= mem[rd_addr];
    // Out-of-range addresses read zero heights, exactly like fft_engine.
    assign peak_l = (addr_q < 7'd120) ? rd_q[7:0]   : 8'd0;
    assign peak_r = (addr_q < 7'd120) ? rd_q[20:13] : 8'd0;

    // Stage A: capture column, heights and stored state on a column change.
    reg        upd_a;
    reg [6:0]  wa_a;
    reg [7:0]  hl_a, hr_a, pl_a, pr_a;
    reg [4:0]  tl_a, tr_a;
    // Stage B: write back.
    reg        we_b;
    reg [6:0]  wa_b;
    reg [25:0] wd_b;

    function [12:0] next_state;     // {hold[4:0], peak[7:0]}
        input [7:0] h, p;
        input [4:0] t;
        begin
            if (h >= p)            next_state = {HOLD, h};
            else if (t != 5'd0)    next_state = {t - 5'd1, p};
            else if (p > FALL)     next_state = {5'd0, p - FALL};
            else                   next_state = 13'd0;
        end
    endfunction

    always @(posedge clk) begin
        if (reset) begin
            addr_q <= 7'd0; last_col <= 7'd127; row_q <= 1'b0; sweep_d <= 1'b0;
            upd_a <= 1'b0; we_b <= 1'b0;
            wa_a <= 7'd0; wa_b <= 7'd0; wd_b <= 26'd0;
            hl_a <= 8'd0; hr_a <= 8'd0; pl_a <= 8'd0; pr_a <= 8'd0;
            tl_a <= 5'd0; tr_a <= 5'd0;
        end else begin
            addr_q <= rd_addr;
            // sweep_d matches the renderer's px_r/py_r stage (which drives
            // rd_addr); row_q then lines up with addr_q. x >= 1280 is
            // excluded because the renderer's 7-bit column wraps there, and
            // x == 0 because blanking also reports x = 0 (and y = 0 during
            // vertical blank); column 0 is still seen at x = 1..10.
            sweep_d <= (pixel_y == UPDATE_ROW) && (pixel_x != 14'd0) &&
                       (pixel_x < 14'd1280);
            row_q  <= sweep_d;
            // h_l/h_r/rd_q now describe addr_q. last_col makes every column
            // fire exactly once per frame even though it spans ~11 pixels.
            upd_a <= row_q && (addr_q < 7'd120) && (addr_q != last_col);
            if (row_q && (addr_q < 7'd120) && (addr_q != last_col))
                last_col <= addr_q;
            wa_a  <= addr_q;
            hl_a  <= h_l;       hr_a <= h_r;
            pl_a  <= rd_q[7:0]; pr_a <= rd_q[20:13];
            tl_a  <= rd_q[12:8]; tr_a <= rd_q[25:21];
            we_b  <= upd_a;
            wa_b  <= wa_a;
            wd_b  <= {next_state(hr_a, pr_a, tr_a), next_state(hl_a, pl_a, tl_a)};
        end
    end
    always @(posedge clk) if (we_b) mem[wa_b] <= wd_b;
endmodule
