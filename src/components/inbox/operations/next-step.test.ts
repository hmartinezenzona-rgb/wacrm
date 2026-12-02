import { describe, expect, it } from "vitest";
import { autoOpenRows, resolveNextStep, type NextStepInput } from "./next-step";

const base: NextStepInput = {
  status: "awaiting_deposit",
  beneficiaryCount: 1,
  completedByGroup: false,
  verificationInteractive: false,
  canAddBeneficiary: true,
  canComplete: false,
};

describe("resolveNextStep", () => {
  const cases: Array<[string, Partial<NextStepInput>, string | null]> = [
    ["interactive verification", { status: "deposit_verification", verificationInteractive: true }, "verify"],
    ["interactive verification on an incident", { status: "incident", verificationInteractive: true }, "verify"],
    ["verification a viewer cannot act on", { status: "deposit_verification" }, "verify"],
    ["deposit received", { status: "deposit_received" }, "verify"],
    ["verified with a complete recipient", { status: "ready_to_transfer" }, "complete"],
    ["verified, complete button offered", { status: "ready_to_transfer", canComplete: true }, "complete"],
    ["verified with no recipient but the complete button offered", { status: "ready_to_transfer", beneficiaryCount: 0, canComplete: true }, "complete"],
    ["verified, recipient data missing", { status: "awaiting_beneficiary" }, "completeData"],
    ["no recipient yet and add allowed", { status: "collecting_information", beneficiaryCount: 0 }, "addBeneficiary"],
    ["no recipient and add not allowed", { status: "collecting_information", beneficiaryCount: 0, canAddBeneficiary: false }, "collecting"],
    ["waiting for the deposit", { status: "awaiting_deposit" }, "awaitingDeposit"],
    ["collecting information", { status: "collecting_information" }, "collecting"],
    ["transferring", { status: "transferring" }, "transferring"],
    ["completed by the mixed group", { status: "ready_to_transfer", completedByGroup: true }, "group"],
    ["incident without verification", { status: "incident" }, "incident"],
    ["incident with no recipient is still an incident", { status: "incident", beneficiaryCount: 0 }, "incident"],
    ["completed", { status: "completed" }, null],
  ];

  it.each(cases)("%s", (_name, overrides, expected) => {
    expect(resolveNextStep({ ...base, ...overrides })).toBe(expected);
  });
});

describe("autoOpenRows", () => {
  it("opens Deliver to when recipient data is missing and no single edit button exists", () => {
    expect(autoOpenRows({ kind: "completeData", singleEdit: false, verificationInteractive: false, editable: true })).toEqual({ deliver: true, deposit: false });
  });

  it("keeps Deliver to closed when the box carries the single edit button", () => {
    expect(autoOpenRows({ kind: "completeData", singleEdit: true, verificationInteractive: false, editable: true })).toEqual({ deliver: false, deposit: false });
  });

  it("opens Deposit for an incident and for a deposit the box cannot verify", () => {
    expect(autoOpenRows({ kind: "incident", singleEdit: false, verificationInteractive: false, editable: true }).deposit).toBe(true);
    expect(autoOpenRows({ kind: "verify", singleEdit: false, verificationInteractive: false, editable: true }).deposit).toBe(true);
  });

  it("keeps Deposit closed when the box verifies it, or when the viewer cannot act", () => {
    expect(autoOpenRows({ kind: "verify", singleEdit: false, verificationInteractive: true, editable: true }).deposit).toBe(false);
    expect(autoOpenRows({ kind: "verify", singleEdit: false, verificationInteractive: false, editable: false }).deposit).toBe(false);
  });

  it("opens nothing for the other steps", () => {
    for (const kind of ["complete", "addBeneficiary", "awaitingDeposit", "collecting", "transferring", "group"] as const) {
      expect(autoOpenRows({ kind, singleEdit: false, verificationInteractive: false, editable: true })).toEqual({ deliver: false, deposit: false });
    }
  });
});
