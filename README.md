# statemach

A Zig CLI and library for authoring, validating, test-planning, diffing, and visualizing hierarchical and parallel statecharts in `.sm` files.

## Features

- **Static validation (`check`)** — Parses `.sm` statecharts (compound states, parallel regions, final states, `entry`/`exit` actions, guards with `in(...)`, `always` transitions) and catches structural errors, unreachable states, eventless cycles, and non-final dead ends.
- **Deterministic test-plan generation (`tests`)** — Generates test cases covering reachable transitions, guard combinations, parallel regions, action orderings, and invalid-event cases in `text`, `md`, or `json` format.
- **Structural & test-plan diffing (`diff`)** — Compares two `.sm` specs or a working-tree file against a git revision (`--git`) and highlights `NEW`, `MODIFIED`, `REMOVED`, and `unchanged` test cases.
- **Diagram visualization (`viz`)** — Renders `.sm` specs (or stdin `-`) to Mermaid (`stateDiagram-v2`) or D2 diagrams with layout, compact, and docstring options.
- **Agent guide (`skill`)** — Prints the embedded `.sm` language and CLI reference.

## Quick Example

```sm
machine OrderCheckout {
  initial Draft

  state Draft {
    on Submit [has_items] -> Processing / reserve_cart
    on Cancel -> Cancelled
  }

  parallel Processing {
    region Payment {
      initial Pending
      state Pending {
        on Pay [card_valid] -> Paid / charge_card
      }
      final state Paid
    }

    region Inventory {
      initial Checking
      state Checking {
        on StockReserved -> Reserved
      }
      final state Reserved
    }

    always [in(Payment.Paid) && in(Inventory.Reserved)] -> Completed / emit_receipt
  }

  final state Completed
  final state Cancelled
}
```

## Requirements

- [Zig](https://ziglang.org/) `0.17.1`

## Build & Test

```sh
zig build
zig build test
```

The built binary is placed at `./zig-out/bin/statemach`.

## CLI Usage

```sh
statemach check <file.sm> [--format text|json]
statemach tests <file.sm> [--format text|md|json] [--no-invalid]
statemach diff <old.sm> <new.sm> [--format text|md|json]
statemach diff --git [rev] <file.sm> [--format text|md|json]
statemach viz <file.sm|-> [--format mermaid|d2] [--direction td|lr] [--layout dagre|elk|...] [--compact] [--docs]
statemach skill
```

## Examples & Editor Support

- [Order Checkout example](examples/order_checkout.sm) — Minimal hierarchical/parallel e-commerce checkout spec.
- [Release Pipeline example](examples/release_pipeline/README.md) — 42-state CI/CD statechart paired with a Python implementation and conformance tests driven by `statemach tests --format json`.
- [VS Code extension](editors/vscode/README.md) — Syntax highlighting and live Mermaid statechart preview for `.sm` files.

## License

MIT — see [LICENSE](LICENSE).
