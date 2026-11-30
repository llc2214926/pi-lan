import { basename } from "node:path";
import { homedir, hostname } from "node:os";
import { execFileSync, spawnSync } from "node:child_process";
import { VERSION, type ExtensionAPI, type ExtensionContext, type MessageEndEvent } from "@earendil-works/pi-coding-agent";
import { truncateToWidth } from "@earendil-works/pi-tui";
import { interfaces, RequestError, startBridge, type Line } from "./bridge.ts";
import { observeDock } from "./dock.ts";
import { renderQrHalfBlocks } from "./qr.ts";

type Message = MessageEndEvent["message"];
type Block = { type: string; text?: string };

function visibleText(content: string | readonly Block[]) {
  if (typeof content === "string") return content;
  // Tool calls already have running/result rows; they are not assistant text.
  return content.map(b => {
    if (b.type === "text") return b.text;
    return b.type === "image" ? "[图片]" : "";
  }).filter(Boolean).join("\n");
}
function line(id: string, role: string, text: string, extra?: Partial<Line>): Line | null {
  if (!text) return null;
  return { id, role, text: text.length > 16000 ? `${text.slice(0, 16000)}\n…（过长，请在电脑查看全文）` : text, ...extra };
}
function messageLine(id: string, m: Message): Line | null {
  switch (m.role) {
    case "user": return line(id, "user", visibleText(m.content), { time: m.timestamp });
    case "assistant": {
      const failed = m.stopReason === "error";
      let text = visibleText(m.content);
      if (!text.trim()) {
        if (!failed && m.stopReason !== "aborted") return null;
        text = failed ? "[模型出错]" : "[已停止]";
      }
      return line(id, "assistant", text,
        { time: m.timestamp, state: failed ? "error" : undefined });
    }
    case "toolResult": return line(id, "tool", `${m.toolName} · ${m.isError ? "失败" : "完成"}\n${visibleText(m.content)}`,
      { tool: m.toolName, state: m.isError ? "error" : "done" });
    case "bashExecution": return line(id, "tool", `$ ${m.command}\n${m.output}`, { tool: "bash", state: m.exitCode ? "error" : "done" });
    case "custom": return m.display ? line(id, "notice", visibleText(m.content)) : null;
    default: return null;
  }
}
function page(ctx: ExtensionContext, before: string | null) {
  const entries = ctx.sessionManager.getBranch();
  let i = before === null ? entries.length : entries.findIndex(e => e.id === before);
  if (i < 0) throw new RequestError(409, "会话分支已变化，请返回最新消息");
  const rows: Line[] = [];
  const floor = Math.max(0, i - 1000);
  while (i > floor && rows.length < 40) {
    const e = entries[--i];
    let row: Line | null = null;
    if (e.type === "message") row = messageLine(e.id, e.message);
    else if (e.type === "custom_message" && e.display) row = line(e.id, "notice", visibleText(e.content));
    if (row) rows.push(row);
  }
  return { messages: rows.reverse(), before: i > 0 ? entries[i].id : null };
}

function gitBranch(cwd: string) {
  try { return execFileSync("git", ["symbolic-ref", "--short", "HEAD"], { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 750 }).trim(); }
  catch { return undefined; } // A shared session need not be in a Git checkout.
}

async function showPairing(ctx: ExtensionContext, link: string, signal: AbortSignal) {
  if (ctx.mode !== "tui") {
    ctx.ui.notify(`将完整链接粘贴到 Pi LAN。持有者可以读写本会话，请勿转发。\n${link}`, "info");
    return;
  }
  const qr = renderQrHalfBlocks(link);
  await ctx.ui.custom<void>((tui, theme, keys, done) => {
    let hint = "⌖ 用 Pi LAN 扫码 · C 复制链接 · Esc 隐藏";
    const close = () => done();
    if (signal.aborted) close();
    else signal.addEventListener("abort", close, { once: true });
    return {
      render(width) {
        const rows = tui.terminal.rows;
        const info = theme.fg("accent", truncateToWidth(hint, width));
        if (width >= qr.width && rows >= qr.lines.length) {
          const pad = " ".repeat(Math.floor((width - qr.width) / 2));
          const image = qr.lines.map(row => `${pad}${row}`);
          if (rows > image.length) image.push(info);
          if (rows > image.length && width >= link.length) image.push(link);
          return image;
        }
        // A cropped QR cannot be scanned. Keep copy/paste usable in short or narrow panes.
        const chunk = Math.max(1, width);
        return [info, ...Array.from({ length: Math.ceil(link.length / chunk) }, (_, i) => link.slice(i * chunk, (i + 1) * chunk))];
      },
      handleInput(data) {
        if (keys.matches(data, "tui.select.cancel")) close();
        if (data.toLowerCase() === "c") {
          const copy = spawnSync("pbcopy", [], { input: link, stdio: ["pipe", "ignore", "ignore"], timeout: 1500 });
          hint = copy.status === 0 ? "已复制配对链接 · 请勿转发 · Esc 隐藏" : "复制失败，请选中链接复制或扩大终端扫码";
          tui.requestRender();
        }
      },
      dispose() { signal.removeEventListener("abort", close); },
      invalidate() {},
    };
  }, { overlay: true, overlayOptions: { anchor: "center", width: link.length } });
}

export default function (pi: ExtensionAPI) {
  const version = /^([1-9]\d*)\.(0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(VERSION);
  if (!version || version[0] !== VERSION || (version[1] === "1" && Number(version[2]) < 7)) {
    throw new Error("pi-lan requires Pi >=1.7.0 (stable)");
  }
  let share: Awaited<ReturnType<typeof startBridge>> | undefined;
  let live: Message | undefined;
  const activeTools = new Map<string, Line>();
  let dock: ReturnType<typeof observeDock> | undefined;
  let revision = 0, generation = 0, paired = false;
  let dialog: AbortController | undefined;
  pi.on("session_start", (_e, ctx) => {
    dock?.dispose();
    dock = ctx.mode === "tui" ? observeDock(ctx.ui, ctx.sessionManager.getSessionId()) : undefined;
  });
  pi.on("message_update", e => { if (share) { live = e.message; revision++; } });
  pi.on("message_end", e => { if (e.message.role === "assistant") { live = undefined; revision++; } });
  pi.on("tool_execution_start", e => {
    if (!share || e.parentToolCallId) return;
    activeTools.set(e.toolCallId, { id: e.toolCallId, role: "tool", tool: e.toolName, state: "running", text: `${e.toolName} · 运行中` });
    revision++;
  });
  pi.on("tool_execution_end", e => { if (activeTools.delete(e.toolCallId)) revision++; });
  pi.on("agent_end", () => { live = undefined; activeTools.clear(); revision++; });

  function close() {
    generation++;
    share?.close(); share = undefined; live = undefined; paired = false; activeTools.clear();
    dialog?.abort(); dialog = undefined;
  }
  pi.on("session_shutdown", () => { close(); dock?.dispose(); dock = undefined; });

  pi.registerCommand("lan", {
    description: "共享当前会话到 iPhone：/lan [本机局域网 IP]，关闭用 /lan off",
    handler: async (args, ctx) => {
      const arg = args.trim();
      if (arg === "off") { close(); ctx.ui.setStatus("pi-lan", undefined); ctx.ui.notify("局域网共享已关闭", "info"); return; }
      if (!share) {
        const options = interfaces();
        const labels = options.map(n => `${n.address} (${n.name})`);
        let nic = options.find(n => n.address === arg || (!arg && options.length === 1));
        const canChoose = !arg && options.length > 1 && ctx.hasUI;
        if (!nic && !canChoose) {
          ctx.ui.notify(labels.length ? `请指定手机同网段的地址：\n${labels.map(label => `/lan ${label}`).join("\n")}` : "没有可用的局域网 IPv4，请先连接 Wi-Fi 或以太网。", "warning");
          return;
        }
        const current = ++generation;
        dialog?.abort();
        if (!nic) {
          const picker = new AbortController(); dialog = picker;
          try {
            const choice = await ctx.ui.select("选择与手机同网段的本机地址", labels, { signal: picker.signal });
            if (choice === undefined || current !== generation) return;
            nic = options[labels.indexOf(choice)];
            if (!nic) return;
          } finally { if (dialog === picker) dialog = undefined; }
        }
        const name = () => pi.getSessionName() || basename(ctx.cwd) || "Pi 会话";
        const branch = gitBranch(ctx.cwd), host = hostname();
        const cwd = ctx.cwd.startsWith(`${homedir()}/`) ? `~${ctx.cwd.slice(homedir().length)}` : ctx.cwd;
        try {
          const next = await startBridge(nic, {
            revision: () => JSON.stringify([ctx.sessionManager.getLeafId(), name(), ctx.model?.id, ctx.thinkingLevel, ctx.isIdle(), revision]),
            dock: (full, structured, watching) => dock?.snapshot(full, structured, watching) ?? { id: ctx.sessionManager.getSessionId() },
            snapshot: before => {
              const usage = ctx.getContextUsage?.();
              return { id: ctx.sessionManager.getSessionId(), name: name(), busy: !ctx.isIdle(), host, cwd, branch,
                model: [ctx.model?.id, ctx.thinkingLevel].filter(Boolean).join(" · "), tokens: usage?.tokens ?? undefined, percent: usage?.percent ?? undefined,
                ...page(ctx, before), live: !before && live ? messageLine("stream", live) : null, activeTools: before ? [] : [...activeTools.values()] };
            },
            message: (text, deliverAs = "steer") => pi.sendUserMessage(text, { deliverAs, expandPromptTemplates: false }),
            abort: () => { if (!ctx.isIdle()) ctx.abort(); },
            onPair: () => {
              if (current !== generation) return;
              if (!paired) ctx.ui.setStatus("pi-lan", "iPhone 已连接 · /lan off");
              paired = true; dialog?.abort();
            },
          });
          if (current !== generation) { next.close(); return; }
          share = next;
        } catch (error) {
          if (current === generation) ctx.ui.notify(`无法开启共享（需要 openssl 和可监听的局域网地址）：${error instanceof Error ? error.message : "未知错误"}`, "error");
          return;
        }
      }
      if (!paired) ctx.ui.setStatus("pi-lan", "iPhone 等待扫码 · /lan off");
      dialog?.abort();
      const shown = new AbortController(); dialog = shown;
      try { await showPairing(ctx, share.link, shown.signal); }
      finally { if (dialog === shown) dialog = undefined; }
    },
  });
}
