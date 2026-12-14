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

    // full 16-entry result buffer; `out` port is only 4 lanes (see note)
    logic signed [15:0] softmax_out [0:15];

    // S11-S13: convert log2-softmax (Q8.7) back to bf16 probabilities
    logic valid_s11;
    logic signed [8:0]  k_s11 [0:15];       // integer part of out, floor
    logic        [3:0]  idx_s11 [0:15];     // LUT index (4 bits so idx+1 can't wrap)
    logic        [3:0]  w_s11 [0:15];       // interpolation weight
    logic signed [15:0] res_s11 [0:15];     // 2^frac, Q1.10
    logic        [6:0]  mant_s11_pre;       // per-lane temporaries inside the comb loop
    logic signed [8:0]  exp_s11_pre;
    logic        [15:0] final_out_pre [0:15];
    logic        [15:0] final_out [0:15];   // bf16 probabilities, one per element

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

    function automatic logic [15:0] clamp (
        input logic signed [17:0] x
    );
        if(x > 17'sd32767) begin
            clamp = 16'sd32767;
        end
        else if(x < 16'sh8000) begin
            clamp = 16'sh8000;
        end
        else begin
            clamp = x[15:0];
        end
    endfunction

    logic [3:0] max_cnt;
    logic softmax_inc, softmax_full, done_log_sum, done_find_max;
    logic in_log_sum, in_compute_max, in_first;
    logic row_done;

    //softmax

    soft_counter max_count_fsm (.clk(clk), .rst_n(rst_n), .en(s6_inc_max_cnt), .clr(softmax_clr), .out(max_count_cnt));



    
    //fsm starts once the softmax row is not full and we are in the compute_state with a valid input

    assign fsm_start = valid;
    assign done_find_max = s7_curr_val_stored == 5'd16;
    assign in_first = s7_curr_val_stored == 4'd0; //first iteration we don't rescale max or sum at all so we check for this

    softmax_fsm fsm(.clk(clk),
                    .rst_n(rst_n),
                    .start(fsm_start),
                    .compute_state(compute_state),
                    .done_find_max(done_find_max),
                    .done_log_sum(out_valid),
                    .first(first),
                    .in_log_sum(in_log_sum),
                    .in_compute_max(in_compute_max),
                    .clr(softmax_clr));
    logic signed [15:0] chunk_max, chunk_max_intermediate_1, chunk_max_intermediate_2, max_eff;

    always_comb begin
        chunk_max_intermediate_1 = (ins[0] > ins[1]) ? ins[0] : ins[1];
        chunk_max_intermediate_2 = (ins[2] > ins[3]) ? ins[2] : ins[3];
        chunk_max = (chunk_max_intermediate_1 > chunk_max_intermediate_2) ? chunk_max_intermediate_1 : chunk_max_intermediate_2;
        max_eff     = softmax_clr ? 16'h8000 : max;
        old_max     = max_eff;
        updated_max = (max_eff > chunk_max) ? max_eff : chunk_max; //update max based on old max
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            max <= 16'h8000;
        end else begin
            if(softmax_clr) begin  max <= (valid && compute_state) ? updated_max : 16'h8000; end
            else if(valid && compute_state) begin max <= updated_max; end
        end
    end

    always_ff @(posedge clk, negedge rst_n) begin //S1 stage;
        if(!rst_n) begin
            for(int i = 0; i < 4;i++) begin
                ins_s2[i] <= 0;
            end
            valid_s2 <= 0;
            updated_max_s2 <= 16'h8000;
            old_max_s2 <= 0;
        end else begin
            for(int i = 0; i < 4; i++) begin
                ins_s2[i] <= ins[i];
            end
            valid_s2 <= valid;
            updated_max_s2 <= updated_max;
            old_max_s2 <= old_max;
        end
    end

     always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            old_max_s3 <= 0;
            max_s3 <= 0;
            valid_s3 <= 0;
            updated_max_s3 <= 0;
            old_max_s3_p <= 0;
            for(int i = 0; i < 4; i++) begin
                sub_result_s3[i] <= 0;
                ins_s3[i] <= 0;
            end
        end else begin
          
                for(int i = 0; i < 4; i++) begin
                    sub_result_s3[i] <= clamp(18'(ins_s2[i]) - 18'(updated_max_s2));
                    ins_s3[i] <= ins_s2[i];
                end
            
            valid_s3 <= valid_s2;
            updated_max_s3 <= updated_max_s2;
            old_max_s3_p <= old_max_s2;
        end
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            old_max_s4 <= 0;
            max_s4 <= 0;
            valid_s4 <= 0;
            updated_max_s4 <= 0;
            old_max_s4_p <= 0;
            for(int i = 0; i < 4; i++) begin
                idx_s4[i] <= 0;
                w_s4[i] <= 0;
                k_s4[i] <= 0;
                ins_s4[i] <= 0;
            end
        end else begin
                for(int i = 0; i < 4; i++) begin
                        idx_s4[i] <= sub_result_s3[i][6:4];
                        w_s4[i]   <= sub_result_s3[i][3:0];
                        k_s4[i]   <= $signed(sub_result_s3[i][15:7]);
                        ins_s4[i] <= ins_s3[i];
                 
                    valid_s4 <= valid_s3;
                    updated_max_s4 <= updated_max_s3;
                    old_max_s4_p <= old_max_s3_p;
                end
        end
    end


    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            sum_s5 <= 0;
            valid_s5 <= 0;
            s5_updated_max <= 0;
            s5_old_max <= 0;
            for(int i = 0; i < 4; i++) begin
                ins_s5[i] <= 0;
                results_s5[i] <= 0;
                result_s5[i] <= 0;
                s5_k[i] <= 0;
            end
        end else begin
                sum_s5 <= sum_s4;
                for(int i = 0; i < 4; i++) begin
                    result_s5[i] <= exp2_lut(idx_s4[i]) + ((w_s4[i]* $signed((exp2_lut(idx_s4[i]+1)) - $signed(exp2_lut(idx_s4[i])))) >> W_BITS); //maybe need to be a genvar
                    s5_k[i] <= k_s4[i];
                    ins_s5[i] <= ins_s4[i];
                end
                valid_s5 <= valid_s4;
                s5_updated_max <= updated_max_s4;
                s5_old_max <= old_max_s4_p;
        
        end
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            sum_s6 <= 0;
            valid_s6 <= 0;
            s6_updated_max <= 0;
            s6_old_max <= 0;
            for(int i = 0; i < 4; i++) begin
                shifted_value_s6[i] <= 0;
                ins_s6[i] <= 0;
            end
        end else begin
            
                for(int i = 0; i < 4; i++) begin
                    ins_s6[i] <= ins_s5[i];
                    shifted_value_s6[i] <= result_s5[i] >>> (-s5_k[i]);
                end
                sum_s6 <= sum_s5;
                valid_s6 <= valid_s5;
                s6_updated_max <= s5_updated_max;
                s6_old_max <= s5_old_max;
        
        end
    end

    always_comb begin
        sum_1 = shifted_value_s6[0] + shifted_value_s6[1];
        sum_0 = shifted_value_s6[2] + shifted_value_s6[3];
        prelog_sum = sum_0 + sum_1;
        sub_s7 = s6_old_max - s6_updated_max;

        s7_k = $signed(sub_s7[15:7]);
        s7_idx = sub_s7[6:4];
        s7_w = sub_s7[3:0];
        s7_res = exp2_lut(s7_idx) + ((s7_w * $signed((exp2_lut(s7_idx+1)) - $signed(exp2_lut(s7_idx)))) >> W_BITS);
        shifted_value_s7 = s7_res >>> (-s7_k);
        int_sum_s7 = $signed((sum_s7 * shifted_value_s7)) >>> 10;
        sum_s7_pre = $signed((prelog_sum)) + int_sum_s7;
        row_done = s7_curr_val_stored == 5'd16;
    end

    
    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            sum_s7 <= 0;
            s7_inc_max_cnt <= 0;
            s7_curr_val_stored <= 0;
            s7_updated_max <= 0;
            s7_valid <= 0;
            for(int i = 0; i < 4; i++) ins_s7[i] <= 0;
        end else begin
            if(softmax_clr) begin
                 s7_curr_val_stored <= 0; 
                 sum_s7 <= 0;
            end else begin
                if(in_valid) sum_s7 <= sum_s7_pre;

                if(in_valid) begin
                    s7_inc_max_cnt <= 1; // increase the counter for how many interations this needs to go through
                end else begin
                    s7_inc_max_cnt <= 0; //other wise we don't care
                end
                if(in_valid) begin
                    for(int i = 0; i < 4; i++) begin
                        s7_stored_values[s7_curr_val_stored + i] <= ins_s6[i];
                    end
                end
                s7_updated_max <= s6_updated_max; 
                if(in_valid && s7_curr_val_stored != 5'd16) s7_curr_val_stored <= s7_curr_val_stored + 5'd4;
            end
            if(in_valid && s7_curr_val_stored == 5'd12) begin 
                s7_valid <= 1;
            end else begin
                s7_valid <= 0;
            end
        end
    end

    

    assign s6_inc_max_cnt = s7_inc_max_cnt;

    //make sure to loop back with sum

    //always_ff block heres
    //all after loop and then this happens once

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            //for(int j = 0; j < 16; j++) s8_stored_values[j] <= 0;
            s8_sum <= 0;
            s8_updated_max <= 0;
            s8_valid <= 0;
        end else begin
            if(s7_valid) begin
                // for(int i = 0; i < 16; i++) begin
                //     s8_stored_values[i] <= s7_stored_values[i];
                // end
                s8_sum <= sum_s7;
                s8_updated_max <= s7_updated_max;  
            end
            s8_valid <= s7_valid;
        end
    end
   
    always_comb begin
        one_pos = 0;
        f = 0;
        idx = 0;
        w = 0;
        for(int i = 0; i < MAX_WIDTH; i++) begin
            if(s8_sum[i]) begin
                one_pos = i; //priority encoder for the MSB on
            end
        end
        //It's alright
        f_frac = ((24'(s8_sum) << 7) >> one_pos); // this is a hardware split
        idx = f_frac[6:4];   // top 3 bits -> which edge pair
        w   = f_frac[3:0];
    end
    

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            idx_s9 <= 0;
            w_s9 <= 0;
            one_pos_s9 <= 0;
            updated_max_s9 <= 0;
            //for(int j = 0; j < 16; j++) stored_values_s9[j] <= 0;
            valid_s9 <= 0;
        end else begin
            if(s8_valid) begin
                idx_s9 <= idx;
                w_s9 <= w;
                one_pos_s9 <= one_pos;
                updated_max_s9 <= s8_updated_max;
                //stored_values_s9 <= s8_stored_values;   
            end
            valid_s9 <= s8_valid;
        end
    end

    //pipeline stage here
    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            result_s10 <= 0;
            one_pos_s10 <= 0;
            updated_max_s10 <= 0;
            //for(int j = 0; j < 16; j++) stored_values_s10[j] <= 0;
            valid_s10 <= 0;
        end else begin
            if(valid_s9) begin
                result_s10 <= log2_lut(idx_s9) + (w_s9*($signed(log2_lut(idx_s9+1)) - $signed(log2_lut(idx_s9))) >> W_BITS);
                one_pos_s10 <= one_pos_s9;
                updated_max_s10 <= updated_max_s9;
                //stored_values_s10 <= stored_values_s9;
            end
            valid_s10 <= valid_s9;
        end
    end
    logic signed [15:0] frac_q7;
    assign frac_q7 = $signed({1'b0, result_s10[9:3]});
    //we subtract by 10 to get the real exponenet from the fixed point format then we want to shift by 7 to get the correct fractional bits
    //we want to drop 3 bits go from 0.10 to 0.7
    //then add bad to max to get the log and max so we get the final max value we want from the log + max
    assign log_and_max = clamp(18'($signed(((one_pos_s10 - 16'sd10) << 7))) + 18'(frac_q7) + 18'(updated_max_s10));

    always_comb begin
        for(int i = 0; i < 16; i++)  begin
            softmax_out[i] = clamp(18'(s7_stored_values[i]) - 18'(log_and_max));
            k_s11[i] = softmax_out[i][15:7];
            idx_s11[i] = softmax_out[i][6:4];
            w_s11[i] = softmax_out[i][3:0];
            res_s11[i] = exp2_lut(idx_s11[i]) + ((w_s11[i] * $signed((exp2_lut(idx_s11[i]+1)) - $signed(exp2_lut(idx_s11[i])))) >> W_BITS);
            mant_s11_pre = res_s11[i][9:3];
            exp_s11_pre = k_s11[i] + 8'sd127;
            if(exp_s11_pre <= 0) begin
                final_out_pre[i] = 0;
            end else begin
                final_out_pre[i] = {1'b0, exp_s11_pre[7:0], mant_s11_pre};
            end
        end
    end

    // always_ff @(posedge clk, negedge rst_n) begin
    //     if(!rst_n) begin
    //         for(int i = 0; i < 16; i++) begin
    //             k_s11[i] <= 0;
    //             idx_s11[i] <= 0;
    //             w_s11[i] <= 0;
    //         end
    //         valid_s12 <= 0;
    //     end else begin
    //         if(valid_s11) begin
    //             for(int i = 0; i < 16; i++)  begin
    //                 k_s11[i] <= softmax_out[i][15:7];
    //                 idx_s11[i] <= softmax_out[i][6:4];
    //                 w_s11[i] <= softmax_out[i][3:0];
    //             end
    //         end
    //         valid_s12 <= valid_s11;
    //     end
    // end

    // always_ff @(posedge clk, negedge rst_n) begin
    //     if(!rst_n) begin
    //         for(int i = 0; i < 16; i++) begin
    //            res_s12[i] <= 0; 
    //            k_s12[i] <= 0;
    //         end
    //         valid_s13 <= 0;
    //     end else begin
    //         if(valid_s12) begin
    //             for(int i = 0; i < 16; i++) begin
    //                 k_s12[i] <= k_s11[i];
    //                 res_s12[i] <= exp2_lut(idx_s11[i]) + ((w_s11[i] * $signed((exp2_lut(idx_s11[i]+1)) - $signed(exp2_lut(idx_s11[i])))) >> W_BITS);
    //             end
    //         end
    //         valid_s13 <= valid_s12;
    //     end
    // end

    // always_comb begin
    //     for(int i = 0; i < 16; i++) begin
    //         mant_s13_pre = res_s12[i][9:3];
    //         exp_s13_pre = k_s12[i] + 8'sd127;
    //         if(exp_s13_pre <= 0) begin
    //             final_out_pre[i] = 0;
    //         end else begin
    //             final_out_pre[i] = {1'b0, exp_s13_pre[7:0], mant_s13_pre};
    //         end
    //     end
    // end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            for(int i = 0; i < 16; i++) begin
                final_out[i] <= 0;
            end
            out_valid <= 0;
        end else begin
            if(valid_s10) begin
                for(int i = 0; i < 16; i++) begin
                    final_out[i] <= final_out_pre[i];
                end
            end
            out_valid <= valid_s10;
        end
    end

    always_comb begin
        for(int i = 0; i < 16; i++) begin
            out[i] = final_out[i];
        end
    end


endmodule

module softmax_fsm(
    input logic clk,
    input logic rst_n,
    input logic start,
    input logic compute_state,
    input logic done_find_max,
    input logic done_log_sum,
    output logic first,
    output logic in_log_sum,
    output logic in_compute_max,
    output logic clr);

    typedef enum logic [5:0] {IDLE, FIRST, FIND_MAX, LOG_SUM, DONE} state_t;
    state_t current_state, next_state;

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            current_state <= IDLE;
        end else begin
            current_state <=  next_state;
        end
    end

    always_comb begin
        next_state = current_state;
        first = 0;
        in_compute_max = 0;
        in_log_sum = 0;
        clr = 0;
        case(current_state)
            IDLE: begin
                if(start) begin
                    next_state = FIND_MAX;
                end else begin
                    next_state = IDLE;
                end
            end
            FIND_MAX : begin
                if(done_find_max) begin
                    next_state = LOG_SUM;
                end else begin
                    next_state = FIND_MAX;
                    in_compute_max = 1;
                end
            end
            LOG_SUM : begin
                if(done_log_sum) begin
                    next_state = DONE;
                end else begin
                    in_log_sum = 1;
                    next_state = LOG_SUM;
                end
            end
            DONE: begin
                clr = 1;
                next_state = IDLE;
            end
        endcase
    end
endmodule


module soft_counter
(input logic clk,
 input logic rst_n,
 input logic en,
 input logic clr,
 output logic [4:0] out);

 always_ff @(posedge clk, negedge rst_n) begin
    if(!rst_n)begin
        out <= '0;
    end else begin
        if(clr)begin
            out <= '0;
        end else if (en) begin
            out <= out + 8'd4;
        end
    end
 end
endmodule