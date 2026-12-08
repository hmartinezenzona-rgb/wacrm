// Unit tests for the historical replay harness (WU15).
//
// The harness never touches production here: every fixture is synthetic and every DB interaction is
// an injected fake. These tests cover the three pure layers:
//   - comparar.ts   pseudonymiser, leak detector and RIGHT/WRONG/ASKS classifier
//   - exportar.ts   production dump -> pseudonymised replay case (in-memory pipeline)
//   - reproducir.ts case -> ordered staging plan, final-state mapping, report schema and guards
//
// The production export run (WU15.2) and the staging replay run (WU15.3) are intentionally NOT
// executed by this suite: both need the owner's go-ahead and their own queue slot.
import { describe, expect, it } from 'vitest';

import type { ItemBorrador } from '../snapshot/correr';
import {
  Pseudonimizador,
  clasificarCaso,
  compararCaso,
  pseudonimizarTexto,
  recolectarSensibles,
  seudonimizarItems,
  verificarSinFugas,
  type ResultadoComparado,
} from './comparar';
import {
  construirCaso,
  construirPaqueteExportacion,
  exigirAutorizacionProduccion,
  validarCaso,
  validarRutaLlave,
  verificarFugasCaso,
  type DatosConversacion,
} from './exportar';
import {
  SQL_EVENTO,
  SQL_VISION,
  construirArgs,
  construirInforme,
  construirPlanCaso,
  construirSql,
  ejecutarReplay,
  exigirAutorizacionStaging,
  idEventoBigint,
  mapearEstadoFinalAReal,
  validarInforme,
  type CasoReplay,
  type EjecutorSql,
} from './reproducir';

const CARD_A = '5432109876543210';
const CARD_B = '5432109876543220';
const PHONE_A = '55551234';
const EMAIL_A = 'juan.perez@example.net';
const NAME_A = 'Juan Perez';
const CONV = 'cfcc80b6-cb3b-472f-b226-335e74ed62cb';
const OP = '81002482-70e9-457e-becc-7879fdac0622';

function parte(
  over: Partial<ResultadoComparado['partes'][number]> = {}
): ResultadoComparado['partes'][number] {
  return {
    posicion: 1,
    servicio: 'cuban_card',
    monto_gyd: 5000,
    monto_original: null,
    moneda_original: null,
    tarjeta: '0001',
    celular: '59900001',
    zelle_cuenta: null,
    zelle_nombre: null,
    ...over,
  };
}

function esperado(over: Partial<ResultadoComparado> = {}): ResultadoComparado {
  return {
    partes: [parte()],
    numeros_recarga: [],
    numeros_saldo: [],
    dudas: [],
    ...over,
  };
}

describe('Pseudonimizador', () => {
  it('maps each category to the frozen synthetic shape', () => {
    const p = new Pseudonimizador();
    expect(p.seudonimo('tarjeta', '5432 1098 7654 3210')).toBe(
      '9200000000000001'
    );
    expect(p.seudonimo('celular', '+53 5555 1234')).toBe('59900001');
    expect(p.seudonimo('zelle_cuenta', 'Juan.Perez@Example.NET')).toBe(
      'cliente1@example.com'
    );
    expect(p.seudonimo('zelle_nombre', '  Juan   Perez ')).toBe('Nombre 1');
  });

  it('is deterministic and stable for the same normalized value', () => {
    const p = new Pseudonimizador();
    const a = p.seudonimo('tarjeta', CARD_A);
    expect(p.seudonimo('tarjeta', '5432 1098 7654 3210')).toBe(a);
    expect(p.seudonimo('tarjeta', CARD_B)).not.toBe(a);
    expect(p.seudonimo('tarjeta', CARD_A)).toBe(a);
  });

  it('keeps one map per conversation instance', () => {
    const primera = new Pseudonimizador();
    const segunda = new Pseudonimizador();
    primera.seudonimo('celular', PHONE_A);
    expect(segunda.seudonimo('celular', PHONE_A)).toBe('59900001');
  });
});

describe('seudonimizarItems', () => {
  it('pseudonymises values, maps ids and turns timestamps into offsets', () => {
    const p = new Pseudonimizador();
    const items: ItemBorrador[] = [
      {
        evento_id: 'ev-1',
        wamid: 'wamid-1',
        ts: '2026-12-03T10:00:00Z',
        orden: 0,
        origen: 'text',
        tipo: 'celular',
        valor: PHONE_A,
        moneda: null,
        ref_ultimos4: null,
      },
      {
        evento_id: 'ev-1',
        wamid: 'wamid-1',
        ts: '2026-12-03T10:00:30Z',
        orden: 1,
        origen: 'text',
        tipo: 'tarjeta',
        valor: CARD_A,
        moneda: null,
        ref_ultimos4: null,
      },
      {
        evento_id: 'ev-1',
        wamid: 'wamid-1',
        ts: '2026-12-03T10:00:30Z',
        orden: 2,
        origen: 'text',
        tipo: 'correccion',
        valor: PHONE_A,
        moneda: null,
        ref_ultimos4: '3210',
      },
    ];
    const salida = seudonimizarItems(items, p, {
      idEvento: () => '9d8c4b0a-0000-4000-8000-000000000001',
      idWamid: () => 'wamid.replay.1',
      t0: Date.parse('2026-12-03T10:00:00Z'),
    });

    expect(salida[0].valor).toBe('59900001');
    expect(salida[1].valor).toBe('9200000000000001');
    expect(salida[1].offset_s).toBe(30);
    expect(salida[2].valor).toBe('59900001');
    expect(salida[2].ref_ultimos4).toBe('0001');
    expect(salida[0].evento_id).toBe('9d8c4b0a-0000-4000-8000-000000000001');
  });

  it('leaves monto and palabra values intact', () => {
    const p = new Pseudonimizador();
    const salida = seudonimizarItems(
      [
        {
          evento_id: null,
          wamid: null,
          ts: null,
          orden: 0,
          origen: 'text',
          tipo: 'monto',
          valor: '5000',
          moneda: 'GYD',
          ref_ultimos4: null,
        },
      ],
      p,
      { idEvento: () => null, idWamid: () => null, t0: 0 }
    );
    expect(salida[0].valor).toBe('5000');
    expect(salida[0].moneda).toBe('GYD');
  });
});

describe('pseudonimizarTexto', () => {
  it('replaces every sensitive value and keeps amounts', () => {
    const p = new Pseudonimizador();
    const texto = `mi tarjeta 5432 1098 7654 3210, el ${PHONE_A}, mando 5000 y ${EMAIL_A}`;
    const salida = pseudonimizarTexto(texto, p, [
      { campo: 'tarjeta', valor: CARD_A },
      { campo: 'celular', valor: PHONE_A },
      { campo: 'zelle_cuenta', valor: EMAIL_A },
    ]);
    expect(salida).not.toContain('5432');
    expect(salida).not.toContain(PHONE_A);
    expect(salida).not.toContain(EMAIL_A);
    expect(salida).toContain('9200000000000001');
    expect(salida).toContain('59900001');
    expect(salida).toContain('cliente1@example.com');
    expect(salida).toContain('5000');
  });

  it('sweeps a leftover card that was not in the extracted items', () => {
    const p = new Pseudonimizador();
    const salida = pseudonimizarTexto(`otra ${CARD_B}`, p, []);
    expect(salida).toContain('9200000000000001');
    expect(salida).not.toContain(CARD_B);
  });
});

describe('leak detector', () => {
  it('rejects a raw card, phone, e-mail or name in any output', () => {
    const sensibles = recolectarSensibles(
      [
        {
          evento_id: 1,
          wamid: 'w',
          ts: null,
          orden: 0,
          origen: 'text',
          tipo: 'tarjeta',
          valor: CARD_A,
          moneda: null,
          ref_ultimos4: null,
        },
        {
          evento_id: 1,
          wamid: 'w',
          ts: null,
          orden: 1,
          origen: 'text',
          tipo: 'celular',
          valor: PHONE_A,
          moneda: null,
          ref_ultimos4: null,
        },
        {
          evento_id: 1,
          wamid: 'w',
          ts: null,
          orden: 2,
          origen: 'vision',
          tipo: 'zelle_cuenta',
          valor: EMAIL_A,
          moneda: null,
          ref_ultimos4: null,
        },
        {
          evento_id: 1,
          wamid: 'w',
          ts: null,
          orden: 3,
          origen: 'vision',
          tipo: 'zelle_nombre',
          valor: NAME_A,
          moneda: null,
          ref_ultimos4: null,
        },
      ],
      []
    );

    expect(() =>
      verificarSinFugas(sensibles, [
        { archivo: 'uno.json', contenido: `{"card":"5432 1098 7654 3210"}` },
      ])
    ).toThrow(/tarjeta/i);
    expect(() =>
      verificarSinFugas(sensibles, [
        { archivo: 'dos.json', contenido: PHONE_A },
      ])
    ).toThrow(/celular/i);
    expect(() =>
      verificarSinFugas(sensibles, [
        { archivo: 'tres.json', contenido: EMAIL_A },
      ])
    ).toThrow(/zelle/i);
    expect(() =>
      verificarSinFugas(sensibles, [
        { archivo: 'cuatro.json', contenido: NAME_A },
      ])
    ).toThrow(/nombre/i);

    expect(() =>
      verificarSinFugas(sensibles, [
        {
          archivo: 'limpio.json',
          contenido: '9200000000000001 59900001 cliente1@example.com Nombre 1',
        },
      ])
    ).not.toThrow();
  });
});

describe('clasificarCaso', () => {
  it('is RIGHT only on an exact match', () => {
    expect(clasificarCaso(esperado(), esperado())).toBe('RIGHT');
  });

  it('is WRONG on a wrong service and ignores per-part monto_gyd', () => {
    expect(
      clasificarCaso(
        esperado(),
        esperado({ partes: [parte({ servicio: 'zelle' })] })
      )
    ).toBe('WRONG');
    // Per-part GYD is not compared; the customer's own split and the deposit carry the money.
    expect(
      clasificarCaso(
        esperado(),
        esperado({ partes: [parte({ monto_gyd: 4000 })] })
      )
    ).toBe('RIGHT');
  });

  it('is WRONG when a phone is attached to the wrong card', () => {
    const dosPartes = esperado({
      partes: [
        parte({ posicion: 1, tarjeta: '0001', celular: '59900001' }),
        parte({ posicion: 2, tarjeta: '0002', celular: '59900002' }),
      ],
    });
    const intercambiado = esperado({
      partes: [
        parte({ posicion: 1, tarjeta: '0001', celular: '59900002' }),
        parte({ posicion: 2, tarjeta: '0002', celular: '59900001' }),
      ],
    });
    expect(clasificarCaso(dosPartes, intercambiado)).toBe('WRONG');
  });

  it('is WRONG when an extra part was written', () => {
    expect(
      clasificarCaso(
        esperado(),
        esperado({ partes: [parte(), parte({ tarjeta: '0002' })] })
      )
    ).toBe('WRONG');
  });

  it('is ASKS when a doubtful item names the expected answer and nothing was written', () => {
    const real = esperado({
      partes: [parte({ celular: null })],
      dudas: [{ campo: 'celular', candidatos: ['59900001', '59900002'] }],
    });
    expect(clasificarCaso(esperado(), real)).toBe('ASKS');
  });

  it('is WRONG when a doubt exists but something conflicting was written', () => {
    const real = esperado({
      partes: [parte({ celular: '59900009' })],
      dudas: [{ campo: 'celular', candidatos: ['59900001', '59900002'] }],
    });
    expect(clasificarCaso(esperado(), real)).toBe('WRONG');
  });

  it('is WRONG when a part original amount differs, naming position and amounts', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({ posicion: 1, monto_original: 5000, moneda_original: 'CUP' }),
      ],
    });
    const real = esperado({
      partes: [
        parte({ posicion: 1, monto_original: 4000, moneda_original: 'CUP' }),
      ],
    });
    const resultado = compararCaso(esperadoCaso, real);
    expect(resultado.clasificacion).toBe('WRONG');
    const motivo = resultado.motivos.join(' ');
    expect(motivo).toMatch(/parte 1/);
    expect(motivo).toMatch(/5000/);
    expect(motivo).toMatch(/4000/);
  });

  it('is RIGHT when the produced total is null and the parts cover the deposit', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: 50,
          moneda_original: 'USD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
        }),
      ],
      deposito_gyd: 13000,
    });
    const real = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: 50,
          moneda_original: 'USD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
        }),
      ],
      total_gyd: null,
      sobrante_gyd: null,
      suma_partes_gyd: 13000,
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('RIGHT');
  });

  it('keeps the sum motive when the produced total is null and the parts do not cover the deposit', () => {
    const esperadoCaso = esperado({
      partes: [parte({ monto_original: 10000, moneda_original: 'CUP' })],
      deposito_gyd: 10000,
    });
    const real = esperado({
      partes: [
        parte({
          monto_gyd: 5000,
          monto_original: 10000,
          moneda_original: 'CUP',
        }),
      ],
      total_gyd: null,
      sobrante_gyd: 0,
    });
    const resultado = compararCaso(esperadoCaso, real);
    expect(resultado.clasificacion).toBe('WRONG');
    expect(resultado.motivos.join(' ')).toMatch(/suma de partes 5000/);
  });

  it('flags the original pair when the identity matches and another field differs (dc3ca827 shape)', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: 50,
          moneda_original: 'USD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
        }),
      ],
      deposito_gyd: 13000,
    });
    const real = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: 13000,
          moneda_original: 'GYD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: null,
        }),
      ],
      total_gyd: null,
      sobrante_gyd: null,
      suma_partes_gyd: 13000,
    });
    const resultado = compararCaso(esperadoCaso, real);
    expect(resultado.clasificacion).toBe('WRONG');
    expect(resultado.motivos.join(' ')).toMatch(
      /monto_original esperado 50 USD, producido 13000 GYD/
    );
  });

  it('reports the identity mismatch and the amount mismatch separately when no produced part matches', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: 50,
          moneda_original: 'USD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
        }),
      ],
      deposito_gyd: 13000,
    });
    const real = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: 13000,
          moneda_original: 'GYD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente2@example.com',
          zelle_nombre: 'Nombre 2',
        }),
      ],
      total_gyd: null,
      sobrante_gyd: null,
      suma_partes_gyd: 13000,
    });
    const resultado = compararCaso(esperadoCaso, real);
    expect(resultado.clasificacion).toBe('WRONG');
    expect(resultado.motivos.join(' ')).toMatch(/identidad/);
    expect(resultado.motivos.join(' ')).toMatch(
      /monto_original esperado 50 USD, producido 13000 GYD/
    );
  });

  it('ignores the produced holder name when the expected side has none', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          servicio: 'zelle',
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: null,
          tarjeta: null,
          celular: null,
        }),
      ],
      deposito_gyd: null,
    });
    const real = esperado({
      partes: [
        parte({
          servicio: 'zelle',
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
          tarjeta: null,
          celular: null,
        }),
      ],
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('RIGHT');
  });

  it('is WRONG when the operation total differs from the deposit', () => {
    const esperadoCaso = esperado({ deposito_gyd: 5000 });
    const real = esperado({
      partes: [parte({ monto_gyd: 5000 })],
      total_gyd: 4000,
      sobrante_gyd: 0,
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('WRONG');
    expect(compararCaso(esperadoCaso, real).motivos.join(' ')).toMatch(/total/);
  });

  it('is WRONG when the produced parts leave surplus', () => {
    const esperadoCaso = esperado({ deposito_gyd: 5000 });
    const real = esperado({
      partes: [parte({ monto_gyd: 4000 })],
      total_gyd: 5000,
      sobrante_gyd: 1000,
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('WRONG');
    expect(compararCaso(esperadoCaso, real).motivos.join(' ')).toMatch(
      /sobrante/
    );
  });

  it('keeps RIGHT for a recarga without a historical original amount when the numbers match', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          servicio: 'recarga',
          monto_gyd: 5200,
          tarjeta: null,
          celular: null,
          monto_original: null,
          moneda_original: null,
        }),
      ],
      numeros_recarga: ['59900001'],
      deposito_gyd: null,
    });
    const real = esperado({
      partes: [
        parte({
          servicio: 'recarga',
          monto_gyd: 9999,
          tarjeta: null,
          celular: null,
          monto_original: null,
          moneda_original: null,
        }),
      ],
      numeros_recarga: ['59900001'],
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('RIGHT');
  });

  it('is RIGHT for a matching multi-part case with the customer split', () => {
    // The historical case has no invented per-part GYD (null); the produced draft computes
    // its own GYD from the customer's CUP split. Only the original pair is compared.
    const esperadoCaso = esperado({
      partes: [
        parte({
          posicion: 1,
          tarjeta: '0001',
          celular: '59900001',
          monto_gyd: null,
          monto_original: 10000,
          moneda_original: 'CUP',
        }),
        parte({
          posicion: 2,
          tarjeta: '0002',
          celular: '59900002',
          monto_gyd: null,
          monto_original: 5000,
          moneda_original: 'CUP',
        }),
      ],
      deposito_gyd: 15000,
    });
    const real = esperado({
      partes: [
        parte({
          posicion: 1,
          tarjeta: '0001',
          celular: '59900001',
          monto_gyd: 10000,
          monto_original: 10000,
          moneda_original: 'CUP',
        }),
        parte({
          posicion: 2,
          tarjeta: '0002',
          celular: '59900002',
          monto_gyd: 5000,
          monto_original: 5000,
          moneda_original: 'CUP',
        }),
      ],
      total_gyd: 15000,
      sobrante_gyd: null,
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('RIGHT');
  });

  it('compares recarga and saldo numbers', () => {
    const base = esperado({ partes: [], numeros_recarga: ['59900001'] });
    expect(
      clasificarCaso(
        base,
        esperado({ partes: [], numeros_recarga: ['59900001'] })
      )
    ).toBe('RIGHT');
    expect(
      clasificarCaso(base, esperado({ partes: [], numeros_recarga: [] }))
    ).toBe('WRONG');
  });
});

describe('clasificarCaso: ASKS con montos dudosos', () => {
  it('stays WRONG when a part amount differs and there is no doubt', () => {
    const esperadoCaso = esperado({
      partes: [parte({ monto_original: 5000, moneda_original: 'CUP' })],
      deposito_gyd: 5000,
    });
    const real = esperado({
      partes: [
        parte({
          monto_gyd: 5000,
          monto_original: 4000,
          moneda_original: 'CUP',
        }),
      ],
      total_gyd: 5000,
      sobrante_gyd: null,
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('WRONG');
  });

  it('stays WRONG when the total is wrong with complete parts', () => {
    const esperadoCaso = esperado({
      partes: [parte({ monto_original: 5000, moneda_original: 'CUP' })],
      deposito_gyd: 5000,
    });
    const real = esperado({
      partes: [
        parte({
          monto_gyd: 5000,
          monto_original: 5000,
          moneda_original: 'CUP',
        }),
      ],
      total_gyd: 4000,
      sobrante_gyd: 0,
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('WRONG');
  });

  it('stays WRONG when the doubt does not include the expected amount', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          servicio: 'cuban_card',
          monto_gyd: null,
          monto_original: 10000,
          moneda_original: 'CUP',
          tarjeta: '0001',
          celular: '59900001',
        }),
      ],
      deposito_gyd: 10000,
    });
    const real = esperado({
      partes: [
        parte({
          servicio: 'cuban_card',
          monto_gyd: null,
          monto_original: null,
          moneda_original: null,
          tarjeta: '0001',
          celular: '59900001',
        }),
      ],
      total_gyd: null,
      sobrante_gyd: 10000,
      dudas: [{ campo: 'monto', candidatos: ['7000'] }],
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('WRONG');
  });

  it('is ASKS when the doubtful amounts name the expected cards and nothing was written', () => {
    const esperadoCaso = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 14300,
          monto_original: 55,
          moneda_original: 'USD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
        }),
        parte({
          posicion: 1,
          servicio: 'cuban_card',
          monto_gyd: null,
          monto_original: 10000,
          moneda_original: 'CUP',
          tarjeta: '0001',
          celular: '59900001',
        }),
        parte({
          posicion: 2,
          servicio: 'cuban_card',
          monto_gyd: null,
          monto_original: 5000,
          moneda_original: 'CUP',
          tarjeta: '0002',
          celular: '59900002',
        }),
      ],
      deposito_gyd: 29300,
    });
    const real = esperado({
      partes: [
        parte({
          posicion: 1,
          servicio: 'zelle',
          monto_gyd: 14300,
          monto_original: 55,
          moneda_original: 'USD',
          tarjeta: null,
          celular: null,
          zelle_cuenta: 'cliente1@example.com',
          zelle_nombre: 'Nombre 1',
        }),
        parte({
          posicion: 2,
          servicio: 'cuban_card',
          monto_gyd: null,
          monto_original: null,
          moneda_original: null,
          tarjeta: '0001',
          celular: '59900001',
        }),
        parte({
          posicion: 3,
          servicio: 'cuban_card',
          monto_gyd: null,
          monto_original: null,
          moneda_original: null,
          tarjeta: '0002',
          celular: '59900002',
        }),
      ],
      total_gyd: null,
      sobrante_gyd: 15000,
      dudas: [
        { campo: 'monto', candidatos: ['10000', '5000', '0001', '0002'] },
      ],
    });
    expect(clasificarCaso(esperadoCaso, real)).toBe('ASKS');
  });
});

function datosConversacion(
  over: Partial<DatosConversacion> = {}
): DatosConversacion {
  return {
    conversation_id: CONV,
    tipo: 'cuban_card',
    clasificacion_historica: 'RIGHT',
    lotes: [
      {
        eventos: [
          {
            id: 1,
            tipo: 'text',
            contenido: `mi tarjeta ${CARD_A} y mi celular ${PHONE_A}`,
            whatsapp_message_id: 'w-text-1',
            creado_at: '2026-12-03T10:00:00Z',
          },
        ],
        lecturas: [],
      },
    ],
    operaciones: [
      {
        id: OP,
        servicio: 'cuban_card',
        monto_gyd: 5000,
        destinatarios: [
          {
            operacion_id: OP,
            posicion: 1,
            monto_gyd: 5000,
            card_number: CARD_A,
            phone: PHONE_A,
            nombre: NAME_A,
            status: 'vigente',
          },
        ],
      },
    ],
    deposito: { monto_gyd: 5000, lote_index: 0 },
    ediciones_guionadas: [],
    ...over,
  };
}

function uuidFalsa(): () => string {
  let n = 0;
  return () => {
    n += 1;
    return `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
  };
}

describe('exportar: construccion del caso', () => {
  it('builds a pseudonymised case with offsets, synthetic ids and expected parts', () => {
    const { caso, llaves, sensibles } = construirCaso(datosConversacion(), {
      generarUuid: uuidFalsa(),
    });

    expect(caso.schema).toBe('pedido-borrador/replay-caso/v1');
    expect(caso.burst).toHaveLength(1);
    expect(caso.burst[0].items.length).toBeGreaterThanOrEqual(2);
    expect(caso.burst[0].items.every((i) => i.offset_s === 0)).toBe(true);
    expect(caso.esperado.partes[0]).toMatchObject({
      servicio: 'cuban_card',
      monto_gyd: 5000,
      tarjeta: '0001',
      celular: '59900001',
    });
    expect(caso.deposito).toEqual({ monto_gyd: 5000, burst_index: 0 });
    expect(llaves.some((l) => l.prefijo === CONV.slice(0, 8))).toBe(true);
    expect(llaves.some((l) => l.prefijo === OP.slice(0, 8))).toBe(true);
    expect(sensibles.tarjetas).toContain(CARD_A);
    expect(JSON.stringify(caso)).not.toContain(CARD_A);
    expect(JSON.stringify(caso)).not.toContain(PHONE_A);
    expect(() => validarCaso(caso)).not.toThrow();
    expect(() => verificarFugasCaso(caso, sensibles)).not.toThrow();
  });

  function operacionCon(amount: number, currency: string): DatosConversacion['operaciones'] {
    return [
      {
        id: OP,
        servicio: 'cuban_card',
        monto_gyd: 5000,
        destinatarios: [
          {
            operacion_id: OP,
            posicion: 1,
            monto_gyd: 5000,
            card_number: CARD_A,
            phone: PHONE_A,
            nombre: NAME_A,
            amount,
            currency,
            status: 'vigente',
          },
        ],
      },
    ];
  }

  function loteCon(texto: string): DatosConversacion['lotes'] {
    return [
      {
        eventos: [
          {
            id: 1,
            tipo: 'text',
            contenido: texto,
            whatsapp_message_id: 'w-text-1',
            creado_at: '2026-12-03T10:00:00Z',
          },
        ],
        lecturas: [],
      },
    ];
  }

  it('drops the beneficiary pair when the customer items do not carry it', () => {
    const datos = datosConversacion({
      operaciones: operacionCon(18000, 'CUP'),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].monto_original).toBeNull();
    expect(caso.esperado.partes[0].moneda_original).toBeNull();
    expect(caso.notas ?? '').toMatch(/monto_original/);
  });

  it('keeps the beneficiary pair when a monto item carries the same value and currency', () => {
    const datos = datosConversacion({
      lotes: loteCon(`mi tarjeta ${CARD_A}, mi celular ${PHONE_A} y 18000 CUP`),
      operaciones: operacionCon(18000, 'CUP'),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].monto_original).toBe(18000);
    expect(caso.esperado.partes[0].moneda_original).toBe('CUP');
  });

  it('does not inherit a destination-currency pair when the customer stated the amount in GYD', () => {
    const datos = datosConversacion({
      lotes: loteCon(`mi tarjeta ${CARD_A}, mi celular ${PHONE_A} y 90000 GYD`),
      operaciones: operacionCon(346, 'USD'),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].monto_original).toBeNull();
    expect(caso.esperado.partes[0].moneda_original).toBeNull();
  });

  it('keeps the pair when the item carries no currency and the value matches the destination', () => {
    const datos = datosConversacion({
      lotes: loteCon(`mi tarjeta ${CARD_A}, mi celular ${PHONE_A} y 18000`),
      operaciones: operacionCon(18000, 'CUP'),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].monto_original).toBe(18000);
    expect(caso.esperado.partes[0].moneda_original).toBe('CUP');
  });

  function operacionZelleCon(nombre: string): DatosConversacion['operaciones'] {
    return [
      {
        id: OP,
        servicio: 'zelle',
        monto_gyd: 5000,
        destinatarios: [
          {
            operacion_id: OP,
            posicion: 1,
            monto_gyd: 5000,
            zelle_account: EMAIL_A,
            nombre,
            status: 'vigente',
          },
        ],
      },
    ];
  }

  it('drops the recipient holder name when the customer named a different holder', () => {
    const datos = datosConversacion({
      lotes: loteCon(`zelle ${EMAIL_A} a nombre de ${NAME_A}`),
      operaciones: operacionZelleCon('Otro Titular'),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].zelle_nombre).toBeNull();
    expect(caso.notas ?? '').toMatch(/zelle_nombre/);
  });

  it('keeps the recipient holder name when the customer named the same holder', () => {
    const datos = datosConversacion({
      lotes: loteCon(`zelle ${EMAIL_A} a nombre de ${NAME_A}`),
      operaciones: operacionZelleCon(NAME_A),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].zelle_nombre).toBe('Nombre 1');
  });

  it('drops the holder name when the customer provided none', () => {
    const datos = datosConversacion({
      lotes: loteCon(`zelle ${EMAIL_A}`),
      operaciones: operacionZelleCon(NAME_A),
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0].zelle_nombre).toBeNull();
  });

  it('keeps vision and audio origins when the lot carries them', () => {
    const datos = datosConversacion({
      lotes: [
        {
          eventos: [
            {
              id: 1,
              tipo: 'audio',
              contenido: '',
              whatsapp_message_id: 'w-audio-1',
              creado_at: '2026-12-03T10:00:00Z',
            },
          ],
          lecturas: [],
          transcripciones: { 'w-audio-1': `mi celular es ${PHONE_A}` },
        },
      ],
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.burst[0].items.some((i) => i.origen === 'audio')).toBe(true);
  });

  it('detects a leak injected into the case', () => {
    const { caso, sensibles } = construirCaso(datosConversacion(), {
      generarUuid: uuidFalsa(),
    });
    caso.notas = `fuga ${CARD_A}`;
    expect(() => verificarFugasCaso(caso, sensibles)).toThrow(/tarjeta/i);
  });

  it('rejects a malformed case', () => {
    const { caso } = construirCaso(datosConversacion(), {
      generarUuid: uuidFalsa(),
    });
    expect(() =>
      validarCaso({ ...caso, schema: 'otro' } as unknown as CasoReplay)
    ).toThrow();
    expect(() =>
      validarCaso({ ...caso, burst: [] } as unknown as CasoReplay)
    ).toThrow();
  });

  it('builds the export package and a local key file', () => {
    const paquete = construirPaqueteExportacion([datosConversacion()], {
      generarUuid: uuidFalsa(),
    });
    expect(paquete.archivos.length).toBe(1);
    expect(paquete.llave.llaves.length).toBeGreaterThanOrEqual(2);
    expect(paquete.resumen.casos).toBe(1);
    expect(paquete.resumen.fugas).toBe(0);
  });

  it('keeps a recarga part and its numbers in the expected result', () => {
    const datos = datosConversacion({
      tipo: 'recarga',
      operaciones: [
        {
          id: OP,
          servicio: 'recarga',
          monto_gyd: 5200,
          destinatarios: [
            {
              operacion_id: OP,
              posicion: 1,
              phone: PHONE_A,
              status: 'vigente',
            },
          ],
        },
      ],
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0]).toMatchObject({
      servicio: 'recarga',
      monto_gyd: 5200,
      celular: null,
    });
    expect(caso.esperado.numeros_recarga).toEqual(['59900001']);
  });

  it('keeps a synthetic combo/visa part even when no operation is written', () => {
    const datos = datosConversacion({
      tipo: 'combo',
      clasificacion_historica: 'synthetic',
      operaciones: [
        { id: OP, servicio: 'combo', monto_gyd: 50000, destinatarios: [] },
      ],
    });
    const { caso } = construirCaso(datos, { generarUuid: uuidFalsa() });
    expect(caso.esperado.partes[0]).toMatchObject({
      servicio: 'combo',
      monto_gyd: 50000,
    });
    expect(caso.esperado.numeros_recarga).toEqual([]);
  });

  it('refuses a key file inside the repository', () => {
    expect(() =>
      validarRutaLlave(
        '/home/onlinefreedom/wacrm-worktrees/pedido-borrador-wu15/llave.json',
        {
          raiz: '/home/onlinefreedom/wacrm-worktrees/pedido-borrador-wu15',
        }
      )
    ).toThrow(/fuera del repositorio|outside/i);
    expect(() =>
      validarRutaLlave(
        '/home/onlinefreedom/wacrm-replay/pedido-borrador/llave.json',
        {
          raiz: '/home/onlinefreedom/wacrm-worktrees/pedido-borrador-wu15',
        }
      )
    ).not.toThrow();
  });

  it('refuses to export without the owner go-ahead', () => {
    expect(() => exigirAutorizacionProduccion({})).toThrow(/go-ahead|autoriz/i);
    expect(() =>
      exigirAutorizacionProduccion({ autorizadoPorDueno: true })
    ).not.toThrow();
  });
});

function casoMinimo(over: Partial<CasoReplay> = {}): CasoReplay {
  return {
    schema: 'pedido-borrador/replay-caso/v1',
    id: '00000000-0000-4000-8000-000000000100',
    contacto: '00000000-0000-4000-8000-000000000101',
    conversacion: '00000000-0000-4000-8000-000000000102',
    tipo: 'cuban_card',
    clasificacion_historica: 'RIGHT',
    burst: [
      {
        offset_inicio_s: 0,
        eventos: [
          {
            id: '00000000-0000-4000-8000-000000000103',
            tipo: 'text',
            contenido: 'mi celular 59900001',
            wamid: 'wamid.replay.1',
            offset_s: 0,
          },
        ],
        items: [
          {
            evento_id: '00000000-0000-4000-8000-000000000103',
            wamid: 'wamid.replay.1',
            offset_s: 0,
            orden: 0,
            origen: 'text',
            tipo: 'celular',
            valor: '59900001',
            moneda: null,
            ref_ultimos4: null,
          },
        ],
      },
    ],
    esperado: esperado(),
    deposito: { monto_gyd: 5000, burst_index: 0 },
    ediciones_guionadas: [
      {
        burst_index: 0,
        ediciones: [{ op: 'fijar_dato', campo: 'celular' }],
        nota: 'correccion',
      },
    ],
    ...over,
  };
}

function casoVision(): CasoReplay {
  return casoMinimo({
    burst: [
      {
        offset_inicio_s: 0,
        eventos: [
          {
            id: '00000000-0000-4000-8000-000000000201',
            tipo: 'text',
            contenido: '',
            wamid: 'wamid.vision.1',
            offset_s: 0,
          },
        ],
        items: [
          {
            evento_id: '00000000-0000-4000-8000-000000000201',
            wamid: 'wamid.vision.1',
            offset_s: 0,
            orden: 0,
            origen: 'vision',
            tipo: 'tarjeta',
            valor: '9200000000000001',
            moneda: null,
            ref_ultimos4: null,
          },
        ],
      },
    ],
  });
}

function fila(over: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    render: {
      ok: true,
      modo: 'activo',
      deposito: { adjunto: true, verificado: true, monto_gyd: 5000 },
      total: { total_gyd: 5000, suma_partes_gyd: 5000, sobrante_gyd: null },
      partes: [
        {
          n: 1,
          servicio: 'cuban_card',
          monto_gyd: 5000,
          datos: {
            tarjeta: { ult4: '0001', estado: 'given' },
            celular: { valor: '59900001', estado: 'given' },
          },
        },
      ],
    },
    datos: [],
    dudas: [],
    fallos: 0,
    ...over,
  };
}

describe('reproducir: plan de staging', () => {
  it('orders contact, conversation, canary, deposit, events, ingest, edit and cleanup', () => {
    const plan = construirPlanCaso(casoMinimo(), {
      ahora: Date.parse('2026-12-03T12:00:00Z'),
    });
    const sql = plan.pasos.map((p) => p.sql).join('\n');

    expect(sql).toMatch(/INSERT INTO contacts/);
    expect(sql).toMatch(/INSERT INTO conversations/);
    expect(sql).toMatch(/pedido_borrador_canario/);
    expect(sql).toMatch(/INSERT INTO session_events/);
    expect(sql).toMatch(/cerebro_borrador_ingerir/);
    expect(sql).toMatch(/cerebro_borrador_editar/);

    const deposito = plan.pasos.findIndex((p) =>
      /INSERT INTO depositos_mmg/.test(p.sql)
    );
    const ingesta = plan.pasos.findIndex((p) =>
      /cerebro_borrador_ingerir/.test(p.sql)
    );
    expect(deposito).toBeGreaterThanOrEqual(0);
    expect(deposito).toBeLessThan(ingesta);

    expect(plan.limpieza.length).toBeGreaterThan(0);
    expect(plan.limpieza.map((p) => p.sql).join('\n')).toMatch(
      /DELETE FROM cerebro_borrador/
    );
    expect(plan.limpieza.map((p) => p.sql).join('\n')).toMatch(
      /pedido_borrador_canario/
    );
  });

  it('uses one ingest call per original burst', () => {
    const dosBursts = casoMinimo({
      burst: [casoMinimo().burst[0], casoMinimo().burst[0]],
      deposito: { monto_gyd: 5000, burst_index: 1 },
    });
    const plan = construirPlanCaso(dosBursts, { ahora: 0 });
    const ingestas = plan.pasos.filter((p) =>
      /cerebro_borrador_ingerir/.test(p.sql)
    );
    expect(ingestas).toHaveLength(2);
  });

  it('sets an ascending ts on ingest items from offset_s and keeps orden within an event', () => {
    const dosEventos = casoMinimo({
      burst: [
        {
          offset_inicio_s: 0,
          eventos: [
            {
              id: '00000000-0000-4000-8000-000000000103',
              tipo: 'text',
              contenido: 'tarjeta y monto',
              wamid: 'w-text-1',
              offset_s: 10,
            },
            {
              id: '00000000-0000-4000-8000-000000000104',
              tipo: 'text',
              contenido: 'celular',
              wamid: 'w-text-2',
              offset_s: 20,
            },
          ],
          items: [
            {
              evento_id: '00000000-0000-4000-8000-000000000103',
              wamid: 'w-text-1',
              offset_s: 10,
              orden: 0,
              origen: 'text',
              tipo: 'tarjeta',
              valor: '9200000000000001',
              moneda: null,
              ref_ultimos4: null,
            },
            {
              evento_id: '00000000-0000-4000-8000-000000000103',
              wamid: 'w-text-1',
              offset_s: 10,
              orden: 1,
              origen: 'text',
              tipo: 'monto',
              valor: '5000',
              moneda: 'GYD',
              ref_ultimos4: null,
            },
            {
              evento_id: '00000000-0000-4000-8000-000000000104',
              wamid: 'w-text-2',
              offset_s: 20,
              orden: 0,
              origen: 'text',
              tipo: 'celular',
              valor: '59900001',
              moneda: null,
              ref_ultimos4: null,
            },
          ],
        },
      ],
      deposito: { monto_gyd: 5000, burst_index: 0 },
    });
    const plan = construirPlanCaso(dosEventos, { ahora: 0 });
    const ingesta = plan.pasos.find((p) =>
      /cerebro_borrador_ingerir/.test(p.sql)
    );
    const items = ingesta?.parametros[1] as Array<{ ts: string; orden: number }>;
    const t0 = 0 - (20 + 60) * 1000;
    expect(items[0].ts).toBe(new Date(t0 + 10_000).toISOString());
    expect(items[1].ts).toBe(new Date(t0 + 10_000).toISOString());
    expect(items[2].ts).toBe(new Date(t0 + 20_000).toISOString());
    expect(items[0].orden).toBe(0);
    expect(items[1].orden).toBe(1);
    expect(Date.parse(items[2].ts)).toBeGreaterThan(Date.parse(items[0].ts));
  });

  it('binds synthetic event ids to the inserted session_events.id bigint', () => {
    const caso = casoMinimo();
    const plan = construirPlanCaso(caso, { ahora: 0 });
    const evento = plan.pasos.find((p) => p.sql === SQL_EVENTO);
    const ingesta = plan.pasos.find((p) => /cerebro_borrador_ingerir/.test(p.sql));
    const derivado = idEventoBigint(caso.burst[0].eventos[0].id);
    expect(derivado).toMatch(/^-\d+$/);
    expect(evento?.parametros[0]).toBe(derivado);
    const items = ingesta?.parametros[1] as Array<{ evento_id: string | null }>;
    expect(items[0].evento_id).toBe(derivado);
  });

  it('inserts the vision reading that justifies every vision-origin item before its ingest', () => {
    const plan = construirPlanCaso(casoVision(), { ahora: 0 });
    const vision = plan.pasos.filter((p) => p.sql === SQL_VISION);
    expect(vision).toHaveLength(1);
    expect(vision[0].parametros).toEqual(
      expect.arrayContaining([
        casoVision().conversacion,
        expect.stringMatching(/^replay:/),
        'wamid.vision.1',
        expect.any(String),
        'tarjeta',
        '9200000000000001',
      ])
    );
    const visionIdx = plan.pasos.indexOf(vision[0]);
    const ingestaIdx = plan.pasos.findIndex((p) =>
      /cerebro_borrador_ingerir/.test(p.sql)
    );
    expect(visionIdx).toBeGreaterThanOrEqual(0);
    expect(visionIdx).toBeLessThan(ingestaIdx);
  });

  it('uses the case lecturas block when present', () => {
    const caso = casoMinimo({
      lecturas: [
        {
          wamid: 'wamid.lectura.1',
          offset_s: 0,
          tipo: 'tarjeta',
          numero_tarjeta: '9200000000000009',
        },
      ],
    });
    const plan = construirPlanCaso(caso, { ahora: 0 });
    const vision = plan.pasos.filter((p) => p.sql === SQL_VISION);
    expect(vision).toHaveLength(1);
    expect(vision[0].parametros).toEqual(
      expect.arrayContaining([
        'wamid.lectura.1',
        'tarjeta',
        '9200000000000009',
      ])
    );
  });

  it('cleans the vision readings with the conversation', () => {
    const plan = construirPlanCaso(casoVision(), { ahora: 0 });
    expect(
      plan.limpieza.some((p) =>
        /DELETE FROM cerebro_lecturas_vision/.test(p.sql)
      )
    ).toBe(true);
  });

  it('compresses a multi-day timeline into the last 23 hours and documents the scale', () => {
    const larga = casoMinimo({
      burst: [
        {
          offset_inicio_s: 0,
          eventos: [
            {
              id: '00000000-0000-4000-8000-000000000301',
              tipo: 'text',
              contenido: 'a',
              wamid: 'w-larga-1',
              offset_s: 0,
            },
          ],
          items: [],
        },
        {
          offset_inicio_s: 3 * 24 * 3600,
          eventos: [
            {
              id: '00000000-0000-4000-8000-000000000302',
              tipo: 'text',
              contenido: 'b',
              wamid: 'w-larga-2',
              offset_s: 3 * 24 * 3600,
            },
          ],
          items: [],
        },
      ],
      deposito: { monto_gyd: 5000, burst_index: 0 },
    });
    const ahora = Date.parse('2026-12-03T12:00:00Z');
    const plan = construirPlanCaso(larga, { ahora });
    expect(plan.timeline.factor).toBeLessThan(1);
    expect(plan.timeline.max_offset_s).toBe(3 * 24 * 3600);
    const eventos = plan.pasos.filter((p) => p.tipo === 'evento');
    const ts = eventos.map((p) => Date.parse(String(p.parametros[6])));
    expect(ts[0]).toBeGreaterThanOrEqual(ahora - 23 * 3600 * 1000);
    expect(ts[0]).toBeLessThan(ts[1]);
  });

  it('refuses to run on staging without the orchestrator and owner go-ahead', () => {
    expect(() =>
      exigirAutorizacionStaging({
        entorno: 'produccion',
        confirmarEjecucion: true,
        aprobacionDueno: true,
      })
    ).toThrow(/staging/i);
    expect(() =>
      exigirAutorizacionStaging({
        entorno: 'staging',
        confirmarEjecucion: true,
      })
    ).toThrow(/go-ahead|aprobacion/i);
    expect(() =>
      exigirAutorizacionStaging({
        entorno: 'staging',
        confirmarEjecucion: true,
        aprobacionDueno: true,
      })
    ).not.toThrow();
  });
});

describe('reproducir: estado final y clasificacion', () => {
  it('maps the render plus draft rows to the comparison shape', () => {
    const real = mapearEstadoFinalAReal(
      fila({
        datos: [
          { servicio: 'recarga', campo: 'numero_recarga', valor: '59900002' },
        ],
        dudas: [
          { campo: 'celular', valor: '59900003', candidatos: ['59900001'] },
        ],
      }) as never
    );
    expect(real.partes[0]).toMatchObject({
      tarjeta: '0001',
      celular: '59900001',
    });
    expect(real.numeros_recarga).toEqual(['59900002']);
    expect(real.dudas[0]).toEqual({
      campo: 'celular',
      candidatos: ['59900003', '59900001'],
    });
  });

  it('maps the render name datum to the comparator zelle_nombre', () => {
    const real = mapearEstadoFinalAReal(
      fila({
        render: {
          ok: true,
          modo: 'activo',
          partes: [
            {
              n: 1,
              servicio: 'zelle',
              monto_gyd: 14300,
              datos: {
                zelle_cuenta: { valor: 'cliente1@example.com' },
                nombre: { valor: 'Nombre 1' },
              },
            },
          ],
        },
      }) as never
    );
    expect(real.partes[0].zelle_nombre).toBe('Nombre 1');
    expect(real.partes[0].zelle_cuenta).toBe('cliente1@example.com');
  });

  it('exposes monto_origen on the mapped produced parts', () => {
    const real = mapearEstadoFinalAReal(
      fila({
        render: {
          ok: true,
          modo: 'activo',
          partes: [
            {
              n: 1,
              servicio: 'zelle',
              monto_gyd: 13000,
              monto_original: '13000 GYD',
              monto_origen: 'total',
              datos: { zelle_cuenta: { valor: 'cliente1@example.com' } },
            },
          ],
        },
      }) as never
    );
    expect(real.partes[0].monto_origen).toBe('total');
  });

  it('exposes monto_origen from the draft part rows when the render omits it', () => {
    const real = mapearEstadoFinalAReal(
      fila({
        render: {
          ok: true,
          modo: 'activo',
          partes: [
            {
              n: 1,
              servicio: 'zelle',
              monto_gyd: 13000,
              monto_original: '13000 GYD',
              datos: { zelle_cuenta: { valor: 'cliente1@example.com' } },
            },
          ],
        },
        partes_origen: [{ n: 1, monto_origen: 'total' }],
      }) as never
    );
    expect(real.partes[0].monto_origen).toBe('total');
  });

  it('fails the report schema check on an empty case set', () => {
    const informe = construirInforme([]);
    expect(() => validarInforme(informe)).toThrow(/vac|empty|caso/i);
  });

  it('counts classifications and marks the report not ok on WRONG or failures', () => {
    const informe = construirInforme([
      { caso: 'a', clasificacion: 'RIGHT', fallos: 0 },
      { caso: 'b', clasificacion: 'WRONG', fallos: 2 },
    ]);
    expect(informe.resumen).toMatchObject({
      RIGHT: 1,
      WRONG: 1,
      ASKS: 0,
      fallos: 2,
    });
    expect(informe.ok).toBe(false);
    expect(() => validarInforme(informe)).not.toThrow();
  });
});

describe('reproducir: ejecucion con ejecutor inyectado', () => {
  function ejecutorFalso(
    sobre: (sql: string) => Record<string, unknown>[] = () => [fila()]
  ) {
    const llamadas: string[] = [];
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        llamadas.push(sql);
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return sobre(sql) as never;
        }
        return [] as never;
      },
    };
    return { ejecutor, llamadas };
  }

  it('classifies a case and cleans up every replay row', async () => {
    const { ejecutor, llamadas } = ejecutorFalso();
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].clasificacion).toBe('RIGHT');
    expect(informe.ok).toBe(true);
    expect(llamadas.some((s) => /DELETE FROM cerebro_borrador/.test(s))).toBe(
      true
    );
    expect(llamadas.some((s) => /DELETE FROM session_events/.test(s))).toBe(
      true
    );
  });

  it('carries motives, expected vs produced parts, ingest results, draft state and counts', async () => {
    const filaCompleta = fila({
      render: {
        ok: true,
        modo: 'activo',
        deposito: { adjunto: true, verificado: true, monto_gyd: 5000 },
        total: { total_gyd: 5000, suma_partes_gyd: 5000, sobrante_gyd: null },
        materializacion: { resultado: 'unchanged', detalle: {} },
        faltantes: ['parte 1: celular'],
        partes: [
          {
            n: 1,
            servicio: 'cuban_card',
            monto_gyd: 5000,
            monto_original: '5000 CUP',
            datos: {
              tarjeta: { ult4: '0001', estado: 'given' },
              celular: { valor: '59900009', estado: 'given' },
            },
          },
        ],
      },
      eventos: [
        {
          tipo: 'ingest',
          resultado: {
            ok: true,
            materializacion: { resultado: 'unchanged' },
            rechazados: [],
          },
        },
      ],
    });
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        if (/cerebro_borrador_ingerir/.test(sql)) {
          return [
            {
              borrador: {
                ok: true,
                materializacion: { resultado: 'unchanged' },
                rechazados: [],
              },
            },
          ] as never;
        }
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return [filaCompleta] as never;
        }
        return [] as never;
      },
    };

    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], { ahora: 0 });
    const caso = informe.casos[0];

    expect(informe.schema).toBe('pedido-borrador/replay-informe/v2');
    expect(caso.clasificacion).toBe('WRONG');
    expect(caso.motivos?.length).toBeGreaterThan(0);
    expect(caso.motivos?.join(' ')).toMatch(/celular/);
    expect(caso.esperado?.deposito_gyd).toBe(5000);
    expect(caso.real?.partes[0].celular).toBe('59900009');
    expect(caso.real?.partes[0].monto_original).toBe(5000);
    expect(caso.ingestas).toEqual([
      expect.objectContaining({ ok: true, materializacion: 'unchanged' }),
    ]);
    expect(caso.draft?.partes[0].datos).toEqual(
      expect.objectContaining({ celular: expect.anything() })
    );
    expect(caso.draft?.materializacion).toEqual(
      expect.objectContaining({ resultado: 'unchanged' })
    );
    expect(caso.draft?.faltantes).toContain('parte 1: celular');
    expect(caso.conteos).toEqual({
      bursts: 1,
      ingestas: 1,
      eventos: 1,
      items: 1,
      fallos: 0,
    });
  });

  it('records zero cleanup counts per case and re-checks the whole set at the end', async () => {
    const { ejecutor } = ejecutorFalso();
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].limpieza?.ok).toBe(true);
    expect(informe.casos[0].limpieza?.tablas).toMatchObject({
      cerebro_borrador: 0,
      cerebro_borrador_parte: 0,
      cerebro_borrador_dato: 0,
      cerebro_borrador_evento: 0,
      session_events: 0,
      messages: 0,
      conversations: 0,
      contacts: 0,
      remittance_operations: 0,
      remittance_beneficiaries: 0,
      depositos_mmg: 0,
    });
    expect(informe.casos[0].limpieza?.canario).toBe('');
    expect(informe.limpieza_final).toMatchObject({
      casos: 1,
      ok: true,
      canario: '',
    });
  });

  it('fails the report when a case leaves cleanup rows or the canary', async () => {
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        if (/UNION ALL SELECT 'cerebro_borrador_parte'/.test(sql)) {
          return [
            { tabla: 'cerebro_borrador', n: 1 },
            { tabla: 'cerebro_borrador_parte', n: 0 },
            { tabla: 'cerebro_borrador_dato', n: 0 },
            { tabla: 'cerebro_borrador_evento', n: 0 },
            { tabla: 'session_events', n: 0 },
            { tabla: 'messages', n: 0 },
            { tabla: 'conversations', n: 0 },
            { tabla: 'contacts', n: 0 },
            { tabla: 'remittance_operations', n: 0 },
            { tabla: 'remittance_beneficiaries', n: 0 },
            { tabla: 'depositos_mmg', n: 0 },
          ] as never;
        }
        if (/SELECT valor FROM cerebro_config/.test(sql)) {
          return [{ valor: '' }] as never;
        }
        if (/cerebro_borrador_ingerir/.test(sql)) {
          return [
            {
              borrador: {
                ok: true,
                materializacion: { resultado: 'unchanged' },
                rechazados: [],
              },
            },
          ] as never;
        }
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return [fila()] as never;
        }
        return [] as never;
      },
    };
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].limpieza?.ok).toBe(false);
    expect(informe.limpieza_final?.ok).toBe(false);
    expect(informe.ok).toBe(false);
  });

  it('counts written and unchanged ingest calls', async () => {
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        if (/cerebro_borrador_ingerir/.test(sql)) {
          return [
            {
              borrador: {
                ok: true,
                materializacion: { resultado: 'written' },
                rechazados: [],
              },
            },
          ] as never;
        }
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return [fila()] as never;
        }
        return [] as never;
      },
    };
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.resumen.escrituras).toEqual({
      written: 1,
      unchanged: 0,
      total: 1,
    });
  });

  it('records the timeline scale in the report', async () => {
    const { ejecutor } = ejecutorFalso();
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].timeline).toMatchObject({
      factor: 1,
      ventana_s: 23 * 3600,
    });
  });

  it('exposes monto_origen in the report real and draft parts', async () => {
    const render = {
      ok: true,
      modo: 'activo',
      partes: [
        {
          n: 1,
          servicio: 'zelle',
          monto_gyd: 13000,
          monto_original: '13000 GYD',
          monto_origen: 'total',
          datos: { zelle_cuenta: { valor: 'cliente1@example.com' } },
        },
      ],
    };
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        if (/cerebro_borrador_ingerir/.test(sql)) {
          return [
            {
              borrador: {
                ok: true,
                materializacion: { resultado: 'unchanged' },
                rechazados: [],
              },
            },
          ] as never;
        }
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return [fila({ render })] as never;
        }
        return [] as never;
      },
    };
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].real?.partes[0].monto_origen).toBe('total');
    expect(informe.casos[0].draft?.partes[0].monto_origen).toBe('total');
  });

  it('exposes the draft part monto_origen from the part rows in the report', async () => {
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        if (/cerebro_borrador_ingerir/.test(sql)) {
          return [
            {
              borrador: {
                ok: true,
                materializacion: { resultado: 'unchanged' },
                rechazados: [],
              },
            },
          ] as never;
        }
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return [
            fila({
              render: {
                ok: true,
                modo: 'activo',
                partes: [
                  {
                    n: 1,
                    servicio: 'zelle',
                    monto_gyd: 13000,
                    monto_original: '13000 GYD',
                    datos: {
                      zelle_cuenta: { valor: 'cliente1@example.com' },
                    },
                  },
                ],
              },
              partes_origen: [{ n: 1, monto_origen: 'total' }],
            }),
          ] as never;
        }
        return [] as never;
      },
    };
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].draft?.partes[0].monto_origen).toBe('total');
    expect(informe.casos[0].real?.partes[0].monto_origen).toBe('total');
  });

  it('records a harness error and still cleans up', async () => {
    const llamadas: string[] = [];
    const ejecutor: EjecutorSql = {
      async consultar(sql) {
        llamadas.push(sql);
        if (/cerebro_borrador_ingerir/.test(sql))
          throw new Error('fallo simulado');
        if (
          /cerebro_borrador_ver/.test(sql) ||
          /FROM cerebro_borrador_dato/.test(sql)
        ) {
          return [fila()] as never;
        }
        return [] as never;
      },
    };
    const informe = await ejecutarReplay(ejecutor, [casoMinimo()], {
      ahora: 0,
    });
    expect(informe.casos[0].error).toMatch(/fallo simulado/);
    expect(informe.ok).toBe(false);
    expect(llamadas.some((s) => /DELETE FROM cerebro_borrador/.test(s))).toBe(
      true
    );
  });
});

describe('reproducir: enlace de parametros psql', () => {
  it('defines every placeholder variable and keeps spaces, quotes and $', () => {
    const valores = [
      'a b',
      'c"d',
      'e$f',
      'g h',
      'i"j',
      'k$l',
      'm n',
      'o"p',
      'q$r',
      's t',
      'u"v',
      'w$x',
    ];
    const sql = `SELECT ${valores
      .map((_, indice) => `$${indice + 1}::text`)
      .join(', ')}`;
    const { texto, variables } = construirSql(sql, valores);
    const args = construirArgs(variables, '.env.staging');
    const script = args[args.indexOf('-c') + 1];
    expect(variables).toHaveLength(12);
    for (let i = 1; i <= 12; i += 1) {
      expect(script).toContain(`-v "\${${i}}"`);
      expect(texto).toContain(`:'p${i}'`);
      expect(variables[i - 1]).toBe(`p${i}=${valores[i - 1]}`);
    }
    expect(script).not.toMatch(/-v "\$10"/);
    expect(variables).toContain('p1=a b');
    expect(variables).toContain('p2=c"d');
    expect(variables).toContain('p3=e$f');
  });

  it('binds the tenth and later parameters', () => {
    const valores = [
      '1',
      '2',
      '3',
      '4',
      '5',
      '6',
      '7',
      '8',
      '9',
      'diez',
      'once',
      'doce',
    ];
    const { variables } = construirSql(
      'SELECT $10::text, $11::text, $12::text',
      valores
    );
    const args = construirArgs(variables, '.env.staging');
    const script = args[args.indexOf('-c') + 1];
    expect(script).toContain('-v "${10}"');
    expect(script).toContain('-v "${11}"');
    expect(script).toContain('-v "${12}"');
    expect(script).not.toMatch(/-v "\$10"/);
    expect(variables[9]).toBe('p10=diez');
    expect(variables[10]).toBe('p11=once');
    expect(variables[11]).toBe('p12=doce');
  });
});
