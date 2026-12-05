// @vitest-environment jsdom
// EnZona handoff inside CompleteTransferContainer (T7 option B). The block now lives in the operation card, so the
// container receives the capture as `initialDrafts` and merges it into its own state without replacing a proof the
// admin attached (or edited) by hand. `validateProofFile` and `deliverDeal` run for real; every side effect is mocked.

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import { resetDeliveryLocks } from "@/lib/pipelines/deliver-with-proof";
import type { DeliveryProofDraft } from "@/lib/pipelines/delivery-proof";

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
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

const deliverOperation = vi.fn();
const registerBeneficiaryProof = vi.fn();
vi.mock("@/lib/remittance-operations/commands", () => ({
  deliverOperation: (...a: unknown[]) => deliverOperation(...a),
  registerBeneficiaryProof: (...a: unknown[]) => registerBeneficiaryProof(...a),
}));
const sendProofImage = vi.fn();
vi.mock("@/lib/pipelines/send-proof-image", () => ({ sendProofImage: (...a: unknown[]) => sendProofImage(...a) }));
const uploadAccountMedia = vi.fn();
vi.mock("@/lib/storage/upload-media", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@/lib/storage/upload-media")>()),
  uploadAccountMedia: (...a: unknown[]) => uploadAccountMedia(...a),
  deleteAccountMedia: vi.fn(),
}));
vi.mock("@/lib/supabase/client", () => ({
  createClient: () => {
    const builder = {
      select: () => builder, eq: () => builder, order: () => builder, limit: () => builder,
      maybeSingle: () => Promise.resolve({ data: { created_at: new Date().toISOString() }, error: null }),
    };
    return { from: () => builder };
  },
}));
vi.mock("@/hooks/use-can", () => ({ useCan: () => true }));
vi.mock("@/hooks/use-auth", () => ({ useAuth: () => ({ accountRole: "admin", profileLoading: false }) }));

// The block lives in the card now; the container must not read or render it.
const listAttempts = vi.fn();
vi.mock("@/lib/enzona/panel-commands", () => ({
  listAttempts: (...a: unknown[]) => listAttempts(...a),
  transferBeneficiary: vi.fn(),
  verifyBeneficiary: vi.fn(),
  captureOperation: vi.fn(),
  fetchCaptureFile: vi.fn(),
}));

const T = en.Inbox.operationsPanel.completeTransfer;
const E = en.Inbox.operationsPanel.enzona;
const OPERATION_ID = "op-1";
const CONVERSATION_ID = "conv-1";

type Beneficiary = { id: string; isZelle: boolean; enzona?: { service: "clasica"; amount: number; currency: string; last4: string } };
interface Props {
  beneficiaries: Beneficiary[];
  initialDrafts?: Record<string, DeliveryProofDraft>;
}

function pngFile(): File {
  const data = new Uint8Array(64);
  data.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
  return { type: "image/png", size: data.byteLength, name: "enzona-capture.png", arrayBuffer: async () => data.buffer.slice(0) } as unknown as File;
}

function draft(beneficiaryId: string, file = pngFile()): DeliveryProofDraft {
  return { dealId: OPERATION_ID, file, kind: "png", previewUrl: `blob:initial-${beneficiaryId}`, caption: "" };
}

async function mountContainer(initialProps: Props) {
  const { CompleteTransferContainer } = await import("./complete-transfer-container");
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  const element = (props: Props) => (
    <CompleteTransferContainer
      operationId={OPERATION_ID}
      conversationId={CONVERSATION_ID}
      isZelle={false}
      beneficiaries={props.beneficiaries}
      initialDrafts={props.initialDrafts}
      onDone={vi.fn()}
      onCancel={vi.fn()}
    />
  );
  await act(async () => root.render(element(initialProps)));
  await flush();
  const rerender = async (props: Props) => {
    await act(async () => root.render(element(props)));
    await flush();
  };
  return { node, root, rerender };
}

const flush = () => act(async () => { for (let i = 0; i < 12; i++) await Promise.resolve(); });
const btn = (node: Element, label: string) =>
  Array.from(node.querySelectorAll("button")).find((b) => (b.textContent?.trim() || b.getAttribute("aria-label")) === label) as HTMLButtonElement | undefined;
const preview = (node: Element) => node.querySelector<HTMLImageElement>("img");
const removeButtons = (node: Element) => node.querySelectorAll(`[aria-label="${T.proof.removeAria}"]`);

async function pickFile(node: Element, file: File) {
  const input = node.querySelector<HTMLInputElement>('input[type="file"]')!;
  Object.defineProperty(input, "files", { value: [file], configurable: true });
  await act(async () => {
    input.dispatchEvent(new Event("change", { bubbles: true }));
    for (let i = 0; i < 6; i++) await Promise.resolve();
  });
}

beforeEach(() => {
  vi.clearAllMocks();
  vi.stubGlobal("fetch", vi.fn().mockResolvedValue({
    ok: true,
    json: () => Promise.resolve({ operations: [{ id: OPERATION_ID, status: "ready_to_transfer" }] }),
  } as Response));
  URL.createObjectURL = vi.fn(() => "blob:test-preview");
  URL.revokeObjectURL = vi.fn();
  resetDeliveryLocks();
});
afterEach(() => {
  document.body.replaceChildren();
  vi.unstubAllGlobals();
});

describe("CompleteTransferContainer initial drafts (EnZona handoff)", () => {
  it("merges an initial draft into the single proof slot", async () => {
    const { node, root } = await mountContainer({
      beneficiaries: [{ id: "ben-1", isZelle: false }],
      initialDrafts: { "ben-1": draft("ben-1") },
    });

    expect(removeButtons(node)).toHaveLength(1);
    expect(preview(node)?.getAttribute("src")).toBe("blob:initial-ben-1");
    // The draft was built at card level: the container neither re-validates nor re-creates its URL.
    expect(URL.createObjectURL).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("never overwrites a draft already present (the admin's own attachment wins)", async () => {
    const { node, root, rerender } = await mountContainer({ beneficiaries: [{ id: "ben-1", isZelle: false }] });

    await pickFile(node, pngFile());
    expect(preview(node)?.getAttribute("src")).toBe("blob:test-preview");

    await rerender({
      beneficiaries: [{ id: "ben-1", isZelle: false }],
      initialDrafts: { "ben-1": draft("ben-1") },
    });

    expect(preview(node)?.getAttribute("src")).toBe("blob:test-preview");
    expect(URL.createObjectURL).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("with 2+ beneficiaries an initial draft fills only its own slot", async () => {
    const { node, root } = await mountContainer({
      beneficiaries: [{ id: "ben-1", isZelle: false }, { id: "ben-2", isZelle: false }],
      initialDrafts: { "ben-2": draft("ben-2") },
    });

    expect(removeButtons(node)).toHaveLength(1);
    // ben-1 still has no proof: completing is disabled until both are attached.
    expect(btn(node, T.sendAndComplete)?.disabled).toBe(true);
    expect(sendProofImage).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("does not render the EnZona block nor read its attempts (the card owns it now)", async () => {
    const { node, root } = await mountContainer({
      beneficiaries: [{ id: "ben-1", isZelle: false, enzona: { service: "clasica", amount: 25.5, currency: "USD", last4: "1234" } }],
    });

    expect(listAttempts).not.toHaveBeenCalled();
    expect(node.textContent).not.toContain(E.button);
    await act(async () => root.unmount());
  });
});
