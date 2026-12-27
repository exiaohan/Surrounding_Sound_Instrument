`timescale 1ns/1ns
//=============================================================================
//  key_roll.v --- piano-roll history bitmap ("notes scroll up until they leave")
//
//  One bit per key per display frame: bit(lane, t) = "lane was down at frame t".
//  The renderer maps a track pixel d px above the key top to age = d/4 frames
//  and reads bit (now - age).  A bar is therefore exactly "this key was held
//  then": it is born at the key, scrolls up at 4 px/frame (570 px in 143
//  frames ~ 2.4 s at 60 fps) and only disappears when it leaves the track.
//  Two presses of one key are separated by the frames the key was up, and
//  nothing ever fades or is recycled early.
//
//  Store: 32 bytes per lane (8 consecutive frames per byte), addressed
//  {lane[6:0], frame[7:3]} - the renderer's address is a concatenation with
//  no arithmetic in the 150 MHz path.  Every frame the per-lane 8-bit window
//  shifts in the current key state and is written back, so the byte of the
//  frame block being written is the sliding window ending at "now" while all
//  older blocks hold absolute frames 8k..8k+7 (bit i = frame 8k+i).
//  Lanes 88..127 are written as 0 so the map ROM's margin lane reads empty.
//
//  The bar colour is uniform (no velocity/alpha in the history word), which
//  also removed the alpha/priority compares and the shading multiply from the
//  renderer.
//=============================================================================
module key_roll (
    input  wire        clk,
    input  wire        reset,
    input  wire        blank,             // high during the vertical blank window
    input  wire        frame_start,       // 1-cycle pulse at blank start

    input  wire [127:0] key_state,        // keys down (pixel-domain bitmap)
    output wire [127:0] key_held,         // state latched for the drawn frame

    // renderer read ports (SDP): {lane, frame[7:3]} in, byte out next clock
    input  wire [11:0] raddr_a,
    output reg  [7:0]  rdata_a,
    input  wire [11:0] raddr_b,
    output reg  [7:0]  rdata_b,
    output wire [7:0]  frame_no,          // frame counter (renderer "now")

    output reg         dbg_busy           // FSM still running when blank ended
);
    localparam integer NMEM = 4096;        // 128 lanes x 32 bytes
    //  Lanes 88..127 (the map ROM's margin lane) shift in zeros because the
    //  key bitmap only carries 88 keys, so they always stay empty.

    reg [7:0] mem_a [0:NMEM-1];
    reg [7:0] mem_b [0:NMEM-1];
    reg [7:0] win   [0:127];               // 8-frame sliding window per lane
    reg [7:0] frm;
    reg [87:0] held_f;                         // latched key-down bitmap
    reg       init_done;

    reg        we;
    reg [11:0] waddr;
    reg [7:0]  wdata;
    // Registered window write port isolates the 128-lane CE from FSM/reset logic.
    reg        win_we;
    reg [6:0]  win_wa;
    reg [7:0]  win_wd;

    always @(posedge clk) begin
        rdata_a <= mem_a[raddr_a];
        rdata_b <= mem_b[raddr_b];
    end

    assign key_held = {40'd0, held_f};
    assign frame_no = frm;

    //------------------------------------------------------------------
    //  blank-window FSM: clear once, then one shift/write pass per frame
    //------------------------------------------------------------------
    localparam [3:0] S_IDLE = 4'd0, S_CLR_WIN = 4'd1, S_CLR_MEM = 4'd2,
                     S_RUN_ADDR = 4'd3, S_RUN_READ = 4'd4,
                     S_RUN2 = 4'd5, S_DONE = 4'd6,
                     S_ALIGN = 4'd7, S_ALIGN_WAIT = 4'd8;

    reg [3:0]  fst;
    // Number of win[] ring advances modulo 128. A complete pass leaves it at
    // 0 (lane 0 at win[0]); an aborted pass leaves it nonzero and the next
    // frame rotates the ring back without touching the history store.
    reg [6:0]  ring_pos;
    reg [11:0] idx;
    //  Three-stage read-modify-write per lane: S_RUN_ADDR captures the lane,
    //  S_RUN_READ captures the selected window byte, and S_RUN2 shifts and
    //  writes it back.  The extra address stage keeps the frame counter off
    //  the 128:1 read mux; the key bit itself comes from held_sr[0], a shift
    //  register loaded at the frame start, not from a 128:1 select.
    reg [6:0]  lane_d;
    reg [7:0]  win_rd;
    reg [87:0] held_sr;

    always @(posedge clk) begin
        if (reset) begin
            fst       <= S_IDLE;
            idx       <= 12'd0;
            frm       <= 8'd0;
            held_f    <= 88'd0;
            init_done <= 1'b0;
            we        <= 1'b0;
            waddr     <= 12'd0;
            wdata     <= 8'd0;
            win_we    <= 1'b0;
            win_wa    <= 7'd0;
            win_wd    <= 8'd0;
            dbg_busy  <= 1'b0;
            lane_d    <= 7'd0;
            win_rd    <= 8'd0;
            held_sr   <= 88'd0;
            ring_pos  <= 7'd0;
            //  win[] has no reset on purpose: the power-up pass below clears
            //  every lane before the first S_RUN_READ, avoiding reset on its
            //  1024 data flops and the associated global reset CE load.
        end else begin
            we <= 1'b0;
            win_we <= 1'b0;
            if (win_we) ring_pos <= ring_pos + 7'd1;   // same edge as the write
            if ((fst != S_IDLE) && (fst != S_DONE) && !blank) begin
                // never keep the BSRAM read port away from the renderer
                fst      <= S_IDLE;
                dbg_busy <= 1'b1;
            end else begin
                case (fst)
                S_IDLE: if (frame_start) begin
                    frm     <= frm + 8'd1;
                    held_f  <= key_state[87:0];
                    held_sr <= key_state[87:0];
                    idx     <= 12'd0;
                    fst    <= !init_done ? S_CLR_WIN :
                              (ring_pos != 7'd0) ? S_ALIGN : S_RUN_ADDR;
                end
                // Clear the 128-entry window separately, so the 12-bit
                // history counter does not feed every window-register CE.
                S_CLR_WIN: begin
                    we    <= 1'b1;
                    waddr <= idx;
                    wdata <= 8'd0;
                    win_we <= 1'b1;
                    win_wa <= idx[6:0];
                    win_wd <= 8'd0;
                    if (idx == 12'd127) begin
                        idx <= 12'd128;
                        fst <= S_CLR_MEM;
                    end else begin
                        idx <= idx + 12'd1;
                    end
                end
                // Clear the rest of the history store without touching win[].
                S_CLR_MEM: begin
                    we    <= 1'b1;
                    waddr <= idx;
                    wdata <= 8'd0;
                    if (idx == NMEM - 1) begin
                        idx       <= 12'd0;
                        init_done <= 1'b1;
                        // win[] is all zero, so any rotation is aligned.
                        ring_pos  <= 7'd0;
                        fst       <= S_RUN_ADDR;
                    end else begin
                        idx <= idx + 12'd1;
                    end
                end
                // Register the lane before its variable-index window read.
                S_RUN_ADDR: begin
                    we     <= 1'b0;
                    lane_d <= idx[6:0];
                    fst    <= S_RUN_READ;
                end
                S_RUN_READ: begin
                    // win[] is a 128-byte ring that advances one lane per
                    // write; lanes are visited 0..127 in order, so the
                    // current lane is always at win[0] (no 128:1 mux).
                    win_rd <= win[0];
                    fst    <= S_RUN2;
                end
                // ... then shift in the current frame's key bit and write back
                S_RUN2: begin
                    we    <= 1'b1;
                    waddr <= {lane_d, frm[7:3]};
                    wdata <= {held_sr[0], win_rd[7:1]};
                    win_we <= 1'b1;
                    win_wa <= lane_d;
                    win_wd <= {held_sr[0], win_rd[7:1]};
                    held_sr <= {1'b0, held_sr[87:1]};
                    if (lane_d == 7'd127) fst <= S_DONE;
                    else begin idx <= idx + 12'd1; fst <= S_RUN_ADDR; end
                end
                // Rotate win[] in place (value preserved) until lane 0 is
                // back at win[0]. The wait state lets each write land before
                // the next win[0] read and ring_pos check.
                S_ALIGN: begin
                    if (ring_pos == 7'd0) fst <= S_RUN_ADDR;
                    else begin
                        win_we <= 1'b1;
                        win_wd <= win[0];
                        fst    <= S_ALIGN_WAIT;
                    end
                end
                S_ALIGN_WAIT: fst <= S_ALIGN;
                S_DONE: if (!blank) fst <= S_IDLE;
                default: fst <= S_IDLE;
                endcase
            end
        end
    end

    // Ring advance: every write consumes win[0] (the lane just processed)
    // and appends its new value at win[127]. Both the 128-write clear and
    // each 128-lane run pass return the ring to lane 0 at win[0].
    integer win_i;
    always @(posedge clk) begin
        if (win_we) begin
            for (win_i = 0; win_i < 127; win_i = win_i + 1)
                win[win_i] <= win[win_i + 1];
            win[127] <= win_wd;
        end
        if (we) begin
            mem_a[waddr] <= wdata;
            mem_b[waddr] <= wdata;
        end
    end

endmodule
