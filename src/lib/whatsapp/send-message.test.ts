import { afterEach, describe, expect, it, vi } from 'vitest';
import type { SupabaseClient } from '@supabase/supabase-js';

const { downloadChatMedia, signChatMediaUrl } = vi.hoisted(() => ({
  downloadChatMedia: vi.fn(),
  signChatMediaUrl: vi.fn(),
}));
vi.mock('@/lib/storage/chat-media-server', () => ({
  downloadChatMedia,
  signChatMediaUrl,
}));

const { sendTextMock, claimMock, markSentMock, markFailedMock } = vi.hoisted(
  () => ({
    sendTextMock: vi.fn(),
    claimMock: vi.fn(),
    markSentMock: vi.fn(),
    markFailedMock: vi.fn(),
  })
);
vi.mock('@/lib/whatsapp/meta-api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/whatsapp/meta-api')>()),
  sendTextMessage: sendTextMock,
}));
vi.mock('@/lib/whatsapp/encryption', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/whatsapp/encryption')>()),
  decrypt: () => 'decrypted-token',
  isLegacyFormat: () => false,
}));
vi.mock('@/lib/whatsapp/message-idempotency', () => ({
  claimOutboundMessage: claimMock,
  markOutboundSent: markSentMock,
  markOutboundFailed: markFailedMock,
}));

import { ForeignChatMediaError } from '@/lib/storage/chat-media';
import {
  mediaLinkForSend,
  sendMessageToConversation,
  uploadMediaForSend,
  SendMessageError,
  type SendMessageParams,
} from './send-message';

// A db that explodes if touched — these tests cover the param
// validation that MUST short-circuit before any query runs.
function noDb(): SupabaseClient {
  return {
    from() {
      throw new Error('db should not be queried for invalid params');
    },
  } as unknown as SupabaseClient;
}

async function expectSendError(
  params: SendMessageParams,
  status: number,
  messageMatch?: RegExp
) {
  await expect(
    sendMessageToConversation(noDb(), 'acct-1', params)
  ).rejects.toBeInstanceOf(SendMessageError);
  await sendMessageToConversation(noDb(), 'acct-1', params).catch(
    (e: SendMessageError) => {
      expect(e.status).toBe(status);
      if (messageMatch) expect(e.message).toMatch(messageMatch);
    }
  );
}

describe('sendMessageToConversation — param validation (pre-DB)', () => {
  const base = { conversationId: 'cv-1' };

  it('requires conversation_id and message_type', async () => {
    await expectSendError({ conversationId: '', messageType: 'text' }, 400);
    await expectSendError({ conversationId: 'cv-1', messageType: '' }, 400);
  });

  it('rejects an unsupported message_type', async () => {
    await expectSendError(
      { ...base, messageType: 'carrier-pigeon' },
      400,
      /Unsupported message_type/
    );
  });

  it('requires content_text for text messages', async () => {
    await expectSendError(
      { ...base, messageType: 'text' },
      400,
      /content_text is required/
    );
  });

  it('requires template_name for template messages', async () => {
    await expectSendError(
      { ...base, messageType: 'template' },
      400,
      /template_name is required/
    );
  });

  it('requires media_url for media kinds', async () => {
    for (const kind of ['image', 'video', 'document', 'audio']) {
      await expectSendError(
        { ...base, messageType: kind },
        400,
        /media_url is required/
      );
    }
  });

  it('rejects an over-long media caption (non-audio)', async () => {
    await expectSendError(
      {
        ...base,
        messageType: 'image',
        mediaUrl: 'https://x/y.jpg',
        contentText: 'a'.repeat(1025),
      },
      400,
      /1024-character limit/
    );
  });

  it('requires a valid interactive payload for interactive messages', async () => {
    // Missing payload entirely.
    await expectSendError(
      { ...base, messageType: 'interactive' },
      400,
      /payload is required/
    );
    // Too many buttons.
    await expectSendError(
      {
        ...base,
        messageType: 'interactive',
        interactivePayload: {
          kind: 'buttons',
          body: 'Pick one',
          buttons: [
            { id: 'a', title: 'A' },
            { id: 'b', title: 'B' },
            { id: 'c', title: 'C' },
            { id: 'd', title: 'D' },
          ],
        },
      },
      400,
      /at most 3 buttons/
    );
    // Over-long button title.
    await expectSendError(
      {
        ...base,
        messageType: 'interactive',
        interactivePayload: {
          kind: 'buttons',
          body: 'Pick one',
          buttons: [{ id: 'a', title: 'x'.repeat(21) }],
        },
      },
      400,
      /20-character limit/
    );
  });

  it('allows a long "caption" on audio (audio carries none) — so it reaches the DB', async () => {
    // Audio is exempt from the caption cap, so validation passes and we
    // proceed to the conversation lookup — proven by the stub throwing.
    const spy = vi.fn(() => {
      throw new Error('reached DB');
    });
    const db = { from: spy } as unknown as SupabaseClient;
    await expect(
      sendMessageToConversation(db, 'acct-1', {
        ...base,
        messageType: 'audio',
        mediaUrl: 'https://x/y.ogg',
        contentText: 'a'.repeat(2000),
      })
    ).rejects.toThrow('reached DB');
    expect(spy).toHaveBeenCalledWith('conversations');
  });
});

describe('SendMessageError', () => {
  it('carries a machine code and an HTTP status', () => {
    const e = new SendMessageError('meta_error', 'boom', 502);
    expect(e.code).toBe('meta_error');
    expect(e.status).toBe(502);
    expect(e).toBeInstanceOf(Error);
  });
});

// ============================================================
// Media upload — the link-vs-id decision.
//
// Handing Meta a `link` means Meta fetches the file at send time. When
// that fetch fails, Meta has ALREADY accepted the message and returned
// a wamid; the failure arrives minutes later as a `failed` status, long
// after the deal was closed as delivered on the strength of that
// acceptance. That is what happened on 24-ago-2026.
//
// Uploading first removes that window — but it must never make a send
// WORSE than it is today, so every give-up path falls back to the link.
// ============================================================

describe('uploadMediaForSend', () => {
  const MEDIA = 'https://cdn.example.com/account-1/captura.png';

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  /** Media fetch first, then the upload to Meta. */
  function fetchSequence(
    media: Partial<{ ok: boolean; type: string; length: string; bytes: number }>,
    upload?: { ok: boolean; body: unknown },
  ) {
    let call = 0;
    return vi.fn(async () => {
      call++;
      if (call === 1) {
        const headers = new Map<string, string>();
        if (media.type !== undefined) headers.set('content-type', media.type);
        if (media.length !== undefined) headers.set('content-length', media.length);
        return {
          ok: media.ok ?? true,
          status: media.ok === false ? 404 : 200,
          headers: { get: (k: string) => headers.get(k) ?? null },
          arrayBuffer: async () => new Uint8Array(media.bytes ?? 3).buffer,
        } as unknown as Response;
      }
      if (!upload) throw new Error('unexpected second fetch — no upload expected');
      return {
        ok: upload.ok,
        status: upload.ok ? 200 : 400,
        json: async () => upload.body,
      } as Response;
    });
  }

  it('uploads and returns the media id on the happy path', async () => {
    const fetchMock = fetchSequence(
      { type: 'image/png', length: '2048' },
      { ok: true, body: { id: 'media-abc' } },
    );
    vi.stubGlobal('fetch', fetchMock);

    const id = await uploadMediaForSend(MEDIA, 'phone-1', 'token-1');

    expect(id).toBe('media-abc');
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it('falls back to the link when the media cannot be fetched', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    vi.stubGlobal('fetch', fetchSequence({ ok: false }));

    expect(await uploadMediaForSend(MEDIA, 'phone-1', 'token-1')).toBeUndefined();
  });

  it('falls back when the object has no usable content-type', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    vi.stubGlobal('fetch', fetchSequence({ type: 'application/octet-stream' }));

    expect(await uploadMediaForSend(MEDIA, 'phone-1', 'token-1')).toBeUndefined();
  });

  it('falls back — without buffering — when the file is over the cap', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    const fetchMock = fetchSequence({
      type: 'video/mp4',
      length: String(64 * 1024 * 1024),
    });
    vi.stubGlobal('fetch', fetchMock);

    expect(await uploadMediaForSend(MEDIA, 'phone-1', 'token-1')).toBeUndefined();
    // Only the media fetch: it never reached the upload.
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it('falls back when Meta refuses the upload', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    vi.stubGlobal(
      'fetch',
      fetchSequence(
        { type: 'image/png' },
        { ok: false, body: { error: { message: 'Unsupported media type' } } },
      ),
    );

    expect(await uploadMediaForSend(MEDIA, 'phone-1', 'token-1')).toBeUndefined();
  });
});

// ============================================================
// chat-media URLs: the bucket is going private, so an anonymous
// fetch(publicUrl) would 4xx. Those URLs are read server-side with the
// service role; the `link` fallback is a signed URL.
// ============================================================

describe('uploadMediaForSend — chat-media URLs', () => {
  const ACCT = '3f2b1c7e-8a41-4c55-9d0e-6b7a1f2e3d4c';
  const CHAT_MEDIA = `https://abc.supabase.co/storage/v1/object/public/chat-media/account-${ACCT}/1-wa-9.png`;

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
    downloadChatMedia.mockReset();
    signChatMediaUrl.mockReset();
  });

  /** Only the Meta upload goes through fetch — the media itself must not. */
  function uploadOnlyFetch(body: unknown = { id: 'media-xyz' }) {
    return vi.fn(
      async (url: unknown) => ({ ok: true, status: 200, json: async () => body, url }) as unknown as Response,
    );
  }

  it('reads the object with the service role instead of fetching the URL', async () => {
    downloadChatMedia.mockResolvedValue({
      bytes: new Uint8Array(4).buffer,
      contentType: 'image/png',
    });
    const fetchMock = uploadOnlyFetch();
    vi.stubGlobal('fetch', fetchMock);

    const id = await uploadMediaForSend(CHAT_MEDIA, 'phone-1', 'token-1', undefined, ACCT);

    expect(id).toBe('media-xyz');
    expect(downloadChatMedia).toHaveBeenCalledWith(`account-${ACCT}/1-wa-9.png`, ACCT);
    // Exactly one fetch: the upload to Meta, not the anonymous media GET.
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(String(fetchMock.mock.calls[0][0])).toContain('/phone-1/media');
  });

  it('falls back to the link when the object cannot be read', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    downloadChatMedia.mockResolvedValue(null);
    const fetchMock = uploadOnlyFetch();
    vi.stubGlobal('fetch', fetchMock);

    expect(await uploadMediaForSend(CHAT_MEDIA, 'phone-1', 'token-1', undefined, ACCT)).toBeUndefined();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('keeps the content-type and size guards', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    const fetchMock = uploadOnlyFetch();
    vi.stubGlobal('fetch', fetchMock);

    downloadChatMedia.mockResolvedValueOnce({
      bytes: new Uint8Array(4).buffer,
      contentType: 'application/octet-stream',
    });
    expect(await uploadMediaForSend(CHAT_MEDIA, 'phone-1', 'token-1', undefined, ACCT)).toBeUndefined();

    downloadChatMedia.mockResolvedValueOnce({
      bytes: new ArrayBuffer(17 * 1024 * 1024),
      contentType: 'video/mp4',
    });
    expect(await uploadMediaForSend(CHAT_MEDIA, 'phone-1', 'token-1', undefined, ACCT)).toBeUndefined();
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

describe('mediaLinkForSend', () => {
  const ACCT = '3f2b1c7e-8a41-4c55-9d0e-6b7a1f2e3d4c';
  const CHAT_MEDIA = `https://abc.supabase.co/storage/v1/object/public/chat-media/account-${ACCT}/1-wa-9.png`;

  afterEach(() => {
    signChatMediaUrl.mockReset();
  });

  it('signs chat-media URLs for 24 h', async () => {
    signChatMediaUrl.mockResolvedValue('https://signed.example/x?token=t');
    expect(await mediaLinkForSend(CHAT_MEDIA, ACCT)).toBe('https://signed.example/x?token=t');
    expect(signChatMediaUrl).toHaveBeenCalledWith(CHAT_MEDIA, 24 * 60 * 60, ACCT);
  });

  it('leaves other URLs untouched', async () => {
    expect(await mediaLinkForSend('https://cdn.example.com/a.png', ACCT)).toBe(
      'https://cdn.example.com/a.png',
    );
    expect(signChatMediaUrl).not.toHaveBeenCalled();
  });
});

describe('chat-media account scoping on send', () => {
  const ACCT = '3f2b1c7e-8a41-4c55-9d0e-6b7a1f2e3d4c';
  const OTHER = '9a8b7c6d-1111-4222-8333-444455556666';
  const FOREIGN = `https://abc.supabase.co/storage/v1/object/public/chat-media/account-${OTHER}/1-wa-9.png`;

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
    downloadChatMedia.mockReset();
    signChatMediaUrl.mockReset();
  });

  it("does not download or upload another account's object", async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);

    expect(await uploadMediaForSend(FOREIGN, 'phone-1', 'token-1', undefined, ACCT)).toBeUndefined();
    expect(downloadChatMedia).not.toHaveBeenCalled();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('fails closed when the account is unknown', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await uploadMediaForSend(FOREIGN, 'phone-1', 'token-1')).toBeUndefined();
    expect(downloadChatMedia).not.toHaveBeenCalled();
  });

  it("does not sign a link for another account's object", async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    await expect(mediaLinkForSend(FOREIGN, ACCT)).rejects.toBeInstanceOf(ForeignChatMediaError);
    expect(signChatMediaUrl).not.toHaveBeenCalled();
  });

  it('a send with a foreign chat-media URL fails cleanly as bad_request, before Meta', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
        const err = await sendMessageToConversation(noDb(), ACCT, {
      conversationId: 'cv-1',
      messageType: 'image',
      mediaUrl: FOREIGN,
    }).catch((e) => e);

    expect(err).toBeInstanceOf(SendMessageError);
    expect(err.status).toBe(400);
    expect(err.code).toBe('bad_request');
    expect(fetchMock).not.toHaveBeenCalled();
    expect(downloadChatMedia).not.toHaveBeenCalled();
    expect(signChatMediaUrl).not.toHaveBeenCalled();
  });
});

/** A db that answers the conversation + config reads and swallows writes. */
function turnDb() {
  const updates: unknown[] = [];
  const db = {
    from(table: string) {
      if (table === 'conversations') {
        return {
          select() {
            return {
              eq() {
                return {
                  eq() {
                    return {
                      async single() {
                        return {
                          data: {
                            id: 'conv-1',
                            contact: { id: 'c-1', phone: '+16204301521' },
                          },
                          error: null,
                        };
                      },
                    };
                  },
                };
              },
            };
          },
          update(patch: unknown) {
            updates.push(patch);
            return {
              eq() {
                return Promise.resolve({ error: null });
              },
            };
          },
        };
      }
      if (table === 'whatsapp_config') {
        return {
          select() {
            return {
              eq() {
                return {
                  async single() {
                    return {
                      data: {
                        id: 'w-1',
                        phone_number_id: 'p-1',
                        access_token: 'enc',
                      },
                      error: null,
                    };
                  },
                };
              },
            };
          },
        };
      }
      throw new Error(`unexpected table ${table}`);
    },
  };
  return { db: db as unknown as SupabaseClient, updates };
}

describe('sendMessageToConversation — turn idempotency', () => {
  const base: SendMessageParams = {
    conversationId: 'conv-1',
    messageType: 'text',
    contentText: 'hola',
    aiGenerated: true,
    idempotencyKey: 'conv-1:wamid-1',
  };

  afterEach(() => {
    claimMock.mockReset();
    sendTextMock.mockReset();
    markSentMock.mockReset();
    markFailedMock.mockReset();
  });

  it('does not send when the turn already has its message', async () => {
    claimMock.mockResolvedValue({
      kind: 'existing',
      messageId: 'm-old',
      whatsappMessageId: 'wamid-A',
    });
    const { db } = turnDb();

    const result = await sendMessageToConversation(db, 'acct-1', base);

    expect(result).toEqual({ messageId: 'm-old', whatsappMessageId: 'wamid-A' });
    expect(sendTextMock).not.toHaveBeenCalled();
    expect(markSentMock).not.toHaveBeenCalled();
  });

  it('claims before sending and records the wamid on the claimed row', async () => {
    claimMock.mockResolvedValue({ kind: 'claimed', messageId: 'm-new' });
    sendTextMock.mockResolvedValue({ messageId: 'wamid-Z' });
    const { db } = turnDb();

    const result = await sendMessageToConversation(db, 'acct-1', base);

    expect(claimMock).toHaveBeenCalledWith(
      db,
      expect.objectContaining({
        idempotency_key: 'conv-1:wamid-1',
        content_text: 'hola',
      })
    );
    expect(sendTextMock).toHaveBeenCalledTimes(1);
    expect(markSentMock).toHaveBeenCalledWith(db, 'm-new', 'wamid-Z');
    expect(result).toEqual({ messageId: 'm-new', whatsappMessageId: 'wamid-Z' });
  });

  it('refuses before Meta when the turn cannot be recorded', async () => {
    claimMock.mockResolvedValue({ kind: 'failed', error: 'statement timeout' });
    const { db } = turnDb();

    await expect(sendMessageToConversation(db, 'acct-1', base)).rejects.toBeInstanceOf(
      SendMessageError
    );
    expect(sendTextMock).not.toHaveBeenCalled();
  });
});
