// Route tests for POST /api/enzona/sincronizar-saldos. Auth, the admin client and the sync are mocked.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const requireRole = vi.fn();
const toErrorResponse = (error: unknown) => {
  const status = (error as { status?: number }).status ?? 500;
  const message = status >= 500 ? "Internal server error" : (error as Error).message;
  return new Response(JSON.stringify({ error: message }), { status });
};
vi.mock("@/lib/auth/account", () => ({ requireRole, toErrorResponse }));

const supabaseAdmin = vi.fn();
vi.mock("@/lib/ai/admin-client", () => ({ supabaseAdmin }));

const loadLinkedCards = vi.fn();
const syncLinkedCardBalances = vi.fn();
vi.mock("@/lib/enzona/sync-balances", () => ({ loadLinkedCards, syncLinkedCardBalances }));

const SECRET = "notify-secret-value";
const LINKED_CARD = { kind: "cup", cardId: "c1", accountId: "a1", enzonaAccount: "osmany", enzonaCardUuid: "a".repeat(32) };
const SUMMARY = { checked: 1, equal: 1, lowered: 0, raised: 0, skipped: 0, errors: 0, outcomes: [{ kind: "cup", cardId: "c1", enzonaAccount: "osmany", result: "equal" }] };

function makeDb(opts: { secret?: string | null; secretError?: { code?: string } | null; rpc?: (args: Record<string, unknown>) => unknown } = {}) {
  const maybeSingle = vi.fn(() => Promise.resolve({
    data: opts.secret === undefined || opts.secret === null ? null : { valor: opts.secret },
    error: opts.secretError ?? null,
  }));
  const eq = vi.fn(() => ({ maybeSingle }));
  const select = vi.fn(() => ({ eq }));
  const from = vi.fn(() => ({ select }));
  const rpc = vi.fn((name: string, args: Record<string, unknown>) => Promise.resolve(opts.rpc ? opts.rpc(args) : { data: { action: "equal" }, error: null }));
  return { db: { from, rpc } as never, from, rpc };
}

const request = (headers: Record<string, string> = {}) => new Request("http://local/api/enzona/sincronizar-saldos", { method: "POST", headers });

beforeEach(() => {
  loadLinkedCards.mockResolvedValue([LINKED_CARD]);
  syncLinkedCardBalances.mockResolvedValue(SUMMARY);
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.clearAllMocks();
});

describe("POST sincronizar-saldos: authorization", () => {
  it("a valid cron secret bypasses the session and runs with source cron", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    const { POST } = await import("./route");
    const res = await POST(request({ "x-cerebro-secret": SECRET }));
    expect(res.status).toBe(200);
    expect(requireRole).not.toHaveBeenCalled();
    expect(loadLinkedCards).toHaveBeenCalledWith(db);
    expect(syncLinkedCardBalances).toHaveBeenCalledWith(expect.objectContaining({ cards: [LINKED_CARD], source: "cron" }));
  });

  it.each([
    ["missing", {}],
    ["wrong", { "x-cerebro-secret": "nope" }],
  ])("%s secret with no admin session -> 401 and never syncs", async (_name, headers) => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    requireRole.mockRejectedValueOnce({ status: 401, message: "Unauthorized" });
    const { POST } = await import("./route");
    const res = await POST(request(headers));
    expect(res.status).toBe(401);
    expect(requireRole).toHaveBeenCalledWith("admin");
    expect(loadLinkedCards).not.toHaveBeenCalled();
    expect(syncLinkedCardBalances).not.toHaveBeenCalled();
  });

  it("an admin session without a valid secret runs with source manual", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    requireRole.mockResolvedValueOnce({ supabase: {}, userId: "u", accountId: "a", role: "admin" });
    const { POST } = await import("./route");
    const res = await POST(request({ "x-cerebro-secret": "wrong" }));
    expect(res.status).toBe(200);
    expect(requireRole).toHaveBeenCalledWith("admin");
    expect(syncLinkedCardBalances).toHaveBeenCalledWith(expect.objectContaining({ source: "manual" }));
  });

  it("an admin session only syncs its own account's cards", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    requireRole.mockResolvedValueOnce({ supabase: {}, userId: "u", accountId: LINKED_CARD.accountId, role: "admin" });
    loadLinkedCards.mockResolvedValueOnce([
      LINKED_CARD,
      { ...LINKED_CARD, cardId: "otra-cuenta", accountId: "a-otra" },
    ]);
    const { POST } = await import("./route");
    const res = await POST(request());
    expect(res.status).toBe(200);
    expect(syncLinkedCardBalances).toHaveBeenCalledWith(expect.objectContaining({ cards: [LINKED_CARD] }));
  });

  it("a non-admin session gets the app's error shape", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    requireRole.mockRejectedValueOnce({ status: 403, message: "Forbidden" });
    const { POST } = await import("./route");
    const res = await POST(request());
    expect(res.status).toBe(403);
    expect(syncLinkedCardBalances).not.toHaveBeenCalled();
  });
});

describe("POST sincronizar-saldos: work and response", () => {
  it("answers { ok: true, summary } with no-store", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    const { POST } = await import("./route");
    const res = await POST(request({ "x-cerebro-secret": SECRET }));
    expect(await res.json()).toEqual({ ok: true, summary: SUMMARY });
    expect(res.headers.get("cache-control")).toContain("no-store");
  });

  it("calls the service-role RPC with the sync arguments", async () => {
    const { db, rpc } = makeDb({ secret: SECRET, rpc: () => ({ data: { action: "lowered" }, error: null }) });
    supabaseAdmin.mockReturnValue(db);
    const { POST } = await import("./route");
    await POST(request({ "x-cerebro-secret": SECRET }));
    const opts = syncLinkedCardBalances.mock.calls[0][0] as {
      apply: (kind: string, cardId: string, balance: number, source: string) => Promise<unknown>;
    };
    const result = await opts.apply("cup", "c1", 12.5, "cron");
    expect(rpc).toHaveBeenCalledWith("crm_enzona_aplicar_saldo", {
      p_kind: "cup", p_card_id: "c1", p_balance: 12.5, p_source: "cron",
    });
    expect(result).toEqual({ action: "lowered" });
  });

  it("maps an RPC error to a per-card error result without its message", async () => {
    const { db } = makeDb({ secret: SECRET, rpc: () => ({ data: null, error: { code: "P0002", message: "card not found" } }) });
    supabaseAdmin.mockReturnValue(db);
    const { POST } = await import("./route");
    await POST(request({ "x-cerebro-secret": SECRET }));
    const opts = syncLinkedCardBalances.mock.calls[0][0] as {
      apply: (kind: string, cardId: string, balance: number, source: string) => Promise<unknown>;
    };
    expect(await opts.apply("cup", "c1", 1, "cron")).toEqual({ action: "error", error_code: "P0002" });
  });

  it("a sync failure answers a generic 500 and logs only a code", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    syncLinkedCardBalances.mockRejectedValueOnce(Object.assign(new Error("https://enzona.example/secret"), { code: "XX000" }));
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    const { POST } = await import("./route");
    const res = await POST(request({ "x-cerebro-secret": SECRET }));
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: "Internal server error" });
    const logged = errorSpy.mock.calls.flat().map(String).join(" ");
    expect(logged).toContain("XX000");
    expect(logged).not.toContain("enzona.example");
  });

  it("a load failure answers a generic 500 without leaking its message", async () => {
    const { db } = makeDb({ secret: SECRET });
    supabaseAdmin.mockReturnValue(db);
    loadLinkedCards.mockRejectedValueOnce(new Error("secret key abc"));
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { POST } = await import("./route");
    const res = await POST(request({ "x-cerebro-secret": SECRET }));
    expect(res.status).toBe(500);
    expect(JSON.stringify(await res.json())).not.toContain("secret key");
    expect(syncLinkedCardBalances).not.toHaveBeenCalled();
  });

  it("a secret read error answers 500 and never syncs", async () => {
    const { db } = makeDb({ secretError: { code: "XX000" } });
    supabaseAdmin.mockReturnValue(db);
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { POST } = await import("./route");
    const res = await POST(request({ "x-cerebro-secret": SECRET }));
    expect(res.status).toBe(500);
    expect(loadLinkedCards).not.toHaveBeenCalled();
    expect(syncLinkedCardBalances).not.toHaveBeenCalled();
  });
});
