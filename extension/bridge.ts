import { execFileSync } from "node:child_process";
import { createHash, generateKeyPairSync, randomBytes, timingSafeEqual, X509Certificate } from "node:crypto";
import { createServer } from "node:https";
import type { IncomingMessage, ServerResponse } from "node:http";
import { isIPv4, Socket } from "node:net";
import type { CommandSnapshot } from "./commands.ts";
import type { DockFields } from "./dock.ts";
import { QuestionFault, type QuestionAnswer, type QuestionReceipt, type QuestionSnapshot } from "./questions.ts";
import { networkInterfaces } from "node:os";
import { finished } from "node:stream/promises";

export type Interface = { name: string; address: string; netmask: string };
export function interfaces(): Interface[] {
  return Object.entries(networkInterfaces()).flatMap(([name, entries]) =>
    (entries ?? []).filter(e => e.family === "IPv4" && !e.internal && e.netmask !== "255.255.255.255" &&
      !/^(lo\d*$|utun|tun|tap|wg|docker|veth|tailscale)/i.test(name) &&
      /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.)/.test(e.address))
      .map(({ address, netmask }) => ({ name, address, netmask })));
}

export function sameSubnet(ip: string, nic: Interface) {
  const number = (s: string) => s.split(".").reduce((n, octet) => (n << 8) | Number(octet), 0);
  return isIPv4(ip) && ((number(ip) ^ number(nic.address)) & number(nic.netmask)) === 0;
}

export class RequestError extends Error {
  readonly status: number;
  constructor(status: number, message: string) { super(message); this.status = status; }
}

export type Line = { id: string; role: string; text: string; time?: number; tool?: string; state?: "running" | "done" | "error" | "stopped" };
export type ModelItem = { provider: string; id: string; name: string };
export type Snapshot = DockFields & Partial<Pick<CommandSnapshot, "commandsRev" | "commandMenu">> & {
  id: string; instanceId?: string; name: string; busy: boolean; messages: Line[]; before: string | null; live: Line | null;
  nativeInput?: boolean; modelPicker?: { current?: ModelItem };
  host?: string; cwd?: string; branch?: string; model?: string; tokens?: number; percent?: number; activeTools?: Line[];
  questionnairesRev?: number; questionnaires?: QuestionSnapshot["questionnaires"];
  queuedInputs?: QueuedInput[];
};

export type DeliverMode = "steer" | "followUp";
export type QueuedInput = { id: string; text: string; deliverAs: DeliverMode };

export type NativeInput = { id: string; sessionId: string; text: string; deliverAs: DeliverMode; commandOnly: boolean };
export type PreparedInput = { kind: "command" | "message"; queueable?: boolean; queueText?: string; run(): void | Promise<void> };
export type InputHistory = Map<string, { kind: PreparedInput["kind"]; digest: string }>;

type Actions = {
  revision(): string;
  stream?: { revision(): number; read(): { id: string; instanceId: string; live: Line | null; activeTools: Line[] } };
  snapshot(before: string | null): Snapshot;
  dock?(full: boolean, structured: boolean, watching: boolean): { id: string } & DockFields;
  commands?(): ({ id: string } & CommandSnapshot) | undefined;
  models(): { id: string; models: ModelItem[] };
  selectModel(sessionId: string, provider: string, id: string): Promise<void>;
  questions?(): { id: string } & QuestionSnapshot;
  answerQuestion?(sessionId: string, toolCallId: string, requestId: string, answers: QuestionAnswer[]): Promise<QuestionReceipt>;
  questionReceipt?(requestId: string): QuestionReceipt;
  input(input: NativeInput): PreparedInput;
  message(text: string, deliverAs?: DeliverMode, id?: string): void;
  abort(): void;
  onPair?(): void;
};

function reply(res: ServerResponse, status: number, data?: unknown) {
  res.writeHead(status, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
  res.end(data === undefined ? undefined : JSON.stringify(data));
}

const JSON_BODY_MAX_BYTES = 64 * 1024;
const MESSAGE_BODY_MAX_BYTES = 256 * 1024;
const MAX_ACCEPTED_INPUTS = 4096;

async function jsonBody(req: IncomingMessage, maxBytes = JSON_BODY_MAX_BYTES): Promise<Record<string, unknown>> {
  if (req.headers["content-type"]?.split(";")[0].trim() !== "application/json") throw new RequestError(415, "需要 JSON");
  const chunks: Buffer[] = [];
  let size = 0;
  // Do not destroy the socket before the client can read the 413 response.
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    size += chunk.length;
    if (size > maxBytes) { req.resume(); throw new RequestError(413, "消息太长"); }
    chunks.push(chunk);
  }
  let body: unknown;
  try { body = JSON.parse(Buffer.concat(chunks).toString("utf8")); }
  catch { throw new RequestError(400, "JSON 无效"); }
  if (!body || typeof body !== "object" || Array.isArray(body)) throw new RequestError(400, "需要 JSON 对象");
  return body as Record<string, unknown>;
}

function messageBody(body: Record<string, unknown>): { id: string; text: string; deliverAs?: DeliverMode } {
  if (typeof body.id !== "string" || !/^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i.test(body.id) ||
      typeof body.text !== "string" || !body.text.trim()) throw new RequestError(400, "需要消息编号和非空文本");
  if (Buffer.byteLength(body.text) > 32768) throw new RequestError(413, "消息超过 32 KiB");
  const deliverAs = body.deliverAs;
  if (deliverAs !== undefined && deliverAs !== "steer" && deliverAs !== "followUp") throw new RequestError(400, "投递模式无效");
  return { id: body.id.toLowerCase(), text: body.text, deliverAs };
}

export async function startBridge(nic: Interface, actions: Actions, accepted: InputHistory = new Map()) {
  const token = randomBytes(24).toString("base64url");
  const auth = Buffer.from(`Bearer ${token}`);
  const key = generateKeyPairSync("ec", { namedCurve: "prime256v1" }).privateKey.export({ type: "pkcs8", format: "pem" });
  // The key goes through stdin, never a command argument or a temporary file.
  const cert = execFileSync("openssl", ["req", "-new", "-x509", "-key", "/dev/stdin", "-sha256", "-days", "30",
    "-subj", "/CN=Pi LAN", "-addext", `subjectAltName=IP:${nic.address}`, "-addext", "extendedKeyUsage=serverAuth",
    "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "keyUsage=critical,digitalSignature"], { input: key, stdio: ["pipe", "pipe", "pipe"], timeout: 5000 });
  const pin = createHash("sha256").update(new X509Certificate(cert).raw).digest("base64url");
  const sockets = new Set<Socket>();
  const waitingForFlush = new Set<string>();
  let closed = false;

  const server = createServer({ key, cert, minVersion: "TLSv1.2", handshakeTimeout: 6000,
    requestTimeout: 10000, headersTimeout: 8000, maxHeaderSize: 4096 }, async (req, res) => {
    try {
      const offered = Buffer.from(req.headers.authorization ?? "");
      if (closed || offered.length !== auth.length || !timingSafeEqual(auth, offered)) return reply(res, 401, { error: "配对无效" });
      if (req.headers.origin) return reply(res, 403, { error: "不接受浏览器请求" });
      const url = new URL(req.url ?? "/", "https://local.invalid");
      if (req.method === "GET" && url.pathname === "/v1/session") {
        const before = url.searchParams.get("before"), fullDock = before === null && url.searchParams.get("dock") === "full";
        const commands = before === null && !fullDock ? actions.commands?.() : undefined;
        if (url.searchParams.has("commands")) {
          if (url.searchParams.get("commands") !== "full" || before !== null || url.searchParams.has("dock")) return reply(res, 400);
          if (!commands) return reply(res, 404, { error: "此会话暂无命令目录" });
          return reply(res, 200, { id: commands.id, commandsRev: commands.commandsRev, commands: commands.commands });
        }
        const menu = commands && { commandsRev: commands.commandsRev, commandMenu: commands.commandMenu };
        const format = req.headers["x-pilan-dock"], structured = format === "2" || format === "2-open";
        const questionState = before === null && !fullDock && req.headers["x-pilan-questions"] === "1" ? actions.questions?.() : undefined;
        const dock = before === null ? actions.dock?.(fullDock, structured, format === "2-open") : undefined;
        const stream = before === null && !fullDock ? actions.stream : undefined;
        const streamRev = stream?.revision() ?? 0, negotiated = !!stream && req.headers["x-pilan-stream"] === "1";
        const version = [before, fullDock, structured, fullDock && dock ? dock.id : actions.revision(), menu,
          ...(questionState ? [questionState.revision] : []), negotiated ? "stream1" : streamRev];
        const base = createHash("sha256").update(JSON.stringify(version)).digest("base64url");
        const tag = negotiated ? `"${base}.${streamRev}.${dock?.dockRev ?? 0}"` : `"${base}.${dock?.dockRev ?? 0}"`, previous = req.headers["if-none-match"];
        res.setHeader("ETag", tag);
        if (previous === tag) return reply(res, 304);
        // Only opted-in clients can merge a dock-only change into a cached transcript.
        if (dock && url.searchParams.get("dock") === "summary" && previous?.startsWith(negotiated ? `"${base}.${streamRev}.` : `"${base}.`)) {
          res.setHeader("X-PiLAN-Delta", "dock");
          return reply(res, 200, dock);
        }
        if (negotiated && url.searchParams.get("dock") === "summary" && previous?.startsWith(`"${base}.`)) {
          res.setHeader("X-PiLAN-Delta", "stream");
          return reply(res, 200, { ...stream!.read(), dock });
        }
        if (fullDock && dock) return reply(res, 200, dock);
        const snapshot = { ...actions.snapshot(before), ...dock, ...menu,
          ...(questionState ? { questionnairesRev: questionState.revision, questionnaires: questionState.questionnaires } : {}) };
        if (questionState && snapshot.id !== questionState.id) throw new RequestError(409, "会话已更换，请重新扫码");
        // A new pairing is an unconditional latest-page read, not another phone's background poll.
        if (before === null && !fullDock && !req.headers["if-none-match"]) actions.onPair?.();
        return reply(res, 200, snapshot);
      }
      const receiptPath = /^\/v1\/question-answer\/([\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12})$/i.exec(url.pathname);
      if (req.method === "GET" && receiptPath) {
        if (url.search) throw new RequestError(400, "回执请求无效");
        if (closed) return reply(res, 410);
        const receipt = actions.questionReceipt?.(receiptPath[1]!.toLowerCase());
        if (!receipt) return reply(res, 404, { error: "问卷回执不可用" });
        return reply(res, 200, receipt);
      }
      if (req.method === "POST" && url.pathname === "/v1/question-answer") {
        const body = await jsonBody(req);
        if (closed) return reply(res, 410);
        if (Object.keys(body).some(key => !["sessionId", "toolCallId", "requestId", "answers"].includes(key)) ||
            typeof body.sessionId !== "string" || !body.sessionId || typeof body.toolCallId !== "string" || !body.toolCallId ||
            body.toolCallId.length > 200 || typeof body.requestId !== "string" ||
            !/^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i.test(body.requestId) || !Array.isArray(body.answers)) {
          throw new RequestError(400, "问卷答案请求无效");
        }
        const submit = actions.answerQuestion;
        if (!submit) return reply(res, 404, { error: "此扩展不支持问卷回答" });
        const receipt = await submit(body.sessionId, body.toolCallId, body.requestId.toLowerCase(), body.answers as QuestionAnswer[]);
        return reply(res, 200, receipt);
      }
      if (req.method === "GET" && url.pathname === "/v1/models") return reply(res, 200, actions.models());
      if (req.method === "POST" && url.pathname === "/v1/model") {
        const { sessionId, provider, id } = await jsonBody(req);
        if (closed) return reply(res, 410);
        if (typeof sessionId !== "string" || !sessionId || typeof provider !== "string" || !provider || typeof id !== "string" || !id) {
          throw new RequestError(400, "需要会话、提供商和模型编号");
        }
        await actions.selectModel(sessionId, provider, id);
        return reply(res, 200);
      }
      const native = url.pathname === "/v1/input";
      if (req.method === "POST" && (native || url.pathname === "/v1/message")) {
        const body = await jsonBody(req, MESSAGE_BODY_MAX_BYTES), { id, text, deliverAs = "steer" } = messageBody(body);
        if (closed) return reply(res, 410);
        const { sessionId, commandOnly = false } = body;
        if (native && (typeof sessionId !== "string" || !sessionId || typeof commandOnly !== "boolean")) throw new RequestError(400, "无效的会话或命令请求");
        const digest = createHash("sha256").update(JSON.stringify([native, sessionId, commandOnly, deliverAs, text])).digest("hex");
        const prior = accepted.get(id);
        if (prior && prior.digest !== digest) throw new RequestError(409, "请求编号已用于其他输入");
        const receipt = (kind: PreparedInput["kind"]) => reply(res, 202, native ? { kind, receivedBy: "bridge" } : undefined);
        if (prior) return receipt(prior.kind);
        const input = native ? actions.input({ id, sessionId: sessionId as string, text, deliverAs, commandOnly: commandOnly as boolean }) : undefined;
        const kind = input?.kind ?? "message";
        const entry = { kind, digest };
        accepted.set(id, entry);
        // The FIFO retry window is bounded; an older ID can be dispatched again after eviction.
        if (accepted.size > MAX_ACCEPTED_INPUTS) accepted.delete(accepted.keys().next().value!);
        if (kind === "command") {
          // /new and /reload can revoke the connection themselves. This receipt is not proof of execution.
          waitingForFlush.add(id);
          const flushed = finished(res, { cleanup: true });
          receipt(kind);
          await flushed.catch(() => {});
          waitingForFlush.delete(id);
          if (closed) return;
        }
        try {
          if (input) await input.run(); else actions.message(text, deliverAs, id);
        } catch (error) {
          if (accepted.get(id) === entry && !res.headersSent) accepted.delete(id);
          throw error;
        }
        if (!res.headersSent) receipt(kind);
        return;
      }
      if (req.method === "POST" && url.pathname === "/v1/abort") { actions.abort(); return reply(res, 202); }
      return reply(res, 404, { error: "没有这个操作" });
    } catch (e) {
      if (res.headersSent) { if (!closed) console.error("[pi-lan] Pi 提交失败：", e); }
      else if (!res.destroyed) reply(res, e instanceof RequestError || e instanceof QuestionFault ? e.status : 500,
        { error: e instanceof RequestError || e instanceof QuestionFault ? e.message : "会话操作失败" });
    }
  });
  server.maxConnections = 24;
  server.setTimeout(12000, socket => socket.destroy());
  server.on("connection", socket => {
    if (!(socket instanceof Socket) || closed || !sameSubnet(socket.remoteAddress ?? "", nic)) { socket.destroy(); return; }
    sockets.add(socket); socket.once("close", () => sockets.delete(socket));
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, nic.address, () => { server.off("error", reject); resolve(); });
  });
  const bound = server.address();
  if (!bound || typeof bound === "string") { server.close(); throw new Error("没有可用端口"); }
  return {
    // The empty path saves the byte that keeps even a 15-character IPv4 + 5-digit port in QR v5.
    link: `pilan://${nic.address}:${bound.port}#${pin}.${token}`,
    close() {
      closed = true; server.close(); for (const socket of sockets) socket.destroy();
      // Only forget commands this listener never dispatched. Completed IDs survive re-pairing.
      for (const id of waitingForFlush) accepted.delete(id);
      waitingForFlush.clear();
    },
  };
}
