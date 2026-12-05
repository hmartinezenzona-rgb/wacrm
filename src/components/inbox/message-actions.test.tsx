// @vitest-environment jsdom
// The bubble toolbar's copy button must copy the photo itself when the
// message is an image — not its (often empty) caption. Right-clicking the
// photo must leave the native context menu alone so the browser's own
// "Copy image" keeps working.
import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Message } from "@/types";
import { MessageActions } from "./message-actions";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("next-intl", () => ({
  useTranslations: () => (key: string) => key,
}));

const { toastSuccess, toastError } = vi.hoisted(() => ({
  toastSuccess: vi.fn(),
  toastError: vi.fn(),
}));
vi.mock("sonner", () => ({ toast: { success: toastSuccess, error: toastError } }));

const ACCT = "3f2b1c7e-8a41-4c55-9d0e-6b7a1f2e3d4c";
const STORED = (name: string) =>
  `https://abc.supabase.co/storage/v1/object/public/chat-media/account-${ACCT}/${name}`;
const PROXIED = (name: string) => `/api/chat-media/account-${ACCT}/${name}`;

class FakeClipboardItem {
  constructor(public readonly items: Record<string, Blob>) {}
}

function stubClipboard() {
  const write = vi.fn(async () => {});
  Object.defineProperty(navigator, "clipboard", {
    value: { write, writeText: vi.fn(async () => {}) },
    configurable: true,
  });
  vi.stubGlobal("ClipboardItem", FakeClipboardItem);
  return write;
}

async function render(message: Partial<Message>) {
  const node = document.createElement("div");
  const root = createRoot(node);
  await act(async () => {
    root.render(
      <MessageActions
        message={{ id: "m1", sender_type: "customer", ...message } as unknown as Message}
        onReply={() => {}}
        onReact={() => {}}
      >
        <div data-testid="bubble">bubble</div>
      </MessageActions>,
    );
  });
  return { node, unmount: () => act(async () => root.unmount()) };
}

function buttonByLabel(node: HTMLElement, label: string) {
  return node.querySelector(`button[aria-label="${label}"]`) as HTMLButtonElement | null;
}

describe("MessageActions copy", () => {
  beforeEach(() => {
    toastSuccess.mockClear();
    toastError.mockClear();
  });
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("copies an image message as image/png through the same-origin proxy", async () => {
    const write = stubClipboard();
    const png = new Blob([new Uint8Array([0x89, 0x50])], { type: "image/png" });
    const fetchMock = vi.fn(async () => ({ ok: true, blob: async () => png }) as Response);
    vi.stubGlobal("fetch", fetchMock);

    const { node, unmount } = await render({
      content_type: "image",
      media_url: STORED("photo.jpg"),
    });

    const copy = buttonByLabel(node, "copyImage");
    expect(copy).not.toBeNull();
    await act(async () => copy!.click());
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

    expect(fetchMock).toHaveBeenCalledWith(PROXIED("photo.jpg"), { credentials: "same-origin" });
    expect(write).toHaveBeenCalledTimes(1);
    const item = (write.mock.calls[0] as unknown as [FakeClipboardItem[]])[0][0];
    expect(item.items["image/png"]).toBe(png);
    expect(toastSuccess).toHaveBeenCalled();
    expect(toastError).not.toHaveBeenCalled();
    await unmount();
  });

  it("keeps the caption alongside the image when the photo has one", async () => {
    const write = stubClipboard();
    vi.stubGlobal("fetch", vi.fn(async () => ({
      ok: true,
      blob: async () => new Blob([new Uint8Array([1])], { type: "image/png" }),
    }) as Response));

    const { node, unmount } = await render({
      content_type: "image",
      media_url: STORED("photo.jpg"),
      content_text: "mira esto",
    });
    await act(async () => buttonByLabel(node, "copyImage")!.click());
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

    const item = (write.mock.calls[0] as unknown as [FakeClipboardItem[]])[0][0];
    expect(Object.keys(item.items).sort()).toEqual(["image/png", "text/plain"]);
    await unmount();
  });

  it("reports a failure when the image cannot be fetched", async () => {
    stubClipboard();
    vi.stubGlobal("fetch", vi.fn(async () => ({ ok: false, status: 404 }) as Response));

    const { node, unmount } = await render({
      content_type: "image",
      media_url: STORED("missing.jpg"),
    });
    await act(async () => buttonByLabel(node, "copyImage")!.click());
    await act(async () => { await new Promise((r) => setTimeout(r, 0)); });

    expect(toastError).toHaveBeenCalledWith("copyFailed");
    await unmount();
  });

  it("still copies text for a text message", async () => {
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, "clipboard", {
      value: { write: vi.fn(), writeText },
      configurable: true,
    });

    const { node, unmount } = await render({
      content_type: "text",
      content_text: "hola",
    });
    expect(buttonByLabel(node, "copyImage")).toBeNull();
    await act(async () => buttonByLabel(node, "copyText")!.click());
    expect(writeText).toHaveBeenCalledWith("hola");
    await unmount();
  });

  it("leaves the native context menu alone on a photo (right-click copy)", async () => {
    const { node, unmount } = await render({
      content_type: "image",
      media_url: STORED("photo.jpg"),
    });
    const img = document.createElement("img");
    node.querySelector("[data-testid=bubble]")!.appendChild(img);

    const event = new MouseEvent("contextmenu", { bubbles: true, cancelable: true });
    await act(async () => img.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(false);
    await unmount();
  });
});
