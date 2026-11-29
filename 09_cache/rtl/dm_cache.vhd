-- dm_cache: direct-mapped, write-through, no-write-allocate cache (see ../spec.md)
--
-- Idea in one sentence: every address maps to exactly ONE line of the cache
-- (chosen by the index bits); the line remembers which part of memory it
-- holds (the tag), and a valid bit says whether it holds anything at all.
--
-- Address split (32-bit byte address), e.g. G_LINES = 16, G_WORDS_PER_LINE = 4:
--
--    31                    8 7     4 3    2 1    0
--   +-----------------------+-------+------+------+
--   |          tag          | index |offset| byte |
--   +-----------------------+-------+------+------+
--          24 bits           4 bits  2 bits 2 bits (always 00)
--
-- Policy:
--   read hit   : answer from the cache, same cycle, no memory access
--   read miss  : fetch the whole line from memory (one word per transaction),
--                then look up again (now a hit) and answer
--   write      : ALWAYS goes to memory (write-through)
--                hit  -> also update the cached word (else the cache would be stale)
--                miss -> do NOT load the line (no-write-allocate)
--
-- Because memory is always up to date, a line is never "dirty": replacing a
-- line is free, we just overwrite it.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dm_cache is
    generic (
        G_LINES          : positive := 16;  -- number of lines, power of 2, >= 2
        G_WORDS_PER_LINE : positive := 4    -- 32-bit words per line, power of 2, >= 2
    );
    port (
        clk : in std_logic;
        rst : in std_logic;  -- active high, synchronous

        -- CPU side. The CPU raises cpu_req and holds ALL cpu_* inputs stable
        -- until it sees cpu_done = '1'. The request finishes at that rising edge.
        cpu_req   : in  std_logic;
        cpu_we    : in  std_logic;                      -- '1' = write, '0' = read
        cpu_addr  : in  std_logic_vector(31 downto 0);  -- byte address; bits 1..0 are ignored
        cpu_wdata : in  std_logic_vector(31 downto 0);
        cpu_be    : in  std_logic_vector(3 downto 0);   -- byte enables for writes (bit i = byte i)
        cpu_done  : out std_logic;                      -- '1' = request finishes at the next edge
        cpu_rdata : out std_logic_vector(31 downto 0);  -- read data, valid while cpu_done = '1' on a read

        -- Clear all valid bits (e.g. for FENCE.I). Use only while cpu_req = '0'.
        flush : in std_logic;

        -- Memory side, same handshake as the CPU side: the cache holds mem_req and
        -- the other mem_* outputs stable until mem_ack = '1'. One word per transaction.
        mem_req   : out std_logic;
        mem_we    : out std_logic;
        mem_addr  : out std_logic_vector(31 downto 0);  -- always word aligned
        mem_wdata : out std_logic_vector(31 downto 0);
        mem_be    : out std_logic_vector(3 downto 0);
        mem_ack   : in  std_logic;
        mem_rdata : in  std_logic_vector(31 downto 0);  -- valid while mem_ack = '1' on a read

        -- Performance counters (count requests, wrap around at 2**32)
        hit_count  : out std_logic_vector(31 downto 0);
        miss_count : out std_logic_vector(31 downto 0)
    );
end entity;

architecture rtl of dm_cache is
    -- Number of bits needed to count 0 .. n-1 (n is a power of 2, checked below).
    function log2(n : positive) return natural is
        variable r : natural := 0;
    begin
        while 2**r < n loop
            r := r + 1;
        end loop;
        return r;
    end function;

    constant OFFSET_W : natural := log2(G_WORDS_PER_LINE);  -- word-in-line bits
    constant INDEX_W  : natural := log2(G_LINES);           -- line number bits
    constant TAG_W    : natural := 32 - INDEX_W - OFFSET_W - 2;

    -- lowest bit of each address field
    constant OFFSET_LO : natural := 2;
    constant INDEX_LO  : natural := OFFSET_LO + OFFSET_W;
    constant TAG_LO    : natural := INDEX_LO + INDEX_W;

    -- The three arrays of the cache.
    --   valid: one bit per line. Must be reset (see the reset branch below).
    --   tags : one tag per line.        No reset needed: ignored while valid = '0'.
    --   data : all words of all lines.  No reset needed: ignored while valid = '0'.
    -- data is one flat array (word number = index & offset), like a real RAM.
    type tag_array_t  is array (0 to G_LINES-1) of std_logic_vector(TAG_W-1 downto 0);
    type data_array_t is array (0 to G_LINES*G_WORDS_PER_LINE-1) of std_logic_vector(31 downto 0);

    signal valid : std_logic_vector(0 to G_LINES-1) := (others => '0');
    signal tags  : tag_array_t;
    signal data  : data_array_t;

    -- LOOKUP: idle, and compare the tag of any request that comes in
    -- REFILL: read miss, fetching the line word by word
    -- WRITE : waiting for memory to accept the write
    type state_t is (S_LOOKUP, S_REFILL, S_WRITE);
    signal state : state_t := S_LOOKUP;

    signal refill_cnt   : unsigned(OFFSET_W-1 downto 0) := (others => '0');  -- word being fetched
    signal after_refill : std_logic := '0';  -- next lookup is the retry after a refill (don't count it)
    signal hits, misses : unsigned(31 downto 0) := (others => '0');

    -- the fields of the current CPU address
    signal cpu_tag    : std_logic_vector(TAG_W-1 downto 0);
    signal cpu_index  : unsigned(INDEX_W-1 downto 0);
    signal cpu_offset : unsigned(OFFSET_W-1 downto 0);
    signal line_nr    : natural range 0 to G_LINES-1;                     -- which line
    signal word_nr    : natural range 0 to G_LINES*G_WORDS_PER_LINE-1;    -- which word of data
    signal hit        : std_logic;
begin
    assert 2**INDEX_W = G_LINES and G_LINES >= 2
        report "dm_cache: G_LINES must be a power of 2 and at least 2"
        severity failure;
    assert 2**OFFSET_W = G_WORDS_PER_LINE and G_WORDS_PER_LINE >= 2
        report "dm_cache: G_WORDS_PER_LINE must be a power of 2 and at least 2"
        severity failure;

    ---------------------------------------------------------------------------
    -- LOOKUP (combinational): split the address, read the line, compare the tag
    ---------------------------------------------------------------------------
    cpu_tag    <= cpu_addr(31 downto TAG_LO);
    cpu_index  <= unsigned(cpu_addr(TAG_LO-1 downto INDEX_LO));
    cpu_offset <= unsigned(cpu_addr(INDEX_LO-1 downto OFFSET_LO));
    line_nr    <= to_integer(cpu_index);
    word_nr    <= to_integer(cpu_index & cpu_offset);

    -- A hit needs BOTH: the line holds something, and it is the right part of memory.
    hit <= '1' when valid(line_nr) = '1' and tags(line_nr) = cpu_tag else '0';

    -- Read data comes straight out of the data array (asynchronous read).
    -- It is only meaningful while cpu_done = '1' on a read.
    cpu_rdata <= data(word_nr);

    -- Finished:
    --   read : in LOOKUP on a hit (also the retry right after a refill)
    --   write: when memory accepts the write (write-through: we wait for it)
    cpu_done <= '1' when state = S_LOOKUP and cpu_req = '1' and cpu_we = '0' and hit = '1' else
                '1' when state = S_WRITE and mem_ack = '1' else
                '0';

    ---------------------------------------------------------------------------
    -- MEMORY SIDE (combinational from the state)
    ---------------------------------------------------------------------------
    mem_req <= '1' when state = S_REFILL or state = S_WRITE else '0';
    mem_we  <= '1' when state = S_WRITE else '0';

    -- REFILL: word refill_cnt of the missing line.  WRITE: the CPU's word.
    mem_addr <= cpu_addr(31 downto INDEX_LO) & std_logic_vector(refill_cnt) & "00" when state = S_REFILL else
                cpu_addr(31 downto 2) & "00";
    mem_wdata <= cpu_wdata;
    mem_be    <= cpu_be when state = S_WRITE else "1111";

    ---------------------------------------------------------------------------
    -- FSM, array writes and counters
    ---------------------------------------------------------------------------
    fsm : process (clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                -- Only the valid bits need a reset: with all lines invalid, the
                -- (random) contents of tags and data are never used.
                valid        <= (others => '0');
                state        <= S_LOOKUP;
                refill_cnt   <= (others => '0');
                after_refill <= '0';
                hits         <= (others => '0');
                misses       <= (others => '0');
            else
                case state is
                    when S_LOOKUP =>
                        if cpu_req = '1' then
                            -- Count each request once, not again on the retry after a refill.
                            if after_refill = '0' then
                                if hit = '1' then
                                    hits <= hits + 1;
                                else
                                    misses <= misses + 1;
                                end if;
                            end if;
                            after_refill <= '0';

                            if cpu_we = '1' then
                                -- Write hit: update the cached copy too, only the enabled bytes.
                                -- Write miss: leave the cache alone (no-write-allocate).
                                if hit = '1' then
                                    for b in 0 to 3 loop
                                        if cpu_be(b) = '1' then
                                            data(word_nr)(8*b+7 downto 8*b) <= cpu_wdata(8*b+7 downto 8*b);
                                        end if;
                                    end loop;
                                end if;
                                state <= S_WRITE;  -- every write goes to memory
                            elsif hit = '0' then
                                -- Read miss. Mark the line invalid first, so a half-filled
                                -- line can never hit. The old contents need no saving:
                                -- with write-through, memory already has them.
                                valid(line_nr) <= '0';
                                tags(line_nr)  <= cpu_tag;
                                refill_cnt     <= (others => '0');
                                state          <= S_REFILL;
                            end if;
                            -- Read hit: cpu_done = '1' right now, stay in LOOKUP.
                        end if;

                    when S_REFILL =>
                        if mem_ack = '1' then
                            data(to_integer(cpu_index & refill_cnt)) <= mem_rdata;
                            refill_cnt <= refill_cnt + 1;
                            if refill_cnt = G_WORDS_PER_LINE-1 then
                                -- Whole line is in: make it valid and look up again.
                                -- The retry hits and answers the CPU.
                                valid(line_nr) <= '1';
                                after_refill   <= '1';
                                state          <= S_LOOKUP;
                            end if;
                        end if;

                    when S_WRITE =>
                        if mem_ack = '1' then  -- cpu_done = '1' right now
                            state <= S_LOOKUP;
                        end if;
                end case;

                -- Flush wins over any valid bit set above in the same cycle.
                if flush = '1' then
                    valid <= (others => '0');
                end if;
            end if;
        end if;
    end process;

    hit_count  <= std_logic_vector(hits);
    miss_count <= std_logic_vector(misses);
end architecture;
