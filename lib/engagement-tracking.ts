export const validMessageId = (id: number) => Number.isSafeInteger(id) && id > 0;

type Rect = { left: number; top: number; right: number; bottom: number };
/** A hit-test point only when at least half the readable area is on screen. */
export function exposedPoint(row: Rect, scroller: Rect, width: number, height: number): [number, number] | null {
  const left = Math.max(0, scroller.left), top = Math.max(0, scroller.top);
  const right = Math.min(width, scroller.right), bottom = Math.min(height, scroller.bottom);
  const x1 = Math.max(left, row.left), y1 = Math.max(top, row.top);
  const x2 = Math.min(right, row.right), y2 = Math.min(bottom, row.bottom);
  if (x2 <= x1 || y2 <= y1 || x2 - x1 < Math.min(row.right - row.left, right - left) / 2 ||
    y2 - y1 < Math.min(row.bottom - row.top, bottom - top) / 2) return null;
  return [(x1 + x2) / 2, (y1 + y2) / 2];
}

/** Continuous time on screen, not time since delivery or the history fetch. */
export class VisibleReceipts {
  private readonly dwell: number;
  private firstVisible = new Map<number, number>();
  private confirmed = new Set<number>();

  constructor(dwell = 550) { this.dwell = dwell; }

  observe(ids: Iterable<number>, now: number) {
    const next = new Map<number, number>();
    for (const id of ids) {
      if (validMessageId(id) && !this.confirmed.has(id)) next.set(id, this.firstVisible.get(id) ?? now);
    }
    this.firstVisible = next;
  }

  due(now: number): number[] {
    return [...this.firstVisible].filter(([, start]) => now - start >= this.dwell).map(([id]) => id);
  }

  nextDelay(now: number): number | undefined {
    let delay: number | undefined;
    for (const start of this.firstVisible.values()) {
      const remaining = Math.max(0, this.dwell - (now - start));
      if (delay === undefined || remaining < delay) delay = remaining;
    }
    return delay;
  }

  acknowledge(ids: Iterable<number>) {
    for (const id of ids) {
      this.confirmed.add(id);
      this.firstVisible.delete(id);
    }
  }
}
