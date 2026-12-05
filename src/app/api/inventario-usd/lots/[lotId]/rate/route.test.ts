// PATCH /api/inventario-usd/lots/{lotId}/rate -- correct the USDT paid of an EnZona sync lot (admin+), even after it was used.

import { beforeEach, describe, expect, it, vi } from "vitest";

const requireRole = vi.fn();

const toErrorResponse = (error: unknown) => {
  const status = (error as { status?: number }).status ?? 500;
  const message = status >= 500 ? "Internal server error" : (error as Error).message;
  return new Response(JSON.stringify({ error: message }), { status });
};

vi.mock("@/lib/auth/account", () => ({ requireRole, toErrorResponse }));

function ctx(rpcResult: { data: unknown; error: unknown }) {
  const rpc = vi.fn(() => Promise.resolve(rpcResult));
  return { supabase: { rpc }, userId: "user-a", accountId: "account-a", role: "admin" as const, account: { id: "account-a", name: "A" } };
}

const post = (body?: unknown, raw?: string) =>
  new Request("http://local/x", { method: "PATCH", body: raw ?? (body === undefined ? undefined : JSON.stringify(body)) });

beforeEach(() => vi.clearAllMocks());

const LOT_ID = "22222222-2222-2222-2222-222222222222";
const params = (lotId: string) => ({ params: Promise.resolve({ lotId }) });
// What crm_editar_tasa_lote_usd returns: amount and remaining untouched, usdt_paid and the derived rate changed.
const RATE_ROW = { lot_id: LOT_ID, card_id: "card-1", amount_usd: "400", remaining_usd: "150", usdt_paid: "380", usd_per_usdt: "1.052632", source: "enzona_sync" };

describe("PATCH /api/inventario-usd/lots/[lotId]/rate", () => {
  it("requires admin", async () => {
    const { PATCH } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "Forbidden", status: 403 });
    expect((await PATCH(post({ usdtPaid: 380 }), params(LOT_ID))).status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
  });

  it("rejects a malformed lot id and a bad USDT paid without calling the RPC", async () => {
    const { PATCH } = await import("./route");
    const c = ctx({ data: null, error: null });
    requireRole.mockResolvedValue(c);

    expect((await PATCH(post({ usdtPaid: 380 }), params("nope"))).status).toBe(400);
    for (const body of [{}, { usdtPaid: 0 }, { usdtPaid: -1 }, { usdtPaid: 1e12 }, { usdtPaid: "380" }, { usdtPaid: 380, amountUsd: 1 }]) {
      const response = await PATCH(post(body), params(LOT_ID));
      expect(response.status).toBe(400);
    }
    expect((await PATCH(post({ usdtPaid: 0 }), params(LOT_ID))).json()).resolves.toEqual({ error: "invalid_rate" });
    expect(c.supabase.rpc).not.toHaveBeenCalled();
  });

  it("calls crm_editar_tasa_lote_usd with the lot and USDT paid and returns the mapped lot", async () => {
    const { PATCH } = await import("./route");
    const c = ctx({ data: RATE_ROW, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await PATCH(post({ usdtPaid: 380 }), params(LOT_ID));

    expect(response.status).toBe(200);
    expect(c.supabase.rpc).toHaveBeenCalledWith("crm_editar_tasa_lote_usd", { p_lot_id: LOT_ID, p_usdt_paid: 380 });
    expect(await response.json()).toEqual({
      ok: true,
      lot: { id: LOT_ID, cardId: "card-1", amountUsd: 400, remainingUsd: 150, usdtPaid: 380, usdPerUsdt: 1.052632, source: "enzona_sync" },
    });
  });

  it("maps the RPC refusals: not a sync lot -> 400 with the machine code, forbidden 403, unknown 404, anything else 500", async () => {
    const { PATCH } = await import("./route");
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "22023", message: "lote_no_sincronizado: only a lot created by the EnZona sync can have its rate edited" } }));
    const notSynced = await PATCH(post({ usdtPaid: 380 }), params(LOT_ID));
    expect(notSynced.status).toBe(400);
    expect(await notSynced.json()).toEqual({ error: "lote_no_sincronizado" });

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "42501", message: "only an owner or admin can edit the rate of a lot" } }));
    expect((await PATCH(post({ usdtPaid: 380 }), params(LOT_ID))).status).toBe(403);

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "P0002", message: "lot not found" } }));
    expect((await PATCH(post({ usdtPaid: 380 }), params(LOT_ID))).status).toBe(404);

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "XX000", message: "boom" } }));
    expect((await PATCH(post({ usdtPaid: 380 }), params(LOT_ID))).status).toBe(500);
    expect(errorSpy).toHaveBeenCalled();

    errorSpy.mockRestore();
  });
});
