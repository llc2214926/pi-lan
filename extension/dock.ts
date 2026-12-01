import type { ExtensionUIContext, ExtensionWidgetOptions } from "@earendil-works/pi-coding-agent";
import { replaceControlCharacters, stripTerminalSequences, truncateToWidth, type Component } from "@earendil-works/pi-tui";

import { clipText } from "./text.ts";

type Placement = "aboveEditor" | "belowEditor";
type DockLine = { text: string; cls?: string };
type DockBlock = { key: string; placement: Placement; title: string; lines: DockLine[] };
type Summary = { todos?: string; workflow?: string; diagnostics?: string; statuses: string[] };
export type DockFields = { dockRev?: number; dockSummary?: DockLine[] | Summary; dockBlocks?: DockBlock[]; dockFooter?: string[] };
type Widget = { rows: readonly string[]; placement: Placement; at88?: () => readonly string[]; detach?: () => void };
type Sample = { key: string; placement: Placement; rows: string[] };
type Status = [key: string, text: string];
type WidgetFactory = NonNullable<Parameters<ExtensionUIContext["setWidget"]>[1]>;

const jsonBytes = (value: object | string) => Buffer.byteLength(JSON.stringify(value));
function plain(raw: string) {
  if (raw.length > 8192) return ""; // Never slice into an inline image or an OSC payload.
  const stripped = stripTerminalSequences(raw);
  if (/[\x1b\x80-\x9f]/.test(stripped)) return "";
  return replaceControlCharacters(stripped).trimEnd();
}
function clip(text: string, width: number) {
  // Plain, control-free UTF-8 never occupies more columns than bytes.
  return Buffer.byteLength(text) <= width ? text : stripTerminalSequences(truncateToWidth(text, width, "…"));
}
function semantic(text: string) {
  return text.replace(/[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]/g, "⠋").replace(/\b(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?s\b/g, "0s");
}
function summarize(id: string, rev: number, samples: Sample[], footer: Status[]) {
  const summary: Summary = { statuses: [] }, extra = new Set<string>();
  let active: string | undefined, steps: string | undefined, errors: string | undefined, warnings: string | undefined;
  let lsp = "", sandbox = "";
  function collect(key: string, rows: string[]) {
    const head = rows[0].trim(), label = key + " " + head;
    let known = false;
    if (/todo/i.test(label)) {
      summary.todos ??= rows.join(" ").match(/\b\d{1,6}\/\d{1,6}\b/)?.[0];
      known = !!summary.todos;
    }
    if (/agent|workflow|\d+ active/i.test(label)) {
      const body = rows.join(" ");
      steps ??= body.match(/\b\d{1,6}\/\d{1,6}\b/)?.[0];
      active ??= body.match(/\b(\d{1,6}) active\b/i)?.[1];
      known ||= !!(steps || active);
    }
    if (/lens|diag|\d[EW]\b/i.test(label)) {
      const body = rows.join(" ");
      errors ??= body.match(/\b(\d{1,6})E\b/)?.[1]; warnings ??= body.match(/\b(\d{1,6})W\b/)?.[1];
      known ||= !!(errors || warnings);
    }
    if (/\blsp\b/i.test(label)) { lsp = /\bLSP Active\b/i.test(head) ? "LSP Active" : lsp || "LSP"; known = true; }
    if (/sandbox/i.test(label)) { sandbox = "Sandbox"; known = true; }
    if (!known) extra.add(clip(head, 24));
  }
  for (const { key, rows } of samples) collect(key, rows);
  for (const [key, text] of footer) collect(key, [text]);
  if (steps || active) summary.workflow = [steps, active && `${active} active`].filter(Boolean).join(" · ");
  if (errors || warnings) summary.diagnostics = [errors && `●${errors}E`, warnings && `!${warnings}W`].filter(Boolean).join(" ");
  const fits = (value: Summary | DockLine[]) => jsonBytes({ id, dockRev: rev, dockSummary: value }) <= 248;
  for (const key of ["workflow", "todos", "diagnostics"] as const) {
    if (fits(summary)) break;
    delete summary[key];
  }
  for (const text of [lsp, sandbox, ...extra]) {
    if (!text) continue;
    summary.statuses.push(text);
    if (!fits(summary)) { summary.statuses.pop(); break; }
  }
  const chips: DockLine[] = [];
  function add(text: string | undefined, cls?: string) {
    if (text) { chips.push({ cls, text }); if (!fits(chips)) chips.pop(); }
  }
  add(summary.todos && `Todos ${summary.todos}`, "todo"); add(summary.workflow, "agent");
  add(summary.diagnostics, errors && errors !== "0" ? "err" : "warn");
  if (lsp || sandbox) add([lsp, sandbox].filter(Boolean).join(" / "));
  for (const text of extra) add(text);
  return { summary, chips };
}
function cleanRows(raw: readonly string[]) {
  return raw.slice(0, 16).map(plain).filter(row => row.trim()).map(row => clipText(row, 352));
}
function fingerprint(samples: Sample[], footer: Status[]) {
  return semantic([...samples.map(w => [w.key, w.placement, ...w.rows].join("\n")), ...footer.map(s => s.join("\n"))].join("\0"));
}

// Charge the UTF-8 size of the actual JSON, including escaping, commas and the envelope.
function details(id: string, dockRev: number, summary: Summary, chips: DockLine[], samples: Sample[], footer: Status[]) {
  const dockBlocks: DockBlock[] = [], dockFooter: string[] = [];
  const reply = { id, dockRev, dockBlocks, dockFooter };
  let left = 4096 - jsonBytes(reply) - ',"dockSummary":'.length - Math.max(jsonBytes(summary), jsonBytes(chips));
  if (left < 0) throw new Error("会话标识过长");
  function append<T extends object | string>(to: T[], value: T) {
    const cost = jsonBytes(value) + Number(to.length > 0);
    if (cost > left) return false;
    left -= cost; to.push(value); return true;
  }
  for (const [, text] of footer) {
    if (left < 3072 || !append(dockFooter, clip(text, 88))) break;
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

// Never construct a second plugin instance or take ownership of its inputs, footer or disposal.
export function observeDock(ui: ExtensionUIContext, id: string) {
  const widgets = new Map<string, Widget>(), statuses = new Map<string, string>();
  let disposed = false, dirty = true, nextCheck = 0, rev = 0, hostFP = "", phoneFP: string | undefined;
  let samples: Sample[] = [], phoneSamples: Sample[] | undefined, footer: Status[] = [];
  let summary: Summary = { statuses: [] }, chips: DockLine[] = [];
  let full: ReturnType<typeof details> | undefined;
  const originalWidget = ui.setWidget, forward = originalWidget.bind(ui), originalStatus = ui.setStatus;

  function observeFrames(component: Component, widget: Widget) {
    const original = component.render, invalidate = component.invalidate;
    function wrap<K extends "render" | "invalidate">(key: K, method: Component[K]) {
      const descriptor = Object.getOwnPropertyDescriptor(component, key);
      const installed = Reflect.set(component, key, method);
      return () => {
        if (!installed || component[key] !== method) return;
        if (descriptor) Reflect.defineProperty(component, key, descriptor);
        else Reflect.deleteProperty(component, key);
      };
    }
    let hostWidth: number | undefined, fixed: readonly string[] | undefined;
    widget.at88 = () => {
      if (hostWidth === undefined || hostWidth === 88) return widget.rows;
      if (!fixed) {
        let rows = widget.rows;
        try { rows = original.call(component, 88); } catch { /* Fall back to the last good terminal frame. */ }
        // Some widgets also cache hit-test geometry in render(). Restore the host layout.
        try { widget.rows = original.call(component, hostWidth); } catch { /* Keep the last good frame. */ }
        fixed = rows;
      }
      return fixed;
    };
    const render = (width: number) => {
      const rows = original.call(component, width);
      if (rows !== widget.rows || width !== hostWidth) { widget.rows = rows; hostWidth = width; fixed = undefined; dirty = true; }
      return rows;
    };
    const restoreRender = wrap("render", render);
    // The narrow frame may reuse its array even when hidden detail has changed.
    const restoreInvalidate = wrap("invalidate", () => { fixed = undefined; dirty = true; invalidate.call(component); });
    widget.detach = () => { restoreInvalidate(); restoreRender(); };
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

  function sample(watch: boolean) {
    const now = performance.now(), due = dirty && now >= nextCheck;
    if (!due && (!watch || phoneSamples)) return;
    let changed = false;
    if (due) {
      dirty = false; nextCheck = now + 500; phoneSamples = undefined;
      samples = [];
      for (const [key, widget] of widgets) {
        if (!key || key.length > 96 || key !== plain(key)) continue;
        const rows = cleanRows(widget.rows);
        if (rows.length) samples.push({ key, placement: widget.placement, rows });
        if (samples.length >= 16) break;
      }
      samples.sort((a, b) => Number(a.placement === "belowEditor") - Number(b.placement === "belowEditor"));
      footer = [];
      for (const [key, value] of statuses) {
        const text = plain(value).trim();
        if (text) footer.push([clipText(key, 96), clipText(text, 352)]);
        if (footer.length >= 16) break;
      }
      const fp = fingerprint(samples, footer);
      changed = fp !== hostFP; hostFP = fp;
    }
    if (watch) {
      let custom = false;
      phoneSamples = samples.map(s => {
        const widget = widgets.get(s.key);
        if (!widget?.at88) return s;
        const rows = widget.at88();
        if (rows === widget.rows) return s;
        custom = true;
        return { ...s, rows: cleanRows(rows) };
      }).filter(s => s.rows.length);
      const fp = custom ? fingerprint(phoneSamples, footer) : hostFP;
      if (phoneFP !== undefined) changed = fp !== phoneFP;
      else if (!changed && custom && fp !== hostFP) {
        // A narrow desktop widget may hide counts which become visible at 88 columns.
        changed = JSON.stringify(summarize(id, rev + 1, phoneSamples, footer).summary) !== JSON.stringify(summary);
        if (changed && !due) { dirty = true; return; } // Return the details now; publish the new badges in the next 500 ms window.
      }
      phoneFP = fp;
    } else if (changed) { phoneFP = undefined; }
    if (changed) {
      rev++; full = undefined;
      ({ summary, chips } = summarize(id, rev, phoneSamples ?? samples, footer));
    }
  }
  return {
    snapshot(wantFull: boolean, structured = false, watching = false): { id: string } & DockFields {
      sample(wantFull || watching);
      if (!chips.length) return { id };
      const dockSummary = structured ? summary : chips;
      if (!wantFull) return { id, dockRev: rev, dockSummary };
      full ??= details(id, rev, summary, chips, phoneSamples ?? samples, footer);
      return { ...full, dockSummary };
    },
    dispose() {
      disposed = true;
      if (ui.setWidget === setWidget) ui.setWidget = originalWidget;
      if (ui.setStatus === setStatus) ui.setStatus = originalStatus;
      for (const widget of widgets.values()) widget.detach?.();
      widgets.clear(); statuses.clear(); samples = []; phoneSamples = undefined; footer = []; chips = []; full = undefined;
    },
  };
}
