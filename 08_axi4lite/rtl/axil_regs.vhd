-- axil_regs: AXI4-Lite slave with a small register file (see ../spec.md)
--
-- Address map (word slots, 4 bytes each; the two lowest address bits are ignored):
--   slot 0 .. G_NUM_REGS-1   read/write registers, shown to user logic on regs_out
--   slot G_NUM_REGS          read-only ID register (ID_VALUE); writes -> SLVERR
--   any higher slot          unmapped: reads return 0 + SLVERR, writes -> SLVERR
--
-- Handshake rules this slave follows:
--   * The ready outputs depend ONLY on our own registers, never on a valid
--     input. So there is no combinational path from valid to ready.
--   * Write address (AW) and write data (W) are independent. Each is taken
--     as soon as it comes and parked in a register. When both are parked we
--     do the write and raise bvalid. One write is in flight at a time:
--     AW and W are refused until the master has taken the B response.
--   * Reads: AR is taken when no read response is waiting. The data is
--     latched on that same edge and held on R until the master takes it.
--
-- Reset is active LOW (s_axi_aresetn), because that is what the AXI spec
-- (ARESETn) and every AXI interconnect use. It is sampled on the clock edge
-- (synchronous), like the active-high resets in the other drills.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity axil_regs is
    generic (
        G_ADDR_W   : positive := 5;  -- byte address bits: 2**(G_ADDR_W-2) word slots
        G_NUM_REGS : positive := 4   -- number of read/write registers
    );
    port (
        s_axi_aclk    : in  std_logic;
        s_axi_aresetn : in  std_logic;  -- active LOW, synchronous

        -- write address channel
        s_axi_awaddr  : in  std_logic_vector(G_ADDR_W-1 downto 0);
        s_axi_awprot  : in  std_logic_vector(2 downto 0);  -- not used
        s_axi_awvalid : in  std_logic;
        s_axi_awready : out std_logic;

        -- write data channel
        s_axi_wdata   : in  std_logic_vector(31 downto 0);
        s_axi_wstrb   : in  std_logic_vector(3 downto 0);   -- one enable bit per byte
        s_axi_wvalid  : in  std_logic;
        s_axi_wready  : out std_logic;

        -- write response channel
        s_axi_bresp   : out std_logic_vector(1 downto 0);
        s_axi_bvalid  : out std_logic;
        s_axi_bready  : in  std_logic;

        -- read address channel
        s_axi_araddr  : in  std_logic_vector(G_ADDR_W-1 downto 0);
        s_axi_arprot  : in  std_logic_vector(2 downto 0);  -- not used
        s_axi_arvalid : in  std_logic;
        s_axi_arready : out std_logic;

        -- read data channel
        s_axi_rdata   : out std_logic_vector(31 downto 0);
        s_axi_rresp   : out std_logic_vector(1 downto 0);
        s_axi_rvalid  : out std_logic;
        s_axi_rready  : in  std_logic;

        -- user side: register i is regs_out(32*i+31 downto 32*i)
        regs_out      : out std_logic_vector(32*G_NUM_REGS-1 downto 0)
    );
end entity;

architecture rtl of axil_regs is
    constant NUM_SLOTS   : positive := 2**(G_ADDR_W-2);
    constant ID_SLOT     : natural  := G_NUM_REGS;    -- the read-only register sits right after the r/w ones
    constant ID_VALUE    : std_logic_vector(31 downto 0) := x"A11E0008";
    constant RESP_OKAY   : std_logic_vector(1 downto 0) := "00";
    constant RESP_SLVERR : std_logic_vector(1 downto 0) := "10";

    subtype slot_t is unsigned(G_ADDR_W-3 downto 0);  -- word index = byte address / 4

    type regs_t is array (0 to G_NUM_REGS-1) of std_logic_vector(31 downto 0);
    signal regs : regs_t := (others => (others => '0'));

    -- write side
    signal aw_done : std_logic := '0';  -- write address parked in aw_slot
    signal aw_slot : slot_t := (others => '0');
    signal w_done  : std_logic := '0';  -- write data parked in w_data / w_strb
    signal w_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal w_strb  : std_logic_vector(3 downto 0) := (others => '0');
    signal b_valid : std_logic := '0';
    signal b_resp  : std_logic_vector(1 downto 0) := RESP_OKAY;

    -- read side
    signal r_valid : std_logic := '0';
    signal r_data  : std_logic_vector(31 downto 0) := (others => '0');
    signal r_resp  : std_logic_vector(1 downto 0) := RESP_OKAY;

    -- ready signals, built from our registers only (no path from any valid input)
    signal aw_ready : std_logic;
    signal w_ready  : std_logic;
    signal ar_ready : std_logic;

    -- byte address -> word slot (drop the two byte-offset bits)
    function slot_of(addr : std_logic_vector) return slot_t is
    begin
        return unsigned(addr(addr'high downto 2));
    end function;
begin
    assert G_ADDR_W >= 3
        report "axil_regs: G_ADDR_W must be at least 3 (two word slots)"
        severity failure;
    assert G_NUM_REGS < NUM_SLOTS
        report "axil_regs: need G_NUM_REGS + 1 slots (r/w registers + ID register)"
        severity failure;

    ---------------------------------------------------------------------------
    -- READY OUTPUTS
    -- Take a new AW (or W) only if we have none parked and no B response is
    -- waiting. Take a new AR only if no R response is waiting.
    ---------------------------------------------------------------------------
    aw_ready <= not aw_done and not b_valid;
    w_ready  <= not w_done  and not b_valid;
    ar_ready <= not r_valid;

    s_axi_awready <= aw_ready;
    s_axi_wready  <= w_ready;
    s_axi_arready <= ar_ready;

    ---------------------------------------------------------------------------
    -- WRITE SIDE
    ---------------------------------------------------------------------------
    write_side : process (s_axi_aclk)
    begin
        if rising_edge(s_axi_aclk) then
            if s_axi_aresetn = '0' then
                aw_done <= '0';
                w_done  <= '0';
                b_valid <= '0';
                b_resp  <= RESP_OKAY;
                regs    <= (others => (others => '0'));
            else
                -- 1. Park the write address (AW handshake).
                if s_axi_awvalid = '1' and aw_ready = '1' then
                    aw_slot <= slot_of(s_axi_awaddr);
                    aw_done <= '1';
                end if;

                -- 2. Park the write data (W handshake). Independent of step 1,
                --    so AW and W may come in any order or on the same edge.
                if s_axi_wvalid = '1' and w_ready = '1' then
                    w_data <= s_axi_wdata;
                    w_strb <= s_axi_wstrb;
                    w_done <= '1';
                end if;

                -- 3. Both halves parked (on earlier edges): do the write and
                --    raise the response. Only bytes with a strobe bit change.
                if aw_done = '1' and w_done = '1' then
                    if aw_slot < G_NUM_REGS then
                        for b in 0 to 3 loop
                            if w_strb(b) = '1' then
                                regs(to_integer(aw_slot))(8*b+7 downto 8*b) <= w_data(8*b+7 downto 8*b);
                            end if;
                        end loop;
                        b_resp <= RESP_OKAY;
                    else
                        b_resp <= RESP_SLVERR;  -- ID register or unmapped: nothing is written
                    end if;
                    aw_done <= '0';
                    w_done  <= '0';
                    b_valid <= '1';
                end if;

                -- 4. The master took the response: ready for the next write.
                --    (b_valid = '1' means step 3 did not run this cycle.)
                if b_valid = '1' and s_axi_bready = '1' then
                    b_valid <= '0';
                end if;
            end if;
        end if;
    end process;

    s_axi_bvalid <= b_valid;
    s_axi_bresp  <= b_resp;

    ---------------------------------------------------------------------------
    -- READ SIDE
    ---------------------------------------------------------------------------
    read_side : process (s_axi_aclk)
        variable slot : slot_t;
    begin
        if rising_edge(s_axi_aclk) then
            if s_axi_aresetn = '0' then
                r_valid <= '0';
                r_data  <= (others => '0');
                r_resp  <= RESP_OKAY;
            elsif s_axi_arvalid = '1' and ar_ready = '1' then
                -- AR handshake: look the data up NOW and hold it until rready.
                slot := slot_of(s_axi_araddr);
                if slot < G_NUM_REGS then
                    r_data <= regs(to_integer(slot));
                    r_resp <= RESP_OKAY;
                elsif slot = ID_SLOT then
                    r_data <= ID_VALUE;
                    r_resp <= RESP_OKAY;
                else
                    r_data <= (others => '0');
                    r_resp <= RESP_SLVERR;
                end if;
                r_valid <= '1';
            elsif r_valid = '1' and s_axi_rready = '1' then
                r_valid <= '0';  -- the master took the data
            end if;
        end if;
    end process;

    s_axi_rvalid <= r_valid;
    s_axi_rdata  <= r_data;
    s_axi_rresp  <= r_resp;

    ---------------------------------------------------------------------------
    -- USER SIDE
    ---------------------------------------------------------------------------
    g_out : for i in 0 to G_NUM_REGS-1 generate
        regs_out(32*i+31 downto 32*i) <= regs(i);
    end generate;
end architecture;
