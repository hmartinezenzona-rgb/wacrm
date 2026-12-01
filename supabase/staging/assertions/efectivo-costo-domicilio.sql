-- Assertion for 427 (efectivo_usd home-delivery cost sentence). Self-reverting.
-- Cases: (1) the sentence is present once, after the rate sentence;
--        (2) the live rate placeholder {tasa_efectivo} is still there and no 290 is hard-coded in hechos;
--        (3) the earlier facts (minimum, MMG, provinces rule) are kept;
--        (4) re-running the 427 UPDATE changes nothing.
-- Load order: 427 first (the staging script runs the migration before this file).
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  v_h text;
  v_fail int := 0;
  v_before text;
BEGIN
  SELECT hechos INTO v_h FROM cerebro_servicios WHERE clave = 'efectivo_usd';
  IF (length(v_h) - length(replace(v_h, 'costo del domicilio', ''))) / length('costo del domicilio') <> 1 THEN
    RAISE NOTICE 'FAIL 1: sentence not present exactly once'; v_fail := v_fail + 1; END IF;
  IF position('{tasa_usd}). Esa es la tasa normal' IN v_h) = 0 THEN
    RAISE NOTICE 'FAIL 1b: sentence not right after the rate sentence'; v_fail := v_fail + 1; END IF;
  IF position('{tasa_efectivo}' IN v_h) = 0 OR position('290' IN v_h) > 0 THEN
    RAISE NOTICE 'FAIL 2: rate must stay the live placeholder'; v_fail := v_fail + 1; END IF;
  IF position('Minimo 100 USD' IN v_h) = 0 OR position('MMG' IN v_h) = 0 OR position('PROHIBIDO decir si se entrega' IN v_h) = 0 THEN
    RAISE NOTICE 'FAIL 3: earlier facts lost'; v_fail := v_fail + 1; END IF;
  v_before := v_h;
  UPDATE cerebro_servicios SET
    hechos = replace(hechos,
      '(NO es la misma tasa de Zelle/Clasica/Tropical, que es {tasa_usd}).',
      '(NO es la misma tasa de Zelle/Clasica/Tropical, que es {tasa_usd}). Esa es la tasa normal: si el lugar de entrega queda lejos, puede aumentar por el costo del domicilio. Dilo siempre que des la tasa de efectivo.')
  WHERE clave = 'efectivo_usd'
    AND hechos LIKE '%(NO es la misma tasa de Zelle/Clasica/Tropical, que es {tasa_usd}).%'
    AND hechos NOT LIKE '%costo del domicilio%';
  SELECT hechos INTO v_h FROM cerebro_servicios WHERE clave = 'efectivo_usd';
  IF v_h <> v_before THEN RAISE NOTICE 'FAIL 4: re-run changed hechos'; v_fail := v_fail + 1; END IF;
  IF v_fail > 0 THEN RAISE EXCEPTION '% expectation(s) failed', v_fail; END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
