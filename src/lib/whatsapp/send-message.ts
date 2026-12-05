// ============================================================
// Outbound message send — the core that both the dashboard's
// `/api/whatsapp/send` route and the public `/api/v1/messages`
// endpoint call.
//
// Given a conversation and message params, this:
//   1. validates the params for the message type,
//   2. loads the conversation + contact + WhatsApp config,
//   3. sends to Meta (with phone-variant retry + contact auto-fix),
//   4. persists the message + updates the conversation,
//   5. pauses any active Flow run for the contact (agent stepped in).
//
// It is transport-agnostic: it takes a `SupabaseClient` and an
// `accountId` and throws `SendMessageError` on failure. The callers
// own auth, rate-limiting, body parsing, and mapping the error to
// their respective response shapes (internal `{ error }` vs the v1
// envelope). Behaviour is identical to the original inline route —
// this is a straight extraction so the public endpoint can reuse it
// without duplicating ~250 lines of Meta plumbing.
// ============================================================

import type { SupabaseClient } from '@supabase/supabase-js';

import {
  sendTextMessage,
  sendTemplateMessage,
  sendMediaMessage,
  sendInteractiveButtons,
  sendInteractiveList,
  sendInteractiveCtaUrl,
  uploadMediaToMeta,
  type MediaKind,
} from '@/lib/whatsapp/meta-api';
import {
  validateInteractivePayload,
  interactivePayloadPreviewText,
  type InteractiveMessagePayload,
} from '@/lib/whatsapp/interactive';
import { decrypt, encrypt, isLegacyFormat } from '@/lib/whatsapp/encryption';
import { supabaseAdmin } from '@/lib/flows/admin-client';
import {
  sanitizePhoneForMeta,
  isValidE164,
  phoneVariants,
  isRecipientNotAllowedError,
} from '@/lib/whatsapp/phone-utils';
import type { MessageTemplate } from '@/types';
import { isMessageTemplate } from '@/lib/whatsapp/template-row-guard';
import { renderTemplateBody } from '@/lib/whatsapp/template-send-builder';
import {
  ForeignChatMediaError,
  assertChatMediaAccount,
} from '@/lib/storage/chat-media';
import {
  downloadChatMedia,
  signChatMediaUrl,
} from '@/lib/storage/chat-media-server';
import {
  claimOutboundMessage,
  markOutboundFailed,
  markOutboundSent,
} from '@/lib/whatsapp/message-idempotency';

export const MEDIA_KINDS = ['image', 'video', 'document', 'audio'] as const;
export const VALID_MESSAGE_TYPES = [
  'text',
  'template',
  'interactive',
  ...MEDIA_KINDS,
] as const;

/**
 * Typed failure with a machine `code` and a suggested HTTP `status`.
 * Callers map it to their own response shape (`toErrorResponse` for
 * the dashboard route, the v1 envelope for the public endpoint).
 */
export class SendMessageError extends Error {
  readonly code: string;
  readonly status: number;
  /**
   * Set only when the message ALREADY REACHED Meta and the failure
   * happened afterwards — today that means `db_error`, where the
   * customer has the message but the `messages` row did not save.
   *
   * Without it, "Meta refused" and "Meta accepted, we failed to
   * record it" are indistinguishable to the caller, and a caller that
   * retries the second one sends the customer the same thing twice.
   * Its presence is the signal NOT to retry the send.
   *
   * Absent for every failure before or during the Meta call
   * (`bad_request`, `not_found`, `meta_error`, …).
   */
  readonly whatsappMessageId?: string;
  constructor(
    code: string,
    message: string,
    status: number,
    whatsappMessageId?: string,
  ) {
    super(message);
    this.name = 'SendMessageError';
    this.code = code;
    this.status = status;
    this.whatsappMessageId = whatsappMessageId;
  }
}

export interface SendMessageParams {
  conversationId: string;
  messageType: string;
  contentText?: string | null;
  mediaUrl?: string | null;
  filename?: string | null;
  templateName?: string | null;
  templateLanguage?: string | null;
  /** Legacy positional body params (only used if messageParams.body unset). */
  templateParams?: string[];
  /** Structured template params (header/body/buttons). */
  templateMessageParams?: unknown;
  /** Structured payload for `messageType === 'interactive'`. */
  interactivePayload?: InteractiveMessagePayload | null;
  replyToMessageId?: string | null;
  /**
   * Marks the message as AI-generated (sender is an automation, not a
   * human agent). The public API (`/api/v1/messages`) sets it true; the
   * dashboard send (human) leaves it false.
   */
  aiGenerated?: boolean;
  /** Who wrote it, when a person is behind it. Only the dashboard send route
   *  passes it; the bot and the public API leave it unset (NULL). */
  senderId?: string | null;
  /**
   * True when this send is a system/panel action (a delivery proof
   * image, e.g.) rather than a person typing in the chat — B2.2. Stored
   * on the row so the Cerebro workflow's `humano_reciente` check can
   * ignore it too; the dashboard route also reads this same flag to
   * decide whether to yield the conversation to a human, since doing
   * that for the panel's own automated delivery would be exactly the
   * bug this exists to avoid.
   */
  isPanelAction?: boolean;
  /**
   * Turn key (migration 479 `cerebro_clave_turno`). When set, the row is
   * persisted BEFORE the Meta call and a duplicate key returns the existing
   * message instead of sending again; a retried bot turn cannot send twice.
   * Panel and human sends leave it unset and keep send-then-insert.
   */
  idempotencyKey?: string | null;
}

export interface SendMessageResult {
  /** Our `messages.id` (the persisted row). */
  messageId: string;
  /** Meta's `wamid` for the delivered message. */
  whatsappMessageId: string;
}

/**
 * Send a message in an existing conversation and persist it.
 *
 * `db` may be an RLS-scoped user client (dashboard) or the service-
 * role client (public API) — every query is filtered by `accountId`
 * either way, so tenancy holds regardless of which client is passed.
 */
/**
 * Validate the message-shape params (type, required content, caption
 * cap) independently of any DB state, throwing `SendMessageError` on a
 * bad payload. Exported so a caller can reject a malformed request
 * *before* it finds-or-creates a contact/conversation — otherwise an
 * invalid payload leaves an orphan empty conversation behind. The send
 * core calls this too, so validation can't be skipped.
 */
export function validateSendMessageParams(params: {
  messageType: string;
  contentText?: string | null;
  mediaUrl?: string | null;
  templateName?: string | null;
  interactivePayload?: InteractiveMessagePayload | null;
}): void {
  const { messageType, contentText, mediaUrl, templateName, interactivePayload } =
    params;

  if (!messageType) {
    throw new SendMessageError('bad_request', 'message_type is required', 400);
  }

  const isMediaKind = (MEDIA_KINDS as readonly string[]).includes(messageType);

  if (!(VALID_MESSAGE_TYPES as readonly string[]).includes(messageType)) {
    throw new SendMessageError(
      'bad_request',
      `Unsupported message_type "${messageType}"`,
      400
    );
  }

  if (messageType === 'text' && !contentText) {
    throw new SendMessageError(
      'bad_request',
      'content_text is required for text messages',
      400
    );
  }

  if (messageType === 'template' && !templateName) {
    throw new SendMessageError(
      'bad_request',
      'template_name is required for template messages',
      400
    );
  }

  // Interactive: validate the full structured payload against Meta's
  // limits up front so a bad payload 400s before we touch Meta.
  if (messageType === 'interactive') {
    const result = validateInteractivePayload(interactivePayload);
    if (!result.ok) {
      throw new SendMessageError('bad_request', result.error, 400);
    }
  }

  if (isMediaKind && !mediaUrl) {
    throw new SendMessageError(
      'bad_request',
      `media_url is required for ${messageType} messages`,
      400
    );
  }

  // Meta caps media captions at 1024 chars (audio carries none).
  if (
    isMediaKind &&
    messageType !== 'audio' &&
    typeof contentText === 'string' &&
    contentText.length > 1024
  ) {
    throw new SendMessageError(
      'bad_request',
      'Caption exceeds the 1024-character limit',
      400
    );
  }
}

/**
 * Ceiling for what we will pull into memory to re-upload. Meta's own
 * limits are lower for everything except documents (100 MB), so this
 * is a guard on the server, not a policy: anything bigger goes out as
 * a `link` exactly as before rather than being buffered here.
 */
const MAX_META_UPLOAD_BYTES = 16 * 1024 * 1024;

/** Lifetime of the signed `link` fallback for private chat-media. */
const MEDIA_LINK_TTL_SECONDS = 24 * 60 * 60;

/**
 * The URL Meta should pull when the upload path is not used. A stored
 * chat-media URL stops working anonymously once the bucket is private, so
 * it is swapped for a signed one; every other URL is sent as-is.
 */
export async function mediaLinkForSend(
  mediaUrl: string,
  accountId?: string,
): Promise<string> {
  // Throws for another account's object: no signed link may be minted.
  if (!assertChatMediaAccount(mediaUrl, accountId)) return mediaUrl;
  return signChatMediaUrl(mediaUrl, MEDIA_LINK_TTL_SECONDS, accountId!);
}

/**
 * Get the bytes + content-type of the media to send, or `undefined` (after
 * logging why) when the caller should fall back to the link. chat-media
 * objects are read with the service role; any other URL is fetched
 * anonymously, exactly as before.
 */
async function fetchMediaBytes(
  mediaUrl: string,
  accountId?: string,
): Promise<{ bytes: ArrayBuffer; mimeType: string } | undefined> {
  const chatMediaPath = assertChatMediaAccount(mediaUrl, accountId);
  let bytes: ArrayBuffer;
  let mimeType: string;

  if (chatMediaPath) {
    const media = await downloadChatMedia(chatMediaPath, accountId!);
    if (!media) {
      console.error(
        '[send-message] could not read chat-media object to upload; sending as link'
      );
      return undefined;
    }
    mimeType = media.contentType.split(';')[0].trim();
    if (!hasUsableMimeType(mimeType)) return undefined;
    bytes = media.bytes;
  } else {
    const res = await fetch(mediaUrl);
    if (!res.ok) {
      console.error(
        `[send-message] could not fetch media to upload (${res.status}); sending as link`
      );
      return undefined;
    }

    // Trust the declared length first so an oversized object is not
    // buffered at all; re-check after reading, since it may be absent.
    const declared = Number(res.headers.get('content-length') ?? '');
    if (Number.isFinite(declared) && declared > MAX_META_UPLOAD_BYTES) {
      console.warn(
        `[send-message] media is ${declared} bytes, over the upload cap; sending as link`
      );
      return undefined;
    }

    mimeType = (res.headers.get('content-type') ?? '').split(';')[0].trim();
    if (!hasUsableMimeType(mimeType)) return undefined;
    bytes = await res.arrayBuffer();
  }

  if (bytes.byteLength > MAX_META_UPLOAD_BYTES) {
    console.warn(
      `[send-message] media is ${bytes.byteLength} bytes, over the upload cap; sending as link`
    );
    return undefined;
  }
  return { bytes, mimeType };
}

/**
 * Meta rejects a generic content-type, and guessing one from the
 * extension is how you send a .png labelled as a .jpeg. If the object
 * cannot tell us what it is, the link path can still work.
 */
function hasUsableMimeType(mimeType: string): boolean {
  if (mimeType && mimeType !== 'application/octet-stream') return true;
  console.warn(
    `[send-message] media has no usable content-type ("${mimeType}"); sending as link`
  );
  return false;
}

/**
 * Fetch the media we are about to send and hand the bytes to Meta,
 * returning the `media_id`. Returns `undefined` when that could not be
 * done — the caller then falls back to sending the public link.
 *
 * Never throws: a failure here must degrade to today's behaviour, not
 * take down a send. Every give-up path logs, so a systematic failure
 * shows up in the pm2 log instead of silently costing us the upload.
 *
 * Exported as a test seam — the fallback is the whole reason this can
 * be deployed onto a live business, so it is worth pinning directly.
 */
export async function uploadMediaForSend(
  mediaUrl: string,
  phoneNumberId: string,
  accessToken: string,
  filename?: string,
  accountId?: string,
): Promise<string | undefined> {
  try {
    const fetched = await fetchMediaBytes(mediaUrl, accountId);
    if (!fetched) return undefined;
    const { bytes, mimeType } = fetched;

    const { mediaId } = await uploadMediaToMeta({
      phoneNumberId,
      accessToken,
      bytes,
      mimeType,
      fileName: filename || mediaUrl.split('/').pop() || 'file',
    });
    return mediaId;
  } catch (err) {
    console.error(
      '[send-message] media upload to Meta failed; sending as link:',
      err instanceof Error ? err.message : err
    );
    return undefined;
  }
}

export async function sendMessageToConversation(
  db: SupabaseClient,
  accountId: string,
  params: SendMessageParams
): Promise<SendMessageResult> {
  const {
    conversationId,
    messageType,
    contentText,
    mediaUrl,
    filename,
    templateName,
    templateLanguage,
    templateParams,
    templateMessageParams,
    interactivePayload,
    replyToMessageId,
    aiGenerated,
    senderId,
    isPanelAction,
    idempotencyKey,
  } = params;

  if (!conversationId) {
    throw new SendMessageError(
      'bad_request',
      'conversation_id is required',
      400
    );
  }

  validateSendMessageParams({
    messageType,
    contentText,
    mediaUrl,
    templateName,
    interactivePayload,
  });

  const isMediaKind = (MEDIA_KINDS as readonly string[]).includes(messageType);

  // The server reads/signs chat-media with the service role, so a URL
  // pointing at another account's object must be refused up front — before
  // any DB, storage or Meta call.
  if (isMediaKind) {
    try {
      assertChatMediaAccount(mediaUrl, accountId);
    } catch (err) {
      if (err instanceof ForeignChatMediaError) {
        throw new SendMessageError(
          'bad_request',
          'media_url does not belong to this account',
          400
        );
      }
      throw err;
    }
  }

  // Conversation + contact, account-scoped.
  const { data: conversation, error: convError } = await db
    .from('conversations')
    .select('*, contact:contacts(*)')
    .eq('id', conversationId)
    .eq('account_id', accountId)
    .single();

  if (convError || !conversation) {
    throw new SendMessageError('not_found', 'Conversation not found', 404);
  }

  const contact = conversation.contact;
  if (!contact?.phone) {
    throw new SendMessageError(
      'bad_request',
      'Contact phone number not found',
      400
    );
  }

  const sanitizedPhone = sanitizePhoneForMeta(contact.phone);
  if (!isValidE164(sanitizedPhone)) {
    throw new SendMessageError(
      'bad_request',
      'Invalid phone number format',
      400
    );
  }

  // WhatsApp config, account-scoped.
  const { data: config, error: configError } = await db
    .from('whatsapp_config')
    .select('*')
    .eq('account_id', accountId)
    .single();

  if (configError || !config) {
    throw new SendMessageError(
      'whatsapp_not_configured',
      'WhatsApp not configured. Please set up your WhatsApp integration first.',
      400
    );
  }

  const accessToken = decrypt(config.access_token);

  // Self-heal legacy CBC ciphertexts. Fire-and-forget; idempotent.
  if (isLegacyFormat(config.access_token)) {
    void db
      .from('whatsapp_config')
      .update({ access_token: encrypt(accessToken) })
      .eq('id', config.id)
      .then(({ error }: { error: { message: string } | null }) => {
        if (error) {
          console.warn(
            '[send-message] access_token GCM upgrade failed:',
            error.message
          );
        }
      });
  }

  // Resolve the reply target to its Meta message_id. The parent must
  // belong to this same conversation — otherwise a caller could quote
  // messages they can't see by guessing UUIDs.
  let contextMessageId: string | undefined;
  if (replyToMessageId) {
    const { data: parent, error: parentError } = await db
      .from('messages')
      .select('message_id, conversation_id')
      .eq('id', replyToMessageId)
      .eq('conversation_id', conversationId)
      .maybeSingle();

    if (parentError || !parent) {
      throw new SendMessageError(
        'bad_request',
        'reply_to_message_id not found in this conversation',
        400
      );
    }
    if (!parent.message_id) {
      console.warn(
        '[send-message] reply target has no Meta message_id; sending without context'
      );
    } else {
      contextMessageId = parent.message_id;
    }
  }

  // Template row (for header + button components). isMessageTemplate
  // guards against a malformed local row crashing the send-builder.
  let templateRow: MessageTemplate | null = null;
  if (messageType === 'template' && templateName) {
    const { data } = await db
      .from('message_templates')
      .select('*')
      .eq('account_id', accountId)
      .eq('name', templateName)
      .eq('language', templateLanguage || 'en_US')
      .maybeSingle();
    if (data && !isMessageTemplate(data)) {
      throw new SendMessageError(
        'template_malformed',
        'Template row is malformed locally — run "Sync from Meta" in Settings to repair it.',
        500
      );
    }
    templateRow = data ?? null;
  }

  // The Meta template delivery contains only the template name/components.
  // Persist the resolved body locally as well, so operators can read exactly
  // what the customer received in the shared inbox. Dashboard sends already
  // pass contentText, while API/automation sends commonly do not.
  const templateBodyParams =
    templateMessageParams &&
    typeof templateMessageParams === 'object' &&
    !Array.isArray(templateMessageParams) &&
    Array.isArray((templateMessageParams as { body?: unknown }).body)
      ? ((templateMessageParams as { body: unknown[] }).body)
      : (templateParams ?? []);
  const persistedContentText =
    messageType === 'template' && templateRow
      ? renderTemplateBody(templateRow.body_text, templateBodyParams)
      : contentText ?? null;

  // ------------------------------------------------------------
  // Media: hand Meta the bytes, not a link.
  //
  // Uploading first turns "Meta accepted it and failed to fetch the
  // file ten minutes later" into a plain error we get right here,
  // before anything is persisted or any deal is closed on the strength
  // of a fake success (the 24-ago-2026 failure — see uploadMediaToMeta).
  //
  // Done ONCE, outside `attempt`: that runs per phone-number variant,
  // and re-uploading the same file on every variant would be wasteful.
  //
  // Deliberately best-effort. If the upload cannot be done — the object
  // is unreachable, too big, an unusable content-type, Meta refuses —
  // we fall back to `link`, which is exactly today's behaviour. This
  // change must not be able to break a send that works today.
  let metaMediaId: string | undefined;
  if (isMediaKind && mediaUrl) {
    metaMediaId = await uploadMediaForSend(
      mediaUrl,
      config.phone_number_id,
      accessToken,
      filename || undefined,
      accountId,
    );
  }

  // The row this message will occupy. With a turn key it is inserted BEFORE
  // the Meta call: a failure after the send leaves a record (status
  // 'sending'), and a retried turn finds the row and does not send twice.
  const interactiveBody =
    messageType === 'interactive' ? interactivePayload!.body : null;
  const messageRow = {
    conversation_id: conversationId,
    sender_type: 'agent' as const,
    content_type: messageType,
    content_text: interactiveBody ?? persistedContentText,
    media_url: mediaUrl || null,
    template_name: templateName || null,
    interactive_payload:
      messageType === 'interactive' ? interactivePayload : null,
    reply_to_message_id: replyToMessageId || null,
    ai_generated: aiGenerated ?? false,
    sender_id: senderId ?? null,
    is_panel_action: isPanelAction ?? false,
  };

  let claimedMessageId: string | null = null;
  if (idempotencyKey) {
    const claim = await claimOutboundMessage(db, {
      ...messageRow,
      idempotency_key: idempotencyKey,
    });
    if (claim.kind === 'existing') {
      return {
        messageId: claim.messageId,
        whatsappMessageId: claim.whatsappMessageId,
      };
    }
    if (claim.kind === 'failed') {
      throw new SendMessageError(
        'db_error',
        `Could not record the outbound message: ${claim.error}`,
        500
      );
    }
    claimedMessageId = claim.messageId;
  }

  const attempt = async (phone: string): Promise<string> => {
    if (messageType === 'template') {
      const result = await sendTemplateMessage({
        phoneNumberId: config.phone_number_id,
        accessToken,
        to: phone,
        templateName: templateName!,
        language: templateLanguage || 'en_US',
        template: templateRow ?? undefined,
        messageParams: templateMessageParams ?? undefined,
        params: templateParams || [],
        contextMessageId,
        accountId,
      });
      return result.messageId;
    }
    if (isMediaKind) {
      const result = await sendMediaMessage({
        phoneNumberId: config.phone_number_id,
        accessToken,
        to: phone,
        kind: messageType as MediaKind,
        link: metaMediaId ? mediaUrl! : await mediaLinkForSend(mediaUrl!, accountId),
        mediaId: metaMediaId,
        caption: contentText || undefined,
        filename: filename || undefined,
        contextMessageId,
      });
      return result.messageId;
    }
    if (messageType === 'interactive') {
      const p = interactivePayload!;
      if (p.kind === 'buttons') {
        const result = await sendInteractiveButtons({
          phoneNumberId: config.phone_number_id,
          accessToken,
          to: phone,
          bodyText: p.body,
          headerText: p.header || undefined,
          footerText: p.footer || undefined,
          buttons: p.buttons,
          contextMessageId,
        });
        return result.messageId;
      }
      if (p.kind === 'cta_url') {
        const result = await sendInteractiveCtaUrl({
          phoneNumberId: config.phone_number_id,
          accessToken,
          to: phone,
          bodyText: p.body,
          buttonLabel: p.button_label,
          url: p.url,
          headerText: p.header || undefined,
          footerText: p.footer || undefined,
          contextMessageId,
        });
        return result.messageId;
      }
      const result = await sendInteractiveList({
        phoneNumberId: config.phone_number_id,
        accessToken,
        to: phone,
        bodyText: p.body,
        buttonLabel: p.button_label,
        headerText: p.header || undefined,
        footerText: p.footer || undefined,
        sections: p.sections,
        contextMessageId,
      });
      return result.messageId;
    }
    const result = await sendTextMessage({
      phoneNumberId: config.phone_number_id,
      accessToken,
      to: phone,
      text: contentText!,
      contextMessageId,
    });
    return result.messageId;
  };

  // Send via Meta — retry across phone-number variants if Meta rejects
  // with "recipient not in allowed list"; persist a working variant
  // back to the contact so the next send goes straight through.
  let waMessageId = '';
  let workingPhone = sanitizedPhone;
  try {
    const variants = phoneVariants(sanitizedPhone);
    let lastError: unknown = null;

    for (const variant of variants) {
      try {
        waMessageId = await attempt(variant);
        workingPhone = variant;
        lastError = null;
        break;
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        if (!isRecipientNotAllowedError(message)) {
          throw err;
        }
        lastError = err;
        console.warn(
          `[send-message] variant "${variant}" rejected by Meta, trying next…`
        );
      }
    }

    if (lastError) throw lastError;
  } catch (err) {
    const message =
      err instanceof Error ? err.message : 'Unknown Meta API error';
    console.error('[send-message] Meta send failed for all variants:', message);
    if (claimedMessageId) {
      await markOutboundFailed(db, claimedMessageId, message);
    }
    throw new SendMessageError('meta_error', `Meta API error: ${message}`, 502);
  }

  if (workingPhone !== sanitizedPhone) {
    console.log(
      `[send-message] Auto-corrected contact phone: ${sanitizedPhone} → ${workingPhone}`
    );
    await db
      .from('contacts')
      .update({ phone: workingPhone })
      .eq('id', contact.id);
  }

  // Persist (or settle) the sent message. Field names MUST match the
  // messages schema (see 001_initial_schema.sql). Interactive messages
  // persist the body as content_text (so the conversation-list preview reads
  // sensibly) plus the full structured payload so the thread can re-render
  // the buttons / rows.
  //
  // With a turn key the row already exists (claimed before Meta); the send
  // only records the wamid. Without one this is the original insert-after-
  // send path, unchanged.
  let finalMessageId: string;
  if (claimedMessageId) {
    await markOutboundSent(db, claimedMessageId, waMessageId);
    finalMessageId = claimedMessageId;
  } else {
    const { data: messageRecord, error: msgError } = await db
      .from('messages')
      .insert({
        ...messageRow,
        message_id: waMessageId,
        status: 'sent',
      })
      .select()
      .single();

    if (msgError) {
      console.error('[send-message] error inserting sent message:', msgError);
      // The customer HAS this message. Carry the wamid out with the
      // error so the caller can tell "never sent" from "sent but not
      // recorded" — the two need opposite recovery, and guessing wrong
      // means sending it a second time.
      throw new SendMessageError(
        'db_error',
        `Message sent to Meta but failed to save to DB: ${msgError.message}`,
        500,
        waMessageId
      );
    }
    finalMessageId = messageRecord.id;
  }

  const lastMessageText =
    messageType === 'interactive'
      ? interactivePayloadPreviewText(interactivePayload!)
      : persistedContentText || `[${messageType}]`;

  await db
    .from('conversations')
    .update({
      last_message_text: lastMessageText,
      last_message_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    })
    .eq('id', conversationId);

  // Pause any active Flow run for this contact — the agent stepping in
  // is the strongest "yield, human is here" signal. Best-effort.
  try {
    const { error: pauseErr } = await supabaseAdmin()
      .from('flow_runs')
      .update({
        status: 'paused_by_agent',
        ended_at: new Date().toISOString(),
        end_reason: 'agent_replied',
      })
      .eq('account_id', accountId)
      .eq('contact_id', contact.id)
      .eq('status', 'active');
    if (pauseErr) {
      console.error('[flows] pause-on-agent-send failed:', pauseErr.message);
    }
  } catch (err) {
    console.error(
      '[flows] pause-on-agent-send threw:',
      err instanceof Error ? err.message : err
    );
  }

  return { messageId: finalMessageId, whatsappMessageId: waMessageId };
}
