// Browser client of the EnZona balance sync (odd/tasks/enzona-saldo.md T6b). The route returns
// { ok: true, summary }; this turns any transport or shape problem into a typed failure the page can
// show as a toast, so a bad answer never becomes an unhandled rejection.

export const SYNC_URL = "/api/enzona/sincronizar-saldos";

export interface BalanceSyncSummary {
  checked: number;
  equal: number;
  lowered: number;
  raised: number;
  skipped: number;
  errors: number;
}

export type BalanceSyncResult =
  | { ok: true; summary: BalanceSyncSummary }
  | { ok: false; kind: "network" }
  | { ok: false; kind: "http"; status: number }
  | { ok: false; kind: "malformed" };

type FetchLike = typeof fetch;

const COUNT_KEYS = ["checked", "equal", "lowered", "raised", "skipped", "errors"] as const;

function count(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

/** The six counts, all finite numbers; anything else is a malformed summary. */
function parseSummary(value: unknown): BalanceSyncSummary | null {
  if (typeof value !== "object" || value === null) return null;
  const row = value as Record<string, unknown>;
  const summary = {} as BalanceSyncSummary;
  for (const key of COUNT_KEYS) {
    const parsed = count(row[key]);
    if (parsed === null) return null;
    summary[key] = parsed;
  }
  return summary;
}

export async function requestBalanceSync(fetchImpl: FetchLike = fetch): Promise<BalanceSyncResult> {
  let response: Response;
  try {
    response = await fetchImpl(SYNC_URL, { method: "POST" });
  } catch {
    return { ok: false, kind: "network" };
  }

  if (!response.ok) return { ok: false, kind: "http", status: response.status };

  let body: unknown;
  try {
    body = await response.json();
  } catch {
    return { ok: false, kind: "malformed" };
  }

  if (typeof body !== "object" || body === null) return { ok: false, kind: "malformed" };
  const envelope = body as { ok?: unknown; summary?: unknown };
  if (envelope.ok !== true) return { ok: false, kind: "malformed" };

  const summary = parseSummary(envelope.summary);
  if (summary === null) return { ok: false, kind: "malformed" };

  return { ok: true, summary };
}
