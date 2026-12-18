########################################
# Mega Drive Core Timing Constraints (Vivado)
########################################

# Pack SDRAM output registers into I/O blocks for predictable I/O timing.
set_property -quiet IOB TRUE [get_cells -hier -filter {NAME =~ *u_sdram/SDRAM_A_reg[*]}]
set_property -quiet IOB TRUE [get_cells -hier -filter {NAME =~ *u_sdram/SDRAM_BA_reg[*]}]
set_property -quiet IOB TRUE [get_cells -hier -filter {NAME =~ *u_sdram/SDRAM_DQM_reg[*]}]
set_property -quiet IOB TRUE [get_cells -hier -filter {NAME =~ *u_sdram/SDRAM_n*_reg}]
set_property -quiet IOB TRUE [get_cells -hier -filter {NAME =~ *u_sdram/SDRAM_DQ_OUT_reg[*]}]
set_property -quiet IOB TRUE [get_cells -hier -filter {NAME =~ *u_sdram/SDRAM_DQ_OE_reg*}]

# Forwarded SDRAM clock (107.366 MHz @ 180 deg MMCM + ODDR/OBUF).
create_generated_clock -name sdram_clk_out \
    -source [get_pins -hier *u_sdram_clk_oddr/C] -divide_by 1 \
    [get_ports sdram_clk]

set_output_delay -clock sdram_clk_out -max 2.0 [get_ports {sdram_a[*] sdram_bs[*] sdram_ras_n sdram_cas_n sdram_we_n sdram_ldqm sdram_udqm sdram_dq[*]}]
set_output_delay -clock sdram_clk_out -min -1.3 [get_ports {sdram_a[*] sdram_bs[*] sdram_ras_n sdram_cas_n sdram_we_n sdram_ldqm sdram_udqm sdram_dq[*]}]

set_input_delay -clock sdram_clk_out -max 6.5 [get_ports {sdram_dq[*]}]
set_input_delay -clock sdram_clk_out -min 2.5 [get_ports {sdram_dq[*]}]

# CL=2 read data launched off sdram_clk_out edge (1.5T + ODDR/OBUF) is captured at
# STATE_READY (3.0T, i.e., the second _mmcm_CLKOUT1 rising edge after launch).
set_multicycle_path -setup 2 -from [get_clocks sdram_clk_out] \
    -to [get_cells -hier -filter {NAME =~ *u_sdram/dout*_reg[*]}]
set_multicycle_path -hold 1 -from [get_clocks sdram_clk_out] \
    -to [get_cells -hier -filter {NAME =~ *u_sdram/dout*_reg[*]}]
