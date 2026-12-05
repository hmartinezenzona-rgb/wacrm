import { describe, expect, it, vi } from "vitest";
import { requestBalanceSync, SYNC_URL } from "./sync-client";

const SUMMARY = { checked: 3, equal: 1, lowered: 1, raised: 0, skipped: 1, errors: 0, outcomes: [] };

function response(body: unknown, init: { ok?: boolean; status?: number } = {}) {
  return {
    ok: init.ok ?? true,
    status: init.status ?? 200,
    json: async () => body,
  } as unknown as Response;
}

describe("requestBalanceSync", () => {
  it("POSTs the sync route and returns the parsed summary", async () => {
    const fetchMock = vi.fn(async () => response({ ok: true, summary: SUMMARY }));

    const result = await requestBalanceSync(fetchMock as unknown as typeof fetch);

    expect(fetchMock).toHaveBeenCalledWith(SYNC_URL, { method: "POST" });
    expect(result).toEqual({ ok: true, summary: { checked: 3, equal: 1, lowered: 1, raised: 0, skipped: 1, errors: 0 } });
  });

  it("a network failure is a typed failure, never a throw", async () => {
    const fetchMock = vi.fn(async () => {
      throw new TypeError("fetch failed");
    });

    await expect(requestBalanceSync(fetchMock as unknown as typeof fetch)).resolves.toEqual({ ok: false, kind: "network" });
  });

  it("a non-ok HTTP response is a typed failure with the status", async () => {
    const fetchMock = vi.fn(async () => response({ error: "Internal server error" }, { ok: false, status: 500 }));

    await expect(requestBalanceSync(fetchMock as unknown as typeof fetch)).resolves.toEqual({ ok: false, kind: "http", status: 500 });
  });

  it("a body that is not JSON is malformed", async () => {
    const fetchMock = vi.fn(async () => ({
      ok: true,
      status: 200,
      json: async () => {
        throw new SyntaxError("unexpected token");
      },
    } as unknown as Response));

    await expect(requestBalanceSync(fetchMock as unknown as typeof fetch)).resolves.toEqual({ ok: false, kind: "malformed" });
  });

  it("a body without ok:true or without the summary is malformed", async () => {
    const fetch = (body: unknown) => vi.fn(async () => response(body)) as unknown as typeof globalThis.fetch;
    await expect(requestBalanceSync(fetch({}))).resolves.toEqual({ ok: false, kind: "malformed" });
    await expect(requestBalanceSync(fetch({ ok: false, summary: SUMMARY }))).resolves.toEqual({ ok: false, kind: "malformed" });
    await expect(requestBalanceSync(fetch({ ok: true }))).resolves.toEqual({ ok: false, kind: "malformed" });
  });

  it("a summary with a missing or non-numeric count is malformed", async () => {
    const fetch = (summary: unknown) => vi.fn(async () => response({ ok: true, summary })) as unknown as typeof globalThis.fetch;
    await expect(requestBalanceSync(fetch({ ...SUMMARY, lowered: undefined }))).resolves.toEqual({ ok: false, kind: "malformed" });
    await expect(requestBalanceSync(fetch({ ...SUMMARY, errors: "many" }))).resolves.toEqual({ ok: false, kind: "malformed" });
  });
});
