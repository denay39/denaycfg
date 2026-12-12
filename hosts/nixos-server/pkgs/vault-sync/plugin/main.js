"use strict";

const {
  Menu,
  Modal,
  Notice,
  Platform,
  Plugin,
  PluginSettingTab,
  Setting,
  TFile,
  normalizePath,
  requestUrl,
  setIcon,
} = require("obsidian");

const DEFAULT_SETTINGS = {
  serverUrl: "https://sync.kror.net",
  token: "",
  deviceName: "",
  syncConfigDir: true,
  liveSync: true,
  paused: false,
  debounceMs: 1500,
  ignorePaths: "",
};

const TEXT_EXTENSIONS = new Set([
  "md",
  "txt",
  "canvas",
  "json",
  "css",
  "js",
  "ts",
  "yaml",
  "yml",
  "toml",
  "csv",
  "html",
  "xml",
  "svg",
]);

const MAX_SHADOW_BYTES = 262144;
const MAX_TOTAL_SHADOW_BYTES = 16 * 1024 * 1024;
const MAX_ACTIVITY_ENTRIES = 120;
const SUPPRESS_TTL_MS = 4000;
const SWEEP_INTERVAL_MS = 60000;
const WS_PING_INTERVAL_MS = 25000;
const MAX_RECONCILE_PASSES = 3;

const FALLBACK_SVGS = {
  "refresh-cw-off":
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class="svg-icon"><path d="M21 8L18.74 5.74A9.75 9.75 0 0 0 12 3C11 3 10.03 3.16 9.13 3.47"/><path d="M8 16H3v5"/><path d="M3 12C3 9.51 4 7.26 5.64 5.64"/><path d="m3 16 2.26 2.26A9.75 9.75 0 0 0 12 21c2.49 0 4.74-1 6.36-2.64"/><path d="M21 12c0 1-.16 1.97-.47 2.87"/><path d="M21 3v5h-5"/><path d="M22 22 2 2"/></svg>',
  "refresh-cw":
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class="svg-icon"><path d="M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8"/><path d="M21 3v5h-5"/><path d="M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16"/><path d="M8 16H3v5"/></svg>',
  "check-circle":
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class="svg-icon"><path d="M22 11.08V12a10 10 0 1 1-5.93-9.14"/><polyline points="22 4 12 14.01 9 11.01"/></svg>',
  "pause-circle":
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class="svg-icon"><circle cx="12" cy="12" r="10"/><line x1="10" x2="10" y1="15" y2="9"/><line x1="14" x2="14" y1="15" y2="9"/></svg>',
};

function defaultDeviceName() {
  if (Platform.isIosApp) return "ios";
  if (Platform.isAndroidApp) return "android";
  if (Platform.isMacOS) return "macos";
  if (Platform.isLinux) return "linux";
  if (Platform.isWin) return "windows";
  return Platform.isMobile ? "mobile" : "desktop";
}

function randomHex(byteCount) {
  const bytes = new Uint8Array(byteCount);
  if (globalThis.crypto && globalThis.crypto.getRandomValues) {
    globalThis.crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < byteCount; i++) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

function sha256Fallback(data) {
  const K = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  const bytes = new Uint8Array(data);
  const bitLen = bytes.length * 8;
  const paddedLen = Math.ceil((bytes.length + 9) / 64) * 64;
  const padded = new Uint8Array(paddedLen);
  padded.set(bytes);
  padded[bytes.length] = 0x80;
  const view = new DataView(padded.buffer);
  view.setUint32(paddedLen - 8, Math.floor(bitLen / 0x100000000), false);
  view.setUint32(paddedLen - 4, bitLen >>> 0, false);

  let h0 = 0x6a09e667;
  let h1 = 0xbb67ae85;
  let h2 = 0x3c6ef372;
  let h3 = 0xa54ff53a;
  let h4 = 0x510e527f;
  let h5 = 0x9b05688c;
  let h6 = 0x1f83d9ab;
  let h7 = 0x5be0cd19;
  const w = new Uint32Array(64);
  const rotr = (x, n) => (x >>> n) | (x << (32 - n));

  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let i = 0; i < 16; i++) {
      w[i] = view.getUint32(offset + i * 4, false);
    }
    for (let i = 16; i < 64; i++) {
      const s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      const s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }
    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;
    let f = h5;
    let g = h6;
    let h = h7;
    for (let i = 0; i < 64; i++) {
      const S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + S1 + ch + K[i] + w[i]) >>> 0;
      const S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (S0 + maj) >>> 0;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }
    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
  }
  return [h0, h1, h2, h3, h4, h5, h6, h7]
    .map((v) => v.toString(16).padStart(8, "0"))
    .join("");
}

async function sha256Hex(arrayBuffer) {
  if (globalThis.crypto && globalThis.crypto.subtle) {
    const digest = await globalThis.crypto.subtle.digest("SHA-256", arrayBuffer);
    const bytes = new Uint8Array(digest);
    let out = "";
    for (let i = 0; i < bytes.length; i++) {
      out += bytes[i].toString(16).padStart(2, "0");
    }
    return out;
  }
  return sha256Fallback(arrayBuffer);
}

function isTextPath(relPath) {
  const idx = relPath.lastIndexOf(".");
  if (idx <= 0) return false;
  return TEXT_EXTENSIONS.has(relPath.slice(idx + 1).toLowerCase());
}

function decodeUtf8Strict(arrayBuffer) {
  try {
    const decoder = new TextDecoder("utf-8", { fatal: true });
    return decoder.decode(arrayBuffer);
  } catch (_err) {
    return null;
  }
}

function encodeUtf8(text) {
  const bytes = new TextEncoder().encode(text);
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
}

function computeEditHunks(baseLines, targetLines) {
  const m = baseLines.length;
  const n = targetLines.length;
  if (m * n > 2000000) return null;

  const dp = new Int32Array((m + 1) * (n + 1));
  const stride = n + 1;
  for (let i = m - 1; i >= 0; i--) {
    const rowOff = i * stride;
    const nextOff = (i + 1) * stride;
    for (let j = n - 1; j >= 0; j--) {
      if (baseLines[i] === targetLines[j]) {
        dp[rowOff + j] = dp[nextOff + j + 1] + 1;
      } else {
        const down = dp[nextOff + j];
        const right = dp[rowOff + j + 1];
        dp[rowOff + j] = down >= right ? down : right;
      }
    }
  }

  const matches = [];
  let i = 0;
  let j = 0;
  while (i < m && j < n) {
    if (baseLines[i] === targetLines[j]) {
      matches.push([i, j]);
      i++;
      j++;
    } else if (dp[(i + 1) * stride + j] >= dp[i * stride + j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  matches.push([m, n]);

  const hunks = [];
  let prevB = 0;
  let prevT = 0;
  for (const [bIdx, tIdx] of matches) {
    if (bIdx > prevB || tIdx > prevT) {
      hunks.push({
        start: prevB,
        end: bIdx,
        lines: targetLines.slice(prevT, tIdx),
      });
    }
    prevB = bIdx + 1;
    prevT = tIdx + 1;
  }
  return hunks;
}

function linesEqual(a, b) {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function mergeThreeWay(base, local, remote) {
  if (local === remote) return { ok: true, text: local };
  if (local === base) return { ok: true, text: remote };
  if (remote === base) return { ok: true, text: local };

  const baseLines = base.split("\n");
  const localLines = local.split("\n");
  const remoteLines = remote.split("\n");

  const localHunks = computeEditHunks(baseLines, localLines);
  const remoteHunks = computeEditHunks(baseLines, remoteLines);
  if (!localHunks || !remoteHunks) return { ok: false };

  const out = [];
  let cursor = 0;
  let li = 0;
  let ri = 0;

  while (li < localHunks.length || ri < remoteHunks.length) {
    const lh = li < localHunks.length ? localHunks[li] : null;
    const rh = ri < remoteHunks.length ? remoteHunks[ri] : null;

    if (lh && (!rh || lh.end < rh.start || (lh.end === rh.start && lh.start < lh.end))) {
      for (let k = cursor; k < lh.start; k++) out.push(baseLines[k]);
      out.push(...lh.lines);
      cursor = lh.end;
      li++;
      continue;
    }

    if (rh && (!lh || rh.end < lh.start || (rh.end === lh.start && rh.start < rh.end))) {
      for (let k = cursor; k < rh.start; k++) out.push(baseLines[k]);
      out.push(...rh.lines);
      cursor = rh.end;
      ri++;
      continue;
    }

    if (lh && rh && lh.start === rh.start && lh.end === rh.end && linesEqual(lh.lines, rh.lines)) {
      for (let k = cursor; k < lh.start; k++) out.push(baseLines[k]);
      out.push(...lh.lines);
      cursor = lh.end;
      li++;
      ri++;
      continue;
    }

    return { ok: false };
  }

  for (let k = cursor; k < baseLines.length; k++) out.push(baseLines[k]);
  return { ok: true, text: out.join("\n") };
}

function formatConflictPath(relPath, deviceName) {
  const safeDev = (deviceName || "device").replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 20) || "device";
  const now = new Date();
  const pad = (n) => String(n).padStart(2, "0");
  const stamp =
    `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())} ` +
    `${pad(now.getHours())}-${pad(now.getMinutes())}-${pad(now.getSeconds())}`;
  const slash = relPath.lastIndexOf("/");
  const dir = slash >= 0 ? relPath.slice(0, slash + 1) : "";
  const base = slash >= 0 ? relPath.slice(slash + 1) : relPath;
  const dot = base.lastIndexOf(".");
  if (dot > 0) {
    return `${dir}${base.slice(0, dot)} (conflict ${safeDev} ${stamp})${base.slice(dot)}`;
  }
  return `${dir}${base} (conflict ${safeDev} ${stamp})`;
}

function formatTimeShort(ts) {
  if (!ts) return "never";
  const d = new Date(ts);
  const pad = (n) => String(n).padStart(2, "0");
  return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

function renderStatusIcon(container, iconName) {
  container.empty();
  setIcon(container, iconName);
  if (container.childElementCount === 0 && FALLBACK_SVGS[iconName]) {
    container.innerHTML = FALLBACK_SVGS[iconName];
  }
}

class SyncActivityModal extends Modal {
  constructor(app, plugin) {
    super(app);
    this.plugin = plugin;
  }

  onOpen() {
    this.titleEl.setText("Vault Sync");
    this.render();
  }

  render() {
    const { contentEl } = this;
    contentEl.empty();

    const summary = contentEl.createDiv({ cls: "vault-sync-modal-summary" });
    const left = summary.createDiv();
    const statusRow = left.createDiv({
      cls: `vault-sync-modal-status vault-sync-state-${this.plugin.statusKind}`,
    });
    const iconSpan = statusRow.createSpan();
    renderStatusIcon(iconSpan, this.plugin.statusIconName());
    statusRow.createSpan({ text: this.plugin.statusHeadline() });

    const wsLabel = this.plugin.wsConnected ? "Live connected" : "WebSocket offline";
    const metaText = [
      this.plugin.cleanServerUrl() || "No server URL",
      `seq ${this.plugin.state.lastSeq}`,
      `Last sync: ${formatTimeShort(this.plugin.lastSyncMs)}`,
      wsLabel,
    ].join(" · ");
    left.createDiv({ cls: "vault-sync-modal-meta", text: metaText });

    const actions = contentEl.createDiv({ cls: "vault-sync-modal-actions" });

    const syncBtn = actions.createEl("button", {
      text: this.plugin.syncRunning ? "Syncing…" : "Sync now",
      cls: "mod-cta",
    });
    syncBtn.disabled = this.plugin.syncRunning || !this.plugin.isConfigured();
    syncBtn.addEventListener("click", () => {
      this.plugin.triggerSync("manual", true);
    });

    const pauseBtn = actions.createEl("button", {
      text: this.plugin.settings.paused ? "Resume sync" : "Pause sync",
    });
    pauseBtn.addEventListener("click", async () => {
      await this.plugin.togglePaused();
      this.render();
    });

    const settingsBtn = actions.createEl("button", { text: "Settings" });
    settingsBtn.addEventListener("click", () => {
      this.close();
      if (this.app.setting) {
        this.app.setting.open();
        this.app.setting.openTabById(this.plugin.manifest.id);
      }
    });

    const list = contentEl.createDiv({ cls: "vault-sync-activity-list" });
    const entries = this.plugin.activity;
    if (!entries.length) {
      list.createDiv({
        cls: "vault-sync-activity-empty",
        text: "No sync activity yet.",
      });
      return;
    }

    const symbols = {
      upload: "↑",
      download: "↓",
      merge: "⇄",
      delete: "✕",
      conflict: "!",
      error: "!",
      info: "·",
    };

    for (const item of entries) {
      const row = list.createDiv({
        cls: `vault-sync-activity-row is-${item.kind}`,
      });
      row.createSpan({
        cls: "vault-sync-activity-kind",
        text: symbols[item.kind] || "·",
      });
      const pathEl = row.createSpan({
        cls: "vault-sync-activity-path",
        text: item.message,
      });
      pathEl.setAttribute("title", item.message);
      row.createSpan({
        cls: "vault-sync-activity-time",
        text: formatTimeShort(item.ts),
      });
    }
  }
}

class VaultSyncSettingTab extends PluginSettingTab {
  constructor(app, plugin) {
    super(app, plugin);
    this.plugin = plugin;
  }

  display() {
    const { containerEl } = this;
    containerEl.empty();

    new Setting(containerEl)
      .setName("Server URL")
      .setDesc("Base URL of your vault-sync server (for example https://sync.kror.net).")
      .addText((text) =>
        text
          .setPlaceholder("https://sync.kror.net")
          .setValue(this.plugin.settings.serverUrl)
          .onChange(async (value) => {
            this.plugin.settings.serverUrl = value.trim();
            await this.plugin.saveSettings(true);
          })
      );

    let tokenInput = null;
    new Setting(containerEl)
      .setName("Device token")
      .setDesc("Generated on the server with: vault-sync token create <device>")
      .addText((text) => {
        tokenInput = text.inputEl;
        tokenInput.type = "password";
        text
          .setPlaceholder("vs_...")
          .setValue(this.plugin.settings.token)
          .onChange(async (value) => {
            this.plugin.settings.token = value.trim();
            await this.plugin.saveSettings(true);
          });
      })
      .addExtraButton((btn) =>
        btn
          .setIcon("eye")
          .setTooltip("Show or hide token")
          .onClick(() => {
            if (!tokenInput) return;
            tokenInput.type = tokenInput.type === "password" ? "text" : "password";
          })
      );

    new Setting(containerEl)
      .setName("Device name")
      .setDesc("Used to label conflict copies if the same lines are edited offline.")
      .addText((text) =>
        text
          .setPlaceholder(defaultDeviceName())
          .setValue(this.plugin.settings.deviceName)
          .onChange(async (value) => {
            this.plugin.settings.deviceName = value.trim();
            await this.plugin.saveSettings(false);
          })
      );

    new Setting(containerEl)
      .setName("Connection")
      .setDesc("Verify reachability and token authentication.")
      .addButton((btn) =>
        btn.setButtonText("Test connection").onClick(async () => {
          btn.setDisabled(true);
          try {
            const res = await this.plugin.testConnection();
            new Notice(
              `Connected as "${res.device}" (${res.file_count} files, seq ${res.head_seq}).`
            );
          } catch (err) {
            new Notice(`Connection failed: ${err.message || err}`);
          } finally {
            btn.setDisabled(false);
          }
        })
      );

    new Setting(containerEl)
      .setName("Sync Obsidian settings & plugins")
      .setDesc(
        "Syncs .obsidian config, snippets, themes, and other plugins. " +
          "workspace*.json and vault-sync device credentials are always excluded."
      )
      .addToggle((toggle) =>
        toggle.setValue(this.plugin.settings.syncConfigDir).onChange(async (value) => {
          this.plugin.settings.syncConfigDir = value;
          await this.plugin.saveSettings(false);
          this.plugin.triggerSync("settings", false);
        })
      );

    new Setting(containerEl)
      .setName("Real-time WebSocket sync")
      .setDesc("Receive edits from other devices and server tools immediately.")
      .addToggle((toggle) =>
        toggle.setValue(this.plugin.settings.liveSync).onChange(async (value) => {
          this.plugin.settings.liveSync = value;
          await this.plugin.saveSettings(true);
        })
      );

    new Setting(containerEl)
      .setName("Local edit debounce (ms)")
      .setDesc("Wait before uploading edits while typing.")
      .addText((text) =>
        text
          .setPlaceholder("1500")
          .setValue(String(this.plugin.settings.debounceMs))
          .onChange(async (value) => {
            const parsed = Number.parseInt(value, 10);
            if (!Number.isNaN(parsed) && parsed >= 300 && parsed <= 30000) {
              this.plugin.settings.debounceMs = parsed;
              await this.plugin.saveSettings(false);
            }
          })
      );

    new Setting(containerEl)
      .setName("Additional ignored paths")
      .setDesc("One vault-relative path or folder prefix per line.")
      .addTextArea((area) =>
        area
          .setPlaceholder("Private/Scratch\nExports")
          .setValue(this.plugin.settings.ignorePaths)
          .onChange(async (value) => {
            this.plugin.settings.ignorePaths = value;
            await this.plugin.saveSettings(false);
          })
      );

    new Setting(containerEl)
      .setName("Actions")
      .setDesc("Run an immediate sync or rebuild local sync metadata without deleting files.")
      .addButton((btn) =>
        btn
          .setButtonText("Sync now")
          .setCta()
          .onClick(() => this.plugin.triggerSync("manual", true))
      )
      .addButton((btn) =>
        btn.setButtonText("Reset local sync cache").onClick(async () => {
          await this.plugin.resetLocalCache();
          new Notice("Vault Sync cache reset; reconciling vault.");
        })
      );
  }
}

class VaultSyncPlugin extends Plugin {
  async onload() {
    this.settings = Object.assign(
      {},
      DEFAULT_SETTINGS,
      { deviceName: defaultDeviceName() },
      await this.loadData()
    );
    if (!this.settings.deviceName) {
      this.settings.deviceName = defaultDeviceName();
    }

    this.state = await this.loadLocalState();
    this.activity = [];
    this.suppressMap = new Map();
    this.syncRunning = false;
    this.syncQueued = false;
    this.debounceTimer = null;
    this.ws = null;
    this.wsConnected = false;
    this.wsPingTimer = null;
    this.wsReconnectTimer = null;
    this.wsBackoffMs = 2000;
    this.authFailed = false;
    this.unloading = false;
    this.activeModal = null;
    this.lastSyncMs = 0;
    this.lastError = "";
    this.pendingCount = 0;
    this.statusKind = "offline";

    this.setupStatusUi();
    this.addSettingTab(new VaultSyncSettingTab(this.app, this));

    this.addCommand({
      id: "sync-now",
      name: "Sync now",
      callback: () => this.triggerSync("command", true),
    });
    this.addCommand({
      id: "toggle-pause",
      name: "Pause or resume sync",
      callback: () => this.togglePaused(),
    });
    this.addCommand({
      id: "open-activity",
      name: "Open sync activity",
      callback: () => this.openActivityModal(),
    });

    this.registerEvent(
      this.app.vault.on("create", (file) => this.onLocalVaultEvent(file.path))
    );
    this.registerEvent(
      this.app.vault.on("modify", (file) => this.onLocalVaultEvent(file.path))
    );
    this.registerEvent(
      this.app.vault.on("delete", (file) => this.onLocalVaultEvent(file.path))
    );
    this.registerEvent(
      this.app.vault.on("rename", (file, oldPath) => {
        this.onLocalVaultEvent(oldPath);
        this.onLocalVaultEvent(file.path);
      })
    );

    this.registerDomEvent(window, "online", () => {
      if (!this.settings.paused && this.isConfigured()) {
        this.wsBackoffMs = 2000;
        this.connectWebSocket();
        this.triggerSync("online", false);
      }
    });
    this.registerDomEvent(window, "offline", () => {
      this.disconnectWebSocket();
      this.setStatus("offline", "Network offline");
    });
    this.registerDomEvent(document, "visibilitychange", () => {
      if (document.visibilityState === "visible" && !this.settings.paused && this.isConfigured()) {
        if (this.settings.liveSync && !this.wsConnected && !this.authFailed) {
          this.wsBackoffMs = 2000;
          this.connectWebSocket();
        }
        this.triggerSync("resume", false);
      }
    });

    this.registerInterval(
      window.setInterval(() => {
        if (!this.settings.paused && this.isConfigured() && !this.authFailed) {
          this.triggerSync("sweep", false);
        }
      }, SWEEP_INTERVAL_MS)
    );

    this.updateStatusUi();

    this.app.workspace.onLayoutReady(() => {
      if (this.unloading) return;
      if (!this.isConfigured()) {
        this.setStatus("offline", "Not configured");
        return;
      }
      if (this.settings.paused) {
        this.setStatus("paused", "Paused");
        return;
      }
      if (this.settings.liveSync) {
        this.connectWebSocket();
      }
      this.triggerSync("startup", false);
    });
  }

  onunload() {
    this.unloading = true;
    if (this.debounceTimer) {
      window.clearTimeout(this.debounceTimer);
      this.debounceTimer = null;
    }
    this.disconnectWebSocket();
    if (this.activeModal) {
      this.activeModal.close();
      this.activeModal = null;
    }
  }

  setupStatusUi() {
    this.statusBarEl = this.addStatusBarItem();
    this.statusBarEl.addClasses(["plugin-vault-sync", "mod-clickable"]);
    this.statusIconEl = this.statusBarEl.createSpan({ cls: "vault-sync-icon" });

    this.statusBarEl.addEventListener("click", () => {
      this.openActivityModal();
    });
    this.statusBarEl.addEventListener("contextmenu", (evt) => {
      evt.preventDefault();
      this.openStatusMenu(evt);
    });

    this.ribbonEl = null;
    if (Platform.isMobile) {
      this.ribbonEl = this.addRibbonIcon("refresh-cw-off", "Vault Sync", () => {
        this.openActivityModal();
      });
    }
  }

  openStatusMenu(evt) {
    const menu = new Menu();
    menu.addItem((item) =>
      item
        .setTitle("Sync now")
        .setIcon("refresh-cw")
        .setDisabled(!this.isConfigured() || this.syncRunning)
        .onClick(() => this.triggerSync("manual", true))
    );
    menu.addItem((item) =>
      item
        .setTitle(this.settings.paused ? "Resume sync" : "Pause sync")
        .setIcon(this.settings.paused ? "play-circle" : "pause-circle")
        .onClick(() => this.togglePaused())
    );
    menu.addSeparator();
    menu.addItem((item) =>
      item
        .setTitle("Sync activity")
        .setIcon("list")
        .onClick(() => this.openActivityModal())
    );
    menu.addItem((item) =>
      item
        .setTitle("Sync settings")
        .setIcon("settings")
        .onClick(() => {
          if (this.app.setting) {
            this.app.setting.open();
            this.app.setting.openTabById(this.manifest.id);
          }
        })
    );
    menu.showAtMouseEvent(evt);
  }

  openActivityModal() {
    if (this.activeModal) {
      this.activeModal.close();
    }
    const modal = new SyncActivityModal(this.app, this);
    const origClose = modal.onClose.bind(modal);
    modal.onClose = () => {
      origClose();
      if (this.activeModal === modal) {
        this.activeModal = null;
      }
    };
    this.activeModal = modal;
    modal.open();
  }

  statusIconName() {
    if (this.statusKind === "synced") return "check-circle";
    if (this.statusKind === "syncing") return "refresh-cw";
    if (this.statusKind === "paused") return "pause-circle";
    return "refresh-cw-off";
  }

  statusHeadline() {
    if (this.statusKind === "synced") return "Fully synced";
    if (this.statusKind === "syncing") {
      return this.pendingCount > 0 ? `Syncing (${this.pendingCount} remaining)` : "Syncing…";
    }
    if (this.statusKind === "paused") return "Paused";
    return this.lastError ? `Disconnected: ${this.lastError}` : "Disconnected";
  }

  setStatus(kind, errorMsg = "") {
    this.statusKind = kind;
    this.lastError = errorMsg;
    this.updateStatusUi();
  }

  updateStatusUi() {
    const iconName = this.statusIconName();
    const stateClass = `vault-sync-state-${this.statusKind}`;
    const allStates = [
      "vault-sync-state-synced",
      "vault-sync-state-syncing",
      "vault-sync-state-paused",
      "vault-sync-state-error",
      "vault-sync-state-offline",
    ];
    let tooltip = `Vault Sync: ${this.statusHeadline()}`;
    if (this.statusKind === "synced" && this.lastSyncMs) {
      tooltip += ` (${formatTimeShort(this.lastSyncMs)}${this.wsConnected ? ", live" : ""})`;
    }

    if (this.statusBarEl && this.statusIconEl) {
      this.statusBarEl.removeClasses(allStates);
      this.statusBarEl.addClass(stateClass);
      renderStatusIcon(this.statusIconEl, iconName);
      this.statusBarEl.setAttribute("aria-label", tooltip);
      this.statusBarEl.setAttribute("data-tooltip-position", "top");
    }

    if (this.ribbonEl) {
      this.ribbonEl.removeClasses(allStates);
      this.ribbonEl.addClass(stateClass);
      renderStatusIcon(this.ribbonEl, iconName);
      this.ribbonEl.setAttribute("aria-label", tooltip);
    }

    if (this.activeModal) {
      this.activeModal.render();
    }
  }

  logActivity(kind, message) {
    this.activity.unshift({ kind, message, ts: Date.now() });
    if (this.activity.length > MAX_ACTIVITY_ENTRIES) {
      this.activity.length = MAX_ACTIVITY_ENTRIES;
    }
    if (this.activeModal) {
      this.activeModal.render();
    }
  }

  cleanServerUrl() {
    return (this.settings.serverUrl || "").trim().replace(/\/+$/, "");
  }

  isConfigured() {
    return Boolean(this.cleanServerUrl() && (this.settings.token || "").trim());
  }

  stateFilePath() {
    return normalizePath(`${this.app.vault.configDir}/plugins/vault-sync/state.json`);
  }

  async loadLocalState() {
    const fallback = {
      version: 1,
      clientId: randomHex(12),
      lastSeq: 0,
      files: {},
      shadows: {},
    };
    const path = this.stateFilePath();
    try {
      if (!(await this.app.vault.adapter.exists(path))) {
        return fallback;
      }
      const raw = await this.app.vault.adapter.read(path);
      const parsed = JSON.parse(raw);
      if (!parsed || typeof parsed !== "object") return fallback;
      return {
        version: 1,
        clientId: typeof parsed.clientId === "string" && parsed.clientId ? parsed.clientId : randomHex(12),
        lastSeq: Number.isFinite(parsed.lastSeq) ? parsed.lastSeq : 0,
        files: parsed.files && typeof parsed.files === "object" ? parsed.files : {},
        shadows: parsed.shadows && typeof parsed.shadows === "object" ? parsed.shadows : {},
      };
    } catch (_err) {
      return fallback;
    }
  }

  pruneShadows() {
    let total = 0;
    const entries = [];
    for (const [k, v] of Object.entries(this.state.shadows)) {
      if (typeof v !== "string" || !this.state.files[k]) {
        delete this.state.shadows[k];
        continue;
      }
      const len = v.length;
      if (len > MAX_SHADOW_BYTES) {
        delete this.state.shadows[k];
        continue;
      }
      total += len;
      entries.push([k, len]);
    }
    if (total > MAX_TOTAL_SHADOW_BYTES) {
      entries.sort((a, b) => b[1] - a[1]);
      for (const [k, len] of entries) {
        if (total <= MAX_TOTAL_SHADOW_BYTES) break;
        delete this.state.shadows[k];
        total -= len;
      }
    }
  }

  async saveLocalState() {
    this.pruneShadows();
    const path = this.stateFilePath();
    await this.ensureParentDirs(path);
    await this.app.vault.adapter.write(path, JSON.stringify(this.state));
  }

  async saveSettings(reconnect) {
    await this.saveData(this.settings);
    this.authFailed = false;
    if (reconnect) {
      this.disconnectWebSocket();
      this.wsBackoffMs = 2000;
      if (!this.isConfigured()) {
        this.setStatus("offline", "Not configured");
        return;
      }
      if (this.settings.paused) {
        this.setStatus("paused", "Paused");
        return;
      }
      if (this.settings.liveSync) {
        this.connectWebSocket();
      }
      this.triggerSync("settings", false);
    }
  }

  async togglePaused() {
    this.settings.paused = !this.settings.paused;
    await this.saveData(this.settings);
    if (this.settings.paused) {
      this.disconnectWebSocket();
      this.setStatus("paused", "Paused");
      this.logActivity("info", "Sync paused");
    } else {
      this.authFailed = false;
      this.logActivity("info", "Sync resumed");
      if (this.isConfigured()) {
        if (this.settings.liveSync) {
          this.wsBackoffMs = 2000;
          this.connectWebSocket();
        }
        this.triggerSync("resume", false);
      } else {
        this.setStatus("offline", "Not configured");
      }
    }
  }

  async resetLocalCache() {
    this.state = {
      version: 1,
      clientId: this.state.clientId || randomHex(12),
      lastSeq: 0,
      files: {},
      shadows: {},
    };
    await this.saveLocalState();
    this.triggerSync("reset", true);
  }

  normalizeSyncPath(rawPath) {
    if (!rawPath) return "";
    return normalizePath(rawPath).normalize("NFC");
  }

  customIgnoreRules() {
    return (this.settings.ignorePaths || "")
      .split(/\r?\n/)
      .map((line) => line.trim().replace(/^\/+|\/+$/g, ""))
      .filter(Boolean)
      .map((line) => this.normalizeSyncPath(line));
  }

  isIgnoredPath(rawPath) {
    const rel = this.normalizeSyncPath(rawPath);
    if (!rel || rel === "/" || rel === ".") return true;
    const cfg = this.app.vault.configDir || ".obsidian";
    if (!this.settings.syncConfigDir && (rel === cfg || rel.startsWith(`${cfg}/`))) {
      return true;
    }
    if (
      rel === `${cfg}/workspace.json` ||
      rel === `${cfg}/workspace-mobile.json` ||
      rel === `${cfg}/plugins/vault-sync` ||
      rel.startsWith(`${cfg}/plugins/vault-sync/`) ||
      rel === `${cfg}/cache` ||
      rel.startsWith(`${cfg}/cache/`) ||
      rel === `${cfg}/indexeddb` ||
      rel.startsWith(`${cfg}/indexeddb/`)
    ) {
      return true;
    }
    const parts = rel.split("/");
    for (const part of parts) {
      if (
        part === ".git" ||
        part === ".trash" ||
        part === ".DS_Store" ||
        part === "Thumbs.db" ||
        part === "desktop.ini" ||
        part.startsWith(".vault-sync-tmp-")
      ) {
        return true;
      }
    }
    for (const rule of this.customIgnoreRules()) {
      if (rel === rule || rel.startsWith(`${rule}/`)) {
        return true;
      }
    }
    return false;
  }

  markSuppressed(relPath) {
    this.suppressMap.set(relPath, Date.now() + SUPPRESS_TTL_MS);
  }

  isSuppressed(relPath) {
    const until = this.suppressMap.get(relPath);
    if (!until) return false;
    if (Date.now() > until) {
      this.suppressMap.delete(relPath);
      return false;
    }
    return true;
  }

  onLocalVaultEvent(rawPath) {
    if (this.unloading || this.settings.paused || !this.isConfigured()) return;
    const rel = this.normalizeSyncPath(rawPath);
    if (!rel || this.isIgnoredPath(rel) || this.isSuppressed(rel)) return;
    if (this.debounceTimer) {
      window.clearTimeout(this.debounceTimer);
    }
    const delay = Math.max(300, Number(this.settings.debounceMs) || 1500);
    this.debounceTimer = window.setTimeout(() => {
      this.debounceTimer = null;
      this.triggerSync("local-edit", false);
    }, delay);
  }

  authHeaders(extra = {}) {
    return Object.assign(
      {
        Authorization: `Bearer ${this.settings.token}`,
        "X-Client-Id": this.state.clientId,
      },
      extra
    );
  }

  async apiRequest(pathAndQuery, options = {}) {
    const base = this.cleanServerUrl();
    if (!base) throw new Error("Server URL is empty");
    const res = await requestUrl({
      url: `${base}${pathAndQuery}`,
      method: options.method || "GET",
      headers: this.authHeaders(options.headers || {}),
      body: options.body,
      throw: false,
    });
    if (res.status === 401) {
      this.authFailed = true;
      this.disconnectWebSocket();
      throw new Error("Unauthorized (check device token)");
    }
    return res;
  }

  async testConnection() {
    const res = await this.apiRequest("/v1/status");
    if (res.status !== 200) {
      throw new Error(`HTTP ${res.status}`);
    }
    this.authFailed = false;
    return res.json;
  }

  wsUrl() {
    const base = this.cleanServerUrl();
    if (base.startsWith("https://")) {
      return `wss://${base.slice(8)}/v1/events`;
    }
    if (base.startsWith("http://")) {
      return `ws://${base.slice(7)}/v1/events`;
    }
    return "";
  }

  connectWebSocket() {
    if (
      this.unloading ||
      !this.settings.liveSync ||
      this.settings.paused ||
      !this.isConfigured() ||
      this.authFailed
    ) {
      return;
    }
    if (this.ws && (this.ws.readyState === WebSocket.OPEN || this.ws.readyState === WebSocket.CONNECTING)) {
      return;
    }
    if (this.wsReconnectTimer) {
      window.clearTimeout(this.wsReconnectTimer);
      this.wsReconnectTimer = null;
    }

    const url = this.wsUrl();
    if (!url) return;

    let ws;
    try {
      ws = new WebSocket(url);
    } catch (_err) {
      this.scheduleWsReconnect();
      return;
    }
    this.ws = ws;

    ws.onopen = () => {
      if (this.ws !== ws) return;
      ws.send(
        JSON.stringify({
          type: "auth",
          token: this.settings.token,
          client_id: this.state.clientId,
        })
      );
    };

    ws.onmessage = (evt) => {
      if (this.ws !== ws || typeof evt.data !== "string") return;
      let msg;
      try {
        msg = JSON.parse(evt.data);
      } catch (_err) {
        return;
      }
      if (msg.type === "hello") {
        this.wsConnected = true;
        this.wsBackoffMs = 2000;
        this.startWsPing();
        if (!this.syncRunning && this.statusKind !== "paused") {
          this.setStatus("synced");
        }
        if (Number(msg.head_seq) !== this.state.lastSeq) {
          this.triggerSync("ws-hello", false);
        }
      } else if (msg.type === "change") {
        if (msg.client_id !== this.state.clientId) {
          this.triggerSync("ws-change", false);
        }
      } else if (msg.type === "pong") {
        if (Number(msg.head_seq) !== this.state.lastSeq) {
          this.triggerSync("ws-pong", false);
        }
      }
    };

    ws.onerror = () => {
      if (this.ws !== ws) return;
      this.wsConnected = false;
    };

    ws.onclose = (evt) => {
      if (this.ws !== ws) return;
      this.ws = null;
      this.wsConnected = false;
      this.stopWsPing();
      if (evt.code === 4001) {
        this.authFailed = true;
        this.setStatus("error", "Unauthorized (check device token)");
        this.logActivity("error", "WebSocket rejected: unauthorized");
        return;
      }
      if (!this.unloading && !this.settings.paused && this.settings.liveSync && this.isConfigured()) {
        this.updateStatusUi();
        this.scheduleWsReconnect();
      }
    };
  }

  startWsPing() {
    this.stopWsPing();
    this.wsPingTimer = window.setInterval(() => {
      if (this.ws && this.ws.readyState === WebSocket.OPEN) {
        try {
          this.ws.send(JSON.stringify({ type: "ping" }));
        } catch (_err) {
          this.disconnectWebSocket();
          this.scheduleWsReconnect();
        }
      }
    }, WS_PING_INTERVAL_MS);
  }

  stopWsPing() {
    if (this.wsPingTimer) {
      window.clearInterval(this.wsPingTimer);
      this.wsPingTimer = null;
    }
  }

  scheduleWsReconnect() {
    if (
      this.unloading ||
      this.settings.paused ||
      !this.settings.liveSync ||
      !this.isConfigured() ||
      this.authFailed
    ) {
      return;
    }
    if (this.wsReconnectTimer) return;
    const wait = this.wsBackoffMs;
    this.wsBackoffMs = Math.min(30000, this.wsBackoffMs * 2);
    this.wsReconnectTimer = window.setTimeout(() => {
      this.wsReconnectTimer = null;
      this.connectWebSocket();
    }, wait);
  }

  disconnectWebSocket() {
    this.stopWsPing();
    if (this.wsReconnectTimer) {
      window.clearTimeout(this.wsReconnectTimer);
      this.wsReconnectTimer = null;
    }
    this.wsConnected = false;
    if (this.ws) {
      const sock = this.ws;
      this.ws = null;
      try {
        sock.close(1000, "client closing");
      } catch (_err) {
        return;
      }
    }
  }

  async ensureParentDirs(relPath) {
    const parts = relPath.split("/");
    parts.pop();
    let cur = "";
    for (const part of parts) {
      cur = cur ? `${cur}/${part}` : part;
      if (!(await this.app.vault.adapter.exists(cur))) {
        try {
          await this.app.vault.adapter.mkdir(cur);
        } catch (_err) {
          if (!(await this.app.vault.adapter.exists(cur))) {
            throw _err;
          }
        }
      }
    }
  }

  async pruneEmptyLocalParents(relPath) {
    const cfg = this.app.vault.configDir || ".obsidian";
    const parts = relPath.split("/");
    parts.pop();
    while (parts.length > 0) {
      const dir = parts.join("/");
      if (dir === cfg) break;
      try {
        const listed = await this.app.vault.adapter.list(dir);
        if (listed.files.length === 0 && listed.folders.length === 0) {
          await this.app.vault.adapter.rmdir(dir, false);
        } else {
          break;
        }
      } catch (_err) {
        break;
      }
      parts.pop();
    }
  }

  async writeLocalFile(relPath, arrayBuffer) {
    const cfg = this.app.vault.configDir || ".obsidian";
    this.markSuppressed(relPath);
    if (relPath === cfg || relPath.startsWith(`${cfg}/`)) {
      await this.ensureParentDirs(relPath);
      await this.app.vault.adapter.writeBinary(relPath, arrayBuffer);
      return;
    }
    const existing = this.app.vault.getAbstractFileByPath(relPath);
    if (existing instanceof TFile) {
      if (isTextPath(relPath)) {
        const text = decodeUtf8Strict(arrayBuffer);
        if (text !== null) {
          await this.app.vault.modify(existing, text);
          return;
        }
      }
      await this.app.vault.modifyBinary(existing, arrayBuffer);
      return;
    }
    await this.ensureParentDirs(relPath);
    try {
      await this.app.vault.createBinary(relPath, arrayBuffer);
    } catch (_err) {
      await this.app.vault.adapter.writeBinary(relPath, arrayBuffer);
    }
  }

  async deleteLocalFile(relPath) {
    const cfg = this.app.vault.configDir || ".obsidian";
    this.markSuppressed(relPath);
    if (!(relPath === cfg || relPath.startsWith(`${cfg}/`))) {
      const existing = this.app.vault.getAbstractFileByPath(relPath);
      if (existing instanceof TFile) {
        await this.app.vault.delete(existing, true);
        await this.pruneEmptyLocalParents(relPath);
        return;
      }
    }
    if (await this.app.vault.adapter.exists(relPath)) {
      await this.app.vault.adapter.remove(relPath);
    }
    await this.pruneEmptyLocalParents(relPath);
  }

  async walkLocalFiles() {
    const results = new Map();
    const stack = [""];
    const adapter = this.app.vault.adapter;
    while (stack.length > 0) {
      const dir = stack.pop();
      let listed;
      try {
        listed = await adapter.list(dir);
      } catch (_err) {
        continue;
      }
      for (const folder of listed.folders) {
        const normFolder = this.normalizeSyncPath(folder);
        if (!this.isIgnoredPath(normFolder)) {
          stack.push(folder);
        }
      }
      for (const file of listed.files) {
        const normFile = this.normalizeSyncPath(file);
        if (this.isIgnoredPath(normFile)) continue;
        try {
          const st = await adapter.stat(file);
          if (st && st.type === "file") {
            results.set(normFile, {
              diskPath: file,
              mtime: st.mtime,
              size: st.size,
            });
          }
        } catch (_err) {
          continue;
        }
      }
    }
    return results;
  }

  updateShadow(relPath, arrayBuffer) {
    if (!isTextPath(relPath) || arrayBuffer.byteLength > MAX_SHADOW_BYTES) {
      delete this.state.shadows[relPath];
      return;
    }
    const text = decodeUtf8Strict(arrayBuffer);
    if (text !== null) {
      this.state.shadows[relPath] = text;
    } else {
      delete this.state.shadows[relPath];
    }
  }

  async downloadRemoteFile(relPath) {
    const res = await this.apiRequest(`/v1/file?path=${encodeURIComponent(relPath)}`);
    if (res.status === 404) return null;
    if (res.status !== 200) {
      throw new Error(`GET ${relPath} failed (HTTP ${res.status})`);
    }
    return res.arrayBuffer;
  }

  async applyRemoteChanges(changes, isFull, headSeq) {
    const adapter = this.app.vault.adapter;
    const hadPriorState = Object.keys(this.state.files).length > 0;
    const remoteLivePaths = new Set();

    this.pendingCount = changes.length;
    this.updateStatusUi();

    for (const item of changes) {
      const relPath = this.normalizeSyncPath(item.path);
      if (this.isIgnoredPath(relPath)) {
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }
      if (!item.deleted) {
        remoteLivePaths.add(relPath);
      }

      const tracked = this.state.files[relPath];
      const existsLocal = await adapter.exists(relPath);

      if (item.deleted) {
        if (!existsLocal) {
          delete this.state.files[relPath];
          delete this.state.shadows[relPath];
        } else {
          const localBytes = await adapter.readBinary(relPath);
          const localHash = await sha256Hex(localBytes);
          if (tracked && localHash === tracked.sha256) {
            await this.deleteLocalFile(relPath);
            delete this.state.files[relPath];
            delete this.state.shadows[relPath];
            this.logActivity("delete", `Removed ${relPath}`);
          } else {
            delete this.state.files[relPath];
            delete this.state.shadows[relPath];
          }
        }
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }

      if (!existsLocal) {
        if (tracked && item.rev <= tracked.rev) {
          this.pendingCount = Math.max(0, this.pendingCount - 1);
          continue;
        }
        const remoteBytes = await this.downloadRemoteFile(relPath);
        if (remoteBytes !== null) {
          await this.writeLocalFile(relPath, remoteBytes);
          const st = await adapter.stat(relPath);
          this.state.files[relPath] = {
            rev: item.rev,
            sha256: item.sha256,
            mtime: st ? st.mtime : item.mtime_ms,
            size: remoteBytes.byteLength,
          };
          this.updateShadow(relPath, remoteBytes);
          this.logActivity("download", `Downloaded ${relPath}`);
        }
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }

      const localBytes = await adapter.readBinary(relPath);
      const localHash = await sha256Hex(localBytes);
      if (localHash === item.sha256) {
        const st = await adapter.stat(relPath);
        this.state.files[relPath] = {
          rev: item.rev,
          sha256: item.sha256,
          mtime: st ? st.mtime : item.mtime_ms,
          size: localBytes.byteLength,
        };
        this.updateShadow(relPath, localBytes);
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }

      if (tracked && localHash === tracked.sha256) {
        const remoteBytes = await this.downloadRemoteFile(relPath);
        if (remoteBytes !== null) {
          await this.writeLocalFile(relPath, remoteBytes);
          const st = await adapter.stat(relPath);
          this.state.files[relPath] = {
            rev: item.rev,
            sha256: item.sha256,
            mtime: st ? st.mtime : item.mtime_ms,
            size: remoteBytes.byteLength,
          };
          this.updateShadow(relPath, remoteBytes);
          this.logActivity("download", `Updated ${relPath}`);
        }
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }

      const remoteBytes = await this.downloadRemoteFile(relPath);
      if (remoteBytes === null) {
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }

      const baseShadow = this.state.shadows[relPath];
      let merged = false;
      if (typeof baseShadow === "string" && isTextPath(relPath)) {
        const localText = decodeUtf8Strict(localBytes);
        const remoteText = decodeUtf8Strict(remoteBytes);
        if (localText !== null && remoteText !== null) {
          const res = mergeThreeWay(baseShadow, localText, remoteText);
          if (res.ok) {
            const mergedBytes = encodeUtf8(res.text);
            await this.writeLocalFile(relPath, mergedBytes);
            this.state.files[relPath] = {
              rev: item.rev,
              sha256: item.sha256,
              mtime: 0,
              size: -1,
            };
            this.state.shadows[relPath] = remoteText;
            this.logActivity("merge", `Auto-merged ${relPath}`);
            merged = true;
          }
        }
      }

      if (!merged) {
        const conflictPath = formatConflictPath(relPath, this.settings.deviceName);
        await this.writeLocalFile(conflictPath, localBytes);
        await this.writeLocalFile(relPath, remoteBytes);
        const st = await adapter.stat(relPath);
        this.state.files[relPath] = {
          rev: item.rev,
          sha256: item.sha256,
          mtime: st ? st.mtime : item.mtime_ms,
          size: remoteBytes.byteLength,
        };
        this.updateShadow(relPath, remoteBytes);
        this.logActivity("conflict", `Conflict saved: ${conflictPath}`);
        new Notice(`Vault Sync conflict saved to ${conflictPath}`);
      }
      this.pendingCount = Math.max(0, this.pendingCount - 1);
    }

    if (isFull && hadPriorState) {
      for (const trackedPath of Object.keys(this.state.files)) {
        if (remoteLivePaths.has(trackedPath)) continue;
        const tracked = this.state.files[trackedPath];
        if (await adapter.exists(trackedPath)) {
          const localBytes = await adapter.readBinary(trackedPath);
          const localHash = await sha256Hex(localBytes);
          if (localHash === tracked.sha256) {
            await this.deleteLocalFile(trackedPath);
            delete this.state.files[trackedPath];
            delete this.state.shadows[trackedPath];
            this.logActivity("delete", `Removed ${trackedPath}`);
          } else {
            delete this.state.files[trackedPath];
            delete this.state.shadows[trackedPath];
          }
        } else {
          delete this.state.files[trackedPath];
          delete this.state.shadows[trackedPath];
        }
      }
    }

    this.state.lastSeq = isFull ? headSeq : Math.max(this.state.lastSeq, headSeq);
  }

  async pushLocalChanges() {
    const adapter = this.app.vault.adapter;
    const localFiles = await this.walkLocalFiles();
    const conflictItems = [];
    let needsReconcile = false;

    const toUpload = [];
    for (const [relPath, info] of localFiles.entries()) {
      const tracked = this.state.files[relPath];
      if (tracked && tracked.mtime === info.mtime && tracked.size === info.size) {
        continue;
      }
      toUpload.push([relPath, info]);
    }

    const toDelete = [];
    for (const trackedPath of Object.keys(this.state.files)) {
      if (!localFiles.has(trackedPath) && !this.isIgnoredPath(trackedPath)) {
        toDelete.push(trackedPath);
      }
    }

    this.pendingCount = toUpload.length + toDelete.length;
    this.updateStatusUi();

    for (const [relPath, info] of toUpload) {
      const tracked = this.state.files[relPath];
      let bytes;
      try {
        bytes = await adapter.readBinary(info.diskPath);
      } catch (_err) {
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }
      const hash = await sha256Hex(bytes);
      if (tracked && tracked.sha256 === hash) {
        tracked.mtime = info.mtime;
        tracked.size = info.size;
        this.pendingCount = Math.max(0, this.pendingCount - 1);
        continue;
      }

      const ifMatch = tracked ? String(tracked.rev) : "0";
      const res = await this.apiRequest(
        `/v1/file?path=${encodeURIComponent(relPath)}`,
        {
          method: "PUT",
          headers: {
            "Content-Type": "application/octet-stream",
            "If-Match": ifMatch,
            "X-Mtime-Ms": String(Math.floor(info.mtime)),
          },
          body: bytes,
        }
      );

      if (res.status === 200) {
        const meta = res.json;
        const nextSeq = Number(meta.seq) || 0;
        this.state.files[relPath] = {
          rev: meta.rev,
          sha256: meta.sha256,
          mtime: info.mtime,
          size: bytes.byteLength,
        };
        if (nextSeq === this.state.lastSeq + 1) {
          this.state.lastSeq = nextSeq;
        } else if (nextSeq > this.state.lastSeq + 1) {
          needsReconcile = true;
        }
        this.updateShadow(relPath, bytes);
        this.logActivity("upload", `Uploaded ${relPath}`);
      } else if (res.status === 409) {
        needsReconcile = true;
        const cur = res.json && res.json.current;
        if (cur) {
          conflictItems.push(Object.assign({ path: relPath }, cur));
        }
      } else if (res.status === 413) {
        this.logActivity("error", `Skipped oversized file: ${relPath}`);
      } else {
        throw new Error(`PUT ${relPath} failed (HTTP ${res.status})`);
      }
      this.pendingCount = Math.max(0, this.pendingCount - 1);
    }

    for (const relPath of toDelete) {
      const tracked = this.state.files[relPath];
      const res = await this.apiRequest(
        `/v1/file?path=${encodeURIComponent(relPath)}`,
        {
          method: "DELETE",
          headers: {
            "If-Match": String(tracked.rev),
          },
        }
      );
      if (res.status === 200 || res.status === 404) {
        const meta = res.status === 200 ? res.json : null;
        const nextSeq = meta ? Number(meta.seq) || 0 : 0;
        if (nextSeq === this.state.lastSeq + 1) {
          this.state.lastSeq = nextSeq;
        } else if (nextSeq > this.state.lastSeq + 1) {
          needsReconcile = true;
        }
        delete this.state.files[relPath];
        delete this.state.shadows[relPath];
        this.logActivity("delete", `Deleted ${relPath}`);
      } else if (res.status === 409) {
        needsReconcile = true;
        const cur = res.json && res.json.current;
        if (cur) {
          conflictItems.push(Object.assign({ path: relPath }, cur));
        }
      } else {
        throw new Error(`DELETE ${relPath} failed (HTTP ${res.status})`);
      }
      this.pendingCount = Math.max(0, this.pendingCount - 1);
    }

    return { needsReconcile, conflictItems };
  }

  triggerSync(reason, forceManual) {
    if (this.unloading) return;
    if (!this.isConfigured()) {
      this.setStatus("offline", "Not configured");
      return;
    }
    if (this.settings.paused && !forceManual) {
      this.setStatus("paused", "Paused");
      return;
    }
    if (forceManual) {
      this.authFailed = false;
    }
    if (this.syncRunning) {
      this.syncQueued = true;
      return;
    }
    this.runSyncLoop(reason);
  }

  async runSyncLoop(reason) {
    this.syncRunning = true;
    this.syncQueued = false;
    this.setStatus("syncing");

    try {
      let pendingConflicts = [];
      for (let pass = 0; pass < MAX_RECONCILE_PASSES; pass++) {
        const res = await this.apiRequest(`/v1/changes?since=${this.state.lastSeq}`);
        if (res.status !== 200) {
          throw new Error(`GET /v1/changes failed (HTTP ${res.status})`);
        }
        const data = res.json;
        const remoteChanges = Array.isArray(data.changes) ? data.changes.slice() : [];
        const seenRemote = new Set(remoteChanges.map((c) => this.normalizeSyncPath(c.path)));
        for (const item of pendingConflicts) {
          if (!seenRemote.has(this.normalizeSyncPath(item.path))) {
            remoteChanges.push(item);
          }
        }
        pendingConflicts = [];
        await this.applyRemoteChanges(
          remoteChanges,
          Boolean(data.full),
          Number(data.head_seq) || 0
        );
        const pushRes = await this.pushLocalChanges();
        await this.saveLocalState();
        pendingConflicts = pushRes.conflictItems;
        if (!pushRes.needsReconcile) break;
      }

      this.lastSyncMs = Date.now();
      this.pendingCount = 0;
      if (this.settings.paused) {
        this.setStatus("paused", "Paused");
      } else {
        this.setStatus("synced");
        if (this.settings.liveSync && !this.wsConnected && !this.authFailed) {
          this.connectWebSocket();
        }
      }
      if (reason === "manual") {
        this.logActivity("info", "Manual sync complete");
      }
    } catch (err) {
      const msg = err && err.message ? err.message : String(err);
      this.pendingCount = 0;
      this.setStatus("error", msg);
      this.logActivity("error", msg);
    } finally {
      this.syncRunning = false;
      if (this.syncQueued && !this.unloading && !this.authFailed) {
        this.syncQueued = false;
        this.runSyncLoop("queued");
      }
    }
  }
}

Object.defineProperty(exports, "__esModule", { value: true });
exports.default = VaultSyncPlugin;
