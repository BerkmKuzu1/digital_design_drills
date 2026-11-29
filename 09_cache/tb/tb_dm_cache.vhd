-- tb_dm_cache: plain VHDL self-checking testbench for dm_cache.
--
-- Three parts:
--   memory : a memory model behind the cache. It waits a random number of
--            cycles (0 .. G_MAX_LAT) before each mem_ack, logs every
--            transaction, and checks the memory-side handshake.
--   cpu    : drives requests (a directed sequence, then random streams with
--            locality) and checks each one against a REFERENCE MODEL:
--              ref_mem             what memory should contain (a flat array)
--              ref_valid / ref_tag which lines the cache should hold
--            From the reference model we know, for every request, whether it
--            must hit or miss, so we can check the memory traffic exactly:
--              read hit  : no memory access, finished in 1 cycle
--              read miss : exactly G_WORDS_PER_LINE reads of the right line, in order
--              write     : exactly one memory write with the right addr/data/be
--   watchdog
--
-- Timing rule: the cache acts on the RISING edge. The testbench drives its
-- inputs on the FALLING edge and samples outputs SETTLE (1 ns) later. The
-- extra 1 ns is needed because the cache has combinational paths
-- (cpu_done depends on mem_ack and on cpu_addr): the outputs are only
-- correct after the memory model and the CPU driver have both driven their
-- new values at the falling edge.
--
-- Addresses: the tb memory has 4 regions of 4 KiB at very different places
-- in the 32-bit space, so the high tag bits are used too.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

entity tb_dm_cache is
    generic (
        G_LINES          : positive := 16;
        G_WORDS_PER_LINE : positive := 4;
        G_MAX_LAT        : positive := 3;     -- memory waits 0 .. G_MAX_LAT cycles per word
        G_N_REQ          : positive := 6000;  -- random requests
        G_SEED           : positive := 1
    );
end entity;

architecture sim of tb_dm_cache is
    constant PERIOD : time := 10 ns;
    constant SETTLE : time := 1 ns;

    constant W           : positive := G_WORDS_PER_LINE;
    constant CACHE_WORDS : positive := G_LINES * W;

    -- same address split as the cache
    function log2(n : positive) return natural is
        variable r : natural := 0;
    begin
        while 2**r < n loop
            r := r + 1;
        end loop;
        return r;
    end function;
    constant INDEX_LO : natural := 2 + log2(W);
    constant TAG_LO   : natural := INDEX_LO + log2(G_LINES);

    ---------------------------------------------------------------------------
    -- tb memory: word n (0 .. MEM_WORDS-1) <-> byte address
    ---------------------------------------------------------------------------
    constant REGION_WORDS : positive := 1024;  -- 4 KiB per region
    constant N_REGIONS    : positive := 4;
    constant MEM_WORDS    : positive := N_REGIONS * REGION_WORDS;
    type hi_t is array (0 to N_REGIONS-1) of std_logic_vector(19 downto 0);
    constant REGION_HI : hi_t := (x"00000", x"80000", x"FFFFF", x"12345");

    type store_t is array (0 to MEM_WORDS-1) of std_logic_vector(31 downto 0);

    function to_addr(n : natural) return std_logic_vector is
    begin
        return REGION_HI(n / REGION_WORDS) & std_logic_vector(to_unsigned(n mod REGION_WORDS, 10)) & "00";
    end function;

    -- -1 if the address is not one the testbench ever uses
    function to_word(a : std_logic_vector(31 downto 0)) return integer is
    begin
        for r in 0 to N_REGIONS-1 loop
            if a(31 downto 12) = REGION_HI(r) and a(1 downto 0) = "00" then
                return r * REGION_WORDS + to_integer(unsigned(a(11 downto 2)));
            end if;
        end loop;
        return -1;
    end function;

    -- initial memory contents: a fixed scrambled function of the word number
    function init_word(n : natural) return std_logic_vector is
        variable x : unsigned(63 downto 0);
    begin
        x := to_unsigned(n, 32) * unsigned'(x"9E3779B1");
        return std_logic_vector(x(31 downto 0) xor x"5A5A5A5A");
    end function;

    function hit_or_miss(h : boolean) return string is
    begin
        if h then return "hit"; else return "miss"; end if;
    end function;

    function merge(old, new_data : std_logic_vector(31 downto 0); be : std_logic_vector(3 downto 0))
        return std_logic_vector is
        variable r : std_logic_vector(31 downto 0) := old;
    begin
        for b in 0 to 3 loop
            if be(b) = '1' then
                r(8*b+7 downto 8*b) := new_data(8*b+7 downto 8*b);
            end if;
        end loop;
        return r;
    end function;

    ---------------------------------------------------------------------------
    -- signals
    ---------------------------------------------------------------------------
    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';
    signal done : boolean := false;

    signal cpu_req, cpu_we, cpu_done : std_logic := '0';
    signal cpu_addr, cpu_wdata, cpu_rdata : std_logic_vector(31 downto 0) := (others => '0');
    signal cpu_be : std_logic_vector(3 downto 0) := "1111";
    signal flush  : std_logic := '0';
    signal mem_req, mem_we, mem_ack : std_logic := '0';
    signal mem_addr, mem_wdata, mem_rdata : std_logic_vector(31 downto 0);
    signal mem_be : std_logic_vector(3 downto 0);
    signal hit_count, miss_count : std_logic_vector(31 downto 0);

    -- backdoor write into the tb memory (an "external writer", like DMA)
    signal bd_we   : std_logic := '0';
    signal bd_addr : std_logic_vector(31 downto 0) := (others => '0');
    signal bd_data : std_logic_vector(31 downto 0) := (others => '0');

    -- memory transaction log, written by the memory model, read by the checker
    type entry_t is record
        we   : std_logic;
        addr : std_logic_vector(31 downto 0);
        data : std_logic_vector(31 downto 0);
        be   : std_logic_vector(3 downto 0);
    end record;
    constant LOG_SIZE : positive := 64;
    type log_t is array (0 to LOG_SIZE-1) of entry_t;
    signal mem_log     : log_t;
    signal mem_n       : natural := 0;  -- transactions finished so far
    signal mem_cycles  : natural := 0;  -- cycles with mem_req = '1' so far
    signal refill_lat0 : natural := 0;  -- refill words acked without waiting
    signal refill_latN : natural := 0;  -- refill words acked after waiting
begin
    clk <= not clk after PERIOD / 2 when not done;

    dut : entity work.dm_cache
        generic map (G_LINES => G_LINES, G_WORDS_PER_LINE => G_WORDS_PER_LINE)
        port map (
            clk => clk, rst => rst,
            cpu_req => cpu_req, cpu_we => cpu_we, cpu_addr => cpu_addr, cpu_wdata => cpu_wdata,
            cpu_be => cpu_be, cpu_done => cpu_done, cpu_rdata => cpu_rdata, flush => flush,
            mem_req => mem_req, mem_we => mem_we, mem_addr => mem_addr, mem_wdata => mem_wdata,
            mem_be => mem_be, mem_ack => mem_ack, mem_rdata => mem_rdata,
            hit_count => hit_count, miss_count => miss_count);

    ---------------------------------------------------------------------------
    -- MEMORY MODEL
    ---------------------------------------------------------------------------
    memory : process
        variable store     : store_t;
        variable seed1     : positive := G_SEED;
        variable seed2     : positive := 777;
        variable rnd       : real;
        variable busy      : boolean := false;  -- a transaction is waiting for its ack
        variable wait_left : natural := 0;
        variable lat       : natural := 0;
        variable t         : entry_t;           -- the transaction being served
        variable n         : integer;
    begin
        for i in store'range loop
            store(i) := init_word(i);
        end loop;

        loop
            wait until falling_edge(clk);
            mem_ack   <= '0';
            mem_rdata <= (others => 'X');  -- the cache must not use mem_rdata without mem_ack

            if bd_we = '1' then
                store(to_word(bd_addr)) := bd_data;
            end if;

            if mem_req = '1' then
                mem_cycles <= mem_cycles + 1;
                if not busy then
                    -- new transaction: remember it and pick its latency
                    busy := true;
                    t := (we => mem_we, addr => mem_addr, data => mem_wdata, be => mem_be);
                    uniform(seed1, seed2, rnd);
                    if rnd < 0.4 then
                        lat := 0;
                    else
                        uniform(seed1, seed2, rnd);
                        lat := 1 + integer(floor(rnd * real(G_MAX_LAT)));
                        if lat > G_MAX_LAT then lat := G_MAX_LAT; end if;
                    end if;
                    wait_left := lat;
                else
                    -- handshake rule: hold everything stable until the ack
                    assert mem_we = t.we and mem_addr = t.addr
                           and (t.we = '0' or (mem_wdata = t.data and mem_be = t.be))
                        report "memory side: request changed while waiting for mem_ack"
                        severity failure;
                end if;

                if wait_left = 0 then
                    n := to_word(t.addr);
                    assert n >= 0
                        report "memory side: access to 0x" & to_hstring(t.addr)
                             & ", an address the testbench never used"
                        severity failure;
                    if t.we = '1' then
                        store(n) := merge(store(n), t.data, t.be);
                    else
                        mem_rdata <= store(n);
                        if lat = 0 then
                            refill_lat0 <= refill_lat0 + 1;
                        else
                            refill_latN <= refill_latN + 1;
                        end if;
                    end if;
                    mem_ack <= '1';  -- the transaction ends at the next rising edge
                    mem_log(mem_n mod LOG_SIZE) <= t;
                    mem_n <= mem_n + 1;
                    busy := false;
                else
                    wait_left := wait_left - 1;
                end if;
            else
                assert not busy
                    report "memory side: mem_req dropped before mem_ack" severity failure;
            end if;
        end loop;
    end process;

    ---------------------------------------------------------------------------
    -- CPU DRIVER + CHECKER
    ---------------------------------------------------------------------------
    cpu : process
        -- reference model
        type bool_array_t is array (0 to G_LINES-1) of boolean;
        type tag_array_t  is array (0 to G_LINES-1) of unsigned(31 downto 0);
        variable ref_mem   : store_t;
        variable ref_valid : bool_array_t := (others => false);
        variable ref_tag   : tag_array_t;
        variable exp_hits, exp_misses : natural := 0;

        -- coverage counters
        variable n_read_hit, n_read_miss, n_write_hit, n_write_miss : natural := 0;
        variable n_evict, n_partial_hit, n_back_to_back, n_flush : natural := 0;

        -- random numbers
        variable seed1 : positive := G_SEED;
        variable seed2 : positive := 4242;
        variable last_word : natural := 0;  -- word of the last request

        -- random stream with locality
        variable mode     : natural := 0;
        variable run_left : natural := 0;
        variable seq_n, hot_base, conf_line, conf_base : natural := 0;

        type be_list_t is array (0 to 8) of std_logic_vector(3 downto 0);
        -- mostly full words, sometimes byte (SB) and halfword (SH) stores
        constant BE_LIST : be_list_t := ("1111", "1111", "1111", "0001", "0010", "0100", "1000", "0011", "1100");

        procedure rand_int(lo, hi : integer; r : out integer) is
            variable x : real;
        begin
            uniform(seed1, seed2, x);
            r := lo + integer(floor(x * real(hi - lo + 1)));
            if r > hi then r := hi; end if;
        end procedure;

        impure function rand_word return std_logic_vector is
            variable a, b : integer;
            variable x    : real;
        begin
            uniform(seed1, seed2, x);  a := integer(floor(x * 65536.0)) mod 65536;
            uniform(seed1, seed2, x);  b := integer(floor(x * 65536.0)) mod 65536;
            return std_logic_vector(to_unsigned(a, 16)) & std_logic_vector(to_unsigned(b, 16));
        end function;

        procedure check_counters is
        begin
            assert unsigned(hit_count) = exp_hits and unsigned(miss_count) = exp_misses
                report "counters: hit_count " & integer'image(to_integer(unsigned(hit_count)))
                     & " miss_count " & integer'image(to_integer(unsigned(miss_count)))
                     & ", expected " & integer'image(exp_hits) & " / " & integer'image(exp_misses)
                severity failure;
        end procedure;

        -- One CPU request: drive it at the falling edge, wait for cpu_done,
        -- then check data, memory traffic, latency and the reference model.
        procedure request(we : std_logic; n : natural; wdata : std_logic_vector(31 downto 0);
                          be : std_logic_vector(3 downto 0)) is
            variable addr     : std_logic_vector(31 downto 0);
            variable idx      : natural;
            variable tag      : unsigned(31 downto 0);
            variable is_hit   : boolean;
            variable cycles   : natural := 0;
            variable log0     : natural;
            variable cyc0     : natural;
            variable n_tx     : natural;
            variable busy     : natural;
            variable e        : entry_t;
            variable line_adr : unsigned(31 downto 0);
        begin
            addr   := to_addr(n);
            idx    := to_integer(unsigned(addr(TAG_LO-1 downto INDEX_LO)));
            tag    := shift_right(unsigned(addr), TAG_LO);
            is_hit := ref_valid(idx) and ref_tag(idx) = tag;

            wait until falling_edge(clk);
            if cpu_req = '1' then
                n_back_to_back := n_back_to_back + 1;  -- previous request ended at the last edge
            end if;
            cpu_req   <= '1';
            cpu_we    <= we;
            cpu_addr  <= addr;
            cpu_wdata <= wdata;
            cpu_be    <= be;
            wait for SETTLE;
            check_counters;  -- counts of all earlier requests
            log0 := mem_n;
            cyc0 := mem_cycles;

            loop
                cycles := cycles + 1;
                exit when cpu_done = '1';
                assert cycles < 2000 report "TIMEOUT: request never finished" severity failure;
                wait until falling_edge(clk);
                wait for SETTLE;
            end loop;
            -- cpu_done = '1': the request finishes at the next rising edge.
            n_tx := mem_n - log0;
            busy := mem_cycles - cyc0;

            if we = '0' then
                assert cpu_rdata = ref_mem(n)
                    report "READ 0x" & to_hstring(addr) & ": got 0x" & to_hstring(cpu_rdata)
                         & ", expected 0x" & to_hstring(ref_mem(n))
                         & " (should " & hit_or_miss(is_hit) & ")"
                    severity failure;
                if is_hit then
                    assert n_tx = 0
                        report "read hit 0x" & to_hstring(addr) & " accessed memory ("
                             & integer'image(n_tx) & " transactions)" severity failure;
                    assert cycles = 1
                        report "read hit 0x" & to_hstring(addr) & " took " & integer'image(cycles)
                             & " cycles, expected 1" severity failure;
                    n_read_hit := n_read_hit + 1;
                else
                    assert n_tx = W
                        report "read miss 0x" & to_hstring(addr) & ": " & integer'image(n_tx)
                             & " memory transactions, expected " & integer'image(W) severity failure;
                    line_adr := unsigned(addr(31 downto INDEX_LO)) & to_unsigned(0, INDEX_LO);
                    for k in 0 to W-1 loop
                        e := mem_log((log0 + k) mod LOG_SIZE);
                        assert e.we = '0' and unsigned(e.addr) = line_adr + 4*k
                            report "read miss 0x" & to_hstring(addr) & ": refill transaction "
                                 & integer'image(k) & " was " & std_logic'image(e.we) & " 0x"
                                 & to_hstring(e.addr) & ", expected read of 0x"
                                 & to_hstring(line_adr + 4*k) severity failure;
                    end loop;
                    -- 1 lookup cycle + the memory cycles + 1 retry cycle, nothing wasted
                    assert cycles = busy + 2
                        report "read miss took " & integer'image(cycles) & " cycles, memory was busy "
                             & integer'image(busy) & ": expected " & integer'image(busy + 2) severity failure;
                    if ref_valid(idx) then
                        n_evict := n_evict + 1;  -- another tag was in this line: conflict eviction
                    end if;
                    ref_valid(idx) := true;
                    ref_tag(idx)   := tag;
                    n_read_miss := n_read_miss + 1;
                end if;
            else
                assert n_tx = 1
                    report "write 0x" & to_hstring(addr) & ": " & integer'image(n_tx)
                         & " memory transactions, expected 1" severity failure;
                e := mem_log(log0 mod LOG_SIZE);
                assert e.we = '1' and e.addr = addr and e.data = wdata and e.be = be
                    report "write 0x" & to_hstring(addr) & ": memory saw we=" & std_logic'image(e.we)
                         & " 0x" & to_hstring(e.addr) & " data 0x" & to_hstring(e.data)
                         & " be " & to_string(e.be) severity failure;
                -- 1 lookup cycle + the memory cycles
                assert cycles = busy + 1
                    report "write took " & integer'image(cycles) & " cycles, memory was busy "
                         & integer'image(busy) severity failure;
                ref_mem(n) := merge(ref_mem(n), wdata, be);  -- no-write-allocate: tags unchanged
                if is_hit then
                    n_write_hit := n_write_hit + 1;
                    if be /= "1111" then
                        n_partial_hit := n_partial_hit + 1;
                    end if;
                else
                    n_write_miss := n_write_miss + 1;
                end if;
            end if;

            if is_hit then
                exp_hits := exp_hits + 1;
            else
                exp_misses := exp_misses + 1;
            end if;
            last_word := n;
        end procedure;

        procedure read_word(n : natural) is
        begin
            request('0', n, x"DEADBEEF", "1111");
        end procedure;

        procedure write_word(n : natural; d : std_logic_vector(31 downto 0); be : std_logic_vector(3 downto 0)) is
        begin
            request('1', n, d, be);
        end procedure;

        -- Some idle cycles. cpu_addr/cpu_we carry garbage: the cache must ignore them.
        procedure idle(cycles : natural) is
            variable garbage : std_logic_vector(31 downto 0);
        begin
            for i in 1 to cycles loop
                wait until falling_edge(clk);
                garbage  := rand_word;
                cpu_req  <= '0';
                cpu_we   <= garbage(0);
                cpu_addr <= garbage;
                wait for SETTLE;
                assert cpu_done = '0' report "cpu_done without a request" severity failure;
                assert mem_req = '0' report "memory access without a request" severity failure;
            end loop;
        end procedure;

        -- An external writer changes a word behind the cache, then we flush.
        -- After the flush the cache must show the new value (no stale line).
        procedure backdoor_and_flush(n : natural) is
            variable d : std_logic_vector(31 downto 0);
        begin
            d := rand_word;
            wait until falling_edge(clk);
            cpu_req <= '0';
            bd_we   <= '1';
            bd_addr <= to_addr(n);
            bd_data <= d;
            ref_mem(n) := d;
            wait until falling_edge(clk);  -- the memory model applies it at this edge
            bd_we <= '0';
            flush <= '1';
            wait until falling_edge(clk);
            flush <= '0';
            ref_valid := (others => false);
            n_flush := n_flush + 1;
        end procedure;

        procedure reset_cache is
        begin
            wait until falling_edge(clk);
            cpu_req <= '0';
            rst     <= '1';
            wait until falling_edge(clk);
            wait until falling_edge(clk);
            rst <= '0';
            ref_valid  := (others => false);
            exp_hits   := 0;
            exp_misses := 0;
        end procedure;

        -- Pick the next request of a random stream that has locality.
        -- Modes (each lasts 8..40 requests):
        --   0 sequential : walk through consecutive words   (spatial locality)
        --   1 random     : anywhere                         (mostly misses)
        --   2 conflict   : same index, a few different tags (evictions)
        --   3 hot set    : 8 words, used again and again    (temporal locality)
        procedure random_request is
            variable n, r, t, k, x : integer;
            variable we : std_logic;
        begin
            if run_left = 0 then
                rand_int(0, 3, mode);
                rand_int(8, 40, run_left);
                rand_int(0, MEM_WORDS-1, seq_n);
                rand_int(0, MEM_WORDS-9, hot_base);
                rand_int(0, G_LINES-1, conf_line);
                rand_int(0, REGION_WORDS/CACHE_WORDS - 3, conf_base);
            end if;
            run_left := run_left - 1;

            case mode is
                when 0 =>
                    n := seq_n;
                    seq_n := (seq_n + 1) mod MEM_WORDS;
                when 1 =>
                    rand_int(0, MEM_WORDS-1, n);
                when 2 =>
                    rand_int(0, 1, r);  -- region
                    rand_int(0, 2, t);  -- one of 3 tags
                    rand_int(0, W-1, k);  -- any word of the line
                    n := r * REGION_WORDS + (conf_base + t) * CACHE_WORDS + conf_line * W + k;
                when others =>
                    rand_int(0, 7, k);
                    n := hot_base + k;
            end case;

            rand_int(0, 9, x);
            if x < 3 then  -- 30% writes
                rand_int(0, 8, k);
                write_word(n, rand_word, BE_LIST(k));
            else
                read_word(n);
            end if;

            -- sometimes a few idle cycles between requests, else back to back
            rand_int(0, 9, x);
            if x < 3 then
                rand_int(1, 3, k);
                idle(k);
            end if;
        end procedure;

        variable a, b, c, x : natural;
    begin
        assert CACHE_WORDS * 4 <= REGION_WORDS
            report "tb: cache too big for the tb memory regions" severity failure;
        for i in ref_mem'range loop
            ref_mem(i) := init_word(i);
        end loop;

        -- reset
        for i in 1 to 4 loop
            wait until falling_edge(clk);
        end loop;
        rst <= '0';
        idle(2);

        -----------------------------------------------------------------------
        -- 1. Directed sequence: each basic case once, in a known order.
        -----------------------------------------------------------------------
        a := 1 * W;              -- line 1, word 0
        b := 3 * W + 1;          -- another line
        c := a + CACHE_WORDS;    -- same index and offset as a, different tag
        read_word(a);                          -- cold read miss: refill line 1
        read_word(a);                          -- read hit
        read_word(a + W - 1);                  -- hit on the last word of the same line
        write_word(a, x"000000A5", "0001");    -- write hit, one byte (SB)
        read_word(a);                          -- must see the new byte
        write_word(a, x"12345678", "1111");    -- write hit, whole word
        read_word(a);
        write_word(b, x"CAFEF00D", "1111");    -- write miss: memory only, no allocate
        read_word(b);                          -- so this is still a miss
        read_word(c);                          -- conflict: evicts line a
        read_word(a);                          -- miss again, evicts c
        backdoor_and_flush(a);                 -- memory changes behind the cache, flush
        read_word(a);                          -- miss, must return the new value
        idle(3);
        report "directed sequence OK";

        -----------------------------------------------------------------------
        -- 2. Random streams, with a flush now and then and one reset halfway.
        -----------------------------------------------------------------------
        for i in 1 to G_N_REQ loop
            random_request;
            rand_int(0, 299, x);
            if x = 0 then
                backdoor_and_flush(last_word);  -- last_word is most likely cached
            end if;
            if i = G_N_REQ / 2 then
                idle(1);  -- a read hit is counted at the edge where it finishes
                check_counters;
                reset_cache;  -- reset must invalidate everything (and clear the counters)
            end if;
        end loop;
        idle(3);
        check_counters;

        -- Coverage: a test that never saw these cases proves little.
        assert n_read_hit > 0     report "coverage: no read hit" severity failure;
        assert n_read_miss > 0    report "coverage: no read miss" severity failure;
        assert n_write_hit > 0    report "coverage: no write hit" severity failure;
        assert n_write_miss > 0   report "coverage: no write miss" severity failure;
        assert n_partial_hit > 0  report "coverage: no byte/halfword write hit" severity failure;
        assert n_evict > 0        report "coverage: no conflict eviction" severity failure;
        assert n_flush > 0        report "coverage: no flush" severity failure;
        assert n_back_to_back > 0 report "coverage: no back-to-back requests" severity failure;
        assert refill_lat0 > 0    report "coverage: no refill word with latency 0" severity failure;
        assert refill_latN > 0    report "coverage: no refill word with latency > 0" severity failure;

        report "PASS: " & integer'image(G_N_REQ) & " random requests"
             & " | lines " & integer'image(G_LINES) & " x " & integer'image(W) & " words"
             & ", max latency " & integer'image(G_MAX_LAT)
             & " | read hit " & integer'image(n_read_hit) & " miss " & integer'image(n_read_miss)
             & " | write hit " & integer'image(n_write_hit) & " miss " & integer'image(n_write_miss)
             & " | evictions " & integer'image(n_evict) & " flushes " & integer'image(n_flush)
             & " | refill words lat0 " & integer'image(refill_lat0) & " lat>0 " & integer'image(refill_latN)
             & " | hit_count " & integer'image(to_integer(unsigned(hit_count)))
             & " miss_count " & integer'image(to_integer(unsigned(miss_count))) & " (since reset)";
        done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    -- If the cache gets stuck (cpu_done never comes), fail instead of running forever.
    watchdog : process
    begin
        wait for G_N_REQ * 200 * PERIOD;
        assert done report "TIMEOUT: the cache got stuck" severity failure;
        wait;
    end process;
end architecture;
