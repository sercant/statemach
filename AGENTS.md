<!-- generic -->
- Avoid printing file path in grep or ripgrep commands.
- Prefer to se `rtk <cmd>` cli to make outputs token-optimized. e.g. `rtk grep ...`. To bypass it, use `rtk bypass <cmd>`.
<!-- coding -->
- Think before coding: State assumptions explicitly, clarify ambiguities instead of guessing, surface trade-offs, and push back with simpler alternatives.
- Simplicity first: Write the minimum code required. Avoid speculative features, premature abstractions, and unrequested flexibility.
- Surgical changes: Modify only what is strictly necessary to fulfill the request. Match existing style, clean up your own orphaned code, and leave unrelated code untouched.
- Goal-driven execution: Define concrete, testable success criteria upfront. Break multi-step tasks into clear verification checkpoints, and iterate until verified.
- Lint the code after completing your task.
- Keep comments and docstrings concise and self-contained (no references). Don't write justification prose. ONLY add comments to the code where a hacky/tricky thing is done.
- Tests must exercise real behavior that catches regressions.
- Avoid object-oriented programming. Use "data-oriented-design" whenever applicable.
- Use conventional commit messages.
- Zig;
  - Zig language changes quickly so your memory might be wrong. Check the language reference docs or standard library source code (`zig env`) when you face issues.
  - Use `zls` (zig language server) to get diagnostic info while developing.
