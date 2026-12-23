// @title: Write Barrier, Crash Recovery and Outcome Attribution
// @hazard: A write leaves before its barrier or executes twice after a crash (REQ-1), an incomplete derivative envelope crosses the barrier (REQ-2), or a cancel or abandon falsifies the outcome of the original write (REQ-1, REQ-3).
// @contracts: uta_hub_integrationRegistry, uta_observationStore, uta_hub_writeBoundary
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

  var reg: Reg::Registry
  var obs: Obs::Journal
  var wb: WB::Boundary

  var hubEpoch: int

  var toCheckGate: Set[WB::AttemptId]
  var toBarrier: Set[(WB::AttemptId, Set[int])]
  var toExpire: Set[WB::AttemptId]
  var toDispatch: Set[(WB::AttemptId, Set[int])]
  var awaitingReceipt: Set[WB::AttemptId]
  var probed: Set[WB::AttemptId]

  var attemptDraft: WB::AttemptId -> Env::EnvelopeDraft

  var inflightToVenue: Set[(WB::AttemptId, int, Set[int])]
  var inflightReceipts: Set[(WB::AttemptId, str, int)]
  var inflightProbes: Set[WB::AttemptId]
  var probeReplies: Set[(WB::AttemptId, str)]

  var venueTruth: WB::AttemptId -> str
  var venueFenced: Set[WB::AttemptId]
  var obsReportPayload: Obs::PosId -> (WB::AttemptId, str)

  var lastCall: Call

  pure def without(m: str -> a, k: str): str -> a =
    m.keys().exclude(Set(k)).mapBy(j => m.get(j))

  pure def attemptOn(s: Set[(WB::AttemptId, Set[int])], a: WB::AttemptId): bool =
    s.exists(p => p._1 == a)

  def streamOpened: bool = Obs::streamEpochs(obs.log, REPORT_STREAM) != Set()

  pure def stageIs(s: WB::Boundary, a: WB::AttemptId, stage: WB::WriteStage): bool =
    a.in(s.attempts.keys()) and s.attempts.get(a).stage == stage
  pure def outcomeOf(s: WB::Boundary, a: WB::AttemptId): Opt[WB::WriteOutcome] =
    if (not(a.in(s.attempts.keys()))) Nil
    else match s.attempts.get(a).stage {
      | WriteStage_Settled(x) => Some(x.outcome)
      | WriteStage_SettledLate(x) => Some(x.outcome)
      | _ => Nil
    }
  pure def isBarriered(s: WB::Boundary, a: WB::AttemptId): bool =
    a.in(s.attempts.keys()) and WB::hasBarrier(s.attempts.get(a))
  pure def isWaitingOn(s: WB::Boundary, a: WB::AttemptId): bool = stageIs(s, a, WB::WriteStage_Waiting)
  pure def isUnsettled(s: WB::Boundary, a: WB::AttemptId): bool =
    isWaitingOn(s, a) or stageIs(s, a, WB::WriteStage_Abandoned)
  pure def isAbandoned(s: WB::Boundary, a: WB::AttemptId): bool =
    a.in(s.attempts.keys()) and
    match s.attempts.get(a).stage {
      | WriteStage_Abandoned => true
      | WriteStage_SettledLate(_) => true
      | _ => false
    }
  pure def cancelTargets(s: WB::Boundary): WB::AttemptId -> WB::AttemptId =
    s.attempts.keys().map(a => match s.attempts.get(a).role {
      | Role_CancelHead(c) => Set((a, c.target))
      | Role_Normal(_) => Set()
    }).flatten().setToMap()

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

  // ---------- contract state updates ----------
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

  pure def retained(e: Obs::Entry): Obs::LogRecord = { entry: e, retention: Obs::Retention_Retained }

  pure def obsAfter(s: Obs::Journal, call: Call): Obs::Journal = match call {
    | uta_observationStore(op) => match op {
        | openEpoch(a) => { ...s, log: s.log.put(a.gapPos, retained(Obs::Entry_Anchor({ stream: a.sk, epoch: a.nextEpoch }))) }
        | appendPlus(a) => { ...s, log: s.log.put(a.pos, retained(Obs::Entry_Plus({ stream: a.sk, epoch: a.epoch }))) }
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
        | recordBarrier(a) => withStage(s, a.a, WB::WriteStage_Waiting)
        | expireUnbarriered(a) => withStage(s, a.a, WB::WriteStage_NotSent)
        | settleOutcome(a) =>
            if (isWaitingOn(s, a.a)) withStage(s, a.a, WB::WriteStage_Settled({ outcome: a.out }))
            else withStage(s, a.a, WB::WriteStage_SettledLate({ outcome: a.out }))
        | abandonWaiting(a) => withStage(s, a.a, WB::WriteStage_Abandoned)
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

  // ---------- upstream session and observations ----------
  // REQ-2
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

  action venueCloseSession: bool = all {
    SRC.in(reg.live.keys()),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_integrationRegistry(Reg::closeSession({ src: SRC }))),
  }

  // REQ-3
  action venueOpenObsStream: bool = all {
    not(GAP_POS.in(obs.log.keys())),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_observationStore(Obs::openEpoch({ sk: REPORT_STREAM, nextEpoch: REPORT_EPOCH, gapPos: GAP_POS }))),
  }

  // ---------- hub: admission, gate, barrier and send ----------
  // REQ-1
  // REQ-2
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

  // REQ-2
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

  // REQ-1
  // REQ-2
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

  // REQ-1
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

  // REQ-1
  // REQ-2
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

  // ---------- venue execution and reports ----------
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

  // REQ-3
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

  // ---------- hub: receipts, reconciliation and probes ----------
  // REQ-1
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

  // REQ-1
  // REQ-3
  action hubReconcileFromObs(pos: Obs::PosId): bool = all {
    pos.in(Obs::activeObservations(obs.log)),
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

  // REQ-1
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

  // ---------- rule installation and queue head control ----------
  // REQ-2
  action hubInstallEnvelopeRule: bool = all {
    not(SRC.in(reg.envelopeRules.keys()) and CAP_WRITE.in(reg.envelopeRules.get(SRC).keys())),
    hubEpoch' = hubEpoch,
    hubWiresUnchanged,
    attemptDraft' = attemptDraft,
    networkWiresUnchanged,
    venueDataUnchanged,
    commit(uta_hub_integrationRegistry(Reg::installEnvelopeRule({ src: SRC, cap: CAP_WRITE, rule: ENV_RULE }))),
  }

  // REQ-1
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

  // REQ-1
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

  // ---------- crash ----------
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

  // ---------- participants ----------
  pure val participant_hub = Set(
    "hubInstallEnvelopeRule", "hubAdmitNormal", "hubAdmitCancelHead", "hubAbandonWaiting",
    "hubCheckWriteGate", "hubRecordBarrier", "hubSendToVenue",
    "hubExpireUnbarriered", "hubReceiveReceipt", "hubReconcileFromObs",
    "hubProbeVenue", "hubSettleFromProbe"
  )
  val epoch_hub = hubEpoch
  pure val participant_venue = Set(
    "venueOpenSession", "venueCloseSession", "venueOpenObsStream",
    "venueProcessWrite", "venueEmitReport", "venueAnswerProbe"
  )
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

  // ---------- safety ----------
  // REQ-1
  val barrierBeforeSendAndAtMostOnce =
    inflightToVenue.forall(p => isBarriered(wb, p._1) and not(p._1.in(venueTruth.keys()))) and
    venueTruth.keys().forall(a => isBarriered(wb, a)) and
    inflightToVenue.forall(p1 => inflightToVenue.forall(p2 => p1._1 == p2._1 implies p1 == p2))

  // REQ-1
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

  // REQ-1
  val cancelHeadNeverFalsifiesOriginal =
    val targets = cancelTargets(wb)
    targets.keys().forall(c =>
      val orig = targets.get(c)
      (outcomeOf(wb, c) == Some(WB::WriteOutcome_Accepted) and
       orig.in(venueTruth.keys()) and venueTruth.get(orig) == "Executed") implies
        not(outcomeOf(wb, orig) == Some(WB::WriteOutcome_Absent) or stageIs(wb, orig, WB::WriteStage_NotSent))
    )

  // REQ-1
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

  // REQ-2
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

  // ---------- witnesses ----------
  // REQ-1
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

  // REQ-1
  val witnessCrashAfterBarrierReconcilesFound =
    hubEpoch > 0 and
    wb.attempts.keys().exists(a =>
      wb.attempts.keys() == Set(a) and
      lastCall == uta_hub_writeBoundary(WB::settleOutcome({ a: a, out: WB::WriteOutcome_Found })) and
      outcomeOf(wb, a) == Some(WB::WriteOutcome_Found) and
      not(isAbandoned(wb, a)) and
      a.in(venueTruth.keys()) and
      venueTruth.get(a) == "Executed" and
      Obs::activeObservations(obs.log).exists(p => p.in(obsReportPayload.keys()) and obsReportPayload.get(p)._1 == a)
    )
  pure val maxSteps_witnessCrashAfterBarrierReconcilesFound = 50

  // REQ-1
  val witnessCancelHeadAcceptedWhileOriginalExecuted =
    val targets = cancelTargets(wb)
    targets.keys().exists(c =>
      val orig = targets.get(c)
      outcomeOf(wb, c) == Some(WB::WriteOutcome_Accepted) and
      lastCall == uta_hub_writeBoundary(WB::settleOutcome({ a: orig, out: WB::WriteOutcome_Found })) and
      orig.in(venueTruth.keys()) and
      venueTruth.get(orig) == "Executed" and
      outcomeOf(wb, orig) == Some(WB::WriteOutcome_Found) and
      Obs::activeObservations(obs.log).exists(p => p.in(obsReportPayload.keys()) and obsReportPayload.get(p)._1 == orig)
    )
  pure val maxSteps_witnessCancelHeadAcceptedWhileOriginalExecuted = 90

  // REQ-1
  val witnessAbandonUnblocksAndLateReportAttributes =
    wb.attempts.keys().filter(a => isAbandoned(wb, a)).exists(oldA =>
      WB::isNormal(wb.attempts.get(oldA)) and
      lastCall == uta_hub_writeBoundary(WB::settleOutcome({ a: oldA, out: WB::WriteOutcome_Found })) and
      outcomeOf(wb, oldA) == Some(WB::WriteOutcome_Found) and
      Obs::activeObservations(obs.log).exists(p => p.in(obsReportPayload.keys()) and obsReportPayload.get(p)._1 == oldA) and
      wb.attempts.keys().exists(newA =>
        newA != oldA and
        WB::laneOf(wb.attempts, newA) == WB::laneOf(wb.attempts, oldA) and
        WB::isNormal(wb.attempts.get(newA)) and
        isWaitingOn(wb, newA)
      )
    )
  pure val maxSteps_witnessAbandonUnblocksAndLateReportAttributes = 90

  // REQ-2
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

  // REQ-1
  val witnessProbeFencesLateWriteAndSettlesAbsent =
    hubEpoch == 0 and
    wb.attempts.keys().exists(a =>
      a.in(venueFenced) and
      not(a.in(venueTruth.keys())) and
      not(inflightToVenue.exists(p => p._1 == a)) and
      outcomeOf(wb, a) == Some(WB::WriteOutcome_Absent)
    )
  pure val maxSteps_witnessProbeFencesLateWriteAndSettlesAbsent = 50

  // REQ-1
  val witnessVenueRejectsWriteSettlesRejected =
    wb.attempts.keys().exists(a =>
      a.in(venueTruth.keys()) and
      venueTruth.get(a) == "Rejected" and
      outcomeOf(wb, a) == Some(WB::WriteOutcome_Rejected)
    )
  pure val maxSteps_witnessVenueRejectsWriteSettlesRejected = 45
}
