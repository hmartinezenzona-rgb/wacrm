// Grouping + filtering the inbox conversation list by the effective status of
// each conversation's most relevant open operation. Pure, no I/O: the status
// map (conversationId -> EffectiveStatus) is produced by
// `openOperationStatusByConversation` and the list only arranges rows with it.

import type { Conversation } from "@/types";
import type { EffectiveStatus } from "@/lib/remittance-operations/effective-status";
import { URGENCY } from "./open-operation-status";

/**
 * The "estado" filter dimension. `all` keeps every row; `none` keeps the rows
 * with no open operation (a plain chat); anything else keeps rows whose open
 * operation's effective status matches exactly.
 */
export type EstadoFiltro = "all" | "none" | EffectiveStatus;

/** Filters by operation status; input order is preserved. */
export function filterByEstado(
  conversations: readonly Conversation[],
  statuses: ReadonlyMap<string, EffectiveStatus>,
  filtro: EstadoFiltro,
): Conversation[] {
  if (filtro === "all") return conversations.slice();
  return conversations.filter((c) => {
    const status = statuses.get(c.id) ?? null;
    return filtro === "none" ? status === null : status === filtro;
  });
}

export interface StatusGroup {
  /** `null` groups the rows with no open operation ("Sin operación"). */
  status: EffectiveStatus | null;
  items: Conversation[];
}

/**
 * Splits the list into status groups ordered most-urgent-first (the same
 * `URGENCY` order the chip picks by), with any status not in that list
 * appended deterministically and the "no open operation" group last. Input
 * order is preserved inside each group, so the caller's sort survives.
 */
export function groupByStatus(
  conversations: readonly Conversation[],
  statuses: ReadonlyMap<string, EffectiveStatus>,
): StatusGroup[] {
  const byStatus = new Map<EffectiveStatus | null, Conversation[]>();
  for (const c of conversations) {
    const status = statuses.get(c.id) ?? null;
    const list = byStatus.get(status);
    if (list) list.push(c);
    else byStatus.set(status, [c]);
  }

  const groups: StatusGroup[] = [];
  const emitted = new Set<EffectiveStatus | null>();
  for (const status of URGENCY) {
    const items = byStatus.get(status);
    if (items && items.length > 0) {
      groups.push({ status, items });
      emitted.add(status);
    }
  }
  // Defensive: any status outside the fixed order still renders, never dropped.
  const leftovers = [...byStatus.keys()]
    .filter((s): s is EffectiveStatus => s !== null && !emitted.has(s))
    .sort();
  for (const status of leftovers) {
    const items = byStatus.get(status);
    if (items) groups.push({ status, items });
  }
  const none = byStatus.get(null);
  if (none && none.length > 0) groups.push({ status: null, items: none });

  return groups;
}
