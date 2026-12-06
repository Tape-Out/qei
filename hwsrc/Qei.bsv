package Qei;

import RegIf::*;
import QeiRegs::*;

function Reg#(t) roReg(t init) = interface Reg;
  method t _read = init;
  method Action _write(t _) = noAction;
endinterface;

typedef struct {
  Bool index;
  Bool velocity;
  Bool filter;
} QeiCfg;

interface QeiPins;
  (* always_ready, always_enabled, prefix = "" *)
  method Action pins_in((* port = "a_i" *) Bit#(1) a,
                        (* port = "b_i" *) Bit#(1) b,
                        (* port = "z_i" *) Bit#(1) z);
endinterface

interface QeiIfc#(numeric type aw, numeric type dw, numeric type width);
  interface RegIf#(aw, dw) regs;
  interface QeiPins        pins;
  (* always_ready *) method Bool irq;
endinterface

module mkQei#(QeiCfg cfg)(QeiIfc#(aw, dw, width))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_a, 8, aw),
              Add#(_b, width, dw), Add#(_c, 32, dw), Add#(_d, 16, dw),
              Add#(_e, 4, dw), Add#(_f, 2, dw), Add#(_g, 1, dw));

  QeiRegsIfc#(aw, dw, width) r <- mkQeiRegs(QeiRegsCfg {
      index: cfg.index, velocity: cfg.velocity, filter: cfg.filter });

  Wire#(Bit#(3)) pinW <- mkBypassWire;
  Reg#(Bit#(3))  abz1 <- mkReg(0);
  Reg#(Bit#(3))  abz2 <- mkReg(0);

  Reg#(Bit#(width)) pos    <- mkReg(0);
  Reg#(Bit#(1))     dir    <- mkReg(0);
  Reg#(Bit#(16))    errCnt <- mkReg(0);
  Reg#(Bit#(1))     prevA  <- mkReg(0);
  Reg#(Bit#(1))     prevB  <- mkReg(0);
  Reg#(Bit#(1))     prevZ  <- mkReg(0);

  Reg#(Bit#(width)) idxPos = roReg(0);
  if (cfg.index) idxPos <- mkReg(0);

  Reg#(Bit#(32)) velTimer = roReg(0);
  Reg#(Int#(32)) velAcc   = roReg(0);
  Reg#(Bit#(32)) velLat   = roReg(0);
  if (cfg.velocity) begin
    velTimer <- mkReg(0);
    velAcc   <- mkReg(0);
    velLat   <- mkReg(0);
  end

  Reg#(Bit#(1)) filtA = roReg(0);
  Reg#(Bit#(1)) filtB = roReg(0);
  Reg#(Bit#(1)) filtZ = roReg(0);
  Reg#(Bit#(4)) cntA  = roReg(0);
  Reg#(Bit#(4)) cntB  = roReg(0);
  Reg#(Bit#(4)) cntZ  = roReg(0);
  if (cfg.filter) begin
    filtA <- mkReg(0);
    filtB <- mkReg(0);
    filtZ <- mkReg(0);
    cntA  <- mkReg(0);
    cntB  <- mkReg(0);
    cntZ  <- mkReg(0);
  end

  Reg#(Maybe#(Bit#(width))) loadPend[2] <- mkCReg(2, tagged Invalid);
  Wire#(Maybe#(Bit#(width))) loadW <- mkDWire(tagged Invalid);

  Reg#(Bool)  swIrq   <- mkReg(False);
  Wire#(Bool) irqSetW <- mkDWire(False);
  Wire#(Bool) irqClrW <- mkDWire(False);

  rule track_sw_irq;
    if (irqClrW) swIrq <= False;
    else if (irqSetW) swIrq <= True;
  endrule

  rule mark_load;
    if (loadW matches tagged Valid .lv) loadPend[1] <= tagged Valid lv;
  endrule

  rule engine;
    abz1 <= pinW;
    abz2 <= abz1;

    Bit#(1) rawA = abz2[2];
    Bit#(1) rawB = abz2[1];
    Bit#(1) rawZ = abz2[0];

    Bit#(1) curA = rawA;
    Bit#(1) curB = rawB;
    Bit#(1) curZ = rawZ;

    if (cfg.filter) begin
      if (rawA == filtA) cntA <= 0;
      else if (cntA >= r.filt_cfg_cycles) begin filtA <= rawA; cntA <= 0; curA = rawA; end
      else cntA <= cntA + 1;

      if (rawB == filtB) cntB <= 0;
      else if (cntB >= r.filt_cfg_cycles) begin filtB <= rawB; cntB <= 0; curB = rawB; end
      else cntB <= cntB + 1;

      if (rawZ == filtZ) cntZ <= 0;
      else if (cntZ >= r.filt_cfg_cycles) begin filtZ <= rawZ; cntZ <= 0; curZ = rawZ; end
      else cntZ <= cntZ + 1;

      curA = filtA;
      curB = filtB;
      curZ = filtZ;
    end

    Bit#(1) aIn = (r.ctrl_swap == 1) ? curB : curA;
    Bit#(1) bIn = (r.ctrl_swap == 1) ? curA : curB;
    prevA <= aIn;
    prevB <= bIn;
    prevZ <= curZ;

    Bit#(width) nextPos = pos;
    Int#(32)    nextVel = velAcc;

    if (r.ctrl_en == 1) begin
      Bit#(4) tr = { prevA, prevB, aIn, bIn };
      Bool fwd = (tr == 4'b0001 || tr == 4'b0111 || tr == 4'b1110 || tr == 4'b1000);
      Bool rev = (tr == 4'b0010 || tr == 4'b1011 || tr == 4'b1101 || tr == 4'b0100);
      Bool ill = (tr == 4'b0011 || tr == 4'b1100 || tr == 4'b0110 || tr == 4'b1001);
      Bool ok  = (r.ctrl_mode == 0)
              || (r.ctrl_mode == 1 && aIn != prevA)
              || (r.ctrl_mode == 2 && aIn == 1 && prevA == 0);

      if (fwd && ok) begin
        nextPos = (r.pos_max != 0 && pos >= r.pos_max) ? 0 : (pos + 1);
        dir     <= 0;
        nextVel = velAcc + 1;
      end else if (rev && ok) begin
        nextPos = (pos == 0) ? ((r.pos_max != 0) ? r.pos_max : '1) : (pos - 1);
        dir     <= 1;
        nextVel = velAcc - 1;
      end else if (ill) begin
        r.status_err_set(1);
        if (errCnt != '1) errCnt <= errCnt + 1;
      end

      if (cfg.index && curZ == 1 && prevZ == 0) begin
        idxPos <= nextPos;
        r.status_idx_set(1);
        if (r.ctrl_z_rst == 1) nextPos = 0;
      end

      if (cfg.velocity) begin
        if (velTimer >= r.vel_period) begin
          velLat   <= pack(nextVel);
          velAcc   <= 0;
          velTimer <= 0;
          r.status_vel_rdy_set(1);
        end else begin
          velAcc   <= nextVel;
          velTimer <= velTimer + 1;
        end
      end
    end

    if (loadPend[0] matches tagged Valid .lv) begin
      nextPos = lv;
      loadPend[0] <= tagged Invalid;
    end
    pos <= nextPos;
  endrule

  rule show;
    r.pos_in(pos);
    r.status_dir_in(dir);
    r.err_cnt_in(errCnt);
    if (cfg.index)    r.idx_pos_in(idxPos);
    if (cfg.velocity) r.vel_cnt_in(velLat);
  endrule

  Bit#(8) w8 = fromInteger(valueOf(width));
  rule drive_id;
    r.arch_id_in(32'h0600_000D);
    r.cap_in({ w8, 21'h0, pack(cfg.filter), pack(cfg.velocity), pack(cfg.index) });
    r.version_in(32'h0001_0000);
  endrule

  interface RegIf regs;
    method ActionValue#(RegRsp#(dw)) access(RegReq#(aw, dw) req);
      if (req.write && req.wstrb[0] == 1) begin
        Bit#(8) a = truncate(req.addr);
        if (a == 8'h0C) loadW <= tagged Valid truncate(req.wdata);
        if (a == 8'h28 && req.wdata[0] == 1) irqSetW <= True;
        if (a == 8'h2C && req.wdata[0] == 1) irqClrW <= True;
      end
      let rsp <- r.regs.access(req);
      return rsp;
    endmethod
  endinterface
  interface QeiPins pins;
    method Action pins_in(Bit#(1) a, Bit#(1) b, Bit#(1) z);
      pinW <= { a, b, z };
    endmethod
  endinterface
  method Bool irq = r.ctrl_ien == 1 && (
      swIrq || r.status_err == 1
      || (cfg.index && r.status_idx == 1)
      || (cfg.velocity && r.status_vel_rdy == 1));
endmodule

endpackage
