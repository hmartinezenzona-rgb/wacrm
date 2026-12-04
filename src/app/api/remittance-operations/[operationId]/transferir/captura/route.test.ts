// Route tests for POST /api/remittance-operations/{operationId}/transferir/captura.
// Supabase (db + storage) and fetch are mocked: no network, no money.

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
const ACCOUNT_ID = "44444444-4444-4444-4444-444444444444";
const ENABLED = { data: { beta_features: ["operations_panel"] }, error: null };
const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3]);

const row = (over: Record<string, unknown> = {}) => ({
  id: ATTEMPT_ID, state: "sent", created_at: "2026-12-04T10:00:00Z", enzona_account: "osmany", capture_state: "none", capture_path: null, ...over,
});

type Upload = (path: string, body: unknown, opts: unknown) => Promise<{ error: { message: string } | null }>;

function makeCtx(opts: {
  attempt?: { data: unknown; error: unknown } | (() => { data: unknown; error: unknown });
  profile?: unknown;
  rpc?: (n: string, a: Record<string, unknown>) => unknown;
  upload?: Upload;
  /** Other `sent` attempts of the same EnZona account (the staleness guard reads them). */
  others?: { id: string; updated_at: string }[];
}) {
  const rpc = vi.fn((n: string, a: Record<string, unknown>) =>
    Promise.resolve(opts.rpc ? opts.rpc(n, a) : { data: { attempt_id: ATTEMPT_ID, capture_state: a.p_state }, error: null }),
  );
  const from = vi.fn((table: string) => {
    const builder = {
      select: vi.fn(() => builder),
      eq: vi.fn(() => builder),
      neq: vi.fn(() => builder),
      then: (resolve: (v: unknown) => unknown) => resolve({ data: opts.others ?? [], error: null }),
      maybeSingle: vi.fn(() => {
        if (table === "profiles") return Promise.resolve(opts.profile ?? ENABLED);
        const a = opts.attempt ?? { data: null, error: null };
        return Promise.resolve(typeof a === "function" ? a() : a);
      }),
    };
    return builder;
  });
  const upload = vi.fn(opts.upload ?? (() => Promise.resolve({ error: null })));
  const storageFrom = vi.fn(() => ({ upload }));
  return {
    ctx: { supabase: { from, rpc, storage: { from: storageFrom } }, userId: "u", accountId: ACCOUNT_ID, role: "admin" as const, account: { id: ACCOUNT_ID, name: "A" } },
    rpc, upload, storageFrom,
  };
}

const fetchMock = vi.fn();
const jsonRes = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
const pngRes = () => new Response(PNG, { status: 200, headers: { "content-type": "image/png" } });
const request = (body?: unknown, raw?: string) =>
  new Request("http://local/x", { method: "POST", body: raw ?? (body === undefined ? undefined : JSON.stringify(body)) });
const params = (operationId = OPERATION_ID) => ({ params: Promise.resolve({ operationId }) });
const VALID = { beneficiaryId: BENEFICIARY_ID };
const EXPECTED_PATH = `account-${ACCOUNT_ID}/enzona/${ATTEMPT_ID}.png`;

/** Routes fetch by endpoint: captura/test then captura/imagen. */
function enzonaFetch(over: { test?: () => Response; image?: () => Response } = {}) {
  fetchMock.mockImplementation((url: string) => {
    if (String(url).endsWith("/captura/test")) return Promise.resolve(over.test ? over.test() : jsonRes(200, { ok: true }));
    if (String(url).endsWith("/captura/imagen")) return Promise.resolve(over.image ? over.image() : pngRes());
    throw new Error(`unexpected fetch ${url}`);
  });
}
const recorded = (rpc: ReturnType<typeof vi.fn>) => rpc.mock.calls.map((c) => [c[0], c[1].p_state, c[1].p_path]);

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

describe("POST transferir/captura: gating", () => {
  it("non-admin -> 403 with zero fetch", async () => {
    const { POST } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "needs admin", status: 403 });
    expect((await POST(request(VALID), params())).status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("flag off -> 404; bad uuid / body -> 400", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ profile: { data: { beta_features: [] }, error: null } }).ctx);
    expect((await POST(request(VALID), params())).status).toBe(404);
    requireRole.mockResolvedValue(makeCtx({}).ctx);
    expect((await POST(request(VALID), params("bad"))).status).toBe(400);
    expect((await POST(request(undefined, "{bad"), params())).status).toBe(400);
    expect((await POST(request({ beneficiaryId: "x" }), params())).status).toBe(400);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("no attempt -> 404, no fetch", async () => {
    const { POST } = await import("./route");
    requireRole.mockResolvedValueOnce(makeCtx({ attempt: { data: null, error: null } }).ctx);
    expect((await POST(request(VALID), params())).status).toBe(404);
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it.each(["pending", "uncertain", "failed"])("state %s -> 409 captura_no_aplica, zero fetch, nothing recorded", async (state) => {
    const { POST } = await import("./route");
    const { ctx, rpc } = makeCtx({ attempt: { data: row({ state }), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "captura_no_aplica" });
    expect(fetchMock).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
  });
  it("capture already ok -> 200 with the existing path, zero fetch", async () => {
    const { POST } = await import("./route");
    const { ctx, rpc } = makeCtx({ attempt: { data: row({ capture_state: "ok", capture_path: EXPECTED_PATH }), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ captureState: "ok", path: EXPECTED_PATH });
    expect(fetchMock).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
  });
});

describe("POST transferir/captura: capture", () => {
  it("stores the PNG at account-<id>/enzona/<attempt>.png and records pending then ok", async () => {
    const { POST } = await import("./route");
    enzonaFetch();
    const { ctx, rpc, upload, storageFrom } = makeCtx({ attempt: { data: row(), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ captureState: "ok", path: EXPECTED_PATH });
    expect(fetchMock.mock.calls.map((c) => c[0])).toEqual(["http://127.0.0.1:9001/captura/test", "http://127.0.0.1:9001/captura/imagen"]);
    expect(storageFrom).toHaveBeenCalledWith("chat-media");
    const [path, body, opts] = upload.mock.calls[0];
    expect(path).toBe(EXPECTED_PATH);
    expect(Array.from(body as Uint8Array)).toEqual(Array.from(PNG));
    expect(opts).toMatchObject({ contentType: "image/png" });
    expect(recorded(rpc)).toEqual([
      ["crm_enzona_registrar_captura", "pending", null],
      ["crm_enzona_registrar_captura", "ok", EXPECTED_PATH],
    ]);
    expect(rpc.mock.calls[0][1].p_attempt_id).toBe(ATTEMPT_ID);
  });
  it.each([
    ["capture/test http 500", { test: () => jsonRes(500, { ok: false }) }],
    ["capture/test says not ok", { test: () => jsonRes(200, { ok: false }) }],
    ["image 404 (no image)", { image: () => new Response("no", { status: 404 }) }],
    ["empty image", { image: () => new Response(new Uint8Array(0), { status: 200 }) }],
    ["not a PNG", { image: () => new Response(new Uint8Array([1, 2, 3, 4]), { status: 200 }) }],
    ["oversized image", { image: () => new Response(new Uint8Array(8 * 1024 * 1024 + 1), { status: 200 }) }],
  ])("%s -> failed, 502, nothing stored", async (_name, over) => {
    const { POST } = await import("./route");
    enzonaFetch(over);
    const { ctx, rpc, upload } = makeCtx({ attempt: { data: row(), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(502);
    expect(await res.json()).toEqual({ captureState: "failed" });
    expect(upload).not.toHaveBeenCalled();
    expect(recorded(rpc).map((r) => r[1])).toEqual(["pending", "failed"]);
  });
  it("capture/test network failure -> failed and the image is never requested", async () => {
    const { POST } = await import("./route");
    fetchMock.mockRejectedValue(new Error("ECONNRESET"));
    const { ctx, rpc } = makeCtx({ attempt: { data: row(), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    expect((await POST(request(VALID), params())).status).toBe(502);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(recorded(rpc).map((r) => r[1])).toEqual(["pending", "failed"]);
  });
  it("account not configured -> failed without fetch", async () => {
    const { POST } = await import("./route");
    delete process.env.ENZONA_API_OSMANY_KEY;
    const { ctx, rpc } = makeCtx({ attempt: { data: row(), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    expect((await POST(request(VALID), params())).status).toBe(502);
    expect(fetchMock).not.toHaveBeenCalled();
    expect(recorded(rpc).map((r) => r[1])).toEqual(["pending", "failed"]);
  });
  it("storage error -> failed, never records ok", async () => {
    const { POST } = await import("./route");
    enzonaFetch();
    const { ctx, rpc } = makeCtx({
      attempt: { data: row(), error: null },
      upload: () => Promise.resolve({ error: { message: "new row violates row-level security policy" } }),
    });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(502);
    expect(await res.json()).toEqual({ captureState: "failed" });
    expect(recorded(rpc).map((r) => r[1])).toEqual(["pending", "failed"]);
  });
  it("the pending RPC refusing (e.g. attempt no longer sent) -> 400 and no fetch", async () => {
    const { POST } = await import("./route");
    const { ctx } = makeCtx({
      attempt: { data: row(), error: null },
      rpc: () => ({ data: null, error: { code: "22023", message: "intento_no_enviado: a capture only applies to a sent attempt" } }),
    });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ code: "intento_no_enviado" });
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("serializes captures per EnZona account (second starts after the first ends)", async () => {
    const { POST } = await import("./route");
    const log: string[] = [];
    let n = 0;
    fetchMock.mockImplementation(async (url: string) => {
      if (String(url).endsWith("/captura/test")) {
        const id = ++n;
        log.push(`test-start ${id}`);
        await new Promise((r) => setTimeout(r, 10));
        log.push(`test-end ${id}`);
        return jsonRes(200, { ok: true });
      }
      log.push("image");
      return pngRes();
    });
    // distinct attempts on the SAME account; the in-lock re-read keeps both "none"
    requireRole.mockResolvedValueOnce(makeCtx({ attempt: { data: row({ id: "a1" }), error: null } }).ctx);
    requireRole.mockResolvedValueOnce(makeCtx({ attempt: { data: row({ id: "a2" }), error: null } }).ctx);
    const [r1, r2] = await Promise.all([POST(request(VALID), params()), POST(request(VALID), params())]);
    expect([r1.status, r2.status]).toEqual([200, 200]);
    expect(log).toEqual(["test-start 1", "test-end 1", "image", "test-start 2", "test-end 2", "image"]);
  });
  it("a second call for the same attempt re-reads inside the lock and does not capture twice", async () => {
    const { POST } = await import("./route");
    enzonaFetch();
    let state: Record<string, unknown> = row();
    const make = () =>
      makeCtx({
        attempt: () => ({ data: state, error: null }),
        rpc: (_n, a) => {
          if (a.p_state === "ok") state = row({ capture_state: "ok", capture_path: EXPECTED_PATH });
          return { data: {}, error: null };
        },
      });
    const c1 = make();
    const c2 = make();
    requireRole.mockResolvedValueOnce(c1.ctx).mockResolvedValueOnce(c2.ctx);
    const [r1, r2] = await Promise.all([POST(request(VALID), params()), POST(request(VALID), params())]);
    expect([r1.status, r2.status]).toEqual([200, 200]);
    expect(fetchMock).toHaveBeenCalledTimes(2); // one test + one image, not four
    expect(c2.upload).not.toHaveBeenCalled();
  });
});

describe("POST transferir/captura: staleness guard (manual retry only)", () => {
  it("refuses with 409 captura_desactualizada, no EnZona call, nothing recorded, when another attempt of the account was sent later", async () => {
    const { POST } = await import("./route");
    const { ctx, rpc, upload } = makeCtx({
      attempt: { data: row(), error: null },
      others: [{ id: "other", updated_at: "2026-12-04T10:05:00Z" }],
    });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "captura_desactualizada" });
    expect(fetchMock).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
    expect(upload).not.toHaveBeenCalled();
  });
  it("still captures when the other sent attempts of the account are older", async () => {
    const { POST } = await import("./route");
    enzonaFetch();
    const { ctx } = makeCtx({
      attempt: { data: row(), error: null },
      others: [{ id: "older", updated_at: "2026-12-04T09:00:00Z" }],
    });
    requireRole.mockResolvedValueOnce(ctx);
    expect((await POST(request(VALID), params())).status).toBe(200);
  });
  it("takes the same per-account lock as a send (waits for work already holding it)", async () => {
    const { POST } = await import("./route");
    const { withAccountLock } = await import("@/lib/enzona/lock");
    enzonaFetch();
    const order: string[] = [];
    const { ctx } = makeCtx({ attempt: { data: row(), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    const send = withAccountLock("osmany", async () => {
      order.push("send-start");
      await new Promise((r) => setTimeout(r, 15));
      order.push("send-end");
    });
    const capture = POST(request(VALID), params()).then(() => order.push("capture-done"));
    await Promise.all([send, capture]);
    expect(fetchMock.mock.calls.length).toBe(2);
    expect(order).toEqual(["send-start", "send-end", "capture-done"]);
  });
});

describe("POST transferir/captura: validate-only mode", () => {
  it.each([undefined, "", "validar", "ENVIAR"])("ENZONA_MODE=%j -> 409 modo_validacion, no EnZona call, nothing recorded", async (mode) => {
    if (mode === undefined) delete process.env.ENZONA_MODE;
    else process.env.ENZONA_MODE = mode;
    const { POST } = await import("./route");
    const { ctx, rpc, upload } = makeCtx({ attempt: { data: row(), error: null } });
    requireRole.mockResolvedValueOnce(ctx);
    const res = await POST(request(VALID), params());
    expect(res.status).toBe(409);
    expect(await res.json()).toMatchObject({ error: "modo_validacion" });
    expect(fetchMock).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
    expect(upload).not.toHaveBeenCalled();
  });
});
