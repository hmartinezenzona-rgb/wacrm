// Unit tests for the EnZona balance sync. fetchSaldo and apply are mocked: no network, no database.
import { describe, expect, it, vi } from "vitest";
import type { EnzonaCardSaldo, SaldosResult } from "./client";
import {
  loadLinkedCards,
  syncLinkedCardBalances,
  type EnzonaLinkedCard,
  type SyncSource,
} from "./sync-balances";

const card = (over: Partial<EnzonaLinkedCard> = {}): EnzonaLinkedCard => ({
  kind: "cup",
  cardId: "c1",
  accountId: "acct-1",
  enzonaAccount: "osmany",
  enzonaCardUuid: "a".repeat(32),
  ...over,
});

const saldo = (uuid: string, balance: number | null, over: Partial<EnzonaCardSaldo> = {}): EnzonaCardSaldo => ({
  uuid,
  currency: "CUP",
  balance,
  balanceAvailable: 0,
  error: null,
  ...over,
});

const ok = (saldos: EnzonaCardSaldo[]): SaldosResult => ({ kind: "ok", saldos });

function run(
  cards: EnzonaLinkedCard[],
  saldosByAccount: Record<string, SaldosResult>,
  apply: (kind: EnzonaLinkedCard["kind"], cardId: string, balance: number, source: SyncSource) => Promise<{ action?: string; error_code?: string | null }> = async () => ({ action: "equal" }),
  source: SyncSource = "cron",
) {
  const fetchSaldo = vi.fn(async (account: string) => saldosByAccount[account] ?? ok([]));
  return syncLinkedCardBalances({ cards, fetchSaldo, apply, source });
}

describe("loadLinkedCards", () => {
  function fakeDb(tables: Record<string, { data: unknown; error: unknown }>) {
    const chains: { table: string; columns: string; eq: unknown[][]; not: unknown[][] }[] = [];
    const from = vi.fn((table: string) => {
      const chain = { table, columns: "", eq: [] as unknown[][], not: [] as unknown[][] };
      chains.push(chain);
      const builder = {
        select: vi.fn((columns: string) => { chain.columns = columns; return builder; }),
        eq: vi.fn((...args: unknown[]) => { chain.eq.push(args); return builder; }),
        not: vi.fn((...args: unknown[]) => { chain.not.push(args); return { then: (resolve: (v: unknown) => unknown) => resolve(tables[table]) }; }),
      };
      return builder;
    });
    return { db: { from } as never, from, chains };
  }

  it("maps active linked cup and usd cards, reading only the needed columns", async () => {
    const { db, from, chains } = fakeDb({
      cup_cards: { data: [{ id: "c1", account_id: "a1", enzona_account: "osmany", enzona_card_uuid: "a".repeat(32) }], error: null },
      usd_cards: { data: [{ id: "u1", account_id: "a1", enzona_account: "osmany", enzona_card_uuid: "b".repeat(32) }], error: null },
    });
    const loaded = await loadLinkedCards(db);
    expect(loaded).toEqual([
      { kind: "cup", cardId: "c1", accountId: "a1", enzonaAccount: "osmany", enzonaCardUuid: "a".repeat(32) },
      { kind: "usd", cardId: "u1", accountId: "a1", enzonaAccount: "osmany", enzonaCardUuid: "b".repeat(32) },
    ]);
    expect(from.mock.calls.map((c) => c[0])).toEqual(["cup_cards", "usd_cards"]);
    for (const chain of chains) {
      expect(chain.columns).toBe("id, account_id, enzona_account, enzona_card_uuid");
      expect(chain.eq).toEqual([["active", true]]);
      expect(chain.not).toEqual([["enzona_card_uuid", "is", null]]);
    }
  });

  it("throws when either card read fails", async () => {
    const cupError = fakeDb({ cup_cards: { data: null, error: { code: "XX000" } }, usd_cards: { data: [], error: null } });
    await expect(loadLinkedCards(cupError.db)).rejects.toThrow();
    const usdError = fakeDb({ cup_cards: { data: [], error: null }, usd_cards: { data: null, error: { code: "XX001" } } });
    await expect(loadLinkedCards(usdError.db)).rejects.toThrow();
  });
});

describe("syncLinkedCardBalances: account grouping", () => {
  it("calls fetchSaldo once per EnZona account", async () => {
    const result = await run(
      [
        card({ cardId: "c1", enzonaAccount: "osmany" }),
        card({ cardId: "c2", enzonaAccount: "osmany" }),
        card({ cardId: "u1", kind: "usd", enzonaAccount: "eliaba", enzonaCardUuid: "b".repeat(32) }),
      ],
      {},
    );
    expect(result.checked).toBe(3);
  });

  it("starts every account fetch before awaiting any (parallel)", async () => {
    const pending: ((value: SaldosResult) => void)[] = [];
    const fetchSaldo = vi.fn((_account: string) => new Promise<SaldosResult>((resolve) => pending.push(resolve)));
    const promise = syncLinkedCardBalances({
      cards: [card({ cardId: "c1", enzonaAccount: "osmany" }), card({ cardId: "c2", kind: "usd", enzonaAccount: "eliaba", enzonaCardUuid: "b".repeat(32) })],
      fetchSaldo,
      apply: async () => ({ action: "equal" }),
      source: "cron",
    });
    expect(fetchSaldo).toHaveBeenCalledTimes(2);
    expect(fetchSaldo.mock.calls.map((c) => c[0]).sort()).toEqual(["eliaba", "osmany"]);
    for (const resolve of pending) resolve(ok([]));
    await promise;
  });
});

describe("syncLinkedCardBalances: matching and skips", () => {
  it("matches the EnZona uuid case-insensitively", async () => {
    const apply = vi.fn(async () => ({ action: "lowered" }));
    const result = await run([card({ enzonaCardUuid: "A".repeat(32) })], { osmany: ok([saldo("a".repeat(32), 10)]) }, apply);
    expect(apply).toHaveBeenCalledWith("cup", "c1", 10, "cron");
    expect(result.outcomes[0].result).toBe("lowered");
  });

  it("skips with sin_saldo when the uuid is not reported", async () => {
    const apply = vi.fn(async () => ({ action: "equal" }));
    const result = await run([card()], { osmany: ok([saldo("b".repeat(32), 10)]) }, apply);
    expect(result.outcomes[0]).toEqual({ kind: "cup", cardId: "c1", enzonaAccount: "osmany", result: "skipped", errorCode: "sin_saldo" });
    expect(apply).not.toHaveBeenCalled();
  });

  it("skips with saldo_no_disponible on a card error or a null balance, never zeroing", async () => {
    const apply = vi.fn(async () => ({ action: "lowered" }));
    const withError = await run([card()], { osmany: ok([saldo("a".repeat(32), 5, { error: "tarjeta_bloqueada" })]) }, apply);
    expect(withError.outcomes[0]).toMatchObject({ result: "skipped", errorCode: "saldo_no_disponible" });
    const withNull = await run([card()], { osmany: ok([saldo("a".repeat(32), null)]) }, apply);
    expect(withNull.outcomes[0]).toMatchObject({ result: "skipped", errorCode: "saldo_no_disponible" });
    expect(apply).not.toHaveBeenCalled();
  });

  it("skips with moneda_no_coincide when the currency is null or does not match the card kind", async () => {
    const apply = vi.fn(async () => ({ action: "equal" }));
    const nullCurrency = await run([card()], { osmany: ok([saldo("a".repeat(32), 10, { currency: null })]) }, apply);
    expect(nullCurrency.outcomes[0]).toMatchObject({ result: "skipped", errorCode: "moneda_no_coincide" });
    const wrongCurrency = await run([card({ kind: "usd" })], { osmany: ok([saldo("a".repeat(32), 10, { currency: "CUP" })]) }, apply);
    expect(wrongCurrency.outcomes[0]).toMatchObject({ result: "skipped", errorCode: "moneda_no_coincide" });
    expect(apply).not.toHaveBeenCalled();
  });

  it("uses the real balance, never balanceAvailable", async () => {
    const apply = vi.fn(async () => ({ action: "equal" }));
    await run([card()], { osmany: ok([saldo("a".repeat(32), 12.5, { balanceAvailable: 999 })]) }, apply);
    expect(apply).toHaveBeenCalledWith("cup", "c1", 12.5, "cron");
  });

  it("skips every card of an account whose fetch failed, and still checks the others", async () => {
    const apply = vi.fn(async () => ({ action: "equal" }));
    const result = await run(
      [
        card({ cardId: "c1", enzonaAccount: "osmany" }),
        card({ cardId: "c2", enzonaAccount: "osmany" }),
        card({ cardId: "u1", kind: "usd", enzonaAccount: "eliaba", enzonaCardUuid: "b".repeat(32) }),
      ],
      {
        osmany: { kind: "http", status: 502 },
        eliaba: ok([saldo("b".repeat(32), 7, { currency: "USD" })]),
      },
      apply,
    );
    expect(result.outcomes.slice(0, 2).map((o) => o.errorCode)).toEqual(["http_502", "http_502"]);
    expect(result.outcomes[2].result).toBe("equal");
    expect(apply).toHaveBeenCalledTimes(1);
  });

  it.each([
    [{ kind: "timeout" } as SaldosResult, "timeout"],
    [{ kind: "network" } as SaldosResult, "network"],
    [{ kind: "not_configured" } as SaldosResult, "not_configured"],
  ])("maps a %j account failure to the %s error code", async (failure, code) => {
    const result = await run([card()], { osmany: failure });
    expect(result.outcomes[0]).toMatchObject({ result: "skipped", errorCode: code });
  });

  it("treats a throwing fetchSaldo as a failed account and keeps the other accounts", async () => {
    const fetchSaldo = vi.fn(async (account: string) => {
      if (account === "osmany") throw new Error("boom");
      return ok([saldo("b".repeat(32), 7, { currency: "USD" })]);
    });
    const result = await syncLinkedCardBalances({
      cards: [card({ cardId: "c1", enzonaAccount: "osmany" }), card({ cardId: "u1", kind: "usd", enzonaAccount: "eliaba", enzonaCardUuid: "b".repeat(32) })],
      fetchSaldo,
      apply: async () => ({ action: "equal" }),
      source: "cron",
    });
    expect(result.outcomes[0]).toMatchObject({ result: "skipped", errorCode: "network" });
    expect(result.outcomes[1].result).toBe("equal");
  });
});

describe("syncLinkedCardBalances: apply mapping", () => {
  it.each([
    ["equal", "equal"],
    ["lowered", "lowered"],
    ["lot_created", "raised"],
  ])("maps the RPC action %s to %s", async (action, expected) => {
    const result = await run([card()], { osmany: ok([saldo("a".repeat(32), 10)]) }, async () => ({ action }));
    expect(result.outcomes[0].result).toBe(expected);
    expect(result.outcomes[0].errorCode).toBeUndefined();
  });

  it("maps the RPC error action to an error with its code", async () => {
    const result = await run([card()], { osmany: ok([saldo("a".repeat(32), 10)]) }, async () => ({ action: "error", error_code: "sin_tasa_previa" }));
    expect(result.outcomes[0]).toMatchObject({ result: "error", errorCode: "sin_tasa_previa" });
  });

  it("maps an unknown or missing action to respuesta_invalida", async () => {
    const unknown = await run([card()], { osmany: ok([saldo("a".repeat(32), 10)]) }, async () => ({ action: "sorpresa" }));
    expect(unknown.outcomes[0]).toMatchObject({ result: "error", errorCode: "respuesta_invalida" });
    const missing = await run([card()], { osmany: ok([saldo("a".repeat(32), 10)]) }, async () => ({}));
    expect(missing.outcomes[0]).toMatchObject({ result: "error", errorCode: "respuesta_invalida" });
  });

  it("passes the kind, card id, balance and source through to apply", async () => {
    const apply = vi.fn(async () => ({ action: "equal" }));
    await run([card({ kind: "usd", cardId: "u1", enzonaAccount: "eliaba", enzonaCardUuid: "b".repeat(32) })], { eliaba: ok([saldo("b".repeat(32), 3.25, { currency: "USD" })]) }, apply, "send");
    expect(apply).toHaveBeenCalledWith("usd", "u1", 3.25, "send");
  });

  it("isolates an apply exception as rpc_error and continues with the other cards", async () => {
    const apply = vi.fn(async (_kind: string, cardId: string) => {
      if (cardId === "c1") throw new Error("rpc down");
      return { action: "lowered" };
    });
    const result = await run(
      [card({ cardId: "c1" }), card({ cardId: "c2" })],
      { osmany: ok([saldo("a".repeat(32), 10)]) },
      apply as never,
    );
    expect(result.outcomes[0]).toMatchObject({ cardId: "c1", result: "error", errorCode: "rpc_error" });
    expect(result.outcomes[1]).toMatchObject({ cardId: "c2", result: "lowered" });
  });

  it("never throws for per-card problems", async () => {
    await expect(
      syncLinkedCardBalances({
        cards: [card()],
        fetchSaldo: async () => ({ kind: "network" }),
        apply: async () => { throw new Error("boom"); },
        source: "cron",
      }),
    ).resolves.toBeDefined();
  });
});

describe("syncLinkedCardBalances: summary", () => {
  it("counts every outcome and keeps the input order", async () => {
    const cards = [
      card({ cardId: "c1", enzonaAccount: "osmany" }),
      card({ cardId: "c2", enzonaAccount: "osmany" }),
      card({ cardId: "c3", enzonaAccount: "osmany", enzonaCardUuid: "c".repeat(32) }),
      card({ kind: "usd", cardId: "u1", enzonaAccount: "eliaba", enzonaCardUuid: "d".repeat(32) }),
      card({ kind: "usd", cardId: "u2", enzonaAccount: "eliaba", enzonaCardUuid: "e".repeat(32) }),
    ];
    const apply = vi.fn(async (_kind: string, cardId: string) => {
      if (cardId === "c1") return { action: "equal" };
      if (cardId === "c2") return { action: "lowered" };
      if (cardId === "c3") return { action: "lot_created" };
      if (cardId === "u1") return { action: "error", error_code: "sin_tasa_previa" };
      throw new Error("boom");
    });
    const result = await run(
      cards,
      {
        osmany: ok([saldo("a".repeat(32), 1), saldo("b".repeat(32), 2), saldo("c".repeat(32), 3)]),
        eliaba: ok([saldo("d".repeat(32), 4, { currency: "USD" }), saldo("e".repeat(32), 5, { currency: "USD" })]),
      },
      apply as never,
    );
    expect(result.checked).toBe(5);
    expect(result).toMatchObject({ equal: 1, lowered: 1, raised: 1, skipped: 0, errors: 2 });
    expect(result.outcomes.map((o) => `${o.cardId}:${o.result}`)).toEqual([
      "c1:equal", "c2:lowered", "c3:raised", "u1:error", "u2:error",
    ]);
  });

  it("counts skips as skipped, not errors", async () => {
    const result = await run([card()], { osmany: ok([]) });
    expect(result).toMatchObject({ checked: 1, equal: 0, lowered: 0, raised: 0, skipped: 1, errors: 0 });
  });
});
