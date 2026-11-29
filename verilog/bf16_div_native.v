// Native BF16 divider, using 8-bit significands instead of FP32 arithmetic.
// Operand normalization is followed by a bounded 24/8 integer quotient and
// exact remainder-based guard/sticky rounding in all four rounding modes.
// This is a research RTL prototype; validate flags against SoftFloat before
// claiming full IEEE-754 exception behavior.

module bf16_div_comb (
    input wire [15:0] opa,
    input wire [15:0] opb,
    input wire [1:0] rmode,
    output reg [15:0] result,
    output reg invalid,
    output reg div_by_zero,
    output reg inexact,
    output reg overflow,
    output reg underflow
);
    wire sign = opa[15] ^ opb[15];
    wire [7:0] expa = opa[14:7];
    wire [7:0] expb = opb[14:7];
    wire [6:0] fra = opa[6:0];
    wire [6:0] frb = opb[6:0];
    wire a_nan = (&expa) && (|fra);
    wire b_nan = (&expb) && (|frb);
    wire a_inf = (&expa) && !(|fra);
    wire b_inf = (&expb) && !(|frb);
    wire a_zero = !(|opa[14:0]);
    wire b_zero = !(|opb[14:0]);

    reg [7:0] sig_a, sig_b, norm_a, norm_b;
    reg [3:0] highest_a, highest_b;
    reg [23:0] numerator;
    reg [15:0] quotient;
    reg [7:0] remainder;
    reg signed [11:0] ea, eb, unbiased_exp, shift;
    reg signed [11:0] encoded_exp;
    reg [15:0] truncated;
    reg [8:0] rounded;
    reg guard_bit, sticky_bit, round_up;
    reg tiny_before_round, beyond_max;
    integer i;

    always @* begin
        result = 16'h0000;
        invalid = 0;
        div_by_zero = 0;
        inexact = 0;
        overflow = 0;
        underflow = 0;
        sig_a = {expa != 0, fra};
        sig_b = {expb != 0, frb};
        norm_a = 0;
        norm_b = 0;
        highest_a = 0;
        highest_b = 0;
        numerator = 0;
        quotient = 0;
        remainder = 0;
        ea = (expa == 0) ? -12'sd126 : $signed({4'b0, expa}) - 12'sd127;
        eb = (expb == 0) ? -12'sd126 : $signed({4'b0, expb}) - 12'sd127;
        unbiased_exp = 0;
        encoded_exp = 0;
        shift = 0;
        truncated = 0;
        rounded = 0;
        guard_bit = 0;
        sticky_bit = 0;
        round_up = 0;
        tiny_before_round = 0;
        beyond_max = 0;

        if (a_nan || b_nan) begin
            result = 16'h7fc0;
            invalid = (a_nan && !fra[6]) || (b_nan && !frb[6]);
        end else if ((a_zero && b_zero) || (a_inf && b_inf)) begin
            result = 16'h7fc0;
            invalid = 1;
        end else if (a_inf || b_zero) begin
            result = {sign, 8'hff, 7'h00};
            div_by_zero = b_zero && !a_inf;
        end else if (a_zero || b_inf) begin
            result = {sign, 15'b0};
        end else begin
            for (i = 0; i < 8; i = i + 1) begin
                if (sig_a[i]) highest_a = i;
                if (sig_b[i]) highest_b = i;
            end
            norm_a = sig_a << (7 - highest_a);
            norm_b = sig_b << (7 - highest_b);
            // normalized significand ratio is [1, 2). Determine its true
            // exponent, including the case where norm_a < norm_b.
            unbiased_exp = ea - eb + $signed({8'b0, highest_a}) -
                           $signed({8'b0, highest_b});
            if (norm_a < norm_b)
                unbiased_exp = unbiased_exp - 12'sd1;

            // 16-bit fixed-point quotient with its most significant set bit
            // at bit 15. The remainder preserves all bits beyond bit zero.
            numerator = {16'b0, norm_a} << ((norm_a < norm_b) ? 16 : 15);
            quotient = numerator / norm_b;
            remainder = numerator % norm_b;
            tiny_before_round = unbiased_exp < -12'sd126;
            shift = tiny_before_round ? (8 - 12'sd126 - unbiased_exp) : 12'sd8;
            encoded_exp = unbiased_exp + 12'sd127;
            truncated = quotient >> shift;
            if (shift > 0 && shift <= 16)
                guard_bit = quotient[shift - 1];
            sticky_bit = (remainder != 0);
            for (i = 0; i < 16; i = i + 1)
                if (i < shift - 1 && quotient[i]) sticky_bit = 1;

            inexact = guard_bit || sticky_bit;
            case (rmode)
                2'd0: round_up = guard_bit && (sticky_bit || truncated[0]);
                2'd1: round_up = 0;
                2'd2: round_up = !sign && inexact;
                2'd3: round_up = sign && inexact;
            endcase
            rounded = {1'b0, truncated[7:0]} + round_up;
            beyond_max = (unbiased_exp > 12'sd127) ||
                         (unbiased_exp == 12'sd127 &&
                          truncated[7:0] == 8'hff && inexact);

            if (tiny_before_round) begin
                if (rounded[7])
                    result = {sign, 8'h01, 7'h00};
                else
                    result = {sign, 8'h00, rounded[6:0]};
                underflow = inexact && (result[14:7] == 0);
            end else begin
                if (rounded[8]) begin
                    encoded_exp = encoded_exp + 12'sd1;
                    rounded = rounded >> 1;
                end
                if (encoded_exp >= 12'sd255) begin
                    if (rmode == 2'd0 ||
                        (rmode == 2'd2 && !sign) ||
                        (rmode == 2'd3 && sign))
                        result = {sign, 8'hff, 7'h00};
                    else
                        result = {sign, 8'hfe, 7'h7f};
                end else begin
                    result = {sign, encoded_exp[7:0], rounded[6:0]};
                end
                if (beyond_max || encoded_exp >= 12'sd255) begin
                    overflow = 1;
                    inexact = 1;
                end
            end
        end
    end
endmodule

// Four rising edges, one transaction per clock. The combinational reference
// above is retained for simulation only and is not instantiated here.
module bf16_div_pipeline (
    input wire clk,
    input wire [15:0] opa,
    input wire [15:0] opb,
    input wire [1:0] rmode,
    output reg [15:0] result,
    output reg invalid,
    output reg div_by_zero,
    output reg inexact,
    output reg overflow,
    output reg underflow
);
    // Stage 1: classify, normalize, and consume the leading quotient bit.
    wire [7:0] expa = opa[14:7], expb = opb[14:7];
    wire [6:0] fra = opa[6:0], frb = opb[6:0];
    wire sign = opa[15] ^ opb[15];
    wire a_nan = (&expa) && (|fra), b_nan = (&expb) && (|frb);
    wire a_inf = (&expa) && !(|fra), b_inf = (&expb) && !(|frb);
    wire a_zero = !(|opa[14:0]), b_zero = !(|opb[14:0]);
    wire [7:0] sig_a = {expa != 0, fra};
    wire [7:0] sig_b = {expb != 0, frb};
    function [3:0] highest_bit;
        input [7:0] sig;
        integer j;
        begin
            highest_bit = 0;
            for (j = 0; j < 8; j = j + 1)
                if (sig[j]) highest_bit = j;
        end
    endfunction
    wire [3:0] ha = highest_bit(sig_a), hb = highest_bit(sig_b);
    wire [7:0] na = sig_a << (4'd7 - ha);
    wire [7:0] nb = sig_b << (4'd7 - hb);
    wire less = na < nb;
    wire [8:0] adjusted_a = less ? {na, 1'b0} : {1'b0, na};
    wire [8:0] initial_rem = adjusted_a - {1'b0, nb};
    wire signed [11:0] ea = (expa == 0) ? -12'sd126 : $signed({4'b0, expa}) - 12'sd127;
    wire signed [11:0] eb = (expb == 0) ? -12'sd126 : $signed({4'b0, expb}) - 12'sd127;
    wire signed [11:0] exp1 = ea - eb + $signed({8'b0, ha}) -
                             $signed({8'b0, hb}) - (less ? 12'sd1 : 12'sd0);

    // Special cases follow the reference module's priority and flag semantics.
    reg special, special_invalid, special_divzero;
    reg [15:0] special_result;
    always @* begin
        special = 1;
        special_invalid = 0;
        special_divzero = 0;
        special_result = 0;
        if (a_nan || b_nan) begin
            special_result = 16'h7fc0;
            special_invalid = (a_nan && !fra[6]) || (b_nan && !frb[6]);
        end else if ((a_zero && b_zero) || (a_inf && b_inf)) begin
            special_result = 16'h7fc0;
            special_invalid = 1;
        end else if (a_inf || b_zero) begin
            special_result = {sign, 8'hff, 7'h00};
            special_divzero = b_zero && !a_inf;
        end else if (a_zero || b_inf) begin
            special_result = {sign, 15'b0};
        end else begin
            special = 0;
        end
    end

    // Carry sign, rounding mode and special-case metadata with each input.
    // Metadata: {special, invalid, divzero, special_result, sign, rmode}.
    reg [21:0] meta1, meta2, meta3;
    reg signed [11:0] e1, e2, e3;
    reg [7:0] d1, d2, rem1, rem2, rem3;
    reg [7:0] q2;
    reg [15:0] q3;

    // One restoring step: double the remainder, compare and conditionally
    // subtract the divisor. For finite nonzero operands, remainder < divisor.
    // Eight steps are unrolled in stage 2; seven in stage 3.
    function [15:0] divide8;
        input [7:0] rem_in, divisor;
        reg [7:0] rem_work, bits;
        reg [8:0] doubled;
        integer j;
        begin
            rem_work = rem_in;
            bits = 0;
            for (j = 7; j >= 0; j = j - 1) begin
                doubled = {rem_work, 1'b0};
                if (doubled >= {1'b0, divisor}) begin
                    rem_work = doubled - {1'b0, divisor};
                    bits[j] = 1;
                end else begin
                    rem_work = doubled[7:0];
                end
            end
            divide8 = {bits, rem_work};
        end
    endfunction

    function [14:0] divide7;
        input [7:0] rem_in, divisor;
        reg [7:0] rem_work;
        reg [6:0] bits;
        reg [8:0] doubled;
        integer j;
        begin
            rem_work = rem_in;
            bits = 0;
            for (j = 6; j >= 0; j = j - 1) begin
                doubled = {rem_work, 1'b0};
                if (doubled >= {1'b0, divisor}) begin
                    rem_work = doubled - {1'b0, divisor};
                    bits[j] = 1;
                end else begin
                    rem_work = doubled[7:0];
                end
            end
            divide7 = {bits, rem_work};
        end
    endfunction

    wire [15:0] partial8 = divide8(rem1, d1);
    wire [14:0] partial7 = divide7(rem2, d2);
    always @(posedge clk) begin
        meta1 <= {special, special_invalid, special_divzero, special_result, sign, rmode};
        e1 <= exp1;
        // Safe dummy values for special cases, whose arithmetic is bypassed.
        d1 <= special ? 8'h80 : nb;
        rem1 <= special ? 8'h00 : initial_rem[7:0];

        meta2 <= meta1;
        e2 <= e1;
        d2 <= d1;
        {q2, rem2} <= partial8;

        meta3 <= meta2;
        e3 <= e2;
        q3 <= {1'b1, q2, partial7[14:8]};
        rem3 <= partial7[7:0];
    end

    // Stage 4: round and pack exactly as in the original reference divider.
    wire special3 = meta3[21];
    wire sign3 = meta3[2];
    wire [1:0] mode3 = meta3[1:0];
    reg [15:0] result_next;
    reg invalid_next, divzero_next, inexact_next, overflow_next, underflow_next;
    reg signed [11:0] shift, encoded_exp;
    reg [15:0] truncated;
    reg [8:0] rounded;
    reg guard_bit, sticky_bit, round_up, tiny_before_round, beyond_max;
    integer i;
    always @* begin
        result_next = 0;
        invalid_next = 0;
        divzero_next = 0;
        inexact_next = 0;
        overflow_next = 0;
        underflow_next = 0;
        shift = 0;
        encoded_exp = 0;
        truncated = 0;
        rounded = 0;
        guard_bit = 0;
        sticky_bit = 0;
        round_up = 0;
        tiny_before_round = 0;
        beyond_max = 0;
        if (special3) begin
            result_next = meta3[18:3];
            invalid_next = meta3[20];
            divzero_next = meta3[19];
        end else begin
            tiny_before_round = e3 < -12'sd126;
            shift = tiny_before_round ? (12'sd8 - 12'sd126 - e3) : 12'sd8;
            encoded_exp = e3 + 12'sd127;
            truncated = q3 >> shift;
            if (shift > 0 && shift <= 16)
                guard_bit = q3[shift - 1];
            sticky_bit = (rem3 != 0);
            for (i = 0; i < 16; i = i + 1)
                if (i < shift - 1 && q3[i]) sticky_bit = 1;
            inexact_next = guard_bit || sticky_bit;
            case (mode3)
                2'd0: round_up = guard_bit && (sticky_bit || truncated[0]);
                2'd1: round_up = 0;
                2'd2: round_up = !sign3 && inexact_next;
                2'd3: round_up = sign3 && inexact_next;
            endcase
            rounded = {1'b0, truncated[7:0]} + round_up;
            beyond_max = (e3 > 12'sd127) ||
                         (e3 == 12'sd127 && truncated[7:0] == 8'hff && inexact_next);
            if (tiny_before_round) begin
                if (rounded[7]) result_next = {sign3, 8'h01, 7'h00};
                else result_next = {sign3, 8'h00, rounded[6:0]};
                underflow_next = inexact_next && (result_next[14:7] == 0);
            end else begin
                if (rounded[8]) begin
                    encoded_exp = encoded_exp + 12'sd1;
                    rounded = rounded >> 1;
                end
                if (encoded_exp >= 12'sd255) begin
                    if (mode3 == 2'd0 || (mode3 == 2'd2 && !sign3) ||
                        (mode3 == 2'd3 && sign3))
                        result_next = {sign3, 8'hff, 7'h00};
                    else result_next = {sign3, 8'hfe, 7'h7f};
                end else begin
                    result_next = {sign3, encoded_exp[7:0], rounded[6:0]};
                end
                if (beyond_max || encoded_exp >= 12'sd255) begin
                    overflow_next = 1;
                    inexact_next = 1;
                end
            end
        end
    end
    always @(posedge clk) begin
        {invalid, div_by_zero, inexact, overflow, underflow, result} <=
            {invalid_next, divzero_next, inexact_next, overflow_next, underflow_next, result_next};
    end
endmodule
