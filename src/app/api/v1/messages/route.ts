// ============================================================
// POST /api/v1/messages — send a WhatsApp message via the public API.
//
// The headline public endpoint (issue #245). Unlike the dashboard's
// `/api/whatsapp/send` (which takes an internal `conversation_id`),
// this takes a phone number — what an external automation actually
// has — resolves-or-creates the contact + conversation, then runs the
// same shared send core.
//
// Auth: API key with the `messages:send` scope. Account context (and
// the service-role client) come from `requireApiKey`.
//
// Body:
//   {
//     "to": "+14155550123",                 // required, E.164
//     "type": "text",                        // text|template|image|video|document|audio (default: text)
//     "text": "Hello!",                      // text body, or media caption
//     "media_url": "https://…/file.pdf",     // required for image/video/document/audio
//     "filename": "invoice.pdf",             // optional, document filename
//     "template": {                          // required when type=template
//       "name": "order_update",
//       "language": "en_US",
//       "params": ["A123"] | { "body": [...] }   // array = positional body; object = structured
//     },
//     "reply_to_message_id": "<uuid>",       // optional, must be in the same conversation
//     "name": "Jane Doe",                    // optional, names a newly-created contact
//     "idempotency_key": "conv:wamid"        // optional, turn key (migration 479):
//                                            // a repeat returns the existing message
//                                            // and does not send to Meta again
//   }
//
// Response (201):
//   { "data": { "message_id", "whatsapp_message_id", "conversation_id",
//               "contact_id", "contact_created" } }
// ============================================================

import { requireApiKey } from '@/lib/auth/api-context';
import { ok, fail, toApiErrorResponse } from '@/lib/api/v1/respond';
import { resolveConversationByPhone } from '@/lib/whatsapp/resolve-conversation';
import {
  sendMessageToConversation,
  validateSendMessageParams,
  SendMessageError,
} from '@/lib/whatsapp/send-message';
import type { InteractiveMessagePayload } from '@/lib/whatsapp/interactive'
import {
  construirInvitacionGrupoConTexto,
  esPrimeraRespuestaAgente,
  puedeInvitarGrupo,
} from '@/lib/whatsapp/group-invite';

export async function POST(request: Request) {
  try {
    const ctx = await requireApiKey(request, 'messages:send');

    const body = (await request.json().catch(() => null)) as Record<
      string,
      unknown
    > | null;
    if (!body || typeof body !== 'object') {
      return fail('bad_request', 'Request body must be a JSON object', 400);
    }

    const to = typeof body.to === 'string' ? body.to.trim() : '';
    if (!to) {
      return fail('bad_request', "'to' is required", 400);
    }

    const type = typeof body.type === 'string' ? body.type : 'text';
    const contentText = typeof body.text === 'string' ? body.text : null;
    const groupInvite = body.group_invite === true;

    // Turn key (479). Validated before resolveConversationByPhone so a bad
    // key cannot create an orphan contact/conversation.
    const rawIdempotencyKey =
      typeof body.idempotency_key === 'string' ? body.idempotency_key.trim() : '';
    if (rawIdempotencyKey.length > 200) {
      return fail(
        'bad_request',
        "'idempotency_key' cannot exceed 200 characters",
        400
      );
    }
    const idempotencyKey = rawIdempotencyKey || null;

    // Unpack the optional `template` object into the flat params the
    // send core expects. `params` as an array → legacy positional body
    // params; as an object → structured header/body/button params.
    const template =
      body.template && typeof body.template === 'object'
        ? (body.template as Record<string, unknown>)
        : null;
    const templateParams = Array.isArray(template?.params)
      ? (template.params as unknown[]).filter(
          (p): p is string => typeof p === 'string'
        )
      : undefined;
    const templateMessageParams =
      template?.params && !Array.isArray(template.params)
        ? template.params
        : undefined;

    // Validate the message shape BEFORE resolveConversationByPhone
    // finds-or-creates a contact + conversation, so a bad payload 400s
    // without leaving an orphan contact/conversation behind.
    // Validated by `validateSendMessageParams` below; the cast just bridges
    // the untyped JSON body to the send-core param type.
    const interactivePayload =
      body.interactive_payload && typeof body.interactive_payload === 'object'
        ? (body.interactive_payload as InteractiveMessagePayload)
        : null;

    validateSendMessageParams({
      messageType: type,
      contentText,
      mediaUrl: typeof body.media_url === 'string' ? body.media_url : null,
      templateName: typeof template?.name === 'string' ? template.name : null,
      interactivePayload,
    });

    // Find-or-create the conversation for this phone, then send. Both
    // steps share `SendMessageError`, so one catch maps the whole
    // pipeline to the envelope.
    const resolved = await resolveConversationByPhone(
      ctx.supabase,
      ctx.accountId,
      to,
      typeof body.name === 'string' ? body.name : null
    );

    // One message for a new client: the bot's answer plus the group
    // invitation and button in a single cta_url. The workflow opts in
    // with `group_invite: true`; admins, the disabled flag, a previous
    // CTA or a body over Meta's 1024-char cap fall back to the normal
    // text send and the webhook's separate invitation.
    if (type === 'text' && contentText && groupInvite) {
      const invitacion =
        (await puedeInvitarGrupo(
          ctx.supabase,
          resolved.conversationId,
          resolved.contactId
        )) &&
        (await esPrimeraRespuestaAgente(
          ctx.supabase,
          resolved.conversationId
        ))
          ? construirInvitacionGrupoConTexto(
              contentText,
              new URL(request.url).origin
            )
          : null;

      if (invitacion) {
        validateSendMessageParams({
          messageType: 'interactive',
          interactivePayload: invitacion,
        });
        const result = await sendMessageToConversation(
          ctx.supabase,
          ctx.accountId,
          {
            conversationId: resolved.conversationId,
            messageType: 'interactive',
            interactivePayload: invitacion,
            aiGenerated: true,
            idempotencyKey,
          }
        );
        return ok(
          {
            message_id: result.messageId,
            whatsapp_message_id: result.whatsappMessageId,
            conversation_id: resolved.conversationId,
            contact_id: resolved.contactId,
            contact_created: resolved.contactCreated,
          },
          201
        );
      }
    }

    const result = await sendMessageToConversation(
      ctx.supabase,
      ctx.accountId,
      {
        conversationId: resolved.conversationId,
        messageType: type,
        contentText,
        mediaUrl: typeof body.media_url === 'string' ? body.media_url : null,
        filename: typeof body.filename === 'string' ? body.filename : null,
        templateName: typeof template?.name === 'string' ? template.name : null,
        templateLanguage:
          typeof template?.language === 'string' ? template.language : null,
        templateParams,
        templateMessageParams,
        interactivePayload,
        replyToMessageId:
          typeof body.reply_to_message_id === 'string'
            ? body.reply_to_message_id
            : null,
        aiGenerated: true,
        idempotencyKey,
      }
    );

    return ok(
      {
        message_id: result.messageId,
        whatsapp_message_id: result.whatsappMessageId,
        conversation_id: resolved.conversationId,
        contact_id: resolved.contactId,
        contact_created: resolved.contactCreated,
      },
      201
    );
  } catch (err) {
    if (err instanceof SendMessageError) {
      return fail(err.code, err.message, err.status);
    }
    return toApiErrorResponse(err);
  }
}
