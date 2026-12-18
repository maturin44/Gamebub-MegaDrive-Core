// Mega Drive Stereo Audio Bridge (YM2612/YM3438 FM + SN76489 PSG -> AudioV0)
//
// Accumulates the 6 multiplexed FM operator slots using fm_clk1/fm_sel23
// (matching MegaDrive_MiSTer audio_cond.sv), mixes with the SN76489 PSG,
// and applies an optional lightweight integer 1st-order low-pass filter
// (~5 kHz cutoff at 53.68 MHz) with zero DSP/VHDL dependencies.
`default_nettype none

module md_audio_bridge (
    input  wire               clk,
    input  wire               reset,
    input  wire               mute,
    input  wire               fm_mode,     // 0 = YM2612 (MD1 ladder DAC), 1 = YM3438 (MD2 linear)
    input  wire               lpf_enable,  // 1 = warm 1st-order LPF, 0 = unfiltered

    input  wire               fm_clk1,
    input  wire               fm_sel23,
    input  wire        [8:0]  MOL,
    input  wire        [8:0]  MOR,
    input  wire        [9:0]  MOL_2612,
    input  wire        [9:0]  MOR_2612,
    input  wire        [15:0] PSG,

    output reg  signed [15:0] audio_l,
    output reg  signed [15:0] audio_r
);
    // 1. Accumulate 6 FM slots per output sample (identical math to MegaDrive_MiSTer audio_cond.sv)
    reg signed [15:0] md_fm_l, md_fm_r;
    reg signed [13:0] out_l, out_r;
    reg signed [13:0] mol3_s, mor3_s, mol2_s, mor2_s;
    reg signed [13:0] fm_l, fm_r;
    reg               clk_d1, clk_d2, clk_d3, sel23_d1, sel23_d2;
    reg               fm_sample_pulse;

    wire signed [13:0] mol2_ext = {{4{MOL_2612[9]}}, MOL_2612};
    wire signed [13:0] mor2_ext = {{4{MOR_2612[9]}}, MOR_2612};

    always @(posedge clk) begin
        if (reset) begin
            out_l           <= 14'sd0;
            out_r           <= 14'sd0;
            md_fm_l         <= 16'sd0;
            md_fm_r         <= 16'sd0;
            mol3_s          <= 14'sd0;
            mor3_s          <= 14'sd0;
            mol2_s          <= 14'sd0;
            mor2_s          <= 14'sd0;
            fm_l            <= 14'sd0;
            fm_r            <= 14'sd0;
            clk_d1          <= 1'b0;
            clk_d2          <= 1'b0;
            clk_d3          <= 1'b0;
            sel23_d1        <= 1'b0;
            sel23_d2        <= 1'b0;
            fm_sample_pulse <= 1'b0;
        end else begin
            mol3_s <= $signed({{6{~MOL[8]}}, MOL[7:0]});
            mor3_s <= $signed({{6{~MOR[8]}}, MOR[7:0]});
            mol2_s <= mol2_ext + mol2_ext + mol2_ext;
            mor2_s <= mor2_ext + mor2_ext + mor2_ext;
            fm_l   <= fm_mode ? mol3_s : mol2_s;
            fm_r   <= fm_mode ? mor3_s : mor2_s;

            clk_d1   <= fm_clk1;
            clk_d2   <= clk_d1;
            clk_d3   <= clk_d2;
            sel23_d1 <= fm_sel23;
            sel23_d2 <= sel23_d1;

            fm_sample_pulse <= 1'b0;
            if (clk_d3 & ~clk_d2) begin
                if (sel23_d2) begin
                    md_fm_l         <= {out_l + fm_l, 2'b00};
                    md_fm_r         <= {out_r + fm_r, 2'b00};
                    out_l           <= 14'sd0;
                    out_r           <= 14'sd0;
                    fm_sample_pulse <= 1'b1;
                end else begin
                    out_l <= out_l + fm_l;
                    out_r <= out_r + fm_r;
                end
            end
        end
    end

    // 2. Mix FM + PSG (register PSG in clk_sys to decouple clk_md -> clk_sys timing;
    //    PSG is unsigned 0..0x3FFF; center & scale cleanly with headroom)
    reg [15:0] psg_r;
    always @(posedge clk) begin
        if (reset) psg_r <= 16'd0;
        else       psg_r <= PSG;
    end
    wire signed [16:0] psg_s    = $signed({1'b0, psg_r}) + $signed({2'b00, psg_r[15:1]});
    wire signed [17:0] mix_l_18 = $signed({{2{md_fm_l[15]}}, md_fm_l}) + $signed({psg_s[16], psg_s});
    wire signed [17:0] mix_r_18 = $signed({{2{md_fm_r[15]}}, md_fm_r}) + $signed({psg_s[16], psg_s});

    // Saturate mixed signal to signed 16-bit with +6 dB gain (matching audio_cond.sv)
    wire signed [18:0] gain_l_19 = {mix_l_18, 1'b0};
    wire signed [18:0] gain_r_19 = {mix_r_18, 1'b0};

    function automatic signed [15:0] sat16(input signed [18:0] x);
        begin
            if (x > 19'sd32767)       sat16 = 16'sd32767;
            else if (x < -19'sd32768) sat16 = -16'sd32768;
            else                      sat16 = x[15:0];
        end
    endfunction

    wire signed [15:0] mix_l = sat16(gain_l_19);
    wire signed [15:0] mix_r = sat16(gain_r_19);

    // 3. Optional 1st-order low-pass filter updated at the FM sample rate (~53.2 kHz):
    //    y[n] = y[n-1] + (x[n] - y[n-1]) / 2  -> fc ≈ 5.9 kHz (warm Model 1 response)
    reg signed [19:0] filt_l, filt_r;
    wire signed [19:0] in_l_q4 = {mix_l, 4'b0000};
    wire signed [19:0] in_r_q4 = {mix_r, 4'b0000};

    always @(posedge clk) begin
        if (reset || mute) begin
            filt_l  <= 20'sd0;
            filt_r  <= 20'sd0;
            audio_l <= 16'sd0;
            audio_r <= 16'sd0;
        end else begin
            if (fm_sample_pulse) begin
                filt_l <= filt_l + ((in_l_q4 - filt_l) >>> 1);
                filt_r <= filt_r + ((in_r_q4 - filt_r) >>> 1);
            end
            audio_l <= lpf_enable ? filt_l[19:4] : mix_l;
            audio_r <= lpf_enable ? filt_r[19:4] : mix_r;
        end
    end
endmodule

`default_nettype wire
