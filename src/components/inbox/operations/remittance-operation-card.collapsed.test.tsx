// @vitest-environment jsdom
// T9 of the operations panel redesign: a collapsed open card names its next step in one line, the expanded one is lifted,
// and history cards keep today's rendering.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import es from "../../../../messages/es.json";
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

describe("collapsed open card", () => {
  it("names the next step in one line, and shows no next-step box or rows", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }), { expanded: false });

    const line = node.querySelector('[data-slot="next-step-line"]')!;
    expect(line.textContent).toBe("Next: complete the transfer");
    expect(node.querySelector('[data-slot="next-step"]')).toBeNull();
    expect(node.querySelector("button[data-row]")).toBeNull();
    await act(async () => root.unmount());
  });

  it("reads \"Siguiente: <action in lower case>\" in Spanish, with no \"paso\"", () => {
    const nextStep = es.Inbox.operationsPanel.nextStep;
    const line = nextStep.line.replace("{title}", nextStep.complete.title.toLowerCase());
    expect(line).toBe("Siguiente: completar la transferencia");
    expect(line).not.toContain("paso");
  });

  it.each([
    ["awaiting_deposit", "Next: waiting for the deposit"],
    ["transferring", "Next: transferring"],
    ["incident", "Next: incident"],
    ["deposit_verification", "Next: verify the deposit"],
  ] as const)("names the step of a collapsed %s card", async (status, line) => {
    const { node, root } = await render(operation({ status }), { expanded: false });

    expect(node.querySelector('[data-slot="next-step-line"]')!.textContent).toBe(line);
    await act(async () => root.unmount());
  });

  it("names the step of a collapsed card still collecting information", async () => {
    const { node, root } = await render(operation({ status: "collecting_information", beneficiariesComplete: false }), { expanded: false });

    expect(node.querySelector('[data-slot="next-step-line"]')!.textContent).toBe("Next: collecting information");
    await act(async () => root.unmount());
  });

  it("names the step from the data the panel prefetched (missing recipient data)", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", beneficiariesComplete: false }), { expanded: false });

    expect(node.querySelector('[data-slot="next-step-line"]')!.textContent).toBe("Next: complete the delivery details");
    await act(async () => root.unmount());
  });

  it("is a muted line, never shown on an expanded card", async () => {
    const collapsed = await render(operation({ status: "ready_to_transfer" }), { expanded: false });
    expect(collapsed.node.querySelector('[data-slot="next-step-line"]')!.className).toContain("text-muted-foreground");
    await act(async () => collapsed.root.unmount());

    const open = await render(operation({ status: "ready_to_transfer" }));
    expect(open.node.querySelector('[data-slot="next-step-line"]')).toBeNull();
    await act(async () => open.root.unmount());
  });

  it("says nothing for a step that does not exist", async () => {
    const { node, root } = await render(operation({ status: "completed" }), { expanded: false });

    expect(node.querySelector('[data-slot="next-step-line"]')).toBeNull();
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

describe("history cards keep today's rendering", () => {
  const history = () => operation({ status: "completed", isHistory: true, completedAt: "2026-09-15T00:00:00Z" });

  for (const expanded of [true, false]) {
    it(`has none of the new structure (expanded: ${expanded})`, async () => {
      const { node, root } = await render(history(), { expanded, role: "owner" });

      expect(node.querySelector('[data-slot="next-step"]')).toBeNull();
      expect(node.querySelector('[data-slot="next-step-line"]')).toBeNull();
      expect(node.querySelector("button[data-row]")).toBeNull();
      expect(node.querySelector('[data-slot="card-meta"]')).toBeNull();
      expect(node.querySelector('[data-slot="card-header"]')).toBeNull();
      // Token match: the history card keeps its own `dark:bg-card-2`, which is not the lifted look.
      expect(node.querySelector("article")!.className.split(/\s+/)).not.toContain("bg-card-2");
      await act(async () => root.unmount());
    });
  }

  it("a closed operation that is not in history also keeps the old layout", async () => {
    const { node, root } = await render(operation({ status: "completed", isHistory: false }), { role: "owner" });

    expect(node.querySelector('[data-slot="next-step"]')).toBeNull();
    expect(node.querySelector("button[data-row]")).toBeNull();
    await act(async () => root.unmount());
  });
});
