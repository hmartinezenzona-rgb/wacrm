// T2 of the operations panel redesign (owner decision 2026-12-05): the dominant figure is the DEPOSIT in its source
// currency, the line under it is the payout. Completed, mixed and combo cards have their own line. Pure model, no JSX.

import { describe, expect, it } from "vitest";
import type { RemittanceBeneficiaryRead, RemittanceOperationRead } from "@/lib/remittance-operations/types";
import { cardHeaderModel } from "./card-header-model";

function beneficiary(overrides: Partial<RemittanceBeneficiaryRead> = {}): RemittanceBeneficiaryRead {
  return {
    id: "ben-1",
    beneficiaryType: "zelle",
    name: "María López",
    cardNumber: null,
    phone: null,
    zelleAccount: "maria@example.invalid",
    deliveryMethod: null,
    amount: 50,
    amountOrigin: null,
    currency: "USD",
    position: 1,
    address: null,
    reference: null,
    contactPhone: null,
    idPhotoWamid: null,
    idPhotoUrl: null,
    ...overrides,
  };
}

function operation(overrides: Partial<RemittanceOperationRead> = {}): RemittanceOperationRead {
  return {
    id: "op-1",
    status: "ready_to_transfer",
    serviceType: "remesa",
    sourceCurrency: "GYD",
    destinationCurrency: "USD",
    deliveryMethod: "zelle",
    depositMethod: null,
    quotedSourceAmount: 13000,
    quotedDestinationAmount: 50,
    quotedDestinationRate: null,
    quotedDestinationOrigin: null,
    adminLockedFields: {},
    createdAt: "2026-12-04T00:00:00Z",
    completedAt: null,
    isHistory: false,
    beneficiariesComplete: true,
    deliveryMode: null,
    deliveredAt: null,
    comboCostoGyd: null,
    beneficiaries: [beneficiary()],
    ...overrides,
  };
}

describe("cardHeaderModel", () => {
  it("puts the deposit in its source currency on top and the payout underneath", () => {
    const model = cardHeaderModel({
      operation: operation(),
      payoutAmount: 50,
      payoutUnit: "Zelle",
    });

    expect(model).toEqual({
      amount: "13,000.00",
      currency: "GYD",
      subline: { kind: "payout", amount: "50", unit: "Zelle" },
    });
  });

  it("reads the same two lines on a completed operation", () => {
    const model = cardHeaderModel({
      operation: operation({ status: "completed", isHistory: true, completedAt: "2026-12-04T10:00:00Z" }),
      payoutAmount: 50,
      payoutUnit: "Zelle",
    });

    expect(model.amount).toBe("13,000.00");
    expect(model.currency).toBe("GYD");
    expect(model.subline).toEqual({ kind: "payout", amount: "50", unit: "Zelle" });
  });

  it("uses the group total and the mixed line for a member of a mixed send", () => {
    const first = operation({ id: "a", mixedGroupId: "g1", quotedSourceAmount: 7800, beneficiaries: [beneficiary({ id: "a-1" })] });
    const second = operation({
      id: "b",
      mixedGroupId: "g1",
      quotedSourceAmount: 5200,
      beneficiaries: [beneficiary({ id: "b-1" }), beneficiary({ id: "b-2", position: 2 })],
    });

    const model = cardHeaderModel({
      operation: first,
      mixedMembers: [first, second],
      payoutAmount: 50,
      payoutUnit: "Zelle",
    });

    expect(model).toEqual({ amount: "13,000.00", currency: "GYD", subline: { kind: "mixed", count: 3 } });
  });

  it("uses the combo cost and the deliveries line for a combo", () => {
    const model = cardHeaderModel({
      operation: operation({
        serviceType: "combo",
        comboCostoGyd: 21000,
        beneficiaries: [
          beneficiary({ id: "c-1", beneficiaryType: "combo", amount: 8000, currency: "GYD" }),
          beneficiary({ id: "c-2", beneficiaryType: "combo", position: 2 }),
          beneficiary({ id: "c-3", beneficiaryType: "combo", position: 3 }),
        ],
      }),
      payoutAmount: 50,
      payoutUnit: "Zelle",
    });

    expect(model).toEqual({ amount: "21,000.00", currency: "GYD", subline: { kind: "combo", count: 3 } });
  });

  it("falls back to the source amount when a combo has no cost yet", () => {
    const model = cardHeaderModel({
      operation: operation({ serviceType: "combo", comboCostoGyd: null, quotedSourceAmount: 21000 }),
      payoutAmount: null,
      payoutUnit: null,
    });

    expect(model.amount).toBe("21,000.00");
    expect(model.subline).toEqual({ kind: "combo", count: 1 });
  });

  it("treats a cost as a combo even when the service type is not literally combo", () => {
    const model = cardHeaderModel({
      operation: operation({ serviceType: "remesa", comboCostoGyd: 9000 }),
      payoutAmount: 50,
      payoutUnit: "Zelle",
    });

    expect(model.amount).toBe("9,000.00");
    expect(model.subline).toEqual({ kind: "combo", count: 1 });
  });

  it("has no amount when the deposit is unknown, and no payout line without an amount or unit", () => {
    const model = cardHeaderModel({
      operation: operation({ quotedSourceAmount: null, sourceCurrency: null }),
      payoutAmount: null,
      payoutUnit: null,
    });

    expect(model).toEqual({ amount: null, currency: null, subline: null });
  });

  it("keeps a payout line with an amount but no unit, and one with a unit but no amount", () => {
    const amountOnly = cardHeaderModel({ operation: operation(), payoutAmount: 50, payoutUnit: null });
    expect(amountOnly.subline).toEqual({ kind: "payout", amount: "50", unit: null });

    const unitOnly = cardHeaderModel({ operation: operation(), payoutAmount: null, payoutUnit: "Zelle" });
    expect(unitOnly.subline).toEqual({ kind: "payout", amount: null, unit: "Zelle" });
  });

  it("writes the deposit with two decimals and a comma thousands separator", () => {
    const model = cardHeaderModel({ operation: operation({ quotedSourceAmount: 13000 }), payoutAmount: null, payoutUnit: null });

    expect(model.amount).toBe("13,000.00");
  });

  it("writes an integer payout without forced decimals, and keeps fractional cents", () => {
    const whole = cardHeaderModel({ operation: operation(), payoutAmount: 50, payoutUnit: "Zelle" });
    expect(whole.subline).toEqual({ kind: "payout", amount: "50", unit: "Zelle" });

    const fractional = cardHeaderModel({ operation: operation(), payoutAmount: 1250.5, payoutUnit: "Zelle" });
    expect(fractional.subline).toEqual({ kind: "payout", amount: "1,250.5", unit: "Zelle" });
  });

  it("has no amount line when the deposit is null or undefined", () => {
    const missing = cardHeaderModel({
      operation: operation({ quotedSourceAmount: null }),
      payoutAmount: null,
      payoutUnit: null,
    });
    expect(missing.amount).toBeNull();

    const undefinedAmount = cardHeaderModel({
      operation: operation({ quotedSourceAmount: undefined as unknown as number }),
      payoutAmount: undefined as unknown as number,
      payoutUnit: null,
    });
    expect(undefinedAmount.amount).toBeNull();
    expect(undefinedAmount.subline).toBeNull();
  });
});
