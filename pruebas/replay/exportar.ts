// Production export step of the historical replay harness (WU15.2).
//
// It turns one conversation's read-only production data into a pseudonymised replay case:
//   - the ordered customer events (text, image, audio) grouped by their original burst,
//   - the vision readings and audio transcripts of each burst,
//   - the item stream produced by the SAME `itemsBorrador` extractor the Snapshot node carries,
//   - the FINAL human-corrected recipients of the conversation's operations.
//
// Everything raw stays in process memory: the extractor runs on the original rows, then every value
// is pseudonymised with a per-conversation deterministic map and timestamps become offsets. Ids
// become synthetic UUIDs; the only link back is a local key file that maps each synthetic id to the
// 8-char prefix of the original, and that file is never committed.
//
// Pseudonymisation is CASE-WIDE, not per burst: the extractor runs for every original burst, the
// sensitive set also includes every final recipient and any `sensiblesExtra` value supplied by the
// operator (superseded recipients, readings outside the replayed bursts), and only then is any
// burst's text masked. A value learned from a later burst is therefore never left raw in earlier
// text, and one deterministic map keeps the same value under the same pseudonym everywhere.
//
// The CLI accepts both `--clave valor` and `--clave=valor` for `datos`, `salida` and `llave`;
// bare flags (`--autorizado-por-dueno`, `--imprimir-consulta`) stay bare.
//
// IMPORTANT: this module never opens a production connection. The owner has not authorized
// production reads yet. The CLI consumes a read-only JSON dump produced by an operator who has that
// authorization (the `CONSULTA_*` constants below print the exact queries). Wiring a live client is
// deliberately left for the authorized run and is not part of this work unit.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve, sep } from 'node:path';
import { randomUUID } from 'node:crypto';
import { pathToFileURL } from 'node:url';

import {
  itemsBorrador,
  type Evento,
  type ItemBorrador,
  type Lectura,
  type Transcripciones,
} from '../snapshot/correr';
import {
  CASO_SCHEMA,
  LLAVE_SCHEMA,
  Pseudonimizador,
  paresDeSensibles,
  pseudonimizarTexto,
  recolectarSensibles,
  seudonimizarItems,
  verificarSinFugas,
  type CasoReplay,
  type DestinatarioSensible,
  type EdicionGuionada,
  type EntradaLlave,
  type ItemReplay,
  type ParteComparada,
  type ResultadoComparado,
  type Sensibles,
} from './comparar';

// --- read-only SQL the operator runs under the investigation skill's production access ----------
// Kept here so the dump is reproducible. They are never executed by this module.

export const CONSULTA_EVENTOS = `
SELECT id, conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at
  FROM session_events
 WHERE conversation_id = $1::uuid
 ORDER BY creado_at, id`;

export const CONSULTA_VISION = `
SELECT wamid, numero_tarjeta, celular, celular_us, correo, nombre, tipo, creado_at, evento_id
  FROM cerebro_lecturas_vision
 WHERE conversation_id = $1::uuid
 ORDER BY creado_at, evento_id`;

export const CONSULTA_OPERACIONES = `
SELECT id, service_type, delivery_method, mixed_group_id, quoted_source_amount, completed_at
  FROM remittance_operations
 WHERE conversation_id = $1::uuid
 ORDER BY created_at, id`;

export const CONSULTA_DESTINATARIOS = `
SELECT b.operation_id, b.position, b.card_number, b.phone, b.zelle_account, b.name AS nombre,
       b.source, b.status
  FROM remittance_beneficiaries b
  JOIN remittance_operations o ON o.id = b.operation_id
 WHERE o.conversation_id = $1::uuid AND b.status = 'vigente'
 ORDER BY b.operation_id, b.position`;

export interface LoteDatos {
  eventos: Evento[];
  lecturas?: Lectura[];
  transcripciones?: Transcripciones;
}

export interface DestinatarioFinal extends DestinatarioSensible {
  operacion_id: string;
  posicion?: number | null;
  monto_gyd?: number | null;
  /** Historical beneficiary amount/currency: the customer's own split. */
  amount?: number | null;
  currency?: string | null;
  status?: string | null;
}

export interface OperacionFinal {
  id: string;
  servicio: string | null;
  monto_gyd: number | null;
  mixed_group_id?: string | null;
  destinatarios: DestinatarioFinal[];
  numeros_recarga?: string[];
  numeros_saldo?: string[];
}

/** One conversation of the read-only dump. `lotes` preserves the original `Reclamar lote` grouping. */
export interface DatosConversacion {
  conversation_id: string;
  tipo: string;
  clasificacion_historica: 'RIGHT' | 'WRONG' | 'synthetic';
  wrong_class?: string | null;
  lotes: LoteDatos[];
  operaciones: OperacionFinal[];
  /**
   * Values known from outside the case's expected recipients (all-status rows, readings that
   * fall outside the replayed bursts). They are masked in free text and checked by the leak
   * detector, but never become an expected part.
   */
  sensiblesExtra?: DestinatarioSensible[];
  deposito?: { monto_gyd: number; lote_index: number } | null;
  ediciones_guionadas?: EdicionGuionada[];
  notas?: string | null;
}

export interface MapaIds {
  id: (clave: string) => string;
  entrada: (clave: string) => EntradaLlave;
}

/** Synthetic-id generator. `generarUuid` is injectable so tests are deterministic. */
export function crearMapaIds(
  generarUuid: () => string = () => randomUUID()
): MapaIds {
  const mapa = new Map<string, EntradaLlave>();
  const entrada = (clave: string): EntradaLlave => {
    const existente = mapa.get(clave);
    if (existente) return existente;
    const limpio =
      clave.indexOf(':') === -1 ? clave : clave.slice(clave.indexOf(':') + 1);
    const nueva: EntradaLlave = {
      sintetico: generarUuid(),
      prefijo: limpio.slice(0, 8),
    };
    mapa.set(clave, nueva);
    return nueva;
  };
  return { id: (clave) => entrada(clave).sintetico, entrada };
}

export interface OpcionesCaso {
  generarUuid?: () => string;
  pseudonimizador?: Pseudonimizador;
  t0?: number;
}

export interface CasoConstruido {
  caso: CasoReplay;
  llaves: EntradaLlave[];
  sensibles: Sensibles;
}

function timestampDeEvento(e: Evento): number | null {
  const valor = e.creado_at ?? e.ts ?? null;
  if (valor == null || valor === '') return null;
  const ms = Date.parse(String(valor));
  return Number.isNaN(ms) ? null : ms;
}

function offsetSegundos(ts: number | null, t0: number): number {
  if (ts == null) return 0;
  return Math.round((ts - t0) / 1000);
}

function dedupe(valores: string[]): string[] {
  const vistos = new Set<string>();
  const salida: string[] = [];
  for (const v of valores) {
    if (vistos.has(v)) continue;
    vistos.add(v);
    salida.push(v);
  }
  return salida;
}

function fusionarSensibles(a: Sensibles, b: Sensibles): Sensibles {
  return {
    tarjetas: dedupe([...a.tarjetas, ...b.tarjetas]),
    celulares: dedupe([...a.celulares, ...b.celulares]),
    correos: dedupe([...a.correos, ...b.correos]),
    nombres: dedupe([...a.nombres, ...b.nombres]),
  };
}

function sensiblesVacios(): Sensibles {
  return { tarjetas: [], celulares: [], correos: [], nombres: [] };
}

function monedaOriginal(
  valor: string | null | undefined
): 'GYD' | 'CUP' | 'USD' | null {
  const s = String(valor ?? '').trim().toUpperCase();
  return s === 'GYD' || s === 'CUP' || s === 'USD' ? s : null;
}

function valorNumericoDeMonto(valor: string): number | null {
  const n = Number(String(valor).replace(/[^0-9.]/g, ''));
  return Number.isFinite(n) ? n : null;
}

/**
 * The expected original pair is what the customer actually stated, never the admin's figure and
 * never a pure destination conversion. Keep the beneficiary pair only when a `monto` item of the
 * same case carries the same numeric value; an item with a currency must match the destination
 * currency, and an item with no currency matches it by default.
 */
function parDelCliente(
  amount: number | null | undefined,
  currency: string | null | undefined,
  itemsMonto: Array<{ valor: number; moneda: ItemBorrador['moneda'] }>
): { monto: number; moneda: 'GYD' | 'CUP' | 'USD' | null } | null {
  if (amount == null) return null;
  const moneda = monedaOriginal(currency);
  const encontrado = itemsMonto.some(
    (item) =>
      item.valor === Number(amount) &&
      (item.moneda == null || item.moneda === moneda)
  );
  return encontrado ? { monto: Number(amount), moneda } : null;
}

/**
 * The expected holder name is the one the customer actually wrote for that account, never the
 * admin's final recipient. It counts only when a `zelle_nombre` item of the same case matches the
 * recipient's name and is tied to the account by written adjacency (same message, or adjacent
 * items), the same way the ingest binds it.
 */
function nombreDelClienteEnItems(
  nombre: string,
  cuenta: string | null,
  itemsPorLote: ItemBorrador[][]
): string | null {
  if (cuenta == null) return null;
  for (const items of itemsPorLote) {
    for (let i = 0; i < items.length; i += 1) {
      const cuentaItem = items[i];
      const esCuenta =
        cuentaItem.tipo === 'zelle_cuenta' ||
        cuentaItem.tipo === 'tarjeta' ||
        cuentaItem.tipo === 'celular';
      if (!esCuenta || cuentaItem.valor !== cuenta) continue;
      for (let j = 0; j < items.length; j += 1) {
        const nombreItem = items[j];
        if (nombreItem.tipo !== 'zelle_nombre') continue;
        // The extractor may keep the cue in the item ("a nombre de Juan Perez"); include the
        // variants when the item value ends with the recipient's name.
        const coincideNombre =
          nombreItem.valor === nombre ||
          nombreItem.valor.endsWith(` ${nombre}`) ||
          nombreItem.valor.endsWith(`:${nombre}`);
        if (!coincideNombre) continue;
        const mismaMensaje =
          cuentaItem.wamid != null && cuentaItem.wamid === nombreItem.wamid;
        if (mismaMensaje || Math.abs(i - j) <= 1) return nombreItem.valor;
      }
    }
  }
  return null;
}

/**
 * Pure transform: dump rows -> pseudonymised replay case. It runs `itemsBorrador` once per original
 * burst, then pseudonymises items, event text and the expected final recipients with one map.
 */
export function construirCaso(
  datos: DatosConversacion,
  opciones: OpcionesCaso = {}
): CasoConstruido {
  const pseudo = opciones.pseudonimizador ?? new Pseudonimizador();
  const ids = crearMapaIds(opciones.generarUuid);
  const conversacion = ids.entrada(`conversacion:${datos.conversation_id}`);
  const contacto = ids.entrada(`contacto:${datos.conversation_id}`);

  let t0 = opciones.t0;
  if (t0 == null) {
    const marcas = datos.lotes
      .flatMap((lote) => (lote.eventos ?? []).map(timestampDeEvento))
      .filter((v): v is number => v != null);
    t0 = marcas.length > 0 ? Math.min(...marcas) : 0;
  }

  // First pass: run the extractor once per original burst and collect the final recipients.
  // Every burst is pseudonymised against this ONE case-wide sensitive set, so a value that
  // only becomes known from a later burst (or from a final recipient) is masked everywhere.
  const itemsPorLote: ItemBorrador[][] = datos.lotes.map((lote) =>
    itemsBorrador(
      lote.eventos ?? [],
      lote.lecturas ?? [],
      lote.transcripciones
    )
  );
  const destinatariosSensibles: DestinatarioSensible[] = [
    ...(datos.sensiblesExtra ?? []),
  ];
  for (const operacion of datos.operaciones) {
    for (const d of operacion.destinatarios ?? []) {
      destinatariosSensibles.push(d);
    }
  }
  const todosLosItems: ItemBorrador[] = itemsPorLote.flat();
  const itemsMonto = todosLosItems
    .filter((item) => item.tipo === 'monto')
    .map((item) => ({
      valor: valorNumericoDeMonto(item.valor) ?? NaN,
      moneda: item.moneda ?? null,
    }));
  const sensibles = recolectarSensibles(todosLosItems, destinatariosSensibles);
  const pares = paresDeSensibles(sensibles);

  // Second pass: pseudonymise every burst with the case-wide set and the same map.
  const burst = datos.lotes.map((lote, indice) => {
    const eventos = lote.eventos ?? [];
    const itemsRaw = itemsPorLote[indice];

    const items: ItemReplay[] = seudonimizarItems(itemsRaw, pseudo, {
      idEvento: (v) => (v == null ? null : ids.id(`evento:${v}`)),
      idWamid: (v) => (v == null || v === '' ? null : ids.id(`wamid:${v}`)),
      t0,
    });

    const eventosReplay = eventos.map((e) => ({
      id: ids.id(`evento:${e.id ?? ''}`),
      tipo: e.tipo ?? 'text',
      contenido: pseudonimizarTexto(e.contenido ?? '', pseudo, pares),
      wamid:
        e.whatsapp_message_id == null || e.whatsapp_message_id === ''
          ? null
          : ids.id(`wamid:${e.whatsapp_message_id}`),
      offset_s: offsetSegundos(timestampDeEvento(e), t0),
    }));

    const offsetInicio =
      eventosReplay.length > 0
        ? Math.min(...eventosReplay.map((e) => e.offset_s))
        : 0;

    return { offset_inicio_s: offsetInicio, eventos: eventosReplay, items };
  });

  const partes: ParteComparada[] = [];
  const numerosRecarga: string[] = [];
  const numerosSaldo: string[] = [];
  const notasPar: string[] = [];
  let posicion = 0;

  for (const operacion of datos.operaciones) {
    const destinatarios = operacion.destinatarios ?? [];
    const esRecarga = operacion.servicio === 'recarga';
    const esSaldo = operacion.servicio === 'saldo';

    if (esRecarga || esSaldo) {
      // One draft part aggregates the operation amount; its target numbers are the list below.
      posicion += 1;
      partes.push({
        posicion,
        servicio: operacion.servicio,
        monto_gyd: operacion.monto_gyd,
        monto_original: null,
        moneda_original: null,
        tarjeta: null,
        celular: null,
        zelle_cuenta: null,
        zelle_nombre: null,
      });
      for (const d of destinatarios) {
        const numero = d.phone ?? d.zelle_account ?? d.card_number ?? null;
        if (numero != null) {
          const seudonimo = pseudo.seudonimo('celular', numero);
          (esRecarga ? numerosRecarga : numerosSaldo).push(seudonimo);
        }
      }
      for (const n of operacion.numeros_recarga ?? []) {
        numerosRecarga.push(pseudo.seudonimo('celular', n));
      }
      for (const n of operacion.numeros_saldo ?? []) {
        numerosSaldo.push(pseudo.seudonimo('celular', n));
      }
      continue;
    }

    if (destinatarios.length === 0) {
      // Synthetic combo/visa cases track service and amount and write no operation in F1.
      posicion += 1;
      partes.push({
        posicion,
        servicio: operacion.servicio,
        monto_gyd: operacion.monto_gyd,
        monto_original: null,
        moneda_original: null,
        tarjeta: null,
        celular: null,
        zelle_cuenta: null,
        zelle_nombre: null,
      });
      continue;
    }

    for (const d of destinatarios) {
      posicion += 1;
      const monto =
        d.monto_gyd ??
        (destinatarios.length === 1 ? operacion.monto_gyd : null);
      const par = parDelCliente(d.amount, d.currency, itemsMonto);
      if (d.amount != null && par == null) {
        notasPar.push(
          `monto_original descartado: la parte ${d.posicion ?? posicion} no tiene un item monto del cliente que iguale el importe del beneficiario`
        );
      }
      const cuentaTitular =
        d.zelle_account ?? d.card_number ?? d.phone ?? null;
      const nombreCliente =
        d.nombre != null
          ? nombreDelClienteEnItems(d.nombre, cuentaTitular, itemsPorLote)
          : null;
      if (d.nombre != null && nombreCliente == null) {
        notasPar.push(
          `zelle_nombre descartado: la parte ${d.posicion ?? posicion} no tiene un item zelle_nombre del cliente para esa cuenta`
        );
      }
      partes.push({
        posicion: d.posicion ?? posicion,
        servicio: operacion.servicio,
        monto_gyd: monto,
        monto_original: par?.monto ?? null,
        moneda_original: par?.moneda ?? null,
        tarjeta:
          d.card_number != null
            ? pseudo.seudonimo('tarjeta', d.card_number).slice(-4)
            : null,
        celular: d.phone != null ? pseudo.seudonimo('celular', d.phone) : null,
        zelle_cuenta:
          d.zelle_account != null
            ? pseudo.seudonimo('zelle_cuenta', d.zelle_account)
            : null,
        zelle_nombre:
          nombreCliente != null
            ? pseudo.seudonimo('zelle_nombre', nombreCliente)
            : null,
      });
    }

    for (const n of operacion.numeros_recarga ?? []) {
      numerosRecarga.push(pseudo.seudonimo('celular', n));
    }
    for (const n of operacion.numeros_saldo ?? []) {
      numerosSaldo.push(pseudo.seudonimo('celular', n));
    }
  }

  const esperado: ResultadoComparado = {
    partes,
    numeros_recarga: dedupe(numerosRecarga),
    numeros_saldo: dedupe(numerosSaldo),
    dudas: [],
    deposito_gyd: datos.deposito?.monto_gyd ?? null,
  };

  const llaves: EntradaLlave[] = dedupeLlaves([
    conversacion,
    contacto,
    ...datos.operaciones.map((op) => ids.entrada(`operacion:${op.id}`)),
  ]);

  const caso: CasoReplay = {
    schema: CASO_SCHEMA,
    id: ids.id(`caso:${datos.conversation_id}`),
    contacto: contacto.sintetico,
    conversacion: conversacion.sintetico,
    tipo: datos.tipo,
    clasificacion_historica: datos.clasificacion_historica,
    wrong_class: datos.wrong_class ?? null,
    burst,
    esperado,
    deposito:
      datos.deposito == null
        ? null
        : {
            monto_gyd: datos.deposito.monto_gyd,
            burst_index: datos.deposito.lote_index,
          },
    ediciones_guionadas: datos.ediciones_guionadas ?? [],
    notas:
      [...(datos.notas == null ? [] : [datos.notas]), ...notasPar].join(' | ') ||
      null,
  };

  return { caso, llaves, sensibles };
}

function dedupeLlaves(llaves: EntradaLlave[]): EntradaLlave[] {
  const vistos = new Set<string>();
  const salida: EntradaLlave[] = [];
  for (const l of llaves) {
    if (vistos.has(l.sintetico)) continue;
    vistos.add(l.sintetico);
    salida.push(l);
  }
  return salida;
}

/** Structural check run before anything is written. */
export function validarCaso(caso: CasoReplay): void {
  if (caso.schema !== CASO_SCHEMA) {
    throw new Error(`caso invalido: schema ${String(caso.schema)}`);
  }
  if (!caso.id || !caso.contacto || !caso.conversacion) {
    throw new Error('caso invalido: faltan ids sinteticos');
  }
  if (!Array.isArray(caso.burst) || caso.burst.length === 0) {
    throw new Error('caso invalido: sin bursts');
  }
  if (caso.deposito != null) {
    const { burst_index } = caso.deposito;
    if (
      !Number.isInteger(burst_index) ||
      burst_index < 0 ||
      burst_index >= caso.burst.length
    ) {
      throw new Error(
        `caso invalido: deposito.burst_index ${String(burst_index)} fuera de rango`
      );
    }
  }
  for (const edicion of caso.ediciones_guionadas) {
    if (
      !Number.isInteger(edicion.burst_index) ||
      edicion.burst_index < 0 ||
      edicion.burst_index >= caso.burst.length
    ) {
      throw new Error(
        `caso invalido: edicion.burst_index ${String(edicion.burst_index)} fuera de rango`
      );
    }
  }
}

/** Leak check for one in-memory case. */
export function verificarFugasCaso(
  caso: CasoReplay,
  sensibles: Sensibles
): void {
  verificarSinFugas(sensibles, [
    { archivo: `caso:${caso.id}`, contenido: JSON.stringify(caso) },
  ]);
}

export interface PaqueteExportacion {
  archivos: Array<{ nombre: string; contenido: string }>;
  llave: { schema: typeof LLAVE_SCHEMA; llaves: EntradaLlave[] };
  resumen: { casos: number; archivos: string[]; fugas: number };
}

/**
 * In-memory export package for a list of conversations: cases plus the local key file. The leak
 * check runs over every package file before the caller writes anything.
 */
export function construirPaqueteExportacion(
  datos: DatosConversacion[],
  opciones: OpcionesCaso = {}
): PaqueteExportacion {
  const archivos: Array<{ nombre: string; contenido: string }> = [];
  const llaves: EntradaLlave[] = [];
  let sensibles = sensiblesVacios();

  datos.forEach((conversacion, indice) => {
    const construido = construirCaso(conversacion, opciones);
    validarCaso(construido.caso);
    verificarFugasCaso(construido.caso, construido.sensibles);
    sensibles = fusionarSensibles(sensibles, construido.sensibles);
    llaves.push(...construido.llaves);
    archivos.push({
      nombre: `caso-${String(indice + 1).padStart(2, '0')}.json`,
      contenido: `${JSON.stringify(construido.caso, null, 2)}\n`,
    });
  });

  const llave = { schema: LLAVE_SCHEMA, llaves: dedupeLlaves(llaves) };
  const contenidoLlave = `${JSON.stringify(llave, null, 2)}\n`;
  verificarSinFugas(
    sensibles,
    archivos
      .map((a) => ({ archivo: a.nombre, contenido: a.contenido }))
      .concat([{ archivo: 'llave.json', contenido: contenidoLlave }])
  );

  return {
    archivos,
    llave,
    resumen: {
      casos: datos.length,
      archivos: archivos.map((a) => a.nombre),
      fugas: 0,
    },
  };
}

/** The key file maps synthetic ids back to 8-char prefixes: it must never live in the repository. */
export function validarRutaLlave(
  llavePath: string,
  opciones: { raiz?: string } = {}
): void {
  const raiz = resolve(opciones.raiz ?? process.cwd());
  const destino = resolve(llavePath);
  if (destino === raiz || destino.startsWith(`${raiz}${sep}`)) {
    throw new Error(
      `exportar: la llave debe vivir fuera del repositorio; ruta recibida: ${destino}`
    );
  }
}

/** Owner gate. The export run stays blocked until the orchestrator records the go-ahead. */
export function exigirAutorizacionProduccion(opciones: {
  autorizadoPorDueno?: boolean;
}): void {
  if (opciones.autorizadoPorDueno !== true) {
    throw new Error(
      'exportar: falta el go-ahead del dueno. El orquestador debe registrarlo antes de correr ' +
        'la exportacion de produccion; sin --autorizado-por-dueno no se intenta ninguna lectura.'
    );
  }
}

export interface OpcionesEjecucionExportacion {
  datos: DatosConversacion[];
  salidaDir: string;
  llavePath: string;
  autorizadoPorDueno?: boolean;
  generarUuid?: () => string;
}

/**
 * Writes the package. The production-read step itself is not wired here on purpose: `datos` must
 * come from the operator's authorized read-only dump.
 */
export function ejecutarExportacion(
  opciones: OpcionesEjecucionExportacion
): PaqueteExportacion {
  exigirAutorizacionProduccion({
    autorizadoPorDueno: opciones.autorizadoPorDueno,
  });
  validarRutaLlave(opciones.llavePath);
  const paquete = construirPaqueteExportacion(opciones.datos, {
    generarUuid: opciones.generarUuid,
  });
  mkdirSync(opciones.salidaDir, { recursive: true });
  for (const archivo of paquete.archivos) {
    writeFileSync(
      join(opciones.salidaDir, archivo.nombre),
      archivo.contenido,
      'utf8'
    );
  }
  mkdirSync(dirname(opciones.llavePath), { recursive: true });
  writeFileSync(
    opciones.llavePath,
    `${JSON.stringify(paquete.llave, null, 2)}\n`,
    'utf8'
  );
  return paquete;
}

function esEjecutadoDirectamente(): boolean {
  const entrada = process.argv[1];
  if (!entrada) return false;
  try {
    return import.meta.url === pathToFileURL(entrada).href;
  } catch {
    return false;
  }
}

/** Reads one CLI argument; accepts both `--clave valor` and `--clave=valor`. */
export function leerArgumento(
  args: string[],
  nombre: string
): string | null {
  const prefijo = `--${nombre}=`;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === `--${nombre}`) {
      const siguiente = args[i + 1];
      // A bare flag (or a missing value) yields '', never the next flag.
      if (siguiente === undefined || siguiente.startsWith('--')) return '';
      return siguiente;
    }
    if (arg.startsWith(prefijo)) return arg.slice(prefijo.length);
  }
  return null;
}

function argumento(nombre: string): string | null {
  return leerArgumento(process.argv.slice(2), nombre);
}

export function main(): void {
  if (argumento('imprimir-consulta') !== null) {
    process.stdout.write(
      [
        'EVENTOS',
        CONSULTA_EVENTOS,
        'VISION',
        CONSULTA_VISION,
        'OPERACIONES',
        CONSULTA_OPERACIONES,
        'DESTINATARIOS',
        CONSULTA_DESTINATARIOS,
      ].join('\n')
    );
    return;
  }

  const datosPath = argumento('datos');
  const salidaDir = argumento('salida');
  const llavePath = argumento('llave');
  if (!datosPath || !salidaDir || !llavePath) {
    throw new Error(
      'uso: exportar.ts --datos <volcado.json> --salida <dir> --llave <archivo.json> --autorizado-por-dueno ' +
        '(también se acepta --datos=<...>, --salida=<...> y --llave=<...>)'
    );
  }
  if (argumento('autorizado-por-dueno') === null) {
    exigirAutorizacionProduccion({ autorizadoPorDueno: false });
  }

  const datos = JSON.parse(
    readFileSync(datosPath, 'utf8')
  ) as DatosConversacion[];
  const paquete = ejecutarExportacion({
    datos,
    salidaDir,
    llavePath,
    autorizadoPorDueno: true,
  });
  process.stdout.write(
    `exportados ${paquete.resumen.casos} casos a ${salidaDir}; llave local en ${llavePath}\n`
  );
}

if (esEjecutadoDirectamente()) {
  main();
}
