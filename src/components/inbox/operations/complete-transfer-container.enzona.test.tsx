// @vitest-environment jsdom
// EnZona capture -> proof draft inside CompleteTransferContainer. The block's commands are mocked; the container,
// `validateProofFile` and `deliverDeal` run for real. The capture must land as THIS operation's draft only.

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import { resetDeliveryLocks } from "@/lib/pipelines/deliver-with-proof";
import type { EnzonaAttemptView } from "@/lib/enzona/panel-commands";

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
vi.mock("@/lib/remittance-operations/commands", () => ({
  deliverOperation: (...a: unknown[]) => deliverOperation(...a),
  registerBeneficiaryProof: vi.fn(),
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
const auth = { accountRole: "admin" as string | null, profileLoading: false };
vi.mock("@/hooks/use-auth", () => ({ useAuth: () => auth }));

const listAttempts = vi.fn();
const fetchCaptureFile = vi.fn();
vi.mock("@/lib/enzona/panel-commands", () => ({
  listAttempts: async (...a: unknown[]) => {
    const rows = await listAttempts(...a);
    return rows === null ? null : { attempts: rows, mode: "enviar" };
  },
  transferBeneficiary: vi.fn(),
  verifyBeneficiary: vi.fn(),
  captureOperation: vi.fn(),
  fetchCaptureFile: (...a: unknown[]) => fetchCaptureFile(...a),
}));

const T = en.Inbox.operationsPanel.completeTransfer;
const E = en.Inbox.operationsPanel.enzona;
const OPERATION_ID = "op-1";
const CONVERSATION_ID = "conv-1";
const INFO = { service: "clasica" as const, amount: 25.5, currency: "USD", last4: "1234" };

function pngFile(): File {
  const data = new Uint8Array(64);
  data.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
  return { type: "image/png", size: data.byteLength, name: "enzona-capture.png", arrayBuffer: async () => data.buffer.slice(0) } as unknown as File;
}
const attempt = (beneficiary_id: string, over: Partial<EnzonaAttemptView> = {}): EnzonaAttemptView => ({
  beneficiary_id, state: "sent", error_code: null, capture_state: "ok", capture_path: `account-a/enzona/${beneficiary_id}.png`,
  destination_last4: "1234", amount: 25.5, currency: "USD", service: "clasica",
  created_at: "2026-12-04T12:00:00.000Z", updated_at: "2026-12-04T12:02:05.000Z", ...over,
});

async function renderContainer(props: { beneficiaries: { id: string; isZelle: boolean; enzona?: typeof INFO }[]; thirdParty?: { marked: boolean } }) {
  const { CompleteTransferContainer } = await import("./complete-transfer-container");
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () =>
    root.render(
      <CompleteTransferContainer
        operationId={OPERATION_ID}
        conversationId={CONVERSATION_ID}
        isZelle={false}
        beneficiaries={props.beneficiaries}
        thirdParty={props.thirdParty as never}
        onDone={vi.fn()}
        onCancel={vi.fn()}
      />,
    ),
  );
  await flush();
  return { node, root };
}
const flush = () => act(async () => { for (let i = 0; i < 12; i++) await Promise.resolve(); });
const btn = (node: Element, label: string) =>
  Array.from(node.querySelectorAll("button")).find((b) => (b.textContent?.trim() || b.getAttribute("aria-label")) === label) as HTMLButtonElement | undefined;

beforeEach(() => {
  vi.clearAllMocks();
  auth.accountRole = "admin";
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

describe("CompleteTransferContainer + EnZona capture", () => {
  it("a stored capture becomes the proof draft of THIS operation and is what gets delivered", async () => {
    const capture = pngFile();
    listAttempts.mockResolvedValue([attempt("ben-1")]);
    fetchCaptureFile.mockResolvedValue(capture);
    uploadAccountMedia.mockResolvedValue({ publicUrl: "https://s/x.png", path: "account-a/x.png" });
    sendProofImage.mockResolvedValue({ ok: true, wamid: "wamid.1" });
    deliverOperation.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: "2026-12-04T00:00:00Z" });
    const { node, root } = await renderContainer({ beneficiaries: [{ id: "ben-1", isZelle: false, enzona: INFO }] });

    expect(fetchCaptureFile).toHaveBeenCalledWith("account-a/enzona/ben-1.png");
    expect(URL.createObjectURL).toHaveBeenCalledTimes(1);
    expect((URL.createObjectURL as ReturnType<typeof vi.fn>).mock.calls[0][0]).toBe(capture);
    expect(node.querySelector(`[aria-label="${T.proof.removeAria}"]`)).not.toBeNull();

    // The admin still sends the usual confirmation: nothing was sent or closed by the capture itself.
    expect(sendProofImage).not.toHaveBeenCalled();
    expect(deliverOperation).not.toHaveBeenCalled();
    await act(async () => btn(node, T.sendAndComplete)!.dispatchEvent(new MouseEvent("click", { bubbles: true })));
    await flush();
    expect(sendProofImage).toHaveBeenCalledTimes(1);
    expect(sendProofImage.mock.calls[0][0]).toMatchObject({ conversationId: CONVERSATION_ID });
    expect(deliverOperation.mock.calls[0][0]).toBe(OPERATION_ID);
    await act(async () => root.unmount());
  });

  it("never replaces a proof the admin already attached by hand", async () => {
    let release: (f: File) => void = () => {};
    listAttempts.mockResolvedValue([attempt("ben-1")]);
    fetchCaptureFile.mockReturnValue(new Promise<File>((r) => (release = r)));
    const { node, root } = await renderContainer({ beneficiaries: [{ id: "ben-1", isZelle: false, enzona: INFO }] });

    const input = node.querySelector<HTMLInputElement>('input[type="file"]')!;
    Object.defineProperty(input, "files", { value: [pngFile()], configurable: true });
    await act(async () => { input.dispatchEvent(new Event("change", { bubbles: true })); });
    await flush();
    expect(URL.createObjectURL).toHaveBeenCalledTimes(1);

    await act(async () => release(pngFile()));
    await flush();
    expect(URL.createObjectURL).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("with 2+ beneficiaries the capture fills only its own beneficiary's slot", async () => {
    listAttempts.mockResolvedValue([attempt("ben-2")]);
    fetchCaptureFile.mockResolvedValue(pngFile());
    const { node, root } = await renderContainer({
      beneficiaries: [{ id: "ben-1", isZelle: false }, { id: "ben-2", isZelle: false, enzona: INFO }],
    });
    expect(URL.createObjectURL).toHaveBeenCalledTimes(1);
    expect(node.querySelectorAll(`[aria-label="${T.proof.removeAria}"]`)).toHaveLength(1);
    // ben-1 still has no proof: submitting is refused with the missing-proofs message.
    await act(async () => btn(node, T.sendAndComplete)?.dispatchEvent(new MouseEvent("click", { bubbles: true })));
    expect(sendProofImage).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("is not rendered nor read when the operation is marked as paid by a third party", async () => {
    const { node, root } = await renderContainer({
      beneficiaries: [{ id: "ben-1", isZelle: false, enzona: INFO }],
      thirdParty: { marked: true },
    });
    expect(listAttempts).not.toHaveBeenCalled();
    expect(node.textContent).not.toContain(E.button);
    await act(async () => root.unmount());
  });

  it("is hidden from non-admins and shows no button for a beneficiary without EnZona data", async () => {
    auth.accountRole = "agent";
    const hidden = await renderContainer({ beneficiaries: [{ id: "ben-1", isZelle: false, enzona: INFO }] });
    expect(listAttempts).not.toHaveBeenCalled();
    expect(hidden.node.textContent).not.toContain(E.button);
    await act(async () => hidden.root.unmount());

    auth.accountRole = "admin";
    const none = await renderContainer({ beneficiaries: [{ id: "ben-1", isZelle: false }] });
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => none.root.unmount());
  });

  it("an unvalid capture file leaves the manual flow untouched", async () => {
    listAttempts.mockResolvedValue([attempt("ben-1")]);
    fetchCaptureFile.mockResolvedValue({ type: "image/png", size: 4, name: "x.png", arrayBuffer: async () => new Uint8Array([1, 2, 3, 4]).buffer } as unknown as File);
    const { root } = await renderContainer({ beneficiaries: [{ id: "ben-1", isZelle: false, enzona: INFO }] });
    expect(URL.createObjectURL).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });
});
