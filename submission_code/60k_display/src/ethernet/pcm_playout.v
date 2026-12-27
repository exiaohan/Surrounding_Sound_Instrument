// Fixed-cadence PCM playout from the Ethernet/audio asynchronous FIFO.
// FIFO words are {right[15:0], left[15:0]}; each signed sample is placed in
// the upper half of a 32-bit word so the lower 16 bits are zero.
module pcm_playout #(
    parameter integer CLK_HZ = 50000000,
    parameter integer SAMPLE_RATE = 44100,
    parameter integer PREFILL_FRAMES = 256,
    parameter integer LEVEL_WIDTH = 11,
    parameter integer PHASE_WIDTH = 32,
    parameter integer ADAPTIVE_RATE = 0,
    parameter integer RATE_ADJUST = 8,
    parameter integer LOW_WATERMARK = 512,
    parameter integer HIGH_WATERMARK = 1024,
    parameter integer WATERMARK_HYSTERESIS = 64,
    parameter integer JITTER_GUARD = 0,
    parameter integer LOW_GUARD = 896,
    parameter integer HIGH_GUARD = 2944,
    // Guard exits (defaults keep the original fixed offsets) and an optional
    // quarter-rate stage below LOW_GUARD2 (0 disables it).
    parameter integer LOW_GUARD_EXIT = LOW_GUARD + 448,
    parameter integer HIGH_GUARD_EXIT = HIGH_GUARD - 640,
    parameter integer LOW_GUARD2 = 0
) (
    input wire clk,
    input wire rst_n,
    input wire [31:0] m_data,
    input wire m_gap,
    input wire m_valid,
    output wire m_ready,
    input wire [LEVEL_WIDTH-1:0] fifo_level,
    output reg [31:0] pcm_l,
    output reg [31:0] pcm_r,
    output reg pcm_valid,
    output reg pcm_gap,
    output reg underrun,
    output wire stream_active,
    output reg [31:0] underrun_count
);
    reg running;
    reg [PHASE_WIDTH-1:0] phase_acc;
    // 0 = nominal, 1 = slightly slower to recover a low FIFO, 2 = slightly
    // faster to recover a high FIFO.  The rate changes delivery timing only;
    // each accepted FIFO word is still played exactly once and in order.
    // 0 = nominal, 1/2 = small oscillator-drift trims, 3/4 = temporary
    // half/double-rate buffering guards, 5 = quarter-rate guard. Guard modes
    // preserve FIFO word order; they only stretch or compress playback time,
    // which the display shows as briefly slower/faster motion instead of an
    // underrun gap.
    reg [2:0] rate_mode;
    reg [31:0] effective_rate;
    reg gap_pending;

    wire [PHASE_WIDTH:0] phase_sum = {1'b0, phase_acc} + effective_rate;
    wire frame_tick = (phase_sum >= CLK_HZ);
    assign m_ready = frame_tick && running && m_valid;
    assign stream_active = running;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            running <= 1'b0;
            phase_acc <= 0;
            pcm_l <= 0;
            pcm_r <= 0;
            pcm_valid <= 1'b0;
            pcm_gap <= 1'b0;
            gap_pending <= 1'b1;
            underrun <= 1'b0;
            underrun_count <= 32'd0;
            rate_mode <= 3'd0;
            effective_rate <= SAMPLE_RATE;
        end else begin
            pcm_valid <= frame_tick;
            pcm_gap <= 1'b0;

            if ((ADAPTIVE_RATE != 0 || JITTER_GUARD != 0) && running) begin
                case (rate_mode)
                    3'd1: begin
                        if (JITTER_GUARD != 0 && LOW_GUARD2 != 0 && fifo_level < LOW_GUARD2) begin
                            rate_mode <= 3'd5;
                            effective_rate <= SAMPLE_RATE / 4;
                        end else if (JITTER_GUARD != 0 && fifo_level < LOW_GUARD) begin
                            rate_mode <= 3'd3;
                            effective_rate <= SAMPLE_RATE / 2;
                        end else if (fifo_level >= LOW_WATERMARK + WATERMARK_HYSTERESIS) begin
                            rate_mode <= 3'd0;
                            effective_rate <= SAMPLE_RATE;
                        end
                    end
                    3'd2: begin
                        if (JITTER_GUARD != 0 && fifo_level > HIGH_GUARD) begin
                            rate_mode <= 3'd4;
                            effective_rate <= SAMPLE_RATE * 2;
                        end else if (fifo_level <= HIGH_WATERMARK - WATERMARK_HYSTERESIS) begin
                            rate_mode <= 3'd0;
                            effective_rate <= SAMPLE_RATE;
                        end
                    end
                    3'd3: begin
                        if (fifo_level >= LOW_GUARD_EXIT) begin
                            rate_mode <= 3'd0;
                            effective_rate <= SAMPLE_RATE;
                        end else if (LOW_GUARD2 != 0 && fifo_level < LOW_GUARD2) begin
                            rate_mode <= 3'd5;
                            effective_rate <= SAMPLE_RATE / 4;
                        end else begin
                            effective_rate <= SAMPLE_RATE / 2;
                        end
                    end
                    3'd5: begin
                        if (fifo_level >= LOW_GUARD_EXIT) begin
                            rate_mode <= 3'd0;
                            effective_rate <= SAMPLE_RATE;
                        end else begin
                            effective_rate <= SAMPLE_RATE / 4;
                        end
                    end
                    3'd4: begin
                        if (fifo_level <= HIGH_GUARD_EXIT) begin
                            rate_mode <= 3'd0;
                            effective_rate <= SAMPLE_RATE;
                        end else begin
                            effective_rate <= SAMPLE_RATE * 2;
                        end
                    end
                    default: begin
                        if (JITTER_GUARD != 0 && LOW_GUARD2 != 0 && fifo_level < LOW_GUARD2) begin
                            rate_mode <= 3'd5;
                            effective_rate <= SAMPLE_RATE / 4;
                        end else if (JITTER_GUARD != 0 && fifo_level < LOW_GUARD) begin
                            rate_mode <= 3'd3;
                            effective_rate <= SAMPLE_RATE / 2;
                        end else if (JITTER_GUARD != 0 && fifo_level > HIGH_GUARD) begin
                            rate_mode <= 3'd4;
                            effective_rate <= SAMPLE_RATE * 2;
                        end else if (ADAPTIVE_RATE != 0 && fifo_level < LOW_WATERMARK) begin
                            rate_mode <= 3'd1;
                            effective_rate <= SAMPLE_RATE - RATE_ADJUST;
                        end else if (ADAPTIVE_RATE != 0 && fifo_level > HIGH_WATERMARK) begin
                            rate_mode <= 3'd2;
                            effective_rate <= SAMPLE_RATE + RATE_ADJUST;
                        end
                    end
                endcase
            end else if (!running) begin
                rate_mode <= 3'd0;
                effective_rate <= SAMPLE_RATE;
            end

            if (!running) begin
                pcm_l <= 0;
                pcm_r <= 0;
                if (frame_tick)
                    phase_acc <= phase_sum - CLK_HZ;
                else
                    phase_acc <= phase_sum[PHASE_WIDTH-1:0];
                if (fifo_level >= PREFILL_FRAMES)
                    running <= 1'b1;
            end else if (frame_tick) begin
                phase_acc <= phase_sum - CLK_HZ;
                if (m_valid) begin
                    pcm_l <= {m_data[15:0], 16'b0};
                    pcm_r <= {m_data[31:16], 16'b0};
                    pcm_gap <= gap_pending || m_gap;
                    gap_pending <= 1'b0;
                end else begin
                    pcm_l <= 0;
                    pcm_r <= 0;
                    pcm_gap <= 1'b1;
                    underrun <= 1'b1;
                    running <= 1'b0;
                    gap_pending <= 1'b1;
                    if (underrun_count != 32'hFFFFFFFF)
                        underrun_count <= underrun_count + 1'b1;
                end
            end else begin
                phase_acc <= phase_sum[PHASE_WIDTH-1:0];
            end
        end
    end
endmodule
