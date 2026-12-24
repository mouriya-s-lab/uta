// 标题：观察投递缺口、负差分隔离与宿主崩溃重投
// 担心：在可撤回观察日志按顺序追加并随时产生负差分 <Minus> 撤回与前缀保留期裁剪触发 DeliveryGap、且隔离程序宿主随时崩溃重启并留下跨进程在途产出的交错环境下，负差分撤回逆转已入网效应或伪造新效应，或未确认缺口与跳过位点被旧代在途产出越界推进检查点与入网效应，或宿主崩溃重投同一逻辑检查点在效应网关产生重复效应请求（REQ-1、REQ-3、REQ-5）。
// 盒子：上游观察源 upstream、中枢引擎 hub、隔离程序宿主 programHost（按 hostEpoch 崩溃重启）、宿主崩溃环境 crashEnv，以及契约模块 uta_observationStore、uta_hub_subscriptionDispatcher、uta_hub_programRuntime、uta_hub_effectGateway。
// 步骤顺接：上游开启观察纪元并按流序追加正向观察、追加负差分撤回或按前缀裁剪未钉住位点 → 中枢完成程序装载、流订阅与异步效应注册后按单调游标分发观察（遇裁剪触发 DeliveryGap 阻断并清退未入网待提交项，经 ackGap 向前跳过已裁剪前缀恢复于活跃正向观察） → 隔离宿主消费 obsToHost 产出跨进程在途线 inflightToHub → 中枢按活跃游标门禁经 emitEffect（toGateway）、submitRequest（支持 Accepted、Duplicate 去重与未注册 Unhandled 滞留待重投）与 advanceCheckpoint 收束，过期在途产出由边界丢弃；每个 var 是一条带延迟的线，先后只来自线上的值。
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

  // 最小合法观察驱动写意图程序（静态五折校验归理论与契约，本模块仅取合法代表）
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

  // ---------- 行为节点线上载荷类型 ----------
  type ObsDelivery = {
    pos: Obs::PosId,
    sign: Delta::DeltaSign,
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

  pure val DUMMY_OBS: ObsDelivery = { pos: "", sign: Delta::DeltaSign_Plus }
  pure val DUMMY_OUT: HostOutput = { cp: "", req: Nil, epoch: -1 }
  pure val DUMMY_EMIT: VerifiedEmit = { cp: "", req: "" }

  // 契约模块的反馈线
  var obs: Obs::Journal // 可撤回观察日志存储
  var subDisp: SubDisp::Dispatch // 事件订阅调度
  var effGw: EffGw::Effects // 效应请求路由
  var progRt: ProgRt::Programs // 盯盘程序协调

  // 宿主运行代次与进程内瞬态输入线（崩溃时清空）
  var hostEpoch: int // 程序宿主运行代次
  var obsToHost: Set[ObsDelivery] // 投递至宿主的观察事件线

  // 跨进程在途线与中枢持久协调线（跨宿主崩溃保留）
  var inflightToHub: Set[HostOutput] // 宿主发往中枢的在途产出线
  var toGateway: Set[VerifiedEmit] // 已过 emitEffect 校验待入网关的请求线
  var toCheckpoint: Set[ProgRt::Checkpoint] // 已过网关受理待落检查点的提交线
  var lastCall: Call

  // ---------- 契约模块的反馈线按 VDM post 前进 ----------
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
        | unpinBasis(a) => { ...s, pins: s.pins.keys().exclude(Set(a.pid)).mapBy(k => s.pins.get(k)) }
        | compactObs(a) => {
            ...s,
            compacted: s.compacted.union(a.targets),
            liveEpochPos: s.liveEpochPos.exclude(a.targets),
          }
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
                ...s,
                streamsOf: s.streamsOf.put(a.p, derivedStreamsOf(a.spec)),
                effectsOf: s.effectsOf.put(a.p, Comb::foldDeclaredEffects(a.spec.expr, a.spec.root)),
                checkpoints: s.checkpoints.put(a.p, Set()),
              }
            | FoldVerdict_FoldFailure(_) => s
          }
        | authorizeSubscription(_) => s
        | advanceCheckpoint(a) => {
            ...s,
            checkpoints: s.checkpoints.put(a.p, s.checkpoints.get(a.p).union(Set(a.nextCp))),
          }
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

  // ---------- 上游按流序写入与前缀裁剪 ----------
  // REQ-3
  // 开启观察流纪元：为行情流登记首纪元起点位置。
  action upstreamOpenEpoch: bool = all {
    not(GAP_POS.in(obs.streamOf.keys())),
    wiresUnchanged,
    commit(uta_observationStore(Obs::openEpoch({ sk: STREAM, nextEpoch: 1, gapPos: GAP_POS }))),
  }

  // REQ-3
  // 按流序追加正向观察增量：严格按 p1 -> p2 -> p3 顺序向当前纪元追加 <Plus> 位点。
  action upstreamAppendPlus(pos: Obs::PosId): bool = all {
    pos.in(PLUS_POS),
    not(pos.in(obs.streamOf.keys())),
    GAP_POS.in(obs.streamOf.keys()),
    PLUS_POS.forall(prev => POS_ORD.get(prev) < POS_ORD.get(pos) implies prev.in(obs.streamOf.keys())),
    wiresUnchanged,
    commit(uta_observationStore(Obs::appendPlus({ sk: STREAM, epoch: 1, pos: pos }))),
  }

  // REQ-1
  // 追加负差分撤回观察：直调 Delta::netActive 筛选当前净有效未裁剪正向位点并追加 <Minus> 予以抵消。
  action upstreamAppendMinus(oldPos: Obs::PosId): bool = all {
    oldPos.in(PLUS_POS),
    oldPos.in(Delta::netActive(obs.liveEpochPos, obs.signOf, obs.supersedes).exclude(obs.compacted)),
    val minusPos = MINUS_FOR.get(oldPos)
    all {
      not(minusPos.in(obs.streamOf.keys())),
      wiresUnchanged,
      commit(uta_observationStore(Obs::appendMinus({ oldPos: oldPos, minusPos: minusPos }))),
    }
  }

  // REQ-1
  // REQ-3
  // 按日志前缀闭合裁剪未钉住观察：严格按最早前缀（先 p1 再 p2，保留末端 p3）直调 Delta::compactionClosed 成对闭合裁剪。
  action upstreamCompactObs(pos: Obs::PosId): bool = all {
    pos.in(Set("p1", "p2")),
    pos.in(obs.liveEpochPos),
    not(pos.in(obs.compacted)),
    PLUS_POS.forall(prev => POS_ORD.get(prev) < POS_ORD.get(pos) implies prev.in(obs.compacted)),
    val m = MINUS_FOR.get(pos)
    val targets = if (m.in(obs.supersedes.keys())) Set(pos, m) else Set(pos)
    val pinned = obs.pins.keys().map(pid => obs.pins.get(pid)).flatten()
    all {
      targets.subseteq(obs.streamOf.keys()),
      Delta::compactionClosed(targets, obs.compacted, obs.supersedes, pinned),
      wiresUnchanged,
      commit(uta_observationStore(Obs::compactObs({ targets: targets }))),
    }
  }

  // ---------- 中枢初始化、单调订阅分发与缺口恢复 ----------
  // 装载合法代表程序：建立运行期程序上下文。
  action hubLoadProgram: bool = all {
    not(PROG.in(progRt.effectsOf.keys())),
    val verdict = Comb::runFiveFolds(PROG_SPEC.expr, PROG_SPEC.root, PROG_SPEC.env)
    all {
      wiresUnchanged,
      commit(uta_hub_programRuntime(ProgRt::loadProgram({ p: PROG, spec: PROG_SPEC, result: verdict }))),
    }
  }

  // 注册效应处理器：按任意顺序向效应网关登记 WriteIntent 处理器（允许晚于流订阅注册）。
  action hubRegisterKind: bool = all {
    not(EK.in(effGw.registered)),
    wiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::registerKind({ ek: EK }))),
  }

  // 建立流订阅：在程序已装载且目标流位于程序允许流集合内时登记持久流订阅。
  action hubSubscribe: bool = all {
    PROG.in(progRt.streamsOf.keys()),
    STREAM.in(progRt.streamsOf.get(PROG)),
    not(SUB.in(subDisp.subStream.keys())),
    wiresUnchanged,
    commit(uta_hub_subscriptionDispatcher(SubDisp::subscribe({ sub: SUB, sk: STREAM }))),
  }

  // REQ-3
  // 按单调游标分发观察或缺口信号：推进下一流序正向位点（已裁剪则触发 DeliveryGap 阻断），或为当前已提交正向位点投递同序负差分撤回。
  action hubDispatchObs(pos: Obs::PosId): bool = all {
    SUB.in(subDisp.subStream.keys()),
    not(SUB.in(subDisp.blockedByGap)),
    SUB.in(subDisp.cursor.keys()) implies OBS_CP.get(subDisp.cursor.get(SUB)).in(progRt.checkpoints.get(PROG)),
    pos.in(obs.liveEpochPos.union(obs.compacted)),
    pos != GAP_POS,
    val curOrd = curCursorOrd(subDisp)
    val sign = obs.signOf.get(pos)
    val behind = pos.in(obs.compacted)
    val netAct = Delta::netActive(obs.liveEpochPos, obs.signOf, obs.supersedes)
    val isNextPlus =
      pos.in(PLUS_POS) and
      POS_ORD.get(pos) > curOrd and
      (behind or pos.in(netAct)) and
      PLUS_POS.forall(mid =>
        (POS_ORD.get(mid) > curOrd and POS_ORD.get(mid) < POS_ORD.get(pos)) implies
          (not(mid.in(obs.compacted)) and not(mid.in(netAct)))
      )
    val isCurrentMinus =
      not(behind) and
      sign == Delta::DeltaSign_Minus and
      POS_ORD.get(pos) == curOrd and
      OBS_CP.get(obs.supersedes.get(pos)).in(progRt.checkpoints.get(PROG)) and
      not(OBS_CP.get(pos).in(progRt.checkpoints.get(PROG)))
    all {
      isNextPlus or isCurrentMinus,
      val sig = if (behind) SubDisp::GapSignal_DeliveryGap else SubDisp::GapSignal_Delivered
      all {
        obsToHost' = if (behind) obsToHost else obsToHost.union(Set({ pos: pos, sign: sign })),
        hostEpoch' = hostEpoch,
        inflightToHub' = inflightToHub,
        toGateway' = toGateway,
        toCheckpoint' = toCheckpoint,
        commit(uta_hub_subscriptionDispatcher(SubDisp::deliverOrGap({
          sub: SUB, pos: pos, compacted: obs.compacted, result: sig,
        }))),
      }
    }
  }

  // REQ-3
  // 确认缺口并向前恢复消费：跳过已裁剪前缀，在严格位于当前游标与已裁剪前缀之后的净有效活跃正向位点恢复消费。
  action hubAckGap(resumePos: Obs::PosId): bool = all {
    SUB.in(subDisp.blockedByGap),
    resumePos.in(PLUS_POS),
    resumePos.in(Delta::netActive(obs.liveEpochPos, obs.signOf, obs.supersedes).exclude(obs.compacted)),
    POS_ORD.get(resumePos) > curCursorOrd(subDisp),
    obs.compacted.forall(c => POS_ORD.get(c) < POS_ORD.get(resumePos)),
    obsToHost' = obsToHost.union(Set({ pos: resumePos, sign: Delta::DeltaSign_Plus })),
    toGateway' = toGateway,
    hostEpoch' = hostEpoch,
    inflightToHub' = inflightToHub,
    toCheckpoint' = toCheckpoint,
    commit(uta_hub_subscriptionDispatcher(SubDisp::ackGap({ sub: SUB, resumePos: resumePos }))),
  }

  // REQ-3
  // 重投未落盘游标并核验缺口门禁：当前游标检查点尚未提交且未被阻断时，经 deliverOrGap 核验保留期；已裁剪则触发 DeliveryGap 阻断并清退未入网待提交项，未裁剪则幂等重投宿主（覆盖崩溃恢复与超时重投）。
  action hubRedeliverObs: bool = all {
    SUB.in(subDisp.cursor.keys()),
    not(SUB.in(subDisp.blockedByGap)),
    val curPos = subDisp.cursor.get(SUB)
    val behind = curPos.in(obs.compacted)
    val sig = if (behind) SubDisp::GapSignal_DeliveryGap else SubDisp::GapSignal_Delivered
    all {
      not(OBS_CP.get(curPos).in(progRt.checkpoints.get(PROG))),
      obsToHost' = if (behind) obsToHost else obsToHost.union(Set({ pos: curPos, sign: obs.signOf.get(curPos) })),
      toGateway' = if (behind) toGateway.filter(v => v.req.in(effGw.reqs)) else toGateway,
      hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub,
      toCheckpoint' = toCheckpoint,
      commit(uta_hub_subscriptionDispatcher(SubDisp::deliverOrGap({
        sub: SUB, pos: curPos, compacted: obs.compacted, result: sig,
      }))),
    }
  }

  // ---------- 隔离程序宿主求值与中枢收束 ----------
  // REQ-1
  // 宿主消费观察事件：正向观察确定性产出带当前运行代次的写意图请求，负差分 <Minus> 仅更新检查点而不逆转或伪造效应。
  action hostConsumeObs(d: ObsDelivery): bool = all {
    d.in(obsToHost),
    val outMsg: HostOutput = {
      cp: OBS_CP.get(d.pos),
      req: if (d.sign == Delta::DeltaSign_Minus) Nil else Some(REQ_FOR.get(d.pos)),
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
  // 校验效应权限、当前宿主代次与活跃游标门禁：仅当产出源自当前代宿主、位点未落盘且仍匹配未阻断当前游标时，经 emitEffect 鉴权移入待入网线。
  action hubVerifyEmit(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.req != Nil,
    m.epoch == hostEpoch,
    not(m.cp.in(progRt.checkpoints.get(PROG))),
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
  // 提交效应请求至网关：新请求获 Accepted 入网并挂起检查点，崩溃重投命中 Duplicate 幂等去重出队，处理器尚未注册时返回 Unhandled 留待 toGateway 上于注册后重投。
  action hubSubmitEffect(v: VerifiedEmit): bool = all {
    v.in(toGateway),
    val verdict =
      if (v.req.in(effGw.reqs)) EffGw::SubmitVerdict_Duplicate
      else if (not(EK.in(effGw.registered))) EffGw::SubmitVerdict_Unhandled
      else EffGw::SubmitVerdict_Accepted
    val unhandled = (verdict == EffGw::SubmitVerdict_Unhandled)
    val committed = v.cp.in(progRt.checkpoints.get(PROG))
    all {
      toGateway' = if (unhandled) toGateway else toGateway.exclude(Set(v)),
      toCheckpoint' = if (not(unhandled) and not(committed)) toCheckpoint.union(Set(v.cp)) else toCheckpoint,
      hostEpoch' = hostEpoch, obsToHost' = obsToHost, inflightToHub' = inflightToHub,
      commit(uta_hub_effectGateway(EffGw::submitRequest({ req: v.req, ek: EK, result: verdict }))),
    }
  }

  // REQ-1
  // 提交效应关联检查点：网关受理或去重后将检查点持久写入 progRt.checkpoints。
  action hubCommitCheckpoint(cp: ProgRt::Checkpoint): bool = all {
    cp.in(toCheckpoint),
    not(cp.in(progRt.checkpoints.get(PROG))),
    toCheckpoint' = toCheckpoint.exclude(Set(cp)),
    hostEpoch' = hostEpoch, obsToHost' = obsToHost, inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: cp }))),
  }

  // REQ-1
  // 提交无效应静默检查点：当前代宿主的已投递负差分观察仍匹配未阻断当前游标时直接推进检查点而不触碰效应网关（与正向已投递产出遇异步裁剪保持一致收敛，无卡死）。
  action hubCommitSilent(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.req == Nil,
    m.epoch == hostEpoch,
    not(m.cp.in(progRt.checkpoints.get(PROG))),
    obsPosActiveFor(subDisp, CP_TO_POS.get(m.cp)),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    hostEpoch' = hostEpoch, obsToHost' = obsToHost,
    toGateway' = toGateway, toCheckpoint' = toCheckpoint,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: m.cp }))),
  }

  // REQ-3
  // 丢弃旧代、跨缺口或已落点过时在途产出：产出源自已退出旧代宿主、位点因缺口阻断或游标前移失效、或检查点已落盘时由中枢边界丢弃。
  action hubDropObsoleteOutput(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.epoch < hostEpoch or
    not(obsPosActiveFor(subDisp, CP_TO_POS.get(m.cp))) or
    m.cp.in(progRt.checkpoints.get(PROG)),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    hostEpoch' = hostEpoch, obsToHost' = obsToHost,
    toGateway' = toGateway, toCheckpoint' = toCheckpoint,
    commit(NoCall),
  }

  // ---------- 宿主崩溃环境 ----------
  // 程序宿主崩溃重启：递增 hostEpoch 并清空宿主进程内观察输入线，保留中枢与跨进程在途线。
  action crashHost = all {
    hostEpoch' = hostEpoch + 1,
    obsToHost' = Set(),
    inflightToHub' = inflightToHub,
    toGateway' = toGateway,
    toCheckpoint' = toCheckpoint,
    commit(NoCall),
  }

  // ---------- 参与者 ----------
  // 上游观察源
  pure val participant_upstream = Set(
    "upstreamOpenEpoch", "upstreamAppendPlus", "upstreamAppendMinus", "upstreamCompactObs"
  )
  // 中枢引擎
  pure val participant_hub = Set(
    "hubLoadProgram", "hubRegisterKind", "hubSubscribe",
    "hubDispatchObs", "hubAckGap", "hubRedeliverObs",
    "hubVerifyEmit", "hubSubmitEffect", "hubCommitCheckpoint",
    "hubCommitSilent", "hubDropObsoleteOutput"
  )
  // 盯盘程序宿主
  pure val participant_programHost = Set("hostConsumeObs")
  val run_programHost = hostEpoch
  // 崩溃环境
  pure val participant_crashEnv = Set("crashHost")

  action step = {
    val freePlus = PLUS_POS.exclude(obs.streamOf.keys())
    val netPlus = Delta::netActive(obs.liveEpochPos, obs.signOf, obs.supersedes)
      .exclude(obs.compacted)
      .intersect(PLUS_POS)
    val liveCompactable = obs.liveEpochPos.exclude(obs.compacted).intersect(Set("p1", "p2"))
    val knownPos = obs.liveEpochPos.union(obs.compacted).exclude(Set(GAP_POS))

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
        not(OBS_CP.get(subDisp.cursor.get(SUB)).in(progRt.checkpoints.get(PROG))),
        crashHost,
      },
    }
  }

  // ---------- 性质：写在可观察线上 ----------
  // REQ-1
  // 负差分撤回绝不逆转或伪造入网效应：凡已提交检查点的正向观察其对应效应必仍不可逆保留于 effGw.reqs（即使源头观察事后被 <Minus> 撤回），且一切在途效应产出、待入网与已入网请求的观察位点必为 <Plus>。
  val minusDeltaNeverReversesEffects =
    (PROG.in(progRt.checkpoints.keys()) implies
      PLUS_POS.forall(p =>
        OBS_CP.get(p).in(progRt.checkpoints.get(PROG)) implies REQ_FOR.get(p).in(effGw.reqs)
      )) and
    inflightToHub.forall(m =>
      m.req != Nil implies (
        CP_TO_POS.get(m.cp).in(obs.signOf.keys()) and
        obs.signOf.get(CP_TO_POS.get(m.cp)) == Delta::DeltaSign_Plus
      )
    ) and
    toGateway.forall(v =>
      CP_TO_POS.get(v.cp).in(obs.signOf.keys()) and
      obs.signOf.get(CP_TO_POS.get(v.cp)) == Delta::DeltaSign_Plus
    ) and
    effGw.reqs.forall(r =>
      REQ_TO_POS.get(r).in(obs.signOf.keys()) and
      obs.signOf.get(REQ_TO_POS.get(r)) == Delta::DeltaSign_Plus
    )

  // REQ-3
  // 未确认缺口、空游标与跨契约裁剪边界严格阻断越界推进：空游标期零投递零落点零入网；有游标期宿主输入线观察位点不越过当前游标流序、待入网线未入网新观察效应须匹配未阻断当前游标、一切检查点与已入网效应不越过当前游标流序；跨契约核验 deliverOrGap 实传 obs.compacted、ackGap 仅落于已裁剪前缀之后的净有效未裁剪正向观察，且新受理效应与静默负差分落盘必匹配未阻断当前游标（已投递至当前未阻断游标的在途产出遇异步裁剪保持一致收敛）。
  val noAdvanceAcrossDeliveryGap =
    obsToHost.forall(d => POS_ORD.get(d.pos) <= curCursorOrd(subDisp)) and
    toGateway.forall(v =>
      v.req.in(effGw.reqs) or
      obsPosActiveFor(subDisp, CP_TO_POS.get(v.cp))
    ) and
    (if (SUB.in(subDisp.cursor.keys())) {
      val curOrd = POS_ORD.get(subDisp.cursor.get(SUB))
      all {
        PROG.in(progRt.checkpoints.keys()) implies
          progRt.checkpoints.get(PROG).forall(cp => POS_ORD.get(CP_TO_POS.get(cp)) <= curOrd),
        effGw.reqs.forall(r => POS_ORD.get(REQ_TO_POS.get(r)) <= curOrd),
        toCheckpoint.forall(cp => POS_ORD.get(CP_TO_POS.get(cp)) <= curOrd),
      }
    } else {
      all {
        PROG.in(progRt.checkpoints.keys()) implies progRt.checkpoints.get(PROG) == Set(),
        effGw.reqs == Set(),
        toCheckpoint == Set(),
        obsToHost == Set(),
        toGateway == Set(),
      }
    }) and
    match lastCall {
      | uta_hub_subscriptionDispatcher(op) => match op {
          | deliverOrGap(a) => a.compacted == obs.compacted
          | ackGap(a) =>
              a.resumePos.in(Delta::netActive(obs.liveEpochPos, obs.signOf, obs.supersedes).exclude(obs.compacted)) and
              obs.compacted.forall(c => POS_ORD.get(c) < POS_ORD.get(a.resumePos))
          | _ => true
        }
      | uta_hub_effectGateway(op) => match op {
          | submitRequest(a) =>
              a.result == EffGw::SubmitVerdict_Accepted implies obsPosActiveFor(subDisp, REQ_TO_POS.get(a.req))
          | _ => true
        }
      | uta_hub_programRuntime(op) => match op {
          | advanceCheckpoint(a) =>
              (CP_TO_POS.get(a.nextCp).in(obs.signOf.keys()) and
               obs.signOf.get(CP_TO_POS.get(a.nextCp)) == Delta::DeltaSign_Minus) implies
                obsPosActiveFor(subDisp, CP_TO_POS.get(a.nextCp))
          | _ => true
        }
      | _ => true
    }

  // REQ-1
  // REQ-5
  // 入网效应均已注册且不丢不提前落点：凡已入网请求必已注册效应标签且检查点已提交或位于待落点线，且待落点线仅含已入网请求（未注册 Unhandled 绝不提前挂起落点）。
  val idempotentReplayAndCommitOrder =
    effGw.reqs.forall(r =>
      EK.in(effGw.registered) and
      PROG.in(progRt.checkpoints.keys()) and
      (OBS_CP.get(REQ_TO_POS.get(r)).in(progRt.checkpoints.get(PROG)) or
       OBS_CP.get(REQ_TO_POS.get(r)).in(toCheckpoint))
    ) and
    toCheckpoint.forall(cp => REQ_FOR.get(CP_TO_POS.get(cp)).in(effGw.reqs))

  val safety =
    minusDeltaNeverReversesEffects and
    noAdvanceAcrossDeliveryGap and
    idempotentReplayAndCommitOrder

  // ---------- 覆盖目标 ----------
  // REQ-1
  // REQ-5
  // 宿主崩溃重启后重投命中幂等去重：宿主经历崩溃重启后，在检查点落盘前重投同一观察位点请求并在效应网关命中 SubmitVerdict_Duplicate 去重。
  val witnessCrashAndIdempotentReplay =
    hostEpoch > 0 and
    PROG.in(progRt.checkpoints.keys()) and
    effGw.reqs.exists(r =>
      not(OBS_CP.get(REQ_TO_POS.get(r)).in(progRt.checkpoints.get(PROG))) and
      lastCall == uta_hub_effectGateway(EffGw::submitRequest({
        req: r,
        ek: EK,
        result: EffGw::SubmitVerdict_Duplicate,
      }))
    )
  pure val maxSteps_witnessCrashAndIdempotentReplay = 40

  // REQ-3
  // 日志前缀裁剪触发缺口阻断并向前恢复：未被负差分抵消的较早前缀位点被裁剪触发 DeliveryGap 阻断后，经 ackGap 严格向前跳过已裁剪前缀并在后续活跃正向位点恢复消费与落盘。
  val witnessDeliveryGapBlocksAndRecovers =
    SUB.in(subDisp.cursor.keys()) and
    not(SUB.in(subDisp.blockedByGap)) and
    PROG.in(progRt.checkpoints.keys()) and
    OBS_CP.get(subDisp.cursor.get(SUB)).in(progRt.checkpoints.get(PROG)) and
    obs.compacted.exists(gapPos =>
      gapPos.in(PLUS_POS) and
      not(MINUS_FOR.get(gapPos).in(obs.supersedes.keys())) and
      POS_ORD.get(gapPos) < POS_ORD.get(subDisp.cursor.get(SUB)) and
      not(OBS_CP.get(gapPos).in(progRt.checkpoints.get(PROG)))
    )
  pure val maxSteps_witnessDeliveryGapBlocksAndRecovers = 40

  // REQ-3
  // 旧代崩溃遗留在途产出跨越缺口恢复：旧代宿主产出在途消息后发生崩溃（m.epoch < hostEpoch），其未落盘游标遭裁剪触发缺口并经 ackGap 向前跳过恢复后，旧代过时在途产出仍滞留跨进程信道等待边界丢弃且无法推进检查点或入网。
  val witnessLateOutputAcrossGapRecovery =
    SUB.in(subDisp.cursor.keys()) and
    not(SUB.in(subDisp.blockedByGap)) and
    PROG.in(progRt.checkpoints.keys()) and
    progRt.checkpoints.get(PROG) == Set() and
    inflightToHub.exists(m =>
      m.epoch < hostEpoch and
      CP_TO_POS.get(m.cp).in(obs.compacted) and
      POS_ORD.get(CP_TO_POS.get(m.cp)) < POS_ORD.get(subDisp.cursor.get(SUB))
    )
  pure val maxSteps_witnessLateOutputAcrossGapRecovery = 45

  // REQ-1
  // REQ-5
  // 处理器未注册时返回 Unhandled 滞留待入网线且绝不提前挂起落点：效应处理器未注册时 submitRequest 返回 Unhandled，请求不进入 effGw.reqs 也不进入 toCheckpoint，留待 toGateway 等待注册后重投。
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
                not(v.cp.in(progRt.checkpoints.get(PROG)))
              )
          | _ => false
        }
      | _ => false
    }
  pure val maxSteps_witnessUnhandledEffectDeferredOnToGateway = 35

  // REQ-1
  // 负差分撤回经宿主静默消费落盘且不逆转已入网效应：正向观察驱动效应入网并提交检查点后，源头观察被 appendMinus 撤回并经宿主静默落盘，原效应仍保留于 effGw.reqs。
  val witnessMinusDeltaDoesNotUndoEffect =
    PROG.in(progRt.checkpoints.keys()) and
    effGw.reqs.exists(r =>
      val p = REQ_TO_POS.get(r)
      OBS_CP.get(p).in(progRt.checkpoints.get(PROG)) and
      obs.supersedes.keys().exists(m =>
        obs.signOf.get(m) == Delta::DeltaSign_Minus and
        obs.supersedes.get(m) == p and
        OBS_CP.get(m).in(progRt.checkpoints.get(PROG)) and
        lastCall == uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: PROG, nextCp: OBS_CP.get(m) }))
      )
    )
  pure val maxSteps_witnessMinusDeltaDoesNotUndoEffect = 45
}
