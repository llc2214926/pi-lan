import type { ExtensionUIContext, ExtensionWidgetOptions } from "@earendil-works/pi-coding-agent";
import { replaceControlCharacters, stripTerminalSequences, truncateToWidth, type Component } from "@earendil-works/pi-tui";

type Placement = "aboveEditor" | "belowEditor";
type DockLine = { text: string; cls?: string };
type DockBlock = { key: string; placement: Placement; title: string; lines: DockLine[] };
export type DockFields = { dockRev?: number; dockSummary?: DockLine[]; dockBlocks?: DockBlock[]; dockFooter?: string[] };
type Widget = { rows: readonly string[]; placement: Placement; detach?: () => void };
type Sample = { key: string; placement: Placement; rows: string[] };
type WidgetFactory = NonNullable<Parameters<ExtensionUIContext["setWidget"]>[1]>;

const jsonBytes = (value: object | string) => Buffer.byteLength(JSON.stringify(value));
function plain(raw: string) {
  if (raw.length > 8192) return ""; // Never slice into an inline image or an OSC payload.
  const stripped = stripTerminalSequences(raw);
  if (/[\x1b\x80-\x9f]/.test(stripped)) return "";
  return replaceControlCharacters(stripped).trimEnd();
}
function clip(text: string, width: number) {
  return stripTerminalSequences(truncateToWidth(text, width, "…"));
}
function semantic(text: string) {
  return text.replace(/[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]/g, "⠋").replace(/\b(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?s\b/g, "0s");
}
function badge(key: string, head: string): DockLine {
  const diag = head.match(/●\d+E(?:\s+!\d+W)?|!\d+W/);
  if (diag) return { cls: diag[0].includes("E") ? "err" : "warn", text: diag[0] };
  const progress = /\d+\/\d+/.exec(head);
  if (/todo/i.test(key) || /^\W*Todos\b/i.test(head)) return { cls: "todo", text: progress ? `Todos ${progress[0]}` : clip(head, 24) };
  if (/agent|workflow/i.test(key)) return { cls: "agent", text: clip(head.match(/\d+ active(?: agents)?/i)?.[0] ?? head, 24) };
  return { text: clip(head, 24) };
}

// Charge the UTF-8 size of the actual JSON, including escaping, commas and the envelope.
function details(id: string, dockRev: number, dockSummary: DockLine[], samples: Sample[], footer: string[]) {
  const dockBlocks: DockBlock[] = [], dockFooter: string[] = [];
  const reply = { id, dockRev, dockSummary, dockBlocks, dockFooter };
  let left = 4096 - jsonBytes(reply);
  if (left < 0) throw new Error("会话标识过长");
  function append<T extends object | string>(to: T[], value: T) {
    const cost = jsonBytes(value) + Number(to.length > 0);
    if (cost > left) return false;
    left -= cost; to.push(value); return true;
  }
  for (const text of footer) {
    if (left < 3072 || !append(dockFooter, text)) break;
  }
  for (const { key, placement, rows } of samples) {
    if (!append(dockBlocks, { key, placement, title: clip(rows[0], 88), lines: [] })) break;
  }
  for (const [i, block] of dockBlocks.entries()) {
    for (const text of samples[i].rows.slice(1)) {
      const line: DockLine = { text: clip(text, 88) };
      if (/●\d+E|✗|\bfailed\b/i.test(text)) line.cls = "err";
      else if (/!\d+W|⚠|◐/.test(text)) line.cls = "warn";
      else if (/✓|\bcompleted\b/i.test(text)) line.cls = "ok";
      else if (/\brunning\b/i.test(text)) line.cls = "run";
      if (!append(block.lines, line)) break;
    }
  }
  return reply;
}

// Observe only published widget/status output. Pi owns the component, its input handlers,
// render width and disposal. Never invoke a factory twice, replace a footer or inspect the editor.
export function observeDock(ui: ExtensionUIContext, id: string) {
  const widgets = new Map<string, Widget>(), statuses = new Map<string, string>();
  let disposed = false, dirty = true, nextCheck = 0, rev = 0, fingerprint = "";
  let samples: Sample[] = [], footer: string[] = [], summary: DockLine[] = [];
  let full: ReturnType<typeof details> | undefined;
  const originalWidget = ui.setWidget, forward = originalWidget.bind(ui), originalStatus = ui.setStatus;

  function observeFrames(component: Component, widget: Widget) {
    const original = component.render;
    const descriptor = Object.getOwnPropertyDescriptor(component, "render");
    const render = (width: number) => {
      const rows = original.call(component, width);
      // Pi's render contract: immutable cached rows, new array when content changes.
      if (widget.rows !== rows) { widget.rows = rows; dirty = true; }
      return rows;
    };
    if (Reflect.set(component, "render", render)) widget.detach = () => {
      if (component.render !== render) return;
      if (descriptor) Reflect.defineProperty(component, "render", descriptor);
      else Reflect.deleteProperty(component, "render");
    };
  }
  function setWidget(key: string, content: string[] | WidgetFactory | undefined, opts?: ExtensionWidgetOptions) {
    widgets.get(key)?.detach?.(); widgets.delete(key); dirty = true;
    const widget: Widget = { placement: opts?.placement ?? "aboveEditor", rows: [] };
    if (typeof content === "function") {
      if (disposed) return forward(key, content, opts);
      forward(key, (tui, theme) => {
        const component = content(tui, theme);
        observeFrames(component, widget);
        return component;
      }, opts);
    } else {
      forward(key, content, opts);
      if (!content || disposed) return;
      widget.rows = content.slice(0, 16);
    }
    widgets.set(key, widget);
  }
  function setStatus(key: string, value: string | undefined) {
    originalStatus.call(ui, key, value);
    if (disposed || key === "pi-lan" || statuses.get(key) === value) return;
    if (value) statuses.set(key, value); else statuses.delete(key);
    dirty = true;
  }
  // An immutable host UI can still share chat without a dock.
  Reflect.set(ui, "setWidget", setWidget);
  Reflect.set(ui, "setStatus", setStatus);

  function sample() {
    const now = performance.now();
    if (!dirty || now < nextCheck) return;
    dirty = false; nextCheck = now + 500;
    const next: Sample[] = [];
    for (const [key, widget] of widgets) {
      if (!key || key.length > 96 || key !== plain(key)) continue;
      const rows = widget.rows.slice(0, 16).map(plain).filter(row => row.trim()).map(row => row.slice(0, 352));
      if (rows.length) next.push({ key, placement: widget.placement, rows });
      if (next.length >= 16) break;
    }
    next.sort((a, b) => Number(a.placement === "belowEditor") - Number(b.placement === "belowEditor"));
    const foot: string[] = [];
    for (const value of statuses.values()) {
      const text = clip(plain(value).trim(), 88);
      if (text) foot.push(text);
      if (foot.length >= 16) break;
    }
    const fp = semantic([...next.map(w => [w.key, w.placement, ...w.rows].join("\n")), foot.join("\n")].join("\0"));
    if (fp === fingerprint) return;
    fingerprint = fp; rev++; samples = next; footer = foot; full = undefined;
    summary = [];
    const chips = next.map(w => badge(w.key, w.rows[0].trim()));
    if (foot.length) chips.push({ text: clip(foot.join(" · "), 28) });
    for (const chip of chips) {
      if (jsonBytes({ id, dockRev: rev, dockSummary: [...summary, chip] }) > 248) break;
      summary.push(chip);
    }
  }
  return {
    snapshot(wantFull: boolean): { id: string } & DockFields {
      sample();
      if (!summary.length) return { id };
      if (wantFull) return full ??= details(id, rev, summary, samples, footer);
      return { id, dockRev: rev, dockSummary: summary };
    },
    dispose() {
      disposed = true;
      if (ui.setWidget === setWidget) ui.setWidget = originalWidget;
      if (ui.setStatus === setStatus) ui.setStatus = originalStatus;
      for (const widget of widgets.values()) widget.detach?.();
      widgets.clear(); statuses.clear(); samples = []; footer = []; summary = []; full = undefined;
    },
  };
}
