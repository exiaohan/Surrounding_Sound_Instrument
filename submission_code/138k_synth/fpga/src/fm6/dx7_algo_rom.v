// ---------------------------------------------------------------------------
// dx7_algo_rom.v - DX7 algorithm control ROM (32 algorithms x 6 operators).
//
// Control bytes verbatim from the golden model (msfa fm_core.cc).
// Op index 0 = DX7 operator 6 (processed first).
//
// Byte encoding:
//   [1:0] outbus  (0 = audio out, 1 = mod bus 1, 2 = mod bus 2)
//   [2]   OUT_BUS_ADD (accumulate instead of overwrite)
//   [5:4] inbus   (0 = none, 1 = mod bus 1, 2 = mod bus 2)
//   [7:6] feedback flags (0xc0 = feedback operator)
//
// Combinational lookup. Verilog-2001.
// ---------------------------------------------------------------------------
module dx7_algo_rom (
    input  wire [4:0] algo,
    input  wire [2:0] op,       // 0..5, 0 = DX7 op6
    output reg  [7:0] flags
);

    reg [47:0] alg_packed;          // {op1_flags, ..., op6_flags}; op6 at [7:0]

    always @(*) begin
        case (algo)
            5'd0: alg_packed = {8'h14, 8'h01, 8'h14, 8'h11, 8'h11, 8'hc1}; // 1
            5'd1: alg_packed = {8'h14, 8'hc1, 8'h14, 8'h11, 8'h11, 8'h01}; // 2
            5'd2: alg_packed = {8'h14, 8'h11, 8'h01, 8'h14, 8'h11, 8'hc1}; // 3
            5'd3: alg_packed = {8'h14, 8'h11, 8'h01, 8'h94, 8'h11, 8'hc1}; // 4
            5'd4: alg_packed = {8'h14, 8'h01, 8'h14, 8'h01, 8'h14, 8'hc1}; // 5
            5'd5: alg_packed = {8'h14, 8'h01, 8'h14, 8'h01, 8'h94, 8'hc1}; // 6
            5'd6: alg_packed = {8'h14, 8'h01, 8'h14, 8'h05, 8'h11, 8'hc1}; // 7
            5'd7: alg_packed = {8'h14, 8'h01, 8'h14, 8'hc5, 8'h11, 8'h01}; // 8
            5'd8: alg_packed = {8'h14, 8'hc1, 8'h14, 8'h05, 8'h11, 8'h01}; // 9
            5'd9: alg_packed = {8'h14, 8'h11, 8'hc1, 8'h14, 8'h05, 8'h01}; // 10
            5'd10: alg_packed = {8'h14, 8'h11, 8'h01, 8'h14, 8'h05, 8'hc1}; // 11
            5'd11: alg_packed = {8'h14, 8'hc1, 8'h14, 8'h05, 8'h05, 8'h01}; // 12
            5'd12: alg_packed = {8'h14, 8'h01, 8'h14, 8'h05, 8'h05, 8'hc1}; // 13
            5'd13: alg_packed = {8'h14, 8'h01, 8'h14, 8'h11, 8'h05, 8'hc1}; // 14
            5'd14: alg_packed = {8'h14, 8'hc1, 8'h14, 8'h11, 8'h05, 8'h01}; // 15
            5'd15: alg_packed = {8'h14, 8'h05, 8'h25, 8'h02, 8'h11, 8'hc1}; // 16
            5'd16: alg_packed = {8'h14, 8'hc5, 8'h25, 8'h02, 8'h11, 8'h01}; // 17
            5'd17: alg_packed = {8'h14, 8'h05, 8'hc5, 8'h11, 8'h11, 8'h01}; // 18
            5'd18: alg_packed = {8'h14, 8'h11, 8'h01, 8'h14, 8'h14, 8'hc1}; // 19
            5'd19: alg_packed = {8'h14, 8'h14, 8'hc1, 8'h14, 8'h05, 8'h01}; // 20
            5'd20: alg_packed = {8'h14, 8'h14, 8'hc1, 8'h14, 8'h14, 8'h01}; // 21
            5'd21: alg_packed = {8'h14, 8'h01, 8'h14, 8'h14, 8'h14, 8'hc1}; // 22
            5'd22: alg_packed = {8'h04, 8'h14, 8'h01, 8'h14, 8'h14, 8'hc1}; // 23
            5'd23: alg_packed = {8'h04, 8'h04, 8'h14, 8'h14, 8'h14, 8'hc1}; // 24
            5'd24: alg_packed = {8'h04, 8'h04, 8'h04, 8'h14, 8'h14, 8'hc1}; // 25
            5'd25: alg_packed = {8'h04, 8'h14, 8'h01, 8'h14, 8'h05, 8'hc1}; // 26
            5'd26: alg_packed = {8'h04, 8'h14, 8'hc1, 8'h14, 8'h05, 8'h01}; // 27
            5'd27: alg_packed = {8'h14, 8'h01, 8'h14, 8'h11, 8'hc1, 8'h04}; // 28
            5'd28: alg_packed = {8'h04, 8'h04, 8'h14, 8'h01, 8'h14, 8'hc1}; // 29
            5'd29: alg_packed = {8'h04, 8'h04, 8'h14, 8'h11, 8'hc1, 8'h04}; // 30
            5'd30: alg_packed = {8'h04, 8'h04, 8'h04, 8'h04, 8'h14, 8'hc1}; // 31
            5'd31: alg_packed = {8'h04, 8'h04, 8'h04, 8'h04, 8'h04, 8'hc4}; // 32
            default: alg_packed = 48'h0;
        endcase

        case (op)
            3'd0: flags = alg_packed[7:0];
            3'd1: flags = alg_packed[15:8];
            3'd2: flags = alg_packed[23:16];
            3'd3: flags = alg_packed[31:24];
            3'd4: flags = alg_packed[39:32];
            3'd5: flags = alg_packed[47:40];
            default: flags = 8'h0;
        endcase
    end

endmodule
