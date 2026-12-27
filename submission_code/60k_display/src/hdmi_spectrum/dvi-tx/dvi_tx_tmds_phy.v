module dvi_tx_tmds_phy(
    input pixel_clock,
    input ddr_bit_clock,
    input reset_phase_clock,
    input reset,
    input [9:0] data,
    output [1:0] tmds_lane
);
    // OSER10 RESET is active-high asynchronous. This local chain asserts
    // asynchronously and releases only on the phase-shifted reset clock. Its
    // final Q drives IO RESET directly, without a LUT on recovery/removal paths.
    // Pixel/serial clocks and TMDS data mapping remain unchanged.
    // Keep both recovery/removal paths visible in STA. reset_reg retains its
    // RTL name because the implementation CST places this register.
    (* async_reg = "true", syn_preserve = 1 *) reg reset_stage1 = 1'b1;
    (* async_reg = "true", syn_preserve = 1 *) reg reset_stage2 = 1'b1;
    (* async_reg = "true", syn_preserve = 1 *) reg reset_reg = 1'b1;
    wire reset_to_oser = reset_reg;

    wire dq_tmds;

    // All three PRESET pins receive the same upstream asynchronous reset.
    // Release then follows the standard single-chain synchronizer pattern.
    always @(posedge reset_phase_clock or posedge reset) begin
        if (reset) begin
            reset_stage1 <= 1'b1;
            reset_stage2 <= 1'b1;
            reset_reg <= 1'b1;
        end else begin
            reset_stage1 <= 1'b0;
            reset_stage2 <= reset_stage1;
            reset_reg <= reset_stage2;
        end
    end

    OSER10 tmds_serdes_inst0 (
        .Q(dq_tmds),
        .D0(data[0]), .D1(data[1]), .D2(data[2]), .D3(data[3]),
        .D4(data[4]), .D5(data[5]), .D6(data[6]), .D7(data[7]),
        .D8(data[8]), .D9(data[9]),
        .PCLK(pixel_clock),
        .FCLK(ddr_bit_clock),
        .RESET(reset_to_oser)
    );
    // 60K Dock: LVDS25 true differential output, 3.3 V bank, 3.5 mA.
    // ELVDS/LVCMOS33D from the 138K design is a different electrical mode.
    TLVDS_OBUF tmds_bufds_isnt0 (
        .I(dq_tmds), .O(tmds_lane[1]), .OB(tmds_lane[0])
    );
endmodule
