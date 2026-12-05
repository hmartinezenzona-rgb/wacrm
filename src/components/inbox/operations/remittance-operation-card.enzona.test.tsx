// @vitest-environment jsdom
// T7 (option B): the "Transferir por EnZona" block lives in the operation card, directly above the complete-transfer
// CTA, so an admin sees it as soon as the operation is expanded — before opening the complete-transfer form. The
// capture it produces still reaches that form, as an initial draft for the right beneficiary.

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import type { DeliveryProofDraft } from "@/lib/pipelines/delivery-proof";
import type { EnzonaAttemptView } from "@/lib/enzona/panel-commands";
import type { RemittanceBeneficiaryRead, RemittanceOperationRead } from "@/lib/remittance-operations/types";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("next-intl", () => ({
  useTranslations: (namespace: string) => {
    const node = namespace
      .split(".")
      .reduce((acc: Record<string, unknown>, part) => acc[part] as Record<string, unknown>, en as unknown as Record<string, unknown>);
    return (key: string, params?: Record<string, unknown>) => {
      const raw = key.split(".").reduce((acc: unknown, part) => (acc as Record<string, unknown>)[part], node) as string;
      if (!params) return raw;
      return Object.entries(params).reduce((acc, [k, v]) => acc.replace(`{${k}}`, String(v)), raw);
    };
  },
}));

vi.mock("@/components/ui/dropdown-menu", () => import("./test-menu-double"));

// The block gates itself on the account role.
const auth = vi.hoisted(() => ({ accountRole: "admin" as string | null, profileLoading: false }));
vi.mock("@/hooks/use-auth", () => ({ useAuth: () => auth }));

const listAttempts = vi.hoisted(() => vi.fn());
const fetchCaptureFile = vi.hoisted(() => vi.fn());
const transferBeneficiary = vi.hoisted(() => vi.fn());
const verifyBeneficiary = vi.hoisted(() => vi.fn());
const captureOperation = vi.hoisted(() => vi.fn());
vi.mock("@/lib/enzona/panel-commands", () => ({
  listAttempts: async (...args: unknown[]) => {
    const rows = await listAttempts(...args);
    return rows === null ? null : { attempts: rows, mode: "enviar" };
  },
  transferBeneficiary: (...args: unknown[]) => transferBeneficiary(...args),
  verifyBeneficiary: (...args: unknown[]) => verifyBeneficiary(...args),
  captureOperation: (...args: unknown[]) => captureOperation(...args),
  fetchCaptureFile: (...args: unknown[]) => fetchCaptureFile(...args),
}));

vi.mock("@/lib/remittance-operations/commands", () => ({
  fetchCalculatorRates: vi.fn().mockResolvedValue(null),
  corregirOperacion: vi.fn(),
  corregirBeneficiario: vi.fn(),
  reasignarBeneficiario: vi.fn(),
  quitarBeneficiario: vi.fn(),
  cambiarEstado: vi.fn(),
  agregarBeneficiario: vi.fn(),
}));

vi.mock("./beneficiary-add-control", () => ({ BeneficiaryAddControl: () => null }));
vi.mock("./cup-plan-block", () => ({ CupPlanBlock: () => <div data-testid="cup-plan-stub" /> }));
vi.mock("./combo-cost-field", () => ({ ComboCostField: () => null }));
vi.mock("./deposit-review-container", () => ({ DepositReviewContainer: () => <div data-testid="deposit-review-stub" /> }));

// The container is stubbed: this file asserts what the card hands it. The container's own merge is covered by
// complete-transfer-container.enzona.test.tsx.
const containerCalls = vi.hoisted(() => [] as Record<string, unknown>[]);
vi.mock("./complete-transfer-container", () => ({
  CompleteTransferContainer: (props: Record<string, unknown>) => {
    containerCalls.push(props);
    return <div data-testid="complete-transfer-stub" />;
  },
}));

const P = en.Inbox.operationsPanel;
const E = en.Inbox.operationsPanel.enzona;

function pngFile(): File {
  const data = new Uint8Array(64);
  data.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
  return { type: "image/png", size: data.byteLength, name: "enzona-capture.png", arrayBuffer: async () => data.buffer.slice(0) } as unknown as File;
}

const attempt = (beneficiary_id: string): EnzonaAttemptView => ({
  beneficiary_id,
  state: "sent",
  error_code: null,
  capture_state: "ok",
  capture_path: `account-a/enzona/${beneficiary_id}.png`,
  destination_last4: "9412",
  amount: 100,
  currency: "CUP",
  service: "cuban_card",
  created_at: "2026-12-04T12:00:00.000Z",
  updated_at: "2026-12-04T12:02:05.000Z",
});

function beneficiary(overrides: Partial<RemittanceBeneficiaryRead> = {}): RemittanceBeneficiaryRead {
  return {
    id: "ben-1",
    beneficiaryType: "cuban_card",
    name: null,
    cardNumber: "9205123412349412",
    phone: null,
    zelleAccount: null,
    deliveryMethod: null,
    amount: 100,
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

function operation(overrides: Partial<RemittanceOperationRead> = {}): RemittanceOperationRead {
  return {
    id: "op-1",
    status: "ready_to_transfer",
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

async function render(op: RemittanceOperationRead, options: { expanded?: boolean; canEdit?: boolean; role?: "owner" | "admin" | "agent" | "viewer" | null } = {}) {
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
        otherOpenOperations={[]}
        onChanged={vi.fn()}
        expanded={options.expanded ?? true}
        onToggle={vi.fn()}
        conversationId="conv-1"
      />,
    ),
  );
  await flush();
  return { node, root };
}

const flush = () => act(async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); });

const btn = (scope: Element, label: string) =>
  Array.from(scope.querySelectorAll("button")).find((b) => (b.textContent?.trim() || b.getAttribute("aria-label")) === label) as HTMLButtonElement | undefined;

beforeEach(() => {
  auth.accountRole = "admin";
  auth.profileLoading = false;
  listAttempts.mockResolvedValue([]);
  fetchCaptureFile.mockResolvedValue(pngFile());
  transferBeneficiary.mockResolvedValue({ status: 200, body: { state: "sent" } });
  verifyBeneficiary.mockResolvedValue({ status: 200, body: { state: "sent", verified: true } });
  captureOperation.mockResolvedValue({ status: 200, body: { captureState: "ok" } });
  URL.createObjectURL = vi.fn(() => "blob:enzona-preview");
  URL.revokeObjectURL = vi.fn();
  containerCalls.length = 0;
});
afterEach(() => {
  document.body.replaceChildren();
  vi.clearAllMocks();
});

describe("EnZona block in the operation card", () => {
  it("shows the block when expanded, above the complete-transfer CTA, before the form is opened", async () => {
    const { node, root } = await render(operation());

    const enzona = btn(node, E.button);
    const cta = btn(node, P.completeTransfer.button);
    expect(enzona).toBeDefined();
    expect(cta).toBeDefined();
    expect(enzona!.compareDocumentPosition(cta!) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    // The complete-transfer form itself is still closed.
    expect(node.querySelector('[data-testid="complete-transfer-stub"]')).toBeNull();
    await act(async () => root.unmount());
  });

  it("shows nothing beyond the header rows on a collapsed card", async () => {
    const { node, root } = await render(operation(), { expanded: false });

    expect(node.textContent).not.toContain(E.button);
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("does not render the block for a non-admin", async () => {
    auth.accountRole = "agent";
    const { node, root } = await render(operation());

    expect(node.textContent).not.toContain(E.button);
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("does not render the block for a beneficiary EnZona cannot pay", async () => {
    const { node, root } = await render(operation({
      beneficiaries: [beneficiary({ beneficiaryType: "zelle", cardNumber: null, zelleAccount: "ana@example.com", amount: 100, currency: "USD" })],
    }));

    expect(node.textContent).not.toContain(E.button);
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("does not render the block when the operation is already marked as paid by a third party", async () => {
    const { node, root } = await render(operation({ pagadoPorTercero: true }));

    expect(btn(node, E.button)).toBeUndefined();
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("does not render the block on a history card", async () => {
    const { node, root } = await render(operation({ status: "completed", isHistory: true, completedAt: "2026-12-04T00:00:00Z" }));

    expect(node.textContent).not.toContain(E.button);
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("hands the capture to the complete-transfer form as an initial draft for the right beneficiary", async () => {
    const capture = pngFile();
    listAttempts.mockResolvedValue([attempt("ben-1")]);
    fetchCaptureFile.mockResolvedValue(capture);
    const { node, root } = await render(operation());

    // The block fetched the stored capture and the card kept it.
    expect(fetchCaptureFile).toHaveBeenCalledWith("account-a/enzona/ben-1.png");
    expect(containerCalls).toHaveLength(0);

    await act(async () => btn(node, P.completeTransfer.button)!.dispatchEvent(new MouseEvent("click", { bubbles: true })));
    await flush();

    expect(node.querySelector('[data-testid="complete-transfer-stub"]')).not.toBeNull();
    const drafts = containerCalls.at(-1)!.initialDrafts as Record<string, DeliveryProofDraft>;
    expect(drafts["ben-1"].file).toBe(capture);
    expect(drafts["ben-1"].dealId).toBe("op-1");
    expect(drafts["ben-1"].previewUrl).toBe("blob:enzona-preview");
    // The capture alone never sends the client message nor closes the operation.
    expect(transferBeneficiary).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });
});
