`timescale 1ns / 1ps
//
// lock_in.v — I/Q lock-in demodulator measurement block.
//
// Conforms to rtl/measurement/INTERFACE.md (error_count, amplitude, gate_done) so it
// is a drop-in replacement for freq_counter in a control lane. Demodulates the ADC
// against an internal reference NCO at `ref_tuning_word`, accumulates I and Q over the
// gate window, and outputs a magnitude estimate (alpha-max-beta-min) as the error
// signal — suitable for amplitude/COM control (drive the mode amplitude to a setpoint).
//
// Reference cos/sin come from the same 4096x14 sine LUT as dac_sine (sine_lut.mem),
// with cos = sin(phase + 90deg). i_out/q_out are exposed for debug/logging.
//
// Verified by rtl/tb/tb_lock_in.v: an in-band tone yields a large magnitude; an
// out-of-band reference (and a DC input) are strongly rejected.
//
// Refinement left for hardware bring-up: replace the alpha-max-beta-min magnitude with
// a CORDIC sqrt(I^2+Q^2) + atan2 phase if true magnitude/phase accuracy is needed, and
// add an I/Q low-pass (CIC+FIR) ahead of the gate accumulator for narrowband work.
//
// ADC_FS vs FABRIC_CLK (WP-ADCFS)
// -------------------------------
// The demodulator runs in the 125 MHz fabric domain but the ADC sample stream is
// only valid at ADC_FS (62.5 MS/s on 65-16 TI => a valid strobe every OTHER fabric
// cycle). The reference NCO advances and the I/Q accumulators integrate ONLY on the
// ADC-sample strobe, so the demod is correct at the true sample rate. The gate window
// (`gate_cycles`) is still counted in fabric cycles, i.e. it defines the same wall-clock
// integration window regardless of ADC_FS; gate_done remains the measurement->control
// handoff strobe. STROBE_DIV is derived from the build-time ADC_FS / FABRIC_CLK defines:
//     STROBE_DIV = FABRIC_CLK / ADC_FS   (integer, clamped >= 1)
// DEFAULT (ADC_FS == FABRIC_CLK == 125e6) => STROBE_DIV = 1 => a strobe every cycle =>
// bit-identical to the original every-cycle accumulator (tb_lock_in still PASSES).
//
// MAGNITUDE PIPELINE (WP-LOCKIN-PIPE — pipelined for 125 MHz timing closure, Vivado xc7z020)
// --------------------------------------------------------------------------------------------
// P&R on the original (unpipelined) design reported the worst setup path as one long
// combinational chain, all latched in the single gate_done cycle:
//   acc_i/acc_q (64b) -> i_scaled/q_scaled (>>>16) -> abs (ai/aq) -> mx/mn (compare)
//   -> mag = mx + (mn>>2) -> error_count/amplitude (clamp)
// Data Path Delay 13.1 ns against an 8.0 ns / 125 MHz budget (WNS -5.19 ns). That chain
// is now split into 4 REGISTERED stages. A single "valid" pulse is captured at the gate
// boundary (latch_now) and shifted down the pipeline one register per stage, so
// gate_done/error_count/amplitude/i_out/q_out all update TOGETHER, N=4 fabric-clock
// cycles after the gate boundary that produced them:
//   stage0->1 (@ latch_now): snapshot the scaled accumulators (acc_i/acc_q >>> 16) into
//           i_scaled_p1/q_scaled_p1. acc_i/acc_q themselves are NOT pipelined — they
//           restart immediately (same cycle, same values as before) so the next gate's
//           integration is never delayed.
//   stage1->2: abs() of the scaled I/Q into ai_p2/aq_p2 (i_scaled/q_scaled carried
//           forward alongside for i_out/q_out).
//   stage2->3: alpha-max-beta-min compare into mx_p3/mn_p3.
//   stage3->4: mag = mx_p3 + (mn_p3>>2), registered straight into
//           error_count/amplitude/i_out/q_out; gate_done pulses the same cycle.
// Same values, same alpha-max-beta-min formula (beta=1/4), same 16-bit clamp, same NCO/
// I-Q-accumulate/multi-board sync behavior — only the magnitude readout is delayed by a
// fixed 4 cycles. The gate period is >=~100us (>=12500 fabric cycles @ 125 MHz), so 4
// cycles of added magnitude latency is negligible; downstream PID/streaming still latch
// on gate_done, which now arrives 4 cycles later but with all outputs consistent.
//
`ifndef ADC_FS
  `define ADC_FS 125000000
`endif
`ifndef FABRIC_CLK
  `define FABRIC_CLK 125000000
`endif
module lock_in #(
    parameter integer DATA_WIDTH = 16,
    // Fabric-cycles per ADC sample. Default 1 (accumulate every cycle).
    parameter integer STROBE_DIV = ((`FABRIC_CLK / `ADC_FS) < 1)
                                       ? 1 : (`FABRIC_CLK / `ADC_FS)
)(
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire signed [DATA_WIDTH-1:0] adc_sample,

    input  wire        [31:0]           gate_cycles,     // integration window (shared reg)
    input  wire        [15:0]           threshold,       // unused; kept for interface parity

    input  wire        [31:0]           ref_tuning_word, // reference NCO phase increment

    // multi-board trigger sync (from sync_io.v / DAISY-SATA). Both 0 = standalone.
    input  wire                         sync_reset,      // 1-cycle: latch + restart the gate now
    input  wire                         sync_slave_mode, // 1: gate is driven by sync_reset, not the local timer

    output reg  signed [31:0]           error_count,     // magnitude estimate (the error signal)
    output reg         [15:0]           amplitude,        // same magnitude, clamped to 16 bits
    output reg                          gate_done,
    // debug / logging
    output reg  signed [31:0]           i_out,
    output reg  signed [31:0]           q_out
);
    // --- ADC-sample strobe: high once every STROBE_DIV fabric cycles ---
    // For the default STROBE_DIV==1 the compare is (0 >= 0) so stb_cnt stays 0 and
    // adc_stb is high every cycle (bit-identical to the original path).
    reg  [15:0] stb_cnt;
    wire        adc_stb = (stb_cnt == 16'd0);

    // --- reference NCO + sine LUT (cos = sin + 90 deg) ---
    reg  [31:0] phase;
    reg  signed [13:0] lut [0:4095];
    initial $readmemh("sine_lut.mem", lut);
    wire [11:0] idx_sin = phase[31:20];
    wire [11:0] idx_cos = phase[31:20] + 12'd1024;   // +quarter of 4096 = +90 deg
    wire signed [13:0] ref_sin = lut[idx_sin];
    wire signed [13:0] ref_cos = lut[idx_cos];

    // --- gate timer ---
    wire [31:0] gate_len = (gate_cycles == 0) ? 32'd1250000 : gate_cycles;
    reg  [31:0] gate_ctr;

    // --- I/Q accumulators (unpipelined — restart the same cycle as the gate boundary) ---
    reg  signed [63:0] acc_i, acc_q;
    wire signed [63:0] prod_i = adc_sample * ref_cos;
    wire signed [63:0] prod_q = adc_sample * ref_sin;

    // ============================================================================
    // Magnitude pipeline (4 registered stages — see header comment for the split).
    // Each stage's data registers update every cycle (a free-running shift register);
    // only the "valid" bit shifted alongside them is gated by latch_now, so the final
    // stage (error_count/amplitude/i_out/q_out/gate_done) latches a real snapshot
    // exactly once per gate, 4 cycles after the boundary that produced it.
    // ============================================================================

    // stage0: combinational scale of the LIVE accumulators, sampled into stage1
    // registers only meaningfully at the gate boundary (latch_now)
    wire signed [63:0] i_scaled0 = acc_i >>> 16;
    wire signed [63:0] q_scaled0 = acc_q >>> 16;

    // stage1 registers (the gate-boundary snapshot, valid the cycle after latch_now)
    reg  signed [63:0] i_scaled_p1, q_scaled_p1;
    reg                valid_p1;

    // stage1 -> stage2 combinational abs
    wire        [63:0] ai_c1 = i_scaled_p1[63] ? -i_scaled_p1 : i_scaled_p1;
    wire        [63:0] aq_c1 = q_scaled_p1[63] ? -q_scaled_p1 : q_scaled_p1;

    // stage2 registers
    reg         [63:0] ai_p2, aq_p2;
    reg  signed [63:0] i_scaled_p2, q_scaled_p2;
    reg                valid_p2;

    // stage2 -> stage3 combinational alpha-max-beta-min compare
    wire        [63:0] mx_c2 = (ai_p2 > aq_p2) ? ai_p2 : aq_p2;
    wire        [63:0] mn_c2 = (ai_p2 > aq_p2) ? aq_p2 : ai_p2;

    // stage3 registers
    reg         [63:0] mx_p3, mn_p3;
    reg  signed [63:0] i_scaled_p3, q_scaled_p3;
    reg                valid_p3;

    // stage3 -> stage4 combinational sum (alpha-max-beta-min, beta=1/4)
    wire        [63:0] mag_c3 = mx_p3 + (mn_p3 >> 2);

    // In slave mode the master's synchronised pulse (sync_reset) is the authoritative
    // gate boundary; the local timer free-runs only as a watchdog and never latches.
    wire local_wrap = (gate_ctr >= gate_len - 1);
    wire latch_now  = sync_slave_mode ? sync_reset : local_wrap;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stb_cnt <= 16'd0;
            phase <= 32'd0; gate_ctr <= 32'd0;
            acc_i <= 64'sd0; acc_q <= 64'sd0;
            gate_done <= 1'b0; error_count <= 32'sd0; amplitude <= 16'd0;
            i_out <= 32'sd0; q_out <= 32'sd0;
            i_scaled_p1 <= 64'sd0; q_scaled_p1 <= 64'sd0; valid_p1 <= 1'b0;
            ai_p2 <= 64'd0;       aq_p2 <= 64'd0;
            i_scaled_p2 <= 64'sd0; q_scaled_p2 <= 64'sd0; valid_p2 <= 1'b0;
            mx_p3 <= 64'd0;       mn_p3 <= 64'd0;
            i_scaled_p3 <= 64'sd0; q_scaled_p3 <= 64'sd0; valid_p3 <= 1'b0;
        end else begin
            // free-running ADC-sample strobe divider
            stb_cnt <= (stb_cnt >= STROBE_DIV - 1) ? 16'd0 : stb_cnt + 16'd1;

            // reference NCO advances one step per ADC sample, not per fabric cycle
            if (adc_stb)
                phase <= phase + ref_tuning_word;

            // gate counter runs in the fabric domain (fixed wall-clock window),
            // independent of the ADC strobe
            if (sync_slave_mode)
                gate_ctr <= sync_reset ? 32'd0 : gate_ctr + 1'b1;   // watchdog only
            else
                gate_ctr <= local_wrap ? 32'd0 : gate_ctr + 1'b1;

            // --- I/Q accumulate / restart: UNCHANGED, same cycle as the gate boundary ---
            if (latch_now) begin
                // restart the accumulator: seed with this sample's product if the
                // gate boundary coincides with a valid ADC sample, else start clean
                acc_i <= adc_stb ? prod_i : 64'sd0;
                acc_q <= adc_stb ? prod_q : 64'sd0;
            end else if (adc_stb) begin
                acc_i <= acc_i + prod_i;   // integrate only on ADC samples
                acc_q <= acc_q + prod_q;
            end

            // --- magnitude pipeline: stage0 -> stage1 (snapshot @ latch_now) ---
            i_scaled_p1 <= i_scaled0;
            q_scaled_p1 <= q_scaled0;
            valid_p1    <= latch_now;

            // --- stage1 -> stage2 (abs) ---
            ai_p2       <= ai_c1;
            aq_p2       <= aq_c1;
            i_scaled_p2 <= i_scaled_p1;
            q_scaled_p2 <= q_scaled_p1;
            valid_p2    <= valid_p1;

            // --- stage2 -> stage3 (alpha-max-beta-min compare) ---
            mx_p3       <= mx_c2;
            mn_p3       <= mn_c2;
            i_scaled_p3 <= i_scaled_p2;
            q_scaled_p3 <= q_scaled_p2;
            valid_p3    <= valid_p2;

            // --- stage3 -> stage4 (mag + clamp), latched into the measurement outputs ---
            gate_done <= valid_p3;
            if (valid_p3) begin
                error_count <= mag_c3[31:0];
                amplitude   <= (mag_c3 > 64'd65535) ? 16'hFFFF : mag_c3[15:0];
                i_out       <= i_scaled_p3[31:0];
                q_out       <= q_scaled_p3[31:0];
            end
        end
    end

endmodule
