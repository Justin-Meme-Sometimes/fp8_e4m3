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
        
    




endmodule