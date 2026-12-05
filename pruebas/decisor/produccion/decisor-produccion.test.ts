// Tests for the LIVE production `Decisor` (`./decisor.jscode`).
//
// WU9.3 rebased the vendored production copy onto the live production node (md5 5df386e3, deployed
// 2026-12-03) plus the pedido-borrador block. The previous vendored copy (45374132) was the Oct-19
// lineage with `Armar snapshot` / `Parsear vision`, tool names `gestionar_beneficiario` /
// `registrar_beneficiario_zelle` / `registrar_reparto_multiple`, a `MODO CAPTURA` route to `agente`
// and the `entrega_efectivo_falta` branch; production no longer runs that node, so its baseline
// could not pass against the live one and was retired.
//
// The rebased content is byte-identical to the staging copy, so the production suite mirrors the
// verified staging behavioural spec (`../decisor-notas.test.ts`, `../decisor-revendedor.test.ts`,
// `../decisor-borrador.test.ts`) through the production harness. The vendor-hash guard stays here:
// a formatter run or a half-applied edit fails loudly instead of diverging from the deployed node.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';

import { afterEach, describe, expect, it, vi } from 'vitest';

import {
  correrDecisorProduccion as correrDecisor,
  DECISOR_PRODUCCION_MD5_ESPERADO as DECISOR_MD5_ESPERADO,
  nota,
  ORIGEN_PRODUCCION as ORIGEN,
  type Entradas,
  type Salida,
} from './correr';

// What the `Decisor` node is allowed to tell the model about a quote.
//
// The rule being enforced is the owner's (2026-10-18): "No adivines. Para cotizar hay que saber que
// quiere el cliente: si no lo sabes, preguntas." The node may decide which SIDE of the quote the
// amount sits on — that is readable from the phrasing — but it must NOT decide the destination
// currency when the client never said it, must not name a calculator that implies one, and must not
// dictate the sentence.
//
// Measured before writing these: with no rail known, the node emits
//   "CALCULO A HACER (ya resuelto por el sistema, no lo replantees): ... Usa calcular_envio con ese
//    numero. Al responder di: \"Por *X GYD* llegan *Y CUP* a Cuba.\""
// and the bot reproduces that sentence verbatim (gold cases reg-27065, reg-28021).
describe('la copia del nodo no puede derivar en silencio', () => {
  // On 2026-10-18 prettier reformatted this file (then named .js) and its md5 stopped matching the
  // deployed workflow, which is the only thing that makes a vendored copy worth having.
  it('mantiene la huella con la que se rebaso la copia de produccion', () => {
    const md5 = createHash('md5').update(readFileSync(ORIGEN)).digest('hex');
    expect(md5).toBe(DECISOR_MD5_ESPERADO);
  });
});

/** The note that tells the model which direction the quote goes. Renamed by the fix. */
function notaDeCalculo(
  salida: ReturnType<typeof correrDecisor>
): string | undefined {
  return nota(salida, 'LADO DEL MONTO') ?? nota(salida, 'CALCULO A HACER');
}

function turno(texto: string, extra: Entradas = {}) {
  return correrDecisor({
    ...extra,
    snapshot: { ...(extra.snapshot ?? {}), texto_completo: texto },
  });
}

describe('sin via conocida, el nodo no puede elegir la moneda de destino', () => {
  it('"cuanto llega si envio 30 mil" no ordena calcular_envio ni nombra CUP', () => {
    const n = notaDeCalculo(turno('cuanto llega si envio 30 mil?'));
    expect(n).toBeDefined();
    expect(n).not.toMatch(/calcular_envio/);
    expect(n).not.toMatch(/CUP/);
  });

  it('"cuanto llega si envio 30 mil" no dicta la frase de respuesta', () => {
    const n = notaDeCalculo(turno('cuanto llega si envio 30 mil?'));
    expect(n).not.toMatch(/Al responder di/i);
    expect(n).not.toMatch(/llegan \*/);
  });

  it('manda preguntar la via antes de cotizar', () => {
    const n = notaDeCalculo(turno('cuanto llega si envio 30 mil?'));
    expect(n).toMatch(/NO SE SABE|no se sabe/);
    expect(n).toMatch(/pregunta/i);
  });

  it('"para que lleguen 60 mil" tampoco asume CUP ni calcular_inverso', () => {
    const n = notaDeCalculo(
      turno('cuanto tengo que depositar para que lleguen 60 mil?')
    );
    expect(n).toBeDefined();
    expect(n).not.toMatch(/calcular_inverso/);
    expect(n).not.toMatch(/CUP/);
  });
});

describe('el LADO del monto sigue decidiendolo el codigo', () => {
  it('"cuanto llega" = el monto es lo que DEPOSITA', () => {
    const n = notaDeCalculo(turno('cuanto llega si envio 30 mil?'));
    expect(n).toMatch(/DEPOSITA/);
  });

  it('"para que lleguen" = el monto es el de DESTINO', () => {
    const n = notaDeCalculo(
      turno('cuanto tengo que depositar para que lleguen 60 mil?')
    );
    expect(n).toMatch(/DESTINO/);
  });
});

describe('con la via ya elegida, la nota si nombra su calculador', () => {
  it('Zelle: usa el calculador de dolares con su via, nunca calcular_envio', () => {
    const n = notaDeCalculo(
      turno('cuanto llega si envio 30 mil?', {
        ctx: { riel_operacion: 'zelle' },
      })
    );
    expect(n).toBeDefined();
    expect(n).toMatch(/calcular_usd_desde_gyd/);
    expect(n).toMatch(/zelle/i);
    expect(n).not.toMatch(/calcular_envio/);
  });

  it('tarjeta en CUP: ahi si corresponde calcular_envio y hablar de CUP', () => {
    const n = notaDeCalculo(
      turno('cuanto llega si envio 30 mil?', {
        ctx: { riel_operacion: 'cuban_card' },
      })
    );
    expect(n).toBeDefined();
    expect(n).toMatch(/calcular_envio/);
    expect(n).toMatch(/CUP/);
  });
});

describe('el contexto no puede llevar dos ordenes opuestas', () => {
  // Lines 930-934 of the node record this lesson from 2026-08-10: "Dos ordenes opuestas en el mismo
  // contexto: el modelo se quedo con la que prometia. El fallo era del contexto, no del modelo."
  it('si otra nota dice que no se sabe la via, la de calculo no nombra una moneda de destino', () => {
    const salida = turno('cuanto llega si envio 30 mil?');
    const sinVia = nota(salida, 'TODAVIA NO SE SABE POR QUE VIA RECIBE');
    if (!sinVia) return; // esa nota tiene sus propias guardas; si no salio, no hay contradiccion
    expect(notaDeCalculo(salida)).not.toMatch(/CUP|USD/);
  });
});

describe('la remesa no lleva reloj (decision del dueno, 2026-10-03)', () => {
  // "una remesa puede hacerse rapido o demorar un poco, entonces el 'en breve' promete algo que la
  // mayoria de veces no se cumple". La forma decidida no promete CUANDO, promete AVISO.
  // El nodo tenia 6 notas que ordenaban justo lo contrario: "dile que en breve le confirman".
  const ORDENA_TIEMPO =
    /(dile|digale|di) que[^.]{0,60}\b(en breve|enseguida|en unos minutos|hoy mismo)\b|\bconfirman? en breve\b/i;

  it('ninguna nota ORDENA prometer tiempo, en ningun turno', () => {
    const turnos: Array<[string, Entradas]> = [
      [
        'comprobante',
        { snapshot: { texto_completo: 'ahi va el comprobante' } },
      ],
      ['como va lo mio', { snapshot: { texto_completo: 'como va lo mio?' } }],
      [
        'cuanto llega',
        { snapshot: { texto_completo: 'cuanto llega si envio 30 mil?' } },
      ],
      ['gracias', { snapshot: { texto_completo: 'ok gracias' } }],
      [
        'recarga',
        { snapshot: { texto_completo: 'quiero una recarga de 500 CUP' } },
      ],
    ];
    for (const [etiqueta, e] of turnos) {
      for (const n of correrDecisor(e).notas) {
        expect(n, `${etiqueta}: ${n.slice(0, 90)}`).not.toMatch(ORDENA_TIEMPO);
      }
    }
  });

  it('las prohibiciones de prometer tiempo siguen en pie', () => {
    const codigo = readFileSync(ORIGEN, 'utf8');
    expect(codigo).toMatch(
      /PROHIBIDO decir "en breve le hacemos la transferencia"/
    );
  });
});

describe('el gate 83 no se toca: con la moneda pegada al monto la via SI se sabe', () => {
  it('"quiero enviar 15 mil CUP" sigue siendo monto de destino con calcular_inverso', () => {
    const n = nota(turno('quiero enviar 15 mil CUP'), 'MONTO DE DESTINO');
    expect(n).toBeDefined();
    expect(n).toMatch(/calcular_inverso/);
  });

  it('"quiero enviar 100 usd por zelle" sigue yendo a calcular_usd con via=zelle', () => {
    const n = nota(
      turno('quiero enviar 100 usd por zelle'),
      'MONTO DE DESTINO'
    );
    expect(n).toBeDefined();
    expect(n).toMatch(/calcular_usd\(100, via=zelle\)/);
  });
});

describe('un deposito de mas por un segundo servicio no se trata como error del cliente', () => {
  // 2026-10-20 (f8b7779c): the customer deposited 24,400 for 18,200 (Clasica) + 6,200 (recarga). The
  // node told the model "ves que mando mas de lo que habiais hablado", which is wrong when the extra
  // money is a second service. The tool `repartir_envio` (migration 255) splits one deposit.
  const cruceDeMas = {
    resultado: 'verificado_de_mas',
    objetivo: 18200,
    depositado: 24400,
    saldo: -6200,
  };
  function conComprobante(
    ctx: Entradas['ctx'],
    previos = '',
    texto = 'ahi va'
  ) {
    return correrDecisor({
      ctx: { riel_operacion: 'clasica', muestra_idioma: previos, ...ctx },
      snapshot: {
        texto_completo: texto,
        comprobante: {
          estado: 'LEGIBLE',
          monto: 24400,
          moneda: 'GYD',
          alertas: [],
        },
      },
      mmg: cruceDeMas,
    });
  }
  const PREFIJO = 'EL CLIENTE DEPOSITO MAS DE LO QUE DIJO';

  it('sin segundo servicio, la nota sigue siendo la de siempre', () => {
    const n = nota(conComprobante({}), PREFIJO);
    expect(n).toBeDefined();
    expect(n).toMatch(/mando mas de lo que habiais hablado/);
    expect(n).not.toMatch(/repartir_envio/);
  });

  it('si ya hablo de una recarga, manda confirmar el reparto y llamar registrar_envio', () => {
    const n = nota(
      conComprobante({}, 'quiero enviar 70 usd y ademas una recarga de 6200'),
      PREFIJO
    );
    expect(n).toBeDefined();
    expect(n).toMatch(/registrar_envio/);
    expect(n).toMatch(/recarga/i);
    expect(n).toMatch(/18,200/);
    expect(n).toMatch(/24,400/);
  });

  it('no le dice al cliente que mando de mas ni deja la orden de esperar a una persona', () => {
    const n = nota(
      conComprobante({}, 'tambien quiero una recarga etecsa'),
      PREFIJO
    ) as string;
    expect(n).not.toMatch(/mando mas de lo que habiais hablado/);
    expect(n).not.toMatch(/una persona le confirma/);
    expect(n).toMatch(/NO le digas que mando de mas/i);
  });

  it('lo detecta tambien en el mensaje de este turno y en combo, visa o saldo movil', () => {
    for (const [previos, texto, servicio] of [
      ['', 'y otros 6200 para una recarga', 'recarga'],
      ['', 'tambien un combo de comida', 'combo'],
      ['quiero extender mi visa tambien', '', 'visa'],
      ['', 'y 6200 de saldo movil', 'saldo'],
    ]) {
      const n = nota(conComprobante({}, previos, texto), PREFIJO);
      expect(n, servicio).toMatch(/registrar_envio/);
    }
  });

  it('usa el indicador de la base cuando la conversacion ya tiene una recarga abierta', () => {
    const n = nota(conComprobante({ recarga_en_curso: true }), PREFIJO);
    expect(n).toMatch(/registrar_envio/);
  });

  it('si el servicio de la propia operacion es la recarga, no cuenta como segundo servicio', () => {
    const n = nota(
      conComprobante(
        { riel_operacion: 'recarga', recarga_en_curso: true },
        'quiero una recarga'
      ),
      PREFIJO
    );
    expect(n).toBeDefined();
    expect(n).not.toMatch(/repartir_envio/);
  });
});

describe('un envio mixto (un deposito repartido entre servicios) se lo dice al modelo', () => {
  // S6: the grouped operations come from `Contexto conversacion` as `envio_mixto`
  // ({ total, partes: [{ servicio, monto_gyd, destino, moneda, status }] }, NULL when ungrouped).
  const envioMixto = {
    total: 24400,
    partes: [
      {
        servicio: 'clasica',
        monto_gyd: 18200,
        destino: 70,
        moneda: 'USD',
        status: 'ready_to_transfer',
      },
      {
        servicio: 'recarga',
        monto_gyd: 6200,
        destino: null,
        moneda: null,
        status: 'collecting_information',
      },
    ],
  };
  const PREFIJO_MIXTO = 'ENVIO MIXTO';

  it('agrupado: lista cada servicio con su parte, el total y que es UN solo deposito', () => {
    const n = nota(
      correrDecisor({
        ctx: { riel_operacion: 'clasica', envio_mixto: envioMixto },
        snapshot: { texto_completo: 'ya lo mande' },
      }),
      PREFIJO_MIXTO
    ) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/clasica[^,;]*18,200/);
    expect(n).toMatch(/70 USD/);
    expect(n).toMatch(/recarga[^,;]*6,200/);
    expect(n).toMatch(/24,400/);
    expect(n).toMatch(/UN SOLO deposito/i);
  });

  it('manda tratar cada servicio por separado y no cambiar el reparto por su cuenta', () => {
    const n = nota(
      correrDecisor({
        ctx: { envio_mixto: envioMixto },
        snapshot: { texto_completo: 'hola' },
      }),
      PREFIJO_MIXTO
    ) as string;
    expect(n).toMatch(/NO es una sola remesa/i);
    expect(n).toMatch(/NO le digas que mando de mas/i);
    expect(n).toMatch(/tarjeta/i);
    expect(n).toMatch(/numero de Cuba|celular/i);
    expect(n).not.toMatch(/repartir_envio/);
    expect(n).toMatch(/no lo cambies tu/i);
  });

  it('sin grupo no hay nota de envio mixto', () => {
    for (const envio_mixto of [undefined, null]) {
      const s = correrDecisor({
        ctx: { riel_operacion: 'clasica', envio_mixto },
        snapshot: { texto_completo: 'hola' },
      });
      expect(nota(s, PREFIJO_MIXTO)).toBeUndefined();
    }
  });

  it('agrupado con un deposito de mas: nunca dice que mando de mas', () => {
    const s = correrDecisor({
      ctx: { riel_operacion: 'clasica', envio_mixto: envioMixto },
      snapshot: {
        texto_completo: 'ahi va',
        comprobante: {
          estado: 'LEGIBLE',
          monto: 30000,
          moneda: 'GYD',
          alertas: [],
        },
      },
      mmg: {
        resultado: 'verificado_de_mas',
        objetivo: 24400,
        depositado: 30000,
        saldo: -5600,
      },
    });
    const n = nota(s, 'EL CLIENTE DEPOSITO MAS DE LO QUE DIJO') as string;
    expect(n).toBeDefined();
    expect(n).not.toMatch(/mando mas de lo que habiais hablado/);
    expect(n).toMatch(/NO le digas que mando de mas/i);
    expect(n).toMatch(/registrar_envio/);
  });
});

describe('ausencia temporal (away mode): aviso solo con el negocio abierto', () => {
  const AUSENCIA = {
    motivo: 'en una reunion',
    hasta: '2026-10-21T19:00:00Z',
    hasta_texto: 'a las 3:00 pm',
    por: 'dueno',
  };
  // The node reads the process clock in America/Guyana (UTC-4). Wednesday 2026-10-21.
  const ABIERTO = '2026-10-21T15:00:00Z'; // 11:00 Guyana
  const CERRADO = '2026-10-21T07:00:00Z'; // 03:00 Guyana, before opening

  function a(hora: string, ce: unknown, extra: Entradas = {}) {
    vi.useFakeTimers();
    vi.setSystemTime(new Date(hora));
    try {
      return correrDecisor({
        ...extra,
        ctx: { ...(extra.ctx ?? {}), cierre_especial: ce },
      });
    } finally {
      vi.useRealTimers();
    }
  }

  afterEach(() => {
    vi.useRealTimers();
  });

  it('abierto + ausencia: una nota con motivo, hasta_texto y sigue atendiendo', () => {
    const n = nota(
      a(
        ABIERTO,
        { ausencia: AUSENCIA },
        { historial: { primer_del_dia: true } }
      ),
      'AUSENCIA TEMPORAL'
    );
    expect(n).toBeDefined();
    expect(n).toContain('en una reunion');
    expect(n).toContain('a las 3:00 pm');
    expect(n).toContain('SIGUE ATENDIENDO NORMAL');
    expect(n).toMatch(/PROHIBIDO decir "en breve"/);
    // Owner 2026-10-22: the ones away are the managers, not the assistant that keeps answering.
    expect(n).toContain('los encargados no estan disponibles');
    expect(n).toContain('regresan a las 3:00 pm');
    expect(n).not.toContain('no estamos');
  });

  it('ausencia ya avisada hoy: no repite el motivo ni la hora, solo la frase de hoy no', () => {
    const s = a(
      ABIERTO,
      { ausencia: AUSENCIA },
      {
        historial: { primer_del_dia: false },
        ctx: { mensajes_cliente: 3 },
      }
    );
    expect(nota(s, 'AUSENCIA TEMPORAL')).toBeUndefined();
    const n = nota(s, 'AUSENCIA YA AVISADA') as string;
    expect(n).toBeDefined();
    expect(n).toContain('Hoy no se lo puedo prometer');
    expect(n).not.toContain('en una reunion');
    expect(n).not.toContain('3:00 pm');
  });

  it('abierto + por_cerrar + ausencia: salen las dos notas', () => {
    const s = a(
      ABIERTO,
      { ausencia: AUSENCIA },
      { ctx: { por_cerrar: true }, historial: { primer_del_dia: true } }
    );
    expect(nota(s, 'PROXIMO A CERRAR')).toBeDefined();
    expect(nota(s, 'AUSENCIA TEMPORAL')).toBeDefined();
  });

  it('fuera de horario + ausencia: no hay nota de ausencia', () => {
    const s = a(CERRADO, { ausencia: AUSENCIA });
    expect(nota(s, 'FUERA DE HORARIO')).toBeDefined();
    expect(nota(s, 'AUSENCIA TEMPORAL')).toBeUndefined();
  });

  it('dia cerrado + ausencia: no hay nota de ausencia', () => {
    const s = a(ABIERTO, { hoy_motivo: 'feriado', ausencia: AUSENCIA });
    expect(nota(s, 'FUERA DE HORARIO')).toBeDefined();
    expect(nota(s, 'AUSENCIA TEMPORAL')).toBeUndefined();
  });

  it.each([
    ['texto', 'ausente'],
    ['objeto vacio', {}],
    ['sin hasta_texto', { motivo: 'en una reunion' }],
    ['sin motivo', { hasta_texto: 'a las 3:00 pm' }],
  ])('ausencia mal formada (%s): sin nota y sin error', (_n, aus) => {
    const s = a(ABIERTO, { ausencia: aus });
    expect(nota(s, 'AUSENCIA TEMPORAL')).toBeUndefined();
  });

  it('ausencia null: las notas son identicas a las de sin ausencia', () => {
    const con = a(ABIERTO, { ausencia: null });
    const sin = a(ABIERTO, {});
    expect(con.notas).toEqual(sin.notas);
    expect(nota(con, 'AUSENCIA TEMPORAL')).toBeUndefined();
  });
});

describe('(estilo) turno de seguimiento: brevedad y dato concreto', () => {
  it('un turno de seguimiento lleva la nota de brevedad', () => {
    const s = correrDecisor({
      ctx: { mensajes_cliente: 2, cierra_cortesia: [1] },
    });
    const n = nota(s, 'TURNO DE SEGUIMIENTO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/1-2 frases/);
    expect(n).toMatch(/los datos de quien recibe/);
  });

  it('el primer mensaje no lleva la nota de seguimiento', () => {
    const s = correrDecisor({ ctx: { mensajes_cliente: 1 } });
    expect(nota(s, 'TURNO DE SEGUIMIENTO')).toBeUndefined();
  });
});

describe('S4: las notas de servicio salen SOLO del estado resuelto (servicio_resuelto)', () => {
  // The database resolver (265 v2) is the single state: operations, the agent's declared intent, deposit coverage.
  // Legacy fields (riel_operacion, recarga_en_curso, servicio_pendiente...) stay one release as aliases.
  const resuelto = (extra: Record<string, unknown> = {}) => ({
    version: 2,
    en_curso: null as string | null,
    servicio: null as string | null,
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: null,
    minimo_gyd: null,
    faltante_gyd: null,
    operaciones: [] as unknown[],
    adicionales: [] as unknown[],
    evidencia: { declarado: null, deposito: 0 },
    ...extra,
  });
  const op = (servicio: string, status: string, extra = {}) => ({
    id: 'op-1',
    servicio,
    rail: servicio,
    status,
    ...extra,
  });

  it('una recarga resuelta abre la nota OPERACION EN CURSO sin ningun campo legacy', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          en_curso: 'recarga',
          operaciones: [op('recarga', 'awaiting_deposit')],
        }),
      },
    });
    expect(nota(s, 'OPERACION EN CURSO: RECARGA')).toBeDefined();
  });

  it('el estado resuelto manda sobre los alias legacy que lo contradicen', () => {
    const s = correrDecisor({
      ctx: {
        recarga_en_curso: true,
        riel_operacion: 'recarga',
        servicio_pendiente: 'zelle',
        servicio_resuelto: resuelto({
          en_curso: 'clasica',
          operaciones: [op('clasica', 'awaiting_deposit')],
        }),
      },
    });
    expect(nota(s, 'OPERACION EN CURSO: RECARGA')).toBeUndefined();
    expect(nota(s, 'EL CLIENTE YA ELIGIO')).toBeUndefined();
    const via = nota(s, 'VIA ACTUAL DE LA OPERACION') as string;
    expect(via).toMatch(/Clasica/);
    expect(via).toMatch(/cambiar_servicio/);
    expect(via).toMatch(/registrar_envio con una parte por cada servicio/);
  });

  it('el estado real del envio sale de la operacion resuelta, no del historial', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          en_curso: 'cuban_card',
          operaciones: [op('cuban_card', 'deposit_verification')],
        }),
      },
    });
    const n = nota(s, 'ESTADO REAL DEL ENVIO EN CURSO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/EN VERIFICACION/);
  });

  it('un servicio declarado sin operacion se dice como declarado, no como servicio_pendiente', () => {
    const s = correrDecisor({
      ctx: {
        servicio_pendiente: 'efectivo',
        servicio_resuelto: resuelto({
          evidencia: { declarado: 'recarga', deposito: 0 },
        }),
      },
    });
    const n = nota(s, 'EL CLIENTE YA DECLARO') as string;
    expect(n).toMatch(/recarga/);
    expect(nota(s, 'EL CLIENTE YA ELIGIO')).toBeUndefined();
  });

  it('SERVICIO POR CONFIRMAR cuando el deposito no cubre el servicio declarado', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          en_curso: 'cuban_card',
          servicio: 'zelle',
          permitido: false,
          motivo: 'deposito_bajo_minimo',
          mensaje:
            'No alcanza para Zelle: el mínimo es 13,000 GYD y faltan 5,000 GYD.',
          minimo_gyd: 13000,
          faltante_gyd: 5000,
          operaciones: [op('cuban_card', 'awaiting_deposit')],
        }),
      },
    });
    const n = nota(s, 'SERVICIO POR CONFIRMAR') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/13,000/);
    expect(n).toMatch(/5,000/);
    expect(n).toMatch(/PROHIBIDO.*(confirmar|decir que ya cambio)/i);
  });

  it('sin decision pendiente no hay nota SERVICIO POR CONFIRMAR', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          en_curso: 'zelle',
          operaciones: [op('zelle', 'awaiting_deposit')],
        }),
      },
    });
    expect(nota(s, 'SERVICIO POR CONFIRMAR')).toBeUndefined();
  });

  it('sin servicio_resuelto los alias legacy siguen funcionando (una version)', () => {
    const s = correrDecisor({ ctx: { riel_operacion: 'zelle' } });
    expect(nota(s, 'VIA ACTUAL DE LA OPERACION')).toMatch(/Zelle/);
  });
});

describe('S4: un envio de varias partes cuyo deposito verificado no cuadra pregunta que parte cambia (Marlene 4afda26a)', () => {
  // Deposit 71,200 = Mexico 100 USD (26,000) + cash 29,000 + messenger 1,200 + card 5,000 + 10,000. The customer typed
  // 150 USD for Mexico (39,000), so the agreed total is 84,200 and the bank verified 13,000 less. The bot said
  // "se transfiere el equivalente"; it must reconcile the parts and ASK.
  const partes = [
    {
      servicio: 'mexico',
      monto_gyd: 39000,
      usd: 150,
      moneda: 'MXN',
      status: 'awaiting_deposit',
    },
    {
      servicio: 'efectivo_usd',
      monto_gyd: 29000,
      usd: 112,
      moneda: 'USD',
      status: 'awaiting_deposit',
    },
    {
      servicio: 'mensajeria',
      monto_gyd: 1200,
      moneda: 'GYD',
      status: 'awaiting_deposit',
    },
    {
      servicio: 'cuban_card',
      monto_gyd: 5000,
      moneda: 'CUP',
      status: 'awaiting_deposit',
    },
    {
      servicio: 'cuban_card',
      monto_gyd: 10000,
      moneda: 'CUP',
      status: 'awaiting_deposit',
    },
  ];
  const marlene = () =>
    correrDecisor({
      ctx: { riel_operacion: 'mexico', envio_mixto: { total: 84200, partes } },
      snapshot: {
        texto_completo: 'ahi va',
        comprobante: {
          estado: 'LEGIBLE',
          monto: 71200,
          moneda: 'GYD',
          alertas: [],
        },
      },
      mmg: {
        resultado: 'verificado_incompleto',
        objetivo: 84200,
        depositado: 71200,
        saldo: 13000,
      },
    });

  it('propone la parte que cuadra exacto y pide confirmacion', () => {
    const n = nota(marlene(), 'DEPOSITO DISTINTO DE LO ACORDADO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/71,200/);
    expect(n).toMatch(/84,200/);
    expect(n).toMatch(/mexico/i);
    expect(n).toMatch(/150 USD/);
    expect(n).toMatch(/100 USD/);
    expect(n).not.toMatch(/PREGUNTA|sin decidirlo|PROHIBIDO/); // P2: facts only, the bot decides with the customer
  });

  it('prohibe decir que se transfiere el equivalente y la nota de "quedas esperando el resto"', () => {
    const s = marlene();
    const n = nota(s, 'DEPOSITO DISTINTO DE LO ACORDADO') as string;
    expect(n).toMatch(/nada se ha transferido ni repartido/i);
    expect(
      nota(
        s,
        'RECIBIDO Y VERIFICADO CONTRA EL BANCO, PERO EL ENVIO TODAVIA NO ESTA COMPLETO'
      )
    ).toBeUndefined();
  });

  it('con una sola parte conserva la nota de siempre', () => {
    const s = correrDecisor({
      ctx: { riel_operacion: 'clasica' },
      snapshot: {
        texto_completo: 'ahi va',
        comprobante: {
          estado: 'LEGIBLE',
          monto: 10000,
          moneda: 'GYD',
          alertas: [],
        },
      },
      mmg: {
        resultado: 'verificado_incompleto',
        objetivo: 18200,
        depositado: 10000,
        saldo: 8200,
      },
    });
    expect(
      nota(
        s,
        'RECIBIDO Y VERIFICADO CONTRA EL BANCO, PERO EL ENVIO TODAVIA NO ESTA COMPLETO'
      )
    ).toBeDefined();
    expect(nota(s, 'DEPOSITO DISTINTO DE LO ACORDADO')).toBeUndefined();
  });
});

describe('S5b: el servicio declarado decide que herramienta de datos se nombra', () => {
  const declarado = (svc: string) => ({
    version: 2,
    en_curso: null,
    servicio: null,
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: null,
    operaciones: [],
    adicionales: [],
    evidencia: { declarado: svc, deposito: 0 },
  });

  it('recarga declarada con un numero suelto: ordena una parte de servicio recarga', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: declarado('recarga') },
      snapshot: { texto_completo: '55599180', celular: '55599180' },
    });
    const n = nota(s, 'TODAVIA NO HAY BENEFICIARIO REGISTRADO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/registrar_envio/);
    expect(n).toMatch(/servicio recarga/);
    expect(n).not.toMatch(/gestionar_beneficiario con el celular/);
  });

  it('mexico declarado: ordena una parte de servicio mexico y no pide tarjeta', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: declarado('mexico') },
      snapshot: { texto_completo: '55599180', celular: '55599180' },
    });
    const n = nota(s, 'TODAVIA NO HAY BENEFICIARIO REGISTRADO') as string;
    expect(n).toMatch(/registrar_envio/);
    expect(n).toMatch(/servicio mexico/);
    expect(n).not.toMatch(/gestionar_beneficiario/);
  });
});

describe('S5b: el deposito que no cuadra con un envio de varias partes se reconcilia tambien de mas y sin parte exacta', () => {
  const conComprobante = (
    partes: unknown[],
    mmg: Record<string, unknown>,
    monto: number
  ) =>
    correrDecisor({
      ctx: { riel_operacion: 'mexico', envio_mixto: { total: 1, partes } },
      snapshot: {
        texto_completo: 'ahi va',
        comprobante: { estado: 'LEGIBLE', monto, moneda: 'GYD', alertas: [] },
      },
      mmg,
    });
  const P = 'DEPOSITO DISTINTO DE LO ACORDADO';

  it('deposito de mas: si una parte absorbe la diferencia en USD enteros, la propone y pregunta', () => {
    const partes = [
      {
        servicio: 'mexico',
        monto_gyd: 26000,
        usd: 100,
        status: 'awaiting_deposit',
      },
      {
        servicio: 'efectivo_usd',
        monto_gyd: 29000,
        usd: 100,
        status: 'awaiting_deposit',
      },
    ];
    const s = conComprobante(
      partes,
      {
        resultado: 'verificado_de_mas',
        objetivo: 55000,
        depositado: 68000,
        saldo: -13000,
      },
      68000
    );
    const n = nota(s, P) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/150 USD/);
    expect(n).not.toMatch(/PREGUNTA|sin decidirlo|PROHIBIDO/); // P2: facts only, the bot decides with the customer
    expect(n).toMatch(/nada se ha transferido ni repartido/i);
  });

  it('deposito corto sin parte exacta: igual pregunta cual parte cambia, sin prometer ni esperar el resto', () => {
    const partes = [
      {
        servicio: 'mexico',
        monto_gyd: 39000,
        usd: 150,
        status: 'awaiting_deposit',
      },
      { servicio: 'cuban_card', monto_gyd: 5000, status: 'awaiting_deposit' },
    ];
    const s = conComprobante(
      partes,
      {
        resultado: 'verificado_incompleto',
        objetivo: 44000,
        depositado: 42200,
        saldo: 1800,
      },
      42200
    );
    const n = nota(s, P) as string;
    expect(n).toBeDefined();
    expect(n).not.toMatch(/PREGUNTA|sin decidirlo|PROHIBIDO/); // P2: facts only, the bot decides with the customer
    expect(n).toMatch(/nada se ha transferido ni repartido/i);
    expect(
      nota(
        s,
        'RECIBIDO Y VERIFICADO CONTRA EL BANCO, PERO EL ENVIO TODAVIA NO ESTA COMPLETO'
      )
    ).toBeUndefined();
  });
});

describe('277: la nota de reconciliacion sale del reparto planeado (servicio_resuelto.reparto_planeado)', () => {
  const partes = [
    { servicio: 'mexico', monto_gyd: 39000, usd: 150 },
    { servicio: 'efectivo_usd', monto_gyd: 29000, usd: 100 },
    { servicio: 'cuban_card', monto_gyd: 5000, usd: null },
  ];
  const plan = (
    deposito: number | null,
    extra: Record<string, unknown> = {}
  ) => ({
    version: 2,
    en_curso: 'mexico',
    servicio: 'mexico',
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: 'x',
    operaciones: [],
    adicionales: [],
    evidencia: { declarado: null, deposito: deposito ?? 0 },
    reparto_planeado: {
      partes,
      total_gyd: 73000,
      deposito_gyd: deposito,
      diferencia_gyd: deposito === null ? null : deposito - 73000,
      coincide: deposito === 73000,
      ...extra,
    },
  });
  const P = 'DEPOSITO DISTINTO DE LO ACORDADO';
  const turno = (d: number | null) =>
    correrDecisor({ ctx: { servicio_resuelto: plan(d) } });

  it('deposito corto ya registrado: propone la parte que cuadra y pregunta', () => {
    const n = nota(turno(60000), P) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/60,000/);
    expect(n).toMatch(/73,000/);
    expect(n).toMatch(/100 USD/);
    expect(n).toMatch(/150/);
    expect(n).not.toMatch(/PREGUNTA|sin decidirlo|PROHIBIDO/); // P2: facts only, the bot decides with the customer
    expect(n).toMatch(/nada se ha transferido ni repartido/i);
  });

  it('deposito de mas: tambien reconcilia', () => {
    const n = nota(turno(86000), P) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/de mas/);
    expect(n).toMatch(/200 USD/);
  });

  it('sin parte exacta igual pregunta cual parte cambia', () => {
    const n = nota(turno(71200), P) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/Ninguna parte sola cuadra/);
    expect(n).not.toMatch(/PREGUNTA|sin decidirlo|PROHIBIDO/); // P2: facts only, the bot decides with the customer
  });

  it('si coincide, o no hay deposito todavia, no hay nota', () => {
    expect(nota(turno(73000), P)).toBeUndefined();
    expect(nota(turno(null), P)).toBeUndefined();
  });

  it('con comprobante este turno usa las partes planeadas y la nota sale una sola vez', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: plan(60000) },
      snapshot: {
        texto_completo: 'ahi va',
        comprobante: {
          estado: 'LEGIBLE',
          monto: 60000,
          moneda: 'GYD',
          alertas: [],
        },
      },
      mmg: {
        resultado: 'verificado_incompleto',
        objetivo: 73000,
        depositado: 60000,
        saldo: 13000,
      },
    });
    expect(s.notas.filter((n) => n.startsWith(P)).length).toBe(1);
    expect(
      nota(
        s,
        'RECIBIDO Y VERIFICADO CONTRA EL BANCO, PERO EL ENVIO TODAVIA NO ESTA COMPLETO'
      )
    ).toBeUndefined();
    expect(nota(s, P)).toMatch(/100 USD/);
  });
});

describe('P2: la nota de reconciliacion solo da hechos (partes cubiertas, pendientes, importes)', () => {
  const partes = [
    { servicio: 'mexico', monto_gyd: 39000, usd: 150 },
    { servicio: 'efectivo_usd', monto_gyd: 29000, usd: 100 },
    { servicio: 'cuban_card', monto_gyd: 5000, usd: null },
  ];
  const s = (deposito: number) =>
    correrDecisor({
      ctx: {
        servicio_resuelto: {
          version: 2,
          en_curso: 'mexico',
          servicio: 'mexico',
          accion: 'ninguna',
          permitido: true,
          motivo: 'sin_cambio',
          mensaje: 'x',
          operaciones: [],
          adicionales: [],
          evidencia: { declarado: null, deposito },
          reparto_planeado: {
            partes,
            total_gyd: 73000,
            deposito_gyd: deposito,
            diferencia_gyd: deposito - 73000,
            coincide: false,
          },
        },
      },
    });

  it('un deposito corto dice que partes cubre en orden y cuales quedan pendientes', () => {
    const n = nota(s(68000), 'DEPOSITO DISTINTO DE LO ACORDADO') as string;
    expect(n).toMatch(/cubre.*mexico 39,000.*efectivo_usd 29,000/i);
    expect(n).toMatch(/pendiente.*cuban_card 5,000/i);
    expect(n).toMatch(/68,000/);
  });

  it('no dicta la accion: ni pregunta, ni ordena herramientas, ni prohibe', () => {
    const n = nota(s(68000), 'DEPOSITO DISTINTO DE LO ACORDADO') as string;
    expect(n).not.toMatch(/PREGUNTA|PROHIBIDO|llama |sin decidirlo/);
  });

  it('un deposito de mas dice cuanto sobra sobre el total acordado', () => {
    const n = nota(s(80000), 'DEPOSITO DISTINTO DE LO ACORDADO') as string;
    expect(n).toMatch(/sobran? 7,000/i);
  });
});

describe('291 follow-up: recipients are counted across ALL open operations of the send, per operation', () => {
  const op = (servicio: string, extra: Record<string, unknown> = {}) => ({
    id: 'op-' + servicio,
    servicio,
    tipo:
      servicio === 'mexico' || servicio === 'efectivo_usd'
        ? 'remesa'
        : servicio,
    rail: servicio,
    status: 'awaiting_deposit',
    deposito: 0,
    tiene_deposito: false,
    vacia: true,
    tarjeta: false,
    zelle: false,
    efectivo: false,
    celular: false,
    ...extra,
  });
  const mx = (nombre: string, monto: number) => ({
    t: 'mexico_cuenta',
    cuenta: null,
    nombre,
    tarjeta: null,
    celular: null,
    posicion: null,
    monto,
    moneda: 'USD',
  });
  const envio = (benef: unknown[]) =>
    correrDecisor({
      ctx: {
        beneficiarios_registrados: benef,
        servicio_resuelto: {
          version: 2,
          en_curso: 'mexico',
          servicio: 'mexico',
          accion: 'ninguna',
          permitido: true,
          motivo: 'sin_cambio',
          mensaje: null,
          operaciones: [
            op('mexico', { vacia: false }),
            op('efectivo_usd'),
            op('recarga', { celular: true }),
          ],
          adicionales: [],
          evidencia: { declarado: null, deposito: 55000 },
        },
      },
      snapshot: { texto_completo: 'ya deposite', celular: '55599180' },
    });

  it('two Mexico recipients of the same send: no "no beneficiary registered" note', () => {
    const s = envio([mx('Ana Perez', 50), mx('Luis Gomez', 50)]);
    expect(nota(s, 'TODAVIA NO HAY BENEFICIARIO REGISTRADO')).toBeUndefined();
  });

  it('gives the model the count and the names per operation', () => {
    const n = nota(
      envio([mx('Ana Perez', 50), mx('Luis Gomez', 50)]),
      'DESTINATARIOS REGISTRADOS POR OPERACION'
    ) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(
      /mexico: 2 destinatarios \(Ana Perez 50 USD, Luis Gomez 50 USD\)/
    );
    expect(n).toMatch(/efectivo_usd: ninguno/);
    expect(n).toMatch(/recarga: 1/);
  });

  it('a Mexico recipient without a name is not complete: the old note stays', () => {
    const s = envio([{ ...mx('', 50) }]);
    expect(nota(s, 'TODAVIA NO HAY BENEFICIARIO REGISTRADO')).toBeDefined();
  });
});

describe('293: PARTES ACORDADAS - cada parte con su monto acordado, lo que cubre el deposito y lo que falta (hechos, sin decidir)', () => {
  const op = (
    servicio: string,
    acordado: number | null,
    dinero = 0,
    extra: Record<string, unknown> = {}
  ) => ({
    id: `op-${servicio}`,
    servicio,
    tipo:
      servicio === 'mexico'
        ? 'mexico'
        : servicio === 'recarga'
          ? 'recarga'
          : 'remesa',
    status: 'collecting_information',
    deposito: dinero,
    dinero_gyd: dinero,
    tiene_deposito: dinero > 0,
    monto_acordado_gyd: acordado,
    vacia: dinero === 0,
    grupo: null,
    ...extra,
  });
  const R = (operaciones: unknown[], extra: Record<string, unknown> = {}) => ({
    version: 2,
    en_curso: null,
    servicio: null,
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: 'x',
    operaciones,
    adicionales: [],
    evidencia: { declarado: null, deposito: 0 },
    reparto_planeado: null,
    ...extra,
  });
  const P = 'PARTES ACORDADAS';
  const tres = (dineroMexico: number) => [
    op('mexico', 26000, dineroMexico),
    op('efectivo_usd', 29000),
    op('recarga', 6200),
  ];

  it('con un deposito de 55,000 cubre las dos primeras partes enteras y dice lo que falta de la recarga', () => {
    const n = nota(
      correrDecisor({ ctx: { servicio_resuelto: R(tres(55000)) } }),
      P
    ) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/mexico 26,000/);
    expect(n).toMatch(/efectivo_usd 29,000/);
    expect(n).toMatch(/recarga 6,200/);
    expect(n).toMatch(/61,200/);
    expect(n).toMatch(/55,000/);
    expect(n).toMatch(/cubre completas: mexico 26,000 \+ efectivo_usd 29,000/);
    expect(n).toMatch(/No cubierto: recarga 6,200/);
    expect(n).toMatch(/faltan 6,200 GYD/);
    expect(n).not.toMatch(/PREGUNTA|PROHIBIDO/); // facts only
  });

  it('nunca cubre una parte que excede el deposito: salta a la siguiente que cabe', () => {
    const ops = [
      op('mexico', 26000, 33000),
      op('efectivo_usd', 29000),
      op('recarga', 6200),
    ];
    const n = nota(
      correrDecisor({ ctx: { servicio_resuelto: R(ops) } }),
      P
    ) as string;
    expect(n).toMatch(/cubre completas: mexico 26,000 \+ recarga 6,200/);
    expect(n).toMatch(/No cubierto: efectivo_usd 29,000/);
    expect(n).toMatch(/faltan 28,200 GYD/);
  });

  it('sin deposito lista las partes y lo dice', () => {
    const n = nota(
      correrDecisor({ ctx: { servicio_resuelto: R(tres(0)) } }),
      P
    ) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/mexico 26,000 \+ efectivo_usd 29,000 \+ recarga 6,200/);
    expect(n).toMatch(/Todavia no hay deposito/);
  });

  it('una sola parte, o un reparto planeado, no generan la nota', () => {
    expect(
      nota(
        correrDecisor({ ctx: { servicio_resuelto: R([op('mexico', 26000)]) } }),
        P
      )
    ).toBeUndefined();
    const plan = {
      partes: [
        { servicio: 'mexico', monto_gyd: 26000, usd: 100 },
        { servicio: 'efectivo_usd', monto_gyd: 29000, usd: 100 },
      ],
      total_gyd: 55000,
      deposito_gyd: null,
      diferencia_gyd: null,
      coincide: false,
    };
    expect(
      nota(
        correrDecisor({
          ctx: { servicio_resuelto: R(tres(0), { reparto_planeado: plan }) },
        }),
        P
      )
    ).toBeUndefined();
  });
});

describe('invitacion al grupo de WhatsApp', () => {
  it('el Decisor ya no la agrega: la envia el webhook como CTA interactiva', () => {
    const out = turno('hola', { ctx: { mensajes_cliente: 1 } });
    expect(out.mensaje).not.toContain('CLIENTE NUEVO');
    expect(out.mensaje).not.toContain('chat.whatsapp.com');
  });

  it('un admin sigue en silencio', () => {
    const out = turno('hola', { ctx: { mensajes_cliente: 1, es_admin: true } });
    expect(out.ruta).toBe('silencio');
  });
});

describe('minimos de deposito por servicio', () => {
  it('Clasica y Tropical llevan su propio minimo; Zelle conserva el suyo', () => {
    const out = turno('cual es el minimo para clasica?', {
      ctx: {
        minimos: {
          minimo_gyd_cup: '5000',
          minimo_usd_clasica: '20',
          minimo_usd_tropical: '20',
          minimo_usd_zelle: '50',
          minimo_usd_efectivo: '100',
        },
      },
    });
    expect(out.mensaje).toContain('tarjeta Clasica 20 USD');
    expect(out.mensaje).toContain('tarjeta Tropical 20 USD');
    expect(out.mensaje).toContain('Zelle 50 USD');
    expect(out.mensaje).toContain('efectivo en USD 100 USD');
  });
});

describe('verificar un deposito por TransID escrito (admin)', () => {
  it('un numero suelto de 14 digitos es un TransID', () => {
    const out = turno('10404033303182', { ctx: { es_admin: true } });
    expect(out.ruta).toBe('comando');
    expect((out as unknown as { comando?: string }).comando).toBe(
      'verificar_transid'
    );
    expect((out as unknown as { objetivo?: string }).objetivo).toBe(
      '10404033303182'
    );
  });

  it('"verifica 10404033303182" tambien', () => {
    const out = turno('verifica 10404033303182', { ctx: { es_admin: true } });
    expect((out as unknown as { comando?: string }).comando).toBe(
      'verificar_transid'
    );
  });

  it('a un cliente no le convierte el numero en comando', () => {
    const out = turno('10404033303182', { ctx: { es_admin: false } });
    expect((out as unknown as { comando?: string }).comando).not.toBe(
      'verificar_transid'
    );
  });
});

// Owner 2026-10-25 (Osmany's list): name the service, never ask for a card on a
// recarga, and promise no time — "una vez hecho su servicio, se le notifica por aca".
describe('nombre del servicio, recarga sin tarjeta y promesa neutra', () => {
  const ABIERTO = '2026-10-21T15:00:00Z'; // 11:00 Guyana
  const CERRADO = '2026-10-21T07:00:00Z'; // 03:00 Guyana

  function a(hora: string, extra: Entradas = {}) {
    vi.useFakeTimers();
    vi.setSystemTime(new Date(hora));
    try {
      return correrDecisor(extra);
    } finally {
      vi.useRealTimers();
    }
  }

  afterEach(() => {
    vi.useRealTimers();
  });

  it('con Zelle resuelto, ordena nombrar el servicio y no decir solo "USD"', () => {
    const s = a(ABIERTO, { ctx: { riel_operacion: 'zelle' } });
    const n = nota(s, 'NOMBRA EL SERVICIO');
    expect(n).toBeDefined();
    expect(n).toContain('Zelle');
    expect(n).toMatch(/PROHIBIDO decir solo "USD"/);
  });

  it('una recarga no pide tarjeta: solo el numero cubano', () => {
    const s = a(ABIERTO, {
      snapshot: { texto_completo: 'recargame 500 a este numero' },
    });
    const n = nota(s, 'EL CLIENTE PIDE UNA RECARGA');
    expect(n).toBeDefined();
    expect(n).toMatch(/PROHIBIDO pedir tarjeta/);
    expect(n).toContain('NUMERO');
  });

  it('fuera de horario ya no promete "en cuanto abramos"', () => {
    const n = nota(a(CERRADO), 'FUERA DE HORARIO');
    expect(n).toBeDefined();
    expect(n).toContain('una vez hecho su servicio, se le notifica por aca');
    expect(n).not.toMatch(/Di que se hace en cuanto abramos/);
  });

  it('proximo a cerrar ya no promete el dia siguiente a primera hora', () => {
    const n = nota(
      a(ABIERTO, { ctx: { por_cerrar: true } }),
      'PROXIMO A CERRAR'
    );
    expect(n).toBeDefined();
    expect(n).toContain('una vez hecho su servicio, se le notifica por aca');
    expect(n).not.toMatch(/queda para el dia siguiente/);
  });
});

describe('325: reparto pendiente (un deposito verificado que cubre dos servicios)', () => {
  // The database resolver computes the parts; the Decisor only has to force the tool with those exact numbers.
  // Before this, the only repartir_envio order lived in the verificado_de_mas branch, which needs a receipt in
  // the same turn; the objective is set after the receipt turn, so the remainder was never compared.
  const rp = {
    deposito_gyd: 31000,
    objetivo_gyd: 26000,
    resto_gyd: 5000,
    partes: [
      { servicio: 'zelle', monto_gyd: 26000, operation_id: 'op-1' },
      { servicio: 'cuban_card', monto_gyd: 5000, operation_id: 'op-2' },
    ],
  };
  const resuelto = (extra: Record<string, unknown> = {}) => ({
    version: 2,
    en_curso: 'zelle',
    servicio: 'zelle',
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: null,
    minimo_gyd: null,
    faltante_gyd: null,
    operaciones: [
      {
        id: 'op-1',
        servicio: 'zelle',
        rail: 'zelle',
        status: 'ready_to_transfer',
        tiene_deposito: true,
        dinero_gyd: 31000,
        zelle: true,
      },
      {
        id: 'op-2',
        servicio: 'cuban_card',
        rail: 'cuban_card',
        status: 'collecting_information',
        tiene_deposito: false,
        dinero_gyd: 0,
        tarjeta: true,
      },
    ],
    adicionales: [],
    evidencia: { declarado: null, deposito: 31000 },
    reparto_pendiente: rp,
    ...extra,
  });

  it('emite la nota con las partes exactas y la tool obligatoria', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: resuelto() },
      snapshot: { texto_completo: '51085507' },
    });
    const n = nota(s, 'REPARTO PENDIENTE') as string;
    expect(n).toBeDefined();
    expect(n).toContain('31,000 GYD');
    expect(n).toContain('zelle 26,000 GYD');
    expect(n).toContain('cup 5,000 GYD');
    expect(n).toMatch(/NO las cambies/);
    const t = nota(s, 'TOOL OBLIGATORIA EN ESTE TURNO: ') as string;
    expect(t).toContain(
      'registrar_envio con las partes [zelle 26000, cup 5000]'
    );
  });

  it('sin reparto_pendiente no hay nota ni tool', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: resuelto({ reparto_pendiente: null }) },
      snapshot: { texto_completo: 'hola' },
    });
    expect(nota(s, 'REPARTO PENDIENTE')).toBeUndefined();
    expect(
      nota(s, 'TOOL OBLIGATORIA EN ESTE TURNO: repartir_envio')
    ).toBeUndefined();
  });

  it('un reparto_pendiente con una sola parte no dispara nada', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          reparto_pendiente: { ...rp, partes: [rp.partes[0]] },
        }),
      },
      snapshot: { texto_completo: 'hola' },
    });
    expect(nota(s, 'REPARTO PENDIENTE')).toBeUndefined();
  });
});

describe('326: operaciones abiertas sin su parte del deposito', () => {
  const resuelto = (extra: Record<string, unknown> = {}) => ({
    version: 2,
    en_curso: 'zelle',
    servicio: 'zelle',
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: null,
    minimo_gyd: null,
    faltante_gyd: null,
    operaciones: [
      {
        id: 'op-1',
        servicio: 'zelle',
        rail: 'zelle',
        status: 'ready_to_transfer',
        tiene_deposito: true,
        dinero_gyd: 31000,
        zelle: true,
      },
      {
        id: 'op-2',
        servicio: 'cuban_card',
        rail: 'cuban_card',
        status: 'collecting_information',
        tiene_deposito: false,
        dinero_gyd: 0,
        tarjeta: true,
      },
    ],
    adicionales: [],
    evidencia: { declarado: null, deposito: 31000 },
    reparto_pendiente: null,
    sin_dinero: [
      {
        servicio: 'cuban_card',
        operation_id: 'op-2',
        tiene_destinatario: true,
      },
    ],
    ...extra,
  });

  it('con una operacion sin dinero, prohibe decir completo y la nombra', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: resuelto() },
      snapshot: { texto_completo: 'Perfecto' },
    });
    const n = nota(s, 'OPERACIONES ABIERTAS SIN SU PARTE') as string;
    expect(n).toBeDefined();
    expect(n).toContain('cup');
    expect(n).toMatch(/PROHIBIDO decir "quedo completo"/);
  });

  it('si 325 ya trae el reparto exacto, la guarda general no se suma', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          reparto_pendiente: {
            deposito_gyd: 31000,
            resto_gyd: 5000,
            partes: [
              { servicio: 'zelle', monto_gyd: 26000, operation_id: 'op-1' },
              { servicio: 'cuban_card', monto_gyd: 5000, operation_id: 'op-2' },
            ],
          },
        }),
      },
      snapshot: { texto_completo: 'Perfecto' },
    });
    expect(nota(s, 'REPARTO PENDIENTE')).toBeDefined();
    expect(nota(s, 'OPERACIONES ABIERTAS SIN SU PARTE')).toBeUndefined();
  });

  it('sin operaciones pendientes no hay nota', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: resuelto({ sin_dinero: null }) },
      snapshot: { texto_completo: 'Perfecto' },
    });
    expect(nota(s, 'OPERACIONES ABIERTAS SIN SU PARTE')).toBeUndefined();
  });
});

describe('327: PARTES ACORDADAS usa el deposito del grupo, no la parte del titular', () => {
  const resuelto = (extra: Record<string, unknown> = {}) => ({
    version: 2,
    en_curso: 'zelle',
    servicio: 'zelle',
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: null,
    minimo_gyd: null,
    faltante_gyd: null,
    operaciones: [
      {
        id: 'op-1',
        servicio: 'zelle',
        status: 'ready_to_transfer',
        tiene_deposito: true,
        dinero_gyd: 275000,
        monto_acordado_gyd: 275000,
        grupo: 'g1',
      },
      {
        id: 'op-2',
        servicio: 'cuban_card',
        status: 'collecting_information',
        tiene_deposito: false,
        dinero_gyd: 0,
        monto_acordado_gyd: 10000,
        grupo: 'g1',
      },
    ],
    adicionales: [],
    evidencia: { declarado: null, deposito: 285000 },
    reparto_pendiente: null,
    sin_dinero: null,
    deposito_grupo_gyd: 285000,
    ...extra,
  });

  it('con el deposito del grupo (285,000) cubre las dos partes y no dice que faltan 10,000', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: resuelto() },
      snapshot: { texto_completo: 'Ok' },
    });
    const n = nota(s, 'PARTES ACORDADAS DEL ENVIO') as string;
    expect(n).toBeDefined();
    expect(n).toContain('Deposito registrado: 285,000 GYD');
    expect(n).toMatch(/Cubre todo lo acordado/);
    expect(n).not.toMatch(/faltan 10,000/);
  });

  it('sin deposito_grupo_gyd mantiene el calculo anterior', () => {
    const s = correrDecisor({
      ctx: { servicio_resuelto: resuelto({ deposito_grupo_gyd: null }) },
      snapshot: { texto_completo: 'Ok' },
    });
    const n = nota(s, 'PARTES ACORDADAS DEL ENVIO') as string;
    expect(n).toContain('Deposito registrado: 275,000 GYD');
    expect(n).toMatch(/faltan 10,000/);
  });
});

describe('(333) el expediente en conflicto manda en el contexto', () => {
  const ctx = (expediente: unknown) => ({
    servicio_resuelto: {
      version: 2,
      en_curso: 'cuban_card',
      servicio: null,
      accion: 'ninguna',
      permitido: true,
      motivo: 'sin_cambio',
      mensaje: null,
      minimo_gyd: null,
      faltante_gyd: null,
      operaciones: [
        {
          id: 'op-1',
          servicio: 'cuban_card',
          rail: 'cuban_card',
          status: 'ready_to_transfer',
        },
      ],
      adicionales: [],
      evidencia: { declarado: null, deposito: 26000 },
      expediente,
    },
  });

  it('obliga a preguntar la via y prohibe prometer la transferencia', () => {
    const s = correrDecisor({
      ctx: ctx({
        estado: 'incident',
        nota: 'conflicto: la tarjeta con prefijo 9760 es clasica pero la operación es cuban_card',
        depositado: 26000,
        asignado: 0,
        disponible: 26000,
      }),
    });
    const n = nota(s, 'EXPEDIENTE EN CONFLICTO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/BLOQUEADA/);
    expect(n).toMatch(/9760/);
    expect(n).toMatch(/confirm/i);
    expect(n).toMatch(/PROHIBIDO/);
  });

  it('sin conflicto no aparece la nota', () => {
    const s = correrDecisor({ ctx: ctx({ estado: 'allocating', nota: null }) });
    expect(nota(s, 'EXPEDIENTE EN CONFLICTO')).toBeUndefined();
  });
});

describe('varias cuentas Zelle: no forzar una pareja nombre-cuenta', () => {
  const base = {
    texto_completo: 'YLT WHOLESALE FOODS LLC 954-425-3182',
    datos_zelle: true,
    zelle_correos: [] as string[],
    zelle_celulares: ['9544253182', '8132940493'],
    zelle_nombre: 'YLT WHOLESALE FOODS LLC',
    zelle_nombre_cuenta: '8132940493',
  };

  it('no empuja registrar_beneficiario_zelle y pide confirmar cada cuenta', () => {
    const s = correrDecisor({ snapshot: { ...base, zelle_varios: true } });
    const n = nota(s, 'VARIAS CUENTAS ZELLE DETECTADAS') as string;
    expect(n).toBeDefined();
    expect(n).toContain('9544253182');
    expect(n).toContain('8132940493');
    expect(n).toMatch(/NO registres ninguna/);
    expect(nota(s, 'TOOL OBLIGATORIA') ?? '').not.toContain(
      'registrar_beneficiario_zelle'
    );
  });

  it('con una sola cuenta sigue ordenando la tool', () => {
    const s = correrDecisor({
      snapshot: {
        ...base,
        zelle_celulares: ['9544253182'],
        zelle_nombre_cuenta: '9544253182',
      },
    });
    const tools = nota(s, 'TOOL OBLIGATORIA') as string;
    expect(tools).toContain('registrar_envio');
    expect(tools).toContain('servicio zelle');
    expect(tools).toContain('9544253182');
  });

  it('usa la cuenta atada al nombre, no el primer numero de la lista', () => {
    const s = correrDecisor({
      snapshot: {
        ...base,
        zelle_celulares: ['8132940493'],
        zelle_nombre_cuenta: '9544253182',
      },
    });
    const tools = nota(s, 'TOOL OBLIGATORIA') as string;
    expect(tools).toContain('9544253182');
    expect(tools).not.toContain('8132940493');
  });

  it('sin monto del cliente no empuja una cifra inventada', () => {
    // Production 2026-12-02: the customer sent only the Zelle account; the model
    // filled monto_gyd 13000 from the history and turned one recipient into a
    // phantom 50+50 split. The note must forbid inventing and point at the client.
    const s = correrDecisor({
      snapshot: {
        ...base,
        zelle_celulares: ['9544253182'],
        zelle_nombre_cuenta: '9544253182',
      },
    });
    const tools = nota(s, 'TOOL OBLIGATORIA') as string;
    expect(tools).toContain('NO inventes ninguna cifra');
    expect(tools).toContain('pide el monto al cliente');
    expect(tools).not.toMatch(/monto_gyd.*13000/);
    const n = nota(s, 'DATOS DE ZELLE DETECTADOS') as string;
    expect(n).toContain('NO pongas monto_gyd');
    expect(n).toMatch(/NUNCA el de un envio anterior/);
  });
});

describe('Zelle + tarjeta: la mezcla la registra el bot (2026-11-30)', () => {
  const base = {
    texto_completo: '50 para Zelle y 60 para clasica',
    datos_zelle: true,
    zelle_nombre: 'José Pérez',
    zelle_correo: 'jose@gmail.com',
    zelle_nombre_cuenta: 'jose@gmail.com',
  };

  it('ordena registrar por partes y el plan con repartir_envio', () => {
    // Production shape 2026-11-30: Zelle data plus a Cuban mobile; the 19-digit
    // number the customer sent was not parsed as a card, so only celularCtx is set.
    const s = correrDecisor({
      snapshot: { ...base, celular: '53821203' },
    });
    const n = nota(s, 'MEZCLA DE VIAS') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/registrar_envio/);
    expect(n).toMatch(/No uses modificar_operacion para esto/);
    expect(n).toMatch(/NUNCA nombre/);
    expect(n).toMatch(/si el cliente no lo da se registra igual/);
    expect(n).toMatch(/PROHIBIDO llamar derivar_humano/);
    expect(n).toMatch(/Zelle/);
  });

  it('con tarjeta y celular juntos tambien ordena registrar por partes', () => {
    // Production shape 2026-11-30 (conversation 2540b84e): a 16-digit card plus the
    // phone took the beneficiary branch, and the note used to be skipped there.
    const s = correrDecisor({
      snapshot: { ...base, tarjeta: '4111111111111111', celular: '53821203' },
    });
    const n = nota(s, 'MEZCLA DE VIAS') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/registrar_envio/);
  });

  it('con varias tarjetas y Zelle manda la mezcla, no varios beneficiarios', () => {
    const s = correrDecisor({
      snapshot: {
        ...base,
        multi_beneficiario: true,
        tarjetas: ['9227959875460417', '9760123443211234'],
        celulares: ['53821203'],
        tarjeta: '9760123443211234',
        celular: '53821203',
      },
    });
    expect(nota(s, 'ENVIO A VARIOS BENEFICIARIOS')).toBeUndefined();
    const n = nota(s, 'MEZCLA DE VIAS') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/registrar_envio/);
  });

  it('sin datos cubanos no hay nota de mezcla', () => {
    const s = correrDecisor({ snapshot: { ...base } });
    expect(nota(s, 'MEZCLA DE VIAS')).toBeUndefined();
  });
});

describe('cotizacion, seguimiento y Zelle parcial', () => {
  it('"5 mil pesos" se cotiza como GYD para CUP, sin preguntar CUP vs GYD', () => {
    const s = correrDecisor({
      snapshot: { texto_completo: 'cuanto le llega si envio 5 mil pesos?' },
    });
    const n = notaDeCalculo(s) as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/tarjeta en pesos cubanos|calcular_envio/);
    expect(n).not.toMatch(/VIA NO SE SABE/);
    expect(n).toMatch(/NO preguntes CUP vs GYD/);
  });

  it('una cotizacion nueva no dispara TURNO DE SEGUIMIENTO; un seguimiento si', () => {
    const quote = correrDecisor({
      ctx: { mensajes_cliente: 3 },
      snapshot: { texto_completo: 'cuanto le llega si envio 5 mil pesos?' },
    });
    expect(nota(quote, 'TURNO DE SEGUIMIENTO')).toBeUndefined();

    const follow = correrDecisor({
      ctx: { mensajes_cliente: 3, cierra_cortesia: [1] },
      snapshot: { texto_completo: '¿me entendió?' },
    });
    expect(nota(follow, 'TURNO DE SEGUIMIENTO')).toBeDefined();
  });

  it('lista para transferir no promete "enseguida"; dice que la hace el operador', () => {
    const s = correrDecisor({
      ctx: {
        mensajes_cliente: 2,
        monto_recibe_valor: 100,
        monto_recibe_moneda: 'USD',
        tiene_beneficiario: true,
        beneficiarios_registrados: [
          {
            t: 'zelle',
            nombre: 'YLT WHOLESALE FOODS LLC',
            cuenta: '9544253182',
            monto: 100,
            moneda: 'USD',
          },
        ],
        servicio_resuelto: {
          en_curso: 'zelle',
          operaciones: [
            { id: 'op-1', servicio: 'zelle', status: 'ready_to_transfer' },
          ],
        },
      },
      snapshot: {
        texto_completo: 'hola',
        datos_zelle: true,
        zelle_celulares: ['9544253182'],
        zelle_nombre: 'YLT WHOLESALE FOODS LLC',
        zelle_nombre_cuenta: '9544253182',
      },
    });
    const n = nota(s, 'ESTADO REAL DEL ENVIO EN CURSO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/operador/);
    expect(n).not.toMatch(/la transferencia sale enseguida/);
  });

  it('con 50 de 100 USD asignados avisa que faltan 50 y no da por completo', () => {
    const s = correrDecisor({
      ctx: {
        mensajes_cliente: 2,
        monto_recibe_valor: 100,
        monto_recibe_moneda: 'USD',
        tiene_beneficiario: true,
        beneficiarios_registrados: [
          {
            t: 'zelle',
            nombre: 'YLT WHOLESALE FOODS LLC',
            cuenta: '9544253182',
            monto: 50,
            moneda: 'USD',
          },
        ],
      },
      snapshot: {
        texto_completo: 'A esta cuenta 50 dólares',
        datos_zelle: true,
        zelle_celulares: ['9544253182'],
        zelle_nombre: 'YLT WHOLESALE FOODS LLC',
        zelle_nombre_cuenta: '9544253182',
      },
    });
    const n = nota(s, 'FALTAN') as string;
    expect(n).toBeDefined();
    expect(n).toContain('50 USD');
    expect(n).toMatch(/NO digas que esta completo/);
  });
});

describe('deposito que cubre un reparto planificado y confirmacion repetida', () => {
  it('un deposito que coincide con las partes no es "mando mas" ni incidencia', () => {
    const s = correrDecisor({
      snapshot: {
        texto_completo: 'Listo ahí le deposite',
        comprobante: {
          estado: 'LEGIBLE',
          monto: 26000,
          moneda: 'GYD',
          referencia: '20404215436140',
          alertas: [],
        },
      },
      mmg: {
        resultado: 'verificado_de_mas',
        objetivo: 13000,
        depositado: 26000,
        saldo: 13000,
      },
      ctx: {
        servicio_resuelto: {
          en_curso: 'cuban_card',
          operaciones: [
            {
              id: 'op1',
              servicio: 'cuban_card',
              status: 'ready_to_transfer',
              tiene_deposito: true,
              dinero_gyd: 13000,
            },
            {
              id: 'op2',
              servicio: 'zelle',
              status: 'ready_to_transfer',
              tiene_deposito: true,
              dinero_gyd: 13000,
            },
          ],
          reparto_pendiente: {
            deposito_gyd: 26000,
            partes: [
              { servicio: 'cuban_card', monto_gyd: 13000 },
              { servicio: 'zelle', monto_gyd: 13000 },
            ],
          },
        },
      },
    });
    const n = nota(s, 'EL CLIENTE DEPOSITO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/NO es un deposito de mas/);
    expect(n).not.toMatch(/El envio esta en Incidencia/);
    expect(n).toMatch(/NO le digas que mando mas/);
    expect(n).toMatch(/registrar_envio/);
  });

  it('si el beneficiario ya se confirmo antes, no repite tarjeta ni celular', () => {
    const s = correrDecisor({
      snapshot: { texto_completo: 'Listo ahí le deposite' },
      beneficiario: {
        tarjeta_final: '9224069992922522',
        celular_final: '53821202',
      },
      ctx: {
        beneficiarios_registrados: [
          { t: 'cuban_card', tarjeta: '9224069992922522', celular: '53821202' },
        ],
      },
    });
    const n = nota(s, 'Beneficiario YA REGISTRADO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/NO repitas tarjeta ni celular/);
    expect(n).not.toMatch(/OBLIGATORIO/);
  });
});

describe('partes declaradas sin monto (409)', () => {
  const resuelto = (extra: Record<string, unknown> = {}) => ({
    version: 2,
    en_curso: null as string | null,
    servicio: null as string | null,
    accion: 'ninguna',
    permitido: true,
    motivo: 'sin_cambio',
    mensaje: null,
    minimo_gyd: null,
    faltante_gyd: null,
    operaciones: [] as unknown[],
    adicionales: [] as unknown[],
    partes: [] as unknown[],
    evidencia: { declarado: null, deposito: 0 },
    ...extra,
  });
  const op = (servicio: string, extra = {}) => ({
    id: 'op-' + servicio,
    servicio,
    rail: servicio,
    status: 'collecting_information',
    ...extra,
  });

  it('una parte sin monto ordena registrarlo antes de pedir la captura', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          servicio: 'recarga',
          partes: [{ servicio: 'clasica' }],
          operaciones: [
            op('recarga', { monto_acordado_gyd: 6200 }),
            op('clasica', { monto_acordado_gyd: null, tarjeta: true }),
          ],
        }),
      },
    });
    const n = nota(s, 'REGISTRA EL ENVIO COMPLETO') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/clasica/);
    expect(n).toMatch(/registrar_envio/);
  });

  it('con todas las partes con monto no hay nota', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          servicio: 'recarga',
          partes: [{ servicio: 'clasica' }],
          operaciones: [
            op('recarga', { monto_acordado_gyd: 6200 }),
            op('clasica', { monto_acordado_gyd: 22400, tarjeta: true }),
          ],
        }),
      },
    });
    expect(nota(s, 'REGISTRA EL ENVIO COMPLETO')).toBeUndefined();
  });

  it('el reparto usa los montos de cada operacion, no el objetivo de la conversacion (410)', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          servicio: 'recarga',
          reparto_pendiente: {
            deposito_gyd: 28600,
            objetivo_gyd: 22400,
            resto_gyd: 6200,
            partes: [
              { servicio: 'recarga', monto_gyd: 22400 },
              { servicio: 'clasica', monto_gyd: 6200 },
            ],
          },
          operaciones: [
            op('recarga', {
              status: 'deposit_verification',
              dinero_gyd: 28600,
              monto_acordado_gyd: 6200,
              tiene_deposito: true,
            }),
            op('clasica', { monto_acordado_gyd: 22400, tarjeta: true }),
          ],
        }),
      },
    });
    const n = nota(s, 'REPARTO PENDIENTE') as string;
    expect(n).toBeDefined();
    expect(n).toMatch(/recarga 6,200/);
    expect(n).toMatch(/clasica 22,400/);
  });

  it('una parte sin datos no pide monto (un servicio que se abandona)', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          servicio: 'clasica',
          partes: [{ servicio: 'zelle' }],
          operaciones: [
            op('clasica', { monto_acordado_gyd: 22400 }),
            op('zelle', { monto_acordado_gyd: null }),
          ],
        }),
      },
    });
    expect(nota(s, 'REGISTRA EL ENVIO COMPLETO')).toBeUndefined();
  });

  it('sin partes declaradas no hay nota', () => {
    const s = correrDecisor({
      ctx: {
        servicio_resuelto: resuelto({
          servicio: 'recarga',
          operaciones: [op('recarga', { monto_acordado_gyd: 6200 })],
        }),
      },
    });
    expect(nota(s, 'REGISTRA EL ENVIO COMPLETO')).toBeUndefined();
  });
});

describe('2026-11-30: tarjeta y celular sin registrar no ordena ninguna herramienta muerta', () => {
  it('ordena una parte de registrar_envio con la tarjeta y el celular (ejecucion 902392)', () => {
    const s = correrDecisor({
      ctx: { beneficiarios_registrados: [] },
      snapshot: {
        texto_completo: '9224 1299 7070 6212 53587989',
        tarjeta: '9224129970706212',
        celular: '53587989',
      },
    });
    const tools = nota(s, 'TOOL OBLIGATORIA') as string;
    expect(tools).toBeDefined();
    expect(tools).toContain('registrar_envio');
    expect(tools).toContain('9224129970706212');
    expect(tools).toContain('53587989');
    expect(tools).not.toMatch(
      /gestionar_beneficiario|registrar_reparto_multiple|registrar_beneficiario_zelle/
    );
  });
});

describe('saldo movil: el bot registra el numero (2026-12-02)', () => {
  const base = {
    ctx: {
      servicio_resuelto: { en_curso: 'saldo' },
      beneficiarios_registrados: [],
    },
    snapshot: { celular: '51731343', texto_completo: '51731343' },
  };

  it('ordena registrar_envio con una parte saldo y el numero', () => {
    const s = correrDecisor(base);
    const n = nota(s, 'OPERACION EN CURSO: SALDO MOVIL') as string;
    expect(n).toBeDefined();
    expect(n).toContain('registrar_envio');
    expect(n).toContain('servicio saldo');
    expect(n).toContain('51731343');
    expect(n).toMatch(/PROHIBIDO pedir tarjeta/);
  });

  it('con el numero dado no pide mas datos de destino', () => {
    const s = correrDecisor(base);
    expect(nota(s, 'TODAVIA NO HAY BENEFICIARIO REGISTRADO')).toBeUndefined();
  });
});

// ---------------------------------------------------------------------------
// Revendedor: the same guards and silence rules, mirrored from staging.
// ---------------------------------------------------------------------------

// Reseller deposit route (398, design Decision 20).
//
// A reseller deposit creates NO operation: the wrapper records a pending claim and the
// MMG cross verifies it in the background. The bot must answer with fixed text per cross
// verdict, on the reseller's own chat, without reaching the agent and without asking for a
// beneficiary (the reseller is not sending money to anyone). If this text were left to the
// model, the customer script would kick in and ask for a beneficiary that does not exist.
const TEXTO_VERIFICADO = 'Depósito verificado. Ya lo sumé a tu total.';
const TEXTO_VERIFICADO_MONTO =
  'Depósito verificado por 26.000 GYD. Ya lo sumé a tu total.';
const TEXTO_NO_ENCONTRADO =
  'Todavía no aparece en el banco. En cuanto lo vea te lo confirmo.';
const TEXTO_YA_REGISTRADO = 'Ese depósito ya lo tenía registrado.';
const TEXTO_YA_REGISTRADO_MONTO =
  'Ese depósito ya lo tenía registrado por 26.000 GYD.';
const TEXTO_REVISION = 'Reviso ese comprobante y te confirmo.';

const COMPROBANTE = {
  estado: 'LEGIBLE',
  monto: 26000,
  moneda: 'GYD',
  referencia: '20404215436140',
  alertas: [],
};

interface SalidaComando {
  ruta: string;
  comando?: string;
  objetivo?: string;
  valor?: unknown;
  telefono_e164?: string;
  mensaje?: string;
}

/**
 * A reseller turn with a readable receipt. `ctx` and `snapshot` overrides let each test
 * drive one variable; `mmg` is the `Cruzar deposito con MMG` output.
 */
function turnoRevendedor(
  mmg: Entradas['mmg'] = {},
  extra: Entradas = {}
): SalidaComando {
  return correrDecisor({
    ...extra,
    ctx: { es_revendedor: true, ...(extra.ctx ?? {}) },
    snapshot: {
      texto_completo: 'ahi va el comprobante',
      comprobante: COMPROBANTE,
      ...(extra.snapshot ?? {}),
    },
    mmg,
  }) as unknown as SalidaComando;
}

describe('revendedor: el veredicto del cruce decide el texto, sin llegar al agente', () => {
  it.each([
    [
      'verificado exacto',
      { resultado: 'verificado', trans_id: '20404215436140' },
    ],
    [
      'verificado aproximado',
      {
        resultado: 'verificado',
        trans_id: '20404215436141',
        metodo: 'aproximado',
      },
    ],
    ['verificado incompleto', { resultado: 'verificado_incompleto' }],
    ['verificado de mas', { resultado: 'verificado_de_mas' }],
  ])(
    '%s: confirma que se sumo al total con el monto del deposito',
    (_caso, mmg) => {
      const out = turnoRevendedor(mmg);
      expect(out.ruta).toBe('comando');
      expect(out.comando).toBe('verificar');
      expect(out.objetivo).toBe(TEXTO_VERIFICADO_MONTO);
      expect(out.telefono_e164).toBe('+5920000000');
    }
  );

  it('el monto verificado del cruce manda sobre el leido del comprobante', () => {
    const out = turnoRevendedor({
      resultado: 'verificado',
      total_verificado: 45000,
    });
    expect(out.objetivo).toBe(
      'Depósito verificado por 45.000 GYD. Ya lo sumé a tu total.'
    );
  });

  it.each([
    ['sin correo todavia', { resultado: 'sin_correo' }],
    ['sin referencia', { resultado: 'sin_referencia' }],
  ])('%s: dice que aun no aparece en el banco', (_caso, mmg) => {
    const out = turnoRevendedor(mmg);
    expect(out.ruta).toBe('comando');
    expect(out.comando).toBe('verificar');
    expect(out.objetivo).toBe(TEXTO_NO_ENCONTRADO);
  });

  it('ya reclamado: dice que ya lo tenia registrado y por cuanto', () => {
    const out = turnoRevendedor({ resultado: 'ya_reclamado' });
    expect(out.ruta).toBe('comando');
    expect(out.comando).toBe('verificar');
    expect(out.objetivo).toBe(TEXTO_YA_REGISTRADO_MONTO);
  });

  it.each([
    ['monto no coincide', { resultado: 'monto_no_coincide' }],
    ['deposito antiguo', { resultado: 'deposito_antiguo' }],
    ['deposito anulado', { resultado: 'deposito_anulado' }],
    ['no aplica', { resultado: 'no_aplica' }],
    ['sin cruce', {}],
  ])('%s: lo revisa una persona', (_caso, mmg) => {
    const out = turnoRevendedor(mmg);
    expect(out.ruta).toBe('comando');
    expect(out.comando).toBe('verificar');
    expect(out.objetivo).toBe(TEXTO_REVISION);
  });

  it('un comprobante repetido se responde como ya registrado, sin consultar el cruce', () => {
    const out = turnoRevendedor(
      {},
      {
        snapshot: { comprobante_duplicado: true },
      }
    );
    expect(out.ruta).toBe('comando');
    expect(out.objetivo).toBe(TEXTO_YA_REGISTRADO_MONTO);
  });
});

describe('revendedor: monto del deposito (formato espanol y repliegue seguro)', () => {
  it('una rafaga sin total verificado usa la suma leida de los comprobantes', () => {
    const out = turnoRevendedor(
      { resultado: 'ya_reclamado' },
      { snapshot: { comprobantes_total: 45000 } }
    );
    expect(out.objetivo).toBe(
      'Ese depósito ya lo tenía registrado por 45.000 GYD.'
    );
  });

  it('formatea los miles con punto y sin decimales cuando el monto es entero', () => {
    const out = turnoRevendedor({
      resultado: 'verificado',
      total_verificado: 1234567,
    });
    expect(out.objetivo).toBe(
      'Depósito verificado por 1.234.567 GYD. Ya lo sumé a tu total.'
    );
  });

  it('conserva los decimales cuando el monto no es entero', () => {
    const out = turnoRevendedor({
      resultado: 'verificado',
      total_verificado: 1234.5,
    });
    expect(out.objetivo).toBe(
      'Depósito verificado por 1.234,5 GYD. Ya lo sumé a tu total.'
    );
  });

  it('sin monto disponible usa el texto sin monto y no imprime basura', () => {
    const out = turnoRevendedor(
      { resultado: 'verificado', total_verificado: null },
      { snapshot: { comprobante: { ...COMPROBANTE, monto: undefined } } }
    );
    expect(out.objetivo).toBe(TEXTO_VERIFICADO);
    expect(out.objetivo ?? '').not.toMatch(/undefined|NaN|null/i);
  });

  it('con un monto no numerico usa el texto sin monto', () => {
    const out = turnoRevendedor(
      { resultado: 'ya_reclamado' },
      { snapshot: { comprobante: { ...COMPROBANTE, monto: 'no legible' } } }
    );
    expect(out.objetivo).toBe(TEXTO_YA_REGISTRADO);
    expect(out.objetivo ?? '').not.toMatch(/undefined|NaN|null/i);
  });

  it('un monto cero no se imprime como si fuera un deposito', () => {
    const out = turnoRevendedor(
      { resultado: 'verificado', total_verificado: 0 },
      { snapshot: { comprobante: { ...COMPROBANTE, monto: 0 } } }
    );
    expect(out.objetivo).toBe(TEXTO_VERIFICADO);
  });
});

describe('revendedor: nunca llega al agente ni pide beneficiario', () => {
  it.each([
    ['verificado', { resultado: 'verificado' }],
    ['no encontrado', { resultado: 'sin_correo' }],
    ['ya reclamado', { resultado: 'ya_reclamado' }],
    ['revision', { resultado: 'monto_no_coincide' }],
  ])(
    '%s: respuesta fija, sin mensaje de agente ni pedido de datos',
    (_caso, mmg) => {
      const out = turnoRevendedor(mmg);
      expect(out.ruta).not.toBe('agente');
      expect(out.mensaje).toBeUndefined();
      expect(out.objetivo ?? '').not.toMatch(
        /beneficiar|quien recibe|tarjeta|celular/i
      );
      expect(out.objetivo ?? '').not.toMatch(/TransID/i);
    }
  );
});

describe('revendedor: las guardas y el admin siguen mandando', () => {
  it.each([
    [
      'bot pausado',
      { bot_pausado: true },
      'bot pausado a mano en esta conversacion',
    ],
    ['chat oculto', { oculta: true }, 'chat oculto por el operador'],
    ['chat asignado', { asignado: true }, 'chat asignado a humano'],
    [
      'humano reciente',
      { humano_reciente: true },
      'un humano del equipo acaba de escribir',
    ],
  ])(
    '%s: silencio, aunque sea un deposito de revendedor',
    (_caso, ctx, motivo) => {
      const out = turnoRevendedor(
        { resultado: 'verificado' },
        { ctx }
      ) as SalidaComando & {
        motivo?: string;
      };
      expect(out.ruta).toBe('silencio');
      expect(out.motivo).toBe(motivo);
    }
  );

  it('un admin tiene precedencia: recibe el veredicto de admin, no el de revendedor', () => {
    const out = turnoRevendedor(
      { resultado: 'verificado' },
      { ctx: { es_admin: true } }
    );
    expect(out.ruta).toBe('comando');
    expect(out.comando).toBe('verificar');
    expect(out.objetivo).toMatch(/^VERIFICADO: casa con el correo de MMG/);
    expect(out.objetivo).not.toBe(TEXTO_VERIFICADO);
  });
});

describe('revendedor: no cambia a los demas clientes', () => {
  it('un cliente no revendedor con comprobante verificado sigue yendo al agente', () => {
    const out = correrDecisor({
      ctx: { es_revendedor: false },
      snapshot: { texto_completo: 'ahi va', comprobante: COMPROBANTE },
      mmg: { resultado: 'verificado' },
    }) as unknown as SalidaComando;
    expect(out.ruta).toBe('agente');
    expect(out.comando).toBeUndefined();
    expect(out.mensaje).toMatch(/Comprobante leido y YA REGISTRADO/);
  });

  it('un revendedor sin comprobante no recibe el guion de cliente: silencio', () => {
    const out = correrDecisor({
      ctx: { es_revendedor: true },
      snapshot: { texto_completo: 'hola, cuanto es el minimo?' },
    }) as unknown as SalidaComando & { motivo?: string };
    expect(out.ruta).toBe('silencio');
    expect(out.motivo).toBe('mensaje de revendedor sin comprobante');
    expect(out.mensaje).toBeUndefined();
  });

  it('un admin que tambien es revendedor conserva el silencio de admin', () => {
    const out = correrDecisor({
      ctx: { es_revendedor: true, es_admin: true },
      snapshot: { texto_completo: 'hola' },
    }) as unknown as SalidaComando & { motivo?: string };
    expect(out.ruta).toBe('silencio');
    expect(out.motivo).toBe('mensaje del admin');
  });

  it('sin el campo es_revendedor no se activa (contexto viejo)', () => {
    const out = correrDecisor({
      snapshot: { texto_completo: 'ahi va', comprobante: COMPROBANTE },
      mmg: { resultado: 'verificado' },
    }) as unknown as SalidaComando;
    expect(out.ruta).toBe('agente');
    expect(out.comando).toBeUndefined();
  });
});

// ---------------------------------------------------------------------------
// Pedido borrador (WU9): draft-handled conversations, mirrored from staging.
// ---------------------------------------------------------------------------

// `Pedido borrador` block in the Decisor (order draft, F1).
//
// Spec `order-draft-agent-surface`: the draft is rendered as a table to the agent and, for a
// draft-handled conversation, NO beneficiary/reparto prose notes are emitted. The Decisor reads
// `$('Pedido borrador').first().json.borrador` (set only when `ok === true` and `modo === 'activo'`);
// when it is set it pushes `borrador.tabla` plus one instruction note and skips the legacy chain.
//
// The rest of the node must not move: with the node absent, or with the mode `off`/`sombra`, the
// output is byte-identical to today.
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
