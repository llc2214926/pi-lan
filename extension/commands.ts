import type { ExtensionAPI, ExtensionUIContext } from "@earendil-works/pi-coding-agent";
import { stripTerminalSequences, type AutocompleteItem, type AutocompleteProvider, type EditorComponent, type TUI } from "@earendil-works/pi-tui";
import { RequestError, type NativeInput, type PreparedInput } from "./bridge.ts";
import { clipText } from "./text.ts";

export type CommandItem = { name: string; description: string; argumentHint?: string; source?: string };
type CommandMenu = { prefix: string; items: CommandItem[]; offset: number; selectedIndex: number; total: number };
export type CommandSnapshot = { commandsRev: number; commands: CommandItem[]; commandMenu: CommandMenu | null };

// InteractiveMode.setupEditorSubmitHandler handles these before AgentSession.prompt().
// Pi 1.7 doesn't expose its TUI dispatcher or its argument rules through pi.getCommands().
const tuiExact = new Set("settings scoped-models share copy session changelog hotkeys fork clone tree trust logout new reload debug arminsayshi dementedelves resume quit".split(" "));
const tuiWithArgs = new Set("model thinking export import bug name login compact".split(" "));

export function prepareInput(pi: ExtensionAPI, commands: ReturnType<typeof observeCommands> | undefined,
  { text: raw, deliverAs, commandOnly }: NativeInput): PreparedInput {
  const text = raw.trim(), slash = text.startsWith("/");
  let resource = false;
  if (slash) {
    const space = text.indexOf(" "), name = text.slice(1, space < 0 ? undefined : space);
    if ((space < 0 && tuiExact.has(name)) || tuiWithArgs.has(name)) {
      if (!commands) throw new RequestError(422, "此命令需要电脑上的 Pi 交互终端，未作为消息发送");
      return { kind: "command", run: commands.builtin(text, name, commandOnly) };
    }
    // Extension/skill invocations split on the first ASCII space; templates also accept e.g. a newline.
    const template = /^\/(\S+)/u.exec(text)?.[1];
    resource = pi.getCommands().some(c => c.name === (c.source === "prompt" ? template : name));
  }
  if (commandOnly && !resource) throw new RequestError(422, "此命令或参数形式在当前会话不可用，未作为消息发送");
  return { kind: resource ? "command" : "message", queueable: !resource, queueText: slash ? text : raw, run: () => pi.sendUserMessage(slash ? text : raw,
    { deliverAs, expandPromptTemplates: true }) };
}

// Pi exposes a provider hook, but no public selection getter on Editor.
type MenuEditor = Partial<Pick<EditorComponent, "onSubmit" | "getText">> & {
  autocompleteProvider?: AutocompleteProvider; autocompleteState?: string; autocompletePrefix?: string;
  getCursor?(): { line: number; col: number };
  getLines?(): string[];
  autocompleteList?: { filteredItems: AutocompleteItem[]; selectedIndex: number; getVisibleRange(): { startIndex: number; endIndex: number } };
};
const namePattern = /^[^\s/\p{Cc}]{1,256}$/u;
const clean = (s: string) => clipText(stripTerminalSequences(s).split(/[\r\n]/, 1)[0].replace(/\p{Cc}/gu, " ").trim(), 512);

function directoryItem(item: AutocompleteItem, argumentHint?: string): CommandItem[] {
  if (typeof item?.value !== "string" || !namePattern.test(item.value)) return [];
  let description = clean(item.description ?? "");
  // Wrappers may expose only Pi's formatted suggestion instead of the original SlashCommand.
  const hint = argumentHint ?? /^(<[^>]+>)(?: — |$)/.exec(description)?.[1];
  if (hint && (description === hint || description.startsWith(`${hint} — `))) description = description.slice(hint.length).replace(/^ — /, "");
  const tag = /^\[([upt](?::[^\]\s]+)?)\](?: |$)/.exec(description);
  return [{ name: item.value, description: description.slice(tag?.[0].length ?? 0), ...(hint && { argumentHint: hint }), ...(tag && { source: tag[1] }) }];
}

function menu(editor: MenuEditor | undefined, known: ReadonlyMap<string, CommandItem>): CommandMenu | null {
  const prefix = editor?.autocompletePrefix, list = editor?.autocompleteList;
  if (editor?.autocompleteState !== "regular" || !list || !prefix?.startsWith("/") ||
      (prefix !== "/" && !namePattern.test(prefix.slice(1)))) return null;
  const cursor = editor.getCursor?.();
  if (cursor?.line !== 0 || editor.getLines?.()[0]?.slice(0, cursor.col).trimStart() !== prefix) return null;
  const total = list.filteredItems?.length, selectedIndex = list.selectedIndex;
  if (!Array.isArray(list.filteredItems) || !Number.isInteger(selectedIndex) || selectedIndex < 0 || selectedIndex >= total || typeof list.getVisibleRange !== "function") return null;
  const { startIndex, endIndex } = list.getVisibleRange();
  if (!(0 <= startIndex && startIndex <= selectedIndex && selectedIndex < endIndex && endIndex <= total)) return null;
  const offset = Math.max(startIndex, Math.min(selectedIndex - 2, endIndex - 5));
  const items: CommandItem[] = [];
  for (const row of list.filteredItems.slice(offset, Math.min(endIndex, offset + 5))) {
    const cmd = known.get(row.value);
    if (!cmd) return null; // Never forward file names, argument completions or arbitrary provider text.
    items.push(cmd);
  }
  return { prefix, items, offset, selectedIndex, total };
}

export function observeCommands(ui: ExtensionUIContext) {
  let upstream: AutocompleteProvider | undefined, loading: AutocompleteProvider | undefined, abort: AbortController | undefined;
  let focused: (() => MenuEditor | undefined) | undefined, main: MenuEditor | undefined;
  let commands: CommandItem[] | undefined, known = new Map<string, CommandItem>(), fingerprint = "", rev = 0;
  let retryAt = Infinity;
  ui.addAutocompleteProvider?.(provider => {
    upstream = provider; loading = undefined; abort?.abort();
    return provider;
  });

  function refresh() {
    const editor = focused?.();
    if (editor?.autocompleteProvider && (editor.autocompleteProvider === upstream || editor.autocompleteProvider === main?.autocompleteProvider)) main = editor;
    const provider = main?.autocompleteProvider ?? upstream;
    if (!provider || (loading === provider && performance.now() < retryAt)) return;
    loading = provider; retryAt = Infinity; abort?.abort(); commands = undefined;
    const controller = new AbortController(); abort = controller;
    // Keep a successful directory. On failure the next poll can retry without a hot loop.
    void Promise.resolve().then(() => provider.getSuggestions(["/"], 0, 1, { signal: controller.signal })).then(result => {
      if (controller.signal.aborted) return;
      if (result?.prefix !== "/") { retryAt = performance.now() + 2000; return; }
      const raw = (provider as { commands?: { name?: string; argumentHint?: string }[] }).commands;
      const hints = new Map(Array.isArray(raw) ? raw.filter(c => c.name && c.argumentHint).map(c => [c.name, clean(c.argumentHint!)]) : []);
      const next = result.items.flatMap(item => directoryItem(item, hints.get(item.value)));
      const signature = JSON.stringify(next);
      if (signature !== fingerprint) { fingerprint = signature; rev++; }
      commands = next; known = new Map(next.map(c => [c.name, c]));
    }).catch(() => { if (!controller.signal.aborted) retryAt = performance.now() + 2000; });
  }
  return {
    attach(tui: TUI) {
      const host = tui as TUI & { getFocusedComponent?(): MenuEditor | undefined };
      focused = () => host.getFocusedComponent?.();
      const editor = focused(); // The pairing factory runs before its overlay takes focus.
      if (!main && editor?.autocompleteProvider) main = editor;
      refresh();
    },
    builtin(text: string, name: string, fromMenu: boolean) {
      refresh();
      const editor = focused?.();
      if (!editor || editor !== main || !editor.onSubmit || !editor.getText) {
        throw new RequestError(409, "无法确认电脑上的 Pi 主编辑器，手机命令未执行；请在桌面 Pi 编辑器中运行此命令");
      }
      // Native built-ins can clear the editor. Only consume an empty draft or this exact mirrored completion.
      const draft = editor.getText();
      if (draft) {
        const mirrored = fromMenu ? menu(editor, known) : null;
        if (mirrored?.prefix !== draft || !mirrored.items.some(c => c.name === name)) {
          throw new RequestError(409, "电脑输入框有未提交的草稿，请先在电脑处理；命令未执行");
        }
      }
      return editor.onSubmit.bind(editor, text);
    },
    read(): CommandSnapshot | undefined {
      try {
        refresh();
        if (!commands) return undefined;
        const active = focused?.();
        return { commandsRev: rev, commands, commandMenu: active && active === main ? menu(active, known) : null };
      } catch { return undefined; } // An opaque custom editor must not break ordinary chat snapshots.
    },
    dispose() { abort?.abort(); focused = undefined; main = undefined; commands = undefined; known.clear(); },
  };
}
