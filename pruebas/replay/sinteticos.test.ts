// Unit tests for the synthetic activation-gate cases S1-S4.
//
// Each case splits the two real inputs: ingest (items derived by `itemsBorrador`) and the scripted
// edits the agent would send (service, Mexico account data, combo/visa part). The expected part
// keeps the recipient data the ingest actually provides.
import { describe, expect, it } from 'vitest';

import { CASO_SCHEMA } from './comparar';
import { construirCaso, validarCaso } from './exportar';
import {
  DEFINICIONES_SINTETICAS,
  generarUuidSintetico,
} from './sinteticos';

describe('casos sinteticos S1-S4', () => {
  for (const definicion of DEFINICIONES_SINTETICAS) {
    it(`${definicion.clave} ${definicion.servicio}: valida, trae la edicion de servicio y conserva los datos del ingest`, () => {
      const { caso } = construirCaso(definicion.datos, {
        generarUuid: generarUuidSintetico(),
      });

      expect(() => validarCaso(caso)).not.toThrow();
      expect(caso.schema).toBe(CASO_SCHEMA);
      expect(caso.clasificacion_historica).toBe('synthetic');
      expect(caso.tipo).toBe(definicion.servicio);
      expect(caso.burst).toHaveLength(definicion.datos.lotes.length);

      // The service is set by a scripted edit, never by an ingested word.
      expect(caso.ediciones_guionadas.length).toBeGreaterThanOrEqual(1);
      const ediciones = caso.ediciones_guionadas.flatMap((guionada) =>
        Array.isArray(guionada.ediciones)
          ? (guionada.ediciones as Array<Record<string, unknown>>)
          : []
      );
      expect(
        ediciones.some(
          (edicion) =>
            edicion.servicio === definicion.servicio &&
            (edicion.op === 'agregar_parte' ||
              edicion.op === 'cambiar_servicio')
        )
      ).toBe(true);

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
        monto_original: definicion.montoOriginal,
        moneda_original: definicion.monedaOriginal,
        tarjeta: definicion.tarjetaEsperada,
        celular: definicion.celularEsperado,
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
