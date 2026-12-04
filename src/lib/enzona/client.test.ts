import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { enviarTransferencia, verificarEnvio } from "./client";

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
