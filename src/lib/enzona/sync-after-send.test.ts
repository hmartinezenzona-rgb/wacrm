import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { supabaseAdmin, fetchSaldos } = vi.hoisted(() => ({ supabaseAdmin: vi.fn(), fetchSaldos: vi.fn() }));
vi.mock("@/lib/ai/admin-client", () => ({ supabaseAdmin }));
vi.mock("./client", async (importOriginal) => ({ ...(await importOriginal<typeof import("./client")>()), fetchSaldos }));

import { syncCardAfterSend } from "./sync-after-send";

const CARD = {
  kind: "cup" as const,
  cardId: "c1",
  accountId: "a1",
  enzonaAccount: "osmany",
  enzonaCardUuid: "a".repeat(32),
};

beforeEach(() => {
  supabaseAdmin.mockReturnValue({ rpc: vi.fn(() => Promise.resolve({ data: { action: "lowered" }, error: null })) });
  fetchSaldos.mockResolvedValue({
    kind: "ok",
    saldos: [{ uuid: "a".repeat(32), currency: "CUP", balance: 90, balanceAvailable: 90, error: null }],
  });
});
afterEach(() => {
  vi.clearAllMocks();
});

describe("syncCardAfterSend", () => {
  it("reads the card's real balance and calls the system RPC with source send", async () => {
    const rpc = vi.fn(() => Promise.resolve({ data: { action: "lowered" }, error: null }));
    supabaseAdmin.mockReturnValue({ rpc });
    await syncCardAfterSend(CARD);
    expect(fetchSaldos).toHaveBeenCalledWith("osmany");
    expect(rpc).toHaveBeenCalledWith("crm_enzona_aplicar_saldo", {
      p_kind: "cup",
      p_card_id: "c1",
      p_balance: 90,
      p_source: "send",
    });
  });

  it("swallows its own failures (the transfer answer must not depend on it)", async () => {
    const error = vi.spyOn(console, "error").mockImplementation(() => {});
    supabaseAdmin.mockImplementation(() => {
      throw Object.assign(new Error("no env"), { code: "missing_env" });
    });
    await expect(syncCardAfterSend(CARD)).resolves.toBeUndefined();
    expect(error).toHaveBeenCalledWith("[enzona sync] post-send failed:", "missing_env");
    error.mockRestore();
  });

  it("does not call the RPC when EnZona could not report the balance", async () => {
    const rpc = vi.fn();
    supabaseAdmin.mockReturnValue({ rpc });
    fetchSaldos.mockResolvedValue({ kind: "timeout" });
    await syncCardAfterSend(CARD);
    expect(rpc).not.toHaveBeenCalled();
  });
});
