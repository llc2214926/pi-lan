import { basename } from "node:path";
import { homedir, hostname } from "node:os";
import { execFile, execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { boundedText, clipText, visibleText } from "./text.ts";
import { VERSION, type ExtensionAPI, type ExtensionContext, type MessageEndEvent } from "@earendil-works/pi-coding-agent";
import { interfaces, RequestError, startBridge, type InputHistory, type Line, type ModelItem, type Snapshot as BridgeSnapshot } from "./bridge.ts";
import { observeCommands, prepareInput } from "./commands.ts";
import { observeDock } from "./dock.ts";
import { showPairing } from "./pairing.ts";
import { QuestionRegistry, questionEvents, verifiedQuestionTool } from "./questions.ts";
import { InputQueueMirror } from "./input-queue.ts";
import { HistoryPaginator } from "./pagination.ts";

type Message = MessageEndEvent["message"];
type SessionEntry = ReturnType<ExtensionContext["sessionManager"]["getBranch"]>[number];
const MAX_LINE_TEXT = 16000, MAX_QUEUED_MATCH = MAX_LINE_TEXT + 1;
function line(id: string, role: string, text: string, extra?: Partial<Line>): Line | null {
  if (!text) return null;
  return { id, role, text: clipText(text, MAX_LINE_TEXT) + (text.length > MAX_LINE_TEXT ? "\n…（过长，请在电脑查看全文）" : ""), ...extra };
}
export function messageLine(id: string, m: Message): Line | null {
  switch (m.role) {
    case "user": return line(id, "user", visibleText(m.content, MAX_LINE_TEXT + 1), { time: m.timestamp });
    case "assistant": {
      const failed = m.stopReason === "error";
      let text = visibleText(m.content, MAX_LINE_TEXT + 1);
      if (!text.trim()) {
        const content: string | readonly { type: string; text?: string }[] = m.content;
        const hasVisible = typeof content === "string" ? /\S/u.test(content) : content.some(block =>
          block.type === "image" || (block.type === "text" && /\S/u.test(block.text ?? "")));
        if (hasVisible) text = "[消息过长，请在电脑查看全文]";
        else {
          if (!failed && m.stopReason !== "aborted") return null;
          text = failed ? "[模型出错]" : "[已停止]";
        }
      }
      return line(id, "assistant", text,
        { time: m.timestamp, state: failed ? "error" : undefined });
    }
    case "toolResult": return line(id, "tool", boundedText([`${m.toolName} · ${m.isError ? "失败" : "完成"}\n`, visibleText(m.content, MAX_LINE_TEXT + 1)], MAX_LINE_TEXT + 1),
      // +1: line() 截到 MAX_LINE_TEXT 并靠多出的那 1 位触发“过长”后缀。
      { tool: m.toolName, state: m.isError ? "error" : "done" });
    case "bashExecution": return line(id, "tool", boundedText(["$ ", m.command, "\n", m.output], MAX_LINE_TEXT + 1), { tool: "bash", state: m.cancelled ? "stopped" : m.exitCode === 0 ? "done" : "error" });
    case "custom": return m.display ? line(id, "notice", visibleText(m.content, MAX_LINE_TEXT + 1)) : null;
    default: return null;
  }
}
function page(ctx: ExtensionContext, before: string | null, pager: HistoryPaginator<SessionEntry>) {
  return pager.page(ctx.sessionManager, ctx.sessionManager.getSessionId(), before, e => {
    if (e.type === "message") return messageLine(e.id, e.message);
    if (e.type === "custom_message" && e.display) return line(e.id, "notice", visibleText(e.content, MAX_LINE_TEXT + 1));
    return null;
  }, () => new RequestError(409, "会话分支已变化，请返回最新消息"));
}

// Never serialize Pi's model objects: they can include provider URLs and private headers.
function modelItem({ provider, id, name }: ModelItem): ModelItem { return { provider, id, name }; }
function sessionModels(ctx: ExtensionContext) {
  const available = ctx.modelRegistry.getAvailable(), scoped = ctx.scopedModels;
  if (!scoped.length) return available;
  const byKey = new Map(available.map(m => [`${m.provider}\0${m.id}`, m]));
  return scoped.flatMap(({ model }) => byKey.get(`${model.provider}\0${model.id}`) ?? []);
}

function branchReader(cwd: string) {
  const args = ["symbolic-ref", "--short", "HEAD"];
  let branch: string | undefined;
  try { branch = execFileSync("git", args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 750 }).trim(); }
  catch { /* Detached HEAD or not a Git checkout. */ }
  let nextCheck = performance.now() + 3000;
  return () => {
    if (performance.now() >= nextCheck) {
      nextCheck = Infinity;
      execFile("git", args, { cwd, encoding: "utf8", timeout: 750 }, (error, out) => {
        branch = error ? undefined : out.trim(); nextCheck = performance.now() + 3000;
      });
    }
    return branch;
  };
}

export default function (pi: ExtensionAPI) {
  const version = /^([1-9]\d*)\.(0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(VERSION);
  if (!version || version[0] !== VERSION || (version[1] === "1" && Number(version[2]) < 8)) {
    throw new Error("pi-lan requires Pi >=1.8.0 (stable)");
  }
  const pager = new HistoryPaginator<SessionEntry>();
  let share: Awaited<ReturnType<typeof startBridge>> | undefined;
  const instanceId = randomUUID(), accepted: InputHistory = new Map();
  const queue = new InputQueueMirror();
  const questions = new QuestionRegistry("", (channel, payload) => pi.events.emit(channel, payload));
  pi.events.on(questionEvents.prompt, payload => questions.prompt(payload));
  pi.events.on(questionEvents.blocked, payload => questions.blocked(payload));
  pi.events.on(questionEvents.result, payload => questions.result(payload));
  let live: Message | undefined;
  const activeTools = new Map<string, Line>();
  let commands: ReturnType<typeof observeCommands> | undefined;
  let dock: ReturnType<typeof observeDock> | undefined;
  let revision = 0, generation = 0, paired = false;
  let dialog: AbortController | undefined;
  pi.on("session_start", (_e, ctx) => {
    pager.reset();
    queue.sync(false);
    commands?.dispose();
    commands = ctx.mode === "tui" ? observeCommands(ctx.ui) : undefined;
    questions.setSession(ctx.sessionManager.getSessionId());
    dock?.dispose();
    dock = ctx.mode === "tui" ? observeDock(ctx.ui, ctx.sessionManager.getSessionId()) : undefined;
  });
  pi.on("message_update", e => { live = e.message; revision++; });
  pi.on("message_end", e => {
    if (e.message.role === "user" && "content" in e.message) {
      const text = visibleText(e.message.content, MAX_QUEUED_MATCH);
      setImmediate(() => queue.consume(text));
    } else if (e.message.role === "assistant") { live = undefined; revision++; }
  });
  pi.on("tool_execution_start", (e, ctx) => {
    if (!e.parentToolCallId && e.toolName === "ask_user_question") {
      questions.startTool(e.toolCallId, e.toolName, verifiedQuestionTool(pi.getAllTools()), ctx.mode === "tui", e.args);
    }
    if (e.parentToolCallId) return;
    activeTools.set(e.toolCallId, { id: e.toolCallId, role: "tool", tool: e.toolName, state: "running", text: `${e.toolName} · 运行中` });
    revision++;
  });
  pi.on("tool_execution_end", e => { questions.endTool(e.toolCallId); if (activeTools.delete(e.toolCallId)) revision++; });
  pi.on("agent_end", () => { live = undefined; activeTools.clear(); revision++; });

  function close() {
    pager.reset();
    generation++;
    share?.close(); share = undefined; paired = false;
    dialog?.abort(); dialog = undefined;
  }
  pi.on("session_shutdown", () => { close(); live = undefined; activeTools.clear(); accepted.clear(); queue.sync(false); questions.clear(); commands?.dispose(); commands = undefined; dock?.dispose(); dock = undefined; });

  pi.registerCommand("lan", {
    description: "共享当前会话到 iPhone：/lan [本机局域网 IP]，关闭用 /lan off",
    handler: async (args, ctx) => {
      const arg = args.trim();
      if (arg === "off") { close(); ctx.ui.setStatus("pi-lan", undefined); ctx.ui.notify("局域网共享已关闭", "info"); return; }
      const options = interfaces();
      const labels = options.map(n => `${n.address} (${n.name})`);
      const addresses = options.map(n => `/lan ${n.address}`);
      const address = share?.link.slice("pilan://".length).split(":", 1)[0];
      const currentNic = options.find(n => n.address === address);
      if (arg && !options.some(n => n.address === arg)) {
        ctx.ui.notify(labels.length ? `请指定当前可用的地址：\n${addresses.join("\n")}` : "没有可用的局域网 IPv4，请先连接 Wi-Fi 或以太网。", "warning");
        return;
      }
      if (share && ((arg && arg !== address) || (!arg && !currentNic))) {
        close();
        ctx.ui.setStatus("pi-lan", undefined);
      }
      if (!share) {
        let nic = options.find(n => n.address === arg || (!arg && options.length === 1));
        const canChoose = !arg && options.length > 1 && ctx.hasUI;
        if (!nic && !canChoose) {
          ctx.ui.notify(labels.length ? `请指定手机同网段的地址：\n${addresses.join("\n")}` : "没有可用的局域网 IPv4，请先连接 Wi-Fi 或以太网。", "warning");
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
        const branch = branchReader(ctx.cwd), host = hostname();
        const stream = () => ({ id: ctx.sessionManager.getSessionId(), instanceId,
          live: live ? messageLine("stream", live) : null, activeTools: [...activeTools.values()] });
        const cwd = ctx.cwd.startsWith(`${homedir()}/`) ? `~${ctx.cwd.slice(homedir().length)}` : ctx.cwd;
        const queueSnapshot = () => {
          queue.sync(ctx.hasPendingMessages() || !ctx.isIdle());
          return queue.values();
        };
        try {
          const next = await startBridge(nic, {
            revision: () => {
              queueSnapshot();
              return JSON.stringify([
                instanceId, ctx.sessionManager.getSessionId(), ctx.sessionManager.getLeafId(), name(), branch(),
                ctx.model?.provider, ctx.model?.id, ctx.thinkingLevel, ctx.isIdle(), queue.revision,
              ]);
            },
            stream: { revision: () => revision, read: stream },
            dock: (full, structured, watching) => dock?.snapshot(full, structured, watching) ?? { id: ctx.sessionManager.getSessionId() },
            commands: () => {
              const state = commands?.read();
              return state && { id: ctx.sessionManager.getSessionId(), ...state };
            },
            models: () => ({ id: ctx.sessionManager.getSessionId(), models: sessionModels(ctx).map(modelItem) }),
            questions: () => {
              const id = ctx.sessionManager.getSessionId();
              return { id, ...questions.snapshot(id) };
            },
            answerQuestion: async (sessionId, toolCallId, requestId, answers) => {
              if (sessionId !== ctx.sessionManager.getSessionId()) throw new RequestError(409, "会话已更换，请重新扫码");
              return await questions.answer(sessionId, toolCallId, requestId, answers);
            },
            questionReceipt: requestId => questions.lookup(ctx.sessionManager.getSessionId(), requestId),
            selectModel: async (sessionId, provider, id) => {
              if (sessionId !== ctx.sessionManager.getSessionId()) throw new RequestError(409, "会话已更换，请重新扫码");
              const model = sessionModels(ctx).find(m => m.provider === provider && m.id === id);
              if (!model) throw new RequestError(422, "该模型已不在当前会话的可选列表中，请刷新列表");
              if (ctx.model?.provider === provider && ctx.model.id === id) return;
              const selected = await pi.setModel(model).catch(() => false);
              if (!selected) throw new RequestError(422, "未能确认切换，请检查电脑上的模型和提供商配置");
            },
            snapshot: before => {
              const usage = ctx.getContextUsage?.();
              const snapshot: BridgeSnapshot = {
                name: name(), busy: !ctx.isIdle(), host, cwd, branch: branch(),
                nativeInput: before === null || undefined,
                modelPicker: before === null ? { current: ctx.model && modelItem(ctx.model) } : undefined,
                model: [ctx.model?.id, ctx.thinkingLevel].filter(Boolean).join(" · "), tokens: usage?.tokens ?? undefined, percent: usage?.percent ?? undefined,
                ...page(ctx, before, pager), ...(before === null ? stream() : { id: ctx.sessionManager.getSessionId(), instanceId, live: null, activeTools: [] }) };
              if (before === null) snapshot.queuedInputs = queueSnapshot();
              return snapshot;
            },
            input: submission => {
              if (submission.sessionId !== ctx.sessionManager.getSessionId()) throw new RequestError(409, "会话已更换，请重新扫码");
              const input = prepareInput(pi, commands, submission);
              if (input.kind === "message" && ctx.isIdle() && !ctx.model) throw new RequestError(422, "尚未选择模型，消息未提交。");
              if (!input.queueable || ctx.isIdle()) return input;
              queue.add({ id: submission.id, text: input.queueText ?? submission.text, deliverAs: submission.deliverAs });
              return { ...input, async run() {
                try { await input.run(); }
                catch (error) { queue.remove(submission.id); throw error; }
              } };
            },
            message: (text, deliverAs = "steer", id = randomUUID()) => {
              const queued = !ctx.isIdle();
              if (queued) queue.add({ id, text, deliverAs });
              try { pi.sendUserMessage(text, { deliverAs, expandPromptTemplates: false }); }
              catch (error) { if (queued) queue.remove(id); throw error; }
            },
            abort: () => { if (!ctx.isIdle()) ctx.abort(); },
            onPair: () => {
              if (current !== generation) return;
              if (!paired) ctx.ui.setStatus("pi-lan", "iPhone 已连接 · /lan off");
              paired = true; dialog?.abort();
            },
          }, accepted);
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
      try { await showPairing(ctx, share.link, shown.signal, commands?.attach); }
      finally { if (dialog === shown) dialog = undefined; }
    },
  });
}
