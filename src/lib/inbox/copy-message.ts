// ============================================================
// What "Copy" means for a message, in one place.
//
// The bubble toolbar must not re-derive this rule per content type.
// An image copies as an image (its caption rides along as text); every
// other type copies its text. The image predicate is shared with the
// toolbar so the label and the native-context-menu behaviour can never
// disagree with what gets copied.
// ============================================================

import type { Message } from '@/types';
import { toChatMediaSrc } from '@/lib/storage/chat-media';
import { copyImageToClipboard } from '@/lib/storage/copy-image';

/** There is nothing on this message that can be copied. */
export class NothingToCopyError extends Error {
  constructor() {
    super('message has nothing to copy');
    this.name = 'NothingToCopyError';
  }
}

type CopyableMessage = Pick<Message, 'content_type' | 'content_text' | 'media_url'>;

/**
 * The same-origin `src` to copy for an image message, or null when the
 * message is not an image or has no media.
 */
export function copyableImageSrc(message: CopyableMessage): string | null {
  if (message.content_type !== 'image' || !message.media_url) return null;
  return toChatMediaSrc(message.media_url);
}

export async function copyMessageToClipboard(message: CopyableMessage): Promise<void> {
  const imageSrc = copyableImageSrc(message);
  if (imageSrc) {
    await copyImageToClipboard(imageSrc, message.content_text ?? null);
    return;
  }
  const text = message.content_text ?? '';
  if (!text) throw new NothingToCopyError();
  await navigator.clipboard.writeText(text);
}
