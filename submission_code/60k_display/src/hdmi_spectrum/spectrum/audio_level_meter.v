// Peak meter: magnitude peak over each block of 128 valid PCM samples,
// followed by a short peak-hold release. A bundled-data toggle transfers the
// two 5-bit levels into the pixel clock domain.
module audio_level_meter (
    input  wire        dsp_clk,
    input  wire        dsp_reset,
    input  wire        samp_we,
    input  wire [15:0] samp_l,
    input  wire [15:0] samp_r,
    input  wire        pixel_clk,
    input  wire        pixel_reset,
    output reg  [4:0]  level_l_px,
    output reg  [4:0]  level_r_px
);
    reg [6:0] sample_count;
    reg [15:0] block_peak_l, block_peak_r;
    reg [15:0] hold_peak_l, hold_peak_r;
    reg [4:0] level_l_src, level_r_src;
    reg level_toggle;

    wire [15:0] mag_l = samp_l[15] ? (~samp_l + 16'd1) : samp_l;
    wire [15:0] mag_r = samp_r[15] ? (~samp_r + 16'd1) : samp_r;
    wire [15:0] peak_l = (mag_l > block_peak_l) ? mag_l : block_peak_l;
    wire [15:0] peak_r = (mag_r > block_peak_r) ? mag_r : block_peak_r;
    wire [15:0] held_l_next = (peak_l > hold_peak_l) ? peak_l :
                              (hold_peak_l <= 16'd16) ? 16'd0 :
                              hold_peak_l - (hold_peak_l >> 4) - 16'd1;
    wire [15:0] held_r_next = (peak_r > hold_peak_r) ? peak_r :
                              (hold_peak_r <= 16'd16) ? 16'd0 :
                              hold_peak_r - (hold_peak_r >> 4) - 16'd1;

    always @(posedge dsp_clk or posedge dsp_reset) begin
        if (dsp_reset) begin
            sample_count <= 7'd0;
            block_peak_l <= 16'd0;
            block_peak_r <= 16'd0;
            hold_peak_l <= 16'd0;
            hold_peak_r <= 16'd0;
            level_l_src <= 5'd0;
            level_r_src <= 5'd0;
            level_toggle <= 1'b0;
        end else if (samp_we) begin
            if (sample_count == 7'd127) begin
                sample_count <= 7'd0;
                block_peak_l <= 16'd0;
                block_peak_r <= 16'd0;
                hold_peak_l <= held_l_next;
                hold_peak_r <= held_r_next;
                level_l_src <= held_l_next[15:11]; // 16 linear peak segments
                level_r_src <= held_r_next[15:11];
                level_toggle <= ~level_toggle;
            end else begin
                sample_count <= sample_count + 7'd1;
                if (mag_l > block_peak_l) block_peak_l <= mag_l;
                if (mag_r > block_peak_r) block_peak_r <= mag_r;
            end
        end
    end

    // Source levels stay unchanged until the next block toggle (~2.9 ms at
    // 44.1 ksample/s), long enough for this bundled-data CDC capture.
    (* async_reg = "true" *) reg [1:0] toggle_sync;
    reg toggle_seen;
    always @(posedge pixel_clk or posedge pixel_reset) begin
        if (pixel_reset) begin
            toggle_sync <= 2'b00;
            toggle_seen <= 1'b0;
            level_l_px <= 5'd0;
            level_r_px <= 5'd0;
        end else begin
            toggle_sync <= {toggle_sync[0], level_toggle};
            if (toggle_sync[1] != toggle_seen) begin
                level_l_px <= level_l_src;
                level_r_px <= level_r_src;
                toggle_seen <= toggle_sync[1];
            end
        end
    end
endmodule
