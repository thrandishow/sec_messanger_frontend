import { validMessageId, VisibleReceipts } from './engagement-tracking.ts';

export type ReactionGroup = { emoji: string; count: number; mine: boolean };
export type Summary = { id: number; readCount: number; readByMe: boolean; reactions: ReactionGroup[] };
export type ActivityDetail = { readers: { nickname: string; readAt: string }[]; reactions: { emoji: string; users: { nickname: string }[] }[] };
type Request = <T>(path: string, body?: unknown, signal?: AbortSignal) => Promise<T>;
type Options = { now?: () => number; beforeRead?: () => void; afterReaction?: (id: number) => void };
type Selection = { emoji: string; active: boolean };
function withSelection(item: Summary, { emoji, active }: Selection): Summary {
  const group = item.reactions.find(r => r.emoji === emoji);
  if ((group?.mine ?? false) === active) return item;
  const count = (group?.count ?? 0) + (active ? 1 : -1);
  const reactions = item.reactions.filter(r => r.emoji !== emoji);
  if (count > 0) reactions.push({ emoji, count, mine: active });
  return { ...item, reactions };
}
const ROOT = '/api/messages/';
const BATCH = 100;
const COALESCE = 60;
const PACE = 1500;
const statusOf = (error: unknown) => (error as { status?: number } | null)?.status;
const unavailable = (error: unknown) => [401, 403, 404].includes(statusOf(error) ?? 0);
const retryDelay = (error: unknown) => statusOf(error) === 429 ? 60_000 : 5_000;

/** One lifetime per conversation. WS frames invalidate, never replace, authorized HTTP data. */
export class EngagementFeed {
  private request: Request;
  private notify: () => void;
  private now: () => number;
  private beforeRead?: () => void;
  private afterReaction?: (id: number) => void;
  private toggles = new Map<number, Selection>();
  private versions = new Map<number, number>();
  private abort = new AbortController();
  private cache = new Map<number, Summary>();
  private visible = new Set<number>();
  private watched: number | null = null;
  private readable: number[] = [];
  private dirty = new Set<number>();
  private receipts = new VisibleReceipts();
  private at = Infinity;
  private timer?: ReturnType<typeof setTimeout>;
  private working = false;
  private summaryAfter = 0;
  private readAfter = 0;

  constructor(request: Request, notify: () => void, options: Options = {}) {
    this.request = request; this.notify = notify;
    this.now = options.now ?? (() => performance.now()); this.beforeRead = options.beforeRead; this.afterReaction = options.afterReaction;
  }
  summary(id: number) {
    const item = this.cache.get(id), change = this.toggles.get(id);
    return item && change ? withSelection(item, change) : item;
  }
  pending(id: number) { return this.toggles.has(id); }
  async toggle(id: number, emoji: string) {
    const item = this.cache.get(id);
    if (!validMessageId(id) || !item || this.toggles.has(id) || this.abort.signal.aborted) return;
    const change = { emoji, active: !item.reactions.some(r => r.emoji === emoji && r.mine) };
    this.toggles.set(id, change); this.notify();
    try {
      await this.request(`${ROOT}${id}/reaction`, change, this.abort.signal);
      if (this.abort.signal.aborted) return;
      this.versions.set(id, (this.versions.get(id) ?? 0) + 1);
      const current = this.cache.get(id);
      if (current) this.cache.set(id, withSelection(current, change));
      this.afterReaction?.(id);
    } catch (error) {
      if (!this.abort.signal.aborted) {
        if (unavailable(error)) this.cache.delete(id);
        throw error;
      }
    } finally {
      this.toggles.delete(id);
      if (!this.abort.signal.aborted) { this.invalidate([id]); this.notify(); }
    }
  }

  view(ids: Iterable<number>, readable: Iterable<number>) {
    const next = new Set([...ids].filter(validMessageId));
    for (const id of next) if (!this.visible.has(id)) this.dirty.add(id);
    for (const id of this.visible) if (!next.has(id) && this.watched !== id) this.dirty.delete(id);
    this.visible = next;
    this.readable = [...readable].filter(id => next.has(id));
    this.updateDwell(); this.schedule();
  }
  watch(id: number | null) {
    if (this.watched === id) return;
    if (this.watched !== null && !this.visible.has(this.watched)) this.dirty.delete(this.watched);
    this.watched = id !== null && validMessageId(id) ? id : null;
    if (this.watched !== null && !this.cache.has(this.watched)) this.dirty.add(this.watched);
    this.schedule();
  }
  invalidate(ids?: Iterable<number>) {
    if (ids === undefined && this.watched !== null) this.dirty.add(this.watched);
    for (const id of ids ?? this.visible) if (this.visible.has(id) || this.watched === id) this.dirty.add(id);
    this.schedule();
  }
  dispose() {
    this.abort.abort(); clearTimeout(this.timer);
  }
  private updateDwell() {
    this.receipts.observe(this.readable.filter(id => this.cache.has(id) && !this.cache.get(id)!.readByMe), this.now());
  }
  private schedule() {
    if (this.working || this.abort.signal.aborted) return;
    const now = this.now();
    const delay = this.receipts.nextDelay(now);
    const wake = Math.min(this.dirty.size ? Math.max(this.summaryAfter, now + COALESCE) : Infinity,
      delay === undefined ? Infinity : Math.max(this.readAfter, now + delay));
    if (wake === Infinity) { clearTimeout(this.timer); this.at = Infinity; return; }
    if (this.at <= wake) return;
    clearTimeout(this.timer); this.at = wake;
    this.timer = setTimeout(() => { this.at = Infinity; void this.flush(); }, Math.max(0, wake - now));
  }
  private async flush() {
    if (this.abort.signal.aborted) return;
    this.working = true;
    try {
      // Intersection callbacks can be delayed. Recheck focus, occlusion and geometry
      // at dispatch time, even if a stale timer fired in a background tab.
      this.beforeRead?.();
      const now = this.now(), work: Promise<void>[] = [];
      if (this.dirty.size && now >= this.summaryAfter) {
        const ids = [...this.dirty].slice(0, BATCH);
        ids.forEach(id => this.dirty.delete(id)); this.summaryAfter = now + PACE;
        work.push(this.fetchSummaries(ids));
      }
      const ids = now >= this.readAfter ? this.receipts.due(now).slice(0, BATCH) : [];
      if (ids.length) { this.readAfter = now + PACE; work.push(this.markRead(ids)); }
      await Promise.all(work);
    } finally { this.working = false; this.schedule(); }
  }
  private async fetchSummaries(ids: number[]) {
    const versions = new Map(ids.map(id => [id, this.versions.get(id)]));
    try {
      const data = await this.request<{ messages: Summary[] }>(ROOT + 'activity', { ids }, this.abort.signal);
      if (this.abort.signal.aborted) return;
      for (const item of data.messages) {
        // A fetch started before a local commit must not undo the committed selection.
        if (!versions.has(item.id) || versions.get(item.id) !== this.versions.get(item.id)) continue;
        this.cache.set(item.id, item);
        if (item.readByMe) this.receipts.acknowledge([item.id]);
      }
      this.updateDwell(); this.notify();
    } catch (error) {
      if (this.abort.signal.aborted) return;
      if (unavailable(error)) {
        ids.forEach(id => this.cache.delete(id)); this.updateDwell(); this.notify();
      } else {
        this.summaryAfter = this.now() + retryDelay(error); this.invalidate(ids);
      }
    }
  }
  private async markRead(ids: number[]) {
    try {
      await this.request(ROOT + 'read', { ids }, this.abort.signal);
      if (this.abort.signal.aborted) return;
      this.receipts.acknowledge(ids); this.invalidate(ids);
    } catch (error) {
      if (this.abort.signal.aborted) return;
      if (unavailable(error)) { ids.forEach(id => this.cache.delete(id)); this.updateDwell(); this.notify(); }
      else this.readAfter = this.now() + retryDelay(error);
    }
  }
}
