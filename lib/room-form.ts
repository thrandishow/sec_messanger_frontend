import type { Department } from './protocol.ts';

/** Global visibility is an intentional selection, never the default for a missing field. */
export function roomScope(value: FormDataEntryValue | null, allowed: Department[]): string | null | undefined {
  if (value === '__global__') return null;
  return typeof value === 'string' && allowed.some(d=>d.channel===value) ? value : undefined;
}