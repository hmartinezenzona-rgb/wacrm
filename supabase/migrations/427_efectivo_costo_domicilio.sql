-- =====================================================================
-- 427 — Cash USD: the rate is the usual one; a far place can cost more
--
-- WHY
--   The owner asked on 2026-12-01 that the bot tell every cash USD
--   customer that delivery is normally at the cash rate (today 290 GYD
--   per 1 USD), and that a far delivery place can raise it because of
--   the home-delivery cost. The bot only recites cerebro_servicios.hechos
--   for this service (consultar_servicio('efectivo_usd')), so the fact
--   belongs there, not in the agent prompt.
--
-- WHAT
--   Inserts one sentence into the efectivo_usd hechos, right after the
--   rate sentence, and records the owner's words in notas_internas.
--   The rate stays the live {tasa_efectivo} placeholder: no number is
--   hard-coded.
--
-- GUARD / IDEMPOTENT: the UPDATE matches only while the anchor sentence
--   exists and the new sentence does not, so a re-run changes nothing.
-- ROLLBACK: ROLLBACK-427-efectivo-costo-domicilio.sql
-- =====================================================================

UPDATE cerebro_servicios SET
  hechos = replace(
    hechos,
    '(NO es la misma tasa de Zelle/Clasica/Tropical, que es {tasa_usd}).',
    '(NO es la misma tasa de Zelle/Clasica/Tropical, que es {tasa_usd}). Esa es la tasa normal: si el lugar de entrega queda lejos, puede aumentar por el costo del domicilio. Dilo siempre que des la tasa de efectivo.'),
  notas_internas = notas_internas || ' usuario 2026-12-01: el envio en efectivo normalmente es a 290 GYD por 1 USD, pero si el lugar es lejos puede aumentar por costo de domicilio; decirlo a todos los clientes de efectivo.',
  actualizado = now()
WHERE clave = 'efectivo_usd'
  AND hechos LIKE '%(NO es la misma tasa de Zelle/Clasica/Tropical, que es {tasa_usd}).%'
  AND hechos NOT LIKE '%costo del domicilio%';
