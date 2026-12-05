// @vitest-environment jsdom
// Single rule for "what does Copy mean for this message?" — the toolbar
// must not re-derive it per content type.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Message } from "@/types";
import { copyMessageToClipboard, copyableImageSrc, NothingToCopyError } from "./copy-message";

const ACCT = "3f2b1c7e-8a41-4c55-9d0e-6b7a1f2e3d4c";
const STORED = (name: string) =>
  `https://abc.supabase.co/storage/v1/object/public/chat-media/account-${ACCT}/${name}`;
const PROXIED = (name: string) => `/api/chat-media/account-${ACCT}/${name}`;

class FakeClipboardItem {
  constructor(public readonly items: Record<string, Blob>) {}
}

// Stored rows can carry a NULL media_url even where the type says string|undefined.
function msg(
  over: Partial<Omit<Message, "media_url">> & { media_url?: string | null },
): Message {
  return { id: "m1", sender_type: "customer", ...over } as unknown as Message;
}

function stubClipboard() {
  const write = vi.fn(async () => {});
  const writeText = vi.fn(async () => {});
  Object.defineProperty(navigator, "clipboard", {
    value: { write, writeText },
    configurable: true,
  });
  vi.stubGlobal("ClipboardItem", FakeClipboardItem);
  return { write, writeText };
}

describe("copyableImageSrc", () => {
  it("maps an image message's stored URL to the same-origin proxy", () => {
    expect(copyableImageSrc(msg({ content_type: "image", media_url: STORED("a.jpg") })))
      .toBe(PROXIED("a.jpg"));
  });

  it("is null for a non-image message, an image without media, or a NULL media URL", () => {
    expect(copyableImageSrc(msg({ content_type: "text", content_text: "hola" }))).toBeNull();
    expect(copyableImageSrc(msg({ content_type: "image", content_text: "sin foto" }))).toBeNull();
    expect(copyableImageSrc(msg({ content_type: "image", media_url: null }))).toBeNull();
  });
});

describe("copyMessageToClipboard", () => {
  beforeEach(() => {
    vi.stubGlobal("fetch", vi.fn(async () => ({
      ok: true,
      blob: async () => new Blob([new Uint8Array([1])], { type: "image/png" }),
    }) as Response));
  });
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("copies a text message's text", async () => {
    const { writeText, write } = stubClipboard();
    await copyMessageToClipboard(msg({ content_type: "text", content_text: "hola" }));
    expect(writeText).toHaveBeenCalledWith("hola");
    expect(write).not.toHaveBeenCalled();
  });

  it("copies an image as image/png, caption included as text/plain", async () => {
    const { write } = stubClipboard();
    await copyMessageToClipboard(msg({
      content_type: "image",
      media_url: STORED("a.jpg"),
      content_text: "mira",
    }));
    const item = (write.mock.calls[0] as unknown as [FakeClipboardItem[]])[0][0];
    expect(Object.keys(item.items).sort()).toEqual(["image/png", "text/plain"]);
  });

  it("falls back to the caption when the image has no media", async () => {
    const { writeText, write } = stubClipboard();
    await copyMessageToClipboard(msg({ content_type: "image", content_text: "solo caption" }));
    expect(writeText).toHaveBeenCalledWith("solo caption");
    expect(write).not.toHaveBeenCalled();
  });

  it("keeps every non-image type on its text (document caption included)", async () => {
    const { writeText } = stubClipboard();
    await copyMessageToClipboard(msg({
      content_type: "document",
      media_url: STORED("f.pdf"),
      content_text: "factura.pdf",
    }));
    expect(writeText).toHaveBeenCalledWith("factura.pdf");
  });

  it("throws NothingToCopyError when there is neither image nor text", async () => {
    const { write, writeText } = stubClipboard();
    await expect(copyMessageToClipboard(msg({ content_type: "text" })))
      .rejects.toBeInstanceOf(NothingToCopyError);
    expect(write).not.toHaveBeenCalled();
    expect(writeText).not.toHaveBeenCalled();
  });

  it("surfaces copy failures as ordinary errors, not as 'nothing to copy'", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => ({ ok: false, status: 500 }) as Response));
    stubClipboard();
    await expect(copyMessageToClipboard(msg({
      content_type: "image",
      media_url: STORED("a.jpg"),
    }))).rejects.not.toBeInstanceOf(NothingToCopyError);
  });
});
