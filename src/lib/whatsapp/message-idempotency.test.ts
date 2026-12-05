import { describe, expect, it } from 'vitest';
import type { SupabaseClient } from '@supabase/supabase-js';
import {
  claimOutboundMessage,
  markOutboundFailed,
  markOutboundSent,
  type OutboundMessageRow,
} from './message-idempotency';

const ROW: OutboundMessageRow = {
  conversation_id: 'conv-1',
  sender_type: 'agent',
  content_type: 'text',
  content_text: 'hola',
  media_url: null,
  template_name: null,
  interactive_payload: null,
  reply_to_message_id: null,
  ai_generated: true,
  sender_id: null,
  is_panel_action: false,
  idempotency_key: 'conv-1:wamid-1',
};

type Result = { data: unknown; error: unknown };

/**
 * Minimal fake of the PostgREST chain used by the module. Each call pops the
 * next queued result for that operation, so a test states exactly the DB
 * answers it expects.
 */
function fakeDb(queue: {
  insert?: Result[];
  lookup?: Result[];
  update?: Result[];
}) {
  const calls = { insert: [] as unknown[], update: [] as unknown[] };
  const db = {
    from(table: string) {
      expect(table).toBe('messages');
      return {
        insert(row: unknown) {
          calls.insert.push(row);
          return {
            select() {
              return {
                async single() {
                  return queue.insert?.shift() ?? { data: null, error: null };
                },
              };
            },
          };
        },
        select() {
          return {
            eq() {
              return {
                async maybeSingle() {
                  return queue.lookup?.shift() ?? { data: null, error: null };
                },
              };
            },
          };
        },
        update(patch: unknown) {
          calls.update.push(patch);
          return {
            eq() {
              return {
                select() {
                  return {
                    async single() {
                      return queue.update?.shift() ?? { data: { id: 'm-1' }, error: null };
                    },
                  };
                },
              };
            },
          };
        },
      };
    },
  };
  return { db: db as unknown as SupabaseClient, calls };
}

describe('claimOutboundMessage', () => {
  it('inserts the row as sending and claims it when the key is free', async () => {
    const { db, calls } = fakeDb({ insert: [{ data: { id: 'm-new' }, error: null }] });
    const result = await claimOutboundMessage(db, ROW);
    expect(result).toEqual({ kind: 'claimed', messageId: 'm-new' });
    expect(calls.insert[0]).toMatchObject({
      idempotency_key: 'conv-1:wamid-1',
      status: 'sending',
      content_text: 'hola',
    });
  });

  it('returns the existing message instead of sending again', async () => {
    const { db, calls } = fakeDb({
      insert: [{ data: null, error: { code: '23505', message: 'duplicate key' } }],
      lookup: [{ data: { id: 'm-old', message_id: 'wamid-A', status: 'sent' }, error: null }],
    });
    const result = await claimOutboundMessage(db, ROW);
    expect(result).toEqual({
      kind: 'existing',
      messageId: 'm-old',
      whatsappMessageId: 'wamid-A',
    });
    expect(calls.update).toHaveLength(0);
  });

  it('treats a row still sending as owned by the earlier attempt', async () => {
    const { db } = fakeDb({
      insert: [{ data: null, error: { code: '23505', message: 'duplicate key' } }],
      lookup: [{ data: { id: 'm-flight', message_id: null, status: 'sending' }, error: null }],
    });
    const result = await claimOutboundMessage(db, ROW);
    expect(result).toEqual({ kind: 'existing', messageId: 'm-flight', whatsappMessageId: '' });
  });

  it('takes over a row that failed, so the retry can send it', async () => {
    const { db, calls } = fakeDb({
      insert: [{ data: null, error: { code: '23505', message: 'duplicate key' } }],
      lookup: [{ data: { id: 'm-failed', message_id: null, status: 'failed' }, error: null }],
      update: [{ data: { id: 'm-failed' }, error: null }],
    });
    const result = await claimOutboundMessage(db, ROW);
    expect(result).toEqual({ kind: 'claimed', messageId: 'm-failed' });
    expect(calls.update[0]).toEqual({ status: 'sending' });
  });

  it('refuses before sending when the insert fails for another reason', async () => {
    const { db } = fakeDb({
      insert: [{ data: null, error: { code: '57014', message: 'statement timeout' } }],
    });
    const result = await claimOutboundMessage(db, ROW);
    expect(result).toEqual({ kind: 'failed', error: 'statement timeout' });
  });
});

describe('markOutboundSent / markOutboundFailed', () => {
  it('records the wamid and the sent status', async () => {
    const { db, calls } = fakeDb({ update: [{ data: { id: 'm-1' }, error: null }] });
    await markOutboundSent(db, 'm-1', 'wamid-Z');
    expect(calls.update[0]).toMatchObject({ status: 'sent', message_id: 'wamid-Z' });
  });

  it('marks the failure without throwing', async () => {
    const { db, calls } = fakeDb({ update: [{ data: null, error: { message: 'boom' } }] });
    await expect(markOutboundFailed(db, 'm-1', 'Meta dijo no')).resolves.toBeUndefined();
    expect(calls.update[0]).toMatchObject({ status: 'failed' });
  });
});
