// Server-only EnZona balance sync: read the cards linked to EnZona, ask each account for its real
// card balances, and align the CRM through the system-only RPC. Never moves money; never throws for
// a per-card problem (a failure is a skip or an error in the summary).
import type { SupabaseClient } from "@supabase/supabase-js";
import { fetchSaldos, type EnzonaCardSaldo, type SaldosResult } from "./client";

export type LinkedCardKind = "cup" | "usd";

/** One inventory card linked to an EnZona account and card uuid. */
export interface EnzonaLinkedCard {
  kind: LinkedCardKind;
  cardId: string;
  accountId: string;
  enzonaAccount: string;
  enzonaCardUuid: string;
}

/** Where the observation came from: the scheduler, an admin button, or right after a send. */
export type SyncSource = "cron" | "manual" | "send";

export type SyncOutcomeResult = "equal" | "lowered" | "raised" | "skipped" | "error";

export type SyncOutcome = {
  kind: LinkedCardKind;
  cardId: string;
  enzonaAccount: string;
  result: SyncOutcomeResult;
  errorCode?: string;
};

export interface SyncSummary {
  checked: number;
  equal: number;
  lowered: number;
  raised: number;
  skipped: number;
  errors: number;
  outcomes: SyncOutcome[];
}

/** What the apply RPC answers: `action` decides the outcome, `error_code` explains an `error`. */
export type ApplyResult = { action?: string; error_code?: string | null };

const CARD_COLUMNS = "id, account_id, enzona_account, enzona_card_uuid";

const EXPECTED_CURRENCY: Record<LinkedCardKind, string> = { cup: "CUP", usd: "USD" };

type CardRow = {
  id?: unknown;
  account_id?: unknown;
  enzona_account?: unknown;
  enzona_card_uuid?: unknown;
};

function toLinkedCard(row: CardRow, kind: LinkedCardKind): EnzonaLinkedCard | null {
  if (
    typeof row.id !== "string" ||
    typeof row.account_id !== "string" ||
    typeof row.enzona_account !== "string" ||
    typeof row.enzona_card_uuid !== "string" ||
    !row.enzona_card_uuid
  ) {
    return null;
  }
  return {
    kind,
    cardId: row.id,
    accountId: row.account_id,
    enzonaAccount: row.enzona_account,
    enzonaCardUuid: row.enzona_card_uuid,
  };
}

/** Reads every active inventory card that has been linked to EnZona. A read error throws: the caller decides. */
export async function loadLinkedCards(db: SupabaseClient): Promise<EnzonaLinkedCard[]> {
  const [cupRead, usdRead] = await Promise.all([
    db.from("cup_cards").select(CARD_COLUMNS).eq("active", true).not("enzona_card_uuid", "is", null),
    db.from("usd_cards").select(CARD_COLUMNS).eq("active", true).not("enzona_card_uuid", "is", null),
  ]);
  if (cupRead.error) throw new Error(`cup_cards read failed: ${cupRead.error.code ?? "unknown"}`);
  if (usdRead.error) throw new Error(`usd_cards read failed: ${usdRead.error.code ?? "unknown"}`);

  const cards: EnzonaLinkedCard[] = [];
  for (const row of (cupRead.data ?? []) as CardRow[]) {
    const mapped = toLinkedCard(row, "cup");
    if (mapped) cards.push(mapped);
  }
  for (const row of (usdRead.data ?? []) as CardRow[]) {
    const mapped = toLinkedCard(row, "usd");
    if (mapped) cards.push(mapped);
  }
  return cards;
}

function accountFailureCode(result: Exclude<SaldosResult, { kind: "ok" }>): string {
  return result.kind === "http" ? `http_${result.status}` : result.kind;
}

function skipped(card: EnzonaLinkedCard, errorCode: string): SyncOutcome {
  return { kind: card.kind, cardId: card.cardId, enzonaAccount: card.enzonaAccount, result: "skipped", errorCode };
}

/** Matches one card against its account's saldos and decides the outcome (including the apply call). */
async function syncOne(
  card: EnzonaLinkedCard,
  saldos: EnzonaCardSaldo[],
  apply: (kind: LinkedCardKind, cardId: string, balance: number, source: SyncSource) => Promise<ApplyResult>,
  source: SyncSource,
): Promise<SyncOutcome> {
  const uuid = card.enzonaCardUuid.toLowerCase();
  const saldo = saldos.find((s) => s.uuid.toLowerCase() === uuid);
  if (!saldo) return skipped(card, "sin_saldo");
  // A card-level EnZona error or an unreadable balance is a skip, never a zero: EnZona did not tell us the real amount.
  if (saldo.error || saldo.balance === null) return skipped(card, "saldo_no_disponible");
  // The card must be reported in the currency the CRM keeps for that kind, or the number means something else.
  if (!saldo.currency || saldo.currency !== EXPECTED_CURRENCY[card.kind]) return skipped(card, "moneda_no_coincide");

  // Use the real balance, NOT balanceAvailable: available is net of the account's holds and is not the
  // money the card holds, so syncing it would lower the CRM by an amount EnZona still owns.
  const balance = saldo.balance;

  try {
    const applied = await apply(card.kind, card.cardId, balance, source);
    switch (applied.action) {
      case "equal":
        return { kind: card.kind, cardId: card.cardId, enzonaAccount: card.enzonaAccount, result: "equal" };
      case "lowered":
        return { kind: card.kind, cardId: card.cardId, enzonaAccount: card.enzonaAccount, result: "lowered" };
      case "lot_created":
        return { kind: card.kind, cardId: card.cardId, enzonaAccount: card.enzonaAccount, result: "raised" };
      case "error":
        return {
          kind: card.kind,
          cardId: card.cardId,
          enzonaAccount: card.enzonaAccount,
          result: "error",
          ...(applied.error_code ? { errorCode: applied.error_code } : {}),
        };
      default:
        return {
          kind: card.kind,
          cardId: card.cardId,
          enzonaAccount: card.enzonaAccount,
          result: "error",
          errorCode: "respuesta_invalida",
        };
    }
  } catch {
    // A single RPC exception never aborts the sync: record it and move on to the next card.
    return {
      kind: card.kind,
      cardId: card.cardId,
      enzonaAccount: card.enzonaAccount,
      result: "error",
      errorCode: "rpc_error",
    };
  }
}

/**
 * Aligns every linked card with its EnZona balance. One `GET /saldo` per EnZona account, all accounts in
 * parallel; a failing account never aborts the others. Outcomes keep the input order (stable).
 */
export async function syncLinkedCardBalances(opts: {
  cards: EnzonaLinkedCard[];
  fetchSaldo?: typeof fetchSaldos;
  apply: (kind: LinkedCardKind, cardId: string, balance: number, source: SyncSource) => Promise<ApplyResult>;
  source: SyncSource;
}): Promise<SyncSummary> {
  const fetchSaldo = opts.fetchSaldo ?? fetchSaldos;

  const accounts = new Map<string, EnzonaLinkedCard[]>();
  for (const card of opts.cards) {
    const list = accounts.get(card.enzonaAccount);
    if (list) list.push(card);
    else accounts.set(card.enzonaAccount, [card]);
  }

  // Start every account fetch at once: an account outage must not delay or abort the other accounts.
  const results = await Promise.all(
    [...accounts.keys()].map(async (account) => {
      try {
        return [account, await fetchSaldo(account)] as const;
      } catch {
        // The client maps its own transport failures; a throw here is still an unavailable account.
        return [account, { kind: "network" } as SaldosResult] as const;
      }
    }),
  );
  const byAccount = new Map(results);

  const outcomes: SyncOutcome[] = [];
  for (const card of opts.cards) {
    const fetched = byAccount.get(card.enzonaAccount);
    if (!fetched) {
      // Defensive: every card was grouped, so this should not happen; never zero a balance on a gap.
      outcomes.push(skipped(card, "sin_saldo"));
    } else if (fetched.kind !== "ok") {
      outcomes.push(skipped(card, accountFailureCode(fetched)));
    } else {
      outcomes.push(await syncOne(card, fetched.saldos, opts.apply, opts.source));
    }
  }

  const summary: SyncSummary = { checked: outcomes.length, equal: 0, lowered: 0, raised: 0, skipped: 0, errors: 0, outcomes };
  for (const outcome of outcomes) {
    if (outcome.result === "equal") summary.equal += 1;
    else if (outcome.result === "lowered") summary.lowered += 1;
    else if (outcome.result === "raised") summary.raised += 1;
    else if (outcome.result === "skipped") summary.skipped += 1;
    else summary.errors += 1;
  }
  return summary;
}
