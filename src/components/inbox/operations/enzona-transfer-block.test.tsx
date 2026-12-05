// @vitest-environment jsdom
// The "Transferir por EnZona" block of the complete-transfer UI. The panel commands, the auth hook and next-intl are
// mocked: no network, no money. The server decides every rule; these tests pin what the panel shows and calls.

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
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

const auth = { accountRole: "admin" as string | null, profileLoading: false };
vi.mock("@/hooks/use-auth", () => ({ useAuth: () => auth }));

const listAttempts = vi.fn();
const transferBeneficiary = vi.fn();
const verifyBeneficiary = vi.fn();
const captureOperation = vi.fn();
const fetchCaptureFile = vi.fn();
const serverMode = { value: "enviar" as "enviar" | "validar" };
vi.mock("@/lib/enzona/panel-commands", () => ({
  listAttempts: async (...a: unknown[]) => {
    const rows = await listAttempts(...a);
    return rows === null ? null : { attempts: rows, mode: serverMode.value };
  },
  transferBeneficiary: (...a: unknown[]) => transferBeneficiary(...a),
  verifyBeneficiary: (...a: unknown[]) => verifyBeneficiary(...a),
  captureOperation: (...a: unknown[]) => captureOperation(...a),
  fetchCaptureFile: (...a: unknown[]) => fetchCaptureFile(...a),
}));

const T = en.Inbox.operationsPanel.enzona;
const OP = "op-1";
const BEN = "ben-1";
const INFO = { service: "clasica" as const, amount: 25.5, currency: "USD", last4: "1234" };

const BASE_MS = Date.parse("2026-12-04T12:00:00.000Z");
const iso = (ms: number) => new Date(BASE_MS + ms).toISOString();
const attempt = (over: Partial<EnzonaAttemptView> = {}): EnzonaAttemptView => ({
  beneficiary_id: BEN, state: "sent", error_code: null, capture_state: "none", capture_path: null,
  destination_last4: "1234", amount: 25.5, currency: "USD", service: "clasica",
  created_at: iso(-30_000), updated_at: iso(0), ...over,
});

async function renderBlock(onProofReady = vi.fn()) {
  const { EnzonaTransferBlock } = await import("./enzona-transfer-block");
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () => root.render(<EnzonaTransferBlock operationId={OP} items={[{ beneficiaryId: BEN, info: INFO }]} onProofReady={onProofReady} />));
  await flush();
  return { node, root, onProofReady };
}
const flush = () => act(async () => { for (let i = 0; i < 6; i++) await Promise.resolve(); });
const btn = (label: string, scope: ParentNode = document) =>
  Array.from(scope.querySelectorAll("button")).find((b) => (b.textContent?.trim() || b.getAttribute("aria-label")) === label) as HTMLButtonElement | undefined;
const click = (el: Element) => act(async () => { el.dispatchEvent(new MouseEvent("click", { bubbles: true })); await Promise.resolve(); });
const advance = (ms: number) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
const dialog = () => document.querySelector('[role="dialog"]');

beforeEach(() => {
  serverMode.value = "enviar";
  auth.accountRole = "admin";
  auth.profileLoading = false;
  listAttempts.mockResolvedValue([]);
  transferBeneficiary.mockResolvedValue({ status: 200, body: { state: "sent" } });
  verifyBeneficiary.mockResolvedValue({ status: 200, body: { state: "uncertain", verified: false } });
  captureOperation.mockResolvedValue({ status: 200, body: { captureState: "ok", path: "p" } });
  fetchCaptureFile.mockResolvedValue({ type: "image/png", name: "enzona-capture.png" });
});
afterEach(() => {
  document.body.replaceChildren();
  vi.clearAllMocks();
});

describe("EnzonaTransferBlock visibility", () => {
  it.each(["agent", "viewer", null])("renders nothing and reads nothing for role %s", async (role) => {
    auth.accountRole = role;
    const { node, root } = await renderBlock();
    expect(node.textContent).toBe("");
    expect(listAttempts).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });
  it("renders nothing while the profile loads", async () => {
    auth.profileLoading = true;
    const { node, root } = await renderBlock();
    expect(node.textContent).toBe("");
    await act(async () => root.unmount());
  });
  it.each(["admin", "owner"])("shows the button to %s when no attempt exists", async (role) => {
    auth.accountRole = role;
    const { node, root } = await renderBlock();
    expect(btn(T.button, node)).toBeDefined();
    expect(listAttempts).toHaveBeenCalledWith(OP);
    await act(async () => root.unmount());
  });
});

describe("EnzonaTransferBlock sending", () => {
  it("opens a confirmation with amount, currency, last4 and service; cancel sends nothing", async () => {
    const { node, root } = await renderBlock();
    await click(btn(T.button, node)!);
    const text = dialog()!.textContent!;
    expect(text).toContain("25.5 USD");
    expect(text).toContain("****1234");
    expect(text).toContain(T.serviceClasica);
    await click(btn(T.cancel)!);
    expect(transferBeneficiary).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });
  it("confirm sends once for this beneficiary; a double click on confirm still sends once", async () => {
    let release: (v: unknown) => void = () => {};
    transferBeneficiary.mockReturnValue(new Promise((r) => (release = r)));
    const { node, root } = await renderBlock();
    await click(btn(T.button, node)!);
    const confirm = btn(T.confirm)!;
    await act(async () => {
      confirm.dispatchEvent(new MouseEvent("click", { bubbles: true }));
      confirm.dispatchEvent(new MouseEvent("click", { bubbles: true }));
    });
    expect(transferBeneficiary).toHaveBeenCalledTimes(1);
    expect(transferBeneficiary).toHaveBeenCalledWith(OP, BEN);
    // while in flight: disabled and showing the sending state, no second path to send
    expect(node.textContent).toContain(T.sending);
    expect(btn(T.button, node)).toBeUndefined();
    await act(async () => release({ status: 200, body: { state: "sent" } }));
    await flush();
    await act(async () => root.unmount());
  });
  it("after a successful send it reloads the attempts", async () => {
    listAttempts.mockResolvedValueOnce([]).mockResolvedValue([attempt({ capture_state: "ok", capture_path: "p" })]);
    const { node, root } = await renderBlock();
    await click(btn(T.button, node)!);
    await click(btn(T.confirm)!);
    await flush();
    expect(listAttempts).toHaveBeenCalledTimes(2);
    expect(node.textContent).toContain(T.sent);
    await act(async () => root.unmount());
  });
  it("a refusal without an attempt row shows its code and keeps the button", async () => {
    transferBeneficiary.mockResolvedValue({ status: 400, body: { error: "x", code: "bin_no_coincide" } });
    const { node, root } = await renderBlock();
    await click(btn(T.button, node)!);
    await click(btn(T.confirm)!);
    await flush();
    expect(node.textContent).toContain("bin_no_coincide");
    expect(btn(T.button, node)).toBeDefined();
    await act(async () => root.unmount());
  });
});

describe("EnzonaTransferBlock sent + capture", () => {
  it("capture already ok on mount: loads the image as the draft without calling capture", async () => {
    listAttempts.mockResolvedValue([attempt({ capture_state: "ok", capture_path: "account-a/enzona/x.png" })]);
    const { root, onProofReady } = await renderBlock();
    expect(captureOperation).not.toHaveBeenCalled();
    expect(onProofReady).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });
  it("capture failed: tells the admin to attach by hand, never auto-retries, never fills a draft", async () => {
    listAttempts.mockResolvedValue([attempt({ capture_state: "failed" })]);
    const { node, root, onProofReady } = await renderBlock();
    expect(node.textContent).toContain(T.captureFailed);
    expect(captureOperation).not.toHaveBeenCalled();
    expect(onProofReady).not.toHaveBeenCalled();
    expect(btn(T.retryCapture, node)).toBeDefined();
    await act(async () => root.unmount());
  });
  it("sent with no capture recorded never auto-calls the capture route (the server captured right after sending)", async () => {
    listAttempts.mockResolvedValue([attempt({ capture_state: "none" })]);
    const { node, root } = await renderBlock();
    expect(captureOperation).not.toHaveBeenCalled();
    expect(btn(T.retryCapture, node)).toBeDefined();
    await act(async () => root.unmount());
  });
  it("a stale capture refusal tells the admin to attach by hand", async () => {
    listAttempts.mockResolvedValue([attempt({ capture_state: "failed" })]);
    captureOperation.mockResolvedValue({ status: 409, body: { error: "captura_desactualizada" } });
    const { node, root } = await renderBlock();
    await click(btn(T.retryCapture, node)!);
    await flush();
    expect(node.textContent).toContain(T.captureStale);
    await act(async () => root.unmount());
  });
  it("an unreadable stored image leaves the manual flow alone", async () => {
    fetchCaptureFile.mockResolvedValue(null);
    listAttempts.mockResolvedValue([attempt({ capture_state: "ok", capture_path: "p" })]);
    const { root, onProofReady } = await renderBlock();
    expect(onProofReady).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });
});

describe("EnzonaTransferBlock uncertain and failed", () => {
  it("uncertain: warns, offers Verificar, never offers a resend", async () => {
    listAttempts.mockResolvedValue([attempt({ state: "uncertain", error_code: "timeout" })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.uncertain);
    expect(btn(T.button, node)).toBeUndefined();
    expect(btn(T.retry, node)).toBeUndefined();
    await click(btn(T.verify, node)!);
    expect(verifyBeneficiary).toHaveBeenCalledWith(OP, BEN);
    expect(transferBeneficiary).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });
  it("verify that finds nothing keeps the uncertain state and says so", async () => {
    listAttempts.mockResolvedValue([attempt({ state: "uncertain" })]);
    verifyBeneficiary.mockResolvedValue({ status: 200, body: { state: "uncertain", verified: false } });
    const { node, root } = await renderBlock();
    await click(btn(T.verify, node)!);
    await flush();
    expect(node.textContent).toContain(T.notFound);
    expect(node.textContent).toContain(T.uncertain);
    await act(async () => root.unmount());
  });
  it("verify that confirms the send reloads and shows sent", async () => {
    listAttempts.mockResolvedValueOnce([attempt({ state: "uncertain" })]).mockResolvedValue([attempt({ capture_state: "ok", capture_path: "p" })]);
    verifyBeneficiary.mockResolvedValue({ status: 200, body: { state: "sent", verified: true } });
    const { node, root } = await renderBlock();
    await click(btn(T.verify, node)!);
    await flush();
    expect(node.textContent).toContain(T.sent);
    await act(async () => root.unmount());
  });
  it("a stuck pending attempt is verified, not resent", async () => {
    listAttempts.mockResolvedValue([attempt({ state: "pending" })]);
    const { node, root } = await renderBlock();
    expect(btn(T.button, node)).toBeUndefined();
    expect(btn(T.verify, node)).toBeDefined();
    await act(async () => root.unmount());
  });
  it("failed: shows the error code and allows a retry through the same confirmation", async () => {
    listAttempts.mockResolvedValue([attempt({ state: "failed", error_code: "saldo_insuficiente" })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain("saldo_insuficiente");
    await click(btn(T.retry, node)!);
    expect(dialog()).not.toBeNull();
    await click(btn(T.confirm)!);
    expect(transferBeneficiary).toHaveBeenCalledWith(OP, BEN);
    await act(async () => root.unmount());
  });
});

describe("enzonaInfoOf", () => {
  it("returns the payable view of CUP / Clásica / Tropical beneficiaries only", async () => {
    const { enzonaInfoOf } = await import("./enzona-transfer-block");
    const base = { amount: 10, currency: "USD", cardNumber: "9760 1234 5678 9012" };
    expect(enzonaInfoOf({ ...base, beneficiaryType: "clasica" })).toEqual({ service: "clasica", amount: 10, currency: "USD", last4: "9012" });
    expect(enzonaInfoOf({ ...base, beneficiaryType: "cuban_card" })?.service).toBe("cuban_card");
    expect(enzonaInfoOf({ ...base, beneficiaryType: "tropical" })?.service).toBe("tropical");
    expect(enzonaInfoOf({ ...base, beneficiaryType: "zelle" })).toBeUndefined();
    expect(enzonaInfoOf({ ...base, beneficiaryType: "mlc" as never })).toBeUndefined();
  });
  it("is undefined without an amount, a currency or a card", async () => {
    const { enzonaInfoOf } = await import("./enzona-transfer-block");
    const ok = { beneficiaryType: "clasica" as const, amount: 10, currency: "USD", cardNumber: "9760123412341234" };
    expect(enzonaInfoOf({ ...ok, amount: null })).toBeUndefined();
    expect(enzonaInfoOf({ ...ok, amount: 0 })).toBeUndefined();
    expect(enzonaInfoOf({ ...ok, currency: null })).toBeUndefined();
    expect(enzonaInfoOf({ ...ok, cardNumber: null })).toBeUndefined();
    expect(enzonaInfoOf({ ...ok, cardNumber: "12" })).toBeUndefined();
  });
});

describe("EnzonaTransferBlock long requests: polling instead of trusting the HTTP result", () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  async function startSend(node: Element) {
    await click(btn(T.button, node)!);
    await click(btn(T.confirm)!);
    await flush();
  }

  it("a 504 on the POST shows the waiting state, polls every 5 s without re-POSTing, then shows the final state", async () => {
    transferBeneficiary.mockResolvedValue({ status: 504, body: null });
    listAttempts
      .mockResolvedValueOnce([]) // mount
      .mockResolvedValueOnce([]) // right after the POST: the row may not be visible yet
      .mockResolvedValueOnce([attempt({ state: "pending" })])
      .mockResolvedValueOnce([attempt({ state: "sent", capture_state: "pending" })])
      .mockResolvedValue([attempt({ state: "sent", capture_state: "ok", capture_path: "p" })]);
    const { node, root } = await renderBlock();
    await startSend(node);
    expect(node.textContent).toContain(T.sending);
    await advance(5000);
    expect(node.textContent).toContain(T.sending);
    await advance(5000);
    expect(node.textContent).toContain(T.sending); // capture still running
    expect(btn(T.button, node)).toBeUndefined();
    await advance(5000);
    expect(node.textContent).not.toContain(T.sending);
    expect(node.textContent).toContain(T.sent);
    expect(transferBeneficiary).toHaveBeenCalledTimes(1);
    expect(captureOperation).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("a network error on the POST also polls, with no second POST and no resend button while waiting", async () => {
    transferBeneficiary.mockResolvedValue({ status: 0, body: null });
    listAttempts.mockResolvedValueOnce([]).mockResolvedValue([attempt({ state: "pending" })]);
    const { node, root } = await renderBlock();
    await startSend(node);
    await advance(5000);
    await advance(5000);
    expect(transferBeneficiary).toHaveBeenCalledTimes(1);
    expect(btn(T.button, node)).toBeUndefined();
    expect(btn(T.retry, node)).toBeUndefined();
    await act(async () => root.unmount());
  });

  it("polling that never resolves ends in the uncertain message with Verificar (about 8 minutes)", async () => {
    transferBeneficiary.mockResolvedValue({ status: 504, body: null });
    listAttempts.mockResolvedValueOnce([]).mockResolvedValue([attempt({ state: "pending" })]);
    const { node, root } = await renderBlock();
    await startSend(node);
    await advance(7 * 60_000);
    expect(node.textContent).toContain(T.sending);
    await advance(2 * 60_000);
    expect(node.textContent).not.toContain(T.sending);
    expect(node.textContent).toContain(T.uncertain);
    expect(btn(T.verify, node)).toBeDefined();
    expect(btn(T.button, node)).toBeUndefined();
    expect(transferBeneficiary).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("an unreachable POST that never created an attempt also ends in uncertain + Verificar", async () => {
    transferBeneficiary.mockResolvedValue({ status: 0, body: null });
    listAttempts.mockResolvedValue([]);
    const { node, root } = await renderBlock();
    await startSend(node);
    await advance(9 * 60_000);
    expect(node.textContent).toContain(T.uncertain);
    expect(btn(T.verify, node)).toBeDefined();
    await act(async () => root.unmount());
  });

  it("a definitive answer does not poll (one reload after the POST)", async () => {
    transferBeneficiary.mockResolvedValue({ status: 200, body: { state: "sent", captureState: "ok" } });
    listAttempts.mockResolvedValueOnce([]).mockResolvedValue([attempt({ capture_state: "ok", capture_path: "p" })]);
    const { node, root } = await renderBlock();
    await startSend(node);
    await advance(30_000);
    expect(listAttempts).toHaveBeenCalledTimes(2);
    expect(node.textContent).toContain(T.sent);
    await act(async () => root.unmount());
  });

  it("Verificar polls until the attempt stops being pending", async () => {
    verifyBeneficiary.mockResolvedValue({ status: 504, body: null });
    listAttempts
      .mockResolvedValueOnce([attempt({ state: "uncertain" })])
      .mockResolvedValueOnce([attempt({ state: "pending" })])
      .mockResolvedValue([attempt({ state: "sent", capture_state: "none" })]);
    const { node, root } = await renderBlock();
    await click(btn(T.verify, node)!);
    await flush();
    expect(node.textContent).toContain(T.verifying);
    await advance(5000);
    expect(node.textContent).toContain(T.sent);
    expect(verifyBeneficiary).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("Reintentar captura polls while the capture is pending, never touches the transfer", async () => {
    captureOperation.mockResolvedValue({ status: 504, body: null });
    listAttempts
      .mockResolvedValueOnce([attempt({ capture_state: "failed" })])
      .mockResolvedValueOnce([attempt({ capture_state: "pending" })])
      .mockResolvedValue([attempt({ capture_state: "ok", capture_path: "account-a/enzona/x.png" })]);
    const onProofReady = vi.fn();
    const { node, root } = await renderBlock(onProofReady);
    await click(btn(T.retryCapture, node)!);
    await flush();
    await advance(5000);
    expect(node.textContent).not.toContain(T.captureOk);
    expect(captureOperation).toHaveBeenCalledWith(OP, BEN);
    expect(transferBeneficiary).not.toHaveBeenCalled();
    expect(onProofReady).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("stops polling when the block unmounts", async () => {
    transferBeneficiary.mockResolvedValue({ status: 504, body: null });
    listAttempts.mockResolvedValueOnce([]).mockResolvedValue([attempt({ state: "pending" })]);
    const { node, root } = await renderBlock();
    await startSend(node);
    await act(async () => root.unmount());
    const calls = listAttempts.mock.calls.length;
    await advance(60_000);
    expect(listAttempts.mock.calls.length).toBe(calls);
  });
});

describe("EnzonaTransferBlock elapsed time", () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  const elapsed = (node: Element) => node.textContent?.match(/\d+ (?:sec|min|h)\b/)?.[0];

  it("a pending attempt shows the live elapsed time in ascending seconds and ticks every second", async () => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state: "pending", created_at: new Date(now - 30_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain("30 sec");
    await advance(1000);
    expect(node.textContent).toContain("31 sec");
    await act(async () => root.unmount());
  });

  it("sent with the capture pending keeps a running timer", async () => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state: "sent", capture_state: "pending",
      created_at: new Date(now - 130_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.capturing);
    expect(node.textContent).toContain("2 min 10 sec");
    await advance(1000);
    expect(node.textContent).toContain("2 min 11 sec");
    await act(async () => root.unmount());
  });

  it("sent with the capture ok shows the frozen total from created_at to updated_at and never ticks", async () => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state: "sent", capture_state: "ok", capture_path: "p",
      created_at: new Date(now - 222_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).not.toContain(T.captureOk);
    expect(node.textContent).toContain("3 min 42 sec");
    await advance(1000);
    expect(node.textContent).toContain("3 min 42 sec");
    expect(node.textContent).not.toContain("3 min 43 sec");
    await act(async () => root.unmount());
  });

  it("an exact minute shows only the minutes", async () => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state: "sent", capture_state: "ok", capture_path: "p",
      created_at: new Date(now - 60_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain("1 min");
    expect(node.textContent).not.toContain("1 min 0 sec");
    await act(async () => root.unmount());
  });

  it("sent with the capture failed (terminal) shows no time", async () => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state: "sent", capture_state: "failed",
      created_at: new Date(now - 30_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.captureFailed);
    expect(elapsed(node)).toBeUndefined();
    await act(async () => root.unmount());
  });

  it.each(["failed", "uncertain"] as const)("%s rows show no time", async (state) => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state, error_code: state === "failed" ? "saldo_insuficiente" : "timeout",
      created_at: new Date(now - 30_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(elapsed(node)).toBeUndefined();
    await act(async () => root.unmount());
  });

  it("clamps a created_at in the future to 0 sec", async () => {
    const now = Date.now();
    listAttempts.mockResolvedValue([attempt({
      state: "pending", created_at: new Date(now + 60_000).toISOString(), updated_at: new Date(now).toISOString(),
    })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain("0 sec");
    await act(async () => root.unmount());
  });

  it("shows no timer when there is no attempt yet", async () => {
    const { node, root } = await renderBlock();
    expect(elapsed(node)).toBeUndefined();
    await act(async () => root.unmount());
  });
});

describe("EnzonaTransferBlock send mode", () => {
  const failedValidation = (detail: string) => attempt({ state: "failed", error_code: "modo_validacion", error_detail: detail });

  it("enviar mode: no badge, the usual button and dialog", async () => {
    const { node, root } = await renderBlock();
    expect(node.textContent).not.toContain(T.badge);
    expect(btn(T.button, node)).toBeDefined();
    expect(btn(T.buttonValidate, node)).toBeUndefined();
    await click(btn(T.button, node)!);
    expect(dialog()!.textContent).toContain(T.confirmWarning);
    await act(async () => root.unmount());
  });
  it("validar mode: shows the badge, labels the button and the dialog as validation only", async () => {
    serverMode.value = "validar";
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.badge);
    expect(btn(T.button, node)).toBeUndefined();
    await click(btn(T.buttonValidate, node)!);
    expect(dialog()!.textContent).toContain(T.confirmValidateWarning);
    expect(dialog()!.textContent).not.toContain(T.confirmWarning);
    await click(btn(T.confirmValidate)!);
    expect(transferBeneficiary).toHaveBeenCalledWith(OP, BEN);
    await act(async () => root.unmount());
  });
  it("a valid validation reads as OK, never as a failed payment, and can be validated again", async () => {
    serverMode.value = "validar";
    listAttempts.mockResolvedValue([failedValidation("valido")]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.validOk);
    expect(node.textContent).not.toContain("modo_validacion");
    expect(node.textContent).not.toContain("The send failed");
    expect(btn(T.buttonValidate, node)).toBeDefined();
    expect(btn(T.retry, node)).toBeUndefined();
    await act(async () => root.unmount());
  });
  it("avisos are listed; sourceMlc says EnZona would convert to CUP", async () => {
    serverMode.value = "validar";
    listAttempts.mockResolvedValue([failedValidation("avisos: sourceMlc,otro")]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.validOk);
    expect(node.textContent).toContain(T.avisoSourceMlc);
    expect(node.textContent).toContain("otro");
    await act(async () => root.unmount());
  });
  it("a rejected validation shows EnZona's code and still is not a failed payment", async () => {
    serverMode.value = "validar";
    listAttempts.mockResolvedValue([failedValidation("saldo_insuficiente")]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.validRejected.replace("{code}", "saldo_insuficiente"));
    expect(node.textContent).not.toContain("The send failed");
    await act(async () => root.unmount());
  });
  it("a validation left over in enviar mode is still not a failed payment, and the real button is offered", async () => {
    listAttempts.mockResolvedValue([failedValidation("valido")]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain(T.validOk);
    expect(node.textContent).not.toContain("The send failed");
    expect(btn(T.button, node)).toBeDefined();
    await act(async () => root.unmount());
  });
  it("a real failed attempt is still a failure with its code and a retry", async () => {
    serverMode.value = "validar";
    listAttempts.mockResolvedValue([attempt({ state: "failed", error_code: "saldo_insuficiente" })]);
    const { node, root } = await renderBlock();
    expect(node.textContent).toContain("saldo_insuficiente");
    expect(node.textContent).not.toContain(T.validOk);
    await act(async () => root.unmount());
  });
});
