// Event counter with registered carry lookahead. A packet may arrive on every
// clock; all four bytes update together, including across byte/word wrap.
// The longest incrementer is eight bits rather than a 32-bit carry chain.
module packet_counter (
    input wire clk,
    input wire reset,
    input wire increment,
    output reg [31:0] count = 0
);
    reg carry8 = 0, carry16 = 0, carry24 = 0;
    always @(posedge clk) begin
        if (reset) begin
            count <= 0; carry8 <= 0; carry16 <= 0; carry24 <= 0;
        end else if (increment) begin
            count[7:0] <= count[7:0] + 1'b1;
            if (carry8) count[15:8] <= count[15:8] + 1'b1;
            if (carry16) count[23:16] <= count[23:16] + 1'b1;
            if (carry24) count[31:24] <= count[31:24] + 1'b1;
            carry8 <= count[7:0] == 8'hfe;
            carry16 <= count[15:0] == 16'hfffe;
            carry24 <= count[23:0] == 24'hfffffe;
        end
    end
endmodule
