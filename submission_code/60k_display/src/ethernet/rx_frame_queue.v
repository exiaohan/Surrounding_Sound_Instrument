// Same-clock store-and-forward queue between the MAC RX stream and a parser.
// The MAC has no ready input, so a bank is reserved at the first byte. A bank
// becomes visible to the consumer only after a complete, in-range EOF arrives.
module rx_frame_queue #(
    parameter integer DEPTH = 4,
    parameter integer MAX_FRAME_BYTES = 1536
) (
    input  wire       clk,
    input  wire       rst_n,
    input  wire [7:0] s_data,
    input  wire       s_valid,
    input  wire       s_last,
    input  wire       s_error,
    output wire [7:0] m_data,
    output wire       m_valid,
    output wire       m_last,
    output wire       m_error,
    input  wire       m_ready,
    output reg [31:0] dropped_frame_count,
    output wire [$clog2(DEPTH+1)-1:0] queued_frames
);
    localparam integer BANK_W = (DEPTH < 2) ? 1 : $clog2(DEPTH);
    localparam integer USED_W = (DEPTH < 2) ? 1 : $clog2(DEPTH+1);
    localparam integer POS_W = (MAX_FRAME_BYTES < 2) ? 1 : $clog2(MAX_FRAME_BYTES+1);
    localparam integer RAM_DEPTH = DEPTH * MAX_FRAME_BYTES;
    localparam integer ADDR_W = (RAM_DEPTH < 2) ? 1 : $clog2(RAM_DEPTH);

    // {last,error,data}; both ports are synchronous and have no reset so the
    // FPGA can infer embedded block RAM. Only published bytes are observable.
    reg [9:0] frame_mem [0:RAM_DEPTH-1];
    reg [9:0] ram_q;
    reg [BANK_W-1:0] wr_bank, rd_bank;
    reg [POS_W-1:0] wr_pos, rd_pos;
    reg [USED_W-1:0] used_count, complete_count;
    reg wr_active, wr_bad, wr_dropping;
    reg m_valid_reg;

    wire out_fire = m_valid_reg && m_ready;
    wire out_release = out_fire && ram_q[9];
    wire start_accept = s_valid && !wr_active && !wr_dropping &&
                        ((used_count < DEPTH) || out_release);
    wire wr_in_frame = wr_active || start_accept;
    wire wr_byte_fits = wr_in_frame &&
                        (wr_active ? (wr_pos < MAX_FRAME_BYTES) : 1'b1);
    wire wr_store = s_valid && wr_byte_fits && !wr_bad;
    wire wr_oversize = s_valid && wr_active && !wr_bad &&
                       (wr_pos >= MAX_FRAME_BYTES);
    wire wr_frame_commit = s_valid && s_last && wr_byte_fits && !wr_bad;
    wire wr_frame_abort = s_valid && s_last && wr_active &&
                          (wr_bad || (wr_pos >= MAX_FRAME_BYTES));

    wire read_issue = (complete_count != 0) &&
                      (!m_valid_reg || (out_fire && !ram_q[9]));
    wire [ADDR_W-1:0] wr_addr = wr_bank * MAX_FRAME_BYTES +
                                      (wr_active ? wr_pos : {POS_W{1'b0}});
    wire [ADDR_W-1:0] rd_addr = rd_bank * MAX_FRAME_BYTES + rd_pos;

    assign m_data = ram_q[7:0];
    assign m_error = ram_q[8];
    assign m_last = ram_q[9];
    assign m_valid = m_valid_reg;
    assign queued_frames = complete_count;

    // Single synchronous write/read ports. Read output holds its value while
    // the consumer is stalled because read_issue is then low.
    always @(posedge clk) begin
        if (wr_store)
            frame_mem[wr_addr] <= {s_last, s_error, s_data};
        if (read_issue)
            ram_q <= frame_mem[rd_addr];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_bank <= 0;
            rd_bank <= 0;
            wr_pos <= 0;
            rd_pos <= 0;
            used_count <= 0;
            complete_count <= 0;
            wr_active <= 1'b0;
            wr_bad <= 1'b0;
            wr_dropping <= 1'b0;
            m_valid_reg <= 1'b0;
            dropped_frame_count <= 0;
        end else begin
            if (read_issue) begin
                m_valid_reg <= 1'b1;
                rd_pos <= rd_pos + 1'b1;
            end else if (out_fire) begin
                m_valid_reg <= 1'b0;
            end

            if (out_release) begin
                rd_bank <= (rd_bank == DEPTH-1) ? 0 : rd_bank + 1'b1;
                rd_pos <= 0;
            end

            if (s_valid) begin
                if (wr_dropping) begin
                    if (s_last) wr_dropping <= 1'b0;
                end else if (!wr_active) begin
                    if (start_accept) begin
                        if (s_last) begin
                            wr_bank <= (wr_bank == DEPTH-1) ? 0 : wr_bank + 1'b1;
                            wr_pos <= 0;
                        end else begin
                            wr_active <= 1'b1;
                            wr_bad <= 1'b0;
                            wr_pos <= 1;
                        end
                    end else begin
                        if (!s_last) wr_dropping <= 1'b1;
                        dropped_frame_count <= dropped_frame_count + 1'b1;
                    end
                end else begin
                    if (wr_oversize) begin
                        wr_bad <= 1'b1;
                        dropped_frame_count <= dropped_frame_count + 1'b1;
                    end
                    if (wr_pos < MAX_FRAME_BYTES)
                        wr_pos <= wr_pos + 1'b1;
                    if (s_last) begin
                        wr_active <= 1'b0;
                        wr_bad <= 1'b0;
                        // Aborted/oversized frames never enter the read ring;
                        // keep the same bank as the next producer slot so no
                        // hole is left between rd_bank and wr_bank.
                        if (wr_frame_commit)
                            wr_bank <= (wr_bank == DEPTH-1) ? 0 : wr_bank + 1'b1;
                        wr_pos <= 0;
                    end
                end
            end

            case ({start_accept, (wr_frame_abort || out_release)})
                2'b10: used_count <= used_count + 1'b1;
                2'b01: used_count <= used_count - 1'b1;
                default: ;
            endcase
            case ({wr_frame_commit, out_release})
                2'b10: complete_count <= complete_count + 1'b1;
                2'b01: complete_count <= complete_count - 1'b1;
                default: ;
            endcase
        end
    end
endmodule
