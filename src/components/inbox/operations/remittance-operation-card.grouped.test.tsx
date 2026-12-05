// @vitest-environment jsdom
// T6 of the operations panel redesign: a combo lists each delivery with its own amount and unit under
// "Combo · N entregas", and a mixed-send member shows its own delivery amount under the shared group header and
// deposit row. The shared deposit data is never repeated per delivery.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { formatNumber } from "@/lib/format-number";
import en from "../../../../messages/en.json";
import { beneficiary, operation, panelOf, render, row } from "./card-layout-test-helpers";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("next-intl", () => ({
  useTranslations: (namespace: string) => {
    const node = namespace
      .split(".")
      .reduce((acc: Record<string, unknown>, part) => acc[part] as Record<string, unknown>, en as unknown as Record<string, unknown>);
    return (key: string, params?: Record<string, unknown>) => {
      const raw = key.split(".").reduce((acc: unknown, part) => (acc as Record<string, unknown>)[part], node) as string;
      if (typeof raw !== "string") throw new Error(`Missing message ${namespace}.${key}`);
      if (!params) return raw;
      return Object.entries(params).reduce((acc, [k, v]) => acc.replaceAll(`{${k}}`, String(v)), raw);
    };
  },
}));

vi.mock("@/components/ui/dropdown-menu", () => import("./test-menu-double"));

vi.mock("@/lib/remittance-operations/commands", () => ({
  fetchCalculatorRates: vi.fn().mockResolvedValue(null),
  corregirOperacion: vi.fn(),
  corregirBeneficiario: vi.fn(),
  reasignarBeneficiario: vi.fn(),
  quitarBeneficiario: vi.fn(),
  cambiarEstado: vi.fn(),
  agregarBeneficiario: vi.fn(),
}));

vi.mock("./beneficiary-add-control", () => ({
  BeneficiaryAddControl: () => <div data-testid="add-beneficiary-stub" />,
}));
vi.mock("./complete-transfer-container", () => ({
  CompleteTransferContainer: () => <div data-testid="complete-transfer-stub" />,
}));
vi.mock("./cup-plan-block", () => ({ CupPlanBlock: () => <div data-testid="cup-plan-stub" /> }));
vi.mock("./combo-cost-field", () => ({ ComboCostField: () => <div data-testid="combo-cost-stub" /> }));
vi.mock("./deposit-review-container", () => ({
  DepositReviewContainer: () => <div data-testid="deposit-review-stub" />,
}));

afterEach(() => {
  document.body.replaceChildren();
  vi.restoreAllMocks();
});

describe("grouped and combo detail (T6)", () => {
  it("shows each combo delivery's own amount and unit under Combo · N entregas", async () => {
    const { node, root } = await render(
      operation({
        serviceType: "combo",
        comboCostoGyd: 21000,
        quotedSourceAmount: 21000,
        quotedDestinationAmount: null,
        beneficiaries: [
          beneficiary({ id: "c-1", beneficiaryType: "combo", name: "Ana Lopez", phone: "52345678", amount: 8000, currency: "GYD" }),
          beneficiary({ id: "c-2", beneficiaryType: "combo", name: "Luis Perez", phone: "62345678", amount: 10000, currency: "CUP", position: 2 }),
        ],
      }),
    );

    expect(node.textContent).toContain(en.Inbox.operationsPanel.cardHeader.combo.replace("{count}", "2"));
    const panel = panelOf(row(node, "deliver")!);
    const rows = Array.from(panel.querySelectorAll("li"));
    expect(rows).toHaveLength(2);
    expect(rows[0]!.textContent).toContain(`${formatNumber(8000)} GYD`);
    expect(rows[1]!.textContent).toContain(`${formatNumber(10000)} CUP`);
    // Each delivery is its own row with its own amount; the shared deposit renders once, above them.
    for (const li of rows) {
      expect(li.querySelector('[data-slot="beneficiary-row"]')).not.toBeNull();
      expect(li.querySelector('[data-slot="beneficiary-amount"]')!.textContent).toContain(li === rows[0] ? "GYD" : "CUP");
      expect(li.querySelectorAll("[data-beneficiary-actions]")).toHaveLength(1);
    }
    expect(node.querySelectorAll('[data-row="deposit"]')).toHaveLength(1);
    await act(async () => root.unmount());
  });

  it("shows a mixed send member's own delivery amount under the shared group header and deposit row", async () => {
    const first = operation({
      id: "a",
      mixedGroupId: "g1",
      quotedSourceAmount: 7800,
      quotedDestinationAmount: null,
      beneficiaries: [
        beneficiary({ id: "a-1", beneficiaryType: "zelle", name: "María López", zelleAccount: "55551234", amount: 30, currency: "USD" }),
      ],
    });
    const second = operation({
      id: "b",
      mixedGroupId: "g1",
      quotedSourceAmount: 4200,
      quotedDestinationAmount: null,
      beneficiaries: [
        beneficiary({ id: "b-1", beneficiaryType: "cuban_card", cardNumber: "9205123412349412", amount: 32400, currency: "CUP" }),
      ],
    });

    const firstCard = await render(first, { mixedMembers: [first, second] });
    expect(firstCard.node.textContent).toContain(en.Inbox.operationsPanel.cardHeader.mixed.replace("{count}", "2"));
    const firstPanel = panelOf(row(firstCard.node, "deliver")!);
    expect(firstPanel.textContent).toContain(`${formatNumber(30)} Zelle`);
    expect(firstPanel.querySelectorAll('[data-slot="beneficiary-row"]')).toHaveLength(1);
    expect(firstCard.node.querySelectorAll('[data-row="deposit"]')).toHaveLength(1);
    await act(async () => firstCard.root.unmount());

    const secondCard = await render(second, { mixedMembers: [first, second] });
    const secondPanel = panelOf(row(secondCard.node, "deliver")!);
    expect(secondPanel.textContent).toContain(`${formatNumber(32400)} CUP`);
    expect(secondPanel.querySelectorAll('[data-slot="beneficiary-row"]')).toHaveLength(1);
    await act(async () => secondCard.root.unmount());
  });
});
