// 由 ssot gen 从 contract/*.vdmsl 生成；只读，不要手改。
module Vdm {
  type Opt[a] = | Nil | Some(a)
}
module hpc_segment {
  type ColType = | ColType_F64 | ColType_HeapRef | ColType_I64 | ColType_TsNs | ColType_VarBytes
  type StreamSchema = int -> ColType
  type ColSpec = { colId: int, colType: ColType, offset: int }
  type LayoutFingerprint = { cols: List[ColSpec], rowStride: int, rowsPerSeg: int }
  type GapPolicy = | GapPolicy_CarryForward | GapPolicy_StrictHalt | GapPolicy_UnspecifiedGap | GapPolicy_ZeroFill
  type SegmentSpec = { cols: List[ColSpec], rowStride: int, rowsPerSeg: int, ringSlots: int, cadenceMs: int, gapPolicy: GapPolicy, maxWindowRows: int }
  type PoolCheck = | PoolCheck_DuplicateColumn | PoolCheck_InsufficientRingWindow | PoolCheck_MisalignedLayout | PoolCheck_MissingCadenceOrGap | PoolCheck_NonFlatColumn | PoolCheck_PoolEligible | PoolCheck_SchemaMismatch
}
module combinator_algebra {
  import hpc_segment as hpc_segment
  type AmbientClockNode = { marker: int }
  type MathOp = | MathOp_Add | MathOp_Mul | MathOp_Sub
  type BinMathNode = { mathOp: MathOp, left: int, right: int }
  type ExtEffect = { code: int }
  type EffectTag = | EffectTag_ExpireTimer | EffectTag_ReadOnce | EffectTag_ReturnToAgent | EffectTag_WriteIntent | EffectTag_ExtEffect(ExtEffect)
  type ChainOnDoneNode = { prevAction: int, nextTag: EffectTag }
  type CmpOp = | CmpOp_Eq | CmpOp_Gt | CmpOp_Lt
  type CompareNode = { cmpOp: CmpOp, left: int, right: int }
  type FieldReadNode = { inSlot: int, fieldId: int, expectedCol: hpc_segment::ColType }
  type PooledWindowNode = { inSlot: int, fieldId: int, windowRows: int }
  type ReduceOp = | ReduceOp_Ema | ReduceOp_Max | ReduceOp_Mean
  type SeriesReduceNode = { reduceOp: ReduceOp, arg: int }
  type WhenEmitNode = { guard: int, basisNode: int, effTag: EffectTag }
  type CombNode = | CombNode_AmbientClockNode(AmbientClockNode) | CombNode_BinMathNode(BinMathNode) | CombNode_ChainOnDoneNode(ChainOnDoneNode) | CombNode_CompareNode(CompareNode) | CombNode_FieldReadNode(FieldReadNode) | CombNode_PooledWindowNode(PooledWindowNode) | CombNode_SeriesReduceNode(SeriesReduceNode) | CombNode_WhenEmitNode(WhenEmitNode)
  type CombExpr = int -> CombNode
  type CompileEnv = { slotSchemas: int -> hpc_segment::StreamSchema, poolMaxRows: int -> int }
  type FoldFailure = | FoldFailure_AmbientClockForbidden | FoldFailure_CrossUniverseViolation | FoldFailure_InvalidDag | FoldFailure_MissingField | FoldFailure_PoolPreconditionFailed | FoldFailure_SortMismatch
  type FoldVerdict = | FoldVerdict_FoldPassed | FoldVerdict_FoldFailure(FoldFailure)
}
module envelope_mapping {
  type ContractMode = | ContractMode_EmbeddedDerivative | ContractMode_StandaloneInstrument
  type EnvelopeDraft = { schemaVer: int, mode: ContractMode, presentFields: Set[int], sourceTags: Set[int] }
  type MappingCheck = | MappingCheck_EnvelopeValid | MappingCheck_MissingAnchorField | MappingCheck_MissingDerivativeField | MappingCheck_MissingDerivativeRule | MappingCheck_VersionMismatch
  type EnvelopeRule = { schemaVer: int, anchorFields: Set[int], derivativeFields: Set[int], injectedTags: Set[int] }
}
module retractable_delta {
  type DeltaSign = | DeltaSign_Minus | DeltaSign_Plus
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
  type GateVerdict = | GateVerdict_GateUnavailable | GateVerdict_GateUnknown | GateVerdict_GateUnmapped | GateVerdict_GateUnsupported | GateVerdict_GateReady(GateReady) | GateVerdict_MappingCheck(envelope_mapping::MappingCheck)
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
  type DecideVerdict = | DecideVerdict_Recorded | DecideVerdict_VersionConflict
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
    | deliverOrGap({ sub: SubId, pos: uta_observationStore::PosId, behindRetention: bool, result: GapSignal })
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
