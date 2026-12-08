-- ROLLBACK for 454_pedido_borrador_vocabulario.sql
-- Restores the exact pedido_borrador_palabras_rol value captured on staging
-- BEFORE 454 (2026-12-04): the seven original keys, no plural.
UPDATE public.cerebro_config
   SET valor = '{"recarga": "recarga_target", "promo": "recarga_target", "para recargar": "recarga_target", "saldo": "saldo_target", "tarjeta": "card_contact", "telefono de la tarjeta": "card_contact", "beneficiario": "card_contact"}'
 WHERE clave = 'pedido_borrador_palabras_rol';
