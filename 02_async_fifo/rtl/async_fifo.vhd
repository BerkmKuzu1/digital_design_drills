-- async_fifo: dual-clock FIFO (see ../spec.md)
--
-- Idea in one sentence: the data sits in a RAM, and only the read/write
-- POINTERS cross between the clocks, Gray-coded, through sync_2ff.
--
-- Pointers are G_ADDR_W+1 bits wide:
--   lower G_ADDR_W bits = RAM address
--   top bit             = "lap" bit, flips every time the pointer wraps around
--
--   empty: read pointer == write pointer                 (same slot, same lap)
--   full : write pointer == read pointer, other lap      (same slot, one lap ahead)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity async_fifo is
    generic (
        G_DATA_W      : positive := 8;  -- bits per word
        G_ADDR_W      : positive := 4;  -- depth = 2**G_ADDR_W words
        G_SYNC_STAGES : positive := 2   -- FFs per pointer bit when crossing
    );
    port (
        -- write side (everything here is in the wr_clk domain)
        wr_clk  : in  std_logic;
        wr_rst  : in  std_logic;        -- active high, synchronous
        wr_en   : in  std_logic;
        wr_data : in  std_logic_vector(G_DATA_W-1 downto 0);
        full    : out std_logic;

        -- read side (everything here is in the rd_clk domain)
        rd_clk  : in  std_logic;
        rd_rst  : in  std_logic;        -- active high, synchronous
        rd_en   : in  std_logic;
        rd_data : out std_logic_vector(G_DATA_W-1 downto 0);  -- valid when empty = '0'
        empty   : out std_logic
    );
end entity;

architecture rtl of async_fifo is
    constant DEPTH : positive := 2**G_ADDR_W;

    subtype ptr_t is unsigned(G_ADDR_W downto 0);  -- one bit wider than the address

    type mem_t is array (0 to DEPTH-1) of std_logic_vector(G_DATA_W-1 downto 0);
    signal mem : mem_t;

    -- Binary -> Gray: each bit XOR the bit above it.
    -- Counting up in Gray code changes exactly ONE bit per step.
    function to_gray(b : ptr_t) return ptr_t is
    begin
        return b xor shift_right(b, 1);
    end function;

    -- write side
    signal wbin       : ptr_t := (others => '0');  -- write pointer, binary (for the RAM address)
    signal wgray      : ptr_t := (others => '0');  -- write pointer, Gray (crosses to rd_clk)
    signal rgray_wclk : ptr_t;                     -- read pointer as seen in the wr_clk domain
    signal full_i     : std_logic := '0';

    -- read side
    signal rbin       : ptr_t := (others => '0');
    signal rgray      : ptr_t := (others => '0');
    signal wgray_rclk : ptr_t;                     -- write pointer as seen in the rd_clk domain
    signal empty_i    : std_logic := '1';
begin
    assert G_ADDR_W >= 2
        report "async_fifo: G_ADDR_W must be at least 2"
        severity failure;

    ---------------------------------------------------------------------------
    -- WRITE SIDE (wr_clk)
    ---------------------------------------------------------------------------
    write_side : process (wr_clk)
        variable wbin_next  : ptr_t;
        variable wgray_next : ptr_t;
    begin
        if rising_edge(wr_clk) then
            if wr_rst = '1' then
                wbin   <= (others => '0');
                wgray  <= (others => '0');
                full_i <= '0';
            else
                -- 1. Write the word and advance the pointer (only if not full).
                wbin_next := wbin;
                if wr_en = '1' and full_i = '0' then
                    mem(to_integer(wbin(G_ADDR_W-1 downto 0))) <= wr_data;
                    wbin_next := wbin + 1;
                end if;
                wgray_next := to_gray(wbin_next);

                wbin  <= wbin_next;
                wgray <= wgray_next;

                -- 2. Full = write pointer is exactly one lap ahead of the read pointer.
                --    In Gray code that means: the top TWO bits are inverted,
                --    all the other bits are equal. (Cummings, section 5.2)
                --    We compare with the NEXT write pointer so full goes high
                --    on the same edge as the write that fills the FIFO.
                if wgray_next = (not rgray_wclk(G_ADDR_W downto G_ADDR_W-1))
                                & rgray_wclk(G_ADDR_W-2 downto 0) then
                    full_i <= '1';
                else
                    full_i <= '0';
                end if;
            end if;
        end if;
    end process;

    full <= full_i;

    ---------------------------------------------------------------------------
    -- READ SIDE (rd_clk)
    ---------------------------------------------------------------------------
    read_side : process (rd_clk)
        variable rbin_next  : ptr_t;
        variable rgray_next : ptr_t;
    begin
        if rising_edge(rd_clk) then
            if rd_rst = '1' then
                rbin    <= (others => '0');
                rgray   <= (others => '0');
                empty_i <= '1';
            else
                -- 1. Pop the word and advance the pointer (only if not empty).
                rbin_next := rbin;
                if rd_en = '1' and empty_i = '0' then
                    rbin_next := rbin + 1;
                end if;
                rgray_next := to_gray(rbin_next);

                rbin  <= rbin_next;
                rgray <= rgray_next;

                -- 2. Empty = read pointer caught up with the write pointer.
                if rgray_next = wgray_rclk then
                    empty_i <= '1';
                else
                    empty_i <= '0';
                end if;
            end if;
        end if;
    end process;

    empty <= empty_i;

    -- First-word fall-through: rd_data always shows the oldest word.
    -- (Combinational RAM read -> distributed RAM on an FPGA.)
    rd_data <= mem(to_integer(rbin(G_ADDR_W-1 downto 0)));

    ---------------------------------------------------------------------------
    -- POINTER CROSSINGS: one sync_2ff per Gray bit, in each direction.
    -- Safe ONLY because the pointers are Gray (one bit changes at a time)
    -- and come straight from registers (no glitches).
    ---------------------------------------------------------------------------
    g_sync : for i in 0 to G_ADDR_W generate
        sync_w2r : entity work.sync_2ff
            generic map (G_STAGES => G_SYNC_STAGES)
            port map (clk_dst => rd_clk, d_async => wgray(i), q => wgray_rclk(i));

        sync_r2w : entity work.sync_2ff
            generic map (G_STAGES => G_SYNC_STAGES)
            port map (clk_dst => wr_clk, d_async => rgray(i), q => rgray_wclk(i));
    end generate;
end architecture;
