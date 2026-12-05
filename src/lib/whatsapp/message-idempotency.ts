// ============================================================
// Idempotent outbound bot messages.
//
// The bot's turn can be retried by the watchdog after an execution
// failed. Without a turn identity a retry recomputes and sends a second,
// possibly contradictory, answer (2026-12-05: the first execution sent
// "Depósito verificado", failed saving it, and the retry sent "ya lo tenía
// registrado").
//
// The fix is persist-before-send with the turn key (migration 479/480):
//   * the row is inserted with status 'sending' and a unique
//     `idempotency_key` BEFORE Meta is called, so a failure after the
//     send leaves a record instead of a ghost message;
//   * a duplicate key means this turn already went out: return the
//     existing row and do not send again;
//   * a row that failed is taken over so a genuine retry can still send.
//
// Only callers that pass a key use this path; panel and human sends keep
// the previous send-then-insert behaviour.
// ============================================================

import type { SupabaseClient } from '@supabase/supabase-js';

export interface OutboundMessageRow {
  conversation_id: string;
  sender_type: 'agent';
  content_type: string;
  content_text: string | null;
  media_url: string | null;
  template_name: string | null;
  interactive_payload: unknown;
  reply_to_message_id: string | null;
  ai_generated: boolean;
  sender_id: string | null;
  is_panel_action: boolean;
  /** Turn key from `cerebro_clave_turno` (479). */
  idempotency_key: string;
}

export type ClaimResult =
  | { kind: 'claimed'; messageId: string }
  | { kind: 'existing'; messageId: string; whatsappMessageId: string }
  | { kind: 'failed'; error: string };

const SETTLED = new Set(['sent', 'delivered', 'read']);

function codeOf(error: { code?: string } | null): string | undefined {
  return error?.code;
}

/**
 * Claims the turn's outbound slot. `claimed` means this attempt owns the
 * send; `existing` means the turn already has its message and Meta must
 * not be called again.
 */
export async function claimOutboundMessage(
  db: SupabaseClient,
  row: OutboundMessageRow,
): Promise<ClaimResult> {
  const inserted = await db
    .from('messages')
    .insert({ ...row, status: 'sending' })
    .select('id')
    .single();

  if (!inserted.error && inserted.data) {
    return { kind: 'claimed', messageId: (inserted.data as { id: string }).id };
  }
  if (codeOf(inserted.error) !== '23505') {
    return {
      kind: 'failed',
      error: inserted.error?.message ?? 'could not record the outbound message',
    };
  }

  const found = await db
    .from('messages')
    .select('id, message_id, status')
    .eq('idempotency_key', row.idempotency_key)
    .maybeSingle();
  if (found.error || !found.data) {
    return {
      kind: 'failed',
      error: found.error?.message ?? 'the turn key exists without a message row',
    };
  }

  const existing = found.data as {
    id: string;
    message_id: string | null;
    status: string;
  };
  if (existing.message_id || SETTLED.has(existing.status)) {
    return {
      kind: 'existing',
      messageId: existing.id,
      whatsappMessageId: existing.message_id ?? '',
    };
  }
  if (existing.status === 'failed') {
    const taken = await db
      .from('messages')
      .update({ status: 'sending' })
      .eq('id', existing.id)
      .select('id')
      .single();
    if (taken.error) {
      return { kind: 'failed', error: taken.error.message };
    }
    return { kind: 'claimed', messageId: existing.id };
  }
  // Still 'sending': the earlier attempt owns it. Do not send twice.
  return { kind: 'existing', messageId: existing.id, whatsappMessageId: '' };
}

/**
 * Records the delivered wamid. Best effort: the row already exists, and a
 * failure here must not turn a delivered message into an error the caller
 * retries.
 */
export async function markOutboundSent(
  db: SupabaseClient,
  messageId: string,
  whatsappMessageId: string,
): Promise<void> {
  const { error } = await db
    .from('messages')
    .update({ status: 'sent', message_id: whatsappMessageId })
    .eq('id', messageId)
    .select('id')
    .single();
  if (error) {
    console.error(
      `[message-idempotency] sent message ${messageId} kept status sending:`,
      error.message,
    );
  }
}

/**
 * Marks a message Meta refused as failed so the next retry may take it
 * over. Best effort.
 */
export async function markOutboundFailed(
  db: SupabaseClient,
  messageId: string,
  reason: string,
): Promise<void> {
  const { error } = await db
    .from('messages')
    .update({ status: 'failed' })
    .eq('id', messageId)
    .select('id')
    .single();
  if (error) {
    console.error(
      `[message-idempotency] failed message ${messageId} kept status sending (${reason}):`,
      error.message,
    );
  }
}
