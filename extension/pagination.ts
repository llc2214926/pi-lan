export interface HistoryEntry {
  id: string;
  parentId: string | null;
}

export interface HistorySession<E extends HistoryEntry> {
  getLeafEntry(): E | undefined;
  getEntry(id: string): E | undefined;
  getBranch(): E[];
}

export class HistoryPaginator<E extends HistoryEntry> {
  private manager?: HistorySession<E>;
  private sessionId?: string;
  private entries: E[] = [];
  private positions = new Map<string, number>();
  private leafId: string | null = null;
  private initialized = false;

  reset() {
    this.manager = undefined;
    this.sessionId = undefined;
    this.entries = [];
    this.positions.clear();
    this.leafId = null;
    this.initialized = false;
  }

  page<R>(manager: HistorySession<E>, sessionId: string, before: string | null,
          render: (entry: E) => R | null, staleCursor: () => Error) {
    this.syncBranch(manager, sessionId);
    let i = before === null ? this.entries.length : this.positions.get(before);
    if (i === undefined) throw staleCursor();

    const rows: R[] = [];
    const floor = Math.max(0, i - 1000);
    while (i > floor && rows.length < 40) {
      const row = render(this.entries[--i]);
      if (row !== null) rows.push(row);
    }
    return { messages: rows.reverse(), before: i > 0 ? this.entries[i].id : null };
  }

  private syncBranch(manager: HistorySession<E>, sessionId: string) {
    const leaf = manager.getLeafEntry();
    const leafId = leaf?.id ?? null;
    if (!this.initialized || this.manager !== manager || this.sessionId !== sessionId) {
      this.manager = manager;
      this.sessionId = sessionId;
      this.initialized = true;
      this.replaceBranch(manager.getBranch(), leafId);
      return;
    }
    if (leafId === this.leafId) return;
    if (leafId === null) {
      this.replaceBranch([], null);
      return;
    }

    const tail: E[] = [];
    let entry: E | undefined = leaf;
    let commonIndex: number | undefined;
    while (entry) {
      commonIndex = this.positions.get(entry.id);
      if (commonIndex !== undefined) break;
      tail.push(entry);
      entry = entry.parentId === null ? undefined : manager.getEntry(entry.parentId);
    }
    if (commonIndex === undefined) {
      this.replaceBranch(manager.getBranch(), leafId);
      return;
    }

    this.truncate(commonIndex + 1);
    for (let i = tail.length - 1; i >= 0; i--) this.append(tail[i]);
    this.leafId = leafId;
  }

  private replaceBranch(entries: E[], leafId: string | null) {
    this.entries = entries;
    this.positions = new Map();
    for (let index = 0; index < entries.length; index++) this.positions.set(entries[index].id, index);
    this.leafId = leafId;
  }

  private truncate(length: number) {
    while (this.entries.length > length) this.positions.delete(this.entries.pop()!.id);
  }

  private append(entry: E) {
    this.positions.set(entry.id, this.entries.length);
    this.entries.push(entry);
  }
}
