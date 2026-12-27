`timescale 1ns/1ns
// Single-outstanding 128-bit access engine for the two 320x360 Lissajous
// planes. req_addr is a native Gowin x16 address (always aligned to 8).
// A plot operation is a read/modify/write of its 16-bit word, so repeated
// points never clear bits set by an earlier point.
module lissajous_ddr_access #(
    parameter integer PLANE_WORDS = 7200,
    parameter integer TIMEOUT_CYCLES = 65535,
    parameter integer BASE_ADDR0 = 0,
    parameter integer BASE_ADDR1 = 900*8,
    parameter integer BASE_ADDR2 = 1800*8
)(
    input wire clk, input wire reset,
    input wire calibration_ready, input wire calibration_good,
    input wire begin_frame, output wire begin_ready,
    input wire frame_complete,
    input wire plot_valid, output wire plot_ready,
    output reg plot_done, output reg clear_done,
    input wire [12:0] plot_addr, input wire [3:0] plot_bit,
    input wire scan_valid, input wire [12:0] scan_addr,
    input wire scan_row_start, input wire [8:0] scan_row,
    input wire [4:0] scan_col,
    output wire [15:0] scan_new, output wire [15:0] scan_old,
    output reg scan_ready, output reg scan_miss,
    output reg frame_published, output reg error,
    output wire [27:0] plane_new_base, output wire [27:0] plane_old_base,
    output reg req_valid, input wire req_ready,
    output reg req_write, output reg [27:0] req_addr,
    output reg [127:0] req_wdata, output reg [15:0] req_wmask,
    input wire rsp_valid, input wire [127:0] rsp_data
);
    // One-hot decode keeps the state-to-cache write-enable path shallow.
    localparam [4:0] ST_IDLE    = 5'b00001,
                     ST_CLEAR   = 5'b00010,
                     ST_PLOT_RD = 5'b00100,
                     ST_PLOT_WR = 5'b01000,
                     ST_SCAN_RD = 5'b10000;
    reg [4:0] state;
    reg [1:0] display_plane, old_plane, work_plane;
    reg display_valid, old_valid, calibration_seen;
    reg [9:0] clear_burst;
    reg [12:0] op_addr;
    reg [3:0] op_bit;
    reg [2:0] lane_word;
    reg pending_write, pending_active;
    reg [27:0] pending_addr;
    reg [15:0] pending_age, request_age;
    reg scan_pending, scan_busy, clear_active;
    reg [2:0] scan_burst;
    reg [2:0] scan_row_offset;
    reg [27:0] scan_new_base_q, scan_old_base_q;
    reg calibration_ready_q;
    // Cache payload is intentionally unreset. `display_valid` gates all scan
    // requests after startup/reset/DDR loss, and scan_busy/scan_pending hold
    // scan_valid off until the complete row burst set has overwritten every
    // cache word that the row can address.
    // Cache columns are normalized to the visible 20-word row. DDR returns
    // three aligned 8-word bursts, but the row can begin 0..7 words into the
    // first burst. Rebase lanes as they arrive so the pixel lookup is a
    // direct column read with no row-offset adder in front of the mux.
    reg [15:0] cache_new [0:19];
    reg [15:0] cache_old [0:19];
    integer cache_lane;
    reg [127:0] cache_rsp_data_q;
    reg [2:0] cache_offset_q;
    reg [19:0] cache_new_commit_mask_q, cache_old_commit_mask_q;
    reg cache_commit_pending, cache_commit_final_q;
    reg [15:0] scan_new_bank_q [0:4];
    reg [15:0] scan_old_bank_q [0:4];
    reg [4:0] scan_col_hi_oh_q;
    reg scan_data_valid_q, scan_old_valid_q;
    integer scan_bank;
    wire [15:0] scan_new_mux =
        (scan_new_bank_q[0] & {16{scan_col_hi_oh_q[0]}}) |
        (scan_new_bank_q[1] & {16{scan_col_hi_oh_q[1]}}) |
        (scan_new_bank_q[2] & {16{scan_col_hi_oh_q[2]}}) |
        (scan_new_bank_q[3] & {16{scan_col_hi_oh_q[3]}}) |
        (scan_new_bank_q[4] & {16{scan_col_hi_oh_q[4]}});
    wire [15:0] scan_old_mux =
        (scan_old_bank_q[0] & {16{scan_col_hi_oh_q[0]}}) |
        (scan_old_bank_q[1] & {16{scan_col_hi_oh_q[1]}}) |
        (scan_old_bank_q[2] & {16{scan_col_hi_oh_q[2]}}) |
        (scan_old_bank_q[3] & {16{scan_col_hi_oh_q[3]}}) |
        (scan_old_bank_q[4] & {16{scan_col_hi_oh_q[4]}});
    wire [3:0] scan_col_low_oh = 4'b0001 << scan_col[1:0];
    assign scan_new = scan_data_valid_q ? scan_new_mux : 16'd0;
    assign scan_old = (scan_data_valid_q && scan_old_valid_q) ? scan_old_mux : 16'd0;
    function [4:0] decode_scan_col_hi;
        input [2:0] value;
        begin
            case (value)
                3'd0: decode_scan_col_hi = 5'b00001;
                3'd1: decode_scan_col_hi = 5'b00010;
                3'd2: decode_scan_col_hi = 5'b00100;
                3'd3: decode_scan_col_hi = 5'b01000;
                3'd4: decode_scan_col_hi = 5'b10000;
                default: decode_scan_col_hi = 5'b00000;
            endcase
        end
    endfunction
    function [19:0] decode_scan_burst_mask;
        input [2:0] row_offset;
        input [1:0] burst_index;
        integer col;
        begin
            decode_scan_burst_mask = 20'd0;
            for (col = 0; col < 20; col = col + 1)
                if (((row_offset + col) >> 3) == burst_index)
                    decode_scan_burst_mask[col] = 1'b1;
        end
    endfunction
    reg [12:0] row_words;
    reg [12:0] row_start_word;

    wire [27:0] work_base = (work_plane == 2'd0) ? BASE_ADDR0 :
                            (work_plane == 2'd1) ? BASE_ADDR1 : BASE_ADDR2;
    wire [27:0] display_base = (display_plane == 2'd0) ? BASE_ADDR0 :
                               (display_plane == 2'd1) ? BASE_ADDR1 : BASE_ADDR2;
    wire [27:0] old_base = (old_plane == 2'd0) ? BASE_ADDR0 :
                           (old_plane == 2'd1) ? BASE_ADDR1 : BASE_ADDR2;
    assign plane_new_base = display_base;
    assign plane_old_base = old_base;
    wire [127:0] plot_bit_mask = (128'h1 << ((lane_word * 16) + op_bit));
    // Register synchronized bridge status locally. The raw inputs still drive
    // the fail-closed block below, so a loss cannot leak a request while this
    // one-cycle ready qualification is stale.
    always @(posedge clk) begin
        if (reset) calibration_ready_q <= 1'b0;
        else calibration_ready_q <= calibration_ready && calibration_good;
    end
    wire can_run = calibration_ready_q && !error;
    wire [27:0] scan_new_base = scan_new_base_q;
    wire [27:0] scan_old_base = scan_old_base_q;

    // Contract: the caller never raises begin_frame and plot_valid in the same
    // cycle (scope_buffers drives them from different one-hot FSM states).
    // Keeping begin_frame out of plot_ready removes the
    // pending_active -> begin_ready -> begin_frame -> plot_ready chain from
    // the caller's next-state cone, which was the worst 150 MHz setup path.
    assign plot_ready = (state == ST_IDLE) && can_run &&
                        !clear_active && !scan_pending;
// synthesis translate_off
    always @(posedge clk)
        if (!reset && begin_frame && plot_valid)
            $error("lissajous_ddr_access: begin_frame and plot_valid asserted together");
// synthesis translate_on
    // Explicit prepare handshake.  Scope may only snapshot its ring and
    // launch a new build when the previous backend operation is fully drained.
    assign begin_ready = (state == ST_IDLE) && can_run && !req_valid &&
                         !pending_active && !pending_write &&
                         !clear_active && !scan_pending;

    // All requests remain stable until accepted. Every accepted request has
    // exactly one completion; writes are complete only when rsp_valid returns.
    task issue_request;
        input wr;
        input [27:0] addr;
        input [15:0] mask;
        begin
            req_valid <= 1'b1;
            req_write <= wr;
            req_addr <= addr;
            req_wmask <= mask;
        end
    endtask

    always @(posedge clk) begin
        if (reset) begin
            state <= ST_IDLE;
            display_plane <= 2'd0;
            old_plane <= 2'd1;
            work_plane <= 2'd2;
            display_valid <= 1'b0;
            old_valid <= 1'b0;
            calibration_seen <= 1'b0;
            clear_burst <= 10'd0;
            req_valid <= 1'b0;
            req_write <= 1'b0;
            req_addr <= 28'd0;
            req_wdata <= 128'd0;
            req_wmask <= 16'hffff;
            pending_write <= 1'b0;
            pending_active <= 1'b0;
            pending_addr <= 28'd0;
            pending_age <= 16'd0; request_age <= 16'd0;
            scan_pending <= 1'b0; scan_busy <= 1'b0;
            clear_active <= 1'b0;
            scan_burst <= 3'd0;
            scan_row_offset <= 3'd0;
            scan_new_base_q <= BASE_ADDR0;
            scan_old_base_q <= BASE_ADDR1;
            cache_offset_q <= 3'd0;
            cache_new_commit_mask_q <= 20'd0;
            cache_old_commit_mask_q <= 20'd0;
            cache_commit_pending <= 1'b0;
            cache_commit_final_q <= 1'b0;
            row_words <= 13'd0; row_start_word <= 13'd0;
            op_addr <= 13'd0; op_bit <= 4'd0; lane_word <= 3'd0;
            scan_col_hi_oh_q <= 5'd0;
            scan_data_valid_q <= 1'b0;
            scan_old_valid_q <= 1'b0;
            for (scan_bank=0; scan_bank<5; scan_bank=scan_bank+1) begin
                scan_new_bank_q[scan_bank] <= 16'd0;
                scan_old_bank_q[scan_bank] <= 16'd0;
            end
            scan_ready <= 1'b0;
            scan_miss <= 1'b0;
            frame_published <= 1'b0;
            error <= 1'b0;
            plot_done <= 1'b0;
            clear_done <= 1'b0;
        end else begin
            frame_published <= 1'b0;
            plot_done <= 1'b0;
            clear_done <= 1'b0;
            scan_ready <= 1'b0;
            scan_data_valid_q <= 1'b0;
            if (cache_commit_pending) begin
                for (cache_lane = 0; cache_lane < 20; cache_lane = cache_lane + 1) begin
                    if (cache_new_commit_mask_q[cache_lane])
                        cache_new[cache_lane] <=
                            cache_rsp_data_q[((cache_lane + cache_offset_q) & 7)*16 +: 16];
                    if (cache_old_commit_mask_q[cache_lane])
                        cache_old[cache_lane] <=
                            cache_rsp_data_q[((cache_lane + cache_offset_q) & 7)*16 +: 16];
                end
                cache_commit_pending <= 1'b0;
                cache_new_commit_mask_q <= 20'd0;
                cache_old_commit_mask_q <= 20'd0;
                if (cache_commit_final_q) begin
                    scan_pending <= 1'b0;
                    scan_busy <= 1'b0;
                    state <= ST_IDLE;
                end
            end
            if (calibration_ready && calibration_good)
                calibration_seen <= 1'b1;

            if (scan_row_start && can_run && display_valid) begin
                scan_new_base_q <= display_base;
                scan_old_base_q <= old_base;
                row_words <= {scan_row,4'b0000} + {scan_row,2'b00};
                row_start_word <= (({scan_row,4'b0000} + {scan_row,2'b00}) >> 3) << 3;
                scan_row_offset <= ({scan_row,4'b0000} + {scan_row,2'b00});
                scan_burst <= 3'd0;
                scan_pending <= 1'b1;
                scan_busy <= 1'b1;
                scan_ready <= 1'b0;
            end

            if (req_valid && req_ready) begin
                req_valid <= 1'b0;
                pending_write <= req_write;
                pending_active <= 1'b1;
                pending_addr <= req_addr;
                pending_age <= 16'd0;
                request_age <= 16'd0;
            end else if (req_valid) begin
                if (request_age == TIMEOUT_CYCLES-1) begin
                    error <= 1'b1;
                    req_valid <= 1'b0;
                    clear_active <= 1'b0;
                    scan_pending <= 1'b0;
                    state <= ST_IDLE;
                end
                else request_age <= request_age + 16'd1;
            end
            if (pending_active && !rsp_valid) begin
                if (pending_age == TIMEOUT_CYCLES-1) begin
                    // Fail closed: never associate a late response with a
                    // later request, and keep the last published image intact.
                    error <= 1'b1;
                    req_valid <= 1'b0;
                    pending_write <= 1'b0;
                    pending_active <= 1'b0;
                    clear_active <= 1'b0;
                    scan_pending <= 1'b0;
                    state <= ST_IDLE;
                end else pending_age <= pending_age + 16'd1;
            end else if (rsp_valid) begin
                pending_age <= 16'd0;
                pending_active <= 1'b0;
            end

            if (begin_frame && state == ST_IDLE && can_run) begin
                clear_burst <= 10'd0;
                clear_active <= 1'b1;
                state <= ST_CLEAR;
            end

            case (state)
                ST_IDLE: begin
                    if (can_run && scan_pending && !req_valid && !pending_write) begin
                        if (scan_burst < 3'd3)
                            issue_request(1'b0, scan_new_base + row_start_word +
                                {scan_burst[1:0],3'b000}, 16'hffff);
                        else
                            issue_request(1'b0, scan_old_base + row_start_word +
                                {(scan_burst-3'd3),3'b000}, 16'hffff);
                        state <= ST_SCAN_RD;
                    end else if (clear_active && can_run) begin
                        state <= ST_CLEAR;
                    end else if (can_run && plot_valid && plot_ready) begin
                        op_addr <= plot_addr;
                        op_bit <= plot_bit;
                        lane_word <= plot_addr[2:0];
                        issue_request(1'b0,
                            work_base + {plot_addr[12:3],3'b000},
                            16'hffff);
                        state <= ST_PLOT_RD;
                    end
                end
                ST_CLEAR: begin
                    if (!req_valid && !pending_write && can_run && !scan_pending) begin
                        issue_request(1'b1,
                            work_base + (clear_burst << 3),
                            16'h0000);
                    end
                    if (rsp_valid && pending_write) begin
                        pending_write <= 1'b0;
                        if (clear_burst == (PLANE_WORDS/8 - 1)) begin
                            // Clearing is only a preparation phase. The frame
                            // owner publishes after all plot writes complete.
                            state <= ST_IDLE;
                            clear_active <= 1'b0;
                            clear_done <= 1'b1;
                        end else begin
                            clear_burst <= clear_burst + 10'd1;
                            if (scan_pending) state <= ST_IDLE;
                        end
                    end
                end
                ST_PLOT_RD: begin
                    if (rsp_valid && !pending_write) begin
                        // Only RMW writes need nonzero data. Keep calibration
                        // and request arbitration out of this 128-bit enable.
                        // Hold the payload through acceptance and completion.
                        req_wdata <= rsp_data | plot_bit_mask;
                        issue_request(1'b1, pending_addr, 16'h0000);
                        state <= ST_PLOT_WR;
                    end
                end
                ST_PLOT_WR: begin
                    if (rsp_valid && pending_write) begin
                        pending_write <= 1'b0;
                        // Subsequent frame clears always write zero; reads
                        // ignore their data payload. Faults require reset.
                        req_wdata <= 128'd0;
                        plot_done <= 1'b1;
                        state <= ST_IDLE;
                    end
                end
                ST_SCAN_RD: begin
                    if (rsp_valid && !pending_write) begin
                        cache_rsp_data_q <= rsp_data;
                        cache_offset_q <= scan_row_offset;
                        cache_new_commit_mask_q <= (scan_burst < 3'd3) ?
                            decode_scan_burst_mask(scan_row_offset, scan_burst[1:0]) : 20'd0;
                        cache_old_commit_mask_q <= (scan_burst >= 3'd3) ?
                            decode_scan_burst_mask(scan_row_offset, scan_burst - 3'd3) : 20'd0;
                        cache_commit_pending <= 1'b1;
                        cache_commit_final_q <= (scan_burst == (old_valid ? 3'd5 : 3'd2));
                        pending_write <= 1'b0;
                        if (scan_burst != (old_valid ? 3'd5 : 3'd2)) begin
                            scan_burst <= scan_burst + 3'd1;
                            state <= ST_IDLE;
                        end
                    end
                end
                default: begin state <= ST_IDLE; error <= 1'b1; end
            endcase

            // Rotate only at a frame boundary and only after the caller has
            // confirmed that clear and every plot transaction completed.
            // The previous display plane becomes the next work plane.
            if (frame_complete && state == ST_IDLE && !req_valid &&
                !pending_write && can_run) begin
                old_plane <= display_plane;
                display_plane <= work_plane;
                work_plane <= old_plane;
                if (display_valid) old_valid <= 1'b1;
                display_valid <= 1'b1;
                frame_published <= 1'b1;
            end

            if (scan_valid) begin
                if (!scan_busy && !scan_pending && can_run && display_valid) begin
                    // Split the 20:1 read across the already-existing scan
                    // stage: register five 4:1 banks selected by column[1:0],
                    // then select one bank by the registered column[4:2].
                    // The renderer consumes these registered bank outputs at
                    // its normal next edge, so this does not add pixel latency.
                    scan_col_hi_oh_q <= decode_scan_col_hi(scan_col[4:2]);
                    scan_old_valid_q <= old_valid;
                    for (scan_bank=0; scan_bank<5; scan_bank=scan_bank+1) begin
                        scan_new_bank_q[scan_bank] <=
                            (cache_new[scan_bank*4+0] & {16{scan_col_low_oh[0]}}) |
                            (cache_new[scan_bank*4+1] & {16{scan_col_low_oh[1]}}) |
                            (cache_new[scan_bank*4+2] & {16{scan_col_low_oh[2]}}) |
                            (cache_new[scan_bank*4+3] & {16{scan_col_low_oh[3]}});
                        scan_old_bank_q[scan_bank] <=
                            (cache_old[scan_bank*4+0] & {16{scan_col_low_oh[0]}}) |
                            (cache_old[scan_bank*4+1] & {16{scan_col_low_oh[1]}}) |
                            (cache_old[scan_bank*4+2] & {16{scan_col_low_oh[2]}}) |
                            (cache_old[scan_bank*4+3] & {16{scan_col_low_oh[3]}});
                    end
                    scan_data_valid_q <= 1'b1;
                    scan_ready <= 1'b1;
                end else begin
                    scan_data_valid_q <= 1'b0;
                    scan_ready <= 1'b0;
                    if (display_valid) scan_miss <= 1'b1;
                end
            end

            if (!calibration_ready || !calibration_good) begin
                req_valid <= 1'b0;
                scan_data_valid_q <= 1'b0;
                scan_ready <= 1'b0;
                if (calibration_seen) begin
                    // Once DDR has ever been usable, losing calibration may
                    // coincide with PHY training writes into the bitmap range.
                    // Invalidate both display roles and require global reset;
                    // never scan memory that may have been overwritten.
                    error <= 1'b1;
                    display_valid <= 1'b0;
                    old_valid <= 1'b0;
                end
                // A request that has not handshaken can be withdrawn, but an
                // accepted request must remain outstanding until its response
                // is consumed (or the timeout expires).  This prevents a late
                // completion from being mistaken for a later transaction.
                if (pending_active || (req_valid && req_ready)) begin
                    error <= 1'b1;
                    req_valid <= 1'b0;
                    clear_active <= 1'b0;
                    scan_pending <= 1'b0;
                    state <= ST_IDLE;
                    if (req_valid && req_ready && !pending_active) begin
                        pending_active <= 1'b1;
                        pending_write <= req_write;
                        pending_addr <= req_addr;
                        pending_age <= 16'd0;
                    end
                end else if (req_valid) begin
                    // No controller accepted this request; remove the stale
                    // state as well as req_valid so recovery cannot wait for
                    // a response that will never arrive.  error remains
                    // sticky, requiring the coordinated global reset.
                    error <= 1'b1;
                    req_valid <= 1'b0;
                    clear_active <= 1'b0;
                    scan_pending <= 1'b0;
                    pending_write <= 1'b0;
                    state <= ST_IDLE;
                end else if (state != ST_IDLE) begin
                    error <= 1'b1;
                    clear_active <= 1'b0;
                    scan_pending <= 1'b0;
                    state <= ST_IDLE;
                end
            end
        end
    end
endmodule
