import type { Message } from './chat-state.ts';

export type HistoryPage = {messages:Message[]; nextBefore:number | null};
type Read = (target: string, before: number | undefined, signal: AbortSignal) => Promise<HistoryPage>;
type Entry = {abort:AbortController; cursor?:number | null; anchor?:number; head?:Promise<void>; page?:Promise<void>; again?:boolean;
  retry?:ReturnType<typeof setTimeout>; failures?:number};

/** Head snapshots and user-driven pagination have independent cursors and one lifetime per open thread. */
export class ChatHistory {
  private entries = new Map<string, Entry>();
  private read: Read;
  private merge: (target: string, messages: Message[]) => void;
  private notify: () => void;
  private report: (error: unknown) => void;
  constructor(read: Read, merge: (target: string, messages: Message[]) => void, notify: () => void, report: (error: unknown) => void) {
    this.read = read; this.merge = merge; this.notify = notify; this.report = report;
  }
  cursor(target: string) { return this.entries.get(target)?.cursor; }
  busy(target: string) { const e = this.entries.get(target); return !!(e?.head || e?.page); }
  forget(target: string) {
    const e = this.entries.get(target);
    if (e) { clearTimeout(e.retry); e.abort.abort(); this.entries.delete(target); }
  }
  retain(allowed: (target: string) => boolean) {
    for (const target of this.entries.keys()) if (!allowed(target)) this.forget(target);
  }
  pause() {
    for (const [target, e] of this.entries) {
      clearTimeout(e.retry); e.abort.abort(); this.entries.set(target, {abort:new AbortController(), cursor:e.cursor, anchor:e.anchor});
    }
  }
  dispose() { for (const target of this.entries.keys()) this.forget(target); }

  refresh(target: string): Promise<void> {
    let entry = this.entries.get(target);
    if (!entry) { entry = {abort:new AbortController()}; this.entries.set(target, entry); }
    const e = entry, signal = e.abort.signal;
    if (e.head) { e.again = true; return e.head; }
    clearTimeout(e.retry);
    e.head = (async () => {
      // Publish the in-flight promise before invoking the transport or any callbacks.
      await Promise.resolve();
      try {
        do {
          e.again = false;
          if (signal.aborted) return;
          try {
            let page = await this.read(target, undefined, signal);
            if (signal.aborted) return;
            const anchor = e.anchor, newest = page.messages.at(-1)?.id ?? 0;
            if (e.cursor === undefined) e.cursor = page.nextBefore;
            this.merge(target, page.messages);
            // Bridge back to the last completed HTTP snapshot, not to an arbitrary live echo.
            while (anchor !== undefined && page.nextBefore !== null && page.nextBefore > anchor) {
              const before = page.nextBefore;
              page = await this.read(target, before, signal);
              if (signal.aborted) return;
              if (page.nextBefore !== null && page.nextBefore >= before) throw new Error('History cursor did not advance');
              this.merge(target, page.messages);
            }
            e.anchor = Math.max(anchor ?? 0, newest); e.failures = 0;
          } catch (error) {
            if (signal.aborted) return;
            this.report(error);
            const status = (error as {status?:number} | null)?.status;
            const attempt = (e.failures ?? 0) + 1;
            if (!e.again && attempt <= 3 && (!status || status >= 500 || status === 429)) {
              e.failures = attempt;
              e.retry = setTimeout(() => { if (!signal.aborted) void this.refresh(target); }, status === 429 ? 60_000 : 1000 * 2 ** (attempt - 1));
            } else e.failures = 0;
          }
        } while (e.again && !signal.aborted);
      } finally { e.head = undefined; if (!signal.aborted) this.notify(); }
    })();
    this.notify(); return e.head;
  }

  async older(target: string) {
    const e = this.entries.get(target), before = e?.cursor;
    if (!e || before == null || e.page) return e?.page;
    const signal = e.abort.signal;
    e.page = (async () => {
      await Promise.resolve();
      try {
        if (signal.aborted) return;
        const page = await this.read(target, before, signal);
        if (signal.aborted) return;
        e.cursor = page.nextBefore; this.merge(target, page.messages);
      } catch (error) { if (!signal.aborted) this.report(error); }
      finally { e.page = undefined; if (!signal.aborted) this.notify(); }
    })();
    this.notify(); return e.page;
  }
}
