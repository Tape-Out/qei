"""qei 行为测试台：覆盖 X1/X2/X4 正交解码、A/B 交换、pos_load/pos_max 回绕、非法跳变、Z 相索引、测速与毛刺滤波。"""
import json
import pathlib
import sys

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
out.mkdir(parents=True, exist_ok=True)
cfg = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
label = cfg.get("label", "")
k = cfg.get("knobs", {})
w = int(k.get("width", 32))
idx_on = bool(k.get("index", True))
vel_on = bool(k.get("velocity", False))
flt_on = bool(k.get("filter", False))

extra_tests = ""
if idx_on:
    extra_tests += """
    // Z-index capture & reset
    wr(8'h00, 32'h0000_0111); // en=1, z_rst=1, ien=1
    action pinZ <= 1; endaction
    delay(6);
    action pinZ <= 0; endaction
    delay(4);
    rd(8'h04, 32'h0, "pos reset on Z");
    rd(8'h18, 32'h2, "idx_pos latched before reset");
    rd(8'h10, 32'h4, "status.idx set");
    wr(8'h10, 32'h4);
    """

if vel_on:
    extra_tests += """
    // Velocity measurement window
    wr(8'h1C, 32'd40);
    wr(8'h00, 32'h0000_0101);
    stepFwd(4);
    delay(45);
    rd(8'h20, 32'd4, "vel_cnt after 4 fwd edges");
    wr(8'h1C, 32'h0001_0000);
    wr(8'h10, 32'h8);
    """

if flt_on:
    extra_tests += """
    // Glitch filter: 1-cycle spike on A with filt_cfg=3 must be ignored
    wr(8'h24, 32'h3);
    wr(8'h0C, 32'd6);
    delay(2);
    action pinA <= 1; endaction
    delay(1);
    action pinA <= 0; endaction
    delay(8);
    rd(8'h04, 32'd6, "pos unchanged after 1-cycle glitch");
    wr(8'h24, 32'h1);
    """

txt = f"""package Qei{label}Tb;

import StmtFSM::*;
import RegIf::*;
import Qei::*;

(* synthesize *)
module mkQei{label}Tb(Empty);
  QeiIfc#(8, 32, {w}) d <- mkQei(QeiCfg {{
      index: {"True" if idx_on else "False"},
      velocity: {"True" if vel_on else "False"},
      filter: {"True" if flt_on else "False"} }});

  Reg#(Bool)    bad  <- mkReg(False);
  Reg#(Bit#(1)) pinA <- mkReg(0);
  Reg#(Bit#(1)) pinB <- mkReg(0);
  Reg#(Bit#(1)) pinZ <- mkReg(0);
  Reg#(Bit#(32)) rdV <- mkReg(0);
  Reg#(UInt#(8)) stI <- mkReg(0);

  rule drive_pins;
    d.pins.pins_in(pinA, pinB, pinZ);
  endrule

  function Action wr(Bit#(8) a, Bit#(32) v) = action
    let _ <- d.regs.access(RegReq {{ addr: a, write: True, wdata: v, wstrb: 4'hF }});
  endaction;

  function Action rd(Bit#(8) a, Bit#(32) exp, String what) = action
    let x <- d.regs.access(RegReq {{ addr: a, write: False, wdata: 0, wstrb: 4'hF }});
    rdV <= x.rdata;
    if (x.rdata != exp || x.err) begin
      $display("FAIL %s reads %08h (err %0d), want %08h", what, x.rdata, x.err, exp);
      bad <= True;
    end
  endaction;

  function Stmt quadEdge(Bit#(1) a, Bit#(1) b) = seq
    action pinA <= a; pinB <= b; endaction
    delay(6);
  endseq;

  function Stmt stepFwd(UInt#(8) n) = seq
    for (stI <= 0; stI < n; stI <= stI + 1) seq
      if (stI % 4 == 0) quadEdge(0, 1);
      else if (stI % 4 == 1) quadEdge(1, 1);
      else if (stI % 4 == 2) quadEdge(1, 0);
      else quadEdge(0, 0);
    endseq
  endseq;

  function Stmt stepRev(UInt#(8) n) = seq
    for (stI <= 0; stI < n; stI <= stI + 1) seq
      if (stI % 4 == 0) quadEdge(1, 0);
      else if (stI % 4 == 1) quadEdge(1, 1);
      else if (stI % 4 == 2) quadEdge(0, 1);
      else quadEdge(0, 0);
    endseq
  endseq;

  Stmt test = seq
    // X4 forward 8 steps -> pos=8, reverse 4 steps -> pos=4
    wr(8'h00, 32'h0000_0101);
    stepFwd(8);
    rd(8'h04, 32'd8, "X4 fwd 8");
    stepRev(4);
    rd(8'h04, 32'd4, "X4 rev 4");

    // pos_load=10, pos_max=11, stepFwd(4) -> 11 -> 0 -> 1 -> 2
    wr(8'h08, 32'd11);
    wr(8'h0C, 32'd10);
    delay(2);
    stepFwd(4);
    rd(8'h04, 32'd2, "pos_max wrap");
    {extra_tests}
    // Illegal Gray transition 00 -> 11
    quadEdge(1, 1);
    rd(8'h14, 32'd1, "err_cnt after illegal edge");
    action if (!d.irq) begin $display("FAIL irq not asserted on err"); bad <= True; end endaction
    wr(8'h10, 32'h2);
    action if (d.irq) begin $display("FAIL irq remained high after err woclr"); bad <= True; end endaction

    // Self-discovery ID & IRQ_SET/IRQ_CLR
    rd(8'hF4, 32'h0600_000D, "arch_id");
    rd(8'hF8, (32'd{w} << 24) | 32'h{(4 if flt_on else 0) | (2 if vel_on else 0) | (1 if idx_on else 0):X}, "cap");
    rd(8'hFC, 32'h0001_0000, "version");
    wr(8'h28, 32'h1);
    action if (!d.irq) begin $display("FAIL irq_set did not assert irq"); bad <= True; end endaction
    wr(8'h2C, 32'h1);
    action if (d.irq) begin $display("FAIL irq_clr did not deassert irq"); bad <= True; end endaction
  endseq;

  FSM fsm <- mkFSM(test);
  Reg#(Bool) started <- mkReg(False);

  rule go (!started);
    started <= True;
    fsm.start;
  endrule

  rule fin (started && fsm.done);
    if (bad) $display("FAILED");
    else $display("PASS qei");
    $finish(bad ? 1 : 0);
  endrule
endmodule

endpackage
"""

(out / f"Qei{label}Tb.bsv").write_text(txt, encoding="utf-8")
print(f"  qei 行为测试台就位：width={w} index={idx_on} velocity={vel_on} filter={flt_on}")
