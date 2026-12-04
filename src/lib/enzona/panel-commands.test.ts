import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { captureOperation, fetchCaptureFile, listAttempts, transferBeneficiary, verifyBeneficiary } from "./panel-commands";

const fetchMock = vi.fn();
beforeEach(() => vi.stubGlobal("fetch", fetchMock));
afterEach(() => {
  vi.unstubAllGlobals();
  fetchMock.mockReset();
});
const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });

describe("panel-commands", () => {
  it("listAttempts GETs the operation's attempts and returns them", async () => {
    fetchMock.mockResolvedValue(json(200, { attempts: [{ beneficiary_id: "b", state: "sent" }], mode: "enviar" }));
    expect(await listAttempts("op-1")).toEqual({ attempts: [{ beneficiary_id: "b", state: "sent" }], mode: "enviar" });
    expect(fetchMock.mock.calls[0][0]).toBe("/api/remittance-operations/op-1/transferir");
  });
  it("listAttempts treats a missing or unknown mode as validate-only", async () => {
    fetchMock.mockResolvedValueOnce(json(200, { attempts: [] }));
    expect(await listAttempts("op-1")).toEqual({ attempts: [], mode: "validar" });
    fetchMock.mockResolvedValueOnce(json(200, { attempts: [], mode: "ENVIAR" }));
    expect(await listAttempts("op-1")).toEqual({ attempts: [], mode: "validar" });
  });
  it("listAttempts returns null on a non-OK or a network error", async () => {
    fetchMock.mockResolvedValueOnce(json(403, { error: "x" }));
    expect(await listAttempts("op-1")).toBeNull();
    fetchMock.mockRejectedValueOnce(new Error("offline"));
    expect(await listAttempts("op-1")).toBeNull();
  });
  it.each([
    ["transfer", transferBeneficiary, "/transferir"],
    ["verify", verifyBeneficiary, "/transferir/verificar"],
    ["capture", captureOperation, "/transferir/captura"],
  ])("%s POSTs the beneficiary id and reports status + body", async (_n, fn, suffix) => {
    fetchMock.mockResolvedValue(json(409, { state: "uncertain", error: "x" }));
    const res = await fn("op-1", "ben-1");
    expect(res).toEqual({ status: 409, body: { state: "uncertain", error: "x" } });
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe(`/api/remittance-operations/op-1${suffix}`);
    expect(init.method).toBe("POST");
    expect(JSON.parse(init.body)).toEqual({ beneficiaryId: "ben-1" });
  });
  it("POST helpers report status 0 on a network error (never throw)", async () => {
    fetchMock.mockRejectedValue(new Error("offline"));
    expect(await transferBeneficiary("op-1", "b")).toEqual({ status: 0, body: null });
  });
  it("fetchCaptureFile reads the stored PNG through the chat-media proxy as a File", async () => {
    fetchMock.mockResolvedValue(new Response(new Uint8Array([137, 80, 78, 71]), { status: 200, headers: { "content-type": "image/png" } }));
    const file = await fetchCaptureFile("account-a1/enzona/x y.png");
    expect(fetchMock.mock.calls[0][0]).toBe("/api/chat-media/account-a1/enzona/x%20y.png");
    expect(file?.type).toBe("image/png");
    expect(file?.name).toBe("enzona-capture.png");
  });
  it("fetchCaptureFile returns null when the image cannot be read", async () => {
    fetchMock.mockResolvedValueOnce(new Response("no", { status: 404 }));
    expect(await fetchCaptureFile("account-a1/enzona/x.png")).toBeNull();
    fetchMock.mockRejectedValueOnce(new Error("offline"));
    expect(await fetchCaptureFile("account-a1/enzona/x.png")).toBeNull();
  });
});
