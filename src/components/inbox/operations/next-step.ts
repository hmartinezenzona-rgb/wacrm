// The pending action of an open operation card: ONE per effective status, named from controls the card already shows and
// already gates. It feeds the collapsed card's "Next: …" line and which rows open by default. Pure: no I/O, no copy.

import type { EffectiveStatus } from "@/lib/remittance-operations/effective-status";

export type NextStepKind =
  | "verify"
  | "complete"
  | "completeData"
  | "addBeneficiary"
  | "awaitingDeposit"
  | "collecting"
  | "transferring"
  | "group"
  | "incident";

export interface NextStepInput {
  /** The effective status (`effectiveStatus`), never the raw one. */
  status: EffectiveStatus;
  beneficiaryCount: number;
  /** The mixed send's own "Complete" completes this operation. */
  completedByGroup: boolean;
  /** The deposit block offers the verify form to this user right now. */
  verificationInteractive: boolean;
  /** The card offers to add a beneficiary to this operation (same gate as the add button). */
  canAddBeneficiary: boolean;
  /** The card offers "Complete transfer" to this user right now (ready to transfer, editable, not completed by the group). */
  canComplete: boolean;
}

/** `null` when the operation has no next step (completed). */
export function resolveNextStep(input: NextStepInput): NextStepKind | null {
  const { status } = input;
  if (status === "completed") return null;
  if (input.completedByGroup && status === "ready_to_transfer") return "group";
  if (input.verificationInteractive) return "verify";
  // Before "add": a verified send whose recipient list is empty but flagged complete still has its complete button.
  if (input.canComplete) return "complete";
  if (input.beneficiaryCount === 0 && input.canAddBeneficiary && status !== "incident") return "addBeneficiary";

  switch (status) {
    case "awaiting_beneficiary":
      return "completeData";
    case "ready_to_transfer":
      return "complete";
    case "transferring":
      return "transferring";
    case "awaiting_deposit":
      return "awaitingDeposit";
    case "deposit_verification":
    case "deposit_received":
      return "verify";
    case "collecting_information":
      return "collecting";
    case "incident":
      return "incident";
    default:
      return null;
  }
}

export interface AutoOpenInput {
  kind: NextStepKind | null;
  editable: boolean;
}

/** The rows the pending action needs open by default; the person's own open/close wins after that. */
export function autoOpenRows({ kind, editable }: AutoOpenInput): { deliver: boolean; deposit: boolean } {
  return {
    // Recipient data to fill in, or no recipient yet (the add form lives in this row).
    deliver: kind === "completeData" || kind === "addBeneficiary",
    // The deposit to verify (its form lives in this row), or an incident to read.
    deposit: kind === "incident" || (kind === "verify" && editable),
  };
}
