-- ROLLBACK 427: remove the home-delivery sentence and the 2026-12-01 note.
UPDATE cerebro_servicios SET
  hechos = replace(hechos, ' Esa es la tasa normal: si el lugar de entrega queda lejos, puede aumentar por el costo del domicilio. Dilo siempre que des la tasa de efectivo.', ''),
  notas_internas = replace(notas_internas, ' usuario 2026-12-01: el envio en efectivo normalmente es a 290 GYD por 1 USD, pero si el lugar es lejos puede aumentar por costo de domicilio; decirlo a todos los clientes de efectivo.', ''),
  actualizado = now()
WHERE clave = 'efectivo_usd';
