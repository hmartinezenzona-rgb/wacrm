// @vitest-environment jsdom
// T7 of the operations panel redesign: the open card leads with a "Next step" box under the status chip: one title and one
// action for the effective status, relocated from controls that already exist (no new behaviour).

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import type { RemittanceOperationRead } from "@/lib/remittance-operations/types";
import { beneficiary, box, boxButton, boxTitle, boxButtons, operation, receipts, render, verifiedReceipts, type RenderOptions } from "./card-next-step-test-helpers";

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

describe("next-step box: one title and one action per effective status", () => {
  const t = en.Inbox.operationsPanel.nextStep;

  type Case = {
    name: string;
    op: () => RemittanceOperationRead;
    options?: RenderOptions;
    title: string;
    buttons: string[];
  };
  const cases: Case[] = [
    {
      name: "interactive verification hosts the existing verify box",
      op: () => operation({ status: "deposit_verification" }),
      options: { initialReceipts: receipts({ canVerify: true }) },
      title: t.verify.title,
      buttons: [],
    },
    {
      name: "ready to transfer offers the complete button",
      op: () => operation({ status: "ready_to_transfer" }),
      title: t.complete.title,
      buttons: [en.Inbox.operationsPanel.completeTransfer.button],
    },
    {
      name: "a viewer sees the same step with no button",
      op: () => operation({ status: "ready_to_transfer" }),
      options: { canEdit: false, role: "viewer" },
      title: t.complete.title,
      buttons: [],
    },
    {
      name: "missing data with one recipient offers the edit action",
      op: () => operation({ status: "ready_to_transfer", beneficiariesComplete: false }),
      title: t.completeData.title,
      buttons: [t.completeDataAction],
    },
    {
      name: "missing data with two recipients has no button",
      op: () => operation({ status: "ready_to_transfer", beneficiariesComplete: false, beneficiaries: [beneficiary(), beneficiary({ id: "ben-2", position: 2 })] }),
      title: t.completeData.title,
      buttons: [],
    },
    {
      name: "missing data for a viewer has no button",
      op: () => operation({ status: "ready_to_transfer", beneficiariesComplete: false }),
      options: { canEdit: false, role: "viewer" },
      title: t.completeData.title,
      buttons: [],
    },
    {
      name: "no recipient yet offers to add one",
      op: () => operation({ status: "collecting_information", beneficiariesComplete: false, beneficiaries: [] }),
      title: t.addBeneficiary.title,
      buttons: [t.addBeneficiaryAction],
    },
    {
      name: "no recipient yet, for a viewer: no button",
      op: () => operation({ status: "collecting_information", beneficiariesComplete: false, beneficiaries: [] }),
      options: { canEdit: false, role: "viewer" },
      title: t.collecting.title,
      buttons: [],
    },
    {
      name: "waiting for the deposit offers to attach the chat receipt",
      op: () => operation({ status: "awaiting_deposit" }),
      title: t.awaitingDeposit.title,
      buttons: [],
    },
    {
      name: "collecting information with recipients has no button",
      op: () => operation({ status: "collecting_information", beneficiariesComplete: false }),
      title: t.collecting.title,
      buttons: [],
    },
    {
      name: "transferring has no button",
      op: () => operation({ status: "transferring" }),
      title: t.transferring.title,
      buttons: [],
    },
    {
      name: "a member the group completes",
      op: () => operation({ status: "ready_to_transfer" }),
      options: { completedByGroup: true },
      title: t.group.title,
      buttons: [],
    },
    {
      name: "an incident without verification",
      op: () => operation({ status: "incident" }),
      title: t.incident.title,
      buttons: [],
    },
  ];

  it.each(cases)("$name", async ({ op, options, title, buttons }) => {
    const { node, root } = await render(op(), options);

    expect(box(node)).not.toBeNull();
    expect(boxTitle(node)).toBe(title);
    expect(boxButtons(node)).toEqual(buttons);
    expect(box(node)!.textContent).toContain(t.label);
    await act(async () => root.unmount());
  });

  it("gives the verify case a host for the existing box, and the awaiting-deposit case one for the attach action", async () => {
    const verify = await render(operation({ status: "deposit_verification" }), { initialReceipts: receipts({ canVerify: true }) });
    expect(box(verify.node)!.querySelector('[data-slot="next-step-host"]')).not.toBeNull();
    expect(verify.node.querySelector('[data-testid="deposit-review-stub"]')!.getAttribute("data-has-host")).toBe("true");
    await act(async () => verify.root.unmount());

    const awaiting = await render(operation({ status: "awaiting_deposit" }));
    expect(box(awaiting.node)!.querySelector('[data-slot="next-step-host"]')).not.toBeNull();
    await act(async () => awaiting.root.unmount());

    const viewer = await render(operation({ status: "awaiting_deposit" }), { canEdit: false, role: "viewer" });
    expect(box(viewer.node)!.querySelector('[data-slot="next-step-host"]')).toBeNull();
    await act(async () => viewer.root.unmount());
  });

  it("opens the complete form inside the box", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    await act(async () => boxButton(node, en.Inbox.operationsPanel.completeTransfer.button).click());

    expect(box(node)!.querySelector('[data-testid="complete-transfer-stub"]')).not.toBeNull();
    expect(box(node)!.textContent).not.toContain(en.Inbox.operationsPanel.completeTransfer.button);
    await act(async () => root.unmount());
  });

  it("opens the add form inside the box", async () => {
    const { node, root } = await render(operation({ status: "collecting_information", beneficiariesComplete: false, beneficiaries: [] }));

    await act(async () => boxButton(node, t.addBeneficiaryAction).click());

    expect(box(node)!.querySelector('[data-testid="add-beneficiary-stub"]')).not.toBeNull();
    expect(document.querySelectorAll('[data-testid="add-beneficiary-stub"]')).toHaveLength(1);
    await act(async () => root.unmount());
  });
});


describe("header of the open card", () => {
  it("shows the verified TransID on the meta line of the expanded card", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer", depositMethod: "mmg" }), { initialReceipts: verifiedReceipts });

    expect(node.querySelector('[data-slot="card-meta"]')!.textContent).toContain("TransID …1234 · verified");
    await act(async () => root.unmount());
  });

  it("leaves the meta line without a TransID when no deposit is verified", async () => {
    const { node, root } = await render(operation({ status: "awaiting_deposit", depositMethod: "mmg" }));

    expect(node.querySelector('[data-slot="card-meta"]')!.textContent).not.toContain("TransID");
    await act(async () => root.unmount());
  });

  it("puts the Pencil and More actions menu in the header row", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    const header = node.querySelector('[data-slot="card-header"]')!;
    expect(header.querySelector(`button[aria-label="${en.Inbox.operationsPanel.editOperation}"]`)).not.toBeNull();
    expect(header.querySelector(`button[aria-label="${en.Inbox.operationsPanel.moreActions}"]`)).not.toBeNull();
    await act(async () => root.unmount());
  });

  it("shows the amount in the mono face", async () => {
    const { node, root } = await render(operation({ status: "ready_to_transfer" }));

    expect(node.querySelector('[data-slot="card-header"] .font-panel-mono')!.textContent).toContain("GYD");
    await act(async () => root.unmount());
  });
});

describe("history cards have no next-step box", () => {
  it("renders none of the new header or box", async () => {
    const { node, root } = await render(operation({ status: "completed", isHistory: true, completedAt: "2026-09-15T00:00:00Z" }), { role: "owner" });

    expect(box(node)).toBeNull();
    expect(node.querySelector('[data-slot="card-meta"]')).toBeNull();
    expect(node.querySelector('[data-slot="card-header"]')).toBeNull();
    await act(async () => root.unmount());
  });
});
