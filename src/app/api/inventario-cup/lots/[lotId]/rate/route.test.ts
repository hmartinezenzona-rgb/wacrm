// PATCH /api/inventario-cup/lots/{lotId}/rate -- correct the cost rate of an EnZona sync lot (admin+), even after it was used.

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
// What crm_editar_tasa_lote_cup returns: amount and remaining untouched, only the rate changed.
const RATE_ROW = { lot_id: LOT_ID, card_id: "card-1", amount_cup: "400000", remaining_cup: "150000", rate_cup_per_usdt: "980", source: "enzona_sync" };

describe("PATCH /api/inventario-cup/lots/[lotId]/rate", () => {
  it("requires admin", async () => {
    const { PATCH } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "Forbidden", status: 403 });
    expect((await PATCH(post({ rateCupPerUsdt: 980 }), params(LOT_ID))).status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
  });

  it("rejects a malformed lot id and a bad rate without calling the RPC", async () => {
    const { PATCH } = await import("./route");
    const c = ctx({ data: null, error: null });
    requireRole.mockResolvedValue(c);

    expect((await PATCH(post({ rateCupPerUsdt: 980 }), params("nope"))).status).toBe(400);
    for (const body of [{}, { rateCupPerUsdt: 0 }, { rateCupPerUsdt: -1 }, { rateCupPerUsdt: 1e9 }, { rateCupPerUsdt: "980" }, { rateCupPerUsdt: 980, amountCup: 1 }]) {
      const response = await PATCH(post(body), params(LOT_ID));
      expect(response.status).toBe(400);
    }
    expect((await PATCH(post({ rateCupPerUsdt: 0 }), params(LOT_ID))).json()).resolves.toEqual({ error: "invalid_rate" });
    expect(c.supabase.rpc).not.toHaveBeenCalled();
  });

  it("calls crm_editar_tasa_lote_cup with the lot and rate and returns the mapped lot", async () => {
    const { PATCH } = await import("./route");
    const c = ctx({ data: RATE_ROW, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await PATCH(post({ rateCupPerUsdt: 980 }), params(LOT_ID));

    expect(response.status).toBe(200);
    expect(c.supabase.rpc).toHaveBeenCalledWith("crm_editar_tasa_lote_cup", { p_lot_id: LOT_ID, p_rate: 980 });
    expect(await response.json()).toEqual({
      ok: true,
      lot: { id: LOT_ID, cardId: "card-1", amountCup: 400000, remainingCup: 150000, rateCupPerUsdt: 980, source: "enzona_sync" },
    });
  });

  it("maps the RPC refusals: not a sync lot -> 400 with the machine code, forbidden 403, unknown 404, anything else 500", async () => {
    const { PATCH } = await import("./route");
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "22023", message: "lote_no_sincronizado: only a lot created by the EnZona sync can have its rate edited" } }));
    const notSynced = await PATCH(post({ rateCupPerUsdt: 980 }), params(LOT_ID));
    expect(notSynced.status).toBe(400);
    expect(await notSynced.json()).toEqual({ error: "lote_no_sincronizado" });

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "42501", message: "only an owner or admin can edit the rate of a lot" } }));
    expect((await PATCH(post({ rateCupPerUsdt: 980 }), params(LOT_ID))).status).toBe(403);

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "P0002", message: "lot not found" } }));
    expect((await PATCH(post({ rateCupPerUsdt: 980 }), params(LOT_ID))).status).toBe(404);

    requireRole.mockResolvedValueOnce(ctx({ data: null, error: { code: "XX000", message: "boom" } }));
    expect((await PATCH(post({ rateCupPerUsdt: 980 }), params(LOT_ID))).status).toBe(500);
    expect(errorSpy).toHaveBeenCalled();

    errorSpy.mockRestore();
  });
});
