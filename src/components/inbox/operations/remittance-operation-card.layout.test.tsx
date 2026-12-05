// @vitest-environment jsdom
// T2 + T3 of the operations panel redesign (owner decision 2026-12-05): the header shows the DEPOSIT in its source
// currency with the payout underneath, a mixed send shows the group total with "Mixta · N beneficiarios", a combo its
// cost with "Combo · N entregas", and the card order is header → rows → quiet actions → the one primary CTA.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import es from "../../../../messages/es.json";
import { formatNumber } from "@/lib/format-number";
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
vi.mock("./operation-closing-control", () => ({
  OperationClosingControl: () => (
    <div data-testid="closing-stub">
      <button type="button">Close stub action</button>
    </div>
  ),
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

const P = en.Inbox.operationsPanel;
const INTERACTIVE = "button, a[href], input, select, textarea, [tabindex]:not([tabindex='-1'])";
const header = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-header"]')!;
const amount = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-amount"]')!;
const payout = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-payout"]');
const lastInteractive = (node: Element) => Array.from(node.querySelector("article")!.querySelectorAll<HTMLElement>(INTERACTIVE)).at(-1)!;
const follows = (a: Element, b: Element) => Boolean(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING);
const statusLabel = (node: Element, label: string) =>
  Array.from(node.querySelectorAll<HTMLElement>("span")).find((span) => span.textContent === label)!;

describe("T2 — header: the deposit dominates, the payout sits underneath", () => {
  it("shows the deposit in its source currency and the payout with its delivery label", async () => {
    const { node, root } = await render(
      operation({
        status: "ready_to_transfer",
        quotedSourceAmount: 13000,
        sourceCurrency: "GYD",
        quotedDestinationAmount: 50,
        destinationCurrency: "USD",
        deliveryMethod: "zelle",
        beneficiaries: [beneficiary({ beneficiaryType: "zelle", currency: "USD", amount: 50 })],
      }),
    );

    expect(amount(node).textContent).toBe("13,000.00 GYD");
    expect(payout(node)!.textContent).toBe("50 Zelle");
    // The currency is smaller and muted; the payout figure keeps the mono treatment.
    const currency = Array.from(amount(node).querySelectorAll("span")).find((span) => span.textContent === "GYD")!;
    expect(currency.className).toContain("text-xs");
    expect(currency.className).toContain("text-muted-foreground");
    expect(payout(node)!.querySelector(".font-panel-mono")!.textContent).toBe("50");
    await act(async () => root.unmount());
  });

  it("shows the same two lines on a completed operation", async () => {
    const { node, root } = await render(
      operation({
        status: "completed",
        isHistory: true,
        completedAt: "2026-11-30T00:00:00Z",
        quotedSourceAmount: 5200,
        quotedDestinationAmount: 20,
        deliveryMethod: "zelle",
        beneficiaries: [beneficiary({ beneficiaryType: "zelle", currency: "USD", amount: 20 })],
      }),
      { role: "owner" },
    );

    expect(amount(node).textContent).toBe("5,200.00 GYD");
    expect(payout(node)!.textContent).toBe("20 Zelle");
    await act(async () => root.unmount());
  });

  it("shows the group total and no amount for a mixed send member", async () => {
    const first = operation({ id: "a", mixedGroupId: "g1", quotedSourceAmount: 7800, beneficiaries: [beneficiary({ id: "a-1" })] });
    const second = operation({
      id: "b",
      mixedGroupId: "g1",
      quotedSourceAmount: 5200,
      beneficiaries: [beneficiary({ id: "b-1" }), beneficiary({ id: "b-2", position: 2 })],
    });
    const { node, root } = await render(first, { mixedMembers: [first, second] });

    expect(amount(node).textContent).toBe("13,000.00 GYD");
    expect(payout(node)!.textContent).toBe(P.cardHeader.mixed.replace("{count}", "3"));
    expect(payout(node)!.textContent).not.toContain("7,800");
    await act(async () => root.unmount());
  });

  it("shows the combo cost and the delivery count for a combo", async () => {
    const { node, root } = await render(
      operation({
        serviceType: "combo",
        comboCostoGyd: 21000,
        beneficiaries: [
          beneficiary({ id: "c-1", beneficiaryType: "combo", amount: 8000, currency: "GYD" }),
          beneficiary({ id: "c-2", beneficiaryType: "combo", position: 2 }),
          beneficiary({ id: "c-3", beneficiaryType: "combo", position: 3 }),
        ],
      }),
    );

    expect(amount(node).textContent).toBe("21,000.00 GYD");
    expect(payout(node)!.textContent).toBe(P.cardHeader.combo.replace("{count}", "3"));
    await act(async () => root.unmount());
  });

  it("keeps the deposit amount on top, never the payout, when the deposit is unknown", async () => {
    const { node, root } = await render(operation({ quotedSourceAmount: null, sourceCurrency: null, quotedDestinationAmount: 50 }));

    expect(amount(node).textContent).toBe(P.amountUnavailable);
    await act(async () => root.unmount());
  });

  it("does not repeat deposit data in the header: no meta line and no TransID", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", depositMethod: "mmg" }), {
      initialReceipts: verifiedReceipts,
    });

    expect(node.querySelector('[data-slot="card-meta"]')).toBeNull();
    expect(header(node).textContent).not.toContain("TransID");
    expect(header(node).textContent).not.toContain("MMG");
    await act(async () => root.unmount());
  });

  it("shows the deposit method and the TransID in the Depósito row, never in the header", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", depositMethod: "mmg" }), {
      initialReceipts: verifiedReceipts,
    });

    // The row summary reads, in order: method, verification state, TransID.
    expect(rowSummary(node, "deposit")).toBe(`MMG · ${formatNumber(60000)} GYD · verified · TransID 9876541234`);
    expect(row(node, "deposit")!.textContent).toContain("MMG");
    expect(row(node, "deposit")!.textContent).toContain("9876541234");
    expect(header(node).textContent).not.toContain("MMG");
    expect(header(node).textContent).not.toContain("9876541234");
    await act(async () => root.unmount());
  });
});

describe("T3 — status is a dot plus its label, on the right of the header", () => {
  it("renders the semantic tone as a dot + label with no tinted pill", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    const label = statusLabel(node, P.status.ready_to_transfer);
    expect(label.className).toContain("text-status-ready");
    expect(label.className).not.toContain("rounded-full");
    expect(label.className).not.toContain("bg-status-ready-soft");
    const dot = label.firstElementChild as HTMLElement;
    expect(dot.className).toContain("rounded-full");
    expect(dot.className).toContain("bg-status-ready");
    expect(follows(amount(node), label)).toBe(true);
    await act(async () => root.unmount());
  });

  it("keeps the status off the card when the group header shows it once", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { completedByGroup: true });

    expect(node.querySelector("article")!.textContent).not.toContain(P.status.ready_to_transfer);
    await act(async () => root.unmount());
  });
});

describe("T3 — card anatomy: header, rows, quiet actions, CTA last", () => {
  const completeLabel = P.completeTransfer.button;
  const primary = (node: Element) => Array.from(node.querySelectorAll("button")).find((b) => b.textContent!.trim() === completeLabel)!;
  const actions = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-actions"]');

  it("orders the header, the three rows, the actions row and the CTA", async () => {
    const { node, root } = await render(operation({ serviceType: "combo", status: "ready_to_transfer" }), { role: "admin" });

    const rows = node.querySelector('[data-slot="summary-rows"]')!;
    expect(follows(header(node), rows)).toBe(true);
    expect(follows(rows, actions(node)!)).toBe(true);
    expect(follows(actions(node)!, primary(node))).toBe(true);
    expect(lastInteractive(node)).toBe(primary(node));
    await act(async () => root.unmount());
  });

  it("lists the rows as Deposit, Deliver to and Details, in that order", async () => {
    const { node, root } = await render(operation({ serviceType: "combo", status: "ready_to_transfer" }), { role: "admin" });

    const names = Array.from(node.querySelectorAll("button[data-row]")).map((b) => b.getAttribute("data-row"));
    expect(names).toEqual(["deposit", "deliver", "details"]);
    await act(async () => root.unmount());
  });

  it("puts a quiet Editar and a labelled Más acciones in the actions row, after the rows", async () => {
    const { node, root } = await render(operation({ status: "deposit_verification" }));

    const row = actions(node)!;
    const buttons = Array.from(row.querySelectorAll("button"));
    expect(buttons.map((b) => b.getAttribute("aria-label"))).toEqual([P.editOperation, P.moreActions]);
    expect(buttons.map((b) => b.textContent!.trim())).toEqual([P.edit, P.moreActions]);
    for (const button of buttons) expect(button.className).toContain("text-xs");
    expect(follows(node.querySelector('[data-slot="summary-rows"]')!, row)).toBe(true);
    await act(async () => root.unmount());
  });

  it("keeps one Más acciones menu, with the destructive item last and separated", async () => {
    const { node, root } = await render(operation({ status: "deposit_verification" }), { role: "owner" });

    await act(async () => node.querySelector<HTMLElement>(`button[aria-label="${P.moreActions}"]`)!.click());
    const items = Array.from(node.querySelectorAll<HTMLElement>("[role=menuitem]"));
    expect(items.map((item) => item.textContent!.trim())).toEqual([
      P.splitDeposit.button,
      P.editSplit.button,
      P.changeStatus,
      P.closing.deleteOperation,
    ]);
    expect(items.at(-1)!.getAttribute("data-variant")).toBe("destructive");
    expect(node.querySelectorAll('[data-slot="card-actions"]')).toHaveLength(1);
    await act(async () => root.unmount());
  });

  it("gives the CTA its outlined mockup shape: full width, 48px, transparent ground, foreground border and text", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    const tokens = primary(node).className.split(/\s+/);
    expect(tokens).toContain("w-full");
    expect(tokens).toContain("h-12");
    expect(tokens).toContain("border-foreground");
    expect(tokens).toContain("bg-transparent");
    expect(tokens).toContain("text-foreground");
    await act(async () => root.unmount());
  });

  it("opens the complete form at the end of the card", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    await act(async () => primary(node).click());

    const form = node.querySelector('[data-testid="complete-transfer-stub"]')!;
    expect(follows(node.querySelector('[data-slot="summary-rows"]')!, form)).toBe(true);
    expect(node.querySelector("article")!.lastElementChild!.contains(form)).toBe(true);
    await act(async () => root.unmount());
  });

  it("keeps the close form above the CTA", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { role: "admin" });

    await act(async () => node.querySelector<HTMLElement>(`button[aria-label="${P.moreActions}"]`)!.click());
    const close = Array.from(node.querySelectorAll<HTMLElement>("[role=menuitem]")).find((el) => el.textContent!.trim() === P.closing.closeWithoutCompleting)!;
    await act(async () => close.click());

    const closing = node.querySelector('[data-testid="closing-stub"]')!;
    expect(follows(node.querySelector('[data-slot="summary-rows"]')!, closing)).toBe(true);
    expect(follows(closing, primary(node))).toBe(true);
    expect(lastInteractive(node)).toBe(primary(node));
    await act(async () => root.unmount());
  });
});

describe("no next-step line or box anywhere", () => {
  const statuses = ["awaiting_deposit", "deposit_verification", "ready_to_transfer", "transferring", "incident", "collecting_information"] as const;

  it.each(statuses)("%s: no box, no line, no label", async (status) => {
    for (const expanded of [true, false]) {
      const { node, root } = await render(operation({ status }), { initialReceipts: receipts({ canVerify: true }), expanded });

      expect(node.querySelector('[data-slot="next-step"]')).toBeNull();
      expect(node.querySelector('[data-slot="next-step-line"]')).toBeNull();
      expect(node.querySelector('[data-slot="next-step-title"]')).toBeNull();
      expect(node.textContent).not.toMatch(/next:|siguiente:/i);
      await act(async () => root.unmount());
    }
  });

  it("removes the next-step copy from both languages", () => {
    for (const messages of [en, es]) {
      expect(messages.Inbox.operationsPanel).not.toHaveProperty("nextStep");
    }
  });
});

describe("body rows", () => {
  it("opens Deposit by itself, with its verify form inside it, when verification is pending", async () => {
    const { node, root } = await render(operation({ status: "deposit_verification" }), { initialReceipts: receipts({ canVerify: true }) });

    expect(row(node, "deposit")!.getAttribute("aria-expanded")).toBe("true");
    expect(panelOf(row(node, "deposit")!).querySelector('[data-testid="deposit-review-stub"]')).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("opens Deliver to by itself when there is no recipient and adding is allowed", async () => {
    const { node, root } = await render(operation({ status: "collecting_information", beneficiariesComplete: false, beneficiaries: [] }));

    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("true");
    const add = Array.from(panelOf(row(node, "deliver")!).querySelectorAll("button")).find((b) => b.getAttribute("aria-label") === P.addBeneficiary)!;
    await act(async () => add.click());

    expect(panelOf(row(node, "deliver")!).querySelector('[data-testid="add-beneficiary-stub"]')).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("summarises the deposit and recipients from the data already loaded", async () => {
    const verified = await render(operation({ status: "ready_to_transfer" }), { initialReceipts: verifiedReceipts });
    expect(rowSummary(verified.node, "deposit")).toBe(`${formatNumber(60000)} GYD · verified · TransID 9876541234`);
    await act(async () => verified.root.unmount());

    const one = await render(operation({ status: "awaiting_deposit" }));
    expect(rowSummary(one.node, "deliver")).toContain("1 card");
    await act(async () => one.root.unmount());
  });

  it("hides Deliver to for a visa and groups the combo cost under Details for an admin", async () => {
    const visa = await render(operation({ serviceType: "visa", beneficiaries: [] }));
    expect(row(visa.node, "deliver")).toBeNull();
    await act(async () => visa.root.unmount());

    const combo = await render(operation({ serviceType: "combo", comboCostoGyd: null }), { role: "admin" });
    expect(row(combo.node, "details")).not.toBeNull();
    expect(panelOf(row(combo.node, "details")!).querySelector('[data-testid="combo-cost-stub"]')).not.toBeNull();
    await act(async () => combo.root.unmount());
  });
});

describe("history cards use the same two-line header", () => {
  it("renders the deposit + payout header and the dot + label status", async () => {
    const { node, root } = await render(
      operation({ status: "completed", isHistory: true, completedAt: "2026-11-30T00:00:00Z" }),
      { role: "owner" },
    );

    expect(header(node)).not.toBeNull();
    expect(amount(node).textContent).toBe("60,000.00 GYD");
    const label = statusLabel(node, P.status.completed);
    expect(label.className).toContain("text-status-success");
    expect(label.className).not.toContain("rounded-full");
    await act(async () => root.unmount());
  });
});
