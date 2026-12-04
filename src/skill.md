---
name: statemach
description: Author, validate, test-plan, and diff hierarchical/parallel statecharts in `.sm` files using the `statemach` CLI.
---

# statemach

`statemach` parses and validates `.sm` statechart specifications, generates deterministic test plans (including guard branches, parallel regions, and invalid-event cases), and computes structural and test-plan diffs between versions.

## CLI Reference

```
statemach check <file.sm> [--format text|json]
statemach tests <file.sm> [--format text|md|json] [--no-invalid]
statemach diff <old.sm> <new.sm> [--format text|md|json]
statemach diff --git [rev] <file.sm> [--format text|md|json]
statemach viz <file.sm|-> [--format mermaid|d2] [--direction td|lr] [--layout dagre|elk|...] [--compact] [--docs]
statemach skill
```

- `check`: Parse and statically validate `<file.sm>`. Exit `0` when error-free (warnings still exit `0`), `1` on parse/validation/IO error, `2` on invalid usage. Supports `text` and `json` only (`--format md` is invalid).
- `tests`: Validate `<file.sm>` and emit a deterministic test plan covering reachable transitions, guard combinations, parallel regions, and negative (invalid-event) cases. Pass `--no-invalid` to omit negative cases.
- `diff`: Compare two `.sm` files or compare a working-tree file against a git revision (`--git`, defaults to `HEAD`). Reports structural changes and a diff-scoped test plan (`NEW`, `MODIFIED`, `REMOVED`, `unchanged`).
- `viz`: Validate `<file.sm>` (or `-` to read from stdin) and emit a Mermaid `stateDiagram-v2` (default) or D2 diagram to stdout. Supports `--direction td|lr` (default `td`), `--layout dagre|elk|elk.layered|elk.stress|elk.force|elk.mrtree|elk.radial` (Mermaid only, default `dagre`), `--compact` (omit actions, entry/exit, and internal transitions), and `--docs` (include state and transition docstrings).
- `skill`: Print this skill document to stdout.

## `.sm` File Syntax

### Lexical Rules
- Comments: `// line comment` and `/* block comment */`
- Identifiers: `[a-zA-Z_][a-zA-Z0-9_]*`
- Doc strings: Optional single-line `"..."` string literal (supports backslash escapes) after `machine <Name>`, `state <Name>`, `final state <Name>`, `parallel <Name>`, `region <Name>`, or at the end of a transition.

### Machine and States
Every file defines a single `machine`:

```sm
machine OrderCheckout "Optional doc" {
  initial Draft

  state Draft "Atomic state" {
    on UpdateCart / recalculate_totals
    on Submit [has_items] -> Processing / reserve_cart
    on Cancel -> Cancelled
  }

  parallel Processing "Concurrent regions" {
    entry / start_timeout
    exit / clear_timeout

    region Payment {
      initial Pending

      state Pending {
        on Pay [card_valid] -> Paid / charge_card
        on Pay [!card_valid] -> Failed / log_decline
      }

      final state Paid

      state Failed {
        on Retry -> Pending / reset_attempt
      }
    }

    region Inventory {
      initial Checking

      state Checking {
        on StockReserved -> Reserved
        on OutOfStock -> Unavailable / notify_ops
      }

      final state Reserved
      state Unavailable
    }

    always [in(Payment.Paid) && in(Inventory.Reserved)] -> Completed / emit_receipt
    on Cancel [!in(Payment.Paid)] -> Cancelled / release_stock
  }

  final state Completed
  final state Cancelled
}
```

- **Atomic state**: `state Name` or `state Name { ... }` (contains only `entry`, `exit`, `on`, `always`).
- **Compound state**: `state Name { initial Child ... }` — any state with child states; MUST declare `initial <ChildRef>`.
- **Final state**: `final state Name` — terminal state; cannot declare `initial`, child states, or outgoing transitions (may still have `entry` / `exit`).
- **Parallel state**: `parallel Name { region R1 { ... } region R2 { ... } }`
  - Children MUST be declared with `region` (at least one region required).
  - Cannot declare `initial` directly inside `parallel`; each `region` is a compound state and declares its own `initial`.
  - Parallel states may have `entry`, `exit`, `on`, and `always`.

### Entry & Exit Actions
```sm
entry / action_a, action_b
exit / cleanup
```
Actions are comma-separated identifiers.

### Transitions
- **Event transition**:
  `on <Event> [<guard>] -> <TargetRef> / action1, action2 ["doc"]`
  - `[<guard>]`, `-> <TargetRef>`, `/ <actions>`, and `"doc"` are optional, but at least one of `-> <TargetRef>` or `/ <actions>` is required.
  - Omitting `-> <TargetRef>` creates an **internal transition** (executes transition actions without exiting/re-entering the state).
- **Eventless (automatic) transition**:
  `always [<guard>] -> <TargetRef> [/ action1, action2] ["doc"]`
  - MUST specify `-> <TargetRef>`.
  - Fires automatically during a macrostep whenever the source state is active and the guard evaluates true.

### Guards
Supported guard expressions inside `[...]`:
- Opaque boolean predicate: `has_items`
- Active-state check: `in(Payment.Paid)`
- Negation: `!expr`
- Conjunction: `expr1 && expr2`
- Grouping: `(expr)`

There is no `||` operator; express disjunction using separate transitions for the same event.

### State References
Dotted paths (e.g. `Paid`, `Payment.Paid`, `Processing.Payment.Paid`):
- `initial <Ref>` resolves strictly inside the enclosing state's subtree.
- `-> <Ref>` and `in(<Ref>)` resolve relative to the source state, walking up ancestor scopes to the machine root.

## Validation Rules

`statemach check` reports errors (exit `1`) and warnings (exit `0`):

- **Errors**:
  - `syntax_error`: malformed syntax or invalid token
  - `empty_machine`: machine has no states
  - `duplicate_state`: duplicate sibling state names
  - `duplicate_initial`: more than one `initial` in a state
  - `missing_initial`: compound state, region, or machine root with children has no `initial`
  - `invalid_initial`: `initial` target is not a descendant
  - `empty_parallel`: parallel state has no `region` children
  - `final_has_children` / `final_has_transitions`: `final state` contains child states or outgoing transitions
  - `unknown_target`: transition target cannot be resolved
  - `invalid_in_ref`: `in(...)` state reference cannot be resolved
  - `unreachable_state`: state cannot be reached from the machine's initial state
  - `eventless_cycle`: cycle among `always` transitions
- **Warnings**:
  - `non_final_dead_end`: reachable non-final atomic state has no outgoing transitions on itself or any ancestor

## Recommended Agent Workflow

1. Write or update the `.sm` specification.
2. Validate with `statemach check <file.sm> --format json` and fix all errors (and review any `non_final_dead_end` warnings).
3. Generate test cases with `statemach tests <file.sm> --format md` (or `--format json`) to guide implementation and unit tests.
4. After modifying an existing `.sm` file, run `statemach diff --git <file.sm>` to see structural changes and which test cases are `NEW`, `MODIFIED`, or `REMOVED`.
