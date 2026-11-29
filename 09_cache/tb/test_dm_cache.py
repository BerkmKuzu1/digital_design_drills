"""cocotb tests for dm_cache.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # only the cocotb tests
    make                 # VHDL testbench + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/

Same idea as the VHDL testbench:
  - a memory model behind the cache (random ack latency, transaction log,
    handshake checks),
  - a reference model: `ref_mem` (flat memory, a dict) and `ref_lines`
    (which tag each cache line should hold). From it we know whether every
    request must hit or miss, so we check data, memory traffic and latency.
Unlike the VHDL testbench, addresses here come from the whole 32-bit space.

Timing: the cache acts on the RISING edge. We drive on the FALLING edge and
sample 1 ns later (SETTLE_NS), because cpu_done is combinational from mem_ack
and cpu_addr: it is only correct after both drivers have set their values.
"""

import os
import random
from pathlib import Path

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer
from cocotb_tools.runner import get_results, get_runner

LINES = int(os.environ.get("G_LINES", "16"))
WORDS = int(os.environ.get("G_WORDS_PER_LINE", "4"))
MAX_LAT = int(os.environ.get("MAX_LAT", "3"))  # memory waits 0..MAX_LAT cycles per word
N_REQ = int(os.environ.get("N_REQ", "6000"))

PERIOD_NS = 10
SETTLE_NS = 1

# address split, same as the cache
OFFSET_W = WORDS.bit_length() - 1
INDEX_W = LINES.bit_length() - 1
INDEX_LO = 2 + OFFSET_W
TAG_LO = INDEX_LO + INDEX_W
MASK32 = 0xFFFF_FFFF

# mostly full words, sometimes byte (SB) and halfword (SH) stores
BE_LIST = [0b1111, 0b1111, 0b1111, 0b0001, 0b0010, 0b0100, 0b1000, 0b0011, 0b1100]


def split(addr):
    """(tag, index) of a byte address."""
    return addr >> TAG_LO, (addr >> INDEX_LO) & (LINES - 1)


def merge(old, new, be):
    """Write the enabled bytes of `new` into `old`."""
    for b in range(4):
        if be >> b & 1:
            mask = 0xFF << (8 * b)
            old = (old & ~mask) | (new & mask)
    return old


class Memory:
    """Sparse 32-bit memory. Words never written read as a scrambled function
    of the address (different for every run)."""

    def __init__(self, salt):
        self.salt = salt
        self.words = {}

    def read(self, addr):
        return self.words.get(addr, ((addr * 0x9E3779B1) ^ self.salt) & MASK32)

    def write(self, addr, data, be=0b1111):
        self.words[addr] = merge(self.read(addr), data, be)


class Env:
    """Everything the tests share: DUT, memory model, reference model, stats."""

    def __init__(self, dut):
        self.dut = dut
        salt = random.getrandbits(32)
        self.mem = Memory(salt)      # the memory the cache really talks to
        self.ref_mem = Memory(salt)  # what memory SHOULD contain
        self.ref_lines = [None] * LINES  # tag held by each line, None = invalid
        self.log = []                # memory transactions: (we, addr, data, be)
        self.mem_cycles = 0          # cycles with mem_req = 1
        self.exp_hits = 0
        self.exp_misses = 0
        self.last_addr = 0
        self.stats = dict(read_hit=0, read_miss=0, write_hit=0, write_miss=0,
                          partial_write_hit=0, eviction=0, flush=0, reset=0,
                          back_to_back=0, refill_lat0=0, refill_lat_gt0=0)

    # ------------------------------------------------------------ memory model
    async def memory_model(self):
        dut = self.dut
        busy = False
        wait_left = lat = 0
        t = None
        while True:
            await FallingEdge(dut.clk)
            dut.mem_ack.value = 0
            dut.mem_rdata.value = random.getrandbits(32)  # garbage unless acking
            if dut.mem_req.value == 1:
                self.mem_cycles += 1
                we = int(dut.mem_we.value)
                cur = (we, int(dut.mem_addr.value),
                       int(dut.mem_wdata.value) if we else None,
                       int(dut.mem_be.value) if we else None)
                if not busy:
                    busy = True
                    t = cur
                    lat = 0 if random.random() < 0.4 else random.randint(1, MAX_LAT)
                    wait_left = lat
                else:
                    assert cur == t, f"memory side: request changed while waiting for ack: {t} -> {cur}"

                if wait_left == 0:
                    we, addr, data, be = t
                    assert addr & 3 == 0, f"memory side: unaligned address 0x{addr:08x}"
                    if we:
                        self.mem.write(addr, data, be)
                    else:
                        dut.mem_rdata.value = self.mem.read(addr)
                        self.stats["refill_lat0" if lat == 0 else "refill_lat_gt0"] += 1
                    dut.mem_ack.value = 1  # transaction ends at the next rising edge
                    self.log.append(t)
                    busy = False
                else:
                    wait_left -= 1
            else:
                assert not busy, "memory side: mem_req dropped before mem_ack"

    # -------------------------------------------------------------- CPU side
    async def settle(self):
        await Timer(SETTLE_NS, unit="ns")

    def check_counters(self):
        hits, misses = int(self.dut.hit_count.value), int(self.dut.miss_count.value)
        assert (hits, misses) == (self.exp_hits, self.exp_misses), (
            f"counters: hit_count {hits} miss_count {misses}, "
            f"expected {self.exp_hits} / {self.exp_misses}")

    async def request(self, we, addr, wdata=0, be=0b1111):
        """One CPU request: drive it, wait for cpu_done, check everything."""
        dut = self.dut
        tag, index = split(addr)
        is_hit = self.ref_lines[index] == tag

        await FallingEdge(dut.clk)
        if dut.cpu_req.value == 1:
            self.stats["back_to_back"] += 1  # previous request ended at the last edge
        dut.cpu_req.value = 1
        dut.cpu_we.value = we
        dut.cpu_addr.value = addr
        dut.cpu_wdata.value = wdata
        dut.cpu_be.value = be
        await self.settle()
        self.check_counters()  # counts of all earlier requests
        log0, cyc0 = len(self.log), self.mem_cycles

        cycles = 0
        while True:
            cycles += 1
            if dut.cpu_done.value == 1:
                break
            assert cycles < 2000, f"TIMEOUT: request 0x{addr:08x} never finished"
            await FallingEdge(dut.clk)
            await self.settle()
        # cpu_done = 1: the request finishes at the next rising edge
        traffic = self.log[log0:]
        busy = self.mem_cycles - cyc0
        what = f"{'write' if we else 'read'} 0x{addr:08x} (should {'hit' if is_hit else 'miss'})"

        if not we:
            expected = self.ref_mem.read(addr)
            actual = int(dut.cpu_rdata.value)
            assert actual == expected, f"{what}: got 0x{actual:08x}, expected 0x{expected:08x}"
            if is_hit:
                assert traffic == [], f"{what}: a read hit accessed memory: {traffic}"
                assert cycles == 1, f"{what}: read hit took {cycles} cycles, expected 1"
                self.stats["read_hit"] += 1
            else:
                line = addr & ~((1 << INDEX_LO) - 1)
                want = [(0, line + 4 * k, None, None) for k in range(WORDS)]
                assert traffic == want, (
                    f"{what}: refill traffic\n  got  {[(w, hex(a)) for w, a, _, _ in traffic]}"
                    f"\n  want {[(w, hex(a)) for w, a, _, _ in want]}")
                # 1 lookup cycle + memory cycles + 1 retry cycle: nothing wasted
                assert cycles == busy + 2, f"{what}: took {cycles} cycles, memory busy {busy}"
                if self.ref_lines[index] is not None:
                    self.stats["eviction"] += 1
                self.ref_lines[index] = tag
                self.stats["read_miss"] += 1
        else:
            want = [(1, addr, wdata, be)]
            assert traffic == want, f"{what}: memory traffic {traffic}, expected {want}"
            assert cycles == busy + 1, f"{what}: took {cycles} cycles, memory busy {busy}"
            self.ref_mem.write(addr, wdata, be)  # no-write-allocate: lines unchanged
            if is_hit:
                self.stats["write_hit"] += 1
                self.stats["partial_write_hit"] += be != 0b1111
            else:
                self.stats["write_miss"] += 1

        if is_hit:
            self.exp_hits += 1
        else:
            self.exp_misses += 1
        self.last_addr = addr

    async def read(self, addr):
        await self.request(0, addr, wdata=0xDEADBEEF)

    async def write(self, addr, data, be=0b1111):
        await self.request(1, addr, data, be)

    async def idle(self, cycles):
        """Idle cycles; cpu_addr/cpu_we carry garbage that the cache must ignore."""
        dut = self.dut
        for _ in range(cycles):
            await FallingEdge(dut.clk)
            dut.cpu_req.value = 0
            dut.cpu_we.value = random.getrandbits(1)
            dut.cpu_addr.value = random.getrandbits(32)
            await self.settle()
            assert dut.cpu_done.value == 0, "cpu_done without a request"
            assert dut.mem_req.value == 0, "memory access without a request"

    async def backdoor_and_flush(self, addr):
        """An external writer changes a word behind the cache, then we flush.
        After the flush the cache must show the new value."""
        dut = self.dut
        await FallingEdge(dut.clk)
        dut.cpu_req.value = 0
        value = random.getrandbits(32)
        self.mem.write(addr, value)
        self.ref_mem.write(addr, value)
        dut.flush.value = 1
        await FallingEdge(dut.clk)
        dut.flush.value = 0
        self.ref_lines = [None] * LINES
        self.stats["flush"] += 1

    async def reset(self):
        dut = self.dut
        await FallingEdge(dut.clk)
        dut.cpu_req.value = 0
        dut.rst.value = 1
        await FallingEdge(dut.clk)
        await FallingEdge(dut.clk)
        dut.rst.value = 0
        self.ref_lines = [None] * LINES
        self.exp_hits = self.exp_misses = 0
        self.stats["reset"] += 1


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, PERIOD_NS, unit="ns").start())
    dut.rst.value = 1
    dut.cpu_req.value = 0
    dut.cpu_we.value = 0
    dut.cpu_addr.value = 0
    dut.cpu_wdata.value = 0
    dut.cpu_be.value = 0b1111
    dut.flush.value = 0
    dut.mem_ack.value = 0
    dut.mem_rdata.value = 0
    env = Env(dut)
    cocotb.start_soon(env.memory_model())
    for _ in range(4):
        await FallingEdge(dut.clk)
    dut.rst.value = 0
    await env.idle(2)
    return env


class Stream:
    """Random request stream with locality. Each mode lasts 8..40 requests:
      seq      : consecutive words            (spatial locality)
      random   : anywhere in the 32-bit space (mostly misses)
      conflict : same index, 3 different tags (evictions)
      hot      : 8 words used again and again (temporal locality)
    """

    def __init__(self):
        self.left = 0

    def next_addr(self):
        if self.left == 0:
            self.mode = random.choice(["seq", "random", "conflict", "hot"])
            self.left = random.randint(8, 40)
            self.seq = random.getrandbits(30) << 2
            self.hot = random.getrandbits(30) << 2
            self.index = random.randrange(LINES)
            self.tags = [random.getrandbits(32 - TAG_LO) for _ in range(3)]
        self.left -= 1
        if self.mode == "seq":
            addr = self.seq
            self.seq = (self.seq + 4) & MASK32
        elif self.mode == "random":
            addr = random.getrandbits(30) << 2
        elif self.mode == "conflict":
            addr = ((random.choice(self.tags) << TAG_LO) | (self.index << INDEX_LO)
                    | (random.randrange(WORDS) << 2))
        else:
            addr = (self.hot + 4 * random.randrange(8)) & MASK32
        return addr


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def directed(dut):
    """Each basic case once, in a known order."""
    env = await setup(dut)
    cache_bytes = LINES * WORDS * 4
    a = 0x0000_1000 + 1 * WORDS * 4     # line 1, word 0
    b = 0x0000_1000 + 3 * WORDS * 4 + 4  # another line
    c = a + 5 * cache_bytes             # same index and offset as a, other tag
    await env.read(a)                         # cold miss: refill
    await env.read(a)                         # hit
    await env.read(a + 4 * (WORDS - 1))       # hit, last word of the line
    await env.write(a, 0x0000_00A5, 0b0001)   # write hit, one byte (SB)
    await env.read(a)                         # must see the new byte
    await env.write(a, 0x1234_5678)           # write hit, whole word
    await env.read(a)
    await env.write(b, 0xCAFE_F00D)           # write miss: memory only
    await env.read(b)                         # still a miss (no-write-allocate)
    await env.read(c)                         # conflict: evicts a
    await env.read(a)                         # miss again, evicts c
    await env.backdoor_and_flush(a)           # memory changes behind the cache
    await env.read(a)                         # miss, must return the new value
    await env.write(0xFFFF_FFFC, 0x0BAD_F00D)  # top of the address space
    await env.read(0xFFFF_FFFC)
    await env.read(0xFFFF_FFFC)
    await env.idle(3)
    env.check_counters()
    for key in ["read_hit", "read_miss", "write_hit", "write_miss", "eviction", "flush"]:
        assert env.stats[key] > 0, f"directed: {key} never happened"
    dut._log.info("directed OK: %s", env.stats)


@cocotb.test()
async def random_stream(dut):
    """Random streams with locality, flushes now and then, one reset halfway."""
    env = await setup(dut)
    stream = Stream()
    for i in range(1, N_REQ + 1):
        addr = stream.next_addr()
        if random.random() < 0.3:
            await env.write(addr, random.getrandbits(32), random.choice(BE_LIST))
        else:
            await env.read(addr)
        if random.random() < 0.3:
            await env.idle(random.randint(1, 3))
        if random.random() < 1 / 300:
            await env.backdoor_and_flush(env.last_addr)  # most likely cached
        if i == N_REQ // 2:
            await env.idle(1)  # a read hit is counted at the edge where it finishes
            env.check_counters()
            await env.reset()  # must invalidate everything and clear the counters
    await env.idle(3)
    env.check_counters()

    s = env.stats
    reads = s["read_hit"] + s["read_miss"]
    dut._log.info("%d requests, %d x %d words, max latency %d: read hit rate %.1f%%, %s, "
                  "hit_count %d miss_count %d (since the reset)",
                  N_REQ, LINES, WORDS, MAX_LAT, 100 * s["read_hit"] / reads, s,
                  int(dut.hit_count.value), int(dut.miss_count.value))
    # Coverage: make sure the interesting cases really happened.
    for key, value in s.items():
        assert value > 0, f"coverage hole: {key} never happened"


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl" / "dm_cache.vhd"

# (G_LINES, G_WORDS_PER_LINE, max memory latency)
CONFIGS = [
    (16, 4, 3),  # the default shape
    (4, 2, 1),   # tiny: lots of conflicts
    (8, 8, 6),   # long lines, slow memory
    (64, 4, 2),  # bigger cache: more hits
]


@pytest.mark.parametrize("lines,words,max_lat", CONFIGS)
def test_dm_cache(lines, words, max_lat):
    build_dir = HERE / "sim_build" / f"cocotb_l{lines}_w{words}_lat{max_lat}"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL],
        hdl_toplevel="dm_cache",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_dm_cache",
        hdl_toplevel="dm_cache",
        parameters={"G_LINES": lines, "G_WORDS_PER_LINE": words},
        extra_env={
            "G_LINES": str(lines),
            "G_WORDS_PER_LINE": str(words),
            "MAX_LAT": str(max_lat),
            "PYTHONPATH": str(HERE),
        },
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
