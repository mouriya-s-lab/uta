// 标题：组合子与任意位置副作用消费及异步注入
// 担心：在多流异步到达、日志裁剪产生 DeliveryGap、定时器 Expire 任意时点触发、ReturnToAgent AI 异步回调以及程序宿主任意间隙崩溃的环境下，盯盘程序可能越过未确认 DeliveryGap 或在 halted 后继续推进并发出伪效应，或因崩溃重投导致同一逻辑检查点产出重复或未声明的 EffectRequest，或失去任意位置副作用消费的无时钟确定性（REQ-1、REQ-3、REQ-5）。
// 盒子：上游观察源 upstream、中枢引擎 hub、隔离程序宿主 programHost（按 hostEpoch 崩溃重启）、非确定性定时注入器 clock、异步 AI 回复器 aiResponder、宿主崩溃环境 crashEnv，以及契约盒子 uta_observationStore、uta_hub_subscriptionDispatcher、uta_hub_effectGateway、uta_hub_programRuntime。
// 步骤顺接：观察经订阅分发进入 obsToHost，或已完成效应响应进入 respToHost → 宿主无时钟确定性求值产出 inflightToHub → 中枢依次经 emitEffect（toGateway）、submitRequest（toCheckpoint 与各效应队列）、advanceCheckpoint 收束；每个 var 是一条带延迟的线，先后只来自线上的值。
module combinator_and_injection {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import uta_observationStore as Obs from "../.gen/contract"
  import uta_hub_subscriptionDispatcher as SubDisp from "../.gen/contract"
  import uta_hub_effectGateway as EffGw from "../.gen/contract"
  import uta_hub_programRuntime as ProgRt from "../.gen/contract"

  pure val STREAMS = Set("s_mkt", "s_sig")
  pure val POS_IDS = Set("p1", "p2", "p3", "p4", "p5")
  pure val SUBS = Set("sub1", "sub2")
  pure val PROGRAMS = Set("prog_main", "prog_bad")

  pure val EK_EXPIRE: EffGw::EffectKind = "Expire"
  pure val EK_RETURN_TO_AGENT: EffGw::EffectKind = "ReturnToAgent"
  pure val EK_TRADE: EffGw::EffectKind = "TradeIntent"
  pure val EFFECT_KINDS: Set[EffGw::EffectKind] = Set(EK_EXPIRE, EK_RETURN_TO_AGENT, EK_TRADE)
  pure val REQ_OUTCOMES: Set[EffGw::ReqOutcome] = Set(EffGw::ReqOutcome_Completed, EffGw::ReqOutcome_Rejected)

  // REQ-1：静态五个 fold 在装载期校验程序值树；prog_bad 因静态 fold 校验失败被拒载。
  pure def staticFoldOk(p: ProgRt::ProgramId): bool = (p == "prog_main")
  pure def declaredEffects(p: ProgRt::ProgramId): Set[EffGw::EffectKind] =
    if (p == "prog_main") EFFECT_KINDS else Set(EK_TRADE)

  // REQ-1
  // REQ-5
  // 组合子无时钟确定性求值映射：由输入观察位置或前置效应请求唯一决定目标检查点与输出请求身份。
  pure val OBS_CP: Obs::PosId -> ProgRt::Checkpoint = Map(
    "p1" -> "cp_obs_1", "p2" -> "cp_obs_2", "p3" -> "cp_obs_3", "p4" -> "cp_obs_4", "p5" -> "cp_obs_5"
  )
  pure val TIMER_REQ: Obs::PosId -> EffGw::ReqId = Map(
    "p1" -> "req_exp_1", "p2" -> "req_exp_2", "p3" -> "req_exp_3", "p4" -> "req_exp_4", "p5" -> "req_exp_5"
  )
  pure val SIG_TRADE_REQ: Obs::PosId -> EffGw::ReqId = Map(
    "p1" -> "req_sig_1", "p2" -> "req_sig_2", "p3" -> "req_sig_3", "p4" -> "req_sig_4", "p5" -> "req_sig_5"
  )
  pure val TIMER_DONE_CP: EffGw::ReqId -> ProgRt::Checkpoint = Map(
    "req_exp_1" -> "cp_exp_1", "req_exp_2" -> "cp_exp_2", "req_exp_3" -> "cp_exp_3",
    "req_exp_4" -> "cp_exp_4", "req_exp_5" -> "cp_exp_5"
  )
  pure val AI_REQ_AFTER_TIMER: EffGw::ReqId -> EffGw::ReqId = Map(
    "req_exp_1" -> "req_ai_1", "req_exp_2" -> "req_ai_2", "req_exp_3" -> "req_ai_3",
    "req_exp_4" -> "req_ai_4", "req_exp_5" -> "req_ai_5"
  )
  pure val AI_DONE_CP: EffGw::ReqId -> ProgRt::Checkpoint = Map(
    "req_ai_1" -> "cp_ai_1", "req_ai_2" -> "cp_ai_2", "req_ai_3" -> "cp_ai_3",
    "req_ai_4" -> "cp_ai_4", "req_ai_5" -> "cp_ai_5"
  )
  pure val TRADE_REQ_AFTER_AI: EffGw::ReqId -> EffGw::ReqId = Map(
    "req_ai_1" -> "req_trd_1", "req_ai_2" -> "req_trd_2", "req_ai_3" -> "req_trd_3",
    "req_ai_4" -> "req_trd_4", "req_ai_5" -> "req_trd_5"
  )

  type ObsDelivery = {
    sub: SubDisp::SubId,
    prog: ProgRt::ProgramId,
    sk: str,
    pos: Obs::PosId,
  }

  type RespDelivery = {
    prog: ProgRt::ProgramId,
    req: EffGw::ReqId,
    ek: EffGw::EffectKind,
    out: EffGw::ReqOutcome,
  }

  type PendingEff = {
    req: EffGw::ReqId,
    ek: EffGw::EffectKind,
  }

  type HostOutput = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
    eff: Opt[PendingEff],
    sub: Opt[SubDisp::SubId],
    triggerReq: Opt[EffGw::ReqId],
    epoch: int,
  }

  type VerifiedEmit = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
    req: EffGw::ReqId,
    ek: EffGw::EffectKind,
    sub: Opt[SubDisp::SubId],
    triggerReq: Opt[EffGw::ReqId],
  }

  type StagedCheckpoint = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
  }

  type ReqMeta = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
    ek: EffGw::EffectKind,
  }

  pure val DUMMY_OBS: ObsDelivery = { sub: "", prog: "", sk: "", pos: "" }
  pure val DUMMY_RESP: RespDelivery = { prog: "", req: "", ek: "", out: EffGw::ReqOutcome_Rejected }
  pure val DUMMY_OUT: HostOutput = { prog: "", cp: "", eff: Nil, sub: Nil, triggerReq: Nil, epoch: -1 }
  pure val DUMMY_EMIT: VerifiedEmit = { prog: "", cp: "", req: "", ek: "", sub: Nil, triggerReq: Nil }
  pure val DUMMY_CP: StagedCheckpoint = { prog: "", cp: "" }

  // 契约盒子的反馈线
  var obs: Obs::Journal // 观察日志存储
  var subDisp: SubDisp::Dispatch // 事件订阅调度
  var effGw: EffGw::Effects // 效应请求路由
  var progRt: ProgRt::Programs // 盯盘程序协调

  // 宿主运行代次与进程内瞬态输入线（崩溃时清空）
  var hostEpoch: int // 程序宿主运行代次
  var obsToHost: Set[ObsDelivery] // 投递至宿主的观察事件线
  var respToHost: Set[RespDelivery] // 注入至宿主的已完成效应响应线

  // 跨进程在途线与中枢持久协调线（跨宿主崩溃保留）
  var inflightToHub: Set[HostOutput] // 宿主发往中枢的在途产出线
  var programsToLoad: Set[ProgRt::ProgramId] // 待装载候选程序
  var rejectedStatic: Set[ProgRt::ProgramId] // 静态校验被拒载的程序记录
  var subProgram: SubDisp::SubId -> ProgRt::ProgramId // 订阅归属的盯盘程序
  var subHandled: Set[(SubDisp::SubId, Obs::PosId)] // 订阅已投递或经确认跨过的观察位置
  var obsSentEpoch: SubDisp::SubId -> int // 订阅当前游标最近投递的宿主代次
  var respSentEpoch: EffGw::ReqId -> int // 已完成效应最近注入的宿主代次
  var toGateway: Set[VerifiedEmit] // 已过 emitEffect 校验待入网关的请求线
  var toCheckpoint: Set[StagedCheckpoint] // 已过网关受理待落检查点的提交线
  var committedCps: Set[(ProgRt::ProgramId, ProgRt::Checkpoint)] // 已持久提交的程序逻辑检查点集
  var reqBinding: EffGw::ReqId -> ReqMeta // 已登记效应请求的归属程序与检查点路由
  var timerQueue: Set[EffGw::ReqId] // 待任意时点触发的已登记 Expire 定时请求线
  var aiQueue: Set[EffGw::ReqId] // 待异步回复的已登记 ReturnToAgent 请求线
  var tradeQueue: Set[EffGw::ReqId] // 待完成回执的已登记普通交易效应线
  var lastCall: Call

  // ---------- 契约盒子的反馈线按 VDM post 前进 ----------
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
        | unpinBasis(a) => { ...s, pins: s.pins.keys().exclude(Set(a.pid)).mapBy(k => s.pins.get(k)) }
        | compactObs(a) => {
            ...s,
            compacted: s.compacted.union(a.targets),
            activePos: s.activePos.exclude(a.targets),
          }
      }
    | _ => s
  }

  pure def subDispAfter(s: SubDisp::Dispatch, call: Call): SubDisp::Dispatch = match call {
    | uta_hub_subscriptionDispatcher(op) => match op {
        | subscribe(a) => { ...s, subStream: s.subStream.put(a.sub, a.sk) }
        | deliverOrGap(a) =>
            if (a.behindRetention) { ...s, blockedByGap: s.blockedByGap.union(Set(a.sub)) }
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
            | LoadVerdict_Loaded => { ...s, effectsOf: s.effectsOf.put(a.p, a.effs) }
            | LoadVerdict_RejectedStatic => s
          }
        | advanceCheckpoint(a) => { ...s, checkpointOf: s.checkpointOf.put(a.p, a.nextCp) }
        | emitEffect(_) => s
        | haltProgram(a) => { ...s, halted: s.halted.union(Set(a.p)) }
      }
    | _ => s
  }

  action commit(call: Call): bool = all {
    lastCall' = call,
    obs' = obsAfter(obs, call),
    subDisp' = subDispAfter(subDisp, call),
    effGw' = effGwAfter(effGw, call),
    progRt' = progRtAfter(progRt, call),
  }

  action hostWiresUnchanged = all {
    hostEpoch' = hostEpoch,
    obsToHost' = obsToHost,
    respToHost' = respToHost,
  }

  action hubLoadWiresUnchanged = all {
    programsToLoad' = programsToLoad,
    rejectedStatic' = rejectedStatic,
    subProgram' = subProgram,
  }

  action hubDispatchWiresUnchanged = all {
    subHandled' = subHandled,
    obsSentEpoch' = obsSentEpoch,
    respSentEpoch' = respSentEpoch,
  }

  action hubCommitWiresUnchanged = all {
    inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    toCheckpoint' = toCheckpoint,
    committedCps' = committedCps,
    reqBinding' = reqBinding,
  }

  action effectQueuesUnchanged = all {
    timerQueue' = timerQueue,
    aiQueue' = aiQueue,
    tradeQueue' = tradeQueue,
  }

  action init = all {
    obs' = Obs::initial,
    subDisp' = SubDisp::initial,
    effGw' = EffGw::initial,
    progRt' = ProgRt::initial,
    hostEpoch' = 0,
    obsToHost' = Set(),
    respToHost' = Set(),
    inflightToHub' = Set(),
    programsToLoad' = PROGRAMS,
    rejectedStatic' = Set(),
    subProgram' = Map(),
    subHandled' = Set(),
    obsSentEpoch' = Map(),
    respSentEpoch' = Map(),
    toGateway' = Set(),
    toCheckpoint' = Set(),
    committedCps' = Set(),
    reqBinding' = Map(),
    timerQueue' = Set(),
    aiQueue' = Set(),
    tradeQueue' = Set(),
    lastCall' = NoCall,
  }

  // ---------- 上游观察源操作 ----------
  // 开启观察流新代：REQ-3：为尚未开启的数据流写入新代起点位置。
  action upstreamOpenEpoch(sk: str, gapPos: Obs::PosId): bool = all {
    sk.in(STREAMS),
    gapPos.in(POS_IDS),
    not(gapPos.in(obs.streamOf.keys())),
    not(obs.streamOf.keys().exists(p => obs.streamOf.get(p) == sk)),
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_observationStore(Obs::openEpoch({ sk: sk, gapPos: gapPos }))),
  }

  // 追加只读观察：REQ-3：向已开启的数据流追加新的只读观察位置。
  action upstreamAppendObs(sk: str, pos: Obs::PosId): bool = all {
    sk.in(STREAMS),
    pos.in(POS_IDS),
    not(pos.in(obs.streamOf.keys())),
    obs.streamOf.keys().exists(p => obs.streamOf.get(p) == sk),
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_observationStore(Obs::appendObs({ sk: sk, pos: pos }))),
  }

  // 裁剪未钉住观察：REQ-1：保留期推进时裁剪未被钉住的观察位置，使滞后订阅在读取时感知缺口。
  action upstreamCompactObs(pos: Obs::PosId): bool = all {
    pos.in(obs.activePos),
    obs.pins.keys().forall(pid => not(pos.in(obs.pins.get(pid)))),
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_observationStore(Obs::compactObs({ targets: Set(pos) }))),
  }

  // ---------- 中枢装载与订阅分发 ----------
  // 注册效应处理器：REQ-5：在效应请求路由中登记可处理的效应种类。
  action hubRegisterKind(ek: EffGw::EffectKind): bool = all {
    ek.in(EFFECT_KINDS),
    not(ek.in(effGw.registered)),
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_effectGateway(EffGw::registerKind({ ek: ek }))),
  }

  // REQ-1
  // REQ-3
  // 装载盯盘程序：执行五个 fold 静态校验，合法程序登记声明效应集，非法 AI 程序以 RejectedStatic 拒载。
  action hubLoadProgram(p: ProgRt::ProgramId): bool = all {
    p.in(programsToLoad),
    not(p.in(progRt.effectsOf.keys())),
    val ok = staticFoldOk(p)
    val effs = declaredEffects(p)
    val verdict = if (ok) ProgRt::LoadVerdict_Loaded else ProgRt::LoadVerdict_RejectedStatic
    all {
      programsToLoad' = programsToLoad.exclude(Set(p)),
      rejectedStatic' = if (ok) rejectedStatic else rejectedStatic.union(Set(p)),
      subProgram' = subProgram,
      hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::loadProgram({ p: p, effs: effs, staticOk: ok, result: verdict }))),
    }
  }

  // 建立程序流订阅：REQ-3：为已装载且未停机的盯盘程序订阅指定观察数据流。
  action hubSubscribe(sub: SubDisp::SubId, p: ProgRt::ProgramId, sk: str): bool = all {
    sub.in(SUBS),
    sk.in(STREAMS),
    not(sub.in(subDisp.subStream.keys())),
    p.in(progRt.effectsOf.keys()),
    not(p.in(progRt.halted)),
    not(subDisp.subStream.keys().exists(s2 => subProgram.get(s2) == p and subDisp.subStream.get(s2) == sk)),
    subProgram' = subProgram.put(sub, p),
    programsToLoad' = programsToLoad, rejectedStatic' = rejectedStatic,
    hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_subscriptionDispatcher(SubDisp::subscribe({ sub: sub, sk: sk }))),
  }

  // REQ-3
  // 按游标分发观察或缺口信号：当前观察仍在保留期内则推进游标并投递宿主；若已被裁剪则置入 blockedByGap 阻断后续投递。
  action hubDispatchObs(sub: SubDisp::SubId, pos: Obs::PosId): bool = all {
    sub.in(subDisp.subStream.keys()),
    not(sub.in(subDisp.blockedByGap)),
    val p = subProgram.get(sub)
    val sk = subDisp.subStream.get(sub)
    all {
      not(p.in(progRt.halted)),
      sub.in(subDisp.cursor.keys()) implies (p, OBS_CP.get(subDisp.cursor.get(sub))).in(committedCps),
      pos.in(obs.activePos.union(obs.compacted)),
      obs.streamOf.get(pos) == sk,
      not((sub, pos).in(subHandled)),
      val behind = pos.in(obs.compacted)
      val sig = if (behind) SubDisp::GapSignal_DeliveryGap else SubDisp::GapSignal_Delivered
      all {
        subHandled' = if (behind) subHandled else subHandled.union(Set((sub, pos))),
        obsSentEpoch' = if (behind) obsSentEpoch else obsSentEpoch.put(sub, hostEpoch),
        respSentEpoch' = respSentEpoch,
        obsToHost' = if (behind) obsToHost else obsToHost.union(Set({ sub: sub, prog: p, sk: sk, pos: pos })),
        hostEpoch' = hostEpoch, respToHost' = respToHost,
        hubLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
        commit(uta_hub_subscriptionDispatcher(SubDisp::deliverOrGap({
          sub: sub, pos: pos, behindRetention: behind, result: sig,
        }))),
      }
    }
  }

  // REQ-3
  // 确认缺口并恢复消费：显式在活跃观察位置处确认 DeliveryGap，解除订阅阻断并向宿主投递恢复位置。
  action hubAckGap(sub: SubDisp::SubId, resumePos: Obs::PosId): bool = all {
    sub.in(subDisp.blockedByGap),
    val p = subProgram.get(sub)
    val sk = subDisp.subStream.get(sub)
    all {
      not(p.in(progRt.halted)),
      resumePos.in(obs.activePos),
      obs.streamOf.get(resumePos) == sk,
      not((sub, resumePos).in(subHandled)),
      val skipped = obs.compacted.filter(q => obs.streamOf.get(q) == sk).map(q => (sub, q))
      all {
        subHandled' = subHandled.union(skipped).union(Set((sub, resumePos))),
        obsSentEpoch' = obsSentEpoch.put(sub, hostEpoch),
        respSentEpoch' = respSentEpoch,
        obsToHost' = obsToHost.union(Set({ sub: sub, prog: p, sk: sk, pos: resumePos })),
        hostEpoch' = hostEpoch, respToHost' = respToHost,
        hubLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
        commit(uta_hub_subscriptionDispatcher(SubDisp::ackGap({ sub: sub, resumePos: resumePos }))),
      }
    }
  }

  // 崩溃后重投未落点观察：宿主重启后若当前游标对应的检查点尚未提交且无未确认缺口，向新代宿主重新投递该观察。
  action hubRedeliverObs(sub: SubDisp::SubId): bool = all {
    sub.in(subDisp.cursor.keys()),
    not(sub.in(subDisp.blockedByGap)),
    sub.in(obsSentEpoch.keys()),
    obsSentEpoch.get(sub) < hostEpoch,
    val p = subProgram.get(sub)
    val sk = subDisp.subStream.get(sub)
    val curPos = subDisp.cursor.get(sub)
    all {
      not(p.in(progRt.halted)),
      not((p, OBS_CP.get(curPos)).in(committedCps)),
      obsSentEpoch' = obsSentEpoch.put(sub, hostEpoch),
      subHandled' = subHandled, respSentEpoch' = respSentEpoch,
      obsToHost' = obsToHost.union(Set({ sub: sub, prog: p, sk: sk, pos: curPos })),
      hostEpoch' = hostEpoch, respToHost' = respToHost,
      hubLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(NoCall),
    }
  }

  // ---------- 隔离程序宿主组合子求值 ----------
  // REQ-1
  // REQ-3
  // REQ-5
  // 宿主消费观察事件：按组合子值树无时钟确定性求值，行情流产出 Expire 定时请求，信号流产出普通交易效应请求。
  action hostConsumeObs(d: ObsDelivery): bool = all {
    d.in(obsToHost),
    val cp = OBS_CP.get(d.pos)
    val eff =
      if (d.sk == "s_mkt") { req: TIMER_REQ.get(d.pos), ek: EK_EXPIRE }
      else { req: SIG_TRADE_REQ.get(d.pos), ek: EK_TRADE }
    val outMsg: HostOutput = {
      prog: d.prog, cp: cp, eff: Some(eff), sub: Some(d.sub), triggerReq: Nil, epoch: hostEpoch,
    }
    all {
      obsToHost' = obsToHost.exclude(Set(d)),
      respToHost' = respToHost,
      hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub.union(Set(outMsg)),
      toGateway' = toGateway, toCheckpoint' = toCheckpoint,
      committedCps' = committedCps, reqBinding' = reqBinding,
      hubLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
      commit(NoCall),
    }
  }

  // REQ-1
  // REQ-5
  // 宿主消费已完成效应响应：任意位置消费副作用回执，Expire 到期继续触发 ReturnToAgent，AI 批准后触发交易效应，被拒则仅推进检查点。
  action hostConsumeResponse(r: RespDelivery): bool = all {
    r.in(respToHost),
    val cp = if (r.ek == EK_EXPIRE) TIMER_DONE_CP.get(r.req) else AI_DONE_CP.get(r.req)
    val effOpt: Opt[PendingEff] =
      if (r.ek == EK_EXPIRE)
        Some({ req: AI_REQ_AFTER_TIMER.get(r.req), ek: EK_RETURN_TO_AGENT })
      else if (r.out == EffGw::ReqOutcome_Completed)
        Some({ req: TRADE_REQ_AFTER_AI.get(r.req), ek: EK_TRADE })
      else
        Nil
    val outMsg: HostOutput = {
      prog: r.prog, cp: cp, eff: effOpt, sub: Nil, triggerReq: Some(r.req), epoch: hostEpoch,
    }
    all {
      respToHost' = respToHost.exclude(Set(r)),
      obsToHost' = obsToHost,
      hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub.union(Set(outMsg)),
      toGateway' = toGateway, toCheckpoint' = toCheckpoint,
      committedCps' = committedCps, reqBinding' = reqBinding,
      hubLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
      commit(NoCall),
    }
  }

  // ---------- 中枢效应授权、幂等入网与检查点收束 ----------
  // REQ-1
  // REQ-5
  // 校验程序效应权限：对宿主提交的效应请求调用 emitEffect 核验程序未停机且效应种类属于静态声明集合。
  action hubVerifyEmit(m: HostOutput): bool = all {
    m.in(inflightToHub),
    not(m.prog.in(progRt.halted)),
    m.eff != Nil,
    val e = match m.eff {
      | Some(x) => x
      | Nil => { req: "", ek: "" }
    }
    all {
      m.prog.in(progRt.effectsOf.keys()),
      e.ek.in(progRt.effectsOf.get(m.prog)),
      inflightToHub' = inflightToHub.exclude(Set(m)),
      toGateway' = toGateway.union(Set({
        prog: m.prog, cp: m.cp, req: e.req, ek: e.ek, sub: m.sub, triggerReq: m.triggerReq,
      })),
      toCheckpoint' = toCheckpoint, committedCps' = committedCps, reqBinding' = reqBinding,
      hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::emitEffect({ p: m.prog, ek: e.ek }))),
    }
  }

  // REQ-1
  // REQ-5
  // 提交效应请求至网关：新请求进入对应异步处理线并推进检查点，崩溃重投命中 Duplicate 幂等去重，未注册种类以 Unhandled 退回待重试。
  action hubSubmitEffect(v: VerifiedEmit): bool = all {
    v.in(toGateway),
    not(v.prog.in(progRt.halted)),
    val verdict =
      if (v.req.in(effGw.reqs)) EffGw::SubmitVerdict_Duplicate
      else if (not(v.ek.in(effGw.registered))) EffGw::SubmitVerdict_Unhandled
      else EffGw::SubmitVerdict_Accepted
    val accepted = (verdict == EffGw::SubmitVerdict_Accepted)
    val shouldStageCp = (verdict != EffGw::SubmitVerdict_Unhandled) and not((v.prog, v.cp).in(committedCps))
    all {
      toGateway' = toGateway.exclude(Set(v)),
      toCheckpoint' = if (shouldStageCp) toCheckpoint.union(Set({ prog: v.prog, cp: v.cp })) else toCheckpoint,
      reqBinding' = if (accepted) reqBinding.put(v.req, { prog: v.prog, cp: v.cp, ek: v.ek }) else reqBinding,
      timerQueue' = if (accepted and v.ek == EK_EXPIRE) timerQueue.union(Set(v.req)) else timerQueue,
      aiQueue' = if (accepted and v.ek == EK_RETURN_TO_AGENT) aiQueue.union(Set(v.req)) else aiQueue,
      tradeQueue' = if (accepted and v.ek == EK_TRADE) tradeQueue.union(Set(v.req)) else tradeQueue,
      obsSentEpoch' = match v.sub {
        | Some(s) => if (verdict == EffGw::SubmitVerdict_Unhandled) obsSentEpoch.put(s, -1) else obsSentEpoch
        | Nil => obsSentEpoch
      },
      respSentEpoch' = match v.triggerReq {
        | Some(tr) => if (verdict == EffGw::SubmitVerdict_Unhandled) respSentEpoch.put(tr, -1) else respSentEpoch
        | Nil => respSentEpoch
      },
      subHandled' = subHandled,
      inflightToHub' = inflightToHub, committedCps' = committedCps,
      hostWiresUnchanged, hubLoadWiresUnchanged,
      commit(uta_hub_effectGateway(EffGw::submitRequest({ req: v.req, ek: v.ek, result: verdict }))),
    }
  }

  // REQ-1
  // REQ-5
  // 提交程序检查点：网关完成受理或幂等去重后，推进盯盘程序持久检查点。
  action hubCommitCheckpoint(c: StagedCheckpoint): bool = all {
    c.in(toCheckpoint),
    c.prog.in(progRt.effectsOf.keys()),
    not(c.prog.in(progRt.halted)),
    toCheckpoint' = toCheckpoint.exclude(Set(c)),
    committedCps' = if ((c.prog, c.cp).in(committedCps)) committedCps else committedCps.union(Set((c.prog, c.cp))),
    inflightToHub' = inflightToHub, toGateway' = toGateway, reqBinding' = reqBinding,
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: c.prog, nextCp: c.cp }))),
  }

  // 提交无效应检查点：当异步回调被拒绝等分支不产生后续效应时，直接推进或幂等确认检查点。
  action hubCommitSilent(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.eff == Nil,
    m.prog.in(progRt.effectsOf.keys()),
    not(m.prog.in(progRt.halted)),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    committedCps' = if ((m.prog, m.cp).in(committedCps)) committedCps else committedCps.union(Set((m.prog, m.cp))),
    toGateway' = toGateway, toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: m.prog, nextCp: m.cp }))),
  }

  // 丢弃已停机程序的迟到产出：已停机程序在沙箱进程残留在途产出到达中枢边界时直接丢弃。
  action hubDropHaltedOutput(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.prog.in(progRt.halted),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    toGateway' = toGateway, toCheckpoint' = toCheckpoint,
    committedCps' = committedCps, reqBinding' = reqBinding,
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
    commit(NoCall),
  }

  // REQ-1
  // REQ-5
  // 转发已完成效应响应至宿主：当前置检查点已持久落盘且后续检查点尚未完成时，将定时或 AI 响应注入当前代宿主。
  action hubDeliverResponse(req: EffGw::ReqId): bool = all {
    req.in(effGw.responses.keys()),
    req.in(reqBinding.keys()),
    val b = reqBinding.get(req)
    all {
      b.ek.in(Set(EK_EXPIRE, EK_RETURN_TO_AGENT)),
      not(b.prog.in(progRt.halted)),
      (b.prog, b.cp).in(committedCps),
      val nextCp = if (b.ek == EK_EXPIRE) TIMER_DONE_CP.get(req) else AI_DONE_CP.get(req)
      all {
        not((b.prog, nextCp).in(committedCps)),
        not(req.in(respSentEpoch.keys())) or respSentEpoch.get(req) < hostEpoch,
        respSentEpoch' = respSentEpoch.put(req, hostEpoch),
        subHandled' = subHandled, obsSentEpoch' = obsSentEpoch,
        respToHost' = respToHost.union(Set({
          prog: b.prog, req: req, ek: b.ek, out: effGw.responses.get(req),
        })),
        hostEpoch' = hostEpoch, obsToHost' = obsToHost,
        hubLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
        commit(NoCall),
      }
    }
  }

  // 完成普通交易效应回执：中枢为已登记的普通交易效应写回执行结局。
  action hubCompleteTrade(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(tradeQueue),
    req.in(effGw.reqs),
    not(req.in(effGw.responses.keys())),
    tradeQueue' = tradeQueue.exclude(Set(req)),
    timerQueue' = timerQueue, aiQueue' = aiQueue,
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // REQ-1
  // 停机已装载程序：在非事务提交间隙将已装载程序置为 halted，阻断后续一切检查点推进与效应发出。
  action hubHaltProgram(p: ProgRt::ProgramId): bool = all {
    p.in(progRt.effectsOf.keys()),
    not(p.in(progRt.halted)),
    not(toGateway.exists(v => v.prog == p)),
    not(toCheckpoint.exists(c => c.prog == p)),
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::haltProgram({ p: p }))),
  }

  // ---------- 异步时点注入（定时器与 AI 回调） ----------
  // REQ-1
  // REQ-5
  // 任意时点注入定时到期：不依赖宿主机物理时钟，对已登记的 Expire 请求在任意时点非确定性注入到期完成响应。
  action clockInjectExpire(req: EffGw::ReqId): bool = all {
    req.in(timerQueue),
    req.in(effGw.reqs),
    not(req.in(effGw.responses.keys())),
    timerQueue' = timerQueue.exclude(Set(req)),
    aiQueue' = aiQueue, tradeQueue' = tradeQueue,
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: EffGw::ReqOutcome_Completed }))),
  }

  // REQ-1
  // REQ-5
  // 注入 AI 异步回复：对已登记的 ReturnToAgent 请求异步注入完成或拒绝响应。
  action aiInjectReply(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(aiQueue),
    req.in(effGw.reqs),
    not(req.in(effGw.responses.keys())),
    aiQueue' = aiQueue.exclude(Set(req)),
    timerQueue' = timerQueue, tradeQueue' = tradeQueue,
    hostWiresUnchanged, hubLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // ---------- 宿主崩溃环境 ----------
  // 程序宿主崩溃重启：递增 hostEpoch 并清空宿主进程内瞬态输入线，保留全部契约盒子与已发出在途线。
  action crashHost = all {
    hostEpoch' = hostEpoch + 1,
    obsToHost' = Set(),
    respToHost' = Set(),
    hubLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(NoCall),
  }

  // ---------- 参与者：每一步由谁执行；程序宿主会崩溃重启 ----------
  // 上游观察源
  pure val participant_upstream = Set("upstreamOpenEpoch", "upstreamAppendObs", "upstreamCompactObs")
  // 中枢引擎
  pure val participant_hub = Set(
    "hubRegisterKind", "hubLoadProgram", "hubSubscribe", "hubDispatchObs", "hubAckGap",
    "hubRedeliverObs", "hubVerifyEmit", "hubSubmitEffect", "hubCommitCheckpoint",
    "hubCommitSilent", "hubDropHaltedOutput", "hubDeliverResponse", "hubCompleteTrade", "hubHaltProgram"
  )
  // 盯盘程序宿主
  pure val participant_programHost = Set("hostConsumeObs", "hostConsumeResponse")
  val run_programHost = hostEpoch
  // 定时注入器
  pure val participant_clock = Set("clockInjectExpire")
  // AI 异步回复器
  pure val participant_aiResponder = Set("aiInjectReply")
  // 崩溃环境
  pure val participant_crashEnv = Set("crashHost")

  action step = {
    val freePos = POS_IDS.exclude(obs.streamOf.keys())
    val unregKinds = EFFECT_KINDS.exclude(effGw.registered)
    val completedReqs = effGw.responses.keys()
    nondet sk = STREAMS.oneOf()
    nondet posNew = (if (freePos != Set()) freePos else Set("")).oneOf()
    nondet posAct = (if (obs.activePos != Set()) obs.activePos else Set("")).oneOf()
    nondet posAny = POS_IDS.oneOf()
    nondet sub = SUBS.oneOf()
    nondet pLoad = (if (programsToLoad != Set()) programsToLoad else Set("")).oneOf()
    nondet pAny = PROGRAMS.oneOf()
    nondet ekReg = (if (unregKinds != Set()) unregKinds else Set("")).oneOf()
    nondet obsMsg = (if (obsToHost != Set()) obsToHost else Set(DUMMY_OBS)).oneOf()
    nondet respMsg = (if (respToHost != Set()) respToHost else Set(DUMMY_RESP)).oneOf()
    nondet outMsg = (if (inflightToHub != Set()) inflightToHub else Set(DUMMY_OUT)).oneOf()
    nondet emitMsg = (if (toGateway != Set()) toGateway else Set(DUMMY_EMIT)).oneOf()
    nondet cpMsg = (if (toCheckpoint != Set()) toCheckpoint else Set(DUMMY_CP)).oneOf()
    nondet doneReq = (if (completedReqs != Set()) completedReqs else Set("")).oneOf()
    nondet timerReq = (if (timerQueue != Set()) timerQueue else Set("")).oneOf()
    nondet aiReq = (if (aiQueue != Set()) aiQueue else Set("")).oneOf()
    nondet tradeReq = (if (tradeQueue != Set()) tradeQueue else Set("")).oneOf()
    nondet reqOut = REQ_OUTCOMES.oneOf()
    nondet roll = 1.to(10).oneOf()
    any {
      upstreamOpenEpoch(sk, posNew),
      upstreamAppendObs(sk, posNew),
      all { roll <= 2, upstreamCompactObs(posAct) },
      hubRegisterKind(ekReg),
      hubLoadProgram(pLoad),
      hubSubscribe(sub, pAny, sk),
      hubDispatchObs(sub, posAny),
      hubAckGap(sub, posAct),
      hubRedeliverObs(sub),
      hostConsumeObs(obsMsg),
      hostConsumeResponse(respMsg),
      hubVerifyEmit(outMsg),
      hubSubmitEffect(emitMsg),
      hubCommitCheckpoint(cpMsg),
      hubCommitSilent(outMsg),
      hubDropHaltedOutput(outMsg),
      hubDeliverResponse(doneReq),
      hubCompleteTrade(tradeReq, reqOut),
      clockInjectExpire(timerReq),
      aiInjectReply(aiReq, reqOut),
      all { roll == 3, hubHaltProgram(pAny) },
      all { roll == 4, hostEpoch < 2, crashHost },
    }
  }

  // ---------- 性质：写在对外可观察的线上 ----------
  // REQ-1
  // REQ-5
  // 登记效应必属已装载合法声明且停机后不再入网：任何进入 effGw.reqs 的请求，其程序必已装载、效应种类必在其 effectsOf 与 registered 中，且若程序已 halted 则该请求必在停机前已完成检查点提交。
  val validRegisteredEffects =
    effGw.reqs.forall(r =>
      r.in(reqBinding.keys()) and
      reqBinding.get(r).prog.in(progRt.effectsOf.keys()) and
      reqBinding.get(r).ek.in(progRt.effectsOf.get(reqBinding.get(r).prog)) and
      reqBinding.get(r).ek.in(effGw.registered) and
      (reqBinding.get(r).prog.in(progRt.halted) implies
        (reqBinding.get(r).prog, reqBinding.get(r).cp).in(committedCps))
    ) and
    progRt.halted.forall(p =>
      not(toGateway.exists(v => v.prog == p)) and
      not(toCheckpoint.exists(c => c.prog == p))
    )

  // REQ-3
  // 未确认缺口严格阻断宿主新观察推进：当订阅处于 blockedByGap 时，宿主输入线与未提交推进线中不存在越过该缺口的新观察推进。
  val noAdvanceAcrossDeliveryGap =
    subDisp.blockedByGap.forall(sub =>
      not(obsToHost.exists(d => d.sub == sub)) and
      not(inflightToHub.exists(m => m.sub == Some(sub) and not((m.prog, m.cp).in(committedCps)))) and
      not(toGateway.exists(v => v.sub == Some(sub) and not((v.prog, v.cp).in(committedCps))))
    )

  // REQ-1
  // REQ-5
  // 同一逻辑检查点与请求身份确定性且无重复响应：同一逻辑检查点至多在网关产生唯一请求身份（无未声明裂变），且已写入响应的请求已退出全部待响应队列。
  val deterministicCheckpointAndSingleResponse =
    effGw.reqs.forall(r1 => effGw.reqs.forall(r2 =>
      (reqBinding.get(r1).prog == reqBinding.get(r2).prog and
       reqBinding.get(r1).cp == reqBinding.get(r2).cp)
        implies r1 == r2
    )) and
    effGw.responses.keys().forall(r =>
      r.in(reqBinding.keys()) and
      reqBinding.get(r).ek.in(progRt.effectsOf.get(reqBinding.get(r).prog)) and
      not(r.in(timerQueue)) and
      not(r.in(aiQueue)) and
      not(r.in(tradeQueue))
    )

  val safety =
    validRegisteredEffects and
    noAdvanceAcrossDeliveryGap and
    deterministicCheckpointAndSingleResponse

  // ---------- 覆盖目标：证明模型确实走到了关键交错 ----------
  // REQ-1
  // REQ-3
  // REQ-5
  // 定时到期与 AI 回调全链：观察触发 → 发出定时 Expire → 任意时点注入到期完成 → 发出 ReturnToAgent → AI 回复完成。
  val witnessTimerAndReturnToAgentChain = POS_IDS.exists(pos =>
    val timerReq = TIMER_REQ.get(pos)
    val aiReq = AI_REQ_AFTER_TIMER.get(timerReq)
    pos.in(obs.streamOf.keys()) and
    timerReq.in(effGw.responses.keys()) and
    effGw.responses.get(timerReq) == EffGw::ReqOutcome_Completed and
    aiReq.in(effGw.responses.keys()) and
    effGw.responses.get(aiReq) == EffGw::ReqOutcome_Completed
  )
  pure val maxSteps_witnessTimerAndReturnToAgentChain = 45

  // REQ-1
  // REQ-5
  // 崩溃重投幂等去重：宿主产出请求后发生崩溃重启，重投同一逻辑检查点请求命中 SubmitVerdict_Duplicate 去重。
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

  // REQ-3
  // 裁剪缺口阻断并确认恢复：裁剪触发 DeliveryGap 阻断未读观察消费，经 ackGap 确认后恢复投递并成功提交新检查点。
  val witnessDeliveryGapBlocksAndRecovers = SUBS.exists(sub =>
    sub.in(subDisp.cursor.keys()) and
    not(sub.in(subDisp.blockedByGap)) and
    val p = subProgram.get(sub)
    val sk = subDisp.subStream.get(sub)
    val resumePos = subDisp.cursor.get(sub)
    (p, OBS_CP.get(resumePos)).in(committedCps) and
    obs.compacted.exists(gapPos =>
      obs.streamOf.get(gapPos) == sk and
      (sub, gapPos).in(subHandled) and
      not((p, OBS_CP.get(gapPos)).in(committedCps))
    )
  )
  pure val maxSteps_witnessDeliveryGapBlocksAndRecovers = 40

  // REQ-1
  // 静态校验拒载与运行时停机：非法程序被静态 fold 校验以 RejectedStatic 拒载，且已装载程序可被 haltProgram 停机。
  val witnessStaticRejectAndHalt =
    rejectedStatic != Set() and progRt.halted != Set()
  pure val maxSteps_witnessStaticRejectAndHalt = 30
}
