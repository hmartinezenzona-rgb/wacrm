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

const syncCardAfterSend = vi.fn();
vi.mock("@/lib/enzona/sync-after-send", () => ({ syncCardAfterSend }));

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
  const upload = vi.fn(() => Promise.resolve({ error: null }));
  return { supabase: { from: vi.fn(() => builder), rpc, storage: { from: vi.fn(() => ({ upload })) } }, userId: "u", accountId: "a", role: "admin" as const, account: { id: "a", name: "A" } };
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
    if (name === "crm_enzona_registrar_captura") return { data: { attempt_id: ATTEMPT_ID, capture_state: args.p_state }, error: null };
    throw new Error(`unexpected rpc ${name}`);
  };
}

const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3]);
/** Routes fetch by endpoint, logging the order of calls ("send:<ref>", "captura/test", "captura/imagen"). */
function enzonaFetch(log: string[], over: { send?: () => Response; test?: () => Response; image?: () => Response; sendDelayMs?: number } = {}) {
  fetchMock.mockImplementation(async (url: string, init?: { body?: string }) => {
    const u = String(url);
    if (u.endsWith("/transferir")) {
      log.push(`send-start:${JSON.parse(init!.body!).ref}`);
      if (over.sendDelayMs) await new Promise((r) => setTimeout(r, over.sendDelayMs));
      log.push(`send-end:${JSON.parse(init!.body!).ref}`);
      return over.send ? over.send() : jsonRes(200, { ok: true });
    }
    if (u.endsWith("/captura/test")) { log.push("captura/test"); return over.test ? over.test() : jsonRes(200, { ok: true }); }
    if (u.endsWith("/captura/imagen")) { log.push("captura/imagen"); return over.image ? over.image() : new Response(PNG, { status: 200 }); }
    throw new Error(`unexpected fetch ${u}`);
  });
}

beforeEach(() => {
  vi.stubGlobal("fetch", fetchMock);
  process.env.ENZONA_API_OSMANY_URL = "http://127.0.0.1:9001";
  process.env.ENZONA_API_OSMANY_KEY = "secret-key";
  process.env.ENZONA_MODE = "enviar";
});
afterEach(() => {
  delete process.env.ENZONA_MODE;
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
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/transferir");
    expect(JSON.parse(init.body)).toEqual({ tarjeta: FULL_CARD, monto: 25.5, celular: "5355555555", uuid_origen: CARD_UUID, ref: "wcref1234567", descripcion: "" });
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({ p_attempt_id: ATTEMPT_ID, p_state: "sent" }));
    // A real send aligns the source card with EnZona right away (best effort).
    expect(syncCardAfterSend).toHaveBeenCalledWith({ kind: "usd", cardId: "c", accountId: "a", enzonaAccount: "osmany", enzonaCardUuid: CARD_UUID });
  });
  it("a rejecting best-effort sync never changes the sent answer", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt()) }));
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    syncCardAfterSend.mockRejectedValueOnce(new Error("boom"));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent" });
  });
  it("failed on a safe error: 422 with the error code", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt()) }));
    fetchMock.mockResolvedValue(jsonRes(422, { ok: false, error: "rechazada_por_enzona" }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(422);
    expect(await res.json()).toMatchObject({ state: "failed", errorCode: "rechazada_por_enzona" });
    expect(syncCardAfterSend).not.toHaveBeenCalled();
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
    expect(String(fetchMock.mock.calls[0][0])).toBe("http://127.0.0.1:9001/transferir");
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

describe("POST transferir: send + capture under one per-account lock", () => {
  const OTHER_CARD = "b".repeat(32);

  it("a concurrent send on the same EnZona account (another card) waits for the first send AND its capture", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log, { sendDelayMs: 10 });
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ ref: "wcrefAAAAAA" })) }));
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ ref: "wcrefBBBBBB", enzona_card_uuid: OTHER_CARD })) }));
    const [r1, r2] = await Promise.all([POST(request(VALID), params()), POST(request(VALID), params())]);
    expect([r1.status, r2.status]).toEqual([200, 200]);
    expect(log).toEqual([
      "send-start:wcrefAAAAAA", "send-end:wcrefAAAAAA", "captura/test", "captura/imagen",
      "send-start:wcrefBBBBBB", "send-end:wcrefBBBBBB", "captura/test", "captura/imagen",
    ]);
  });
  it("sends on different EnZona accounts do not wait for each other", async () => {
    const { POST } = await import("./route");
    process.env.ENZONA_API_ELIABA_URL = "http://127.0.0.1:9002";
    process.env.ENZONA_API_ELIABA_KEY = "k2";
    const log: string[] = [];
    enzonaFetch(log, { sendDelayMs: 10 });
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ ref: "wcrefAAAAAA" })) }));
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ ref: "wcrefBBBBBB", enzona_account: "eliaba" })) }));
    await Promise.all([POST(request(VALID), params()), POST(request(VALID), params())]);
    expect(log.slice(0, 2)).toEqual(["send-start:wcrefAAAAAA", "send-start:wcrefBBBBBB"]);
    delete process.env.ENZONA_API_ELIABA_URL;
    delete process.env.ENZONA_API_ELIABA_KEY;
  });
  it("sent: captures right after, stores the PNG and answers 200 with captureState ok", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log);
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent", captureState: "ok", capturePath: `account-a/enzona/${ATTEMPT_ID}.png` });
    expect(log).toEqual(["send-start:wcref1234567", "send-end:wcref1234567", "captura/test", "captura/imagen"]);
    const names = ctx.supabase.rpc.mock.calls.map((c) => `${c[0]}:${c[1].p_state}`);
    expect(names).toEqual(["crm_enzona_preparar_intento:undefined", "crm_enzona_registrar_resultado:sent", "crm_enzona_registrar_captura:pending", "crm_enzona_registrar_captura:ok"]);
  });
  it("capture failure never changes the transfer: still 200 sent, capture recorded failed", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log, { test: () => jsonRes(500, { ok: false }) });
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent", captureState: "failed" });
    const calls = ctx.supabase.rpc.mock.calls.map((c) => `${c[0]}:${c[1].p_state}`);
    expect(calls).toContain("crm_enzona_registrar_captura:failed");
    expect(calls.filter((c) => c.startsWith("crm_enzona_registrar_resultado"))).toEqual(["crm_enzona_registrar_resultado:sent"]);
  });
  it("a throwing capture step (storage blows up) still answers sent", async () => {
    const { POST } = await import("./route");
    enzonaFetch([]);
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    ctx.supabase.storage.from = vi.fn(() => ({ upload: vi.fn(() => { throw new Error("boom"); }) })) as never;
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ state: "sent", captureState: "failed" });
  });
  it.each([
    ["failed", () => jsonRes(422, { ok: false, error: "rechazada_por_enzona" })],
    ["uncertain", () => jsonRes(500, { ok: false, error: "envio_incierto" })],
  ])("a %s send never triggers a capture", async (_n, send) => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log, { send });
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    await POST(request(VALID), params());
    expect(log.filter((l) => l.startsWith("captura"))).toEqual([]);
    expect(ctx.supabase.rpc.mock.calls.some((c) => c[0] === "crm_enzona_registrar_captura")).toBe(false);
  });
  it("a failure recording the result never captures", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log);
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt(), () => ({ data: null, error: { code: "XX000", message: "boom" } })) }));
    expect((await POST(request(VALID), params())).status).toBe(500);
    expect(log.filter((l) => l.startsWith("captura"))).toEqual([]);
  });
  it("ya_enviado does not capture (a retry is the manual captura route)", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log);
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ decision: "ya_enviado", state: "sent" })) }));
    await POST(request(VALID), params());
    expect(log).toEqual([]);
  });
  it("keeps working when the client has already disconnected (the request signal is not used)", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    enzonaFetch(log);
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt()) }));
    const controller = new AbortController();
    controller.abort();
    const req = new Request("http://local/x", { method: "POST", body: JSON.stringify(VALID), signal: controller.signal });
    const res = await POST(req, params());
    expect(res.status).toBe(200);
    expect(log).toContain("captura/imagen");
    for (const call of fetchMock.mock.calls) expect(call[1].signal).not.toBe(controller.signal);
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
    const rows = [{ beneficiary_id: BENEFICIARY_ID, state: "sent", capture_state: "ok", capture_path: "p", error_code: null, destination_last4: "1234", amount: 10, currency: "USD", service: "clasica", created_at: "2026-12-04T12:00:00.000Z", updated_at: "2026-12-04T12:02:05.000Z" }];
    const { ctx, select, eq } = listCtx({ data: rows, error: null });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await GET(getRequest(), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ attempts: rows, mode: "enviar" });
    expect(eq).toHaveBeenCalledWith("operation_id", OPERATION_ID);
    const cols = String(select.mock.calls[0][0]);
    expect(cols).not.toMatch(/destination_card|phone|ref\b|enzona_card_uuid/);
    expect(cols).toContain("created_at");
    expect(cols).toContain("updated_at");
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("a read error -> 500", async () => {
    const { GET } = await import("./route");
    requireRole.mockResolvedValueOnce(listCtx({ data: null, error: { code: "XX000" } }).ctx);
    expect((await GET(getRequest(), params())).status).toBe(500);
  });
});

describe("POST transferir: validate-only mode (fail-safe)", () => {
  const validar = (value?: string) => {
    if (value === undefined) delete process.env.ENZONA_MODE;
    else process.env.ENZONA_MODE = value;
  };
  const urls = () => fetchMock.mock.calls.map((c) => String(c[0]));

  it.each([undefined, "", "validar", "ENVIAR", "other"])("ENZONA_MODE=%j only calls /transferir/validar and records failed/modo_validacion", async (mode) => {
    validar(mode);
    const { POST } = await import("./route");
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body).toMatchObject({ mode: "validar", validated: true });
    expect(JSON.stringify(body)).not.toContain(FULL_CARD);
    expect(urls()).toEqual(["http://127.0.0.1:9001/transferir/validar"]);
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toMatchObject({ tarjeta: FULL_CARD, monto: 25.5, celular: "5355555555", uuid_origen: CARD_UUID });
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({
      p_attempt_id: ATTEMPT_ID, p_state: "failed", p_error_code: "modo_validacion", p_detail: "valido",
    }));
    expect(ctx.supabase.rpc.mock.calls.some((c) => c[0] === "crm_enzona_registrar_captura")).toBe(false);
  });
  it("valid with avisos: validated true, avisos listed, detail names them", async () => {
    validar();
    const { POST } = await import("./route");
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true, avisos: ["sourceMlc"] }));
    const body = await (await POST(request(VALID), params())).json();
    expect(body).toMatchObject({ mode: "validar", validated: true, avisos: ["sourceMlc"] });
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({ p_detail: "avisos: sourceMlc" }));
  });
  it("EnZona rejecting the validation: validated false with its error code, still failed/modo_validacion", async () => {
    validar();
    const { POST } = await import("./route");
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockResolvedValue(jsonRes(422, { ok: false, error: "saldo_insuficiente" }));
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ mode: "validar", validated: false, errorCode: "saldo_insuficiente" });
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({
      p_state: "failed", p_error_code: "modo_validacion", p_detail: "saldo_insuficiente",
    }));
    expect(urls()).toEqual(["http://127.0.0.1:9001/transferir/validar"]);
  });
  it("a timeout is a not-validated result, never an uncertain send", async () => {
    validar();
    const { POST } = await import("./route");
    const ctx = makeCtx({ rpc: happyRpc(attempt()) });
    requireRole.mockResolvedValueOnce(ctx);
    fetchMock.mockRejectedValue(Object.assign(new Error("t"), { name: "TimeoutError" }));
    const body = await (await POST(request(VALID), params())).json();
    expect(body).toMatchObject({ mode: "validar", validated: false, errorCode: "timeout" });
    expect(ctx.supabase.rpc).toHaveBeenCalledWith("crm_enzona_registrar_resultado", expect.objectContaining({ p_state: "failed", p_error_code: "modo_validacion" }));
  });
  it("the guards still run first: an RPC refusal never reaches EnZona", async () => {
    validar();
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: () => ({ data: null, error: { code: "22023", message: "tarjeta_no_coincide_servicio: x" } }) }));
    expect((await POST(request(VALID), params())).status).toBe(400);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("ya_enviado and bloqueado never call EnZona either", async () => {
    validar();
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt({ decision: "bloqueado", state: "pending" })) }));
    expect((await POST(request(VALID), params())).status).toBe(409);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("a failure recording the validation answers 500 and still never sent anything", async () => {
    validar();
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ rpc: happyRpc(attempt(), () => ({ data: null, error: { code: "XX000", message: "boom" } })) }));
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    expect((await POST(request(VALID), params())).status).toBe(500);
    expect(urls()).toEqual(["http://127.0.0.1:9001/transferir/validar"]);
  });
});

describe("GET transferir: mode", () => {
  it.each([["enviar", "enviar"], [undefined, "validar"], ["validar", "validar"], ["x", "validar"]])("ENZONA_MODE=%j -> mode %s", async (env, expected) => {
    if (env === undefined) delete process.env.ENZONA_MODE;
    else process.env.ENZONA_MODE = env;
    const { GET } = await import("./route");
    const rows = { data: [], error: null };
    const select = vi.fn();
    const rowsBuilder = { select, eq: vi.fn(), then: (r: (v: unknown) => unknown) => r(rows) };
    select.mockReturnValue(rowsBuilder);
    rowsBuilder.eq.mockReturnValue(rowsBuilder);
    const profileBuilder = { select: vi.fn(() => profileBuilder), eq: vi.fn(() => profileBuilder), maybeSingle: vi.fn(() => Promise.resolve(ENABLED)) };
    requireRole.mockResolvedValueOnce({ supabase: { from: vi.fn((t: string) => (t === "profiles" ? profileBuilder : rowsBuilder)) }, userId: "u", accountId: "a", role: "admin", account: { id: "a", name: "A" } });
    const res = await GET(new Request("http://local/x"), params());
    expect(await res.json()).toEqual({ attempts: [], mode: expected });
  });
});
