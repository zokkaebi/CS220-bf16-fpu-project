`timescale 1ns / 1ps

// Streaming, bit-exact comparison against the unchanged combinational
// reference. Checks the result AND all five native divider status outputs.
// This establishes equivalence to the old divider, not full IEEE compliance.
module test_divider_equivalence;
    reg clk = 0;
    always #5 clk = ~clk;
    reg [15:0] opa = 0, opb = 0;
    reg [1:0] rmode = 0;
    wire [15:0] result, ref_result;
    wire invalid, div_by_zero, inexact, overflow, underflow;
    wire ref_invalid, ref_divzero, ref_inexact, ref_overflow, ref_underflow;
    bf16_div_pipeline dut (
        .clk(clk), .opa(opa), .opb(opb), .rmode(rmode), .result(result),
        .invalid(invalid), .div_by_zero(div_by_zero), .inexact(inexact),
        .overflow(overflow), .underflow(underflow)
    );
    bf16_div_comb ref_div (
        .opa(opa), .opb(opb), .rmode(rmode), .result(ref_result),
        .invalid(ref_invalid), .div_by_zero(ref_divzero), .inexact(ref_inexact),
        .overflow(ref_overflow), .underflow(ref_underflow)
    );
    wire [20:0] actual = {invalid, div_by_zero, inexact, overflow, underflow, result};
    wire [20:0] reference = {ref_invalid, ref_divzero, ref_inexact,
                             ref_overflow, ref_underflow, ref_result};
    reg [20:0] expected [0:3];
    reg [33:0] inputs [0:3];
    reg [3:0] valid = 0;
    reg [15:0] corners [0:17];
    reg [15:0] ra, rb;
    reg [1:0] rm;
    integer sent = 0, checked = 0, failures = 0;
    integer i, j, m, k, seed = 22;

    task send;
        input [15:0] a, b;
        input [1:0] mode;
        input active;
        integer n;
        begin
            @(negedge clk);
            opa = a; opb = b; rmode = mode;
            @(posedge clk);
            for (n = 3; n > 0; n = n - 1) begin
                expected[n] = expected[n-1];
                inputs[n] = inputs[n-1];
            end
            expected[0] = reference;
            inputs[0] = {a, b, mode};
            valid = {valid[2:0], active};
            if (active) sent = sent + 1;
            #1;
            if (valid[3]) begin
                checked = checked + 1;
                if (actual !== expected[3]) begin
                    failures = failures + 1;
                    if (failures <= 20)
                        $display("DIV_EQ mismatch a=%h b=%h rm=%d expected=%h actual=%h",
                                 inputs[3][33:18], inputs[3][17:2], inputs[3][1:0], expected[3], actual);
                end
            end
        end
    endtask

    initial begin
        corners[0]=16'h0000; corners[1]=16'h8000;
        corners[2]=16'h0001; corners[3]=16'h8001;
        corners[4]=16'h007f; corners[5]=16'h0080;
        corners[6]=16'h8080; corners[7]=16'h3f80;
        corners[8]=16'hbf80; corners[9]=16'h3fc0;
        corners[10]=16'h4000; corners[11]=16'h7f7f;
        corners[12]=16'hff7f; corners[13]=16'h7f80;
        corners[14]=16'hff80; corners[15]=16'h7fc0;
        corners[16]=16'h7f81; corners[17]=16'hff81;
        // All normalized significand pairs, all four rounding modes.
        for (m=0; m<4; m=m+1)
            for (i=0; i<128; i=i+1)
                for (j=0; j<128; j=j+1)
                    send(16'h3f80+i, 16'h3f80+j, m[1:0], 1'b1);
        // Special values and boundary exponents in all combinations.
        for (m=0; m<4; m=m+1)
            for (i=0; i<18; i=i+1)
                for (j=0; j<18; j=j+1)
                    send(corners[i], corners[j], m[1:0], 1'b1);
        // Random full-width operands with changing modes, one per cycle.
        for (k=0; k<20000; k=k+1) begin
            ra=$random(seed); rb=$random(seed); rm=$random(seed);
            send(ra, rb, rm, 1'b1);
        end
        repeat (3) send(16'h3f80, 16'h3f80, 2'b00, 1'b0);
        $display("DIVIDER EQUIVALENCE: sent=%0d checked=%0d failures=%0d", sent, checked, failures);
        if (checked != sent || failures != 0) $fatal(1, "DIVIDER_EQUIVALENCE_FAILED");
        $display("DIVIDER_EQUIVALENCE_PASSED");
        $finish;
    end
endmodule
