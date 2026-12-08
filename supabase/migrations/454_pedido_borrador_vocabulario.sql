-- 454 -- order draft: extend the role vocabulary with the forms the customer
-- writes, including the plural that gate case 3567f3f1 uses (design Revision 12).
--
-- Diagnosis: the extractor is not dropping "recargas". It matches the words in
-- the vocabulary it receives (pedido_borrador_palabras_rol), and that value had
-- only the singular "recarga". With the plural key added the extractor emits
-- {tipo:'palabra', valor:'recargas'} for the real text (proven in
-- pruebas/snapshot/items-borrador.test.ts). The gap is the vocabulary, not the
-- extractor; the extractor's built-in default is updated too for parity.
--
-- Mapping decision: in 3567f3f1 the plural "recargas" means mobile saldo (three
-- numbers, 1000 GYD each; the approved part is saldo 3000), so it maps to
-- saldo_target. "recargar" (the verb) keeps recarga_target, and
-- "saldo movil"/"saldos" map to saldo_target. Mapping "recargas" to
-- recarga_target would produce a recarga part and fail the approved saldo shape.
-- No current key is dropped.
--
-- Append-only slice of F1; production stays untouched. Retirement moves from
-- 454+ to 455+.
--
-- Rollback: ROLLBACK-454-pedido-borrador-vocabulario.sql

UPDATE public.cerebro_config
   SET valor = (valor::jsonb || '{"recargas":"saldo_target","recargar":"recarga_target","saldo movil":"saldo_target","saldos":"saldo_target"}'::jsonb)::text
 WHERE clave = 'pedido_borrador_palabras_rol';
