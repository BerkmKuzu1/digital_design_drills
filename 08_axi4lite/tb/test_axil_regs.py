"""cocotb tests for axil_regs (AXI4-Lite register file).

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # only the cocotb tests
    make                 # VHDL testbench + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/

Pieces:
    AxiLiteMaster  our own small BFM: one coroutine per channel, random gaps,
                   random bready/rready. AW and W run independently, so
                   every order happens; AR does not wait for R.
    monitor()      watches all five channels, keeps a Python model of the
                   registers and checks every response. It never drives.

Timing rule (same as the VHDL testbench): drive on the FALLING edge, then
look once everything has settled (ReadOnly). The DUT acts on the RISING
edge, so a handshake seen at that point happens on the coming rising edge.
"""

import os
import random
from collections import deque
from pathlib import Path

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly
from cocotb_tools.runner import get_results, get_runner

ADDR_W = int(os.environ.get("G_ADDR_W", "5"))
NUM_REGS = int(os.environ.get("G_NUM_REGS", "4"))
NUM_SLOTS = 2 ** (ADDR_W - 2)
ID_SLOT = NUM_REGS
ID_VALUE = 0xA11E0008
OKAY, SLVERR = 0b00, 0b10


# ------------------------------------------------------------ reference model

class RegModel:
    """What the registers should contain, and what a read should return."""

    def __init__(self):
        self.regs = [0] * NUM_REGS

    def reset(self):
        self.regs = [0] * NUM_REGS

    def write(self, slot, data, strb):
        """Apply a write; return the expected bresp."""
        if slot >= NUM_REGS:
            return SLVERR  # ID register or unmapped: nothing changes
        for b in range(4):
            if strb >> b & 1:
                mask = 0xFF << (8 * b)
                self.regs[slot] = (self.regs[slot] & ~mask) | (data & mask)
        return OKAY

    def read(self, slot):
        """Return (expected rdata, expected rresp)."""
        if slot < NUM_REGS:
            return self.regs[slot], OKAY
        if slot == ID_SLOT:
            return ID_VALUE, OKAY
        return 0, SLVERR


def slot_of(addr):
    return addr >> 2


def random_addr():
    """Mostly the r/w registers, sometimes any slot; random byte offset."""
    slot = random.randrange(NUM_REGS) if random.random() < 0.75 else random.randrange(NUM_SLOTS)
    return slot * 4 + random.randrange(4)


def random_strb():
    pick = random.random()
    if pick < 0.3:
        return 0xF
    if pick < 0.4:
        return 0x0
    return random.randrange(16)


# --------------------------------------------------------------- master BFM

class AxiLiteMaster:
    """A small AXI4-Lite master. write()/read() only queue a request; the
    channel coroutines put it on the bus.  write_wait()/read_wait() also wait
    for the answer (for directed tests with one request at a time)."""

    def __init__(self, dut):
        self.dut = dut
        self.clk = dut.s_axi_aclk
        self.aw_q, self.w_q, self.ar_q = deque(), deque(), deque()
        self.gaps = True          # random idle cycles before each request
        self.ready_prob = None    # None = random stretches of backpressure
        self.b_resps, self.r_resps = [], []
        self.tasks = []

    # ---- start / stop (a reset kills everything in flight)
    def start(self):
        self.aw_q.clear(); self.w_q.clear(); self.ar_q.clear()
        d = self.dut
        self.tasks = [
            cocotb.start_soon(self._channel(self.aw_q, d.s_axi_awvalid, d.s_axi_awready, self._put_aw)),
            cocotb.start_soon(self._channel(self.w_q, d.s_axi_wvalid, d.s_axi_wready, self._put_w)),
            cocotb.start_soon(self._channel(self.ar_q, d.s_axi_arvalid, d.s_axi_arready, self._put_ar)),
            cocotb.start_soon(self._ready(d.s_axi_bvalid, d.s_axi_bready, self._got_b)),
            cocotb.start_soon(self._ready(d.s_axi_rvalid, d.s_axi_rready, self._got_r)),
        ]

    def stop(self):
        for t in self.tasks:
            t.cancel()
        self.tasks = []
        d = self.dut
        d.s_axi_awvalid.value = 0  # AXI: no valid during reset
        d.s_axi_wvalid.value = 0
        d.s_axi_arvalid.value = 0

    # ---- requests
    def write(self, addr, data, strb=0xF):
        self.aw_q.append(addr)
        self.w_q.append((data, strb))

    def read(self, addr):
        self.ar_q.append(addr)

    async def write_wait(self, addr, data, strb=0xF):
        n = len(self.b_resps)
        self.write(addr, data, strb)
        while len(self.b_resps) == n:
            await FallingEdge(self.clk)
        return self.b_resps[-1]

    async def read_wait(self, addr):
        n = len(self.r_resps)
        self.read(addr)
        while len(self.r_resps) == n:
            await FallingEdge(self.clk)
        return self.r_resps[-1]

    # ---- payload setters
    def _put_aw(self, addr):
        self.dut.s_axi_awaddr.value = addr

    def _put_w(self, item):
        self.dut.s_axi_wdata.value = item[0]
        self.dut.s_axi_wstrb.value = item[1]

    def _put_ar(self, addr):
        self.dut.s_axi_araddr.value = addr

    def _got_b(self):
        self.b_resps.append(int(self.dut.s_axi_bresp.value))

    def _got_r(self):
        self.r_resps.append((int(self.dut.s_axi_rdata.value), int(self.dut.s_axi_rresp.value)))

    def _gap(self):
        if not self.gaps:
            return 0
        pick = random.random()
        if pick < 0.4:
            return 0                     # back-to-back
        if pick < 0.9:
            return random.randint(1, 3)
        return random.randint(5, 12)

    async def _channel(self, queue, valid, ready, put):
        """Send the queued requests of one channel, one handshake each."""
        await FallingEdge(self.clk)
        while True:
            if not queue:
                valid.value = 0
                await FallingEdge(self.clk)
                continue
            item = queue.popleft()
            for _ in range(self._gap()):
                valid.value = 0
                await FallingEdge(self.clk)
            put(item)
            valid.value = 1
            # AXI: keep valid and the payload until the slave is ready
            while True:
                await ReadOnly()
                taken = ready.value == 1      # handshake on the coming rising edge
                await FallingEdge(self.clk)
                if taken:
                    break
            valid.value = 0                   # may be raised again right away (next loop)

    async def _ready(self, valid, ready, got):
        """Drive bready or rready at random and record the responses."""
        cycle = 0
        while True:
            await FallingEdge(self.clk)
            cycle += 1
            p = self.ready_prob
            if p is None:  # alternate heavy and light backpressure
                p = 0.8 if (cycle // 64) % 2 == 0 else 0.25
            ready.value = 1 if random.random() < p else 0
            await ReadOnly()
            if valid.value == 1 and ready.value == 1:
                got()


# ------------------------------------------------------------------ monitor

class Checker:
    """State of the monitor: model, requests in flight, counters."""

    def __init__(self):
        self.model = RegModel()
        self.aw = deque()     # (slot, cycle) of accepted write addresses
        self.w = deque()      # (data, strb, cycle) of accepted write data
        self.r_exp = deque()  # expected (rdata, rresp), oldest first
        self.b_exp = OKAY
        self.counting = False
        self.b_done = 0
        self.r_done = 0
        self.cov = dict(aw_first=0, w_first=0, together=0, partial_strb=0, empty_strb=0,
                        b_stall=0, r_stall=0, ar_waits=0, slverr_write=0, slverr_read=0,
                        id_read=0, reset_busy=0)


SIGNALS = ["aresetn", "awaddr", "awvalid", "awready", "wdata", "wstrb", "wvalid", "wready",
           "bresp", "bvalid", "bready", "araddr", "arvalid", "arready",
           "rdata", "rresp", "rvalid", "rready"]


async def monitor(dut, ck):
    prev = None
    cycle = 0
    while True:
        await FallingEdge(dut.s_axi_aclk)
        await ReadOnly()
        cycle += 1
        s = {name: int(getattr(dut, "s_axi_" + name).value) for name in SIGNALS}
        regs_out = int(dut.regs_out.value)

        if s["aresetn"] == 0:
            busy = (ck.aw or ck.w or ck.r_exp or s["bvalid"] or s["rvalid"]
                    or s["awvalid"] or s["wvalid"] or s["arvalid"])
            if ck.counting is False and prev is not None and busy:
                ck.cov["reset_busy"] += 1
            ck.model.reset()
            ck.aw.clear(); ck.w.clear(); ck.r_exp.clear()
            prev = s
            continue

        if prev is not None and prev["aresetn"] == 0:
            assert s["bvalid"] == 0 and s["rvalid"] == 0, "bvalid/rvalid not low right after reset"

        # 1. responses stay up, unchanged, until taken
        if prev is not None and prev["aresetn"] == 1:
            if prev["bvalid"] and not prev["bready"]:
                assert s["bvalid"] == 1, "bvalid dropped before bready"
                assert s["bresp"] == prev["bresp"], "bresp changed while waiting"
            if prev["rvalid"] and not prev["rready"]:
                assert s["rvalid"] == 1, "rvalid dropped before rready"
                assert (s["rdata"], s["rresp"]) == (prev["rdata"], prev["rresp"]), (
                    f"rdata/rresp changed while waiting for rready: "
                    f"0x{prev['rdata']:08x} -> 0x{s['rdata']:08x}")

        # 2. a new B response means the write happened on the last edge
        if s["bvalid"] and not (prev and prev["bvalid"]):
            assert ck.aw, "B response without a write address (AW)"
            assert ck.w, "B response without write data (W)"
            slot, aw_cycle = ck.aw.popleft()
            data, strb, w_cycle = ck.w.popleft()
            if aw_cycle < w_cycle:
                ck.cov["aw_first"] += 1
            elif w_cycle < aw_cycle:
                ck.cov["w_first"] += 1
            else:
                ck.cov["together"] += 1
            if strb == 0:
                ck.cov["empty_strb"] += 1
            elif strb != 0xF:
                ck.cov["partial_strb"] += 1
            ck.b_exp = ck.model.write(slot, data, strb)
            if ck.b_exp == SLVERR:
                ck.cov["slverr_write"] += 1
        if s["bvalid"]:
            assert s["bresp"] == ck.b_exp, f"bresp {s['bresp']}, expected {ck.b_exp}"

        # 3. regs_out always matches the model
        for i in range(NUM_REGS):
            got = (regs_out >> (32 * i)) & 0xFFFFFFFF
            assert got == ck.model.regs[i], (
                f"regs_out register {i} = 0x{got:08x}, model 0x{ck.model.regs[i]:08x}")

        # 4. handshakes on the coming rising edge
        if s["rvalid"] and s["rready"]:
            assert ck.r_exp, "R response without a read address (AR)"
            exp = ck.r_exp.popleft()
            assert (s["rdata"], s["rresp"]) == exp, (
                f"read: got 0x{s['rdata']:08x} resp {s['rresp']}, expected 0x{exp[0]:08x} resp {exp[1]}")
            ck.cov["slverr_read"] += s["rresp"] == SLVERR
            ck.cov["id_read"] += (s["rdata"], s["rresp"]) == (ID_VALUE, OKAY)
            ck.r_done += ck.counting
        if s["bvalid"] and s["bready"]:
            ck.b_done += ck.counting
        if s["awvalid"] and s["awready"]:
            ck.aw.append((slot_of(s["awaddr"]), cycle))
            assert len(ck.aw) <= 1, "slave took a second write address before the B response"
        if s["wvalid"] and s["wready"]:
            ck.w.append((s["wdata"], s["wstrb"], cycle))
            assert len(ck.w) <= 1, "slave took a second write data beat before the B response"
        if s["arvalid"] and s["arready"]:
            ck.r_exp.append(ck.model.read(slot_of(s["araddr"])))  # looked up on this edge

        ck.cov["b_stall"] += s["bvalid"] and not s["bready"]
        ck.cov["r_stall"] += s["rvalid"] and not s["rready"]
        ck.cov["ar_waits"] += s["arvalid"] and not s["arready"]
        prev = s


# ---------------------------------------------------------------- helpers

async def setup(dut):
    """Clock, idle inputs, reset. Returns (master, checker)."""
    cocotb.start_soon(Clock(dut.s_axi_aclk, 10, unit="ns").start())
    for name in ["awaddr", "awprot", "awvalid", "wdata", "wstrb", "wvalid", "bready",
                 "araddr", "arprot", "arvalid", "rready"]:
        getattr(dut, "s_axi_" + name).value = 0
    dut.s_axi_aresetn.value = 0
    ck = Checker()
    cocotb.start_soon(monitor(dut, ck))
    await ClockCycles(dut.s_axi_aclk, 5)
    await FallingEdge(dut.s_axi_aclk)
    dut.s_axi_aresetn.value = 1
    master = AxiLiteMaster(dut)
    master.start()
    return master, ck


async def reset_now(dut, master, cycles=3, when_busy=False):
    """Reset in the middle of whatever is going on. With when_busy, first
    wait until a write is in flight (awready low) and a read response is
    waiting (rvalid high), so the reset really hits both channels."""
    await FallingEdge(dut.s_axi_aclk)
    for _ in range(1000):
        if not when_busy or (dut.s_axi_awready.value == 0 and dut.s_axi_rvalid.value == 1):
            break
        await FallingEdge(dut.s_axi_aclk)
    else:
        assert False, "bus never busy enough for the mid-test reset"
    master.stop()
    dut.s_axi_aresetn.value = 0
    for _ in range(cycles):
        await FallingEdge(dut.s_axi_aclk)
    dut.s_axi_aresetn.value = 1
    master.start()


def regs_out_word(dut, i):
    return (int(dut.regs_out.value) >> (32 * i)) & 0xFFFFFFFF


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def random_traffic(dut):
    """Random writes/reads, random strobes, orders, gaps and backpressure,
    a reset in the middle of traffic; the monitor checks everything."""
    n_ops = 1000
    master, ck = await setup(dut)

    # traffic, then a reset while requests are in flight
    for _ in range(500):
        master.write(random_addr(), random.getrandbits(32), random_strb())
        master.read(random_addr())
    await ClockCycles(dut.s_axi_aclk, 300)
    await reset_now(dut, master, when_busy=True)
    assert int(dut.regs_out.value) == 0, "reset did not clear the registers"

    # counted traffic
    ck.counting = True
    for _ in range(n_ops):
        master.write(random_addr(), random.getrandbits(32), random_strb())
        master.read(random_addr())
    for _ in range(100 * n_ops):
        await FallingEdge(dut.s_axi_aclk)
        if ck.b_done == n_ops and ck.r_done == n_ops:
            break
    assert ck.b_done == n_ops and ck.r_done == n_ops, (
        f"TIMEOUT: {ck.b_done} writes, {ck.r_done} reads done of {n_ops}")

    dut._log.info("%d writes + %d reads OK, coverage %s", n_ops, n_ops, ck.cov)
    # Coverage: fail if an important case never happened.
    for key, count in ck.cov.items():
        if key == "slverr_read" and NUM_SLOTS == NUM_REGS + 1:
            continue  # no unmapped slot in this register map
        assert count > 0, f"coverage hole: {key} never happened"


@cocotb.test()
async def directed_edge_cases(dut):
    """Reset values, every WSTRB pattern, ID / unmapped slots, byte offsets,
    AW alone and W alone (no response!), long backpressure, reset clears."""
    master, ck = await setup(dut)
    master.gaps = False
    master.ready_prob = 1.0
    model = RegModel()

    # reset values of every slot
    for slot in range(NUM_SLOTS):
        assert await master.read_wait(4 * slot) == model.read(slot), f"slot {slot} after reset"

    # every strobe pattern on register 1
    for strb in range(16):
        data = random.getrandbits(32)
        assert await master.write_wait(4, data, strb) == OKAY
        model.write(1, data, strb)
        assert await master.read_wait(4) == model.read(1), f"wstrb {strb:04b}"
        assert regs_out_word(dut, 1) == model.regs[1]

    # the byte offset is ignored: address 4*k+3 is register k
    assert await master.write_wait(4 * 0 + 3, 0xCAFEF00D) == OKAY
    model.write(0, 0xCAFEF00D, 0xF)
    assert await master.read_wait(4 * 0 + 1) == (0xCAFEF00D, OKAY)

    # the ID register is read-only
    assert await master.write_wait(4 * ID_SLOT, 0x12345678) == SLVERR
    assert await master.read_wait(4 * ID_SLOT) == (ID_VALUE, OKAY)

    # unmapped slots (if this register map has any)
    for slot in range(ID_SLOT + 1, NUM_SLOTS):
        assert await master.write_wait(4 * slot, 0xFFFFFFFF) == SLVERR
        assert await master.read_wait(4 * slot) == (0, SLVERR)
    for i in range(NUM_REGS):
        assert regs_out_word(dut, i) == model.regs[i], "an error write changed a register"

    # AW alone: no response, no write, until W comes
    master.aw_q.append(8)
    await ClockCycles(dut.s_axi_aclk, 10)
    assert dut.s_axi_bvalid.value == 0, "B response with only AW"
    assert regs_out_word(dut, 2) == model.regs[2], "write happened with only AW"
    n = len(master.b_resps)
    master.w_q.append((0x0BADBEEF, 0xF))
    while len(master.b_resps) == n:
        await FallingEdge(dut.s_axi_aclk)
    model.write(2, 0x0BADBEEF, 0xF)
    assert master.b_resps[-1] == OKAY and regs_out_word(dut, 2) == 0x0BADBEEF

    # W alone: same
    master.w_q.append((0x600DCAFE, 0x3))
    await ClockCycles(dut.s_axi_aclk, 10)
    assert dut.s_axi_bvalid.value == 0, "B response with only W"
    n = len(master.b_resps)
    master.aw_q.append(8)
    while len(master.b_resps) == n:
        await FallingEdge(dut.s_axi_aclk)
    model.write(2, 0x600DCAFE, 0x3)
    assert regs_out_word(dut, 2) == model.regs[2]

    # long backpressure: responses must wait (the monitor checks they stay stable)
    master.ready_prob = 0.0
    master.write(12, 0x87654321)
    master.read(4)
    await ClockCycles(dut.s_axi_aclk, 20)
    assert dut.s_axi_bvalid.value == 1 and dut.s_axi_rvalid.value == 1
    assert int(dut.s_axi_rdata.value) == model.regs[1]
    master.ready_prob = 1.0
    model.write(3, 0x87654321, 0xF)
    await ClockCycles(dut.s_axi_aclk, 5)
    assert dut.s_axi_bvalid.value == 0 and dut.s_axi_rvalid.value == 0

    # reset clears every register
    await reset_now(dut, master)
    master.gaps = False
    assert int(dut.regs_out.value) == 0, "reset did not clear the registers"
    assert await master.read_wait(4) == (0, OKAY)


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl" / "axil_regs.vhd"

# (G_ADDR_W, G_NUM_REGS)
CONFIGS = [
    (5, 4),  # 8 slots: 4 r/w, ID, 3 unmapped
    (4, 3),  # 4 slots: 3 r/w, ID, nothing unmapped
]


@pytest.mark.parametrize("addr_w,num_regs", CONFIGS)
def test_axil_regs(addr_w, num_regs):
    build_dir = HERE / "sim_build" / f"cocotb_a{addr_w}_n{num_regs}"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL],
        hdl_toplevel="axil_regs",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_axil_regs",
        hdl_toplevel="axil_regs",
        parameters={"G_ADDR_W": addr_w, "G_NUM_REGS": num_regs},
        extra_env={
            "G_ADDR_W": str(addr_w),
            "G_NUM_REGS": str(num_regs),
            "PYTHONPATH": str(HERE),
        },
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
