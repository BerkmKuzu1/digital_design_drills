-- sync_fifo: single-clock FIFO (see ../spec.md)
--
-- Idea in one sentence: a small RAM with a write pointer and a read pointer,
-- plus a counter that says how many words are stored.
--
-- With one clock there is nothing to synchronize, so we do not need Gray
-- pointers or a lap bit like async_fifo: the counter tells us directly
--   count = 0      -> empty
--   count = DEPTH  -> full
-- (count is G_ADDR_W+1 bits wide so it can hold the value DEPTH.)
--
-- Simultaneous read + write:
--   full : only the read happens. The write is ignored, because "accept a
--          write" looks only at our own registered full flag, never at rd_en.
--          (Safe and simple: no combinational path from rd_en to the write.)
--   empty: only the write happens. rd_data is not valid yet, so there is
--          nothing to read; the new word shows up on rd_data one cycle later.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sync_fifo is
    generic (
        G_DATA_W : positive := 8;  -- bits per word
        G_ADDR_W : positive := 4   -- depth = 2**G_ADDR_W words
    );
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;   -- active high, synchronous

        -- write side
        wr_en   : in  std_logic;   -- write wr_data on this edge (ignored while full = '1')
        wr_data : in  std_logic_vector(G_DATA_W-1 downto 0);
        full    : out std_logic;

        -- read side
        rd_en   : in  std_logic;   -- pop the word on rd_data (ignored while empty = '1')
        rd_data : out std_logic_vector(G_DATA_W-1 downto 0);  -- oldest word, valid when empty = '0'
        empty   : out std_logic;

        count   : out std_logic_vector(G_ADDR_W downto 0)     -- number of stored words
    );
end entity;

architecture rtl of sync_fifo is
    constant DEPTH : positive := 2**G_ADDR_W;

    type mem_t is array (0 to DEPTH-1) of std_logic_vector(G_DATA_W-1 downto 0);
    signal mem : mem_t;

    -- The pointers are exactly G_ADDR_W bits, so "+ 1" wraps from DEPTH-1
    -- back to 0 by itself.
    signal wr_ptr  : unsigned(G_ADDR_W-1 downto 0) := (others => '0');
    signal rd_ptr  : unsigned(G_ADDR_W-1 downto 0) := (others => '0');
    signal count_i : unsigned(G_ADDR_W downto 0)   := (others => '0');
    signal full_i  : std_logic := '0';
    signal empty_i : std_logic := '1';
begin
    process (clk)
        variable do_write   : boolean;  -- a word really goes in on this edge
        variable do_read    : boolean;  -- a word really comes out on this edge
        variable count_next : unsigned(G_ADDR_W downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                wr_ptr  <= (others => '0');
                rd_ptr  <= (others => '0');
                count_i <= (others => '0');
                full_i  <= '0';
                empty_i <= '1';
            else
                -- 1. Which requests are allowed? Each side only looks at its
                --    own flag: writes need "not full", reads need "not empty".
                do_write := wr_en = '1' and full_i = '0';
                do_read  := rd_en = '1' and empty_i = '0';

                -- 2. Move the data and the pointers.
                if do_write then
                    mem(to_integer(wr_ptr)) <= wr_data;
                    wr_ptr <= wr_ptr + 1;
                end if;
                if do_read then
                    rd_ptr <= rd_ptr + 1;
                end if;

                -- 3. Update the counter. Read AND write in the same cycle:
                --    one word in, one word out, the count stays the same.
                count_next := count_i;
                if do_write and not do_read then
                    count_next := count_i + 1;
                elsif do_read and not do_write then
                    count_next := count_i - 1;
                end if;
                count_i <= count_next;

                -- 4. The flags come from the NEXT count, so they are registers
                --    and still change on the same edge as the write/read that
                --    fills or drains the FIFO.
                full_i  <= '1' when count_next = DEPTH else '0';
                empty_i <= '1' when count_next = 0     else '0';
            end if;
        end if;
    end process;

    full  <= full_i;
    empty <= empty_i;
    count <= std_logic_vector(count_i);

    -- First-word fall-through: rd_data always shows the oldest word.
    -- (Combinational RAM read -> distributed RAM on an FPGA, like async_fifo.)
    rd_data <= mem(to_integer(rd_ptr));
end architecture;
