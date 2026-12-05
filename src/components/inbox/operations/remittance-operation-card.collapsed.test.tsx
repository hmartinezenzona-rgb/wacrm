// @vitest-environment jsdom
// T2 + T3 of the operations panel redesign: a collapsed open card still shows the deposit + payout header, its status
// dot + label and a chevron, with no rows, no actions and no next-step line. History cards keep the same header.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import { formatNumber } from "@/lib/format-number";
import { operation, render } from "./card-layout-test-helpers";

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

const P = en.Inbox.operationsPanel;
const amount = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-amount"]')!;
const payout = (node: Element) => node.querySelector<HTMLElement>('[data-slot="card-payout"]');

describe("collapsed open card", () => {
  it("shows the deposit + payout header, the status and a chevron, with no rows or next-step line", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { expanded: false });

    expect(amount(node).textContent).toBe(`${formatNumber(60000)} GYD`);
    expect(payout(node)!.textContent).toBe("CUP");
    expect(node.textContent).toContain(P.status.ready_to_transfer);
    expect(node.querySelector(`button[aria-label="${P.expand}"]`)).not.toBeNull();
    expect(node.querySelector("button[data-row]")).toBeNull();
    expect(node.querySelector('[data-slot="card-actions"]')).toBeNull();
    expect(node.querySelector('[data-slot="next-step-line"]')).toBeNull();
    await act(async () => root.unmount());
  });

  it("toggles from the header and from the chevron", async () => {
    const onToggle = vi.fn();
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { expanded: false, onToggle });

    const toggle = node.querySelector<HTMLElement>('button[aria-expanded]:not([aria-haspopup])')!;
    expect(toggle.textContent).toContain(`${formatNumber(60000)} GYD`);
    await act(async () => toggle.click());
    expect(onToggle).toHaveBeenCalledTimes(1);
    await act(async () => node.querySelector<HTMLElement>(`button[aria-label="${P.expand}"]`)!.click());
    expect(onToggle).toHaveBeenCalledTimes(2);
    await act(async () => root.unmount());
  });

  it("is flat while the expanded card is lifted", async () => {
    const tokens = (node: Element) => node.querySelector("article")!.className.split(/\s+/);

    const open = await render(operation({ status: "ready_to_transfer" }));
    expect(tokens(open.node)).toContain("bg-card-2");
    expect(tokens(open.node)).toContain("shadow-lg");
    expect(tokens(open.node)).toContain("border-primary/40");
    await act(async () => open.root.unmount());

    const flat = await render(operation({ status: "ready_to_transfer" }), { expanded: false });
    expect(tokens(flat.node)).not.toContain("bg-card-2");
    expect(tokens(flat.node).some((token) => token.includes("shadow"))).toBe(false);
    expect(tokens(flat.node)).toContain("border-border");
    await act(async () => flat.root.unmount());
  });
});

describe("history cards keep the same header", () => {
  const history = () => operation({ status: "completed", isHistory: true, completedAt: "2026-09-15T00:00:00Z" });

  for (const expanded of [true, false]) {
    it(`renders the deposit + payout header (expanded: ${expanded})`, async () => {
      const { node, root } = await render(history(), { expanded, role: "owner" });

      expect(amount(node).textContent).toBe(`${formatNumber(60000)} GYD`);
      expect(node.textContent).toContain(P.status.completed);
      expect(node.querySelector('[data-slot="next-step-line"]')).toBeNull();
      expect(node.querySelector('[data-slot="card-meta"]')).toBeNull();
      // Token match: the history card keeps its own `dark:bg-card-2`, which is not the lifted look.
      expect(node.querySelector("article")!.className.split(/\s+/)).not.toContain("bg-card-2");
      await act(async () => root.unmount());
    });
  }

  it("a closed operation that is not in history also uses the new header", async () => {
    const { node, root } = await render(operation({ status: "completed", isHistory: false }), { role: "owner" });

    expect(amount(node).textContent).toBe(`${formatNumber(60000)} GYD`);
    expect(node.querySelector('[data-slot="next-step-line"]')).toBeNull();
    await act(async () => root.unmount());
  });
});
