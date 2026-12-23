//fp_softmax used for softmax and layernorm
module fp8_layernorm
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
    logic signed [3:0][31:0] s1_sq_buff_pre;                      // x*x per lane, comb
    logic signed [17:0]      s1_ins_chunk;                        // c1 = sum of 4 x          (4*2^15 < 2^17)
    logic signed [32:0]      s1_sq_chunk, s1_ins_chunk_pre, s1_sq_chunk_pre;      // c2 = sum of 4 x^2        (4*2^30 = 2^32)
    logic                    s2_valid;


    logic signed [19:0]      s2_ins_sum;       // S1 = sum of 16 x         (16*2^15 = 2^19)
    logic signed [34:0]      s2_sq_sum;        // S2 = sum of 16 x^2       (16*2^30 = 2^34)
    logic [1:0]              s2_iter;        
    logic                    s3_valid;         

    logic signed [36:0] s3_mean;
    logic signed [38:0] s3_var;
    logic s4_valid;

    // ---- S4: V' = V + eps, leading-one split, log2 fraction (comb off s3_var) ----
    logic signed [38:0] var_p;      // V + eps_const
    logic [5:0]         one_pos;    // leading-one position of var_p, 5..38
    logic [45:0]        f_frac;     // (var_p << 7) >> one_pos; low 7 bits are the mantissa
    logic [3:0]         idx, w;     // LUT index (top 3 mantissa bits) and interpolation weight
    logic [15:0]        p;          // log2 fraction, Q0.10



    logic signed [38:0] s5_var_p;      // V + eps_const
    logic [5:0]         s5_one_pos;    // leading-one position of var_p, 5..38
    logic [45:0]        s5_f_frac;     // (var_p << 7) >> one_pos; low 7 bits are the mantissa
    logic [3:0]         s5_idx, s5_w;     // LUT index (top 3 mantissa bits) and interpolation weight
    logic [15:0]        s5_p;          // log2 fraction, Q0.10
    logic [15:0]        s5_f;          // log2 fraction, Q0.7 (p >> 3)
    logic [15:0]        s5_f_7;
    logic               s5_valid;
    logic [15:0]        f, f_7;        // S4 comb: log2 fraction Q0.10 and Q0.7 (f >> 3)
    logic signed [15:0] s5_e;          // rsqrt exponent e = ((22 - one_pos)*128 - f_7) >> 1, Q8.7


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

    always_comb begin
        for(int i = 0; i < 4; i++) begin
            s1_sq_buff_pre[i] = $signed(ins[i]) * $signed(ins[i]);
        end
        s1_sq_chunk_pre =  $signed(s1_sq_buff_pre[0]) + $signed(s1_sq_buff_pre[1]) + $signed(s1_sq_buff_pre[2]) + $signed(s1_sq_buff_pre[3]);
        s1_ins_chunk_pre = $signed(ins[0]) + $signed(ins[1]) + $signed(ins[2]) + $signed(ins[3]);
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            s2_valid <= 0;
            s1_ins_chunk <= 0;
            s1_sq_chunk <= 0;
        end else begin
            if(valid) begin
                s1_ins_chunk <= s1_ins_chunk_pre;
                s1_sq_chunk  <= s1_sq_chunk_pre;
                s2_valid <= valid;
            end else begin
                s2_valid <= 0;
            end
        end
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            s2_ins_sum <= 0;
            s2_sq_sum  <= 0;
            s2_iter <= 0;
        end else begin
            if(s2_valid) begin
                if(s2_iter == 3) begin
                    s3_valid <= 1;
                    s2_ins_sum <= s2_ins_sum + s1_ins_chunk;
                    s2_sq_sum <= s2_sq_sum + s1_sq_chunk;
                end else if(s2_iter == 0) begin 
                    s2_ins_sum <= s1_ins_chunk;
                    s2_sq_sum <=  s1_sq_chunk;
                    s3_valid <= 0;
                end else begin
                    s3_valid <= 0;
                    s2_ins_sum <= s2_ins_sum + s1_ins_chunk;
                    s2_sq_sum <= s2_sq_sum + s1_sq_chunk;
                end
                s2_iter <= s2_iter + 1;
            end else begin
                s3_valid <= 0;
            end
        end
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            s3_mean <= 0;
            s3_var  <= 0;
        end else begin
            if(s3_valid) begin
                s3_mean <= s2_ins_sum >>> 4;
                s3_var  <= (s2_sq_sum << 4)  - (s2_ins_sum * s2_ins_sum);
                s4_valid <= s3_valid;
            end else begin
                s4_valid <= 0;
            end
        end
    end

    always_comb begin
        var_p = s3_var + 42;
        one_pos = 0;
        idx = 0;
        w = 0;
        for(int i = 0; i < 39; i++) begin
            if(var_p[i]) begin
                one_pos = i; //priority encoder for the MSB on
            end
        end
        //It's alright
        f_frac = ((46'(var_p) << 7) >> one_pos); // this is a hardware split
        idx = f_frac[6:4];   // top 3 bits -> which edge pair
        w   = f_frac[3:0];
        f = log2_lut(idx) + ((w * $signed((log2_lut(idx+1)) - $signed(log2_lut(idx)))) >> W_BITS);
        f_7 = f >> 3;
    end
    
    always_ff @(posedge clk, negedge rst_n) begin
        if(!rst_n) begin
            s5_one_pos <= 0;            // leading-one position of var_p, 5..38
            s5_f_7       <= 0;          // log2 fraction, Q0.10
            s5_f       <= 0;
            s5_valid   <= 0;
            s5_e       <= 0;
        end else begin
            if(s4_valid) begin
                s5_e <= ((22 - $signed({1'b0, one_pos})) * 128 - $signed({1'b0, f_7})) >>> 1;
                s5_f <= f;
                s5_f_7 <= f_7;
                s5_valid <= 1;
                s5_one_pos <= one_pos;
            end else begin
                s5_valid <= 0;
            end
        end
    end
    




endmodule