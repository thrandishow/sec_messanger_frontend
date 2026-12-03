import type { Command, ServerEvent } from './protocol.ts';
import { ROOM_LIMIT } from './room-directory.ts';

type Membership = {type:'join' | 'part'; channel:string};
export type Outgoing = Extract<Command, {type:'message'}>;
type Step = Membership | Outgoing | {type:'reconnect'} | {type:'send-failed'; code:string};
type Evidence = { joined?: string; notJoined?: string; reconnect?: boolean; sent?: boolean; sendFailed?: boolean };

/** Errors on this wire have no target or request ID. Never overlap commands. */
export class BrokerLane {
  private confirmed = new Set<string>();
  private pending?: Membership | Outgoing;
  private queued?: {message:Outgoing; since:number};
  private started = 0;
  private retries = new Map<string, {type:Membership['type']; after:number; delay:number}>();

  isJoined(room: string) { return this.confirmed.has(room); }

  enqueue(message: Outgoing, now = performance.now()) {
    if (this.queued || this.pending?.type === 'message') return false;
    this.queued = {message, since:now}; return true;
  }

  next(wanted: string[], canPublish: (target: string) => boolean, now: number): Step | undefined {
    if (this.pending) return now - this.started >= 15_000 ? {type:'reconnect'} : undefined;
    this.started = now;
    if (this.queued) {
      const {message, since} = this.queued, target = message.target;
      if (!canPublish(target)) { this.queued = undefined; return {type:'send-failed', code:'FORBIDDEN'}; }
      if (!target.startsWith('#') || this.isJoined(target)) {
        this.queued = undefined; this.pending = message; return message;
      }
      // Reopened during PART: keep the send behind the new JOIN, but never strand the draft indefinitely.
      if (!wanted.includes(target) || now - since >= 15_000) {
        this.queued = undefined; return {type:'send-failed', code:'NOT_JOINED'};
      }
      wanted = [target, ...wanted.filter(c => c !== target)];
    }
    const due = (room: string, type: Membership['type']) => {
      const retry = this.retries.get(room);
      return retry?.type !== type || now >= retry.after;
    };
    const part = [...this.confirmed].find(c => !wanted.includes(c) && due(c, 'part'));
    const join = wanted.find(c => !this.confirmed.has(c) && due(c, 'join'));
    if (part) this.pending = {type:'part', channel:part};
    else if (join && this.confirmed.size < ROOM_LIMIT) this.pending = {type:'join', channel:join};
    return this.pending;
  }

  receive(event: ServerEvent, own: string, now: number): Evidence {
    const pending = this.pending;
    if (event.type === 'message' && pending?.type === 'message' && event.from === own &&
        event.target === pending.target && event.text === pending.text && event.attachment?.id === pending.attachmentId) {
      this.pending = undefined; return {sent:true};
    }
    if (event.type === 'error' && pending) {
      this.pending = undefined;
      if (pending.type === 'message') {
        if (event.code === 'NOT_JOINED' && pending.target.startsWith('#')) {
          this.confirmed.delete(pending.target); return {sendFailed:true, notJoined:pending.target};
        }
        return {sendFailed:true};
      }
      const {type, channel} = pending;
      if (type === 'part' && event.code === 'NOT_JOINED') {
        this.confirmed.delete(channel); this.retries.delete(channel);
        return {notJoined:channel};
      }
      // The gateway won't accept PART for a revoked room. Only disconnect actually frees its slot.
      if (type === 'part' && event.code === 'FORBIDDEN') return {reconnect:true};
      const previous = this.retries.get(channel);
      const delay = previous?.type === type ? Math.min(30_000, previous.delay * 2) : 600;
      this.retries.set(channel, {type, delay, after:now + delay});
    }
    if ((event.type === 'join' && event.nickname === own) ||
        (event.type === 'names' && event.members.some(m => m.nickname === own))) {
      const acknowledgement = this.pending?.type === 'join' && this.pending.channel === event.channel;
      const fresh = !this.confirmed.has(event.channel) || acknowledgement;
      this.confirmed.add(event.channel);
      if (acknowledgement) { this.pending = undefined; this.retries.delete(event.channel); }
      return fresh ? {joined:event.channel} : {};
    }
    if (event.type === 'part' && event.nickname === own) {
      this.confirmed.delete(event.channel);
      this.retries.delete(event.channel);
      if (this.pending?.type === 'part' && this.pending.channel === event.channel) this.pending = undefined;
    }
    return {};
  }
}
