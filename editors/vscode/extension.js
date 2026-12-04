const vscode = require("vscode");
const { spawn } = require("child_process");
const crypto = require("crypto");
const path = require("path");

const DEBOUNCE_MS = 300;
const MERMAID_ESM_URL = "https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs";
const MERMAID_ELK_ESM_URL = "https://cdn.jsdelivr.net/npm/@mermaid-js/layout-elk@0/dist/mermaid-layout-elk.esm.min.mjs";
const VALID_LAYOUTS = new Set([
  "dagre",
  "elk",
  "elk.layered",
  "elk.stress",
  "elk.force",
  "elk.mrtree",
  "elk.radial",
]);

function normalizeLayout(val) {
  return typeof val === "string" && VALID_LAYOUTS.has(val) ? val : "dagre";
}

function isSmDocument(doc) {
  return Boolean(doc && (doc.languageId === "statemach" || doc.fileName.endsWith(".sm")));
}

function getBinaryPath() {
  const cfg = vscode.workspace.getConfiguration("statemach");
  const raw = cfg.get("binaryPath", "statemach");
  return typeof raw === "string" && raw.trim().length > 0 ? raw.trim() : "statemach";
}

function runStatemachViz(sourceText, options) {
  return new Promise((resolve) => {
    const bin = getBinaryPath();
    const args = [
      "viz",
      "-",
      "--format",
      "mermaid",
      "--direction",
      options.direction === "lr" ? "lr" : "td",
    ];
    if (options.layout && options.layout !== "dagre") {
      args.push("--layout", normalizeLayout(options.layout));
    }
    if (options.compact) args.push("--compact");
    if (options.docs) args.push("--docs");

    let child;
    try {
      child = spawn(bin, args, { stdio: ["pipe", "pipe", "pipe"] });
    } catch (err) {
      resolve({ ok: false, errorType: "spawn", message: err.message, binary: bin });
      return;
    }

    let stdout = "";
    let stderr = "";
    let settled = false;

    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });

    child.on("error", (err) => {
      if (settled) return;
      settled = true;
      resolve({
        ok: false,
        errorType: err.code === "ENOENT" ? "enoent" : "spawn",
        message: err.message,
        binary: bin,
      });
    });

    child.on("close", (code) => {
      if (settled) return;
      settled = true;
      if (code === 0) {
        resolve({ ok: true, mermaid: stdout });
      } else {
        resolve({
          ok: false,
          errorType: "diagnostic",
          message: stderr.trim() || `statemach exited with code ${code}`,
        });
      }
    });

    child.stdin.on("error", () => {});
    child.stdin.end(sourceText, "utf8");
  });
}

function buildWebviewHtml(nonce) {
  const csp = [
    "default-src 'none'",
    `script-src 'nonce-${nonce}' https://cdn.jsdelivr.net`,
    "style-src 'unsafe-inline'",
    "img-src data:",
    "connect-src https://cdn.jsdelivr.net",
  ].join("; ");

  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta http-equiv="Content-Security-Policy" content="${csp}" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Statemach Preview</title>
  <style>
    :root {
      --bar-bg: var(--vscode-editorGroupHeader-tabsBackground, rgba(128, 128, 128, 0.1));
      --bar-border: var(--vscode-panel-border, rgba(128, 128, 128, 0.25));
      --btn-bg: var(--vscode-button-secondaryBackground, rgba(128, 128, 128, 0.2));
      --btn-fg: var(--vscode-button-secondaryForeground, inherit);
      --btn-active-bg: var(--vscode-button-background, #0e639c);
      --btn-active-fg: var(--vscode-button-foreground, #ffffff);
      --err-bg: var(--vscode-inputValidation-errorBackground, rgba(190, 17, 0, 0.15));
      --err-border: var(--vscode-inputValidation-errorBorder, #be1100);
      --warn-bg: var(--vscode-inputValidation-warningBackground, rgba(184, 149, 0, 0.15));
      --warn-border: var(--vscode-inputValidation-warningBorder, #b89500);
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      padding: 0;
      width: 100%;
      height: 100%;
      overflow: hidden;
      display: flex;
      flex-direction: column;
      background: var(--vscode-editor-background);
      color: var(--vscode-editor-foreground);
      font-family: var(--vscode-font-family, system-ui, sans-serif);
      font-size: 13px;
    }
    .toolbar {
      display: flex;
      align-items: center;
      gap: 6px;
      flex-wrap: wrap;
      padding: 6px 10px;
      background: var(--bar-bg);
      border-bottom: 1px solid var(--bar-border);
      user-select: none;
      z-index: 2;
    }
    .toolbar-group {
      display: inline-flex;
      align-items: center;
      gap: 4px;
    }
    .spacer { flex: 1; }
    .file-label {
      opacity: 0.75;
      font-size: 12px;
      overflow: hidden;
      text-overflow: ellipsis;
      white-space: nowrap;
      max-width: 240px;
    }
    button, select {
      border: 1px solid var(--bar-border);
      background: var(--btn-bg);
      color: var(--btn-fg);
      border-radius: 4px;
      padding: 3px 9px;
      font-size: 12px;
      cursor: pointer;
      line-height: 1.4;
    }
    select {
      padding: 3px 6px;
      background: var(--vscode-dropdown-background, var(--btn-bg));
      color: var(--vscode-dropdown-foreground, var(--btn-fg));
    }
    button:hover, select:hover { opacity: 0.9; }
    button.active {
      background: var(--btn-active-bg);
      color: var(--btn-active-fg);
      border-color: transparent;
    }
    .banner {
      display: none;
      padding: 8px 12px;
      font-family: var(--vscode-editor-font-family, monospace);
      font-size: 12px;
      white-space: pre-wrap;
      word-break: break-word;
      border-bottom: 1px solid var(--err-border);
      background: var(--err-bg);
      max-height: 180px;
      overflow: auto;
    }
    .banner.visible { display: block; }
    .banner.offline {
      background: var(--warn-bg);
      border-bottom-color: var(--warn-border);
    }
    .viewport {
      position: relative;
      flex: 1;
      overflow: hidden;
      cursor: grab;
    }
    .viewport.dragging { cursor: grabbing; }
    .canvas {
      position: absolute;
      top: 0;
      left: 0;
      transform-origin: 0 0;
      padding: 24px;
      min-width: 100%;
      min-height: 100%;
      display: flex;
      align-items: center;
      justify-content: center;
    }
    .canvas svg {
      max-width: none !important;
      height: auto;
    }
    .raw-fallback {
      display: none;
      margin: 16px;
      padding: 12px;
      border: 1px solid var(--bar-border);
      border-radius: 6px;
      background: var(--bar-bg);
      font-family: var(--vscode-editor-font-family, monospace);
      font-size: 12px;
      white-space: pre;
      overflow: auto;
      flex: 1;
      user-select: text;
    }
    .raw-fallback.visible { display: block; }
    .zoom-readout {
      font-size: 11px;
      opacity: 0.8;
      min-width: 42px;
      text-align: center;
    }
  </style>
</head>
<body>
  <div class="toolbar">
    <div class="toolbar-group">
      <button id="btn-dir" title="Toggle layout direction (TD / LR)">TD</button>
      <select id="sel-layout" title="Mermaid layout engine">
        <option value="dagre">Layout: Dagre</option>
        <option value="elk">Layout: ELK</option>
        <option value="elk.layered">Layout: ELK Layered</option>
        <option value="elk.stress">Layout: ELK Stress</option>
        <option value="elk.force">Layout: ELK Force</option>
        <option value="elk.mrtree">Layout: ELK Tree</option>
        <option value="elk.radial">Layout: ELK Radial</option>
      </select>
      <button id="btn-compact" title="Hide entry/exit, actions, and internal transitions">Compact</button>
      <button id="btn-docs" title="Include state and transition docstrings">Docs</button>
    </div>
    <span class="file-label" id="file-label"></span>
    <span class="spacer"></span>
    <div class="toolbar-group">
      <button id="btn-zoom-out" title="Zoom out">-</button>
      <span class="zoom-readout" id="zoom-readout">100%</span>
      <button id="btn-zoom-in" title="Zoom in">+</button>
      <button id="btn-zoom-reset" title="Reset pan and zoom">Reset</button>
    </div>
  </div>
  <div id="banner" class="banner"></div>
  <div id="viewport" class="viewport">
    <div id="canvas" class="canvas"></div>
  </div>
  <pre id="raw-fallback" class="raw-fallback"></pre>

  <script nonce="${nonce}">
    (function () {
      const vscode = acquireVsCodeApi();

      const btnDir = document.getElementById("btn-dir");
      const selLayout = document.getElementById("sel-layout");
      const btnCompact = document.getElementById("btn-compact");
      const btnDocs = document.getElementById("btn-docs");
      const btnZoomIn = document.getElementById("btn-zoom-in");
      const btnZoomOut = document.getElementById("btn-zoom-out");
      const btnZoomReset = document.getElementById("btn-zoom-reset");
      const zoomReadout = document.getElementById("zoom-readout");
      const fileLabel = document.getElementById("file-label");
      const banner = document.getElementById("banner");
      const viewport = document.getElementById("viewport");
      const canvas = document.getElementById("canvas");
      const rawFallback = document.getElementById("raw-fallback");

      let state = { direction: "td", layout: "dagre", compact: false, docs: false };
      let lastMermaid = "";
      let mermaidApi = null;
      let mermaidOffline = false;
      let mermaidReady = false;
      let elkReady = false;
      let elkError = "";
      let renderCounter = 0;

      let scale = 1;
      let panX = 0;
      let panY = 0;
      let isDragging = false;
      let dragStartX = 0;
      let dragStartY = 0;

      function applyTransform() {
        canvas.style.transform = "translate(" + panX + "px, " + panY + "px) scale(" + scale + ")";
        zoomReadout.textContent = Math.round(scale * 100) + "%";
      }

      function resetView() {
        scale = 1;
        panX = 0;
        panY = 0;
        applyTransform();
      }

      function zoomAt(factor, clientX, clientY) {
        const rect = viewport.getBoundingClientRect();
        const cx = (clientX !== undefined ? clientX : rect.left + rect.width / 2) - rect.left;
        const cy = (clientY !== undefined ? clientY : rect.top + rect.height / 2) - rect.top;
        const nextScale = Math.min(4, Math.max(0.2, scale * factor));
        const ratio = nextScale / scale;
        panX = cx - (cx - panX) * ratio;
        panY = cy - (cy - panY) * ratio;
        scale = nextScale;
        applyTransform();
      }

      viewport.addEventListener("wheel", (e) => {
        e.preventDefault();
        const factor = e.deltaY < 0 ? 1.12 : 1 / 1.12;
        zoomAt(factor, e.clientX, e.clientY);
      }, { passive: false });

      viewport.addEventListener("mousedown", (e) => {
        if (e.button !== 0) return;
        isDragging = true;
        dragStartX = e.clientX - panX;
        dragStartY = e.clientY - panY;
        viewport.classList.add("dragging");
      });

      window.addEventListener("mousemove", (e) => {
        if (!isDragging) return;
        panX = e.clientX - dragStartX;
        panY = e.clientY - dragStartY;
        applyTransform();
      });

      window.addEventListener("mouseup", () => {
        if (!isDragging) return;
        isDragging = false;
        viewport.classList.remove("dragging");
      });

      viewport.addEventListener("dblclick", resetView);
      btnZoomIn.addEventListener("click", () => zoomAt(1.2));
      btnZoomOut.addEventListener("click", () => zoomAt(1 / 1.2));
      btnZoomReset.addEventListener("click", resetView);

      function syncToolbar() {
        btnDir.textContent = state.direction === "lr" ? "LR" : "TD";
        selLayout.value = state.layout || "dagre";
        btnCompact.classList.toggle("active", state.compact);
        btnDocs.classList.toggle("active", state.docs);
      }

      function sendOptions() {
        syncToolbar();
        vscode.postMessage({ type: "setOptions", options: state });
      }

      btnDir.addEventListener("click", () => {
        state.direction = state.direction === "td" ? "lr" : "td";
        sendOptions();
      });
      selLayout.addEventListener("change", () => {
        state.layout = selLayout.value;
        sendOptions();
      });
      btnCompact.addEventListener("click", () => {
        state.compact = !state.compact;
        sendOptions();
      });
      btnDocs.addEventListener("click", () => {
        state.docs = !state.docs;
        sendOptions();
      });

      function currentTheme() {
        const cls = document.body.classList;
        return cls.contains("vscode-dark") || cls.contains("vscode-high-contrast") ? "dark" : "default";
      }

      function initMermaid() {
        if (!mermaidApi) return false;
        mermaidApi.initialize({
          startOnLoad: false,
          securityLevel: "strict",
          theme: currentTheme(),
        });
        mermaidReady = true;
        return true;
      }

      function showBanner(msg, isOffline) {
        if (!msg) {
          banner.className = "banner";
          banner.textContent = "";
          return;
        }
        banner.textContent = msg;
        banner.className = isOffline ? "banner visible offline" : "banner visible";
      }

      async function renderDiagram(source) {
        lastMermaid = source;
        if (mermaidOffline) {
          viewport.style.display = "none";
          rawFallback.textContent = source;
          rawFallback.classList.add("visible");
          showBanner(
            "Unable to load Mermaid from CDN (offline or blocked). Showing raw Mermaid source below.",
            true
          );
          return;
        }
        if (!mermaidReady && !initMermaid()) return;
        if (state.layout && state.layout !== "dagre" && !elkReady) {
          showBanner(
            "ELK layout plugin failed to load from CDN" + (elkError ? ": " + elkError : "."),
            true
          );
          return;
        }

        viewport.style.display = "block";
        rawFallback.classList.remove("visible");

        try {
          renderCounter += 1;
          const id = "sm-diagram-" + renderCounter;
          const result = await mermaidApi.render(id, source);
          canvas.innerHTML = result.svg;
          if (typeof result.bindFunctions === "function") {
            result.bindFunctions(canvas);
          }
        } catch (err) {
          showBanner("Mermaid render error: " + (err && err.message ? err.message : String(err)), false);
        }
      }

      window.addEventListener("message", (event) => {
        const msg = event.data;
        if (!msg) return;
        if (msg.type === "update") {
          if (msg.options) {
            state = msg.options;
            syncToolbar();
          }
          if (typeof msg.fileName === "string") {
            fileLabel.textContent = msg.fileName;
          }
          if (msg.ok) {
            showBanner("", false);
            renderDiagram(msg.mermaid);
          } else {
            showBanner(msg.message, false);
          }
        }
      });

      const observer = new MutationObserver(() => {
        if (mermaidReady && lastMermaid) {
          initMermaid();
          renderDiagram(lastMermaid);
        }
      });
      observer.observe(document.body, { attributes: true, attributeFilter: ["class"] });

      (async function loadMermaid() {
        try {
          const mod = await import("${MERMAID_ESM_URL}");
          mermaidApi = mod.default || mod;
          try {
            const elkMod = await import("${MERMAID_ELK_ESM_URL}");
            const elkLayouts = elkMod.default || elkMod;
            if (elkLayouts && typeof mermaidApi.registerLayoutLoaders === "function") {
              mermaidApi.registerLayoutLoaders(elkLayouts);
              elkReady = true;
            }
          } catch (elkErr) {
            elkReady = false;
            elkError = elkErr && elkErr.message ? elkErr.message : String(elkErr);
          }
          mermaidOffline = false;
          initMermaid();
          if (lastMermaid) renderDiagram(lastMermaid);
        } catch (_err) {
          mermaidOffline = true;
          if (lastMermaid) renderDiagram(lastMermaid);
          else {
            showBanner(
              "Unable to load Mermaid from CDN (offline or blocked). Check your network connection to render diagrams.",
              true
            );
          }
        }
      })();

      syncToolbar();
      vscode.postMessage({ type: "ready" });
    })();
  </script>
</body>
</html>`;
}

function activate(context) {
  let panel = null;
  let trackedDoc = null;
  let debounceTimer = null;
  let requestSeq = 0;
  let options = { direction: "td", layout: "dagre", compact: false, docs: false };

  function updatePanelTitle() {
    if (!panel) return;
    panel.title = trackedDoc
      ? `Preview ${path.basename(trackedDoc.fileName)}`
      : "Statemach Preview";
  }

  async function refreshPreview() {
    if (!panel || !trackedDoc) return;
    const seq = ++requestSeq;
    const sourceText = trackedDoc.getText();
    const fileName = path.basename(trackedDoc.fileName);

    const res = await runStatemachViz(sourceText, options);
    if (!panel || seq !== requestSeq) return;

    if (res.ok) {
      panel.webview.postMessage({
        type: "update",
        ok: true,
        fileName,
        mermaid: res.mermaid,
        options,
      });
    } else if (res.errorType === "enoent") {
      panel.webview.postMessage({
        type: "update",
        ok: false,
        fileName,
        options,
        message:
          `Could not execute '${res.binary}'. Install 'statemach' on your PATH or configure "statemach.binaryPath" in VS Code settings.`,
      });
    } else {
      panel.webview.postMessage({
        type: "update",
        ok: false,
        fileName,
        options,
        message: res.message,
      });
    }
  }

  function scheduleRefresh() {
    if (debounceTimer) clearTimeout(debounceTimer);
    debounceTimer = setTimeout(() => {
      debounceTimer = null;
      refreshPreview();
    }, DEBOUNCE_MS);
  }

  function ensurePanel(doc) {
    trackedDoc = doc;
    if (panel) {
      updatePanelTitle();
      panel.reveal(vscode.ViewColumn.Beside, true);
      refreshPreview();
      return;
    }

    const nonce = crypto.randomBytes(16).toString("hex");
    panel = vscode.window.createWebviewPanel(
      "statemachPreview",
      `Preview ${path.basename(doc.fileName)}`,
      vscode.ViewColumn.Beside,
      {
        enableScripts: true,
        retainContextWhenHidden: true,
      }
    );
    panel.webview.html = buildWebviewHtml(nonce);

    panel.webview.onDidReceiveMessage((msg) => {
      if (!msg) return;
      if (msg.type === "ready") {
        refreshPreview();
      } else if (msg.type === "setOptions" && msg.options) {
        options = {
          direction: msg.options.direction === "lr" ? "lr" : "td",
          layout: normalizeLayout(msg.options.layout),
          compact: Boolean(msg.options.compact),
          docs: Boolean(msg.options.docs),
        };
        refreshPreview();
      }
    });

    panel.onDidDispose(() => {
      if (debounceTimer) {
        clearTimeout(debounceTimer);
        debounceTimer = null;
      }
      panel = null;
    });
  }

  context.subscriptions.push(
    vscode.commands.registerCommand("statemach.openPreview", () => {
      const editor = vscode.window.activeTextEditor;
      if (editor && isSmDocument(editor.document)) {
        ensurePanel(editor.document);
      } else if (trackedDoc) {
        ensurePanel(trackedDoc);
      } else {
        vscode.window.showInformationMessage("Open a .sm statechart file to preview it.");
      }
    }),

    vscode.window.onDidChangeActiveTextEditor((editor) => {
      if (panel && editor && isSmDocument(editor.document)) {
        trackedDoc = editor.document;
        updatePanelTitle();
        refreshPreview();
      }
    }),

    vscode.workspace.onDidChangeTextDocument((event) => {
      if (panel && trackedDoc && event.document.uri.toString() === trackedDoc.uri.toString()) {
        scheduleRefresh();
      }
    }),

    vscode.workspace.onDidSaveTextDocument((doc) => {
      if (panel && trackedDoc && doc.uri.toString() === trackedDoc.uri.toString()) {
        if (debounceTimer) {
          clearTimeout(debounceTimer);
          debounceTimer = null;
        }
        refreshPreview();
      }
    }),

    vscode.workspace.onDidChangeConfiguration((event) => {
      if (panel && event.affectsConfiguration("statemach.binaryPath")) {
        refreshPreview();
      }
    })
  );
}

function deactivate() {}

module.exports = { activate, deactivate };
