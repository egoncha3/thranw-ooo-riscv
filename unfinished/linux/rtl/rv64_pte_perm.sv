// rv64_pte_perm.sv - Sv39 leaf permission check (combinational)
//
// ok = the access may use a leaf with these PTE bits. Svade: A = 0, or
// D = 0 on a write, fails (software sets them on the page fault). priv is
// the effective privilege of the access (MPRV applied for data).
// (A module rather than a package function: Icarus mis-schedules function
// calls in continuous assigns and in always_comb blocks.)

module rv64_pte_perm
  import rv64_pkg::*;
(
  input  logic [1:0] acc,        // ACC_X / ACC_R / ACC_W
  input  logic [1:0] priv,
  input  logic       sum,
  input  logic       mxr,
  input  logic       r, w, x, u, a, d,
  output logic       ok
);
  logic type_ok, priv_ok;
  assign type_ok = (acc == ACC_X) ? x :
                   (acc == ACC_R) ? (r || (mxr && x)) : (w && d);
  assign priv_ok = u ? !(priv == PRV_S && (acc == ACC_X || !sum)) : (priv != PRV_U);
  assign ok      = type_ok && priv_ok && a;
endmodule
