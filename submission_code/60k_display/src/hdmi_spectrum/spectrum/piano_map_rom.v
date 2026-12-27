`timescale 1ns/1ns
//=============================================================================
//  piano_map_rom.v  ---  1280x32 key-lane map for the real 88-key keyboard
//
//  2048 x 32 ROM (1280 used), $readmemh from piano_map.mem (see
//  sim/gen_piano_map.py):
//      [6:0]   primary note (black note inside a black key, else white note)
//      [7]     inside a black key
//      [8]     white-key left gap line (1 px)
//      [15:9]  white note underneath this x (0 in the cheek margin)
//      [22:16] bar-store lane of [6:0]:    key = note - 21   (0 if invalid)
//      [30:24] bar-store lane of [15:9]
//      note 0 = margin
//
//  The lane fields are precomputed so the renderer's bar-bank address is the
//  concatenation {lane, slot[1:0]} - no subtract/multiply in the 150 MHz
//  pixel pipeline (see spectrum_render.v / note_bars.v).
//
//  Synchronous read: data is valid the cycle AFTER addr is presented, which
//  matches stage 2 of the renderer pipeline (addresses are driven from the
//  stage-1 registers).
//=============================================================================
module piano_map_rom #(
    parameter INIT_FILE = "piano_map.mem"
)(
    input  wire        clk,
    input  wire [10:0] addr,
    output reg  [31:0] data
);

    reg [31:0] mem [0:2047];

    initial $readmemh(INIT_FILE, mem);   // the .mem file defines all 2048 words

    always @(posedge clk) data <= mem[addr];

endmodule
