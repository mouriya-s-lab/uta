// 由 ssot gen 从 contract/*.vdmsl 生成；只读，不要手改。
module Vdm {
  type Opt[a] = | Nil | Some(a)
}
module hpc_segment {
  type ColType = | ColType_F64 | ColType_HeapRef | ColType_I64 | ColType_TsNs | ColType_VarBytes
  type StreamSchema = int -> ColType
  type ColSpec = { colId: int, colType: ColType }
  type LayoutFingerprint = { cols: List[ColSpec], rowsPerSeg: int }
  type SegmentSpec = { cols: List[ColSpec], rowsPerSeg: int, ringSlots: int, maxWindowRows: int }
  type PoolCheck = | PoolCheck_DuplicateColumn | PoolCheck_InsufficientRingWindow | PoolCheck_NonFlatColumn | PoolCheck_PoolEligible | PoolCheck_SchemaMismatch
  type Model_isFlatCol = ColType -> bool
  type Model_checkPoolSpec = (SegmentSpec, StreamSchema) -> PoolCheck
  type Model_deriveLayoutFingerprint = SegmentSpec -> LayoutFingerprint
  type Model_inRingWindow = (int, int, int) -> bool
  pure def isFlatCol(ct: ColType): bool = (ct == ColType_F64) or ((ct == ColType_I64) or (ct == ColType_TsNs))
  pure def checkPoolSpec(spec: SegmentSpec, schema: StreamSchema): PoolCheck = { val colIds = ({ val s1 = spec.cols; 1.to(s1.length()) }).map(i => ((spec.cols)[i - 1]).colId); (if (colIds.size() != (spec.cols).length()) PoolCheck_DuplicateColumn else if ((colIds != schema.keys()) or ({ val s3 = spec.cols; 1.to(s3.length()) }).exists(i_2 => (schema.get(((spec.cols)[i_2 - 1]).colId) != ((spec.cols)[i_2 - 1]).colType))) PoolCheck_SchemaMismatch else if (({ val s2 = spec.cols; 1.to(s2.length()) }).exists(i_1 => not(isFlatCol(((spec.cols)[i_1 - 1]).colType)))) PoolCheck_NonFlatColumn else if ((spec.ringSlots < 2) or ((spec.ringSlots * spec.rowsPerSeg) < spec.maxWindowRows)) PoolCheck_InsufficientRingWindow else PoolCheck_PoolEligible) }
  pure def deriveLayoutFingerprint(spec: SegmentSpec): LayoutFingerprint = { cols: spec.cols, rowsPerSeg: spec.rowsPerSeg }
  pure def inRingWindow(headSeq: int, ringSlots: int, segSeq: int): bool = (segSeq <= headSeq) and (headSeq < (segSeq + ringSlots))
}
module combinator_algebra {
  import hpc_segment as hpc_segment
  type BinMathNode = { left: int, right: int }
  type EffectTag = | EffectTag_ExpireTimer | EffectTag_ReadOnce | EffectTag_ReturnToAgent | EffectTag_WriteIntent
  type ChainOnDoneNode = { prevAction: int, nextTag: EffectTag }
  type CompareNode = { left: int, right: int }
  type FieldReadNode = { inSlot: int, fieldId: int, expectedCol: hpc_segment::ColType }
  type PooledWindowNode = { inSlot: int, fieldId: int, windowRows: int }
  type SeriesReduceNode = { arg: int }
  type WhenEmitNode = { guard: int, basisNode: int, effTag: EffectTag }
  type CombNode = | CombNode_AmbientClock | CombNode_BinMathNode(BinMathNode) | CombNode_ChainOnDoneNode(ChainOnDoneNode) | CombNode_CompareNode(CompareNode) | CombNode_FieldReadNode(FieldReadNode) | CombNode_PooledWindowNode(PooledWindowNode) | CombNode_SeriesReduceNode(SeriesReduceNode) | CombNode_WhenEmitNode(WhenEmitNode)
  type CombExpr = int -> CombNode
  type CompileEnv = { slotSchemas: int -> hpc_segment::StreamSchema, poolMaxRows: int -> int }
  type FoldFailure = | FoldFailure_AmbientClockForbidden | FoldFailure_CrossUniverseViolation | FoldFailure_InvalidDag | FoldFailure_MissingField | FoldFailure_PoolPreconditionFailed | FoldFailure_SortMismatch
  type FoldVerdict = | FoldVerdict_FoldPassed | FoldVerdict_FoldFailure(FoldFailure)
  type ValidCombDag = CombExpr
  type Model_foldRequiredSlots = (ValidCombDag, int) -> Set[int]
  type Model_foldDeclaredEffects = (ValidCombDag, int) -> Set[EffectTag]
  type Model_runFiveFolds = (CombExpr, int, CompileEnv) -> FoldVerdict
  type Model_runObsIndicatorFolds = (CombExpr, int, CompileEnv) -> FoldVerdict
  type SortResult = | SortResult_ActionSort | SortResult_BoolSort | SortResult_NumSort | SortResult_SeriesSort | SortResult_SortInvalid
  type Universe = | Universe_EffUniv | Universe_ObsUniv
  pure def foldRequiredSlots(g: ValidCombDag, id: int): Set[int] = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => { val s = x4.inSlot; Set(s) } | CombNode_PooledWindowNode(x5) => { val s_1 = x5.inSlot; Set(s_1) } | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; tbl1.get(a) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (tbl1.get(l)).union(tbl1.get(r)) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (tbl1.get(l_1)).union(tbl1.get(r_1)) } | CombNode_AmbientClock => Set() | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; (tbl1.get(gd)).union(tbl1.get(bs)) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; tbl1.get(prev) } }) }) else tbl1).get(id)
  pure def foldDeclaredEffects(g: ValidCombDag, id: int): Set[EffectTag] = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => Set() | CombNode_PooledWindowNode(x5) => Set() | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; tbl1.get(a) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (tbl1.get(l)).union(tbl1.get(r)) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (tbl1.get(l_1)).union(tbl1.get(r_1)) } | CombNode_AmbientClock => Set() | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; val tag = x9.effTag; ((tbl1.get(gd)).union(tbl1.get(bs))).union(Set(tag)) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; val nt = x10.nextTag; (tbl1.get(prev)).union(Set(nt)) } }) }) else tbl1).get(id)
  pure def foldClockless(g: ValidCombDag, id: int): bool = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => true | CombNode_PooledWindowNode(x5) => true | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; tbl1.get(a) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (tbl1.get(l) and tbl1.get(r)) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (tbl1.get(l_1) and tbl1.get(r_1)) } | CombNode_AmbientClock => false | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; (tbl1.get(gd) and tbl1.get(bs)) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; tbl1.get(prev) } }) }) else tbl1).get(id)
  pure def foldFieldsOk(g: ValidCombDag, id: int, schemas: int -> hpc_segment::StreamSchema): bool = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => { val s = x4.inSlot; val f = x4.fieldId; val col = x4.expectedCol; ((schemas.keys()).contains(s) and (((schemas.get(s)).keys()).contains(f) and (((schemas.get(s)).get(f) == col) and hpc_segment::isFlatCol(col)))) } | CombNode_PooledWindowNode(x5) => { val s_1 = x5.inSlot; val f_1 = x5.fieldId; ((schemas.keys()).contains(s_1) and (((schemas.get(s_1)).keys()).contains(f_1) and hpc_segment::isFlatCol((schemas.get(s_1)).get(f_1)))) } | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; tbl1.get(a) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (tbl1.get(l) and tbl1.get(r)) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (tbl1.get(l_1) and tbl1.get(r_1)) } | CombNode_AmbientClock => true | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; (tbl1.get(gd) and tbl1.get(bs)) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; tbl1.get(prev) } }) }) else tbl1).get(id)
  pure def foldPoolOk(g: ValidCombDag, id: int, poolMaxRows: int -> int): bool = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => true | CombNode_PooledWindowNode(x5) => { val s = x5.inSlot; val w = x5.windowRows; ((poolMaxRows.keys()).contains(s) and (w <= poolMaxRows.get(s))) } | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; tbl1.get(a) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (tbl1.get(l) and tbl1.get(r)) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (tbl1.get(l_1) and tbl1.get(r_1)) } | CombNode_AmbientClock => true | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; (tbl1.get(gd) and tbl1.get(bs)) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; tbl1.get(prev) } }) }) else tbl1).get(id)
  pure def foldSort(g: ValidCombDag, id: int): SortResult = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => SortResult_NumSort | CombNode_PooledWindowNode(x5) => SortResult_SeriesSort | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; (if (tbl1.get(a) == SortResult_SeriesSort) SortResult_NumSort else SortResult_SortInvalid) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (if ((tbl1.get(l) == SortResult_NumSort) and (tbl1.get(r) == SortResult_NumSort)) SortResult_NumSort else SortResult_SortInvalid) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (if ((tbl1.get(l_1) == SortResult_NumSort) and (tbl1.get(r_1) == SortResult_NumSort)) SortResult_BoolSort else SortResult_SortInvalid) } | CombNode_AmbientClock => SortResult_NumSort | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; (if ((tbl1.get(gd) == SortResult_BoolSort) and (Set(SortResult_NumSort, SortResult_BoolSort, SortResult_SeriesSort)).contains(tbl1.get(bs))) SortResult_ActionSort else SortResult_SortInvalid) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; (if (tbl1.get(prev) == SortResult_ActionSort) SortResult_ActionSort else SortResult_SortInvalid) } }) }) else tbl1).get(id)
  pure def nodeIntrinsicUniverse(n: CombNode): Universe = match n { | CombNode_WhenEmitNode(x1) => Universe_EffUniv | CombNode_ChainOnDoneNode(x2) => Universe_EffUniv | _ => Universe_ObsUniv }
  pure def foldUniverseOk(g: ValidCombDag, id: int): bool = range(0, id + 1).foldl(Map(), (tbl1, j2) => if ((g.keys()).contains(j2)) tbl1.put(j2, { val c3 = g.get(j2); (match c3 { | CombNode_FieldReadNode(x4) => true | CombNode_PooledWindowNode(x5) => true | CombNode_SeriesReduceNode(x6) => { val a = x6.arg; (tbl1.get(a) and (nodeIntrinsicUniverse(g.get(a)) == Universe_ObsUniv)) } | CombNode_BinMathNode(x7) => { val l = x7.left; val r = x7.right; (tbl1.get(l) and (tbl1.get(r) and ((nodeIntrinsicUniverse(g.get(l)) == Universe_ObsUniv) and (nodeIntrinsicUniverse(g.get(r)) == Universe_ObsUniv)))) } | CombNode_CompareNode(x8) => { val l_1 = x8.left; val r_1 = x8.right; (tbl1.get(l_1) and (tbl1.get(r_1) and ((nodeIntrinsicUniverse(g.get(l_1)) == Universe_ObsUniv) and (nodeIntrinsicUniverse(g.get(r_1)) == Universe_ObsUniv)))) } | CombNode_AmbientClock => true | CombNode_WhenEmitNode(x9) => { val gd = x9.guard; val bs = x9.basisNode; (tbl1.get(gd) and (tbl1.get(bs) and ((nodeIntrinsicUniverse(g.get(gd)) == Universe_ObsUniv) and (nodeIntrinsicUniverse(g.get(bs)) == Universe_ObsUniv)))) } | CombNode_ChainOnDoneNode(x10) => { val prev = x10.prevAction; (tbl1.get(prev) and (nodeIntrinsicUniverse(g.get(prev)) == Universe_EffUniv)) } }) }) else tbl1).get(id)
  pure def nodeChildren(n: CombNode): Set[int] = match n { | CombNode_FieldReadNode(x1) => Set() | CombNode_PooledWindowNode(x2) => Set() | CombNode_SeriesReduceNode(x3) => { val a = x3.arg; Set(a) } | CombNode_BinMathNode(x4) => { val l = x4.left; val r = x4.right; Set(l, r) } | CombNode_CompareNode(x5) => { val l_1 = x5.left; val r_1 = x5.right; Set(l_1, r_1) } | CombNode_AmbientClock => Set() | CombNode_WhenEmitNode(x6) => { val gd = x6.guard; val bs = x6.basisNode; Set(gd, bs) } | CombNode_ChainOnDoneNode(x7) => { val prev = x7.prevAction; Set(prev) } }
  pure def isTopoDagFrom(expr: CombExpr, root: int): bool = (expr.keys()).contains(root) and ((expr != Map()) and (expr.keys()).forall(id => (nodeChildren(expr.get(id))).forall(c => ((expr.keys()).contains(c) and (c < id)))))
  pure def runFiveFolds(expr: CombExpr, root: int, env: CompileEnv): FoldVerdict = if (not(isTopoDagFrom(expr, root))) FoldVerdict_FoldFailure(FoldFailure_InvalidDag) else if (not(foldFieldsOk(expr, root, env.slotSchemas))) FoldVerdict_FoldFailure(FoldFailure_MissingField) else if (not(foldClockless(expr, root))) FoldVerdict_FoldFailure(FoldFailure_AmbientClockForbidden) else if (not(foldUniverseOk(expr, root))) FoldVerdict_FoldFailure(FoldFailure_CrossUniverseViolation) else if (foldSort(expr, root) == SortResult_SortInvalid) FoldVerdict_FoldFailure(FoldFailure_SortMismatch) else if (not(foldPoolOk(expr, root, env.poolMaxRows))) FoldVerdict_FoldFailure(FoldFailure_PoolPreconditionFailed) else FoldVerdict_FoldPassed
  pure def runObsIndicatorFolds(expr: CombExpr, root: int, env: CompileEnv): FoldVerdict = { val v = runFiveFolds(expr, root, env); (if (v != FoldVerdict_FoldPassed) v else if ((foldDeclaredEffects(expr, root) != Set()) or (nodeIntrinsicUniverse(expr.get(root)) != Universe_ObsUniv)) FoldVerdict_FoldFailure(FoldFailure_CrossUniverseViolation) else FoldVerdict_FoldPassed) }
}
module envelope_mapping {
  type ContractMode = | ContractMode_EmbeddedDerivative | ContractMode_StandaloneInstrument
  type EnvelopeDraft = { schemaVer: int, mode: ContractMode, presentFields: Set[int], sourceTags: Set[int] }
  type MappingCheck = | MappingCheck_EnvelopeValid | MappingCheck_MissingAnchorField | MappingCheck_MissingDerivativeField | MappingCheck_MissingDerivativeRule | MappingCheck_VersionMismatch
  type EnvelopeRule = { schemaVer: int, anchorFields: Set[int], derivativeFields: Set[int], injectedTags: Set[int] }
  type Model_validateEnvelope = (EnvelopeRule, EnvelopeDraft) -> MappingCheck
  type Model_projectTags = (EnvelopeRule, EnvelopeDraft) -> Set[int]
  pure def validateEnvelope(rule: EnvelopeRule, draft: EnvelopeDraft): MappingCheck = if (draft.schemaVer != rule.schemaVer) MappingCheck_VersionMismatch else if (not((rule.anchorFields).subseteq(draft.presentFields))) MappingCheck_MissingAnchorField else if ((draft.mode == ContractMode_EmbeddedDerivative) and (rule.derivativeFields == Set())) MappingCheck_MissingDerivativeRule else if ((draft.mode == ContractMode_EmbeddedDerivative) and not((rule.derivativeFields).subseteq(draft.presentFields))) MappingCheck_MissingDerivativeField else MappingCheck_EnvelopeValid
  pure def projectTags(rule: EnvelopeRule, draft: EnvelopeDraft): Set[int] = (draft.sourceTags).union(rule.injectedTags)
}
module retractable_delta {
  type DeltaSign = | DeltaSign_Minus | DeltaSign_Plus
  type Model_netActive = (Set[str], str -> DeltaSign, str -> str) -> Set[str]
  type Model_compactionClosed = (Set[str], Set[str], str -> str, Set[str]) -> bool
  type Model_basisSound = (Set[str], Set[str], Set[str], str -> DeltaSign, str -> str) -> bool
  pure def netActive(liveEpochPos: Set[str], signOf: str -> DeltaSign, supersedes: str -> str): Set[str] = liveEpochPos.filter(p => (signOf.keys()).contains(p) and ((signOf.get(p) == DeltaSign_Plus) and not(({ val m1 = supersedes; m1.keys().map(k2 => m1.get(k2)) }).contains(p))))
  pure def compactionClosed(targets: Set[str], compacted: Set[str], supersedes: str -> str, pinned: Set[str]): bool = (targets.intersect(pinned) == Set()) and { val afterCmp = compacted.union(targets); (supersedes.keys()).forall(m => (afterCmp.contains(m) iff afterCmp.contains(supersedes.get(m)))) }
  pure def basisSound(basis: Set[str], liveEpochPos: Set[str], compacted: Set[str], signOf: str -> DeltaSign, supersedes: str -> str): bool = (basis != Set()) and basis.subseteq((netActive(liveEpochPos, signOf, supersedes)).exclude(compacted))
}
module uta_hub_integrationRegistry {
  import Vdm as Vdm
  import envelope_mapping as envelope_mapping
  import hpc_segment as hpc_segment
  type StreamKey = str
  type SourceId = str
  type CapKey = str
  type CapVerdict = | CapVerdict_Available | CapVerdict_Unavailable | CapVerdict_Unknown | CapVerdict_Unsupported
  type WriteGateReq = { cap: CapKey, draft: envelope_mapping::EnvelopeDraft }
  type GateReady = { tags: Set[int] }
  type GateVerdict = | GateVerdict_GateUnavailable | GateVerdict_GateUnknown | GateVerdict_GateUnsupported | GateVerdict_GateReady(GateReady) | GateVerdict_MappingCheck(envelope_mapping::MappingCheck)
  type Registry = { live: SourceId -> CapKey -> CapVerdict, readSchemas: StreamKey -> hpc_segment::StreamSchema, envelopeRules: SourceId -> CapKey -> envelope_mapping::EnvelopeRule }
  pure val initial: Registry = { live: Map(), readSchemas: Map(), envelopeRules: Map() }
  type Call =
    | openSession({ src: SourceId, caps: CapKey -> CapVerdict })
    | closeSession({ src: SourceId })
    | publishReadSchema({ sk: StreamKey, schema: hpc_segment::StreamSchema })
    | queryReadSchema({ sk: StreamKey, result: Vdm::Opt[hpc_segment::StreamSchema] })
    | installEnvelopeRule({ src: SourceId, cap: CapKey, rule: envelope_mapping::EnvelopeRule })
    | queryCapability({ src: SourceId, cap: CapKey, result: CapVerdict })
    | checkWriteGate({ src: SourceId, req: WriteGateReq, result: GateVerdict })
}
module uta_hpcEngine {
  import combinator_algebra as combinator_algebra
  import hpc_segment as hpc_segment
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  type IndicatorId = str
  type BorrowVerdict = | BorrowVerdict_BeyondRetention | BorrowVerdict_Borrowed | BorrowVerdict_LayoutMismatch
  type IndicatorSpec = { expr: combinator_algebra::CombExpr, root: int, env: combinator_algebra::CompileEnv }
  type Engine = { layoutOf: uta_hub_integrationRegistry::StreamKey -> hpc_segment::LayoutFingerprint, ringSlotsOf: uta_hub_integrationRegistry::StreamKey -> int, headSeg: uta_hub_integrationRegistry::StreamKey -> int, indicators: Set[IndicatorId] }
  pure val initial: Engine = { layoutOf: Map(), ringSlotsOf: Map(), headSeg: Map(), indicators: Set() }
  type Call =
    | registerPooledStream({ sk: uta_hub_integrationRegistry::StreamKey, schema: hpc_segment::StreamSchema, spec: hpc_segment::SegmentSpec, result: hpc_segment::PoolCheck })
    | publishSegment({ sk: uta_hub_integrationRegistry::StreamKey, segSeq: int })
    | borrowSegment({ sk: uta_hub_integrationRegistry::StreamKey, expectedLayout: hpc_segment::LayoutFingerprint, segSeq: int, result: BorrowVerdict })
    | loadIndicator({ ind: IndicatorId, spec: IndicatorSpec, result: combinator_algebra::FoldVerdict })
}
module uta_hub_writeBoundary {
  import envelope_mapping as envelope_mapping
  type AttemptId = str
  type LaneKey = str
  type AdmitRole = | AdmitRole_CancelHead | AdmitRole_Normal
  type WriteOutcome = | WriteOutcome_Absent | WriteOutcome_Accepted | WriteOutcome_Found | WriteOutcome_NotSent | WriteOutcome_Rejected
  type AdmitVerdict = | AdmitVerdict_Admitted | AdmitVerdict_LaneBlocked
  type Boundary = { laneOf: AttemptId -> LaneKey, roleOf: AttemptId -> AdmitRole, cancelTarget: AttemptId -> AttemptId, barriers: Set[AttemptId], outcomes: AttemptId -> WriteOutcome, abandoned: Set[AttemptId] }
  pure val initial: Boundary = { laneOf: Map(), roleOf: Map(), cancelTarget: Map(), barriers: Set(), outcomes: Map(), abandoned: Set() }
  type Call =
    | admitNormal({ a: AttemptId, ln: LaneKey, result: AdmitVerdict })
    | admitCancelHead({ a: AttemptId, target: AttemptId, result: AdmitVerdict })
    | recordBarrier({ a: AttemptId, rule: envelope_mapping::EnvelopeRule, draft: envelope_mapping::EnvelopeDraft })
    | expireUnbarriered({ a: AttemptId })
    | settleOutcome({ a: AttemptId, out: WriteOutcome })
    | abandonWaiting({ a: AttemptId })
}
module uta_observationStore {
  import retractable_delta as retractable_delta
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  type PosId = str
  type PinId = str
  type Journal = { streamOf: PosId -> uta_hub_integrationRegistry::StreamKey, epochOf: PosId -> int, signOf: PosId -> retractable_delta::DeltaSign, supersedes: PosId -> PosId, liveEpochPos: Set[PosId], compacted: Set[PosId], pins: PinId -> Set[PosId] }
  pure val initial: Journal = { streamOf: Map(), epochOf: Map(), signOf: Map(), supersedes: Map(), liveEpochPos: Set(), compacted: Set(), pins: Map() }
  type Call =
    | openEpoch({ sk: uta_hub_integrationRegistry::StreamKey, nextEpoch: int, gapPos: PosId })
    | appendPlus({ sk: uta_hub_integrationRegistry::StreamKey, epoch: int, pos: PosId })
    | appendMinus({ oldPos: PosId, minusPos: PosId })
    | pinBasis({ pid: PinId, basis: Set[PosId] })
    | unpinBasis({ pid: PinId })
    | compactObs({ targets: Set[PosId] })
}
module uta_hub_approvalGate {
  import envelope_mapping as envelope_mapping
  import uta_hub_writeBoundary as uta_hub_writeBoundary
  import uta_observationStore as uta_observationStore
  type TicketId = str
  type Ruling = | Ruling_Approved | Ruling_Rejected
  type CloseReason = | CloseReason_BasisLost | CloseReason_DecisionRejected | CloseReason_Expired | CloseReason_Released | CloseReason_Unsupported | CloseReason_Withdrawn
  type DecideVerdict = | DecideVerdict_Recorded | DecideVerdict_TicketClosed | DecideVerdict_VersionConflict
  type Tickets = { latestVer: TicketId -> int, basisOf: TicketId -> Set[uta_observationStore::PosId], envelopeOf: TicketId -> envelope_mapping::EnvelopeDraft, submittedVer: TicketId -> int, approvedVer: TicketId -> int, releasedAttempt: TicketId -> uta_hub_writeBoundary::AttemptId, closedReason: TicketId -> CloseReason }
  pure val initial: Tickets = { latestVer: Map(), basisOf: Map(), envelopeOf: Map(), submittedVer: Map(), approvedVer: Map(), releasedAttempt: Map(), closedReason: Map() }
  type Call =
    | draftTicket({ t: TicketId, basis: Set[uta_observationStore::PosId], draft: envelope_mapping::EnvelopeDraft })
    | reviseTicket({ t: TicketId, newBasis: Set[uta_observationStore::PosId], newDraft: envelope_mapping::EnvelopeDraft })
    | submitTicket({ t: TicketId })
    | decideTicket({ t: TicketId, expectVer: int, rl: Ruling, result: DecideVerdict })
    | recordRelease({ t: TicketId, att: uta_hub_writeBoundary::AttemptId, draft: envelope_mapping::EnvelopeDraft })
    | closeTicket({ t: TicketId, reason: CloseReason })
}
module uta_hub_effectGateway {
  import combinator_algebra as combinator_algebra
  type ReqId = str
  type SubmitVerdict = | SubmitVerdict_Accepted | SubmitVerdict_Duplicate | SubmitVerdict_Unhandled
  type ReqOutcome = | ReqOutcome_Completed | ReqOutcome_Rejected
  type Effects = { registered: Set[combinator_algebra::EffectTag], reqs: Set[ReqId], responses: ReqId -> ReqOutcome }
  pure val initial: Effects = { registered: Set(), reqs: Set(), responses: Map() }
  type Call =
    | registerKind({ ek: combinator_algebra::EffectTag })
    | submitRequest({ req: ReqId, ek: combinator_algebra::EffectTag, result: SubmitVerdict })
    | completeRequest({ req: ReqId, out: ReqOutcome })
}
module uta_hub_programRuntime {
  import combinator_algebra as combinator_algebra
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  type ProgramId = str
  type Checkpoint = str
  type ProgramSpec = { bindings: int -> uta_hub_integrationRegistry::StreamKey, expr: combinator_algebra::CombExpr, root: int, env: combinator_algebra::CompileEnv }
  type Programs = { streamsOf: ProgramId -> Set[uta_hub_integrationRegistry::StreamKey], effectsOf: ProgramId -> Set[combinator_algebra::EffectTag], checkpoints: ProgramId -> Set[Checkpoint], halted: Set[ProgramId] }
  pure val initial: Programs = { streamsOf: Map(), effectsOf: Map(), checkpoints: Map(), halted: Set() }
  type Call =
    | loadProgram({ p: ProgramId, spec: ProgramSpec, result: combinator_algebra::FoldVerdict })
    | authorizeSubscription({ p: ProgramId, sk: uta_hub_integrationRegistry::StreamKey })
    | advanceCheckpoint({ p: ProgramId, nextCp: Checkpoint })
    | emitEffect({ p: ProgramId, ek: combinator_algebra::EffectTag })
    | haltProgram({ p: ProgramId })
}
module uta_hub_subscriptionDispatcher {
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  import uta_observationStore as uta_observationStore
  type SubId = str
  type GapSignal = | GapSignal_Delivered | GapSignal_DeliveryGap
  type Dispatch = { subStream: SubId -> uta_hub_integrationRegistry::StreamKey, cursor: SubId -> uta_observationStore::PosId, blockedByGap: Set[SubId] }
  pure val initial: Dispatch = { subStream: Map(), cursor: Map(), blockedByGap: Set() }
  type Call =
    | subscribe({ sub: SubId, sk: uta_hub_integrationRegistry::StreamKey })
    | deliverOrGap({ sub: SubId, pos: uta_observationStore::PosId, compacted: Set[uta_observationStore::PosId], result: GapSignal })
    | ackGap({ sub: SubId, resumePos: uta_observationStore::PosId })
}
module contract {
  import uta_hpcEngine as uta_hpcEngine
  import uta_hub_approvalGate as uta_hub_approvalGate
  import uta_hub_effectGateway as uta_hub_effectGateway
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  import uta_hub_programRuntime as uta_hub_programRuntime
  import uta_hub_subscriptionDispatcher as uta_hub_subscriptionDispatcher
  import uta_hub_writeBoundary as uta_hub_writeBoundary
  import uta_observationStore as uta_observationStore
  type Call =
    | NoCall
    | uta_hpcEngine(uta_hpcEngine::Call)
    | uta_hub_approvalGate(uta_hub_approvalGate::Call)
    | uta_hub_effectGateway(uta_hub_effectGateway::Call)
    | uta_hub_integrationRegistry(uta_hub_integrationRegistry::Call)
    | uta_hub_programRuntime(uta_hub_programRuntime::Call)
    | uta_hub_subscriptionDispatcher(uta_hub_subscriptionDispatcher::Call)
    | uta_hub_writeBoundary(uta_hub_writeBoundary::Call)
    | uta_observationStore(uta_observationStore::Call)
}
