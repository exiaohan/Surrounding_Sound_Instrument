// Frame-boundary arbiter for complete ARP replies and periodic monitor frames.
// Round-robin selection occurs only at frame boundaries. A selected frame owns
// the MAC through the accepted last byte, so streams can never be interleaved.
module mac_tx_arbiter (
    input wire clk,
    input wire rst_n,
    input wire [7:0] arp_data,
    input wire arp_valid,
    input wire arp_last,
    output wire arp_ready,
    input wire [7:0] mon_data,
    input wire mon_valid,
    input wire mon_last,
    output wire mon_ready,
    output wire [7:0] tx_data,
    output wire tx_valid,
    output wire tx_last,
    input wire tx_ready
);
    localparam [1:0] NONE = 2'd0, ARP = 2'd1, MON = 2'd2;
    reg [1:0] grant;
    // The next idle arbitration prefers the source that did not win the most
    // recent completed frame. A lone requester is still granted immediately.
    reg prefer_mon;

    assign tx_valid = rst_n && ((grant == ARP) ? arp_valid :
                                (grant == MON) ? mon_valid : 1'b0);
    assign tx_data = (grant == ARP) ? arp_data : mon_data;
    assign tx_last = tx_valid && ((grant == ARP) ? arp_last : mon_last);
    assign arp_ready = rst_n && (grant == ARP) && tx_ready;
    assign mon_ready = rst_n && (grant == MON) && tx_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin grant <= NONE; prefer_mon <= 1'b0; end
        else begin
            case (grant)
              NONE: begin
                  if (prefer_mon) begin
                      if (mon_valid) grant <= MON;
                      else if (arp_valid) grant <= ARP;
                  end else begin
                      if (arp_valid) grant <= ARP;
                      else if (mon_valid) grant <= MON;
                  end
              end
              ARP: if (arp_valid && tx_ready && arp_last) begin
                  grant <= NONE;
                  prefer_mon <= 1'b1;
              end
              MON: if (mon_valid && tx_ready && mon_last) begin
                  grant <= NONE;
                  prefer_mon <= 1'b0;
              end
              default: grant <= NONE;
            endcase
        end
    end
endmodule
