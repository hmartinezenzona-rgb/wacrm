// Runs the pure `itemsBorrador` extractor that the `Snapshot final` node will carry.
//
// `items-borrador.jscode` is a deployed payload (an n8n Code node block), not project source: it
// declares `function itemsBorrador(...)` and nothing else. The `.jscode` extension keeps formatters
// and TypeScript from rewriting it, so the bytes in the repo are the bytes `publicar-bloque` injects
// into the workflow. This harness evaluates that payload in an isolated wrapper and re-exports it
// with real types, which also lets WU15's replay harness import the exact same extractor instead of
// copying it.
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const ORIGEN = join(
  dirname(fileURLToPath(import.meta.url)),
  'items-borrador.jscode'
);

export type OrigenItem = 'text' | 'vision' | 'audio';

export type TipoItem =
  | 'tarjeta'
  | 'celular'
  | 'zelle_cuenta'
  | 'zelle_nombre'
  | 'monto'
  | 'palabra'
  | 'correccion';

export type Moneda = 'GYD' | 'CUP' | 'USD';

/** One row of `session_events` as `cerebro_reclamar_lote` returns it. */
export interface Evento {
  id?: number | string | null;
  conversation_id?: string | null;
  contact_phone?: string | null;
  tipo?: string | null;
  contenido?: string | null;
  whatsapp_message_id?: string | null;
  wamid?: string | null;
  creado_at?: string | null;
  ts?: string | null;
  [key: string]: unknown;
}

/** One chosen reading from `Parsear vision` (already arbitrated). */
export interface Lectura {
  tipo?: string | null;
  wamid?: string | null;
  numero_tarjeta?: string | number | null;
  tarjeta?: string | number | null;
  celular?: string | number | null;
  celular_us?: string | number | null;
  correo?: string | null;
  nombre?: string | null;
  evento_id?: number | string | null;
  creado_at?: string | null;
  ts?: string | null;
  [key: string]: unknown;
}

export type Transcripciones =
  | Record<string, string>
  | Array<
      | string
      | {
          wamid?: string | null;
          whatsapp_message_id?: string | null;
          texto?: string | null;
          text?: string | null;
          contenido?: string | null;
        }
    >
  | null
  | undefined;

/** Optional role vocabulary override (defaults to the design's `pedido_borrador_palabras_rol`). */
export type Vocabulario = Record<string, string> | string[] | null | undefined;

/** One item of the ingestion contract (`design.md`, "Ingestion item contract"). */
export interface ItemBorrador {
  evento_id: number | string | null;
  wamid: string | null;
  ts: string | null;
  orden: number;
  origen: OrigenItem;
  tipo: TipoItem;
  valor: string;
  moneda: Moneda | null;
  ref_ultimos4: string | null;
}

export type Extractor = (
  eventos?: Evento[],
  lecturas?: Lectura[],
  transcripciones?: Transcripciones,
  vocabulario?: Vocabulario
) => ItemBorrador[];

let extractor: Extractor | null = null;

/**
 * Evaluates `items-borrador.jscode` once and returns the ordered items of one burst.
 * Pure: no RPC, no clock, no config read; the caller passes the vocabulary when it differs.
 */
export function itemsBorrador(
  eventos: Evento[] = [],
  lecturas: Lectura[] = [],
  transcripciones?: Transcripciones,
  vocabulario?: Vocabulario
): ItemBorrador[] {
  if (!extractor) {
    const codigo = readFileSync(ORIGEN, 'utf8');
    const fabrica = new Function(
      `${codigo}\nreturn itemsBorrador;`
    ) as unknown as () => Extractor;
    extractor = fabrica();
  }
  return extractor(eventos, lecturas, transcripciones, vocabulario);
}
