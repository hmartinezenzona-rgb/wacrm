// ============================================================
// Copy an image message to the OS clipboard.
//
// The async clipboard API only accepts image/png in practice (Chrome
// rejects image/jpeg), so anything else is re-encoded through a canvas
// first. The bytes are fetched from a same-origin URL — the chat-media
// proxy or the WhatsApp media proxy — so no CORS negotiation is needed.
// ============================================================

/** Re-encode any browser-decodable image to PNG. */
export async function toPngBlob(blob: Blob): Promise<Blob> {
  if (blob.type === 'image/png') return blob;
  const bitmap = await createImageBitmap(blob);
  try {
    const canvas = document.createElement('canvas');
    canvas.width = bitmap.width;
    canvas.height = bitmap.height;
    const ctx = canvas.getContext('2d');
    if (!ctx) throw new Error('2d canvas unavailable');
    ctx.drawImage(bitmap, 0, 0);
    return await new Promise<Blob>((resolve, reject) => {
      canvas.toBlob(
        (out) => (out ? resolve(out) : reject(new Error('PNG encoding failed'))),
        'image/png',
      );
    });
  } finally {
    bitmap.close();
  }
}

/**
 * Put `src` on the clipboard as an image. When `text` is given (the
 * photo's caption) it rides along as text/plain, so pasting into a text
 * field still works.
 */
export async function copyImageToClipboard(
  src: string,
  text?: string | null,
): Promise<void> {
  if (typeof ClipboardItem === 'undefined' || !navigator.clipboard?.write) {
    throw new Error('image clipboard unsupported');
  }
  const res = await fetch(src, { credentials: 'same-origin' });
  if (!res.ok) throw new Error(`image fetch failed: ${res.status}`);
  const png = await toPngBlob(await res.blob());
  const contents: Record<string, Blob> = { 'image/png': png };
  if (text) contents['text/plain'] = new Blob([text], { type: 'text/plain' });
  await navigator.clipboard.write([new ClipboardItem(contents)]);
}
