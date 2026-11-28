import { basename } from "node:path";
import { VERSION, type ExtensionAPI, type ExtensionContext, type MessageEndEvent, type SessionEntry } from "@earendil-works/pi-coding-agent";
import { interfaces, RequestError, startBridge, type Line } from "./bridge.ts";

type Message = MessageEndEvent["message"];
type Block = { type: string; text?: string; name?: string };
function visibleText(content: string | readonly Block[]) {
  if (typeof content === "string") return content;
  return content.map(b => b.type === "text" ? b.text : b.type === "toolCall" ? `→ ${b.name}` : b.type === "image" ? "[图片]" : "").filter(Boolean).join("\n");
}
function line(id: string, role: string, text: string): Line | null {
  return text ? { id, role, text: text.length > 16000 ? text.slice(0, 16000) + "\n…（过长，请在电脑查看全文）" : text } : null;
}
function messageLine(id: string, m: Message): Line | null {
  switch (m.role) {
    case "user": return line(id, "user", visibleText(m.content));
    case "assistant": return line(id, "assistant", visibleText(m.content) || (m.stopReason === "error" ? "[模型出错]" : m.stopReason === "aborted" ? "[已停止]" : ""));
    case "toolResult": return line(id, "tool", `${m.toolName} · ${m.isError ? "失败" : "完成"}\n${visibleText(m.content)}`);
    case "bashExecution": return line(id, "tool", `$ ${m.command}\n${m.output}`);
    case "custom": return m.display ? line(id, "notice", visibleText(m.content)) : null;
    default: return null;
  }
}
function page(ctx: ExtensionContext, before: string | null) {
  const entries = ctx.sessionManager.getBranch(); // Never follow an arbitrary client-supplied entry into another branch.
  let i = before === null ? entries.length : entries.findIndex(e => e.id === before);
  if (i < 0) throw new RequestError(409, "会话分支已变化，请返回最新消息");
  const rows: Line[] = [];
  while (i > 0 && rows.length < 40) {
    const e: SessionEntry = entries[--i];
    const row = e.type === "message" ? messageLine(e.id, e.message) :
      e.type === "custom_message" && e.display ? line(e.id, "notice", visibleText(e.content)) : null;
    if (row) rows.push(row);
  }
  return { messages: rows.reverse(), before: i > 0 ? rows[0].id : null };
}

export default function (pi: ExtensionAPI) {
  const version = /^([1-9]\d*)\.(0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(VERSION);
  if (!version || version[0] !== VERSION || (version[1] === "1" && Number(version[2]) < 7)) {
    throw new Error("pi-lan requires Pi >=1.7.0 (stable)");
  }

  let share: Awaited<ReturnType<typeof startBridge>> | undefined;
  let live: Message | undefined;
  let revision = 0, generation = 0;
  pi.on("message_update", event => { if (share) { live = event.message; revision++; } });
  pi.on("message_end", event => { if (event.message.role === "assistant") { live = undefined; revision++; } });
  function close() { generation++; share?.close(); share = undefined; live = undefined; }
  pi.on("session_shutdown", close);

  pi.registerCommand("lan", {
    description: "共享当前会话到 iPhone：/lan [本机局域网 IP]，关闭用 /lan off",
    handler: async (args, ctx) => {
      const arg = args.trim();
      if (arg === "off") { close(); ctx.ui.setStatus("pi-lan", undefined); ctx.ui.notify("局域网共享已关闭", "info"); return; }
      if (!share) {
        const options = interfaces();
        const nic = arg ? options.find(n => n.address === arg) : options.length === 1 ? options[0] : undefined;
        if (!nic) {
          ctx.ui.notify(options.length ? "请指定手机同网段的地址：\n" + options.map(n => `/lan ${n.address} (${n.name})`).join("\n") : "没有可用的局域网 IPv4，请先连接 Wi-Fi 或以太网。", "warning");
          return;
        }
        const current = ++generation;
        const name = () => pi.getSessionName() || basename(ctx.cwd) || "Pi 会话";
        try {
          const next = await startBridge(nic, {
            revision: () => JSON.stringify([ctx.sessionManager.getLeafId(), name(), ctx.isIdle(), revision]),
            snapshot: before => ({ id: ctx.sessionManager.getSessionId(), name: name(), busy: !ctx.isIdle(), ...page(ctx, before), live: !before && live ? messageLine("stream", live) : null }),
            message: text => pi.sendUserMessage(text, { deliverAs: "steer", expandPromptTemplates: false }),
            abort: () => { if (!ctx.isIdle()) ctx.abort(); },
          });
          if (current !== generation) { next.close(); return; }
          share = next;
        } catch (error) {
          if (current === generation) ctx.ui.notify(`无法开启共享（需要 openssl 和可监听的局域网地址）：${error instanceof Error ? error.message : "未知错误"}`, "error");
          return;
        }
      }
      ctx.ui.setStatus("pi-lan", "iPhone 共享中 · /lan off");
      ctx.ui.notify(`将以下完整链接粘贴到 Pi LAN。持有链接即可读写本会话，请勿转发。\n${share.link}`, "info");
    },
  });
}
