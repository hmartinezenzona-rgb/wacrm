// Regression test for the replay comparison.
//
// The draft stores a top-up number under the generic `numero_recarga` datum field for both
// services; the owning part carries the service. The mapping must therefore classify by the
// datum's service, not by the field name. Real case f3355ff8: the saldo part had the right
// number (59900001) and the comparison still reported an unexpected `numero_recarga`.
import { describe, expect, it } from 'vitest';

import { mapearEstadoFinalAReal } from './reproducir';

describe('reproducir: top-up number classification', () => {
  it('maps each number by the service of its part, not by the datum field', () => {
    const real = mapearEstadoFinalAReal({
      render: {
        partes: [
          { n: 1, servicio: 'saldo', monto_gyd: 1000, datos: {} },
          { n: 2, servicio: 'recarga', monto_gyd: 5200, datos: {} },
        ],
      },
      datos: [
        { campo: 'numero_recarga', valor: '59900001', servicio: 'saldo' },
        { campo: 'numero_recarga', valor: '59900002', servicio: 'recarga' },
      ],
      partes_origen: [],
    });

    expect(real.numeros_saldo).toEqual(['59900001']);
    expect(real.numeros_recarga).toEqual(['59900002']);
  });
});
