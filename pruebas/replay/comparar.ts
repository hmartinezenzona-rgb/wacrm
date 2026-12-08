// Pure core of the historical replay harness (WU15).
//
// Three concerns live here, all deterministic and side-effect free:
//   - pseudonymisation: per-conversation maps that never depend on a clock or a network
//   - leak detection: no raw card, phone, e-mail or holder name may survive in an output file
//   - classification: RIGHT (exact), WRONG (any mismatch) or ASKS (a doubtful item that names the
//     expected answer while nothing was written for it)
//
// The design (`design.md`, "Activation gate: stratified historical replay") freezes the synthetic
// shapes: cards `920000000000NNNN`, Cuban phones `599000NN`, Zelle accounts `clienteN@example.com`,
// holder names `Nombre N`. Amounts, currencies and role words are kept because they are not personal
// data. `paresDeSensibles` flattens a case-wide sensitive set into explicit replacement pairs, and the
// holder-name pattern escapes each word before joining with whitespace so multi-word names match.
import type { ItemBorrador, TipoItem } from '../snapshot/correr';

export type Clasificacion = 'RIGHT' | 'WRONG' | 'ASKS';
export type CampoPseudonimo =
  'tarjeta' | 'celular' | 'zelle_cuenta' | 'zelle_nombre';

/** One replay item: the ingestion contract with pseudonymised values and an offset instead of a timestamp. */
export interface ItemReplay {
  evento_id: string | null;
  wamid: string | null;
  offset_s: number;
  orden: number;
  origen: ItemBorrador['origen'];
  tipo: TipoItem;
  valor: string;
  moneda: ItemBorrador['moneda'];
  ref_ultimos4: string | null;
}

export interface ParSensible {
  campo: CampoPseudonimo;
  valor: string;
}

export interface Sensibles {
  tarjetas: string[];
  celulares: string[];
  correos: string[];
  nombres: string[];
}

export interface ContenidoArchivo {
  archivo: string;
  contenido: string;
}

/** Local key-file entry: synthetic id -> 8-char prefix of the original id. */
export interface EntradaLlave {
  sintetico: string;
  prefijo: string;
}

export interface ParteComparada {
  posicion: number;
  servicio: string | null;
  monto_gyd: number | null;
  /** Customer's own split: historical beneficiary amount and currency. Null for recarga/saldo. */
  monto_original: number | null;
  moneda_original: 'GYD' | 'CUP' | 'USD' | null;
  /** Card last-4; the render exposes only the last four digits. */
  tarjeta: string | null;
  celular: string | null;
  zelle_cuenta: string | null;
  zelle_nombre: string | null;
  /** Produced side only: where the amount came from (`customer`, `total`, ...). */
  monto_origen?: string | null;
}

/** A reading the customer's image provided; used when a case carries its own `lecturas`. */
export interface LecturaVisionCaso {
  wamid?: string | null;
  offset_s?: number;
  tipo?: string | null;
  numero_tarjeta?: string | null;
  celular?: string | null;
  celular_us?: string | null;
  correo?: string | null;
  nombre?: string | null;
  monto?: number | null;
  moneda?: string | null;
  datos?: unknown;
}

export interface ResultadoComparado {
  partes: ParteComparada[];
  numeros_recarga: string[];
  numeros_saldo: string[];
  dudas: Array<{ campo: string; candidatos: string[] }>;
  /**
   * Operation money. The expected side carries the historical deposit; the produced side
   * carries the render's total/sum/surplus. Only used when the case carries a deposit.
   */
  deposito_gyd?: number | null;
  total_gyd?: number | null;
  suma_partes_gyd?: number | null;
  sobrante_gyd?: number | null;
}

// Schema v1 is kept: the new part pair (monto_original/moneda_original) and the operation
// money fields are additive and nullable. validarCaso does not reject unknown/absent part
// fields, and the reader treats an absent pair as "not comparable", so no version bump.
export const CASO_SCHEMA = 'pedido-borrador/replay-caso/v1' as const;
// v2 adds reviewable per-case detail: comparison motives, expected vs produced parts, the
// ingest results, the draft state and counts. The case schema is unchanged.
export const INFORME_SCHEMA = 'pedido-borrador/replay-informe/v2' as const;
export const LLAVE_SCHEMA = 'pedido-borrador/replay-llave/v1' as const;

/** One customer event of a replayed burst: pseudonymised text, synthetic id, offset from the first event. */
export interface EventoReplay {
  id: string;
  tipo: string;
  contenido: string;
  wamid: string | null;
  offset_s: number;
}

export interface BurstReplay {
  offset_inicio_s: number;
  eventos: EventoReplay[];
  items: ItemReplay[];
}

/** A correction the customer made historically, replayed as an explicit edit after its burst. */
export interface EdicionGuionada {
  burst_index: number;
  ediciones: unknown;
  nota?: string | null;
}

/** One pseudonymised replay case. Only synthetic values and offsets leave the export step. */
export interface CasoReplay {
  schema: typeof CASO_SCHEMA;
  id: string;
  contacto: string;
  conversacion: string;
  tipo: string;
  clasificacion_historica: string;
  wrong_class?: string | null;
  burst: BurstReplay[];
  esperado: ResultadoComparado;
  deposito: { monto_gyd: number; burst_index: number } | null;
  ediciones_guionadas: EdicionGuionada[];
  /** Optional source readings; when absent the plan derives them from vision-origin items. */
  lecturas?: LecturaVisionCaso[];
  notas?: string | null;
}

export interface ContextoSeudonimo {
  idEvento: (valor: number | string | null | undefined) => string | null;
  idWamid: (valor: string | null | undefined) => string | null;
  t0: number;
}

const MOVIL_CU = /^(5\d{7}|63\d{6})$/;

function soloDigitos(valor: string | null | undefined): string {
  return String(valor ?? '').replace(/\D/g, '');
}

function normalizarTarjeta(valor: string | null | undefined): string {
  return soloDigitos(valor);
}

function normalizarCelular(valor: string | null | undefined): string {
  let d = soloDigitos(valor);
  if (d.length === 12 && d.indexOf('0053') === 0) d = d.slice(4);
  else if (d.length === 10 && d.indexOf('53') === 0) d = d.slice(2);
  return d;
}

function normalizarCuentaZelle(valor: string | null | undefined): string {
  const limpio = String(valor ?? '')
    .trim()
    .toLowerCase();
  if (limpio.indexOf('@') !== -1) return limpio;
  const d = soloDigitos(limpio);
  if (d.length === 11 && d[0] === '1') return d.slice(1);
  return d || limpio;
}

function normalizarNombre(valor: string | null | undefined): string {
  return String(valor ?? '')
    .trim()
    .replace(/\s+/g, ' ')
    .toLowerCase();
}

/** Normalised key used by the deterministic map. */
export function claveDeCampo(
  campo: CampoPseudonimo,
  valor: string | null | undefined
): string {
  switch (campo) {
    case 'tarjeta':
      return normalizarTarjeta(valor);
    case 'celular':
      return normalizarCelular(valor);
    case 'zelle_cuenta':
      return normalizarCuentaZelle(valor);
    case 'zelle_nombre':
      return normalizarNombre(valor);
  }
}

/** Synthetic value for the N-th distinct value of a category (1-based). */
export function formatearSeudonimo(
  campo: CampoPseudonimo,
  indice: number
): string {
  switch (campo) {
    case 'tarjeta':
      return `920000000000${String(indice).padStart(4, '0')}`;
    case 'celular':
      return `599000${String(indice).padStart(2, '0')}`;
    case 'zelle_cuenta':
      return `cliente${indice}@example.com`;
    case 'zelle_nombre':
      return `Nombre ${indice}`;
  }
}

function campoPorForma(
  valor: string | null | undefined
): CampoPseudonimo | null {
  const s = String(valor ?? '').trim();
  if (s.indexOf('@') !== -1) return 'zelle_cuenta';
  const d = soloDigitos(s);
  if (d.length === 16) return 'tarjeta';
  if (d.length === 8 && MOVIL_CU.test(d)) return 'celular';
  if (d.length === 10 || (d.length === 11 && d[0] === '1'))
    return 'zelle_cuenta';
  return null;
}

/**
 * Deterministic per-conversation pseudonymiser. One instance per conversation: the n-th distinct
 * value of a category gets `...NNNN` in order of first appearance.
 */
export class Pseudonimizador {
  private contadores: Record<CampoPseudonimo, number> = {
    tarjeta: 0,
    celular: 0,
    zelle_cuenta: 0,
    zelle_nombre: 0,
  };
  private mapa = new Map<string, string>();
  private ultimos4 = new Map<string, string>();

  seudonimo(campo: CampoPseudonimo, valor: string | null | undefined): string {
    const clave = claveDeCampo(campo, valor);
    const llave = `${campo}\u0000${clave}`;
    const existente = this.mapa.get(llave);
    if (existente !== undefined) return existente;

    this.contadores[campo] += 1;
    const seudonimo = formatearSeudonimo(campo, this.contadores[campo]);
    this.mapa.set(llave, seudonimo);

    if (campo === 'tarjeta') {
      const digitos = normalizarTarjeta(valor);
      if (digitos.length === 16) {
        const ult4 = digitos.slice(-4);
        if (!this.ultimos4.has(ult4))
          this.ultimos4.set(ult4, seudonimo.slice(-4));
      }
    }
    return seudonimo;
  }

  /** Pseudonymises a correction-hint value, whose category is only known by its shape. */
  seudonimoPorForma(valor: string | null | undefined): string {
    const campo = campoPorForma(valor);
    if (!campo) return String(valor ?? '');
    return this.seudonimo(campo, valor);
  }

  /** Maps an original card last-4 to the last-4 of its pseudonym (already mapped cards only). */
  seudonimizarUltimos4(ref: string | null | undefined): string | null {
    if (ref == null) return null;
    return this.ultimos4.get(String(ref)) ?? String(ref);
  }

  /** True when the value is already one of the synthetic shapes (never re-pseudonymise it). */
  esSintetico(valor: string | null | undefined): boolean {
    const s = String(valor ?? '').trim();
    return (
      /^920000000000\d{4}$/.test(s) ||
      /^599000\d{2}$/.test(s) ||
      /^cliente\d+@example\.com$/i.test(s) ||
      /^Nombre \d+$/.test(s)
    );
  }
}

function campoDeItem(item: ItemBorrador): CampoPseudonimo | null {
  switch (item.tipo) {
    case 'tarjeta':
    case 'celular':
    case 'zelle_cuenta':
    case 'zelle_nombre':
      return item.tipo;
    case 'correccion':
      return campoPorForma(item.valor);
    default:
      return null;
  }
}

function valorSeudonimizado(
  pseudo: Pseudonimizador,
  item: ItemBorrador
): string {
  const campo = campoDeItem(item);
  if (!campo) return item.valor;
  return pseudo.seudonimo(campo, item.valor);
}

function offsetSegundos(ts: string | null | undefined, t0: number): number {
  if (ts == null || ts === '') return 0;
  const ms = Date.parse(String(ts));
  if (Number.isNaN(ms)) return 0;
  return Math.round((ms - t0) / 1000);
}

/** Pseudonymises an item stream and turns absolute timestamps into offsets from `ctx.t0`. */
export function seudonimizarItems(
  items: ItemBorrador[],
  pseudo: Pseudonimizador,
  ctx: ContextoSeudonimo
): ItemReplay[] {
  return items.map((item) => ({
    evento_id: ctx.idEvento(item.evento_id),
    wamid: ctx.idWamid(item.wamid),
    offset_s: offsetSegundos(item.ts, ctx.t0),
    orden: item.orden,
    origen: item.origen,
    tipo: item.tipo,
    valor: valorSeudonimizado(pseudo, item),
    moneda: item.moneda,
    ref_ultimos4:
      item.tipo === 'correccion'
        ? pseudo.seudonimizarUltimos4(item.ref_ultimos4)
        : item.ref_ultimos4,
  }));
}

/**
 * Explicit replacement pairs for a case-wide `Sensibles` set. The category of a phone is
 * recovered from its shape (a Cuban mobile is a `celular`, a US number is a Zelle account),
 * because `Sensibles` groups both under `celulares`. Names are always `zelle_nombre`: the
 * only place a holder name is safe to surface.
 */
export function paresDeSensibles(sensibles: Sensibles): ParSensible[] {
  const pares: ParSensible[] = [];
  for (const valor of sensibles.tarjetas) {
    pares.push({ campo: 'tarjeta', valor });
  }
  for (const valor of sensibles.correos) {
    pares.push({ campo: 'zelle_cuenta', valor });
  }
  for (const valor of sensibles.celulares) {
    const d = normalizarCelular(valor) || soloDigitos(valor);
    const campo: CampoPseudonimo =
      d.length === 10 || (d.length === 11 && d[0] === '1')
        ? 'zelle_cuenta'
        : 'celular';
    pares.push({ campo, valor });
  }
  for (const valor of sensibles.nombres) {
    pares.push({ campo: 'zelle_nombre', valor });
  }
  return pares;
}

/** Distinct sensitive values found in the item stream, in order of first appearance. */
export function paresSensibles(items: ItemBorrador[]): ParSensible[] {
  const pares: ParSensible[] = [];
  const vistos = new Set<string>();
  for (const item of items) {
    const campo = campoDeItem(item);
    if (!campo) continue;
    const clave = `${campo}\u0000${claveDeCampo(campo, item.valor)}`;
    if (vistos.has(clave)) continue;
    vistos.add(clave);
    pares.push({ campo, valor: item.valor });
  }
  return pares;
}

function escaparRegex(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function patronDe(campo: CampoPseudonimo, valor: string): RegExp {
  if (campo === 'tarjeta') {
    const cuerpo = normalizarTarjeta(valor).split('').join('[\\s._-]*');
    return new RegExp(`(?<!\\d)${cuerpo}(?!\\d)`, 'g');
  }
  if (campo === 'celular') {
    const d = normalizarCelular(valor) || soloDigitos(valor);
    const cuerpo = d.split('').join('[\\s._-]*');
    return new RegExp(`(?<!\\d)(?:(?:0053|53)[\\s._-]*)?${cuerpo}(?!\\d)`, 'g');
  }
  if (campo === 'zelle_cuenta') {
    const clave = normalizarCuentaZelle(valor);
    if (clave.indexOf('@') !== -1) {
      return new RegExp(escaparRegex(clave), 'gi');
    }
    const cuerpo = clave.split('').join('[\\s()._-]*');
    return new RegExp(`(?<!\\d)(?:\\+?1[\\s()._-]*)?${cuerpo}(?!\\d)`, 'g');
  }
  // Escape each word first, then join with `\s+`; escaping the joined string would
  // turn the whitespace placeholder into a literal backslash-s and never match.
  const cuerpo = String(valor)
    .trim()
    .split(/\s+/)
    .map(escaparRegex)
    .join('\\s+');
  return new RegExp(cuerpo, 'gi');
}

function barrerRestos(texto: string, pseudo: Pseudonimizador): string {
  let s = texto;
  s = s.replace(/(?<!\d)((?:\d[ \t._-]*){15}\d)(?!\d)/g, (match) => {
    if (pseudo.esSintetico(match)) return match;
    const d = soloDigitos(match);
    return d.length === 16 ? pseudo.seudonimo('tarjeta', d) : match;
  });
  s = s.replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, (match) =>
    pseudo.esSintetico(match) ? match : pseudo.seudonimo('zelle_cuenta', match)
  );
  s = s.replace(
    /(?<!\d)(?:\+?1[ \t().-]*)?((?:\d[ \t().-]*){9}\d)(?!\d)/g,
    (match) => {
      if (pseudo.esSintetico(match)) return match;
      const d = soloDigitos(match);
      if (d.length === 10 || (d.length === 11 && d[0] === '1')) {
        return pseudo.seudonimo('zelle_cuenta', d);
      }
      return match;
    }
  );
  s = s.replace(
    /(?<!\d)(?:(?:0053|53)[\s._-]*)?((?:5\d{7}|63\d{6}))(?!\d)/g,
    (match) => {
      if (pseudo.esSintetico(match)) return match;
      const d = normalizarCelular(match);
      return MOVIL_CU.test(d) ? pseudo.seudonimo('celular', d) : match;
    }
  );
  return s;
}

/** Replaces every extracted sensitive value in a free-text field, then sweeps leftovers. */
export function pseudonimizarTexto(
  texto: string,
  pseudo: Pseudonimizador,
  pares: ParSensible[]
): string {
  let salida = String(texto ?? '');
  const ordenados = pares
    .slice()
    .sort((a, b) => String(b.valor).length - String(a.valor).length);
  for (const par of ordenados) {
    const patron = patronDe(par.campo, par.valor);
    salida = salida.replace(patron, () =>
      pseudo.seudonimo(par.campo, par.valor)
    );
  }
  return barrerRestos(salida, pseudo);
}

export interface DestinatarioSensible {
  card_number?: string | null;
  phone?: string | null;
  zelle_account?: string | null;
  nombre?: string | null;
}

/** Collects every raw sensitive value that must not survive in an output file. */
export function recolectarSensibles(
  items: ItemBorrador[],
  destinatarios: DestinatarioSensible[] = []
): Sensibles {
  const sensibles: Sensibles = {
    tarjetas: [],
    celulares: [],
    correos: [],
    nombres: [],
  };
  const vistos = new Set<string>();

  const agregar = (
    campo: 'tarjetas' | 'celulares' | 'correos' | 'nombres',
    valor: string | null | undefined
  ) => {
    const v = String(valor ?? '').trim();
    if (!v) return;
    const clave = `${campo}\u0000${v}`;
    if (vistos.has(clave)) return;
    vistos.add(clave);
    sensibles[campo].push(v);
  };

  for (const item of items) {
    const campo = campoDeItem(item);
    if (!campo) continue;
    if (campo === 'tarjeta') agregar('tarjetas', item.valor);
    else if (campo === 'celular') agregar('celulares', item.valor);
    else if (campo === 'zelle_cuenta') {
      agregar(
        String(item.valor).indexOf('@') !== -1 ? 'correos' : 'celulares',
        item.valor
      );
    } else agregar('nombres', item.valor);
  }

  for (const d of destinatarios) {
    agregar('tarjetas', d.card_number);
    agregar('celulares', d.phone);
    if (d.zelle_account != null) {
      agregar(
        String(d.zelle_account).indexOf('@') !== -1 ? 'correos' : 'celulares',
        d.zelle_account
      );
    }
    agregar('nombres', d.nombre);
  }
  return sensibles;
}

function contieneFuga(
  campo: CampoPseudonimo | 'correo' | 'nombre',
  valor: string,
  contenido: string
): boolean {
  if (campo === 'tarjeta') {
    const d = soloDigitos(valor);
    if (d.length < 12) return false;
    const cuerpo = d.split('').join('[\\s._-]*');
    return new RegExp(`(?<!\\d)${cuerpo}(?!\\d)`).test(contenido);
  }
  if (campo === 'celular') {
    const d = normalizarCelular(valor) || soloDigitos(valor);
    if (!d) return false;
    const cuerpo = d.split('').join('[\\s._-]*');
    return (
      new RegExp(`(?<!\\d)(?:(?:0053|53)[\\s._-]*)?${cuerpo}(?!\\d)`).test(
        contenido
      ) || contenido.includes(String(valor))
    );
  }
  if (campo === 'correo') {
    return contenido.toLowerCase().includes(String(valor).trim().toLowerCase());
  }
  const norm = (s: string) => s.toLowerCase().replace(/\s+/g, ' ').trim();
  return norm(contenido).includes(norm(String(valor)));
}

/** Throws listing every raw value that survived in an output file. */
export function verificarSinFugas(
  sensibles: Sensibles,
  contenidos: ContenidoArchivo[]
): void {
  const fugas: Array<{ archivo: string; campo: string }> = [];
  const revisar = (
    campo: CampoPseudonimo | 'correo' | 'nombre',
    etiqueta: string,
    valores: string[]
  ) => {
    for (const archivo of contenidos) {
      for (const valor of valores) {
        if (contieneFuga(campo, valor, archivo.contenido)) {
          fugas.push({ archivo: archivo.archivo, campo: etiqueta });
        }
      }
    }
  };
  revisar('tarjeta', 'tarjeta', sensibles.tarjetas);
  revisar('celular', 'celular', sensibles.celulares);
  revisar('correo', 'zelle', sensibles.correos);
  revisar('nombre', 'nombre', sensibles.nombres);
  if (fugas.length > 0) {
    const detalle = fugas.map((f) => `${f.campo} en ${f.archivo}`).join(', ');
    throw new Error(`fuga de datos crudos: ${detalle}`);
  }
}

function numeroIgual(a: number | null, b: number | null): boolean {
  if (a == null && b == null) return true;
  if (a == null || b == null) return false;
  return Number(a) === Number(b);
}

function formatoMonto(valor: number | null): string {
  return valor == null ? 'null' : String(valor);
}

function mismaParteBase(a: ParteComparada, b: ParteComparada): boolean {
  return (
    a.servicio === b.servicio &&
    a.tarjeta === b.tarjeta &&
    a.celular === b.celular &&
    a.zelle_cuenta === b.zelle_cuenta &&
    // A null expected holder name means the customer's name is not asserted; the part is then
    // compared on the account and amount only, exactly like a null expected original pair.
    (a.zelle_nombre == null || a.zelle_nombre === b.zelle_nombre)
  );
}

function mismaParte(a: ParteComparada, b: ParteComparada): boolean {
  if (!mismaParteBase(a, b)) return false;
  // Per-part GYD is never compared. When the historical side has an original amount, the
  // produced side must carry it too; when the historical side has none (recarga/saldo), the
  // part falls back to the base fields.
  if (a.monto_original == null) return true;
  if (b.monto_original == null) return false;
  return (
    numeroIgual(a.monto_original, b.monto_original) &&
    a.moneda_original === b.moneda_original
  );
}

function coincideExacto(
  esperado: ResultadoComparado,
  real: ResultadoComparado
): boolean {
  if (esperado.partes.length !== real.partes.length) return false;
  const usados = new Set<number>();
  for (const pe of esperado.partes) {
    let encontrada = -1;
    for (let i = 0; i < real.partes.length; i += 1) {
      if (usados.has(i)) continue;
      if (mismaParte(pe, real.partes[i])) {
        encontrada = i;
        break;
      }
    }
    if (encontrada === -1) return false;
    usados.add(encontrada);
  }
  return (
    igualConjunto(esperado.numeros_recarga, real.numeros_recarga) &&
    igualConjunto(esperado.numeros_saldo, real.numeros_saldo)
  );
}

function igualConjunto(a: string[], b: string[]): boolean {
  if (a.length !== b.length) return false;
  const sa = a.slice().sort();
  const sb = b.slice().sort();
  return sa.every((v, i) => v === sb[i]);
}

interface DatoPlano {
  campo: string;
  valor: string;
}

function datosDeResultado(r: ResultadoComparado): DatoPlano[] {
  const datos: DatoPlano[] = [];
  for (const p of r.partes) {
    if (p.tarjeta != null) datos.push({ campo: 'tarjeta', valor: p.tarjeta });
    if (p.celular != null) datos.push({ campo: 'celular', valor: p.celular });
    if (p.zelle_cuenta != null)
      datos.push({ campo: 'zelle_cuenta', valor: p.zelle_cuenta });
    if (p.zelle_nombre != null)
      datos.push({ campo: 'zelle_nombre', valor: p.zelle_nombre });
    if (p.servicio != null) {
      datos.push({ campo: 'servicio', valor: p.servicio });
    }
  }
  for (const n of r.numeros_recarga)
    datos.push({ campo: 'numero_recarga', valor: n });
  for (const n of r.numeros_saldo)
    datos.push({ campo: 'numero_saldo', valor: n });
  return datos;
}

function claveDato(d: DatoPlano): string {
  return `${d.campo}\u0000${d.valor}`;
}

/** Expected original amounts whose produced counterpart carries none. */
function montosFaltantes(
  esperado: ResultadoComparado,
  real: ResultadoComparado
): DatoPlano[] {
  const faltantes: DatoPlano[] = [];
  const usados = new Set<number>();
  for (const pe of esperado.partes) {
    if (pe.monto_original == null) continue;
    let indice = -1;
    for (let i = 0; i < real.partes.length; i += 1) {
      if (usados.has(i)) continue;
      if (mismaParteBase(pe, real.partes[i])) {
        indice = i;
        break;
      }
    }
    if (indice === -1) continue;
    usados.add(indice);
    if (real.partes[indice].monto_original == null) {
      faltantes.push({ campo: 'monto', valor: String(pe.monto_original) });
    }
  }
  return faltantes;
}

function montoDudoso(d: DatoPlano, real: ResultadoComparado): boolean {
  return real.dudas.some(
    (duda) => duda.campo === 'monto' && duda.candidatos.includes(d.valor)
  );
}

interface MotivosOperacion {
  standalone: string[];
  consecuencia: string[];
}

/** Operation-level money: the total must equal the deposit and no surplus remains. */
function motivosOperacion(
  esperado: ResultadoComparado,
  real: ResultadoComparado
): MotivosOperacion {
  const deposito = esperado.deposito_gyd ?? null;
  if (deposito == null) return { standalone: [], consecuencia: [] };
  const motivos: string[] = [];
  // The draft's total is optional: it is only set when the customer or the agent states it.
  // A null total is not a mismatch; the deposit is already enforced by the parts' sum and the
  // zero-surplus check. A stated total still has to equal the deposit.
  const total = real.total_gyd ?? null;
  if (total != null && !numeroIgual(total, deposito)) {
    motivos.push(
      `total del envio ${formatoMonto(total)} GYD != deposito historico ${formatoMonto(deposito)} GYD`
    );
  }
  const sobrante = real.sobrante_gyd ?? 0;
  if (!numeroIgual(sobrante, 0)) {
    motivos.push(`sobrante ${formatoMonto(sobrante)} GYD != 0`);
  }
  const suma = real.partes.reduce((acc, p) => acc + (p.monto_gyd ?? 0), 0);
  if (!numeroIgual(suma, deposito)) {
    motivos.push(
      `suma de partes ${formatoMonto(suma)} GYD != deposito ${formatoMonto(deposito)} GYD`
    );
  }
  if (motivos.length === 0) return { standalone: [], consecuencia: [] };
  // A missing part amount that the draft named as doubtful makes these consequences, not
  // standalone mismatches. Anything else stays a standalone WRONG.
  const faltantes = montosFaltantes(esperado, real);
  const consecuencia =
    faltantes.length > 0 && faltantes.every((d) => montoDudoso(d, real));
  return consecuencia
    ? { standalone: [], consecuencia: motivos }
    : { standalone: motivos, consecuencia: [] };
}

type CampoIdentidad = 'tarjeta' | 'celular' | 'zelle_cuenta';

interface IdentidadParte {
  campo: CampoIdentidad;
  valor: string;
}

/** The part's own identity: card last-4, else phone, else Zelle account. */
function identidadDe(parte: ParteComparada): IdentidadParte | null {
  if (parte.tarjeta != null) return { campo: 'tarjeta', valor: parte.tarjeta };
  if (parte.celular != null) return { campo: 'celular', valor: parte.celular };
  if (parte.zelle_cuenta != null) {
    return { campo: 'zelle_cuenta', valor: parte.zelle_cuenta };
  }
  return null;
}

/**
 * Customer's split: match expected and produced parts by identity, then compare every field of
 * the matched pair. A missing produced value stays on the missing-datum path (which can be ASKS);
 * a produced value that differs from the expected one is a part mismatch and must be named.
 */
function motivosPartes(
  esperado: ResultadoComparado,
  real: ResultadoComparado
): string[] {
  const motivos: string[] = [];
  const usados = new Set<number>();
  for (const pe of esperado.partes) {
    const etiqueta = `parte ${pe.posicion}`;
    const identidad = identidadDe(pe);
    let indice = -1;
    if (identidad != null) {
      for (let i = 0; i < real.partes.length; i += 1) {
        if (usados.has(i)) continue;
        if (real.partes[i][identidad.campo] === identidad.valor) {
          indice = i;
          break;
        }
      }
    } else {
      indice = real.partes.findIndex(
        (pr, i) =>
          !usados.has(i) &&
          pr.servicio === pe.servicio &&
          pr.posicion === pe.posicion
      );
      if (indice === -1) {
        indice = real.partes.findIndex(
          (pr, i) => !usados.has(i) && pr.servicio === pe.servicio
        );
      }
    }

    if (indice === -1) {
      if (identidad != null) {
        motivos.push(
          `${etiqueta}: identidad ${identidad.campo} ${identidad.valor} no aparece en lo producido`
        );
      } else {
        motivos.push(
          `${etiqueta}: servicio ${pe.servicio ?? '?'} no aparece en lo producido`
        );
      }
      if (pe.monto_original != null) {
        const parecido = real.partes.findIndex(
          (pr, i) => !usados.has(i) && pr.servicio === pe.servicio
        );
        if (parecido !== -1) {
          const pr = real.partes[parecido];
          motivos.push(
            `parte ${pe.posicion}: monto_original esperado ${formatoMonto(pe.monto_original)} ${pe.moneda_original ?? '?'}, producido ${formatoMonto(pr.monto_original)} ${pr.moneda_original ?? '?'}`
          );
        } else {
          motivos.push(
            `parte ${pe.posicion}: monto_original esperado ${formatoMonto(pe.monto_original)} ${pe.moneda_original ?? '?'}, producido null`
          );
        }
      }
      continue;
    }

    usados.add(indice);
    const pr = real.partes[indice];
    const campos: Array<keyof ParteComparada> = [
      'servicio',
      'tarjeta',
      'celular',
      'zelle_cuenta',
      'zelle_nombre',
    ];
    for (const campo of campos) {
      const ve = pe[campo];
      const vr = pr[campo];
      if (ve == null || vr == null) continue;
      if (String(ve) !== String(vr)) {
        motivos.push(
          `${etiqueta}: ${campo} esperado ${String(ve)}, producido ${String(vr)}`
        );
      }
    }
    if (pe.monto_original != null && pr.monto_original != null) {
      if (
        !numeroIgual(pe.monto_original, pr.monto_original) ||
        pe.moneda_original !== pr.moneda_original
      ) {
        motivos.push(
          `${etiqueta}: monto_original esperado ${formatoMonto(pe.monto_original)} ${pe.moneda_original ?? '?'}, producido ${formatoMonto(pr.monto_original)} ${pr.moneda_original ?? '?'}`
        );
      }
    }
  }
  return motivos;
}

export interface ComparacionCaso {
  clasificacion: Clasificacion;
  motivos: string[];
}

/**
 * Never returns ASKS as a way to hide a real bug:
 * - RIGHT requires the customer's split (service, card -> phone, Zelle, original amount and
 *   currency when both sides carry it), the number lists, the operation total and zero surplus;
 * - WRONG on any part mismatch, total/surplus mismatch, or unexpected datum;
 * - ASKS only when every expected datum that is missing is named by a doubtful item.
 */
export function compararCaso(
  esperado: ResultadoComparado,
  real: ResultadoComparado
): ComparacionCaso {
  const operacion = motivosOperacion(esperado, real);
  const partes = motivosPartes(esperado, real);
  if (operacion.standalone.length > 0 || partes.length > 0) {
    return {
      clasificacion: 'WRONG',
      motivos: [...operacion.standalone, ...partes],
    };
  }
  if (coincideExacto(esperado, real)) {
    return operacion.consecuencia.length > 0
      ? { clasificacion: 'WRONG', motivos: operacion.consecuencia }
      : { clasificacion: 'RIGHT', motivos: [] };
  }

  const esperados = datosDeResultado(esperado);
  const reales = datosDeResultado(real);
  const realesClave = new Set(reales.map(claveDato));
  const esperadosClave = new Set(esperados.map(claveDato));

  const faltan = esperados.filter((d) => !realesClave.has(claveDato(d)));
  const sobran = reales.filter((d) => !esperadosClave.has(claveDato(d)));
  const faltantesMontos = montosFaltantes(esperado, real);

  if (sobran.length > 0) {
    return {
      clasificacion: 'WRONG',
      motivos: [
        ...operacion.consecuencia,
        ...sobran.map((d) => `dato inesperado: ${d.campo} ${d.valor}`),
      ],
    };
  }
  const motivosFaltantes = [
    ...faltan.map((d) => `falta: ${d.campo} ${d.valor}`),
    ...faltantesMontos.map((d) => `falta: ${d.campo} ${d.valor}`),
  ];
  if (faltan.length === 0 && faltantesMontos.length === 0) {
    return {
      clasificacion: 'WRONG',
      motivos: [...operacion.consecuencia, 'las partes no coinciden'],
    };
  }
  const asks =
    faltan.every((d) =>
      real.dudas.some(
        (duda) => duda.campo === d.campo && duda.candidatos.includes(d.valor)
      )
    ) && faltantesMontos.every((d) => montoDudoso(d, real));
  return {
    clasificacion: asks ? 'ASKS' : 'WRONG',
    motivos: [...operacion.consecuencia, ...motivosFaltantes],
  };
}

export function clasificarCaso(
  esperado: ResultadoComparado,
  real: ResultadoComparado
): Clasificacion {
  return compararCaso(esperado, real).clasificacion;
}
