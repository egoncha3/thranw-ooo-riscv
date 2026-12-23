"""pytest launcher for the module-level cocotb unit tests."""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "common"))

import sim  # noqa: E402

UNITS = [                                   # (toplevel, module, test filter)
    ("rv64_alu", "tb_alu", None),
    ("rv64_regfile", "tb_regfile", None),
    ("rv64_ooo_prf", "tb_ooo_prf", None),
    ("rv64_decode_tb", "tb_decode", None),
    ("rv64_lsu", "tb_lsu", None),
    ("rv64_branch_unit", "tb_branch", None),
    ("rv64_mul", "tb_muldiv", "mul_all_ops"),
    ("rv64_div", "tb_muldiv", "div_all_ops"),
    ("rv64_rvc_expand", "tb_rvc", None),
    ("rv64_bpu", "tb_bpu", None),
    ("rv64_uart", "tb_uart", None),
    ("rv64_plic", "tb_plic", None),
]


@pytest.mark.parametrize("toplevel,module,flt", UNITS, ids=[u[0] for u in UNITS])
def test_unit(toplevel, module, flt):
    sim.run_test(toplevel, module, sim.BUILD / "unit" / toplevel, test_filter=flt)
