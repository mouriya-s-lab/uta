// @title: Retraction, Revision and Release Gate
// @hazard: A late ruling on an old version releases a revised draft (REQ-1, REQ-2), a ticket is released on a retracted, superseded or compacted basis, compaction splits a retraction pair, or a retraction undoes a released write (REQ-1, REQ-3), or a disconnect closes a ticket as unsupported (REQ-2).
// @contracts: uta_hub_integrationRegistry, uta_observationStore, uta_hub_approvalGate, uta_hub_writeBoundary
module retraction_and_release_gate {
  import contract.* from "../.gen/contract"
  import Vdm.* from "../.gen/contract"
  import retractable_delta as Delta from "../.gen/contract"
  import envelope_mapping as Env from "../.gen/contract"
  import uta_hub_integrationRegistry as Reg from "../.gen/contract"
  import uta_observationStore as Obs from "../.gen/contract"
  import uta_hub_approvalGate as Gate from "../.gen/contract"
  import uta_hub_writeBoundary as Wb from "../.gen/contract"

  pure val SRC: Reg::SourceId = "s1"
  pure val CAP: Reg::CapKey = "write"
  pure val STREAM: Reg::StreamKey = "st1"
  pure val LANE: Wb::LaneKey = "l1"

  pure val POS_IDS: Set[Obs::PosId] = Set("p1", "p2", "p3", "p4", "p5")
  pure val TICKET_IDS: Set[Gate::TicketId] = Set("t1", "t2")
  pure val PIN_IDS: Set[Obs::PinId] = Set("pin1", "pin2", "pin3")
  pure val ATTEMPT_IDS: Set[Wb::AttemptId] = Set("a1", "a2", "a3")

  pure val ENV_RULE: Env::EnvelopeRule = {
    schemaVer: 1,
    fields: Map(1 -> Env::FieldRole_Anchor, 2 -> Env::FieldRole_Derivative),
    injectedTags: Set(100),
  }
  pure val DRAFT_STANDALONE: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_StandaloneInstrument,
    presentFields: Set(1),
    sourceTags: Set(10),
  }
  pure val DRAFT_DERIVATIVE: Env::EnvelopeDraft = {
    schemaVer: 1,
    mode: Env::ContractMode_EmbeddedDerivative,
    presentFields: Set(1, 2),
    sourceTags: Set(20),
  }
  pure val DRAFTS: Set[Env::EnvelopeDraft] = Set(DRAFT_STANDALONE, DRAFT_DERIVATIVE)

  var reg: Reg::Registry
  var obs: Obs::Journal
  var gate: Gate::Tickets
  var wb: Wb::Boundary

  var inflightApprovals: Set[(Gate::TicketId, int)]
  var deferredByDisconnect: Set[Gate::TicketId]
  var toCloseUnsupported: Set[Gate::TicketId]
  var toPin: Set[Gate::TicketId]
  var toAdmit: Set[(Gate::TicketId, Obs::PinId, Env::EnvelopeDraft)]
  var toRecordRelease: Set[(Gate::TicketId, Obs::PinId, Wb::AttemptId, Env::EnvelopeDraft)]
  var toUnpin: Set[(Gate::TicketId, Obs::PinId)]
  var lastCall: Call

  pure def mapWithout(m: str -> a, k: str): str -> a =
    m.keys().exclude(Set(k)).mapBy(j => m.get(j))

  pure def evalCap(r: Reg::Registry, src: Reg::SourceId, cap: Reg::CapKey): Reg::CapVerdict =
    if (not(src.in(r.live.keys()))) Reg::CapVerdict_Unavailable
    else if (cap.in(r.live.get(src).keys())) r.live.get(src).get(cap)
    else Reg::CapVerdict_Unknown

  def activePos: Set[Obs::PosId] = Obs::activeObservations(obs.log)
  def compactedPos: Set[Obs::PosId] = Obs::compactedPositions(obs.log)
  def retractionOf: Obs::PosId -> Obs::PosId = Obs::retractions(obs.log)

  def compactionClosure(p: Obs::PosId): Set[Obs::PosId] =
    if (p.in(retractionOf.keys()))
      Set(p, retractionOf.get(p))
    else
      Set(p).union(retractionOf.keys().filter(m => retractionOf.get(m) == p))

  def streamStarted: bool = Obs::streamEpochs(obs.log, STREAM) != Set()

  def currentStreamEpoch: int =
    Obs::streamEpochs(obs.log, STREAM).fold(0, (acc, e) => if (e > acc) e else acc)

  def pinnedPos: Set[Obs::PosId] =
    obs.pins.keys().fold(Set(), (acc, pid) => acc.union(obs.pins.get(pid)))

  def stageIs(t: Gate::TicketId, stage: Gate::OpenStage): bool =
    t.in(gate.tickets.keys()) and
    match gate.tickets.get(t) {
      | Ticket_OpenTicket(x) => x.stage == stage
      | _ => false
    }
  def isDrafting(t: Gate::TicketId): bool = stageIs(t, Gate::OpenStage_Drafting)
  def isSubmitted(t: Gate::TicketId): bool = stageIs(t, Gate::OpenStage_Submitted)
  def isApproved(t: Gate::TicketId): bool = stageIs(t, Gate::OpenStage_Approved)
  def closedFor(t: Gate::TicketId, reason: Gate::CloseReason): bool =
    t.in(gate.tickets.keys()) and
    match gate.tickets.get(t) {
      | Ticket_ClosedTicket(x) => x.reason == reason
      | _ => false
    }
  def attemptsReleasedBy(t: Gate::TicketId): Set[Wb::AttemptId] =
    if (t.in(gate.tickets.keys())) Gate::releasedAttempts(gate.tickets.get(t)) else Set()

  pure def openPart(s: Gate::Tickets, t: Gate::TicketId): Opt[Gate::OpenTicket] =
    if (not(t.in(s.tickets.keys()))) Nil
    else match s.tickets.get(t) {
      | Ticket_OpenTicket(x) => Some(x)
      | _ => Nil
    }
  def verOf(t: Gate::TicketId): int = match openPart(gate, t) {
    | Some(x) => x.ver
    | Nil => 0
  }
  def carriesDraft(t: Gate::TicketId, draft: Env::EnvelopeDraft): bool = match openPart(gate, t) {
    | Some(x) => x.draft == draft
    | Nil => false
  }
  pure def basisIn(s: Gate::Tickets, t: Gate::TicketId): Set[Obs::PosId] =
    if (not(t.in(s.tickets.keys()))) Set()
    else match s.tickets.get(t) {
      | Ticket_OpenTicket(x) => x.basis
      | Ticket_ReleasedTicket(x) => x.basis
      | Ticket_ClosedTicket(x) => x.basis
      | Ticket_Declined => Set()
    }

  def basisValid(t: Gate::TicketId): bool = Delta::basisSound(activePos, basisIn(gate, t))

  def inAdmitOrRelease(t: Gate::TicketId): bool =
    toAdmit.exists(p => p._1 == t) or
    toRecordRelease.exists(p => p._1 == t)

  def inRecordRelease(t: Gate::TicketId): bool =
    toRecordRelease.exists(p => p._1 == t)

  // ---------- contract state updates ----------
  pure def regAfter(s: Reg::Registry, call: Call): Reg::Registry = match call {
    | uta_hub_integrationRegistry(op) => match op {
        | openSession(a) => {
            ...s,
            live: s.live.put(a.src, a.caps),
          }
        | closeSession(a) => { ...s, live: mapWithout(s.live, a.src) }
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

  pure def retained(e: Obs::Entry): Obs::LogRecord = { entry: e, retention: Obs::Retention_Retained }
  pure def withCompacted(lg: Obs::PosId -> Obs::LogRecord, targets: Set[Obs::PosId]): Obs::PosId -> Obs::LogRecord =
    lg.keys().mapBy(p => if (p.in(targets)) { ...lg.get(p), retention: Obs::Retention_Compacted } else lg.get(p))

  pure def obsAfter(s: Obs::Journal, call: Call): Obs::Journal = match call {
    | uta_observationStore(op) => match op {
        | openEpoch(a) => { ...s, log: s.log.put(a.gapPos, retained(Obs::Entry_Anchor({ stream: a.sk, epoch: a.nextEpoch }))) }
        | appendPlus(a) => { ...s, log: s.log.put(a.pos, retained(Obs::Entry_Plus({ stream: a.sk, epoch: a.epoch }))) }
        | appendMinus(a) => { ...s, log: s.log.put(a.minusPos, retained(Obs::Entry_Minus({ target: a.oldPos }))) }
        | pinBasis(a) => { ...s, pins: s.pins.put(a.pid, a.basis) }
        | unpinBasis(a) => { ...s, pins: mapWithout(s.pins, a.pid) }
        | compactObs(a) => { ...s, log: withCompacted(s.log, a.targets) }
      }
    | _ => s
  }

  pure def withTicket(s: Gate::Tickets, t: Gate::TicketId, tk: Gate::Ticket): Gate::Tickets =
    { tickets: s.tickets.put(t, tk) }
  pure def withOpenStage(s: Gate::Tickets, t: Gate::TicketId, stage: Gate::OpenStage): Gate::Tickets =
    match openPart(s, t) {
      | Some(x) => withTicket(s, t, Gate::Ticket_OpenTicket({ ...x, stage: stage }))
      | Nil => s
    }

  pure def gateAfter(s: Gate::Tickets, call: Call): Gate::Tickets = match call {
    | uta_hub_approvalGate(op) => match op {
        | draftTicket(a) => withTicket(s, a.t, Gate::Ticket_OpenTicket({
            ver: 1, basis: a.basis, draft: a.draft, stage: Gate::OpenStage_Drafting,
          }))
        | reviseTicket(a) => match openPart(s, a.t) {
            | Some(x) => withTicket(s, a.t, Gate::Ticket_OpenTicket({
                ver: x.ver + 1, basis: a.newBasis, draft: a.newDraft, stage: Gate::OpenStage_Drafting,
              }))
            | Nil => s
          }
        | submitTicket(a) => withOpenStage(s, a.t, Gate::OpenStage_Submitted)
        | decideTicket(a) => match a.result {
            | DecideVerdict_Recorded => match a.rl {
                | Ruling_Approved => withOpenStage(s, a.t, Gate::OpenStage_Approved)
                | Ruling_Rejected => withTicket(s, a.t, Gate::Ticket_Declined)
              }
            | DecideVerdict_VersionConflict => s
            | DecideVerdict_TicketClosed => s
          }
        | recordRelease(a) => withTicket(s, a.t, Gate::Ticket_ReleasedTicket({ attempt: a.att, basis: basisIn(s, a.t) }))
        | closeTicket(a) => withTicket(s, a.t, Gate::Ticket_ClosedTicket({ reason: a.reason, basis: basisIn(s, a.t) }))
      }
    | _ => s
  }

  pure def withWriteStage(s: Wb::Boundary, a: Wb::AttemptId, stage: Wb::WriteStage): Wb::Boundary =
    { attempts: s.attempts.put(a, { ...s.attempts.get(a), stage: stage }) }

  pure def wbAfter(s: Wb::Boundary, call: Call): Wb::Boundary = match call {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) => match a.result {
            | AdmitVerdict_Admitted => {
                attempts: s.attempts.put(a.a, { role: Wb::Role_Normal({ lane: a.ln }), stage: Wb::WriteStage_Admitted }),
              }
            | AdmitVerdict_LaneBlocked => s
          }
        | expireUnbarriered(a) => withWriteStage(s, a.a, Wb::WriteStage_NotSent)
        | _ => s
      }
    | _ => s
  }

  action commit(call: Call): bool = all {
    lastCall' = call,
    reg' = regAfter(reg, call),
    obs' = obsAfter(obs, call),
    gate' = gateAfter(gate, call),
    wb' = wbAfter(wb, call),
  }

  action hubWiresUnchanged = all {
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin,
  }

  action init = all {
    reg' = Reg::initial,
    obs' = Obs::initial,
    gate' = Gate::initial,
    wb' = Wb::initial,
    inflightApprovals' = Set(),
    deferredByDisconnect' = Set(),
    toCloseUnsupported' = Set(),
    toPin' = Set(),
    toAdmit' = Set(),
    toRecordRelease' = Set(),
    toUnpin' = Set(),
    lastCall' = NoCall,
  }

  // ---------- upstream session and observations ----------
  // REQ-2
  action hubInstallEnvelopeRule: bool = all {
    not(SRC.in(reg.envelopeRules.keys()) and CAP.in(reg.envelopeRules.get(SRC).keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::installEnvelopeRule({ src: SRC, cap: CAP, rule: ENV_RULE }))),
  }

  // REQ-2
  action openUpstreamSession(caps: Reg::CapKey -> Reg::CapVerdict): bool = all {
    not(SRC.in(reg.live.keys())),
    caps.keys().forall(k => caps.get(k) != Reg::CapVerdict_Unavailable),
    caps.keys().forall(k =>
      caps.get(k) == Reg::CapVerdict_Available implies (
        SRC.in(reg.envelopeRules.keys()) and k.in(reg.envelopeRules.get(SRC).keys())
      )
    ),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::openSession({ src: SRC, caps: caps }))),
  }

  // REQ-2
  action closeUpstreamSession: bool = all {
    SRC.in(reg.live.keys()),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_integrationRegistry(Reg::closeSession({ src: SRC }))),
  }

  // REQ-3
  action startObsEpoch(gapPos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    not(gapPos.in(obs.log.keys())),
    val nextEp = if (streamStarted) currentStreamEpoch + 1 else 1
    all {
      inflightApprovals' = inflightApprovals,
      hubWiresUnchanged,
      commit(uta_observationStore(Obs::openEpoch({ sk: STREAM, nextEpoch: nextEp, gapPos: gapPos }))),
    }
  }

  // REQ-3
  action appendObservation(pos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    streamStarted,
    not(pos.in(obs.log.keys())),
    val ep = currentStreamEpoch
    all {
      inflightApprovals' = inflightApprovals,
      hubWiresUnchanged,
      commit(uta_observationStore(Obs::appendPlus({ sk: STREAM, epoch: ep, pos: pos }))),
    }
  }

  // REQ-1
  // REQ-3
  action retractObservation(oldPos: Obs::PosId, minusPos: Obs::PosId): bool = all {
    SRC.in(reg.live.keys()),
    oldPos.in(activePos),
    not(minusPos.in(obs.log.keys())),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_observationStore(Obs::appendMinus({ oldPos: oldPos, minusPos: minusPos }))),
  }

  // ---------- ticket drafting, revision and submission ----------
  // REQ-1
  // REQ-2
  action proposeTicket(t: Gate::TicketId, p: Obs::PosId, draft: Env::EnvelopeDraft): bool = all {
    not(t.in(gate.tickets.keys())),
    p.in(activePos),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::draftTicket({ t: t, basis: Set(p), draft: draft }))),
  }

  // REQ-1
  // REQ-2
  action reviseDraft(t: Gate::TicketId, p: Obs::PosId, newDraft: Env::EnvelopeDraft): bool = all {
    isDrafting(t) or isSubmitted(t),
    verOf(t) < 3,
    p.in(activePos),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::reviseTicket({ t: t, newBasis: Set(p), newDraft: newDraft }))),
  }

  // REQ-1
  action submitForApproval(t: Gate::TicketId): bool = all {
    isDrafting(t),
    val ver = verOf(t)
    all {
      inflightApprovals' = inflightApprovals.union(Set((t, ver))),
      hubWiresUnchanged,
      commit(uta_hub_approvalGate(Gate::submitTicket({ t: t }))),
    }
  }

  // REQ-1
  action proposerWithdrawTicket(t: Gate::TicketId): bool = all {
    isDrafting(t) or isSubmitted(t),
    inflightApprovals' = inflightApprovals,
    hubWiresUnchanged,
    commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Withdrawn }))),
  }

  // ---------- external ruling ----------
  // REQ-1
  action ruleOnTicket(t: Gate::TicketId, expectVer: int, rl: Gate::Ruling): bool = all {
    (t, expectVer).in(inflightApprovals),
    t.in(gate.tickets.keys()),
    val res =
      if (not(Gate::isOpen(gate.tickets.get(t)))) Gate::DecideVerdict_TicketClosed
      else if (isSubmitted(t) and verOf(t) == expectVer) Gate::DecideVerdict_Recorded
      else Gate::DecideVerdict_VersionConflict
    all {
      inflightApprovals' = inflightApprovals.exclude(Set((t, expectVer))),
      hubWiresUnchanged,
      commit(uta_hub_approvalGate(Gate::decideTicket({ t: t, expectVer: expectVer, rl: rl, result: res }))),
    }
  }

  // ---------- hub: release checks and pinning ----------
  // REQ-2
  action checkReleaseCap(t: Gate::TicketId): bool = all {
    isApproved(t),
    basisValid(t),
    not(inAdmitOrRelease(t)),
    val res = evalCap(reg, SRC, CAP)
    all {
      t.in(toPin) implies res != Reg::CapVerdict_Available,
      t.in(deferredByDisconnect) implies SRC.in(reg.live.keys()),
      t.in(toCloseUnsupported) implies res != Reg::CapVerdict_Unsupported,
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = if (res == Reg::CapVerdict_Unavailable)
                                deferredByDisconnect.union(Set(t))
                              else deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = if (res == Reg::CapVerdict_Unsupported) toCloseUnsupported.union(Set(t))
                            else toCloseUnsupported.exclude(Set(t)),
      toPin' = if (res == Reg::CapVerdict_Available) toPin.union(Set(t)) else toPin.exclude(Set(t)),
      toAdmit' = toAdmit,
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin,
      commit(uta_hub_integrationRegistry(Reg::queryCapability({ src: SRC, cap: CAP, result: res }))),
    }
  }

  // REQ-1
  // REQ-2
  action pinTicketBasis(t: Gate::TicketId, pid: Obs::PinId): bool = all {
    t.in(toPin),
    isApproved(t),
    basisValid(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    not(pid.in(obs.pins.keys())),
    val drafts = DRAFTS.filter(d => carriesDraft(t, d))
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect,
      toCloseUnsupported' = toCloseUnsupported,
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.union(drafts.map(d => (t, pid, d))),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin,
      commit(uta_observationStore(Obs::pinBasis({ pid: pid, basis: basisIn(gate, t) }))),
    }
  }

  // REQ-1
  // REQ-2
  action admitWriteAttempt(t: Gate::TicketId, pid: Obs::PinId, draft: Env::EnvelopeDraft, a: Wb::AttemptId): bool = all {
    (t, pid, draft).in(toAdmit),
    isApproved(t),
    basisValid(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    not(a.in(wb.attempts.keys())),
    val res = if (Wb::laneClear(wb.attempts, LANE)) Wb::AdmitVerdict_Admitted else Wb::AdmitVerdict_LaneBlocked
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect,
      toCloseUnsupported' = toCloseUnsupported,
      toPin' = toPin,
      toAdmit' = toAdmit.exclude(Set((t, pid, draft))),
      toRecordRelease' = if (res == Wb::AdmitVerdict_Admitted) toRecordRelease.union(Set((t, pid, a, draft))) else toRecordRelease,
      toUnpin' = if (res == Wb::AdmitVerdict_LaneBlocked) toUnpin.union(Set((t, pid))) else toUnpin,
      commit(uta_hub_writeBoundary(Wb::admitNormal({ a: a, ln: LANE, result: res }))),
    }
  }

  // REQ-2
  action abortAdmitUnsupported(t: Gate::TicketId, pid: Obs::PinId, draft: Env::EnvelopeDraft): bool = all {
    (t, pid, draft).in(toAdmit),
    isApproved(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported.union(Set(t)),
    toPin' = toPin,
    toAdmit' = toAdmit.exclude(Set((t, pid, draft))),
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin.union(Set((t, pid))),
    commit(NoCall),
  }

  // REQ-1
  // REQ-2
  action finalizeRelease(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId, draft: Env::EnvelopeDraft): bool = all {
    (t, pid, a, draft).in(toRecordRelease),
    isApproved(t),
    basisValid(t),
    carriesDraft(t, draft),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease.exclude(Set((t, pid, a, draft))),
    toUnpin' = toUnpin.union(Set((t, pid))),
    commit(uta_hub_approvalGate(Gate::recordRelease({ t: t, att: a, draft: draft }))),
  }

  // REQ-1
  // REQ-2
  action abortReleaseBasisLost(t: Gate::TicketId, pid: Obs::PinId, a: Wb::AttemptId, draft: Env::EnvelopeDraft): bool = all {
    (t, pid, a, draft).in(toRecordRelease),
    val cap = evalCap(reg, SRC, CAP)
    all {
      not(basisValid(t)) or cap != Reg::CapVerdict_Available,
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = if (cap == Reg::CapVerdict_Unavailable) deferredByDisconnect.union(Set(t)) else deferredByDisconnect,
      toCloseUnsupported' = if (cap == Reg::CapVerdict_Unsupported) toCloseUnsupported.union(Set(t)) else toCloseUnsupported,
      toPin' = toPin,
      toAdmit' = toAdmit,
      toRecordRelease' = toRecordRelease.exclude(Set((t, pid, a, draft))),
      toUnpin' = toUnpin.union(Set((t, pid))),
      commit(uta_hub_writeBoundary(Wb::expireUnbarriered({ a: a }))),
    }
  }

  // REQ-1
  action closeBasisLost(t: Gate::TicketId): bool = all {
    isApproved(t),
    not(basisValid(t)),
    not(inRecordRelease(t)),
    val droppedAdmits = toAdmit.filter(p => p._1 == t)
    val droppedPins = droppedAdmits.map(p => (p._1, p._2))
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.exclude(droppedAdmits),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin.union(droppedPins),
      commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_BasisLost }))),
    }
  }

  // REQ-2
  action closeUnsupported(t: Gate::TicketId): bool = all {
    t.in(toCloseUnsupported),
    isApproved(t),
    evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported,
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin,
    commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Unsupported }))),
  }

  // REQ-1
  action hubExpireTicket(t: Gate::TicketId): bool = all {
    isSubmitted(t) or isApproved(t),
    not(inRecordRelease(t)),
    val droppedAdmits = toAdmit.filter(p => p._1 == t)
    val droppedPins = droppedAdmits.map(p => (p._1, p._2))
    all {
      inflightApprovals' = inflightApprovals,
      deferredByDisconnect' = deferredByDisconnect.exclude(Set(t)),
      toCloseUnsupported' = toCloseUnsupported.exclude(Set(t)),
      toPin' = toPin.exclude(Set(t)),
      toAdmit' = toAdmit.exclude(droppedAdmits),
      toRecordRelease' = toRecordRelease,
      toUnpin' = toUnpin.union(droppedPins),
      commit(uta_hub_approvalGate(Gate::closeTicket({ t: t, reason: Gate::CloseReason_Expired }))),
    }
  }

  action releaseBasisPin(t: Gate::TicketId, pid: Obs::PinId): bool = all {
    (t, pid).in(toUnpin),
    inflightApprovals' = inflightApprovals,
    deferredByDisconnect' = deferredByDisconnect,
    toCloseUnsupported' = toCloseUnsupported,
    toPin' = toPin,
    toAdmit' = toAdmit,
    toRecordRelease' = toRecordRelease,
    toUnpin' = toUnpin.exclude(Set((t, pid))),
    commit(uta_observationStore(Obs::unpinBasis({ pid: pid }))),
  }

  // ---------- compaction ----------
  // REQ-1
  action compactUnpinned(p: Obs::PosId): bool = all {
    p.in(obs.log.keys()),
    val targets = compactionClosure(p).exclude(compactedPos)
    all {
      targets != Set(),
      targets.subseteq(obs.log.keys()),
      Delta::compactionClosed(retractionOf, compactedPos, targets, pinnedPos),
      inflightApprovals' = inflightApprovals,
      hubWiresUnchanged,
      commit(uta_observationStore(Obs::compactObs({ targets: targets }))),
    }
  }

  // ---------- participants ----------
  pure val participant_upstream = Set(
    "openUpstreamSession", "closeUpstreamSession",
    "startObsEpoch", "appendObservation", "retractObservation"
  )

  pure val participant_proposer = Set("proposeTicket", "reviseDraft", "submitForApproval", "proposerWithdrawTicket")

  pure val participant_approver = Set("ruleOnTicket")

  pure val participant_hub = Set(
    "hubInstallEnvelopeRule",
    "checkReleaseCap", "pinTicketBasis", "admitWriteAttempt",
    "abortAdmitUnsupported",
    "finalizeRelease", "abortReleaseBasisLost",
    "closeBasisLost", "closeUnsupported", "hubExpireTicket", "releaseBasisPin"
  )

  pure val participant_compactor = Set("compactUnpinned")

  action step = {
    nondet t = TICKET_IDS.oneOf()
    nondet p = POS_IDS.oneOf()
    nondet p2 = POS_IDS.oneOf()
    nondet pid = PIN_IDS.oneOf()
    nondet att = ATTEMPT_IDS.oneOf()
    nondet d = DRAFTS.oneOf()
    nondet rl = Set(Gate::Ruling_Approved, Gate::Ruling_Rejected).oneOf()
    nondet req = inflightApprovals.union(Set(("", 0))).oneOf()
    nondet adm = toAdmit.union(Set(("", "", DRAFT_STANDALONE))).oneOf()
    nondet rel = toRecordRelease.union(Set(("", "", "", DRAFT_STANDALONE))).oneOf()
    nondet unp = toUnpin.union(Set(("", ""))).oneOf()
    nondet capRoll = 1.to(8).oneOf()
    nondet roll = 1.to(10).oneOf()
    val caps =
      if (capRoll <= 6) Map(CAP -> Reg::CapVerdict_Available)
      else if (capRoll == 7) Map(CAP -> Reg::CapVerdict_Unsupported)
      else Map()
    any {
      hubInstallEnvelopeRule,
      openUpstreamSession(caps),
      all { roll == 2, closeUpstreamSession },
      all { not(streamStarted) or roll == 3, startObsEpoch(p) },
      appendObservation(p),
      all { roll == 4 or roll == 5, retractObservation(p, p2) },
      proposeTicket(t, p, d),
      reviseDraft(t, p, d),
      submitForApproval(t),
      all { roll == 8, proposerWithdrawTicket(t) },
      ruleOnTicket(req._1, req._2, rl),
      checkReleaseCap(t),
      pinTicketBasis(t, pid),
      admitWriteAttempt(adm._1, adm._2, adm._3, att),
      abortAdmitUnsupported(adm._1, adm._2, adm._3),
      finalizeRelease(rel._1, rel._2, rel._3, rel._4),
      abortReleaseBasisLost(rel._1, rel._2, rel._3, rel._4),
      closeBasisLost(t),
      closeUnsupported(t),
      all { roll == 9, hubExpireTicket(t) },
      releaseBasisPin(unp._1, unp._2),
      all { roll == 6 or roll == 7, compactUnpinned(p) },
    }
  }

  // ---------- safety ----------
  // REQ-1
  // REQ-2
  val releasedMatchesLatestAndAdmitted =
    gate.tickets.keys().forall(t => attemptsReleasedBy(t).subseteq(wb.attempts.keys())) and
    toAdmit.forall(p => carriesDraft(p._1, p._3)) and
    toRecordRelease.forall(r => carriesDraft(r._1, r._4))

  // REQ-1
  val inflightReleaseBasisPinnedAndUncompacted =
    toAdmit.forall(p =>
      isApproved(p._1) and
      p._2.in(obs.pins.keys()) and
      basisIn(gate, p._1).subseteq(obs.pins.get(p._2)) and
      obs.pins.get(p._2).intersect(compactedPos) == Set()
    ) and
    toRecordRelease.forall(r =>
      isApproved(r._1) and
      r._2.in(obs.pins.keys()) and
      basisIn(gate, r._1).subseteq(obs.pins.get(r._2)) and
      obs.pins.get(r._2).intersect(compactedPos) == Set()
    )

  // REQ-1
  // REQ-2
  val noNewReleaseWithInvalidBasis = match lastCall {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) =>
            a.result == Wb::AdmitVerdict_Admitted implies
              toRecordRelease.exists(r =>
                r._3 == a.a and
                basisValid(r._1) and
                evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available
              )
        | _ => true
      }
    | uta_hub_approvalGate(op) => match op {
        | recordRelease(a) =>
            a.att.in(wb.attempts.keys()) and
            basisValid(a.t) and
            evalCap(reg, SRC, CAP) == Reg::CapVerdict_Available
        | _ => true
      }
    | _ => true
  }

  // REQ-2
  val noUnsupportedCloseWhileDisconnected =
    match lastCall {
      | uta_hub_integrationRegistry(op) => match op {
          | queryCapability(a) =>
              (not(SRC.in(reg.live.keys())) implies a.result == Reg::CapVerdict_Unavailable) and
              (a.result == Reg::CapVerdict_Unavailable implies deferredByDisconnect != Set())
          | _ => true
        }
      | uta_hub_approvalGate(op) => match op {
          | closeTicket(a) =>
              (a.reason == Gate::CloseReason_Unsupported) implies
                (SRC.in(reg.live.keys()) and evalCap(reg, SRC, CAP) == Reg::CapVerdict_Unsupported)
          | _ => true
        }
      | _ => true
    } and
    deferredByDisconnect.intersect(toCloseUnsupported) == Set() and
    deferredByDisconnect.intersect(toPin) == Set() and
    gate.tickets.keys().forall(t =>
      closedFor(t, Gate::CloseReason_Unsupported) implies not(t.in(deferredByDisconnect))
    )

  // REQ-1
  // REQ-3
  val minusDeltaConfinedToObsUniverse =
    retractionOf.keys().forall(m =>
      m.in(compactedPos) == retractionOf.get(m).in(compactedPos)
    ) and
    gate.tickets.keys().forall(t => attemptsReleasedBy(t).forall(a =>
      a.in(wb.attempts.keys()) and
      wb.attempts.get(a).stage != Wb::WriteStage_NotSent
    ))

  val safety =
    releasedMatchesLatestAndAdmitted and
    inflightReleaseBasisPinnedAndUncompacted and
    noNewReleaseWithInvalidBasis and
    noUnsupportedCloseWhileDisconnected and
    minusDeltaConfinedToObsUniverse

  // ---------- witnesses ----------
  // REQ-1
  val witnessStaleApprovalRejectedAfterRevision = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | decideTicket(a) =>
            a.result == Gate::DecideVerdict_VersionConflict and
            a.rl == Gate::Ruling_Approved and
            isSubmitted(a.t) and
            a.expectVer < verOf(a.t)
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessStaleApprovalRejectedAfterRevision = 45

  // REQ-1
  val witnessRetractedBasisClosesApprovedTicket =
    gate.tickets.keys().exists(t =>
      closedFor(t, Gate::CloseReason_BasisLost) and
      toUnpin.exists(u => u._1 == t) and
      retractionOf.keys().exists(m => retractionOf.get(m).in(basisIn(gate, t)))
    )
  pure val maxSteps_witnessRetractedBasisClosesApprovedTicket = 60

  // REQ-2
  val witnessTransientDisconnectDefersWithoutClosing =
    not(SRC.in(reg.live.keys())) and
    lastCall == uta_hub_integrationRegistry(Reg::queryCapability({
      src: SRC, cap: CAP, result: Reg::CapVerdict_Unavailable,
    })) and
    deferredByDisconnect.exists(t => isApproved(t))
  pure val maxSteps_witnessTransientDisconnectDefersWithoutClosing = 45

  // REQ-1
  // REQ-3
  val witnessRetractedPairCompacted =
    retractionOf.keys().exists(m =>
      m.in(compactedPos) and
      retractionOf.get(m).in(compactedPos)
    )
  pure val maxSteps_witnessRetractedPairCompacted = 45

  // REQ-1
  val witnessPinnedBasisProtectedFromCompaction =
    match lastCall {
      | uta_observationStore(op) => match op {
          | compactObs(a) => a.targets != Set()
          | _ => false
        }
      | _ => false
    } and
    obs.pins.keys().exists(pid => obs.pins.get(pid) != Set()) and
    obs.pins.keys().forall(pid => obs.pins.get(pid).intersect(compactedPos) == Set())
  pure val maxSteps_witnessPinnedBasisProtectedFromCompaction = 40

  // REQ-1
  // REQ-3
  val witnessMinusAfterReleaseKeepsEffectIntact =
    gate.tickets.keys().exists(t =>
      attemptsReleasedBy(t).exists(a => a.in(wb.attempts.keys())) and
      retractionOf.keys().exists(m => retractionOf.get(m).in(basisIn(gate, t)))
    )
  pure val maxSteps_witnessMinusAfterReleaseKeepsEffectIntact = 65

  // REQ-2
  val witnessUnsupportedOnlineClosesTicket =
    SRC.in(reg.live.keys()) and
    CAP.in(reg.live.get(SRC).keys()) and
    reg.live.get(SRC).get(CAP) == Reg::CapVerdict_Unsupported and
    gate.tickets.keys().exists(t => closedFor(t, Gate::CloseReason_Unsupported))
  pure val maxSteps_witnessUnsupportedOnlineClosesTicket = 45

  // REQ-2
  val witnessUnsupportedAfterPinAbortsAdmission =
    lastCall == NoCall and
    toUnpin.exists(u =>
      isApproved(u._1) and
      u._1.in(toCloseUnsupported) and
      u._2.in(obs.pins.keys()) and
      not(inAdmitOrRelease(u._1))
    )
  pure val maxSteps_witnessUnsupportedAfterPinAbortsAdmission = 60

  // REQ-1
  val witnessTicketWithdrawnBeforeRelease =
    gate.tickets.keys().exists(t => closedFor(t, Gate::CloseReason_Withdrawn))
  pure val maxSteps_witnessTicketWithdrawnBeforeRelease = 40

  // REQ-1
  val witnessTicketExpiredBeforeRelease =
    gate.tickets.keys().exists(t => closedFor(t, Gate::CloseReason_Expired))
  pure val maxSteps_witnessTicketExpiredBeforeRelease = 40

  // REQ-1
  val witnessLateApprovalOnClosedTicketRejected = match lastCall {
    | uta_hub_approvalGate(op) => match op {
        | decideTicket(a) =>
            a.result == Gate::DecideVerdict_TicketClosed and
            not(Gate::isOpen(gate.tickets.get(a.t)))
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessLateApprovalOnClosedTicketRejected = 45

  // REQ-1
  // REQ-2
  val witnessAdmitAbortExpiresUnbarriered = match lastCall {
    | uta_hub_writeBoundary(op) => match op {
        | expireUnbarriered(a) =>
            wb.attempts.get(a.a).stage == Wb::WriteStage_NotSent and
            toUnpin.exists(u =>
              isApproved(u._1) and
              u._2.in(obs.pins.keys()) and
              (not(basisValid(u._1)) or
               evalCap(reg, SRC, CAP) != Reg::CapVerdict_Available)
            )
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessAdmitAbortExpiresUnbarriered = 60

  // REQ-1
  val witnessLaneBlockedDefersSecondTicket = match lastCall {
    | uta_hub_writeBoundary(op) => match op {
        | admitNormal(a) =>
            a.result == Wb::AdmitVerdict_LaneBlocked and
            not(Wb::laneClear(wb.attempts, a.ln)) and
            toUnpin.exists(u => isApproved(u._1) and u._2.in(obs.pins.keys()))
        | _ => false
      }
    | _ => false
  }
  pure val maxSteps_witnessLaneBlockedDefersSecondTicket = 65
}
