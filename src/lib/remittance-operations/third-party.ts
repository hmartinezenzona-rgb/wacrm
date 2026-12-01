// "Paid through a third party" (migration 428): which operations can carry the mark, and what the panel sends for it.

import { parseCostInput } from "./cost-input";
import type { ThirdPartyOption } from "./commands";
import { currentServiceOf } from "./services";
import type { RemittanceOperationRead } from "./types";

/** What the operation stores today; the panel's toggle and cost start from it. */
export interface ThirdPartyInitial {
  marked: boolean;
  costGyd: number | null;
}

/** Only CUP (`cuban_card`), Clásica and Tropical can be paid through a third party; the RPC refuses any other service. */
const ELIGIBLE = new Set(["cuban_card", "clasica", "tropical"]);

export function isThirdPartyService(service: string | null | undefined): boolean {
  return service != null && ELIGIBLE.has(service);
}

export function canBePaidByThirdParty(
  operation: Pick<RemittanceOperationRead, "serviceType" | "deliveryMethod" | "beneficiaries">,
): boolean {
  return isThirdPartyService(currentServiceOf(operation));
}

/** The stored mark of an operation, as the toggle's starting point. */
export function thirdPartyInitialOf(operation: Pick<RemittanceOperationRead, "pagadoPorTercero" | "costoTerceroGyd">): ThirdPartyInitial {
  return { marked: operation.pagadoPorTercero ?? false, costGyd: operation.costoTerceroGyd ?? null };
}

/** The typed cost when it is a positive amount, else `null`. */
export function validThirdPartyCost(typed: string): number | null {
  const parsed = parseCostInput(typed);
  return Number.isFinite(parsed) && parsed > 0 && parsed < 1e15 ? parsed : null;
}

/**
 * What to send for the toggle: nothing (`null`, the RPC keeps the stored mark) when it is unchanged; the mark with its
 * cost when the user turned it on or changed the cost; `{ porTercero: false }` when a stored mark was turned off.
 */
export function thirdPartyChoice(initial: ThirdPartyInitial | null, on: boolean, typedCost: string): ThirdPartyOption | null {
  if (!initial) return null;
  if (!on) return initial.marked ? { porTercero: false } : null;
  const cost = validThirdPartyCost(typedCost);
  if (cost === null) return null;
  if (initial.marked && initial.costGyd === cost) return null;
  return { porTercero: true, costoTerceroGyd: cost };
}
