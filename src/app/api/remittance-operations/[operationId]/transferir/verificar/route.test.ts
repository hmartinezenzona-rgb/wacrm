// Route tests for POST /api/remittance-operations/{operationId}/transferir/verificar.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const requireRole = vi.fn();
const toErrorResponse = (error: unknown) => {
  const status = (error as { status?: number }).status ?? 500;
  const message = status >= 500 ? "Internal server error" : (error as Error).message;
  return new Response(JSON.stringify({ error: message }), { status });
};
vi.mock("@/lib/auth/account", () => ({ requireRole, toErrorResponse }));

const OPERATION_ID = "11111111-1111-1111-1111-111111111111";
const BENEFICIARY_ID = "22222222-2222-2222-2222-222222222222";
const ATTEMPT_ID = "33333333-3333-3333-3333-333333333333";
const ENABLED = { data: { beta_features: ["operations_panel"] }, error: null };

const row = (state: string) => ({ id: ATTEMPT_ID, state, ref: "wcref1234567", enzona_account: "osmany" });

function makeCtx(opts: { attempt?: { data: unknown; error: unknown }; profile?: unknown; rpc?: (n: string, a: Record<string, unknown>) => unknown }) {
  const rpc = vi.fn((n: string, a: Record<string, unknown>) =>
    Promise.resolve(opts.rpc ? opts.rpc(n, a) : { data: { attempt_id: ATTEMPT_ID, state: a.p_state }, error: null }),
  );
  const from = vi.fn((table: string) => {
    const builder = {
      select: vi.fn(() => builder),
      eq: vi.fn(() => builder),
      maybeSingle: vi.fn(() => Promise.resolve(table === "profiles" ? (opts.profile ?? ENABLED) : (opts.attempt ?? { data: null, error: null }))),
    };
    return builder;
  });
  return { supabase: { from, rpc }, userId: "u", accountId: "a", role: "admin" as const, account: { id: "a", name: "A" } };
}

const fetchMock = vi.fn();
const jsonRes = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
const request = (body?: unknown, raw?: string) =>
  new Request("http://local/x", { method: "POST", body: raw ?? (body === undefined ? undefined : JSON.stringify(body)) });
const params = (operationId = OPERATION_ID) => ({ params: Promise.resolve({ operationId }) });
const VALID = { beneficiaryId: BENEFICIARY_ID };

beforeEach(() => {
  vi.stubGlobal("fetch", fetchMock);
  process.env.ENZONA_API_OSMANY_URL = "http://127.0.0.1:9001";
  process.env.ENZONA_API_OSMANY_KEY = "secret-key";
});
afterEach(() => {
  vi.unstubAllGlobals();
  fetchMock.mockReset();
  vi.clearAllMocks();
  delete process.env.ENZONA_API_OSMANY_URL;
  delete process.env.ENZONA_API_OSMANY_KEY;
});

describe("POST transferir/verificar: gating", () => {
  it("non-admin -> 403", async () => {
    const { POST } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "needs admin", status: 403 });
    expect((await POST(request(VALID), params())).status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
  });
  it("flag off -> 404; bad uuid / body -> 400", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ profile: { data: { beta_features: [] }, error: null } }));
    expect((await POST(request(VALID), params())).status).toBe(404);
    requireRole.mockResolvedValue(makeCtx({}));
    expect((await POST(request(VALID), params("bad"))).status).toBe(400);
    expect((await POST(request(undefined, "{bad"), params())).status).toBe(400);
    expect((await POST(request({ beneficiaryId: "x" }), params())).status).toBe(400);
  });
  it("no attempt -> 404, no fetch", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ attempt: { data: null, error: null } }));
    expect((await POST(request(VALID), params())).status).toBe(404);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it.each(["sent", "failed"])("state %s is not verified (409, no fetch)", async (state) => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ attempt: { data: row(state), error: null } }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ state, error: "estado_no_verificable" });
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

describe("POST transferir/verificar: EnZona answers", () => {
  it.each(["uncertain", "pending"])("found once from %s -> recorded as sent", async (state) => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ attempt: { data: row(state), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true, encontrada: true, coincidencias: 1 }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent", verified: true });
    expect(fetchMock.mock.calls[0][0]).toBe("http://127.0.0.1:9001/verificar-envio?ref=wcref1234567");
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({ p_attempt_id: ATTEMPT_ID, p_state: "sent" }));
  });
  it("not found keeps the state and records nothing", async () => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ attempt: { data: row("uncertain"), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true, encontrada: false, coincidencias: 0 }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "uncertain", verified: false, enzona: { encontrada: false, coincidencias: 0 } });
    expect(ctx.supabase.rpc).not.toHaveBeenCalled();
  });
  it("ambiguous (2 matches) keeps uncertain and records nothing", async () => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ attempt: { data: row("uncertain"), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true, encontrada: true, coincidencias: 2 }));
    const res = await POST(request(VALID), params());
    expect(await res.json()).toMatchObject({ state: "uncertain", verified: false, enzona: { coincidencias: 2 } });
    expect(ctx.supabase.rpc).not.toHaveBeenCalled();
  });
  it("EnZona unreachable -> 502, state untouched", async () => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ attempt: { data: row("uncertain"), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockRejectedValue(new Error("ECONNRESET"));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(502);
    expect(await res.json()).toMatchObject({ state: "uncertain", error: "verificacion_no_disponible" });
    expect(ctx.supabase.rpc).not.toHaveBeenCalled();
  });
  it("recording failure after a positive verification -> 500, still uncertain", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({
      attempt: { data: row("uncertain"), error: null },
      rpc: () => ({ data: null, error: { code: "XX000", message: "db" } }),
    }));
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true, encontrada: true, coincidencias: 1 }));
    vi.spyOn(console, "error").mockImplementation(() => {});
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(500);
    expect(await res.json()).toMatchObject({ state: "uncertain", error: "resultado_no_registrado" });
  });
});
