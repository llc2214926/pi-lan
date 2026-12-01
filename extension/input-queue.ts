import type { QueuedInput } from "./bridge.ts";
import { clipText } from "./text.ts";

const MAX_MIRRORED = 32, MAX_PREVIEW = 4096;

export class InputQueueMirror {
  private readonly inputs = new Map<string, QueuedInput>();
  revision = 0;

  add(input: QueuedInput) {
    if (this.inputs.has(input.id)) return;
    // shortcut: mirrors only the newest 32 phone inputs and 4096 chars each; raise when Pi exposes bounded queue snapshots.
    if (this.inputs.size >= MAX_MIRRORED) {
      const oldest = this.inputs.keys().next().value;
      if (oldest !== undefined) this.inputs.delete(oldest);
    }
    this.inputs.set(input.id, input); this.revision++;
  }

  remove(id: string) {
    if (this.inputs.delete(id)) this.revision++;
  }

  consume(text: string) {
    const entries = [...this.inputs.values()];
    // Pi drains steering before follow-up when duplicate texts are queued.
    const input = entries.find(entry => entry.deliverAs === "steer" && entry.text === text) ?? entries.find(entry => entry.text === text);
    if (input) this.remove(input.id);
  }

  sync(hasPendingMessages: boolean) {
    if (!hasPendingMessages && this.inputs.size) { this.inputs.clear(); this.revision++; }
  }

  values(): QueuedInput[] {
    const inputs = [...this.inputs.values()];
    return [...inputs.filter(input => input.deliverAs === "steer"), ...inputs.filter(input => input.deliverAs === "followUp")]
      .map(input => ({ ...input, text: input.text.length > MAX_PREVIEW ? `${clipText(input.text, MAX_PREVIEW - 1)}…` : input.text }));
  }
}
