# statemach

**Spec-first statecharts for humans and AI agents — validate, visualize, diff, and generate conformance test plans without runtime lock-in.**

## Why `statemach`?

Complex lifecycles — order checkouts, payment flows, CI/CD pipelines, network protocols — break in subtle ways: unreachable states, missing guard branches, silent dead ends, and transitions broken during edits.

- **With AI coding agents**, prose specs are ambiguous and state logic drifts across prompts.
- **With runtime statechart frameworks**, your application code is locked to a specific library and language.
- **With static diagrams**, visuals go stale the moment implementation starts.

`statemach` keeps a concise `.sm` specification as the single source of truth for design reviews, agent constraints, git diffs, and conformance tests.

## What It Is (and Isn't)

`statemach` is a **static specification and verification CLI — not a runtime library**.

You implement the state machine in whatever language and style fits your codebase (data-oriented tables, enums, actors, etc.). `statemach` parses and validates the `.sm` spec, renders diagrams for review, diffs changes against git history, and emits deterministic conformance test plans to verify your implementation.

## Workflow (Humans & AI Agents)

1. **Teach your agent the spec format**
   ```sh
   statemach skill
   ```
   Emits the embedded `.sm` language and CLI guide so AI coding agents (Claude Code, Codex, Cursor, etc.) can author and verify `.sm` specs directly.

2. **Author & visualize**
   Write a `.sm` file and preview it live in the [VS Code extension](editors/vscode/README.md), or render Mermaid / D2 diagrams for docs and PRs:
   ```sh
   statemach viz examples/order_checkout.sm
   ```

3. **Catch structural bugs before writing code**
   ```sh
   statemach check examples/order_checkout.sm
   ```
   Statically checks for syntax errors, unreachable states, `always` cycles, missing `initial` declarations, unresolved targets or `in(...)` references, and non-final dead ends.

4. **Generate deterministic conformance test plans**
   ```sh
   statemach tests examples/order_checkout.sm --format json
   ```
   Emits exhaustive test cases covering reachable transitions, guard combinations, parallel regions, `entry`/`exit`/transition action orderings, and invalid events — ready to drive unit tests in any language.

5. **Review changes with structural & test-scoped diffs**
   ```sh
   statemach diff --git examples/order_checkout.sm
   ```
   Compares your working tree against git history and tags affected test cases as `NEW`, `MODIFIED`, `REMOVED`, or `unchanged`.

## Example

Given [`examples/order_checkout.sm`](examples/order_checkout.sm):

```sm
machine OrderCheckout {
  initial Draft

  state Draft "Order is being assembled by the customer" {
    on UpdateCart / recalculate_totals
    on Submit [has_items] -> Processing / reserve_cart
    on Cancel -> Cancelled
  }

  parallel Processing "Payment and inventory run concurrently" {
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

`statemach viz examples/order_checkout.sm` renders:

```mermaid
stateDiagram-v2
  direction TB
  [*] --> Draft
  state "Draft" as Draft
  Draft : on UpdateCart / recalculate_totals
  state "Processing<br/>entry / start_timeout<br/>exit / clear_timeout" as Processing {
    state "Payment" as Processing_Payment {
      [*] --> Processing_Payment_Pending
      state "Pending" as Processing_Payment_Pending
      state "Paid" as Processing_Payment_Paid
      Processing_Payment_Paid --> [*]
      state "Failed" as Processing_Payment_Failed
      Processing_Payment_Pending --> Processing_Payment_Paid : Pay [card_valid] / charge_card
      Processing_Payment_Pending --> Processing_Payment_Failed : Pay [!card_valid] / log_decline
      Processing_Payment_Failed --> Processing_Payment_Pending : Retry / reset_attempt
    }
    --
    state "Inventory" as Processing_Inventory {
      [*] --> Processing_Inventory_Checking
      state "Checking" as Processing_Inventory_Checking
      state "Reserved" as Processing_Inventory_Reserved
      Processing_Inventory_Reserved --> [*]
      state "Unavailable" as Processing_Inventory_Unavailable
      Processing_Inventory_Checking --> Processing_Inventory_Reserved : StockReserved
      Processing_Inventory_Checking --> Processing_Inventory_Unavailable : OutOfStock / notify_ops
    }
  }
  state "Completed" as Completed
  Completed --> [*]
  state "Cancelled" as Cancelled
  Cancelled --> [*]
  Draft --> Processing : Submit [has_items] / reserve_cart
  Draft --> Cancelled : Cancel
  Processing --> Completed : always [in(Processing.Payment.Paid) && in(Processing.Inventory.Reserved)] / emit_receipt
  Processing --> Cancelled : Cancel [!in(Processing.Payment.Paid)] / release_stock
```

## Quickstart

Requires [Zig](https://ziglang.org/) `0.17.1`.

```sh
zig build
zig build test
```

The compiled binary is written to `./zig-out/bin/statemach`.

### CLI Reference

```sh
statemach check <file.sm> [--format text|json]
statemach tests <file.sm> [--format text|md|json] [--no-invalid]
statemach diff <old.sm> <new.sm> [--format text|md|json]
statemach diff --git [rev] <file.sm> [--format text|md|json]
statemach viz <file.sm|-> [--format mermaid|d2] [--direction td|lr] [--layout dagre|elk|...] [--compact] [--docs]
statemach skill
```

## Examples & Editor Support

- [Order Checkout](examples/order_checkout.sm) — Hierarchical/parallel e-commerce checkout spec.
- [Release Pipeline](examples/release_pipeline/README.md) — 42-state CI/CD statechart paired with a data-oriented Python implementation and 750 conformance tests driven by `statemach tests --format json`.
- [VS Code Extension](editors/vscode/README.md) — Syntax highlighting and live Mermaid statechart preview for `.sm` files.

## License

MIT — see [LICENSE](LICENSE).
