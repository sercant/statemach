# Statemach VS Code Extension

Syntax highlighting and basic language configuration (comments, bracket matching, auto-closing pairs) for `.sm` files.

## Local Install

Install from the packaged `.vsix` via the Extensions view (`...` -> **Install from VSIX...**) or CLI:

```bash
code --install-extension editors/vscode/statemach-0.1.0.vsix
```

Or symlink this directory into your VS Code extensions folder and reload the window:

```bash
ln -s "$(pwd)/editors/vscode" ~/.vscode/extensions/statemach-0.1.0
```

For Cursor or other VS Code forks, replace `~/.vscode/extensions` with the editor's extensions directory (e.g. `~/.cursor/extensions`).
