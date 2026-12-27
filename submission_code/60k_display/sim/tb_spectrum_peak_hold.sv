`timescale 1ns/1ps
// Frame-level regression for spectrum_peak_hold: each column must update
// exactly once per frame (rise, hold, linear fall), the read port must align
// with the height-table read, and blanking (x = 0, y = 0) must not update.
module tb_spectrum_peak_hold;
    localparam integer HOLD = 24, FALL = 2;
    localparam integer HTOTAL = 2200, ROWS = 12, VBLANK = 3;
    reg clk = 0, reset = 1;
    always #3.333 clk = ~clk;

    reg  [13:0] px_s = 0, py_s = 0;     // spectrum_top px_s/py_s
    reg  [13:0] px_r = 0;                // renderer px_r
    wire [12:0] x3 = {px_r[10:0], 1'b0} + {2'b0, px_r[10:0]};
    wire [6:0]  dsp_addr = x3[12:5];
    reg  [7:0]  tbl_l [0:127], tbl_r [0:127];
    reg  [7:0]  h_l = 0, h_r = 0;
    wire [7:0]  peak_l, peak_r;

    spectrum_peak_hold #(.HOLD_FRAMES(HOLD), .FALL_PX(FALL)) dut(
        .clk(clk), .reset(reset), .rd_addr(dsp_addr), .pixel_x(px_s), .pixel_y(py_s),
        .h_l(h_l), .h_r(h_r), .peak_l(peak_l), .peak_r(peak_r));

    always @(posedge clk) begin
        px_r <= px_s;
        h_l <= (dsp_addr < 120) ? tbl_l[dsp_addr] : 8'd0;
        h_r <= (dsp_addr < 120) ? tbl_r[dsp_addr] : 8'd0;
    end

    integer mp_l [0:119], mt_l [0:119], mp_r [0:119], mt_r [0:119];
    integer frame, row, hx, c, checked = 0;
    reg [6:0] addr_d;
    always @(posedge clk) addr_d <= dsp_addr;

    task automatic model_step(inout integer p, inout integer t, input integer h);
        begin
            if (h >= p) begin p = h; t = HOLD; end
            else if (t != 0) t = t - 1;
            else if (p > FALL) p = p - FALL;
            else p = 0;
        end
    endtask

    function integer stim_l(input integer f, input integer col);
        // column 5: one 100 px hit at frame 1; column 60: rising ramp then
        // silence; column 119: constant 40; others: deterministic noise.
        begin
            if (col == 5) stim_l = (f == 1) ? 100 : 0;
            else if (col == 60) stim_l = (f < 10) ? f * 15 : 0;
            else if (col == 119) stim_l = 40;
            else stim_l = ((col * 37 + f * 11) % 23 == 0) ? (col % 160) : 0;
        end
    endfunction

    initial begin
        for (c = 0; c < 128; c = c + 1) begin tbl_l[c] = 0; tbl_r[c] = 0; end
        for (c = 0; c < 120; c = c + 1) begin mp_l[c]=0; mt_l[c]=0; mp_r[c]=0; mt_r[c]=0; end
        repeat (5) @(posedge clk);
        reset = 0;
        for (frame = 0; frame < 70; frame = frame + 1) begin
            // Present this frame's heights during vertical blank.
            for (c = 0; c < 120; c = c + 1) begin
                tbl_l[c] = stim_l(frame, c);
                tbl_r[c] = (c == 7) ? ((frame == 3) ? 160 : 0) : stim_l(frame + 5, c) / 2;
            end
            for (row = 0; row < VBLANK; row = row + 1)
                for (hx = 0; hx < HTOTAL; hx = hx + 1) begin
                    @(negedge clk); px_s = 0; py_s = 0;
                end
            for (c = 0; c < 120; c = c + 1) begin
                model_step(mp_l[c], mt_l[c], tbl_l[c]);
                model_step(mp_r[c], mt_r[c], tbl_r[c]);
            end
            for (row = 0; row < ROWS; row = row + 1)
                for (hx = 0; hx < HTOTAL; hx = hx + 1) begin
                    @(negedge clk);
                    px_s = (hx < 1920) ? hx : 0;
                    py_s = row;
                    // Rows >= 2 read back a completed update.
                    if (row >= 2 && addr_d < 120 && hx > 4 && hx < 1280) begin
                        if (peak_l !== mp_l[addr_d] || peak_r !== mp_r[addr_d])
                            $fatal(1, "frame %0d col %0d: peak L/R %0d/%0d expected %0d/%0d",
                                   frame, addr_d, peak_l, peak_r, mp_l[addr_d], mp_r[addr_d]);
                        checked = checked + 1;
                    end
                end
        end
        // col 5: 100 at f1, hold f2..25, fall 2 px over f26..69 -> 12; col 7 R: 160 at f3 -> 76.
        if (mp_l[5] != 12 || mp_l[119] != 40 || mp_r[7] != 76)
            $fatal(1, "model did not exercise hold/fall as intended");
        $display("TB_SPECTRUM_PEAK_HOLD_PASS frames=%0d checked=%0d", frame, checked);
        $finish;
    end
endmodule
