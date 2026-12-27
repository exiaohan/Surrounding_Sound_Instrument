// Store-and-forward ARP responder for an 8-bit Ethernet MAC stream.
// rx_data starts at destination MAC; preamble and FCS are removed. tx_data
// contains 60 bytes (Ethernet minimum frame length, excluding FCS).
module arp_reply #(
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_00_00_60,
    parameter [31:0] LOCAL_IP  = 32'hC0A8_013C
) (
    input wire clk, input wire rst_n,
    input wire [7:0] rx_data, input wire rx_valid,
    input wire rx_last, input wire rx_error,
    output reg [7:0] tx_data, output reg tx_valid, output reg tx_last,
    input wire tx_ready
);
    reg [7:0] rx_mem [0:41];
    reg [7:0] reply_mem [0:59];
    reg [5:0] rx_count;
    reg rx_active, rx_bad, rx_discard;
    reg pending;
    reg [5:0] tx_pos;
    integer i;

    wire [47:0] dst_mac = {rx_mem[0],rx_mem[1],rx_mem[2],rx_mem[3],rx_mem[4],rx_mem[5]};
    wire [47:0] src_mac = {rx_mem[6],rx_mem[7],rx_mem[8],rx_mem[9],rx_mem[10],rx_mem[11]};
    wire [47:0] arp_sha = {rx_mem[22],rx_mem[23],rx_mem[24],rx_mem[25],rx_mem[26],rx_mem[27]};
    wire [31:0] arp_spa = {rx_mem[28],rx_mem[29],rx_mem[30],rx_mem[31]};
    wire [31:0] arp_tpa = {rx_mem[38],rx_mem[39],rx_mem[40],rx_mem[41]};
    reg req_mac_ok, req_ip_ok, req_header_ok;
    wire mac_fields_ok =
        ((dst_mac == 48'hFF_FF_FF_FF_FF_FF) || (dst_mac == LOCAL_MAC)) &&
        (src_mac == arp_sha) && (src_mac != 48'd0) && !src_mac[40];
    wire ip_fields_ok = (arp_spa != 32'd0) && (arp_spa != LOCAL_IP) && (arp_tpa == LOCAL_IP);
    wire header_fields_ok =
        (rx_mem[12] == 8'h08) && (rx_mem[13] == 8'h06) &&
        (rx_mem[14] == 8'h00) && (rx_mem[15] == 8'h01) &&
        (rx_mem[16] == 8'h08) && (rx_mem[17] == 8'h00) &&
        (rx_mem[18] == 8'h06) && (rx_mem[19] == 8'h04) &&
        (rx_mem[20] == 8'h00) && (rx_mem[21] == 8'h01);
    // ARP fields finish at byte41; minimum Ethernet padding leaves18 clocks
    // for these independent checks to settle before byte59's end-of-frame.
    wire request_ok = rx_count >= 59 && req_mac_ok && req_ip_ok && req_header_ok;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_count <= 0; rx_active <= 0; rx_bad <= 0; rx_discard <= 0;
            req_mac_ok <= 0; req_ip_ok <= 0; req_header_ok <= 0;
            pending <= 0; tx_pos <= 0; tx_valid <= 0; tx_last <= 0; tx_data <= 0;
            for (i=0;i<42;i=i+1) rx_mem[i] <= 0;
            for (i=0;i<60;i=i+1) reply_mem[i] <= 0;
        end else begin
            req_mac_ok <= mac_fields_ok;
            req_ip_ok <= ip_fields_ok;
            req_header_ok <= header_fields_ok;
            if (tx_valid && tx_ready) begin
                if (tx_pos == 59) begin tx_valid <= 0; tx_last <= 0; pending <= 0; tx_pos <= 0; end
                else tx_pos <= tx_pos + 1'b1;
            end
            if (!tx_valid && pending) begin
                tx_valid <= 1; tx_pos <= 0; tx_data <= reply_mem[0]; tx_last <= 0;
            end else if (tx_valid && tx_ready && tx_pos < 59) begin
                tx_data <= reply_mem[tx_pos + 1'b1];
                tx_last <= (tx_pos == 58);
            end

            if (rx_valid) begin
                if (!rx_active) begin
                    rx_active <= 1; rx_count <= 1;
                    rx_bad <= rx_error;
                    rx_discard <= pending || tx_valid;
                    rx_mem[0] <= rx_data;
                end else begin
                    if (!rx_discard && rx_count < 42) rx_mem[rx_count] <= rx_data;
                    if (rx_error) rx_bad <= 1;
                    if (rx_count < 63) rx_count <= rx_count + 1'b1;
                end
                if (rx_last) begin
                    if (rx_active && !rx_bad && !rx_error && !rx_discard && request_ok && !pending && !tx_valid) begin
                        // Ethernet reply: requester becomes destination, local is source.
                        for (i=0;i<6;i=i+1) reply_mem[i] <= rx_mem[6+i];
                        for (i=0;i<6;i=i+1) reply_mem[6+i] <= LOCAL_MAC[47-i*8 -: 8];
                        reply_mem[12] <= 8'h08; reply_mem[13] <= 8'h06;
                        reply_mem[14] <= 8'h00; reply_mem[15] <= 8'h01;
                        reply_mem[16] <= 8'h08; reply_mem[17] <= 8'h00;
                        reply_mem[18] <= 8'h06; reply_mem[19] <= 8'h04;
                        reply_mem[20] <= 8'h00; reply_mem[21] <= 8'h02;
                        for (i=0;i<6;i=i+1) reply_mem[22+i] <= LOCAL_MAC[47-i*8 -: 8];
                        for (i=0;i<4;i=i+1) reply_mem[28+i] <= LOCAL_IP[31-i*8 -: 8];
                        for (i=0;i<6;i=i+1) reply_mem[32+i] <= rx_mem[22+i];
                        for (i=0;i<4;i=i+1) reply_mem[38+i] <= rx_mem[28+i];
                        for (i=42;i<60;i=i+1) reply_mem[i] <= 0;
                        pending <= 1;
                    end
                    rx_active <= 0; rx_count <= 0; rx_bad <= 0; rx_discard <= 0;
                end
            end
        end
    end
endmodule
