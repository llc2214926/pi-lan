import type { ExtensionUIContext } from "@earendil-works/pi-coding-agent";
import { stripTerminalSequences, type AutocompleteItem, type AutocompleteProvider, type TUI } from "@earendil-works/pi-tui";

export type CommandItem = { name: string; description: string; argumentHint?: string; source?: string };
type CommandMenu = { prefix: string; items: CommandItem[]; offset: number; selectedIndex: number; total: number };
export type CommandSnapshot = { commandsRev: number; commands: CommandItem[]; commandMenu: CommandMenu | null };

// Pi 1.7 exposes a provider hook, but no public selection getter on Editor. Keep the read-only
// adapter here; a different editor can still serve the directory without mirroring a menu.
type MenuEditor = {
  autocompleteProvider?: AutocompleteProvider; autocompleteState?: string; autocompletePrefix?: string;
  getCursor?(): { line: number; col: number };
  getLines?(): string[];
  autocompleteList?: { filteredItems: AutocompleteItem[]; selectedIndex: number; getVisibleRange(): { startIndex: number; endIndex: number } };
};
const namePattern = /^[^\s/\x00-\x1f\x7f-\x9f]{1,256}$/u;
const clean = (s: string) => stripTerminalSequences(s).split(/[\r\n]/, 1)[0].replace(/[\x00-\x1f\x7f-\x9f]/g, " ").trim().slice(0, 512);

function directoryItem(item: AutocompleteItem, hint?: string): CommandItem[] {
  if (typeof item?.value !== "string" || !namePattern.test(item.value)) return [];
  let description = clean(item.description ?? "");
  // Wrappers may expose only Pi's formatted suggestion instead of the original SlashCommand.
  hint ??= /^(<[^>]+>)(?: — |$)/.exec(description)?.[1];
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
  ui.addAutocompleteProvider?.(provider => {
    upstream = provider; loading = undefined; abort?.abort();
    return provider;
  });

  function refresh() {
    const editor = focused?.();
    if (editor?.autocompleteProvider && (editor.autocompleteProvider === upstream || editor.autocompleteProvider === main?.autocompleteProvider)) main = editor;
    const provider = main?.autocompleteProvider ?? upstream;
    if (!provider || loading === provider) return;
    loading = provider; abort?.abort(); commands = undefined;
    const controller = new AbortController(); abort = controller;
    // Query only the bare slash, once per installed provider. Slow or unsupported providers never block chat polls.
    void Promise.resolve().then(() => provider.getSuggestions(["/"], 0, 1, { signal: controller.signal })).then(result => {
      if (controller.signal.aborted || result?.prefix !== "/") return;
      const raw = (provider as { commands?: { name?: string; argumentHint?: string }[] }).commands;
      const hints = new Map(Array.isArray(raw) ? raw.filter(c => c.name && c.argumentHint).map(c => [c.name, clean(c.argumentHint!)]) : []);
      const next = result.items.flatMap(item => directoryItem(item, hints.get(item.value)));
      const signature = JSON.stringify(next);
      if (signature !== fingerprint) { fingerprint = signature; rev++; }
      commands = next; known = new Map(next.map(c => [c.name, c]));
    }).catch(() => { /* An incompatible provider disables suggestions, not the session. */ });
  }
  return {
    attach(tui: TUI) {
      const host = tui as TUI & { getFocusedComponent?(): MenuEditor | undefined };
      focused = () => host.getFocusedComponent?.();
      const editor = focused(); // The pairing factory runs before its overlay takes focus.
      if (editor?.autocompleteProvider) main = editor;
      refresh();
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
