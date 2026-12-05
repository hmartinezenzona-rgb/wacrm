// @vitest-environment jsdom
// T8 of the operations panel redesign: everything in the open card body is a short collapsible row (Deposit, Deliver to,
// Details), each a real button with aria-expanded/aria-controls and a one-line summary. The step opens the row it needs.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { formatNumber } from "@/lib/format-number";
import en from "../../../../messages/en.json";
import { beneficiary, operation, panelOf, receipts, render, row, rowSummary, verifiedReceipts } from "./card-layout-test-helpers";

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
  DepositReviewContainer: () => <div data-testid="deposit-review-stub" />,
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

    // Recipient data is missing: the row the step needs opens by itself.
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
    await act(async () => root.unmount());
  });

  it("opens Deliver to by itself when recipient data is missing, even with one recipient, and its edit form lives inside", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", beneficiariesComplete: false }));
    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("true");

    const rowName = "9205 1234 1234 9412";
    await act(async () => panelOf(row(node, "deliver")!).querySelector<HTMLElement>(`button[aria-label="${en.Inbox.operationsPanel.beneficiaryActionsFor.replace("{name}", rowName)}"]`)!.click());
    await act(async () => Array.from(document.querySelectorAll<HTMLElement>("[role=menuitem]")).find((el) => el.textContent!.trim() === en.Inbox.operationsPanel.editBeneficiary)!.click());

    expect(panelOf(row(node, "deliver")!).querySelector("input")).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("opens Deposit by itself for an incident", async () => {
    const { node, root } = await render(operation({ status: "incident" }));

    expect(row(node, "deposit")!.getAttribute("aria-expanded")).toBe("true");
    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("false");
    await act(async () => root.unmount());
  });

  it("summarises the deposit from the data already loaded", async () => {
    const verified = await render(operation({ status: "ready_to_transfer" }), { initialReceipts: verifiedReceipts });
    expect(rowSummary(verified.node, "deposit")).toBe(`${formatNumber(60000)} GYD · verified · TransID 9876541234`);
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

describe("beneficiary delivery rows (T5)", () => {
  it("puts the name on top, the method and account below, and the amount at the right in panel mono", async () => {
    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        beneficiaries: [
          beneficiary({
            id: "b-1",
            beneficiaryType: "zelle",
            name: "María López",
            zelleAccount: "55551234",
            amount: 30,
            currency: "USD",
          }),
        ],
      }),
    );

    const header = panelOf(row(node, "deliver")!).querySelector<HTMLElement>('[data-slot="beneficiary-row"]')!;
    expect(header).not.toBeNull();
    expect(header.textContent).toContain("María López");
    expect(header.textContent).toContain("Zelle");
    expect(header.textContent).toContain("55551234");

    const amount = header.querySelector<HTMLElement>('[data-slot="beneficiary-amount"]')!;
    expect(amount).not.toBeNull();
    expect(amount.textContent).toContain(formatNumber(30));
    expect(amount.textContent).toContain("Zelle");
    expect(amount.className).toContain("font-panel-mono");
    const unit = amount.querySelector<HTMLElement>('[data-slot="beneficiary-unit"]')!;
    expect(unit.className).toContain("text-muted-foreground");
    await act(async () => root.unmount());
  });

  it("leads a recharge with its phone, even when the recipient also has a name", async () => {
    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        beneficiaries: [
          beneficiary({
            id: "b-1",
            beneficiaryType: "recarga",
            name: "María López",
            phone: "55559876",
            cardNumber: null,
            amount: 500,
            currency: "CUP",
          }),
        ],
      }),
    );

    const header = panelOf(row(node, "deliver")!).querySelector<HTMLElement>('[data-slot="beneficiary-row"]')!;
    expect(header.textContent).toContain("55559876");
    expect(header.textContent).not.toContain("María López");
    await act(async () => root.unmount());
  });

  it("copies each beneficiary datum on tap, as the panel always did", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });

    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        beneficiaries: [
          beneficiary({
            id: "b-1",
            beneficiaryType: "cuban_card",
            name: "María López",
            cardNumber: "9205123412349412",
            phone: "55551234",
            amount: 100,
            currency: "CUP",
          }),
        ],
      }),
    );

    const header = panelOf(row(node, "deliver")!).querySelector<HTMLElement>('[data-slot="beneficiary-row"]')!;
    const byLabel = (label: string) => header.querySelector<HTMLButtonElement>(`button[aria-label="${label}"]`)!;

    await act(async () => byLabel("Copy Card").click());
    expect(writeText).toHaveBeenLastCalledWith("9205123412349412");

    await act(async () => byLabel("Copy Phone").click());
    expect(writeText).toHaveBeenLastCalledWith("55551234");

    await act(async () => root.unmount());
  });

  it("copies the phone of a recharge, which is its whole identity", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });

    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        beneficiaries: [
          beneficiary({
            id: "b-1",
            beneficiaryType: "recarga",
            name: null,
            cardNumber: null,
            phone: "55559876",
            amount: 500,
            currency: "CUP",
          }),
        ],
      }),
    );

    const header = panelOf(row(node, "deliver")!).querySelector<HTMLElement>('[data-slot="beneficiary-row"]')!;
    await act(async () => header.querySelector<HTMLButtonElement>('button[aria-label="Copy Phone"]')!.click());
    expect(writeText).toHaveBeenLastCalledWith("55559876");
    await act(async () => root.unmount());
  });

  it("lists menu actions by name only, without icons", async () => {
    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        beneficiaries: [
          beneficiary({ id: "b-1", beneficiaryType: "zelle", name: "María López", zelleAccount: "55551234", amount: 30, currency: "USD" }),
        ],
      }),
    );

    const trigger = panelOf(row(node, "deliver")!).querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!;
    await act(async () => trigger.click());

    const menu = document.querySelector('[role="menu"]')!;
    expect(menu).not.toBeNull();
    expect(menu.querySelectorAll("svg").length).toBe(0);
    await act(async () => root.unmount());
  });

  it("keeps per-beneficiary amounts out of the collapsed card", async () => {
    const { node, root } = await render(
      operation({
        status: "awaiting_deposit",
        beneficiaries: [
          beneficiary({ id: "b-1", amount: 500, currency: "CUP" }),
          beneficiary({ id: "b-2", amount: 700, currency: "CUP", position: 2 }),
        ],
      }),
      { expanded: false },
    );

    expect(node.textContent).not.toContain(`${formatNumber(500)} CUP`);
    expect(node.textContent).not.toContain(`${formatNumber(700)} CUP`);
    await act(async () => root.unmount());
  });

  it("renders exactly one named actions menu per beneficiary, never a duplicate", async () => {
    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        beneficiaries: [
          beneficiary({ id: "b-1", beneficiaryType: "zelle", name: "María López", zelleAccount: "55551234" }),
          beneficiary({ id: "b-2", beneficiaryType: "zelle", name: "Luis Pérez", zelleAccount: "56667788", position: 2 }),
        ],
      }),
    );

    const rows = Array.from(panelOf(row(node, "deliver")!).querySelectorAll("li"));
    expect(rows).toHaveLength(2);
    for (const li of rows) {
      expect(li.querySelectorAll("[data-beneficiary-actions]")).toHaveLength(1);
    }
    const labels = rows.map((li) => li.querySelector("[data-beneficiary-actions]")!.getAttribute("aria-label"));
    expect(labels).toEqual([
      en.Inbox.operationsPanel.beneficiaryActionsFor.replace("{name}", "María López"),
      en.Inbox.operationsPanel.beneficiaryActionsFor.replace("{name}", "Luis Pérez"),
    ]);
    await act(async () => root.unmount());
  });
});

