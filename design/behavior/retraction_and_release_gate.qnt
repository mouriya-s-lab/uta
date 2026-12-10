// 标题：观察撤回、并发修订与放行门控
// 担心：并发修订与滞后审批交错时，审批员基于旧版本作出的批准可能错误放行被修订后的新意图（REQ-1）；
// 观察侧可撤回修正（retractObs）、断线开新代（openEpoch）或保留期裁剪（compactObs）可能使已批准单据在放行时依据失效却仍被放行，
// 或被裁剪误删已钉住的依据（REQ-1）；上游瞬断（<Unavailable>）可能误把未过期单据永久关闭（REQ-2）。
// 盒子：上游接入 upstream、意图提交方 proposer、审批员 approver、中枢放行门 hub、日志裁剪器 compactor，
// 契约盒子 uta_hub_integrationRegistry、uta_observationStore、uta_hub_approvalGate、uta_hub_writeBoundary；
// 审批与放行是一串顺接的步骤（proposeTicket → submitForApproval → ruleOnTicket → checkReleaseCap → pinTicketBasis → admitWriteAttempt → finalizeRelease → releaseBasisPin），
// 每一步从输入线取值、调用端口、把凭据放到下一步的输入线上。每个 var 是一条带延迟的线；先后只来自线上的值，不记阶段枚举。
module retraction_and_release_gate {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import uta_hub_integrationRegistry as Reg from "../.gen/contract"
  import uta_observationStore as Obs from "../.gen/contract"
  import uta_hub_approvalGate as Gate from "../.gen/contract"
  import uta_hub_writeBoundary as Wb from "../.gen/contract"

  pure val SRC: Reg::SourceId = "s1"
  pure val CAP: Reg::CapKey = "write"
  pure val STREAM: Reg::StreamKey = "st1"
  pure val LANE: Wb::LaneKey = "l1"

  pure val POS_IDS: Set[Obs::PosId] = Set("p1", "p2", "p3", "p4", "p5")
  pure val TICKET_IDS: Set[Gate::TicketId] = Set("t1", "t2")
  pure val PIN_IDS: Set[Obs::PinId] = Set("pin1", "pin2", "pin3")
  pure val ATTEMPT_IDS: Set[Wb::AttemptId] = Set("a1", "a2", "a3")

  // 契约盒子反馈线
  var reg: Reg::Registry // 上游接入与能力注册表
  var obs: Obs::Journal // 可撤回观察日志
  var gate: Gate::Tickets // 审批与放行门单据状态
  var wb: Wb::Boundary // 外部写边界

  // 在途与顺接传递线（无阶段枚举，先后只来自线上有没有值）
  var inflightApprovals: Set[(Gate::TicketId, int)] // 在途审批请求（单据与预期版本）
  var deferredByDisconnect: Set[Gate::TicketId] // 因上游瞬断暂挂待重连的单据
  var toCloseUnsupported: Set[Gate::TicketId] // 在线判定不支持待关闭的单据
  var toPin: Set[Gate::TicketId] // 能力核验通过待钉住依据的单据
  var toAdmit: Set[(Gate::TicketId, Obs::PinId)] // 已钉住依据待准入外部写的单据
  var toRecordRelease: Set[(Gate::TicketId, Obs::PinId, Wb::AttemptId)] // 已准入写边界待记放行的单据
  var toUnpin: Set[(Gate::TicketId, Obs::PinId)] // 尝试结束待解除钉住的凭据
  var lastCall: Call

  pure def mapWithout(m: str -> a, k: str): str -> a =
    m.keys().exclude(Set(k)).mapBy(j => m.get(j))

  pure def evalCap(r: Reg::Registry, src: Reg::SourceId, cap: Reg::CapKey): Reg::CapVerdict =
    if (not(src.in(r.live.keys()))) Reg::CapVerdict_Unavailable
    else if (cap.in(r.live.get(src).keys())) r.live.get(src).get(cap)
    else Reg::CapVerdict_Unknown

  pure def laneClear(s: Wb::Boundary, ln: Wb::LaneKey): bool =
    s.laneOf.keys().forall(x =>
      s.laneOf.get(x) == ln implies (x.in(s.outcomes.keys()) or x.in(s.abandoned))
    )

  def streamStarted: bool =
    obs.streamOf.keys().exists(k => obs.streamOf.get(k) == STREAM)

  def pinnedPos: Set[Obs::PosId] =
    obs.pins.keys().fold(Set(), (acc, pid) => acc.union(obs.pins.get(pid)))

  def basisValid(t: Gate::TicketId): bool =
    t.in(gate.basisOf.keys()) and gate.basisOf.get(t).subseteq(obs.activePos)

  def inAdmitOrRelease(t: Gate::TicketId): bool =
    toAdmit.exists(p => p._1 == t) or
    toRecordRelease.exists(p => p._1 == t)

  def inRecordRelease(t: Gate::TicketId): bool =
    toRecordRelease.exists(p => p._1 == t)

  // ---------- 契约盒子的反馈线按 VDM post 前进 ----------
  pure def regAfter(s: Reg::Registry, call: Call): Reg::Registry = match call {
    | uta_hub_integrationRegistry(op) => match op {
        | openSession(a) => {
            ...s,
            live: s.live.put(a.src, a.caps),
            latest: s.latest.put(a.src, a.caps),
          }
        | closeSession(a) => { ...s, live: mapWithout(s.live, a.src) }
        | installMapping(a) => { ...s, mappings: s.mappings.put(a.src, a.mid) }
        | queryCapability(_) => s
      }
    | _ => s
  }

  pure def obsAfter(s: Obs::Journal, call: Call): Obs::Journal = match call {
    | uta_observationStore(op) => match op {
        | openEpoch(a) => {
            ...s,
            streamOf: s.streamOf.put(a.gapPos, a.sk),
            activePos: s.activePos.filter(p => s.streamOf.get(p) != a.sk),
          }
        | appendObs(a) => {
            ...s,
            streamOf: s.streamOf.put(a.pos, a.sk),
            activePos: s.activePos.union(Set(a.pos)),
          }
        | retractObs(a) => {
            ...s,
            streamOf: s.streamOf.put(a.newPos, s.streamOf.get(a.oldPos)),
            activePos: s.activePos.exclude(Set(a.oldPos)),
            retracted: s.retracted.union(Set(a.oldPos)),
          }
        | pinBasis(a) => { ...s, pins: s.pins.put(a.pid, a.basis) }
        | unpinBasis(a) => { ...s, pins: mapWithout(s.pins, a.pid) }
        | compactObs(a) => {
            ...s,
            compacted: s.compacted.union(a.targets),
            activePos: s.activePos.exclude(a.targets),
          }
      }
    | _ => s
  }

  pure def gateAfter(s: Gate::Tickets, call: Call): Gate::Tickets = match call {
    | uta_hub_approvalGate(op) => match op {
        | draftTicket(a) => {
            ...s,
            latestVer: s.latestVer.put(a.t, 1),
            basisOf: s.basisOf.put(a.t, a.basis),
          }
        | reviseTicket(a) => {
            ...s,
            latestVer: s.latestVer.put(a.t, s.latestVer.get(a.t) + 1),
            basisOf: s.basisOf.put(a.t, a.newBasis),
            submittedVer: mapWithout(s.submittedVer, a.t),
          }
        | submitTicket(a) => {
            ...s,
            submittedVer: s.submittedVer.put(a.t, s.latestVer.get(a.t)),
          }
        | decideTicket(a) => match a.result {
            | DecideVerdict_Recorded => match a.rl {
                | Ruling_Approved => {
                    ...s,
                    submittedVer: mapWithout(s.submittedVer, a.t),
                    approvedVer: s.approvedVer.put(a.t, a.expectVer),
                  }
                | Ruling_Rejected => {
                    ...s,
                    submittedVer: mapWithout(s.submittedVer, a.t),
                    closedReason: s.closedReason.put(a.t, Gate::CloseReason_DecisionRejected),
                  }
              }
            | DecideVerdict_VersionConflict => s
          }
        | recordRelease(a) => {
            ...s,
            releasedAttempt: s.releasedAttempt.put(a.t, a.att),
            closedReason: s.closedReason.put(a.t, Gate::CloseReason_Released),
          }
        | closeTicket(a) => {
            ...s,
            closedReason: s.closedReason.put(a.t, a.reason),
            submittedVer: mapWithout(s.submittedVer, a.t),
          }
      }
    | _ => s
  }

  pure def wbAfter(s: Wb::Boundary, call: Call): Wb::Boundary = match call {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) => match a.result {
            | AdmitVerdict_Admitted => {
                ...s,
                laneOf: s.laneOf.put(a.a, a.ln),
                roleOf: s.roleOf.put(a.a, Wb::AdmitRole_Normal),
              }
            | AdmitVerdict_LaneBlocked => s
          }
        | admitCancelHead(a) => match a.result {
            | AdmitVerdict_Admitted => {
                ...s,
                laneOf: s.laneOf.put(a.a, s.laneOf.get(a.target)),
                roleOf: s.roleOf.put(a.a, Wb::AdmitRole_CancelHead),
                cancelTarget: s.cancelTarget.put(a.a, a.target),
              }
            | AdmitVerdict_LaneBlocked => s
          }
        | recordBarrier(a) => { ...s, barriers: s.barriers.union(Set(a.a)) }
        | expireUnbarriered(a) => { ...s, outcomes: s.outcomes.put(a.a, Wb::WriteOutcome_NotSent) }
        | settleOutcome(a) => { ...s, outcomes: s.outcomes.put(a.a, a.out) }
        | abandonWaiting(a) => { ...s, abandoned: s.abandoned.union(Set(a.a)) }
      }
    | _ => s
  }

  action commit(call: Call): bool = all {
    lastCall' = call,
    reg' = regAfter(reg, call),
    obs' = obsAfter(obs, call),
    gate' = gateAfter(gate, call),
    wb' = wbAfter(wb, call),
  }

  action hubWiresUnchanged = all {
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin,
  }

  action init = all {
    reg' = Reg::initial,
    obs' = Obs::initial,
    gate' = Gate::initial,
    wb' = Wb::initial,
    inflightApprovals' = Set(),
    deferredByDisconnect' = Set(),
    toCloseUnsupported' = Set(),
    toPin' = Set(),
    toAdmit' = Set(),
    toRecordRelease' = Set(),
    toUnpin' = Set(),
    lastCall' = NoCall,
  }

  // ---------- 上游接入与观察流 ----------
  // 建立上游会话：REQ-2：上游离线时建立或重连会话，上报在线写能力（Available、Unsupported 或未声明即 Unknown）。
  action openUpstreamSession(caps: Reg::CapKey -> Reg::CapVerdict): bool = all {
    not(SRC.in(reg.live.keys())),
    caps.keys().forall(k => caps.get(k) != Reg::CapVerdict_Unavailable),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::openSession({ src: SRC, caps: caps }))),
  }

  // 上游会话瞬断：REQ-2：关闭在线会话，live 移除该上游而保留 latest 投影。
  action closeUpstreamSession: bool = all {
    SRC.in(reg.live.keys()),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::closeSession({ src: SRC }))),
  }

  // 开启观察流新代：REQ-1：写入代际缺口位置并使该流旧活跃观察全部退出 activePos。
  action startObsEpoch(gapPos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    not(gapPos.in(obs.streamOf.keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_observationStore(Obs::openEpoch({ sk: STREAM, gapPos: gapPos }))),
  }

  // 追加观察事件：在线观察流追加新的活跃观察位置。
  action appendObservation(pos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    streamStarted,
    not(pos.in(obs.streamOf.keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_observationStore(Obs::appendObs({ sk: STREAM, pos: pos }))),
  }

  // 撤回观察事件：REQ-1：对活跃观察执行可撤回修正，使旧位置退出 activePos 并记入 retracted。
  action retractObservation(oldPos: Obs::PosId, newPos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    oldPos.in(obs.activePos),
    not(newPos.in(obs.streamOf.keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_observationStore(Obs::retractObs({ oldPos: oldPos, newPos: newPos }))),
  }

  // ---------- 意图起草、修订与送审 ----------
  // 起草写意图单据：REQ-1：基于当前活跃观察位置起草第 1 版单据。
  action proposeTicket(t: Gate::TicketId, p: Obs::PosId): bool = all {
    not(t.in(gate.latestVer.keys())),
    p.in(obs.activePos),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::draftTicket({ t: t, basis: Set(p) }))),
  }

  // 并发修订单据：REQ-1：在获批与关闭前递增版本并替换依据，撤销旧版送审状态。
  action reviseDraft(t: Gate::TicketId, p: Obs::PosId): bool = all {
    t.in(gate.latestVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(t.in(gate.approvedVer.keys())),
    gate.latestVer.get(t) < 3,
    p.in(obs.activePos),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::reviseTicket({ t: t, newBasis: Set(p) }))),
  }

  // 送审当前版本：REQ-1：登记当前最新版本为送审版本，并将 (t, expectVer) 放入在途审批线。
  action submitForApproval(t: Gate::TicketId): bool = all {
    t.in(gate.latestVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(t.in(gate.submittedVer.keys())),
    not(t.in(gate.approvedVer.keys())),
    val ver = gate.latestVer.get(t)
    all {
      inflightApprovals' = inflightApprovals.union(Set((t, ver))),
      hubWiresUnchanged,
      commit(uta_hub_approvalGate(Gate::submitTicket({ t: t }))),
    }
  }

  // ---------- 异步审批裁决 ----------
  // 滞后审批裁决：REQ-1：从在途审批线取下 (t, expectVer) 并裁决，版本失配时返回 <VersionConflict>。
  action ruleOnTicket(t: Gate::TicketId, expectVer: int, rl: Gate::Ruling): bool = all {
    (t, expectVer).in(inflightApprovals),
    t.in(gate.latestVer.keys()),
    not(t.in(gate.closedReason.keys())),
    val matched =
      t.in(gate.submittedVer.keys()) and
      gate.submittedVer.get(t) == expectVer and
      not(t.in(gate.approvedVer.keys()))
    val res = if (matched) Gate::DecideVerdict_Recorded else Gate::DecideVerdict_VersionConflict
    all {
      inflightApprovals' = inflightApprovals.exclude(Set((t, expectVer))),
      hubWiresUnchanged,
      commit(uta_hub_approvalGate(Gate::decideTicket({ t: t, expectVer: expectVer, rl: rl, result: res }))),
    }
  }

  // ---------- 中枢放行核对与钉住 ----------
  // 核查上游在线能力：REQ-2：依据有效时查询能力；Available 入待钉住线，Unsupported 入待关单线，Unavailable 暂挂待重连，Unknown 保持挂起。
  action checkReleaseCap(t: Gate::TicketId): bool = all {
    t.in(gate.approvedVer.keys()),
    not(t.in(gate.closedReason.keys())),
    basisValid(t),
    not(inAdmitOrRelease(t)),
    val res = evalCap(reg, SRC, CAP)
    all {
      t.in(toPin) implies res != Reg::CapVerdict_Available,
      t.in(deferredByDisconnect) implies SRC.in(reg.live.keys()),
      t.in(toCloseUnsupported) implies res != Reg::CapVerdict_Unsupported,
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = if (res == Reg::CapVerdict_Unavailable and SRC.in(reg.latest.keys()))
                                deferredByDisconnect.union(Set(t))
                              else deferredByDisconnect,
      toCloseUnsupported' = if (res == Reg::CapVerdict_Unsupported) toCloseUnsupported.union(Set(t))
                            else toCloseUnsupported.exclude(Set(t)),
      toPin' = if (res == Reg::CapVerdict_Available) toPin.union(Set(t)) else toPin.exclude(Set(t)),
      toAdmit' = toAdmit,
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin,
      commit(uta_hub_integrationRegistry(Reg::queryCapability({ src: SRC, cap: CAP, result: res }))),
    }
  }

  // 钉住放行依据：REQ-1、REQ-2：确认依据在 activePos 且在线能力为 Available 后调用 pinBasis 保护其不被裁剪。
  action pinTicketBasis(t: Gate::TicketId, pid: Obs::PinId): bool = all {
    t.in(toPin),
    not(t.in(gate.closedReason.keys())),
    basisValid(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    not(pid.in(obs.pins.keys())),
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin.exclude(Set(t)),
    toAdmit' = toAdmit.union(Set((t, pid))),
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin,
    commit(uta_observationStore(Obs::pinBasis({ pid: pid, basis: gate.basisOf.get(t) }))),
  }

  // 外部写边界准入：REQ-1、REQ-2：确认依据有效且能力在线可用后调用 admitNormal；若车道拥堵则释放钉住并保持单据待放行。
  action admitWriteAttempt(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId): bool = all {
    (t, pid).in(toAdmit),
    not(t.in(gate.closedReason.keys())),
    basisValid(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    not(a.in(wb.laneOf.keys())),
    val res = if (laneClear(wb, LANE)) Wb::AdmitVerdict_Admitted else Wb::AdmitVerdict_LaneBlocked
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect,
      toCloseUnsupported' = toCloseUnsupported,
      toPin' = toPin,
      toAdmit' = toAdmit.exclude(Set((t, pid))),
      toRecordRelease' = if (res == Wb::AdmitVerdict_Admitted) toRecordRelease.union(Set((t, pid, a))) else toRecordRelease,
      toUnpin' = if (res == Wb::AdmitVerdict_LaneBlocked) toUnpin.union(Set((t, pid))) else toUnpin,
      commit(uta_hub_writeBoundary(Wb::admitNormal({ a: a, ln: LANE, result: res }))),
    }
  }

  // 记录放行结果：REQ-1、REQ-2：确认依据仍有效且在线能力为 Available 后记录放行，并将钉住凭据转入待解除线。
  action finalizeRelease(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId): bool = all {
    (t, pid, a).in(toRecordRelease),
    not(t.in(gate.closedReason.keys())),
    basisValid(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease.exclude(Set((t, pid, a))),
    toUnpin' = toUnpin.union(Set((t, pid))),
    commit(uta_hub_approvalGate(Gate::recordRelease({ t: t, att: a }))),
  }

  // 依据或能力失效中止未发出写尝试：REQ-1、REQ-2：准入后、记录放行前若依据失效或上游声明不支持，中止未越障尝试为 <NotSent> 并转入解钉。
  action abortReleaseBasisLost(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId): bool = all {
    (t, pid, a).in(toRecordRelease),
    not(basisValid(t)) or evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease.exclude(Set((t, pid, a))),
    toUnpin' = toUnpin.union(Set((t, pid))),
    commit(uta_hub_writeBoundary(Wb::expireUnbarriered({ a: a }))),
  }

  // 依据失效关闭单据：REQ-1：已批准单据依据被撤回、换代或裁剪时以 <BasisLost> 关闭单据。
  action closeBasisLost(t: Gate::TicketId): bool = all {
    t.in(gate.approvedVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(basisValid(t)),
    not(inRecordRelease(t)),
    val droppedPins = toAdmit.filter(p => p._1 == t)
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.exclude(droppedPins),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin.union(droppedPins),
      commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_BasisLost }))),
    }
  }

  // 在线能力不支持关闭单据：REQ-2：仅当上游在线且明确声明 <Unsupported> 时关闭单据。
  action closeUnsupported(t: Gate::TicketId): bool = all {
    t.in(toCloseUnsupported),
    not(t.in(gate.closedReason.keys())),
    SRC.in(reg.live.keys()),
    CAP.in(reg.live.get(SRC).keys()),
    reg.live.get(SRC).get(CAP) == Reg::CapVerdict_Unsupported,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect.exclude(Set(t)),
    toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin,
    commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Unsupported }))),
  }

  // 解除放行依据钉住：尝试结束后释放观察位置钉住，并清理已关闭单据的重连暂挂记录。
  action releaseBasisPin(t: Gate::TicketId, pid: Obs::PinId): bool = all {
    (t, pid).in(toUnpin),
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = if (t.in(gate.closedReason.keys())) deferredByDisconnect.exclude(Set(t)) else deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin.exclude(Set((t, pid))),
    commit(uta_observationStore(Obs::unpinBasis({ pid: pid }))),
  }

  // ---------- 并发保留期裁剪 ----------
  // 裁剪未钉住观察位置：REQ-1：只裁剪未被任何 obs.pins 钉住的观察位置。
  action compactUnpinned(p: Obs::PosId): bool = all {
    p.in(obs.streamOf.keys()),
    not(p.in(obs.compacted)),
    not(p.in(pinnedPos)),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_observationStore(Obs::compactObs({ targets: Set(p) }))),
  }

  // ---------- 参与者声明 ----------
  // 上游接入
  pure val participant_upstream = Set(
    "openUpstreamSession", "closeUpstreamSession",
    "startObsEpoch", "appendObservation", "retractObservation"
  )

  // 意图提交方
  pure val participant_proposer = Set("proposeTicket", "reviseDraft", "submitForApproval")

  // 审批员
  pure val participant_approver = Set("ruleOnTicket")

  // 中枢放行门
  pure val participant_hub = Set(
    "checkReleaseCap", "pinTicketBasis", "admitWriteAttempt",
    "finalizeRelease", "abortReleaseBasisLost",
    "closeBasisLost", "closeUnsupported", "releaseBasisPin"
  )

  // 日志裁剪器
  pure val participant_compactor = Set("compactUnpinned")

  action step = {
    nondet t = TICKET_IDS.oneOf()
    nondet p = POS_IDS.oneOf()
    nondet p2 = POS_IDS.oneOf()
    nondet pid = PIN_IDS.oneOf()
    nondet att = ATTEMPT_IDS.oneOf()
    nondet rl = Set(Gate::Ruling_Approved, Gate::Ruling_Rejected).oneOf()
    nondet req = inflightApprovals.union(Set(("", 0))).oneOf()
    nondet adm = toAdmit.union(Set(("", ""))).oneOf()
    nondet rel = toRecordRelease.union(Set(("", "", ""))).oneOf()
    nondet unp = toUnpin.union(Set(("", ""))).oneOf()
    nondet capRoll = 1.to(6).oneOf()
    nondet roll = 1.to(8).oneOf()
    val caps =
      if (capRoll <= 4) Map(CAP -> Reg::CapVerdict_Available)
      else if (capRoll == 5) Map(CAP -> Reg::CapVerdict_Unsupported)
      else Map()
    any {
      openUpstreamSession(caps),
      all { roll == 2, closeUpstreamSession },
      all { not(streamStarted) or roll == 3, startObsEpoch(p) },
      appendObservation(p),
      all { roll == 4 or roll == 5, retractObservation(p, p2) },
      proposeTicket(t, p),
      reviseDraft(t, p),
      submitForApproval(t),
      ruleOnTicket(req._1, req._2, rl),
      checkReleaseCap(t),
      pinTicketBasis(t, pid),
      admitWriteAttempt(adm._1, adm._2, att),
      finalizeRelease(rel._1, rel._2, rel._3),
      abortReleaseBasisLost(rel._1, rel._2, rel._3),
      closeBasisLost(t),
      closeUnsupported(t),
      releaseBasisPin(unp._1, unp._2),
      all { roll == 6 or roll == 7, compactUnpinned(p) },
    }
  }

  // ---------- 安全性质：写在对外可观察的线上 ----------
  // 已放行单据必与最新版本一致且已准入写边界：REQ-1：凡已记入 releasedAttempt 的单据，获批版本等于最新版本且对应尝试在 wb.laneOf 中。
  val releasedMatchesLatestAndAdmitted = gate.releasedAttempt.keys().forall(t =>
    t.in(gate.approvedVer.keys()) and
    t.in(gate.latestVer.keys()) and
    gate.approvedVer.get(t) == gate.latestVer.get(t) and
    gate.releasedAttempt.get(t).in(wb.laneOf.keys())
  )

  // 已钉住依据绝不被裁剪：REQ-1：任何仍被 obs.pins 钉住的观察位置绝不出现在 obs.compacted 中。
  val pinnedNeverCompacted = obs.pins.keys().forall(pid =>
    obs.pins.get(pid).intersect(obs.compacted) == Set()
  )

  // 失效依据或非可用能力绝不新放行：REQ-1、REQ-2：当单据依据存在不在 activePos 或已撤回的位置，或上游在线能力并非 <Available> 时，绝不被新放行。
  val noNewReleaseWithInvalidBasis = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | recordRelease(a) =>
            gate.basisOf.get(a.t).subseteq(obs.activePos) and
            gate.basisOf.get(a.t).intersect(obs.retracted) == Set() and
            evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available
        | _ => true
      }
    | _ => true
  }

  // 上游瞬断绝不导致不支持关闭：REQ-2：上游离线（SRC 不在 reg.live）时绝不以 <Unsupported> 关闭单据。
  val noUnsupportedCloseWhileDisconnected = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | closeTicket(a) =>
            a.reason == Gate::CloseReason_Unsupported implies (
              SRC.in(reg.live.keys()) and
              CAP.in(reg.live.get(SRC).keys()) and
              reg.live.get(SRC).get(CAP) == Reg::CapVerdict_Unsupported
            )
        | _ => true
      }
    | _ => true
  }

  val safety =
    releasedMatchesLatestAndAdmitted and
    pinnedNeverCompacted and
    noNewReleaseWithInvalidBasis and
    noUnsupportedCloseWhileDisconnected

  // ---------- 覆盖目标：证明模型确实走到了关键交错 ----------
  // 并发修订后滞后审批被拒绝：REQ-1：送审 v1 后并发修订至 v2，滞后审批 v1 触发 <VersionConflict>。
  val witnessStaleApprovalRejectedAfterRevision = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | decideTicket(a) =>
            a.result == Gate::DecideVerdict_VersionConflict and
            a.rl == Gate::Ruling_Approved and
            a.t.in(gate.latestVer.keys()) and
            a.expectVer < gate.latestVer.get(a.t)
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessStaleApprovalRejectedAfterRevision = 40

  // 批准后依据撤回导致关单不放行：REQ-1：批准后依据被 retractObs 撤回，放行门以 <BasisLost> 关闭单据而非放行。
  val witnessRetractedBasisClosesApprovedTicket =
    gate.closedReason.keys().exists(t =>
      gate.closedReason.get(t) == Gate::CloseReason_BasisLost and
      t.in(gate.approvedVer.keys()) and
      not(t.in(gate.releasedAttempt.keys())) and
      gate.basisOf.get(t).intersect(obs.retracted) != Set()
    )
  pure val maxSteps_witnessRetractedBasisClosesApprovedTicket = 40

  // 上游瞬断挂起并重连后成功放行：REQ-2：上游瞬断返回 <Unavailable> 保持挂起不关单，重连 <Available> 后成功钉住、准入并放行。
  val witnessTransientDisconnectHoldsThenReleases =
    deferredByDisconnect.exists(t =>
      t.in(gate.releasedAttempt.keys()) and
      gate.releasedAttempt.get(t).in(wb.laneOf.keys()) and
      evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available
    )
  pure val maxSteps_witnessTransientDisconnectHoldsThenReleases = 50

  // 钉住依据受裁剪保护且未钉住位置可裁剪：REQ-1：单据放行期间依据被 obs.pins 钉住，同时另有未钉住位置被 compactObs 成功裁剪。
  val witnessPinnedBasisProtectedFromCompaction =
    match lastCall {
      | uta_observationStore(op) => match op {
          | compactObs(a) => a.targets != Set()
          | _ => false
        }
      | _ => false
    } and
    obs.pins.keys().exists(pid => obs.pins.get(pid) != Set()) and
    obs.pins.keys().forall(pid => obs.pins.get(pid).intersect(obs.compacted) == Set())
  pure val maxSteps_witnessPinnedBasisProtectedFromCompaction = 40
}
