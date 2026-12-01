/**
 * Pure helpers for editing the INVESTMENT rates of one completed ledger entry (migration 236,
 * `crm_corregir_tasas_entrada_calculadora`). `recomputeInvestment` mirrors that function's formulas so the Editar
 * form can preview what the database will store; the database remains the authority.
 *
 *   CUP                              (amount / cup_rate) * usdt_buy_gyd
 *   RECARGA                          amount * cost * usdt_buy_gyd
 *   SALDO_MOVIL (chat)               (basis_gyd / sale_gyd) * cost * usdt_buy_gyd   (amount is saldo units)
 *   RECARGA / SALDO_MOVIL (manual)   amount * cost * usdt_buy_gyd                   (the manual calculator's formula)
 *   where cost = the edited costUsdt, else the stored cost_gyd (migration 242: USDT per recharge / per 360 CUP package)
 *   ZELLE, MLC, CLASICA, TROPICAL,
 *   USDT, EFECTIVO, DIRECTO          amount * usdt_buy_gyd
 *   COMBO, VISA                      no rates: not editable
 */

type Numeric = number | string | null | undefined;

/** The rates an entry was costed with (the snapshot columns of `remittance_calculator_entries`). */
export interface EntryRateSnapshot {
  /** "Tarifa CUP": CUP per GYD of the customer's price. Never edited here. */
  cupGlobalRate: number | null;
  /** "Venta USDT (CUP)": CUP per USDT of the investment (CUP service; a RECARGA/SALDO_MOVIL line keeps the buy rate here). */
  cupRate: number | null;
  /** "Compra USDT (GYD)". */
  usdtBuyGyd: number | null;
  /** Sale rate of the line. Never edited here. */
  usdtSellGyd: number | null;
  /** USDT cost per recharge / per saldo package (RECARGA, SALDO_MOVIL). */
  costGyd: number | null;
  /** The line's share of the deposit in GYD. */
  basisGyd: number | null;
  /** Package price of a SALDO_MOVIL line. */
  saleGyd: number | null;
}

/** The snake_case columns `mapEntryRateSnapshot` reads (all optional: a row may not carry them). */
export interface EntryRateSnapshotRow {
  cup_global_rate?: Numeric;
  cup_rate?: Numeric;
  usdt_buy_gyd?: Numeric;
  usdt_sell_gyd?: Numeric;
  cost_gyd?: Numeric;
  basis_gyd?: Numeric;
  sale_gyd?: Numeric;
}

/** Column list to append to a `remittance_calculator_entries` / `calculator_current_entries` select. */
export const ENTRY_RATE_SNAPSHOT_COLUMNS =
  "cup_global_rate,cup_rate,usdt_buy_gyd,usdt_sell_gyd,cost_gyd,basis_gyd,sale_gyd";

function toNullableNumber(value: Numeric): number | null {
  if (value === null || value === undefined || value === "") return null;
  const number = Number(value);
  return Number.isFinite(number) ? number : null;
}

export function mapEntryRateSnapshot(row: EntryRateSnapshotRow): EntryRateSnapshot {
  return {
    cupGlobalRate: toNullableNumber(row.cup_global_rate),
    cupRate: toNullableNumber(row.cup_rate),
    usdtBuyGyd: toNullableNumber(row.usdt_buy_gyd),
    usdtSellGyd: toNullableNumber(row.usdt_sell_gyd),
    costGyd: toNullableNumber(row.cost_gyd),
    basisGyd: toNullableNumber(row.basis_gyd),
    saleGyd: toNullableNumber(row.sale_gyd),
  };
}

/** What `recomputeInvestment` / `canEditEntryRates` need of an entry. */
export interface EntryRateInput {
  source: string;
  status: string;
  service: string;
  amount: number;
  facturadoGyd: number | null;
  cupRate: number | null;
  usdtBuyGyd: number | null;
  costGyd: number | null;
  basisGyd: number | null;
  saleGyd: number | null;
  /**
   * Discount in percent of a MANUAL ZELLE / MLC / CLASICA / TROPICAL line, read from its typed text (`parseManualLineRates`);
   * the manual formula divides the amount by (1 + pct / 100) first. Ignored for any other entry.
   */
  discountPct?: number | null;
}

const NO_RATES_SERVICES = new Set(["COMBO", "VISA"]);

/**
 * Services a MANUAL row (migration 237) may take rates for: the ones the manual calculator costs with the same plain formula
 * as the ledger (CUP: (amount / cup) * buy; the others: amount * buy, or amount / (1 + pct / 100) * buy with a typed discount,
 * migration 238; RECARGA / SALDO_MOVIL: amount * cost * buy, migration 242). DIRECTO has no investment.
 */
const MANUAL_RATE_SERVICES = new Set(["CUP", "ZELLE", "MLC", "CLASICA", "TROPICAL", "USDT", "RECARGA", "SALDO_MOVIL"]);

/** Services costed per unit: the cost of one recharge / of one 360 CUP saldo package is editable (migration 242). */
const UNIT_COST_SERVICES = new Set(["RECARGA", "SALDO_MOVIL"]);

/** Manual services whose typed line may carry a leading "N%" discount (same set as calculateEntry's discountPct). */
const MANUAL_DISCOUNT_SERVICES = new Set(["ZELLE", "MLC", "CLASICA", "TROPICAL"]);

function hasRates(entry: Pick<EntryRateInput, "source" | "service">): boolean {
  if (NO_RATES_SERVICES.has(entry.service)) return false;
  return entry.source === "manual" ? MANUAL_RATE_SERVICES.has(entry.service) : entry.source === "completed_operation";
}

function isRate(value: number | null | undefined): value is number {
  return typeof value === "number" && Number.isFinite(value) && value > 0 && value < 1e9;
}

/** `missing_inputs` entry of a CUP / Clásica / Tropical line paid through a third party (migration 428): its real cost is unknown at
 *  completion, so the feed leaves the line pending until the rates edit gives it the third party's rate. */
export const THIRD_PARTY_COST_MISSING_INPUT = "tasaTercero";

/** A pending third-party line waiting for that rate alone (a line that also misses a global rate is not completable here). */
export function isThirdPartyCostPending(
  entry: Pick<EntryRateInput, "status" | "service"> & { source?: string; missingRates?: string[] },
): boolean {
  return (
    entry.status === "verified_pending" &&
    (entry.source === undefined || entry.source === "completed_operation") &&
    (entry.service === "CUP" || entry.service === "CLASICA" || entry.service === "TROPICAL") &&
    entry.missingRates?.length === 1 &&
    entry.missingRates[0] === THIRD_PARTY_COST_MISSING_INPUT
  );
}

/** Which investment rates the admin may change on this entry: a completed chat-fed entry, a manual one of a plain-formula service,
 *  or the pending line of a delivery paid through a third party (this edit completes it). */
export function canEditEntryRates(entry: Pick<EntryRateInput, "source" | "status" | "service"> & { missingRates?: string[] }): {
  buy: boolean;
  cup: boolean;
} {
  const editable = (entry.status === "completed" || isThirdPartyCostPending(entry)) && hasRates(entry);
  return { buy: editable, cup: editable && entry.service === "CUP" };
}

/** Whether the admin may change the USDT cost per recharge / per saldo package of this entry (completed, chat-fed or manual). */
export function canEditEntryCost(entry: Pick<EntryRateInput, "source" | "status" | "service">): boolean {
  return entry.status === "completed" && UNIT_COST_SERVICES.has(entry.service) && hasRates(entry);
}

/**
 * The invertido / retorno the entry gets with the new rates (an omitted or null rate keeps the stored one), or `null`
 * when the database would refuse it: nothing editable, a rate that is not > 0, a cup_rate on a non-CUP service, or a
 * snapshot without what the service's formula needs.
 */
export function recomputeInvestment(
  entry: EntryRateInput,
  rates: { usdtBuyGyd?: number | null; cupRate?: number | null; costUsdt?: number | null },
): { invertidoGyd: number; retornoGyd: number } | null {
  if (!hasRates(entry) || entry.facturadoGyd === null) return null;
  if (rates.usdtBuyGyd != null && !isRate(rates.usdtBuyGyd)) return null;
  if (rates.cupRate != null && !isRate(rates.cupRate)) return null;
  if (rates.cupRate != null && entry.service !== "CUP") return null;
  if (rates.costUsdt != null && (!isRate(rates.costUsdt) || !UNIT_COST_SERVICES.has(entry.service))) return null;

  const buy = rates.usdtBuyGyd ?? entry.usdtBuyGyd;
  if (!isRate(buy)) return null;

  let invertidoGyd: number;
  if (entry.service === "CUP") {
    const cup = rates.cupRate ?? entry.cupRate;
    if (!isRate(cup)) return null;
    invertidoGyd = (entry.amount / cup) * buy;
  } else if (entry.service === "RECARGA" || entry.service === "SALDO_MOVIL") {
    const cost = rates.costUsdt ?? entry.costGyd;
    if (!isRate(cost)) return null;
    if (entry.service === "RECARGA" || entry.source === "manual") {
      invertidoGyd = entry.amount * cost * buy;
    } else {
      if (entry.basisGyd === null || !isRate(entry.saleGyd)) return null;
      const packages = entry.basisGyd / entry.saleGyd;
      if (Math.abs(packages - Math.round(packages)) > 1e-9) return null;
      invertidoGyd = Math.round(packages) * cost * buy;
    }
  } else {
    const discounted = entry.source === "manual" && MANUAL_DISCOUNT_SERVICES.has(entry.service) && (entry.discountPct ?? 0) > 0;
    invertidoGyd = (discounted ? entry.amount / (1 + (entry.discountPct as number) / 100) : entry.amount) * buy;
  }

  if (!Number.isFinite(invertidoGyd) || invertidoGyd < 0 || invertidoGyd >= 1e15) return null;
  return { invertidoGyd, retornoGyd: entry.facturadoGyd - invertidoGyd };
}
