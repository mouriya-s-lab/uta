// 标题：无时钟异步时点注入、延迟注册与运行期停机收束
// 担心：在无物理墙钟的隔离程序宿主中，盯盘程序把定时到期 ExpireTimer 与 AI 异步回复 ReturnToAgent 作为任意时点注入的效应消费并链式推进 WriteIntent，叠加效应处理器延迟注册（Unhandled）、宿主崩溃重启以及运行中随时停机（haltProgram）时，未注册请求被提前落点或丢失、崩溃重投造成同一逻辑检查点效应裂变、或停机后残留未提交队列并放行迟到在途产出（REQ-1、REQ-5）。
// 盒子：中枢引擎 hub、隔离程序宿主 programHost（按 hostEpoch 崩溃重启）、定时注入器 clock、AI 异步回复器 aiResponder、宿主崩溃环境 crashEnv，以及契约模块 uta_hub_programRuntime、uta_hub_effectGateway。
// 步骤顺接：中枢装载链式程序并向宿主投递触发事件 triggerToHost，效应处理器按任意顺序注册 → 宿主无时钟求值产出 inflightToHub → 中枢依次经 emitEffect（toGateway）、submitRequest（未注册返回 Unhandled 留在 toGateway 待注册后重投，受理进入异步队列与 toCheckpoint，崩溃重投命中 Duplicate 去重）与 advanceCheckpoint 收束 → clock 与 aiResponder 异步完成效应，中枢将完成响应注入 respToHost 供宿主链式续接；随时可调用 haltProgram 停机清退全部待提交线，迟到跨进程在途产出由边界丢弃；每个 var 是一条带延迟的线，先后只来自线上的值。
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

  // 三段链式组合子 DAG：ExpireTimer -> ChainOnDone(ReturnToAgent) -> ChainOnDone(WriteIntent)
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

  // ---------- 行为节点线上载荷类型 ----------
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

  // 契约模块的反馈线
  var effGw: EffGw::Effects // 效应请求路由
  var progRt: ProgRt::Programs // 盯盘程序协调

  // 宿主运行代次与进程内瞬态输入线（崩溃时清空）
  var hostEpoch: int // 程序宿主运行代次
  var triggerToHost: Set[str] // 投递至宿主的触发事件线
  var respToHost: Set[RespDelivery] // 注入至宿主的已完成效应响应线

  // 跨进程在途线与中枢持久协调线（跨宿主崩溃保留）
  var triggerSentEpoch: str -> int // 触发事件最近投递的宿主代次
  var respSentEpoch: EffGw::ReqId -> int // 已完成效应最近注入的宿主代次
  var inflightToHub: Set[HostOutput] // 宿主发往中枢的在途产出线
  var toGateway: Set[VerifiedEmit] // 已过 emitEffect 校验待入网关的请求线（未注册处理器时留待重投）
  var toCheckpoint: Set[ProgRt::Checkpoint] // 已过网关受理待落检查点的提交线
  var reqBinding: EffGw::ReqId -> ReqMeta // 已入网效应请求的检查点与效应标签
  var timerQueue: Set[EffGw::ReqId] // 待任意时点触发的 ExpireTimer 定时请求线
  var aiQueue: Set[EffGw::ReqId] // 待异步回复的 ReturnToAgent 请求线
  var tradeQueue: Set[EffGw::ReqId] // 待完成回执的 WriteIntent 请求线
  var lastCall: Call

  // ---------- 契约模块的反馈线按 VDM post 前进 ----------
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

  // ---------- 中枢装载、注册、触发投递与效应收束 ----------
  // 装载链式程序：登记三段链式组合子程序与声明效应白名单。
  action hubLoadProgram: bool = all {
    not(PROG.in(progRt.programs.keys())),
    val verdict = Comb::runFiveFolds(PROG_SPEC.expr, PROG_SPEC.root, PROG_SPEC.env)
    all {
      hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged, queuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::loadProgram({ p: PROG, spec: PROG_SPEC, result: verdict }))),
    }
  }

  // REQ-5
  // 注册效应处理器：按任意顺序向效应网关登记 EffectTag，支持处理器晚于请求注册。
  action hubRegisterKind(ek: Comb::EffectTag): bool = all {
    ek.in(EFFECT_TAGS),
    not(ek.in(effGw.registered)),
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged, queuesUnchanged,
    commit(uta_hub_effectGateway(EffGw::registerKind({ ek: ek }))),
  }

  // REQ-5
  // 投递或崩溃重投触发事件：未停机且检查点未提交时，向当前代宿主投递触发事件（含崩溃后重投）。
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
  // 校验程序效应权限：程序未停机且效应标签在白名单内时，经 emitEffect 移入待入网线。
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
  // 提交效应请求至网关：新请求受理入队并挂起检查点；崩溃重投命中 Duplicate 幂等去重；处理器未注册返回 Unhandled 留在 toGateway 待注册后重投。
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
  // 提交效应关联检查点：网关完成受理或幂等去重后将检查点持久写入该程序的已推进检查点。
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
  // 提交无效应静默检查点：AI 回调被拒不产生下游效应时直接推进检查点。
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
  // 丢弃已停机或已落点过时在途产出：程序停机后或无效应检查点已落盘时由边界清理跨进程迟到产出。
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
  // 转发已完成效应响应至宿主：前置检查点已落盘且后续检查点未完成时，将定时或 AI 响应注入当前代宿主。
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

  // 完成写意图效应回执：为已入网的 WriteIntent 写回完成或拒绝结局。
  action hubCompleteWriteIntent(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(tradeQueue),
    not(req.in(effGw.responses.keys())),
    tradeQueue' = tradeQueue.exclude(Set(req)),
    timerQueue' = timerQueue, aiQueue' = aiQueue,
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // REQ-1
  // 运行中停机程序：将程序置为 halted 并同步清退 toGateway 与 toCheckpoint，跨进程在途产出交由边界丢弃。
  action hubHaltProgram: bool = all {
    PROG.in(progRt.programs.keys()),
    not(progHalted),
    toGateway' = Set(),
    toCheckpoint' = Set(),
    inflightToHub' = inflightToHub, reqBinding' = reqBinding,
    hostWiresUnchanged, dispatchWiresUnchanged, queuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::haltProgram({ p: PROG }))),
  }

  // ---------- 隔离程序宿主无时钟链式求值 ----------
  // REQ-1
  // REQ-5
  // 宿主消费触发事件：无时钟求值产出 ExpireTimer 效应请求。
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
  // 宿主消费已完成效应响应：仅前置完成时 ExpireTimer 顺接 ReturnToAgent、AI 顺接 WriteIntent，被拒则仅静默推进检查点。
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

  // ---------- 异步时点注入与崩溃环境 ----------
  // REQ-1
  // REQ-5
  // 任意时点注入定时到期：不依赖宿主机物理墙钟，非确定性完成已入网 ExpireTimer 请求。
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
  // 注入 AI 异步回复：对已入网 ReturnToAgent 请求非确定性返回 Completed 或 Rejected。
  action aiInjectReply(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(aiQueue),
    not(req.in(effGw.responses.keys())),
    aiQueue' = aiQueue.exclude(Set(req)),
    timerQueue' = timerQueue, tradeQueue' = tradeQueue,
    hostWiresUnchanged, dispatchWiresUnchanged, commitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // 程序宿主崩溃重启：递增 hostEpoch 并清空进程内输入线，保留中枢与跨进程在途线。
  action crashHost = all {
    hostEpoch' = hostEpoch + 1,
    triggerToHost' = Set(),
    respToHost' = Set(),
    dispatchWiresUnchanged, commitWiresUnchanged, queuesUnchanged,
    commit(NoCall),
  }

  // ---------- 参与者 ----------
  // 中枢引擎
  pure val participant_hub = Set(
    "hubLoadProgram", "hubRegisterKind", "hubDispatchTrigger",
    "hubVerifyEmit", "hubSubmitEffect", "hubCommitCheckpoint",
    "hubCommitSilent", "hubDropHaltedOutput", "hubDeliverResponse",
    "hubCompleteWriteIntent", "hubHaltProgram"
  )
  // 盯盘程序宿主
  pure val participant_programHost = Set("hostConsumeTrigger", "hostConsumeResponse")
  val run_programHost = hostEpoch
  // 定时注入器
  pure val participant_clock = Set("clockInjectExpire")
  // AI 异步回复器
  pure val participant_aiResponder = Set("aiInjectReply")
  // 崩溃环境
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

  // ---------- 性质：写在可观察线上 ----------
  // REQ-1
  // REQ-5
  // 入网效应均已注册、未入网绝不提前落点且停机清退无残留：已入网请求与归属索引一致且均在声明白名单与已注册集中，运行中检查点已提交或待提交；反向约束待落点线仅含已入网请求、已提交检查点仅源自已入网请求或已拒绝回调的静默推进；停机后待入网与待落点清零且不再向效应网关提交请求。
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
  // 同一逻辑检查点请求确定且无重复响应：同一逻辑检查点至多在网关产生唯一请求身份，且已写回响应的请求已退出全部待响应队列。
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

  // ---------- 覆盖目标 ----------
  // REQ-1
  // REQ-5
  // 无时钟三段异步链正向全通：触发 → ExpireTimer 到期完成 → ReturnToAgent AI 回复完成 → WriteIntent 入网并完成回执（Completed）且末段检查点已落盘。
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
  // AI 回调被拒后静默推进检查点：ReturnToAgent 收到 Rejected 后宿主不产出 WriteIntent，仅静默推进检查点。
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
  // 未注册效应标签被网关以 Unhandled 退回并留在待入网线：处理器未注册时 submitRequest 返回 Unhandled，请求不进入 effGw.reqs 也不挂起检查点，留待 toGateway 等待注册后重投。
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
  // 宿主崩溃重启后重投命中幂等去重：宿主经历崩溃重启后重投同一逻辑检查点请求命中 SubmitVerdict_Duplicate 去重。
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
  // 运行中存在非空待落点队列与在途产出时停机：调用 haltProgram 瞬间主动清退非空 toCheckpoint（存在已入网请求其检查点未落盘且 toCheckpoint 清零），保留历史已提交检查点与已入网效应，跨进程在途产出留待边界丢弃。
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
  // 停机后中枢边界丢弃跨进程迟到在途产出：无崩溃前提下程序停机后曾有在途产出，经 hubDropHaltedOutput 清理至 inflightToHub 为空，同时历史已入网效应完整保留。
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
