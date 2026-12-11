// 标题：组合子五折门禁、列式段扇出、负差分隔离与异步时点注入
// 担心：在多流异步到达、非扁平列混入零拷贝池、环形段窗口淘汰、正向观察被负差分撤回、日志裁剪产生 DeliveryGap、效应处理器延迟注册、定时器 ExpireTimer 任意时点触发、ReturnToAgent AI 异步回调以及程序宿主任意间隙崩溃的环境下，非法墙钟或跨宇宙回边组合子程序混入运行期发出未声明效应或订阅越权流，或列式段越过布局指纹与环窗边界被借用，或负差分撤回反向抹除已入网效应，或宿主越过未确认 DeliveryGap 与崩溃重投产出重复效应请求（REQ-1、REQ-2、REQ-3、REQ-4、REQ-5）。
// 盒子：上游观察源 upstream、中枢引擎 hub、列式段扇出读取方 segmentReader、隔离程序宿主 programHost（按 hostEpoch 崩溃重启）、非确定性定时注入器 clock、异步 AI 回复器 aiResponder、宿主崩溃环境 crashEnv，以及契约盒子 uta_hub_integrationRegistry、uta_observationStore、uta_hpcEngine、uta_hub_subscriptionDispatcher、uta_hub_effectGateway、uta_hub_programRuntime。
// 步骤顺接：上游发布只读列模式并开启观察代次 → 中枢查询列模式后向 HPC 引擎注册列式段池、装载纯观察指标与五折校验盯盘程序，并经 authorizeSubscription 授权流订阅 → 段发布投递 segReadReqs 供扇出借用校验，观察经订阅分发进入 obsToHost 或已完成效应响应进入 respToHost → 宿主无时钟确定性求值产出 inflightToHub → 中枢依次经 emitEffect（toGateway）、submitRequest（未注册退回 unhandledRetry 待 registerKind 后重投，受理后进入 toCheckpoint 与各效应队列）、advanceCheckpoint 收束；每个 var 是一条带延迟的线，先后只来自线上的值。
module combinator_and_injection {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import hpc_segment as Seg from "../.gen/contract"
  import combinator_algebra as Comb from "../.gen/contract"
  import retractable_delta as Delta from "../.gen/contract"
  import uta_hub_integrationRegistry as Reg from "../.gen/contract"
  import uta_observationStore as Obs from "../.gen/contract"
  import uta_hpcEngine as Hpc from "../.gen/contract"
  import uta_hub_subscriptionDispatcher as SubDisp from "../.gen/contract"
  import uta_hub_effectGateway as EffGw from "../.gen/contract"
  import uta_hub_programRuntime as ProgRt from "../.gen/contract"

  pure val OBS_STREAMS: Set[Reg::StreamKey] = Set("s_mkt", "s_sig")
  pure val SCHEMA_STREAMS: Set[Reg::StreamKey] = Set("s_mkt", "s_sig", "s_heap")
  pure val POOL_CANDIDATES: Set[Reg::StreamKey] = Set("s_mkt", "s_heap")
  pure val PLUS_POS_IDS: Set[Obs::PosId] = Set("p1", "p2", "p3", "p4")
  pure val SUBS: Set[SubDisp::SubId] = Set("sub1", "sub2")
  pure val PROGRAMS: Set[ProgRt::ProgramId] = Set("prog_main", "prog_clock", "prog_bad_univ")
  pure val INDICATORS: Set[Hpc::IndicatorId] = Set("ind_ema", "ind_bad_eff")

  pure val EK_EXPIRE: Comb::EffectTag = Comb::EffectTag_ExpireTimer
  pure val EK_RETURN_TO_AGENT: Comb::EffectTag = Comb::EffectTag_ReturnToAgent
  pure val EK_WRITE_INTENT: Comb::EffectTag = Comb::EffectTag_WriteIntent
  pure val EFFECT_TAGS: Set[Comb::EffectTag] = Set(EK_EXPIRE, EK_RETURN_TO_AGENT, EK_WRITE_INTENT)
  pure val REQ_OUTCOMES: Set[EffGw::ReqOutcome] = Set(EffGw::ReqOutcome_Completed, EffGw::ReqOutcome_Rejected)

  // REQ-1
  // REQ-2
  // REQ-3
  // 只读流列模式与列式段规格常量：s_mkt/s_sig 为扁平 F64 列，s_heap 含非扁平 HeapRef 列。
  pure val FLAT_SCHEMA: Seg::StreamSchema = Map(1 -> Seg::ColType_F64)
  pure val HEAP_SCHEMA: Seg::StreamSchema = Map(1 -> Seg::ColType_HeapRef)
  pure val STREAM_SCHEMAS: Reg::StreamKey -> Seg::StreamSchema = Map(
    "s_mkt" -> FLAT_SCHEMA,
    "s_sig" -> FLAT_SCHEMA,
    "s_heap" -> HEAP_SCHEMA
  )

  pure val SPEC_GOOD: Seg::SegmentSpec = {
    cols: List({ colId: 1, colType: Seg::ColType_F64, offset: 0 }),
    rowStride: 8,
    rowsPerSeg: 8,
    ringSlots: 2,
    cadenceMs: 100,
    gapPolicy: Seg::GapPolicy_CarryForward,
    maxWindowRows: 4,
  }

  pure val SPEC_BAD_HEAP: Seg::SegmentSpec = {
    cols: List({ colId: 1, colType: Seg::ColType_HeapRef, offset: 0 }),
    rowStride: 8,
    rowsPerSeg: 8,
    ringSlots: 2,
    cadenceMs: 100,
    gapPolicy: Seg::GapPolicy_StrictHalt,
    maxWindowRows: 4,
  }

  pure val GOOD_LAYOUT_FP: Seg::LayoutFingerprint = {
    cols: SPEC_GOOD.cols,
    rowStride: SPEC_GOOD.rowStride,
    rowsPerSeg: SPEC_GOOD.rowsPerSeg,
  }

  pure val BAD_LAYOUT_FP: Seg::LayoutFingerprint = {
    cols: List({ colId: 1, colType: Seg::ColType_I64, offset: 0 }),
    rowStride: 16,
    rowsPerSeg: SPEC_GOOD.rowsPerSeg,
  }

  pure def deriveLayoutFp(spec: Seg::SegmentSpec): Seg::LayoutFingerprint = {
    cols: spec.cols,
    rowStride: spec.rowStride,
    rowsPerSeg: spec.rowsPerSeg,
  }

  // REQ-1
  // REQ-3
  // REQ-5
  // 真实组合子 DAG 值树常量：7 节点合法双槽位程序、含墙钟非法程序、跨宇宙回边非法程序，以及合法/带效应指标子图。
  pure val PROG_MAIN_EXPR: Comb::CombExpr = Map(
    0 -> Comb::CombNode_PooledWindowNode({ inSlot: 0, fieldId: 1, windowRows: 4 }),
    1 -> Comb::CombNode_SeriesReduceNode({ reduceOp: Comb::ReduceOp_Ema, arg: 0 }),
    2 -> Comb::CombNode_FieldReadNode({ inSlot: 1, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    3 -> Comb::CombNode_CompareNode({ cmpOp: Comb::CmpOp_Gt, left: 2, right: 1 }),
    4 -> Comb::CombNode_WhenEmitNode({ guard: 3, basisNode: 2, effTag: EK_EXPIRE }),
    5 -> Comb::CombNode_ChainOnDoneNode({ prevAction: 4, nextTag: EK_RETURN_TO_AGENT }),
    6 -> Comb::CombNode_ChainOnDoneNode({ prevAction: 5, nextTag: EK_WRITE_INTENT })
  )

  pure val PROG_BAD_CLOCK: Comb::CombExpr = Map(
    0 -> Comb::CombNode_FieldReadNode({ inSlot: 0, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    1 -> Comb::CombNode_AmbientClockNode({ marker: 0 }),
    2 -> Comb::CombNode_CompareNode({ cmpOp: Comb::CmpOp_Gt, left: 0, right: 1 }),
    3 -> Comb::CombNode_WhenEmitNode({ guard: 2, basisNode: 0, effTag: EK_WRITE_INTENT })
  )

  pure val PROG_BAD_UNIVERSE: Comb::CombExpr = Map(
    0 -> Comb::CombNode_FieldReadNode({ inSlot: 0, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    1 -> Comb::CombNode_CompareNode({ cmpOp: Comb::CmpOp_Eq, left: 0, right: 0 }),
    2 -> Comb::CombNode_WhenEmitNode({ guard: 1, basisNode: 0, effTag: EK_EXPIRE }),
    3 -> Comb::CombNode_CompareNode({ cmpOp: Comb::CmpOp_Gt, left: 2, right: 0 })
  )

  pure val PROG_EXPRS: ProgRt::ProgramId -> Comb::CombExpr = Map(
    "prog_main" -> PROG_MAIN_EXPR,
    "prog_clock" -> PROG_BAD_CLOCK,
    "prog_bad_univ" -> PROG_BAD_UNIVERSE
  )

  pure val PROG_ROOTS: ProgRt::ProgramId -> int = Map(
    "prog_main" -> 6,
    "prog_clock" -> 3,
    "prog_bad_univ" -> 3
  )

  pure val IND_EMA_EXPR: Comb::CombExpr = Map(
    0 -> Comb::CombNode_PooledWindowNode({ inSlot: 0, fieldId: 1, windowRows: 4 }),
    1 -> Comb::CombNode_SeriesReduceNode({ reduceOp: Comb::ReduceOp_Ema, arg: 0 }),
    2 -> Comb::CombNode_FieldReadNode({ inSlot: 0, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    3 -> Comb::CombNode_BinMathNode({ mathOp: Comb::MathOp_Sub, left: 2, right: 1 })
  )

  pure val IND_BAD_EFF: Comb::CombExpr = Map(
    0 -> Comb::CombNode_FieldReadNode({ inSlot: 0, fieldId: 1, expectedCol: Seg::ColType_F64 }),
    1 -> Comb::CombNode_CompareNode({ cmpOp: Comb::CmpOp_Gt, left: 0, right: 0 }),
    2 -> Comb::CombNode_WhenEmitNode({ guard: 1, basisNode: 0, effTag: EK_WRITE_INTENT })
  )

  pure val IND_EXPRS: Hpc::IndicatorId -> Comb::CombExpr = Map(
    "ind_ema" -> IND_EMA_EXPR,
    "ind_bad_eff" -> IND_BAD_EFF
  )

  pure val IND_ROOTS: Hpc::IndicatorId -> int = Map(
    "ind_ema" -> 3,
    "ind_bad_eff" -> 2
  )

  // 观察代次起点、负差分位点与确定性检查点/请求身份映射
  pure val GAP_POS_FOR_STREAM: Reg::StreamKey -> Obs::PosId = Map(
    "s_mkt" -> "gap_mkt",
    "s_sig" -> "gap_sig"
  )

  pure val MINUS_POS_FOR: Obs::PosId -> Obs::PosId = Map(
    "p1" -> "m1", "p2" -> "m2", "p3" -> "m3", "p4" -> "m4"
  )

  pure val OBS_CP: Obs::PosId -> ProgRt::Checkpoint = Map(
    "p1" -> "cp_obs_1", "p2" -> "cp_obs_2", "p3" -> "cp_obs_3", "p4" -> "cp_obs_4",
    "m1" -> "cp_min_1", "m2" -> "cp_min_2", "m3" -> "cp_min_3", "m4" -> "cp_min_4",
    "gap_mkt" -> "cp_gap_mkt", "gap_sig" -> "cp_gap_sig"
  )

  pure val TIMER_REQ: Obs::PosId -> EffGw::ReqId = Map(
    "p1" -> "req_exp_1", "p2" -> "req_exp_2", "p3" -> "req_exp_3", "p4" -> "req_exp_4"
  )

  pure val SIG_WRITE_REQ: Obs::PosId -> EffGw::ReqId = Map(
    "p1" -> "req_sig_1", "p2" -> "req_sig_2", "p3" -> "req_sig_3", "p4" -> "req_sig_4"
  )

  pure val TIMER_DONE_CP: EffGw::ReqId -> ProgRt::Checkpoint = Map(
    "req_exp_1" -> "cp_exp_1", "req_exp_2" -> "cp_exp_2",
    "req_exp_3" -> "cp_exp_3", "req_exp_4" -> "cp_exp_4"
  )

  pure val AI_REQ_AFTER_TIMER: EffGw::ReqId -> EffGw::ReqId = Map(
    "req_exp_1" -> "req_ai_1", "req_exp_2" -> "req_ai_2",
    "req_exp_3" -> "req_ai_3", "req_exp_4" -> "req_ai_4"
  )

  pure val AI_DONE_CP: EffGw::ReqId -> ProgRt::Checkpoint = Map(
    "req_ai_1" -> "cp_ai_1", "req_ai_2" -> "cp_ai_2",
    "req_ai_3" -> "cp_ai_3", "req_ai_4" -> "cp_ai_4"
  )

  pure val WRITE_REQ_AFTER_AI: EffGw::ReqId -> EffGw::ReqId = Map(
    "req_ai_1" -> "req_wrt_1", "req_ai_2" -> "req_wrt_2",
    "req_ai_3" -> "req_wrt_3", "req_ai_4" -> "req_wrt_4"
  )

  // ---------- 组合子 DAG 五折纯求值辅助（与 combinator_algebra 保持严格同构并由 VDMJ 回放校验） ----------
  type NodeFold = {
    slots: Set[int],
    fieldsOk: bool,
    clockless: bool,
    univ: int,
    univOk: bool,
    sortCode: int,
    effects: Set[Comb::EffectTag],
    poolOk: bool,
  }

  pure def isFlatColType(ct: Seg::ColType): bool =
    ct == Seg::ColType_F64 or ct == Seg::ColType_I64 or ct == Seg::ColType_TsNs

  pure def nodeChildrenOf(n: Comb::CombNode): Set[int] = match n {
    | CombNode_FieldReadNode(_) => Set()
    | CombNode_PooledWindowNode(_) => Set()
    | CombNode_SeriesReduceNode(x) => Set(x.arg)
    | CombNode_BinMathNode(x) => Set(x.left, x.right)
    | CombNode_CompareNode(x) => Set(x.left, x.right)
    | CombNode_AmbientClockNode(_) => Set()
    | CombNode_WhenEmitNode(x) => Set(x.guard, x.basisNode)
    | CombNode_ChainOnDoneNode(x) => Set(x.prevAction)
  }

  pure def isAcyclicDag(expr: Comb::CombExpr, root: int): bool =
    root.in(expr.keys()) and
    expr.keys() != Set() and
    expr.keys().forall(id =>
      nodeChildrenOf(expr.get(id)).forall(c => c.in(expr.keys()) and c < id)
    )

  pure def foldDagAtRoot(expr: Comb::CombExpr, root: int, env: Comb::CompileEnv): NodeFold = {
    val emptyFold: NodeFold = {
      slots: Set(), fieldsOk: false, clockless: true, univ: 0,
      univOk: false, sortCode: 0, effects: Set(), poolOk: false,
    }
    val table = range(0, root + 1).foldl(Map(), (acc, id) =>
      if (not(id.in(expr.keys())))
        acc.put(id, emptyFold)
      else {
        val nf: NodeFold = match expr.get(id) {
          | CombNode_FieldReadNode(x) => {
              slots: Set(x.inSlot),
              fieldsOk:
                x.inSlot.in(env.slotSchemas.keys()) and
                x.fieldId.in(env.slotSchemas.get(x.inSlot).keys()) and
                env.slotSchemas.get(x.inSlot).get(x.fieldId) == x.expectedCol and
                isFlatColType(x.expectedCol),
              clockless: true,
              univ: 0,
              univOk: true,
              sortCode: 1,
              effects: Set(),
              poolOk: true,
            }
          | CombNode_PooledWindowNode(x) => {
              slots: Set(x.inSlot),
              fieldsOk:
                x.inSlot.in(env.slotSchemas.keys()) and
                x.fieldId.in(env.slotSchemas.get(x.inSlot).keys()) and
                isFlatColType(env.slotSchemas.get(x.inSlot).get(x.fieldId)),
              clockless: true,
              univ: 0,
              univOk: true,
              sortCode: 3,
              effects: Set(),
              poolOk:
                x.inSlot.in(env.poolMaxRows.keys()) and
                x.windowRows <= env.poolMaxRows.get(x.inSlot),
            }
          | CombNode_SeriesReduceNode(x) => {
              val a = acc.get(x.arg)
              {
                slots: a.slots,
                fieldsOk: a.fieldsOk,
                clockless: a.clockless,
                univ: 0,
                univOk: a.univOk and a.univ == 0,
                sortCode: if (a.sortCode == 3) 1 else 0,
                effects: a.effects,
                poolOk: a.poolOk,
              }
            }
          | CombNode_BinMathNode(x) => {
              val l = acc.get(x.left)
              val r = acc.get(x.right)
              {
                slots: l.slots.union(r.slots),
                fieldsOk: l.fieldsOk and r.fieldsOk,
                clockless: l.clockless and r.clockless,
                univ: 0,
                univOk: l.univOk and r.univOk and l.univ == 0 and r.univ == 0,
                sortCode: if (l.sortCode == 1 and r.sortCode == 1) 1 else 0,
                effects: l.effects.union(r.effects),
                poolOk: l.poolOk and r.poolOk,
              }
            }
          | CombNode_CompareNode(x) => {
              val l = acc.get(x.left)
              val r = acc.get(x.right)
              {
                slots: l.slots.union(r.slots),
                fieldsOk: l.fieldsOk and r.fieldsOk,
                clockless: l.clockless and r.clockless,
                univ: 0,
                univOk: l.univOk and r.univOk and l.univ == 0 and r.univ == 0,
                sortCode: if (l.sortCode == 1 and r.sortCode == 1) 2 else 0,
                effects: l.effects.union(r.effects),
                poolOk: l.poolOk and r.poolOk,
              }
            }
          | CombNode_AmbientClockNode(_) => {
              slots: Set(),
              fieldsOk: true,
              clockless: false,
              univ: 0,
              univOk: true,
              sortCode: 1,
              effects: Set(),
              poolOk: true,
            }
          | CombNode_WhenEmitNode(x) => {
              val gd = acc.get(x.guard)
              val bs = acc.get(x.basisNode)
              {
                slots: gd.slots.union(bs.slots),
                fieldsOk: gd.fieldsOk and bs.fieldsOk,
                clockless: gd.clockless and bs.clockless,
                univ: 1,
                univOk: gd.univOk and bs.univOk and gd.univ == 0 and bs.univ == 0,
                sortCode: if (gd.sortCode == 2 and bs.sortCode.in(Set(1, 2, 3))) 4 else 0,
                effects: gd.effects.union(bs.effects).union(Set(x.effTag)),
                poolOk: gd.poolOk and bs.poolOk,
              }
            }
          | CombNode_ChainOnDoneNode(x) => {
              val pv = acc.get(x.prevAction)
              {
                slots: pv.slots,
                fieldsOk: pv.fieldsOk,
                clockless: pv.clockless,
                univ: 1,
                univOk: pv.univOk and pv.univ == 1,
                sortCode: if (pv.sortCode == 4) 4 else 0,
                effects: pv.effects.union(Set(x.nextTag)),
                poolOk: pv.poolOk,
              }
            }
        }
        acc.put(id, nf)
      }
    )
    table.get(root)
  }

  pure def evalFiveFolds(expr: Comb::CombExpr, root: int, env: Comb::CompileEnv): Comb::FoldVerdict =
    if (not(isAcyclicDag(expr, root)))
      Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_InvalidDag)
    else {
      val nf = foldDagAtRoot(expr, root, env)
      if (not(nf.fieldsOk))
        Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_MissingField)
      else if (not(nf.clockless))
        Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_AmbientClockForbidden)
      else if (not(nf.univOk))
        Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_CrossUniverseViolation)
      else if (nf.sortCode == 0)
        Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_SortMismatch)
      else if (not(nf.poolOk))
        Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_PoolPreconditionFailed)
      else
        Comb::FoldVerdict_FoldPassed
    }

  pure def evalObsIndicatorFolds(expr: Comb::CombExpr, root: int, env: Comb::CompileEnv): Comb::FoldVerdict = {
    val v = evalFiveFolds(expr, root, env)
    if (v != Comb::FoldVerdict_FoldPassed)
      v
    else {
      val nf = foldDagAtRoot(expr, root, env)
      if (nf.effects != Set() or nf.univ != 0)
        Comb::FoldVerdict_FoldFailure(Comb::FoldFailure_CrossUniverseViolation)
      else
        Comb::FoldVerdict_FoldPassed
    }
  }

  pure def derivedStreamsOf(spec: ProgRt::ProgramSpec): Set[Reg::StreamKey] = {
    val nf = foldDagAtRoot(spec.expr, spec.root, spec.env)
    nf.slots.filter(s => s.in(spec.bindings.keys())).map(s => spec.bindings.get(s))
  }

  pure def derivedEffectsOf(spec: ProgRt::ProgramSpec): Set[Comb::EffectTag] =
    foldDagAtRoot(spec.expr, spec.root, spec.env).effects

  // ---------- 行为一侧线上载荷类型 ----------
  type SubAuth = {
    sub: SubDisp::SubId,
    prog: ProgRt::ProgramId,
    sk: Reg::StreamKey,
  }

  type SegReadReq = {
    reader: str,
    sk: Reg::StreamKey,
    expectedLayout: Seg::LayoutFingerprint,
    segSeq: int,
  }

  type ObsDelivery = {
    sub: SubDisp::SubId,
    prog: ProgRt::ProgramId,
    sk: Reg::StreamKey,
    pos: Obs::PosId,
    sign: Delta::DeltaSign,
  }

  type RespDelivery = {
    prog: ProgRt::ProgramId,
    req: EffGw::ReqId,
    ek: Comb::EffectTag,
    out: EffGw::ReqOutcome,
    originPos: Obs::PosId,
  }

  type PendingEff = {
    req: EffGw::ReqId,
    ek: Comb::EffectTag,
  }

  type HostOutput = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
    eff: Opt[PendingEff],
    sub: Opt[SubDisp::SubId],
    triggerReq: Opt[EffGw::ReqId],
    originPos: Obs::PosId,
    epoch: int,
  }

  type VerifiedEmit = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
    req: EffGw::ReqId,
    ek: Comb::EffectTag,
    sub: Opt[SubDisp::SubId],
    triggerReq: Opt[EffGw::ReqId],
    originPos: Obs::PosId,
  }

  type StagedCheckpoint = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
  }

  type ReqMeta = {
    prog: ProgRt::ProgramId,
    cp: ProgRt::Checkpoint,
    ek: Comb::EffectTag,
    originPos: Obs::PosId,
  }

  pure val DUMMY_SUB_AUTH: SubAuth = { sub: "", prog: "", sk: "" }
  pure val DUMMY_SEG_REQ: SegReadReq = { reader: "", sk: "", expectedLayout: BAD_LAYOUT_FP, segSeq: 0 }
  pure val DUMMY_OBS: ObsDelivery = { sub: "", prog: "", sk: "", pos: "", sign: Delta::DeltaSign_Plus }
  pure val DUMMY_RESP: RespDelivery = {
    prog: "", req: "", ek: EK_EXPIRE, out: EffGw::ReqOutcome_Rejected, originPos: "",
  }
  pure val DUMMY_OUT: HostOutput = {
    prog: "", cp: "", eff: Nil, sub: Nil, triggerReq: Nil, originPos: "", epoch: -1,
  }
  pure val DUMMY_EMIT: VerifiedEmit = {
    prog: "", cp: "", req: "", ek: EK_EXPIRE, sub: Nil, triggerReq: Nil, originPos: "",
  }
  pure val DUMMY_CP: StagedCheckpoint = { prog: "", cp: "" }

  // 契约盒子的反馈线
  var reg: Reg::Registry // 接入与只读模式治理
  var obs: Obs::Journal // 可撤回观察日志存储
  var hpc: Hpc::Engine // HPC 列式段池与指标引擎
  var subDisp: SubDisp::Dispatch // 事件订阅调度
  var effGw: EffGw::Effects // 效应请求路由
  var progRt: ProgRt::Programs // 盯盘程序协调

  // 宿主运行代次与进程内瞬态输入线（崩溃时清空）
  var hostEpoch: int // 程序宿主运行代次
  var obsToHost: Set[ObsDelivery] // 投递至宿主的观察事件线
  var respToHost: Set[RespDelivery] // 注入至宿主的已完成效应响应线

  // 模式治理、HPC 段扇出与五折装载线（跨宿主崩溃保留）
  var verifiedSchemas: Reg::StreamKey -> Seg::StreamSchema // 中枢经 queryReadSchema 确认的流列模式
  var schemaNilProbed: Set[Reg::StreamKey] // 已触发未发布列模式空查询的流集合
  var poolsToRegister: Set[Reg::StreamKey] // 待注册列式段池的候选流
  var segReadReqs: Set[SegReadReq] // 待扇出借用校验的列式段描述符线
  var indicatorsToLoad: Set[Hpc::IndicatorId] // 待装载候选观察指标
  var programsToLoad: Set[ProgRt::ProgramId] // 待装载候选盯盘程序
  var toSubscribe: Set[SubAuth] // 已过 authorizeSubscription 授权待建订阅的流绑定线

  // 跨进程在途线与中枢持久协调线（跨宿主崩溃保留）
  var inflightToHub: Set[HostOutput] // 宿主发往中枢的在途产出线
  var subProgram: SubDisp::SubId -> ProgRt::ProgramId // 订阅归属的盯盘程序
  var subHandled: Set[(SubDisp::SubId, Obs::PosId)] // 订阅已投递或经确认跨过的观察位置
  var obsSentEpoch: SubDisp::SubId -> int // 订阅当前游标最近投递的宿主代次
  var respSentEpoch: EffGw::ReqId -> int // 已完成效应最近注入的宿主代次
  var toGateway: Set[VerifiedEmit] // 已过 emitEffect 校验待入网关的请求线
  var unhandledRetry: Set[VerifiedEmit] // 因效应处理器未注册被网关退回待重投的请求线
  var toCheckpoint: Set[StagedCheckpoint] // 已过网关受理待落检查点的提交线
  var reqBinding: EffGw::ReqId -> ReqMeta // 已登记效应请求的归属程序、检查点与源头正向观察
  var timerQueue: Set[EffGw::ReqId] // 待任意时点触发的已登记 ExpireTimer 定时请求线
  var aiQueue: Set[EffGw::ReqId] // 待异步回复的已登记 ReturnToAgent 请求线
  var tradeQueue: Set[EffGw::ReqId] // 待完成回执的已登记 WriteIntent 效应线
  var lastCall: Call

  // ---------- 契约盒子的反馈线按 VDM post 前进 ----------
  pure def regAfter(s: Reg::Registry, call: Call): Reg::Registry = match call {
    | uta_hub_integrationRegistry(op) => match op {
        | openSession(a) => { ...s, live: s.live.put(a.src, a.caps) }
        | closeSession(a) => {
            ...s,
            live: s.live.keys().exclude(Set(a.src)).mapBy(k => s.live.get(k)),
          }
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
        | unpinBasis(a) => { ...s, pins: s.pins.keys().exclude(Set(a.pid)).mapBy(k => s.pins.get(k)) }
        | compactObs(a) => {
            ...s,
            compacted: s.compacted.union(a.targets),
            liveEpochPos: s.liveEpochPos.exclude(a.targets),
          }
      }
    | _ => s
  }

  pure def hpcAfter(s: Hpc::Engine, call: Call): Hpc::Engine = match call {
    | uta_hpcEngine(op) => match op {
        | registerPooledStream(a) => match a.result {
            | PoolCheck_PoolEligible => {
                ...s,
                layoutOf: s.layoutOf.put(a.sk, deriveLayoutFp(a.spec)),
                ringSlotsOf: s.ringSlotsOf.put(a.sk, a.spec.ringSlots),
              }
            | _ => s
          }
        | publishSegment(a) => { ...s, headSeg: s.headSeg.put(a.sk, a.segSeq) }
        | borrowSegment(_) => s
        | loadIndicator(a) => match a.result {
            | FoldVerdict_FoldPassed => { ...s, indicators: s.indicators.union(Set(a.ind)) }
            | FoldVerdict_FoldFailure(_) => s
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
            | FoldVerdict_FoldPassed => {
                ...s,
                streamsOf: s.streamsOf.put(a.p, derivedStreamsOf(a.spec)),
                effectsOf: s.effectsOf.put(a.p, derivedEffectsOf(a.spec)),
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
    reg' = regAfter(reg, call),
    obs' = obsAfter(obs, call),
    hpc' = hpcAfter(hpc, call),
    subDisp' = subDispAfter(subDisp, call),
    effGw' = effGwAfter(effGw, call),
    progRt' = progRtAfter(progRt, call),
  }

  action hostWiresUnchanged = all {
    hostEpoch' = hostEpoch,
    obsToHost' = obsToHost,
    respToHost' = respToHost,
  }

  action hpcAndLoadWiresUnchanged = all {
    verifiedSchemas' = verifiedSchemas,
    schemaNilProbed' = schemaNilProbed,
    poolsToRegister' = poolsToRegister,
    segReadReqs' = segReadReqs,
    indicatorsToLoad' = indicatorsToLoad,
    programsToLoad' = programsToLoad,
    toSubscribe' = toSubscribe,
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
    unhandledRetry' = unhandledRetry,
    toCheckpoint' = toCheckpoint,
    reqBinding' = reqBinding,
  }

  action effectQueuesUnchanged = all {
    timerQueue' = timerQueue,
    aiQueue' = aiQueue,
    tradeQueue' = tradeQueue,
  }

  action init = all {
    reg' = Reg::initial,
    obs' = Obs::initial,
    hpc' = Hpc::initial,
    subDisp' = SubDisp::initial,
    effGw' = EffGw::initial,
    progRt' = ProgRt::initial,
    hostEpoch' = 0,
    obsToHost' = Set(),
    respToHost' = Set(),
    verifiedSchemas' = Map(),
    schemaNilProbed' = Set(),
    poolsToRegister' = POOL_CANDIDATES,
    segReadReqs' = Set(),
    indicatorsToLoad' = INDICATORS,
    programsToLoad' = PROGRAMS,
    toSubscribe' = Set(),
    inflightToHub' = Set(),
    subProgram' = Map(),
    subHandled' = Set(),
    obsSentEpoch' = Map(),
    respSentEpoch' = Map(),
    toGateway' = Set(),
    unhandledRetry' = Set(),
    toCheckpoint' = Set(),
    reqBinding' = Map(),
    timerQueue' = Set(),
    aiQueue' = Set(),
    tradeQueue' = Set(),
    lastCall' = NoCall,
  }

  // ---------- 上游列模式发布与可撤回观察写入 ----------
  // REQ-2
  // 发布只读流列模式：上游接入点向接入治理表上报指定观察流的物理列模式。
  action upstreamPublishSchema(sk: Reg::StreamKey): bool = all {
    sk.in(SCHEMA_STREAMS),
    not(sk.in(reg.readSchemas.keys())),
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_integrationRegistry(Reg::publishReadSchema({
      sk: sk,
      schema: STREAM_SCHEMAS.get(sk),
    }))),
  }

  // REQ-3
  // 开启观察流新纪元：为尚未开启的只读观察流登记首纪元起点位置。
  action upstreamOpenEpoch(sk: Reg::StreamKey): bool = all {
    sk.in(OBS_STREAMS),
    val gapPos = GAP_POS_FOR_STREAM.get(sk)
    all {
      not(gapPos.in(obs.streamOf.keys())),
      not(obs.streamOf.keys().exists(p => obs.streamOf.get(p) == sk)),
      hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
      hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_observationStore(Obs::openEpoch({ sk: sk, nextEpoch: 1, gapPos: gapPos }))),
    }
  }

  // REQ-3
  // 追加正向观察增量：向已开启当前纪元的只读数据流追加 <Plus> 观察位点。
  action upstreamAppendPlus(sk: Reg::StreamKey, pos: Obs::PosId): bool = all {
    sk.in(OBS_STREAMS),
    pos.in(PLUS_POS_IDS),
    not(pos.in(obs.streamOf.keys())),
    GAP_POS_FOR_STREAM.get(sk).in(obs.streamOf.keys()),
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_observationStore(Obs::appendPlus({ sk: sk, epoch: 1, pos: pos }))),
  }

  // REQ-1
  // 追加负差分撤回观察：对当前净有效且未裁剪的正向观察位点追加 <Minus> 负向增量予以抵消。
  action upstreamAppendMinus(oldPos: Obs::PosId): bool = all {
    oldPos.in(PLUS_POS_IDS),
    oldPos.in(obs.liveEpochPos),
    not(oldPos.in(obs.compacted)),
    obs.signOf.get(oldPos) == Delta::DeltaSign_Plus,
    not(obs.supersedes.keys().exists(m => obs.supersedes.get(m) == oldPos)),
    val minusPos = MINUS_POS_FOR.get(oldPos)
    all {
      not(minusPos.in(obs.streamOf.keys())),
      hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
      hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_observationStore(Obs::appendMinus({ oldPos: oldPos, minusPos: minusPos }))),
    }
  }

  // REQ-1
  // 闭合裁剪未钉住观察：保留期推进时成对闭合裁剪未钉住观察位点（若已被 <Minus> 撤回则连同撤回位点一并裁剪）。
  action upstreamCompactObs(pos: Obs::PosId): bool = all {
    pos.in(PLUS_POS_IDS),
    pos.in(obs.liveEpochPos),
    not(pos.in(obs.compacted)),
    obs.compacted.size() < 2,
    val m = MINUS_POS_FOR.get(pos)
    val targets = if (m.in(obs.supersedes.keys())) Set(pos, m) else Set(pos)
    all {
      targets.subseteq(obs.streamOf.keys()),
      obs.pins.keys().forall(pid => targets.intersect(obs.pins.get(pid)) == Set()),
      hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
      hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_observationStore(Obs::compactObs({ targets: targets }))),
    }
  }

  // ---------- 中枢列模式查询、列式段池扇出与组合子五折装载 ----------
  // REQ-2
  // 查询流只读列模式：中枢从接入治理表读取流列模式，已发布则缓存供段池注册与五折编译环境使用。
  action hubQuerySchema(sk: Reg::StreamKey): bool = all {
    sk.in(SCHEMA_STREAMS),
    not(sk.in(verifiedSchemas.keys())),
    sk.in(reg.readSchemas.keys()) or not(sk.in(schemaNilProbed)),
    val res: Opt[Seg::StreamSchema] =
      if (sk.in(reg.readSchemas.keys())) Some(reg.readSchemas.get(sk)) else Nil
    all {
      verifiedSchemas' = match res {
        | Some(sc) => verifiedSchemas.put(sk, sc)
        | Nil => verifiedSchemas
      },
      schemaNilProbed' = match res {
        | Some(_) => schemaNilProbed
        | Nil => schemaNilProbed.union(Set(sk))
      },
      poolsToRegister' = poolsToRegister,
      segReadReqs' = segReadReqs,
      indicatorsToLoad' = indicatorsToLoad,
      programsToLoad' = programsToLoad,
      toSubscribe' = toSubscribe, subProgram' = subProgram,
      hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hub_integrationRegistry(Reg::queryReadSchema({ sk: sk, result: res }))),
    }
  }

  // REQ-1
  // REQ-3
  // 注册零拷贝列式段池：校验 64B 块对齐与扁平列约束，合法规格登记结构化布局指纹，含 HeapRef 列以 NonFlatColumn 拒斥。
  action hubRegisterPool(sk: Reg::StreamKey): bool = all {
    sk.in(poolsToRegister),
    sk.in(verifiedSchemas.keys()),
    not(sk.in(hpc.layoutOf.keys())),
    val schema = verifiedSchemas.get(sk)
    val spec = if (sk == "s_mkt") SPEC_GOOD else SPEC_BAD_HEAP
    val verdict =
      if (sk == "s_mkt") Seg::PoolCheck_PoolEligible else Seg::PoolCheck_NonFlatColumn
    all {
      poolsToRegister' = poolsToRegister.exclude(Set(sk)),
      verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
      segReadReqs' = segReadReqs,
      indicatorsToLoad' = indicatorsToLoad,
      programsToLoad' = programsToLoad,
      toSubscribe' = toSubscribe, subProgram' = subProgram,
      hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hpcEngine(Hpc::registerPooledStream({
        sk: sk, schema: schema, spec: spec, result: verdict,
      }))),
    }
  }

  // REQ-1
  // REQ-3
  // 发布列式段并推进环窗：单调推进 s_mkt 最新段序号（1 -> 2 -> 3，ringSlots=2），首段同步投递快慢读取方与错误布局请求，随环窗推进自然淘汰慢读取方。
  action hubPublishSegment: bool = all {
    "s_mkt".in(hpc.layoutOf.keys()),
    val nextSeq = if ("s_mkt".in(hpc.headSeg.keys())) hpc.headSeg.get("s_mkt") + 1 else 1
    all {
      nextSeq <= 3,
      val newReqs: Set[SegReadReq] =
        if (nextSeq == 1)
          Set(
            { reader: "r_fast", sk: "s_mkt", expectedLayout: GOOD_LAYOUT_FP, segSeq: 1 },
            { reader: "r_slow", sk: "s_mkt", expectedLayout: GOOD_LAYOUT_FP, segSeq: 1 },
            { reader: "r_bad_abi", sk: "s_mkt", expectedLayout: BAD_LAYOUT_FP, segSeq: 1 }
          )
        else if (nextSeq == 2)
          Set({ reader: "r_fanout", sk: "s_mkt", expectedLayout: GOOD_LAYOUT_FP, segSeq: 2 })
        else
          Set()
      all {
        segReadReqs' = segReadReqs.union(newReqs),
        verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
        poolsToRegister' = poolsToRegister,
        indicatorsToLoad' = indicatorsToLoad,
        programsToLoad' = programsToLoad,
        toSubscribe' = toSubscribe, subProgram' = subProgram,
        hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
        commit(uta_hpcEngine(Hpc::publishSegment({ sk: "s_mkt", segSeq: nextSeq }))),
      }
    }
  }

  // REQ-1
  // REQ-3
  // 扇出借用只读列式段：核对结构化布局指纹与环形保留窗口，区分 Borrowed、LayoutMismatch 与滑出环窗的 BeyondRetention。
  action hpcBorrowSegment(req: SegReadReq): bool = all {
    req.in(segReadReqs),
    req.sk.in(hpc.layoutOf.keys()),
    val layoutOk = (req.expectedLayout == hpc.layoutOf.get(req.sk))
    val inWindow =
      req.sk.in(hpc.headSeg.keys()) and
      req.segSeq <= hpc.headSeg.get(req.sk) and
      hpc.headSeg.get(req.sk) < req.segSeq + hpc.ringSlotsOf.get(req.sk)
    val verdict =
      if (not(layoutOk)) Hpc::BorrowVerdict_LayoutMismatch
      else if (not(inWindow)) Hpc::BorrowVerdict_BeyondRetention
      else Hpc::BorrowVerdict_Borrowed
    all {
      segReadReqs' = segReadReqs.exclude(Set(req)),
      verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
      poolsToRegister' = poolsToRegister,
      indicatorsToLoad' = indicatorsToLoad,
      programsToLoad' = programsToLoad,
      toSubscribe' = toSubscribe, subProgram' = subProgram,
      hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hpcEngine(Hpc::borrowSegment({
        sk: req.sk, expectedLayout: req.expectedLayout, segSeq: req.segSeq, result: verdict,
      }))),
    }
  }

  // REQ-1
  // REQ-3
  // 装载观察宇宙指标子图：对纯观察指标通过五折加零效应门禁，夹带效应节点的指标以 CrossUniverseViolation 拒载。
  action hubLoadIndicator(ind: Hpc::IndicatorId): bool = all {
    ind.in(indicatorsToLoad),
    not(ind.in(hpc.indicators)),
    "s_mkt".in(verifiedSchemas.keys()),
    "s_mkt".in(hpc.layoutOf.keys()),
    val indEnv: Comb::CompileEnv = {
      slotSchemas: Map(0 -> verifiedSchemas.get("s_mkt")),
      poolMaxRows: Map(0 -> SPEC_GOOD.maxWindowRows),
    }
    val spec: Hpc::IndicatorSpec = {
      expr: IND_EXPRS.get(ind),
      root: IND_ROOTS.get(ind),
      env: indEnv,
    }
    val verdict = evalObsIndicatorFolds(spec.expr, spec.root, spec.env)
    all {
      indicatorsToLoad' = indicatorsToLoad.exclude(Set(ind)),
      verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
      poolsToRegister' = poolsToRegister,
      segReadReqs' = segReadReqs,
      programsToLoad' = programsToLoad,
      toSubscribe' = toSubscribe, subProgram' = subProgram,
      hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hpcEngine(Hpc::loadIndicator({ ind: ind, spec: spec, result: verdict }))),
    }
  }

  // REQ-1
  // REQ-3
  // REQ-5
  // 五折静态校验装载盯盘程序：合法 DAG 推导精确槽位流集合与效应标签集，墙钟与跨宇宙回边程序被静态拒载。
  action hubLoadProgram(p: ProgRt::ProgramId): bool = all {
    p.in(programsToLoad),
    not(p.in(progRt.effectsOf.keys())),
    "s_mkt".in(verifiedSchemas.keys()),
    "s_sig".in(verifiedSchemas.keys()),
    "s_mkt".in(hpc.layoutOf.keys()),
    val env: Comb::CompileEnv = {
      slotSchemas: Map(
        0 -> verifiedSchemas.get("s_mkt"),
        1 -> verifiedSchemas.get("s_sig")
      ),
      poolMaxRows: Map(0 -> SPEC_GOOD.maxWindowRows),
    }
    val spec: ProgRt::ProgramSpec = {
      bindings: Map(0 -> "s_mkt", 1 -> "s_sig"),
      expr: PROG_EXPRS.get(p),
      root: PROG_ROOTS.get(p),
      env: env,
    }
    val verdict = evalFiveFolds(spec.expr, spec.root, spec.env)
    all {
      programsToLoad' = programsToLoad.exclude(Set(p)),
      verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
      poolsToRegister' = poolsToRegister,
      segReadReqs' = segReadReqs,
      indicatorsToLoad' = indicatorsToLoad,
      toSubscribe' = toSubscribe, subProgram' = subProgram,
      hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::loadProgram({ p: p, spec: spec, result: verdict }))),
    }
  }

  // ---------- 中枢订阅授权、分发与缺口恢复 ----------
  // REQ-5
  // 注册效应处理器：在效应请求路由中登记可处理的 EffectTag（WriteIntent 处理器在出现待重投未处理请求后按需上线）。
  action hubRegisterKind(ek: Comb::EffectTag): bool = all {
    ek.in(EFFECT_TAGS),
    not(ek.in(effGw.registered)),
    (ek == EK_WRITE_INTENT) implies unhandledRetry.exists(v => v.ek == EK_WRITE_INTENT),
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_effectGateway(EffGw::registerKind({ ek: ek }))),
  }

  // REQ-1
  // REQ-3
  // 授权程序流订阅：依据 Fold 1 推导的 streamsOf 核验盯盘程序具备目标流订阅权限，放行进入待建订阅线。
  action hubAuthorizeSub(sub: SubDisp::SubId, p: ProgRt::ProgramId, sk: Reg::StreamKey): bool = all {
    sub.in(SUBS),
    sk.in(OBS_STREAMS),
    not(sub.in(subDisp.subStream.keys())),
    not(toSubscribe.exists(a => a.sub == sub or (a.prog == p and a.sk == sk))),
    not(subDisp.subStream.keys().exists(s2 => subProgram.get(s2) == p and subDisp.subStream.get(s2) == sk)),
    p.in(progRt.streamsOf.keys()),
    not(p.in(progRt.halted)),
    sk.in(progRt.streamsOf.get(p)),
    toSubscribe' = toSubscribe.union(Set({ sub: sub, prog: p, sk: sk })),
    verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
    poolsToRegister' = poolsToRegister,
    segReadReqs' = segReadReqs,
    indicatorsToLoad' = indicatorsToLoad,
    programsToLoad' = programsToLoad,
    subProgram' = subProgram,
    hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::authorizeSubscription({ p: p, sk: sk }))),
  }

  // REQ-3
  // REQ-4
  // 建立持久流订阅：消费已授权订阅凭据，在事件订阅调度器中登记流订阅。
  action hubSubscribe(a: SubAuth): bool = all {
    a.in(toSubscribe),
    not(a.sub.in(subDisp.subStream.keys())),
    not(a.prog.in(progRt.halted)),
    toSubscribe' = toSubscribe.exclude(Set(a)),
    subProgram' = subProgram.put(a.sub, a.prog),
    verifiedSchemas' = verifiedSchemas, schemaNilProbed' = schemaNilProbed,
    poolsToRegister' = poolsToRegister,
    segReadReqs' = segReadReqs,
    indicatorsToLoad' = indicatorsToLoad,
    programsToLoad' = programsToLoad,
    hostWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_subscriptionDispatcher(SubDisp::subscribe({ sub: a.sub, sk: a.sk }))),
  }

  // REQ-3
  // REQ-4
  // 按游标分发观察或缺口信号：位点未裁剪时推进游标并投递宿主（正向净有效观察或已投递位点的负向撤回），已裁剪则置入 blockedByGap。
  action hubDispatchObs(sub: SubDisp::SubId, pos: Obs::PosId): bool = all {
    sub.in(subDisp.subStream.keys()),
    not(sub.in(subDisp.blockedByGap)),
    val p = subProgram.get(sub)
    val sk = subDisp.subStream.get(sub)
    all {
      not(p.in(progRt.halted)),
      sub.in(subDisp.cursor.keys()) implies (
        p.in(progRt.checkpoints.keys()) and
        OBS_CP.get(subDisp.cursor.get(sub)).in(progRt.checkpoints.get(p))
      ),
      pos.in(obs.liveEpochPos.union(obs.compacted)),
      obs.streamOf.get(pos) == sk,
      not((sub, pos).in(subHandled)),
      val sign = obs.signOf.get(pos)
      val behind = pos.in(obs.compacted)
      val deliverable =
        if (behind) true
        else if (sign == Delta::DeltaSign_Plus)
          not(obs.supersedes.keys().exists(m => obs.supersedes.get(m) == pos))
        else
          (sub, obs.supersedes.get(pos)).in(subHandled)
      all {
        deliverable,
        val sig = if (behind) SubDisp::GapSignal_DeliveryGap else SubDisp::GapSignal_Delivered
        all {
          subHandled' = if (behind) subHandled else subHandled.union(Set((sub, pos))),
          obsSentEpoch' = if (behind) obsSentEpoch else obsSentEpoch.put(sub, hostEpoch),
          respSentEpoch' = respSentEpoch,
          obsToHost' =
            if (behind) obsToHost
            else obsToHost.union(Set({ sub: sub, prog: p, sk: sk, pos: pos, sign: sign })),
          hostEpoch' = hostEpoch, respToHost' = respToHost,
          hpcAndLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
          commit(uta_hub_subscriptionDispatcher(SubDisp::deliverOrGap({
            sub: sub, pos: pos, behindRetention: behind, result: sig,
          }))),
        }
      }
    }
  }

  // REQ-3
  // 确认缺口并恢复消费：显式在当前净有效正向观察位点确认 DeliveryGap，解除订阅阻断并向宿主投递恢复位置。
  action hubAckGap(sub: SubDisp::SubId, resumePos: Obs::PosId): bool = all {
    sub.in(subDisp.blockedByGap),
    val p = subProgram.get(sub)
    val sk = subDisp.subStream.get(sub)
    all {
      not(p.in(progRt.halted)),
      resumePos.in(obs.liveEpochPos),
      not(resumePos.in(obs.compacted)),
      obs.streamOf.get(resumePos) == sk,
      obs.signOf.get(resumePos) == Delta::DeltaSign_Plus,
      not(obs.supersedes.keys().exists(m => obs.supersedes.get(m) == resumePos)),
      not((sub, resumePos).in(subHandled)),
      val skipped = obs.compacted.filter(q => obs.streamOf.get(q) == sk).map(q => (sub, q))
      all {
        subHandled' = subHandled.union(skipped).union(Set((sub, resumePos))),
        obsSentEpoch' = obsSentEpoch.put(sub, hostEpoch),
        respSentEpoch' = respSentEpoch,
        obsToHost' = obsToHost.union(Set({
          sub: sub, prog: p, sk: sk, pos: resumePos, sign: Delta::DeltaSign_Plus,
        })),
        hostEpoch' = hostEpoch, respToHost' = respToHost,
        hpcAndLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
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
      p.in(progRt.checkpoints.keys()),
      not(OBS_CP.get(curPos).in(progRt.checkpoints.get(p))),
      obsSentEpoch' = obsSentEpoch.put(sub, hostEpoch),
      subHandled' = subHandled, respSentEpoch' = respSentEpoch,
      obsToHost' = obsToHost.union(Set({
        sub: sub, prog: p, sk: sk, pos: curPos, sign: obs.signOf.get(curPos),
      })),
      hostEpoch' = hostEpoch, respToHost' = respToHost,
      hpcAndLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
      commit(NoCall),
    }
  }

  // ---------- 隔离程序宿主组合子无时钟求值 ----------
  // REQ-1
  // REQ-3
  // REQ-5
  // 宿主消费观察事件：正向观察按组合子 DAG 确定性产出 ExpireTimer 或 WriteIntent 请求，负差分 <Minus> 仅更新观察检查点而不逆转或伪造效应。
  action hostConsumeObs(d: ObsDelivery): bool = all {
    d.in(obsToHost),
    val cp = OBS_CP.get(d.pos)
    val effOpt: Opt[PendingEff] =
      if (d.sign == Delta::DeltaSign_Minus)
        Nil
      else if (d.sk == "s_mkt")
        Some({ req: TIMER_REQ.get(d.pos), ek: EK_EXPIRE })
      else
        Some({ req: SIG_WRITE_REQ.get(d.pos), ek: EK_WRITE_INTENT })
    val outMsg: HostOutput = {
      prog: d.prog,
      cp: cp,
      eff: effOpt,
      sub: Some(d.sub),
      triggerReq: Nil,
      originPos: d.pos,
      epoch: hostEpoch,
    }
    all {
      obsToHost' = obsToHost.exclude(Set(d)),
      respToHost' = respToHost,
      hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub.union(Set(outMsg)),
      toGateway' = toGateway, unhandledRetry' = unhandledRetry,
      toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
      hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
      commit(NoCall),
    }
  }

  // REQ-1
  // REQ-5
  // 宿主消费已完成效应响应：ChainOnDoneNode 顺接消费回执，ExpireTimer 到期触发 ReturnToAgent，AI 完成后触发 WriteIntent，被拒则仅推进检查点。
  action hostConsumeResponse(r: RespDelivery): bool = all {
    r.in(respToHost),
    val cp = if (r.ek == EK_EXPIRE) TIMER_DONE_CP.get(r.req) else AI_DONE_CP.get(r.req)
    val effOpt: Opt[PendingEff] =
      if (r.ek == EK_EXPIRE)
        Some({ req: AI_REQ_AFTER_TIMER.get(r.req), ek: EK_RETURN_TO_AGENT })
      else if (r.out == EffGw::ReqOutcome_Completed)
        Some({ req: WRITE_REQ_AFTER_AI.get(r.req), ek: EK_WRITE_INTENT })
      else
        Nil
    val outMsg: HostOutput = {
      prog: r.prog,
      cp: cp,
      eff: effOpt,
      sub: Nil,
      triggerReq: Some(r.req),
      originPos: r.originPos,
      epoch: hostEpoch,
    }
    all {
      respToHost' = respToHost.exclude(Set(r)),
      obsToHost' = obsToHost,
      hostEpoch' = hostEpoch,
      inflightToHub' = inflightToHub.union(Set(outMsg)),
      toGateway' = toGateway, unhandledRetry' = unhandledRetry,
      toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
      hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
      commit(NoCall),
    }
  }

  // ---------- 中枢效应授权、幂等入网与检查点收束 ----------
  // REQ-1
  // REQ-5
  // 校验程序效应权限：对宿主提交的效应请求调用 emitEffect 核验程序未停机且效应标签属于五折推导的 effectsOf。
  action hubVerifyEmit(m: HostOutput): bool = all {
    m.in(inflightToHub),
    not(m.prog.in(progRt.halted)),
    m.eff != Nil,
    val e = match m.eff {
      | Some(x) => x
      | Nil => { req: "", ek: EK_EXPIRE }
    }
    all {
      m.prog.in(progRt.effectsOf.keys()),
      e.ek.in(progRt.effectsOf.get(m.prog)),
      inflightToHub' = inflightToHub.exclude(Set(m)),
      toGateway' = toGateway.union(Set({
        prog: m.prog,
        cp: m.cp,
        req: e.req,
        ek: e.ek,
        sub: m.sub,
        triggerReq: m.triggerReq,
        originPos: m.originPos,
      })),
      unhandledRetry' = unhandledRetry, toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
      hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
      commit(uta_hub_programRuntime(ProgRt::emitEffect({ p: m.prog, ek: e.ek }))),
    }
  }

  // REQ-1
  // REQ-5
  // 提交效应请求至网关：新请求进入对应异步队列并推进检查点，崩溃重投命中 Duplicate 幂等去重，未注册标签以 Unhandled 退回待重投线。
  action hubSubmitEffect(v: VerifiedEmit): bool = all {
    v.in(toGateway),
    not(v.prog.in(progRt.halted)),
    val verdict =
      if (v.req.in(effGw.reqs)) EffGw::SubmitVerdict_Duplicate
      else if (not(v.ek.in(effGw.registered))) EffGw::SubmitVerdict_Unhandled
      else EffGw::SubmitVerdict_Accepted
    val accepted = (verdict == EffGw::SubmitVerdict_Accepted)
    val alreadyCommitted =
      v.prog.in(progRt.checkpoints.keys()) and v.cp.in(progRt.checkpoints.get(v.prog))
    val shouldStageCp = (verdict != EffGw::SubmitVerdict_Unhandled) and not(alreadyCommitted)
    all {
      toGateway' = toGateway.exclude(Set(v)),
      unhandledRetry' =
        if (verdict == EffGw::SubmitVerdict_Unhandled) unhandledRetry.union(Set(v))
        else unhandledRetry,
      toCheckpoint' =
        if (shouldStageCp) toCheckpoint.union(Set({ prog: v.prog, cp: v.cp })) else toCheckpoint,
      reqBinding' =
        if (accepted)
          reqBinding.put(v.req, { prog: v.prog, cp: v.cp, ek: v.ek, originPos: v.originPos })
        else
          reqBinding,
      timerQueue' = if (accepted and v.ek == EK_EXPIRE) timerQueue.union(Set(v.req)) else timerQueue,
      aiQueue' = if (accepted and v.ek == EK_RETURN_TO_AGENT) aiQueue.union(Set(v.req)) else aiQueue,
      tradeQueue' = if (accepted and v.ek == EK_WRITE_INTENT) tradeQueue.union(Set(v.req)) else tradeQueue,
      inflightToHub' = inflightToHub,
      hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
      commit(uta_hub_effectGateway(EffGw::submitRequest({ req: v.req, ek: v.ek, result: verdict }))),
    }
  }

  // REQ-1
  // REQ-5
  // 处理器上线后重投未处理效应请求：待对应 EffectTag 在网关完成注册后重投退回请求，获 Accepted 入网或与崩溃重投幂等汇合。
  action hubRetryUnhandled(v: VerifiedEmit): bool = all {
    v.in(unhandledRetry),
    not(v.prog.in(progRt.halted)),
    v.ek.in(effGw.registered),
    val verdict =
      if (v.req.in(effGw.reqs)) EffGw::SubmitVerdict_Duplicate
      else EffGw::SubmitVerdict_Accepted
    val accepted = (verdict == EffGw::SubmitVerdict_Accepted)
    val alreadyCommitted =
      v.prog.in(progRt.checkpoints.keys()) and v.cp.in(progRt.checkpoints.get(v.prog))
    all {
      unhandledRetry' = unhandledRetry.exclude(Set(v)),
      toCheckpoint' =
        if (not(alreadyCommitted)) toCheckpoint.union(Set({ prog: v.prog, cp: v.cp }))
        else toCheckpoint,
      reqBinding' =
        if (accepted)
          reqBinding.put(v.req, { prog: v.prog, cp: v.cp, ek: v.ek, originPos: v.originPos })
        else
          reqBinding,
      timerQueue' = if (accepted and v.ek == EK_EXPIRE) timerQueue.union(Set(v.req)) else timerQueue,
      aiQueue' = if (accepted and v.ek == EK_RETURN_TO_AGENT) aiQueue.union(Set(v.req)) else aiQueue,
      tradeQueue' = if (accepted and v.ek == EK_WRITE_INTENT) tradeQueue.union(Set(v.req)) else tradeQueue,
      inflightToHub' = inflightToHub, toGateway' = toGateway,
      hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
      commit(uta_hub_effectGateway(EffGw::submitRequest({ req: v.req, ek: v.ek, result: verdict }))),
    }
  }

  // REQ-1
  // REQ-5
  // 提交程序检查点：网关完成受理或幂等去重后，将尚未提交的检查点持久写入 progRt.checkpoints。
  action hubCommitCheckpoint(c: StagedCheckpoint): bool = all {
    c.in(toCheckpoint),
    c.prog.in(progRt.effectsOf.keys()),
    c.prog.in(progRt.checkpoints.keys()),
    not(c.prog.in(progRt.halted)),
    not(c.cp.in(progRt.checkpoints.get(c.prog))),
    toCheckpoint' = toCheckpoint.exclude(Set(c)),
    inflightToHub' = inflightToHub, toGateway' = toGateway,
    unhandledRetry' = unhandledRetry, reqBinding' = reqBinding,
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: c.prog, nextCp: c.cp }))),
  }

  // 提交无效应检查点：负差分观察更新或异步回调被拒不产生后续效应时，将尚未提交的检查点持久写入 progRt.checkpoints。
  action hubCommitSilent(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.eff == Nil,
    m.prog.in(progRt.effectsOf.keys()),
    m.prog.in(progRt.checkpoints.keys()),
    not(m.prog.in(progRt.halted)),
    not(m.cp.in(progRt.checkpoints.get(m.prog))),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    toGateway' = toGateway, unhandledRetry' = unhandledRetry,
    toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::advanceCheckpoint({ p: m.prog, nextCp: m.cp }))),
  }

  // 丢弃已停机或已落点重投的过时宿主产出：程序已停机或无效应检查点已持久提交时，中枢边界直接丢弃迟到在途产出。
  action hubDropHaltedOutput(m: HostOutput): bool = all {
    m.in(inflightToHub),
    m.prog.in(progRt.halted) or (
      m.eff == Nil and
      m.prog.in(progRt.checkpoints.keys()) and
      m.cp.in(progRt.checkpoints.get(m.prog))
    ),
    inflightToHub' = inflightToHub.exclude(Set(m)),
    toGateway' = toGateway, unhandledRetry' = unhandledRetry,
    toCheckpoint' = toCheckpoint, reqBinding' = reqBinding,
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, effectQueuesUnchanged,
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
      b.prog.in(progRt.checkpoints.keys()),
      b.cp.in(progRt.checkpoints.get(b.prog)),
      val nextCp = if (b.ek == EK_EXPIRE) TIMER_DONE_CP.get(req) else AI_DONE_CP.get(req)
      all {
        not(nextCp.in(progRt.checkpoints.get(b.prog))),
        not(req.in(respSentEpoch.keys())) or respSentEpoch.get(req) < hostEpoch,
        respSentEpoch' = respSentEpoch.put(req, hostEpoch),
        subHandled' = subHandled, obsSentEpoch' = obsSentEpoch,
        respToHost' = respToHost.union(Set({
          prog: b.prog,
          req: req,
          ek: b.ek,
          out: effGw.responses.get(req),
          originPos: b.originPos,
        })),
        hostEpoch' = hostEpoch, obsToHost' = obsToHost,
        hpcAndLoadWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
        commit(NoCall),
      }
    }
  }

  // 完成写意图效应回执：中枢为已登记的 WriteIntent 请求写回执行结局。
  action hubCompleteWriteIntent(req: EffGw::ReqId, out: EffGw::ReqOutcome): bool = all {
    req.in(tradeQueue),
    req.in(effGw.reqs),
    not(req.in(effGw.responses.keys())),
    tradeQueue' = tradeQueue.exclude(Set(req)),
    timerQueue' = timerQueue, aiQueue' = aiQueue,
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // REQ-1
  // 停机已装载程序：在非事务提交间隙将已装载程序置为 halted，阻断后续一切订阅、检查点推进与效应发出。
  action hubHaltProgram(p: ProgRt::ProgramId): bool = all {
    p.in(progRt.effectsOf.keys()),
    not(p.in(progRt.halted)),
    not(toSubscribe.exists(a => a.prog == p)),
    not(toGateway.exists(v => v.prog == p)),
    not(unhandledRetry.exists(v => v.prog == p)),
    not(toCheckpoint.exists(c => c.prog == p)),
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged,
    hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(uta_hub_programRuntime(ProgRt::haltProgram({ p: p }))),
  }

  // ---------- 异步时点注入（定时器与 AI 回调） ----------
  // REQ-1
  // REQ-5
  // 任意时点注入定时到期：不依赖宿主机物理墙钟，对已登记的 ExpireTimer 请求在任意时点非确定性注入到期完成响应。
  action clockInjectExpire(req: EffGw::ReqId): bool = all {
    req.in(timerQueue),
    req.in(effGw.reqs),
    not(req.in(effGw.responses.keys())),
    timerQueue' = timerQueue.exclude(Set(req)),
    aiQueue' = aiQueue, tradeQueue' = tradeQueue,
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged,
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
    hostWiresUnchanged, hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged,
    commit(uta_hub_effectGateway(EffGw::completeRequest({ req: req, out: out }))),
  }

  // ---------- 宿主崩溃环境 ----------
  // 程序宿主崩溃重启：递增 hostEpoch 并清空宿主进程内瞬态输入线，保留全部契约盒子与已发出在途线。
  action crashHost = all {
    hostEpoch' = hostEpoch + 1,
    obsToHost' = Set(),
    respToHost' = Set(),
    hpcAndLoadWiresUnchanged, hubDispatchWiresUnchanged, hubCommitWiresUnchanged, effectQueuesUnchanged,
    commit(NoCall),
  }

  // ---------- 参与者：每一步由谁执行；程序宿主会崩溃重启 ----------
  // 上游观察源
  pure val participant_upstream = Set(
    "upstreamPublishSchema", "upstreamOpenEpoch", "upstreamAppendPlus",
    "upstreamAppendMinus", "upstreamCompactObs"
  )
  // 中枢引擎
  pure val participant_hub = Set(
    "hubQuerySchema", "hubRegisterPool", "hubPublishSegment", "hubLoadIndicator",
    "hubRegisterKind", "hubLoadProgram", "hubAuthorizeSub", "hubSubscribe",
    "hubDispatchObs", "hubAckGap", "hubRedeliverObs", "hubVerifyEmit",
    "hubSubmitEffect", "hubRetryUnhandled", "hubCommitCheckpoint", "hubCommitSilent",
    "hubDropHaltedOutput", "hubDeliverResponse", "hubCompleteWriteIntent", "hubHaltProgram"
  )
  // 列式段扇出读取方
  pure val participant_segmentReader = Set("hpcBorrowSegment")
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
    val unpubSchemas = SCHEMA_STREAMS.exclude(reg.readSchemas.keys())
    val unqueriedSchemas = SCHEMA_STREAMS.exclude(verifiedSchemas.keys())
    val readyPools = poolsToRegister.intersect(verifiedSchemas.keys())
    val freePlusPos = PLUS_POS_IDS.exclude(obs.streamOf.keys())
    val netPlusPos = obs.liveEpochPos.exclude(obs.compacted).filter(p =>
      p.in(PLUS_POS_IDS) and
      obs.signOf.get(p) == Delta::DeltaSign_Plus and
      not(obs.supersedes.keys().exists(m => obs.supersedes.get(m) == p))
    )
    val livePlusPos = obs.liveEpochPos.exclude(obs.compacted).filter(p => p.in(PLUS_POS_IDS))
    val knownObsPos = obs.liveEpochPos.union(obs.compacted)
    val unregKinds = EFFECT_TAGS.exclude(effGw.registered).filter(ek =>
      ek != EK_WRITE_INTENT or unhandledRetry.exists(v => v.ek == EK_WRITE_INTENT)
    )
    val retryableEmits = unhandledRetry.filter(v => v.ek.in(effGw.registered))
    val completedReqs = effGw.responses.keys()
    val loadedProgs = progRt.streamsOf.keys()
    val authTriples = SUBS.exclude(subDisp.subStream.keys()).map(s =>
      loadedProgs.exclude(progRt.halted).map(p =>
        progRt.streamsOf.get(p).filter(sk =>
          not(toSubscribe.exists(a => a.sub == s or (a.prog == p and a.sk == sk))) and
          not(subDisp.subStream.keys().exists(s2 => subProgram.get(s2) == p and subDisp.subStream.get(s2) == sk))
        ).map(sk => (s, p, sk))
      ).flatten()
    ).flatten()
    val dispatchPairs = subDisp.subStream.keys().exclude(subDisp.blockedByGap).map(s =>
      knownObsPos.filter(pos =>
        obs.streamOf.get(pos) == subDisp.subStream.get(s) and
        not(subHandled.contains((s, pos)))
      ).map(pos => (s, pos))
    ).flatten()
    val ackPairs = subDisp.blockedByGap.map(s =>
      netPlusPos.filter(pos =>
        obs.streamOf.get(pos) == subDisp.subStream.get(s) and
        not(subHandled.contains((s, pos)))
      ).map(pos => (s, pos))
    ).flatten()
    val redeliverSubs = subDisp.cursor.keys().exclude(subDisp.blockedByGap).filter(s =>
      s.in(obsSentEpoch.keys()) and obsSentEpoch.get(s) < hostEpoch
    )

    nondet skSchema = (if (unpubSchemas != Set()) unpubSchemas else Set("s_mkt")).oneOf()
    nondet skQuery = (if (unqueriedSchemas != Set()) unqueriedSchemas else Set("s_mkt")).oneOf()
    nondet skPool = (if (readyPools != Set()) readyPools else Set("s_mkt")).oneOf()
    nondet skObs = OBS_STREAMS.oneOf()
    nondet posNew = (if (freePlusPos != Set()) freePlusPos else Set("")).oneOf()
    nondet posNet = (if (netPlusPos != Set()) netPlusPos else Set("")).oneOf()
    nondet posLive = (if (livePlusPos != Set()) livePlusPos else Set("")).oneOf()
    nondet authTriple = (if (authTriples != Set()) authTriples else Set(("", "", ""))).oneOf()
    nondet dispPair = (if (dispatchPairs != Set()) dispatchPairs else Set(("", ""))).oneOf()
    nondet ackPair = (if (ackPairs != Set()) ackPairs else Set(("", ""))).oneOf()
    nondet redelSub = (if (redeliverSubs != Set()) redeliverSubs else Set("")).oneOf()
    nondet indLoad = (if (indicatorsToLoad != Set()) indicatorsToLoad else Set("")).oneOf()
    nondet pLoad = (if (programsToLoad != Set()) programsToLoad else Set("")).oneOf()
    nondet pLoaded = (if (loadedProgs != Set()) loadedProgs else Set("prog_main")).oneOf()
    nondet subAuthMsg = (if (toSubscribe != Set()) toSubscribe else Set(DUMMY_SUB_AUTH)).oneOf()
    nondet segReqMsg = (if (segReadReqs != Set()) segReadReqs else Set(DUMMY_SEG_REQ)).oneOf()
    nondet ekReg = (if (unregKinds != Set()) unregKinds else Set(EK_EXPIRE)).oneOf()
    nondet obsMsg = (if (obsToHost != Set()) obsToHost else Set(DUMMY_OBS)).oneOf()
    nondet respMsg = (if (respToHost != Set()) respToHost else Set(DUMMY_RESP)).oneOf()
    nondet outMsg = (if (inflightToHub != Set()) inflightToHub else Set(DUMMY_OUT)).oneOf()
    nondet emitMsg = (if (toGateway != Set()) toGateway else Set(DUMMY_EMIT)).oneOf()
    nondet retryMsg = (if (retryableEmits != Set()) retryableEmits else Set(DUMMY_EMIT)).oneOf()
    nondet cpMsg = (if (toCheckpoint != Set()) toCheckpoint else Set(DUMMY_CP)).oneOf()
    nondet doneReq = (if (completedReqs != Set()) completedReqs else Set("")).oneOf()
    nondet timerReq = (if (timerQueue != Set()) timerQueue else Set("")).oneOf()
    nondet aiReq = (if (aiQueue != Set()) aiQueue else Set("")).oneOf()
    nondet tradeReq = (if (tradeQueue != Set()) tradeQueue else Set("")).oneOf()
    nondet reqOut = REQ_OUTCOMES.oneOf()
    nondet roll = 1.to(12).oneOf()

    any {
      upstreamPublishSchema(skSchema),
      upstreamOpenEpoch(skObs),
      upstreamAppendPlus(skObs, posNew),
      all { roll <= 3, upstreamAppendMinus(posNet) },
      all { roll <= 3, upstreamCompactObs(posLive) },
      all { skQuery.in(reg.readSchemas.keys()) or roll == 1, hubQuerySchema(skQuery) },
      hubRegisterPool(skPool),
      hubPublishSegment,
      hpcBorrowSegment(segReqMsg),
      hubLoadIndicator(indLoad),
      all { roll == 1 or unhandledRetry.exists(v => v.ek == ekReg), hubRegisterKind(ekReg) },
      hubLoadProgram(pLoad),
      hubAuthorizeSub(authTriple._1, authTriple._2, authTriple._3),
      hubSubscribe(subAuthMsg),
      hubDispatchObs(dispPair._1, dispPair._2),
      hubAckGap(ackPair._1, ackPair._2),
      hubRedeliverObs(redelSub),
      hostConsumeObs(obsMsg),
      hostConsumeResponse(respMsg),
      hubVerifyEmit(outMsg),
      hubSubmitEffect(emitMsg),
      hubRetryUnhandled(retryMsg),
      hubCommitCheckpoint(cpMsg),
      hubCommitSilent(outMsg),
      hubDropHaltedOutput(outMsg),
      hubDeliverResponse(doneReq),
      hubCompleteWriteIntent(tradeReq, reqOut),
      clockInjectExpire(timerReq),
      aiInjectReply(aiReq, reqOut),
      all {
        roll == 12,
        progRt.checkpoints.keys().exists(p => progRt.checkpoints.get(p) != Set()),
        hubHaltProgram(pLoaded),
      },
      all { roll <= 2, hostEpoch < 2, crashHost },
    }
  }

  // ---------- 性质：写在对外可观察的线上 ----------
  // REQ-1
  // REQ-5
  // 入网效应源自五折推导且停机无残留：凡进入 effGw.reqs 的请求，其归属程序必通过五个 Fold 装载、效应标签必在 progRt.effectsOf 与 effGw.registered 中，静态拒载的程序与指标绝不混入运行态，且停机后无残留待入网请求。
  val validRegisteredEffects =
    effGw.reqs.forall(r =>
      r.in(reqBinding.keys()) and
      reqBinding.get(r).prog.in(progRt.effectsOf.keys()) and
      reqBinding.get(r).ek.in(progRt.effectsOf.get(reqBinding.get(r).prog)) and
      reqBinding.get(r).ek.in(effGw.registered) and
      (reqBinding.get(r).prog.in(progRt.halted) implies (
        reqBinding.get(r).prog.in(progRt.checkpoints.keys()) and
        reqBinding.get(r).cp.in(progRt.checkpoints.get(reqBinding.get(r).prog))
      ))
    ) and
    not("prog_clock".in(progRt.effectsOf.keys())) and
    not("prog_bad_univ".in(progRt.effectsOf.keys())) and
    not("prog_clock".in(progRt.streamsOf.keys())) and
    not("prog_bad_univ".in(progRt.streamsOf.keys())) and
    not("ind_bad_eff".in(hpc.indicators)) and
    progRt.halted.forall(p =>
      not(toSubscribe.exists(a => a.prog == p)) and
      not(toGateway.exists(v => v.prog == p)) and
      not(unhandledRetry.exists(v => v.prog == p)) and
      not(toCheckpoint.exists(c => c.prog == p))
    )

  // REQ-1
  // REQ-3
  // REQ-4
  // 订阅流绑定受五折槽位授权约束：任何已登记在事件订阅调度器或待建订阅线上的流绑定，都属于对应已装载程序由 foldRequiredSlots 推导出的 progRt.streamsOf。
  val authorizedStreamsMatchFoldSlots =
    subDisp.subStream.keys().forall(sub =>
      sub.in(subProgram.keys()) and
      subProgram.get(sub).in(progRt.streamsOf.keys()) and
      subDisp.subStream.get(sub).in(progRt.streamsOf.get(subProgram.get(sub)))
    ) and
    toSubscribe.forall(a =>
      a.prog.in(progRt.streamsOf.keys()) and
      a.sk.in(progRt.streamsOf.get(a.prog))
    )

  // REQ-1
  // 负差分撤回不逆转且不伪造入网效应：已接纳的效应记录在源头观察被 <Minus> 撤回后仍完整保留于 effGw.reqs，且一切待入网与已入网效应均源自 <Plus> 正向观察。
  val minusDeltaNeverReversesEffects =
    reqBinding.keys() == effGw.reqs and
    effGw.reqs.forall(r =>
      reqBinding.get(r).originPos.in(obs.signOf.keys()) and
      obs.signOf.get(reqBinding.get(r).originPos) == Delta::DeltaSign_Plus
    ) and
    toGateway.union(unhandledRetry).forall(v =>
      v.originPos.in(obs.signOf.keys()) and
      obs.signOf.get(v.originPos) == Delta::DeltaSign_Plus
    )

  // REQ-1
  // REQ-3
  // 列式段池准入与上游列模式跨盒一致：含非扁平 HeapRef 列的流绝不进入零拷贝段池，任何入池流均已在上游发布列模式且具备合法结构化布局指纹与环槽容量，依赖池化窗口的指标与程序装载前目标段池必已就绪。
  val hpcPoolLayoutAndRetentionSound =
    not("s_heap".in(hpc.layoutOf.keys())) and
    hpc.layoutOf.keys().forall(sk =>
      sk.in(reg.readSchemas.keys()) and
      hpc.layoutOf.get(sk) == GOOD_LAYOUT_FP and
      hpc.ringSlotsOf.get(sk) >= 2
    ) and
    ((hpc.indicators != Set() or "prog_main".in(progRt.effectsOf.keys())) implies
      "s_mkt".in(hpc.layoutOf.keys()))

  // REQ-3
  // 未确认缺口严格阻断宿主新观察推进：当订阅处于 blockedByGap 时，宿主输入线与未提交推进线中不存在越过该缺口的新观察推进。
  val noAdvanceAcrossDeliveryGap =
    subDisp.blockedByGap.forall(sub =>
      not(obsToHost.exists(d => d.sub == sub)) and
      not(inflightToHub.exists(m =>
        m.sub == Some(sub) and
        not(m.prog.in(progRt.checkpoints.keys()) and m.cp.in(progRt.checkpoints.get(m.prog)))
      )) and
      not(toGateway.union(unhandledRetry).exists(v =>
        v.sub == Some(sub) and
        not(v.prog.in(progRt.checkpoints.keys()) and v.cp.in(progRt.checkpoints.get(v.prog)))
      ))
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
    authorizedStreamsMatchFoldSlots and
    minusDeltaNeverReversesEffects and
    hpcPoolLayoutAndRetentionSound and
    noAdvanceAcrossDeliveryGap and
    deterministicCheckpointAndSingleResponse

  // ---------- 覆盖目标：证明模型确实走到了全部关键交错 ----------
  // REQ-1
  // REQ-3
  // REQ-5
  // 五折门禁装载合法程序并拒斥非法图：全部候选程序与指标完成静态折叠门禁后，合法双槽位程序与纯观察指标装载成功，含墙钟程序、跨宇宙回边程序与带效应指标绝不进入运行态。
  val witnessFiveFoldsRejectUnsafeAndLoadValid =
    programsToLoad == Set() and
    indicatorsToLoad == Set() and
    "prog_main".in(progRt.effectsOf.keys()) and
    progRt.streamsOf.get("prog_main") == Set("s_mkt", "s_sig") and
    progRt.effectsOf.get("prog_main") == EFFECT_TAGS and
    "ind_ema".in(hpc.indicators) and
    not("prog_clock".in(progRt.effectsOf.keys())) and
    not("prog_bad_univ".in(progRt.effectsOf.keys())) and
    not("prog_clock".in(progRt.streamsOf.keys())) and
    not("prog_bad_univ".in(progRt.streamsOf.keys())) and
    not("ind_bad_eff".in(hpc.indicators))
  pure val maxSteps_witnessFiveFoldsRejectUnsafeAndLoadValid = 45

  // REQ-1
  // REQ-3
  // 列式段池扇出借用与环窗滑出淘汰：全部候选流完成段池校验后合法列段注册成功且非扁平 HeapRef 流未入池，扇出借用覆盖 Borrowed 与 LayoutMismatch 后，首段慢读取方随环窗推进至第 3 段自然淘汰为 BeyondRetention。
  val witnessPooledFanoutAndRingEviction =
    poolsToRegister == Set() and
    "s_mkt".in(hpc.layoutOf.keys()) and
    hpc.layoutOf.get("s_mkt") == GOOD_LAYOUT_FP and
    not("s_heap".in(hpc.layoutOf.keys())) and
    "s_mkt".in(hpc.headSeg.keys()) and
    hpc.headSeg.get("s_mkt") == 3 and
    segReadReqs == Set() and
    lastCall == uta_hpcEngine(Hpc::borrowSegment({
      sk: "s_mkt",
      expectedLayout: GOOD_LAYOUT_FP,
      segSeq: 1,
      result: Hpc::BorrowVerdict_BeyondRetention,
    }))
  pure val maxSteps_witnessPooledFanoutAndRingEviction = 45

  // REQ-1
  // REQ-3
  // REQ-5
  // 定时到期与 AI 回调全链：观察触发 → 发出 ExpireTimer → 任意时点注入到期完成 → 发出 ReturnToAgent → AI 回复完成。
  val witnessTimerAndReturnToAgentChain = PLUS_POS_IDS.exists(pos =>
    val timerReq = TIMER_REQ.get(pos)
    val aiReq = AI_REQ_AFTER_TIMER.get(timerReq)
    pos.in(obs.streamOf.keys()) and
    timerReq.in(effGw.responses.keys()) and
    effGw.responses.get(timerReq) == EffGw::ReqOutcome_Completed and
    aiReq.in(effGw.responses.keys()) and
    effGw.responses.get(aiReq) == EffGw::ReqOutcome_Completed
  )
  pure val maxSteps_witnessTimerAndReturnToAgentChain = 60

  // REQ-1
  // REQ-5
  // 未注册效应退回并在处理器注册后重投恢复：效应标签未注册时 submitRequest 返回 Unhandled 退回待重投线，待 registerKind 按需上线后重投成功 Accepted 并持久提交检查点。
  val witnessUnhandledEffectRedeliversAfterRegister =
    EK_WRITE_INTENT.in(effGw.registered) and
    unhandledRetry == Set() and
    effGw.reqs.exists(r =>
      r.in(reqBinding.keys()) and
      reqBinding.get(r).ek == EK_WRITE_INTENT and
      reqBinding.get(r).prog.in(progRt.checkpoints.keys()) and
      reqBinding.get(r).cp.in(progRt.checkpoints.get(reqBinding.get(r).prog))
    )
  pure val maxSteps_witnessUnhandledEffectRedeliversAfterRegister = 60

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
  pure val maxSteps_witnessCrashAndIdempotentReplay = 60

  // REQ-3
  // 裁剪缺口阻断并确认恢复：裁剪触发 DeliveryGap 阻断未读观察消费，经 ackGap 确认后恢复投递并成功提交新检查点。
  val witnessDeliveryGapBlocksAndRecovers = SUBS.exists(sub =>
    sub.in(subDisp.cursor.keys()) and
    not(sub.in(subDisp.blockedByGap)) and {
      val p = subProgram.get(sub)
      val sk = subDisp.subStream.get(sub)
      val resumePos = subDisp.cursor.get(sub)
      p.in(progRt.checkpoints.keys()) and
      OBS_CP.get(resumePos).in(progRt.checkpoints.get(p)) and
      obs.compacted.exists(gapPos =>
        obs.streamOf.get(gapPos) == sk and
        subHandled.contains((sub, gapPos)) and
        not(OBS_CP.get(gapPos).in(progRt.checkpoints.get(p)))
      )
    }
  )
  pure val maxSteps_witnessDeliveryGapBlocksAndRecovers = 60

  // REQ-1
  // 负差分撤回不逆转已入网效应：正向观察触发效应入网并提交检查点后，该观察被 appendMinus 追加负差分撤回，已入网效应记录不可逆保留。
  val witnessMinusDeltaDoesNotUndoEffect =
    effGw.reqs.exists(r =>
      r.in(reqBinding.keys()) and {
        val b = reqBinding.get(r)
        b.prog.in(progRt.checkpoints.keys()) and
        b.cp.in(progRt.checkpoints.get(b.prog)) and
        obs.supersedes.keys().exists(m =>
          obs.signOf.get(m) == Delta::DeltaSign_Minus and
          obs.supersedes.get(m) == b.originPos and
          lastCall == uta_observationStore(Obs::appendMinus({ oldPos: b.originPos, minusPos: m }))
        )
      }
    )
  pure val maxSteps_witnessMinusDeltaDoesNotUndoEffect = 60
}
