import { createHash } from "node:crypto";
import { readFileSync, realpathSync } from "node:fs";
import { isAbsolute, relative, resolve } from "node:path";

const PACKAGE = "@juicesharp/rpiv-ask-user-question";
const MIN_VERSION = [2, 16, 0];
const PROMPT = "rpiv:ask-user:prompt";
const BLOCKED = "rpiv:ask-user:blocked";
const ANSWER = "rpiv:ask-user:answer";
const RESULT = "rpiv:ask-user:answer-result";
const MAX_ACTIVE = 8;
const MAX_QUESTIONNAIRE_BYTES = 12_000;
const MAX_RECEIPTS = 128;
const MAX_PENDING = 16;
const RECEIPT_TTL = 10 * 60_000;
const ANSWER_TIMEOUT = 2_500;

export type QuestionOption = { label: string; description: string; hasPreview: boolean };
export type Question = { header: string; question: string; multiSelect: boolean; options: QuestionOption[] };
export type Questionnaire = { toolCallId: string; questions: Question[]; readOnlyReason?: string };
export type QuestionAnswer = { questionIndex: number; optionIndexes?: number[]; text?: string };
export type QuestionReceipt = { requestId: string; status: "pending" | "accepted" | "rejected" | "closed" | "unknown"; code?: string };
export type QuestionSnapshot = { revision: number; questionnaires: Questionnaire[] };

export class QuestionFault extends Error {
  readonly status: number;
  constructor(status: number, message: string) { super(message); this.status = status; }
}

type RecordValue = Record<string, unknown>;
type StoredReceipt = QuestionReceipt & { sessionId: string; toolCallId: string; digest: string; updatedAt: number; resolve?: (value: QuestionReceipt) => void; timer?: ReturnType<typeof setTimeout> };
const isRecord = (value: unknown): value is RecordValue => typeof value === "object" && value !== null && !Array.isArray(value);
function canonicalJSON(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonicalJSON).join(",")}]`;
  if (!isRecord(value)) return JSON.stringify(value) ?? "null";
  return `{${Object.keys(value).sort().map(key => `${JSON.stringify(key)}:${canonicalJSON(value[key])}`).join(",")}}`;
}

function packageVersion(source: unknown, root: unknown, entry: unknown): boolean {
  if (typeof source !== "string" || !new RegExp(`^npm:${PACKAGE.replace("/", "\\/")}(?:@[^/]+)?$`).test(source) ||
      typeof root !== "string" || typeof entry !== "string") return false;
  try {
    const realRoot = realpathSync(root), realEntry = realpathSync(entry);
    const rel = relative(realRoot, realEntry);
    if (rel !== `index.ts` || isAbsolute(rel)) return false;
    const manifest = JSON.parse(readFileSync(resolve(realRoot, "package.json"), "utf8")) as RecordValue;
    if (manifest.name !== PACKAGE || typeof manifest.version !== "string" ||
        !isRecord(manifest.pi) || !Array.isArray(manifest.pi.extensions) || !manifest.pi.extensions.includes("./index.ts")) return false;
    const version = /^(\d+)\.(\d+)\.(\d+)(?:\+[-\w.]+)?$/.exec(manifest.version);
    if (!version) return false;
    const actual = version.slice(1, 4).map(Number);
    for (let i = 0; i < MIN_VERSION.length; i++) {
      if (actual[i] !== MIN_VERSION[i]) return actual[i]! > MIN_VERSION[i]!;
    }
    return true;
  } catch { return false; }
}

export function verifiedQuestionTool(tools: { name: string; sourceInfo: { origin: string; source: string; baseDir?: string; path: string } }[]) {
  const tool = tools.find(candidate => candidate.name === "ask_user_question");
  return !!tool && tool.sourceInfo.origin === "package" &&
    packageVersion(tool.sourceInfo.source, tool.sourceInfo.baseDir, tool.sourceInfo.path);
}

function safeQuestions(value: unknown, fromCall = false): { questions: Question[]; reason?: string } {
  const normalize = (s: string) => (fromCall ? s.replace(/\r\n/g, "\n").replace(/\r/g, "") : s).replace(/[\uD800-\uDFFF]/gu, "\uFFFD");
  if (!isRecord(value) || !Array.isArray(value.questions) || value.questions.length < 1 || value.questions.length > 4) {
    return { questions: [], reason: "无法安全读取，请在电脑处理。" };
  }
  const questions: Question[] = [];
  let textBytes = 0;
  for (const candidate of value.questions) {
    if (!isRecord(candidate) || typeof candidate.header !== "string" || candidate.header.length > 16 ||
        typeof candidate.question !== "string" || !(typeof candidate.multiSelect === "boolean" || (fromCall && candidate.multiSelect === undefined)) ||
        !Array.isArray(candidate.options) || candidate.options.length < 2 || candidate.options.length > 4) {
      return { questions: [], reason: "无法安全读取，请在电脑处理。" };
    }
    textBytes += Buffer.byteLength(normalize(candidate.header)) + Buffer.byteLength(normalize(candidate.question));
    const options: QuestionOption[] = [];
    for (const option of candidate.options) {
      if (!isRecord(option) || typeof option.label !== "string" || option.label.length > 60 ||
          typeof option.description !== "string" || (fromCall ? option.preview !== undefined && typeof option.preview !== "string" : typeof option.hasPreview !== "boolean")) {
        return { questions: [], reason: "无法安全读取，请在电脑处理。" };
      }
      textBytes += Buffer.byteLength(normalize(option.label)) + Buffer.byteLength(normalize(option.description));
      if (textBytes > MAX_QUESTIONNAIRE_BYTES) return { questions: [], reason: "内容过长，请在电脑查看并回答。" };
      options.push({ label: normalize(option.label), description: normalize(option.description),
        hasPreview: fromCall ? typeof option.preview === "string" && !!normalize(option.preview) : option.hasPreview === true });
    }
    questions.push({ header: normalize(candidate.header), question: normalize(candidate.question), multiSelect: candidate.multiSelect === true, options });
  }
  if (textBytes > MAX_QUESTIONNAIRE_BYTES) return { questions: [], reason: "内容过长，请在电脑查看并回答。" };
  if (questions.some(question => question.options.some(option => option.hasPreview))) {
    return { questions, reason: "含电脑预览，请在电脑查看并回答。" };
  }
  return { questions };
}

function validateAnswers(questionnaire: Questionnaire, value: unknown): QuestionAnswer[] {
  if (!Array.isArray(value) || value.length !== questionnaire.questions.length) throw new QuestionFault(400, "每道题都必须恰好回答一次。");
  const seen = new Set<number>();
  const answers: QuestionAnswer[] = [];
  for (const answer of value) {
    if (!isRecord(answer) || Object.keys(answer).some(key => !["questionIndex", "optionIndexes", "text"].includes(key)) ||
        !Number.isInteger(answer.questionIndex)) throw new QuestionFault(400, "答案格式无效。");
    const questionIndex = answer.questionIndex as number, question = questionnaire.questions[questionIndex];
    if (!question || seen.has(questionIndex)) throw new QuestionFault(422, "题目索引无效或重复。");
    seen.add(questionIndex);
    const indexes = answer.optionIndexes;
    if (indexes !== undefined && (!Array.isArray(indexes) || !indexes.every(Number.isInteger))) throw new QuestionFault(400, "选项索引格式无效。");
    if (answer.text !== undefined && (typeof answer.text !== "string" || !answer.text.trim())) throw new QuestionFault(422, "自定义回答不能为空。");
    const optionIndexes = indexes as number[] | undefined;
    if (optionIndexes && (optionIndexes.some(index => index < 0 || index >= question.options.length) || new Set(optionIndexes).size !== optionIndexes.length)) {
      throw new QuestionFault(422, "选项索引无效或重复。");
    }
    if (!question.multiSelect && ((optionIndexes?.length ?? 0) > 1 || (optionIndexes?.length ?? 0) > 0 && answer.text !== undefined)) {
      throw new QuestionFault(422, "单选题只能选择一个选项或填写自定义回答。");
    }
    if (!(optionIndexes?.length) && answer.text === undefined) throw new QuestionFault(422, "请先回答每道题。");
    answers.push({ questionIndex, ...(optionIndexes ? { optionIndexes: [...optionIndexes] } : {}), ...(answer.text !== undefined ? { text: answer.text } : {}) });
  }
  return answers;
}

export class QuestionRegistry {
  private sessionId: string;
  private revision = 0;
  private readonly tools = new Map<string, ReturnType<typeof safeQuestions>>();
  private readonly tuiTools = new Set<string>();
  private readonly questionnaires = new Map<string, Questionnaire>();
  private readonly receipts = new Map<string, StoredReceipt>();

  constructor(sessionId: string, private readonly emit: (channel: string, payload: unknown) => void) { this.sessionId = sessionId; }

  setSession(sessionId: string) {
    if (this.sessionId === sessionId) return;
    this.clear(); this.sessionId = sessionId;
  }

  startTool(id: string, toolName: string, verified: boolean, tui: boolean, args: unknown) {
    if (verified && toolName === "ask_user_question" && id && id.length <= 200 && this.tools.size < MAX_ACTIVE) {
      this.tools.set(id, safeQuestions(args, true));
      if (tui) this.tuiTools.add(id);
    }
  }

  endTool(id: string) {
    this.tools.delete(id); this.tuiTools.delete(id);
    if (this.questionnaires.delete(id)) this.revision++;
    for (const receipt of this.receipts.values()) if (receipt.toolCallId === id && receipt.status === "pending") this.finish(receipt, "unknown");
  }

  prompt(payload: unknown) {
    if (!isRecord(payload) || typeof payload.toolCallId !== "string" || !this.tools.has(payload.toolCallId)) return;
    const id = payload.toolCallId;
    const expected = this.tools.get(id)!;
    const announcement = safeQuestions(payload);
    const mismatch = JSON.stringify(expected.questions) !== JSON.stringify(announcement.questions);
    const reason = mismatch ? "题面与工具调用不一致，请在电脑处理。" : expected.reason ?? announcement.reason ??
      (!this.tuiTools.has(id) ? "此运行环境不能远程回答，请在电脑处理。" : undefined);
    const value: Questionnaire = { toolCallId: id, questions: expected.questions, ...(reason && { readOnlyReason: reason }) };
    if (!this.questionnaires.has(id) && this.questionnaires.size >= MAX_ACTIVE) return;
    if (this.questionnaires.has(id)) {
      const existing = this.questionnaires.get(id)!;
      if (JSON.stringify(existing) === JSON.stringify(value)) return;
      this.questionnaires.set(id, { ...existing, readOnlyReason: "题面发生变化，请在电脑处理。" });
      this.revision++;
      return;
    }
    this.questionnaires.set(id, value);
    this.revision++;
  }

  blocked(payload: unknown) {
    if (!isRecord(payload) || typeof payload.toolCallId !== "string" || !this.tools.has(payload.toolCallId)) return;
    if (payload.active === false) { this.endTool(payload.toolCallId); return; }
    if (payload.active === true && !this.questionnaires.has(payload.toolCallId) && this.questionnaires.size < MAX_ACTIVE) {
      this.questionnaires.set(payload.toolCallId, {
        toolCallId: payload.toolCallId, questions: [], readOnlyReason: "未收到题面，请在电脑处理。",
      });
      this.revision++;
    }
  }

  result(payload: unknown) {
    if (!isRecord(payload) || typeof payload.toolCallId !== "string" || typeof payload.requestId !== "string" || typeof payload.ok !== "boolean") return;
    const receipt = this.receipts.get(this.receiptKey(this.sessionId, payload.requestId));
    if (!receipt || receipt.toolCallId !== payload.toolCallId || (receipt.status !== "pending" && receipt.status !== "unknown")) return;
    const allowedCodes = ["not_found", "invalid_payload", "invalid_answer", "unsupported_host"];
    if (payload.ok) this.finish(receipt, "accepted");
    else if (typeof payload.code === "string" && allowedCodes.includes(payload.code)) this.finish(receipt, payload.code === "not_found" ? "closed" : "rejected", payload.code);
    else this.finish(receipt, "rejected", "invalid_payload");
  }

  snapshot(sessionId: string): QuestionSnapshot {
    if (sessionId !== this.sessionId) throw new QuestionFault(409, "会话已更换，请重新扫码。");
    return { revision: this.revision, questionnaires: [...this.questionnaires.values()] };
  }

  async answer(sessionId: string, toolCallId: string, requestId: string, value: unknown): Promise<QuestionReceipt> {
    if (sessionId !== this.sessionId) throw new QuestionFault(409, "会话已更换，请重新扫码。");
    this.reapReceipts();
    const key = this.receiptKey(sessionId, requestId), digest = createHash("sha256").update(canonicalJSON(value)).digest("hex");
    const previous = this.receipts.get(key);
    if (previous) {
      if (previous.toolCallId !== toolCallId || previous.digest !== digest) throw new QuestionFault(409, "请求编号已用于其他答案。");
      if (previous.status === "pending" && previous.resolve) return await new Promise(resolve => {
        const prior = previous.resolve!;
        previous.resolve = result => { prior(result); resolve(result); };
      });
      return this.publicReceipt(previous);
    }
    const current = this.questionnaires.get(toolCallId);
    if (!current || !this.tools.has(toolCallId)) throw new QuestionFault(409, "问卷已结束，请刷新后确认。");
    if (current.readOnlyReason) throw new QuestionFault(422, "此问卷只能在电脑上回答。");
    const answers = validateAnswers(current, value);
    if (Buffer.byteLength(JSON.stringify(answers)) > 32768) throw new QuestionFault(413, "答案过长。");
    if ([...this.receipts.values()].filter(receipt => receipt.status === "pending").length >= MAX_PENDING) throw new QuestionFault(429, "回答请求过多，请稍后再试。");
    const receipt: StoredReceipt = { sessionId, toolCallId, requestId, digest, status: "pending", updatedAt: Date.now() };
    const waiting = new Promise<QuestionReceipt>(resolve => { receipt.resolve = resolve; });
    receipt.timer = setTimeout(() => this.finish(receipt, "unknown"), ANSWER_TIMEOUT);
    this.receipts.set(key, receipt); this.reapReceipts();
    this.emit(ANSWER, { toolCallId, requestId, answers });
    return await waiting;
  }

  lookup(sessionId: string, requestId: string): QuestionReceipt {
    if (sessionId !== this.sessionId) throw new QuestionFault(409, "会话已更换，请重新扫码。");
    this.reapReceipts();
    const receipt = this.receipts.get(this.receiptKey(sessionId, requestId));
    return receipt ? this.publicReceipt(receipt) : { requestId, status: "unknown" };
  }

  clear() {
    this.tools.clear(); this.tuiTools.clear(); this.questionnaires.clear();
    for (const receipt of this.receipts.values()) {
      if (receipt.timer) clearTimeout(receipt.timer);
      receipt.resolve?.({ requestId: receipt.requestId, status: "closed" });
    }
    this.receipts.clear(); this.revision++;
  }

  private receiptKey(sessionId: string, requestId: string) { return `${sessionId}\0${requestId}`; }
  private publicReceipt({ requestId, status, code }: StoredReceipt): QuestionReceipt { return { requestId, status, ...(code ? { code } : {}) }; }
  private finish(receipt: StoredReceipt, status: QuestionReceipt["status"], code?: string) {
    if (receipt.status !== "pending" && receipt.status !== "unknown") return;
    receipt.status = status; receipt.code = code; receipt.updatedAt = Date.now();
    if (receipt.timer) clearTimeout(receipt.timer);
    receipt.timer = undefined;
    const resolve = receipt.resolve; receipt.resolve = undefined;
    resolve?.(this.publicReceipt(receipt));
  }
  private reapReceipts(now = Date.now()) {
    for (const [key, receipt] of this.receipts) {
      if (receipt.status === "pending" && now - receipt.updatedAt >= ANSWER_TIMEOUT) this.finish(receipt, "unknown");
      if (receipt.status !== "pending" && now - receipt.updatedAt > RECEIPT_TTL) this.receipts.delete(key);
    }
    while (this.receipts.size > MAX_RECEIPTS) {
      const oldest = [...this.receipts].find(([, receipt]) => receipt.status !== "pending");
      if (!oldest) break;
      this.receipts.delete(oldest[0]);
    }
  }
}

export const questionEvents = { prompt: PROMPT, blocked: BLOCKED, answer: ANSWER, result: RESULT } as const;
