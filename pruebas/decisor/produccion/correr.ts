// Runs the LIVE (production) `Decisor` code node offline. Sibling of `../correr.ts`, pointed at
// `./decisor.jscode`. WU9.3 rebased this copy onto the live production node (md5 5df386e3, deployed
// 2026-12-03) plus the pedido-borrador block; the previous vendored copy (45374132) was the stale
// Oct-19 lineage, which production no longer runs. The rebased content equals the staging copy, so
// the production suite mirrors the staging behavioural spec.
// The `.jscode` extension is deliberate: prettier must not reformat a deployed payload.
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

import type { Entradas as EntradasBase, Salida } from '../correr';

/** The production node also reads the raw batch (`Armar snapshot`) and the vision readings (`Parsear vision`). */
export type Entradas = EntradasBase & {
  eventos?: Record<string, unknown>[];
  vision?: Record<string, unknown>[];
};

export type { Salida };

/** md5 of the node deployed in production (2026-12-03) that this copy is rebased onto. */
export const DECISOR_PRODUCCION_MD5_VENDORIZADO =
  '5df386e39a879305a99d23025540e1b4';

/**
 * md5 of the rebased production copy (live base + the pedido-borrador block). Equal to the
 * staging copy as of WU9.3; a test asserts the file still hashes to this, so a formatter run or a
 * half-applied edit fails loudly instead of silently diverging from the deployed node.
 */
export const DECISOR_PRODUCCION_MD5_ESPERADO =
  '6fbb93d8f61ee38db0a9a7e3336521bc';

export const ORIGEN_PRODUCCION = join(
  dirname(fileURLToPath(import.meta.url)),
  'decisor.jscode'
);

type Fila = Record<string, unknown>;

const NEGOCIO_POR_DEFECTO = {
  negocio: { nombre: 'Negocio de Prueba' },
  app: { titular: 'Titular App', pay_merchant: '1111111' },
  agente: { titular: 'Titular Agente', cuenta: '2222222' },
};

// Only the fields the node reads, with values that keep it on the "nothing special" path.
const CTX_POR_DEFECTO = {
  horario_abre_min: 8 * 60,
  horario_cierra_min: 18 * 60,
  horario_abre_texto: '8:00 am',
  horario_cierra_texto: '6:00 pm',
};

const SNAPSHOT_POR_DEFECTO = {
  texto_completo: '',
  telefono: '5920000000',
  conversation_id: 'conv-prueba',
};

function stub(e: Entradas) {
  const tabla: Record<string, Fila> = {
    'Contexto conversacion': { ...CTX_POR_DEFECTO, ...(e.ctx ?? {}) },
    'Historial contacto': e.historial ?? {},
    'Snapshot final': { ...SNAPSHOT_POR_DEFECTO, ...(e.snapshot ?? {}) },
    'Cruzar deposito con MMG': e.mmg ?? {},
    'Merge beneficiario': e.beneficiario ?? {},
    'Ultima cotizacion': e.cotizacion ?? {},
    // WU11 ingests the order draft into this node; absent, the Decisor keeps its legacy output.
    'Pedido borrador': e.borrador ?? {},
  };
  const negocio = { ...NEGOCIO_POR_DEFECTO, ...(e.negocio ?? {}) };

  return (nombre: string) => {
    if (nombre === 'Datos del negocio') {
      return { params: { jsonOutput: JSON.stringify(negocio) } };
    }
    // Optional nodes: absent unless the test provides them, as in a workflow that does not have them.
    if (nombre === 'Armar snapshot' && e.eventos) {
      return { first: () => ({ json: { eventos: e.eventos } }) };
    }
    if (nombre === 'Parsear vision' && e.vision) {
      return { all: () => (e.vision ?? []).map((json) => ({ json })) };
    }
    const json = tabla[nombre];
    if (json === undefined) {
      throw new Error(
        `el Decisor pidio un nodo que el arnes no stubea: ${nombre}`
      );
    }
    return { first: () => ({ json }) };
  };
}

/** Runs the live node and returns its single output item plus the parsed `- ...` note lines. */
export function correrDecisorProduccion(entradas: Entradas = {}): Salida {
  const codigo = readFileSync(ORIGEN_PRODUCCION, 'utf8');
  const nodo = new Function('$', codigo) as (
    dolar: ReturnType<typeof stub>
  ) => [{ json: Salida }];
  const salida = nodo(stub(entradas))[0].json;
  const mensaje = salida.mensaje ?? '';
  const notas = mensaje
    .split('\n')
    .filter((l) => l.startsWith('- '))
    .map((l) => l.slice(2));
  return { ...salida, notas };
}

/** The note that starts with `prefijo`, or undefined. */
export function nota(salida: Salida, prefijo: string): string | undefined {
  return salida.notas.find((n) => n.startsWith(prefijo));
}
