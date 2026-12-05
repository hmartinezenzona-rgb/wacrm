// T2 of the operations panel redesign (owner decision 2026-12-05). One pure model decides what an operation card's
// header shows: the deposit in its source currency dominates, the payout sits underneath. A mixed send's member shows
// the group total with "Mixta · N beneficiarios"; a combo shows its cost with "Combo · N entregas". Presentation only:
// the card resolves the payout unit (service name / currency) and passes it in.

import { formatNumber } from "@/lib/format-number";
import type { RemittanceOperationRead } from "@/lib/remittance-operations/types";
import { mixedGroupTotal } from "./mixed-groups";

export type CardHeaderSubline =
  /** `amount` and `unit` are independently optional: a label alone is still useful, and so is a figure alone. */
  | { kind: "payout"; amount: string | null; unit: string | null }
  | { kind: "mixed"; count: number }
  | { kind: "combo"; count: number };

export interface CardHeaderModel {
  /** The dominant figure, already formatted with the panel's `formatNumber`; `null` when the operation has none. */
  amount: string | null;
  /** Muted unit printed after the figure (usually the source currency, `GYD`). */
  currency: string | null;
  /** The line under the figure. */
  subline: CardHeaderSubline | null;
}

export interface CardHeaderInput {
  operation: RemittanceOperationRead;
  /** The mixed send's members when this card is one of them (the operation alone otherwise). */
  mixedMembers?: RemittanceOperationRead[];
  /** The payout figure, already resolved from `quotedDestinationAmount` (or null for services with no single payout). */
  payoutAmount: number | null;
  /** The payout unit or service label, already resolved (e.g. `Zelle`, `CUP`, `Visa · 2 extensions`). */
  payoutUnit: string | null;
}

const COMBO_RECIPIENT = "combo";

function isCombo(operation: RemittanceOperationRead): boolean {
  return operation.serviceType === "combo" || operation.comboCostoGyd != null;
}

/** A combo's deliveries: its combo recipients, or every recipient when the rows predate the typed column. */
function comboDeliveryCount(operation: RemittanceOperationRead): number {
  const typed = operation.beneficiaries.filter((beneficiary) => beneficiary.beneficiaryType === COMBO_RECIPIENT).length;
  return typed > 0 ? typed : operation.beneficiaries.length;
}

/** Everyone a mixed send delivers to, across its parts; the parts themselves when no recipient is registered yet. */
function mixedBeneficiaryCount(members: RemittanceOperationRead[]): number {
  const total = members.reduce((sum, member) => sum + member.beneficiaries.length, 0);
  return total > 0 ? total : members.length;
}

export function cardHeaderModel({ operation, mixedMembers, payoutAmount, payoutUnit }: CardHeaderInput): CardHeaderModel {
  const members = mixedMembers && mixedMembers.length > 0 ? mixedMembers : [operation];

  if (operation.mixedGroupId) {
    return {
      amount: formatNumber(mixedGroupTotal(members)),
      currency: "GYD",
      subline: { kind: "mixed", count: mixedBeneficiaryCount(members) },
    };
  }

  if (isCombo(operation)) {
    const cost = operation.comboCostoGyd ?? operation.quotedSourceAmount;
    return {
      amount: cost === null ? null : formatNumber(cost),
      currency: operation.sourceCurrency ?? "GYD",
      subline: { kind: "combo", count: comboDeliveryCount(operation) },
    };
  }

  return {
    amount: operation.quotedSourceAmount === null ? null : formatNumber(operation.quotedSourceAmount),
    currency: operation.sourceCurrency,
    subline:
      payoutAmount === null && payoutUnit === null
        ? null
        : {
            kind: "payout",
            amount: payoutAmount === null ? null : formatNumber(payoutAmount),
            unit: payoutUnit,
          },
  };
}
