import { exposedPoint, validMessageId } from './engagement-tracking.ts';

type Rect = Pick<DOMRect, 'left' | 'top' | 'right' | 'bottom'>;
const ROW = '[data-engagement-id]';
const DIALOG = 'dialog[open], [role="dialog"][aria-modal="true"]:not([hidden])';

export function sampleMessages(rows: Iterable<HTMLElement>, root: Rect, doc: Document, width: number, height: number) {
  const visible: number[] = [], readable: number[] = [];
  if (doc.visibilityState !== 'visible') return { visible, readable };
  const unobstructed = doc.hasFocus() && !doc.querySelector(DIALOG);
  for (const row of rows) {
    const id = Number(row.dataset.engagementId);
    if (!row.isConnected || !validMessageId(id)) continue;
    const rect = row.getBoundingClientRect();
    if (Math.max(0, root.left, rect.left) >= Math.min(width, root.right, rect.right) ||
      Math.max(0, root.top, rect.top) >= Math.min(height, root.bottom, rect.bottom)) continue;
    visible.push(id);
    if (!unobstructed || row.dataset.receipt !== 'yes') continue;
    const content = row.querySelector<HTMLElement>('.message-text, .file-link');
    if (!content) continue;
    const point = exposedPoint(content.getBoundingClientRect(), root, width, height);
    if (point && row.contains(doc.elementFromPoint(...point))) readable.push(id);
  }
  return { visible, readable };
}

/** Observe rendered bubbles rather than history pages; keep old rows observed when prepending. */
export function observeMessages(root: HTMLElement, update: (ids: number[], readable: number[]) => void) {
  const candidates = new Set<HTMLElement>();
  let frame = 0;
  const scan = () => {
    const { visible, readable } = sampleMessages(candidates, root.getBoundingClientRect(), document, window.innerWidth, window.innerHeight);
    update(visible, readable);
  };
  const later = () => { if (!frame) frame = requestAnimationFrame(() => { frame = 0; scan(); }); };
  const observer = typeof IntersectionObserver === 'undefined' ? null : new IntersectionObserver(entries => {
    for (const entry of entries) {
      const row = entry.target as HTMLElement;
      if (entry.isIntersecting) candidates.add(row); else candidates.delete(row);
    }
    scan();
  }, { root, threshold: [0, 0.5, 1] });
  const register = (row: HTMLElement) => { if (observer) observer.observe(row); else candidates.add(row); };
  const remove = (row: HTMLElement) => { observer?.unobserve(row); candidates.delete(row); };
  const eachRow = (node: Node, fn: (row: HTMLElement) => void) => {
    if (!(node instanceof HTMLElement)) return;
    if (node.matches(ROW)) fn(node);
    else node.querySelectorAll<HTMLElement>(ROW).forEach(fn);
  };
  root.querySelectorAll<HTMLElement>(ROW).forEach(register);
  const rows = new MutationObserver(records => {
    for (const record of records) {
      record.removedNodes.forEach(node => eachRow(node, remove));
      record.addedNodes.forEach(node => eachRow(node, register));
    }
    later();
  });
  rows.observe(root, { subtree: true, childList: true });
  // Native modal dialogs can be opened by other parts of the app, not just this feed.
  const dialogs = new MutationObserver(records => {
    if (records.some(r => r.type === 'attributes' || [...r.addedNodes, ...r.removedNodes].some(n =>
      n instanceof Element && (n.matches('dialog,[role="dialog"]') || n.querySelector('dialog,[role="dialog"]'))))) scan();
  });
  dialogs.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ['open', 'aria-modal'] });
  const blur = () => update([], []);
  document.addEventListener('visibilitychange', scan);
  window.addEventListener('focus', scan); window.addEventListener('blur', blur);
  window.addEventListener('resize', later); root.addEventListener('scroll', later, { passive: true });
  const resize = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(later);
  resize?.observe(root); scan();
  return { scan, dispose() {
    cancelAnimationFrame(frame); rows.disconnect(); dialogs.disconnect(); observer?.disconnect(); resize?.disconnect();
    document.removeEventListener('visibilitychange', scan); window.removeEventListener('focus', scan); window.removeEventListener('blur', blur);
    window.removeEventListener('resize', later); root.removeEventListener('scroll', later);
  } };
}
