-- tb_axil_regs: plain VHDL self-checking testbench for axil_regs.
--
-- A small AXI4-Lite master, one process per channel, like real hardware:
--   aw_drv, w_drv, ar_drv  send random requests with random gaps. AW and W
--                          run independently, so all orders happen
--                          (AW first, W first, both on the same edge).
--                          ar_drv does not wait for R before it offers the
--                          next AR, so the slave's arready really matters.
--   b_drv, r_drv           random bready / rready (backpressure).
--   monitor                watches all five channels, keeps a model of the
--                          registers and checks every response.
--
-- Test flow (reset_ctl):
--   reset -> traffic -> reset in the MIDDLE of traffic -> G_N_OPS writes
--   and G_N_OPS reads -> coverage checks -> PASS.
--
-- Timing rule: drive inputs on the FALLING edge, then wait SETTLE (1 ns) and
-- sample. The DUT acts on the RISING edge, 4 ns later, so nothing races.
-- A handshake seen at the sample point happens on the coming rising edge.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform(), trunc()

entity tb_axil_regs is
    generic (
        G_ADDR_W   : positive := 5;
        G_NUM_REGS : positive := 4;
        G_N_OPS    : positive := 1000;  -- writes (and reads) after the mid-test reset
        G_RESET_AT : positive := 300;   -- cycle of the mid-test reset
        G_SEED     : positive := 1
    );
end entity;

architecture sim of tb_axil_regs is
    constant PERIOD      : time := 10 ns;
    constant SETTLE      : time := 1 ns;
    constant NUM_SLOTS   : positive := 2**(G_ADDR_W-2);
    constant ID_SLOT     : natural := G_NUM_REGS;
    constant ID_VALUE    : std_logic_vector(31 downto 0) := x"A11E0008";
    constant OKAY        : std_logic_vector(1 downto 0) := "00";
    constant SLVERR      : std_logic_vector(1 downto 0) := "10";

    signal clk     : std_logic := '0';
    signal aresetn : std_logic := '0';
    signal done    : boolean := false;

    -- 0 = first reset, 1 = traffic, 2 = mid-test reset, 3 = counted traffic
    signal phase   : natural := 0;

    signal awaddr  : std_logic_vector(G_ADDR_W-1 downto 0) := (others => '0');
    signal awvalid, awready : std_logic := '0';
    signal wdata   : std_logic_vector(31 downto 0) := (others => '0');
    signal wstrb   : std_logic_vector(3 downto 0) := (others => '0');
    signal wvalid, wready   : std_logic := '0';
    signal bresp   : std_logic_vector(1 downto 0);
    signal bvalid  : std_logic;
    signal bready  : std_logic := '0';
    signal araddr  : std_logic_vector(G_ADDR_W-1 downto 0) := (others => '0');
    signal arvalid, arready : std_logic := '0';
    signal rdata   : std_logic_vector(31 downto 0);
    signal rresp   : std_logic_vector(1 downto 0);
    signal rvalid  : std_logic;
    signal rready  : std_logic := '0';
    signal regs_out : std_logic_vector(32*G_NUM_REGS-1 downto 0);

    ---------------------------------------------------------------------------
    -- random helpers
    ---------------------------------------------------------------------------
    procedure rand_int(variable s1, s2 : inout positive; lo, hi : integer;
                       variable r : out integer) is
        variable x : real;
    begin
        uniform(s1, s2, x);
        r := lo + integer(trunc(x * real(hi - lo + 1)));
        if r > hi then r := hi; end if;  -- x can be very close to 1.0
    end procedure;

    procedure rand_slv(variable s1, s2 : inout positive; variable v : out std_logic_vector) is
        variable bit_v : integer;
    begin
        for i in v'range loop
            rand_int(s1, s2, 0, 1, bit_v);
            if bit_v = 1 then v(i) := '1'; else v(i) := '0'; end if;
        end loop;
    end procedure;

    -- idle cycles before a request: often 0 (back-to-back), sometimes long
    procedure rand_gap(variable s1, s2 : inout positive; variable g : out natural) is
        variable pick : integer;
    begin
        rand_int(s1, s2, 0, 9, pick);
        if pick < 4 then
            g := 0;
        elsif pick < 9 then
            rand_int(s1, s2, 1, 3, pick);  g := pick;
        else
            rand_int(s1, s2, 5, 12, pick); g := pick;
        end if;
    end procedure;

    -- random byte address: mostly r/w registers, sometimes anything (ID, unmapped)
    procedure rand_addr(variable s1, s2 : inout positive; variable a : out std_logic_vector) is
        variable pick, slot : integer;
        variable offs : std_logic_vector(1 downto 0);
    begin
        rand_int(s1, s2, 0, 3, pick);
        if pick < 3 then
            rand_int(s1, s2, 0, G_NUM_REGS-1, slot);
        else
            rand_int(s1, s2, 0, NUM_SLOTS-1, slot);
        end if;
        rand_slv(s1, s2, offs);  -- byte offset: the slave must ignore it
        a := std_logic_vector(to_unsigned(slot, G_ADDR_W-2)) & offs;
    end procedure;

    ---------------------------------------------------------------------------
    -- BFM: one handshake on one channel
    -- The caller has put the payload on the bus. Wait `gap` idle cycles,
    -- raise valid, keep it (and the payload) until the slave is ready.
    -- ok = false if a reset came first (AXI: valid must be low in reset).
    -- Called on a falling edge, returns on a falling edge.
    ---------------------------------------------------------------------------
    procedure handshake(signal clk_s   : in  std_logic;
                        signal rst_n   : in  std_logic;
                        signal valid   : out std_logic;
                        signal ready   : in  std_logic;
                        gap            : in  natural;
                        variable ok    : out boolean) is
        variable taken : boolean := false;
    begin
        ok := false;
        for g in 1 to gap loop
            wait for SETTLE;
            if rst_n = '0' then
                return;
            end if;
            wait until falling_edge(clk_s);
        end loop;
        valid <= '1';
        loop
            wait for SETTLE;
            if rst_n = '0' then
                valid <= '0';
                wait until falling_edge(clk_s);
                return;
            end if;
            taken := ready = '1';            -- handshake on the coming rising edge
            wait until falling_edge(clk_s);
            if taken then
                valid <= '0';                -- the caller may raise it again right away
                ok := true;
                return;
            end if;
        end loop;
    end procedure;

    function word(v : std_logic_vector; i : natural) return std_logic_vector is
    begin
        return v(32*i+31 downto 32*i);
    end function;
begin
    clk <= not clk after PERIOD / 2 when not done;

    dut : entity work.axil_regs
        generic map (G_ADDR_W => G_ADDR_W, G_NUM_REGS => G_NUM_REGS)
        port map (
            s_axi_aclk => clk, s_axi_aresetn => aresetn,
            s_axi_awaddr => awaddr, s_axi_awprot => "000", s_axi_awvalid => awvalid, s_axi_awready => awready,
            s_axi_wdata => wdata, s_axi_wstrb => wstrb, s_axi_wvalid => wvalid, s_axi_wready => wready,
            s_axi_bresp => bresp, s_axi_bvalid => bvalid, s_axi_bready => bready,
            s_axi_araddr => araddr, s_axi_arprot => "000", s_axi_arvalid => arvalid, s_axi_arready => arready,
            s_axi_rdata => rdata, s_axi_rresp => rresp, s_axi_rvalid => rvalid, s_axi_rready => rready,
            regs_out => regs_out);

    ---------------------------------------------------------------------------
    -- reset control: first reset, then a reset in the middle of traffic
    ---------------------------------------------------------------------------
    reset_ctl : process
    begin
        for i in 1 to 5 loop wait until falling_edge(clk); end loop;
        aresetn <= '1';
        phase <= 1;
        for i in 1 to G_RESET_AT loop wait until falling_edge(clk); end loop;
        -- Wait until a write is in flight (awready low) and a read response
        -- is waiting (rvalid high), so the reset really hits both channels.
        -- (Both are DUT registers: stable at the falling edge.)
        while not (awready = '0' and rvalid = '1') loop
            wait until falling_edge(clk);
        end loop;
        aresetn <= '0';
        phase <= 2;
        for i in 1 to 3 loop wait until falling_edge(clk); end loop;
        aresetn <= '1';
        phase <= 3;
        wait;
    end process;

    ---------------------------------------------------------------------------
    -- request drivers. In phase 1 they run until the reset; in phase 3 they
    -- send exactly G_N_OPS requests each (so every AW finds its W).
    ---------------------------------------------------------------------------
    aw_drv : process
        variable s1 : positive := G_SEED;
        variable s2 : positive := 101;
        variable gap : natural;
        variable a  : std_logic_vector(G_ADDR_W-1 downto 0);
        variable ok : boolean;
        variable n  : natural := 0;
    begin
        wait until phase = 1;
        wait until falling_edge(clk);
        while phase = 1 loop
            rand_gap(s1, s2, gap); rand_addr(s1, s2, a);
            awaddr <= a;
            handshake(clk, aresetn, awvalid, awready, gap, ok);
        end loop;
        if phase /= 3 then  -- (a long gap may have ended after the reset)
            wait until phase = 3;
        end if;
        wait until falling_edge(clk);
        while n < G_N_OPS loop
            rand_gap(s1, s2, gap); rand_addr(s1, s2, a);
            awaddr <= a;
            handshake(clk, aresetn, awvalid, awready, gap, ok);
            n := n + 1;
        end loop;
        wait;
    end process;

    w_drv : process
        variable s1 : positive := G_SEED;
        variable s2 : positive := 202;
        variable pick : integer;
        variable d  : std_logic_vector(31 downto 0);
        variable s  : std_logic_vector(3 downto 0);
        variable ok : boolean;
        variable n  : natural := 0;

        procedure next_w is
        begin
            rand_slv(s1, s2, d);
            rand_int(s1, s2, 0, 9, pick);  -- strobes: 30% all, 10% none, 60% random
            if pick < 3 then
                s := "1111";
            elsif pick < 4 then
                s := "0000";
            else
                rand_slv(s1, s2, s);
            end if;
            wdata <= d;
            wstrb <= s;
        end procedure;
        variable g : natural;
    begin
        wait until phase = 1;
        wait until falling_edge(clk);
        while phase = 1 loop
            rand_gap(s1, s2, g); next_w;
            handshake(clk, aresetn, wvalid, wready, g, ok);
        end loop;
        if phase /= 3 then  -- (a long gap may have ended after the reset)
            wait until phase = 3;
        end if;
        wait until falling_edge(clk);
        while n < G_N_OPS loop
            rand_gap(s1, s2, g); next_w;
            handshake(clk, aresetn, wvalid, wready, g, ok);
            n := n + 1;
        end loop;
        wait;
    end process;

    ar_drv : process
        variable s1 : positive := G_SEED;
        variable s2 : positive := 303;
        variable gap : natural;
        variable a  : std_logic_vector(G_ADDR_W-1 downto 0);
        variable ok : boolean;
        variable n  : natural := 0;
    begin
        wait until phase = 1;
        wait until falling_edge(clk);
        while phase = 1 loop
            rand_gap(s1, s2, gap); rand_addr(s1, s2, a);
            araddr <= a;
            handshake(clk, aresetn, arvalid, arready, gap, ok);
        end loop;
        if phase /= 3 then  -- (a long gap may have ended after the reset)
            wait until phase = 3;
        end if;
        wait until falling_edge(clk);
        while n < G_N_OPS loop
            rand_gap(s1, s2, gap); rand_addr(s1, s2, a);
            araddr <= a;
            handshake(clk, aresetn, arvalid, arready, gap, ok);
            n := n + 1;
        end loop;
        wait;
    end process;

    -- bready / rready: random, with stretches of heavy and light backpressure
    ready_drv : process
        variable s1 : positive := G_SEED;
        variable s2 : positive := 404;
        variable x  : real;
        variable cycle : natural := 0;
        variable p  : real;
    begin
        wait until falling_edge(clk);
        cycle := cycle + 1;
        if (cycle / 64) mod 2 = 0 then p := 0.8; else p := 0.25; end if;
        uniform(s1, s2, x);
        if x < p then bready <= '1'; else bready <= '0'; end if;
        uniform(s1, s2, x);
        if x < p then rready <= '1'; else rready <= '0'; end if;
    end process;

    ---------------------------------------------------------------------------
    -- monitor + reference model
    ---------------------------------------------------------------------------
    monitor : process
        type regs_t is array (0 to G_NUM_REGS-1) of std_logic_vector(31 downto 0);
        variable model : regs_t := (others => (others => '0'));

        -- parked requests, as the monitor saw them (a correct slave never
        -- has more than one of each; a depth of 4 lets a buggy one show)
        type slot_arr  is array (0 to 3) of natural;
        type data_arr  is array (0 to 3) of std_logic_vector(31 downto 0);
        type strb_arr  is array (0 to 3) of std_logic_vector(3 downto 0);
        type resp_arr  is array (0 to 3) of std_logic_vector(1 downto 0);
        variable aw_slot  : slot_arr;
        variable aw_cyc   : slot_arr;
        variable n_aw     : natural := 0;
        variable w_data   : data_arr;
        variable w_strb   : strb_arr;
        variable w_cyc    : slot_arr;
        variable n_w      : natural := 0;
        variable r_exp_d  : data_arr;    -- expected R responses, oldest first
        variable r_exp_r  : resp_arr;
        variable n_r      : natural := 0;
        variable b_exp    : std_logic_vector(1 downto 0) := OKAY;

        -- last sample (one cycle ago)
        variable p_rst_n, p_bvalid, p_bready, p_rvalid, p_rready : std_logic := '0';
        variable p_bresp, p_rresp : std_logic_vector(1 downto 0);
        variable p_rdata : std_logic_vector(31 downto 0);

        variable cycle, slot : natural := 0;
        variable n_b_done, n_r_done : natural := 0;  -- counted in phase 3

        -- coverage counters
        variable cov_aw_first, cov_w_first, cov_together : natural := 0;
        variable cov_b_stall, cov_r_stall, cov_ar_waits  : natural := 0;
        variable cov_partial, cov_no_strb                : natural := 0;
        variable cov_wr_err, cov_rd_err, cov_rd_id       : natural := 0;
        variable cov_reset_busy                          : natural := 0;

        procedure push_r(d : std_logic_vector(31 downto 0); r : std_logic_vector(1 downto 0)) is
        begin
            assert n_r < 4 report "more than 4 reads in flight" severity failure;
            r_exp_d(n_r) := d; r_exp_r(n_r) := r; n_r := n_r + 1;
        end procedure;
    begin
        wait until falling_edge(clk);
        wait for SETTLE;
        cycle := cycle + 1;

        if aresetn = '0' then
            -- Reset: everything in flight is forgotten, registers go to 0.
            if phase = 2 and (n_aw + n_w + n_r > 0 or bvalid = '1' or rvalid = '1'
                              or awvalid = '1' or wvalid = '1' or arvalid = '1') then
                cov_reset_busy := cov_reset_busy + 1;
            end if;
            model := (others => (others => '0'));
            n_aw := 0; n_w := 0; n_r := 0;
        else
            if p_rst_n = '0' and cycle > 1 then
                assert bvalid = '0' and rvalid = '0'
                    report "bvalid/rvalid not low right after reset" severity failure;
            end if;

            -- 1. Responses must stay up, unchanged, until taken.
            if p_rst_n = '1' and p_bvalid = '1' and p_bready = '0' then
                assert bvalid = '1' report "bvalid dropped before bready" severity failure;
                assert bresp = p_bresp report "bresp changed while waiting" severity failure;
            end if;
            if p_rst_n = '1' and p_rvalid = '1' and p_rready = '0' then
                assert rvalid = '1' report "rvalid dropped before rready" severity failure;
                assert rdata = p_rdata and rresp = p_rresp
                    report "rdata/rresp changed while waiting for rready: was 0x"
                         & to_hstring(p_rdata) & ", now 0x" & to_hstring(rdata) severity failure;
            end if;

            -- 2. A new B response means the write happened on the last edge.
            if bvalid = '1' and p_bvalid = '0' then
                assert n_aw > 0 report "B response without a write address (AW)" severity failure;
                assert n_w  > 0 report "B response without write data (W)" severity failure;
                if aw_cyc(0) < w_cyc(0) then cov_aw_first := cov_aw_first + 1;
                elsif w_cyc(0) < aw_cyc(0) then cov_w_first := cov_w_first + 1;
                else cov_together := cov_together + 1; end if;
                if w_strb(0) = "0000" then cov_no_strb := cov_no_strb + 1;
                elsif w_strb(0) /= "1111" then cov_partial := cov_partial + 1; end if;

                if aw_slot(0) < G_NUM_REGS then
                    for b in 0 to 3 loop
                        if w_strb(0)(b) = '1' then
                            model(aw_slot(0))(8*b+7 downto 8*b) := w_data(0)(8*b+7 downto 8*b);
                        end if;
                    end loop;
                    b_exp := OKAY;
                else
                    b_exp := SLVERR;
                    cov_wr_err := cov_wr_err + 1;
                end if;
                -- pop both queues
                aw_slot(0 to 2) := aw_slot(1 to 3); aw_cyc(0 to 2) := aw_cyc(1 to 3); n_aw := n_aw - 1;
                w_data(0 to 2)  := w_data(1 to 3);  w_strb(0 to 2) := w_strb(1 to 3);
                w_cyc(0 to 2)   := w_cyc(1 to 3);   n_w := n_w - 1;
            end if;
            if bvalid = '1' then
                assert bresp = b_exp
                    report "bresp " & to_string(bresp) & ", expected " & to_string(b_exp) severity failure;
            end if;

            -- 3. regs_out always matches the model.
            for i in 0 to G_NUM_REGS-1 loop
                assert word(regs_out, i) = model(i)
                    report "regs_out register " & integer'image(i) & " = 0x" & to_hstring(word(regs_out, i))
                         & ", model 0x" & to_hstring(model(i)) severity failure;
            end loop;

            -- 4. Handshakes on the coming rising edge.
            if rvalid = '1' and rready = '1' then
                assert n_r > 0 report "R response without a read address (AR)" severity failure;
                assert rdata = r_exp_d(0) and rresp = r_exp_r(0)
                    report "read: got 0x" & to_hstring(rdata) & " resp " & to_string(rresp)
                         & ", expected 0x" & to_hstring(r_exp_d(0)) & " resp " & to_string(r_exp_r(0))
                    severity failure;
                if rresp = SLVERR then cov_rd_err := cov_rd_err + 1; end if;
                if rdata = ID_VALUE and rresp = OKAY then cov_rd_id := cov_rd_id + 1; end if;
                r_exp_d(0 to 2) := r_exp_d(1 to 3); r_exp_r(0 to 2) := r_exp_r(1 to 3); n_r := n_r - 1;
                if phase = 3 then n_r_done := n_r_done + 1; end if;
            end if;
            if bvalid = '1' and bready = '1' and phase = 3 then
                n_b_done := n_b_done + 1;
            end if;
            if awvalid = '1' and awready = '1' then
                assert n_aw < 4 report "too many write addresses accepted" severity failure;
                aw_slot(n_aw) := to_integer(unsigned(awaddr(G_ADDR_W-1 downto 2)));
                aw_cyc(n_aw) := cycle;
                n_aw := n_aw + 1;
            end if;
            if wvalid = '1' and wready = '1' then
                assert n_w < 4 report "too many write data beats accepted" severity failure;
                w_data(n_w) := wdata; w_strb(n_w) := wstrb; w_cyc(n_w) := cycle;
                n_w := n_w + 1;
            end if;
            if arvalid = '1' and arready = '1' then
                -- The slave looks the data up on this edge: the model as it is now.
                slot := to_integer(unsigned(araddr(G_ADDR_W-1 downto 2)));
                if slot < G_NUM_REGS then
                    push_r(model(slot), OKAY);
                elsif slot = ID_SLOT then
                    push_r(ID_VALUE, OKAY);
                else
                    push_r(x"00000000", SLVERR);
                end if;
            end if;

            -- coverage of backpressure
            if bvalid = '1' and bready = '0' then cov_b_stall := cov_b_stall + 1; end if;
            if rvalid = '1' and rready = '0' then cov_r_stall := cov_r_stall + 1; end if;
            if arvalid = '1' and arready = '0' then cov_ar_waits := cov_ar_waits + 1; end if;
        end if;

        p_rst_n := aresetn;
        p_bvalid := bvalid; p_bready := bready; p_bresp := bresp;
        p_rvalid := rvalid; p_rready := rready; p_rresp := rresp; p_rdata := rdata;

        if phase = 3 and n_b_done = G_N_OPS and n_r_done = G_N_OPS then
            -- Coverage: fail if an important case never happened.
            assert cov_aw_first > 0   report "coverage: AW never came before W" severity failure;
            assert cov_w_first > 0    report "coverage: W never came before AW" severity failure;
            assert cov_together > 0   report "coverage: AW and W never together" severity failure;
            assert cov_b_stall > 0    report "coverage: no backpressure on B" severity failure;
            assert cov_r_stall > 0    report "coverage: no backpressure on R" severity failure;
            assert cov_ar_waits > 0   report "coverage: AR never had to wait" severity failure;
            assert cov_partial > 0    report "coverage: no partial strobes" severity failure;
            assert cov_no_strb > 0    report "coverage: no empty strobes" severity failure;
            assert cov_wr_err > 0     report "coverage: no SLVERR write" severity failure;
            assert cov_rd_id > 0      report "coverage: ID register never read" severity failure;
            assert cov_reset_busy > 0 report "coverage: mid-test reset hit an idle bus" severity failure;
            if NUM_SLOTS > G_NUM_REGS + 1 then
                assert cov_rd_err > 0 report "coverage: no SLVERR read" severity failure;
            end if;
            report "PASS: " & integer'image(n_b_done) & " writes, " & integer'image(n_r_done)
                 & " reads after mid-test reset | G_ADDR_W=" & integer'image(G_ADDR_W)
                 & " G_NUM_REGS=" & integer'image(G_NUM_REGS)
                 & " | AW first " & integer'image(cov_aw_first)
                 & ", W first " & integer'image(cov_w_first)
                 & ", together " & integer'image(cov_together)
                 & " | partial strb " & integer'image(cov_partial)
                 & " | B stall " & integer'image(cov_b_stall) & ", R stall " & integer'image(cov_r_stall)
                 & " | SLVERR wr " & integer'image(cov_wr_err) & ", rd " & integer'image(cov_rd_err);
            done <= true;
            wait;
        end if;
    end process;

    watchdog : process
    begin
        wait for (G_RESET_AT + 100 * G_N_OPS) * PERIOD;
        assert done report "TIMEOUT: the bus got stuck" severity failure;
        wait;
    end process;
end architecture;
