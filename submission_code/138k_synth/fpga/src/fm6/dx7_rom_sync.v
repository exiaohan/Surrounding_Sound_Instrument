// ---------------------------------------------------------------------------
// dx7_rom_sync.v - synchronous ROM, infers BSRAM on Gowin GW2A.
// Registered output (1 cycle latency). Initialized from $readmemh file.
// Verilog-2001.
// ---------------------------------------------------------------------------
module dx7_rom_sync #(
    parameter WIDTH     = 14,
    parameter ADDR_BITS = 10,
    parameter INIT_FILE = ""
) (
    input  wire                  clk,
    input  wire [ADDR_BITS-1:0]  addr,
    output reg  [WIDTH-1:0]      data
);
    localparam DEPTH = (1 << ADDR_BITS);

    reg [WIDTH-1:0] mem [0:DEPTH-1];

    initial begin
        if (INIT_FILE != "")
            $readmemh(INIT_FILE, mem);
    end

    always @(posedge clk)
        data <= mem[addr];

endmodule
