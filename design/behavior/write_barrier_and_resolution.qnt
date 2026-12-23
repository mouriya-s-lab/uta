// 标题：写边界屏障、信封门禁、崩溃恢复与结果归因
// 担心：在发送前、发送后或回执前任意间隙发生中枢崩溃或网络丢包，或上游规则与衍生品载荷不完整时，外部写可能：
// （1）未落屏障就发出或崩溃重启后重发导致外部场所双倍执行（REQ-1）；
// （2）嵌入式衍生品缺少特殊字段仍越过写屏障发往外部场所（REQ-2）；
// （3）在同通道未决写尚未收敛或放弃时穿插第二笔普通写（REQ-1）；
// （4）CancelHead 撤单获场所受理后误将原未决单判为未成交（REQ-1）；
// （5）Abandon 解除通道阻塞后伪造未执行终态，导致迟到的上游成交回报无法归因（REQ-1）。
// 盒子：中枢写边界 participant_hub（可崩溃重启）、外部交易场所与上游接入 participant_venue、
// 崩溃环境 participant_crashEnv，以及契约模块
// uta_hub_integrationRegistry、uta_observationStore、uta_hub_writeBoundary；
// 正常写与撤单均沿“准入绑定信封草稿 → 在线能力与信封门禁核查 → 落持久屏障 → 发出在途信封 → 场所执行 → 回执或观察回报/取证收敛”顺接，
// 先后仅来自延迟线上的值，不为实体记录阶段或进度。
module write_barrier_and_resolution {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import envelope_mapping as Env from "../.gen/contract"
  import uta_hub_integrationRegistry as Reg from "../.gen/contract"
  import uta_observationStore as Obs from "../.gen/contract"
  import uta_hub_writeBoundary as WB from "../.gen/contract"

  pure val SRC: Reg::SourceId = "src1"
  pure val CAP_WRITE: Reg::CapKey = "cap_write"
  pure val REPORT_STREAM: Reg::StreamKey = "stream_exec"
  pure val REPORT_EPOCH: int = 1
  pure val GAP_POS: Obs::PosId = "pos0"
  pure val REPORT_POS_IDS: Set[Obs::PosId] = Set("p1", "p2", "p3")
  pure val LANES: Set[WB::LaneKey] = Set("lane1")
  pure val ATTEMPTS: Set[WB::AttemptId] = Set("a1", "a2", "a3", "a4")

  // 上游写信封映射规则与三类典型草稿载荷（独立商品、缺特殊字段衍生品、完整衍生品）
  pure val ENV_RULE: Env::EnvelopeRule = {
    schemaVer: 1,
    fields: Map(1 -> Env::FieldRole_Anchor, 10 -> Env::FieldRole_Derivative),
    injectedTags: Set(100),
  }
  pure val DRAFT_STANDALONE: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_StandaloneInstrument,
    presentFields: Set(1),
    sourceTags: Set(200),
  }
  pure val DRAFT_DERIV_MISSING: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_EmbeddedDerivative,
    presentFields: Set(1),
    sourceTags: Set(200),
  }
  pure val DRAFT_DERIV_OK: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_EmbeddedDerivative,
    presentFields: Set(1, 10),
    sourceTags: Set(200),
  }
  pure val DRAFTS: Set[Env::EnvelopeDraft] = Set(DRAFT_STANDALONE, DRAFT_DERIV_MISSING, DRAFT_DERIV_OK)

  // 契约模块反馈线（持久化，跨崩溃保留）。
  var reg: Reg::Registry // 上游能力与信封规则注册表
  var obs: Obs::Journal // 可撤回观察日志存储
  var wb: WB::Boundary // 外部写边界

  // 中枢运行代次：崩溃重启递增。
  var hubEpoch: int // 中枢运行代次

  // 中枢进程内传递线（崩溃时清空）。
  var toCheckGate: Set[WB::AttemptId] // 待核查在线能力与信封门禁
  var toBarrier: Set[(WB::AttemptId, Set[int])] // 已过门禁待落持久写屏障（附门禁投影标签）
  var toExpire: Set[WB::AttemptId] // 门禁拒绝待失效为未发出
  var toDispatch: Set[(WB::AttemptId, Set[int])] // 已落屏障待发往场所（附门禁投影标签）
  var awaitingReceipt: Set[WB::AttemptId] // 等待同步回执
  var probed: Set[WB::AttemptId] // 本代次已发起主动取证的尝试

  // 已准入写尝试绑定的不可变信封草稿载荷（跨崩溃保留）。
  var attemptDraft: WB::AttemptId -> Env::EnvelopeDraft // 尝试绑定的信封草稿

  // 跨进程与跨网络延迟线（跨崩溃保留）。
  var inflightToVenue: Set[(WB::AttemptId, int, Set[int])] // 在途外部写信封（附代次与投影标签）
  var inflightReceipts: Set[(WB::AttemptId, str, int)] // 在途同步回执
  var inflightProbes: Set[WB::AttemptId] // 在途主动取证请求
  var probeReplies: Set[(WB::AttemptId, str)] // 主动取证答复

  // 外部场所真值账本、幂等栅栏与观察回报载荷（跨崩溃保留）。
  var venueTruth: WB::AttemptId -> str // 外部场所真值账本
  var venueFenced: Set[WB::AttemptId] // 外部场所幂等栅栏
  var obsReportPayload: Obs::PosId -> (WB::AttemptId, str) // 观察日志回报归因载荷

  var lastCall: Call

  pure def without(m: str -> a, k: str): str -> a =
    m.keys().exclude(Set(k)).mapBy(j => m.get(j))

  pure def attemptOn(s: Set[(WB::AttemptId, Set[int])], a: WB::AttemptId): bool =
    s.exists(p => p._1 == a)

  def streamOpened: bool = Obs::streamEpochs(obs.log, REPORT_STREAM) != Set()

  // 写尝试在写边界中的处境
  pure def barrierOf(s: WB::Boundary, a: WB::AttemptId): Opt[WB::Barriered] =
    if (not(a.in(s.attempts.keys()))) Nil
    else match s.attempts.get(a).stage {
      | WriteStage_Barriered(b) => Some(b)
      | _ => Nil
    }
  pure def outcomeOf(s: WB::Boundary, a: WB::AttemptId): Opt[WB::WriteOutcome] =
    match barrierOf(s, a) {
      | Some(b) => b.outcome
      | Nil => Nil
    }
  pure def isBarriered(s: WB::Boundary, a: WB::AttemptId): bool = barrierOf(s, a) != Nil
  pure def isUnsettled(s: WB::Boundary, a: WB::AttemptId): bool = isBarriered(s, a) and outcomeOf(s, a) == Nil
  pure def isWaitingOn(s: WB::Boundary, a: WB::AttemptId): bool =
    barrierOf(s, a) == Some({ wait: WB::WaitStatus_Waiting, outcome: Nil })
  pure def isAbandoned(s: WB::Boundary, a: WB::AttemptId): bool = match barrierOf(s, a) {
    | Some(b) => b.wait == WB::WaitStatus_Abandoned
    | Nil => false
  }
  pure def stageIs(s: WB::Boundary, a: WB::AttemptId, stage: WB::WriteStage): bool =
    a.in(s.attempts.keys()) and s.attempts.get(a).stage == stage
  // 撤单头到其目标的映射
  pure def cancelTargets(s: WB::Boundary): WB::AttemptId -> WB::AttemptId =
    s.attempts.keys().map(a => match s.attempts.get(a).role {
      | Role_CancelHead(c) => Set((a, c.target))
      | Role_Normal(_) => Set()
    }).flatten().setToMap()

  // 与 uta_hub_integrationRegistry::checkWriteGate 对齐的门禁判定投影（直调生成的 Env 理论显式函数）
  pure def evalWriteGate(r: Reg::Registry, src: Reg::SourceId, req: Reg::WriteGateReq): Reg::GateVerdict =
    if (not(src.in(r.live.keys())))
      Reg::GateVerdict_GateUnavailable
    else if (not(req.cap.in(r.live.get(src).keys())) or r.live.get(src).get(req.cap) == Reg::CapVerdict_Unknown)
      Reg::GateVerdict_GateUnknown
    else if (r.live.get(src).get(req.cap) == Reg::CapVerdict_Unsupported)
      Reg::GateVerdict_GateUnsupported
    else
      val rule = r.envelopeRules.get(src).get(req.cap)
      val mc = Env::validateEnvelope(rule, req.draft)
      if (mc == Env::MappingCheck_EnvelopeValid)
        Reg::GateVerdict_GateReady({ tags: Env::projectTags(rule, req.draft) })
      else
        Reg::GateVerdict_MappingCheck(mc)

  // ---------- 契约模块的反馈线按 VDM post 前进 ----------
  pure def regAfter(s: Reg::Registry, call: Call): Reg::Registry = match call {
    | uta_hub_integrationRegistry(op) => match op {
        | openSession(a) => { ...s, live: s.live.put(a.src, a.caps) }
        | closeSession(a) => { ...s, live: without(s.live, a.src) }
        | publishReadSchema(a) => { ...s, readSchemas: s.readSchemas.put(a.sk, a.schema) }
        | queryReadSchema(_) => s
        | installEnvelopeRule(a) =>
            val inner =
              if (a.src.in(s.envelopeRules.keys())) s.envelopeRules.get(a.src).put(a.cap, a.rule)
              else Map(a.cap -> a.rule)
            { ...s, envelopeRules: s.envelopeRules.put(a.src, inner) }
        | queryCapability(_) => s
        | checkWriteGate(_) => s
      }
    | _ => s
  }

  pure def obsAfter(s: Obs::Journal, call: Call): Obs::Journal = match call {
    | uta_observationStore(op) => match op {
        | openEpoch(a) => { ...s, log: s.log.put(a.gapPos, Obs::Entry_Anchor({ stream: a.sk, epoch: a.nextEpoch })) }
        | appendPlus(a) => { ...s, log: s.log.put(a.pos, Obs::Entry_Plus({ stream: a.sk, epoch: a.epoch })) }
        | _ => s
      }
    | _ => s
  }

  pure def withStage(s: WB::Boundary, a: WB::AttemptId, stage: WB::WriteStage): WB::Boundary =
    { attempts: s.attempts.put(a, { ...s.attempts.get(a), stage: stage }) }

  pure def wbAfter(s: WB::Boundary, call: Call): WB::Boundary = match call {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) =>
            if (a.result == WB::AdmitVerdict_Admitted)
              { attempts: s.attempts.put(a.a, { role: WB::Role_Normal({ lane: a.ln }), stage: WB::WriteStage_Admitted }) }
            else s
        | admitCancelHead(a) =>
            if (a.result == WB::AdmitVerdict_Admitted)
              { attempts: s.attempts.put(a.a, { role: WB::Role_CancelHead({ target: a.target }), stage: WB::WriteStage_Admitted }) }
            else s
        | recordBarrier(a) => withStage(s, a.a, WB::WriteStage_Barriered({ wait: WB::WaitStatus_Waiting, outcome: Nil }))
        | expireUnbarriered(a) => withStage(s, a.a, WB::WriteStage_NotSent)
        | settleOutcome(a) => match barrierOf(s, a.a) {
            | Some(b) => withStage(s, a.a, WB::WriteStage_Barriered({ ...b, outcome: Some(a.out) }))
            | Nil => s
          }
        | abandonWaiting(a) => withStage(s, a.a, WB::WriteStage_Barriered({ wait: WB::WaitStatus_Abandoned, outcome: Nil }))
      }
    | _ => s
  }

  action commit(call: Call): bool = all {
    lastCall' = call,
    reg' = regAfter(reg, call),
    obs' = obsAfter(obs, call),
    wb' = wbAfter(wb, call),
  }

  action hubWiresUnchanged = all {
    toCheckGate' = toCheckGate,
    toBarrier' = toBarrier,
    toExpire' = toExpire,
    toDispatch' = toDispatch,
    awaitingReceipt' = awaitingReceipt,
    probed' = probed,
  }

  action networkWiresUnchanged = all {
    inflightToVenue' = inflightToVenue,
    inflightReceipts' = inflightReceipts,
    inflightProbes' = inflightProbes,
    probeReplies' = probeReplies,
  }

  action venueDataUnchanged = all {
    venueTruth' = venueTruth,
    venueFenced' = venueFenced,
    obsReportPayload' = obsReportPayload,
  }

  action init = all {
    reg' = Reg::initial,
    obs' = Obs::initial,
    wb' = WB::initial,
    hubEpoch' = 0,
    toCheckGate' = Set(),
    toBarrier' = Set(),
    toExpire' = Set(),
    toDispatch' = Set(),
    awaitingReceipt' = Set(),
    probed' = Set(),
    attemptDraft' = Map(),
    inflightToVenue' = Set(),
    inflightReceipts' = Set(),
    inflightProbes' = Set(),
    probeReplies' = Set(),
    venueTruth' = Map(),
    venueFenced' = Set(),
    obsReportPayload' = Map(),
    lastCall' = NoCall,
  }

  // ---------- 上游会话与观察流 ----------
  // 上游建立会话：REQ-2：上游接入点上报当前写能力声明；声明 Available 的能力须已安装对应信封映射规则。
  action venueOpenSession(caps: Reg::CapKey -> Reg::CapVerdict): bool = all {
    not(SRC.in(reg.live.keys())),
    caps.keys().forall(c => caps.get(c) != Reg::CapVerdict_Unavailable),
    caps.keys().forall(c =>
      caps.get(c) == Reg::CapVerdict_Available implies (
        SRC.in(reg.envelopeRules.keys()) and c.in(reg.envelopeRules.get(SRC).keys())
      )
    ),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_integrationRegistry(Reg::openSession({ src: SRC, caps: caps }))),
  }

  // 上游断开会话：上游会话中断后在线能力转为不可用。
  action venueCloseSession: bool = all {
    SRC.in(reg.live.keys()),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_integrationRegistry(Reg::closeSession({ src: SRC }))),
  }

  // 开启回报观察流：REQ-3：为执行回报观察流建立初始纪元锚点。
  action venueOpenObsStream: bool = all {
    not(GAP_POS.in(obs.log.keys())),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_observationStore(Obs::openEpoch({ sk: REPORT_STREAM, nextEpoch: REPORT_EPOCH, gapPos: GAP_POS }))),
  }

  // ---------- 写边界准入、信封门禁、屏障与发出 ----------
  // 普通写准入：REQ-1、REQ-2：仅当通道内既有尝试全部收敛或已放弃时准入新普通写并绑定信封草稿，否则返回通道阻塞。
  action hubAdmitNormal(a: WB::AttemptId, ln: WB::LaneKey, draft: Env::EnvelopeDraft): bool = all {
    not(a.in(wb.attempts.keys())),
    val verdict = if (WB::laneClear(wb.attempts, ln)) WB::AdmitVerdict_Admitted else WB::AdmitVerdict_LaneBlocked
    all {
      toCheckGate' = if (verdict == WB::AdmitVerdict_Admitted) toCheckGate.union(Set(a)) else toCheckGate,
      attemptDraft' = if (verdict == WB::AdmitVerdict_Admitted) attemptDraft.put(a, draft) else attemptDraft,
      toBarrier' = toBarrier,
      toExpire' = toExpire,
      toDispatch' = toDispatch,
      awaitingReceipt' = awaitingReceipt,
      probed' = probed,
      hubEpoch' = hubEpoch,
      networkWiresUnchanged,
      venueDataUnchanged,
      commit(uta_hub_writeBoundary(WB::admitNormal({ a: a, ln: ln, result: verdict }))),
    }
  }

  // 核查在线写能力与信封门禁：REQ-2：仅当返回 GateReady 时沿凭据线携带门禁产出的投影标签进入落屏障；Unavailable/Unknown 保持挂起等待；Unsupported 或任意信封校验失败转入未发出失效。
  action hubCheckWriteGate(a: WB::AttemptId): bool = all {
    a.in(toCheckGate),
    a.in(attemptDraft.keys()),
    stageIs(wb, a, WB::WriteStage_Admitted),
    val draft = attemptDraft.get(a)
    val req: Reg::WriteGateReq = { cap: CAP_WRITE, draft: draft }
    val verdict = evalWriteGate(reg, SRC, req)
    val isPassed = match verdict {
      | GateVerdict_GateReady(_) => true
      | _ => false
    }
    val passedTags = match verdict {
      | GateVerdict_GateReady(gr) => gr.tags
      | _ => Set()
    }
    val isWaiting = match verdict {
      | GateVerdict_GateUnavailable => true
      | GateVerdict_GateUnknown => true
      | _ => false
    }
    val isRejected = match verdict {
      | GateVerdict_GateUnsupported => true
      | GateVerdict_MappingCheck(_) => true
      | _ => false
    }
    all {
      isPassed or isWaiting or isRejected,
      toCheckGate' = if (isWaiting) toCheckGate else toCheckGate.exclude(Set(a)),
      toBarrier' = if (isPassed) toBarrier.union(Set((a, passedTags))) else toBarrier,
      toExpire' = if (isRejected) toExpire.union(Set(a)) else toExpire,
      toDispatch' = toDispatch,
      awaitingReceipt' = awaitingReceipt,
      probed' = probed,
      attemptDraft' = attemptDraft,
      hubEpoch' = hubEpoch,
      networkWiresUnchanged,
      venueDataUnchanged,
      commit(uta_hub_integrationRegistry(Reg::checkWriteGate({ src: SRC, req: req, result: verdict }))),
    }
  }

  // 落持久写屏障：REQ-1、REQ-2：凭已安装的信封映射规则与已绑定草稿持久化写屏障，并沿线保留门禁投影标签。
  action hubRecordBarrier(a: WB::AttemptId, tags: Set[int]): bool = all {
    (a, tags).in(toBarrier),
    a.in(attemptDraft.keys()),
    SRC.in(reg.envelopeRules.keys()),
    CAP_WRITE.in(reg.envelopeRules.get(SRC).keys()),
    stageIs(wb, a, WB::WriteStage_Admitted),
    val rule = reg.envelopeRules.get(SRC).get(CAP_WRITE)
    val draft = attemptDraft.get(a)
    all {
      toBarrier' = toBarrier.exclude(Set((a, tags))),
      toDispatch' = toDispatch.union(Set((a, tags))),
      toCheckGate' = toCheckGate,
      toExpire' = toExpire,
      awaitingReceipt' = awaitingReceipt,
      probed' = probed,
      attemptDraft' = attemptDraft,
      hubEpoch' = hubEpoch,
      networkWiresUnchanged,
      venueDataUnchanged,
      commit(uta_hub_writeBoundary(WB::recordBarrier({ a: a, rule: rule, draft: draft }))),
    }
  }

  // 发出可写信封：REQ-1：仅对已落屏障的尝试发出一次在途可写信封，附带当前中枢运行代次与投影标签。
  action hubSendToVenue(a: WB::AttemptId, tags: Set[int]): bool = all {
    (a, tags).in(toDispatch),
    toDispatch' = toDispatch.exclude(Set((a, tags))),
    awaitingReceipt' = awaitingReceipt.union(Set(a)),
    inflightToVenue' = inflightToVenue.union(Set((a, hubEpoch, tags))),
    toCheckGate' = toCheckGate,
    toBarrier' = toBarrier,
    toExpire' = toExpire,
    probed' = probed,
    attemptDraft' = attemptDraft,
    hubEpoch' = hubEpoch,
    inflightReceipts' = inflightReceipts,
    inflightProbes' = inflightProbes,
    probeReplies' = probeReplies,
    venueDataUnchanged,
    commit(NoCall),
  }

  // 未落屏障失效收敛：REQ-1、REQ-2：因能力不支持、信封衍生品缺字段被拒或屏障前崩溃而未落屏障的尝试诚实收敛为 NotSent。
  action hubExpireUnbarriered(a: WB::AttemptId): bool = all {
    stageIs(wb, a, WB::WriteStage_Admitted),
    a.in(toExpire) or (not(a.in(toCheckGate)) and not(attemptOn(toBarrier, a))),
    toExpire' = toExpire.exclude(Set(a)),
    toCheckGate' = toCheckGate,
    toBarrier' = toBarrier,
    toDispatch' = toDispatch,
    awaitingReceipt' = awaitingReceipt,
    probed' = probed,
    attemptDraft' = attemptDraft,
    hubEpoch' = hubEpoch,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_writeBoundary(WB::expireUnbarriered({ a: a }))),
  }

  // ---------- 外部场所执行与回报 ----------
  // 场所执行外部写：消费在途信封；若该尝试已被本地幂等栅栏拉闸则直接拦截丢弃不产生执行，否则写入外部真值账本并可选返回同步回执或丢包不回执。
  action venueProcessWrite(a: WB::AttemptId, e: int, tags: Set[int], execOk: bool, deliverReceipt: bool): bool = all {
    (a, e, tags).in(inflightToVenue),
    val fenced = a.in(venueFenced)
    val truth = if (execOk) "Executed" else "Rejected"
    all {
      inflightToVenue' = inflightToVenue.exclude(Set((a, e, tags))),
      venueTruth' = if (fenced) venueTruth else venueTruth.put(a, truth),
      venueFenced' = venueFenced,
      inflightReceipts' =
        if (not(fenced) and deliverReceipt) inflightReceipts.union(Set((a, truth, e)))
        else inflightReceipts,
      obsReportPayload' = obsReportPayload,
      inflightProbes' = inflightProbes,
      probeReplies' = probeReplies,
      attemptDraft' = attemptDraft,
      hubEpoch' = hubEpoch,
      hubWiresUnchanged,
      commit(NoCall),
    }
  }

  // 上游回流观察回报：REQ-3：场所将真实执行结果作为正向增量观察事件追加到当前纪元观察日志。
  action venueEmitReport(a: WB::AttemptId, pos: Obs::PosId): bool = all {
    a.in(venueTruth.keys()),
    streamOpened,
    not(pos.in(obs.log.keys())),
    not(obsReportPayload.keys().exists(p => obsReportPayload.get(p)._1 == a)),
    obsReportPayload' = obsReportPayload.put(pos, (a, venueTruth.get(a))),
    venueTruth' = venueTruth,
    venueFenced' = venueFenced,
    attemptDraft' = attemptDraft,
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    networkWiresUnchanged,
    commit(uta_observationStore(Obs::appendPlus({ sk: REPORT_STREAM, epoch: REPORT_EPOCH, pos: pos }))),
  }

  // 场所答复主动取证：仅依本地真值账本诚实答复；未执行过则同步写入幂等栅栏拒收迟到写包并答复 Absent。
  action venueAnswerProbe(a: WB::AttemptId): bool = all {
    a.in(inflightProbes),
    val known = a.in(venueTruth.keys())
    val reply = if (known) venueTruth.get(a) else "Absent"
    all {
      inflightProbes' = inflightProbes.exclude(Set(a)),
      probeReplies' = probeReplies.union(Set((a, reply))),
      venueTruth' = venueTruth,
      venueFenced' = if (known) venueFenced else venueFenced.union(Set(a)),
      obsReportPayload' = obsReportPayload,
      inflightToVenue' = inflightToVenue,
      inflightReceipts' = inflightReceipts,
      attemptDraft' = attemptDraft,
      hubEpoch' = hubEpoch,
      hubWiresUnchanged,
      commit(NoCall),
    }
  }

  // ---------- 中枢回执、观察归因与主动取证收敛 ----------
  // 接收同步回执收敛：REQ-1：仅当前运行代次仍在等待且未放弃的尝试凭同步回执收敛，CancelHead 回执绝不改写原单终态。
  action hubReceiveReceipt(a: WB::AttemptId, truth: str, e: int): bool = all {
    (a, truth, e).in(inflightReceipts),
    e == hubEpoch,
    a.in(awaitingReceipt),
    isWaitingOn(wb, a),
    val out = if (truth == "Executed") WB::WriteOutcome_Accepted else WB::WriteOutcome_Rejected
    all {
      inflightReceipts' = inflightReceipts.exclude(Set((a, truth, e))),
      awaitingReceipt' = awaitingReceipt.exclude(Set(a)),
      toCheckGate' = toCheckGate,
      toBarrier' = toBarrier,
      toExpire' = toExpire,
      toDispatch' = toDispatch,
      probed' = probed,
      attemptDraft' = attemptDraft,
      inflightToVenue' = inflightToVenue,
      inflightProbes' = inflightProbes,
      probeReplies' = probeReplies,
      hubEpoch' = hubEpoch,
      venueDataUnchanged,
      commit(uta_hub_writeBoundary(WB::settleOutcome({ a: a, out: out }))),
    }
  }

  // 凭观察回报归因收敛：REQ-1、REQ-3：即使曾发生崩溃、丢回执、CancelHead 或 Abandon，仍凭当前纪元净有效观察回报诚实收敛为 Found 或 Rejected。
  action hubReconcileFromObs(pos: Obs::PosId): bool = all {
    pos.in(Obs::activeObservations(obs.log, obs.compacted)),
    pos.in(obsReportPayload.keys()),
    val payload = obsReportPayload.get(pos)
    val a = payload._1
    val truth = payload._2
    val out = if (truth == "Executed") WB::WriteOutcome_Found else WB::WriteOutcome_Rejected
    all {
      isUnsettled(wb, a),
      awaitingReceipt' = awaitingReceipt.exclude(Set(a)),
      toCheckGate' = toCheckGate,
      toBarrier' = toBarrier,
      toExpire' = toExpire,
      toDispatch' = toDispatch,
      probed' = probed,
      attemptDraft' = attemptDraft,
      hubEpoch' = hubEpoch,
      networkWiresUnchanged,
      venueDataUnchanged,
      commit(uta_hub_writeBoundary(WB::settleOutcome({ a: a, out: out }))),
    }
  }

  // 发起主动取证：对已过屏障但未决且不再处于本地待发队列、本代次尚未发起取证的尝试向场所发起核查。
  action hubProbeVenue(a: WB::AttemptId): bool = all {
    isUnsettled(wb, a),
    not(attemptOn(toDispatch, a)),
    not(a.in(probed)),
    inflightProbes' = inflightProbes.union(Set(a)),
    probed' = probed.union(Set(a)),
    toCheckGate' = toCheckGate,
    toBarrier' = toBarrier,
    toExpire' = toExpire,
    toDispatch' = toDispatch,
    awaitingReceipt' = awaitingReceipt,
    inflightToVenue' = inflightToVenue,
    inflightReceipts' = inflightReceipts,
    probeReplies' = probeReplies,
    attemptDraft' = attemptDraft,
    hubEpoch' = hubEpoch,
    venueDataUnchanged,
    commit(NoCall),
  }

  // 凭主动取证收敛：REQ-1：按场所取证答复诚实收敛为 Found、Rejected 或 Absent。
  action hubSettleFromProbe(a: WB::AttemptId, reply: str): bool = all {
    (a, reply).in(probeReplies),
    isUnsettled(wb, a),
    val out =
      if (reply == "Executed") WB::WriteOutcome_Found
      else if (reply == "Rejected") WB::WriteOutcome_Rejected
      else WB::WriteOutcome_Absent
    all {
      probeReplies' = probeReplies.exclude(Set((a, reply))),
      awaitingReceipt' = awaitingReceipt.exclude(Set(a)),
      toCheckGate' = toCheckGate,
      toBarrier' = toBarrier,
      toExpire' = toExpire,
      toDispatch' = toDispatch,
      probed' = probed,
      attemptDraft' = attemptDraft,
      inflightToVenue' = inflightToVenue,
      inflightReceipts' = inflightReceipts,
      inflightProbes' = inflightProbes,
      hubEpoch' = hubEpoch,
      venueDataUnchanged,
      commit(uta_hub_writeBoundary(WB::settleOutcome({ a: a, out: out }))),
    }
  }

  // ---------- 映射规则安装与队头控制 ----------
  // 安装信封映射规则：REQ-2：为上游写能力安装含锚点字段与嵌入式衍生品特殊字段的信封映射规则。
  action hubInstallEnvelopeRule: bool = all {
    not(SRC.in(reg.envelopeRules.keys()) and CAP_WRITE.in(reg.envelopeRules.get(SRC).keys())),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_integrationRegistry(Reg::installEnvelopeRule({ src: SRC, cap: CAP_WRITE, rule: ENV_RULE }))),
  }

  // 发起队头撤单：REQ-1：对已过屏障且未决的正常写队头发起 CancelHead 撤单尝试，仅准入撤单本身而不改写原单终态。
  action hubAdmitCancelHead(a: WB::AttemptId, target: WB::AttemptId): bool = all {
    not(a.in(wb.attempts.keys())),
    target.in(wb.attempts.keys()),
    val verdict = if (WB::canCancel(wb.attempts, target)) WB::AdmitVerdict_Admitted else WB::AdmitVerdict_LaneBlocked
    all {
      toCheckGate' = if (verdict == WB::AdmitVerdict_Admitted) toCheckGate.union(Set(a)) else toCheckGate,
      attemptDraft' = if (verdict == WB::AdmitVerdict_Admitted) attemptDraft.put(a, DRAFT_STANDALONE) else attemptDraft,
      toBarrier' = toBarrier,
      toExpire' = toExpire,
      toDispatch' = toDispatch,
      awaitingReceipt' = awaitingReceipt,
      probed' = probed,
      hubEpoch' = hubEpoch,
      networkWiresUnchanged,
      venueDataUnchanged,
      commit(uta_hub_writeBoundary(WB::admitCancelHead({ a: a, target: target, result: verdict }))),
    }
  }

  // 放弃等待释放通道：REQ-1：仅对已发出或崩溃离队的已落屏障未决尝试解除通道阻塞并退出同步回执等待，不伪造写终态以保留后续迟到回报归因。
  action hubAbandonWaiting(a: WB::AttemptId): bool = all {
    isWaitingOn(wb, a),
    not(attemptOn(toDispatch, a)),
    hubEpoch' = hubEpoch,
    toCheckGate' = toCheckGate,
    toBarrier' = toBarrier,
    toExpire' = toExpire,
    toDispatch' = toDispatch,
    awaitingReceipt' = awaitingReceipt.exclude(Set(a)),
    probed' = probed,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_writeBoundary(WB::abandonWaiting({ a: a }))),
  }

  // ---------- 崩溃环境 ----------
  // 中枢崩溃重启：递增运行代次并清空进程内瞬态发送线，保留持久化契约模块、屏障记录与在途网络信封。
  action crash: bool = all {
    toCheckGate.size() > 0 or toBarrier.size() > 0 or toDispatch.size() > 0 or awaitingReceipt.size() > 0,
    hubEpoch' = hubEpoch + 1,
    toCheckGate' = Set(),
    toBarrier' = Set(),
    toExpire' = Set(),
    toDispatch' = Set(),
    awaitingReceipt' = Set(),
    probed' = Set(),
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(NoCall),
  }

  // ---------- 参与者：每一步由谁执行；中枢写边界可崩溃重启 ----------
  // 中枢写边界
  pure val participant_hub = Set(
    "hubInstallEnvelopeRule", "hubAdmitNormal", "hubAdmitCancelHead", "hubAbandonWaiting",
    "hubCheckWriteGate", "hubRecordBarrier", "hubSendToVenue",
    "hubExpireUnbarriered", "hubReceiveReceipt", "hubReconcileFromObs",
    "hubProbeVenue", "hubSettleFromProbe"
  )
  val run_hub = hubEpoch
  // 外部交易场所与上游接入
  pure val participant_venue = Set(
    "venueOpenSession", "venueCloseSession", "venueOpenObsStream",
    "venueProcessWrite", "venueEmitReport", "venueAnswerProbe"
  )
  // 崩溃环境
  pure val participant_crashEnv = Set("crash")

  action step = {
    nondet ln = LANES.oneOf()
    nondet a = ATTEMPTS.oneOf()
    nondet target = ATTEMPTS.oneOf()
    nondet draft = DRAFTS.oneOf()
    nondet pos = REPORT_POS_IDS.oneOf()
    nondet execOk = Set(true, false).oneOf()
    nondet deliverReceipt = Set(true, false).oneOf()
    nondet barPair = toBarrier.union(Set(("", Set()))).oneOf()
    nondet dispPair = toDispatch.union(Set(("", Set()))).oneOf()
    nondet env = inflightToVenue.union(Set(("", -1, Set()))).oneOf()
    nondet rcpt = inflightReceipts.union(Set(("", "", -1))).oneOf()
    nondet pr = probeReplies.union(Set(("", ""))).oneOf()
    nondet roll = 1.to(12).oneOf()
    val laneOpen = WB::laneClear(wb.attempts, ln)
    val cancelableTargets = wb.attempts.keys().filter(x =>
      WB::isNormal(wb.attempts.get(x)) and isWaitingOn(wb, x)
    )
    nondet cancelTgt = (if (cancelableTargets != Set()) cancelableTargets else ATTEMPTS).oneOf()
    any {
      venueOpenSession(Map(CAP_WRITE -> Reg::CapVerdict_Available)),
      all { roll == 1, venueOpenSession(Map(CAP_WRITE -> Reg::CapVerdict_Unsupported)) },
      all { roll == 2, venueOpenSession(Map()) },
      all { roll == 3, venueCloseSession },
      hubInstallEnvelopeRule,
      venueOpenObsStream,
      all { laneOpen or roll == 10, hubAdmitNormal(a, ln, draft) },
      hubCheckWriteGate(a),
      hubRecordBarrier(barPair._1, barPair._2),
      hubSendToVenue(dispPair._1, dispPair._2),
      hubExpireUnbarriered(a),
      venueProcessWrite(env._1, env._2, env._3, execOk, deliverReceipt),
      venueEmitReport(a, pos),
      hubReceiveReceipt(rcpt._1, rcpt._2, rcpt._3),
      hubReconcileFromObs(pos),
      all { roll == 4, hubProbeVenue(a) },
      venueAnswerProbe(a),
      hubSettleFromProbe(pr._1, pr._2),
      all { (cancelableTargets != Set() and (roll == 8 or roll == 9)) or roll == 11, hubAdmitCancelHead(a, if (cancelableTargets != Set()) cancelTgt else target) },
      all { roll == 5, hubAbandonWaiting(a) },
      all { roll == 6 or roll == 7, hubEpoch < 2, crash },
    }
  }

  // ---------- 性质：写在对外可观察的线上 ----------
  // 屏障先行且至多一次执行：REQ-1：凡进入在途线或外部真值账本的尝试必先落屏障，且同一次尝试绝无并发或重发副本。
  val barrierBeforeSendAndAtMostOnce =
    inflightToVenue.forall(p => isBarriered(wb, p._1) and not(p._1.in(venueTruth.keys()))) and
    venueTruth.keys().forall(a => isBarriered(wb, a)) and
    inflightToVenue.forall(p1 => inflightToVenue.forall(p2 => p1._1 == p2._1 implies p1 == p2))

  // 收敛结果对外部真值零谎报：REQ-1：场所幂等栅栏与外部真值互斥；判为 NotSent 时场所无记录且无在途信封；判为 Absent 时场所绝无记录且已落本地幂等栅栏（迟到写包必被拒收）；判为 Accepted 或 Found 时场所必已执行；判为 Rejected 时场所必为被拒。
  val outcomeHonestToVenueTruth =
    venueFenced.intersect(venueTruth.keys()) == Set() and
    wb.attempts.keys().forall(a =>
      val out = outcomeOf(wb, a)
      all {
        stageIs(wb, a, WB::WriteStage_NotSent) implies
          (not(a.in(venueTruth.keys())) and
           not(inflightToVenue.exists(p => p._1 == a))),
        (out == Some(WB::WriteOutcome_Absent)) implies
          (not(a.in(venueTruth.keys())) and a.in(venueFenced)),
        (out == Some(WB::WriteOutcome_Accepted) or out == Some(WB::WriteOutcome_Found)) implies
          (a.in(venueTruth.keys()) and venueTruth.get(a) == "Executed"),
        (out == Some(WB::WriteOutcome_Rejected)) implies
          (a.in(venueTruth.keys()) and venueTruth.get(a) == "Rejected"),
      }
    )

  // CancelHead 不伪造原单终态：REQ-1：即使撤单尝试获受理，只要原单在外部场所已执行，原单绝不被记为 Absent 或 NotSent。
  val cancelHeadNeverFalsifiesOriginal =
    val targets = cancelTargets(wb)
    targets.keys().forall(c =>
      val orig = targets.get(c)
      (outcomeOf(wb, c) == Some(WB::WriteOutcome_Accepted) and
       orig.in(venueTruth.keys()) and venueTruth.get(orig) == "Executed") implies
        not(outcomeOf(wb, orig) == Some(WB::WriteOutcome_Absent) or stageIs(wb, orig, WB::WriteStage_NotSent))
    )

  // Abandon 诚实归因：REQ-1：放弃等待从不伪造未执行终态，已执行旧单仅能诚实收敛为 Found 或 Accepted，若判为 Absent 必无外部执行且已落幂等栅栏。
  val abandonHonestAttribution =
    wb.attempts.keys().filter(a => isAbandoned(wb, a)).forall(a =>
      val out = outcomeOf(wb, a)
      out != Nil implies (
        ((a.in(venueTruth.keys()) and venueTruth.get(a) == "Executed") implies
          (out == Some(WB::WriteOutcome_Found) or out == Some(WB::WriteOutcome_Accepted))) and
        ((out == Some(WB::WriteOutcome_Absent)) implies
          (not(a.in(venueTruth.keys())) and a.in(venueFenced)))
      )
    )

  // 屏障与场所执行均满足信封、衍生品特殊字段完整性与实传标签投影：REQ-2：凡进入写屏障或外部场所的尝试，必已安装有效信封映射规则且绑定草稿通过锚点与嵌入式衍生品特殊字段校验，且沿凭据线与在途写信封实传的标签集精确等于门禁规则投影结果。
  val barrierEnvelopeAndDerivativeValid =
    wb.attempts.keys().filter(a => isBarriered(wb, a)).union(venueTruth.keys()).forall(a =>
      SRC.in(reg.envelopeRules.keys()) and
      CAP_WRITE.in(reg.envelopeRules.get(SRC).keys()) and
      a.in(attemptDraft.keys()) and
      Env::validateEnvelope(reg.envelopeRules.get(SRC).get(CAP_WRITE), attemptDraft.get(a)) == Env::MappingCheck_EnvelopeValid
    ) and
    toBarrier.union(toDispatch).forall(p =>
      SRC.in(reg.envelopeRules.keys()) and
      CAP_WRITE.in(reg.envelopeRules.get(SRC).keys()) and
      p._1.in(attemptDraft.keys()) and
      p._2 == Env::projectTags(reg.envelopeRules.get(SRC).get(CAP_WRITE), attemptDraft.get(p._1))
    ) and
    inflightToVenue.forall(p =>
      SRC.in(reg.envelopeRules.keys()) and
      CAP_WRITE.in(reg.envelopeRules.get(SRC).keys()) and
      p._1.in(attemptDraft.keys()) and
      p._3 == Env::projectTags(reg.envelopeRules.get(SRC).get(CAP_WRITE), attemptDraft.get(p._1))
    )

  val safety =
    barrierBeforeSendAndAtMostOnce and
    outcomeHonestToVenueTruth and
    cancelHeadNeverFalsifiesOriginal and
    abandonHonestAttribution and
    barrierEnvelopeAndDerivativeValid

  // ---------- 覆盖目标：证明模型确实走到了关键交错 ----------
  // 屏障前崩溃失效为未发出：REQ-1：合法草稿准入未落屏障时发生崩溃，重启后走 expireUnbarriered 记为 NotSent 且场所无执行。
  val witnessCrashBeforeBarrierExpiresNotSent =
    hubEpoch > 0 and
    (not(SRC.in(reg.live.keys())) or reg.live.get(SRC) == Map(CAP_WRITE -> Reg::CapVerdict_Available)) and
    wb.attempts.keys().exists(a =>
      wb.attempts.keys() == Set(a) and
      stageIs(wb, a, WB::WriteStage_NotSent) and
      not(a.in(venueTruth.keys())) and
      a.in(attemptDraft.keys()) and
      attemptDraft.get(a) != DRAFT_DERIV_MISSING
    )
  pure val maxSteps_witnessCrashBeforeBarrierExpiresNotSent = 35

  // 屏障后崩溃凭观察回报归因：REQ-1：落屏障发包后发生崩溃且丢回执，重启后凭观察日志回报归因收敛为 Found。
  val witnessCrashAfterBarrierReconcilesFound =
    hubEpoch > 0 and
    wb.attempts.keys().exists(a =>
      wb.attempts.keys() == Set(a) and
      lastCall == uta_hub_writeBoundary(WB::settleOutcome({ a: a, out: WB::WriteOutcome_Found })) and
      outcomeOf(wb, a) == Some(WB::WriteOutcome_Found) and
      not(isAbandoned(wb, a)) and
      a.in(venueTruth.keys()) and
      venueTruth.get(a) == "Executed" and
      Obs::activeObservations(obs.log, obs.compacted).exists(p => p.in(obsReportPayload.keys()) and obsReportPayload.get(p)._1 == a)
    )
  pure val maxSteps_witnessCrashAfterBarrierReconcilesFound = 50

  // CancelHead 先获受理而原单随后凭回报收敛为已执行：REQ-1：队头未决时发起 CancelHead 先获 Accepted，随后在场所已执行的原单凭观察回报诚实收敛为 Found 而绝不被误判 Absent。
  val witnessCancelHeadAcceptedWhileOriginalExecuted =
    val targets = cancelTargets(wb)
    targets.keys().exists(c =>
      val orig = targets.get(c)
      outcomeOf(wb, c) == Some(WB::WriteOutcome_Accepted) and
      lastCall == uta_hub_writeBoundary(WB::settleOutcome({ a: orig, out: WB::WriteOutcome_Found })) and
      orig.in(venueTruth.keys()) and
      venueTruth.get(orig) == "Executed" and
      outcomeOf(wb, orig) == Some(WB::WriteOutcome_Found) and
      Obs::activeObservations(obs.log, obs.compacted).exists(p => p.in(obsReportPayload.keys()) and obsReportPayload.get(p)._1 == orig)
    )
  pure val maxSteps_witnessCancelHeadAcceptedWhileOriginalExecuted = 90

  // Abandon 释放通道后新单越障推进且旧单迟到归因：REQ-1：旧单放弃等待解除通道阻塞后，同通道第二笔普通单在旧单收敛前成功准入并越过写屏障，旧单随后经观察回报诚实归因为 Found。
  val witnessAbandonUnblocksAndLateReportAttributes =
    wb.attempts.keys().filter(a => isAbandoned(wb, a)).exists(oldA =>
      WB::isNormal(wb.attempts.get(oldA)) and
      lastCall == uta_hub_writeBoundary(WB::settleOutcome({ a: oldA, out: WB::WriteOutcome_Found })) and
      outcomeOf(wb, oldA) == Some(WB::WriteOutcome_Found) and
      Obs::activeObservations(obs.log, obs.compacted).exists(p => p.in(obsReportPayload.keys()) and obsReportPayload.get(p)._1 == oldA) and
      wb.attempts.keys().exists(newA =>
        newA != oldA and
        WB::laneOf(wb.attempts, newA) == WB::laneOf(wb.attempts, oldA) and
        WB::isNormal(wb.attempts.get(newA)) and
        isWaitingOn(wb, newA)
      )
    )
  pure val maxSteps_witnessAbandonUnblocksAndLateReportAttributes = 90

  // 完整衍生品越障执行且缺字段衍生品在可用会话下被门禁精准拒斥：REQ-2：补齐特殊字段的嵌入式衍生品通过门禁落屏障并携带投影标签在场所执行收敛，而在上游在线 Available 状态下漏带特殊字段的衍生品由 checkWriteGate 明确返回 MissingDerivativeField 拒入屏障。
  val witnessEmbeddedDerivativeRejectedWhenMissingFieldAndAcceptedWhenComplete =
    hubEpoch == 0 and
    SRC.in(reg.live.keys()) and
    CAP_WRITE.in(reg.live.get(SRC).keys()) and
    reg.live.get(SRC).get(CAP_WRITE) == Reg::CapVerdict_Available and
    lastCall == uta_hub_integrationRegistry(Reg::checkWriteGate({
      src: SRC,
      req: { cap: CAP_WRITE, draft: DRAFT_DERIV_MISSING },
      result: Reg::GateVerdict_MappingCheck(Env::MappingCheck_MissingDerivativeField),
    })) and
    toExpire.exists(badA =>
      badA.in(attemptDraft.keys()) and
      attemptDraft.get(badA) == DRAFT_DERIV_MISSING and
      not(isBarriered(wb, badA)) and
      not(badA.in(venueTruth.keys()))
    ) and
    wb.attempts.keys().exists(goodA =>
      goodA.in(attemptDraft.keys()) and
      attemptDraft.get(goodA) == DRAFT_DERIV_OK and
      goodA.in(venueTruth.keys()) and
      venueTruth.get(goodA) == "Executed" and
      (outcomeOf(wb, goodA) == Some(WB::WriteOutcome_Accepted) or outcomeOf(wb, goodA) == Some(WB::WriteOutcome_Found))
    )
  pure val maxSteps_witnessEmbeddedDerivativeRejectedWhenMissingFieldAndAcceptedWhenComplete = 65

  // 主动取证先于迟到写包拉闸并诚实收敛为 Absent：REQ-1：已落屏障且发出在途写信封尚未抵达场所时，中枢发起主动取证，场所答复 Absent 并写入本地幂等栅栏 venueFenced，随后迟到在途写包抵达被栅栏拦截不产生外部执行，中枢诚实收敛为 Absent。
  val witnessProbeFencesLateWriteAndSettlesAbsent =
    hubEpoch == 0 and
    wb.attempts.keys().exists(a =>
      a.in(venueFenced) and
      not(a.in(venueTruth.keys())) and
      not(inflightToVenue.exists(p => p._1 == a)) and
      outcomeOf(wb, a) == Some(WB::WriteOutcome_Absent)
    )
  pure val maxSteps_witnessProbeFencesLateWriteAndSettlesAbsent = 50

  // 场所拒单诚实收敛为 Rejected：REQ-1：已越过写屏障发往场所的写尝试遭场所拒绝，中枢诚实收敛为 Rejected。
  val witnessVenueRejectsWriteSettlesRejected =
    wb.attempts.keys().exists(a =>
      a.in(venueTruth.keys()) and
      venueTruth.get(a) == "Rejected" and
      outcomeOf(wb, a) == Some(WB::WriteOutcome_Rejected)
    )
  pure val maxSteps_witnessVenueRejectsWriteSettlesRejected = 45
}
