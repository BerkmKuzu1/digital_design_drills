-- skid_buffer: valid/ready pipeline stage with registered s_ready (see ../spec.md)
--
-- Why it exists: in a long valid/ready pipeline, a plain register stage has
--     s_ready = m_ready or not m_valid
-- so the ready signal runs combinationally from the LAST stage back to the
-- FIRST one. That long path limits the clock speed. A skid buffer cuts it:
-- s_ready comes straight from a flip-flop.
--
-- The cost: s_ready is one cycle late. When the downstream stalls, we only
-- drop s_ready at the next edge, so upstream may already have sent one more
-- word. That word has to go somewhere: the "skid" register (the pipeline
-- skids one word further before it stops, like a car braking).
--
--            ┌───────────┐  s_ready (registered) = "skid register is empty"
--   s_data ─►│ skid_data │──┐
--      │     └───────────┘  ▼
--      └──────────────────►mux─►┌──────────┐
--                               │ m_data_r │─► m_data, m_valid (registered)
--                               └──────────┘
--
-- Two registers, so at most two words are inside. Invariant: the skid
-- register is only full while the output register is full too.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity skid_buffer is
    generic (
        G_DATA_W : positive := 8   -- bits per word
    );
    port (
        clk     : in  std_logic;
        rst     : in  std_logic;   -- active high, synchronous

        -- upstream (slave) side: a word moves when s_valid = s_ready = '1'
        s_valid : in  std_logic;
        s_ready : out std_logic;   -- a flip-flop output, no path from m_ready
        s_data  : in  std_logic_vector(G_DATA_W-1 downto 0);

        -- downstream (master) side: a word moves when m_valid = m_ready = '1'
        m_valid : out std_logic;
        m_ready : in  std_logic;
        m_data  : out std_logic_vector(G_DATA_W-1 downto 0)
    );
end entity;

architecture rtl of skid_buffer is
    -- output register
    signal m_valid_r : std_logic := '0';
    signal m_data_r  : std_logic_vector(G_DATA_W-1 downto 0);

    -- skid register. Its "valid" bit is simply "not s_ready_r":
    --   s_ready_r = '1' -> skid register empty, we can take a word
    --   s_ready_r = '0' -> skid register holds a word, we cannot
    signal s_ready_r : std_logic := '1';
    signal skid_data : std_logic_vector(G_DATA_W-1 downto 0);
begin
    process (clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                m_valid_r <= '0';
                s_ready_r <= '1';  -- empty. Upstream keeps s_valid low during reset.

            elsif s_ready_r = '1' then
                -- Skid register empty: a word may come in (if s_valid = '1').
                if m_valid_r = '0' or m_ready = '1' then
                    -- The output register is empty, or its word leaves on this
                    -- edge: the input goes straight to the output.
                    m_valid_r <= s_valid;
                    if s_valid = '1' then
                        m_data_r <= s_data;
                    end if;
                elsif s_valid = '1' then
                    -- The output is stalled, but s_ready was '1', so upstream
                    -- has handed us this word. Park it in the skid register
                    -- and tell upstream to stop (from the next cycle on).
                    skid_data <= s_data;
                    s_ready_r <= '0';
                end if;
                -- (output stalled and no input: nothing changes)

            else
                -- Skid register full (so the output register is full too).
                -- Nothing comes in. When the output word leaves, the parked
                -- word moves up into the output register.
                if m_ready = '1' then
                    m_data_r  <= skid_data;  -- m_valid_r stays '1'
                    s_ready_r <= '1';
                end if;
            end if;
        end if;
    end process;

    -- All three outputs come straight from flip-flops.
    s_ready <= s_ready_r;
    m_valid <= m_valid_r;
    m_data  <= m_data_r;
end architecture;
