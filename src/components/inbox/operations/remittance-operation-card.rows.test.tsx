// @vitest-environment jsdom
// T8 of the operations panel redesign: everything under the next-step box is a short collapsible row (Deposit, Deliver to,
// Details), each a real button with aria-expanded/aria-controls and a one-line summary. The step opens the row it needs.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { formatNumber } from "@/lib/format-number";
import en from "../../../../messages/en.json";
import { beneficiary, box, boxButton, operation, panelOf, receipts, render, row, rowSummary, verifiedReceipts } from "./card-next-step-test-helpers";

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
  BeneficiaryAddControl: ({ onCancel }: { onCancel: () => void }) => (
    <div data-testid="add-beneficiary-stub">
      <button type="button" data-testid="add-beneficiary-cancel" onClick={onCancel}>cancel</button>
    </div>
  ),
}));
vi.mock("./complete-transfer-container", () => ({
  CompleteTransferContainer: () => <div data-testid="complete-transfer-stub" />,
}));
vi.mock("./cup-plan-block", () => ({ CupPlanBlock: () => <div data-testid="cup-plan-stub" /> }));
vi.mock("./combo-cost-field", () => ({ ComboCostField: () => <div data-testid="combo-cost-stub" /> }));
vi.mock("./deposit-review-container", () => ({
  DepositReviewContainer: ({ nextStepHost }: { nextStepHost?: HTMLElement | null }) => (
    <div data-testid="deposit-review-stub" data-has-host={String(Boolean(nextStepHost))} />
  ),
}));

afterEach(() => {
  document.body.replaceChildren();
  vi.restoreAllMocks();
});

describe("summary rows", () => {
  it("starts closed for a deposit that is simply awaited", async () => {
    const { node, root } = await render(operation({ status: "awaiting_deposit" }));

    for (const name of ["deposit", "deliver"] as const) {
      const button = row(node, name)!;
      expect(button.getAttribute("aria-expanded")).toBe("false");
      expect(panelOf(button).hidden).toBe(true);
    }
    await act(async () => root.unmount());
  });

  it("every row is a button wired to its panel", async () => {
    const { node, root } = await render(operation({ status: "awaiting_deposit" }));

    const button = row(node, "deliver")!;
    expect(button.tagName).toBe("BUTTON");
    expect(button.getAttribute("aria-controls")).toBeTruthy();
    expect(panelOf(button).getAttribute("role")).toBe("region");
    await act(async () => root.unmount());
  });

  it("toggles on click and the person's choice wins over the default", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", beneficiariesComplete: false, beneficiaries: [beneficiary(), beneficiary({ id: "ben-2", position: 2 })] }));
    const deliver = row(node, "deliver")!;

    // Recipient data is missing and there is no single edit button: the row the step needs opens by itself.
    expect(deliver.getAttribute("aria-expanded")).toBe("true");
    expect(panelOf(deliver).hidden).toBe(false);

    await act(async () => deliver.click());
    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("false");
    expect(panelOf(row(node, "deliver")!).hidden).toBe(true);

    await act(async () => row(node, "deliver")!.click());
    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("true");
    await act(async () => root.unmount());
  });

  it("keeps a closed row's content mounted, so a block with its own state or request is not lost", async () => {
    const { node, root } = await render(operation({ status: "awaiting_deposit" }));

    expect(row(node, "deposit")!.getAttribute("aria-expanded")).toBe("false");
    expect(panelOf(row(node, "deposit")!).querySelector('[data-testid="deposit-review-stub"]')).not.toBeNull();
    expect(box(node)).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("keeps Deliver to closed when the box carries the single edit action, and opens it with the form", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", beneficiariesComplete: false }));
    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("false");

    await act(async () => boxButton(node, en.Inbox.operationsPanel.nextStep.completeDataAction).click());

    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("true");
    expect(panelOf(row(node, "deliver")!).querySelector("input")).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("opens Deposit by itself for an incident the box cannot resolve", async () => {
    const { node, root } = await render(operation({ status: "incident" }));

    expect(row(node, "deposit")!.getAttribute("aria-expanded")).toBe("true");
    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("false");
    await act(async () => root.unmount());
  });

  it("summarises the deposit from the data already loaded", async () => {
    const verified = await render(operation({ status: "ready_to_transfer" }), { initialReceipts: verifiedReceipts });
    expect(rowSummary(verified.node, "deposit")).toBe(`${formatNumber(60000)} GYD · verified`);
    await act(async () => verified.root.unmount());

    const none = await render(operation({ status: "awaiting_deposit" }), { initialReceipts: receipts({ depositado: null, receipts: [] }) });
    expect(rowSummary(none.node, "deposit")).toBe("No deposit");
    await act(async () => none.root.unmount());

    const pending = await render(operation({ status: "deposit_verification" }), {
      initialReceipts: receipts({ canVerify: true, receipts: [{ ...verifiedReceipts.receipts[0]!, matchedDeposit: null }] }),
    });
    expect(rowSummary(pending.node, "deposit")).toBe("1 receipt to verify");
    await act(async () => pending.root.unmount());
  });

  it("hides the Deposit row for a viewer when there is nothing to show", async () => {
    const { node, root } = await render(operation({ status: "awaiting_deposit" }), {
      canEdit: false,
      role: "viewer",
      initialReceipts: receipts({ receipts: [], consumedDeposits: [] }),
    });

    expect(row(node, "deposit")).toBeNull();
    await act(async () => root.unmount());
  });

  it("summarises the recipients, with an amber note for missing data or a shortfall", async () => {
    const one = await render(operation({ status: "awaiting_deposit" }));
    expect(rowSummary(one.node, "deliver")).toContain("1 card");
    await act(async () => one.root.unmount());

    const two = await render(operation({ status: "awaiting_deposit", beneficiaries: [beneficiary(), beneficiary({ id: "ben-2", position: 2 })] }));
    expect(rowSummary(two.node, "deliver")).toContain("2 recipients");
    await act(async () => two.root.unmount());

    const missing = await render(operation({ status: "ready_to_transfer", beneficiariesComplete: false }));
    expect(row(missing.node, "deliver")!.querySelector('[data-slot="row-note"]')!.textContent).toBe("Missing data");
    await act(async () => missing.root.unmount());

    const short = await render(operation({ status: "deposit_verification", beneficiaries: [beneficiary({ amount: 32400 })] }), {
      initialReceipts: receipts({ objetivo: 60000, depositado: 40000, moneda: "GYD" }),
    });
    expect(row(short.node, "deliver")!.querySelector('[data-slot="row-note"]')!.textContent).toBe(`Missing ${formatNumber(20000)} GYD`);
    await act(async () => short.root.unmount());
  });

  it("hides Deliver to for a visa, as today", async () => {
    const { node, root } = await render(operation({ serviceType: "visa", beneficiaries: [] }));

    expect(row(node, "deliver")).toBeNull();
    await act(async () => root.unmount());
  });

  it("groups the combo cost under Details, only for an admin of a combo", async () => {
    const admin = await render(operation({ serviceType: "combo", comboCostoGyd: null }), { role: "admin" });
    expect(row(admin.node, "details")).not.toBeNull();
    expect(rowSummary(admin.node, "details")).toBe("Combo cost pending");
    expect(panelOf(row(admin.node, "details")!).querySelector('[data-testid="combo-cost-stub"]')).not.toBeNull();
    await act(async () => admin.root.unmount());

    const agent = await render(operation({ serviceType: "combo" }), { role: "agent" });
    expect(row(agent.node, "details")).toBeNull();
    await act(async () => agent.root.unmount());

    const plain = await render(operation({}), { role: "admin" });
    expect(row(plain.node, "details")).toBeNull();
    await act(async () => plain.root.unmount());
  });
});

