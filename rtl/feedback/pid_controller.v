`timescale 1ns / 1ps

// Fixed-point PI controller with anti-windup (D term omitted intentionally —
// the optical-trap plant is heavily damped, so the noise penalty of a D term
// outweighs its benefit for first lock).
//
// All math in 32-bit signed integers, gains in Q4.12 (so kp/ki/kd = 4096
// corresponds to a floating-point gain of 1.0).
//
// The controller updates once per `update_pulse` (typically driven by the
// freq_counter's `gate_done` so the controller runs at the gate rate).
//
//   error            = setpoint - measured
//   p_term           = (kp * error) >>> 12
//   integral        += (ki * error) >>> 12         // clamped to anti-windup limits
//   raw_output       = p_term + integral
//   output           = raw_output, saturated to [out_min, out_max]
//   saturated        = 1 when the output was clipped (also freezes the integral)
//
// On `enable` = 0, the controller resets internal state and emits 0.
//
// PIPELINING: the arithmetic chain from the AXI-set `setpoint` register all the
// way to `integrator_state_reg` is split into pipeline stages so that no single
// register-to-register hop exceeds the 8 ns budget at 125 MHz.
//
// The 2026-06-19 revision split it into three stages (setpoint -> error ->
// multiply -> integrator), dropping the longest path from 19 logic levels /
// 9.93 ns to a single "add + compare + mux". On the routed 65-16 Board A that
// remaining hop — i_increment_s2 -> integrator_state (the 32-bit integrator add
// followed by the anti-windup clamp compares + mux, 16 logic levels) — still
// measured ~7.9 ns against 8.0 ns: it closed only by placement luck / phys_opt,
// with no real headroom for the Board B, spin, and two-board MIMO utilisation to
// come.
//
// The 2026-07-20 revision (this file) splits that hop in two: stage 3 does only
// the adds (the integrator add with the anti-windup freeze folded in, and the
// p_term + integrator output sum); stage 4 does only the clamp/saturate compares
// + muxes. Each hop is now roughly half the logic depth. This is NOT a multicycle
// path — i_increment_s2 is launched one clock before it is captured, so the data
// is genuinely one clock wide; a multicycle would assert something false and
// corrupt the integrator on hardware (see docs/DECISIONS.md). The control output
// now updates 4 clock cycles after `update_pulse` rather than 3; at the ~100 Hz
// CoM update rate (one update per >1.25M clocks) the extra 8 ns is invisible, and
// no INTERFACES.md contract pins the PID latency (only the pid_output / pid_status
// register values, which are unchanged).
//
//   Stage 1 (1 cycle after update_pulse): latch error and gains.
//   Stage 2 (2 cycles): multiplies + slice to get p_term, i_increment.
//   Stage 3 (3 cycles): integrator add (+ anti-windup freeze) + output sum.
//   Stage 4 (4 cycles): clamp integrator + saturate output.
module pid_controller (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  enable,
    input  wire                  update_pulse,

    input  wire signed [31:0]    setpoint,
    input  wire signed [31:0]    measured,
    input  wire signed [15:0]    kp,                  // Q4.12
    input  wire signed [15:0]    ki,                  // Q4.12

    // Anti-windup limits on the integrator state and output clamp.
    input  wire signed [31:0]    integ_max,
    input  wire signed [31:0]    integ_min,
    input  wire signed [31:0]    out_max,
    input  wire signed [31:0]    out_min,

    output reg  signed [31:0]    control,
    output reg                   saturated_high,
    output reg                   saturated_low,
    output reg  signed [31:0]    integrator_state    // exposed for diagnostics
);

// -------------------------------------------------------------------------
// Stage 1: capture error and gains at the update edge.
// Adds 1 cycle of latency. Buys ~3 ns by registering after the AXI register.
// -------------------------------------------------------------------------
reg signed [31:0] error_s1;
reg signed [15:0] kp_s1, ki_s1;
reg               valid_s1;

always @(posedge clk) begin
    if (!rst_n || !enable) begin
        error_s1 <= 32'sd0;
        kp_s1    <= 16'sd0;
        ki_s1    <= 16'sd0;
        valid_s1 <= 1'b0;
    end else begin
        valid_s1 <= update_pulse;
        if (update_pulse) begin
            error_s1 <= setpoint - measured;
            kp_s1    <= kp;
            ki_s1    <= ki;
        end
    end
end

// -------------------------------------------------------------------------
// Stage 2: 32×32 multiplies + Q4.12 slice.
// Vivado will infer DSP48E1s with the M-register enabled (the `*_s2` output
// flops are exactly the DSP's output register). Buys ~2-3 ns by absorbing
// the DSP delay into a dedicated stage.
// -------------------------------------------------------------------------
wire signed [31:0] kp_ext_s1     = {{16{kp_s1[15]}}, kp_s1};
wire signed [31:0] ki_ext_s1     = {{16{ki_s1[15]}}, ki_s1};
wire signed [63:0] kp_err_full_s1 = kp_ext_s1 * error_s1;
wire signed [63:0] ki_err_full_s1 = ki_ext_s1 * error_s1;

reg signed [31:0] p_term_s2;
reg signed [31:0] i_increment_s2;
reg               valid_s2;

always @(posedge clk) begin
    if (!rst_n || !enable) begin
        p_term_s2      <= 32'sd0;
        i_increment_s2 <= 32'sd0;
        valid_s2       <= 1'b0;
    end else begin
        valid_s2 <= valid_s1;
        if (valid_s1) begin
            p_term_s2      <= kp_err_full_s1[43:12];
            i_increment_s2 <= ki_err_full_s1[43:12];
        end
    end
end

// -------------------------------------------------------------------------
// Stage 3: the two adds only (no compares on this hop).
//   * the integrator add, with the anti-windup freeze decision folded into
//     the input mux, and
//   * the output sum p_term + OLD integrator_state.
// Splitting these adds away from the clamp/saturate compares (stage 4) is what
// breaks the old ~7.9 ns add+compare+mux chain. integrator_state is NOT written
// here, so the output sum below still reads the pre-update value — identical
// semantics to the pre-split design, just registered one cycle earlier.
// -------------------------------------------------------------------------
reg signed [32:0] proposed_integral_s3;  // integrator + increment, pre-clamp (extra bit so the add never wraps)
reg signed [32:0] raw_output_s3;         // p_term + OLD integrator_state, pre-saturate
reg               valid_s3;

always @(posedge clk) begin
    if (!rst_n || !enable) begin
        proposed_integral_s3 <= 33'sd0;
        raw_output_s3        <= 33'sd0;
        valid_s3             <= 1'b0;
    end else begin
        valid_s3 <= valid_s2;
        if (valid_s2) begin
            // Anti-windup: freeze the integrator if the *previous* output was
            // saturated in the direction the new increment would push it further.
            // (The sat flags are set in stage 4; updates are >1.25M clocks apart,
            // so they always reflect the previous update by the time we read them.)
            if      ((saturated_high && i_increment_s2 > 0) ||
                     (saturated_low  && i_increment_s2 < 0))
                proposed_integral_s3 <= integrator_state;
            else
                proposed_integral_s3 <= integrator_state + i_increment_s2;

            // Output = p_term + OLD integrator_state (the integrator update lands
            // one pulse later in the output path — unchanged from before).
            raw_output_s3 <= p_term_s2 + integrator_state;
        end
    end
end

// -------------------------------------------------------------------------
// Stage 4: the clamp/saturate compares only (no adds on this hop).
//   * clamp the proposed integrator to [integ_min, integ_max], and
//   * saturate the output sum to [out_min, out_max] + set the sat flags.
// integrator_state, control and the saturation flags all update together here,
// one clock later than the pre-split design. Path is compare + mux, no add.
// -------------------------------------------------------------------------
always @(posedge clk) begin
    if (!rst_n || !enable) begin
        integrator_state <= 32'sd0;
        control          <= 32'sd0;
        saturated_high   <= 1'b0;
        saturated_low    <= 1'b0;
    end else if (valid_s3) begin
        // Clamp the integrator state itself.
        if      (proposed_integral_s3 > integ_max)
            integrator_state <= integ_max;
        else if (proposed_integral_s3 < integ_min)
            integrator_state <= integ_min;
        else
            integrator_state <= proposed_integral_s3[31:0];

        // Saturate the output.
        if (raw_output_s3 > out_max) begin
            control        <= out_max;
            saturated_high <= 1'b1;
            saturated_low  <= 1'b0;
        end else if (raw_output_s3 < out_min) begin
            control        <= out_min;
            saturated_high <= 1'b0;
            saturated_low  <= 1'b1;
        end else begin
            control        <= raw_output_s3[31:0];
            saturated_high <= 1'b0;
            saturated_low  <= 1'b0;
        end
    end
end

endmodule
