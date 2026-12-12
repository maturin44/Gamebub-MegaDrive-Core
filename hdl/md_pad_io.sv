// Sega Mega Drive / Genesis 3-button and 6-button Controller Port State Machine
// Clean SV-2012 implementation of the Genesis TH-polling protocol (based on
// MegaDrive_MiSTer rtl/pad_io.sv) clocked at clk_sys (~53.683 MHz).
`default_nettype none

module md_pad_io (
    input  wire       clk,
    input  wire       reset,
    input  wire       mode_6btn, // 1 = 6-button pad, 0 = 3-button pad

    // Active-high buttons: {z, y, x, mode, start, c, b, a, up, down, left, right}
    input  wire [11:0] buttons,

    // Mega Drive controller port signals (PA / PB on md_board)
    // port_dir: 1 = input to MD (pad drives), 0 = output from MD
    input  wire [6:0] port_in,
    input  wire [6:0] port_dir,
    output wire [6:0] port_out
);
    wire p_right = buttons[0];
    wire p_left  = buttons[1];
    wire p_down  = buttons[2];
    wire p_up    = buttons[3];
    wire p_a     = buttons[4];
    wire p_b     = buttons[5];
    wire p_c     = buttons[6];
    wire p_start = buttons[7];
    wire p_mode  = buttons[8];
    wire p_x     = buttons[9];
    wire p_y     = buttons[10];
    wire p_z     = buttons[11];

    reg        th;
    reg        th_d;
    reg [1:0]  jcnt;
    reg [19:0] jtmr;
    reg [10:0] fltmr;
    reg [5:0]  pdata;

    // 6-button timeout: ~1.5 ms at 53.683 MHz (~81,200 cycles = 11600 * 7)
    // TH float pull-up timer: ~27 us at 53.683 MHz (~1,470 cycles = 210 * 7)
    localparam [19:0] SIX_BTN_TIMEOUT = 20'd81200;
    localparam [10:0] TH_FLOAT_TIME   = 11'd1470;

    always @(posedge clk) begin
        if (reset) begin
            th    <= 1'b1;
            th_d  <= 1'b1;
            jcnt  <= 2'd3;
            jtmr  <= 20'd0;
            fltmr <= 11'd0;
            pdata <= 6'h3F;
        end else begin
            if (!(&fltmr)) fltmr <= fltmr + 11'd1;
            if (!port_dir[6]) begin
                th    <= port_in[6];
                fltmr <= 11'd0;
            end else if (fltmr == TH_FLOAT_TIME) begin
                th <= 1'b1;
            end

            th_d <= th;
            if ((jtmr > SIX_BTN_TIMEOUT) || !mode_6btn)
                jcnt <= 2'd0;
            if (!th_d && th)
                jcnt <= jcnt + 2'd1;

            if (!(&jtmr)) jtmr <= jtmr + 20'd1;
            if (th_d && !th) jtmr <= 20'd0;

            case ({jcnt, th})
                3'b100:  pdata <= {~p_start, ~p_a,   1'b0,    1'b0,   1'b0,    1'b0  }; // 6-btn ID low
                3'b110:  pdata <= {~p_start, ~p_a,   1'b1,    1'b1,   1'b1,    1'b1  }; // 6-btn ID high
                3'b111:  pdata <= {~p_c,     ~p_b, ~p_mode,  ~p_x,   ~p_y,    ~p_z   }; // Extra buttons
                3'b001,
                3'b011,
                3'b101:  pdata <= {~p_c,     ~p_b, ~p_right, ~p_left, ~p_down, ~p_up }; // Standard TH=1
                default: pdata <= {~p_start, ~p_a,   1'b0,    1'b0,  ~p_down, ~p_up  }; // Standard TH=0
            endcase
        end
    end

    assign port_out = (~port_dir & port_in) | (port_dir & {1'b1, pdata});
endmodule

`default_nettype wire
