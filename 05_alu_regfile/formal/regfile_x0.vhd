-- regfile_x0: formal wrapper for regfile (run with: make, in this folder)
--
-- Every port of this wrapper is a free input to the solver: it may drive
-- ANY address, data and write enable in every cycle. The register array
-- has no reset, so it also starts with ANY contents.
--
-- Property: x0 reads 0 on both ports, in every cycle, no matter what was
-- written before (including writes to x0 itself).
--
-- It looks obvious from the RTL (address 0 is muxed to zero), and it is:
-- the point is that it stays true after later changes, for example if the
-- read mux is removed to save LUTs and x0 is handled by "never write it".
-- That version would fail here, because the array starts with junk.

library ieee;
use ieee.std_logic_1164.all;

entity regfile_x0 is
    port (
        clk      : in std_logic;
        rs1_addr : in std_logic_vector(4 downto 0);
        rs2_addr : in std_logic_vector(4 downto 0);
        wr_en    : in std_logic;
        wr_addr  : in std_logic_vector(4 downto 0);
        wr_data  : in std_logic_vector(31 downto 0)
    );
end entity;

architecture formal of regfile_x0 is
    signal rs1_data : std_logic_vector(31 downto 0);
    signal rs2_data : std_logic_vector(31 downto 0);
begin
    dut : entity work.regfile
        port map (
            clk      => clk,
            rs1_addr => rs1_addr, rs1_data => rs1_data,
            rs2_addr => rs2_addr, rs2_data => rs2_data,
            wr_en    => wr_en, wr_addr => wr_addr, wr_data => wr_data);

    default clock is rising_edge(clk);

    x0_rs1 : assert always (rs1_addr = "00000" -> rs1_data = x"00000000");
    x0_rs2 : assert always (rs2_addr = "00000" -> rs2_data = x"00000000");

    -- Make sure the interesting case is reachable: a non-zero write to x0,
    -- followed by a read of x0.
    x0_write_then_read : cover {wr_en = '1' and wr_addr = "00000" and wr_data /= x"00000000";
                                rs1_addr = "00000"};
end architecture;
