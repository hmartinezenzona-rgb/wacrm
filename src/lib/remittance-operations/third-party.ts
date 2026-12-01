// "Paid through a third party" (migration 428): which operations can carry the mark, and what the panel sends for it.
// It is only a mark: no cost and no rate is entered when the operation is completed or closed.

import type { ThirdPartyOption } from "./commands";
import { currentServiceOf } from "./services";
import type { RemittanceOperationRead } from "./types";

/** What the operation stores today; the panel's toggle starts from it. */
export interface ThirdPartyInitial {
  marked: boolean;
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
export function thirdPartyInitialOf(operation: Pick<RemittanceOperationRead, "pagadoPorTercero">): ThirdPartyInitial {
  return { marked: operation.pagadoPorTercero ?? false };
}

/**
 * What to send for the toggle: nothing (`null`, the RPC keeps the stored mark) when it is unchanged; `{ porTercero: true }`
 * when the user turned it on; `{ porTercero: false }` when a stored mark was turned off.
 */
export function thirdPartyChoice(initial: ThirdPartyInitial | null, on: boolean): ThirdPartyOption | null {
  if (!initial) return null;
  if (on === initial.marked) return null;
  return { porTercero: on };
}
