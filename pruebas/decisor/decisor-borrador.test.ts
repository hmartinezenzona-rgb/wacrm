// `Pedido borrador` block in the Decisor (order draft, F1).
//
// Spec `order-draft-agent-surface`: the draft is rendered as a table to the agent and, for a
// draft-handled conversation, NO beneficiary/reparto prose notes are emitted. The Decisor reads
// `$('Pedido borrador').first().json.borrador` (set only when `ok === true` and `modo === 'activo'`);
// when it is set it pushes `borrador.tabla` plus one instruction note and skips the legacy chain.
//
// The rest of the node must not move: with the node absent, or with the mode `off`/`sombra`, the
// output is byte-identical to today.
import { describe, expect, it } from 'vitest';

import { correrDecisor, nota, type Entradas, type Salida } from './correr';

// A compact, single-line table keeps the note parser from confusing a multi-line render with more
// note lines; the node pushes `borrador.tabla` verbatim, so any string is valid.
const TABLA = 'PEDIDO (v7) 1) cuban_card 5,000 GYD (falta celular)';

const BORRADOR_ACTIVO = {
  ok: true,
  modo: 'activo',
  cambio: true,
  tabla: TABLA,
  resumen_cliente: 'Tu pedido: una tarjeta de 5,000 GYD; falta el celular.',
  faltantes: [
    'parte 1: celular',
    'sobrante 2000 GYD: destino pendiente',
    'celular 59900002: dueno pendiente',
  ],
  dudas: ['celular 59900003: tarjeta ...0002 o ...0003'],
  mensajes_cliente: [
    { id: 9101, hora: '14:20', texto: 'si, el mismo para las dos' },
  ],
  pistas_correccion: [
    { ultimos4: '0002', campo: 'celular', valor: '59900003', mensaje_id: 9101 },
  ],
};

/**
 * `correrDecisor` with a `Pedido borrador` output. The node row is `{ borrador: <render> }`
 * (`SELECT cerebro_borrador_ingerir(...) AS borrador`), so the render is wrapped like the real node.
 */
function conBorrador(borrador: unknown, extra: Entradas = {}): Salida {
  return correrDecisor({
    ...extra,
    borrador: { borrador },
  } as unknown as Entradas);
}

/** A turn whose snapshot and context would normally fire the beneficiary/reparto prose chain. */
function turnoDeLaCadena(): Entradas {
  return {
    ctx: { mensajes_cliente: 1, beneficiarios_registrados: [] },
    snapshot: {
      texto_completo: '9200 0000 0000 0001 59900001',
      tarjeta: '9200000000000001',
      celular: '59900001',
    },
  };
}

describe('pedido borrador: sin nodo, off o sombra no cambian la salida', () => {
  const base = (): Entradas => ({
    ctx: { mensajes_cliente: 1 },
    snapshot: { texto_completo: 'hola' },
  });

  it('el nodo ausente deja el mensaje y las notas exactamente como hoy', () => {
    const sinNodo = correrDecisor(base());
    expect(sinNodo.mensaje).toContain('hola');
  });

  it.each([
    ['off', { ...BORRADOR_ACTIVO, modo: 'off' }],
    ['sombra', { ...BORRADOR_ACTIVO, modo: 'sombra' }],
    ['activo con ok=false', { ...BORRADOR_ACTIVO, ok: false }],
  ])(
    'modo %s: mensaje y notas identicos al nodo ausente',
    (_caso, borrador) => {
      const sinNodo = correrDecisor(base());
      const conOtroModo = conBorrador(borrador, base());
      expect(conOtroModo.mensaje).toBe(sinNodo.mensaje);
      expect(conOtroModo.notas).toEqual(sinNodo.notas);
      expect(nota(conOtroModo, 'PEDIDO EN BORRADOR')).toBeUndefined();
    }
  );
});

describe('pedido borrador activo: la tabla y la nota de instrucciones entran al contexto', () => {
  const salida = conBorrador(BORRADOR_ACTIVO, turnoDeLaCadena());

  it('empuja borrador.tabla tal cual', () => {
    expect(salida.mensaje).toContain(TABLA);
  });

  it('empuja la nota que nombra TODO lo pendiente y la tool de edicion', () => {
    const n = nota(salida, 'PEDIDO EN BORRADOR') as string;
    expect(n).toBeDefined();
    for (const termino of [
      'FALTANTES',
      'DUDAS',
      'sobrante',
      'sin dueno',
      'audio',
      'editar_pedido',
      'mensajes_cliente',
      'PISTAS_CORRECCION',
      'mover_dato',
      'resumen_cliente',
    ]) {
      expect(n, termino).toContain(termino);
    }
  });
});

describe('pedido borrador activo: se salta la cadena de prosa de beneficiario/reparto', () => {
  it('no dice "TARJETA Y CELULAR DETECTADOS" ni ordena registrar_envio', () => {
    const s = conBorrador(BORRADOR_ACTIVO, turnoDeLaCadena());
    expect(nota(s, 'TARJETA Y CELULAR DETECTADOS')).toBeUndefined();
    expect(nota(s, 'Beneficiario YA REGISTRADO')).toBeUndefined();
    expect(nota(s, 'TOOL OBLIGATORIA EN ESTE TURNO') ?? '').not.toMatch(
      /registrar_envio/
    );
  });

  it('no emite la nota de varios beneficiarios', () => {
    const s = conBorrador(BORRADOR_ACTIVO, {
      ctx: { beneficiarios_registrados: [] },
      snapshot: {
        texto_completo: 'dos tarjetas',
        multi_beneficiario: true,
        tarjetas: ['9200000000000001', '9200000000000002'],
        celulares: ['59900001'],
      },
    });
    expect(nota(s, 'ENVIO A VARIOS BENEFICIARIOS')).toBeUndefined();
  });

  it('no emite la nota de reparto en curso', () => {
    const s = conBorrador(BORRADOR_ACTIVO, {
      ctx: {
        mensajes_cliente: 1,
        beneficiarios_registrados: [
          {
            t: 'multiple_distribution',
            posicion: 1,
            tarjeta: '9200000000000001',
            celular: '59900001',
            monto: 3000,
          },
          {
            t: 'multiple_distribution',
            posicion: 2,
            tarjeta: '9200000000000002',
            celular: '59900002',
            monto: 3000,
          },
        ],
      },
      snapshot: { texto_completo: '5 mil a cada una' },
    });
    expect(nota(s, 'REPARTO EN CURSO')).toBeUndefined();
  });

  it('no emite las notas de Zelle', () => {
    const s = conBorrador(BORRADOR_ACTIVO, {
      ctx: { mensajes_cliente: 1 },
      snapshot: {
        texto_completo: '100 usd por zelle',
        datos_zelle: true,
        zelle_nombre: 'Jose Perez',
        zelle_correo: 'jose@example.com',
        zelle_nombre_cuenta: 'jose@example.com',
      },
    });
    expect(nota(s, 'DATOS DE ZELLE DETECTADOS')).toBeUndefined();
    expect(nota(s, 'VARIAS CUENTAS ZELLE DETECTADAS')).toBeUndefined();
  });
});

describe('pedido borrador activo: solo se salta la cadena, el resto de notas sigue', () => {
  it('la presentacion del primer contacto sigue saliendo', () => {
    const s = conBorrador(BORRADOR_ACTIVO, {
      ctx: { mensajes_cliente: 1 },
      historial: { primer_del_dia: true },
      snapshot: { texto_completo: 'hola' },
    });
    expect(nota(s, 'PRIMER CONTACTO DEL DIA')).toBeDefined();
  });

  it('con ok=false o modo no activo la cadena legacy sigue intacta', () => {
    for (const borrador of [
      { ...BORRADOR_ACTIVO, ok: false },
      { ...BORRADOR_ACTIVO, modo: 'off' },
      { ...BORRADOR_ACTIVO, modo: 'sombra' },
    ]) {
      const s = conBorrador(borrador, turnoDeLaCadena());
      expect(
        nota(s, 'TARJETA Y CELULAR DETECTADOS'),
        JSON.stringify(borrador.modo)
      ).toBeDefined();
    }
  });
});

// WU13.3: the stale-quote check reads the draft total. When the customer said "voy a mandar 15"
// the draft reflects 15000, so a 15000 deposit is NOT "mando de mas" nor "distinto a lo cotizado".
describe('pedido borrador activo: el total del borrador manda en la comparacion de monto', () => {
  const CRUCE_DE_MAS = {
    resultado: 'verificado_de_mas',
    saldo: -7000,
    objetivo: 8000,
    depositado: 15000,
  };
  const CRUCE_VERIFICADO = {
    resultado: 'verificado',
    saldo: null,
    objetivo: 8000,
    depositado: 15000,
  };
  const COMPROBANTE = {
    texto_completo: 'voy a mandar 15',
    comprobante: { moneda: 'GYD', monto: 15000, estado: 'OK' },
  };
  const COTIZACION_VIEJA = { ultima_cotizacion: 'Te llegan *8,000 GYD*' };
  const CON_TOTAL_15 = {
    ...BORRADOR_ACTIVO,
    total: { total_gyd: 15000, suma_partes_gyd: 15000 },
  };

  it('un deposito que iguala el total del borrador no dispara "mando de mas"', () => {
    const s = conBorrador(CON_TOTAL_15, {
      mmg: CRUCE_DE_MAS,
      snapshot: COMPROBANTE,
      cotizacion: COTIZACION_VIEJA,
    });
    expect(
      nota(s, 'EL CLIENTE DEPOSITO MAS DE LO QUE DIJO QUE IBA A ENVIAR')
    ).toBeUndefined();
  });

  it('un deposito que iguala el total del borrador no dice "distinto al cotizado"', () => {
    const s = conBorrador(CON_TOTAL_15, {
      mmg: CRUCE_VERIFICADO,
      snapshot: COMPROBANTE,
      cotizacion: COTIZACION_VIEJA,
    });
    expect(nota(s, 'MONTO DISTINTO AL COTIZADO')).toBeUndefined();
  });

  it('sin cambio de total, un deposito mayor sigue alarmando', () => {
    const s = conBorrador(
      { ...BORRADOR_ACTIVO, total: { total_gyd: 8000, suma_partes_gyd: 8000 } },
      { mmg: CRUCE_DE_MAS, snapshot: COMPROBANTE, cotizacion: COTIZACION_VIEJA }
    );
    expect(
      nota(s, 'EL CLIENTE DEPOSITO MAS DE LO QUE DIJO QUE IBA A ENVIAR')
    ).toBeDefined();
  });
});
