// @title: Clockless Async Injection, Late Registration and Halt
// @hazard: A request without a registered handler is checkpointed or lost, a host crash replays one checkpoint into two effects (REQ-5), or a halted program leaves queued commits or accepts late output (REQ-1).
// @contracts: uta_hub_programRuntime, uta_hub_effectGateway
module async_injection_and_halt {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import hpc_segment as Seg from "../.gen/contract"
  import combinator_algebra as Comb from "../.gen/contract"
  import uta_hub_programRuntime as ProgRt from "../.gen/contract"
  import uta_hub_effectGateway as EffGw from "../.gen/contract"

  pure val PROG: ProgRt::ProgramId = "prog_main"
  pure val TRIGGERS: Set[str] = Set("t1", "t2")

  pure val EK_EXPIRE: Comb::EffectTag = Comb::EffectTag_ExpireTimer
  pure val EK_RETURN_TO_AGENT: Comb::EffectTag = Comb::EffectTag_ReturnToAgent
  pure val EK_WRITE_INTENT: Comb::EffectTag = Comb::EffectTag_WriteIntent
  pure val EFFECT_TAGS: Set[Comb::EffectTag] = Set(EK_EXPIRE, EK_RETURN_TO_AGENT, EK_WRITE_INTENT)
  pure val REQ_OUTCOMES: Set[EffGw::ReqOutcome] = Set(EffGw::ReqOutcome_Completed, EffGw::ReqOutcome_Rejected)

  pure val PROG_EXPR: Comb::CombExpr = Map(
    0 -> Comb::CombNode_FieldReadNode({ inSlot: 0, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    1 -> Comb::CombNode_CompareNode({ left: 0, right: 0 }),
    2 -> Comb::CombNode_WhenEmitNode({ guard: 1, basisNode: 0, effTag: EK_EXPIRE }),
    3 -> Comb::CombNode_ChainOnDoneNode({ prevAction: 2, nextTag: EK_RETURN_TO_AGENT }),
    4 -> Comb::CombNode_ChainOnDoneNode({ prevAction: 3, nextTag: EK_WRITE_INTENT })
  )

  pure val PROG_SPEC: ProgRt::ProgramSpec = {
    bindings: Map(0 -> "s_mkt"),
    expr: PROG_EXPR,
    root: 4,
    env: {
      slotSchemas: Map(0 -> Map(1 -> Seg::ColType_F64)),
      poolMaxRows: Map(),
    },
  }

  pure val TRIGGER_CP: str -> ProgRt::Checkpoint = Map("t1" -> "cp_t1", "t2" -> "cp_t2")
  pure val TIMER_REQ: str -> EffGw::ReqId = Map("t1" -> "req_exp_1", "t2" -> "req_exp_2")
  pure val TIMER_DONE_CP: EffGw::ReqId -> ProgRt::Checkpoint = Map("req_exp_1" -> "cp_exp_1", "req_exp_2" -> "cp_exp_2")
  pure val AI_REQ_AFTER: EffGw::ReqId -> EffGw::ReqId = Map("req_exp_1" -> "req_ai_1", "req_exp_2" -> "req_ai_2")
  pure val AI_DONE_CP: EffGw::ReqId -> ProgRt::Checkpoint = Map("req_ai_1" -> "cp_ai_1", "req_ai_2" -> "cp_ai_2")
  pure val WRITE_REQ_AFTER: EffGw::ReqId -> EffGw::ReqId = Map("req_ai_1" -> "req_wrt_1", "req_ai_2" -> "req_wrt_2")

  pure def derivedStreamsOf(spec: ProgRt::ProgramSpec): Set[str] =
    Comb::foldRequiredSlots(spec.expr, spec.root)
      .filter(s => s.in(spec.bindings.keys()))
      .map(s => spec.bindings.get(s))

  // ---------- payload types ----------
  type RespDelivery = {
    req: EffGw::ReqId,
    ek: Comb::EffectTag,
    out: EffGw::ReqOutcome,
  }

  type PendingEff = {
    req: EffGw::ReqId,
    ek: Comb::EffectTag,
  }

  type HostOutput = {
    cp: ProgRt::Checkpoint,
    eff: Opt[PendingEff],
  }

  type VerifiedEmit = {
    cp: ProgRt::Checkpoint,
    req: EffGw::ReqId,
    ek: Comb::EffectTag,
  }

  type ReqMeta = {
    cp: ProgRt::Checkpoint,
    ek: Comb::EffectTag,
  }

  pure val DUMMY_RESP: RespDelivery = { req: "", ek: EK_EXPIRE, out: EffGw::ReqOutcome_Rejected }
  pure val DUMMY_OUT: HostOutput = { cp: "", eff: Nil }
  pure val DUMMY_EMIT: VerifiedEmit = { cp: "", req: "", ek: EK_EXPIRE }

  var effGw: EffGw::Effects
  var progRt: ProgRt::Programs

  var hostEpoch: int
  var triggerToHost: Set[str]
  var respToHost: Set[RespDelivery]

  var triggerSentEpoch: str -> int
  var respSentEpoch: EffGw::ReqId -> int
  var inflightToHub: Set[HostOutput]
  var toGateway: Set[VerifiedEmit]
  var toCheckpoint: Set[ProgRt::Checkpoint]
  var reqBinding: EffGw::ReqId -> ReqMeta
  var timerQueue: Set[EffGw::ReqId]
  var aiQueue: Set[EffGw::ReqId]
  var tradeQueue: Set[EffGw::ReqId]
  var lastCall: Call

  // ---------- contract state updates ----------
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

  def progHalted: bool =
    PROG.in(progRt.programs.keys()) and progRt.programs.get(PROG).status == ProgRt::ProgramStatus_Halted

  action commit(call: Call): bool = all {
    lastCall' = call,
    effGw' = effGwAfter(effGw, call),
    progRt' = progRtAfter(progRt, call),
  }

  action hostWiresUnchanged = all {
    hostEpoch' = hostEpoch,
    triggerToHost' = triggerToHost,
    respToHost' = respToHost,
  }

  action dispatchWiresUnchanged = all {
    triggerSentEpoch' = triggerSentEpoch,
    respSentEpoch' = respSentEpoch,
  }

  action commitWiresUnchanged = all {
    inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    toCheckpoint' = toCheckpoint,
    reqBinding' = reqBinding,
  }

  action queuesUnchanged = all {
    timerQueue' = timerQueue,
    aiQueue' = aiQueue,
    tradeQueue' = tradeQueue,
  }

  action init = all {
    effGw' = EffGw::initial,
    progRt' = ProgRt::initial,
    hostEpoch' = 0,
    triggerToHost' = Set(),
    respToHost' = Set(),
    triggerSentEpoch' = Map(),
    respSentEpoch' = Map(),
    inflightToHub' = Set(),
    toGateway' = Set(),
    toCheckpoint' = Set(),
    reqBinding' = Map(),
    timerQueue' = Set(),
    aiQueue' = Set(),
    tradeQueue' = Set(),
    lastCall' = NoCall,
  }

  // ---------- hub: load, register, dispatch, commit ----------
  action hubLoadProgram: bool = all {
    not(PROG.in(progRt.programs.keys())),
    val verdict = Comb::runFiveFolds(PROG_SPEC.expr, PROG_SPEC.root, PROG_SPEC.env)
    all {
      hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged, queuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::loadProgram({ p: PROG, spec: PROG_SPEC, result: verdict }))),
    }
  }

  // REQ-5
  action hubRegisterKind(ek: Comb::EffectTag): bool = all {
    ek.in(EFFECT_TAGS),
    not(ek.in(effGw.registered)),
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged, queuesUnchanged,
    commit(uta_hub_effectGateway(EffGw::registerKind({ ek: ek }))),
  }

  // REQ-5
  action hubDispatchTrigger(t: str): bool = all {
    t.in(TRIGGERS),
    PROG.in(progRt.programs.keys()),
    not(progHalted),
    not(TRIGGER_CP.get(t).in(progRt.programs.get(PROG).checkpoints)),
    not(t.in(triggerSentEpoch.keys())) or triggerSentEpoch.get(t) < hostEpoch,
    triggerSentEpoch' = triggerSentEpoch.put(t, hostEpoch),
    respSentEpoch' = respSentEpoch,
    triggerToHost' = triggerToHost.union(Set(t)),
    hostEpoch' = hostEpoch, respToHost' = respToHost,
    commitWiresUnchanged, queuesUnchanged,
    commit(NoCall),
  }

  // REQ-1
  // REQ-5
  action hubVerifyEmit(m: HostOutput): bool = all {
    m.in(inflightToHub),
    not(progHalted),
    m.eff != Nil,
    val e = match m.eff {
      | Some(x) => x
      | Nil => { req: "", ek: EK_EXPIRE }
    }
    all {
      PROG.in(progRt.programs.keys()),
      e.ek.in(progRt.programs.get(PROG).effects),
      inflightToHub' = inflightToHub.exclude(Set(m)),
      toGateway' = toGateway.union(Set({ cp: m.cp, req: e.req, ek: e.ek })),
      toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
      hostWiresUnchanged, dispatchWiresUnchanged, queuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::emitEffect({ p: PROG, ek: e.ek }))),
    }
  }

  // REQ-1
  // REQ-5
  action hubSubmitEffect(v: VerifiedEmit): bool = all {
    v.in(toGateway),
    not(progHalted),
    val verdict =
      if (v.req.in(effGw.reqs)) EffGw::SubmitVerdict_Duplicate
      else if (not(v.ek.in(effGw.registered))) EffGw::SubmitVerdict_Unhandled
      else EffGw::SubmitVerdict_Accepted
    val accepted = (verdict == EffGw::SubmitVerdict_Accepted)
    val unhandled = (verdict == EffGw::SubmitVerdict_Unhandled)
    val committed = v.cp.in(progRt.programs.get(PROG).checkpoints)
    all {
      toGateway' = if (unhandled) toGateway else toGateway.exclude(Set(v)),
      toCheckpoint' = if (not(unhandled) and not(committed)) toCheckpoint.union(Set(v.cp)) else toCheckpoint,
      reqBinding' = if (accepted) reqBinding.put(v.req, { cp: v.cp, ek: v.ek }) else reqBinding,
      timerQueue' = if (accepted and v.ek == EK_EXPIRE) timerQueue.union(Set(v.req)) else timerQueue,
      aiQueue' = if (accepted and v.ek == EK_RETURN_TO_AGENT) aiQueue.union(Set(v.req)) else aiQueue,
      tradeQueue' = if (accepted and v.ek == EK_WRITE_INTENT) tradeQueue.union(Set(v.req)) else tradeQueue,
      inflightToHub' = inflightToHub,
      hostWiresUnchanged, dispatchWiresUnchanged,
      commit(uta_hub_effectGateway(EffGw::submitRequest({ req: v.req, ek: v.ek, result: verdict }))),
    }
  }

  // REQ-1
  // REQ-5
  action hubCommitCheckpoint(cp: ProgRt::Checkpoint): bool = all {
    cp.in(toCheckpoint),
    not(progHalted),
    not(cp.in(progRt.programs.get(PROG).checkpoints)),
    toCheckpoint' = toCheckpoint.exclude(Set(cp)),
    inflightToHub' = inflightToHub, toGateway' = toGateway, reqBinding' = reqBinding,
    hostWiresUnchanged, dispatchWiresUnchanged, queuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: cp }))),
  }

  // REQ-1
  action hubCommitSilent(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.eff == Nil,
    not(progHalted),
    not(m.cp.in(progRt.programs.get(PROG).checkpoints)),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    toGateway' = toGateway, toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
    hostWiresUnchanged, dispatchWiresUnchanged, queuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: m.cp }))),
  }

  // REQ-1
  action hubDropHaltedOutput(m: HostOutput): bool = all {
    m.in(inflightToHub),
    progHalted or (m.eff == Nil and m.cp.in(progRt.programs.get(PROG).checkpoints)),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    toGateway' = toGateway, toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
    hostWiresUnchanged, dispatchWiresUnchanged, queuesUnchanged,
    commit(NoCall),
  }

  // REQ-1
  // REQ-5
  action hubDeliverResponse(req: EffGw::ReqId): bool = all {
    req.in(effGw.responses.keys()),
    req.in(reqBinding.keys()),
    val b = reqBinding.get(req)
    all {
      b.ek.in(Set(EK_EXPIRE, EK_RETURN_TO_AGENT)),
      not(progHalted),
      b.cp.in(progRt.programs.get(PROG).checkpoints),
      val nextCp = if (b.ek == EK_EXPIRE) TIMER_DONE_CP.get(req) else AI_DONE_CP.get(req)
      all {
        not(nextCp.in(progRt.programs.get(PROG).checkpoints)),
        not(req.in(respSentEpoch.keys())) or respSentEpoch.get(req) < hostEpoch,
        respSentEpoch' = respSentEpoch.put(req, hostEpoch),
        triggerSentEpoch' = triggerSentEpoch,
        respToHost' = respToHost.union(Set({ req: req, ek: b.ek, out: effGw.responses.get(req) })),
        hostEpoch' = hostEpoch, triggerToHost' = triggerToHost,
        commitWiresUnchanged, queuesUnchanged,
        commit(NoCall),
      }
    }
  }

  action hubCompleteWriteIntent(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(tradeQueue),
    not(req.in(effGw.responses.keys())),
    tradeQueue' = tradeQueue.exclude(Set(req)),
    timerQueue' = timerQueue, aiQueue' = aiQueue,
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // REQ-1
  action hubHaltProgram: bool = all {
    PROG.in(progRt.programs.keys()),
    not(progHalted),
    toGateway' = Set(),
    toCheckpoint' = Set(),
    inflightToHub' = inflightToHub, reqBinding' = reqBinding,
    hostWiresUnchanged, dispatchWiresUnchanged, queuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::haltProgram({ p: PROG }))),
  }

  // ---------- program host: clockless evaluation ----------
  // REQ-1
  // REQ-5
  action hostConsumeTrigger(t: str): bool = all {
    t.in(triggerToHost),
    triggerToHost' = triggerToHost.exclude(Set(t)),
    respToHost' = respToHost, hostEpoch' = hostEpoch,
    inflightToHub' = inflightToHub.union(Set({
      cp: TRIGGER_CP.get(t),
      eff: Some({ req: TIMER_REQ.get(t), ek: EK_EXPIRE }),
    })),
    toGateway' = toGateway, toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
    dispatchWiresUnchanged, queuesUnchanged,
    commit(NoCall),
  }

  // REQ-1
  // REQ-5
  action hostConsumeResponse(r: RespDelivery): bool = all {
    r.in(respToHost),
    val cp = if (r.ek == EK_EXPIRE) TIMER_DONE_CP.get(r.req) else AI_DONE_CP.get(r.req)
    val effOpt: Opt[PendingEff] =
      if (r.out != EffGw::ReqOutcome_Completed) Nil
      else if (r.ek == EK_EXPIRE) Some({ req: AI_REQ_AFTER.get(r.req), ek: EK_RETURN_TO_AGENT })
      else Some({ req: WRITE_REQ_AFTER.get(r.req), ek: EK_WRITE_INTENT })
    all {
      respToHost' = respToHost.exclude(Set(r)),
      triggerToHost' = triggerToHost, hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub.union(Set({ cp: cp, eff: effOpt })),
      toGateway' = toGateway, toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
      dispatchWiresUnchanged, queuesUnchanged,
      commit(NoCall),
    }
  }

  // ---------- async injection and crash ----------
  // REQ-1
  // REQ-5
  action clockInjectExpire(req: EffGw::ReqId): bool = all {
    req.in(timerQueue),
    not(req.in(effGw.responses.keys())),
    timerQueue' = timerQueue.exclude(Set(req)),
    aiQueue' = aiQueue, tradeQueue' = tradeQueue,
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: EffGw::ReqOutcome_Completed }))),
  }

  // REQ-1
  // REQ-5
  action aiInjectReply(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(aiQueue),
    not(req.in(effGw.responses.keys())),
    aiQueue' = aiQueue.exclude(Set(req)),
    timerQueue' = timerQueue, tradeQueue' = tradeQueue,
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  action crashHost = all {
    hostEpoch' = hostEpoch + 1,
    triggerToHost' = Set(),
    respToHost' = Set(),
    dispatchWiresUnchanged, commitWiresUnchanged, queuesUnchanged,
    commit(NoCall),
  }

  // ---------- participants ----------
  pure val participant_hub = Set(
    "hubLoadProgram", "hubRegisterKind", "hubDispatchTrigger",
    "hubVerifyEmit", "hubSubmitEffect", "hubCommitCheckpoint",
    "hubCommitSilent", "hubDropHaltedOutput", "hubDeliverResponse",
    "hubCompleteWriteIntent", "hubHaltProgram"
  )
  pure val participant_programHost = Set("hostConsumeTrigger", "hostConsumeResponse")
  val epoch_programHost = hostEpoch
  pure val participant_clock = Set("clockInjectExpire")
  pure val participant_aiResponder = Set("aiInjectReply")
  pure val participant_crashEnv = Set("crashHost")

  action step = {
    val unregKinds = EFFECT_TAGS.exclude(effGw.registered)
    val doneReqs = effGw.responses.keys()

    nondet ekReg = (if (unregKinds != Set()) unregKinds else Set(EK_EXPIRE)).oneOf()
    nondet trig = TRIGGERS.oneOf()
    nondet trigMsg = (if (triggerToHost != Set()) triggerToHost else Set("")).oneOf()
    nondet respMsg = (if (respToHost != Set()) respToHost else Set(DUMMY_RESP)).oneOf()
    nondet outMsg = (if (inflightToHub != Set()) inflightToHub else Set(DUMMY_OUT)).oneOf()
    nondet emitMsg = (if (toGateway != Set()) toGateway else Set(DUMMY_EMIT)).oneOf()
    nondet cpMsg = (if (toCheckpoint != Set()) toCheckpoint else Set("")).oneOf()
    nondet doneReq = (if (doneReqs != Set()) doneReqs else Set("")).oneOf()
    nondet timerReq = (if (timerQueue != Set()) timerQueue else Set("")).oneOf()
    nondet aiReq = (if (aiQueue != Set()) aiQueue else Set("")).oneOf()
    nondet tradeReq = (if (tradeQueue != Set()) tradeQueue else Set("")).oneOf()
    nondet reqOut = REQ_OUTCOMES.oneOf()
    nondet roll = 1.to(10).oneOf()

    any {
      hubLoadProgram,
      all { roll <= 4 or toGateway.exists(v => v.ek == ekReg), hubRegisterKind(ekReg) },
      hubDispatchTrigger(trig),
      hostConsumeTrigger(trigMsg),
      hostConsumeResponse(respMsg),
      hubVerifyEmit(outMsg),
      all { emitMsg.ek.in(effGw.registered) or emitMsg.req.in(effGw.reqs) or roll <= 4, hubSubmitEffect(emitMsg) },
      hubCommitCheckpoint(cpMsg),
      hubCommitSilent(outMsg),
      hubDropHaltedOutput(outMsg),
      hubDeliverResponse(doneReq),
      hubCompleteWriteIntent(tradeReq, reqOut),
      clockInjectExpire(timerReq),
      aiInjectReply(aiReq, reqOut),
      all { roll == 10, PROG.in(progRt.programs.keys()), hubHaltProgram },
      all { roll <= 2, hostEpoch < 2, crashHost },
    }
  }

  // ---------- safety ----------
  // REQ-1
  // REQ-5
  val validRegisteredEffectsAndCleanHalt =
    reqBinding.keys() == effGw.reqs and
    effGw.reqs.forall(r =>
      PROG.in(progRt.programs.keys()) and
      reqBinding.get(r).ek.in(progRt.programs.get(PROG).effects) and
      reqBinding.get(r).ek.in(effGw.registered) and
      (progHalted or
       reqBinding.get(r).cp.in(progRt.programs.get(PROG).checkpoints) or
       reqBinding.get(r).cp.in(toCheckpoint))
    ) and
    toCheckpoint.forall(cp =>
      effGw.reqs.exists(r => r.in(reqBinding.keys()) and reqBinding.get(r).cp == cp)
    ) and
    (PROG.in(progRt.programs.keys()) implies
      progRt.programs.get(PROG).checkpoints.forall(cp =>
        effGw.reqs.exists(r => r.in(reqBinding.keys()) and reqBinding.get(r).cp == cp) or
        effGw.responses.keys().exists(r =>
          r.in(reqBinding.keys()) and
          effGw.responses.get(r) == EffGw::ReqOutcome_Rejected and
          ((reqBinding.get(r).ek == EK_EXPIRE and TIMER_DONE_CP.get(r) == cp) or
           (reqBinding.get(r).ek == EK_RETURN_TO_AGENT and AI_DONE_CP.get(r) == cp))
        )
      )) and
    (progHalted implies (
      toGateway == Set() and
      toCheckpoint == Set() and
      match lastCall {
        | uta_hub_effectGateway(op) => match op {
            | submitRequest(_) => false
            | _ => true
          }
        | _ => true
      }
    ))

  // REQ-1
  // REQ-5
  val deterministicCheckpointAndSingleResponse =
    effGw.reqs.forall(r1 => effGw.reqs.forall(r2 =>
      (r1.in(reqBinding.keys()) and r2.in(reqBinding.keys()) and
       reqBinding.get(r1).cp == reqBinding.get(r2).cp) implies r1 == r2
    )) and
    effGw.responses.keys().forall(r =>
      r.in(reqBinding.keys()) and
      not(r.in(timerQueue)) and
      not(r.in(aiQueue)) and
      not(r.in(tradeQueue))
    )

  val safety =
    validRegisteredEffectsAndCleanHalt and
    deterministicCheckpointAndSingleResponse

  // ---------- witnesses ----------
  // REQ-1
  // REQ-5
  val witnessFullAsyncChainCompletes = TRIGGERS.exists(t =>
    val timerReq = TIMER_REQ.get(t)
    val aiReq = AI_REQ_AFTER.get(timerReq)
    val writeReq = WRITE_REQ_AFTER.get(aiReq)
    PROG.in(progRt.programs.keys()) and
    AI_DONE_CP.get(aiReq).in(progRt.programs.get(PROG).checkpoints) and
    timerReq.in(effGw.responses.keys()) and
    effGw.responses.get(timerReq) == EffGw::ReqOutcome_Completed and
    aiReq.in(effGw.responses.keys()) and
    effGw.responses.get(aiReq) == EffGw::ReqOutcome_Completed and
    writeReq.in(effGw.responses.keys()) and
    effGw.responses.get(writeReq) == EffGw::ReqOutcome_Completed
  )
  pure val maxSteps_witnessFullAsyncChainCompletes = 45

  // REQ-1
  // REQ-5
  val witnessAiRejectionCommitsSilently = TRIGGERS.exists(t =>
    val aiReq = AI_REQ_AFTER.get(TIMER_REQ.get(t))
    val writeReq = WRITE_REQ_AFTER.get(aiReq)
    aiReq.in(effGw.responses.keys()) and
    effGw.responses.get(aiReq) == EffGw::ReqOutcome_Rejected and
    not(writeReq.in(effGw.reqs)) and
    PROG.in(progRt.programs.keys()) and
    AI_DONE_CP.get(aiReq).in(progRt.programs.get(PROG).checkpoints) and
    lastCall == uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: AI_DONE_CP.get(aiReq) }))
  )
  pure val maxSteps_witnessAiRejectionCommitsSilently = 45

  // REQ-1
  // REQ-5
  val witnessUnhandledEffectDeferredOnToGateway =
    match lastCall {
      | uta_hub_effectGateway(op) => match op {
          | submitRequest(a) =>
              a.result == EffGw::SubmitVerdict_Unhandled and
              not(a.ek.in(effGw.registered)) and
              not(a.req.in(effGw.reqs)) and
              toGateway.exists(v =>
                v.req == a.req and
                v.ek == a.ek and
                not(v.cp.in(toCheckpoint)) and
                not(v.cp.in(progRt.programs.get(PROG).checkpoints))
              )
          | _ => false
        }
      | _ => false
    }
  pure val maxSteps_witnessUnhandledEffectDeferredOnToGateway = 35

  // REQ-1
  // REQ-5
  val witnessCrashAndIdempotentReplay =
    hostEpoch > 0 and
    effGw.reqs.exists(r =>
      r.in(reqBinding.keys()) and
      lastCall == uta_hub_effectGateway(EffGw::submitRequest({
        req: r,
        ek: reqBinding.get(r).ek,
        result: EffGw::SubmitVerdict_Duplicate,
      }))
    )
  pure val maxSteps_witnessCrashAndIdempotentReplay = 40

  // REQ-1
  val witnessProgramHaltsCleanly =
    progHalted and
    lastCall == uta_hub_programRuntime(ProgRt::haltProgram({ p: PROG })) and
    PROG.in(progRt.programs.keys()) and
    progRt.programs.get(PROG).checkpoints != Set() and
    effGw.reqs.exists(r => not(reqBinding.get(r).cp.in(progRt.programs.get(PROG).checkpoints))) and
    inflightToHub != Set() and
    toGateway == Set() and
    toCheckpoint == Set()
  pure val maxSteps_witnessProgramHaltsCleanly = 45

  // REQ-1
  val witnessLateOutputDroppedAfterHalt =
    hostEpoch == 0 and
    progHalted and
    lastCall == NoCall and
    inflightToHub == Set() and
    toGateway == Set() and
    toCheckpoint == Set() and
    triggerToHost == Set() and
    respToHost == Set() and
    effGw.reqs != Set()
  pure val maxSteps_witnessLateOutputDroppedAfterHalt = 45
}
