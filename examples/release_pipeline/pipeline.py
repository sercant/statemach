"""Data-oriented Python implementation of the ReleasePipeline statechart.

Models the state hierarchy and transition table from `release_pipeline.sm` using
flat immutable tables and pure step functions. Side effects are recorded in both
an ordered action log (for conformance verification against `statemach tests`)
and domain state fields (commit count, traffic percentage, audit log, etc.).
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Literal

StateKind = Literal["root", "atomic", "compound", "parallel", "final"]
ActionPhase = Literal["exit", "transition", "entry"]
GuardFn = Callable[[frozenset[str], dict[str, bool]], bool]


@dataclass(frozen=True, slots=True)
class StateDef:
    id: str
    parent: str | None
    kind: StateKind
    initial: str | None = None
    children: tuple[str, ...] = ()
    entry_actions: tuple[str, ...] = ()
    exit_actions: tuple[str, ...] = ()


@dataclass(frozen=True, slots=True)
class TransitionDef:
    source: str
    event: str | None  # None represents an `always` transition.
    target: str | None  # None represents an internal transition.
    guard: GuardFn | None = None
    actions: tuple[str, ...] = ()


@dataclass(frozen=True, slots=True)
class ActionRecord:
    phase: ActionPhase
    name: str


@dataclass(slots=True)
class ReleaseContext:
    release_id: str = "rel-001"
    commits: int = 0
    ci_timer_running: bool = False
    canary_dashboard_active: bool = False
    rollback_timer_running: bool = False
    traffic_percent: int = 0
    production_live: bool = False
    audit_log: list[str] = field(default_factory=list)


@dataclass(slots=True)
class PipelineInstance:
    active: set[str]
    ctx: ReleaseContext
    last_actions: list[ActionRecord] = field(default_factory=list)


# Flat state table ordered in document order (matching release_pipeline.sm).
STATES: tuple[StateDef, ...] = (
    StateDef(
        id="__root__",
        parent=None,
        kind="root",
        initial="Draft",
        children=(
            "Draft",
            "Verification",
            "ReleaseGate",
            "CanaryRollout",
            "Production",
            "Rollback",
            "RolledBack",
            "Cancelled",
        ),
    ),
    StateDef(
        id="Draft",
        parent="__root__",
        kind="atomic",
        entry_actions=("init_release_record",),
    ),
    StateDef(
        id="Verification",
        parent="__root__",
        kind="parallel",
        children=(
            "Verification.Build",
            "Verification.TestSuite",
            "Verification.SecurityScan",
        ),
        entry_actions=("start_ci_timer",),
        exit_actions=("stop_ci_timer",),
    ),
    StateDef(
        id="Verification.Build",
        parent="Verification",
        kind="compound",
        initial="Verification.Build.Queued",
        children=(
            "Verification.Build.Queued",
            "Verification.Build.Compiling",
            "Verification.Build.ArtifactReady",
            "Verification.Build.Failed",
        ),
    ),
    StateDef(
        id="Verification.Build.Queued", parent="Verification.Build", kind="atomic"
    ),
    StateDef(
        id="Verification.Build.Compiling", parent="Verification.Build", kind="atomic"
    ),
    StateDef(
        id="Verification.Build.ArtifactReady", parent="Verification.Build", kind="final"
    ),
    StateDef(
        id="Verification.Build.Failed", parent="Verification.Build", kind="atomic"
    ),
    StateDef(
        id="Verification.TestSuite",
        parent="Verification",
        kind="compound",
        initial="Verification.TestSuite.WaitingForBuild",
        children=(
            "Verification.TestSuite.WaitingForBuild",
            "Verification.TestSuite.Running",
            "Verification.TestSuite.Passed",
            "Verification.TestSuite.Failed",
        ),
    ),
    StateDef(
        id="Verification.TestSuite.WaitingForBuild",
        parent="Verification.TestSuite",
        kind="atomic",
    ),
    StateDef(
        id="Verification.TestSuite.Running",
        parent="Verification.TestSuite",
        kind="compound",
        initial="Verification.TestSuite.Running.Unit",
        children=(
            "Verification.TestSuite.Running.Unit",
            "Verification.TestSuite.Running.Integration",
        ),
    ),
    StateDef(
        id="Verification.TestSuite.Running.Unit",
        parent="Verification.TestSuite.Running",
        kind="atomic",
    ),
    StateDef(
        id="Verification.TestSuite.Running.Integration",
        parent="Verification.TestSuite.Running",
        kind="atomic",
    ),
    StateDef(
        id="Verification.TestSuite.Passed",
        parent="Verification.TestSuite",
        kind="final",
    ),
    StateDef(
        id="Verification.TestSuite.Failed",
        parent="Verification.TestSuite",
        kind="atomic",
    ),
    StateDef(
        id="Verification.SecurityScan",
        parent="Verification",
        kind="compound",
        initial="Verification.SecurityScan.Scanning",
        children=(
            "Verification.SecurityScan.Scanning",
            "Verification.SecurityScan.Clean",
            "Verification.SecurityScan.PolicyBlocked",
        ),
    ),
    StateDef(
        id="Verification.SecurityScan.Scanning",
        parent="Verification.SecurityScan",
        kind="atomic",
    ),
    StateDef(
        id="Verification.SecurityScan.Clean",
        parent="Verification.SecurityScan",
        kind="final",
    ),
    StateDef(
        id="Verification.SecurityScan.PolicyBlocked",
        parent="Verification.SecurityScan",
        kind="atomic",
    ),
    StateDef(
        id="ReleaseGate",
        parent="__root__",
        kind="compound",
        initial="ReleaseGate.Evaluating",
        children=(
            "ReleaseGate.Evaluating",
            "ReleaseGate.PendingApproval",
            "ReleaseGate.Frozen",
            "ReleaseGate.Approved",
        ),
        entry_actions=("enter_release_gate",),
        exit_actions=("leave_release_gate",),
    ),
    StateDef(id="ReleaseGate.Evaluating", parent="ReleaseGate", kind="atomic"),
    StateDef(id="ReleaseGate.PendingApproval", parent="ReleaseGate", kind="atomic"),
    StateDef(id="ReleaseGate.Frozen", parent="ReleaseGate", kind="atomic"),
    StateDef(id="ReleaseGate.Approved", parent="ReleaseGate", kind="atomic"),
    StateDef(
        id="CanaryRollout",
        parent="__root__",
        kind="parallel",
        children=(
            "CanaryRollout.TrafficShift",
            "CanaryRollout.HealthMonitor",
        ),
        entry_actions=("start_canary_dashboard",),
        exit_actions=("stop_canary_dashboard",),
    ),
    StateDef(
        id="CanaryRollout.TrafficShift",
        parent="CanaryRollout",
        kind="compound",
        initial="CanaryRollout.TrafficShift.Canary5",
        children=(
            "CanaryRollout.TrafficShift.Canary5",
            "CanaryRollout.TrafficShift.Canary25",
            "CanaryRollout.TrafficShift.Canary50",
            "CanaryRollout.TrafficShift.FullCanary",
        ),
    ),
    StateDef(
        id="CanaryRollout.TrafficShift.Canary5",
        parent="CanaryRollout.TrafficShift",
        kind="atomic",
    ),
    StateDef(
        id="CanaryRollout.TrafficShift.Canary25",
        parent="CanaryRollout.TrafficShift",
        kind="atomic",
    ),
    StateDef(
        id="CanaryRollout.TrafficShift.Canary50",
        parent="CanaryRollout.TrafficShift",
        kind="atomic",
    ),
    StateDef(
        id="CanaryRollout.TrafficShift.FullCanary",
        parent="CanaryRollout.TrafficShift",
        kind="final",
    ),
    StateDef(
        id="CanaryRollout.HealthMonitor",
        parent="CanaryRollout",
        kind="compound",
        initial="CanaryRollout.HealthMonitor.Observing",
        children=(
            "CanaryRollout.HealthMonitor.Observing",
            "CanaryRollout.HealthMonitor.Healthy",
            "CanaryRollout.HealthMonitor.Degraded",
        ),
    ),
    StateDef(
        id="CanaryRollout.HealthMonitor.Observing",
        parent="CanaryRollout.HealthMonitor",
        kind="atomic",
    ),
    StateDef(
        id="CanaryRollout.HealthMonitor.Healthy",
        parent="CanaryRollout.HealthMonitor",
        kind="final",
    ),
    StateDef(
        id="CanaryRollout.HealthMonitor.Degraded",
        parent="CanaryRollout.HealthMonitor",
        kind="atomic",
    ),
    StateDef(
        id="Production",
        parent="__root__",
        kind="compound",
        initial="Production.Soaking",
        children=("Production.Soaking", "Production.Released"),
        entry_actions=("notify_prod_live",),
    ),
    StateDef(id="Production.Soaking", parent="Production", kind="atomic"),
    StateDef(id="Production.Released", parent="Production", kind="final"),
    StateDef(
        id="Rollback",
        parent="__root__",
        kind="compound",
        initial="Rollback.Draining",
        children=("Rollback.Draining", "Rollback.Restoring", "Rollback.RollbackFailed"),
        entry_actions=("start_rollback_timer",),
        exit_actions=("stop_rollback_timer",),
    ),
    StateDef(id="Rollback.Draining", parent="Rollback", kind="atomic"),
    StateDef(id="Rollback.Restoring", parent="Rollback", kind="atomic"),
    StateDef(id="Rollback.RollbackFailed", parent="Rollback", kind="atomic"),
    StateDef(
        id="RolledBack",
        parent="__root__",
        kind="final",
        entry_actions=("post_incident_summary",),
    ),
    StateDef(
        id="Cancelled",
        parent="__root__",
        kind="final",
        entry_actions=("cleanup_release_resources",),
    ),
)

STATE_BY_ID: dict[str, StateDef] = {s.id: s for s in STATES}
STATE_ORDER: dict[str, int] = {s.id: idx for idx, s in enumerate(STATES)}


def _pred(name: str) -> GuardFn:
    return lambda _active, env: bool(env.get(name, False))


def _in_state(state_id: str) -> GuardFn:
    return lambda active, _env: state_id in active


def _not(fn: GuardFn) -> GuardFn:
    return lambda active, env: not fn(active, env)


def _and(*fns: GuardFn) -> GuardFn:
    return lambda active, env: all(fn(active, env) for fn in fns)


# Flat transition table ordered in document order (matching release_pipeline.sm).
TRANSITIONS: tuple[TransitionDef, ...] = (
    # Draft
    TransitionDef("Draft", "AddCommit", None, None, ("record_commit",)),
    TransitionDef(
        "Draft", "Submit", "Verification", _pred("has_changes"), ("snapshot_manifest",)
    ),
    TransitionDef("Draft", "Cancel", "Cancelled", None, ("archive_draft",)),
    # Verification.Build
    TransitionDef(
        "Verification.Build.Queued",
        "RunnerAssigned",
        "Verification.Build.Compiling",
        None,
        ("allocate_runner",),
    ),
    TransitionDef(
        "Verification.Build.Compiling",
        "BuildSucceeded",
        "Verification.Build.ArtifactReady",
        None,
        ("publish_artifact",),
    ),
    TransitionDef(
        "Verification.Build.Compiling",
        "BuildFailed",
        "Verification.Build.Failed",
        None,
        ("collect_build_logs",),
    ),
    TransitionDef(
        "Verification.Build.Failed",
        "RetryBuild",
        "Verification.Build.Queued",
        None,
        ("clear_build_cache",),
    ),
    # Verification.TestSuite
    TransitionDef(
        "Verification.TestSuite.WaitingForBuild",
        None,
        "Verification.TestSuite.Running",
        _in_state("Verification.Build.ArtifactReady"),
        ("start_test_runners",),
    ),
    TransitionDef(
        "Verification.TestSuite.Running.Unit",
        "UnitPassed",
        "Verification.TestSuite.Running.Integration",
        None,
        ("archive_unit_report",),
    ),
    TransitionDef(
        "Verification.TestSuite.Running.Unit",
        "UnitFailed",
        "Verification.TestSuite.Failed",
        None,
        ("collect_test_logs",),
    ),
    TransitionDef(
        "Verification.TestSuite.Running.Integration",
        "IntegrationPassed",
        "Verification.TestSuite.Passed",
        None,
        ("archive_integration_report",),
    ),
    TransitionDef(
        "Verification.TestSuite.Running.Integration",
        "IntegrationFailed",
        "Verification.TestSuite.Failed",
        None,
        ("collect_test_logs",),
    ),
    TransitionDef(
        "Verification.TestSuite.Failed",
        "RetryTests",
        "Verification.TestSuite.Running",
        _in_state("Verification.Build.ArtifactReady"),
        ("reset_test_env",),
    ),
    # Verification.SecurityScan
    TransitionDef(
        "Verification.SecurityScan.Scanning",
        "ScanClean",
        "Verification.SecurityScan.Clean",
        None,
        ("sign_attestation",),
    ),
    TransitionDef(
        "Verification.SecurityScan.Scanning",
        "VulnerabilityFound",
        "Verification.SecurityScan.PolicyBlocked",
        None,
        ("open_security_ticket",),
    ),
    TransitionDef(
        "Verification.SecurityScan.PolicyBlocked",
        "WaiverApproved",
        "Verification.SecurityScan.Clean",
        _pred("security_lead_ok"),
        ("log_security_waiver",),
    ),
    TransitionDef(
        "Verification.SecurityScan.PolicyBlocked",
        "Rescan",
        "Verification.SecurityScan.Scanning",
        None,
        ("refresh_advisory_db",),
    ),
    # Verification (parallel)
    TransitionDef(
        "Verification",
        None,
        "ReleaseGate",
        _and(
            _in_state("Verification.Build.ArtifactReady"),
            _in_state("Verification.TestSuite.Passed"),
            _in_state("Verification.SecurityScan.Clean"),
        ),
        ("mark_ci_green",),
    ),
    TransitionDef(
        "Verification",
        "Cancel",
        "Cancelled",
        _not(_in_state("Verification.Build.ArtifactReady")),
        ("abort_ci_jobs",),
    ),
    TransitionDef("Verification", "Abort", "Cancelled", None, ("abort_ci_jobs",)),
    # ReleaseGate
    TransitionDef(
        "ReleaseGate.Evaluating",
        None,
        "ReleaseGate.Frozen",
        _and(_pred("freeze_active"), _not(_pred("is_hotfix"))),
        ("notify_freeze",),
    ),
    TransitionDef(
        "ReleaseGate.Evaluating",
        None,
        "ReleaseGate.PendingApproval",
        _and(_pred("freeze_active"), _pred("is_hotfix")),
        ("request_hotfix_review",),
    ),
    TransitionDef(
        "ReleaseGate.Evaluating",
        None,
        "ReleaseGate.PendingApproval",
        _and(_not(_pred("freeze_active")), _pred("requires_approval")),
        ("request_review",),
    ),
    TransitionDef(
        "ReleaseGate.Evaluating",
        None,
        "ReleaseGate.Approved",
        _and(_not(_pred("freeze_active")), _not(_pred("requires_approval"))),
        ("auto_approve",),
    ),
    TransitionDef(
        "ReleaseGate.PendingApproval", "Comment", None, None, ("append_audit_log",)
    ),
    TransitionDef(
        "ReleaseGate.PendingApproval",
        "Approve",
        "ReleaseGate.Approved",
        _pred("approver_authorized"),
        ("record_approval",),
    ),
    TransitionDef(
        "ReleaseGate.PendingApproval",
        "Reject",
        "Cancelled",
        None,
        ("record_rejection",),
    ),
    TransitionDef(
        "ReleaseGate.PendingApproval",
        "FreezeDeclared",
        "ReleaseGate.Frozen",
        _not(_pred("is_hotfix")),
        ("notify_freeze",),
    ),
    TransitionDef(
        "ReleaseGate.Frozen",
        "FreezeLifted",
        "ReleaseGate.Evaluating",
        None,
        ("clear_freeze_notice",),
    ),
    TransitionDef(
        "ReleaseGate.Frozen",
        "EscalateHotfix",
        "ReleaseGate.PendingApproval",
        _pred("is_hotfix"),
        ("request_hotfix_review",),
    ),
    TransitionDef(
        "ReleaseGate.Approved",
        "StartDeploy",
        "CanaryRollout",
        None,
        ("lock_release",),
    ),
    TransitionDef("ReleaseGate", "Cancel", "Cancelled", None, ("release_gate_lock",)),
    # CanaryRollout.TrafficShift
    TransitionDef(
        "CanaryRollout.TrafficShift.Canary5",
        "AdvanceCanary",
        "CanaryRollout.TrafficShift.Canary25",
        _in_state("CanaryRollout.HealthMonitor.Observing"),
        ("shift_traffic_25",),
    ),
    TransitionDef(
        "CanaryRollout.TrafficShift.Canary25",
        "AdvanceCanary",
        "CanaryRollout.TrafficShift.Canary50",
        _in_state("CanaryRollout.HealthMonitor.Observing"),
        ("shift_traffic_50",),
    ),
    TransitionDef(
        "CanaryRollout.TrafficShift.Canary50",
        "AdvanceCanary",
        "CanaryRollout.TrafficShift.FullCanary",
        _in_state("CanaryRollout.HealthMonitor.Observing"),
        ("shift_traffic_100",),
    ),
    # CanaryRollout.HealthMonitor
    TransitionDef(
        "CanaryRollout.HealthMonitor.Observing",
        "MetricsHealthy",
        "CanaryRollout.HealthMonitor.Healthy",
        _pred("slo_met"),
        ("record_slo_pass",),
    ),
    TransitionDef(
        "CanaryRollout.HealthMonitor.Observing",
        "AnomalyDetected",
        "CanaryRollout.HealthMonitor.Degraded",
        None,
        ("raise_canary_alert",),
    ),
    # CanaryRollout (parallel)
    TransitionDef(
        "CanaryRollout",
        None,
        "Production",
        _and(
            _in_state("CanaryRollout.TrafficShift.FullCanary"),
            _in_state("CanaryRollout.HealthMonitor.Healthy"),
        ),
        ("promote_traffic",),
    ),
    TransitionDef(
        "CanaryRollout",
        None,
        "Rollback",
        _in_state("CanaryRollout.HealthMonitor.Degraded"),
        ("trigger_auto_rollback",),
    ),
    TransitionDef("CanaryRollout", "Heartbeat", None, None, ("record_canary_metrics",)),
    TransitionDef(
        "CanaryRollout",
        "ManualRollback",
        "Rollback",
        None,
        ("trigger_manual_rollback",),
    ),
    # Production
    TransitionDef(
        "Production.Soaking", "Heartbeat", None, None, ("record_prod_metrics",)
    ),
    TransitionDef(
        "Production.Soaking",
        "SoakPassed",
        "Production.Released",
        None,
        ("finalize_release",),
    ),
    TransitionDef(
        "Production.Soaking",
        "IncidentDetected",
        "Rollback",
        None,
        ("trigger_incident_rollback",),
    ),
    # Rollback
    TransitionDef(
        "Rollback.Draining",
        "Drained",
        "Rollback.Restoring",
        None,
        ("detach_canary",),
    ),
    TransitionDef(
        "Rollback.Restoring",
        "Restored",
        "RolledBack",
        _pred("health_ok"),
        ("verify_restore",),
    ),
    TransitionDef(
        "Rollback.Restoring",
        "Restored",
        "Rollback.RollbackFailed",
        _not(_pred("health_ok")),
        ("page_oncall",),
    ),
    TransitionDef(
        "Rollback.RollbackFailed",
        "ManualRecover",
        "RolledBack",
        None,
        ("log_manual_recovery",),
    ),
)

TRANSITIONS_BY_SOURCE: dict[str, tuple[int, ...]] = {}
for _s in STATES:
    TRANSITIONS_BY_SOURCE[_s.id] = tuple(
        idx for idx, t in enumerate(TRANSITIONS) if t.source == _s.id
    )


def _depth(state_id: str) -> int:
    d = 0
    cur = STATE_BY_ID[state_id].parent
    while cur is not None:
        d += 1
        cur = STATE_BY_ID[cur].parent
    return d


def _is_ancestor(ancestor: str, node: str) -> bool:
    cur = STATE_BY_ID[node].parent
    while cur is not None:
        if cur == ancestor:
            return True
        cur = STATE_BY_ID[cur].parent
    return False


def _proper_lca(a: str, b: str) -> str:
    # Proper LCA is strictly above both `a` and `b` (matches SCXML / statemach).
    ancestors: set[str] = set()
    cur = STATE_BY_ID[a].parent
    while cur is not None:
        ancestors.add(cur)
        cur = STATE_BY_ID[cur].parent
    cur = STATE_BY_ID[b].parent
    while cur is not None:
        if cur in ancestors:
            return cur
        cur = STATE_BY_ID[cur].parent
    return "__root__"


def _apply_action(
    ctx: ReleaseContext, phase: ActionPhase, name: str, log: list[ActionRecord]
) -> None:
    log.append(ActionRecord(phase=phase, name=name))
    ctx.audit_log.append(f"{phase}:{name}")
    if name == "record_commit":
        ctx.commits += 1
    elif name == "start_ci_timer":
        ctx.ci_timer_running = True
    elif name == "stop_ci_timer":
        ctx.ci_timer_running = False
    elif name == "start_canary_dashboard":
        ctx.canary_dashboard_active = True
        ctx.traffic_percent = 5
    elif name == "stop_canary_dashboard":
        ctx.canary_dashboard_active = False
    elif name == "shift_traffic_25":
        ctx.traffic_percent = 25
    elif name == "shift_traffic_50":
        ctx.traffic_percent = 50
    elif name in ("shift_traffic_100", "promote_traffic"):
        ctx.traffic_percent = 100
    elif name == "notify_prod_live":
        ctx.production_live = True
    elif name == "start_rollback_timer":
        ctx.rollback_timer_running = True
    elif name == "stop_rollback_timer":
        ctx.rollback_timer_running = False
    elif name in ("verify_restore", "log_manual_recovery"):
        ctx.production_live = False
        ctx.traffic_percent = 0


def active_leaves(instance: PipelineInstance) -> list[str]:
    leaves = [
        sid for sid in instance.active if STATE_BY_ID[sid].kind in ("atomic", "final")
    ]
    leaves.sort(key=lambda sid: STATE_ORDER[sid])
    return leaves


def _enter_state(
    state_id: str,
    active: set[str],
    ctx: ReleaseContext,
    actions: list[ActionRecord],
) -> None:
    if state_id in active:
        return
    active.add(state_id)
    st = STATE_BY_ID[state_id]
    for act in st.entry_actions:
        _apply_action(ctx, "entry", act, actions)
    if st.kind == "compound":
        assert st.initial is not None
        _enter_state(st.initial, active, ctx, actions)
    elif st.kind == "parallel":
        for region_id in st.children:
            _enter_state(region_id, active, ctx, actions)


def _enter_target_path(
    scope: str,
    target: str,
    active: set[str],
    ctx: ReleaseContext,
    actions: list[ActionRecord],
) -> None:
    # Build path from just below `scope` down to `target`.
    path: list[str] = []
    cur: str | None = target
    while cur is not None and cur != scope:
        path.append(cur)
        cur = STATE_BY_ID[cur].parent
    path.reverse()

    for idx, sid in enumerate(path):
        if sid not in active:
            active.add(sid)
            for act in STATE_BY_ID[sid].entry_actions:
                _apply_action(ctx, "entry", act, actions)
        st = STATE_BY_ID[sid]
        if idx < len(path) - 1:
            if st.kind == "parallel":
                next_sid = path[idx + 1]
                for region_id in st.children:
                    if region_id != next_sid and region_id not in active:
                        _enter_state(region_id, active, ctx, actions)
        else:
            if st.kind == "compound":
                assert st.initial is not None
                _enter_state(st.initial, active, ctx, actions)
            elif st.kind == "parallel":
                for region_id in st.children:
                    _enter_state(region_id, active, ctx, actions)


def _select_enabled(
    active: set[str],
    event: str | None,
    env: dict[str, bool],
) -> list[int]:
    frozen = frozenset(active)
    leaves = [sid for sid in active if STATE_BY_ID[sid].kind in ("atomic", "final")]
    leaves.sort(key=lambda sid: STATE_ORDER[sid])

    candidates: list[int] = []
    seen: set[int] = set()
    for leaf in leaves:
        cur: str | None = leaf
        while cur is not None:
            matched: int | None = None
            for tid in TRANSITIONS_BY_SOURCE[cur]:
                t = TRANSITIONS[tid]
                if t.event != event:
                    continue
                if t.guard is not None and not t.guard(frozen, env):
                    continue
                matched = tid
                break
            if matched is not None:
                if matched not in seen:
                    seen.add(matched)
                    candidates.append(matched)
                break
            cur = STATE_BY_ID[cur].parent

    candidates.sort(key=lambda tid: (-_depth(TRANSITIONS[tid].source), tid))

    selected: list[int] = []
    for cand in candidates:
        t_cand = TRANSITIONS[cand]
        scope_cand = (
            _proper_lca(t_cand.source, t_cand.target) if t_cand.target else None
        )
        conflict = False
        for acc in selected:
            t_acc = TRANSITIONS[acc]
            scope_acc = (
                _proper_lca(t_acc.source, t_acc.target) if t_acc.target else None
            )
            if _transitions_conflict(
                scope_cand, t_cand.source, scope_acc, t_acc.source
            ):
                conflict = True
                break
        if not conflict:
            selected.append(cand)
    return selected


def _transitions_conflict(
    scope_a: str | None,
    src_a: str,
    scope_b: str | None,
    src_b: str,
) -> bool:
    if scope_a is None and scope_b is None:
        return src_a == src_b
    if scope_a is None:
        assert scope_b is not None
        return _is_ancestor(scope_b, src_a)
    if scope_b is None:
        return _is_ancestor(scope_a, src_b)
    return (
        scope_a == scope_b
        or _is_ancestor(scope_a, scope_b)
        or _is_ancestor(scope_b, scope_a)
    )


def _execute_microstep(
    selected: list[int],
    active: set[str],
    ctx: ReleaseContext,
    actions: list[ActionRecord],
) -> None:
    to_exit: set[str] = set()
    for tid in selected:
        t = TRANSITIONS[tid]
        if t.target is None:
            continue
        scope = _proper_lca(t.source, t.target)
        for sid in active:
            if _is_ancestor(scope, sid):
                to_exit.add(sid)

    exit_list = sorted(to_exit, key=lambda sid: (-_depth(sid), -STATE_ORDER[sid]))
    for sid in exit_list:
        for act in STATE_BY_ID[sid].exit_actions:
            _apply_action(ctx, "exit", act, actions)
        active.discard(sid)

    for tid in selected:
        for act in TRANSITIONS[tid].actions:
            _apply_action(ctx, "transition", act, actions)

    for tid in selected:
        t = TRANSITIONS[tid]
        if t.target is None:
            continue
        scope = _proper_lca(t.source, t.target)
        _enter_target_path(scope, t.target, active, ctx, actions)


def _settle_always(
    active: set[str],
    env: dict[str, bool],
    ctx: ReleaseContext,
    actions: list[ActionRecord],
    max_macrosteps: int = 64,
) -> None:
    for _ in range(max_macrosteps):
        selected = _select_enabled(active, None, env)
        if not selected:
            return
        _execute_microstep(selected, active, ctx, actions)
    raise RuntimeError("macrostep cycle limit exceeded")


def create_pipeline(
    release_id: str = "rel-001",
    env: dict[str, bool] | None = None,
) -> PipelineInstance:
    ctx = ReleaseContext(release_id=release_id)
    active: set[str] = {"__root__"}
    actions: list[ActionRecord] = []
    root_initial = STATE_BY_ID["__root__"].initial
    assert root_initial is not None
    _enter_state(root_initial, active, ctx, actions)
    _settle_always(active, env or {}, ctx, actions)
    return PipelineInstance(active=active, ctx=ctx, last_actions=actions)


def send_event(
    instance: PipelineInstance,
    event: str,
    env: dict[str, bool] | None = None,
) -> bool:
    guard_env = env or {}
    actions: list[ActionRecord] = []
    selected = _select_enabled(instance.active, event, guard_env)
    if not selected:
        instance.last_actions = actions
        return False
    _execute_microstep(selected, instance.active, instance.ctx, actions)
    _settle_always(instance.active, guard_env, instance.ctx, actions)
    instance.last_actions = actions
    return True


def _run_demo() -> None:
    print("=== Scenario 1: Happy-path production release ===")
    p = create_pipeline("rel-2026.12.03")
    steps: list[tuple[str, dict[str, bool]]] = [
        ("AddCommit", {}),
        ("Submit", {"has_changes": True}),
        ("RunnerAssigned", {}),
        ("BuildSucceeded", {}),
        ("UnitPassed", {}),
        ("IntegrationPassed", {}),
        ("ScanClean", {"freeze_active": False, "requires_approval": True}),
        ("Approve", {"approver_authorized": True}),
        ("StartDeploy", {}),
        ("AdvanceCanary", {}),
        ("AdvanceCanary", {}),
        ("AdvanceCanary", {}),
        ("MetricsHealthy", {"slo_met": True}),
        ("SoakPassed", {}),
    ]
    for ev, env in steps:
        fired = send_event(p, ev, env)
        acts = ", ".join(f"{a.phase}:{a.name}" for a in p.last_actions)
        print(f"  {ev:18s} fired={fired} -> {active_leaves(p)}  [{acts}]")
    print(
        f"  final traffic={p.ctx.traffic_percent}% prod_live={p.ctx.production_live}\n"
    )

    print("=== Scenario 2: Canary anomaly triggers automatic rollback ===")
    p2 = create_pipeline("rel-2026.12.04")
    for ev, env in [
        ("Submit", {"has_changes": True}),
        ("RunnerAssigned", {}),
        ("BuildSucceeded", {}),
        ("UnitPassed", {}),
        ("IntegrationPassed", {}),
        ("ScanClean", {"freeze_active": False, "requires_approval": False}),
        ("StartDeploy", {}),
        ("AdvanceCanary", {}),
        ("AnomalyDetected", {}),
        ("Drained", {}),
        ("Restored", {"health_ok": True}),
    ]:
        fired = send_event(p2, ev, env)
        acts = ", ".join(f"{a.phase}:{a.name}" for a in p2.last_actions)
        print(f"  {ev:18s} fired={fired} -> {active_leaves(p2)}  [{acts}]")
    print(
        f"  final traffic={p2.ctx.traffic_percent}% prod_live={p2.ctx.production_live}"
    )


if __name__ == "__main__":
    _run_demo()
