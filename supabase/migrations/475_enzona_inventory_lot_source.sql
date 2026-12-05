-- =====================================================================
-- 475 -- EnZona inventory lot source: the reports expose where each lot came from (staging first)
--
-- odd/tasks/enzona-saldo.md (T6a). The panel needs to tell a sync lot apart and allow a rate-only edit for it even after it
-- has been consumed, without changing the existing keys (editable keeps its untouched-only meaning for amounts and notes).
-- This migration only replaces the two read reports and adds two keys to every entry of their `lots` array:
--   * source         l.source ('manual' or 'enzona_sync')
--   * rate_editable  (l.source = 'enzona_sync')
-- The live staging bodies (pg_get_functiondef) are replicated exactly; no other key, filter or ordering changes. The rollback
-- restores those same dumped bodies verbatim, so its md5/ACL match the pre-migration state.
-- Grants/ACLs are preserved (CREATE OR REPLACE on existing functions). No BEGIN/COMMIT.
-- Guarded by supabase/staging/assertions/475_enzona_lot_source.sql. ROLLBACK: ROLLBACK-475-enzona-inventory-lot-source.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public.crm_inventario_cup(p_account_id uuid, p_include_inactive boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_today date := cup_cuba_day(now());
  v_cards jsonb;
BEGIN
  IF p_account_id IS NULL OR NOT is_account_member(p_account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'not authorized to read the CUP inventory' USING ERRCODE = '42501';
  END IF;

  SELECT coalesce(jsonb_agg(card.j ORDER BY card.priority, card.created_at, card.id), '[]'::jsonb) INTO v_cards
    FROM (
      SELECT c.priority, c.created_at, c.id,
             jsonb_build_object(
               'id', c.id,
               'name', c.name,
               'last4', c.last4,
               'priority', c.priority,
               'active', c.active,
               'daily_limit_cup', c.daily_limit_cup,
               'balance_cup', coalesce((SELECT sum(l.remaining_cup) FROM cup_lots l WHERE l.card_id = c.id), 0),
               'used_today_cup', u.used,
               'remaining_limit_today_cup', greatest(c.daily_limit_cup - u.used, 0),
               'lots', coalesce((
                 SELECT jsonb_agg(jsonb_build_object(
                          'id', l.id,
                          'amount_cup', l.amount_cup,
                          'remaining_cup', l.remaining_cup,
                          'rate_cup_per_usdt', l.rate_cup_per_usdt,
                          'loaded_at', l.loaded_at,
                          'note', l.note,
                          'editable', (l.remaining_cup = l.amount_cup
                                       AND NOT EXISTS (SELECT 1 FROM cup_lot_consumptions k WHERE k.lot_id = l.id)),
                          'source', l.source,
                          'rate_editable', (l.source = 'enzona_sync'),
                          'agotado', (l.remaining_cup = 0),
                          'adjusted', EXISTS (SELECT 1 FROM cup_lot_consumptions k WHERE k.lot_id = l.id AND k.kind = 'ajuste'),
                          'adjustment_net_cup', (SELECT sum(k.amount_cup) FROM cup_lot_consumptions k WHERE k.lot_id = l.id AND k.kind = 'ajuste')
                        ) ORDER BY l.loaded_at, l.created_at, l.id)
                   FROM cup_lots l
                  WHERE l.card_id = c.id), '[]'::jsonb),
               'consumptions_today', coalesce((
                 SELECT jsonb_agg(jsonb_build_object(
                          'id', m.id,
                          'consumed_at', m.consumed_at,
                          'amount_cup', m.amount_cup,
                          'lot_id', m.lot_id,
                          'lot_rate_cup_per_usdt', m.lot_rate,
                          'operation_id', m.operation_id,
                          'entry_id', m.calculator_entry_id,
                          'source', m.source,
                          'customer_name', m.customer_name,
                          'kind', m.kind,
                          'reason', m.reason
                        ) ORDER BY m.consumed_at DESC, m.id)
                   FROM (
                     SELECT k.id, k.consumed_at, k.amount_cup, k.lot_id, lt.rate_cup_per_usdt AS lot_rate, k.operation_id,
                            k.calculator_entry_id, e.source, e.customer_name, k.kind, k.reason
                       FROM cup_lot_consumptions k
                       JOIN cup_lots lt ON lt.id = k.lot_id
                       LEFT JOIN remittance_calculator_entries e ON e.id = k.calculator_entry_id
                      WHERE k.card_id = c.id AND k.cuba_day = v_today
                      ORDER BY k.consumed_at DESC, k.id
                      LIMIT 100) m), '[]'::jsonb)
             ) AS j
        FROM cup_cards c
        CROSS JOIN LATERAL (
          SELECT coalesce(sum(k.amount_cup), 0) AS used
            FROM cup_lot_consumptions k
           WHERE k.card_id = c.id AND k.cuba_day = v_today AND k.kind <> 'ajuste'
        ) u
       WHERE c.account_id = p_account_id AND (c.active OR p_include_inactive)
    ) card;

  RETURN jsonb_build_object('cuba_day', v_today, 'cards', v_cards);
END;
$function$;

CREATE OR REPLACE FUNCTION public.crm_inventario_usd(p_account_id uuid, p_include_inactive boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_month  date := usd_cuba_month(now());
  v_cards  jsonb;
  v_totals jsonb;
BEGIN
  IF p_account_id IS NULL OR NOT is_account_member(p_account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'not authorized to read the USD inventory' USING ERRCODE = '42501';
  END IF;

  WITH base AS (
    SELECT c.id, c.service, c.priority, c.created_at, c.monthly_limit_usd,
           b.balance, u.used, greatest(c.monthly_limit_usd - u.used, 0) AS remaining_month,
           jsonb_build_object(
             'id', c.id,
             'service', c.service,
             'name', c.name,
             'last4', c.last4,
             'priority', c.priority,
             'active', c.active,
             'monthly_limit_usd', c.monthly_limit_usd,
             'balance_usd', b.balance,
             'used_this_month_usd', u.used,
             'remaining_month_usd', greatest(c.monthly_limit_usd - u.used, 0),
             'lots', coalesce((
               SELECT jsonb_agg(jsonb_build_object(
                        'id', l.id,
                        'amount_usd', l.amount_usd,
                        'remaining_usd', l.remaining_usd,
                        'usdt_paid', l.usdt_paid,
                        'usd_per_usdt', l.usd_per_usdt,
                        'loaded_at', l.loaded_at,
                        'note', l.note,
                        'editable', (l.remaining_usd = l.amount_usd
                                     AND NOT EXISTS (SELECT 1 FROM usd_lot_consumptions k WHERE k.lot_id = l.id)),
                        'source', l.source,
                        'rate_editable', (l.source = 'enzona_sync'),
                        'agotado', (l.remaining_usd = 0),
                        'adjusted', EXISTS (SELECT 1 FROM usd_lot_consumptions k WHERE k.lot_id = l.id AND k.kind = 'ajuste'),
                        'adjustment_net_usd', (SELECT sum(k.amount_usd) FROM usd_lot_consumptions k WHERE k.lot_id = l.id AND k.kind = 'ajuste')
                      ) ORDER BY l.loaded_at, l.created_at, l.id)
                 FROM usd_lots l
                WHERE l.card_id = c.id), '[]'::jsonb),
             'consumptions_month', coalesce((
               SELECT jsonb_agg(jsonb_build_object(
                        'id', m.id,
                        'consumed_at', m.consumed_at,
                        'amount_usd', m.amount_usd,
                        'lot_id', m.lot_id,
                        'lot_usd_per_usdt', m.lot_rate,
                        'operation_id', m.operation_id,
                        'entry_id', m.calculator_entry_id,
                        'source', m.source,
                        'customer_name', m.customer_name,
                        'kind', m.kind,
                        'reason', m.reason
                      ) ORDER BY m.consumed_at DESC, m.id)
                 FROM (
                   SELECT k.id, k.consumed_at, k.amount_usd, k.lot_id, lt.usd_per_usdt AS lot_rate, k.operation_id,
                          k.calculator_entry_id, e.source, e.customer_name, k.kind, k.reason
                     FROM usd_lot_consumptions k
                     JOIN usd_lots lt ON lt.id = k.lot_id
                     LEFT JOIN remittance_calculator_entries e ON e.id = k.calculator_entry_id
                    WHERE k.card_id = c.id AND k.cuba_month = v_month
                    ORDER BY k.consumed_at DESC, k.id
                    LIMIT 100) m), '[]'::jsonb)
           ) AS j
      FROM usd_cards c
      CROSS JOIN LATERAL (SELECT coalesce(sum(l.remaining_usd), 0) AS balance FROM usd_lots l WHERE l.card_id = c.id) b
      CROSS JOIN LATERAL (
        SELECT coalesce(sum(k.amount_usd), 0) AS used
          FROM usd_lot_consumptions k
         WHERE k.card_id = c.id AND k.cuba_month = v_month AND k.kind <> 'ajuste'
      ) u
     WHERE c.account_id = p_account_id AND (c.active OR p_include_inactive)
  )
  SELECT coalesce((SELECT jsonb_agg(base.j ORDER BY base.service, base.priority, base.created_at, base.id) FROM base), '[]'::jsonb),
         (SELECT jsonb_object_agg(s.service, jsonb_build_object(
                   'cards', s.cards,
                   'balance_usd', s.balance,
                   'monthly_limit_usd', s.lim,
                   'used_this_month_usd', s.used,
                   'remaining_month_usd', s.remaining))
            FROM (
              SELECT sv.service, count(base.id) AS cards, coalesce(sum(base.balance), 0) AS balance,
                     coalesce(sum(base.monthly_limit_usd), 0) AS lim, coalesce(sum(base.used), 0) AS used,
                     coalesce(sum(base.remaining_month), 0) AS remaining
                FROM (VALUES ('CLASICA'), ('TROPICAL')) sv(service)
                LEFT JOIN base ON base.service = sv.service
               GROUP BY sv.service) s)
    INTO v_cards, v_totals;

  RETURN jsonb_build_object('cuba_month', v_month, 'cards', v_cards, 'totals', v_totals);
END;
$function$;
