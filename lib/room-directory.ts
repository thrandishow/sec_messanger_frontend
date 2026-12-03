import type { Conversation } from './chat-state.ts';
import type { Channel, Department } from './protocol.ts';

export type Directory = {channels:Channel[]; departments:Department[]; conversations:string[]; users:{nickname:string}[]};
type Waiter = { version:number; room?:string; misses:number; resolve:() => void; reject:(reason:unknown) => void };
const MAX_ATTEMPTS = 5;
const backoff = (n: number) => 500 * 2 ** (n - 1);

/** A successful snapshot is useful even if another hint arrived while reading it. */
export class DirectoryRefresh {
  private read: (signal: AbortSignal) => Promise<Directory>;
  private apply: (directory: Directory) => void;
  private report: (error: unknown) => void;
  private lifetime = new AbortController();
  private waiters = new Set<Waiter>();
  private version = 0;
  private failures = 0;
  private running = false;
  private timer?: ReturnType<typeof setTimeout>;

  constructor(read: (signal: AbortSignal) => Promise<Directory>, apply: (directory: Directory) => void, report: (error: unknown) => void) {
    this.read = read; this.apply = apply; this.report = report;
  }
  invalidate() { this.version++; this.schedule(100); }
  refresh(room?: string): Promise<void> {
    if (this.lifetime.signal.aborted) return Promise.reject(this.lifetime.signal.reason);
    const version = ++this.version;
    return new Promise((resolve, reject) => {
      this.waiters.add({version, room, misses:0, resolve, reject});
      if (!this.running && this.timer === undefined) void this.run();
    });
  }
  dispose() {
    this.lifetime.abort(); clearTimeout(this.timer);
    for (const waiter of this.waiters) waiter.reject(this.lifetime.signal.reason);
    this.waiters.clear();
  }
  private schedule(delay: number) {
    if (this.running || this.timer !== undefined || this.lifetime.signal.aborted) return;
    this.timer = setTimeout(() => { this.timer = undefined; void this.run(); }, delay);
  }
  private async run() {
    this.running = true;
    const version = this.version, signal = this.lifetime.signal;
    let delay = 0;
    try {
      const directory = await this.read(signal);
      if (signal.aborted) return;
      this.apply(directory); this.failures = 0;
      for (const w of this.waiters) {
        if (w.version > version) continue; // Needs a read started after this caller's mutation.
        if (!w.room || directory.channels.some(c => c.channel === w.room)) w.resolve();
        else if (++w.misses >= MAX_ATTEMPTS) w.reject(new Error('Созданная комната пока не видна в каталоге.'));
        else { delay = Math.max(delay, backoff(w.misses)); continue; }
        this.waiters.delete(w);
      }
    } catch (error) {
      if (signal.aborted) return;
      if (++this.failures < MAX_ATTEMPTS) delay = backoff(this.failures);
      else {
        for (const w of this.waiters) if (w.version <= version) { w.reject(error); this.waiters.delete(w); }
        this.failures = 0; this.report(error);
      }
    } finally {
      this.running = false;
      if (delay || version !== this.version) this.schedule(delay || 100);
    }
  }
}

export function mayPublish(target: string, channels: Channel[]) {
  return !!target && (!target.startsWith('#') || channels.find(c => c.channel === target)?.canWrite === true);
}

// The broker limit applies to simultaneous subscriptions, not to directory visibility.
export const ROOM_LIMIT = 20;
export function subscribedRooms(rooms: string[], active: string) {
  return [...new Set(rooms.includes(active) ? [active, ...rooms] : rooms)].slice(0, ROOM_LIMIT);
}

export function groupThreads(threads: Conversation[], channels: Channel[], departments: Department[]) {
  const meta = new Map(channels.map(c => [c.channel, c]));
  const buckets = new Map<string, Conversation[]>();
  for (const thread of threads) {
    const room = meta.get(thread.target);
    if (thread.target.startsWith('#') && !room) continue;
    const key = room ? room.department ?? 'global' : 'direct';
    const bucket = buckets.get(key);
    if (bucket) bucket.push(thread); else buckets.set(key, [thread]);
  }
  return [{ key:'global', label:'Вне отделов' }, ...departments.map(d => ({ key:d.channel, label:d.name })),
    { key:'direct', label:'Личные сообщения' }].flatMap(group => {
      const entries = buckets.get(group.key);
      return entries?.length ? [{...group, threads:entries}] : [];
    });
}
