#!/usr/bin/env python3
"""Mutation check: prove the test suite catches realistic pipeline bugs.

Each mutation copies rtl/ to a temp dir, applies one textual change, and
runs the core + compliance tests against it. A mutation is "killed" when at
least one test fails. Every mutation should be killed.

The test that caught each one is remembered in mutation_kills.json and tried
first next time.

Usage:  python3 scripts/mutation_check.py [-k NAME] [--files F,...] [-n CPUS] [--shard I/N] [--full]
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# name: (file, original text, mutated text)
MUTATIONS = {
    # ------------------------------------------------------ out-of-order core
    "ooo_decode_second_slot_lost": (
        "rv64_ooo_core.sv",
        "begin st_v[i] = q_valid[i+k]; st_all[i] = q_all[i+k]; end",
        "begin st_v[i] = q_valid[i+k]; st_all[i] = q_all[i]; end",
    ),
    "ooo_decode_survives_redirect": (
        "rv64_ooo_core.sv",
        "    else if (redirect) q_valid <= '0;\n",
        "",
    ),
    "ooo_decode_takes_twice": (
        "rv64_ooo_core.sv",
        "assign pop = (n_off > 2'(W) - n_stay) ? 2'(W) - n_stay : n_off;",
        "assign pop = (n_off > 2'(W) - n_stay) ? 2'd0 : n_off;",
    ),
    "ooo_decode_marker_in_slot1_ignored": (
        "rv64_ooo_core.sv",
        "|| q_refetch[g] || (q_fault[g] != 2'd0);",
        "|| (g == 0 && (q_refetch[g] || (q_fault[g] != 2'd0)));"),
    "ooo_decode_fault_address_lost": (
        "rv64_ooo_core.sv",
        "assign n_ptgt[0]    = (n_fault[0] != 2'd0) ? n_ftval : n_ptgt0;",
        "assign n_ptgt[0]    = n_ptgt0;"),
    # ---- what is known a cycle ahead: readiness, permission, banks, ages, whether the ROB is empty
    "ooo_iq_answer_about_new_load_lost": (
        'rv64_ooo_iq.sv',
        "      lg  <= ln_go;\n",
        "      lg  <= 1'b0;\n"),
    "ooo_iq_dispatch_ready_for_new_load_wrong": (
        'rv64_ooo_iq.sv',
        "rq_g[i]  <= (d_r1[k] || dt1[k]) && (",
        "rq_g[i]  <= ("),
    "ooo_dispatched_load_passes_atomic": (
        'rv64_ooo_iq.sv',
        '(d_st[k] || (!at && (!d_wait[k] || !sta)))',
        '(d_st[k] || (!d_wait[k] || !sta))'),
    "ooo_dispatched_load_ignores_wait": (
        'rv64_ooo_iq.sv',
        '(d_st[k] || (!at && (!d_wait[k] || !sta)))',
        '(d_st[k] || !at)'),
    "ooo_dispatched_atomic_of_same_group_missed": (
        'rv64_ooo_iq.sv',
        'at  = at  || d_amo[k];',
        'at  = at;'),
    "ooo_dispatched_atomic_passes_load": (
        'rv64_ooo_iq.sv',
        'd_clr[k] = !any || (!d_amo[k] && (',
        'd_clr[k] = !any || (('),
    "ooo_operand_stays_in_bypass": (
        "rv64_ooo_iq.sv",
        "b1_n[g] = {1'b0, b1[g][4], b1[g][2:0]};",
        "b1_n[g] = b1[g];"),
    "ooo_load_hit_read_from_bank_too_early": (
        "rv64_ooo_iq.sv",
        "if (l2[g] && ld_hit) b2_n[g] = {2'b10, LB};",
        "if (l2[g] && ld_hit) b2_n[g] = {2'b01, LB};"),
    "ooo_dispatch_misses_last_cycles_bank": (
        "rv64_ooo_core.sv",
        "        if (wq_v[w] && wq_tag[w] == d_s1[g]) d_b1[g] = {1'b0, WF[w], WB[3*w +: 3]};\n",
        ""),
    "ooo_dispatch_misses_this_cycles_bank": (
        "rv64_ooo_core.sv",
        "        if (wk_v[w] && wk_tag[w] == d_s2[g]) d_b2[g] = {WF[w], !WF[w], WB[3*w +: 3]};\n",
        ""),
    "ooo_late_load_read_from_bypass": (
        'rv64_ooo_core.sv',
        "8'b1110_0111 : 8'b0110_0111",
        "8'b1111_0111 : 8'b0111_0111"),
    "ooo_head_valid_misses_dispatch": (
        'rv64_ooo_core.sv',
        "head_valid <= !flush && (hv_n || fire != '0);",
        "head_valid <= !flush && hv_n;"),
    "ooo_head_valid_after_last_commit": (
        'rv64_ooo_core.sv',
        "    if (commit[W-1]) hv_n = (rob_head + (RW+1)'(W)) != rob_tail;\n",
        "    if (commit[W-1]) hv_n = 1'b1;\n"),
    "ooo_mulh_unsigned": (
        'rv64_ooo_core.sv',
        "assign mx_bx = {(x0_f3[1:0] == 2'b01) && mx_b[63], mx_b};",
        "assign mx_bx = {1'b0, mx_b};"),
    # ---- load/store unit: two places in the AGU, forwarding by position, results formatted early
    "ooo_agu_places_out_of_step": (
        'rv64_ooo_lsu.sv',
        "      else if (ot_kill) wp <= !rp;               // (its place is free again, and the next one)\n",
        ""),
    "ooo_agu_other_place_not_squashed": (
        'rv64_ooo_lsu.sv',
        "if ((rp == 1'(g)) ? a_gone : a_sq_k[g]) as_v[g] <= 1'b0;",
        "if ((rp == 1'(g)) ? a_gone : 1'b0) as_v[g] <= 1'b0;"),
    "ooo_store_head_registers_swapped": (
        'rv64_ooo_lsu.sv',
        "(SW-1)'(hx[0] && g == 0)",
        "(SW-1)'(1'b0)"),
    "ooo_ages_ignore_wrap": (
        'rv64_ooo_lsu.sv',
        "(sq_past[i] == sq_past[j]) ? (j > i) : sq_past[i];",
        "(j > i);"),
    "ooo_covered_load_waits_for_line_too": (
        'rv64_ooo_lsu.sv',
        "assign dc_wait = dc_wait0 && !fw_block && !covered;",
        "assign dc_wait = dc_wait0 && !fw_block;"),
    "ooo_blocked_load_hits": (
        'rv64_ooo_lsu.sv',
        "assign dc_hit  = dc_hit0 && !fw_block;",
        "assign dc_hit  = dc_hit0;"),
    "ooo_partly_covered_load_never_misses": (
        'rv64_ooo_lsu.sv',
        "((sq_hit == '0) || (m1_stay && !cov_q));",
        "(sq_hit == '0);"),
    "ooo_result_from_refill_beat_lost": (
        "rv64_dcache.sv",
        'if (ldq && ld_byp && !ld_fwm[b]) ',
        "if (1'b0 && ld_byp && !ld_fwm[b]) "),
    "ooo_fmt_sign_of_half": (
        'rv64_ldfmt.sv',
        "(funct3[1:0] == 2'd1) ? b1[7] : b3[7];",
        "b3[7];"),
    "ooo_fmt_sign_from_wrong_source": (
        'rv64_ldfmt.sv',
        "assign ms  = one || (",
        "assign ms  = 1'b1 || ("),
    "ooo_fmt_byte_mask": (
        'rv64_ldfmt.sv',
        "assign m1 = mask[{lo[2:1], 1'b1}];",
        "assign m1 = mask[lo];"),
    # ---- fetch: the page is compared before it is known, instructions are expanded before their place is
    # (the parcels carry the I-TLB's verdict, too: they would still be faults. checks.sv sees it)
    "ooo_itlb_entry_without_permission_hits": (
        'rv64_fetch.sv',
        "it_eh[g] && ok && pn[19]",
        "it_eh[g] && pn[19]"),
    "ooo_fetch_hits_outside_ram": (
        'rv64_fetch.sv',
        "ok && pn[19] && pn[19:16] != 4'hF;",
        "ok;"),
    "ooo_fetch_physical_with_high_bits": (
        'rv64_fetch.sv',
        "assign pg_sel[TE]           = !itrans && pc[63:32] == 32'b0 &&",
        "assign pg_sel[TE]           = !itrans &&"),
    "ooo_mul_takes_load_too_early": (
        'rv64_ooo_iq.sv',
        ' & (r3 | w3 | t3) & ~(kmul & (t1 | t2));',
        ' & (r3 | w3 | t3);'),
    "ooo_mispredict_leaves_ex": (
        "rv64_ooo_core.sv",
        "assign x0_live   = x0_v && !flush && !(kill && x0_age > kill_age);",
        "assign x0_live   = x0_v && !flush;"),
    "ooo_mispredict_squashes_older_in_ex": (
        "rv64_ooo_core.sv",
        "assign x0_live   = x0_v && !flush && !(kill && x0_age > kill_age);",
        "assign x0_live   = x0_v && !flush && !kill;"),
    "ooo_branch_done_before_redirect": (
        "rv64_ooo_core.sv",
        "if (x0_wr && !x0_cf) ",
        "if (x0_wr) "),
    "ooo_iq_slot1_not_after_slot0": (
        "rv64_ooo_iq.sv",
        "assign there[k] = there[k-1] | fr[k-1];",
        "assign there[k] = v;"),
    "ooo_iq_age_of_former_entry": (
        "rv64_ooo_iq.sv",
        "older[g] & ~(there[W-1] & ~v) & ~fr[W-1];",
        "older[g] & ~fr[0];"),
    "ooo_iq_load_in_lookup_forgotten": (
        "rv64_ooo_iq.sv",
        'assign h1[g]    = l1[g] && ln_hold;',
        "assign h1[g]    = 1'b0;"),
    "ooo_iq_load_left_lookup": (
        "rv64_ooo_iq.sv",
        'assign h2[g]    = l2[g] && ln_hold;',
        'assign h2[g]    = l2[g];'),
    "ooo_iq_dispatch_misses_load_entering_lookup": (
        "rv64_ooo_iq.sv",
        'l1_g[i] <= dt1[k];',
        "l1_g[i] <= 1'b0;"),
    "ooo_iq_dispatch_misses_load_staying_in_lookup": (
        "rv64_ooo_iq.sv",
        'assign dh1[k] = ln_hold && ld_tag == d_s1[k];',
        "assign dh1[k] = 1'b0;"),
    "ooo_iq_hit_doesnt_wake": (
        "rv64_ooo_iq.sv",
        "assign w1[g]    = (m1 != '0) || (l1[g] && ld_hit);",
        "assign w1[g]    = (m1 != '0);"),
    "ooo_iq_wakes_without_result": (
        "rv64_ooo_iq.sv",
        "pk_v[0] && pk_ok[0] && (pk[0] & fast) != '0};",
        "pk_v[0] && pk_ok[0]};"),
    "ooo_iq_mul_wait_ignored": (
        "rv64_ooo_iq.sv",
        "!(kmul[g] && p0_wait[1]) && ",
        ""),
    "ooo_dispatch_misses_last_wakeup": (
        "rv64_ooo_core.sv",
        "assign m1[w] = (wk_v[w] && wk_tag[w] == d_s1[g]) || (wq_v[w] && wq_tag[w] == d_s1[g]);",
        "assign m1[w] = (wk_v[w] && wk_tag[w] == d_s1[g]);"),
    "ooo_store_address_missed_by_waiting_load": (
        "rv64_ooo_lsu.sv",
        "      else if (sq_wr[g]) sq_same[g] <= wr_same;\n",
        ""),
    "ooo_store_address_always_matches_waiting_load": (
        "rv64_ooo_lsu.sv",
        "sq_same[g] <= wr_same;",
        "sq_same[g] <= 1'b1;"),
    "ooo_lookup_compares_walk_with_agu_address": (
        "rv64_ooo_lsu.sv",
        "assign nx_dw   = pt_req ? pt_addr[31:3] : pa[31:3];",
        "assign nx_dw   = pa[31:3];"),
    "ooo_ren_slot1_rs1_stale": (
        "rv64_ooo_rename.sv",
        "begin rs1_p[i] = got[j]; d1 = 1'b1; end",
        "d1 = 1'b1;",
    ),
    "ooo_ren_slot1_rs2_stale": (
        "rv64_ooo_rename.sv",
        "begin rs2_p[i] = got[j]; d2 = 1'b1; end",
        "d2 = 1'b1;",
    ),
    "ooo_ren_slot1_old_stale": (
        "rv64_ooo_rename.sv",
        "        if (rd_we[j] && rd[j] == ad) old_p[i] = got[j];\n",
        "",
    ),
    "ooo_ren_ck_includes_slot1": (
        "rv64_ooo_rename.sv",
        "    ck_rat_n  = rat_n[0];\n",
        "    ck_rat_n  = rat_n[1];\n",
    ),
    "ooo_ren_ck_head_includes_slot1": (
        "rv64_ooo_rename.sv",
        "    ck_head_n = head_n[0];\n",
        "    ck_head_n = head_n[1];\n",
    ),
    "ooo_ren_ck_misses_slot1": (
        "rv64_ooo_rename.sv",
        "begin ck_rat_n = rat_n[i]; ck_head_n = head_n[i]; ck_rd_n",
        "begin ck_rat_n = rat_n[i-1]; ck_head_n = head_n[i]; ck_rd_n",
    ),
    "ooo_copy_source_rewritten": (
        'rv64_ooo_rename.sv',
        "if (rd_we[i] && rd[i] == AW'(of)) begin rd_n",
        "if (1'b0) begin rd_n"),
    "ooo_copy_source_rewritten_by_the_one_before": (
        'rv64_ooo_rename.sv',
        'rs1_p[i] = k1 ? w1 : m1;  ',
        'rs1_p[i] = m1;  '),
    "ooo_copy_source_rewritten_by_the_one_before_rs2": (
        'rv64_ooo_rename.sv',
        'rs2_p[i] = k2 ? w2 : m2;  ',
        'rs2_p[i] = m2;  '),
    "ooo_copy_root_when_source_is_new": (
        'rv64_ooo_rename.sv',
        '((d1 || k1) ? a1',
        '((k1) ? a1'),
    "ooo_copy_root_when_source_was_rewritten": (
        'rv64_ooo_rename.sv',
        '((d1 || k1) ? a1',
        '((d1) ? a1'),
    "ooo_copy_root_when_source_is_new_rs2": (
        'rv64_ooo_rename.sv',
        '((d2 || k2) ? a2',
        '((k2) ? a2'),
    "ooo_copy_root_when_source_was_rewritten_rs2": (
        'rv64_ooo_rename.sv',
        '((d2 || k2) ? a2',
        '((d2) ? a2'),
    "ooo_copy_back_into_its_source": (
        'rv64_ooo_rename.sv',
        'assign bk    = !cp[i] || os == ad[4:0];',
        'assign bk    = !cp[i];'),
    "ooo_copy_never": (
        'rv64_ooo_rename.sv',
        'assign bk    = !cp[i] || os == ad[4:0];',
        "assign bk    = 1'b1;"),
    "ooo_copy_wrong_operand": (
        'rv64_ooo_rename.sv',
        'assign cu[i] = bk ? got[i] : cp2[i] ? rs2_p[i] : rs1_p[i];',
        'assign cu[i] = bk ? got[i] : rs1_p[i];'),
    "ooo_copy_not_restored": (
        'rv64_ooo_rename.sv',
        'rd_q <= ck_rd[rs_id];',
        'rd_q <= rd_q;'),
    "ooo_copy_source_not_restored": (
        'rv64_ooo_rename.sv',
        'of_q <= ck_of[rs_id];',
        'of_q <= of_q;'),
    "ooo_copy_checkpoint_of_slot0": (
        'rv64_ooo_rename.sv',
        'ck_rd_n = rd_n[i]; ck_of_n = of_n[i];',
        'ck_rd_n = rd_n[i-1]; ck_of_n = of_n[i-1];'),
    "ooo_copy_checkpoint_too_new": (
        'rv64_ooo_rename.sv',
        '    ck_rd_n   = rd_n[0];\n    ck_of_n   = of_n[0];',
        '    ck_rd_n   = rd_n[1];\n    ck_of_n   = of_n[1];'),
    "ooo_copy_kept_by_a_flush": (
        'rv64_ooo_rename.sv',
        "          of_q[i] <= 5'(i);\n        end\n",
        '          of_q[i] <= of_q[i];\n        end\n'),
    "ooo_copy_map_kept_by_a_flush": (
        'rv64_ooo_rename.sv',
        'rd_q[i] <= arat[i];',
        'rd_q[i] <= rd_q[i];'),
    "ooo_copy_not_dispatched": (
        'rv64_ooo_rename.sv',
        "rd_nx = rd_n[i]; of_nx = of_n[i];",
        "rd_nx = rd_n[W-1]; of_nx = of_n[W-1];"),
    "ooo_ren_not_dispatched": (
        'rv64_ooo_rename.sv',
        "rat_nx = rat_n[i];",
        "rat_nx = rat_n[W-1];"),
    "ooo_ren_head_not_dispatched": (
        'rv64_ooo_rename.sv',
        "head_nx = head_n[i];",
        "head_nx = head_n[W-1];"),
    "ooo_copy_any_addi": (
        'rv64_ooo_core.sv',
        "n_inst[g][6:0] == 7'h13 && n_inst[g][31:20] == 12'd0",
        "n_inst[g][6:0] == 7'h13 && n_inst[g][31:21] == 11'd0"),
    "ooo_copy_any_operation": (
        'rv64_ooo_core.sv',
        "n_cp[g]   = n_inst[g][14:12] == 3'd0 &&",
        "n_cp[g]   = !n_inst[g][14] &&"),
    "ooo_copy_sub_too": (
        'rv64_ooo_core.sv',
        "n_inst[g][31:25] == 7'd0 && n_inst[g][19:15] == 5'd0)",
        "n_inst[g][29:25] == 5'd0 && n_inst[g][19:15] == 5'd0)"),
    "ooo_copy_add_too": (
        'rv64_ooo_core.sv',
        "n_inst[g][31:25] == 7'd0 && n_inst[g][19:15] == 5'd0)",
        "n_inst[g][31:25] == 7'd0 && n_inst[g][19:16] == 4'd0)"),
    "ooo_copy_into_x0": (
        'rv64_ooo_core.sv',
        " && n_inst[g][11:7] != 5'd0 && (",
        ' && ('),
    "ooo_copy_decode_copy_rewritten": (
        'rv64_ooo_core.sv',
        'assign still[j] = n_inst[1][11:7] != n_inst[0][11:7] && ',
        'assign still[j] = '),
    "ooo_copy_decode_source_rewritten": (
        'rv64_ooo_core.sv',
        ' && n_inst[1][11:7] != cp_rs[0]; end',
        '; end'),
    "ooo_copy_decode_not_a_copy": (
        'rv64_ooo_core.sv',
        'assign h1[j] = n_cp[j] && ',
        'assign h1[j] = '),
    "ooo_copy_decode_not_a_copy_rs2": (
        'rv64_ooo_core.sv',
        'assign h2[j] = n_cp[j] && ',
        'assign h2[j] = '),
    "ooo_copy_decode_never": (
        'rv64_ooo_core.sv',
        'if (h1[j] && still[j])',
        "if (1'b0)"),
    "ooo_ren_commit_order": (
        "rv64_ooo_rename.sv",
        "    for (int k = 0; k < W; k++)\n      for (int i = 0; i < NA; i++) if (c_we[k]",
        "    for (int k = W - 1; k >= 0; k--)\n      for (int i = 0; i < NA; i++) if (c_we[k]",
    ),
    "ooo_ren_frees_new_register": (
        "rv64_ooo_rename.sv",
        "ring[i] <= c_old[k];",
        "ring[i] <= c_new[k];",
    ),
    "ooo_ren_flush_leaks_registers": (
        'rv64_ooo_rename.sv',
        '        head <= chead;',
        '        head <= head;'),
    "ooo_ren_flush_keeps_rat": (
        'rv64_ooo_rename.sv',
        '        rat  <= arat;',
        '        rat  <= rat;'),
    "ooo_ren_restore_leaks_registers": (
        'rv64_ooo_rename.sv',
        'head <= ck_head[rs_id];',
        'head <= head;'),
    "ooo_ren_x0_written": (
        "rv64_ooo_core.sv",
        "assign d_rdwe[g] = ((d_reg_we[g] && (d_rd[g] != 5'd0)) ||",
        "assign d_rdwe[g] = ((d_reg_we[g]) ||"),
    "ooo_iq_miss_not_cancelled": (
        "rv64_ooo_iq.sv",
        "(q_r3 || p != 0)) || ld_hit;",
        "(q_r3 || p != 0)) || 1'b1;"),
    "ooo_iq_load_bypass_lost": (
        'rv64_ooo_iq.sv',
        'assign i_s1_ld[p] = !q_r1;',
        "assign i_s1_ld[p] = 1'b0;"),
    "ooo_iq_kill_misses_issuing": (
        'rv64_ooo_iq.sv',
        '!flush && !(kill && q_young);',
        '!flush;'),
    "ooo_iq_kill_keeps_entries": (
        'rv64_ooo_iq.sv',
        '~(young & {ENTRIES{kill}})',
        "{ENTRIES{1'b1}}"),
    "ooo_iq_kill_hits_branch_too": (
        'rv64_ooo_iq.sv',
        'assign young[g] = age[g] > kill_age;',
        "assign young[g] = age[g] != 5'd31;"),
    "ooo_iq_flush_keeps_entries": (
        "rv64_ooo_iq.sv",
        "& {ENTRIES{!flush}}) | v_new;",
        ") | v_new;"),
    "ooo_iq_divider_busy_ignored": (
        "rv64_ooo_iq.sv",
        "!(kdiv[g] && p0_wait[0]) && ",
        ""),
    "ooo_iq_two_go_to_one_slot": (
        "rv64_ooo_iq.sv",
        "assign fr[2][i] = !v[i] && nb[i][1] && !nb[i][2];",
        "assign fr[2][i] = !v[i] && nb[i][0] && !nb[i][2];",
    ),
    "ooo_dispatch_misses_wakeup": (
        'rv64_ooo_core.sv',
        "assign d_r1[g] = (prdy[d_s1[g]] || m1 != '0) &&",
        'assign d_r1[g] = prdy[d_s1[g]] &&'),
    "ooo_dispatch_slot1_dep_ready": (
        "rv64_ooo_core.sv",
        "m1 != '0) && !dp[0]",
        "m1 != '0)",
    ),
    "ooo_ready_not_cleared": (
        'rv64_ooo_core.sv',
        "prdy[d_new[s]] <= 1'b0;",
        'prdy[d_new[s]] <= prdy[d_new[s]];'),
    "ooo_rob_overflows": (
        "rv64_ooo_core.sv",
        "assign ok = (rob_free > (RW+1)'(g)) &&",
        "assign ok = (rob_free > (RW+1)'(g) || g == 0) &&",
    ),
    "ooo_rob_overflows_slot1": (
        "rv64_ooo_core.sv",
        "assign ok = (rob_free > (RW+1)'(g)) &&",
        "assign ok = (rob_free > (RW+1)'(g > 1 ? 1 : g)) &&",
    ),
    "ooo_sq_overflows": (
        "rv64_ooo_core.sv",
        "sq_free >= (SW+1)'(u_st[g])",
        "1'b1",
    ),
    "ooo_checkpoints_overflow": (
        "rv64_ooo_core.sv",
        "(ck_free_v && !u_cf2[g])",
        "!u_cf2[g]",
    ),
    "ooo_two_branches_one_checkpoint": (
        "rv64_ooo_core.sv",
        "(ck_free_v && !u_cf2[g])",
        "ck_free_v",
    ),
    "ooo_checkpoint_leaks_resolved": (
        'rv64_ooo_core.sv',
        "if (y0_v) ck_v[y0_rck] <= 1'b0;",
        ''),
    "ooo_checkpoint_leaks_squashed": (
        'rv64_ooo_core.sv',
        'ck_v <= ck_v & ~ck_young;',
        'ck_v <= ck_v;'),
    "ooo_dispatch_past_system": (
        "rv64_ooo_core.sv",
        "assign room[g]  = q_valid[g] && (!sy_v || (sy_bg && !d_sys[g])) && ok;",
        "assign room[g]  = q_valid[g] && ok;",
    ),
    "ooo_system_survives_squash": (
        'rv64_ooo_core.sv',
        'else if (flush || (kill && sy_young) || sy_commit) begin',
        'else if (flush || sy_commit) begin'),
    "ooo_system_dies_with_younger": (
        'rv64_ooo_core.sv',
        'else if (flush || (kill && sy_young) || sy_commit) begin',
        'else if (flush || kill || sy_commit) begin'),
    "ooo_csr_all_behind": (
        'rv64_ooo_core.sv',
        "sy_bg      <= d_bg[0] && !d_wait[0];",
        "sy_bg      <= d_csr[0] && !d_wait[0];"),
    "ooo_csr_never_alone": (
        'rv64_ooo_core.sv',
        "sy_bg      <= d_bg[0] && !d_wait[0];",
        "sy_bg      <= d_bg[0];"),
    "ooo_csr_change_ignored": (
        'rv64_ooo_core.sv',
        "assign sy_chg = sy_chk && (sy_env != sy_env_q);",
        "assign sy_chg = 1'b0;"),
    "ooo_csr_change_always": (
        'rv64_ooo_core.sv',
        "assign sy_chg = sy_chk && (sy_env != sy_env_q);",
        "assign sy_chg = sy_chk;"),
    "ooo_csr_change_sum_forgotten": (
        'rv64_ooo_core.sv',
        "assign sy_env = {d_priv, sum, mxr, fs_off};",
        "assign sy_env = {d_priv, 1'b0, mxr, fs_off};"),
    "ooo_csr_change_mxr_forgotten": (
        'rv64_ooo_core.sv',
        "assign sy_env = {d_priv, sum, mxr, fs_off};",
        "assign sy_env = {d_priv, sum, 1'b0, fs_off};"),
    "ooo_csr_change_fs_forgotten": (
        'rv64_ooo_core.sv',
        "assign sy_env = {d_priv, sum, mxr, fs_off};",
        "assign sy_env = {d_priv, sum, mxr, 1'b0};"),
    "ooo_csr_change_seen_late": (
        'rv64_ooo_core.sv',
        "assign c_hold   = fa_pend || sy_chk; ",
        "assign c_hold   = fa_pend; "),
    "ooo_csr_change_wrong_pc": (
        'rv64_ooo_core.sv',
        "else if (sy_chg)   redirect_pc = sy_seq;",
        "else if (sy_chg)   redirect_pc = sy_pc;"),
    "ooo_csr_change_wrong_checkpoint": (
        'rv64_ooo_core.sv',
        "else if (sy_chg)        {bp_rec_after, bp_rec_ck} = {sy_after, sy_ck};",
        "else if (1'b0)          {bp_rec_after, bp_rec_ck} = {sy_after, sy_ck};"),
    "ooo_csr_wrong_entry_waits": (
        'rv64_ooo_core.sv',
        "assign lw_set   = sy_chk ? sy_pc[DPW:1] : hpc[DPW:1];",
        "assign lw_set   = hpc[DPW:1];"),
    "ooo_csr_port_taken": (
        'rv64_ooo_core.sv',
        "sy_commit = !sy_fencei && !p3_busy;",
        "sy_commit = !sy_fencei;"),
    "ooo_csr_operand_early": (
        'rv64_ooo_core.sv',
        "!sy_got && !sy_rd && prdy[sy_s1];",
        "!sy_got && !sy_rd;"),
    "ooo_csr_operand_late": (
        'rv64_ooo_core.sv',
        "!sy_got && !sy_rd && prdy[sy_s1];",
        "!sy_got && !sy_rd && prdy[sy_s1] && sy_head;"),
    "ooo_store_port_not_paused": (
        'rv64_ooo_iq.sv',
        "ready[g] && st[g] && !ga[g] && !sa_hold;",
        "ready[g] && st[g] && !ga[g];"),
    "ooo_line_any_size": (
        'rv64_ooo_lsu.sv',
        "assign sq_dw[g]   = sq_be[g] == 8'hFF && !sq_nop[g];",
        'assign sq_dw[g]   = !sq_nop[g];'),
    "ooo_line_other_line": (
        'rv64_ooo_lsu.sv',
        "sq_addr[g][1:0] == sq_addr[P1][1:0] + 2'd1 &&",
        "1'b1 &&"),
    "ooo_line_three": (
        'rv64_ooo_lsu.sv',
        'sq_next[N1] && sq_next[N2] && sq_next[N3];',
        'sq_next[N1] && sq_next[N2];'),
    "ooo_line_not_committed": (
        'rv64_ooo_lsu.sv',
        "assign st_full = st_line && (sq_cmt - sq_head) >= (SW+1)'(4);",
        'assign st_full = st_line;'),
    "ooo_line_waits_for_ever": (
        'rv64_ooo_lsu.sv',
        "assign st_soon = st_line && !st_full && st_late != 3'd7;",
        'assign st_soon = st_line && !st_full;'),
    "ooo_line_waits_too_early": (
        'rv64_ooo_lsu.sv',
        "else if (drained)           st_late",
        "else if (1'b0)              st_late"),
    "ooo_line_never_waits": (
        'rv64_ooo_lsu.sv',
        "assign st_soon = st_line && !st_full && st_late != 3'd7;",
        "assign st_soon = 1'b0;"),
    "ooo_line_asked_for": (
        "rv64_ooo_lsu.sv",
        'sq_skip[g] <= (COH == 0 && sq_line[g]) || in_line;',
        'sq_skip[g] <= in_line;'),
    "ooo_dcache_new_line_not_valid": (
        'rv64_dcache.sv',
        'valid[go_idx] <= go_new;',
        "valid[go_idx] <= 1'b0;"),
    "ooo_dcache_new_line_needs_mshr": (
        "rv64_dcache.sv",
        'assign p1_ok = (free_v || (p1_new && COH == 0)) &&',
        'assign p1_ok = free_v &&'),
    "ooo_dcache_new_line_fetched_too": (
        'rv64_dcache.sv',
        'if (go && !go_new) begin',
        'if (go) begin'),
    "ooo_dcache_new_line_for_a_load": (
        "rv64_dcache.sv",
        'assign go_new   = COH == 0 && p1_new && !go0;',
        'assign go_new   = COH == 0 && p1_new;'),
    "ooo_dcache_new_line_for_a_prefetch": (
        "rv64_dcache.sv",
        "assign p1_new = st_full && idle && !pf_turn;",
        "assign p1_new = st_full && idle;"),
    "ooo_atomic_starts_later": (
        "rv64_ooo_lsu.sv",
        ".sp_soon    (sp_soon),",
        ".sp_soon    (1'b0),"),
    "ooo_cbo_starts_early": (
        "rv64_ooo_lsu.sv",
        "!a_fence && a_cbo == '0 && sp_turn;",
        "!a_fence && sp_turn;"),
    "ooo_atomic_not_asked_for": (
        'rv64_ooo_lsu.sv',
        '.hp_req     (hp_req || am_ask),',
        '.hp_req     (hp_req),'),
    "ooo_atomic_asks_for_prefetch": (
        'rv64_ooo_lsu.sv',
        '.hp_line    (am_ask ? am_line : hp_line),',
        '.hp_line    (hp_line),'),
    "ooo_atomic_passes_same": (
        'rv64_ooo_lsu.sv',
        "!fn_wait && am_hit == '0 && !a_leave;",
        "!fn_wait && !a_leave;"),
    "ooo_atomic_rl_ignored": (
        'rv64_ooo_lsu.sv',
        "a_amo && !a_fence && !a_rl && a_cbo",
        "a_amo && !a_fence && a_cbo"),
    "ooo_atomic_passes_fence": (
        'rv64_ooo_lsu.sv',
        "!fn_wait && am_hit == '0 && !a_leave;",
        "am_hit == '0 && !a_leave;"),
    "ooo_atomic_waits_for_all": (
        'rv64_ooo_lsu.sv',
        "(drained || am_pass) && !m1_v",
        "drained && !m1_v"),
    "ooo_fence_mark_never_ends": (
        'rv64_ooo_lsu.sv',
        "end else if (sq_head == fn_sq) begin",
        "end else if (drained) begin"),
    "ooo_atomic_hit_range": (
        'rv64_ooo_lsu.sv',
        "assign am_hit[g] = {1'b0, pos} < n_cmt &&",
        "assign am_hit[g] = {1'b0, pos} + 1'b1 < n_cmt &&"),
    "ooo_dcache_atomic_bank_taken": (
        'rv64_dcache.sv',
        "if (!amo_clash) state <= S_DONE;",
        "state <= S_DONE;"),
    "ooo_dcache_sc_twice": (
        'rv64_dcache.sv',
        "end else if (sp_amo_op == AMO_SC && !amo_clash) begin",
        "end else if (sp_amo_op == AMO_SC) begin"),
    "ooo_system_before_older_done": (
        'rv64_ooo_core.sv',
        'assign sy_head  = head_valid && (sy_rob == h0);',
        "assign sy_head  = 1'b1;"),
    "ooo_kill_squashes_branch": (
        'rv64_ooo_core.sv',
        "rob_tail <= rob_head + {1'b0, kill_age} + 1'b1;",
        "rob_tail <= rob_head + {1'b0, kill_age};"),
    "ooo_wrong_target_not_noticed": (
        'rv64_ooo_core.sv',
        '(x0_next != x0_pred)',
        '(x0_taken != x0_pt)'),
    "ooo_exception_survives_squash": (
        'rv64_ooo_core.sv',
        "    end else if (kill && ex_age > kill_age) begin\n      ex_v <= 1'b0;\n",
        "    end else if (1'b0) begin\n      ex_v <= 1'b0;\n"),
    "ooo_younger_exception_first": (
        'rv64_ooo_core.sv',
        'lsu_exc && (!ex_v || ag_age < ex_age)',
        'lsu_exc && !ex_v'),
    "ooo_commits_faulting_slot1": (
        "rv64_ooo_core.sv",
        "hw_v[g] && rb_done[n] && !(ex_v && ex_rob == n) && !rb_rp[n];",
        "hw_v[g] && rb_done[n] && !(ex_v && ex_rob == n && g == 0) && !rb_rp[n];",
    ),
    "ooo_irq_splits_special": (
        'rv64_ooo_core.sv',
        'head_valid && !sp_lock && !c_hold &&',
        'head_valid && !c_hold &&'),
    "ooo_irq_hides_false_jump": (
        'rv64_ooo_core.sv',
        '!sp_lock && !c_hold &&',
        '!sp_lock &&'),
    "ooo_false_jump_ignored": (
        'rv64_ooo_core.sv',
        'q_pt[s] && !d_cf[s] && !d_sys[s];',
        "1'b0;"),
    "ooo_false_jump_slot1_ignored": (
        "rv64_ooo_core.sv",
        "c_ok[g-1] && ok && !rb_fa[h0] && !rb_fa[n];",
        "c_ok[g-1] && ok && !rb_fa[h0];",
    ),
    "ooo_false_jump_with_slot1": (
        "rv64_ooo_core.sv",
        "c_ok[g-1] && ok && !rb_fa[h0] && !rb_fa[n];",
        "c_ok[g-1] && ok && !rb_fa[n];",
    ),
    "ooo_false_jump_on_system": (
        'rv64_ooo_core.sv',
        'sy_sfence || satp_wr || sy_pt);',
        'sy_sfence || satp_wr);'),
    "ooo_satp_no_refetch": (
        'rv64_ooo_core.sv',
        'sy_sfence || satp_wr || sy_pt);',
        'sy_sfence || sy_pt);'),
    "ooo_satp_no_tlb_flush": (
        'rv64_ooo_core.sv',
        'assign tlb_flush  = sy_commit && (sy_sfence || satp_wr);',
        'assign tlb_flush  = sy_commit && sy_sfence;'),
    "ooo_div_result_after_squash": (
        'rv64_ooo_core.sv',
        "if (flush || (kill && dv_age > kill_age)) dv_dead <= 1'b1;",
        "if (flush) dv_dead <= 1'b1;"),
    "ooo_div_result_after_flush": (
        'rv64_ooo_core.sv',
        "if (flush || (kill && dv_age > kill_age)) dv_dead <= 1'b1;",
        "if (kill && dv_age > kill_age) dv_dead <= 1'b1;"),
    "ooo_div_loses_write_port": (
        "rv64_ooo_core.sv",
        "dv_ready && (dv_dead || !(mu_v || fp_v));",
        "dv_ready;"),
    "ooo_div_wakes_too_early": (
        "rv64_ooo_core.sv",
        "assign d_fast[g]  = d_rdwe[g] && !d_kind[g][0] && !d_kind[g][1] && !d_fp[g];",
        "assign d_fast[g]  = d_rdwe[g] && !d_kind[g][1] && !d_fp[g];"),
    "ooo_mul_wakes_too_early": (
        "rv64_ooo_core.sv",
        "assign d_fast[g]  = d_rdwe[g] && !d_kind[g][0] && !d_kind[g][1] && !d_fp[g];",
        "assign d_fast[g]  = d_rdwe[g] && !d_kind[g][0] && !d_fp[g];"),
    "ooo_instret_counts_one": (
        "rv64_ooo_core.sv",
        "(ones(commit)),",
        "({1'b0, commit[0]}),",
    ),
    "ooo_bp_recovers_wrong_group_state": (
        'rv64_ooo_core.sv',
        '= {y0_after, y0_ck};\n  end',
        "= {y0_after, y0_ck + 1'b1};\n  end"),
    "ooo_bp_outcome_not_applied": (
        'rv64_ooo_core.sv',
        'assign bp_rec_apply = kill;',
        "assign bp_rec_apply = 1'b0;"),
    "ooo_bp_trap_keeps_history": (
        'rv64_ooo_core.sv',
        'else if (flush)         {bp_rec_after, bp_rec_ck} = hck;',
        "else if (1'b0)          {bp_rec_after, bp_rec_ck} = hck;"),
    "ooo_prf_no_write_through": (
        "rv64_ooo_prf.sv",
        "v = v | (s[BW] ? wr[w]",
        "v = v | (1'b0 ? wr[w]"),
    "ooo_prf_write_through_wrong_port": (
        'rv64_ooo_prf.sv',
        "s = {1'b1, BW'(w)};",
        "s = {1'b1, BW'(0)};"),
    "ooo_prf_write_through_any_write": (
        "rv64_ooo_prf.sv",
        "if (we_q[w] && wa_q[w] == ra[r]) s",
        "if (we_q[w]) s"),
    "ooo_prf_write_through_ignores_we": (
        "rv64_ooo_prf.sv",
        "if (we_q[w] && wa_q[w] == ra[r]) s",
        "if (wa_q[w] == ra[r]) s"),
    "ooo_prf_p0_written_through": (
        "rv64_ooo_prf.sv",
        "we_q[w] <= we[w] && wa[w] != '0;",
        "we_q[w] <= we[w];"),
    "ooo_prf_lvt_stuck": (
        'rv64_ooo_prf.sv',
        "lvt[i] <= BW'(w);",
        "lvt[i] <= '0;"),
    "ooo_prf_lvt_ignores_port3": (
        'rv64_ooo_prf.sv',
        "if (we[w] && wa[w] == PW'(i)) lvt",
        "if (we[w] && w != 3 && wa[w] == PW'(i)) lvt"),
    "ooo_prf_lvt_port0_does_not_take_back": (
        'rv64_ooo_prf.sv',
        "if (we[w] && wa[w] == PW'(i)) lvt",
        "if (we[w] && w != 0 && wa[w] == PW'(i)) lvt"),
    "ooo_prf_lvt_ignores_we": (
        'rv64_ooo_prf.sv',
        "if (we[w] && wa[w] == PW'(i)) lvt",
        "if (wa[w] == PW'(i)) lvt"),
    "ooo_prf_reads_wrong_bank": (
        'rv64_ooo_prf.sv',
        '      assign s = src[r];',
        "      assign s = src[r] ^ (BW+1)'(1);"),
    "ooo_prf_bank_of_other_read_port": (
        'rv64_ooo_prf.sv',
        ': q[64*(NW*r + w) +: 64]);',
        ': q[64*(NW*(r ^ 1) + w) +: 64]);'),
    "ooo_load_passes_atomic": (
        'rv64_ooo_iq.sv',
        "((todo & amo & older[g]) == '0)",
        "1'b1"),
    "ooo_wait_prediction_ignored": (
        'rv64_ooo_iq.sv',
        "(!wt[g] || (todo & st & older[g]) == '0)",
        "1'b1"),
    "ooo_load_never_leaves_queue": (
        'rv64_ooo_iq.sv',
        "    if (lk_done)               gone[lk_ix] = 1'b1;\n",
        ''),
    "ooo_stport_viol_missed": (
        "rv64_ooo_lsu.sv",
        "vq_v    <= {b_go, a_go_st};",
        "vq_v    <= {1'b0, a_go_st};"),
    "ooo_stport_viol_blames_older": (
        "rv64_ooo_lsu.sv",
        "vq_v[p] && (age > vq_age[p]) &&",
        "vq_v[p] && (p == 1 || age > vq_age[p]) &&"),
    "ooo_stport_data_in_same_cycle_lost": (
        "rv64_ooo_lsu.sv",
        "assign vs_done[p] = vq_v[p] && sq_dv[vq_ix[p]];",
        "assign vs_done[p] = vq_v[p] && sq_dv[vq_ix[p]] && !sd_v;"),
    "ooo_stport_done_without_data": (
        "rv64_ooo_lsu.sv",
        "assign vs_done[p] = vq_v[p] && sq_dv[vq_ix[p]];",
        "assign vs_done[p] = vq_v[p] && (p == 1 || sq_dv[vq_ix[p]]);"),
    "ooo_stport_done_not_reported": (
        "rv64_ooo_lsu.sv",
        "assign vs_done[p] = vq_v[p] && sq_dv[vq_ix[p]];",
        "assign vs_done[p] = vq_v[p] && p == 0 && sq_dv[vq_ix[p]];"),
    "ooo_stport_same_against_leaving_load": (
        "rv64_ooo_lsu.sv",
        "(b_pa[31:3] == (nx_sel ? nx_dw : m1_addr[31:3]))",
        "(b_pa[31:3] == m1_addr[31:3])"),
    "ooo_stport_same_against_agu_load": (
        "rv64_ooo_lsu.sv",
        "(b_pa[31:3] == (nx_sel ? nx_dw : m1_addr[31:3]))",
        "(b_pa[31:3] == nx_dw)"),
    "ooo_stport_misaligned": (
        'rv64_ooo_lsu.sv',
        'assign b_ok = !b_mis && ',
        'assign b_ok = '),
    "ooo_stport_not_allowed": (
        'rv64_ooo_lsu.sv',
        'bt_hit && b_perm && !bt_nc',
        'bt_hit && !bt_nc'),
    "ooo_stport_not_cached": (
        'rv64_ooo_lsu.sv',
        'bt_hit && b_perm && !bt_nc',
        'bt_hit && b_perm'),
    "ooo_stport_not_canonical": (
        'rv64_ooo_lsu.sv',
        '(dtrans ? b_canon && bt_hit',
        '(dtrans ? bt_hit'),
    "ooo_stport_device": (
        'rv64_ooo_lsu.sv',
        "b_pa[31] && b_pa[31:28] != 4'hF &&",
        "1'b1 &&"),
    "ooo_stport_high_address": (
        'rv64_ooo_lsu.sv',
        ": b_va[63:PA_W] == '0);",
        ": 1'b1);"),
    "ooo_stport_base_from_load": (
        "rv64_ooo_lsu.sv",
        "b_base = (b_op1 & {64{b_o1[0]}}) | (ld_val & {64{b_o1[1]}});",
        "b_base = (b_op1 & {64{b_o1[0]}});"),
    "ooo_stport_uncached_mark_kept": (
        'rv64_ooo_lsu.sv',
        "          sq_nop[i]  <= 1'b0;\n",
        ''),
    "ooo_stport_wakeup_not_cancelled": (
        'rv64_ooo_iq.sv',
        "(sma != '0) && (!sa_s1_ld || ld_hit)",
        "(sma != '0)"),
    "ooo_stport_issues_squashed": (
        'rv64_ooo_iq.sv',
        "!flush && !(kill && (ao & young) != '0);",
        '!flush;'),
    "ooo_stport_retry_forever": (
        'rv64_ooo_iq.sv',
        "ga[sa_aix] <= 1'b1;",
        ''),
    "ooo_stport_retry_stays_away": (
        'rv64_ooo_iq.sv',
        "fl[sa_aix] <= 1'b0; ga",
        'ga'),
    "ooo_stport_takes_first_port_too": (
        'rv64_ooo_iq.sv',
        ' && ready[g] && clr[g] && (!st[g] || ga[g]);',
        ' && ready[g] && clr[g];'),
    "ooo_stport_several_at_once": (
        'rv64_ooo_iq.sv',
        "assign ao[g]  = sma[g] && ((sma & older[g]) == '0);",
        "assign ao[g]  = sma[g];"),
    "ooo_violation_missed": (
        "rv64_ooo_lsu.sv",
        "vq_v    <= {b_go, a_go_st};",
        "vq_v    <= {b_go, 1'b0};"),
    "ooo_store_data_in_same_cycle_lost": (
        "rv64_ooo_lsu.sv",
        "assign sd_done = sd_v && sq_av[sd_ix];",
        "assign sd_done = sd_v && sq_av[sd_ix] && !(vq_v[0] && vq_ix[0] == sd_ix);"),
    "ooo_violation_blames_older_loads": (
        "rv64_ooo_lsu.sv",
        "vq_v[p] && (age > vq_age[p]) &&",
        "vq_v[p] && (p == 0 || age > vq_age[p]) &&"),
    "ooo_forward_from_unknown_address": (
        "rv64_ooo_lsu.sv",
        "sq_hit[g] = m1_v && sq_old[g] && sq_av[g] &&",
        "sq_hit[g] = m1_v && sq_old[g] &&"),
    "ooo_walk_for_younger": (
        'rv64_ooo_lsu.sv',
        'assign pt_look  = !iw_req && !(a_old && a_sq == sq_cmt);',
        'assign pt_look  = !iw_req && !(a_sq == sq_cmt);'),
    "ooo_agu_blocked_by_younger": (
        'rv64_ooo_lsu.sv',
        'assign a_retry = a_live &&',
        "assign a_retry = 1'b0 && a_live &&"),
    "ooo_lookup_blocked_by_younger": (
        "rv64_ooo_lsu.sv",
        "assign m1_back  = m1_v &&",
        "assign m1_back  = 1'b0 && m1_v &&"),
    "ooo_violation_committed_slot1": (
        "rv64_ooo_core.sv",
        "hw_v[g] && rb_done[n] && !(ex_v && ex_rob == n) && !rb_rp[n];",
        "hw_v[g] && rb_done[n] && !(ex_v && ex_rob == n) && !(rb_rp[n] && g == 0);",
    ),
    "ooo_violation_flag_sticks": (
        'rv64_ooo_core.sv',
        "          rb_rp[d_rob[s]]   <= 1'b0;\n",
        ''),
    "ooo_violation_skips_load": (
        'rv64_ooo_core.sv',
        'else if (rp_take)  redirect_pc = hpc;',
        'else if (rp_take)  redirect_pc = fa_pc;'),
    "ooo_violation_not_learnt": (
        'rv64_ooo_core.sv',
        "if (rp_take || sy_chg) lw_tab[lw_set] <= 1'b1;",
        "if (sy_chg) lw_tab[lw_set] <= 1'b1;"),
    "ooo_walk_sees_wrong_path_store": (
        'rv64_ooo_lsu.sv',
        'assign pt_look  = !iw_req && !(a_old && a_sq == sq_cmt);',
        'assign pt_look  = !iw_req && !a_old;'),
    "ooo_walk_uses_stale_queue_position": (
        "rv64_ooo_lsu.sv",
        "sq_old <= nx_sel ? (pt_req ? old_c : old_a) : m1_ptw ? old_c : old_m;",
        "sq_old <= nx_sel ? old_a : old_m;"),
    "ooo_walk_result_for_next_access": (
        'rv64_ooo_lsu.sv',
        "if (a_kill || pt_done) pt_own <= 1'b0;",
        "if (pt_done) pt_own <= 1'b0;"),
    "ooo_walk_fault_sticks": (
        'rv64_ooo_lsu.sv',
        "if (a_kill || a_leave)      walk_q <= 1'b0;",
        "if (a_leave)                walk_q <= 1'b0;"),
    "ooo_walk_fill_after_sfence": (
        'rv64_ooo_lsu.sv',
        "if (tlb_flush)         pt_nofill <= 1'b1;",
        ''),
    "ooo_sq_keeps_squashed": (
        'rv64_ooo_lsu.sv',
        'else if (kill) sq_tail <= kill_sq;',
        ''),
    "ooo_sq_flush_keeps_stores": (
        'rv64_ooo_lsu.sv',
        'if (flush)     sq_tail <= sq_cmt;',
        'if (flush)     sq_tail <= sq_tail;'),
    "ooo_forward_from_younger": (
        "rv64_ooo_lsu.sv",
        "sq_hit[g] = m1_v && sq_old[g] && sq_av[g] &&",
        "sq_hit[g] = m1_v && sq_av[g] &&"),
    "ooo_forward_oldest_store": (
        'rv64_ooo_lsu.sv',
        '(sq_past[i] == sq_past[j]) ? (j > i) : sq_past[i];',
        '(sq_past[i] == sq_past[j]) ? (j < i) : sq_past[j];'),
    "ooo_uncached_store_written_twice": (
        'rv64_ooo_lsu.sv',
        'assign st_req  = (sq_head != sq_cmt) && !hs_nop[hx[0]];',
        'assign st_req  = (sq_head != sq_cmt);'),
    "ooo_store_data_forgotten": (
        'rv64_ooo_iq.sv',
        'gone = st & ad_n & dd_n;',
        'gone = st & ad_n;'),
    "ooo_load_ignores_missing_store_data": (
        'rv64_ooo_lsu.sv',
        "assign fw_block = (sq_nd != '0);",
        "assign fw_block = 1'b0;"),
    "ooo_store_done_without_data": (
        "rv64_ooo_lsu.sv",
        "assign vs_done[p] = vq_v[p] && sq_dv[vq_ix[p]];",
        "assign vs_done[p] = vq_v[p] && (p == 0 || sq_dv[vq_ix[p]]);"),
    "ooo_store_done_without_address": (
        "rv64_ooo_lsu.sv",
        "assign sd_done = sd_v && sq_av[sd_ix];",
        "assign sd_done = sd_v;"),
    "ooo_store_data_one_lane": (
        'rv64_ooo_lsu.sv',
        'sd_data = {8{sd_op[7:0]}};',
        "sd_data = {56'b0, sd_op[7:0]};"),
    "ooo_store_data_loses_bypass": (
        "rv64_ooo_lsu.sv",
        "sd_op = (sd_val & {64{sd_o[0]}}) | (ld_val & {64{sd_o[1]}});",
        "sd_op = (sd_val & {64{sd_o[0]}});"),
    "ooo_uncached_store_stale_data": (
        'rv64_ooo_lsu.sv',
        'sp_wdata <= a_amo ? st_wdata : sq_data[ax];',
        'sp_wdata <= st_wdata;'),
    "ooo_store_data_flag_not_cleared": (
        "rv64_ooo_lsu.sv",
        "if (sq_new[i]) begin sq_av[i] <= 1'b0; sq_dv[i] <= 1'b0; end",
        "if (sq_new[i]) sq_av[i] <= 1'b0;",
    ),
    "ooo_store_address_flag_not_cleared": (
        "rv64_ooo_lsu.sv",
        "if (sq_new[i]) begin sq_av[i] <= 1'b0; sq_dv[i] <= 1'b0; end",
        "if (sq_new[i]) sq_dv[i] <= 1'b0;",
    ),
    "ooo_miss_forgets_forwarded_bytes": (
        'rv64_ooo_lsu.sv',
        'q_data[i] <= merge(q_fill[i], q_data[i], q_mask[i]);',
        'q_data[i] <= q_fill[i];'),
    "ooo_missed_load_survives_squash": (
        'rv64_ooo_lsu.sv',
        "if (q_young[i]) q_v[i] <= 1'b0;",
        ''),
    "ooo_squashed_load_starts_waiting": (
        "rv64_ooo_lsu.sv",
        "q_v[i]    <= m1_v && !m1_kill && dc_wait;",
        "q_v[i]    <= m1_v && dc_wait;"),
    "ooo_lmq_overflows": (
        'rv64_ooo_lsu.sv',
        'assign miss_ok = lq_room && (',
        'assign miss_ok = ('),
    "ooo_special_speculative": (
        'rv64_ooo_lsu.sv',
        '!sp_busy && head_valid && (a_rob == rob_head) &&',
        'head_valid &&'),
    "ooo_special_passes_stores": (
        'rv64_ooo_lsu.sv',
        '(drained || am_pass) && !m1_v && !m2_v && !pt_busy &&',
        '!m1_v && !m2_v && !pt_busy &&'),
    "ooo_special_beside_walk": (
        'rv64_ooo_lsu.sv',
        '!m2_v && !pt_busy &&',
        '!m2_v &&'),
    "ooo_special_as_walk_ends": (
        "rv64_ooo_lsu.sv",
        "!m2_v && !pt_busy && !pt_done;",
        "!m2_v && !pt_busy;"),
    "ooo_flush_beside_walk": (
        'rv64_ooo_lsu.sv',
        '!sp_busy && !pt_busy) fl_busy',
        '!sp_busy) fl_busy'),
    "ooo_agu_loses_bypass": (
        "rv64_ooo_lsu.sv",
        "        as_1[g]  <= as_v1[g];                    // the bypass is there for one cycle\n",
        ""),
    "ooo_late_load_overrides_hit": (
        'rv64_ooo_lsu.sv',
        'assign late_ok   = late_ptw || !m2_reg;',
        "assign late_ok   = 1'b1;"),
    "ooo_squashed_access_faults": (
        'rv64_ooo_lsu.sv',
        'assign exc_v   = a_live && a_exc;',
        'assign exc_v   = a_v && a_exc;'),
    "ooo_late_load_no_wakeup": (
        'rv64_ooo_lsu.sv',
        'assign wk_v[1]   = late_v &&',
        "assign wk_v[1]   = 1'b0 && late_v &&"),
    # ------------------------------------ store buffer, misses in flight
    "dc_passed_beat_waited_for": (
        'rv64_dcache.sv',
        'assign ld_early = p0_mm && m_got[{p0_mid, ld_off}];',
        "assign ld_early = 1'b0;"),
    "dc_bypass_any_beat": (
        'rv64_dcache.sv',
        '(fill_mshr == p0_mid) && (fill_beat == ld_off);',
        '(fill_mshr == p0_mid);'),
    "dc_bypass_any_mshr": (
        'rv64_dcache.sv',
        'assign ld_byp   = p0_mm && fill_valid && (fill_mshr == p0_mid) &&',
        'assign ld_byp   = p0_mm && fill_valid &&'),
    "dc_store_hits_evicted_line": (
        "rv64_dcache.sv",
        "(ldq && p0_h == '0 && !p0_mm && p0_idx == p1_idx && (p0_vw & p1_h & ~p0_prot) != '0);",
        "1'b0;"),
    "dc_store_loses_bank": (
        'rv64_dcache.sv',
        'assign st_clash = (fill_valid && fill_beat == st_addr[4:3]) ||',
        "assign st_clash = 1'b0 ||"),
    "dc_reads_line_being_written_back": (
        "rv64_dcache.sv",
        'assign rd_req = m_v & ~m_sent & ~m_wb & ~m_hold;',
        'assign rd_req = m_v & ~m_sent & ~m_hold;'),
    # (No bug: a store's miss, or a whole line, that starts while the line's old copy is still in the write-back queue. The
    # read waits for that anyway (dc_reads_line_being_written_back), and writes go to memory in the order of the queue.
    # checks.sv has both halves as invariants, test_ooo_whole_lines[again] brings the case about)
    "dc_writeback_buffer_overwritten": (
        "rv64_dcache.sv",
        "(p0_vw & p0_pw) == '0 && (!p0_vd || !(wb_full || pr_full));",
        "(p0_vw & p0_pw) == '0;"),
    "dc_evicts_way_being_refilled": (
        "rv64_dcache.sv",
        "assign p0_ok = free_v && !p0_mm && (p0_vw & p0_prot) == '0 && (p0_vw & p0_pw) == '0 &&",
        "assign p0_ok = 1'b1 &&"),
    "dc_store_miss_steals_read_port": (
        "rv64_dcache.sv",
        '&& !go0 && (!p1_vd || !ldq);',
        '&& !go0;'),
    "dc_second_miss_same_line": (
        'rv64_dcache.sv',
        'assign p0_ok = free_v && !p0_mm &&',
        'assign p0_ok = free_v &&'),
    "dc_special_before_misses_done": (
        'rv64_dcache.sv',
        "end else if (sp_req && m_v == '0 && (wb_v",
        "end else if (sp_req && (wb_v"),
    "sb_oldest_store_wins": (
        'rv64_dmem.sv',
        '    for (int i = 0; i < SB_DEPTH; i++)\n      for (int b = 0; b < 8; b++)',
        '    for (int i = SB_DEPTH - 1; i >= 0; i--)\n      for (int b = 0; b < 8; b++)'),
    "sb_not_searched": (
        'rv64_dmem.sv',
        '&& (sb_addr[ix] == lk_addr[31:3]);',
        "&& 1'b0;"),
    "sb_covered_ignores_bytes": (
        'rv64_dmem.sv',
        "assign covered      = ((lk_be & ~fw_mask) == 8'b0);",
        "assign covered      = (fw_mask != 8'b0);"),
    "sb_overflows": (
        'rv64_dmem.sv',
        '|| (m1_st && sb_full) ||',
        '||'),
    "sb_atomic_passes_stores": (
        'rv64_dmem.sv',
        "&& !m2_sp_done && (sb_cnt == '0) &&",
        '&& !m2_sp_done &&'),
    "lmq_forgets_forwarded_bytes": (
        'rv64_dmem.sv',
        'q_data[i] <= merge(fill_data, q_data[i], q_mask[i]);',
        'q_data[i] <= fill_data;'),
    "lmq_takes_any_beat": (
        'rv64_dmem.sv',
        '&& fill_mshr == q_mshr[i] && fill_beat == q_beat[i])',
        '&& fill_mshr == q_mshr[i])'),
    "lmq_takes_any_mshr": (
        'rv64_dmem.sv',
        '&& fill_mshr == q_mshr[i] && fill_beat == q_beat[i])',
        '&& fill_beat == q_beat[i])'),
    "lmq_overflows": (
        'rv64_dmem.sv',
        '.ld_miss_ok (lmq_free_v && !covered),',
        '.ld_miss_ok (!covered),'),
    "late_load_overwrites_younger": (
        "rv64_core.sv",
        "lq_over[m2_lid] <= m2_over && !m2a_fld;",
        "lq_over[m2_lid] <= 1'b0;"),
    "late_source_not_waited_for": (
        'rv64_core.sv',
        'assign ex_opwait = (ex0_valid && (pend[ex0_rs1] || pend[ex0_rs2] ||',
        'assign ex_opwait = (ex0_valid && (pend[ex0_rs1] ||'),
    "late_dest_not_waited_for": (
        "rv64_core.sv",
        "pend[ex0_rs2] || ((ex0_reg_we || ex0_fi) && pend[ex0_rd]))) ||",
        "pend[ex0_rs2])) ||"),
    "late_lane1_not_waited_for": (
        'rv64_core.sv',
        '                     (ex1_valid && (pend[ex1_rs1] || pend[ex1_rs2] || (ex1_reg_we && pend[ex1_rd])));',
        "                     1'b0;"),
    "late_write_drops_lane0": (
        "rv64_core.sv",
        "assign take0      = (late_reg || fi_valid) && !m2a_wr;",
        "assign take0      = (late_reg || fi_valid);"),
    "illegal_cbo_walks_too": (
        "rv64_core.sv",
        "!mem_misaligned && !priv_illegal;",
        "!mem_misaligned && !fp_illegal;"),
    "late_pte_ignored": (
        'rv64_core.sv',
        '!mem_stall && !m2_late) || ptw_late;',
        '!mem_stall) || ptw_late;'),
    "biu_beats_shared_between_ids": (
        'rv64_biu.sv',
        'assign d_rbeat      = d_cnt[d_rid];',
        'assign d_rbeat      = d_cnt[0];'),
    "biu_address_not_held": (
        'rv64_biu.sv',
        'held    <= m_axi_arvalid && !m_axi_arready;',
        "held    <= 1'b0;"),
    # ------------------------------------------- predictor checkpoints
    "ck_top_entry_not_repaired": (
        'rv64_bpu.sv',
        "if (r_top == RAS_PW'(i))              ras[i] <= r_tos;",
        "if (r_top == RAS_PW'(i))              ras[i] <= ras[i];"),
    "ck_call_not_applied": (
        'rv64_bpu.sv',
        'assign rec_push = rec_apply && is_call;',
        "assign rec_push = 1'b0;"),
    "ck_return_not_applied": (
        'rv64_bpu.sv',
        "assign rec_pop  = rec_apply && is_ret && (r_cnt != '0);",
        "assign rec_pop  = 1'b0;"),
    "ck_younger_not_freed": (
        'rv64_bpu.sv',
        "if (rec_valid)  ck_tail <= ck_head + {1'b0, rec_dist} + 1'b1;",
        "if (1'b0)       ck_tail <= ck_head + {1'b0, rec_dist} + 1'b1;"),
    "ck_never_released": (
        'rv64_bpu.sv',
        'if (rel_valid)  ck_head',
        "if (1'b0)       ck_head"),
    "ck_overrun_when_full": (
        'rv64_bpu.sv',
        "assign ck_full = ((ck_tail - ck_head) == (CK_IW+1)'(CKPTS));",
        "assign ck_full = 1'b0;"),
    "bp_straddler_updates_history": (
        'rv64_fetch.sv',
        'assign spec_valid = push && !fpush && !pend;',
        'assign spec_valid = push && !fpush;'),
    "bp_lane1_wrong_checkpoint": (
        'rv64_fetch.sv',
        'assign q_ck1      = g_ck[gb];',
        'assign q_ck1      = g_ck[ga];'),
    "bp_lane1_recovers_as_lane0": (
        "rv64_core.sv",
        "bp_from1 ? ex1_ck    : ex0_ck;",
        "ex0_ck;"),
    "bp_trap_applies_outcome": (
        'rv64_core.sv',
        'assign bp_rec_apply = (mispredict0 || (ex_c1 && mispredict1)) && bp_upd_valid;',
        'assign bp_rec_apply = ex_redirect;'),
    "bp_outcome_never_applied": (
        'rv64_core.sv',
        'assign bp_rec_apply = (mispredict0 || (ex_c1 && mispredict1)) && bp_upd_valid;',
        "assign bp_rec_apply = 1'b0;"),
    # ------------------------------------------------ privilege / Sv39
    "superpage_ppn_not_composed": (
        'rv64_tlb.sv',
        "(el == 2'd1) ? {ep[19:9],  vpn[8:0]}  : ep;",
        "(el == 2'd1) ? ep : ep;"),
    "tlb_flush_ignored": (
        'rv64_tlb.sv',
        "valid <= flush_pg ? valid & ~drop : '0;",
        'valid <= valid;'),
    "tlb_page_beside_superpage": (
        'rv64_tlb.sv',
        "(el != 2'd0 || fill_level != 2'd0 || ev[8:0]  == fill_vpn[8:0]);",
        "(el != 2'd0 || ev[8:0]  == fill_vpn[8:0]);"),
    "tlb_vpn1_ignored": (
        'rv64_tlb.sv',
        "(el == 2'd2 || ev[17:9] == vpn[17:9]) &&",
        "(1'b1) &&"),
    "perm_ignores_sum": (
        'rv64_pte_perm.sv',
        '!(priv == PRV_S && (acc == ACC_X || !sum))',
        '!(priv == PRV_S && acc == ACC_X)'),
    "perm_ignores_mxr": (
        'rv64_pte_perm.sv',
        '(r || (mxr && x))',
        'r'),
    "perm_ignores_dirty": (
        'rv64_pte_perm.sv',
        '(w && d)',
        'w'),
    "perm_ignores_accessed": (
        'rv64_pte_perm.sv',
        'assign ok      = type_ok && priv_ok && a;',
        'assign ok      = type_ok && priv_ok;'),
    "perm_user_reaches_supervisor_pages": (
        'rv64_pte_perm.sv',
        ': (priv != PRV_U);',
        ": 1'b1;"),
    "ptw_nonleaf_ad_ignored": (
        'rv64_ptw.sv',
        "assign ptr_fault = (level == 2'd0) || p_d || p_a || p_u;",
        "assign ptr_fault = (level == 2'd0);"),
    "ptw_misaligned_superpage_ok": (
        'rv64_ptw.sv',
        "if (leaf_pf || leaf_misaligned) fault <= 2'd2;",
        "if (leaf_pf) fault <= 2'd2;"),
    "ptw_reserved_bits_ignored": (
        'rv64_ptw.sv',
        "assign bad       = mem_rdata[63] || (mem_rdata[60:54] != 7'b0) ||",
        "assign bad       = 1'b0 ||"),
    "ptw_leaf_beyond_pa_ok": (
        'rv64_ptw.sv',
        "else if (leaf_af)               fault <= 2'd1;",
        "else if (1'b0)                  fault <= 2'd1;"),
    "ptw_w_without_r_ok": (
        'rv64_ptw.sv',
        '|| !p_v || (!p_r && p_w) ||',
        '|| !p_v ||'),
    "mprv_ignored": (
        'rv64_core.sv',
        'assign d_priv = mprv ? mpp : priv;',
        'assign d_priv = priv;'),
    "va_canonical_not_checked": (
        'rv64_core.sv',
        'assign d_canon   = (mem_va[63:38] == {26{mem_va[38]}});',
        "assign d_canon   = 1'b1;"),
    "dtlb_hit_perm_not_checked": (
        "rv64_core.sv",
        "(dtlb_hit && !d_perm_ok))",
        "(dtlb_hit && 1'b0))"),
    "itlb_hit_perm_not_checked": (
        'rv64_fetch.sv',
        "else if (!it_ok)    f_fault = 2'd2;",
        "else if (1'b0)      f_fault = 2'd2;"),
    "sret_always_to_s": (
        'rv64_csr.sv',
        "priv    <= {1'b0, st_spp};",
        'priv    <= PRV_S;'),
    "delegation_ignored": (
        'rv64_csr.sv',
        'assign trap_vec = deleg ? stvec : mtvec;',
        'assign trap_vec = mtvec;'),
    "delegates_from_m": (
        'rv64_csr.sv',
        "if (priv == PRV_M)        deleg = 1'b0;",
        "if (1'b0)                 deleg = 1'b0;"),
    "sie_ignored": (
        'rv64_csr.sv',
        'assign s_en    = (priv == PRV_U) || (priv == PRV_S && st_sie);',
        'assign s_en    = (priv == PRV_U) || (priv == PRV_S);'),
    "ecall_cause_ignores_priv": (
        'rv64_core.sv',
        "exc_code = CAUSE_ECALL_U + {3'b0, priv};",
        'exc_code = CAUSE_ECALL_M;'),
    "tw_ignored": (
        'rv64_core.sv',
        '(ex0_wfi    && (priv == PRV_U || (priv == PRV_S && tw)))',
        '(ex0_wfi    && priv == PRV_U)'),
    "tsr_ignored": (
        'rv64_core.sv',
        '(ex0_sret   && (priv == PRV_U || (priv == PRV_S && tsr)))',
        '(ex0_sret   && priv == PRV_U)'),
    "tvm_ignored": (
        'rv64_csr.sv',
        "!(addr == 12'h180 && priv == PRV_S && st_tvm)",
        "!(1'b0)"),
    "counteren_ignored": (
        'rv64_csr.sv',
        'counter_ok = mcounteren[addr[4:0]] && (priv == PRV_S || scounteren[addr[4:0]]);',
        "counter_ok = 1'b1;"),
    "mpp_reserved_kept": (
        'rv64_csr.sv',
        "st_mpp  <= (wdata[12:11] == 2'b10) ? PRV_U : wdata[12:11];",
        'st_mpp  <= wdata[12:11];'),
    # ------------------------------------------------------------------ RV64
    "w_result_not_sign_extended": (
        "rv64_alu.sv",
        "ext = {(word ? {32{v[31]}} : v[63:32])",
        "ext = {(word ? 32'b0 : v[63:32])"),
    "sraw_shifts_zero_extended": (
        "rv64_alu.sv",
        "assign zx = uw || (w && fn != ALU_SRA);",
        "assign zx = uw || w;"),
    "w_shift_uses_6_bits": (
        "rv64_alu.sv",
        "assign shamt = {b[5] && !w, b[4:0]};",
        "assign shamt = b[5:0];"),
    "uw_not_zero_extended": (
        "rv64_alu.sv",
        "assign zx = uw || (w && fn != ALU_SRA);",
        "assign zx = w && fn != ALU_SRA;"),
    "lwu_sign_extends": (
        'rv64_lsu.sv',
        "F3_WU:   load_data = {32'b0, word_sel};",
        'F3_WU:   load_data = {{32{word_sel[31]}}, word_sel};'),
    "lw_zero_extends": (
        'rv64_lsu.sv',
        'F3_W:    load_data = {{32{word_sel[31]}}, word_sel};',
        "F3_W:    load_data = {32'b0, word_sel};"),
    "divw_operand_not_extended": (
        'rv64_div.sv',
        "assign a = !word ? a_in : div_signed ? {{32{a_in[31]}}, a_in[31:0]} : {32'b0, a_in[31:0]};",
        'assign a = a_in;'),
    "divw_result_not_sign_extended": (
        'rv64_div.sv',
        'assign result = word_q ? {{32{r[31]}}, r[31:0]} : r;',
        'assign result = r;'),
    "beyond_pa_not_faulted": (
        'rv64_core.sv',
        "assign mem_beyond_pa  = !dtrans && mm_mem && (mem_va[63:PA_W] != '0);",
        "assign mem_beyond_pa  = 1'b0;"),
    "fetch_beyond_pa_not_faulted": (
        'rv64_fetch.sv',
        "if (!itrans)        f_fault = (pc[63:32] != 32'b0 || !f_ram) ? 2'd1 : 2'd0;",
        "if (!itrans)        f_fault = !f_ram ? 2'd1 : 2'd0;"),
    "fetch_from_device": (
        "rv64_fetch.sv",
        "if (!itrans)        f_fault = (pc[63:32] != 32'b0 || !f_ram) ? 2'd1 : 2'd0;",
        "if (!itrans)        f_fault = (pc[63:32] != 32'b0) ? 2'd1 : 2'd0;"),
    "fetch_from_device_page": (
        "rv64_fetch.sv",
        "else if (!f_ram)    f_fault = 2'd1;",
        "else if (1'b0)      f_fault = 2'd1;"),
    "fetch_ram_includes_io": (
        "rv64_fetch.sv",
        "assign f_ram   = f_paddr[31] && (f_paddr[31:28] != 4'hF);",
        "assign f_ram   = f_paddr[31];"),
    "fetch_ram_check_before_translation": (
        "rv64_fetch.sv",
        "assign f_ram   = f_paddr[31] && (f_paddr[31:28] != 4'hF);",
        "assign f_ram   = pc[31] && (pc[31:28] != 4'hF);"),
    "fetch_access_fault_before_page_fault": (
        "rv64_fetch.sv",
        "else if (!it_ok)    f_fault = 2'd2;",
        "else if (!it_ok)    f_fault = f_ram ? 2'd2 : 2'd1;"),
    "amo_w_wrong_lane": (
        'rv64_dcache.sv',
        'assign w_old   = sp_addr[2] ? amo_dw[63:32] : amo_dw[31:0];',
        'assign w_old   = amo_dw[31:0];'),
    "amo_w_old_not_sign_extended": (
        'rv64_dcache.sv',
        'assign amo_old = sp_amo_d ? amo_dw : {{32{w_old[31]}}, w_old};',
        "assign amo_old = sp_amo_d ? amo_dw : {32'b0, w_old};"),
    "c_addiw_is_addi": (
        'rv64_rvc_expand.sv',
        "inst = enc_i(imm6, rd, 3'b000, rd, O_IMM32);",
        "inst = enc_i(imm6, rd, 3'b000, rd, O_IMM);"),
    "c_subw_is_sub": (
        'rv64_rvc_expand.sv',
        "inst = enc_r(7'b0100000, rs2p, rs1p, 3'b000, rs1p, O_OP32);",
        "inst = enc_r(7'b0100000, rs2p, rs1p, 3'b000, rs1p, O_OP);"),
    # ------------------------------------------------------------ forwarding
    "no_m1_forwarding": (
        "rv64_forward_unit.sv",
        "assign h_m1a = nz && m1a_we && (m1a_rd == rs);", "assign h_m1a = 1'b0;"),
    "no_m1_lane1_forwarding": (
        "rv64_forward_unit.sv",
        "assign h_m1b = nz && m1b_we && (m1b_rd == rs);", "assign h_m1b = 1'b0;"),
    "no_m2_forwarding": (
        "rv64_forward_unit.sv",
        "assign h_m2a = nz && m2a_we && (m2a_rd == rs);", "assign h_m2a = 1'b0;"),
    "no_m2_lane1_forwarding": (
        "rv64_forward_unit.sv",
        "assign h_m2b = nz && m2b_we && (m2b_rd == rs);", "assign h_m2b = 1'b0;"),
    "no_wb_forwarding": (
        "rv64_forward_unit.sv",
        "assign h_wba = nz && wba_we && (wba_rd == rs);", "assign h_wba = 1'b0;"),
    "forwarding_lane_priority_swapped": (
        "rv64_forward_unit.sv",
        "  assign val = h_m1b ? m1b_val :\n               h_m1a ? m1a_val :",
        "  assign val = h_m1a ? m1a_val :\n               h_m1b ? m1b_val :"),
    "forwarding_stage_priority_swapped": (
        "rv64_forward_unit.sv",
        "               h_m1a ? m1a_val :\n               h_m2b ? m2b_val :\n               h_m2a ? m2a_val :",
        "               h_m2b ? m2b_val :\n               h_m2a ? m2a_val :\n               h_m1a ? m1a_val :"),
    "forwards_x0": (
        "rv64_forward_unit.sv",
        "assign nz    = (rs != 5'd0);", "assign nz    = 1'b1;"),
    # (forwarding a late result from M1 is an equivalent mutant: the issue
    #  stall keeps every consumer in ID while its late producer is in EX, so
    #  no consumer is ever in EX while the producer is in M1)
    "regfile_no_write_through": (
        "rv64_regfile.sv",
        "assign rd0 = (ZERO && ra0 == 5'd0) ? 64'b0 : (we1 && wa1 == ra0) ? wd1 : (we0 && wa0 == ra0) ? wd0 : v0;",
        "assign rd0 = (ZERO && ra0 == 5'd0) ? 64'b0 : v0;"),
    "regfile_lvt_port0_wins": (
        "rv64_regfile.sv",
        "    if (we0 && (!ZERO || wa0 != 5'd0)) lvt[wa0] <= 1'b0;\n    if (we1 && (!ZERO || wa1 != 5'd0)) lvt[wa1] <= 1'b1;",
        "    if (we1 && (!ZERO || wa1 != 5'd0)) lvt[wa1] <= 1'b1;\n    if (we0 && (!ZERO || wa0 != 5'd0)) lvt[wa0] <= 1'b0;"),
    "regfile_lvt_ignored": (
        "rv64_regfile.sv",
        "assign v0 = lvt[ra0] ? bank1[ra0] : bank0[ra0];", "assign v0 = bank0[ra0];"),
    "hold_without_operand_capture": (
        "rv64_core.sv",
        "      ex0_rs1_data <= ex0_rs1_keep;\n",
        ""),
    "store_data_not_forwarded": (
        'rv64_core.sv',
        '  assign mm_rs2    = (ex_m1 ? ex1_rs2_late : ex0_rs2_late) ? m2a_data :',
        "  assign mm_rs2    = 1'b0 ? m2a_data :"),
    # ------------------------------------------------------ issue / hazards
    "no_load_use_stall": (
        "rv64_core.sv",
        "assign pop_a   = q_valid0 && !a_load_use &&", "assign pop_a   = q_valid0 &&"),
    "mul_not_late": (
        'rv64_core.sv',
        '(ex0_mem_re || ex1_mem_re || (ex0_mul && MUL_LATENCY == 2)) &&',
        '(ex0_mem_re || ex1_mem_re) &&'),
    "pair_ignores_raw": (
        'rv64_core.sv',
        '((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !b_load_use && !a_serial;',
        '((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_load_use && !a_serial;'),
    "pair_ignores_load_use": (
        'rv64_core.sv',
        '((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !b_load_use && !a_serial;',
        '((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !a_serial;'),
    "pair_non_alu_in_lane1": (
        'rv64_core.sv',
        '((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !b_load_use && !a_serial;',
        '!b_raw_on_a && !b_load_use && !a_serial;'),
    "div_no_stall": (
        "rv64_core.sv",
        "assign div_wait = ex0_div && !div_ready;",
        "assign div_wait = 1'b0;"),
    "dcache_miss_no_stall": (
        'rv64_dmem.sv',
        'assign stall = m2_retry || (m2_sp && !m2_sp_done)',
        'assign stall = (m2_sp && !m2_sp_done)'),
    "div_starts_during_dcache_stall": (
        'rv64_core.sv',
        'ex0_div && !irq_take && ex_adv),       // operands final',
        'ex0_div && !irq_take && !mem_stall),'),
    "lane1_not_squashed_on_redirect": (
        'rv64_core.sv',
        'assign commit1        = ex1_valid && commit0 && !lane0_redirect && !x_fail;',
        'assign commit1        = ex1_valid && commit0 && !x_fail;'),
    "lane1_mispredict_ignored": (
        'rv64_core.sv',
        ': go && !ex0_refetch && ex1_valid && ex1_pt && !lane0_redirect;',
        ": 1'b0;"),
    "instret_counts_lane0_only": (
        "rv64_core.sv",
        "({commit1, commit0 && !commit1}),",
        "({1'b0, commit0}),"),
    # --------------------------------------------------------- fetch / RVC
    "fetch_overfills_buffer": (
        "rv64_fetch.sv",
        "(count <= (BW+1)'(PB - NP))",
        "(count <= (BW+1)'(PB - NP + 1))",
    ),
    "aligner_pairs_after_taken": (
        "rv64_fetch.sv",
        "(!a_pt || b_lo_tg) &&", "1'b1 &&"),
    "aligner_no_stray_drop": (
        "rv64_fetch.sv",
        "assign a_stray = a_pt && hv[a_len] && !htg[a_len];", "assign a_stray = 1'b0;"),
    "aligner_no_refetch": (
        "rv64_fetch.sv",
        "assign a_ref  = (hv[0] && !a16 && hv[1] && htg[1]) || a_sd;", "assign a_ref  = a_sd;"),
    "aligner_late_stray_kept": (
        "rv64_fetch.sv",
        "(hv[0] && !a16 && hv[1] && htg[1]) || a_sd;", "(hv[0] && !a16 && hv[1] && htg[1]);"),
    "aligner_late_stray_kept_wide": (
        "rv64_fetch.sv",
        "assign a_sd   = hv[0] && (a16 ? hsd[0] : hv[1] && !htg[1] && hsd[1]);", "assign a_sd   = hv[0] && a16 && hsd[0];"),
    "ooo_fetch_b_late_stray": (
        "rv64_fetch.sv",
        "(!a_pt || b_lo_tg) && !b_sd && ", "(!a_pt || b_lo_tg) && "),
    "ooo_fetch_c_late_stray": (
        "rv64_fetch.sv",
        "(!bi_pt || lo_tg) && !c_sd && ", "(!bi_pt || lo_tg) && "),
    "fetch_no_target_marker": (
        "rv64_fetch.sv",
        "pb_tgt[i]   <= (w_k[i] == '0) && after_taken;",
        "pb_tgt[i]   <= 1'b0;",
    ),
    "fetch_lane1_pc_of_wrong_group": (
        "rv64_fetch.sv",
        "assign gb  = a16 ? hgr[1] : hgr[2];", "assign gb  = hgr[1];"),
    "fetch_lane0_target_of_first_half": (
        "rv64_fetch.sv",
        "assign gat = hpt[0] ? hgr[0] : hgr[1];", "assign gat = hgr[0];"),
    "ooo_fetch_lane1_target_of_first_half": (  # (the in-order core ignores this target)
        "rv64_fetch.sv",
        "assign gbt = a16 ? (b_lo_pt ? hgr[1] : hgr[2]) : (b_lo_pt ? hgr[2] : hgr[3]);",
        "assign gbt = a16 ? hgr[1] : hgr[2];"),
    "fetch_fault_address_of_first_half": (
        "rv64_fetch.sv",
        "assign gf  = a_flt_lo ? hgr[0] : hgr[1];", "assign gf  = hgr[0];"),
    "fetch_groups_run_out": (
        "rv64_fetch.sv",
        "if (push) grp <= grp + 1'b1;",
        "if (push) grp <= {1'b0, grp[BW-2:0] + 1'b1};",
    ),
    "fetch_straddle_jumps_early": (
        "rv64_fetch.sv",
        "assign straddle = taken && !bp_c && bp_off == '1;",
        "assign straddle = 1'b0;",
    ),
    "pc_plus4_for_rvc_link": (
        'rv64_core.sv',
        "assign ex0_seq      = ex0_pc + (ex0_c ? 64'd2 : 64'd4);",
        "assign ex0_seq      = ex0_pc + 64'd4;"),
    "refetch_executes": (
        'rv64_core.sv',
        '!x_fail0 && !ex0_refetch;',
        '!x_fail0;'),
    "rvc_lw_offset_wrong": (
        "rv64_rvc_expand.sv",
        "assign uimm_lw     = {5'b0, c[5], c[12:10], c[6], 2'b00};",
        "assign uimm_lw     = {5'b0, c[6], c[12:10], c[5], 2'b00};"),
    "rvc_j_offset_wrong": (
        "rv64_rvc_expand.sv",
        "c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};",
        "c[8], c[10:9], c[7], c[6], c[2], c[11], c[5:3], 1'b0};"),
    "rvc_add_is_mv": (
        'rv64_rvc_expand.sv',
        "inst = enc_r(7'b0000000, rs2, rd, 3'b000, rd, O_OP);",
        "inst = enc_r(7'b0000000, rs2, 5'd0, 3'b000, rd, O_OP);"),
    "rvc_lwsp_x0_legal": (
        "rv64_rvc_expand.sv",
        "3'b010: if (rd != 5'd0) inst = enc_i(uimm_lwsp", "3'b010: if (1'b1) inst = enc_i(uimm_lwsp"),
    "mtval_full_word_for_rvc": (
        'rv64_core.sv',
        "exc_tval = {32'b0, ex0_raw};",
        "exc_tval = {32'b0, ex0_inst};"),
    "mepc_bit1_cleared": (
        'rv64_csr.sv',
        "12'h341: mepc     <= {wdata[63:1], 1'b0};",
        "12'h341: mepc     <= {wdata[63:2], 2'b00};"),
    # ------------------------------------------------------------- control
    "no_branch_flush": (
        "rv64_core.sv",
        "assign ex_redirect = lane0_redirect || mispredict1 ||",
        "assign ex_redirect = 1'b0 ||"),
    "jalr_keeps_lsb": (
        'rv64_core.sv',
        "+ cc_imm) & ~64'd1;",
        '+ cc_imm);'),
    "jalr_uses_stale_rs1": (
        'rv64_core.sv',
        '((cc_jalr ? cc_rs1 : cc_pc)',
        '((cc_jalr ? (ex_c1 ? ex1_rs1_data : ex0_rs1_data) : cc_pc)'),
    "branch_compares_stale_operands": (
        'rv64_core.sv',
        '(cc_funct3), .a (cc_rs1),',
        '(cc_funct3), .a (ex_c1 ? ex1_rs1_data : ex0_rs1_data),'),
    "mispredict_ignores_target": (
        'rv64_core.sv',
        '(pred_next0 != actual_next0);',
        '(ex0_pt != jump_taken);'),
    "prediction_never_checked_off_branches": (
        "rv64_core.sv",
        "assign mispredict0  = go &&",
        "assign mispredict0  = go && (ex0_branch || ex0_jal || ex0_jalr) &&"),
    # ----------------------------------------------------------------- ALU/LSU
    "sra_is_srl": (
        "rv64_alu.sv",
        "{63{fn == ALU_SRA && aa[63]}}",
        "63'b0"),
    "slt_unsigned": (
        "rv64_alu.sv",
        "assign sgn = (fn == ALU_SLT) || ",
        "assign sgn = "),
    "lh_zero_extends": (
        'rv64_lsu.sv',
        'F3_H:    load_data = {{48{half_sel[15]}}, half_sel};',
        "F3_H:    load_data = {48'b0, half_sel};"),
    "sb_wrong_lane": (
        'rv64_lsu.sv',
        "be    = 8'b0000_0001 << addr_lo;",
        "be    = 8'b0000_0001;"),
    "bge_unsigned": (
        "rv64_branch_unit.sv",
        "F3_BGE:  taken = ($signed(a) >= $signed(b));", "F3_BGE:  taken = (a >= b);"),
    "auipc_uses_zero": (
        "rv64_decoder.sv",
        "        src_a   = SRC_A_PC;", "        src_a   = SRC_A_ZERO;"),
    # ------------------------------------------------------------ Zba/Zbb/Zbs
    "sh2add_shift_wrong": (
        "rv64_alu.sv",
        "(fn == ALU_SH2ADD) ? {aa[61:0], 2'b0}",
        "(fn == ALU_SH2ADD) ? {aa[62:0], 1'b0}"),
    "andn_is_and": (
        "rv64_alu.sv",
        "assign inv    = (fn == ALU_ANDN) || ",
        "assign inv    = "),
    "ctz_is_clz": (
        "rv64_alu.sv",
        "cx[i] = (fn == ALU_CTZ) ? av[63-i] :",
        "cx[i] = (fn == ALU_CTZ && w) ? av[63-i] :"),
    "min_unsigned": (
        "rv64_alu.sv",
        "(fn == ALU_MAX) || (fn == ALU_MIN);",
        "(fn == ALU_MAX);"),
    "sext_h_zero_extends": (
        "rv64_alu.sv",
        "rest = {{48{a[15]}}, a[15:0]};",
        "rest = {48'b0, a[15:0]};"),
    "ror_is_rol": (
        "rv64_alu.sv",
        "assign left  = (fn == ALU_SLL) || (fn == ALU_ROL);",
        "assign left  = (fn == ALU_SLL) || rot;"),
    "rev8_identity": (
        "rv64_alu.sv",
        "rest[8*i +: 8] = a[8*(7-i) +: 8];",
        "rest[8*i +: 8] = a[8*i +: 8];"),
    "bext_returns_mask": (
        "rv64_alu.sv",
        "& {{63{fn != ALU_BEXT}}, 1'b1};",
        "& {64{1'b1}};"),
    # ------------------------------------------------------------- M extension
    "div_by_zero_rem_wrong": (
        "rv64_div.sv",
        "div_r = dividend_orig;", "div_r = 32'b0;"),
    "div_overflow_sign_wrong": (
        'rv64_div.sv',
        'neg_q         <= div_signed && (a[63] ^ b[63]);',
        'neg_q         <= div_signed && a[63];'),
    "mulh_b_unsigned": (
        "rv64_mul.sv",
        "assign b_signed = (op == 2'b01);", "assign b_signed = 1'b0;"),
    "mul_operand_not_forwarded": (
        "rv64_core.sv",
        "m1a_mul_a      <= ex0_rs1_val;", "m1a_mul_a      <= ex0_rs1_data;"),
    "mul_result_dropped": (
        "rv64_core.sv",
        "m2a_result  <= m1a_mul ? mul_y : m1a_result;", "m2a_result  <= m1a_result;"),
    "div_early_out_floor": (
        'rv64_div.sv',
        "6'((a_bits + 7'd1) >> 1)",
        "6'(a_bits >> 1)"),
    "div_digit3_wrong": (
        "rv64_div.sv",
        "if (rs >= d3)      begin digit = 2'd3; rem_next = rs - d3; end",
        "if (rs >  d3)      begin digit = 2'd3; rem_next = rs - d3; end"),
    # ------------------------------------------------------------- A extension
    "amo_no_write": (
        'rv64_dcache.sv',
        'assign w_st   = st_ack || amo_write;',
        'assign w_st   = st_ack;'),
    "amo_min_unsigned": (
        'rv64_dcache.sv',
        'AMO_MIN:  amo_res = amo_lt  ? op_a : op_b;',
        'AMO_MIN:  amo_res = amo_ltu ? op_a : op_b;'),
    "sc_ignores_address": (
        'rv64_dcache.sv',
        'assign sc_ok   = resv_valid && (resv_addr == sp_addr[31:2]);',
        'assign sc_ok   = resv_valid;'),
    "sc_keeps_reservation": (
        "rv64_dcache.sv",
        "            resv_valid <= 1'b0;", "            resv_valid <= resv_valid;"),
    "amo_on_miss_skips_rmw": (
        "rv64_dcache.sv",
        "end else if (look_hit) begin  ",
        "end else if (1'b1) begin  "),
    "amo_treated_as_store_hit": (
        'rv64_dmem.sv',
        'assign m1_sp = m1_flush || (m1_req && (m1_amo || !m1_cacheable));',
        'assign m1_sp = m1_flush || (m1_req && !m1_cacheable);'),
    "amo_misaligned_not_trapped": (
        'rv64_core.sv',
        'assign amo_misaligned = ex0_amo && !ex0_cbo && misaligned(ex0_funct3[1:0], mem_va[2:0]);',
        "assign amo_misaligned = 1'b0;"),
    "amo_uncached_not_trapped": (
        'rv64_core.sv',
        "assign amo_uncached   = ex0_amo && (!paddr[31] || paddr[31:28] == 4'hF ||",
        "assign amo_uncached   = ex0_amo && ("),
    # ------------------------------------------------------------ CSRs / traps
    "trap_not_squashed": (
        'rv64_core.sv',
        'm1a_valid      <= ex_m1 ? commit1 : commit0;',
        'm1a_valid      <= ex0_valid && !ex_busy;'),
    "mepc_off_by_four": (
        "rv64_core.sv",
        "trap_pc    = exc_q ? x_pc : ex0_pc;",
        "trap_pc    = exc_q ? x_pc + 64'd4 : ex0_pc;"),
    "csr_src_not_forwarded": (
        'rv64_core.sv',
        "{59'b0, ex0_inst[19:15]} : ex0_rs1_val;",
        "{59'b0, ex0_inst[19:15]} : ex0_rs1_data;"),
    "csrrs_x0_writes": (
        "rv64_core.sv",
        "|| (ex0_inst[19:15] != 5'd0);", "|| 1'b1;"),
    "instret_counts_traps": (
        "rv64_core.sv",
        "assign commit0        = ex_adv && ex0_valid && !irq_take &&",
        "assign commit0        = ex_adv && ex0_valid &&"),
    # (no bug for `instret_inc[1]` beside a write of minstret: since nothing is issued or committed together with a CSR
    # write, that never happens. checks.sv watches it; the logic in rv64_csr.sv can go)
    "mret_keeps_mie": (
        'rv64_csr.sv',
        'st_mie  <= st_mpie;',
        'st_mie  <= st_mie;'),
    "trap_keeps_mie": (
        'rv64_csr.sv',
        "st_mie  <= 1'b0;\n          priv    <= PRV_M;",
        'st_mie  <= st_mie;\n          priv    <= PRV_M;'),
    "no_misaligned_load_trap": (
        'rv64_core.sv',
        'assign ld_misaligned  = mm_re &&',
        "assign ld_misaligned  = 1'b0 &&"),
    "illegal_csr_not_detected": (
        'rv64_csr.sv',
        'assign access_ok = exists && (priv >= addr[9:8])',
        "assign access_ok = 1'b1 && (priv >= addr[9:8])"),
    "ro_csr_write_allowed": (
        'rv64_csr.sv',
        "!(wr_check && addr[11:10] == 2'b11)",
        "!(wr_check && 1'b0)"),
    "mtvec_mode_writable": (
        'rv64_csr.sv',
        "12'h305: mtvec    <= {wdata[63:2], 2'b00};",
        "12'h305: mtvec    <= wdata;"),
    # ---------------------------------------------------------------- Zifencei
    # An exception is taken a cycle after it was found; a load or store that
    # redirects waits until its own checks have passed
    "exc_commits_before_trap": (
        'rv64_core.sv',
        '!x_fail0 && !ex0_refetch;',
        '!(x_walk && !ex_m1) && !ex0_refetch;'),
    "ldst_stale_prediction_missed": (
        'rv64_core.sv',
        '&& !chk_q && (ex0_pt || (ex1_valid && ex1_pt && !ex_c1));',
        "&& !chk_q && 1'b0;"),
    "ldst_beside_stale_prediction": (
        'rv64_core.sv',
        '&& !chk_q && (ex0_pt || (ex1_valid && ex1_pt && !ex_c1));',
        '&& !chk_q && ex0_pt;'),
    "ldst_check_kept_for_next": (
        "rv64_core.sv",
        "chk_q  <= ex_adv && ex0_valid && chk_wait;",
        "chk_q  <= chk_q || (ex_adv && ex0_valid && chk_wait);"),
    "late_overwritten_stays_pending": (
        "rv64_core.sv",
        "if (m2_late && !m2a_ptw && !m2a_fld && m2_over && !m2_over_fi) ",
        "if (1'b0) "),
    "issue_during_walk": (
        "rv64_core.sv",
        "!ex_hold && !walking && !fp_wait;",
        "!ex_hold && !fp_wait;"),
    "late_load_data_not_captured": (
        "rv64_core.sv",
        "assign ex0_rs1_keep = (snoop && ex0_rs1 != 5'd0 && lw_rd == ex0_rs1) ? lw_val : ex0_rs1_val;",
        "assign ex0_rs1_keep = ex0_rs1_val;"),
    "late_load_data_captured_for_x0": (
        "rv64_core.sv",
        "assign ex0_rs1_keep = (snoop && ex0_rs1 != 5'd0 &&",
        "assign ex0_rs1_keep = (snoop &&"),
    "operand_from_m2_kept_too_long": (
        "rv64_core.sv",
        "ex0_rs1_late <= ex0_rs1_late && mem_stall;",
        "ex0_rs1_late <= ex0_rs1_late;"),
    "operand_from_m2_dropped_on_stall": (
        "rv64_core.sv",
        "ex0_rs1_late <= ex0_rs1_late && mem_stall;",
        "ex0_rs1_late <= 1'b0;"),
    "forward_late_over_younger": (
        "rv64_forward_unit.sv",
        "assign late = h_m2a && m2a_late && !h_m1b && !h_m1a && !h_m2b;",
        "assign late = h_m2a && m2a_late;"),
    "late_load_not_forwarded_lane1": (
        "rv64_core.sv",
        "assign n_wbb_val  = take1 ? lw_val : m2b_result;",
        "assign n_wbb_val  = m2b_result;"),
    "failed_ldst_no_flush": (
        "rv64_core.sv",
        "|| x_fail || x_redirect;",
        "|| x_redirect;"),
    "fetch_walk_no_redirect": (
        'rv64_core.sv',
        '(ptw_done && x_fetch) || refail_q;',
        'refail_q;'),
    "walk_fault_store_as_load": (
        "rv64_core.sv",
        "2'b10:   x_code <= x_store ? CAUSE_STORE_PAGE : CAUSE_LOAD_PAGE;",
        "2'b10:   x_code <= CAUSE_LOAD_PAGE;"),
    "walk_recovers_wrong_checkpoint": (
        "rv64_core.sv",
        "!ex0_valid ? x_ck    : bp_from1",
        "bp_from1"),
    "redirect_does_not_empty_ex": (
        "rv64_core.sv",
        "assign ex0_valid = ex0_v && !redirect_q;",
        "assign ex0_valid = ex0_v;"),
    "dropped_instruction_survives_stall": (
        "rv64_core.sv",
        "      ex0_v        <= ex0_valid;\n",
        ""),
    "issue_during_redirect": (
        "rv64_core.sv",
        "assign issue_a   = pop_a && !redirect_q;",
        "assign issue_a   = pop_a;"),
    "fencei_no_flush": (
        "rv64_core.sv",
        "assign fencei_take = go && ex0_fencei;",
        "assign fencei_take = 1'b0;"),
    "fencei_no_icache_invalidate": (
        "rv64_core.sv",
        "assign icache_inv  = fencei_done;", "assign icache_inv  = 1'b0;"),
    "fencei_cleans_one_line_per_set": (
        "rv64_dcache.sv",
        "S_FLUSH: if (p1_d == '0) begin", "S_FLUSH: if (1'b1) begin"),
    # -------------------------------------------------------------- interrupts
    "irq_ignores_mie": (
        'rv64_csr.sv',
        'assign m_en    = (priv != PRV_M) || st_mie;',
        "assign m_en    = 1'b1;"),
    "irq_ignores_mie_mask": (
        'rv64_csr.sv',
        'assign pending = mip_r & mie_bits;',
        'assign pending = mip_r;'),
    "irq_during_divide": (
        "rv64_core.sv",
        "irq_pending && !div_active;",
        "irq_pending;"),
    "irq_mepc_skips_instruction": (
        "rv64_core.sv",
        "trap_pc    = exc_q ? x_pc : ex0_pc;",
        "trap_pc    = exc_q ? x_pc : ex0_pc + 64'd4;"),
    "irq_priority_swapped": (
        'rv64_csr.sv',
        "if      (irqs[11]) irq_cause = {1'b1, 63'd11};",
        "if      (1'b0)     irq_cause = {1'b1, 63'd11};"),
    "irq_timer_before_software": (
        'rv64_csr.sv',
        "if (irqs[3])  irq_cause = {1'b1, 63'd3};",
        "if (irqs[3] && !irqs[7])  irq_cause = {1'b1, 63'd3};"),
    "irq_divider_starts_anyway": (
        'rv64_core.sv',
        'ex0_div && !irq_take && ex_adv),       // operands final',
        'ex0_div && ex_adv),'),
    "clint_msip_stuck": (
        "rv64_clint.sv",
        '&& be[h % 2 * 4]) msip_r[h] <= wdata[h % 2 * 32];',
        "&& be[h % 2 * 4] && wdata[h % 2 * 32]) msip_r[h] <= 1'b1;"),
    "clint_mtimecmp_hi_bytes_ignored": (
        "rv64_clint.sv",
        'mtimecmp[h] <= merge(mtimecmp[h], wdata, be);',
        "mtimecmp[h] <= merge(mtimecmp[h], wdata, be & 8'h0F);"),
    # ---------------------------------------------------- branch prediction
    "ras_ignored": (
        'rv64_bpu.sv',
        "assign ras_ok      = (cnt != '0);",
        "assign ras_ok      = 1'b0;"),
    "itt_learns_direct_calls": (
        "rv64_bpu.sv",
        "&& !(is_link_rd && upd_rd == upd_rs1);", ";"),
    "ck_history_not_restored": (
        "rv64_bpu.sv",
        '{r_phr[PHR-3:0], u_ph} : r_phr;',
        '{r_phr[PHR-3:0], u_ph} : phr;'),
    "ck_history_lacks_outcome": (
        "rv64_bpu.sv",
        '(rec_apply && upd_taken) ? {r_phr',
        "(1'b0) ? {r_phr"),
    "ck_history_gets_not_taken_outcome": (
        "rv64_bpu.sv",
        '(rec_apply && upd_taken) ? {r_phr',
        '(rec_apply) ? {r_phr'),
    "ck_history_of_recovery_lacks_branch_pc": (
        "rv64_bpu.sv",
        'assign u_ph     = upd_target[2:1] ^ upd_target[5:4] ^ upd_pc[2:1];',
        'assign u_ph     = upd_target[2:1] ^ upd_target[5:4];'),
    "ck_trains_with_younger_groups_lookup": (
        "rv64_bpu.sv",
        '    u_lk   <= ck_lk[upd_ck];',
        '    u_lk   <= lk;'),
    "ck_trains_with_younger_groups_answers": (
        "rv64_bpu.sv",
        '    u_rd   <= ck_rd[upd_ck];',
        '    u_rd   <= rd_now;'),
    "ras_not_restored": (
        "rv64_bpu.sv",
        '        top        <= r_top;\n        cnt        <= r_cnt;\n        if (rec_push)',
        '        if (rec_push)'),
    "phr_ignores_ras_target": (
        "rv64_bpu.sv",
        "assign t_ph[w]  = t_tgt[w][1:0] ^ t_tgt[w][4:3] ^",
        "assign t_ph[w]  = w_tgt[w][1:0] ^ w_tgt[w][4:3] ^",
    ),
    "phr_other_ways_target": (
        "rv64_bpu.sv",
        "(t_ph[x]  & {2{sel[x]}})",
        "(t_ph[x & ~1]  & {2{sel[x]}})",
    ),
    "phr_shifts_behind_a_straddler": (
        "rv64_bpu.sv",
        'if (spec_valid && pred_taken) phr',
        'if (alloc && pred_taken) phr'),
    "btb_ignores_offset": (
        "rv64_bpu.sv",
        "assign w_h[x]   = w_m[x] && (w_off[x] >= if_pc[OW:1]);",
        "assign w_h[x]   = w_m[x];",
    ),
    "btb_length_bit_wrong": (
        "rv64_bpu.sv",
        'u_pc[2:1], u_c, u_kind,',
        "u_pc[2:1], 1'b1, u_kind,"),
    "btb_later_way_first": (
        "rv64_bpu.sv",
        "w_lo[4*h+2 +: 2] < w_lo[4*h +: 2]",
        "w_lo[4*h+2 +: 2] > w_lo[4*h +: 2]",
    ),
    "btb_one_way_only": (
        "rv64_bpu.sv",
        "assign u_way   = u_match[1] || (!u_match[0] && x_vic);",
        "assign u_way   = 1'b0;",
    ),
    "btb_same_branch_in_both_ways": (
        "rv64_bpu.sv",
        "assign u_way   = u_match[1] || (!u_match[0] && x_vic);",
        "assign u_way   = x_vic;",
    ),
    "btb_evicts_recent_way": (
        "rv64_bpu.sv",
        "(w_age[2*h] < w_age[2*h+1])",
        "(w_age[2*h] > w_age[2*h+1])",
    ),
    "btb_equal_stamps_always_way_0": (
        "rv64_bpu.sv",
        " || (w_age[2*h] == w_age[2*h+1] && clock[0]);",
        ";",
    ),
    "btb_stamp_only_when_taken": (
        "rv64_bpu.sv",
        "if (u_know && u_half[x/2] &&",
        "if (bk_we && u_half[x/2] &&",
    ),
    "btb_stamp_age_not_wrapped": (
        "rv64_bpu.sv",
        "assign w_age[x] = now - st;",
        "assign w_age[x] = ~st;",
    ),
    "btb_tag_ignored": (
        "rv64_bpu.sv",
        'v && (tg == if_pc[BTB_IW+3 +: TAG_W]);',
        'v;'),
    "btb_way_1_read_unhashed": (
        "rv64_bpu.sv",
        "assign ra = (W == 0) ? nx_i : nx_i ^ nx_hi;",
        "assign ra = nx_i;",
    ),
    "btb_way_1_killed_unhashed": (
        "rv64_bpu.sv",
        "(W == 0) ? k_i : k_i ^ k_hi;",
        "k_i;",
    ),
    "btb_way_1_stamp_unhashed": (
        "rv64_bpu.sv",
        "assign sa = (W == 0) ? u_i  : u_i ^ u_hi;\n    assign wa = !u_kill ? sa :",
        "assign sa = u_i;\n    assign wa = !u_kill ? ((W == 0) ? u_i : u_i ^ u_hi) :",
    ),
    "btb_kill_loses_to_training": (
        "rv64_bpu.sv",
        "  assign u_ent = u_kill ? '0 :",
        "  assign u_ent = (u_kill && !bk_we) ? '0 :"),
    "btb_kill_one_way_only": (
        "rv64_bpu.sv",
        "if (u_kill ? k_half[x/2] :",
        "if (u_kill ? (k_half[x/2] && W == 0) :",
    ),
    "btb_learns_not_taken": (
        "rv64_bpu.sv",
        '  assign bk_we   = u_v && u_tk;',
        '  assign bk_we   = u_v;'),
    "dir_bimodal_never_trains": (
        "rv64_bpu.sv",
        "bim_we[o] = u_dir && (u_pc[OW:1] == OW'(o));",
        "bim_we[o] = 1'b0;",
    ),
    "dir_bimodal_wraps": (
        "rv64_bpu.sv",
        "((ub == 2'b11) ? ub : ub + 2'b01)",
        "(ub + 2'b01)"),
    "dir_bimodal_other_parcel": (
        "rv64_bpu.sv",
        "dir[o] = (h == '0) ? bc[o][1]",
        "dir[o] = (h == '0) ? bc[0][1]"),
    "dir_never_taken_branch_trains": (
        "rv64_bpu.sv",
        "  assign u_know  = u_v && (u_tk || u_match != 2'b00);",
        '  assign u_know  = u_v;'),
    "tage_never_used": (
        "rv64_bpu.sv",
        "dir[o] = (h == '0) ? bc[o][1] :",
        "dir[o] = 1'b1 ? bc[o][1] :"),
    "tage_short_history_first": (
        "rv64_bpu.sv",
        'h[4] ? d[4] : h[3] ? d[3] : h[2] ? d[2] : h[1] ? d[1] : d[0];',
        'h[0] ? d[0] : h[1] ? d[1] : h[2] ? d[2] : h[3] ? d[3] : d[4];'),
    "tage_tag_lacks_pc": (
        "rv64_bpu.sv",
        '    assign tg_want = pc_t   ^ lk',
        '    assign tg_want = lk'),
    "tage_parcel_bit_ignored": (
        "rv64_bpu.sv",
        " && (t_lo[NB*t+o/2] == 1'(o%2));",
        ";",
    ),
    "tage_index_lacks_history": (
        "rv64_bpu.sv",
        'assign lk_nx[AT + b] = (^(phr & M)) ^',
        'assign lk_nx[AT + b] ='),
    "tage_longest_history_cut": (
        "rv64_bpu.sv",
        '      4:       hist_len = PHR;',
        '      4:       hist_len = PHR - 2;'),
    "tage_lookup_after_redirect_used": (
        "rv64_bpu.sv",
        "      if (rec_valid)      lk_v  <= 1'b0;\n      else if (lk_en)",
        '      if (lk_en)'),
    "tage_lookup_replaced_by_straddler": (
        "rv64_bpu.sv",
        "  assign lk_en = nx_valid[2] && nx_group; ",
        "  assign lk_en = nx_valid[2]; "),
    "tage_trains_without_lookup": (
        "rv64_bpu.sv",
        'want  = u_dir && r_lk &&',
        'want  = u_dir &&'),
    "tage_counter_wraps": (
        "rv64_bpu.sv",
        "((uc[t] == 3'd7) ? uc[t] : uc[t] + 3'd1)",
        "(uc[t] + 3'd1)"),
    "tage_new_entry_wrong_way": (
        "rv64_bpu.sv",
        "(u_tk ? 3'd4 : 3'd3)",
        "(u_tk ? 3'd3 : 3'd4)"),
    "tage_new_entry_in_same_table": (
        "rv64_bpu.sv",
        "        for (int j = 0; j <= t; j++) longer[j] = 1'b0;",
        "        for (int j = 0; j < t; j++) longer[j] = 1'b0;"),
    "tage_evicts_useful": (
        "rv64_bpu.sv",
        '    free = longer & ~uu;',
        '    free = longer;'),
    "tage_nothing_ever_ages": (
        "rv64_bpu.sv",
        "(pick[t] || (pick == '0 && longer[t]))",
        '(pick[t])'),
    "tage_useful_when_same": (
        "rv64_bpu.sv",
        '((prov[t] && pd != ad) ||',
        '((prov[t]) ||'),
    "tage_never_skips": (
        "rv64_bpu.sv",
        "  assign skip  = (rnd[1:0] == 2'b00);",
        "  assign skip  = 1'b0;"),
    "tage_new_entry_for_unknown_branch": (
        "rv64_bpu.sv",
        "u_dir && r_lk && u_match != 2'b00 && pd != u_tk;",
        'u_dir && r_lk && pd != u_tk;'),
    "tage_other_banks_counter": (
        "rv64_bpu.sv",
        "uc[t] = tc[3*h +: 3];",
        "uc[t] = tc[2:0];",
    ),
    "itt_never_used": (
        "rv64_bpu.sv",
        '(w_ind[w] && itt_hit)       ? ie :',
        "(1'b0)                      ? ie :"),
    "itt_tag_ignored": (
        "rv64_bpu.sv",
        'assign itt_hit = lk_v && ig[TT] && (ig[TT-1:0] == (pc_t ^ lk[AI + IIW +: TT]));',
        'assign itt_hit = lk_v && ig[TT];'),
    "itt_no_confidence": (
        "rv64_bpu.sv",
        "iw_en  = i_v && !i_good && r_ic == 2'd0;",
        'iw_en  = i_v && !i_good;'),
    "itt_wrong_target_believed": (
        "rv64_bpu.sv",
        '  assign i_good = r_ih && !u_miss;',
        '  assign i_good = r_ih;'),
    "bp_reads_next_block_after_taken": (
        "rv64_fetch.sv",
        '                    (taken && !straddle) ? bp_target : pc_seq;',
        '                    pc_seq;'),
    "bp_straddler_is_a_group": (
        "rv64_fetch.sv",
        '    .nx_group    (!pend),',
        "    .nx_group    (1'b1),"),
    # ------------------------------------------------ floating point, in-order core
    "fp_consumer_does_not_wait_rs1": (
        "rv64_fpipe.sv",
        "assign id_wait = (id_use[0] && coming[id_rs1]) ||",
        "assign id_wait = (1'b0) ||"),
    "fp_consumer_does_not_wait_rs2": (
        "rv64_fpipe.sv",
        "(id_use[1] && coming[id_rs2]) ||",
        "(1'b0) ||"),
    "fp_consumer_does_not_wait_rs3": (
        "rv64_fpipe.sv",
        "(id_use[2] && coming[id_rs3]) ||",
        "(1'b0) ||"),
    "fp_second_writer_overtakes": (
        "rv64_fpipe.sv",
        "(id_we && coming[id_rd]) ||",
        "(1'b0) ||"),
    "fp_ex_not_in_scoreboard": (
        "rv64_fpipe.sv",
        "if (ex_valid && ex_we) coming[ex_rd] = 1'b1;",
        ""),
    "fp_load_not_in_scoreboard": (
        "rv64_fpipe.sv",
        "if ((start && ex_we) || start_load) ",
        "if ((start && ex_we)) "),
    "fp_divider_restarted": (
        "rv64_fpipe.sv",
        "(id_div && (d_busy || (ex_valid && ex_div)));",
        "(id_div && (d_busy));"),
    "fp_divide_result_lost": (
        "rv64_fpipe.sv",
        "assign d_take = d_done && !p_valid;",
        "assign d_take = d_done;"),
    "fp_divide_flags_lost": (
        "rv64_fpipe.sv",
        "d_take ? d_flags : 5'b0;",
        "5'b0;"),
    "fp_x_result_overtakes": (
        "rv64_fpipe.sv",
        "&& (fi_cnt > {3'b000, fi_behind});",
        ";"),
    "fp_x_result_to_x0": (
        "rv64_fpipe.sv",
        "assign fi_push  = p_valid && p_fi && (p_tag[4:0] != 5'd0);",
        "assign fi_push  = p_valid && p_fi;"),
    "fp_csr_does_not_wait": (
        "rv64_core.sv",
        "(a_csr && (fp_busy || (ex0_valid && ex0_fp)));",
        "1'b0;"),
    "fp_csr_ignores_ex": (
        "rv64_core.sv",
        "(a_csr && (fp_busy || (ex0_valid && ex0_fp)));",
        "(a_csr && fp_busy);"),
    "fp_pair_writes_twice": (
        'rv64_core.sv',
        '((b_pipe1 && !b_waw_fi) || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !b_load_use && !a_serial;',
        '(b_pipe1 || pair_mem || pair_cf || pair_sd) && !b_raw_on_a && !b_load_use && !a_serial;'),
    "fp_x_result_not_pending": (
        "rv64_core.sv",
        "if (commit0 && ex0_fi && ex0_rd != 5'd0) ",
        "if (1'b0) "),
    "fp_x_writer_not_held": (
        "rv64_core.sv",
        "((ex0_reg_we || ex0_fi) && pend[ex0_rd])",
        "(ex0_reg_we && pend[ex0_rd])"),
    "fp_dead_load_unmarks_x_result": (
        "rv64_core.sv",
        "m2_over && !m2_over_fi)",
        "m2_over)"),
    "fp_older_load_overwrites_x_result": (
        "rv64_core.sv",
        "assign m2_over_fi = m1a_valid && m1a_fi && m1a_rd == m2a_rd;",
        "assign m2_over_fi = 1'b0;"),
    "fp_fs_off_ignored": (
        "rv64_core.sv",
        "assign fp_illegal = (ex0_fp_any && fs_off) ||",
        "assign fp_illegal = (1'b0) ||"),
    "fp_reserved_frm_ignored": (
        "rv64_core.sv",
        "frm[2] && (frm[1:0] != 2'b00));",
        "1'b0);"),
    "fp_illegal_load_still_walks": (
        "rv64_core.sv",
        "&& !mem_misaligned && !priv_illegal;",
        "&& !mem_misaligned;"),
    "fp_operand_replaced_by_late_int": (
        "rv64_core.sv",
        "ex0_rs2_late <= a_rs2_late && !a_fp_use[1];",
        "ex0_rs2_late <= a_rs2_late;"),
    "fp_single_load_not_boxed": (
        "rv64_core.sv",
        "? fl_raw : {32'hFFFF_FFFF, fl_raw[31:0]};",
        "? fl_raw : {32'h0, fl_raw[31:0]};"),
    "fp_late_load_always_single": (
        "rv64_core.sv",
        "(m2a_fwr ? m2a_funct3[0] : late_id[3])",
        "(m2a_fwr ? m2a_funct3[0] : 1'b0)"),
    "fp_late_load_port_taken": (
        "rv64_core.sv",
        "(late_fl ? !m2a_fwr :",
        "(late_fl ? 1'b1 :"),
    "fp_static_rounding_ignored": (
        "rv64_core.sv",
        ".rm (ex0_funct3 == 3'd7 ? frm : ex0_funct3),",
        ".rm (frm),"),
    "fp_load_does_not_dirty_fs": (
        "rv64_core.sv",
        ".fp_dirty        (commit0 && ex0_fp_we),",
        ".fp_dirty        (commit0 && ex0_fp_we && ex0_fp),"),
    "fp_flags_do_not_dirty_fs": (
        "rv64_csr.sv",
        "if (fp_dirty || fp_flags != 5'd0) st_fs <= 2'd3;",
        "if (fp_dirty) st_fs <= 2'd3;"),
    "fp_flags_replace": (
        "rv64_csr.sv",
        "fflags <= fflags | fp_flags; ",
        "if (fp_flags != 5'd0) fflags <= fp_flags; "),
    "fp_csr_write_does_not_dirty_fs": (
        "rv64_csr.sv",
        "            st_fs <= 2'd3;\n            if (addr[0]) fflags",
        "            if (addr[0]) fflags"),
    "fp_csrs_exist_with_fs_off": (
        "rv64_csr.sv",
        "exists = !fs_off;",
        "exists = 1'b1;"),
    "fp_sd_missing_in_sstatus": (
        "rv64_csr.sv",
        "assign sstatus_r = {st_fs == 2'd3, 27'b0,",
        "assign sstatus_r = {1'b0, 27'b0,"),
    "fp_frm_of_fcsr_wrong": (
        "rv64_csr.sv",
        "addr[0] ? wdata[7:5] : wdata[2:0];",
        "wdata[2:0];"),
    "fp_reserved_rm_accepted": (
        "rv64_decoder.sv",
        "if (fp_rm && (funct3 == 3'd5 || funct3 == 3'd6)) illegal = 1'b1;",
        ""),
    "fp_quad_format_accepted": (
        "rv64_decoder.sv",
        "        fp_use   = 3'b011;\n        illegal  = !FPU || inst[26];",
        "        fp_use   = 3'b011;\n        illegal  = !FPU;"),
    "fp_sqrt_rs2_ignored": (
        "rv64_decoder.sv",
        "            fp_use  = 3'b001;\n            if (rs2f != 5'd0) illegal = 1'b1;",
        "            fp_use  = 3'b001;"),
    "fp_cvt_same_format_accepted": (
        "rv64_decoder.sv",
        "if (rs2f != {4'b0, !inst[25]}) illegal = 1'b1;",
        ""),
    "rvc_fsd_wrong_offset": (
        "rv64_rvc_expand.sv",
        "enc_s(uimm_ld, rs2p, rs1p, 3'b011) | 32'h4;            // c.fsd",
        "enc_s(uimm_lw, rs2p, rs1p, 3'b011) | 32'h4;            // c.fsd"),
    "rvc_fldsp_as_cl": (
        "rv64_rvc_expand.sv",
        "enc_i(uimm_ldsp, 5'd2, 3'b011, rd, O_FLD);",
        "enc_i(uimm_sdsp, 5'd2, 3'b011, rd, O_FLD);"),
    "regfile_f0_is_zero": (
        "rv64_regfile.sv",
        "assign rd0 = (ZERO && ra0 == 5'd0)",
        "assign rd0 = (ra0 == 5'd0)"),
    # ------------------------------------------------ floating point, out-of-order core
    "ooo_fp_third_operand_not_waited": (
        'rv64_ooo_iq.sv',
        '& (r3 | w3 | h3) & ~(kmul',
        '& ~(kmul'),
    "ooo_fp_third_operand_miss_not_cancelled": (
        "rv64_ooo_iq.sv",
        "&& (q_r3 || p != 0)) || ld_hit;",
        ") || ld_hit;"),
    "ooo_fp_third_operand_misses_wakeup": (
        "rv64_ooo_iq.sv",
        "r3 <= r3 | w3;",
        "r3 <= r3;"),
    "ooo_fp_slot1_third_dep_ignored": (
        "rv64_ooo_rename.sv",
        "begin rs3_p[i] = got[j]; d3 = 1'b1; end",
        "d3 = 1'b1;",
    ),
    "ooo_fp_slot1_third_ready_too_early": (
        "rv64_ooo_core.sv",
        "m3 != '0) && !dp[2]",
        "m3 != '0)",
    ),
    "ooo_fp_third_bypass_missing": (
        "rv64_ooo_core.sv",
        "x0_op3 = (x0_r3 & {64{x0_o3[0]}}) | (ld_val & {64{x0_o3[1]}});",
        "x0_op3 = (x0_r3 & {64{x0_o3[0]}});"),
    "ooo_fp_wakes_too_early": (
        "rv64_ooo_core.sv",
        "!d_kind[g][1] && !d_fp[g];",
        "!d_kind[g][1];"),
    "ooo_fp_done_at_issue": (
        "rv64_ooo_core.sv",
        "assign x0_wr = x0_v && !x0_mul && !x0_div && !x0_fp;",
        "assign x0_wr = x0_v && !x0_mul && !x0_div;"),
    "ooo_fp_mul_clash": (
        "rv64_ooo_core.sv",
        "assign mul_ok  = !fs_v[FL-2];",
        "assign mul_ok  = 1'b1;"),
    "ooo_fp_squash_ignored": (
        "rv64_ooo_core.sv",
        "{fs_v[FL-1:1] & ~fs_dead, go}",
        "{fs_v[FL-1:1], go}"),
    "ooo_fp_squash_hits_older": (
        "rv64_ooo_core.sv",
        "assign fs_dead[g] = flush || (kill && age > kill_age);",
        "assign fs_dead[g] = flush || kill;"),
    "ooo_fp_flush_ignored": (
        "rv64_ooo_core.sv",
        "assign fs_dead[g] = flush || (kill && age > kill_age);",
        "assign fs_dead[g] = (kill && age > kill_age);"),
    "ooo_fdiv_squash_ignored": (
        "rv64_ooo_core.sv",
        "assign fd_kill = fd_busy && (flush || (kill && fd_age > kill_age));",
        "assign fd_kill = 1'b0;"),
    "ooo_fdiv_squash_hits_older": (
        "rv64_ooo_core.sv",
        "assign fd_kill = fd_busy && (flush || (kill && fd_age > kill_age));",
        "assign fd_kill = fd_busy && (flush || kill);"),
    "ooo_fdiv_loses_write_port": (
        "rv64_ooo_core.sv",
        "assign fd_fin  = fd_done && !mu_v && !fp_v && !dv_fin;",
        "assign fd_fin  = fd_done;"),
    "ooo_fdiv_busy_ignored": (
        "rv64_ooo_core.sv",
        "assign fdiv_ok = !fd_busy && !(x0_v && x0_fp && x0_fdiv);",
        "assign fdiv_ok = 1'b1;"),
    "ooo_fdiv_second_in_a_row": (
        "rv64_ooo_core.sv",
        "assign fdiv_ok = !fd_busy && !(x0_v && x0_fp && x0_fdiv);",
        "assign fdiv_ok = !fd_busy;"),
    "ooo_fp_flags_when_executed": (
        "rv64_ooo_core.sv",
        ".fp_flags        (c_flags),",
        ".fp_flags        (fp_v ? fp_fl : fd_fin ? fd_fl : 5'd0),",
    ),
    "ooo_fp_flags_of_lane1_lost": (
        "rv64_ooo_core.sv",
        ".fp_flags        (c_flags),",
        ".fp_flags        (c_fl[0]),",
    ),
    "ooo_fp_stale_flags_count": (
        "rv64_ooo_core.sv",
        "(commit[g] && rb_fp[n]) ? fl",
        "commit[g] ? fl",
    ),
    "ooo_fp_div_flags_lost": (
        "rv64_ooo_core.sv",
        "else if (fd_fin) rb_fl[fd_rob] <= fd_fl;",
        "else if (fd_fin) rb_fl[fd_rob] <= 5'd0;"),
    "ooo_fp_fs_not_dirty_lane1": (
        "rv64_ooo_core.sv",
        "assign c_fwe = FPU && (c_fpr != '0);",
        "assign c_fwe = FPU && c_fpr[0];",
    ),
    "ooo_fp_fs_off_ignored": (
        "rv64_ooo_core.sv",
        "(d_fst[g] && fs_off) ||",
        "(d_fst[g] && 1'b0) ||"),
    "ooo_fp_bad_frm_ignored": (
        "rv64_ooo_core.sv",
        "frm[2] && frm[1:0] != 2'b00);",
        "1'b0);"),
    "ooo_fp_static_rounding_ignored": (
        "rv64_ooo_core.sv",
        "assign rm    = (x0_f3 == 3'd7) ? frm : x0_f3;",
        "assign rm    = frm;"),
    "ooo_fp_load_hit_not_boxed": (
        'rv64_ooo_lsu.sv',
        '.ld_box     (m1_box),',
        ".ld_box     (1'b0),"),
    "ooo_fp_late_load_not_boxed": (
        'rv64_ooo_lsu.sv',
        '.box (q_box[g]), .data (fl_data)',
        ".box (1'b0), .data (fl_data)"),
    "ooo_fp_special_load_not_boxed": (
        'rv64_ooo_lsu.sv',
        '.box (a_box), .data (sp_rdata)',
        ".box (1'b0), .data (sp_rdata)"),
    # ------------------------------------------------ devices and their interrupts
    "uart_overrun_overwrites": (
        "rv64_uart.sv",
        "if (rx_push && !rx_full) rx_mem[",
        "if (rx_push) rx_mem["),
    "uart_full_fifo_wraps": (
        "rv64_uart.sv",
        "&& !dlab && !tx_full;",
        "&& !dlab;"),
    "uart_overrun_not_cleared": (
        "rv64_uart.sv",
        "else if (re && addr == 3'd5)      overrun <= 1'b0;",
        ""),
    "uart_divisor_write_sends": (
        "rv64_uart.sv",
        "assign tx_push  = we && (addr == 3'd0) && !dlab &&",
        "assign tx_push  = we && (addr == 3'd0) &&"),
    "uart_iir_read_keeps_irq": (
        "rv64_uart.sv",
        "else if (re && addr == 3'd2 && iir[3:0] == 4'b0010) thre_irq <= 1'b0;",
        ""),
    "uart_enable_raises_nothing": (
        "rv64_uart.sv",
        " || (ier_we && wdata[1] && !ier[1] && tx_empty))",
        ")"),
    "uart_loop_leaks": (
        "rv64_uart.sv",
        "assign tx_valid = !tx_empty && !loop;",
        "assign tx_valid = !tx_empty;"),
    "plic_threshold_inclusive": (
        "rv64_plic.sv",
        'irq_s[h] <= best_prio[2*h+1] > threshold[2*h+1];',
        'irq_s[h] <= best_prio[2*h+1] >= threshold[2*h+1];'),
    "plic_ties_to_highest": (
        "rv64_plic.sv",
        "&& prio[i] > best_prio[c]) begin",
        "&& prio[i] >= best_prio[c] && prio[i] != 3'd0) begin"),
    "plic_served_source_pends": (
        "rv64_plic.sv",
        "if (src[i] && !serving[i]) pending",
        "if (src[i]) pending"),
    "plic_claim_keeps_pending": (
        "rv64_plic.sv",
        "          pending[i] <= 1'b0;\n",
        ""),
    "plic_completes_for_other_context": (
        "rv64_plic.sv",
        "== 32'(i) && en_cx[i]) serving",
        "== 32'(i)) serving"),
    "plic_threshold_read_claims": (
        "rv64_plic.sv",
        "assign claim    = re && is_ctx && be[7];",
        "assign claim    = re && is_ctx;"),
    "device_read_always_8_bytes": (
        "rv64_biu.sv",
        "(pick != ID_U || u_be == 8'hFF)      ? 3'd3 :",
        "1'b1 ? 3'd3 :"),
    "csr_undelegated_s_interrupt_cause": (
        'rv64_csr.sv',
        "assign irqs        = (m_int != 12'b0) ? m_int : s_int;",
        "assign irqs        = (m_int & 12'h888) | s_int;"),
    "csr_supervisor_interrupts_in_wrong_order": (
        'rv64_csr.sv',
        "    else if (irqs[9])  irq_cause = {1'b1, 63'd9};     // supervisor external\n    else if (irqs[1])",
        "    else if (irqs[9] && !irqs[1])  irq_cause = {1'b1, 63'd9};\n    else if (irqs[1])"),
    "csr_write_pairs_with_next": (
        'rv64_core.sv',
        "(a_csr && (q_inst0[13:12] == 2'b01 || a_rs1 != 5'd0)) ||",
        ""),
    "csr_seip_pin_latched": (
        "rv64_csr.sv",
        "rdata[9] && !(addr == 12'h344 && !seip),",
        "rdata[9],"),
    "csr_seip_pin_ignored": (
        "rv64_csr.sv",
        "seip || irq_external_s, 1'b0,",
        "seip, 1'b0,"),
    # floating point
    "fp_boxing_unchecked": (
        "rv64_fpu_unpack.sv",
        "assign unboxed = !dbl && (raw[63:32] != 32'hFFFF_FFFF);",
        "assign unboxed = !dbl && (raw[62:32] != 31'h7FFF_FFFF);",
    ),
    "fp_unboxed_signals": (
        "rv64_fpu_unpack.sv",
        "assign is_snan = !unboxed && e_ones",
        "assign is_snan = e_ones",
    ),
    "fp_subnormal_exponent": (
        "rv64_fpu_unpack.sv",
        "raw[29:23]}) | {10'b0, e_zero};",
        "raw[29:23]});",
    ),
    "fp_unboxed_sign": (
        "rv64_fpu_unpack.sv",
        "(dbl ? raw[63] : raw[31]) && !unboxed;",
        "(dbl ? raw[63] : raw[31]);",
    ),
    "fp_ties_never_up": (
        "rv64_fpu_round.sv",
        "g && (l || r || s)) ||",
        "g && (r || s)) ||",
    ),
    "fp_rmm_like_rne": (
        "rv64_fpu_round.sv",
        "(rm == RM_RMM && g) ||",
        "(rm == RM_RMM && g && (l || r || s)) ||",
    ),
    "fp_tiny_before_rounding": (
        "rv64_fpu_round.sv",
        "assign tiny     = !sig[52] && !(ones && inc_fine);",
        "assign tiny     = !sig[52];",
    ),
    "fp_tiny_wrong_place": (
        "rv64_fpu_round.sv",
        "(rm == RM_RNE || rm == RM_RMM) && r) ||",
        "(rm == RM_RNE || rm == RM_RMM)) ||",
    ),
    "fp_tiny_away": (
        "rv64_fpu_round.sv",
        "(away && (r || s));",
        "(away && r);",
    ),
    "fp_tiny_low_bits": (
        "rv64_fpu_round.sv",
        "(!dbl || sig[28:0] == 29'h1FFF_FFFF) && g;",
        "g;",
    ),
    "fp_s_sticky_lost": (
        "rv64_fpu_round.sv",
        "((sig[26:0] != 27'b0) || guard || next || sticky);",
        "(sig[26:0] != 27'b0);",
    ),
    "fp_overflow_by_carry": (
        "rv64_fpu_round.sv",
        " ||\n                   (dbl ? (packed_up[62:52] == 11'h7FF) : (packed_up[59:52] == 8'hFF));",
        ";",
    ),
    "fp_overflow_wraps": (
        "rv64_fpu_round.sv",
        "(dbl ? (exp[10:0] == 11'h7FF) : (exp[7:0] == 8'hFF)) ||\n",
        "\n",
    ),
    "fp_overflow_far": (
        "rv64_fpu_round.sv",
        "(exp[12:11] != 2'b0) || ",
        "exp[12] || ",
    ),
    "fp_overflow_far_s": (
        "rv64_fpu_round.sv",
        "(!dbl && exp[10:8] != 3'b0) ||",
        "(!dbl && exp[9:8] != 2'b0) ||",
    ),
    "fp_overflow_rounding": (
        "rv64_fpu_round.sv",
        "(rm == RM_RNE) || (rm == RM_RMM) || away;",
        "(rm == RM_RNE) || (rm == RM_RMM);",
    ),
    "fp_overflow_exact": (
        "rv64_fpu_round.sv",
        "assign nx = inexact || too_big;",
        "assign nx = inexact;",
    ),
    "fpu_nmadd_sign": (
        "rv64_fpu.sv",
        "is_madd ? (c_sign ^ in_op[0]) : p_sign;",
        "is_madd ? (c_sign ^ in_op[1] ^ in_op[0]) : p_sign;",
    ),
    "fpu_zero_sum_sign": (
        "rv64_fpu.sv",
        "? (s3_rm == RM_RDN) : s3_sign;",
        "? 1'b0 : s3_sign;",
    ),
    "fpu_int_word_zero_ext": (
        "rv64_fpu.sv",
        "{{32{in_a[31] && !in_op[0]}}, in_a[31:0]};",
        "{{32{in_a[31]}}, in_a[31:0]};",
    ),
    "fpu_int_unsigned_neg": (
        "rv64_fpu.sv",
        "assign int_neg = int_ext[63] && !in_op[0];",
        "assign int_neg = int_ext[63];",
    ),
    "fpu_zero_c_exponent": (
        "rv64_fpu.sv",
        "xc_exp = min_exp;",
        "xc_exp = 11'd1;",
    ),
    "fpu_narrow_source_format": (
        "rv64_fpu.sv",
        ".dbl(in_fmt ^ is_f2f)",
        ".dbl(in_fmt)",
    ),
    "fpu_zero_product_moves_c": (
        "rv64_fpu.sv",
        "(!is_f2i && p_zero);",
        "1'b0;",
    ),
    "fpu_zero_b_moves_c": (
        "rv64_fpu.sv",
        "assign p_zero     = a_zero || (use_b && b_zero);",
        "assign p_zero     = a_zero;",
    ),
    "fpu_hidden_row": (
        "rv64_fpu.sv",
        "(s1_b_sig[51] ? {3'b0, s1_a_sig[51:0]} : 55'b0)",
        "55'b0",
    ),
    "fpu_far_c_wraps": (
        "rv64_fpu.sv",
        "assign gone    = !c_stays && (s1_shift[11:8] != 4'b0);",
        "assign gone    = 1'b0;",
    ),
    "fpu_gone_sticky": (
        "rv64_fpu.sv",
        "{163'b0, s1_c_sig != 64'b0}",
        "164'b0",
    ),
    "fpu_sticky_128": (
        "rv64_fpu.sv",
        "st1 = (al0[127:100] != 28'b0);",
        "st1 = 1'b0;",
    ),
    "fpu_sticky_192": (
        "rv64_fpu.sv",
        "st1 = (s1_c_sig != 64'b0);",
        "st1 = 1'b0;",
    ),
    "fpu_sticky_48": (
        "rv64_fpu.sv",
        "st2 = (al1[47:0] != 48'b0);",
        "st2 = (al1[31:0] != 32'b0);",
    ),
    "fpu_sticky_12": (
        "rv64_fpu.sv",
        "st3 = (al2[11:0] != 12'b0);",
        "st3 = (al2[7:0] != 8'b0);",
    ),
    "fpu_sticky_1": (
        "rv64_fpu.sv",
        "st4 = al3[0];",
        "st4 = 1'b0;",
    ),
    "fpu_sticky_lsb": (
        "rv64_fpu.sv",
        "al4[0] || st1 ||",
        "st1 ||",
    ),
    "fpu_large_c_moves": (
        "rv64_fpu.sv",
        "assign c_stays = s1_c_only || s1_shift[12];",
        "assign c_stays = s1_c_only;",
    ),
    "fpu_room_of_s": (
        "rv64_fpu.sv",
        "top_exp - (s1_dbl ? 13'd1 : 13'd897);",
        "top_exp - (s1_dbl ? 13'd1 : 13'd896);",
    ),
    "fpu_inf_times_zero_nan": (
        "rv64_fpu.sv",
        "early_nv  = s1_snan || s1_inf_x_zero ||",
        "early_nv  = s1_snan || (s1_inf_x_zero && !s1_nan) ||",
    ),
    "fpu_inf_minus_inf_nan": (
        "rv64_fpu.sv",
        "(inf_minus_inf && !s1_nan);",
        "inf_minus_inf;",
    ),
    "fpu_inf_plus_inf": (
        "rv64_fpu.sv",
        "assign inf_minus_inf = s1_p_inf && s1_c_inf && sub;",
        "assign inf_minus_inf = s1_p_inf && s1_c_inf;",
    ),
    "fpu_c_inf_sign": (
        "rv64_fpu.sv",
        "s1_dbl ? {s1_p_inf ? s1_p_sign : s1_c_sign,",
        "s1_dbl ? {s1_p_sign,",
    ),
    "fpu_min_of_zeros": (
        "rv64_fpu.sv",
        "early_res = (less0 ^ s1_op[0])",
        "early_res = (less ^ s1_op[0])",
    ),
    "fpu_max_nan_result": (
        "rv64_fpu.sv",
        "else if (s1_a_nan)        early_res = can_b;",
        "else if (s1_a_nan)        early_res = can_nan;",
    ),
    "fpu_feq_signals": (
        "rv64_fpu.sv",
        "(s1_op[1:0] == 2'd2) ? (s1_a_snan || s1_b_snan) :",
        "(s1_op[1:0] == 2'd1) ? (s1_a_snan || s1_b_snan) :",
    ),
    "fpu_less_negative": (
        "rv64_fpu.sv",
        "s1_sa ? (!s1_lt && !s1_eq) : s1_lt;",
        "s1_sa ? !s1_lt : s1_lt;",
    ),
    "fpu_equal_zeros": (
        "rv64_fpu.sv",
        "assign equal = (s1_a_zero && s1_b_zero) || ",
        "assign equal = ",
    ),
    "fpu_class_quiet": (
        "rv64_fpu.sv",
        "s1_a_nan && !s1_a_snan, s1_a_snan,",
        "s1_a_nan, s1_a_snan,",
    ),
    "fpu_mv_x_zero_ext": (
        "rv64_fpu.sv",
        "{{32{s1_a[31]}}, s1_a[31:0]};",
        "{32'b0, s1_a[31:0]};",
    ),
    "fpu_mv_f_unboxed": (
        "rv64_fpu.sv",
        "FPU_MV_F: early_res = s1_dbl ? s1_a : {32'hFFFF_FFFF, s1_a[31:0]};",
        "FPU_MV_F: early_res = s1_a;",
    ),
    "fpu_sum_sign_ext": (
        "rv64_fpu.sv",
        "assign r5 = {{2{s2_sub}}, s2_c};",
        "assign r5 = {1'b0, s2_sub, s2_c};",
    ),
    "fpu_borrow": (
        "rv64_fpu.sv",
        "c_larger ? ~sum0[163:0] : sum1[163:0];",
        "c_larger ? ~sum0[163:0] : sum0[163:0];",
    ),
    "fpu_negative_sum": (
        "rv64_fpu.sv",
        "c_larger ? ~sum0[163:0] : sum1[163:0];",
        "c_larger ? -sum0[163:0] : sum1[163:0];",
    ),
    "fpu_lead_at_sign": (
        "rv64_fpu.sv",
        "{ind[164] | ind[163], ind[162:0]}",
        "ind[163:0]",
    ),
    "fpu_stop_ignored": (
        "rv64_fpu.sv",
        "stop[i] = !s2_room_big && (s2_room == 8'(163 - i));",
        "stop[i] = 1'b0;",
    ),
    "fpu_stop_wraps": (
        "rv64_fpu.sv",
        "stop[i] = !s2_room_big && (",
        "stop[i] = (",
    ),
    "fpu_once_more_at_stop": (
        "rv64_fpu.sv",
        "assign once_more = !n2[163] && !at_stop;",
        "assign once_more = !n2[163];",
    ),
    "fpu_at_stop_wraps": (
        "rv64_fpu.sv",
        "assign at_stop   = !s3_room_big && ({",
        "assign at_stop   = ({",
    ),
    "fpu_no_correction": (
        "rv64_fpu.sv",
        "assign n3        = once_more ? n2[162:98] : n2[163:99];",
        "assign n3        = n2[163:99];",
    ),
    "fpu_exponent_correction": (
        "rv64_fpu.sv",
        "assign e_norm = once_more ? e_less : e_pred;",
        "assign e_norm = e_pred;",
    ),
    "fpu_subnormal_exponent": (
        "rv64_fpu.sv",
        "s4_exp       <= n3[163] ? e_norm : 13'd0;",
        "s4_exp       <= e_norm;",
    ),
    "fpu_low_bits_a": (
        "rv64_fpu.sv",
        "(n1[82:0] != 83'b0);",
        "1'b0;",
    ),
    "fpu_low_bits_b": (
        "rv64_fpu.sv",
        "n2[92:87] != 6'b0,",
        "1'b0,",
    ),
    "fpu_low_bit_lost": (
        "rv64_fpu.sv",
        "{n2[98:93] != 6'b0,",
        "{n2[97:93] != 5'b0,",
    ),
    "fpu_f2i_negate": (
        "rv64_fpu.sv",
        "+ {63'b0, i_inc ^ s4_sign};",
        "+ {63'b0, i_inc || s4_sign};",
    ),
    "fpu_f2i_max_l": (
        "rv64_fpu.sv",
        "i_ok = (s4_ity[0] || !i_sum[63]) &&",
        "i_ok =",
    ),
    "fpu_f2i_min_l": (
        "rv64_fpu.sv",
        "(!s4_ity[0] && i_sum[63] &&",
        "(!s4_ity[0] &&",
    ),
    "fpu_f2i_wu_zero_ext": (
        "rv64_fpu.sv",
        "s4_ity[1]             ? i_sum : {{32{i_sum[31]}}",
        "s4_ity[1]             ? i_sum : {{32{i_sum[31] && !s4_ity[0]}}",
    ),
    "fpu_f2i_round_even": (
        "rv64_fpu.sv",
        "s4_sig[0] && (low || i_mag[0]))",
        "s4_sig[0] && low)",
    ),
    "fpu_f2i_down": (
        "rv64_fpu.sv",
        "(s4_rm == RM_RDN && s4_sign && i_nx)",
        "(s4_rm == RM_RDN && s4_sign && s4_sig[0])",
    ),
    "fpu_f2i_min_w": (
        "rv64_fpu.sv",
        "i_sum[62:31] == 32'hFFFF_FFFF",
        "i_sum[62:32] == 31'h7FFF_FFFF",
    ),
    "fpu_f2i_max_w": (
        "rv64_fpu.sv",
        "i_sum[63:32] == 32'b0 && (s4_ity[0] || !i_sum[31])",
        "i_sum[63:32] == 32'b0",
    ),
    "fpu_f2i_minus_zero": (
        "rv64_fpu.sv",
        "i_ok = i_zero || (",
        "i_ok = (i_mag == 64'b0) || (",
    ),
    "fpu_f2i_too_big": (
        "rv64_fpu.sv",
        "s1_shift[12] || s1_a_nan || s1_a_inf;",
        "s1_a_nan || s1_a_inf;",
    ),
    "fpu_f2i_nan_sign": (
        "rv64_fpu.sv",
        "s2_f2i_neg   <= s1_sa && !s1_a_nan;",
        "s2_f2i_neg   <= s1_sa;",
    ),
    "fpu_f2i_flags": (
        "rv64_fpu.sv",
        "(s4_f2i_bad || !i_ok) ? 5'b10000 :",
        "(s4_f2i_bad || !i_ok) ? {4'b1000, i_nx} :",
    ),
    "fpu_rm_too_late": (
        "rv64_fpu.sv",
        "    s3_rm        <= s2_rm;",
        "    s3_rm        <= s1_rm;",
    ),
    "fpu_tag_too_early": (
        "rv64_fpu.sv",
        "    s4_tag       <= s3_tag;",
        "    s4_tag       <= s2_tag;",
    ),
    "fds_kill_keeps_result": (
        "rv64_fdivsqrt.sv",
        "end else if (kill) begin",
        "end else if (kill && state != DONE) begin",
    ),
    "fds_start_beats_kill": (
        "rv64_fdivsqrt.sv",
        "end else if (kill) begin",
        "end else if (kill && !(start && state == IDLE)) begin",
    ),
    "fds_take_ignored": (
        "rv64_fdivsqrt.sv",
        "default: if (take) state <= IDLE;",
        "default: state <= IDLE;",
    ),
    "fds_sqrt_sees_b": (
        "rv64_fdivsqrt.sv",
        "sn   <= a_snan || (b_snan && !in_sqrt);",
        "sn   <= a_snan || b_snan;",
    ),
    "fds_sqrt_b_sign": (
        "rv64_fdivsqrt.sv",
        "sign <= a_sign ^ (b_sign && !in_sqrt);",
        "sign <= a_sign ^ b_sign;",
    ),
    "fds_sqrt_minus_zero": (
        "rv64_fdivsqrt.sv",
        "invalid   = sqrt ? (sign && !az && !an)",
        "invalid   = sqrt ? (sign && !an)",
    ),
    "fds_inf_by_zero_dz": (
        "rv64_fdivsqrt.sv",
        "{1'b0, bz && !ai, 3'b0};",
        "{1'b0, bz, 3'b0};",
    ),
    "fds_zero_by_x": (
        "rv64_fdivsqrt.sv",
        "sp_result = dbl ? {sign, {11{!(az || bi)}}, 52'b0}",
        "sp_result = dbl ? {sign, {11{!bi}}, 52'b0}",
    ),
    "fds_normalise_b": (
        "rv64_fdivsqrt.sv",
        "else if (ma[52] && mb[52]) state <= ITER;",
        "else if (ma[52]) state <= ITER;",
    ),
    "fds_normalise_exponent": (
        "rv64_fdivsqrt.sv",
        "ea <= ea - {7'b0, nrm_bytes, nrm_bits};",
        "ea <= ea - {7'b0, 3'b0, nrm_bits};",
    ),
    "fds_odd_exponent": (
        "rv64_fdivsqrt.sv",
        "(sqrt && !ea[0]) ?",
        "(sqrt && ea[0]) ?",
    ),
    "fds_step_stale_q": (
        "rv64_fdivsqrt.sv",
        "assign f1   = sqrt ? {2'b0, q0, 1'b0}",
        "assign f1   = sqrt ? {2'b0, q, 1'b0}",
    ),
    "fds_short_s": (
        "rv64_fdivsqrt.sv",
        "(dbl ? pos[27] : pos[12]) state",
        "(dbl ? pos[27] : pos[11]) state",
    ),
    "fds_short_d": (
        "rv64_fdivsqrt.sv",
        "(dbl ? pos[27] : pos[12]) state",
        "(dbl ? pos[26] : pos[12]) state",
    ),
    "fds_no_normalise": (
        "rv64_fdivsqrt.sv",
        "assign qn        = q[55] ? q : {q[54:0], 1'b0};",
        "assign qn        = q;",
    ),
    "fds_remainder_ignored": (
        "rv64_fdivsqrt.sv",
        "lost || qs[0] || (rem != 58'b0);",
        "lost || qs[0];",
    ),
    "fds_shifted_out": (
        "rv64_fdivsqrt.sv",
        "sticky  <= lost || qs[0] ||",
        "sticky  <= qs[0] ||",
    ),
    "fds_shift_wraps": (
        "rv64_fdivsqrt.sv",
        "if (below[12:6] != 7'b0) begin",
        "if (1'b0) begin",
    ),
    "fds_smallest_normal": (
        "rv64_fdivsqrt.sv",
        "!below[12] && (below != 13'd0);",
        "!below[12];",
    ),
    "fds_flags_of_s": (
        "rv64_fdivsqrt.sv",
        "(dbl ? 13'd1 : 13'd897) - en;",
        "(dbl ? 13'd1 : 13'd896) - en;",
    ),
    "fds_tag_late": (
        "rv64_fdivsqrt.sv",
        "        tag  <= in_tag;\n",
        "",
    ),
    # (end of floating point)
    # ----------------------------------------------------------------- caches
    "dcache_store_not_dirty": (
        'rv64_dcache.sv',
        "if (st_ack && p1_h[w])       dirty[p1_idx] <= 1'b1;",
        "if (st_ack && p1_h[w] && w != 2) dirty[p1_idx] <= 1'b1;"),
    "dcache_atomic_not_dirty": (
        "rv64_dcache.sv",
        "if (amo_write && amo_way[w]) dirty[p1_idx] <= 1'b1;", ";"),
    "dcache_writeback_to_wrong_tag": (
        "rv64_dcache.sv",
        "{go0 ? p0_vt : p1_vt, go_idx};", "{p0_vt, go_idx};"),
    "dcache_no_writeback": (
        "rv64_dcache.sv",
        'assign wb_push  = (go && go_dirty) || fl_wb || cbo_wb || pb_push;',
        'assign wb_push  = fl_wb || cbo_wb || pb_push;'),
    "fencei_overwrites_writeback_queue": (
        "rv64_dcache.sv",
        "p1_d != '0 && !wb_full;", "p1_d != '0;"),
    "fencei_done_before_the_writes": (
        "rv64_dcache.sv",
        "S_DRAIN: if (wb_v == '0) state <= S_DONE;", "S_DRAIN: state <= S_DONE;"),
    "dcache_writeback_forgotten_when_sent": (
        "rv64_dcache.sv",
        'if (wb_v[wb_head] && wr_ack && ',
        'if (wb_v[wb_head] && wr_sent && '),
    "dcache_sends_oldest_line_again": (
        "rv64_dcache.sv",
        "assign snd_data[g] = dat[wb_snd];", "assign snd_data[g] = dat[wb_head];"),
    "dcache_uncached_write_twice": (
        "rv64_dcache.sv",
        "(state == S_UNC && sp_we && !unc_sent);", "(state == S_UNC && sp_we);"),
    "biu_next_write_before_address_taken": (
        "rv64_biu.sv",
        "assign w_sent        = w_req && (aw_done || m_axi_awready) &&", "assign w_sent        = w_req &&"),
    "dcache_store_hits_with_later_stores_line": (
        "rv64_dcache.sv",
        "assign st_hit   = st_req && !pf_turn &&", "assign st_hit   = st_req &&"),
    "dcache_no_refill_for_later_stores": (
        "rv64_dcache.sv",
        '&& !(PF_FILL ? p1_fill : fill_valid) && pf_req) ||',
        "&& 1'b0) ||"),
    "sb_later_stores_lost_track_of": (
        'rv64_dmem.sv',
        "    else if (sb_pop && !(pf_done || pf_skip) && pf_n != (SW+1)'(1)) pf_n <= pf_n - 1'b1;\n",
        ''),
    "ooo_sq_later_stores_lost_track_of": (
        "rv64_ooo_lsu.sv",
        "pf_n != (SW+1)'(1))      pf_n <= pf_n - 1'b1;", "1'b0)      pf_n <= pf_n - 1'b1;"),
    "dcache_victim_always_way0": (
        "rv64_dcache.sv",
        "assign p0_vw = (p0_e != '0) ? lowest(p0_e) : p0_lru;",
        "assign p0_vw = WAYS'(1);"),
    "dcache_lru_not_updated": (
        "rv64_dcache.sv",
        ".t_en  ({go, st_ack || look_hit, ldq && ld_way != '0}),",
        ".t_en  ({go, st_ack || look_hit, 1'b0}),"),
    "plru_points_to_used_half": (
        "rv64_plru.sv",
        "if (t_en[t]) top[t_idx[t]] <= t_low[t];", "if (t_en[t]) top[t_idx[t]] <= !t_low[t];"),
    "plru_low_half_points_to_used_way": (
        "rv64_plru.sv",
        "lo[t_idx[t]] <= t_w0[t];", "lo[t_idx[t]] <= !t_w0[t];"),
    "plru_high_half_points_to_used_way": (
        "rv64_plru.sv",
        "hi[t_idx[t]] <= t_w2[t];", "hi[t_idx[t]] <= !t_w2[t];"),
    "plru8_low_quarter_points_to_used": (
        "rv64_plru.sv",
        "lo[t_idx[t]] <= t_lo[t];", "lo[t_idx[t]] <= !t_lo[t];"),
    "plru8_high_quarter_points_to_used": (
        "rv64_plru.sv",
        "hi[t_idx[t]] <= t_hi[t];", "hi[t_idx[t]] <= !t_hi[t];"),
    "plru8_way_points_to_used": (
        "rv64_plru.sv",
        "t_idx[t]}] <= t_even[t];", "t_idx[t]}] <= !t_even[t];"),
    "plru8_quarters_share_a_bit": (
        "rv64_plru.sv",
        "{!t_low[g], |t_way[g][7:6] || |t_way[g][3:2]};", "{!t_low[g], 1'b0};"),
    "plru8_two_ways_swapped": (
        "rv64_plru.sv",
        "a &&  c && !e[3],  a && !c &&  e[2],", "a && !c &&  e[2],  a &&  c && !e[3],"),
    "dcache_caches_clint": (
        'rv64_dmem.sv',
        "assign m1_cacheable = m1_addr[31] && (m1_addr[31:28] != 4'hF) && !m1_nc;",
        "assign m1_cacheable = (m1_addr[31:28] != 4'hF) && !m1_nc;"),
    "icache_lru_not_updated": (
        "rv64_icache.sv",
        ".t_en  ({fetch_req && hit, bus_rvalid && bus_rbeat == 2'd0}),",
        ".t_en  ({1'b0, bus_rvalid && bus_rbeat == 2'd0}),"),
    "icache_beat_row_swapped": (
        "rv64_icache.sv",
        "dat[{f_idx, bus_rbeat}] <= bus_rdata;", "dat[{f_idx, bus_rbeat ^ 2'd1}] <= bus_rdata;"),
    "icache_hit_before_the_beat": (
        "rv64_icache.sv",
        "assign m_early[g]  = m_hit[g] && got[(FB == 8) ? vidx[4:3] : {vidx[4], 1'b1}];",
        "assign m_early[g]  = m_hit[g];",
    ),
    "icache_block_there_too_early": (
        "rv64_icache.sv",
        "m_got[k] <= {bus_rbeat == 2'd3, bus_rbeat >= 2'd2, bus_rbeat >= 2'd1, 1'b1};",
        "m_got[k] <= {bus_rbeat >= 2'd2, bus_rbeat >= 2'd1, 1'b1, 1'b1};"),
    "icache_line_valid_with_first_beat": (
        "rv64_icache.sv",
        "valid[f_idx] <= (bus_rbeat == 2'd3);", "valid[f_idx] <= 1'b1;"),
    "icache_miss_into_set_being_refilled": (
        "rv64_icache.sv",
        "free_v && m_same == '0 &&", "free_v && m_hit == '0 &&"),
    "icache_prefetch_into_set_being_refilled": (
        "rv64_icache.sv",
        "free_v && pf_same == '0 && !inv_busy;", "free_v && !inv_busy;"),
    "icache_never_prefetches": (
        "rv64_icache.sv",
        "assign pf_go      = pf_v &&", "assign pf_go      = 1'b0 &&"),
    "icache_invalidation_lost_in_refill": (
        "rv64_icache.sv",
        "else if (inv_pending && m_v == '0)   inv_pending <= 1'b0;",
        "else if (inv_pending)                inv_pending <= 1'b0;"),
    "icache_jump_never": (
        "rv64_icache.sv",
        'if (look_q2 && rd[JT+27] && rd[27 +: JT] == r_tq) begin', "if (1'b0) begin"),
    "icache_jump_tag_ignored": (
        "rv64_icache.sv",
        'rd[JT+27] && rd[27 +: JT] == r_tq)', 'rd[JT+27])'),
    "icache_jump_lookup_too_early": (
        "rv64_icache.sv",
        'if (look_q2 && rd[JT+27]', 'if (look_q && rd[JT+27]'),
    "icache_jump_tag_of_the_next_lookup": (
        "rv64_icache.sv",
        'rd[27 +: JT] == r_tq) begin', 'rd[27 +: JT] == r_t) begin'),
    "icache_jump_table_trained_too_early": (
        "rv64_icache.sv",
        'w_v     <= miss_q2;', 'w_v     <= miss_q;'),
    "icache_jump_table_never_trained": (
        "rv64_icache.sv",
        'w_v     <= miss_q2;', "w_v     <= 1'b0;"),
    "icache_jump_trigger_is_the_line_before": (
        "rv64_icache.sv",
        'assign src = past[27*JUMP_BACK +: 27];', 'assign src = past[27 +: 27];'),
    "icache_jump_history_repeats_lines": (
        "rv64_icache.sv",
        'if (look_q) past <=', 'past <='),
    "icache_jump_target_dropped_if_candidate_busy": (
        "rv64_icache.sv",
        'end else if (pf_next && !look) begin', 'end else begin'),
    "icache_jump_target_lost_to_a_new_line": (
        "rv64_icache.sv",
        'end else if (pf_next && !look) begin', 'end else if (pf_next) begin'),
    "icache_jump_target_asked_for_again": (
        "rv64_icache.sv",
        "          jp_v    <= 1'b0;\n        end\n      end", '          jp_v    <= jp_v;\n        end\n      end'),
    "icache_jump_bad_line": (
        "rv64_icache.sv",
        'jp_line <= rd[26:0];', "jp_line <= {rd[26:1], 1'b0};"),
    "icache_prefetch_ignores_page_end": (
        "rv64_icache.sv",
        '&& !pf_seq[7]) begin', ') begin'),
    "icache_prefetch_second_line_missing": (
        "rv64_icache.sv",
        "pf_n    <= 3'd2;", "pf_n    <= 3'd7;"),
    "itlb2_tag_ignored": (
        "rv64_itlb2.sv",
        "rd_v && rd_tag == vpn_q[26:IW];", "rd_v;"),
    "itlb2_empty_entry_hits": (
        "rv64_itlb2.sv",
        "assign same  = rd_v && ", "assign same  = "),
    "itlb2_not_flushed": (
        "rv64_itlb2.sv",
        "valid & ~drop : '0;", "valid & ~drop : valid;"),
    "itlb2_never_filled": (
        "rv64_itlb2.sv",
        "else if (fill) valid <=", "else if (1'b0) valid <="),
    "itlb2_page_not_dropped": (
        "rv64_itlb2.sv",
        "assign drop[g]    = flush_vpn[IW-1:0] == IW'(g) || ", "assign drop[g]    = "),
    "itlb2_page_flush_misses_superpage": (
        "rv64_itlb2.sv",
        "|| (big[g] && upper[g] == flush_vpn[26]);", ";"),
    "itlb2_page_flush_drops_all_superpages": (
        "rv64_itlb2.sv",
        "(big[g] && upper[g] == flush_vpn[26])", "big[g]"),
    "itlb2_page_flush_drops_all": (
        "rv64_itlb2.sv",
        "flush_pg ? valid & ~drop : '0;", "'0;"),
    "itlb2_superpage_mark_stays": (
        "rv64_itlb2.sv",
        "big <= (big & ~at_fill) |", "big <= big |"),
    "itlb2_fill_during_page_flush": (
        "rv64_itlb2.sv",
        "if (fill && !flush) begin", "if (fill) begin"),
    "itlb2_found_while_flushed": (
        "rv64_itlb2.sv",
        "s1 && !stop && !flush;", "s1 && !stop;"),
    "itlb2_none_kept_after_redirect": (
        "rv64_itlb2.sv",
        "(s2 && !same)) && !stop;", "(s2 && !same));"),
    "itlb2_lookup_survives_redirect": (
        "rv64_itlb2.sv",
        "s2   <= s1 && !stop && !flush;", "s2   <= s1 && !flush;"),
    "itlb2_compares_too_early": (
        "rv64_itlb2.sv",
        "assign hit   = s2 && same;", "assign hit   = s1 && same;"),
    "itlb2_walk_doesnt_wait": (
        "rv64_fetch.sv",
        "assign t2_wait = (f_fault == 2'd3) && !t2_none;", "assign t2_wait = 1'b0;"),
    "itlb2_level_lost": (
        "rv64_fetch.sv",
        "itlb_fill ? itlb_fill_level : t2_level;", "itlb_fill ? itlb_fill_level : 2'd0;"),
    "itlb2_fills_the_walkers_page": (
        "rv64_fetch.sv",
        "itlb_fill ? itlb_fill_vpn   : t2_vpn;", "itlb_fill_vpn;"),
    "biu_icache_beats_shared_between_ids": (
        "rv64_biu.sv",
        "assign i_rbeat      = i_cnt[i_rid];", "assign i_rbeat      = i_cnt[0];"),
    "biu_write_strobe_full": (
        'rv64_biu.sv',
        "assign m_axi_wstrb   = w_burst ? 8'hFF : w_strb;",
        "assign m_axi_wstrb   = 8'hFF;"),
    # ----------------------------------- cache control, memory types, FENCE
    "cbo_senvcfg_ignored": (
        'rv64_csr.sv',
        '(me_cbcfe && (!is_u || se_cbcfe));',
        'me_cbcfe;'),
    "cbo_menvcfg_ignored": (
        'rv64_csr.sv',
        "(me_cbie != 2'b00 && (!is_u || se_cbie != 2'b00));",
        "(!is_u || se_cbie != 2'b00);"),
    "cbo_inval_never_writes_back": (
        'rv64_csr.sv',
        "assign cbo_inval_flush = below_m && (me_cbie == 2'b01 || (is_u && se_cbie == 2'b01));",
        "assign cbo_inval_flush = 1'b0;"),
    "cbo_inval_ignores_senvcfg_flush": (
        'rv64_csr.sv',
        "(me_cbie == 2'b01 || (is_u && se_cbie == 2'b01));",
        "(me_cbie == 2'b01);"),
    "cbo_inval_always_writes_back": (
        'rv64_csr.sv',
        'assign cbo_inval_flush = below_m && (',
        'assign cbo_inval_flush = below_m || ('),
    "menvcfg_reserved_cbie_kept": (
        'rv64_csr.sv',
        'me_cbie  <= {wdata[5] && wdata[4], wdata[4]};',
        'me_cbie  <= wdata[5:4];'),
    "tlb2_second_entry_for_a_page": (
        'rv64_ptw.sv',
        "(hit != 4'd0) ? hit : 4'd1 << next;",
        "4'd1 << next;"),
    "ptw_type_without_pbmte": (
        'rv64_ptw.sv',
        "(p_mt != 2'd0 && (!pbmte || pointer));",
        "(p_mt != 2'd0 && pointer);"),
    "ptw_type_on_pointer_ok": (
        'rv64_ptw.sv',
        "(p_mt != 2'd0 && (!pbmte || pointer));",
        "(p_mt != 2'd0 && !pbmte);"),
    "ptw_reserved_type_ok": (
        'rv64_ptw.sv',
        "(p_mt == 2'd3) || ",
        ''),
    "ptw_type_lost": (
        'rv64_ptw.sv',
        "fill_nc    <= (p_mt != 2'd0);",
        "fill_nc    <= 1'b0;"),
    "tlb_type_of_any_entry": (
        'rv64_tlb.sv',
        "assign nc  = ((match & e_nc) != '0);",
        "assign nc  = (e_nc != '0);"),
    "fence_is_nop": (
        'rv64_decoder.sv',
        "fence   = (inst[27:24] != 4'd0) && (inst[23] || inst[21]);",
        "fence   = 1'b0;"),
    "fence_before_stores_waits": (
        'rv64_decoder.sv',
        "fence   = (inst[27:24] != 4'd0) && (inst[23] || inst[21]);",
        "fence   = 1'b1;"),
    "cbo_reserved_encoding_ok": (
        'rv64_decoder.sv',
        " && inst[21:20] != 2'd3) begin",
        ') begin'),
    "cbo_rd_not_checked": (
        'rv64_decoder.sv',
        "funct3 == 3'b010 && inst[11:7] == 5'd0 && ",
        "funct3 == 3'b010 && "),
    "fence_doesnt_wait": (
        'rv64_dmem.sv',
        " || (m2_fence && q_v != '0);",
        ';'),
    "uncached_page_cached": (
        'rv64_dmem.sv',
        "(m1_addr[31:28] != 4'hF) && !m1_nc;",
        "(m1_addr[31:28] != 4'hF);"),
    "ptw_reads_uncached": (
        'rv64_core.sv',
        '.m1_nc        (m1a_nc && !m1a_ptw),',
        '.m1_nc        (m1a_nc),'),
    "cbo_needs_write_permission": (
        'rv64_core.sv',
        'assign d_acc    = (mm_we && !ex0_cbo) ?',
        'assign d_acc    = mm_we ?'),
    "cbo_walk_needs_write_permission": (
        'rv64_core.sv',
        '(x_store && !x_cbo) ?',
        'x_store ?'),
    "cbo_misaligned_trapped": (
        'rv64_core.sv',
        'assign amo_misaligned = ex0_amo && !ex0_cbo &&',
        'assign amo_misaligned = ex0_amo &&'),
    "cbo_on_uncached_page_trapped": (
        'rv64_core.sv',
        '(dtrans && dt_nc && !ex0_cbo));',
        '(dtrans && dt_nc));'),
    "amo_on_uncached_page_ok": (
        'rv64_core.sv',
        ' ||\n                                      (dtrans && dt_nc && !ex0_cbo));',
        ');'),
    "cbo_never_illegal": (
        'rv64_core.sv',
        " ||\n                        (ex0_cbo    && !(ex0_inst[21:20] == 2'd0 ? cbo_inval_ok : cbo_cf_ok));",
        ';'),
    "cbo_clean_drops_line": (
        'rv64_core.sv',
        "cbo_inval_flush, ex0_inst[21:20] != 2'd1};",
        "cbo_inval_flush, 1'b1};"),
    "cbo_no_writeback": (
        "rv64_dcache.sv",
        "assign cbo_wb   = cbo_go && sp_cbo[1] && (p1_h & p1_d) != '0;",
        "assign cbo_wb   = 1'b0;"),
    "cbo_inval_writes_back": (
        "rv64_dcache.sv",
        'assign cbo_wb   = cbo_go && sp_cbo[1] &&',
        'assign cbo_wb   = cbo_go &&'),
    "cbo_writes_clean_lines": (
        'rv64_dcache.sv',
        "sp_cbo[1] && (p1_h & p1_d) != '0;",
        "sp_cbo[1] && p1_h != '0;"),
    "cbo_line_stays_dirty": (
        'rv64_dcache.sv',
        "          dirty[p1_idx] <= 1'b0;\n          if (sp_cbo[0])",
        '          if (sp_cbo[0])'),
    "cbo_inval_keeps_line": (
        'rv64_dcache.sv',
        "          if (sp_cbo[0]) valid[p1_idx] <= 1'b0;\n",
        ''),
    "cbo_overwrites_writeback_queue": (
        'rv64_dcache.sv',
        "(sp_cbo != '0 && !wb_full)",
        "(sp_cbo != '0)"),
    "cbo_waits_for_confirmations": (
        'rv64_dcache.sv',
        "(wb_v == '0 || (sp_cbo != '0 && !wb_full))",
        "(wb_v == '0)"),
    "ooo_fence_is_nop": (
        'rv64_decoder.sv',
        "fence   = (inst[27:24] != 4'd0) && (inst[23] || inst[21]);",
        "fence   = 1'b0;"),
    "ooo_fence_before_older_loads_done": (
        'rv64_ooo_lsu.sv',
        'assign a_go_fn = a_live && a_fence && head_valid && (a_rob == rob_head) &&',
        'assign a_go_fn = a_live && a_fence &&'),
    "ooo_fence_lets_loads_pass": (
        'rv64_ooo_core.sv',
        '.d_amo     (d_amo | d_fence),',
        '.d_amo     (d_amo),'),
    "ooo_fence_has_an_address": (
        'rv64_ooo_lsu.sv',
        "    if (a_fence) a_exc = 1'b0;                   // (no address)\n",
        ''),
    "ooo_fence_walks": (
        'rv64_ooo_lsu.sv',
        "!(walk_v && walk_f != 2'd0) && !a_fence;",
        "!(walk_v && walk_f != 2'd0);"),
    "ooo_uncached_page_cached": (
        'rv64_ooo_lsu.sv',
        'assign a_sp    = a_amo || !ram || (dtrans && tl_nc);',
        'assign a_sp    = a_amo || !ram;'),
    "ooo_amo_on_uncached_page_ok": (
        'rv64_ooo_lsu.sv',
        "(!ram || (a_cbo == '0 && dtrans && tl_nc));",
        '!ram;'),
    "ooo_cbo_on_uncached_page_trapped": (
        'rv64_ooo_lsu.sv',
        "(!ram || (a_cbo == '0 && dtrans && tl_nc));",
        '(!ram || (dtrans && tl_nc));'),
    "ooo_cbo_misaligned_trapped": (
        'rv64_ooo_lsu.sv',
        "    if (a_cbo != '0) mis = 1'b0;\n",
        ''),
    "ooo_cbo_needs_write_permission": (
        'rv64_ooo_lsu.sv',
        "assign a_acc = (a_we && a_cbo == '0) ?",
        'assign a_acc = a_we ?'),
    "ooo_cbo_never_illegal": (
        'rv64_ooo_core.sv',
        "(d_cbo[g] && !(q_inst[g][21:20] == 2'd0 ? cbo_inval_ok : cbo_cf_ok));",
        "1'b0;"),
    "ooo_cbo_inval_never_writes_back": (
        'rv64_ooo_core.sv',
        "{q_inst[g][21:20] != 2'd0 || cbo_inval_flush, ",
        "{q_inst[g][21:20] != 2'd0, "),
    # ---------------------------------------- second-level cache, devices beside the core
    "l2_write_applied_twice": (
        'rv64_l2.sv',
        "assign wq_nx     = wq_ap + 3'(wr_done);",
        'assign wq_nx     = wq_ap;'),
    "l2_reads_doubleword_too_early_after_write": (
        'rv64_l2.sv',
        'assign behind  = st_off[1] && (wr_v ||',
        'assign behind  = st_off[1] && ('),
    "l2_reads_doubleword_too_early_after_refill": (
        'rv64_l2.sv',
        "(wr_v || (fr_v && fr_beat == 2'd3));",
        'wr_v;'),
    "l2_read_ignores_write_queue": (
        'rv64_l2.sv',
        'assign take     = dec && !op_dead && !(op_kind == READ && in_wq);',
        'assign take     = dec;'),
    "l2_hits_line_on_its_way": (
        'rv64_l2.sv',
        'assign go_hit   = take && hit && !coming;',
        'assign go_hit   = take && hit;'),
    "l2_reads_line_before_write_back_confirmed": (
        'rv64_l2.sv',
        'assign free     = !in_eq && ms_clash',
        'assign free     = ms_clash'),
    "l2_replaces_way_being_filled": (
        'rv64_l2.sv',
        "!in_eq && ms_clash == '0 &&",
        '!in_eq &&'),
    "l2_write_back_queue_overflows": (
        'rv64_l2.sv',
        " && !(vic_dirty && (eq_a - eq_b) == 3'd4) &&",
        ' &&'),
    "l2_mshrs_overflow": (
        'rv64_l2.sv',
        '&& (op_full || !ms_full);',
        ';'),
    "l2_whole_line_write_needs_mshr": (
        'rv64_l2.sv',
        '&& (op_full || !ms_full);',
        '&& !ms_full;'),
    "l2_victim_not_written_back": (
        'rv64_l2.sv',
        'assign go_evict = go_miss && vic_dirty;',
        "assign go_evict = 1'b0;"),
    "l2_write_back_clean_lines": (
        'rv64_l2.sv',
        'vic_dirty = tag_q[w*(TW+3) + TW] && tag_q',
        'vic_dirty = tag_q'),
    "l2_line_stays_clean": (
        'rv64_l2.sv',
        't_dirty <= go_write;',
        't_dirty <= go_miss && op_full;'),
    "l2_write_back_wrong_address": (
        'rv64_l2.sv',
        'eq_line[eq_a[1:0]] <= {vic_tag, op_line[IW-1:0]};',
        'eq_line[eq_a[1:0]] <= op_line;'),
    "l2_joins_started_refill": (
        'rv64_l2.sv',
        "(ms_same & ~ms_dem & ~ms_begun) != '0;",
        "(ms_same & ~ms_dem) != '0;"),
    "l2_joins_refill_with_owner": (
        'rv64_l2.sv',
        "(ms_same & ~ms_dem & ~ms_begun) != '0;",
        "(ms_same & ~ms_begun) != '0;"),
    "l2_begun_misses_waiting_beat": (
        'rv64_l2.sv',
        "ms_cnt[k] != 2'd0 || (fr_v && fr_ms == KW'(k));",
        "ms_cnt[k] != 2'd0;"),
    "l2_waiting_read_not_woken": (
        'rv64_l2.sv',
        'assign rel = fill_done || (m_bvalid && m_bready) || wr_done;',
        'assign rel = fill_done || (m_bvalid && m_bready);'),
    "l2_waiting_miss_not_woken_by_write_back": (
        'rv64_l2.sv',
        'assign rel = fill_done || (m_bvalid && m_bready) || wr_done;',
        'assign rel = fill_done || wr_done;'),
    "l2_wakeup_lost": (
        'rv64_l2.sv',
        "        if (rel) rq_w[i] <= 1'b0;\n        else if (rq_pop",
        "        if (rel && !retry) rq_w[i] <= 1'b0;\n        else if (rq_pop"),
    "l2_strobes_ignored": (
        'rv64_l2.sv',
        'wr_be   <= be_now[8*b_at +: 8];',
        "wr_be   <= (be_now[8*b_at +: 8] == 8'h00) ? 8'h00 : 8'hFF;"),
    "l2_part_of_line_taken_for_whole": (
        'rv64_l2.sv',
        "wq_be[wq_ap[1:0]] == 32'hFFFF_FFFF;",
        "wq_be[wq_ap[1:0]][31:28] == 4'hF;"),
    "l2_old_strobes_kept": (
        'rv64_l2.sv',
        "        wq_be[wq_aw[1:0]]   <= '0;\n",
        ''),
    "l2_output_queue_overflows": (
        'rv64_l2.sv',
        "of_n < 4'd4;       // (4",
        "of_n < 4'd7;       // (4"),
    "l2_beat_of_miss_lost": (
        'rv64_l2.sv',
        'assign fr_go     = fr_v && !wr_v && (!fr_out || o_fill);',
        'assign fr_go     = fr_v && !wr_v;'),
    "l2_beat_of_miss_not_stored_beside_write": (
        'rv64_l2.sv',
        'assign fr_go     = fr_v && !wr_v &&',
        'assign fr_go     = fr_v &&'),
    "l2_part_read_last_beat": (
        'rv64_l2.sv',
        'assign b_beat  = {b_n == len_q, id_q, b_data};',
        "assign b_beat  = {b_n == 2'd3, id_q, b_data};"),
    "l2_part_read_miss_from_start": (
        'rv64_l2.sv',
        'fr_beat >= ms_off[fr_ms] && fr_rel <= ms_len[fr_ms];',
        'fr_beat <= ms_len[fr_ms];'),
    "l2_new_read_misplaced": (
        'rv64_l2.sv',
        "assign rq_at     = rq_n - 3'(rq_pop);",
        'assign rq_at     = rq_n;'),
    "l2_write_response_before_data": (
        'rv64_l2.sv',
        'assign s_bvalid  = wq_b != wq_w;',
        'assign s_bvalid  = wq_b != wq_aw;'),
    "l2_write_queue_reused_before_response": (
        'rv64_l2.sv',
        "(wq_aw - wq_ap) < 3'd4 && (wq_aw - wq_b) < 3'd4",
        "(wq_aw - wq_ap) < 3'd4"),
    "l2_write_queue_reused_before_applied": (
        'rv64_l2.sv',
        "(wq_aw - wq_ap) < 3'd4 && (wq_aw - wq_b) < 3'd4",
        "(wq_aw - wq_b) < 3'd4"),
    "l2_tags_not_cleared": (
        'rv64_l2.sv',
        "assign tw_en   = init ? '1 : t_way",
        "assign tw_en   = init ? '0 : t_way"),
    "l2_lru_not_updated": (
        'rv64_l2.sv',
        'assign lw_en   = init || t_lru;',
        'assign lw_en   = init;'),
    "l2_write_back_sent_too_early": (              # (the address may go early, the data not)
        'rv64_l2.sv',
        "assign m_wvalid  = eq_w != eq_f;",
        "assign m_wvalid  = eq_w != eq_a;"),
    "l2_address_changes_while_offered": (
        'rv64_l2.sv',
        'assign ar_free = !m_arvalid || m_arready;',
        "assign ar_free = 1'b1;"),
    "l2_no_prefetch_after_miss": (
        'rv64_l2.sv',
        'else if (pa_miss) pa_n =',
        "else if (1'b0) pa_n ="),
    "l2_prefetch_beyond_4k": (
        'rv64_l2.sv',
        "? pf_ahead : pa_max[2:0];",
        "? pf_ahead : pf_ahead;"),
    "l2_prefetch_never_less": (
        'rv64_l2.sv',
        'assign pf_ahead = (PREFETCH > 1 && !pf_score[7])',
        "assign pf_ahead = (1'b0)"),
    "l2_prefetch_score_wraps_down": (
        'rv64_l2.sv',
        "pa_fetch && pf_score != 8'd0) pf_score",
        'pa_fetch) pf_score'),
    "l2_prefetch_score_wraps_up": (
        'rv64_l2.sv',
        "(pf_score > 8'd255 - 8'(PF_GOOD)) ? 8'd255 : pf_score",
        "pf_score"),
    "l2_prefetch_score_counts_reads": (
        'rv64_l2.sv',
        'pa_fetch <= go_miss && op_kind == FETCH;',
        'pa_fetch <= go_miss;'),
    "l2_prefetched_flag_stays": (
        'rv64_l2.sv',
        't_tag   <= go_miss || go_write || first_use;',
        't_tag   <= go_miss || go_write;'),
    "l2_written_line_still_prefetched": (
        'rv64_l2.sv',
        't_pf    <= op_kind == FETCH;',
        't_pf    <= op_kind == FETCH || (was_pf && op_kind == WRITE);'),
    "l2_prefetch_job_lost": (
        'rv64_l2.sv',
        "begin pf_n0 <= pf_n1;  pf_line <= pf_line1;  pf_n1 <= 3'd0; end",
        "begin pf_n0 <= 3'd0; end"),
    "l2_prefetch_same_line_again": (
        'rv64_l2.sv',
        "pf_line[6:0] <= pf_line[6:0] + 7'd1; end",
        'end'),
    "l2_joined_prefetch_keeps_flag": (
        'rv64_l2.sv',
        'assign first_use = (go_hit || go_join)',
        'assign first_use = go_hit'),
    "merge_address_not_held": (
        'rv64_axi_merge.sv',
        'ar_held  <= m_arvalid && !m_arready;',
        "ar_held  <= 1'b0;"),
    "merge_write_address_not_held": (
        'rv64_axi_merge.sv',
        'aw_held  <= m_awvalid && !m_awready;',
        "aw_held  <= 1'b0;"),
    "merge_data_of_wrong_master": (
        'rv64_axi_merge.sv',
        'assign w_sel     = (w_n != aw_n) ? who[w_n] : aw_sel;',
        'assign w_sel     = aw_sel;'),
    "merge_response_to_wrong_master": (
        'rv64_axi_merge.sv',
        "b_n <= b_n + 4'd1;",
        'b_n      <= w_n;'),
    "merge_device_starves": (
        'rv64_axi_merge.sv',
        "(!s_arvalid[0] || ar_late == 4'd15)",
        '!s_arvalid[0]'),
    "copy_too_long_burst": (
        'rv64_axi_copy.sv',
        "assign last = (left <= 16'(2'd3 - at)) ? 2'(left - 16'd1) : 2'd3 - at;",
        "assign last = 2'd3 - at;"),
    "copy_done_before_confirmed": (
        'rv64_axi_copy.sv',
        'assign busy      = state != IDLE;',
        "assign busy      = state != IDLE && !(state == B && left == 16'(last) + 16'd1);"),
    "copy_destination_line_ignored": (
        'rv64_axi_copy.sv',
        'assign at   = (from[1:0] > to[1:0]) ? from[1:0] : to[1:0];',
        'assign at   = from[1:0];'),
    # ---------------------------------------- the board: ARM's window, control registers, virtio (docs/board.md)
    "board_split_line_too_long": (
        'rv64_axi_split.sv',
        '~ad[4:3];',
        "2'd3;"),
    "board_split_wrap2_not_cut": (
        'rv64_axi_split.sv',
        "(burst[g] == 2'b10 && len[g] == 8'd1)",
        "1'b0"),
    "board_split_wrap_forgets_mask": (
        'rv64_axi_split.sv',
        "(burst[g] == 2'b10) ? (({24'd0, len[g]}",
        "1'b0 ? (({24'd0, len[g]}"),
    "board_split_fixed_moves_on": (
        'rv64_axi_split.sv',
        "assign addr_n[g] = (burst[g] == 2'b00) ? ad :",
        "assign addr_n[g] = 1'b0 ? ad :"),
    "board_split_answers_before_memory": (
        'rv64_axi_split.sv',
        "st[0] == RESP && owed == 9'd0;",
        'st[0] == RESP;'),
    "board_split_last_on_every_piece": (
        'rv64_axi_split.sv',
        'assign s_rlast   = r_end && r_last;',
        'assign s_rlast   = r_end;'),
    "board_split_hangs_without_memory": (
        'rv64_axi_split.sv',
        'assign sent[1]   = st[1] == ADDR && (m_arready || dead[1]);',
        'assign sent[1]   = st[1] == ADDR && m_arready;'),
    "board_split_narrow_as_wide": (
        'rv64_axi_split.sv',
        "size[g] != 3'd3 || burst[g] == 2'b00;",
        "burst[g] == 2'b00;"),
    "board_halt_takes_back_address": (
        'rv64_axi_halt.sv',
        'assign aw_open   = !stop || aw_held;',
        'assign aw_open   = !stop;'),
    "board_halt_takes_back_read": (
        'rv64_axi_halt.sv',
        'assign ar_open   = !stop || ar_held;',
        'assign ar_open   = !stop;'),
    "board_halt_ignores_reads": (
        'rv64_axi_halt.sv',
        "n_w == 5'd0 && n_r == 5'd0;",
        "n_w == 5'd0;"),
    "board_halt_ignores_writes": (
        'rv64_axi_halt.sv',
        "n_w == 5'd0 && n_r == 5'd0;",
        "n_r == 5'd0;"),
    "board_halt_lets_new_through": (
        'rv64_axi_halt.sv',
        'assign m_arvalid = s_arvalid && ar_open;',
        'assign m_arvalid = s_arvalid;'),
    "board_virtio_reset_keeps_queues": (
        'rv64_virtio_regs.sv',
        "if (clear) ready[d*QUEUES+q] <= 1'b0;\n",
        "if (1'b0) ready[d*QUEUES+q] <= 1'b0;\n"),
    "board_virtio_reset_keeps_doorbell": (
        'rv64_virtio_regs.sv',
        "if (clear) notify[d*QUEUES+q] <= 1'b0;\n",
        "if (1'b0) notify[d*QUEUES+q] <= 1'b0;\n"),
    "board_virtio_late_interrupt_after_reset": (
        'rv64_virtio_regs.sv',
        "h_waddr[7:2] == 6'h03 && !rst_pend[d])",
        "h_waddr[7:2] == 6'h03)"),
    "board_virtio_ack_clears_all": (
        'rv64_virtio_regs.sv',
        "~((me && hi && ga == 9'h00C) ? g_wdata[33:32] : 2'b00)",
        "~((me && hi && ga == 9'h00C) ? 2'b11 : 2'b00)"),
    "board_virtio_status_doesnt_wait": (
        'rv64_virtio_regs.sv',
        "assign g_wait = g_rsel && ga == 9'h00E && g_pend && timer != '0;",
        "assign g_wait = 1'b0;"),
    "board_virtio_waits_for_ever": (
        'rv64_virtio_regs.sv',
        "g_pend && timer != '0;",
        'g_pend;'),
    "board_virtio_third_queue_is_first": (
        'rv64_virtio_regs.sv',
        "q_none[d]         <= g_wdata[31:QW] != '0;",
        "q_none[d]         <= 1'b0;"),
    "board_virtio_feature_words_swapped": (
        'rv64_virtio_regs.sv',
        'df_mem[{gd, g_fsel}]};',
        'df_mem[{gd, !g_fsel}]};'),
    "board_virtio_more_features": (
        'rv64_virtio_regs.sv',
        "g_fnone ? 32'd0 : df_mem",
        "1'b0 ? 32'd0 : df_mem"),
    "board_ctl_reset_at_once": (
        'rv64_board_ctl.sv',
        "if (!run && idle) on <= 1'b0;",
        "if (!run) on <= 1'b0;"),
    "board_ctl_starts_without_memory": (
        'rv64_board_ctl.sv',
        "if (run && mem_ok && hold == 4'd0)",
        "if (run && hold == 4'd0)"),
    "board_ctl_console_overwrites": (
        'rv64_board_ctl.sv',
        'assign con_push  = con_valid && !con_full;',
        'assign con_push  = con_valid;'),
    "board_ctl_console_never_waits": (
        'rv64_board_ctl.sv',
        'assign con_ready = !con_full || !con_wait;',
        "assign con_ready = 1'b1;"),
    "board_ctl_console_reads_too_early": (
        'rv64_board_ctl.sv',
        'con_wq <= con_wp;\n',
        "con_wq <= con_wp + (CON_LOG+1)'(con_push);\n"),
    "board_ctl_input_overwrites": (
        'rv64_board_ctl.sv',
        "wa[7:2] == 6'h09 && !rx_n[6];",
        "wa[7:2] == 6'h09;"),
    "board_ctl_counts_one_of_two": (
        'rv64_board_ctl.sv',
        "{1'b0, ret_q[0]} + {1'b0, ret_q[1]}",
        "{1'b0, ret_q[0]}"),
    "board_ctl_upper_pc_moves": (
        'rv64_board_ctl.sv',
        "6'h0E:   rmux = pc_hi;",
        "6'h0E:   rmux = pc[63:32];"),
    "board_ctl_partial_write_counts": (
        'rv64_board_ctl.sv',
        "s_awready && s_wstrb == 4'hF;",
        's_awready;'),
    "board_ctl_irq_not_masked": (
        'rv64_board_ctl.sv',
        "irq_host <= (ev & ev_en) != '0;",
        "irq_host <= ev != '0;"),
    "board_top_memory_ok_ignored": (
        'rv64_board_top.sv',
        'ok        <= ok || ok_sync[1];',
        "ok        <= 1'b1;"),
    "l2_data_waits_for_address": (
        'rv64_l2.sv',
        'assign m_wvalid  = eq_w != eq_f;',
        'assign m_wvalid  = eq_w != eq_f && !m_awvalid;'),
    # ---------------------------------------- data prefetcher of the in-order core
    "dpf_not_cleared": (
        'rv64_dpf.sv',
        "      if (clear) q_v <= '0;\n      else if (push) begin",
        '      if (push) begin'),
    "dpf_load_under_way_survives_clear": (
        'rv64_dpf.sv',
        'else        v1 <= ld_v && !clear;',
        'else        v1 <= ld_v;'),
    "dpf_leaves_page": (
        'rv64_dpf.sv',
        "v2 && t2[14:12] == 3'd0 && !there",
        'v2 && !there'),
    "dpf_asks_again": (
        'rv64_dpf.sv',
        "v2 && t2[14:12] == 3'd0 && !there",
        "v2 && t2[14:12] == 3'd0"),
    "dpf_any_pc": (
        'rv64_dpf.sv',
        'assign known   = e[PW+29:30] == pc1[15:IW];',
        "assign known   = 1'b1;"),
    "dpf_goes_too_early": (
        'rv64_dpf.sv',
        "d != 16'd0 && same && n >= 2'd1;",
        "d != 16'd0 && same;"),
    "dpf_repeat_resets_step": (
        'rv64_dpf.sv',
        "else if (v1 && d != 16'd0) tab",
        'else if (v1) tab'),
    "dpf_big_step_wraps": (
        'rv64_dpf.sv',
        'assign same    = small_d && d[11:0] == step;',
        'assign same    = d[11:0] == step;'),
    "dpf_small_step_back_goes_forward": (
        'rv64_dpf.sv',
        "? -12'd32 : step;",
        "? 12'd32 : step;"),
    "dpf_newest_first": (
        'rv64_dpf.sv',
        'for (int i = 3; i >= 0; i--) if (q_v',
        'for (int i = 0; i < 4; i++) if (q_v'),
    "dpf_done_forgotten": (
        'rv64_dpf.sv',
        "      if (done) q_v[q_rd] <= 1'b0;\n",
        ''),
    "dpf_takes_last_mshr": (
        'rv64_dcache.sv',
        "for (int j = 0; j < i; j++) if (!m_v[i] && !m_v[j]) two_free = 1'b1;",
        "for (int j = 0; j < i; j++) if (!m_v[i] || !m_v[j]) two_free = 1'b1;"),
    "dpf_starves_behind_stores": (
        'rv64_dcache.sv',
        "(!st_req || hp_late == 3'd7)",
        '!st_req'),
    "dpf_store_done_by_prefetch": (
        "rv64_dcache.sv",
        "pf_turn && !pf_hw && idle && (p1_h",
        "pf_turn && idle && (p1_h"),
    "dpf_line_of_store_instead": (
        'rv64_dcache.sv',
        'alt_line <= hp_go ? hp_line : pf_addr[31:5];',
        'alt_line <= pf_addr[31:5];'),
    "dpf_overtakes_cache_control": (
        "rv64_dcache.sv",
        'assign hp_go = hp_req && !pb_go && !pf_hw && !sp_req &&',
        'assign hp_go = hp_req && !pb_go && !pf_hw &&'),
    # ---------------------------------------- second-level TLB, pointers, SFENCE.VMA with an address
    "tlb2_not_flushed": (
        'rv64_ptw.sv',
        "else if (flush && !flush_pg) v <= '0;",
        "else if (1'b0) v <= '0;"),
    "tlb2_page_not_dropped": (
        'rv64_ptw.sv',
        'if (dropping && hit[w])',
        "if (1'b0 && hit[w])"),
    "tlb2_page_flush_drops_all_ways": (
        'rv64_ptw.sv',
        'if (dropping && hit[w])',
        'if (dropping)'),
    # (Not here: a hit beside a page flush, `!dropping` in l2_hit. In S_LOOK `dropping` implies `stale`, so
    #  either condition alone does the same)
    "tlb2_filled_after_flush": (
        'rv64_ptw.sv',
        "fill_level == 2'd0 && !stale && !flush;",
        "fill_level == 2'd0;"),
    "tlb2_big_page_as_small": (
        'rv64_ptw.sv',
        "filled && fill_level == 2'd0 &&",
        'filled &&'),
    "tlb2_tag_ignored": (
        'rv64_ptw.sv',
        '&& e[EW-1:26] == l2_vpn[26:IW];',
        ';'),
    "tlb2_permission_ignored": (
        'rv64_ptw.sv',
        'if (l2_hit && l2_ok && !stale)',
        'if (l2_hit && !stale)'),
    "tlb2_never_hits": (
        'rv64_ptw.sv',
        'if (l2_hit && l2_ok && !stale)',
        "if (1'b0)"),
    "tlb2_one_way": (
        'rv64_ptw.sv',
        "else if (l2_fill) next <= next + 2'd1;",
        'else if (l2_fill) next <= next;'),
    "walk_pointers_not_flushed": (
        'rv64_ptw.sv',
        "    end else if (flush) begin\n      p_valid <= '0;",
        "    end else if (1'b0) begin\n      p_valid <= '0;"),
    "walk_pointer_after_flush": (
        'rv64_ptw.sv',
        '&& !next_af && !stale;',
        '&& !next_af;'),
    "walk_pointer_wrong_tag": (
        'rv64_ptw.sv',
        'p_tag[18*g +: 18] == r_vpn[26:9];',
        'p_tag[18*g +: 9] == r_vpn[17:9];'),
    "walk_pointer_wrong_level": (
        'rv64_ptw.sv',
        "begin level <= 2'd1; base <= p_b1; end",
        "begin level <= 2'd0; base <= p_b1; end"),
    "walk_big_pointer_first": (
        'rv64_ptw.sv',
        "          if (p_hit[7:0] != '0)       begin level",
        "          if (p_hit[7:0] != '0 && p_hit[11:8] == '0) begin level"),
    "walk_look_reads_memory": (
        'rv64_ptw.sv',
        'state <= r_look ? S_IDLE : S_REQ;',
        'state <= S_REQ;'),
    "walk_look_reports_fault": (
        'rv64_ptw.sv',
        'done  <= !look;',
        "done  <= 1'b1;"),
    "tlb_page_flush_ignored": (
        'rv64_tlb.sv',
        "flush_pg ? valid & ~drop : '0;",
        "flush_pg ? valid : '0;"),
    "tlb_page_flush_misses_big_page": (
        'rv64_tlb.sv',
        "(el != 2'd0 || ev[8:0]  == flush_vpn[8:0]);",
        '(ev[8:0]  == flush_vpn[8:0]);'),
    "tlb_page_flush_drops_all": (
        'rv64_tlb.sv',
        "flush_pg ? valid & ~drop : '0;",
        "'0;"),
    "sfence_page_of_wrong_register": (
        'rv64_core.sv',
        'assign tlb_flush_vpn = ex0_rs1_val[38:12];',
        'assign tlb_flush_vpn = ex0_rs2_val[38:12];'),
    "sfence_address_not_awaited": (
        "rv64_decoder.sv",
        "            uses_rs1 = 1'b1;                        // (the address; rs2 would be the ASID: there are none)\n"
        "            uses_rs1 = 1'b1;\n",
        "            uses_rs1 = 1'b0;\n"),
    "ooo_sfence_one_page_for_all": (
        'rv64_ooo_core.sv',
        "assign tlb_flush_pg  = sy_sfence && sy_inst[19:15] != 5'd0;",
        'assign tlb_flush_pg  = sy_sfence;'),
    "ooo_look_counts_as_walk": (
        'rv64_ooo_lsu.sv',
        'pt_own    <= !iw_req && !pt_look;',
        'pt_own    <= !iw_req;'),
    # ---- three instructions per cycle, 16-byte fetch blocks
    "btb_hash_skips_a_bit": (
        "rv64_bpu.sv",
        "assign u_hi  = u_pc [3+BTB_IW +: XW];",
        "assign u_hi  = u_pc [BO+BTB_IW +: XW];",
    ),
    "ooo_decode_takes_too_many": (
        "rv64_ooo_core.sv",
        "assign pop = (n_off > 2'(W) - n_stay) ? 2'(W) - n_stay : n_off;",
        "assign pop = n_off;",
    ),
    "ooo_decode_fills_wrong_slot": (
        "rv64_ooo_core.sv",
        "begin q_nv[i] = n_valid[i-k]; q_nx[i] = n_all[i-k]; end",
        "begin q_nv[i] = n_valid[i-k]; q_nx[i] = n_all[i]; end",
    ),
    "ooo_iq_slot2_not_after_slot1": (
        "rv64_ooo_iq.sv",
        "assign there[k] = there[k-1] | fr[k-1];",
        "assign there[k] = v | fr[0];"),
    "ooo_ren_first_writer_wins": (
        "rv64_ooo_rename.sv",
        "if (rd_we[j] && rd[j] == a1) begin",
        "if (rd_we[j] && rd[j] == a1 && !d1) begin",
    ),
    "ooo_ren_slot2_register_of_slot1": (
        "rv64_ooo_rename.sv",
        "(rd_we[0] && rd_we[1]) ? nw[2] :",
        "(rd_we[0] && rd_we[1]) ? nw[1] :",
    ),
    "ooo_iq_third_alu_is_also_second": (
        "rv64_ooo_iq.sv",
        "assign a3[g]  = alu[g] && na[g][1] && !na[g][2] && W == 3;",
        "assign a3[g]  = alu[g] && na[g][0] && !na[g][2] && W == 3;",
    ),
    "ooo_iq_port4_not_cancelled": (
        "rv64_ooo_iq.sv",
        "|| p != 0)) || ld_hit;",
        "|| p != 0)) || ld_hit || p == 4;",
    ),
    "ooo_iq_port4_wakeup_lost": (
        "rv64_ooo_iq.sv",
        "assign i_wk[2] = pk_v[4] && pk_ok[4] && (pk[4] & fast) != '0;",
        "assign i_wk[2] = 1'b0;"),
    "ooo_iq_port4_wakes_when_cancelled": (
        "rv64_ooo_iq.sv",
        "assign i_wk[2] = pk_v[4] && pk_ok[4] && ",
        "assign i_wk[2] = pk_v[4] && "),
    "ooo_iq_port4_stays_in_queue": (
        "rv64_ooo_iq.sv",
        "    if (i_valid[NP-1] && W == 3) gone = gone | pk[NP-1];\n",
        "",
    ),
    "ooo_port4_never_done": (
        "rv64_ooo_core.sv",
        "for (int k = 0; k < W - 1; k++) if (x1_v[k])",
        "for (int k = 0; k < W - 2; k++) if (x1_v[k])",
    ),
    "ooo_port4_bypass_of_port1": (
        "rv64_ooo_core.sv",
        "      op1 = (r1 & {64{o1[0]}}) | (ld_val & {64{o1[1]}});",
        "      op1 = (r1 & {64{o1[0]}});"),
    "ooo_iq_overflows_slot2": (
        "rv64_ooo_core.sv",
        "iq_space > 2'(g))",
        "iq_space > 2'(g > 1 ? 1 : g))",
    ),
    "ooo_sq_overflows_slot2": (
        "rv64_ooo_core.sv",
        "sq_free >= (SW+1)'(u_st[g])",
        "sq_free >= (SW+1)'(u_st[g] == 2'd3 ? 2'd2 : u_st[g])",
    ),
    "ooo_system_beside_others": (
        "rv64_ooo_core.sv",
        "&& !d_sys[0] && !d_sys[g] && ok;",
        "&& !d_sys[g] && ok;",
    ),
    "ooo_checkpoint_of_wrong_slot": (
        "rv64_ooo_core.sv",
        "ck_rob[i] <= d_rob[0] + RW'(ck_slot);",
        "ck_rob[i] <= d_rob[0];",
    ),
    "ooo_sq_position_misses_slot1": (
        "rv64_ooo_core.sv",
        "assign d_sqpos[g] = d_sqpos[g-1] + (SW+1)'(d_st[g-1]);",
        "assign d_sqpos[g] = d_sqpos[0] + (SW+1)'(d_st[0]);",
    ),
    "ooo_commit_skips_unfinished": (
        "rv64_ooo_core.sv",
        "c_ok[g-1] && ok && !rb_fa[h0] && !rb_fa[n];",
        "ok && !rb_fa[h0] && !rb_fa[n];",
    ),
    "ooo_instret_three_is_two": (
        "rv64_csr.sv",
        "2'd3:    minstret <= minstret_p3;",
        "2'd3:    minstret <= minstret_p2;",
    ),
    "ooo_store_flags_of_third_kept": (
        "rv64_ooo_lsu.sv",
        "{1'b0, behind} < (SW+1)'(sq_alloc)",
        "{1'b0, behind} < (SW+1)'(sq_alloc == 2'd3 ? 2'd2 : sq_alloc)",
    ),
    "ooo_table_row_not_carried": (
        "rv64_ooo_table.sv",
        "+ (RW-BW)'(wa[BW-1:0] > BW'(k))",
        "",
    ),
    "ooo_table_wrong_slot": (
        "rv64_ooo_table.sv",
        "          d  = wd[s];",
        "          d  = wd[0];",
    ),
    "ooo_fetch_c_pc_of_first_group": (
        "rv64_fetch.sv",
        "assign gc    = e2 ? hgr[2]  : e3 ? hgr[3]  : hgr[4];",
        "assign gc    = hgr[2];",
    ),
    "ooo_fetch_c_stray_not_dropped": (
        "rv64_fetch.sv",
        "assign c_used  = {1'b0, c_end} + {3'b0, c_stray};",
        "assign c_used  = {1'b0, c_end};",
    ),
    "ooo_fetch_c_behind_taken_branch": (
        "rv64_fetch.sv",
        "&& (!bi_pt || lo_tg) && !c_sd && (c16",
        "&& (c16",
    ),
    "ooo_fetch_c_takes_marker": (
        "rv64_fetch.sv",
        "b_ok && lo_v && !lo_fl &&",
        "b_ok && lo_v &&",
    ),
    "ooo_fetch_c_target_of_first_half": (
        "rv64_fetch.sv",
        "assign gct   = lo_pt ? gc : gc1;",
        "assign gct   = gc;",
    ),
    "ooo_fetch_c_joined_across_jump": (
        "rv64_fetch.sv",
        "(hi_v && !hi_tg && !hi_fl));\n    assign c_pt",
        "(hi_v && !hi_fl));\n    assign c_pt",
    ),
    "btb_upper_half_first": (
        "rv64_bpu.sv",
        "assign none = (h == 0) || (w_t[1:0] == 2'b00);",
        "assign none = (HB == 1) || (h == 1) || (w_t[NE-1 -: 2] == 2'b00);",
    ),
    "btb_kill_other_half": (
        "rv64_bpu.sv",
        "assign k_half = (HB == 1) ? HB'(1) : HB'(1) << u_kpc[3];",
        "assign k_half = HB'(1);",
    ),
    "btb_trains_lower_half": (
        "rv64_bpu.sv",
        "assign u_half = (HB == 1) ? HB'(1) : HB'(1) << u_pc[3];",
        "assign u_half = HB'(1);",
    ),
    "ooo_icache_half_a_block_early": (
        "rv64_icache.sv",
        "got[(FB == 8) ? vidx[4:3] : {vidx[4], 1'b1}]",
        "got[(FB == 8) ? vidx[4:3] : {vidx[4], 1'b0}]",
    ),
    "ooo_release_too_early": (
        "rv64_ooo_core.sv",
        "for (int i = 1; i < W; i++) if (commit[i]) hckn",
        "for (int i = 1; i < W; i++) hckn",
    ),
    # ---- write registers, and what is decided before the flush is known
    "ooo_ex_misses_write_register": (
        "rv64_ooo_core.sv",
        "op2 = op2 | (pr_wr[w] & {64{o2[2+w]}});",
        "op2 = op2 | (w == 1 ? 64'b0 : pr_wr[w] & {64{o2[2+w]}});"),
    "ooo_store_data_misses_write_register": (
        "rv64_ooo_lsu.sv",
        "sd_op = sd_op | (wr[w] & {64{sd_o[2+w]}});",
        "sd_op = sd_op | (w == 0 ? 64'b0 : wr[w] & {64{sd_o[2+w]}});"),
    "ooo_agu_second_operand_misses_write_register": (
        "rv64_ooo_lsu.sv",
        "as_v2[g] = as_v2[g] | (wr[w] & {64{as_o2[g][2+w]}});",
        "as_v2[g] = as_v2[g];"),
    "ooo_mul_takes_old_operand": (
        "rv64_ooo_core.sv",
        "mx_a    <= i_b1[0][4] ? mx_fa : pr_rd[0];",
        "mx_a    <= pr_rd[0];"),
    "ooo_prf_bank_ignores_we": (
        "rv64_ooo_prf.sv",
        "if (we_q[w] && wa_q[w] != '0) bank[wa_q[w]]",
        "if (wa_q[w] != '0) bank[wa_q[w]]"),
    "ooo_prf_bank_misses_write": (
        "rv64_ooo_prf.sv",
        "if (we_q[w] && wa_q[w] != '0) bank[wa_q[w]]",
        "if (we_q[w] && !we[w]) bank[wa_q[w]]"),
    "ooo_iq_dispatch_ignores_flush": (
        "rv64_ooo_iq.sv",
        "v_new = v_new | (fr[k] & {ENTRIES{d_valid[k]}});",
        "v_new = v_new | (fr[k] & {ENTRIES{d_valid[k] || (flush && k == 0)}});"),
    "ooo_atomic_guess_not_dropped": (
        "rv64_dcache.sv",
        "          if (!sp_soon) state <= S_IDLE;\n",
        ""),
    # (Not: `sp_req` left out of look_hit. The state machine asks for it itself, so only the LRU bits would see the
    # old address: another replacement, never other data)
    "ooo_atomic_guess_starts_a_miss": (
        "rv64_dcache.sv",
        "(state == S_LOOK && sp_req)",
        "(state == S_LOOK)"),
    "ooo_store_address_valid_too_early": (
        "rv64_ooo_lsu.sv",
        "sq_av[i]   <= a_go_st || (sp_busy && sp_done);",
        "sq_av[i]   <= 1'b1;"),
    "ooo_stport_address_valid_too_early": (
        "rv64_ooo_lsu.sv",
        "sq_av[i]   <= b_go;",
        "sq_av[i]   <= 1'b1;"),
    "ooo_load_waits_with_stale_address": (
        "rv64_ooo_lsu.sv",
        "else if (nx_sel)   sq_same",
        "else if (nx_sel && !m1_back)   sq_same"),
    "ooo_fetch_head_places_differ": (     # (only three instructions can be 5 parcels)
        "rv64_fetch.sv",
        "hp[i] <= hp[i] + BW'(ppop);",
        "hp[i] <= hp[i] + BW'(i == 4 && ppop == 4'd5 ? 4'd4 : ppop);"),
    "ldst_commits_before_walk": (
        'rv64_core.sv',
        '!x_fail0 && !ex0_refetch;',
        '!(x_exc && !ex_m1) && !ex0_refetch;'),
    # ---- in-order core: loads, stores, branches in lane 1; two SD at once; whole lines
    "lane1_load_use_missed": (
        'rv64_core.sv',
        '(ex0_mem_re || ex1_mem_re || (ex0_mul',
        '(ex0_mem_re || (ex0_mul'),
    "lane1_load_wrong_late_rd": (
        'rv64_core.sv',
        'exl_rd       <= (a_mem_re || a_muldiv) ? a_rd : b_rd;',
        'exl_rd       <= a_rd;'),
    "lane1_swap_same_rd": (
        'rv64_core.sv',
        '&& !q_pt1 && !b_waw;',
        '&& !q_pt1;'),
    "lane1_mem_stale_prediction": (
        'rv64_core.sv',
        '((a_op && !a_md) || a_cf) && !q_pt1 &&',
        '((a_op && !a_md) || a_cf) &&'),
    "lane1_branch_stale_prediction_before": (
        'rv64_core.sv',
        '(a_op || a_mem) && !q_pt0;',
        '(a_op || a_mem);'),
    "lane1_two_branches": (
        'rv64_core.sv',
        'assign pair_cf  = b_cf && (a_op',
        'assign pair_cf  = b_cf && (a_cf || a_op'),
    "lane1_mem_beside_mul": (
        'rv64_core.sv',
        'assign pair_mem = b_mem && ((a_op && !a_md)',
        'assign pair_mem = b_mem && (a_op'),
    "lane1_atomic": (
        'rv64_core.sv',
        'assign b_mem    = (q_inst1[6:0]',
        "assign b_mem    = (q_inst1[6:0] == 7'h2F) || (q_inst1[6:0]"),
    "lane1_illegal_load_pairs": (
        'rv64_core.sv',
        "(q_inst1[6:0] == 7'h03 && q_inst1[14:12] != 3'd7)",
        "(q_inst1[6:0] == 7'h03)"),
    "lane1_illegal_store_pairs": (
        'rv64_core.sv',
        "(q_inst1[6:0] == 7'h23 && !q_inst1[14]);",
        "(q_inst1[6:0] == 7'h23);"),
    "lane1_illegal_jalr_pairs": (
        'rv64_core.sv',
        "(q_inst1[6:0] == 7'h67 && q_inst1[14:12] == 3'd0)",
        "(q_inst1[6:0] == 7'h67)"),
    "lane1_illegal_branch_pairs": (
        'rv64_core.sv',
        "(q_inst1[6:0] == 7'h63 && q_inst1[14:13] != 2'b01);",
        "(q_inst1[6:0] == 7'h63);"),
    "lane1_link_of_compressed": (
        'rv64_core.sv',
        "ex_c1 ? (ex1_c ? 64'd2 : 64'd4)",
        "ex_c1 ? 64'd4"),
    "lane1_link_from_rs1": (
        'rv64_core.sv',
        'ex1_src_a    <= b_cf ? SRC_A_PC : b_src_a;',
        'ex1_src_a    <= b_src_a;'),
    "lane1_branch_late_operand": (
        'rv64_core.sv',
        'assign cc_rs2    = (ex_c1 ? ex1_rs2_late : ex0_rs2_late)',
        'assign cc_rs2    = ex0_rs2_late'),
    "lane1_address_late_operand": (
        'rv64_core.sv',
        'assign mm_rs1    = (ex_m1 ? ex1_rs1_late : ex0_rs1_late)',
        'assign mm_rs1    = ex0_rs1_late'),
    "lane1_misaligned_size": (
        'rv64_core.sv',
        'assign mm_funct3 = ex_m1 ? ex1_funct3 : ex0_funct3;',
        'assign mm_funct3 = ex0_funct3;'),
    "lane1_fail_takes_lane0_along": (
        'rv64_core.sv',
        'assign x_fail0  = x_fail && !ex_m1;',
        'assign x_fail0  = x_fail;'),
    "lane1_fail_commits": (
        'rv64_core.sv',
        'commit0 && !lane0_redirect && !x_fail;',
        'commit0 && !lane0_redirect;'),
    "lane1_fail_on_wrong_path_traps": (
        'rv64_core.sv',
        '!irq_take && exc && !x_sq;',
        '!irq_take && exc;'),
    "lane1_fail_on_wrong_path_walks": (
        'rv64_core.sv',
        '(d_miss || ex0_itlb) && !x_sq;',
        '(d_miss || ex0_itlb);'),
    "lane1_trap_blames_lane0": (
        'rv64_core.sv',
        'x_pc    <= ex_m1 ? ex1_pc : ex0_pc;',
        'x_pc    <= ex0_pc;'),
    "lane1_fail_wrong_checkpoint": (
        'rv64_core.sv',
        'x_ck    <= ex_m1 ? ex1_ck : ex0_ck;',
        'x_ck    <= ex0_ck;'),
    "lane1_walk_skips_it": (
        'rv64_core.sv',
        '    else if (ex_m1)                                   ex_target = ex1_pc;    // x_fail\n',
        ''),
    "lane1_no_second_redirect": (
        'rv64_core.sv',
        '(ptw_done && x_fetch) || refail_q;',
        '(ptw_done && x_fetch);'),
    "lane1_failed_branch_trains": (
        'rv64_core.sv',
        '(ex_c1 ? go_c1 && !x_fail0 : go)',
        '(ex_c1 ? go_c1 : go)'),
    "lane1_branch_before_divide_done": (
        'rv64_core.sv',
        'assign go_c1    = ex_adv && ex0_valid && !irq_take && !div_wait && ex_c1;',
        'assign go_c1    = ex_adv && ex0_valid && !irq_take && ex_c1;'),
    "lane1_branch_ignores_interrupt": (
        'rv64_core.sv',
        'assign go_c1    = ex_adv && ex0_valid && !irq_take &&',
        'assign go_c1    = ex_adv && ex0_valid &&'),
    "lane1_branch_mispredict_lost": (
        'rv64_core.sv',
        'ex_c1 ? go_c1 && (pred_next0 != actual_next0)',
        "ex_c1 ? 1'b0"),
    "lane1_recovers_to_lane0": (
        'rv64_core.sv',
        'assign bp_from1     = !lane0_redirect && !x_fail0 && ex1_valid;',
        'assign bp_from1     = !lane0_redirect && !x_fail && ex1_valid;'),
    "lane1_branch_kills_its_entry": (
        'rv64_core.sv',
        '(mispredict1 && !ex_c1) ||',
        'mispredict1 ||'),
    "sd2_other_base": (
        'rv64_core.sv',
        '                    (a_rs1 == b_rs1) && (q_inst0[31:25]',
        '                    (q_inst0[31:25]'),
    "sd2_other_block": (
        'rv64_core.sv',
        ' && (q_inst0[11] == q_inst1[11]) &&',
        ' &&'),
    "sd2_smaller_store": (
        'rv64_core.sv',
        "(q_inst0[14:12] == 3'd3) && (q_inst1[14:12] == 3'd3) &&",
        "(q_inst0[14:12] == 3'd3) &&"),
    "sd2_odd_offset": (
        'rv64_core.sv',
        "(q_inst0[9:7] == 3'd0) && (q_inst1[9:7] == 3'd0) &&",
        "(q_inst0[9:7] == 3'd0) &&"),
    "sd2_page_end_missed": (
        'rv64_core.sv',
        'assign s2_fail  = (mem_va[11:4] == {8{!alu1_y[4]}} && alu1_y[11:4] == {8{alu1_y[4]}}) ||',
        'assign s2_fail  ='),
    "sd2_page_end_upwards_only": (
        'rv64_core.sv',
        '(mem_va[11:4] == {8{!alu1_y[4]}} &&',
        "(mem_va[11:4] == 8'hFF &&"),
    "sd2_uncached_pair": (
        'rv64_core.sv',
        " || !paddr[31] || paddr[31:28] == 4'hF || (dtrans && dt_nc);",
        ';'),
    "sd2_uncached_page_pair": (
        'rv64_core.sv',
        "paddr[31:28] == 4'hF || (dtrans && dt_nc);",
        "paddr[31:28] == 4'hF;"),
    "sd2_split_for_ever": (
        'rv64_core.sv',
        'no_sd2 <= x_split || (no_sd2 && !issue_a);',
        "no_sd2 <= 1'b0;"),
    "sd2_stale_data": (
        'rv64_core.sv',
        'm1b_store_data <= ex1_rs2_val;',
        'm1b_store_data <= ex1_rs2_data;'),
    "sb_two_need_two_places": (
        'rv64_dmem.sv',
        " || (m1_st2 && sb_cnt == (SW+1)'(SB_DEPTH - 1));",
        ';'),
    "sb_second_not_counted": (
        'rv64_dmem.sv',
        " + (SW+1)'(sb_push2) - (SW+1)'(sb_pop);",
        " - (SW+1)'(sb_pop);"),
    "line_any_order": (
        'rv64_dmem.sv',
        "(m1_be == 8'hFF) && (m1_addr[4:3] == run_n) &&",
        "(m1_be == 8'hFF) &&"),
    "line_of_parts": (
        'rv64_dmem.sv',
        "assign run_on    = (m1_be == 8'hFF) &&",
        'assign run_on    ='),
    "line_of_two_lines": (
        'rv64_dmem.sv',
        "&& (run_n == 2'd0 || same_line);",
        ';'),
    "line_starts_with_part": (
        'rv64_dmem.sv',
        ": {1'b0, (m1_be == 8'hFF) && (m1_addr[4:3] == 2'd0)};",
        ": {1'b0, m1_addr[4:3] == 2'd0};"),
    "line_flag_stays": (
        'rv64_dmem.sv',
        "        sb_line[sb_tail] <= 1'b0;\n",
        ''),
    "line_flag_stays_second": (
        'rv64_dmem.sv',
        "          sb_line[sb_tail2] <= 1'b0;\n",
        ''),
    "line_waits_too_short": (
        'rv64_dmem.sv',
        "(st_late != 4'd15);",
        "(st_late != 4'd7);"),
    "later_refill_waits_for_any_beat": (
        'rv64_dmem.sv',
        ".PF_FILL(1'b1)",
        ".PF_FILL(1'b0)"),
    "later_refill_beside_own_beat": (
        'rv64_dcache.sv',
        "p1_fill = fill_valid && (fill_mshr == MW'(i));",
        "p1_fill = 1'b0;"),
    "line_never_waits": (
        'rv64_dmem.sv',
        "&& !m2_sp && (st_late != 4'd15);",
        "&& 1'b0;"),
    "line_waits_for_ever": (
        'rv64_dmem.sv',
        "&& !m2_sp && (st_late != 4'd15);",
        "&& (st_late <= 4'd15);"),
    "line_never_found": (
        'rv64_dmem.sv',
        "        if (run_on && run_n == 2'd3) begin\n",
        "        if (1'b0) begin\n"),
    "line_never_found_second": (
        'rv64_dmem.sv',
        "        if (m1_st2 && run_on2 && run_1 == 2'd3) begin\n",
        "        if (1'b0) begin\n"),
    "line_asked_for_all_the_same": (
        'rv64_dmem.sv',
        '(pf_v && !pf_skip && !pf_hold)',
        '(pf_v && !pf_skip)'),
    # ---- rv64_hub: two coherent D$s (docs/two-cores.md)
    "hub_line_free_before_refill": (
        "rv64_hub.sv",
        'assign same[g] = e_act[g] &&',
        'assign same[g] = e_act[g] && !e_fill[g] &&'),
    "hub_writes_wait_for_probes": (
        "rv64_hub.sv",
        'assign m_awvalid = s_awvalid[aw_sel] && !wf_v[wf_a];',
        "assign m_awvalid = s_awvalid[aw_sel] && !wf_v[wf_a] && e_probe == '0;"),
    "hub_write_probes_only_exclusive": (
        "rv64_hub.sv",
        '(sl_kind == SHARE) ? oth_x : oth_any;',
        '(sl_kind == SHARE || !sl_kind[2]) ? oth_x : oth_any;'),
    "hub_own_without_probe": (
        "rv64_hub.sv",
        '(sl_kind == SHARE) ? oth_x : oth_any;',
        '(sl_kind == SHARE) ? oth_x : oth_any && sl_kind != OWN;'),
    "hub_share_without_probe": (
        "rv64_hub.sv",
        '(sl_kind == SHARE) ? oth_x : oth_any;',
        "(sl_kind == SHARE) ? 1'b0 : oth_any;"),
    "hub_code_ignores_own_dcache": (
        "rv64_hub.sv",
        '(sl_kind == CODE) ? (own_x || oth_x)',
        '(sl_kind == CODE) ? oth_x'),
    "hub_code_ignores_other_dcache": (
        "rv64_hub.sv",
        '(sl_kind == CODE) ? (own_x || oth_x)',
        '(sl_kind == CODE) ? own_x'),
    "hub_copy_stays_after_probe": (
        "rv64_hub.sv",
        'assign probed = commit && sl_ans &&',
        "assign probed = 1'b0 && sl_ans &&"),
    "hub_copy_stays_exclusive": (
        "rv64_hub.sv",
        'assign x      = put && excl;',
        'assign x      = put && excl || probed && q[TW];'),
    "hub_copy_not_exclusive": (
        "rv64_hub.sv",
        'assign x      = put && excl;',
        "assign x      = 1'b0;"),
    "hub_wrong_way": (
        "rv64_hub.sv",
        "assign put    = commit && listed && sl_c == 1'(c) && sl_way == 2'(w);",
        "assign put    = commit && listed && sl_c == 1'(c) && sl_way[0] == 1'(w) && w < 2;"),
    "hub_share_takes": (
        "rv64_hub.sv",
        'e_take[i] <= sl_kind != SHARE && sl_kind != CODE;',
        'e_take[i] <= sl_kind != CODE;'),
    "hub_write_shares": (
        "rv64_hub.sv",
        'e_take[i] <= sl_kind != SHARE && sl_kind != CODE;',
        'e_take[i] <= sl_kind[2];'),
    "hub_probe_sent_twice": (
        "rv64_hub.sv",
        "p_pick[c] == 4'(i)) e_psent[i] <= 1'b1;",
        "p_pick[c] == 4'(i)) e_psent[i] <= 1'b0;"),
    "hub_probe_dropped": (
        "rv64_hub.sv",
        'end else if (!p_valid[c] || p_ready[c]) begin',
        'end else begin'),
    "hub_refill_flag_of_other": (
        "rv64_hub.sv",
        'assign s_rexcl  = e_excl[{m_rid[4:3], m_rid[1:0]}];',
        "assign s_rexcl  = e_excl[{m_rid[4:3], 2'b00}];"),
    "hub_end_wakes_nobody": (
        "rv64_hub.sv",
        'dep[i]  <= dep[i]  & ~freed;',
        'dep[i]  <= dep[i];'),
    "hub_data_of_other_core": (
        "rv64_hub.sv",
        'assign w_sel     = w_open ? wf_who[wf_w] : aw_sel;',
        'assign w_sel     = aw_sel;'),
    "hub_confirmation_to_other": (
        "rv64_hub.sv",
        'assign s_bvalid  = {wf_who[wf_b], !wf_who[wf_b]}',
        'assign s_bvalid  = {wf_who[wf_a], !wf_who[wf_a]}'),
    "hub_write_ring_overflows": (
        "rv64_hub.sv",
        'assign m_awvalid = s_awvalid[aw_sel] && !wf_v[wf_a];',
        'assign m_awvalid = s_awvalid[aw_sel];'),
    "hub_write_address_changes": (
        "rv64_hub.sv",
        'aw_held  <= m_awvalid && !m_awready;',
        "aw_held  <= 1'b0;"),
    "smp_clint_msip_of_other": (
        "rv64_clint.sv",
        'msip_r[h] <= wdata[h % 2 * 32];',
        'msip_r[h] <= wdata[0];'),
    "smp_clint_one_limit": (
        "rv64_clint.sv",
        'assign mtip[h] = (mtime >= mtimecmp[h]);',
        'assign mtip[h] = (mtime >= mtimecmp[0]);'),
    "smp_clint_reads_first_limit": (
        "rv64_clint.sv",
        'rdata = mtimecmp[h];',
        'rdata = mtimecmp[0];'),
    "smp_plic_context_of_first_hart": (
        "rv64_plic.sv",
        'addr[12 +: CW] : addr[7 +: CW];',
        "CW'(addr[12]) : CW'(addr[7]);"),
    "smp_plic_interrupts_first_hart": (
        "rv64_plic.sv",
        'irq_m[h] <= best_prio[2*h] > threshold[2*h];',
        'irq_m[h] <= best_prio[0] > threshold[0];'),
    "smp_hart_id_zero": (
        "rv64_csr.sv",
        "12'hF14: rdata = 64'(HARTID);",
        "12'hF14: rdata = 64'b0;"),
    "hubport_kind_of_first_miss": (
        "rv64_hub_port.sv",
        'kind = d_kind[i];',
        'kind = d_kind[0];'),
    "hubport_way_of_first_miss": (
        "rv64_hub_port.sv",
        'if (d_way[i][w])',
        'if (d_way[0][w])'),
    "hubport_code_is_plain": (
        "rv64_hub_port.sv",
        "arid[3] ? 3'd1 :",
        "arid[3] ? 3'd0 :"),
    "hubport_uncached_is_code": (
        "rv64_hub_port.sv",
        "(arid == 4'd15) ? 3'd0 :",
        "1'b0 ? 3'd0 :"),
    "hubport_write_as_share": (
        "rv64_hub_port.sv",
        "3'd2 + {1'b0, kind};",
        "3'd2 + {1'b0, kind[1], 1'b0};"),
    "hubport_own_with_data": (
        "rv64_hub_port.sv",
        "3'd2 + {1'b0, kind};",
        "(kind == 2'd2 ? 3'd3 : 3'd2 + {1'b0, kind});"),
    "hubport_l2_miss_loses_core": (
        "rv64_l2.sv",
        'ms_id[ms_free]   <= op_id;',
        "ms_id[ms_free]   <= IDW'(op_id[3:0]);"),
    "hubport_l2_queue_loses_core": (
        "rv64_l2.sv",
        'rq_id[rq_at[1:0]]   <= s_arid;',
        "rq_id[rq_at[1:0]]   <= IDW'(s_arid[3:0]);"),
    "hub_read_ignores_writes": (
        "rv64_hub.sv",
        "assign good   = sl_new && commit && wf_same == '0;",
        'assign good   = sl_new && commit;'),
    "hub_read_beside_confirmation": (
        "rv64_hub.sv",
        '(wf_v[g] || b_q[g]) &&',
        'wf_v[g] &&'),
    "hub_writes_not_remembered": (
        "rv64_hub.sv",
        'e_wm[i]   <= wf_same & wf_v & ~b_now;',
        "e_wm[i]   <= '0;"),
    "hub_writes_mask_never_clears": (
        "rv64_hub.sv",
        'e_wm[i]   <= wf_same & wf_v & ~b_now;',
        'e_wm[i]   <= wf_same & wf_v;'),
    "hub_waits_for_one_only": (
        "rv64_hub.sv",
        'if (sl_new) dep[i] <= same;',
        "if (sl_new) dep[i] <= same & ~(same - 1'b1);"),
    "hub_always_exclusive": (
        "rv64_hub.sv",
        '(sl_ans ? !sl_kept : !oth_any)',
        "(sl_ans ? !sl_kept : 1'b1)"),
    "hub_exclusive_beside_kept_copy": (
        "rv64_hub.sv",
        '(sl_ans ? !sl_kept : !oth_any)',
        "(sl_ans ? 1'b1 : !oth_any)"),
    "hub_never_exclusive": (
        "rv64_hub.sv",
        'assign excl   = sl_kind != SHARE || (',
        "assign excl   = sl_kind != SHARE || 1'b0 && ("),
    "hub_code_asks_the_other": (
        "rv64_hub.sv",
        'assign tgt    = (sl_kind == CODE && own_x) ? sl_c : other;',
        'assign tgt    = other;'),
    "hub_kept_copy_forgotten": (
        "rv64_hub.sv",
        'assign v      = put || (probed && sl_kept);',
        'assign v      = put;'),
    "hub_address_changes_on_offer": (
        "rv64_hub.sv",
        'ar_kind != OWN && !m_arready;',
        "1'b0 && !m_arready;"),
    "hub_slot_end_wakes_nobody": (
        "rv64_hub.sv",
        "if (ends) dep[i][sl_e] <= 1'b0;",
        ';'),
    "hub_sent_code_wakes_nobody": (
        "rv64_hub.sv",
        "if (rd_v && !held && m_arready && rd_end) dep[i][rd_e] <= 1'b0;",
        ';'),
    "hub_starts_before_cleared": (
        "rv64_hub.sv",
        'assign ar_ok   = !init && ',
        'assign ar_ok   = '),
    "hub_core0_reads_first": (
        "rv64_hub.sv",
        'assign ar_c    = s_arvalid[1] && (!s_arvalid[0] || !ar_last);',
        'assign ar_c    = s_arvalid[1] && !s_arvalid[0];'),
    "hub_new_one_overtakes": (
        "rv64_hub.sv",
        "assign blocked = sl_new && same != '0;",
        "assign blocked = sl_new && (same & ~e_wait) != '0;"),
    "hub_entry_chosen_twice": (
        "rv64_hub.sv",
        "assign not_now[g]  = !(sl_v && sl_e == 4'(g));",
        "assign not_now[g]  = 1'b1;"),
    "hub_read_sent_twice": (
        "rv64_hub.sv",
        "assign not_sent[g] = !(rd_v && rd_e == 4'(g));",
        "assign not_sent[g] = 1'b1;"),
    "hub_nothing_called_back": (
        "rv64_hub.sv",
        'assign m_arkill = (bad && taken_q) || kill_q;',
        "assign m_arkill = 1'b0;"),
    "hub_late_one_not_called_back": (
        "rv64_hub.sv",
        'assign m_arkill = (bad && taken_q) || kill_q;',
        'assign m_arkill = bad && taken_q;'),
    "hub_calls_back_too_soon": (
        "rv64_hub.sv",
        'assign m_arkill = (bad && taken_q) || kill_q;',
        'assign m_arkill = bad || kill_q;'),
    "hub_held_verdict_forgotten": (
        "rv64_hub.sv",
        'bad_q   <= held && !m_arready && (bad_q || bad);',
        'bad_q   <= held && !m_arready && bad;'),
    "hub_own_is_filling": (
        "rv64_hub.sv",
        'e_fill[i] <= good && listed && !own;',
        'e_fill[i] <= good && listed;'),
    "hub_own_asks_l2": (
        "rv64_hub.sv",
        '(ar_ok && s_arvalid[ar_c] && ar_kind != OWN);',
        '(ar_ok && s_arvalid[ar_c]);'),
    "hub_waits_for_itself": (
        "rv64_hub.sv",
        "e_line[g] == sl_line && sl_e != 4'(g);",
        'e_line[g] == sl_line;'),
    "hubport_l2_call_back_ignored": (
        "rv64_l2.sv",
        's_arkill && new_v &&',
        "1'b0 && new_v &&"),
    "hubport_l2_call_back_wrong_place": (
        "rv64_l2.sv",
        'new_at <= rq_at[1:0];',
        "new_at <= 2'd0;"),
    "hubport_l2_call_back_lost_in_shift": (
        "rv64_l2.sv",
        '(i < RQ - 1) && dead_now[(i + 1) % RQ];',
        '(i < RQ - 1) && rq_dead[(i + 1) % RQ];'),
    "hub_core0_writes_first": (
        "rv64_hub.sv",
        '(!s_awvalid[0] || !aw_last));',
        '!s_awvalid[0]);'),
    # ---- write registers, and what is decided before the flush is known
    "ooo_ex_misses_write_register": (
        "rv64_ooo_core.sv",
        "op2 = op2 | (pr_wr[w] & {64{o2[2+w]}});",
        "op2 = op2 | (w == 1 ? 64'b0 : pr_wr[w] & {64{o2[2+w]}});"),
    "ooo_store_data_misses_write_register": (
        "rv64_ooo_lsu.sv",
        "sd_op = sd_op | (wr[w] & {64{sd_o[2+w]}});",
        "sd_op = sd_op | (w == 0 ? 64'b0 : wr[w] & {64{sd_o[2+w]}});"),
    "ooo_agu_second_operand_misses_write_register": (
        "rv64_ooo_lsu.sv",
        "as_v2[g] = as_v2[g] | (wr[w] & {64{as_o2[g][2+w]}});",
        "as_v2[g] = as_v2[g];"),
    "ooo_mul_takes_old_operand": (
        "rv64_ooo_core.sv",
        "mx_a    <= i_b1[0][4] ? mx_fa : pr_rd[0];",
        "mx_a    <= pr_rd[0];"),
    "ooo_prf_bank_ignores_we": (
        "rv64_ooo_prf.sv",
        "if (we_q[w] && wa_q[w] != '0) bank[wa_q[w]]",
        "if (wa_q[w] != '0) bank[wa_q[w]]"),
    "ooo_prf_bank_misses_write": (
        "rv64_ooo_prf.sv",
        "if (we_q[w] && wa_q[w] != '0) bank[wa_q[w]]",
        "if (we_q[w] && !we[w]) bank[wa_q[w]]"),
    "ooo_iq_dispatch_ignores_flush": (
        "rv64_ooo_iq.sv",
        "v_new = v_new | (fr[k] & {ENTRIES{d_valid[k]}});",
        "v_new = v_new | (fr[k] & {ENTRIES{d_valid[k] || (flush && k == 0)}});"),
    "ooo_atomic_guess_not_dropped": (
        "rv64_dcache.sv",
        "          if (!sp_soon) state <= S_IDLE;\n",
        ""),
    # (Not: `sp_req` left out of look_hit. The state machine asks for it itself, so only the LRU bits would see the
    # old address: another replacement, never other data)
    "ooo_atomic_guess_starts_a_miss": (
        "rv64_dcache.sv",
        "(state == S_LOOK && sp_req)",
        "(state == S_LOOK)"),
    "ooo_store_address_valid_too_early": (
        "rv64_ooo_lsu.sv",
        "sq_av[i]   <= a_go_st || (sp_busy && sp_done);",
        "sq_av[i]   <= 1'b1;"),
    "ooo_stport_address_valid_too_early": (
        "rv64_ooo_lsu.sv",
        "sq_av[i]   <= b_go;",
        "sq_av[i]   <= 1'b1;"),
    "ooo_load_waits_with_stale_address": (
        "rv64_ooo_lsu.sv",
        "else if (nx_sel)   sq_same",
        "else if (nx_sel && !m1_back)   sq_same"),
    "ooo_fetch_head_places_differ": (     # (only three instructions can be 5 parcels)
        "rv64_fetch.sv",
        "hp[i] <= hp[i] + BW'(ppop);",
        "hp[i] <= hp[i] + BW'(i == 4 && ppop == 4'd5 ? 4'd4 : ppop);"),
    # ---- D$s kept coherent (COH = 1)
    "coh_store_waits_for_a_load_that_waits_for_it": (
        "rv64_dcache.sv",
        "(p0_vw & p1_h & ~p0_prot) != '0);",
        "(p0_vw & p1_h) != '0);"),
    "coh_owned_line_survives_probe": (
        "rv64_dcache.sv",
        'if (ah_take || (pb_turn && pr_line == ah_line) ||',
        'if (ah_take ||'),
    "coh_owned_line_survives_its_way_taken": (
        "rv64_dcache.sv",
        '((go_idx == ah_idx && go_way == ah_way) || go_line == ah_line)',
        '(go_line == ah_line)'),
    "coh_owned_line_used_beside_a_load_that_takes_its_way": (
        "rv64_dcache.sv",
        "!(ldq && p0_h == '0 && !p0_mm && p0_idx == ah_idx && (p0_vw & ah_way) != '0);",
        "1'b1;"),
    "coh_owned_line_used_for_another": (
        "rv64_dcache.sv",
        'assign ah_hit  = ah_v && ah_line == st_addr[31:5];',
        'assign ah_hit  = ah_v && ah_line[6:0] == st_addr[11:5];'),
    "coh_owned_line_used_twice": (
        "rv64_dcache.sv",
        'if (ah_take || (pb_turn',
        'if ((pb_turn'),
    "coh_owned_line_fetched_with_data": (
        "rv64_dcache.sv",
        "(p1_new || pf_own) ? 2'd2 : 2'd1;",
        "p1_new ? 2'd2 : 2'd1;"),
    "coh_owned_line_put_into_the_cache_at_once": (
        "rv64_dcache.sv",
        'assign own_now  = own_valid && own_ask && own_id == own_m;',
        'assign own_now  = own_valid;'),
    "coh_owned_line_beside_an_atomic": (
        "rv64_dcache.sv",
        '(go1 && p1_new) || ah_take;',
        '(go1 && p1_new);'),
    "coh_owned_line_not_protected_while_written": (
        "rv64_dcache.sv",
        "        end else if (ah_take) begin\n          own_left <= 4'hF;",
        "        end else if (ah_take) begin\n          own_left <= 4'h0;"),
    "coh_probe_loses_its_place_to_a_store": (
        "rv64_dcache.sv",
        "(p1_vw & p1_pw) == '0 && (!p1_vd || !(wb_full || pr_full)) &&",
        "(p1_vw & p1_pw) == '0 && (!p1_vd || !wb_full) &&"),
    "coh_probe_loses_its_place_to_a_load": (
        "rv64_dcache.sv",
        "(p0_vw & p0_pw) == '0 && (!p0_vd || !(wb_full || pr_full));",
        "(p0_vw & p0_pw) == '0 && (!p0_vd || !wb_full);"),
    "coh_probe_answers_before_write_back": (
        "rv64_dcache.sv",
        'an_valid <= pb_turn && !need && !p1_wbh;',
        'an_valid <= pb_turn && !need;'),
    "coh_probe_ignored": (
        "rv64_dcache.sv",
        'an_valid <= pb_turn && !need && !p1_wbh;\n',
        'an_valid <= pb_turn && !p1_wbh;\n'),
    "coh_probe_loses_dirty_line": (
        "rv64_dcache.sv",
        "assign pb_push  = pb_act && (p1_h & p1_d) != '0;",
        "assign pb_push  = 1'b0;"),
    "coh_probe_share_leaves_it_exclusive": (
        "rv64_dcache.sv",
        "if (pb_act && p1_h[w])       excl[p1_idx] <= 1'b0;",
        ''),
    "coh_probe_take_leaves_it": (
        "rv64_dcache.sv",
        "if (pr_take) valid[p1_idx] <= 1'b0;",
        ''),
    "coh_probe_share_takes": (
        "rv64_dcache.sv",
        "if (pr_take) valid[p1_idx] <= 1'b0;",
        "valid[p1_idx] <= 1'b0;"),
    "coh_probe_says_kept": (
        "rv64_dcache.sv",
        "an_kept  <= p1_h != '0;",
        "an_kept  <= 1'b0;"),
    "coh_probe_writes_into_full_queue": (
        "rv64_dcache.sv",
        "((p1_h & p1_d) == '0 || !wb_full);",
        "1'b1;"),
    "coh_probe_beside_a_load": (
        "rv64_dcache.sv",
        'need && !stays && !ldq && (',
        'need && !stays && ('),
    "coh_probe_waits_for_loads_for_ever": (
        "rv64_dcache.sv",
        'assign ldq      = ld_req && !(pb_turn && pr_force);',
        'assign ldq      = ld_req;'),
    "coh_probe_waits_for_atomic_not": (
        "rv64_dcache.sv",
        'assign stays    = keep_hit || own_hit || lr_hit || sp_hit;',
        'assign stays    = keep_hit || own_hit || lr_hit;'),
    "coh_first_use_not_protected": (
        "rv64_dcache.sv",
        'assign stays    = keep_hit || own_hit || lr_hit || sp_hit;',
        'assign stays    = own_hit || lr_hit || sp_hit;'),
    "coh_first_use_for_later_stores_too": (
        "rv64_dcache.sv",
        'if (fill_last && f_line == want && (idle ?',
        'if (fill_last && (idle ?'),
    "coh_keep_for_ever": (
        "rv64_dcache.sv",
        "end else if ((used && p1_line == keep_line) || keep_n == 4'd0) begin",
        'end else if (used && p1_line == keep_line) begin'),
    "coh_keep_line_replaced": (
        "rv64_dcache.sv",
        "((keep_v && keep_line[IW-1:0] == ix)            ? keep_w : '0) |",
        "'0 |"),
    "coh_half_written_line_given_away": (
        "rv64_dcache.sv",
        'assign stays    = keep_hit || own_hit || lr_hit || sp_hit;',
        'assign stays    = keep_hit || lr_hit || sp_hit;'),
    "coh_half_written_line_replaced": (
        "rv64_dcache.sv",
        "((own_left != 4'd0 && own_line[IW-1:0] == ix)   ? own_w  : '0) |",
        "'0 |"),
    "coh_atomic_beside_half_written_line": (
        "rv64_dcache.sv",
        "assign own_busy = own_ask || own_left != 4'd0 || (go1 && p1_new) || ah_take;",
        "assign own_busy = 1'b0;"),
    "coh_lr_not_protected": (
        "rv64_dcache.sv",
        "assign lr_v  = resv_valid && lr_n != 7'd0;",
        "assign lr_v  = 1'b0;"),
    "coh_lr_protected_for_ever": (
        "rv64_dcache.sv",
        "assign lr_v  = resv_valid && lr_n != 7'd0;",
        'assign lr_v  = resv_valid;'),
    "coh_lr_again_starves_the_other": (
        "rv64_dcache.sv",
        'assign lr_wait  = pr_v && sp_addr',
        "assign lr_wait  = 1'b0 && sp_addr"),
    "coh_lr_line_replaced": (
        "rv64_dcache.sv",
        "((lr_v && resv_addr[5 +: IW] == ix)             ? lr_w   : '0);",
        "'0;"),
    "coh_reservation_survives_probe": (
        "rv64_dcache.sv",
        '((pb_act && pr_take && pr_line == resv_addr[31:5]) ||',
        "(1'b0 ||"),
    "coh_reservation_survives_replacement": (
        "rv64_dcache.sv",
        '(go && go_v && {go0 ? p0_vt : p1_vt, go_idx} == resv_addr[31:5]))) resv_valid',
        "1'b0)) resv_valid"),
    "coh_store_hits_shared_line": (
        "rv64_dcache.sv",
        'assign p1_hw = (COH != 0 && p1_wx) ? p1_h & p1_x : p1_h;',
        'assign p1_hw = p1_h;'),
    "coh_store_hits_shared_line_2": (
        "rv64_dcache.sv",
        "!pb_turn && idle && p1_hw != '0;",
        "!pb_turn && idle && p1_h != '0;"),
    "coh_atomic_hits_shared_line": (
        "rv64_dcache.sv",
        "sp_req && p1_hw != '0 && !pb_turn && !lr_wait;",
        "sp_req && p1_h != '0 && !pb_turn && !lr_wait;"),
    "coh_upgrade_into_another_way": (
        "rv64_dcache.sv",
        "assign p1_vw = (COH != 0 && p1_h != '0) ? p1_h :",
        'assign p1_vw ='),
    "coh_store_asks_for_a_share": (
        "rv64_dcache.sv",
        "(go0 || !p1_wx) ? 2'd0 : (p1_new || pf_own) ?",
        "(go0 || !p1_wx || !(p1_new || pf_own)) ? 2'd0 : (p1_new || pf_own) ?"),
    "coh_whole_line_asked_for_with_data": (
        "rv64_dcache.sv",
        "(p1_new || pf_own) ? 2'd2 : 2'd1;",
        "pf_own ? 2'd2 : 2'd1;"),
    "coh_exclusive_always": (
        "rv64_dcache.sv",
        'excl[f_line[IW-1:0]] <= rd_excl;',
        "excl[f_line[IW-1:0]] <= 1'b1;"),
    "coh_granted_line_not_valid": (
        "rv64_dcache.sv",
        "          if (own_now && own_way[w])   valid[own_idx] <= 1'b1;\n",
        ''),
    "coh_granted_line_still_waiting": (
        "rv64_dcache.sv",
        "if (COH != 0 && own_valid) m_v[own_id] <= 1'b0;",
        ''),
    "coh_request_before_victims_address": (
        "rv64_dcache.sv",
        '& ~m_wb & ~m_hold;',
        '& ~m_wb;'),
    "coh_request_before_cleaned_lines_address": (
        "rv64_dcache.sv",
        "go_dirty || (go_v && (wb_open & wb_still) != '0);",
        'go_dirty;'),
    "coh_request_waits_for_wrong_write_back": (
        "rv64_dcache.sv",
        "go_dirty ? wb_tail : wb_tail - 1'b1;",
        "wb_tail - 1'b1;"),
    "coh_cbo_without_the_line": (
        "rv64_dcache.sv",
        '(COH != 0 ? S_GET : S_CBO) :',
        'S_CBO :'),
    "coh_cbo_inval_with_a_share": (
        "rv64_dcache.sv",
        "(state == S_GET) ? sp_cbo[0] : 1'b1;",
        "(state == S_GET) ? 1'b0 : 1'b1;"),
    "coh_cbo_beside_a_probe": (
        "rv64_dcache.sv",
        'assign cbo_go = (state == S_CBO) && !pb_turn && !wb_full;',
        'assign cbo_go = (state == S_CBO) && !wb_full;'),
    "coh_cbo_into_full_queue": (
        "rv64_dcache.sv",
        'assign cbo_go = (state == S_CBO) && !pb_turn && !wb_full;',
        'assign cbo_go = (state == S_CBO) && !pb_turn;'),
    "coh_get_waits_not_for_queue": (
        "rv64_dcache.sv",
        "if (p1_hw != '0 && !pb_turn && !lr_wait) state <= S_CBO;",
        'if (!pb_turn && !lr_wait) state <= S_CBO;'),
    "coh_atomic_writes_in_probes_cycle": (
        "rv64_dcache.sv",
        'fill_beat == sp_addr[4:3]) || pb_turn;',
        'fill_beat == sp_addr[4:3]);'),
    "coh_write_back_before_uncached_store": (
        "rv64_dcache.sv",
        '!(COH != 0 && unc_on);',
        "1'b1;"),
    "coh_uncached_confirmation_frees_write_back": (
        "rv64_dcache.sv",
        '&& !(COH != 0 && state == S_UNC && sp_we)) begin',
        ') begin'),
    "coh_special_starts_beside_probes_write": (
        "rv64_dcache.sv",
        '&& !go && !pb_push && !own_busy) begin',
        '&& !go && !own_busy) begin'),
    "coh_special_starts_beside_half_written_line": (
        "rv64_dcache.sv",
        '&& !go && !pb_push && !own_busy) begin',
        '&& !go && !pb_push) begin'),
    "coh_prefetched_loads_beside_probe": (
        "rv64_dcache.sv",
        'assign hp_go = hp_req && !pb_go && !pf_hw',
        'assign hp_go = hp_req && !pf_hw'),
    "coh_later_stores_refill_beside_probe": (
        "rv64_dcache.sv",
        '!pf_turn && !pb_turn && !pb_go && st_req && p1_mm',
        '!pf_turn && !pb_turn && st_req && p1_mm'),
    "coh_lost_not_told_probe": (
        "rv64_dcache.sv",
        'lost_valid <= (pb_act && pr_take) || ',
        'lost_valid <= '),
    "coh_lost_not_told_replaced": (
        "rv64_dcache.sv",
        '|| (go && go_v) || (cbo_go',
        '|| (cbo_go'),
    "coh_lost_not_told_cbo": (
        "rv64_dcache.sv",
        ' || (cbo_go && sp_cbo[0]);',
        ';'),
    # ---- the out-of-order core beside another one (COH = 1)
    "ooo_coh_device_write_done_before_its_answer": (
        "rv64_dcache.sv",
        "if (ur_valid || (sp_we && wr_ack)) state <= S_DONE;",
        "if (ur_valid || (sp_we && wr_sent)) state <= S_DONE;"),
    "ooo_coh_load_queue_hears_of_nothing": (
        "rv64_ooo_lsu.sv",
        "if (lost_v && lt_addr[i][12:2] == lost_line[10:0]) lt_lost[i] <= 1'b1;",
        ''),
    "ooo_coh_load_queue_wrong_line": (
        "rv64_ooo_lsu.sv",
        'lt_addr[i][12:2] == lost_line[10:0])',
        "lt_addr[i][12:2] == (lost_line[10:0] ^ 11'd1))"),
    "ooo_coh_load_queue_older_ones_too": (
        "rv64_ooo_lsu.sv",
        '(vl_v && lt_lost[g] && (age > vl_age) &&',
        '(vl_v && lt_lost[g] && (age != vl_age) &&'),
    "ooo_coh_load_queue_any_bytes": (
        "rv64_ooo_lsu.sv",
        "&& (lt_be[g] & vl_be) != 8'b0));",
        '));'),
    "ooo_coh_load_queue_only_same_bytes": (
        "rv64_ooo_lsu.sv",
        "&& (lt_be[g] & vl_be) != 8'b0));",
        '&& lt_be[g] == vl_be));'),
    "ooo_coh_load_queue_any_address": (
        "rv64_ooo_lsu.sv",
        '&& lt_addr[g][8:0] == vl_addr &&',
        '&&'),
    "ooo_coh_load_queue_checks_all": (
        "rv64_ooo_lsu.sv",
        '(vl_v && lt_lost[g] && (age',
        '(vl_v && (age'),
    "ooo_coh_load_queue_lost_never_forgotten": (
        "rv64_ooo_lsu.sv",
        "if (iq_lk_done && m1_rob == RW'(i))                lt_lost[i] <= 1'b0;",
        ''),
    "ooo_coh_load_queue_missed_loads_dont_look": (
        "rv64_ooo_lsu.sv",
        'vl_v    <= iq_lk_done;',
        'vl_v    <= iq_lk_done && lk_hit;'),
    "ooo_coh_load_queue_forwarded_loads_dont_look": (
        "rv64_ooo_lsu.sv",
        'vl_v    <= iq_lk_done;',
        'vl_v    <= iq_lk_done && !covered;'),
    "ooo_coh_fence_doesnt_wait_for_stores": (
        "rv64_ooo_lsu.sv",
        '&& !(COH != 0 && a_rl && !drained);',
        ';'),
    "ooo_coh_fence_waits_only_as_tso": (
        "rv64_ooo_core.sv",
        'q_inst[g][24] && q_inst[g][21] && !q_inst[g][31])',
        'q_inst[g][24] && q_inst[g][21] && q_inst[g][31])'),
    "ooo_coh_fence_wr_only_with_reads_before": (
        "rv64_ooo_core.sv",
        '&& d_fence[g] && q_inst[g][24] &&',
        '&& d_fence[g] && q_inst[g][25] && q_inst[g][24] &&'),
    "ooo_coh_uncached_store_counts_as_write_back": (
        "rv64_ooo_core.sv",
        'm_axi_awvalid && m_axi_awready && dw_burst',
        'm_axi_awvalid && m_axi_awready'),
}


# Tests most likely to catch a bug quickly run first (pytest -x stops at the
# first failure); everything in tests/core and tests/compliance still runs
# for a mutation that survives them. Predictor bugs only cost cycles: their
# mutations start with the predictor's own tests.
_PRIORITY = ["::test_paged[", "::test_random[", "::test_random_paged[", "::test_directed[",
             "::test_random_irq[", "::test_random_paged_irq[", "tests/core/", "riscv_tests_v[",
             "tests/compliance/"]


def ordered_tests() -> list[str]:
    out = subprocess.run([sys.executable, "-m", "pytest", "--collect-only", "-q",
                          "-p", "no:cacheprovider", "tests/core", "tests/compliance",
                          "tests/unit/test_units.py", "tests/unit/test_board.py"],
                         cwd=ROOT, capture_output=True, text=True).stdout
    ids = [ln.strip() for ln in out.splitlines() if "::" in ln]

    def key(t: str) -> tuple[int, int]:
        rank = next((i for i, p in enumerate(_PRIORITY) if p in t), len(_PRIORITY))
        return (rank, ids.index(t))
    # (316 long programs that find nothing the others don't: not here)
    return sorted((t for t in ids if "test_arch_test_fp" not in t), key=key)


TESTS: list[str] = []
_PREDICTOR = ("test_unit[rv64_bpu]", "test_bpu_sizes", "test_predictor_tagged", "test_predictor_checkpoints", "test_timing_predictor")
_FPU = ("test_unit[rv64_fpu]", "test_unit[rv64_fdivsqrt]")
_MEMORY = ("test_random_memory", "test_memory_corner_cases", "test_timing_store", "test_timing_hit",
           "test_cache_")


_OOO = ("test_ooo_groups", "test_ooo_wrong_path", "test_ooo_memory_order", "test_ooo_viol", "test_random_order",
        "test_random_memory", "test_squashed_walk", "test_false_jump",
        "test_interrupt_around", "test_paged[", "test_ooo_many", "test_ooo_corner", "test_random[",
        "test_random_irq", "test_random_paged", "test_directed[", "test_ooo")


def is_ooo(name: str) -> bool:
    return name.startswith("ooo_")     # also bugs in shared files that only this core shows


def tests_for(name: str) -> list[str]:
    if name.startswith("board_"):
        first = {"rv64_axi_halt.sv": "test_halt", "rv64_virtio_regs.sv": "test_virtio", "rv64_axi_split.sv": "window_random",
                 "rv64_board_ctl.sv": "registers"}.get(MUTATIONS[name][0], "registers")
        return sorted((t for t in TESTS if "test_board.py" in t), key=lambda t: (first not in t, "slow" in t))
    if MUTATIONS[name][0].startswith(("rv64_fpu", "rv64_fdivsqrt")):   # nothing else uses these yet
        return [t for t in TESTS if any(p in t for p in _FPU)]
    if name.startswith(("ooo_fp_", "ooo_fdiv_")):
        return sorted((t for t in TESTS if "tests/core/" in t),
                      key=lambda t: 0 if "test_ooo_fp" in t else 1 if "test_fp" in t else 2)
    if name.startswith(("tlb2_", "walk_", "tlb_page", "sfence_")):
        first = ("test_unit[rv64_tlb]", "test_unit[rv64_ptw]", "without_sfence", "test_paged[", "random_paged", "squashed_walk")
        return [t for f in first for t in TESTS if f in t] + [t for t in TESTS if "tests/core/" in t]
    if name.startswith("itlb2_"):
        first = ("test_unit[rv64_itlb2]", "test_itlb_second", "timing_fetch_walk", "test_paged[")
        return [t for f in first for t in TESTS if f in t] + [t for t in TESTS if "tests/core/" in t]
    if name.startswith(("lane1_", "sd2_", "line_", "later_", "sb_two", "sb_second", "pair_")):
        return sorted(TESTS, key=lambda t: not any(p in t for p in ("test_inorder", "test_predictor_checkpoints")))
    if name.startswith("dpf_"):        # (mostly only a matter of cycles)
        first = ("test_unit[rv64_dpf]", "prefetch_doesnt", "loads_in_steps", "prefetch_corner")
        return [t for f in first for t in TESTS if f in t] + [t for t in TESTS if "test_device" in t or "test_random_memory" in t]
    if name == "illegal_cbo_walks_too":
        return sorted((t for t in TESTS if "tests/core/" in t), key=lambda t: "not_allowed" not in t)
    if name.startswith("ooo_coh_"):
        return [t for t in TESTS if "test_coherent" in t]
    if name.startswith("coh_"):
        return [t for t in TESTS if "two_dcaches" in t]
    if name.startswith("hubport_"):
        return [t for t in TESTS if "hub_with_ports" in t]
    if name.startswith("smp_"):
        return [t for t in TESTS if "two_harts" in t or "hart_id" in t]
    if name.startswith("hub_"):   # (the real L2 last: slower)
        return [t for t in TESTS if "test_unit[rv64_hub]" in t or "test_hub_more" in t or "hub_with_l2" in t]
    if name.startswith("plru8_"):      # (only the I$ of the out-of-order core)
        return [t for t in TESTS if "test_icache[8way" in t]
    if name.startswith("l2_"):         # (the core tests run without it, unless L2_KB is set)
        return [t for t in TESTS if "test_l2" in t]
    if name.startswith(("merge_", "copy_")):
        return [t for t in TESTS if "test_l2" in t] + sorted((t for t in TESTS if "test_device" in t), key=lambda t: "alignment" not in t)
    if is_ooo(name):                   # core tests only: a survivor would run all of them
        rank = lambda t: next((i for i, p in enumerate(_OOO) if p in t), len(_OOO))  # noqa: E731
        core = sorted((t for t in TESTS if "tests/core/" in t), key=rank)
        own = {"rv64_ooo_prf.sv": "test_unit[rv64_ooo_prf]", "rv64_ooo_table.sv": "test_ooo_table"}.get(MUTATIONS[name][0])
        return [t for t in TESTS if own and own in t] + core
    if MUTATIONS[name][0] == "rv64_bpu.sv" or name.startswith("bp_"):
        return sorted(TESTS, key=lambda t: not any(p in t for p in _PREDICTOR))
    if name.startswith("fp_") or name in ("rvc_fsd_wrong_offset", "rvc_fldsp_as_cl", "regfile_f0_is_zero"):
        return sorted(TESTS, key=lambda t: 0 if "test_fp_pipe" in t else 1 if "tests/core/test_fp" in t else 2)
    if name.startswith(("uart_", "plic_", "device_", "csr_seip")):
        return sorted(TESTS, key=lambda t: not any(p in t for p in ("test_unit[rv64_uart]", "test_unit[rv64_plic]",
                                                                    "test_uart", "test_plic")))
    if MUTATIONS[name][0] == "rv64_icache.sv" or name.startswith("biu_icache"):
        return sorted(TESTS, key=lambda t: not next((i for i, p in enumerate(("test_icache[", "test_random_fetch", "icache")) if p in t), 9))
    if MUTATIONS[name][0] in ("rv64_dcache.sv", "rv64_dmem.sv", "rv64_biu.sv", "rv64_plru.sv") or name.startswith("late_"):
        return sorted(TESTS, key=lambda t: not any(p in t for p in _MEMORY))
    return TESTS


# Which test caught each mutation last time. Tried first, so a repeat run needs
# one build and one test per mutation instead of a search through the suite.
KILLS_FILE = Path(__file__).with_name("mutation_kills.json")
KILLS: dict[str, str] = json.loads(KILLS_FILE.read_text()) if KILLS_FILE.exists() else {}
FAILED = re.compile(r"^FAILED (.+?)(?: - |$)", re.M)


def report(name: str, killed: bool, detail: str) -> bool:
    print(f"  {'KILLED  ' if killed else 'SURVIVED'} {name:34s} {detail}", flush=True)
    return killed


class Mutant:
    """A copy of rtl/ with one change, in a temporary directory."""

    def __init__(self, name: str, unchanged: bool = False) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix=f"mut_{name}_")
        fname, old, new = MUTATIONS[name]
        rtl = Path(self.tmp.name) / "rtl"
        shutil.copytree(ROOT / "rtl", rtl)
        text = (rtl / fname).read_text()
        assert text.count(old) == 1, f"{name}: pattern not found exactly once in {fname}"
        if not unchanged:
            (rtl / fname).write_text(text.replace(old, new))
        self.env = dict(os.environ, RTL_DIR=str(rtl), BUILD_DIR=str(Path(self.tmp.name) / "build"),
                        CORE="ooo" if is_ooo(name) else "inorder")

    def pytest(self, *args: str) -> tuple[int, list[str], str]:
        """Run tests on it: exit code, failed tests, last line."""
        proc = subprocess.run([sys.executable, "-m", "pytest", "-q", "-x", "-p", "no:cacheprovider", *args],
                              cwd=ROOT, env=self.env, capture_output=True, text=True)
        # A test that can't write its files fails too: that says nothing about the bug
        if proc.returncode and ("No space left on device" in proc.stdout or
                                shutil.disk_usage(self.tmp.name).free < 1 << 30):
            raise RuntimeError("the disk is full (or nearly): results from here on would mean nothing")
        return proc.returncode, FAILED.findall(proc.stdout), (proc.stdout.strip().splitlines() or ["?"])[-1]

    def __enter__(self) -> "Mutant":
        return self

    def __exit__(self, *exc) -> None:
        self.tmp.cleanup()


def run_known(name: str) -> bool:
    """Only the test that caught it before. True if that one still does."""
    with Mutant(name) as m:
        _, failed, _ = m.pytest(KILLS[name])
    return bool(failed) and report(name, True, KILLS[name])


def run_mutation(name: str, workers: int, retry: bool = False) -> bool:
    """The whole suite, most promising tests first, until one fails."""
    with Mutant(name) as m:
        xdist = ["-n", str(workers), "--maxschedchunk=1"] if workers > 1 else []   # (stop soon after a failure)
        code, failed, last = m.pytest(*xdist, *tests_for(name))
        if code == 0:
            return report(name, False, "(no failure)")
        # Simulations are deterministic: a real kill fails again. Anything
        # else was the machine, so run everything once more.
        if failed and m.pytest(failed[0])[0]:
            KILLS[name] = failed[0]
            return report(name, True, failed[0])
    if not retry:
        return run_mutation(name, workers, retry=True)
    return report(name, False, f"(pytest itself failed: {last})")


def broken_tests(names: list[str], workers: int) -> list[str]:
    """Tests that caught one of these bugs, but fail without it too: they caught nothing."""
    bad = []
    for ooo in (False, True):
        mine = [n for n in names if is_ooo(n) == ooo]
        tests = sorted({KILLS[n] for n in mine})
        if tests:
            with Mutant(mine[0], unchanged=True) as m:
                code, failed, last = m.pytest("--maxfail=1000", *(["-n", str(workers)] if workers > 1 else []), *tests)
            if code and not failed:
                raise RuntimeError(f"the tests don't run on the unchanged RTL: {last}")
            bad += [n for n in mine if KILLS[n] in failed]
    return bad


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-k", help="only mutations containing this string")
    ap.add_argument("--files", help="only mutations of these files, e.g. rv64_ooo_iq.sv,rv64_ooo_lsu.sv")
    ap.add_argument("--names", help="only these mutations, separated by commas")
    ap.add_argument("-n", type=int, default=2, help="CPUs to use")
    ap.add_argument("--shard", help="I/N: run every N-th mutation starting at I (0-based)")
    ap.add_argument("--full", action="store_true", help="ignore which test caught each mutation last time")
    args = ap.parse_args()
    names = [n for n in MUTATIONS if (not args.k or args.k in n) and
             (not args.files or MUTATIONS[n][0] in args.files.split(",")) and
             (not args.names or n in args.names.split(","))]
    if args.names and (unknown := set(args.names.split(",")) - set(names)):
        ap.error(f"unknown mutations: {', '.join(sorted(unknown))}")
    if args.shard:
        i, n = (int(x) for x in args.shard.split("/"))
        names = names[i::n]
    # Validate every pattern up front so a stale one fails fast
    stale = [n for n in names
             if (ROOT / "rtl" / MUTATIONS[n][0]).read_text().count(MUTATIONS[n][1]) != 1]
    if stale:
        print("stale mutation patterns:", ", ".join(stale))
        return 2
    TESTS[:] = ordered_tests()
    known = [] if args.full else [n for n in names if KILLS.get(n) in TESTS]
    print(f"{len(names)} mutations. {len(known)} with a known test, {args.n} at a time; "
          f"the others and any that slip through get the whole suite.", flush=True)
    with ThreadPoolExecutor(max_workers=args.n) as pool:
        caught = {n for n, ok in zip(known, pool.map(run_known, known)) if ok}
    survived = []
    for name in names:
        if name not in caught and not run_mutation(name, args.n):
            survived.append(name)
    if false := broken_tests([n for n in names if n not in survived], args.n):
        print("\nNOT caught: the test fails without the bug too:", ", ".join(false))
        survived += false
        for name in false:
            del KILLS[name]
    if not args.shard:                         # (shards may run at the same time)
        KILLS_FILE.write_text(json.dumps({n: KILLS[n] for n in MUTATIONS if n in KILLS}, indent=1) + "\n")
    print(f"\n{len(names) - len(survived)}/{len(names)} mutations killed" +
          (f"; survived: {', '.join(survived)}" if survived else ""))
    return 1 if survived else 0


if __name__ == "__main__":
    sys.exit(main())
