// Shared builders for the card tests of the redesigned open card (next-step box, summary rows, collapsed line).
// The vi.mock calls stay in each test file: they are hoisted per file.
import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { vi } from "vitest";
import type {
  OperationReceiptsRead,
  RemittanceBeneficiaryRead,
  RemittanceOperationRead,
} from "@/lib/remittance-operations/types";

export function operation(overrides: Partial<RemittanceOperationRead> = {}): RemittanceOperationRead {
  return {
    id: "op-1",
    status: "awaiting_deposit",
    serviceType: "remesa",
    sourceCurrency: "GYD",
    destinationCurrency: "CUP",
    deliveryMethod: null,
    depositMethod: null,
    quotedSourceAmount: 60000,
    quotedDestinationAmount: null,
    quotedDestinationRate: null,
    quotedDestinationOrigin: null,
    adminLockedFields: {},
    createdAt: "2026-09-14T00:00:00Z",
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

export function beneficiary(overrides: Partial<RemittanceBeneficiaryRead> = {}): RemittanceBeneficiaryRead {
  return {
    id: "ben-1",
    beneficiaryType: "cuban_card",
    name: null,
    cardNumber: "9205123412349412",
    phone: null,
    zelleAccount: null,
    deliveryMethod: null,
    amount: 32400,
    amountOrigin: null,
    currency: "CUP",
    position: 1,
    address: null,
    reference: null,
    contactPhone: null,
    idPhotoWamid: null,
    idPhotoUrl: null,
    ...overrides,
  };
}

export function receipts(overrides: Partial<OperationReceiptsRead> = {}): OperationReceiptsRead {
  return {
    operationId: "op-1",
    status: "deposit_verification",
    dealId: null,
    canVerify: false,
    objetivo: 60000,
    depositado: 60000,
    saldo: 0,
    moneda: "GYD",
    receipts: [],
    consumedDeposits: [],
    ...overrides,
  };
}

export const verifiedReceipts = receipts({
  status: "ready_to_transfer",
  receipts: [
    { compId: "c1", messageId: null, mediaUrl: null, receivedAt: null, declaredAmount: 60000, declaredCurrency: "GYD", declaredRef: "9876541234", matchedDeposit: { transId: "9876541234", amount: 60000, currency: "GYD", receivedAt: null, consumedAt: null } },
  ],
});

export interface RenderOptions {
  canEdit?: boolean;
  role?: "owner" | "admin" | "agent" | "viewer" | null;
  expanded?: boolean;
  initialReceipts?: OperationReceiptsRead;
  completedByGroup?: boolean;
  otherOpenOperations?: { id: string; label: string }[];
}

export async function render(op: RemittanceOperationRead, options: RenderOptions = {}) {
  const { RemittanceOperationCard } = await import("./remittance-operation-card");
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () =>
    root.render(
      <RemittanceOperationCard
        operation={op}
        canEdit={options.canEdit ?? true}
        role={options.role ?? "agent"}
        otherOpenOperations={options.otherOpenOperations ?? []}
        onChanged={vi.fn()}
        expanded={options.expanded ?? true}
        onToggle={vi.fn()}
        conversationId="conv-1"
        initialReceipts={options.initialReceipts}
        completedByGroup={options.completedByGroup}
      />,
    ),
  );
  return { node, root };
}


export const box = (node: Element) => node.querySelector<HTMLElement>('[data-slot="next-step"]');
export const boxTitle = (node: Element) => box(node)?.querySelector('[data-slot="next-step-title"]')?.textContent ?? null;
export const boxButtons = (node: Element) => Array.from(box(node)?.querySelectorAll("button") ?? []).map((b) => b.textContent!.trim());
export const row = (node: Element, name: "deposit" | "deliver" | "details") => node.querySelector<HTMLButtonElement>(`button[data-row="${name}"]`);
export const panelOf = (button: HTMLElement) => document.getElementById(button.getAttribute("aria-controls")!)!;
export const rowSummary = (node: Element, name: "deposit" | "deliver" | "details") => row(node, name)?.querySelector('[data-slot="row-summary"]')?.textContent ?? null;
export const boxButton = (node: Element, label: string) => Array.from(box(node)?.querySelectorAll("button") ?? []).find((b) => b.textContent!.trim() === label)!;
