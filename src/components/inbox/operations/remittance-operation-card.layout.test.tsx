// @vitest-environment jsdom
// T10 of the operations panel redesign (match the approved mockup): the open card has a one-line header with the
// destination amount, a meta line, the chip, collapsible rows, and its primary action at the END of the card. There is
// no "Next step" box anywhere.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import es from "../../../../messages/es.json";
import { formatNumber } from "@/lib/format-number";
import { operation, panelOf, receipts, render, row, verifiedReceipts } from "./card-layout-test-helpers";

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
const lastInteractive = (node: Element) => Array.from(node.querySelector("article")!.querySelectorAll<HTMLElement>(INTERACTIVE)).at(-1)!;
const follows = (a: Element, b: Element) => Boolean(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING);

describe("header, line 1: one line with the destination amount", () => {
  it("shows source and destination amounts on one line that never wraps", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", quotedSourceAmount: 45000, quotedDestinationAmount: 24300 }));

    const line = amount(node);
    expect(line.textContent).toBe(`${formatNumber(45000)} GYD → ${formatNumber(24300)} CUP`);
    const tokens = line.className.split(/\s+/);
    expect(tokens).toContain("whitespace-nowrap");
    expect(tokens).toContain("min-w-0");
    expect(tokens).toContain("flex-1");
    expect(tokens).not.toContain("flex-wrap");
    await act(async () => root.unmount());
  });

  it("sets the source in mono semibold 16px and the destination muted and regular", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", quotedDestinationAmount: 24300 }));

    const line = amount(node);
    expect(line.className.split(/\s+/)).toContain("text-base");
    expect(line.className.split(/\s+/)).toContain("font-semibold");
    expect(line.querySelector(".font-panel-mono")!.textContent).toBe(`${formatNumber(60000)} GYD`);
    const destination = Array.from(line.querySelectorAll("span")).find((span) => span.textContent === `${formatNumber(24300)} CUP`)!;
    expect(destination.className).toContain("font-normal");
    expect(destination.className).toContain("text-muted-foreground");
    await act(async () => root.unmount());
  });

  it("falls back to the currency alone, never an empty arrow, when the destination amount is null", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", quotedDestinationAmount: null }));

    expect(amount(node).textContent).toBe(`${formatNumber(60000)} GYD → CUP`);
    await act(async () => root.unmount());
  });

  it("keeps the service label for a destination that is not a plain currency", async () => {
    const { node, root } = await render(operation({ serviceType: "recarga", quotedDestinationAmount: 500 }));

    expect(amount(node).textContent).not.toContain(formatNumber(500));
    await act(async () => root.unmount());
  });

  it("is also one line on the collapsed card", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", quotedDestinationAmount: 24300 }), { expanded: false });

    expect(amount(node).textContent).toBe(`${formatNumber(60000)} GYD → ${formatNumber(24300)} CUP`);
    expect(amount(node).className.split(/\s+/)).toContain("whitespace-nowrap");
    await act(async () => root.unmount());
  });
});

describe("header, line 2: the meta line", () => {
  const meta = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-meta"]');

  it("joins the deposit method and the verified TransID with a dot", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", depositMethod: "mmg" }), { initialReceipts: verifiedReceipts });

    expect(meta(node)!.textContent).toBe(`${P.depositMethod}: MMG · TransID …1234 · verified`);
    await act(async () => root.unmount());
  });

  it("is a single muted mono 12px line", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", depositMethod: "mmg" }));

    const tokens = meta(node)!.className.split(/\s+/);
    expect(tokens).toEqual(expect.arrayContaining(["font-panel-mono", "text-xs", "text-muted-foreground", "whitespace-nowrap"]));
    expect(tokens).not.toContain("flex-wrap");
    await act(async () => root.unmount());
  });

  it("omits the missing part: method alone, or verified alone", async () => {
    const methodOnly = await render(operation({ status: "awaiting_deposit", depositMethod: "mmg" }));
    expect(meta(methodOnly.node)!.textContent).toBe(`${P.depositMethod}: MMG`);
    await act(async () => methodOnly.root.unmount());

    const verifiedOnly = await render(operation({ status: "ready_to_transfer", depositMethod: null }), { initialReceipts: verifiedReceipts });
    expect(meta(verifiedOnly.node)!.textContent).toBe("TransID …1234 · verified");
    await act(async () => verifiedOnly.root.unmount());
  });

  it("is absent when there is neither a method nor a verified deposit", async () => {
    const { node, root } = await render(operation({ status: "awaiting_deposit", depositMethod: null }));

    expect(meta(node)).toBeNull();
    await act(async () => root.unmount());
  });
});

describe("header, line 3 and the right side", () => {
  it("renders the status chip at 12px or more, left-aligned under the meta line", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", depositMethod: "mmg" }));

    const chip = Array.from(node.querySelectorAll("span")).find((span) => span.textContent === P.status.ready_to_transfer)!;
    expect(chip.className.split(/\s+/)).toContain("text-xs");
    expect(chip.className).not.toContain("text-[11px]");
    const meta = node.querySelector('[data-slot="card-meta"]')!;
    expect(follows(meta, chip)).toBe(true);
    await act(async () => root.unmount());
  });

  it("keeps only the amount and the chevron on the header line", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    const labels = Array.from(header(node).querySelectorAll("button")).map((b) => b.getAttribute("aria-label"));
    expect(labels.filter(Boolean)).toEqual([P.collapse]);
    // The amount block is the toggle, and the chevron sits right after it.
    expect(header(node).firstElementChild!.getAttribute("aria-expanded")).toBe("true");
    await act(async () => root.unmount());
  });

  it("puts More actions and Pencil on a row of their own above the header", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    const row = node.querySelector<HTMLElement>('[data-slot="card-actions"]')!;
    expect(row).not.toBeNull();
    const labels = Array.from(row.querySelectorAll("button")).map((b) => b.getAttribute("aria-label"));
    expect(labels).toEqual([P.moreActions, P.editOperation]);
    expect(row.textContent).toBe("");
    expect(follows(row, header(node))).toBe(true);
    await act(async () => root.unmount());
  });

  it("drops the actions row when the card is collapsed", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { expanded: false });

    expect(node.querySelector('[data-slot="card-actions"]')).toBeNull();
    await act(async () => root.unmount());
  });

  it("makes the chevron an icon-only 36px button that names the action", async () => {
    const open = await render(operation({ status: "ready_to_transfer" }));
    const collapse = open.node.querySelector<HTMLButtonElement>(`button[aria-label="${P.collapse}"]`)!;
    expect(collapse.textContent).toBe("");
    expect(collapse.className.split(/\s+/)).toContain("size-9");
    await act(async () => open.root.unmount());

    const closed = await render(operation({ status: "ready_to_transfer" }), { expanded: false });
    expect(closed.node.querySelector(`button[aria-label="${P.expand}"]`)).not.toBeNull();
    expect(closed.node.querySelector(`button[aria-label="${P.collapse}"]`)).toBeNull();
    await act(async () => closed.root.unmount());
  });

  it("toggles the card from the chevron, and the chevron is last in the header", async () => {
    const onToggle = vi.fn();
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { expanded: false, onToggle });

    const buttons = Array.from(header(node).querySelectorAll("button"));
    expect(buttons.at(-1)!.getAttribute("aria-label")).toBe(P.expand);
    await act(async () => buttons.at(-1)!.click());
    expect(onToggle).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("gives a viewer only the chevron", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { canEdit: false, role: "viewer" });

    const labels = Array.from(header(node).querySelectorAll("button")).map((b) => b.getAttribute("aria-label"));
    expect(labels.filter(Boolean)).toEqual([P.collapse]);
    expect(node.querySelector('[data-slot="card-actions"]')).toBeNull();
    await act(async () => root.unmount());
  });
});

describe("no next-step box anywhere", () => {
  const statuses = ["awaiting_deposit", "deposit_verification", "ready_to_transfer", "transferring", "incident", "collecting_information"] as const;

  it.each(statuses)("%s: no box, no label, no step title or sentence", async (status) => {
    const { node, root } = await render(operation({ status }), { initialReceipts: receipts({ canVerify: true }) });

    expect(node.querySelector('[data-slot="next-step"]')).toBeNull();
    expect(node.querySelector('[data-slot="next-step-title"]')).toBeNull();
    expect(node.textContent).not.toMatch(/next step/i);
    expect(node.textContent).not.toContain("Complete the transfer");
    await act(async () => root.unmount());
  });

  it("has no next-step strings left in either language", () => {
    for (const messages of [en, es]) {
      const text = JSON.stringify(messages.Inbox.operationsPanel);
      expect(text).not.toMatch(/next step|siguiente paso/i);
      expect(JSON.stringify(messages.Inbox.operationsPanel.nextStep)).not.toContain("sentence");
    }
  });
});

describe("body rows", () => {
  it("lists Deposit, Deliver to and Details in that order", async () => {
    const { node, root } = await render(operation({ serviceType: "combo", status: "ready_to_transfer" }), { role: "admin" });

    const names = Array.from(node.querySelectorAll("button[data-row]")).map((b) => b.getAttribute("data-row"));
    expect(names).toEqual(["deposit", "deliver", "details"]);
    await act(async () => root.unmount());
  });

  it("opens Deposit by itself, with its verify form inside it, when verification is pending", async () => {
    const { node, root } = await render(operation({ status: "deposit_verification" }), { initialReceipts: receipts({ canVerify: true }) });

    expect(row(node, "deposit")!.getAttribute("aria-expanded")).toBe("true");
    expect(panelOf(row(node, "deposit")!).querySelector('[data-testid="deposit-review-stub"]')).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("opens Deliver to by itself when there is no recipient and adding is allowed, and the add form opens inside it", async () => {
    const { node, root } = await render(operation({ status: "collecting_information", beneficiariesComplete: false, beneficiaries: [] }));

    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("true");
    const add = Array.from(panelOf(row(node, "deliver")!).querySelectorAll("button")).find((b) => b.getAttribute("aria-label") === P.addBeneficiary)!;
    await act(async () => add.click());

    expect(panelOf(row(node, "deliver")!).querySelector('[data-testid="add-beneficiary-stub"]')).not.toBeNull();
    expect(document.querySelectorAll('[data-testid="add-beneficiary-stub"]')).toHaveLength(1);
    await act(async () => root.unmount());
  });

  it("does not auto-open Deliver to for a viewer who cannot add", async () => {
    const { node, root } = await render(operation({ status: "collecting_information", beneficiariesComplete: false, beneficiaries: [] }), { canEdit: false, role: "viewer" });

    expect(row(node, "deliver")!.getAttribute("aria-expanded")).toBe("false");
    await act(async () => root.unmount());
  });
});

describe("primary action at the end of the card", () => {
  const completeLabel = P.completeTransfer.button;
  const primary = (node: Element) => Array.from(node.querySelectorAll("button")).find((b) => b.textContent!.trim() === completeLabel)!;

  it("is the last interactive element, after every row, full width and 44px", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    expect(lastInteractive(node)).toBe(primary(node));
    const rows = node.querySelector('[data-slot="summary-rows"]')!;
    expect(follows(rows, primary(node))).toBe(true);
    const tokens = primary(node).className.split(/\s+/);
    expect(tokens).toContain("w-full");
    expect(tokens).toContain("h-11");
    await act(async () => root.unmount());
  });

  it("opens its form at the end of the card, after the last row", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    await act(async () => primary(node).click());

    const form = node.querySelector('[data-testid="complete-transfer-stub"]')!;
    expect(follows(node.querySelector('[data-slot="summary-rows"]')!, form)).toBe(true);
    expect(node.querySelector("article")!.lastElementChild!.contains(form)).toBe(true);
    await act(async () => root.unmount());
  });

  it("stays last when the admin opens Close without completing: that form renders above it", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { role: "admin" });

    await act(async () => node.querySelector<HTMLElement>(`button[aria-label="${P.moreActions}"]`)!.click());
    const close = Array.from(node.querySelectorAll<HTMLElement>("[role=menuitem]")).find((el) => el.textContent!.trim() === P.closing.closeWithoutCompleting)!;
    await act(async () => close.click());

    const closing = node.querySelector('[data-testid="closing-stub"]');
    expect(closing).not.toBeNull();
    expect(follows(node.querySelector('[data-slot="summary-rows"]')!, closing!)).toBe(true);
    expect(follows(closing!, primary(node))).toBe(true);
    expect(lastInteractive(node)).toBe(primary(node));
    await act(async () => root.unmount());
  });

  it("shows no button to a viewer and none outside the status that allows it", async () => {
    const viewer = await render(operation({ status: "ready_to_transfer" }), { canEdit: false, role: "viewer" });
    expect(primary(viewer.node)).toBeUndefined();
    await act(async () => viewer.root.unmount());

    const other = await render(operation({ status: "awaiting_deposit" }));
    expect(primary(other.node)).toBeUndefined();
    await act(async () => other.root.unmount());

    const grouped = await render(operation({ status: "ready_to_transfer" }), { completedByGroup: true });
    expect(primary(grouped.node)).toBeUndefined();
    await act(async () => grouped.root.unmount());
  });
});

describe("history cards keep today's rendering", () => {
  it("renders none of the new header, and keeps the chevron inside the toggle", async () => {
    const { node, root } = await render(operation({ status: "completed", isHistory: true, completedAt: "2026-09-15T00:00:00Z" }), { role: "owner" });

    expect(node.querySelector('[data-slot="card-meta"]')).toBeNull();
    expect(node.querySelector('[data-slot="card-header"]')).toBeNull();
    expect(node.querySelector('[data-slot="card-amount"]')).toBeNull();
    expect(node.querySelector(`button[aria-label="${P.collapse}"]`)).toBeNull();
    expect(node.querySelector("article button[aria-expanded]")!.querySelector("svg")).not.toBeNull();
    const chip = Array.from(node.querySelectorAll("span")).find((span) => span.textContent === P.status.completed)!;
    expect(chip.className).toContain("text-[11px]");
    await act(async () => root.unmount());
  });
});
