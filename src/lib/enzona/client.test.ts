import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { validarTransferencia, enviarTransferencia, traerImagenCaptura, tomarCaptura, verificarEnvio } from "./client";

const fetchMock = vi.fn();

beforeEach(() => {
  vi.stubGlobal("fetch", fetchMock);
  process.env.ENZONA_API_OSMANY_URL = "http://127.0.0.1:9001";
  process.env.ENZONA_API_OSMANY_KEY = "secret-key";
});
afterEach(() => {
  vi.unstubAllGlobals();
  fetchMock.mockReset();
  delete process.env.ENZONA_API_OSMANY_URL;
  delete process.env.ENZONA_API_OSMANY_KEY;
});

const jsonRes = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
const SEND = { account: "osmany", tarjeta: "9760123412341234", monto: 10.5, celular: "5355555555", uuidOrigen: "a".repeat(32), ref: "wcabc123" };

describe("enviarTransferencia", () => {
  it("posts the JSON payload with the API key and no cache", async () => {
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    const res = await enviarTransferencia(SEND);
    expect(res).toEqual({ kind: "http", status: 200, body: { ok: true } });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/transferir");
    expect(init.method).toBe("POST");
    expect(init.headers["X-API-Key"]).toBe("secret-key");
    expect(init.cache).toBe("no-store");
    expect(init.signal).toBeInstanceOf(AbortSignal);
    expect(JSON.parse(init.body)).toEqual({
      tarjeta: SEND.tarjeta, monto: 10.5, celular: SEND.celular, uuid_origen: SEND.uuidOrigen, ref: SEND.ref, descripcion: "",
    });
  });
  it("returns not_configured without calling fetch", async () => {
    delete process.env.ENZONA_API_OSMANY_KEY;
    expect(await enviarTransferencia(SEND)).toEqual({ kind: "not_configured" });
    expect(fetchMock).not.toHaveBeenCalled();
  });
  it("maps an abort/timeout to timeout and other failures to network", async () => {
    fetchMock.mockRejectedValueOnce(Object.assign(new Error("t"), { name: "TimeoutError" }));
    expect(await enviarTransferencia(SEND)).toEqual({ kind: "timeout" });
    fetchMock.mockRejectedValueOnce(Object.assign(new Error("a"), { name: "AbortError" }));
    expect(await enviarTransferencia(SEND)).toEqual({ kind: "timeout" });
    fetchMock.mockRejectedValueOnce(new Error("ECONNRESET"));
    expect(await enviarTransferencia(SEND)).toEqual({ kind: "network" });
  });
  it("keeps non-JSON bodies as null", async () => {
    fetchMock.mockResolvedValue(new Response("<html>", { status: 502 }));
    expect(await enviarTransferencia(SEND)).toEqual({ kind: "http", status: 502, body: null });
  });
});

describe("verificarEnvio", () => {
  it("gets /verificar-envio with the encoded ref", async () => {
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true, encontrada: true, coincidencias: 1 }));
    const res = await verificarEnvio({ account: "osmany", ref: "wc abc" });
    expect(res).toMatchObject({ kind: "http", status: 200 });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/verificar-envio?ref=wc%20abc");
    expect(init.method).toBe("GET");
    expect(init.headers["X-API-Key"]).toBe("secret-key");
  });
  it("returns not_configured and timeout like the send", async () => {
    fetchMock.mockRejectedValueOnce(Object.assign(new Error("t"), { name: "TimeoutError" }));
    expect(await verificarEnvio({ account: "osmany", ref: "r" })).toEqual({ kind: "timeout" });
    delete process.env.ENZONA_API_OSMANY_URL;
    expect(await verificarEnvio({ account: "osmany", ref: "r" })).toEqual({ kind: "not_configured" });
  });
});

describe("tomarCaptura", () => {
  it("posts /captura/test with the key and a long timeout", async () => {
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    const res = await tomarCaptura({ account: "osmany" });
    expect(res).toEqual({ kind: "http", status: 200, body: { ok: true } });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/captura/test");
    expect(init.method).toBe("POST");
    expect(init.headers["X-API-Key"]).toBe("secret-key");
    expect(init.signal).toBeInstanceOf(AbortSignal);
  });
  it("maps timeout, network and not_configured like the other calls", async () => {
    fetchMock.mockRejectedValueOnce(Object.assign(new Error("t"), { name: "TimeoutError" }));
    expect(await tomarCaptura({ account: "osmany" })).toEqual({ kind: "timeout" });
    fetchMock.mockRejectedValueOnce(new Error("ECONNRESET"));
    expect(await tomarCaptura({ account: "osmany" })).toEqual({ kind: "network" });
    delete process.env.ENZONA_API_OSMANY_KEY;
    expect(await tomarCaptura({ account: "osmany" })).toEqual({ kind: "not_configured" });
  });
});

describe("traerImagenCaptura", () => {
  it("returns the PNG bytes of a 200", async () => {
    fetchMock.mockResolvedValue(new Response(new Uint8Array([137, 80, 78, 71]), { status: 200, headers: { "content-type": "image/png" } }));
    const res = await traerImagenCaptura({ account: "osmany" });
    expect(res.kind).toBe("image");
    if (res.kind === "image") expect(Array.from(res.bytes)).toEqual([137, 80, 78, 71]);
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/captura/imagen");
    expect(init.method).toBe("GET");
    expect(init.headers["X-API-Key"]).toBe("secret-key");
  });
  it("reports a non-200 as http with the status (404 = no image)", async () => {
    fetchMock.mockResolvedValue(new Response("nope", { status: 404 }));
    expect(await traerImagenCaptura({ account: "osmany" })).toEqual({ kind: "http", status: 404, body: null });
  });
  it("rejects a body larger than the cap without keeping it", async () => {
    fetchMock.mockResolvedValue(new Response(new Uint8Array(8 * 1024 * 1024 + 1), { status: 200 }));
    expect(await traerImagenCaptura({ account: "osmany" })).toEqual({ kind: "http", status: 200, body: null, tooLarge: true });
  });
  it("maps timeout, network and not_configured", async () => {
    fetchMock.mockRejectedValueOnce(Object.assign(new Error("t"), { name: "AbortError" }));
    expect(await traerImagenCaptura({ account: "osmany" })).toEqual({ kind: "timeout" });
    fetchMock.mockRejectedValueOnce(new Error("x"));
    expect(await traerImagenCaptura({ account: "osmany" })).toEqual({ kind: "network" });
    delete process.env.ENZONA_API_OSMANY_URL;
    expect(await traerImagenCaptura({ account: "osmany" })).toEqual({ kind: "not_configured" });
  });
});

describe("validarTransferencia", () => {
  it("posts /transferir/validar (never /transferir) with the payload and the key", async () => {
    fetchMock.mockResolvedValue(jsonRes(200, { ok: true }));
    const res = await validarTransferencia({ account: "osmany", tarjeta: "9760123412341234", monto: 10.5, celular: "5355555555", uuidOrigen: "a".repeat(32) });
    expect(res).toEqual({ kind: "http", status: 200, body: { ok: true } });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe("http://127.0.0.1:9001/transferir/validar");
    expect(init.method).toBe("POST");
    expect(init.headers["X-API-Key"]).toBe("secret-key");
    expect(JSON.parse(init.body)).toMatchObject({ tarjeta: "9760123412341234", monto: 10.5, celular: "5355555555", uuid_origen: "a".repeat(32) });
  });
  it("maps timeout, network and not_configured", async () => {
    fetchMock.mockRejectedValueOnce(Object.assign(new Error("t"), { name: "TimeoutError" }));
    expect(await validarTransferencia({ account: "osmany", tarjeta: "x", monto: 1, celular: "", uuidOrigen: "u" })).toEqual({ kind: "timeout" });
    delete process.env.ENZONA_API_OSMANY_URL;
    expect(await validarTransferencia({ account: "osmany", tarjeta: "x", monto: 1, celular: "", uuidOrigen: "u" })).toEqual({ kind: "not_configured" });
  });
});
