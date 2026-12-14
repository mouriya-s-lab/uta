// 标题：观察负差分撤回、并发修订与执行断点放行
// 担心：并发修订与外部裁决系统的滞后回传交错时，外部系统基于旧版本作出的继续裁决可能错误放行被修订后的新意图或掉包信封草稿（REQ-1、REQ-2）；
// 观察侧 <Minus> 负差分撤回（appendMinus）、断线开新纪元（openEpoch）或保留期裁剪（compactObs）可能使已通过断点的单据在放行时依据失效却仍被放行、
// 被裁剪误删已钉住依据或拆散撤回对留下悬空 <Minus>，或负差分反向破坏已放行的不可逆外部效应记录（REQ-1、REQ-3）；
// 上游瞬断（<Unavailable>）可能误把未过期单据永久关闭（REQ-2）；未放行单据亦可能因提交方主动撤回（<Withdrawn>）或等待超时（<Expired>）而终止（REQ-1）。
// 盒子：上游接入 upstream、断点挂起提交方 proposer、外部裁决系统 approver（审批逻辑在 UTA 之外，UTA 仅提供执行断点）、中枢放行门 hub、日志裁剪器 compactor，
// 契约模块 uta_hub_integrationRegistry、uta_observationStore、uta_hub_approvalGate、uta_hub_writeBoundary；
// 执行断点与放行是一串顺接的步骤（proposeTicket → submitForApproval → ruleOnTicket → checkReleaseCap → pinTicketBasis → admitWriteAttempt → finalizeRelease → releaseBasisPin），
// 每一步从输入线取值、调用端口、把凭据与获准信封草稿放到下一步的输入线上。每个 var 是一条带延迟的线；先后只来自线上的值，不记阶段枚举。
module retraction_and_release_gate {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import retractable_delta as Delta from "../.gen/contract"
  import envelope_mapping as Env from "../.gen/contract"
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

  pure val ENV_RULE: Env::EnvelopeRule = {
    schemaVer: 1,
    anchorFields: Set(1),
    derivativeFields: Set(2),
    injectedTags: Set(100),
  }
  pure val DRAFT_STANDALONE: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_StandaloneInstrument,
    presentFields: Set(1),
    sourceTags: Set(10),
  }
  pure val DRAFT_DERIVATIVE: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_EmbeddedDerivative,
    presentFields: Set(1, 2),
    sourceTags: Set(20),
  }
  pure val DRAFTS: Set[Env::EnvelopeDraft] = Set(DRAFT_STANDALONE, DRAFT_DERIVATIVE)

  // 契约模块反馈线
  var reg: Reg::Registry // 上游接入与能力注册表
  var obs: Obs::Journal // 可撤回观察日志
  var gate: Gate::Tickets // 审批与放行门单据状态
  var wb: Wb::Boundary // 外部写边界

  // 在途与顺接传递线（无阶段枚举，先后只来自线上有没有值）
  var inflightApprovals: Set[(Gate::TicketId, int)] // 在途审批请求（单据与预期版本）
  var deferredByDisconnect: Set[Gate::TicketId] // 因上游瞬断暂挂待重连的单据
  var toCloseUnsupported: Set[Gate::TicketId] // 在线判定不支持待关闭的单据
  var toPin: Set[Gate::TicketId] // 能力核验通过待钉住依据的单据
  var toAdmit: Set[(Gate::TicketId, Obs::PinId, Env::EnvelopeDraft)] // 已钉住依据待准入外部写的单据与草稿
  var toRecordRelease: Set[(Gate::TicketId, Obs::PinId, Wb::AttemptId, Env::EnvelopeDraft)] // 已准入写边界待记放行的单据与草稿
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

  pure def obsSoundPos(s: Obs::Journal): Set[Obs::PosId] =
    Delta::netActive(s.liveEpochPos, s.signOf, s.supersedes).exclude(s.compacted)

  pure def compactionClosure(s: Obs::Journal, p: Obs::PosId): Set[Obs::PosId] =
    if (p.in(s.supersedes.keys()))
      Set(p, s.supersedes.get(p))
    else
      val revMinus = s.supersedes.keys().filter(m => s.supersedes.get(m) == p)
      Set(p).union(revMinus)

  def streamPosSet: Set[Obs::PosId] =
    obs.streamOf.keys().filter(p => obs.streamOf.get(p) == STREAM)

  def streamStarted: bool = streamPosSet != Set()

  def currentStreamEpoch: int =
    streamPosSet.fold(0, (acc, p) =>
      val e = obs.epochOf.get(p)
      if (e > acc) e else acc
    )

  def pinnedPos: Set[Obs::PosId] =
    obs.pins.keys().fold(Set(), (acc, pid) => acc.union(obs.pins.get(pid)))

  def basisValid(t: Gate::TicketId): bool =
    t.in(gate.basisOf.keys()) and
    Delta::basisSound(gate.basisOf.get(t), obs.liveEpochPos, obs.compacted, obs.signOf, obs.supersedes)

  def inAdmitOrRelease(t: Gate::TicketId): bool =
    toAdmit.exists(p => p._1 == t) or
    toRecordRelease.exists(p => p._1 == t)

  def inRecordRelease(t: Gate::TicketId): bool =
    toRecordRelease.exists(p => p._1 == t)

  // ---------- 契约模块的反馈线按 VDM post 前进 ----------
  pure def regAfter(s: Reg::Registry, call: Call): Reg::Registry = match call {
    | uta_hub_integrationRegistry(op) => match op {
        | openSession(a) => {
            ...s,
            live: s.live.put(a.src, a.caps),
          }
        | closeSession(a) => { ...s, live: mapWithout(s.live, a.src) }
        | publishReadSchema(a) => { ...s, readSchemas: s.readSchemas.put(a.sk, a.schema) }
        | queryReadSchema(_) => s
        | installEnvelopeRule(a) => {
            ...s,
            envelopeRules:
              if (a.src.in(s.envelopeRules.keys()))
                s.envelopeRules.put(a.src, s.envelopeRules.get(a.src).put(a.cap, a.rule))
              else
                s.envelopeRules.put(a.src, Map(a.cap -> a.rule)),
          }
        | queryCapability(_) => s
        | checkWriteGate(_) => s
      }
    | _ => s
  }

  pure def obsAfter(s: Obs::Journal, call: Call): Obs::Journal = match call {
    | uta_observationStore(op) => match op {
        | openEpoch(a) => {
            ...s,
            streamOf: s.streamOf.put(a.gapPos, a.sk),
            epochOf: s.epochOf.put(a.gapPos, a.nextEpoch),
            signOf: s.signOf.put(a.gapPos, Delta::DeltaSign_Plus),
            liveEpochPos: s.liveEpochPos.filter(p => s.streamOf.get(p) != a.sk),
          }
        | appendPlus(a) => {
            ...s,
            streamOf: s.streamOf.put(a.pos, a.sk),
            epochOf: s.epochOf.put(a.pos, a.epoch),
            signOf: s.signOf.put(a.pos, Delta::DeltaSign_Plus),
            liveEpochPos: s.liveEpochPos.union(Set(a.pos)),
          }
        | appendMinus(a) => {
            ...s,
            streamOf: s.streamOf.put(a.minusPos, s.streamOf.get(a.oldPos)),
            epochOf: s.epochOf.put(a.minusPos, s.epochOf.get(a.oldPos)),
            signOf: s.signOf.put(a.minusPos, Delta::DeltaSign_Minus),
            supersedes: s.supersedes.put(a.minusPos, a.oldPos),
            liveEpochPos: s.liveEpochPos.union(Set(a.minusPos)),
          }
        | pinBasis(a) => { ...s, pins: s.pins.put(a.pid, a.basis) }
        | unpinBasis(a) => { ...s, pins: mapWithout(s.pins, a.pid) }
        | compactObs(a) => {
            ...s,
            compacted: s.compacted.union(a.targets),
            liveEpochPos: s.liveEpochPos.exclude(a.targets),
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
            envelopeOf: s.envelopeOf.put(a.t, a.draft),
          }
        | reviseTicket(a) => {
            ...s,
            latestVer: s.latestVer.put(a.t, s.latestVer.get(a.t) + 1),
            basisOf: s.basisOf.put(a.t, a.newBasis),
            envelopeOf: s.envelopeOf.put(a.t, a.newDraft),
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
            | DecideVerdict_TicketClosed => s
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
  // 安装写信封映射规则：REQ-2：在上游写能力上线为 Available 前安装对应的信封映射规则。
  action hubInstallEnvelopeRule: bool = all {
    not(SRC.in(reg.envelopeRules.keys()) and CAP.in(reg.envelopeRules.get(SRC).keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::installEnvelopeRule({ src: SRC, cap: CAP, rule: ENV_RULE }))),
  }

  // 建立上游会话：REQ-2：上游离线时建立或重连会话，上报在线写能力（Available、Unsupported 或未声明即 Unknown）；声明 Available 须已安装对应信封映射规则。
  action openUpstreamSession(caps: Reg::CapKey -> Reg::CapVerdict): bool = all {
    not(SRC.in(reg.live.keys())),
    caps.keys().forall(k => caps.get(k) != Reg::CapVerdict_Unavailable),
    caps.keys().forall(k =>
      caps.get(k) == Reg::CapVerdict_Available implies (
        SRC.in(reg.envelopeRules.keys()) and k.in(reg.envelopeRules.get(SRC).keys())
      )
    ),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::openSession({ src: SRC, caps: caps }))),
  }

  // 上游会话瞬断：REQ-2：关闭在线会话，live 移除该上游，在线能力查询随之返回 Unavailable。
  action closeUpstreamSession: bool = all {
    SRC.in(reg.live.keys()),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::closeSession({ src: SRC }))),
  }

  // 开启观察流新纪元：REQ-3：写入严格递增纪元的代际缺口位置，并使该流旧活跃观察退出 liveEpochPos。
  action startObsEpoch(gapPos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    not(gapPos.in(obs.streamOf.keys())),
    val nextEp = if (streamStarted) currentStreamEpoch + 1 else 1
    all {
      inflightApprovals' = inflightApprovals,
      hubWiresUnchanged,
      commit(uta_observationStore(Obs::openEpoch({ sk: STREAM, nextEpoch: nextEp, gapPos: gapPos }))),
    }
  }

  // 追加正向观察增量：REQ-3：在当前纪元追加新的 <Plus> 观察位置进入 liveEpochPos。
  action appendObservation(pos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    streamStarted,
    not(pos.in(obs.streamOf.keys())),
    val ep = currentStreamEpoch
    all {
      inflightApprovals' = inflightApprovals,
      hubWiresUnchanged,
      commit(uta_observationStore(Obs::appendPlus({ sk: STREAM, epoch: ep, pos: pos }))),
    }
  }

  // 追加负差分撤回观察：REQ-1、REQ-3：对当前净有效且未裁剪的 <Plus> 观察位置追加 <Minus> 负差分并记入 obs.supersedes。
  action retractObservation(oldPos: Obs::PosId, minusPos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    oldPos.in(obsSoundPos(obs)),
    not(minusPos.in(obs.streamOf.keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_observationStore(Obs::appendMinus({ oldPos: oldPos, minusPos: minusPos }))),
  }

  // ---------- 意图起草、修订与送审 ----------
  // 起草写意图单据：REQ-1、REQ-2：基于当前净有效观察位置与信封草稿起草第 1 版单据。
  action proposeTicket(t: Gate::TicketId, p: Obs::PosId, draft: Env::EnvelopeDraft): bool = all {
    not(t.in(gate.latestVer.keys())),
    p.in(obsSoundPos(obs)),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::draftTicket({ t: t, basis: Set(p), draft: draft }))),
  }

  // 并发修订单据：REQ-1、REQ-2：在获批与关闭前递增版本并替换观察依据与信封草稿，撤销旧版送审状态。
  action reviseDraft(t: Gate::TicketId, p: Obs::PosId, newDraft: Env::EnvelopeDraft): bool = all {
    t.in(gate.latestVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(t.in(gate.approvedVer.keys())),
    gate.latestVer.get(t) < 3,
    p.in(obsSoundPos(obs)),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::reviseTicket({ t: t, newBasis: Set(p), newDraft: newDraft }))),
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

  // 提交方主动撤回未获批单据：REQ-1：在外部裁决批准前主动撤销草稿或待审单据，以 <Withdrawn> 关闭。
  action proposerWithdrawTicket(t: Gate::TicketId): bool = all {
    t.in(gate.latestVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(t.in(gate.approvedVer.keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Withdrawn }))),
  }

  // ---------- 异步审批裁决 ----------
  // 滞后审批裁决：REQ-1：外部裁决系统仅凭在途审批线 (t, expectVer) 回传裁决（不窥探中枢关单状态），已关闭单据由端口返 <TicketClosed>，版本失配返 <VersionConflict>。
  action ruleOnTicket(t: Gate::TicketId, expectVer: int, rl: Gate::Ruling): bool = all {
    (t, expectVer).in(inflightApprovals),
    t.in(gate.latestVer.keys()),
    val res =
      if (t.in(gate.closedReason.keys())) Gate::DecideVerdict_TicketClosed
      else if (
        t.in(gate.submittedVer.keys()) and
        gate.submittedVer.get(t) == expectVer and
        not(t.in(gate.approvedVer.keys()))
      ) Gate::DecideVerdict_Recorded
      else Gate::DecideVerdict_VersionConflict
    all {
      inflightApprovals' = inflightApprovals.exclude(Set((t, expectVer))),
      hubWiresUnchanged,
      commit(uta_hub_approvalGate(Gate::decideTicket({ t: t, expectVer: expectVer, rl: rl, result: res }))),
    }
  }

  // ---------- 中枢放行核对与钉住 ----------
  // 核查上游在线能力：REQ-2：依据健全时查询能力；Available 入待钉住线，Unsupported 入待关单线，Unavailable 暂挂待重连，Unknown 保持挂起。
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
      deferredByDisconnect' = if (res == Reg::CapVerdict_Unavailable)
                                deferredByDisconnect.union(Set(t))
                              else deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = if (res == Reg::CapVerdict_Unsupported) toCloseUnsupported.union(Set(t))
                            else toCloseUnsupported.exclude(Set(t)),
      toPin' = if (res == Reg::CapVerdict_Available) toPin.union(Set(t)) else toPin.exclude(Set(t)),
      toAdmit' = toAdmit,
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin,
      commit(uta_hub_integrationRegistry(Reg::queryCapability({ src: SRC, cap: CAP, result: res }))),
    }
  }

  // 钉住放行依据：REQ-1、REQ-2：确认依据健全且在线能力为 Available 后调用 pinBasis 保护其不被裁剪，并携带获批信封草稿进入准入线。
  action pinTicketBasis(t: Gate::TicketId, pid: Obs::PinId): bool = all {
    t.in(toPin),
    not(t.in(gate.closedReason.keys())),
    basisValid(t),
    t.in(gate.envelopeOf.keys()),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    not(pid.in(obs.pins.keys())),
    val draft = gate.envelopeOf.get(t)
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect,
      toCloseUnsupported' = toCloseUnsupported,
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.union(Set((t, pid, draft))),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin,
      commit(uta_observationStore(Obs::pinBasis({ pid: pid, basis: gate.basisOf.get(t) }))),
    }
  }

  // 外部写边界准入：REQ-1、REQ-2：确认依据健全且能力在线可用后调用 admitNormal，保持获批草稿原样传入放行线；若车道拥堵则释放钉住并保持单据待放行。
  action admitWriteAttempt(t: Gate::TicketId, pid: Obs::PinId, draft: Env::EnvelopeDraft, a: Wb::AttemptId): bool = all {
    (t, pid, draft).in(toAdmit),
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
      toAdmit' = toAdmit.exclude(Set((t, pid, draft))),
      toRecordRelease' = if (res == Wb::AdmitVerdict_Admitted) toRecordRelease.union(Set((t, pid, a, draft))) else toRecordRelease,
      toUnpin' = if (res == Wb::AdmitVerdict_LaneBlocked) toUnpin.union(Set((t, pid))) else toUnpin,
      commit(uta_hub_writeBoundary(Wb::admitNormal({ a: a, ln: LANE, result: res }))),
    }
  }

  // 准入前上游声明不支持中止并转入解钉关单：REQ-2：已钉住依据待准入的单据若遇到上游在线声明 <Unsupported>，移出准入线、转入解钉并进入不支持待关单线。
  action abortAdmitUnsupported(t: Gate::TicketId, pid: Obs::PinId, draft: Env::EnvelopeDraft): bool = all {
    (t, pid, draft).in(toAdmit),
    not(t.in(gate.closedReason.keys())),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported.union(Set(t)),
    toPin' = toPin,
    toAdmit' = toAdmit.exclude(Set((t, pid, draft))),
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin.union(Set((t, pid))),
    commit(NoCall),
  }

  // 记录放行结果：REQ-1、REQ-2：确认依据仍健全、在线能力为 Available 且放行草稿与获批版本完全一致后记录放行，并将钉住凭据转入待解除线。
  action finalizeRelease(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId, draft: Env::EnvelopeDraft): bool = all {
    (t, pid, a, draft).in(toRecordRelease),
    not(t.in(gate.closedReason.keys())),
    basisValid(t),
    t.in(gate.envelopeOf.keys()),
    draft == gate.envelopeOf.get(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease.exclude(Set((t, pid, a, draft))),
    toUnpin' = toUnpin.union(Set((t, pid))),
    commit(uta_hub_approvalGate(Gate::recordRelease({ t: t, att: a, draft: draft }))),
  }

  // 依据或能力变化中止未越障写尝试：REQ-1、REQ-2：准入后、记录放行前若依据失效或上游能力不再为 Available（含瞬断/Unknown/Unsupported），立即将未越障尝试失效为 <NotSent> 以释放写车道并转入解钉，同时按需转入重连暂挂或不支持待关单线。
  action abortReleaseBasisLost(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId, draft: Env::EnvelopeDraft): bool = all {
    (t, pid, a, draft).in(toRecordRelease),
    val cap = evalCap(reg, SRC, CAP)
    all {
      not(basisValid(t)) or cap != Reg::CapVerdict_Available,
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = if (cap == Reg::CapVerdict_Unavailable) deferredByDisconnect.union(Set(t)) else deferredByDisconnect,
      toCloseUnsupported' = if (cap == Reg::CapVerdict_Unsupported) toCloseUnsupported.union(Set(t)) else toCloseUnsupported,
      toPin' = toPin,
      toAdmit' = toAdmit,
      toRecordRelease' = toRecordRelease.exclude(Set((t, pid, a, draft))),
      toUnpin' = toUnpin.union(Set((t, pid))),
      commit(uta_hub_writeBoundary(Wb::expireUnbarriered({ a: a }))),
    }
  }

  // 依据失效关闭单据：REQ-1：已批准单据依据被 <Minus> 撤回、换代或裁剪时以 <BasisLost> 关闭单据。
  action closeBasisLost(t: Gate::TicketId): bool = all {
    t.in(gate.approvedVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(basisValid(t)),
    not(inRecordRelease(t)),
    val droppedAdmits = toAdmit.filter(p => p._1 == t)
    val droppedPins = droppedAdmits.map(p => (p._1, p._2))
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.exclude(droppedAdmits),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin.union(droppedPins),
      commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_BasisLost }))),
    }
  }

  // 在线能力不支持关闭单据：REQ-2：消费经在线能力核查进入 toCloseUnsupported 的凭据线并在临门复核上游仍在线声明 <Unsupported> 后，以 <Unsupported> 关闭单据。
  action closeUnsupported(t: Gate::TicketId): bool = all {
    t.in(toCloseUnsupported),
    not(t.in(gate.closedReason.keys())),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin,
    commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Unsupported }))),
  }

  // 等待超时关闭未放行单据：REQ-1：单据等待审批或等待放行期间超时作废，以 <Expired> 关闭并回收已钉住但未进入放行的依据。
  action hubExpireTicket(t: Gate::TicketId): bool = all {
    t.in(gate.latestVer.keys()),
    not(t.in(gate.closedReason.keys())),
    not(inRecordRelease(t)),
    t.in(gate.submittedVer.keys()) or t.in(gate.approvedVer.keys()),
    val droppedAdmits = toAdmit.filter(p => p._1 == t)
    val droppedPins = droppedAdmits.map(p => (p._1, p._2))
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.exclude(droppedAdmits),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin.union(droppedPins),
      commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Expired }))),
    }
  }

  // 解除放行依据钉住：尝试结束后释放观察位置钉住。
  action releaseBasisPin(t: Gate::TicketId, pid: Obs::PinId): bool = all {
    (t, pid).in(toUnpin),
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin.exclude(Set((t, pid))),
    commit(uta_observationStore(Obs::unpinBasis({ pid: pid }))),
  }

  // ---------- 并发保留期裁剪 ----------
  // 裁剪未钉住观察位置：REQ-1：按双向闭合规则裁剪未被 obs.pins 钉住的观察位置，撤回对 <Minus> 与被撤回 <Plus> 仅成对提交且均未钉住时一并裁剪。
  action compactUnpinned(p: Obs::PosId): bool = all {
    p.in(obs.streamOf.keys()),
    val targets = compactionClosure(obs, p).exclude(obs.compacted)
    all {
      targets != Set(),
      targets.subseteq(obs.streamOf.keys()),
      Delta::compactionClosed(targets, obs.compacted, obs.supersedes, pinnedPos),
      inflightApprovals' = inflightApprovals,
      hubWiresUnchanged,
      commit(uta_observationStore(Obs::compactObs({ targets: targets }))),
    }
  }

  // ---------- 参与者声明 ----------
  // 上游接入
  pure val participant_upstream = Set(
    "openUpstreamSession", "closeUpstreamSession",
    "startObsEpoch", "appendObservation", "retractObservation"
  )

  // 意图提交方
  pure val participant_proposer = Set("proposeTicket", "reviseDraft", "submitForApproval", "proposerWithdrawTicket")

  // 外部裁决系统（断点外部实现）
  pure val participant_approver = Set("ruleOnTicket")

  // 中枢放行门
  pure val participant_hub = Set(
    "hubInstallEnvelopeRule",
    "checkReleaseCap", "pinTicketBasis", "admitWriteAttempt",
    "abortAdmitUnsupported",
    "finalizeRelease", "abortReleaseBasisLost",
    "closeBasisLost", "closeUnsupported", "hubExpireTicket", "releaseBasisPin"
  )

  // 日志裁剪器
  pure val participant_compactor = Set("compactUnpinned")

  action step = {
    nondet t = TICKET_IDS.oneOf()
    nondet p = POS_IDS.oneOf()
    nondet p2 = POS_IDS.oneOf()
    nondet pid = PIN_IDS.oneOf()
    nondet att = ATTEMPT_IDS.oneOf()
    nondet d = DRAFTS.oneOf()
    nondet rl = Set(Gate::Ruling_Approved, Gate::Ruling_Rejected).oneOf()
    nondet req = inflightApprovals.union(Set(("", 0))).oneOf()
    nondet adm = toAdmit.union(Set(("", "", DRAFT_STANDALONE))).oneOf()
    nondet rel = toRecordRelease.union(Set(("", "", "", DRAFT_STANDALONE))).oneOf()
    nondet unp = toUnpin.union(Set(("", ""))).oneOf()
    nondet capRoll = 1.to(8).oneOf()
    nondet roll = 1.to(10).oneOf()
    val caps =
      if (capRoll <= 6) Map(CAP -> Reg::CapVerdict_Available)
      else if (capRoll == 7) Map(CAP -> Reg::CapVerdict_Unsupported)
      else Map()
    any {
      hubInstallEnvelopeRule,
      openUpstreamSession(caps),
      all { roll == 2, closeUpstreamSession },
      all { not(streamStarted) or roll == 3, startObsEpoch(p) },
      appendObservation(p),
      all { roll == 4 or roll == 5, retractObservation(p, p2) },
      proposeTicket(t, p, d),
      reviseDraft(t, p, d),
      submitForApproval(t),
      all { roll == 8, proposerWithdrawTicket(t) },
      ruleOnTicket(req._1, req._2, rl),
      checkReleaseCap(t),
      pinTicketBasis(t, pid),
      admitWriteAttempt(adm._1, adm._2, adm._3, att),
      abortAdmitUnsupported(adm._1, adm._2, adm._3),
      finalizeRelease(rel._1, rel._2, rel._3, rel._4),
      abortReleaseBasisLost(rel._1, rel._2, rel._3, rel._4),
      closeBasisLost(t),
      closeUnsupported(t),
      all { roll == 9, hubExpireTicket(t) },
      releaseBasisPin(unp._1, unp._2),
      all { roll == 6 or roll == 7, compactUnpinned(p) },
    }
  }

  // ---------- 安全性质：写在对外可观察的线上 ----------
  // 已放行尝试必已准入写边界且在途放行草稿与获批信封一致：REQ-1、REQ-2：凡已记入 gate.releasedAttempt 的尝试必在 wb.laneOf 中，且待准入与待记放行线携带的信封草稿始终与 gate.envelopeOf 一致。
  val releasedMatchesLatestAndAdmitted =
    gate.releasedAttempt.keys().forall(t =>
      gate.releasedAttempt.get(t).in(wb.laneOf.keys())
    ) and
    toAdmit.forall(p =>
      p._1.in(gate.envelopeOf.keys()) and
      p._3 == gate.envelopeOf.get(p._1)
    ) and
    toRecordRelease.forall(r =>
      r._1.in(gate.envelopeOf.keys()) and
      r._4 == gate.envelopeOf.get(r._1)
    )

  // 放行在途单据的观察依据全程受钉住保护且未被裁剪：REQ-1：凡处于待准入或待记放行在途的单据，其钉住凭据仍在 obs.pins 中覆盖 gate.basisOf 且未被 obs.compacted 裁剪。
  val inflightReleaseBasisPinnedAndUncompacted =
    toAdmit.forall(p =>
      p._1.in(gate.basisOf.keys()) and
      p._2.in(obs.pins.keys()) and
      gate.basisOf.get(p._1).subseteq(obs.pins.get(p._2)) and
      obs.pins.get(p._2).intersect(obs.compacted) == Set()
    ) and
    toRecordRelease.forall(r =>
      r._1.in(gate.basisOf.keys()) and
      r._2.in(obs.pins.keys()) and
      gate.basisOf.get(r._1).subseteq(obs.pins.get(r._2)) and
      obs.pins.get(r._2).intersect(obs.compacted) == Set()
    )

  // 失效依据或非可用能力绝不准入或新放行：REQ-1、REQ-2：经 admitNormal 准入写边界或经 recordRelease 记入放行的单据，当时观察依据必满足理论 basisSound 且上游在线能力必为 <Available>，且放行尝试已登记于 wb.laneOf。
  val noNewReleaseWithInvalidBasis = match lastCall {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) =>
            a.result == Wb::AdmitVerdict_Admitted implies
              toRecordRelease.exists(r =>
                r._3 == a.a and
                Delta::basisSound(gate.basisOf.get(r._1), obs.liveEpochPos, obs.compacted, obs.signOf, obs.supersedes) and
                evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available
              )
        | _ => true
      }
    | uta_hub_approvalGate(op) => match op {
        | recordRelease(a) =>
            a.att.in(wb.laneOf.keys()) and
            Delta::basisSound(gate.basisOf.get(a.t), obs.liveEpochPos, obs.compacted, obs.signOf, obs.supersedes) and
            evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available
        | _ => true
      }
    | _ => true
  }

  // 上游瞬断绝不导致不支持关闭：REQ-2：仅当上游在线且明确声明 <Unsupported> 时才允许以 <Unsupported> 关闭单据；上游离线时 queryCapability 必返 <Unavailable> 并落入重连暂挂线而不混入不支持待关单线；因瞬断暂挂的单据绝不以 <Unsupported> 关闭。
  val noUnsupportedCloseWhileDisconnected =
    match lastCall {
      | uta_hub_integrationRegistry(op) => match op {
          | queryCapability(a) =>
              (not(SRC.in(reg.live.keys())) implies a.result == Reg::CapVerdict_Unavailable) and
              (a.result == Reg::CapVerdict_Unavailable implies deferredByDisconnect != Set())
          | _ => true
        }
      | uta_hub_approvalGate(op) => match op {
          | closeTicket(a) =>
              (a.reason == Gate::CloseReason_Unsupported) implies
                (SRC.in(reg.live.keys()) and evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported)
          | _ => true
        }
      | _ => true
    } and
    deferredByDisconnect.intersect(toCloseUnsupported) == Set() and
    deferredByDisconnect.intersect(toPin) == Set() and
    gate.closedReason.keys().forall(t =>
      gate.closedReason.get(t) == Gate::CloseReason_Unsupported implies
        (not(t.in(deferredByDisconnect)) and not(t.in(gate.releasedAttempt.keys())))
    )

  // 负差分撤回对双向裁剪闭合且绝不撤销已放行的不可逆写记录：REQ-1、REQ-3：<Minus> 与被撤回 <Plus> 在 obs.compacted 中双向同进同出，且即使观察依据被负差分撤回，已进入 gate.releasedAttempt 的尝试在 wb.laneOf 中仍不可逆保留且不会被标为未发出。
  val minusDeltaConfinedToObsUniverse =
    obs.supersedes.keys().forall(m =>
      m.in(obs.compacted) == obs.supersedes.get(m).in(obs.compacted)
    ) and
    gate.releasedAttempt.keys().forall(t =>
      val a = gate.releasedAttempt.get(t)
      a.in(wb.laneOf.keys()) and
      not(a.in(wb.outcomes.keys()) and wb.outcomes.get(a) == Wb::WriteOutcome_NotSent)
    )

  val safety =
    releasedMatchesLatestAndAdmitted and
    inflightReleaseBasisPinnedAndUncompacted and
    noNewReleaseWithInvalidBasis and
    noUnsupportedCloseWhileDisconnected and
    minusDeltaConfinedToObsUniverse

  // ---------- 覆盖目标：证明模型确实走到了关键交错 ----------
  // 并发修订后待审期间滞后审批被拒绝：REQ-1：送审 v1 后并发修订并送审 v2（v2 仍在待审未获批），滞后审批 v1 触发 <VersionConflict>。
  val witnessStaleApprovalRejectedAfterRevision = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | decideTicket(a) =>
            a.result == Gate::DecideVerdict_VersionConflict and
            a.rl == Gate::Ruling_Approved and
            a.t.in(gate.submittedVer.keys()) and
            not(a.t.in(gate.approvedVer.keys())) and
            a.expectVer < gate.submittedVer.get(a.t)
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessStaleApprovalRejectedAfterRevision = 45

  // 批准后依据被负差分撤回导致关单不放行：REQ-1：批准后依据被 appendMinus 记入 obs.supersedes（<Minus>）撤回，放行门以 <BasisLost> 关闭单据而非放行。
  val witnessRetractedBasisClosesApprovedTicket =
    gate.closedReason.keys().exists(t =>
      gate.closedReason.get(t) == Gate::CloseReason_BasisLost and
      t.in(gate.approvedVer.keys()) and
      not(t.in(gate.releasedAttempt.keys())) and
      obs.supersedes.keys().exists(m =>
        obs.signOf.get(m) == Delta::DeltaSign_Minus and
        obs.supersedes.get(m).in(gate.basisOf.get(t))
      )
    )
  pure val maxSteps_witnessRetractedBasisClosesApprovedTicket = 40

  // 上游瞬断返回 Unavailable 时暂挂单据不关单：REQ-2：已批准单据在查询在线能力时遭遇上游瞬断（<Unavailable>），进入重连暂挂线而不以 <Unsupported> 或其他原因关闭。
  val witnessTransientDisconnectDefersWithoutClosing =
    not(SRC.in(reg.live.keys())) and
    lastCall == uta_hub_integrationRegistry(Reg::queryCapability({
      src: SRC, cap: CAP, result: Reg::CapVerdict_Unavailable,
    })) and
    deferredByDisconnect.exists(t =>
      t.in(gate.approvedVer.keys()) and
      not(t.in(gate.closedReason.keys())) and
      not(t.in(gate.releasedAttempt.keys()))
    )
  pure val maxSteps_witnessTransientDisconnectDefersWithoutClosing = 45

  // 负差分撤回对成对闭合裁剪：REQ-1、REQ-3：已产生 <Minus> 撤回对的未钉住观察位置在保留期推进时被 compactObs 成对同时收入 obs.compacted。
  val witnessRetractedPairCompacted =
    obs.supersedes.keys().exists(m =>
      obs.signOf.get(m) == Delta::DeltaSign_Minus and
      m.in(obs.compacted) and
      obs.supersedes.get(m).in(obs.compacted)
    )
  pure val maxSteps_witnessRetractedPairCompacted = 45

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

  // 放行后原依据被负差分撤回但效应不可逆保留：REQ-1、REQ-3：单据已放行记入 gate.releasedAttempt 后，其原观察依据被 appendMinus 记入 obs.supersedes（<Minus>）撤回，但 gate.releasedAttempt 与 wb.laneOf 仍不可逆保留。
  val witnessMinusAfterReleaseKeepsEffectIntact =
    gate.releasedAttempt.keys().exists(t =>
      gate.closedReason.get(t) == Gate::CloseReason_Released and
      gate.releasedAttempt.get(t).in(wb.laneOf.keys()) and
      obs.supersedes.keys().exists(m =>
        obs.signOf.get(m) == Delta::DeltaSign_Minus and
        obs.supersedes.get(m).in(gate.basisOf.get(t))
      )
    )
  pure val maxSteps_witnessMinusAfterReleaseKeepsEffectIntact = 65

  // 上游在线声明不支持时优雅关闭单据：REQ-2：上游在线明确声明 <Unsupported> 时，放行门以 <Unsupported> 关闭单据且不产生写放行。
  val witnessUnsupportedOnlineClosesTicket =
    SRC.in(reg.live.keys()) and
    CAP.in(reg.live.get(SRC).keys()) and
    reg.live.get(SRC).get(CAP) == Reg::CapVerdict_Unsupported and
    gate.closedReason.keys().exists(t =>
      gate.closedReason.get(t) == Gate::CloseReason_Unsupported and
      not(t.in(gate.releasedAttempt.keys()))
    )
  pure val maxSteps_witnessUnsupportedOnlineClosesTicket = 45

  // 提交方在放行前主动撤回单据：REQ-1：未获批单据在草稿或待审批阶段被提交方主动撤回，以 <Withdrawn> 关闭且不产生写放行。
  val witnessTicketWithdrawnBeforeRelease =
    gate.closedReason.keys().exists(t =>
      gate.closedReason.get(t) == Gate::CloseReason_Withdrawn and
      not(t.in(gate.releasedAttempt.keys()))
    )
  pure val maxSteps_witnessTicketWithdrawnBeforeRelease = 40

  // 单据等待超时作废关闭：REQ-1：等待外部裁决或等待放行的未放行单据因超时以 <Expired> 关闭且不产生写放行。
  val witnessTicketExpiredBeforeRelease =
    gate.closedReason.keys().exists(t =>
      gate.closedReason.get(t) == Gate::CloseReason_Expired and
      not(t.in(gate.releasedAttempt.keys()))
    )
  pure val maxSteps_witnessTicketExpiredBeforeRelease = 40

  // 已关闭单据拒收迟到外部裁决：REQ-1：单据在待审期间被关闭后，外部裁决系统迟到回传的裁决被 decideTicket 安全返回 <TicketClosed> 而不改写状态。
  val witnessLateApprovalOnClosedTicketRejected = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | decideTicket(a) =>
            a.result == Gate::DecideVerdict_TicketClosed and
            a.t.in(gate.closedReason.keys())
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessLateApprovalOnClosedTicketRejected = 45

  // 准入后失基或能力变化安全中止未越障写尝试：REQ-1、REQ-2：写尝试准入写边界尚未记放行前遭遇依据失效或上游能力不再可用，经 expireUnbarriered 失效为 <NotSent> 释放写车道并转入待解钉线。
  val witnessAdmitAbortExpiresUnbarriered = match lastCall {
    | uta_hub_writeBoundary(op) => match op {
        | expireUnbarriered(a) =>
            a.a.in(wb.outcomes.keys()) and
            wb.outcomes.get(a.a) == Wb::WriteOutcome_NotSent and
            toUnpin.exists(u =>
              u._1.in(gate.approvedVer.keys()) and
              not(u._1.in(gate.releasedAttempt.keys())) and
              u._2.in(obs.pins.keys()) and
              (not(Delta::basisSound(gate.basisOf.get(u._1), obs.liveEpochPos, obs.compacted, obs.signOf, obs.supersedes)) or
               evalCap(reg, SRC, CAP) != Reg::CapVerdict_Available)
            )
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessAdmitAbortExpiresUnbarriered = 60

  // 写车道被占用时第二单据遇 LaneBlocked 暂缓放行：REQ-1：首单占用写车道尚未完结时，第二单据调用 admitNormal 命中 <LaneBlocked> 并转入待解钉线暂缓放行。
  val witnessLaneBlockedDefersSecondTicket = match lastCall {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) =>
            a.result == Wb::AdmitVerdict_LaneBlocked and
            wb.laneOf.keys().exists(a1 =>
              wb.laneOf.get(a1) == a.ln and
              not(a1.in(wb.outcomes.keys())) and
              not(a1.in(wb.abandoned))
            ) and
            toUnpin.exists(u =>
              u._1.in(gate.approvedVer.keys()) and
              not(u._1.in(gate.closedReason.keys())) and
              u._2.in(obs.pins.keys())
            )
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessLaneBlockedDefersSecondTicket = 65
}
