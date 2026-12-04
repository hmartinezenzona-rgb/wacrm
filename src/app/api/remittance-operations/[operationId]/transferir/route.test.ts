// Route tests for POST /api/remittance-operations/{operationId}/transferir.
// Supabase and fetch are mocked: no network, no money.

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
const CARD_UUID = "a".repeat(32);
const FULL_CARD = "9760123412341234";

const ENABLED = { data: { beta_features: ["operations_panel"] }, error: null };
const DISABLED = { data: { beta_features: [] }, error: null };

const attempt = (over: Record<string, unknown> = {}) => ({
  attempt_id: ATTEMPT_ID, operation_id: OPERATION_ID, beneficiary_id: BENEFICIARY_ID, ref: "wcref1234567",
  decision: "enviar", state: "pending", attempts: 1, service: "clasica", currency: "USD", amount: 25.5,
  destination_last4: "1234", enzona_account: "osmany", enzona_card_uuid: CARD_UUID,
  source_card_kind: "usd", source_card_id: "c", error_code: null, error_detail: null,
  capture_state: "none", capture_path: null, destination_card: FULL_CARD, phone: "5355555555", ...over,
});

function makeCtx(opts: { profile?: unknown; rpc: (name: string, args: Record<string, unknown>) => unknown }) {
  const rpc = vi.fn((name: string, args: Record<string, unknown>) => Promise.resolve(opts.rpc(name, args)));
  const builder = {
    select: vi.fn(() => builder),
    eq: vi.fn(() => builder),
    maybeSingle: vi.fn(() => Promise.resolve(opts.profile ?? ENABLED)),
  };
  return { supabase: { from: vi.fn(() => builder), rpc }, userId: "u", accountId: "a", role: "admin" as const, account: { id: "a", name: "A" } };
}

const fetchMock = vi.fn();
const jsonRes = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });

const request = (body?: unknown, raw?: string) =>
  new Request("http://local/x", { method: "POST", body: raw ?? (body === undefined ? undefined : JSON.stringify(body)) });
const params = (operationId = OPERATION_ID) => ({ params: Promise.resolve({ operationId }) });
const VALID = { beneficiaryId: BENEFICIARY_ID };

/** rpc stub: prepare returns `prepared`, registrar echoes the state it was asked to record. */
function happyRpc(prepared: Record<string, unknown>, registrar?: (args: Record<string, unknown>) => unknown) {
  return (name: string, args: Record<string, unknown>) => {
    if (name === "crm_enzona_preparar_intento") return { data: prepared, error: null };
    if (name === "crm_enzona_registrar_resultado") {
      return registrar ? registrar(args) : { data: attempt({ decision: "registrado", state: args.p_state, error_code: args.p_error_code ?? null, destination_card: undefined, phone: undefined }), error: null };
    }
    throw new Error(`unexpected rpc ${name}`);
  };
}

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

describe("POST transferir: gating", () => {
  it("requires the admin role (non-admin -> 403, no rpc, no fetch)", async () => {
    const { POST } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "needs admin", status: 403 });
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("404 when the operations panel flag is off", async () => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ profile: DISABLED, rpc: () => { throw new Error("no rpc"); } });
    requireRole.mockResolvedValueOnce(ctx);
    expect((await POST(request(VALID), params())).status).toBe(404);
    expect(ctx.supabase.rpc).not.toHaveBeenCalled();
  });
  it("400 on a bad operation id, bad JSON and a bad beneficiary id", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValue(makeCtx({ rpc: () => { throw new Error("no rpc"); } }));
    expect((await POST(request(VALID), params("nope"))).status).toBe(400);
    expect((await POST(request(undefined, "{bad"), params())).status).toBe(400);
    expect((await POST(request({ beneficiaryId: "x" }), params())).status).toBe(400);
    expect((await POST(request({}), params())).status).toBe(400);
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

describe("POST transferir: RPC refusals", () => {
  it("maps 22023 to 400 with the machine code and never calls EnZona", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: () => ({ data: null, error: { code: "22023", message: "estado_no_listo: the operation is x" } }) }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ code: "estado_no_listo" });
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("maps 42501 -> 403 and P0002 -> 404", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: () => ({ data: null, error: { code: "42501", message: "x" } }) }));
    expect((await POST(request(VALID), params())).status).toBe(403);
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: () => ({ data: null, error: { code: "P0002", message: "x" } }) }));
    expect((await POST(request(VALID), params())).status).toBe(404);
  });
  it("unmapped RPC errors become a 500", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: () => ({ data: null, error: { code: "XX000", message: "boom" } }) }));
    vi.spyOn(console, "error").mockImplementation(() => {});
    expect((await POST(request(VALID), params())).status).toBe(500);
  });
});

describe("POST transferir: decisions", () => {
  it("ya_enviado -> 200 alreadySent, no fetch", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ decision: "ya_enviado", state: "sent", destination_card: undefined, phone: undefined })) }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent", alreadySent: true, attempt: { attempt_id: ATTEMPT_ID } });
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it.each(["pending", "uncertain"])("bloqueado (%s) -> 409 intento_bloqueado with zero fetch calls", async (state) => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ decision: "bloqueado", state, destination_card: undefined, phone: undefined })) }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ state, error: "intento_bloqueado" });
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

describe("POST transferir: send and outcome mapping", () => {
  it("sent: 200, calls EnZona once with the right payload, records sent, hides card and phone", async () => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.state).toBe("sent");
    expect(JSON.stringify(body)).not.toContain(FULL_CARD);
    expect(JSON.stringify(body)).not.toContain("5355555555");
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/transferir");
    expect(JSON.parse(init.body)).toEqual({ tarjeta: FULL_CARD, monto: 25.5, celular: "5355555555", uuid_origen: CARD_UUID, ref: "wcref1234567", descripcion: "" });
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({ p_attempt_id: ATTEMPT_ID, p_state: "sent" }));
  });
  it("failed on a safe error: 422 with the error code", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt()) }));
    fetchMock.mockResolvedValue(jsonRes(422, { ok: false, error: "rechazada_por_enzona" }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(422);
    expect(await res.json()).toMatchObject({ state: "failed", errorCode: "rechazada_por_enzona" });
  });
  it("uncertain on envio_incierto: 409", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt()) }));
    fetchMock.mockResolvedValue(jsonRes(409, { ok: false, error: "envio_incierto" }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ state: "uncertain", errorCode: "envio_incierto" });
  });
  it("timeout -> uncertain", async () => {
    const { POST } = await import("./route");
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockRejectedValue(Object.assign(new Error("t"), { name: "TimeoutError" }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({ p_state: "uncertain", p_error_code: "timeout" }));
  });
  it("network error and non-JSON answer -> uncertain", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValue(makeCtx({ rpc: happyRpc(attempt()) }));
    fetchMock.mockRejectedValueOnce(new Error("ECONNRESET"));
    expect((await (await POST(request(VALID), params())).json()).state).toBe("uncertain");
    fetchMock.mockResolvedValueOnce(new Response("<html>", { status: 502 }));
    expect((await (await POST(request(VALID), params())).json()).state).toBe("uncertain");
  });
  it("missing EnZona config -> failed (never called)", async () => {
    const { POST } = await import("./route");
    delete process.env.ENZONA_API_OSMANY_KEY;
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt()) }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(422);
    expect(await res.json()).toMatchObject({ state: "failed", errorCode: "not_configured" });
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("missing phone still sends (the phone is only EnZona's optional notice)", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ phone: null })) }));
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent" });
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const body = JSON.parse(String(fetchMock.mock.calls[0][1]?.body));
    expect(body.celular).toBe("");
  });
  it("recording failure after the EnZona call -> 500 flagged uncertain", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt(), () => ({ data: null, error: { code: "XX000", message: "db down" } })) }));
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    vi.spyOn(console, "error").mockImplementation(() => {});
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(500);
    expect(await res.json()).toMatchObject({ state: "uncertain", error: "resultado_no_registrado" });
  });
});

describe("POST transferir: per-card serialization", () => {
  it("two sends on the same EnZona card never overlap", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValue(makeCtx({ rpc: happyRpc(attempt()) }));
    let inFlight = 0;
    let maxInFlight = 0;
    fetchMock.mockImplementation(async () => {
      inFlight++;
      maxInFlight = Math.max(maxInFlight, inFlight);
      await new Promise((r) => setTimeout(r, 10));
      inFlight--;
      return jsonRes(200, { ok: true });
    });
    await Promise.all([POST(request(VALID), params()), POST(request(VALID), params())]);
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(maxInFlight).toBe(1);
  });
});

describe("GET transferir: list the operation's attempts", () => {
  const getRequest = () => new Request("http://local/x", { method: "GET" });
  function listCtx(rows: { data: unknown; error: unknown }, profile: unknown = ENABLED) {
    const select = vi.fn();
    const eq = vi.fn();
    const rowsBuilder = { select, eq, then: (resolve: (v: unknown) => unknown) => resolve(rows) };
    select.mockReturnValue(rowsBuilder);
    eq.mockReturnValue(rowsBuilder);
    const profileBuilder = { select: vi.fn(() => profileBuilder), eq: vi.fn(() => profileBuilder), maybeSingle: vi.fn(() => Promise.resolve(profile)) };
    const from = vi.fn((table: string) => (table === "profiles" ? profileBuilder : rowsBuilder));
    return { ctx: { supabase: { from }, userId: "u", accountId: "a", role: "admin" as const, account: { id: "a", name: "A" } }, select, eq };
  }

  it("non-admin -> 403; flag off -> 404; bad uuid -> 400; never calls EnZona", async () => {
    const { GET } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "needs admin", status: 403 });
    expect((await GET(getRequest(), params())).status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
    requireRole.mockResolvedValueOnce(listCtx({ data: [], error: null }, DISABLED).ctx);
    expect((await GET(getRequest(), params())).status).toBe(404);
    requireRole.mockResolvedValueOnce(listCtx({ data: [], error: null }).ctx);
    expect((await GET(getRequest(), params("bad"))).status).toBe(400);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("returns only the safe columns, filtered by operation", async () => {
    const { GET } = await import("./route");
    const rows = [{ beneficiary_id: BENEFICIARY_ID, state: "sent", capture_state: "ok", capture_path: "p", error_code: null, destination_last4: "1234", amount: 10, currency: "USD", service: "clasica" }];
    const { ctx, select, eq } = listCtx({ data: rows, error: null });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await GET(getRequest(), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ attempts: rows });
    expect(eq).toHaveBeenCalledWith("operation_id", OPERATION_ID);
    const cols = String(select.mock.calls[0][0]);
    expect(cols).not.toMatch(/destination_card|phone|ref\b|enzona_card_uuid/);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("a read error -> 500", async () => {
    const { GET } = await import("./route");
    requireRole.mockResolvedValueOnce(listCtx({ data: null, error: { code: "XX000" } }).ctx);
    expect((await GET(getRequest(), params())).status).toBe(500);
  });
});
