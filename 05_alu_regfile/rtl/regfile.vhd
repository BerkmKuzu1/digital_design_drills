-- regfile: RV32I integer register file, 32 x 32 bit (see ../spec.md)
--
--   2 read ports  (rs1, rs2): combinational. Data follows the address
--                             with no clock.
--   1 write port  (wr_*)    : written on the rising edge when wr_en = '1'.
--
-- x0 is hard-wired to zero: reading address 0 always gives 0, and writes to
-- address 0 are thrown away.
--
-- Read during write: if a register is read in the same cycle it is being
-- written, the read port shows the OLD value. The new value appears right
-- after the rising edge. There is no write-to-read bypass. Why: in a
-- single-cycle core a bypass would make a combinational loop
-- (rs1_data -> ALU -> wr_data -> rs1_data for "addi x1, x1, 1"). A pipeline
-- that needs the new value forwards it itself. Details in the spec.
--
-- No reset: RISC-V does not define the registers' value after reset (only
-- x0, which is wired to 0), and with no reset the array can map to FPGA LUT
-- RAM. A register that was never written reads as 'U' in simulation, which
-- makes "software read a register before writing it" easy to spot.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity regfile is
    port (
        clk      : in  std_logic;

        -- read port 1 (rs1)
        rs1_addr : in  std_logic_vector(4 downto 0);
        rs1_data : out std_logic_vector(31 downto 0);

        -- read port 2 (rs2)
        rs2_addr : in  std_logic_vector(4 downto 0);
        rs2_data : out std_logic_vector(31 downto 0);

        -- write port (rd)
        wr_en    : in  std_logic;
        wr_addr  : in  std_logic_vector(4 downto 0);
        wr_data  : in  std_logic_vector(31 downto 0)
    );
end entity;

architecture rtl of regfile is
    type regs_t is array (0 to 31) of std_logic_vector(31 downto 0);
    signal regs : regs_t;  -- no initial value on purpose: see the header

    constant X0 : std_logic_vector(4 downto 0) := "00000";
begin
    -- Write port. Writes to x0 are ignored, so regs(0) is never written.
    -- (It is never read either: the read ports below return 0 for x0.)
    write_port : process (clk)
    begin
        if rising_edge(clk) then
            if wr_en = '1' and wr_addr /= X0 then
                regs(to_integer(unsigned(wr_addr))) <= wr_data;
            end if;
        end if;
    end process;

    -- Read ports: plain array lookups, no clock. Address 0 returns zero
    -- without looking at the array, so x0 is 0 even if regs(0) holds junk.
    rs1_data <= (others => '0') when rs1_addr = X0 else regs(to_integer(unsigned(rs1_addr)));
    rs2_data <= (others => '0') when rs2_addr = X0 else regs(to_integer(unsigned(rs2_addr)));
end architecture;
