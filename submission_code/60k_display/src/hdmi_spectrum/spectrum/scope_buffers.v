`timescale 1ns/1ns
//=============================================================================
//  scope_buffers.v  ---  waveform envelope + optional DDR Lissajous bitmap
//
//  All logic is in the pixel clock domain:
//    * 2048-sample ring per channel, written on a synchronized DSP-domain
//      sample strobe (the DAC rate is ~44.1 kHz, so the payload is stable for
//      hundreds of pixel clocks).
//    * during the vertical blank window the FSM
//        1. starts clearing a private Lissajous work plane,
//        2. finds the newest rising zero crossing of L+R (trigger),
//        3. builds a 640-column min/max envelope from 1280 samples while
//           scanning the WHOLE 2048-sample ring for the AGC peak,
//        4. plots 640 interpolated Lissajous points into the fresh plane.
//      Every ring-BSRAM read output only drives a flop: the envelope runs
//      address -> capture -> compare -> update -> write and the points run
//      address -> capture -> AGC shift -> center offset -> plot, so no 16-bit
//      compare or shift-add sits on a DO cone at 150 MHz.  The extra states
//      The default BSRAM mode completes inside the blank window. DDR mode
//      continues drawing across active frames and publishes only at a later
//      frame boundary after all write completions.
//    * the renderer scans the envelope and the current/previous bitmap planes.
//
//  Envelope word: {max8, min8} = signed PCM16 / 256 in pixel units.
//  Lissajous plane: 320x360, 20 words of 16 px per row (rows 0..359 ->
//  addresses 0..7199). The default BSRAM path retains its 4096+4096 banks;
//  USE_DDR selects a three-plane external-memory store with short row caches.
//=============================================================================
module scope_buffers #(
    parameter integer USE_DDR = 0
)(
    input  wire        clk,
    input  wire        reset,
    input  wire        blank,             // vertical blank window (registered)
    input  wire        frame_start,       // 1-cycle pulse at blank start

    input  wire        samp_we,           // DSP-domain sample strobe
    input  wire [15:0] samp_l, samp_r,

    // scan ports (address in one cycle, data out the next)
    input  wire [9:0]  wav_addr,
    output wire [15:0] wav_l, wav_r,
    input  wire [12:0] lis_addr,
    output wire [15:0] lis_new, lis_old,

    // Optional external DDR bitmap interface. req_addr is a native Gowin
    // x16 address, aligned to eight words; rsp_valid completes reads/writes.
    input  wire        lis_scan_valid,
    input  wire        lis_scan_row_start,
    input  wire [8:0]  lis_scan_row,
    input  wire [4:0]  lis_scan_col,
    input  wire        ddr_calibration_ready,
    input  wire        ddr_calibration_good,
    output wire        ddr_bitmap_ready,
    output wire        ddr_bitmap_error,
    output wire        ddr_req_valid,
    input  wire        ddr_req_ready,
    output wire        ddr_req_write,
    output wire [27:0] ddr_req_addr,
    output wire [127:0] ddr_req_wdata,
    output wire [15:0] ddr_req_wmask,
    input  wire        ddr_rsp_valid,
    input  wire [127:0] ddr_rsp_data,

    output reg         dbg_busy
);

    localparam integer NENV = 640;        // env columns the waveform region reads
    localparam integer NPK  = 1024;       // envelope steps per frame (whole ring)
    localparam integer LPLANE = 7200;     // 360 rows x 20 words actually drawn
    localparam integer LROW = 20;         // 13-bit words per row

    //------------------------------------------------------------------
    //  sample capture + ring
    //------------------------------------------------------------------
    (* async_reg = "true" *) reg [2:0] we_sync;
    reg [15:0] ring_l [0:2047];
    reg [15:0] ring_r [0:2047];
    reg [10:0] wptr;

    // Reset the synchronizer as well as the write pointer.  An unknown first
    // edge must not create a phantom capture while the video-domain reset is
    // being released.
    always @(posedge clk) begin
        if (reset) we_sync <= 3'b000;
        else       we_sync <= {we_sync[1:0], samp_we};
    end
    wire cap = !reset && (we_sync[2:1] == 2'b01);

    always @(posedge clk) if (cap) ring_l[wptr] <= samp_l;
    always @(posedge clk) if (cap) ring_r[wptr] <= samp_r;
    always @(posedge clk) begin
        if (reset)      wptr <= 11'd0;
        else if (cap)   wptr <= wptr + 11'd1;
    end

    reg  [10:0] rd_idx;
    reg signed [15:0] rd_l, rd_r;
    always @(posedge clk) rd_l <= ring_l[rd_idx];
    always @(posedge clk) rd_r <= ring_r[rd_idx];

    //------------------------------------------------------------------
    //  envelope + Lissajous stores
    //------------------------------------------------------------------
    reg [15:0] env_l [0:1023];
    reg [15:0] env_r [0:1023];
    // The low/high banks cover all 7200 words of the 320x360 plane.
    reg [15:0] lis_p0_lo [0:4095], lis_p1_lo [0:4095];
    reg [15:0] lis_p0_hi [0:4095], lis_p1_hi [0:4095];

    integer i0, li;
    initial begin
        // 1024 iterations stay below Gowin's elaboration unroll limit.
        for (i0 = 0; i0 < 1024; i0 = i0 + 1) begin
            ring_l[i0] = 16'd0;          ring_r[i0] = 16'd0;
            env_l[i0]  = 16'd0;          env_r[i0]  = 16'd0;
            ring_l[i0+1024] = 16'd0;     ring_r[i0+1024] = 16'd0;
        end
        if (!USE_DDR) begin
            for (li=0; li<1024; li=li+1) begin
                lis_p0_lo[li]=16'd0; lis_p1_lo[li]=16'd0;
                lis_p0_hi[li]=16'd0; lis_p1_hi[li]=16'd0;
            end
            for (li=0; li<1024; li=li+1) begin
                lis_p0_lo[li+1024]=16'd0; lis_p1_lo[li+1024]=16'd0;
                lis_p0_hi[li+1024]=16'd0; lis_p1_hi[li+1024]=16'd0;
            end
            for (li=0; li<1024; li=li+1) begin
                lis_p0_lo[li+2048]=16'd0; lis_p1_lo[li+2048]=16'd0;
                lis_p0_hi[li+2048]=16'd0; lis_p1_hi[li+2048]=16'd0;
            end
            for (li=0; li<1024; li=li+1) begin
                lis_p0_lo[li+3072]=16'd0; lis_p1_lo[li+3072]=16'd0;
                lis_p0_hi[li+3072]=16'd0; lis_p1_hi[li+3072]=16'd0;
            end
        end
    end

    reg plane_sel;                        // BSRAM compatibility plane selector
    reg fsm_active;

    //------------------------------------------------------------------
    //  ports
    //------------------------------------------------------------------
    reg [12:0] pl_addr, lis_wa;
    reg [15:0] lis_wd;
    reg        lis_we, env_we;
    reg [9:0]  env_wa;
    reg [15:0] env_wd_l, env_wd_r;

    wire        fsm_wr = fsm_active && blank;
    reg [15:0] env_l_dout, env_r_dout;
    wire [15:0] pl_rdata;
    localparam [28:0] S_IDLE = 29'h0000001;
    localparam [28:0] S_PT_C = 29'h00200000;
    localparam [28:0] S_PT_RD = 29'h00004000;
    reg [28:0] fst;
    reg signed [12:0] ix;
    reg okq;
    reg ddr_frame_done_pending;
    // The envelope renderer shares this frame FSM with the optional DDR
    // bitmap. Remember whether the bitmap backend accepted this frame so a
    // DDR that is not calibrated (or has faulted) cannot suppress waveform
    // updates.
    reg ddr_frame_started;
    // Number of captured samples since the current frame's ring snapshot.
    // The oldest point sample is overwritten after 1408 new ring writes;
    // stop with margin before any point read can race that overwrite.
    reg [10:0] sample_age;
    reg ddr_sample_age_error;
    reg ddr_point_phase;
    wire ddr_begin_ready, ddr_plot_ready, ddr_plot_done, ddr_clear_done;
    wire [15:0] ddr_scan_new, ddr_scan_old;
    wire ddr_scan_ready, ddr_scan_miss, ddr_frame_published, ddr_access_error;
    wire [27:0] ddr_plane_new_base, ddr_plane_old_base;

    generate if (!USE_DDR) begin : g_lis_bram
        reg [15:0] p0_lo_q, p0_hi_q, p1_lo_q, p1_hi_q;
        reg p0_bank_q, p1_bank_q;
        wire [12:0] ra_p0 = (fsm_active && !plane_sel) ? pl_addr : lis_addr;
        wire [12:0] ra_p1 = (fsm_active &&  plane_sel) ? pl_addr : lis_addr;
        wire [15:0] p0_dout = p0_bank_q ? p0_hi_q : p0_lo_q;
        wire [15:0] p1_dout = p1_bank_q ? p1_hi_q : p1_lo_q;
        always @(posedge clk) begin
            if (lis_we && fsm_wr && !plane_sel && !lis_wa[12]) lis_p0_lo[lis_wa[11:0]] <= lis_wd;
            p0_lo_q <= lis_p0_lo[ra_p0[11:0]];
        end
        always @(posedge clk) begin
            if (lis_we && fsm_wr && !plane_sel && lis_wa[12]) lis_p0_hi[lis_wa[11:0]] <= lis_wd;
            p0_hi_q <= lis_p0_hi[ra_p0[11:0]];
        end
        always @(posedge clk) begin
            if (lis_we && fsm_wr && plane_sel && !lis_wa[12]) lis_p1_lo[lis_wa[11:0]] <= lis_wd;
            p1_lo_q <= lis_p1_lo[ra_p1[11:0]];
        end
        always @(posedge clk) begin
            if (lis_we && fsm_wr && plane_sel && lis_wa[12]) lis_p1_hi[lis_wa[11:0]] <= lis_wd;
            p1_hi_q <= lis_p1_hi[ra_p1[11:0]];
        end
        always @(posedge clk) begin p0_bank_q <= ra_p0[12]; p1_bank_q <= ra_p1[12]; end
        assign lis_new = plane_sel ? p1_dout : p0_dout;
        assign lis_old = plane_sel ? p0_dout : p1_dout;
        assign pl_rdata = plane_sel ? p1_dout : p0_dout;
        assign ddr_req_valid=1'b0; assign ddr_req_write=1'b0;
        assign ddr_req_addr=28'd0; assign ddr_req_wdata=128'd0; assign ddr_req_wmask=16'hffff;
        assign ddr_bitmap_ready=1'b0; assign ddr_bitmap_error=1'b0;
    end else begin : g_lis_ddr
        wire plot_valid = (fst == S_PT_C) && okq;
        wire frame_start_build = frame_start && (fst == S_IDLE) && ddr_begin_ready;
        wire frame_complete = frame_start && ddr_frame_done_pending;
        lissajous_ddr_access #(.PLANE_WORDS(7200)) u_bitmap (
            .clk(clk), .reset(reset),
            .calibration_ready(ddr_calibration_ready), .calibration_good(ddr_calibration_good),
            .begin_frame(frame_start_build), .begin_ready(ddr_begin_ready),
            .frame_complete(frame_complete),
            .plot_valid(plot_valid), .plot_ready(ddr_plot_ready),
            .plot_done(ddr_plot_done), .clear_done(ddr_clear_done),
            .plot_addr(pl_addr), .plot_bit(ix[3:0]),
            .scan_valid(lis_scan_valid), .scan_addr(lis_addr),
            .scan_row_start(lis_scan_row_start), .scan_row(lis_scan_row), .scan_col(lis_scan_col),
            .scan_new(ddr_scan_new), .scan_old(ddr_scan_old),
            .scan_ready(ddr_scan_ready), .scan_miss(ddr_scan_miss),
            .frame_published(ddr_frame_published), .error(ddr_access_error),
            .plane_new_base(ddr_plane_new_base), .plane_old_base(ddr_plane_old_base),
            .req_valid(ddr_req_valid), .req_ready(ddr_req_ready), .req_write(ddr_req_write),
            .req_addr(ddr_req_addr), .req_wdata(ddr_req_wdata), .req_wmask(ddr_req_wmask),
            .rsp_valid(ddr_rsp_valid), .rsp_data(ddr_rsp_data)
        );
        assign lis_new = ddr_scan_ready ? ddr_scan_new : 16'd0;
        assign lis_old = ddr_scan_ready ? ddr_scan_old : 16'd0;
        assign pl_rdata = 16'd0;
        assign ddr_bitmap_ready = ddr_calibration_ready && ddr_calibration_good;
        assign ddr_bitmap_error = ddr_access_error || ddr_scan_miss || ddr_sample_age_error;
    end endgenerate

    // Clean single-write/synchronous-read templates for each bank.
    // Register the bank bit alongside the data, not after it: no extra cycle.
    always @(posedge clk) begin
        if (env_we && fsm_wr) env_l[env_wa] <= env_wd_l;
        env_l_dout <= env_l[wav_addr];
    end

    always @(posedge clk) begin
        if (reset) begin
            sample_age <= 11'd0;
            ddr_sample_age_error <= 1'b0;
        end else begin
            if (USE_DDR && frame_start && fst == S_IDLE && ddr_begin_ready)
                sample_age <= cap ? 11'd1 : 11'd0;
            else if (cap && sample_age < 11'd1408)
                sample_age <= sample_age + 11'd1;
            if (USE_DDR && ddr_point_phase && sample_age >= 11'd1406)
                ddr_sample_age_error <= 1'b1;
        end
    end
    always @(posedge clk) begin
        if (env_we && fsm_wr) env_r[env_wa] <= env_wd_r;
        env_r_dout <= env_r[wav_addr];
    end

    // BSRAM output registers are the scan data (1 clock after the address)
    assign wav_l   = env_l_dout;
    assign wav_r   = env_r_dout;

    //------------------------------------------------------------------
    //  helpers
    //------------------------------------------------------------------
    //  The BSRAM output registers are merged into the ring macro (tC2Q ~1.8 ns),
    //  so a combinational rd_l+rd_r sat in front of the trigger compare
    //  (u_scope/ring_r DO -> trig_* CE, -1.115 ns x9). The addressed sample is
    //  allowed to settle before the sum is registered in S_TR_B; the crossing
    //  test runs one cycle later in S_TR_C. k_tr carries that sample's index.
    reg signed [16:0] rd_sum_q;
    reg [9:0] k_tr;

    // Waveform envelope uses signed pixel units. PCM16 >>> 8 maps the complete
    // input range exactly to [-128,+127]; the renderer consumes these bytes
    // directly (no additional scale factor).
    function [7:0] sat8(input signed [15:0] v);
        begin
            sat8 = v[15:8];
        end
    endfunction

    //  Auto gain: the frame peak (full 16-bit samples, tracked during the
    //  envelope pass) selects a power-of-two shift so that the peak maps to
    //  +-32..63 px, half of the +-64..127 range and always inside the
    //  +-90 px half-height, so the figure is never clipped by the window.
    //  A fixed gain can only ever suit one level: a fixed 20/2048 scale draws
    //  the +-500 LSB of a single voice as a barely visible dot and loud chords
    //  as a clipped rectangle.
    //  The shift drops immediately when the level rises and releases one step
    //  per ~32 frames, so the figure keeps its size instead of pumping.
    //  The peak comes from the WHOLE 2048-sample ring, not only the trigger-
    //  aligned envelope window: the Lissajous pass draws the latest 640 samples,
    //  and a transient can be present in one displayed view but absent from the
    //  other. A transient 1.5..3x louder than the envelope window therefore
    //  shifts samples into the outer column band (|v>>gsh| = 158/159) and piles
    //  them onto plane
    //  x = 318/319 = screen x = 1918/1919: the green strip at the right
    //  edge.  A peak over the whole ring is >= every
    //  drawn sample, so |v>>gsh| <= 127 and the figure can never touch the
    //  outer 32 columns.
    function signed [15:0] lis_axis(input signed [15:0] v, input [3:0] sh);
        begin
            lis_axis = v >>> sh;
        end
    endfunction

    function signed [17:0] lis_y_axis(input signed [15:0] v, input [3:0] sh);
        reg signed [16:0] sample_ext, doubled_v;
        begin
            sample_ext = {v[15], v};
            if (sh == 4'd0) begin
                doubled_v = sample_ext <<< 1;
                lis_y_axis = {{1{doubled_v[16]}}, doubled_v};
            end else begin
                lis_y_axis = $signed({{2{v[15]}}, v}) >>> (sh - 4'd1);
            end
        end
    endfunction

    function [12:0] laddr(input signed [12:0] x, input signed [12:0] y);
        reg signed [17:0] row_base;
        begin
            row_base = (y <<< 4) + (y <<< 2);
            laddr = row_base[12:0] + {9'd0, x[8:4]};
        end
    endfunction

    //------------------------------------------------------------------
    //  FSM
    //------------------------------------------------------------------
    //  Five bits: the envelope and point pipelines were each split into
    //  shorter register-to-register cones (ring DO -> flop -> scale ->
    //  offset), which added three states.
    //  One-hot state register (timing closure): the 5-bit
    //  encoding made every case-derived clock enable a 5-input compare plus
    //  the enable sharing the mapper built around it - the fst -> CE cone
    //  was 5 LUT levels with 2.5 ns of routing and 15 endpoints failed
    //  150 MHz at -0.244 ns.  With one-hot states every branch is a single
    //  bit test, so each CE is one flop output and the data cones are
    //  unchanged.  23 flops instead of 5, and the mapper stops having to
    //  share the wide decode with the data path.
    localparam [28:0] S_CLR   = 23'h000002,
                      S_TR_A  = 23'h000004,
                      S_TR_B  = 23'h000008,
                      S_TR_C  = 23'h000010,
                      S_EN_A  = 23'h000020,
                      S_EN_B  = 23'h000040,
                      S_EN_C  = 23'h000080,
                      S_EN_D  = 23'h000100,
                      S_EN_E  = 23'h000200,
                      S_EN_0  = 23'h000400,
                      S_AGC1  = 23'h000800,
                      S_AGC2  = 23'h001000,
                      S_AGC3  = 23'h002000,
                      S_PT_A  = 23'h008000,
                      S_PT_A2 = 23'h010000,
                      S_PT_A3 = 23'h020000,
                      S_PT_P  = 23'h040000,
                      S_PT_Q  = 23'h080000,
                      S_PT_B  = 23'h100000,
                      S_DONE  = 23'h400000,
                      S_TR_WAIT = 27'h0800000,
                      S_EN_WAIT = 27'h1000000,
                      S_PT_WAIT = 27'h2000000,
                      S_AGC_SNAP = 27'h4000000,
                      S_PT_A4 = 28'h8000000,
                      S_PT_D  = 29'h10000000;

    reg [12:0] clr_i;
    reg [9:0]  k;
    reg  [10:0] ws, trig, wptr_snap;
    wire [10:0] e_idx;
    reg        tr_prev_pos;
    reg [9:0]  ecol;
    reg        esub;
    reg signed [15:0] acc_lmax, acc_lmin, acc_rmax, acc_rmin;
    reg signed [15:0] sl, sr;               // ring sample, registered
    reg signed [15:0] slq, srq;             // ring sample carried past the compare
    reg               sel_lmax, sel_lmin, sel_rmax, sel_rmin;
    reg signed [12:0] lx, ly;               // scaled axis position of that sample
    reg signed [15:0] scaled_xq;
    reg signed [16:0] scaled_yq;
    reg               round_xq, round_yq;
    reg signed [15:0] sx, sy;               // ring sample for the Lissajous point
    reg [9:0]  pcol;
    reg [15:0] pk_l, pk_r;                  // frame peak, envelope pass
    //  Peak compare split over three edges (|sample| register, magnitude
    //  compare register, peak update).  The single-edge "abs + 16-bit
    //  magnitude compare + CE" cone measured -0.820 ns at 150 MHz because the
    //  magnitude compare is a 16-bit borrow chain.
    reg [15:0] absl_q, absr_q;              // |sample|, registered
    reg        gt_l, gt_r;                  // |sample| > peak, registered
    reg [15:0] pq_l, pq_r;                  // magnitude carried to the update
    reg [3:0]  gsh;                         // AGC shift (1..9)
    reg [4:0]  gsh_div;                     // release divider (~32 frames/step)
    reg signed [12:0] px, py, cx, cy, iy;
    reg [1:0]  psub;
    reg        p_first;

    wire [10:0] t_base = wptr_snap - 11'd1664;
    assign e_idx = ws + {ecol, 1'b0} + {10'd0, esub};
    wire tr_cross = (rd_sum_q[16] == 1'b0) && !tr_prev_pos && (k_tr != 10'd0);

    //  Axis position of the sample latched in S_PT_A2 (lx/ly). Centering and
    //  screen-Y inversion are then the only logic before cx/cy/ax/ay.
    //  There is no clamp to the plane border: a clamp piles every
    //  out-of-window sample onto column 319, which produces a bright
    //  vertical line at the far right of the screen (x = 1919).
    //  Out-of-window points are dropped in S_PT_C instead.
    wire signed [12:0] xra = 13'sd160 + lx;
    // Screen Y increases downward. Positive PCM is plotted above the center.
    wire signed [12:0] yra = 13'sd180 - ly;
    wire signed [12:0] xax = xra;
    wire signed [12:0] yay = yra;

    //  AGC output, saturated before the offset so the 13-bit point pipeline
    //  cannot overflow (a full-scale sample >> 1 is +-16383).
    wire signed [15:0] asx = lis_axis(sx, gsh);
    wire signed [17:0] asy = lis_y_axis(sy, gsh);
    wire [15:0] agc_frac_mask = (16'd1 << gsh) - 16'd1;
    wire [15:0] frac_x = sx[15:0] & agc_frac_mask;
    wire [3:0] y_shift = (gsh == 4'd0) ? 4'd0 : (gsh - 4'd1);
    wire [15:0] y_frac_mask = (y_shift == 4'd0) ? 16'd0 :
                              ((16'd1 << y_shift) - 16'd1);
    wire [15:0] frac_y = sy[15:0] & y_frac_mask;
    // Arithmetic shift floors negative values and extends each integral
    // pixel bin at positive sine peaks. Keep its fractional guard/round
    // decision through a register, then correct the quotient next cycle.
    // The negative case increments only when the remainder is above half;
    // positive half ties round up and negative half ties stay away from zero.
    wire round_x = sx[15] ? (frac_x[gsh-1'b1] &&
                             ((frac_x & ((16'd1 << (gsh-1'b1)) - 16'd1)) != 16'd0)) :
                            frac_x[gsh-1'b1];
    wire y_guard = (y_shift != 4'd0) ? frac_y[y_shift-1'b1] : 1'b0;
    wire y_sticky = (y_shift > 4'd1) ?
                    ((frac_y & ((16'd1 << (y_shift-1'b1)) - 16'd1)) != 16'd0) : 1'b0;
    wire round_y = (y_shift != 4'd0) &&
                   (sy[15] ? (y_guard && y_sticky) : y_guard);
    wire signed [15:0] rounded_x = scaled_xq + (round_xq ? 16'sd1 : 16'sd0);
    wire signed [17:0] rounded_y = {{1{scaled_yq[16]}}, scaled_yq} + (round_yq ? 18'sd1 : 18'sd0);
    wire signed [12:0] lxs_rnd = (rounded_x > 16'sd2047)  ? 13'sd2047  :
                                 (rounded_x < -16'sd2048) ? -13'sd2048 : rounded_x[12:0];
    wire signed [12:0] lys_rnd = (rounded_y > 18'sd2047)  ? 13'sd2047  :
                                 (rounded_y < -18'sd2048) ? -13'sd2048 : rounded_y[12:0];

    //  In-window test for the registered interpolation point (checked two
    //  states before the plane write).
    wire ok_c = (ix >= 13'sd0) && (ix <= 13'sd319) &&
                (iy >= 13'sd0) && (iy <= 13'sd359);

    //  Any sample above +-32 LSB marks the frame as carrying audio.  Without
    //  this the point pass plotted all 640 samples of a silent frame, which
    //  land on the same centre pixel and leave a bright green dot behind.
    reg         act;
    wire        act_l = (sl > 16'sd32) || (sl < -16'sd32);
    wire        act_r = (sr > 16'sd32) || (sr < -16'sd32);
    reg  signed [12:0] ax, ay;              // axis position, registered
    reg  signed [12:0] ix3, iy3;            // 3/4 point, registered
    // Interpolation points of the segment (previous point -> current sample):
    //   1/4 at S_PT_P, 3/4 at S_PT_P, then the exact end point (cx,cy) at 4/4.
    // The 3/4 point is a shift-add, not a general multiply: the old (cx-px)*3
    // form mapped to a DSP and left ~12 ns of combinational delay into
    // pl_addr / ixn, which could not close 150 MHz.
    wire signed [12:0] ix1 = px + ((ax - px) >>> 2);
    wire signed [12:0] iy1 = py + ((ay - py) >>> 2);
    wire signed [12:0] dxs = cx - px;
    wire signed [12:0] dys = cy - py;
    wire signed [13:0] dx3 = {dxs, 1'b0} + {dxs[12], dxs};   // 3*dxs
    wire signed [13:0] dy3 = {dys, 1'b0} + {dys[12], dys};
    wire signed [12:0] ix3c = px + (dx3 >>> 2);
    wire signed [12:0] iy3c = py + (dy3 >>> 2);

    //  AGC helpers: |sample| , a 16-bit MSB priority encoder and the desired
    //  shift (peak lands at +-32..63 px; shift 1..9).
    wire [15:0] absl = sl[15] ? (16'd0 - sl[15:0]) : sl[15:0];
    wire [15:0] absr = sr[15] ? (16'd0 - sr[15:0]) : sr[15:0];

    function [3:0] msb16(input [15:0] v);
        begin
            msb16 = v[15] ? 4'd15 : v[14] ? 4'd14 : v[13] ? 4'd13 : v[12] ? 4'd12 :
                    v[11] ? 4'd11 : v[10] ? 4'd10 : v[9]  ? 4'd9  : v[8]  ? 4'd8 :
                    v[7]  ? 4'd7  : v[6]  ? 4'd6  : v[5]  ? 4'd5  : v[4]  ? 4'd4 :
                    v[3]  ? 4'd3  : v[2]  ? 4'd2  : v[1]  ? 4'd1  : 4'd0;
        end
    endfunction

    //  The AGC decision is pipelined over two extra states (S_AGC1/2) so the
    //  16-bit priority encoder never sits in the gsh CE cone: pk_snap is a
    //  flop, msb16(pk_snap) is encoded into msb_snap one state later, and the
    //  gain ladder runs from two flops in S_AGC3.  (First PnR put the whole
    //  pk_l -> msb16 -> want_gsh -> gsh CE chain in one 6.667 ns edge:
    //  -1.581 ns on four gsh bits and five gsh_div bits.)
    wire [15:0] pkmax    = (pk_l > pk_r) ? pk_l : pk_r;
    reg  [15:0] pk_snap;
    reg  [3:0]  msb_snap, want_r;

    always @(posedge clk) begin
        if (reset) begin
            fst <= S_IDLE; clr_i <= 13'd0; k <= 10'd0;
            ws <= 11'd0; trig <= 11'd0; wptr_snap <= 11'd0; tr_prev_pos <= 1'b0;
            rd_sum_q <= 17'sd0; k_tr <= 10'd0;
            ecol <= 10'd0; esub <= 1'b0;
            acc_lmax <= 16'sh8000; acc_lmin <= 16'sh7FFF;
            acc_rmax <= 16'sh8000; acc_rmin <= 16'sh7FFF;
            sl <= 16'sd0; sr <= 16'sd0; slq <= 16'sd0; srq <= 16'sd0;
            sel_lmax <= 1'b0; sel_lmin <= 1'b0;
            sel_rmax <= 1'b0; sel_rmin <= 1'b0;
            lx <= 11'sd0; ly <= 11'sd0; sx <= 16'sd0; sy <= 16'sd0;
            scaled_xq <= 16'sd0; scaled_yq <= 16'sd0;
            round_xq <= 1'b0; round_yq <= 1'b0;
            pcol <= 10'd0; px <= 11'sd0; py <= 11'sd0;
            cx <= 11'sd0; cy <= 11'sd0; ix <= 11'sd0; iy <= 11'sd0;
            ax <= 11'sd0; ay <= 11'sd0;
            ix3 <= 11'sd0; iy3 <= 11'sd0;
            psub <= 2'd0; p_first <= 1'b1;
            okq <= 1'b0; pk_l <= 16'd0; pk_r <= 16'd0;
            gsh <= 4'd4; gsh_div <= 5'd0;
            pk_snap <= 16'd0; msb_snap <= 4'd0; want_r <= 4'd1;
            absl_q <= 16'd0; absr_q <= 16'd0;
            gt_l <= 1'b0; gt_r <= 1'b0; pq_l <= 16'd0; pq_r <= 16'd0;
            act <= 1'b0;
            ddr_frame_done_pending <= 1'b0;
            ddr_frame_started <= 1'b0;
            ddr_point_phase <= 1'b0;
            lis_we <= 1'b0; env_we <= 1'b0;
            lis_wa <= 13'd0; lis_wd <= 16'd0; pl_addr <= 13'd0;
            env_wa <= 10'd0; env_wd_l <= 16'd0; env_wd_r <= 16'd0;
            dbg_busy <= 1'b0; plane_sel <= 1'b0;
        end else begin
            lis_we <= 1'b0;
            env_we <= 1'b0;
            if (frame_start && ddr_frame_done_pending)
                ddr_frame_done_pending <= 1'b0;
            if (frame_start && fst == S_IDLE)
                ddr_frame_started <= USE_DDR && ddr_begin_ready;

            // Keep the blank-window abort on the FSM state only.  The old
            // outer if/else put blank into the enable cone of every datapath
            // register (including the clear counter).  A final state override
            // preserves the hard stop while the actual RAM write ports remain
            // independently qualified by fsm_wr below.
            case (fst)
                //------------------------------------------------------
                // Always build the waveform envelope. DDR availability only
                // controls whether this frame also builds a Lissajous plane.
                S_IDLE: if (frame_start) begin
                    wptr_snap <= wptr;
                    if (!USE_DDR) plane_sel <= !plane_sel;
                    clr_i <= 13'd0;
                    fst   <= S_CLR;
                end
                //------------------------------------------------------
                S_CLR: begin
                    act    <= 1'b0;
                    if (USE_DDR) begin
                        k <= 10'd0;
                        tr_prev_pos <= 1'b0;
                        trig <= wptr_snap - 11'd1280;
                        fst  <= S_TR_A;
                    end else begin
                        lis_we <= 1'b1;
                        lis_wa <= clr_i;
                        lis_wd <= 16'd0;
                        clr_i  <= clr_i + 13'd1;
                        if (clr_i == (LPLANE - 1)) begin
                            k <= 10'd0;
                            tr_prev_pos <= 1'b0;
                            trig <= wptr_snap - 11'd1280;
                            fst  <= S_TR_A;
                        end
                    end
                end
                //------------------------------------------------------
                S_TR_A: begin
                    rd_idx <= t_base + {1'b0, k};
                    k_tr   <= k;
                    fst    <= S_TR_WAIT;
                end
                //------------------------------------------------------
                // Wait for the synchronous ring data after the address write.
                S_TR_WAIT: fst <= S_TR_B;
                //------------------------------------------------------
                // rd_l/rd_r are now the addressed sample; register the sum so
                // the crossing compare remains a separate short stage.
                S_TR_B: begin
                    rd_sum_q <= rd_l + rd_r;
                    fst      <= S_TR_C;
                end
                //------------------------------------------------------
                S_TR_C: begin
                    if (tr_cross)
                        trig <= t_base + {1'b0, k_tr};
                    tr_prev_pos <= !rd_sum_q[16];
                    if (k_tr == 10'd383) begin
                        ws   <= tr_cross ? (t_base + {1'b0, k_tr}) : trig;
                        ecol <= 10'd0;
                        esub <= 1'b0;
                        fst  <= S_EN_0;      // clear accumulators/peaks there
                    end else begin
                        k   <= k_tr + 10'd1;
                        fst <= S_TR_A;
                    end
                end
                //------------------------------------------------------
                //  Envelope, four states per sample: address, capture,
                //  compare, update; the env word itself is written one
                //  state later.  The ring BSRAM output only ever drives
                //  sl/sr, so neither the 16-bit min/max compare nor the
                //  saturating mux sits on a DO cone (150 MHz).
                //  The pass walks NPK = 1024 columns = the whole 2048-sample
                //  ring (see the AGC note above) but only columns < NENV are
                //  written to env[]: the extra 384 columns exist purely so the
                //  AGC peak sees every sample the point pass can draw.
                //------------------------------------------------------
                //  Accumulator/peak init, moved out of S_TR_C: the
                //  (k_tr == 383) compare used to sit in the clock-enable cone
                //  of all 68 registers (-0.685 ns).
                S_EN_0: begin
                    acc_lmax <= 16'sh8000; acc_lmin <= 16'sh7FFF;
                    acc_rmax <= 16'sh8000; acc_rmin <= 16'sh7FFF;
                    pk_l <= 16'd0; pk_r <= 16'd0;
                    gt_l <= 1'b0; gt_r <= 1'b0;     // no stale compare
                    fst <= S_EN_A;
                end
                //------------------------------------------------------
                S_EN_A: begin
                    rd_idx <= e_idx;
                    //  second half of the previous sample's peak decision (the
                    //  first sample of a column is followed by S_EN_A, the
                    //  second by S_EN_E)
                    if (gt_l) pk_l <= pq_l;
                    if (gt_r) pk_r <= pq_r;
                    fst    <= S_EN_WAIT;
                end
                //------------------------------------------------------
                S_EN_WAIT: fst <= S_EN_B;
                //------------------------------------------------------
                S_EN_B: begin
                    sl <= rd_l;
                    sr <= rd_r;
                    fst <= S_EN_C;
                end
                //------------------------------------------------------
                S_EN_C: begin
                    sel_lmax <= (sl > acc_lmax); sel_lmin <= (sl < acc_lmin);
                    sel_rmax <= (sr > acc_rmax); sel_rmin <= (sr < acc_rmin);
                    slq <= sl; srq <= sr;
                    act <= act | act_l | act_r;
                    absl_q <= absl;  absr_q <= absr;    // AGC frame peak, 1/3
                    fst <= S_EN_D;
                end
                //------------------------------------------------------
                S_EN_D: begin
                    acc_lmax <= sel_lmax ? slq : acc_lmax;
                    acc_lmin <= sel_lmin ? slq : acc_lmin;
                    acc_rmax <= sel_rmax ? srq : acc_rmax;
                    acc_rmin <= sel_rmin ? srq : acc_rmin;
                    gt_l <= (absl_q > pk_l);  gt_r <= (absr_q > pk_r);  // 2/3
                    pq_l <= absl_q;           pq_r <= absr_q;
                    if (!esub) begin
                        esub <= 1'b1;
                        fst  <= S_EN_A;
                    end else begin
                        esub <= 1'b0;
                        fst  <= S_EN_E;
                    end
                end
                //------------------------------------------------------
                S_EN_E: begin
                    env_we   <= (ecol < 10'd640);   // only the drawn columns
                    env_wa   <= ecol;
                    env_wd_l <= {sat8(acc_lmax), sat8(acc_lmin)};
                    env_wd_r <= {sat8(acc_rmax), sat8(acc_rmin)};
                    // Carry exactly the final sample into the next column so
                    // adjacent min/max spans meet. Do not carry prior extrema:
                    // that would accumulate an ever-growing range.
                    acc_lmax <= slq; acc_lmin <= slq;
                    acc_rmax <= srq; acc_rmin <= srq;
                    if (gt_l) pk_l <= pq_l;             // AGC frame peak, 3/3
                    if (gt_r) pk_r <= pq_r;
                    if (ecol == (NPK - 1)) begin
                        fst     <= S_AGC_SNAP;
                    end else begin
                        ecol <= ecol + 10'd1;
                        fst  <= S_EN_A;
                    end
                end
                //------------------------------------------------------
                // Allow the final registered peak update from S_EN_E to land
                // before snapshotting the completed full-ring maximum.
                S_AGC_SNAP: begin
                    pk_snap <= pkmax;
                    fst     <= S_AGC1;
                end
                //------------------------------------------------------
                //  AGC: pk_snap -> msb_snap -> want_r, one flop-to-flop
                //  stage each, then the gain ladder from two flops.
                //  Attack is immediate, release one step per 32 frames.
                //  want_r targets +-32..63 px, half of the +-64..127 range, so
                //  the figure stays inside the +-90 px half-height.
                S_AGC1: begin
                    msb_snap <= msb16(pk_snap);
                    fst      <= S_AGC2;
                end
                //------------------------------------------------------
                S_AGC2: begin
                    want_r <= (msb_snap > 4'd5) ? (msb_snap - 4'd5) : 4'd1;
                    fst    <= S_AGC3;
                end
                //------------------------------------------------------
                S_AGC3: begin
                    if (want_r > gsh) begin
                        gsh     <= want_r;
                        gsh_div <= 5'd0;
                    end else if (want_r < gsh) begin
                        if (gsh_div == 5'd31) begin
                            gsh     <= gsh - 4'd1;
                            gsh_div <= 5'd0;
                        end else begin
                            gsh_div <= gsh_div + 5'd1;
                        end
                    end
                    if (!act) begin
                        // silent frame: the plane was cleared at S_CLR and
                        // nothing is plotted, so region 5 stays empty
                        fst <= S_DONE;
                        if (USE_DDR)
                            ddr_frame_done_pending <= ddr_frame_started &&
                                !ddr_access_error && ddr_bitmap_ready;
                    end else if (USE_DDR && (!ddr_frame_started ||
                                             ddr_access_error || !ddr_bitmap_ready)) begin
                        // Do not leave the shared FSM waiting forever for a
                        // bitmap request when the controller never started,
                        // lost calibration, or reported a transaction fault.
                        fst <= S_DONE;
                        ddr_frame_done_pending <= 1'b0;
                        ddr_point_phase <= 1'b0;
                    end else begin
                        pcol    <= 10'd0;
                        p_first <= 1'b1;
                        ddr_point_phase <= USE_DDR;
                        fst     <= S_PT_RD;
                    end
                end
                //------------------------------------------------------
                S_PT_RD: begin
                    rd_idx <= wptr_snap - 11'd640 + {1'b0, pcol};
                    fst    <= S_PT_WAIT;
                end
                //------------------------------------------------------
                S_PT_WAIT: fst <= S_PT_A;
                //------------------------------------------------------
                //  The ring DO drives sx/sy, then the AGC shift and remainder
                //  decision, then rounding/saturation, then center offset.
                S_PT_A: begin
                    sx <= rd_l;  sy <= rd_r;
                    fst <= S_PT_A2;
                end
                //------------------------------------------------------
                S_PT_A2: begin
                    scaled_xq <= asx; scaled_yq <= asy;
                    round_xq <= round_x; round_yq <= round_y;
                    fst <= S_PT_A3;
                end
                //------------------------------------------------------
                S_PT_A3: begin
                    lx <= lxs_rnd; ly <= lys_rnd;  // symmetric rounding + saturation
                    fst <= S_PT_A4;
                end
                //------------------------------------------------------
                S_PT_A4: begin
                    cx <= xax;  cy <= yay;
                    if (p_first) begin
                        px <= xax;  py <= yay;
                        p_first <= 1'b0;
                    end
                    ax <= xax;  ay <= yay;
                    fst  <= S_PT_P;
                end
                //------------------------------------------------------
                // px/ax/cx are all flops by then, so the interpolation
                // below runs from flops, not the ring RAM
                S_PT_P: begin
                    ix  <= ix1;  iy  <= iy1;     // 1/4 point
                    ix3 <= ix3c; iy3 <= iy3c;    // 3/4 point
                    psub <= 2'd2;
                    fst  <= S_PT_Q;
                end
                //------------------------------------------------------
                // plane address from the *registered* interpolation point:
                // only the y*20 + x/16 adder pair sits in this cone
                S_PT_Q: begin
                    pl_addr <= laddr(ix, iy);
                    okq     <= ok_c;               // drop out-of-window points
                    fst     <= S_PT_B;
                end
                //------------------------------------------------------
                S_PT_B: fst <= S_PT_C;               // plane address presented
                //------------------------------------------------------
                S_PT_C: begin
                    if (USE_DDR) begin
                        if (!okq) begin
                            if (psub == 2'd0) begin
                                px <= cx; py <= cy;
                                if (pcol == 10'd639) begin
                                    fst <= S_DONE;
                                    ddr_frame_done_pending <= 1'b1;
                                    ddr_point_phase <= 1'b0;
                                end else begin pcol <= pcol + 10'd1; fst <= S_PT_RD; end
                            end else begin
                                ix <= psub[0] ? cx : ix3;
                                iy <= psub[0] ? cy : iy3;
                                psub <= psub + 2'd1;
                                fst <= S_PT_Q;
                            end
                        end else if (ddr_plot_ready) fst <= S_PT_D;
                    end else begin
                        lis_wd <= pl_rdata | (16'd1 << ix[3:0]);
                        lis_we <= okq;
                        lis_wa <= pl_addr;
                        if (psub == 2'd0) begin
                            px <= cx;  py <= cy;
                            if (pcol == 10'd639) begin
                                fst <= S_DONE;
                            end else begin
                                pcol <= pcol + 10'd1;
                                fst  <= S_PT_RD;
                            end
                        end else begin
                            ix <= psub[0] ? cx  : ix3;
                            iy <= psub[0] ? cy  : iy3;
                            psub <= psub + 2'd1;
                            fst  <= S_PT_Q;
                        end
                    end
                end
                S_PT_D: if (ddr_plot_done) begin
                    if (psub == 2'd0) begin
                        px <= cx; py <= cy;
                        if (pcol == 10'd639) begin
                            fst <= S_DONE;
                            ddr_frame_done_pending <= 1'b1;
                            ddr_point_phase <= 1'b0;
                        end else begin pcol <= pcol + 10'd1; fst <= S_PT_RD; end
                    end else begin
                        ix <= psub[0] ? cx : ix3;
                        iy <= psub[0] ? cy : iy3;
                        psub <= psub + 2'd1;
                        fst <= S_PT_Q;
                    end
                end
                //------------------------------------------------------
                S_DONE: if (!blank) begin
                    fst <= S_IDLE;
                    ddr_point_phase <= 1'b0;
                end
                default: fst <= S_IDLE;
                endcase

            // The point pass reads the live 2048-entry sample ring using the
            // frame-start pointer snapshot.  A slow DDR build can span many
            // video frames, so refuse to finish a mixed-age plane once the
            // oldest point could approach ring wrap.  The work plane remains
            // private; the last complete display plane is left untouched.
            if (USE_DDR && ddr_point_phase && sample_age >= 11'd1406) begin
                fst <= S_DONE;
                ddr_frame_done_pending <= 1'b0;
                ddr_point_phase <= 1'b0;
            end

            // An access timeout is sticky in the DDR engine. Abort only the
            // optional point pass; the next frame must still refresh wave[].
            if (USE_DDR && ddr_point_phase &&
                (ddr_access_error || !ddr_bitmap_ready)) begin
                fst <= S_DONE;
                ddr_frame_done_pending <= 1'b0;
                ddr_point_phase <= 1'b0;
            end

            if (fsm_active && !blank && (fst != S_DONE) && !USE_DDR) begin
                fst <= S_IDLE;
                dbg_busy <= 1'b1;
            end
            if (fsm_active && !blank && USE_DDR)
                dbg_busy <= 1'b1;
        end
    end

    always @(posedge clk) begin
        if (reset) fsm_active <= 1'b0;
        else       fsm_active <= (fst != S_IDLE) && (fst != S_DONE);
    end

endmodule
