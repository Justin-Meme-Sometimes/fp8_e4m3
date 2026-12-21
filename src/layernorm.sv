//fp_softmax used for softmax and layernorm
module fp8_softmax 
    #(parameter MAX_WIDTH = 16)
    (
    input logic clk,
    input logic rst_n,
    input logic signed [3:0][15:0] ins,
    input logic signed [15:0] con,
    input logic compute_state,
    input logic clr,
    input logic valid,
    output logic signed[15:0][15:0] out,
    output logic out_valid);

    localparam int W_BITS = 4;

    logic signed [15:0] max;
    logic signed [3:0][15:0] ins_s2;
    logic signed [3:0][15:0] ins_s3_sub;
    logic signed [15:0] sub_val;
    logic signed [15:0] sum_0, sum_1, prelog_sum;

    logic [15:0] sum;

    logic signed [15:0] updated_max, old_max;

    logic signed [15:0] updated_max_s2, old_max_s2;
    logic signed [15:0] updated_max_s3, old_max_s3_p;
    logic signed [15:0] updated_max_s4, old_max_s4_p;
    logic signed [15:0] s5_updated_max, s5_old_max;
    logic signed [15:0] s6_updated_max, s6_old_max;

    logic signed [3:0][15:0] sub_result_s3;
    logic signed [15:0] old_max_s3, max_s3, sum_s3;
    logic signed [15:0] old_max_s4, max_s4;
    logic signed [3:0][3:0] idx_s4;
    logic signed [3:0][3:0] w_s4;
    logic signed [3:0][15:0] k_s4;
    logic signed [3:0][15:0] ins_s5;
    logic signed [3:0][15:0] results_s5, result_s5;
    logic signed [3:0][15:0] shifted_value_s5;
    logic signed [3:0][15:0] s5_k;
    logic signed [15:0] sum_s4, sum_s5, sum_s6, sum_s7, sum_s7_pre;
    logic signed [3:0][15:0] ins_s6;
    logic signed [3:0][15:0] shifted_value_s6;
    logic signed [3:0][15:0] ins_s7;
    logic signed [31:0] shifted_value_s7;

    logic signed [3:0][15:0] ins_s3, ins_s4;

    logic valid_s2, valid_s3, valid_s4, valid_s5, valid_s6;
    logic in_valid;
    assign in_valid = valid_s6;

    logic [4:0] s7_curr_val_stored;
    logic s7_inc_max_cnt;
    logic signed [15:0] s7_stored_values [0:15];

    logic s6_inc_max_cnt;
    logic [4:0] max_count_cnt;

    // S7 valid/max pipe signals
    logic signed [15:0] s7_updated_max;
    logic s7_valid;

    // S8
    //logic signed [15:0] s8_stored_values [0:15];
    logic signed [15:0] s8_sum;
    logic signed [15:0] s8_updated_max;
    logic s8_valid;

    // log2 split (combinational)
    logic signed [15:0] one_pos, f, f_frac;
    logic [3:0]  idx, w;

    // S9
    logic signed [3:0]  idx_s9, w_s9;
    logic signed [15:0] one_pos_s9, updated_max_s9;
    //logic signed [15:0] stored_values_s9 [0:15];
    logic valid_s9;

    // S10
    logic signed [31:0] result_s10, one_pos_s10, updated_max_s10;
    //logic signed [15:0] stored_values_s10 [0:15];
    logic valid_s10;

    logic signed [15:0] log_result, log_and_max;

    logic signed [15:0] sub_s7, s7_res, rescale_factor_s7;
    logic signed [31:0] product;
    logic signed [8:0] s7_k;
    logic signed [20:0] int_sum_s7;
    logic [3:0] s7_idx;
    logic [3:0] s7_w;
    logic done_computing, fsm_start, first, softmax_computing, softmax_clr;


    function automatic logic [10:0] log2_lut(
        input logic [3:0] addr
    );
        case (addr)
            4'd0: log2_lut = 11'h000;  // f=1.000  log2=0.000000
            4'd1: log2_lut = 11'h0AE;  // f=1.125  log2=0.169925
            4'd2: log2_lut = 11'h14A;  // f=1.250  log2=0.321928
            4'd3: log2_lut = 11'h1D6;  // f=1.375  log2=0.459432
            4'd4: log2_lut = 11'h257;  // f=1.500  log2=0.584963
            4'd5: log2_lut = 11'h2CD;  // f=1.625  log2=0.700440
            4'd6: log2_lut = 11'h33B;  // f=1.750  log2=0.807355
            4'd7: log2_lut = 11'h3A1;  // f=1.875  log2=0.906891
            4'd8: log2_lut = 11'h400;  // f=2.000  log2=1.000000
        endcase
    endfunction

    function automatic logic [12:0] exp2_lut(
        input logic [3:0] addr
    );
        case (addr)
            4'd0: exp2_lut = 13'h400;  // f=1.000  log2=0.000000
            4'd1: exp2_lut = 13'h45D;  // f=1.125  log2=0.169925
            4'd2: exp2_lut = 13'h4C2;  // f=1.250  log2=0.321928
            4'd3: exp2_lut = 13'h530;  // f=1.375  log2=0.459432
            4'd4: exp2_lut = 13'h5A8;  // f=1.500  log2=0.584963
            4'd5: exp2_lut = 13'h62B;  // f=1.625  log2=0.700440
            4'd6: exp2_lut = 13'h6BA;  // f=1.750  log2=0.807355
            4'd7: exp2_lut = 13'h756;  // f=1.875  log2=0.906891
            4'd8: exp2_lut = 13'h800;  // f=2.000  log2=1.000000
        endcase
    endfunction




endmodule