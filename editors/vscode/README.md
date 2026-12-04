# Statemach VS Code Extension

Syntax highlighting, basic language configuration (comments, bracket matching, auto-closing pairs), and live Mermaid statechart preview for `.sm` files.

## Live Preview

Open any `.sm` file and click the **Open Preview to the Side** icon in the editor title bar (or run `Statemach: Open Preview to the Side` from the Command Palette).

- Updates live as you type using `statemach viz -`
- Includes toolbar controls for layout direction (`TD` / `LR`), layout engine (`Dagre` / `ELK` variants), `Compact`, `Docs`, and pan/zoom
- Configure `statemach.binaryPath` in VS Code settings if `statemach` is not on your `PATH`

## Local Install

Download the `.vsix` package from GitHub Releases (or build it locally inside `editors/vscode` with `npx @vscode/vsce package`), then install via the Extensions view (`...` -> **Install from VSIX...**) or CLI:

```bash
code --install-extension statemach-0.1.0.vsix
```

Or symlink this directory into your VS Code extensions folder and reload the window:

```bash
ln -s "$(pwd)/editors/vscode" ~/.vscode/extensions/statemach-0.1.0
```

For Cursor or other VS Code forks, replace `~/.vscode/extensions` with the editor's extensions directory (e.g. `~/.cursor/extensions`).
