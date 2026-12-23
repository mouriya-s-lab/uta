// @title: Delivery Gap, Retraction and Host Replay
// @hazard: A retraction reverses or forges a committed effect (REQ-1), stale output advances a checkpoint across an unacknowledged delivery gap (REQ-3), or a host crash duplicates an effect request (REQ-5).
// @contracts: uta_observationStore, uta_hub_subscriptionDispatcher, uta_hub_programRuntime, uta_hub_effectGateway
module observation_gap_and_retraction {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import hpc_segment as Seg from "../.gen/contract"
  import combinator_algebra as Comb from "../.gen/contract"
  import retractable_delta as Delta from "../.gen/contract"
  import uta_observationStore as Obs from "../.gen/contract"
  import uta_hub_subscriptionDispatcher as SubDisp from "../.gen/contract"
  import uta_hub_programRuntime as ProgRt from "../.gen/contract"
  import uta_hub_effectGateway as EffGw from "../.gen/contract"

  pure val STREAM: str = "s_mkt"
  pure val GAP_POS: Obs::PosId = "gap_mkt"
  pure val SUB: SubDisp::SubId = "sub1"
  pure val PROG: ProgRt::ProgramId = "prog_main"
  pure val EK: Comb::EffectTag = Comb::EffectTag_WriteIntent
  pure val PLUS_POS: Set[Obs::PosId] = Set("p1", "p2", "p3")

  pure val POS_ORD: Obs::PosId -> int = Map(
    "p1" -> 1, "m1" -> 1,
    "p2" -> 2, "m2" -> 2,
    "p3" -> 3, "m3" -> 3
  )

  pure val MINUS_FOR: Obs::PosId -> Obs::PosId = Map(
    "p1" -> "m1", "p2" -> "m2", "p3" -> "m3"
  )

  pure val OBS_CP: Obs::PosId -> ProgRt::Checkpoint = Map(
    "p1" -> "cp_p1", "p2" -> "cp_p2", "p3" -> "cp_p3",
    "m1" -> "cp_m1", "m2" -> "cp_m2", "m3" -> "cp_m3"
  )

  pure val CP_TO_POS: ProgRt::Checkpoint -> Obs::PosId = Map(
    "cp_p1" -> "p1", "cp_p2" -> "p2", "cp_p3" -> "p3",
    "cp_m1" -> "m1", "cp_m2" -> "m2", "cp_m3" -> "m3"
  )

  pure val REQ_FOR: Obs::PosId -> EffGw::ReqId = Map(
    "p1" -> "req_1", "p2" -> "req_2", "p3" -> "req_3"
  )

  pure val REQ_TO_POS: EffGw::ReqId -> Obs::PosId = Map(
    "req_1" -> "p1", "req_2" -> "p2", "req_3" -> "p3"
  )

  pure val PROG_EXPR: Comb::CombExpr = Map(
    0 -> Comb::CombNode_FieldReadNode({ inSlot: 0, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    1 -> Comb::CombNode_CompareNode({ left: 0, right: 0 }),
    2 -> Comb::CombNode_WhenEmitNode({ guard: 1, basisNode: 0, effTag: EK })
  )

  pure val PROG_SPEC: ProgRt::ProgramSpec = {
    bindings: Map(0 -> STREAM),
    expr: PROG_EXPR,
    root: 2,
    env: {
      slotSchemas: Map(0 -> Map(1 -> Seg::ColType_F64)),
      poolMaxRows: Map(),
    },
  }

  pure def derivedStreamsOf(spec: ProgRt::ProgramSpec): Set[str] =
    Comb::foldRequiredSlots(spec.expr, spec.root)
      .filter(s => s.in(spec.bindings.keys()))
      .map(s => spec.bindings.get(s))

  pure def obsPosActiveFor(sd: SubDisp::Dispatch, pos: Obs::PosId): bool =
    SUB.in(sd.subStream.keys()) and
    not(SUB.in(sd.blockedByGap)) and
    SUB.in(sd.cursor.keys()) and
    sd.cursor.get(SUB) == pos

  pure def curCursorOrd(sd: SubDisp::Dispatch): int =
    if (SUB.in(sd.cursor.keys())) POS_ORD.get(sd.cursor.get(SUB)) else 0

  pure def isPlusIn(s: Obs::Journal, pos: Obs::PosId): bool =
    pos.in(s.log.keys()) and
    match s.log.get(pos).entry {
      | Entry_Plus(_) => true
      | _ => false
    }

  // ---------- payload types ----------
  type ObsDelivery = {
    pos: Obs::PosId,
    entry: Obs::Entry,
  }

  type HostOutput = {
    cp: ProgRt::Checkpoint,
    req: Opt[EffGw::ReqId],
    epoch: int,
  }

  type VerifiedEmit = {
    cp: ProgRt::Checkpoint,
    req: EffGw::ReqId,
  }

  pure val DUMMY_OBS: ObsDelivery = { pos: "", entry: Obs::Entry_Minus({ target: "" }) }
  pure val DUMMY_OUT: HostOutput = { cp: "", req: Nil, epoch: -1 }
  pure val DUMMY_EMIT: VerifiedEmit = { cp: "", req: "" }

  var obs: Obs::Journal
  var subDisp: SubDisp::Dispatch
  var effGw: EffGw::Effects
  var progRt: ProgRt::Programs

  var hostEpoch: int
  var obsToHost: Set[ObsDelivery]

  var inflightToHub: Set[HostOutput]
  var toGateway: Set[VerifiedEmit]
  var toCheckpoint: Set[ProgRt::Checkpoint]
  var lastCall: Call

  // ---------- contract state updates ----------
  pure def retained(e: Obs::Entry): Obs::LogRecord = { entry: e, retention: Obs::Retention_Retained }
  pure def withCompacted(lg: Obs::PosId -> Obs::LogRecord, targets: Set[Obs::PosId]): Obs::PosId -> Obs::LogRecord =
    lg.keys().mapBy(p => if (p.in(targets)) { ...lg.get(p), retention: Obs::Retention_Compacted } else lg.get(p))

  pure def obsAfter(s: Obs::Journal, call: Call): Obs::Journal = match call {
    | uta_observationStore(op) => match op {
        | openEpoch(a) => { ...s, log: s.log.put(a.gapPos, retained(Obs::Entry_Anchor({ stream: a.sk, epoch: a.nextEpoch }))) }
        | appendPlus(a) => { ...s, log: s.log.put(a.pos, retained(Obs::Entry_Plus({ stream: a.sk, epoch: a.epoch }))) }
        | appendMinus(a) => { ...s, log: s.log.put(a.minusPos, retained(Obs::Entry_Minus({ target: a.oldPos }))) }
        | pinBasis(a) => { ...s, pins: s.pins.put(a.pid, a.basis) }
        | unpinBasis(a) => { ...s, pins: s.pins.keys().exclude(Set(a.pid)).mapBy(k => s.pins.get(k)) }
        | compactObs(a) => { ...s, log: withCompacted(s.log, a.targets) }
      }
    | _ => s
  }

  pure def subDispAfter(s: SubDisp::Dispatch, call: Call): SubDisp::Dispatch = match call {
    | uta_hub_subscriptionDispatcher(op) => match op {
        | subscribe(a) => { ...s, subStream: s.subStream.put(a.sub, a.sk) }
        | deliverOrGap(a) =>
            if (a.pos.in(a.compacted)) { ...s, blockedByGap: s.blockedByGap.union(Set(a.sub)) }
            else { ...s, cursor: s.cursor.put(a.sub, a.pos) }
        | ackGap(a) => {
            ...s,
            blockedByGap: s.blockedByGap.exclude(Set(a.sub)),
            cursor: s.cursor.put(a.sub, a.resumePos),
          }
      }
    | _ => s
  }

  pure def effGwAfter(s: EffGw::Effects, call: Call): EffGw::Effects = match call {
    | uta_hub_effectGateway(op) => match op {
        | registerKind(a) => { ...s, registered: s.registered.union(Set(a.ek)) }
        | submitRequest(a) => match a.result {
            | SubmitVerdict_Accepted => { ...s, reqs: s.reqs.union(Set(a.req)) }
            | SubmitVerdict_Duplicate => s
            | SubmitVerdict_Unhandled => s
          }
        | completeRequest(a) => { ...s, responses: s.responses.put(a.req, a.out) }
      }
    | _ => s
  }

  pure def progRtAfter(s: ProgRt::Programs, call: Call): ProgRt::Programs = match call {
    | uta_hub_programRuntime(op) => match op {
        | loadProgram(a) => match a.result {
            | FoldVerdict_FoldPassed => {
                programs: s.programs.put(a.p, {
                  streams: derivedStreamsOf(a.spec),
                  effects: Comb::foldDeclaredEffects(a.spec.expr, a.spec.root),
                  checkpoints: Set(),
                  status: ProgRt::ProgramStatus_Running,
                }),
              }
            | FoldVerdict_FoldFailure(_) => s
          }
        | authorizeSubscription(_) => s
        | advanceCheckpoint(a) =>
            val prog = s.programs.get(a.p)
            { programs: s.programs.put(a.p, { ...prog, checkpoints: prog.checkpoints.union(Set(a.nextCp)) }) }
        | emitEffect(_) => s
        | haltProgram(a) => {
            programs: s.programs.put(a.p, { ...s.programs.get(a.p), status: ProgRt::ProgramStatus_Halted }),
          }
      }
    | _ => s
  }

  def activePos: Set[Obs::PosId] = Obs::activeObservations(obs.log)
  def compactedPos: Set[Obs::PosId] = Obs::compactedPositions(obs.log)
  def retractionOf: Obs::PosId -> Obs::PosId = Obs::retractions(obs.log)

  action commit(call: Call): bool = all {
    lastCall' = call,
    obs' = obsAfter(obs, call),
    subDisp' = subDispAfter(subDisp, call),
    effGw' = effGwAfter(effGw, call),
    progRt' = progRtAfter(progRt, call),
  }

  action wiresUnchanged = all {
    hostEpoch' = hostEpoch,
    obsToHost' = obsToHost,
    inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    toCheckpoint' = toCheckpoint,
  }

  action init = all {
    obs' = Obs::initial,
    subDisp' = SubDisp::initial,
    effGw' = EffGw::initial,
    progRt' = ProgRt::initial,
    hostEpoch' = 0,
    obsToHost' = Set(),
    inflightToHub' = Set(),
    toGateway' = Set(),
    toCheckpoint' = Set(),
    lastCall' = NoCall,
  }

  // ---------- upstream: ordered append and prefix compaction ----------
  // REQ-3
  action upstreamOpenEpoch: bool = all {
    not(GAP_POS.in(obs.log.keys())),
    wiresUnchanged,
    commit(uta_observationStore(Obs::openEpoch({ sk: STREAM, nextEpoch: 1, gapPos: GAP_POS }))),
  }

  // REQ-3
  action upstreamAppendPlus(pos: Obs::PosId): bool = all {
    pos.in(PLUS_POS),
    not(pos.in(obs.log.keys())),
    GAP_POS.in(obs.log.keys()),
    PLUS_POS.forall(prev => POS_ORD.get(prev) < POS_ORD.get(pos) implies prev.in(obs.log.keys())),
    wiresUnchanged,
    commit(uta_observationStore(Obs::appendPlus({ sk: STREAM, epoch: 1, pos: pos }))),
  }

  // REQ-1
  action upstreamAppendMinus(oldPos: Obs::PosId): bool = all {
    oldPos.in(PLUS_POS),
    oldPos.in(activePos),
    val minusPos = MINUS_FOR.get(oldPos)
    all {
      not(minusPos.in(obs.log.keys())),
      wiresUnchanged,
      commit(uta_observationStore(Obs::appendMinus({ oldPos: oldPos, minusPos: minusPos }))),
    }
  }

  // REQ-1
  // REQ-3
  action upstreamCompactObs(pos: Obs::PosId): bool = all {
    pos.in(Set("p1", "p2")),
    pos.in(obs.log.keys()),
    not(pos.in(compactedPos)),
    PLUS_POS.forall(prev => POS_ORD.get(prev) < POS_ORD.get(pos) implies prev.in(compactedPos)),
    val m = MINUS_FOR.get(pos)
    val targets = if (m.in(obs.log.keys())) Set(pos, m) else Set(pos)
    val pinned = obs.pins.keys().map(pid => obs.pins.get(pid)).flatten()
    all {
      targets.subseteq(obs.log.keys()),
      Delta::compactionClosed(retractionOf, compactedPos, targets, pinned),
      wiresUnchanged,
      commit(uta_observationStore(Obs::compactObs({ targets: targets }))),
    }
  }

  // ---------- hub: setup, dispatch and gap recovery ----------
  action hubLoadProgram: bool = all {
    not(PROG.in(progRt.programs.keys())),
    val verdict = Comb::runFiveFolds(PROG_SPEC.expr, PROG_SPEC.root, PROG_SPEC.env)
    all {
      wiresUnchanged,
      commit(uta_hub_programRuntime(ProgRt::loadProgram({ p: PROG, spec: PROG_SPEC, result: verdict }))),
    }
  }

  action hubRegisterKind: bool = all {
    not(EK.in(effGw.registered)),
    wiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::registerKind({ ek: EK }))),
  }

  action hubSubscribe: bool = all {
    PROG.in(progRt.programs.keys()),
    STREAM.in(progRt.programs.get(PROG).streams),
    not(SUB.in(subDisp.subStream.keys())),
    wiresUnchanged,
    commit(uta_hub_subscriptionDispatcher(SubDisp::subscribe({ sub: SUB, sk: STREAM }))),
  }

  // REQ-3
  action hubDispatchObs(pos: Obs::PosId): bool = all {
    SUB.in(subDisp.subStream.keys()),
    not(SUB.in(subDisp.blockedByGap)),
    SUB.in(subDisp.cursor.keys()) implies OBS_CP.get(subDisp.cursor.get(SUB)).in(progRt.programs.get(PROG).checkpoints),
    pos.in(obs.log.keys()),
    pos != GAP_POS,
    val curOrd = curCursorOrd(subDisp)
    val behind = pos.in(compactedPos)
    val isNextPlus =
      pos.in(PLUS_POS) and
      POS_ORD.get(pos) > curOrd and
      (behind or pos.in(activePos)) and
      PLUS_POS.forall(mid =>
        (POS_ORD.get(mid) > curOrd and POS_ORD.get(mid) < POS_ORD.get(pos)) implies
          (not(mid.in(compactedPos)) and not(mid.in(activePos)))
      )
    val isCurrentMinus =
      not(behind) and
      pos.in(retractionOf.keys()) and
      POS_ORD.get(pos) == curOrd and
      OBS_CP.get(retractionOf.get(pos)).in(progRt.programs.get(PROG).checkpoints) and
      not(OBS_CP.get(pos).in(progRt.programs.get(PROG).checkpoints))
    all {
      isNextPlus or isCurrentMinus,
      val sig = if (behind) SubDisp::GapSignal_DeliveryGap else SubDisp::GapSignal_Delivered
      all {
        obsToHost' = if (behind) obsToHost else obsToHost.union(Set({ pos: pos, entry: obs.log.get(pos).entry })),
        hostEpoch' = hostEpoch,
        inflightToHub' = inflightToHub,
        toGateway' = toGateway,
        toCheckpoint' = toCheckpoint,
        commit(uta_hub_subscriptionDispatcher(SubDisp::deliverOrGap({
          sub: SUB, pos: pos, compacted: compactedPos, result: sig,
        }))),
      }
    }
  }

  // REQ-3
  action hubAckGap(resumePos: Obs::PosId): bool = all {
    SUB.in(subDisp.blockedByGap),
    resumePos.in(PLUS_POS),
    resumePos.in(activePos),
    POS_ORD.get(resumePos) > curCursorOrd(subDisp),
    compactedPos.forall(c => POS_ORD.get(c) < POS_ORD.get(resumePos)),
    obsToHost' = obsToHost.union(Set({ pos: resumePos, entry: obs.log.get(resumePos).entry })),
    toGateway' = toGateway,
    hostEpoch' = hostEpoch,
    inflightToHub' = inflightToHub,
    toCheckpoint' = toCheckpoint,
    commit(uta_hub_subscriptionDispatcher(SubDisp::ackGap({ sub: SUB, resumePos: resumePos }))),
  }

  // REQ-3
  action hubRedeliverObs: bool = all {
    SUB.in(subDisp.cursor.keys()),
    not(SUB.in(subDisp.blockedByGap)),
    val curPos = subDisp.cursor.get(SUB)
    val behind = curPos.in(compactedPos)
    val sig = if (behind) SubDisp::GapSignal_DeliveryGap else SubDisp::GapSignal_Delivered
    all {
      not(OBS_CP.get(curPos).in(progRt.programs.get(PROG).checkpoints)),
      obsToHost' = if (behind) obsToHost else obsToHost.union(Set({ pos: curPos, entry: obs.log.get(curPos).entry })),
      toGateway' = if (behind) toGateway.filter(v => v.req.in(effGw.reqs)) else toGateway,
      hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub,
      toCheckpoint' = toCheckpoint,
      commit(uta_hub_subscriptionDispatcher(SubDisp::deliverOrGap({
        sub: SUB, pos: curPos, compacted: compactedPos, result: sig,
      }))),
    }
  }

  // ---------- program host evaluation and hub commit ----------
  // REQ-1
  action hostConsumeObs(d: ObsDelivery): bool = all {
    d.in(obsToHost),
    val outMsg: HostOutput = {
      cp: OBS_CP.get(d.pos),
      req: match d.entry {
        | Entry_Plus(_) => Some(REQ_FOR.get(d.pos))
        | _ => Nil
      },
      epoch: hostEpoch,
    }
    all {
      obsToHost' = obsToHost.exclude(Set(d)),
      inflightToHub' = inflightToHub.union(Set(outMsg)),
      hostEpoch' = hostEpoch,
      toGateway' = toGateway,
      toCheckpoint' = toCheckpoint,
      commit(NoCall),
    }
  }

  // REQ-1
  // REQ-3
  action hubVerifyEmit(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.req != Nil,
    m.epoch == hostEpoch,
    not(m.cp.in(progRt.programs.get(PROG).checkpoints)),
    obsPosActiveFor(subDisp, CP_TO_POS.get(m.cp)),
    val reqId = match m.req {
      | Some(r) => r
      | Nil => ""
    }
    all {
      inflightToHub' = inflightToHub.exclude(Set(m)),
      toGateway' = toGateway.union(Set({ cp: m.cp, req: reqId })),
      hostEpoch' = hostEpoch, obsToHost' = obsToHost,
      toCheckpoint' = toCheckpoint,
      commit(uta_hub_programRuntime(ProgRt::emitEffect({ p: PROG, ek: EK }))),
    }
  }

  // REQ-1
  // REQ-5
  action hubSubmitEffect(v: VerifiedEmit): bool = all {
    v.in(toGateway),
    val verdict =
      if (v.req.in(effGw.reqs)) EffGw::SubmitVerdict_Duplicate
      else if (not(EK.in(effGw.registered))) EffGw::SubmitVerdict_Unhandled
      else EffGw::SubmitVerdict_Accepted
    val unhandled = (verdict == EffGw::SubmitVerdict_Unhandled)
    val committed = v.cp.in(progRt.programs.get(PROG).checkpoints)
    all {
      toGateway' = if (unhandled) toGateway else toGateway.exclude(Set(v)),
      toCheckpoint' = if (not(unhandled) and not(committed)) toCheckpoint.union(Set(v.cp)) else toCheckpoint,
      hostEpoch' = hostEpoch, obsToHost' = obsToHost, inflightToHub' = inflightToHub,
      commit(uta_hub_effectGateway(EffGw::submitRequest({ req: v.req, ek: EK, result: verdict }))),
    }
  }

  // REQ-1
  action hubCommitCheckpoint(cp: ProgRt::Checkpoint): bool = all {
    cp.in(toCheckpoint),
    not(cp.in(progRt.programs.get(PROG).checkpoints)),
    toCheckpoint' = toCheckpoint.exclude(Set(cp)),
    hostEpoch' = hostEpoch, obsToHost' = obsToHost, inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: cp }))),
  }

  // REQ-1
  action hubCommitSilent(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.req == Nil,
    m.epoch == hostEpoch,
    not(m.cp.in(progRt.programs.get(PROG).checkpoints)),
    obsPosActiveFor(subDisp, CP_TO_POS.get(m.cp)),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    hostEpoch' = hostEpoch, obsToHost' = obsToHost,
    toGateway' = toGateway, toCheckpoint' = toCheckpoint,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: m.cp }))),
  }

  // REQ-3
  action hubDropObsoleteOutput(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.epoch < hostEpoch or
    not(obsPosActiveFor(subDisp, CP_TO_POS.get(m.cp))) or
    m.cp.in(progRt.programs.get(PROG).checkpoints),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    hostEpoch' = hostEpoch, obsToHost' = obsToHost,
    toGateway' = toGateway, toCheckpoint' = toCheckpoint,
    commit(NoCall),
  }

  // ---------- host crash ----------
  action crashHost = all {
    hostEpoch' = hostEpoch + 1,
    obsToHost' = Set(),
    inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    toCheckpoint' = toCheckpoint,
    commit(NoCall),
  }

  // ---------- participants ----------
  pure val participant_upstream = Set(
    "upstreamOpenEpoch", "upstreamAppendPlus", "upstreamAppendMinus", "upstreamCompactObs"
  )
  pure val participant_hub = Set(
    "hubLoadProgram", "hubRegisterKind", "hubSubscribe",
    "hubDispatchObs", "hubAckGap", "hubRedeliverObs",
    "hubVerifyEmit", "hubSubmitEffect", "hubCommitCheckpoint",
    "hubCommitSilent", "hubDropObsoleteOutput"
  )
  pure val participant_programHost = Set("hostConsumeObs")
  val epoch_programHost = hostEpoch
  pure val participant_crashEnv = Set("crashHost")

  action step = {
    val freePlus = PLUS_POS.exclude(obs.log.keys())
    val netPlus = activePos.intersect(PLUS_POS)
    val liveCompactable = obs.log.keys().exclude(compactedPos).intersect(Set("p1", "p2"))
    val knownPos = obs.log.keys().exclude(Set(GAP_POS))

    nondet posNew = (if (freePlus != Set()) freePlus else Set("")).oneOf()
    nondet posNet = (if (netPlus != Set()) netPlus else Set("")).oneOf()
    nondet posComp = (if (liveCompactable != Set()) liveCompactable else Set("")).oneOf()
    nondet posDisp = (if (knownPos != Set()) knownPos else Set("")).oneOf()
    nondet obsMsg = (if (obsToHost != Set()) obsToHost else Set(DUMMY_OBS)).oneOf()
    nondet outMsg = (if (inflightToHub != Set()) inflightToHub else Set(DUMMY_OUT)).oneOf()
    nondet emitMsg = (if (toGateway != Set()) toGateway else Set(DUMMY_EMIT)).oneOf()
    nondet cpMsg = (if (toCheckpoint != Set()) toCheckpoint else Set("")).oneOf()
    nondet roll = 1.to(8).oneOf()

    any {
      upstreamOpenEpoch,
      upstreamAppendPlus(posNew),
      all { roll <= 3, upstreamAppendMinus(posNet) },
      all { roll <= 3, upstreamCompactObs(posComp) },
      hubLoadProgram,
      all { roll == 1 or toGateway != Set(), hubRegisterKind },
      hubSubscribe,
      hubDispatchObs(posDisp),
      hubAckGap(posNet),
      all { roll <= 3, hostEpoch > 0, hubRedeliverObs },
      hostConsumeObs(obsMsg),
      hubVerifyEmit(outMsg),
      all { EK.in(effGw.registered) or emitMsg.req.in(effGw.reqs) or roll <= 4, hubSubmitEffect(emitMsg) },
      hubCommitCheckpoint(cpMsg),
      hubCommitSilent(outMsg),
      hubDropObsoleteOutput(outMsg),
      all {
        roll <= 3,
        hostEpoch < 2,
        SUB.in(subDisp.cursor.keys()),
        not(OBS_CP.get(subDisp.cursor.get(SUB)).in(progRt.programs.get(PROG).checkpoints)),
        crashHost,
      },
    }
  }

  // ---------- safety ----------
  // REQ-1
  val minusDeltaNeverReversesEffects =
    (PROG.in(progRt.programs.keys()) implies
      PLUS_POS.forall(p =>
        OBS_CP.get(p).in(progRt.programs.get(PROG).checkpoints) implies REQ_FOR.get(p).in(effGw.reqs)
      )) and
    inflightToHub.forall(m =>
      m.req != Nil implies isPlusIn(obs, CP_TO_POS.get(m.cp))
    ) and
    toGateway.forall(v => isPlusIn(obs, CP_TO_POS.get(v.cp))) and
    effGw.reqs.forall(r => isPlusIn(obs, REQ_TO_POS.get(r)))

  // REQ-3
  val noAdvanceAcrossDeliveryGap =
    obsToHost.forall(d => POS_ORD.get(d.pos) <= curCursorOrd(subDisp)) and
    toGateway.forall(v =>
      v.req.in(effGw.reqs) or
      obsPosActiveFor(subDisp, CP_TO_POS.get(v.cp))
    ) and
    (if (SUB.in(subDisp.cursor.keys())) {
      val curOrd = POS_ORD.get(subDisp.cursor.get(SUB))
      all {
        PROG.in(progRt.programs.keys()) implies
          progRt.programs.get(PROG).checkpoints.forall(cp => POS_ORD.get(CP_TO_POS.get(cp)) <= curOrd),
        effGw.reqs.forall(r => POS_ORD.get(REQ_TO_POS.get(r)) <= curOrd),
        toCheckpoint.forall(cp => POS_ORD.get(CP_TO_POS.get(cp)) <= curOrd),
      }
    } else {
      all {
        PROG.in(progRt.programs.keys()) implies progRt.programs.get(PROG).checkpoints == Set(),
        effGw.reqs == Set(),
        toCheckpoint == Set(),
        obsToHost == Set(),
        toGateway == Set(),
      }
    }) and
    match lastCall {
      | uta_hub_subscriptionDispatcher(op) => match op {
          | deliverOrGap(a) => a.compacted == compactedPos
          | ackGap(a) =>
              a.resumePos.in(activePos) and
              compactedPos.forall(c => POS_ORD.get(c) < POS_ORD.get(a.resumePos))
          | _ => true
        }
      | uta_hub_effectGateway(op) => match op {
          | submitRequest(a) =>
              a.result == EffGw::SubmitVerdict_Accepted implies obsPosActiveFor(subDisp, REQ_TO_POS.get(a.req))
          | _ => true
        }
      | uta_hub_programRuntime(op) => match op {
          | advanceCheckpoint(a) =>
              CP_TO_POS.get(a.nextCp).in(retractionOf.keys()) implies
                obsPosActiveFor(subDisp, CP_TO_POS.get(a.nextCp))
          | _ => true
        }
      | _ => true
    }

  // REQ-1
  // REQ-5
  val idempotentReplayAndCommitOrder =
    effGw.reqs.forall(r =>
      EK.in(effGw.registered) and
      PROG.in(progRt.programs.keys()) and
      (OBS_CP.get(REQ_TO_POS.get(r)).in(progRt.programs.get(PROG).checkpoints) or
       OBS_CP.get(REQ_TO_POS.get(r)).in(toCheckpoint))
    ) and
    toCheckpoint.forall(cp => REQ_FOR.get(CP_TO_POS.get(cp)).in(effGw.reqs))

  val safety =
    minusDeltaNeverReversesEffects and
    noAdvanceAcrossDeliveryGap and
    idempotentReplayAndCommitOrder

  // ---------- witnesses ----------
  // REQ-1
  // REQ-5
  val witnessCrashAndIdempotentReplay =
    hostEpoch > 0 and
    PROG.in(progRt.programs.keys()) and
    effGw.reqs.exists(r =>
      not(OBS_CP.get(REQ_TO_POS.get(r)).in(progRt.programs.get(PROG).checkpoints)) and
      lastCall == uta_hub_effectGateway(EffGw::submitRequest({
        req: r,
        ek: EK,
        result: EffGw::SubmitVerdict_Duplicate,
      }))
    )
  pure val maxSteps_witnessCrashAndIdempotentReplay = 40

  // REQ-3
  val witnessDeliveryGapBlocksAndRecovers =
    SUB.in(subDisp.cursor.keys()) and
    not(SUB.in(subDisp.blockedByGap)) and
    PROG.in(progRt.programs.keys()) and
    OBS_CP.get(subDisp.cursor.get(SUB)).in(progRt.programs.get(PROG).checkpoints) and
    compactedPos.exists(gapPos =>
      gapPos.in(PLUS_POS) and
      not(MINUS_FOR.get(gapPos).in(retractionOf.keys())) and
      POS_ORD.get(gapPos) < POS_ORD.get(subDisp.cursor.get(SUB)) and
      not(OBS_CP.get(gapPos).in(progRt.programs.get(PROG).checkpoints))
    )
  pure val maxSteps_witnessDeliveryGapBlocksAndRecovers = 40

  // REQ-3
  val witnessLateOutputAcrossGapRecovery =
    SUB.in(subDisp.cursor.keys()) and
    not(SUB.in(subDisp.blockedByGap)) and
    PROG.in(progRt.programs.keys()) and
    progRt.programs.get(PROG).checkpoints == Set() and
    inflightToHub.exists(m =>
      m.epoch < hostEpoch and
      CP_TO_POS.get(m.cp).in(compactedPos) and
      POS_ORD.get(CP_TO_POS.get(m.cp)) < POS_ORD.get(subDisp.cursor.get(SUB))
    )
  pure val maxSteps_witnessLateOutputAcrossGapRecovery = 45

  // REQ-1
  // REQ-5
  val witnessUnhandledEffectDeferredOnToGateway =
    match lastCall {
      | uta_hub_effectGateway(op) => match op {
          | submitRequest(a) =>
              a.result == EffGw::SubmitVerdict_Unhandled and
              not(EK.in(effGw.registered)) and
              not(a.req.in(effGw.reqs)) and
              toGateway.exists(v =>
                v.req == a.req and
                not(v.cp.in(toCheckpoint)) and
                not(v.cp.in(progRt.programs.get(PROG).checkpoints))
              )
          | _ => false
        }
      | _ => false
    }
  pure val maxSteps_witnessUnhandledEffectDeferredOnToGateway = 35

  // REQ-1
  val witnessMinusDeltaDoesNotUndoEffect =
    PROG.in(progRt.programs.keys()) and
    effGw.reqs.exists(r =>
      val p = REQ_TO_POS.get(r)
      OBS_CP.get(p).in(progRt.programs.get(PROG).checkpoints) and
      retractionOf.keys().exists(m =>
        retractionOf.get(m) == p and
        OBS_CP.get(m).in(progRt.programs.get(PROG).checkpoints) and
        lastCall == uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: OBS_CP.get(m) }))
      )
    )
  pure val maxSteps_witnessMinusDeltaDoesNotUndoEffect = 45
}
