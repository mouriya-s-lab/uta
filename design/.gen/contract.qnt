// 由 ssot gen 从 contract/*.vdmsl 生成；只读，不要手改。
module Vdm {
  type Opt[a] = | Nil | Some(a)
}
module uta_hub_writeBoundary {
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
    | recordBarrier({ a: AttemptId })
    | expireUnbarriered({ a: AttemptId })
    | settleOutcome({ a: AttemptId, out: WriteOutcome })
    | abandonWaiting({ a: AttemptId })
}
module uta_hub_integrationRegistry {
  type SourceId = str
  type CapKey = str
  type StreamKey = str
  type MappingId = str
  type CapVerdict = | CapVerdict_Available | CapVerdict_Unavailable | CapVerdict_Unknown | CapVerdict_Unsupported
  type Registry = { live: SourceId -> CapKey -> CapVerdict, latest: SourceId -> CapKey -> CapVerdict, mappings: SourceId -> MappingId }
  pure val initial: Registry = { live: Map(), latest: Map(), mappings: Map() }
  type Call =
    | openSession({ src: SourceId, caps: CapKey -> CapVerdict })
    | closeSession({ src: SourceId })
    | installMapping({ src: SourceId, mid: MappingId })
    | queryCapability({ src: SourceId, cap: CapKey, result: CapVerdict })
}
module uta_observationStore {
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  type PosId = str
  type PinId = str
  type Journal = { streamOf: PosId -> uta_hub_integrationRegistry::StreamKey, activePos: Set[PosId], retracted: Set[PosId], compacted: Set[PosId], pins: PinId -> Set[PosId] }
  pure val initial: Journal = { streamOf: Map(), activePos: Set(), retracted: Set(), compacted: Set(), pins: Map() }
  type Call =
    | openEpoch({ sk: uta_hub_integrationRegistry::StreamKey, gapPos: PosId })
    | appendObs({ sk: uta_hub_integrationRegistry::StreamKey, pos: PosId })
    | retractObs({ oldPos: PosId, newPos: PosId })
    | pinBasis({ pid: PinId, basis: Set[PosId] })
    | unpinBasis({ pid: PinId })
    | compactObs({ targets: Set[PosId] })
}
module uta_hub_approvalGate {
  import uta_hub_writeBoundary as uta_hub_writeBoundary
  import uta_observationStore as uta_observationStore
  type TicketId = str
  type Ruling = | Ruling_Approved | Ruling_Rejected
  type CloseReason = | CloseReason_BasisLost | CloseReason_DecisionRejected | CloseReason_Expired | CloseReason_Released | CloseReason_Unsupported | CloseReason_Withdrawn
  type DecideVerdict = | DecideVerdict_Recorded | DecideVerdict_VersionConflict
  type Tickets = { latestVer: TicketId -> int, basisOf: TicketId -> Set[uta_observationStore::PosId], submittedVer: TicketId -> int, approvedVer: TicketId -> int, releasedAttempt: TicketId -> uta_hub_writeBoundary::AttemptId, closedReason: TicketId -> CloseReason }
  pure val initial: Tickets = { latestVer: Map(), basisOf: Map(), submittedVer: Map(), approvedVer: Map(), releasedAttempt: Map(), closedReason: Map() }
  type Call =
    | draftTicket({ t: TicketId, basis: Set[uta_observationStore::PosId] })
    | reviseTicket({ t: TicketId, newBasis: Set[uta_observationStore::PosId] })
    | submitTicket({ t: TicketId })
    | decideTicket({ t: TicketId, expectVer: int, rl: Ruling, result: DecideVerdict })
    | recordRelease({ t: TicketId, att: uta_hub_writeBoundary::AttemptId })
    | closeTicket({ t: TicketId, reason: CloseReason })
}
module uta_hub_effectGateway {
  type ReqId = str
  type Principal = str
  type EffectKind = str
  type SubmitVerdict = | SubmitVerdict_Accepted | SubmitVerdict_Duplicate | SubmitVerdict_Unhandled
  type ReqOutcome = | ReqOutcome_Completed | ReqOutcome_Rejected
  type Effects = { registered: Set[EffectKind], reqs: Set[ReqId], responses: ReqId -> ReqOutcome }
  pure val initial: Effects = { registered: Set(), reqs: Set(), responses: Map() }
  type Call =
    | registerKind({ ek: EffectKind })
    | submitRequest({ req: ReqId, ek: EffectKind, result: SubmitVerdict })
    | completeRequest({ req: ReqId, out: ReqOutcome })
}
module uta_hub_programRuntime {
  import uta_hub_effectGateway as uta_hub_effectGateway
  type ProgramId = str
  type Checkpoint = str
  type LoadVerdict = | LoadVerdict_Loaded | LoadVerdict_RejectedStatic
  type Programs = { effectsOf: ProgramId -> Set[uta_hub_effectGateway::EffectKind], checkpointOf: ProgramId -> Checkpoint, halted: Set[ProgramId] }
  pure val initial: Programs = { effectsOf: Map(), checkpointOf: Map(), halted: Set() }
  type Call =
    | loadProgram({ p: ProgramId, effs: Set[uta_hub_effectGateway::EffectKind], staticOk: bool, result: LoadVerdict })
    | advanceCheckpoint({ p: ProgramId, nextCp: Checkpoint })
    | emitEffect({ p: ProgramId, ek: uta_hub_effectGateway::EffectKind })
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
  import uta_hub_approvalGate as uta_hub_approvalGate
  import uta_hub_effectGateway as uta_hub_effectGateway
  import uta_hub_integrationRegistry as uta_hub_integrationRegistry
  import uta_hub_programRuntime as uta_hub_programRuntime
  import uta_hub_subscriptionDispatcher as uta_hub_subscriptionDispatcher
  import uta_hub_writeBoundary as uta_hub_writeBoundary
  import uta_observationStore as uta_observationStore
  type Call =
    | NoCall
    | uta_hub_approvalGate(uta_hub_approvalGate::Call)
    | uta_hub_effectGateway(uta_hub_effectGateway::Call)
    | uta_hub_integrationRegistry(uta_hub_integrationRegistry::Call)
    | uta_hub_programRuntime(uta_hub_programRuntime::Call)
    | uta_hub_subscriptionDispatcher(uta_hub_subscriptionDispatcher::Call)
    | uta_hub_writeBoundary(uta_hub_writeBoundary::Call)
    | uta_observationStore(uta_observationStore::Call)
}
