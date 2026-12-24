"""What the out-of-order core is waiting for: printed when a test hangs."""

from __future__ import annotations


def _v(h, name: str):
    try:
        return int(getattr(h, name).value)
    except (AttributeError, ValueError):
        return None


def _entry(table, n: int) -> int:
    """Entry n of an rv64_ooo_table."""
    banks = len(table.g_bank)
    return int(table.g_bank[n % banks].mem[n // banks].value)


def dump(dut) -> str:
    c = dut.g_ooo.u_core
    iq, lsu, f = c.u_iq, c.u_lsu, c.u_fetch
    show = lambda h, names: " ".join(  # noqa: E731
        f"{n}={'?' if (x := _v(h, n)) is None else format(x, 'x')}" for n in names.split())
    head = _v(c, "h0")
    out = [f"head: pc={_entry(c.u_t_pc, head):x} inst={_entry(c.u_t_raw, head):08x} " +
           " ".join(f"{n[3:]}={_v(c, n) >> head & 1}" for n in ("rb_done", "rb_sys", "rb_st", "rb_amo", "rb_fa")),
           "core: " + show(c, "rob_head rob_tail rb_done sy_v sy_st sy_fault ck_v preg_free sq_free "
                              "iq_space q_valid fire ex_v ex_rob irq_pending sp_lock dv_v "
                              "fa_pend redirect rb_rp old_v old_rob icache_inv_busy"),
           "lsu:  " + show(lsu, "a_v a_rob a_we a_amo a_ready a_sp a_exc need_walk pt_busy m1_v m2_v q_v q_rob "
                                "sq_head sq_cmt sq_tail st_req st_ack sp_busy sp_lock drained fl_req fl_busy"),
           "d$:   " + show(lsu, "rd_req rd_sent ur_req wr_req wr_burst"),
           "if:   " + show(f, "bus_req bus_addr")]
    n, pw = len(iq.v.value), len(c.d_new.value) // len(c.fire.value)
    get = lambda name, w: [_v(iq, name) >> (w * i) & ((1 << w) - 1) for i in range(n)]  # noqa: E731
    v, rob, cls, r1, r2, s1, s2, d = (get(a, b) for a, b in
                                      (("v", 1), ("rob", len(c.h0.value)), ("cls", 2), ("r1", 1), ("r2", 1),
                                       ("s1", pw), ("s2", pw), ("d", pw)))
    bits = {k: _v(iq, k) for k in ("st", "amo", "wt", "fl", "ad", "dd", "ho", "hd")}
    flags = lambda i: "".join(f" {k}" for k, b in bits.items() if cls[i] == 2 and b >> i & 1)  # noqa: E731
    for i in range(n):
        if v[i]:
            out.append(f"iq{i}: rob={rob[i]:x} cls={cls[i]}{flags(i)} s1=p{s1[i]}{'*' * r1[i]} s2=p{s2[i]}{'*' * r2[i]} d=p{d[i]}"
                       f" inst={_entry(c.u_t_raw, rob[i]):08x}")
    return "\n".join(out)
