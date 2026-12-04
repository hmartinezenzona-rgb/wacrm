// Unit tests for the synthetic activation-gate cases S1-S4.
//
// Each definition is built with the real exporter (so the items come from `itemsBorrador`, never
// hand-written) and must validate in the replay case schema with the service/amount contract.
import { describe, expect, it } from 'vitest';

import { CASO_SCHEMA } from './comparar';
import { construirCaso, validarCaso } from './exportar';
import {
  DEFINICIONES_SINTETICAS,
  generarUuidSintetico,
} from './sinteticos';

describe('casos sinteticos S1-S4', () => {
  for (const definicion of DEFINICIONES_SINTETICAS) {
    it(`${definicion.clave} ${definicion.servicio}: valida y deriva los items esperados`, () => {
      const { caso } = construirCaso(definicion.datos, {
        generarUuid: generarUuidSintetico(),
      });

      expect(() => validarCaso(caso)).not.toThrow();
      expect(caso.schema).toBe(CASO_SCHEMA);
      expect(caso.clasificacion_historica).toBe('synthetic');
      expect(caso.tipo).toBe(definicion.servicio);
      expect(caso.burst).toHaveLength(definicion.datos.lotes.length);

      const derivados: Array<[string, string, string | null]> = caso.burst
        .flatMap((burst) => burst.items)
        .map((item) => [item.tipo, item.valor, item.moneda] as [
          string,
          string,
          string | null,
        ]);
      expect(derivados).toEqual(
        expect.arrayContaining(definicion.itemsEsperados)
      );

      expect(caso.esperado.partes).toHaveLength(1);
      expect(caso.esperado.partes[0]).toMatchObject({
        servicio: definicion.servicio,
        monto_gyd: definicion.montoGyd,
        monto_original: null,
        moneda_original: null,
        tarjeta: null,
        celular: null,
        zelle_cuenta: null,
        zelle_nombre: null,
      });
      expect(caso.esperado.deposito_gyd ?? null).toBe(
        definicion.depositoGyd
      );
      expect(caso.deposito?.monto_gyd ?? null).toBe(definicion.depositoGyd);
      if (definicion.depositoGyd == null) {
        expect(caso.deposito).toBeNull();
      } else {
        expect(caso.deposito?.burst_index).toBeGreaterThanOrEqual(0);
        expect(caso.deposito?.burst_index).toBeLessThan(caso.burst.length);
      }
    });
  }
});
