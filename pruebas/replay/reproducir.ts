// Staging replay step of the historical replay harness (WU15.3).
//
// For each pseudonymised case it builds an ordered plan:
//   1. a `PRUEBA replay` contact and conversation (synthetic ids from the case),
//   2. the conversation added to `pedido_borrador_canario` so the mode resolves to `activo`,
//   3. the verified-deposit fixture at its original burst position,
//   4. the synthetic `session_events` of every burst, then one `cerebro_borrador_ingerir` call per
//      original burst,
//   5. the corrections the customer made historically, as scripted `cerebro_borrador_editar` calls,
//   6. a classification report and an unconditional cleanup of every replay row.
//
// The pure plan, mapping, report and guards are unit-tested with a fake executor. The CLI runs
// through `crearEjecutorStaging`, which is staging-only (project-ref guard, `.env.staging`) and
// binds every parameter as a psql variable, never as SQL text.
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

import {
  CASO_SCHEMA,
  INFORME_SCHEMA,
  compararCaso,
  type CasoReplay,
  type Clasificacion,
  type ItemReplay,
  type LecturaVisionCaso,
  type ParteComparada,
  type ResultadoComparado,
} from './comparar';
import { validarCaso } from './exportar';

export type { CasoReplay } from './comparar';

// --- staging SQL (parameterised; the executor binds the values) -------------------------------

export const SQL_CONTACTO = `INSERT INTO contacts (id, user_id, phone, name, account_id)
SELECT $1::uuid, p.user_id, $2, $3, p.account_id
  FROM profiles p JOIN whatsapp_config w ON w.account_id = p.account_id
 ORDER BY (p.account_role = 'owner') DESC LIMIT 1`;

export const SQL_CONVERSACION = `INSERT INTO conversations (id, user_id, contact_id, account_id, status, ai_autoreply_disabled)
SELECT $1::uuid, c.user_id, c.id, c.account_id, 'open', true
  FROM contacts c WHERE c.id = $2::uuid`;

export const SQL_CANARIO_ALTA = `INSERT INTO cerebro_config (clave, valor)
VALUES ('pedido_borrador_canario', $1)
ON CONFLICT (clave) DO UPDATE
SET valor = CASE WHEN cerebro_config.valor = '' THEN EXCLUDED.valor
                 ELSE cerebro_config.valor || ',' || EXCLUDED.valor END`;

export const SQL_CANARIO_BAJA = `UPDATE cerebro_config
SET valor = btrim(regexp_replace(',' || valor || ',', ',' || $1 || ',', ',', 'g'), ',')
WHERE clave = 'pedido_borrador_canario'`;

export const SQL_EVENTO = `INSERT INTO session_events
  (id, conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at, procesado)
VALUES ($1::bigint, $2::uuid, $3, $4, $5, $6, $7::timestamptz, true)`;

/**
 * The source reading a vision-origin item needs for provenance (`439a` rejects an item whose
 * `cerebro_lecturas_vision` row is absent). One row per vision item, derived from the case.
 */
export const SQL_VISION = `INSERT INTO cerebro_lecturas_vision
  (conversation_id, execution_id, wamid, creado, tipo, numero_tarjeta, celular, celular_us,
   correo, nombre, monto, moneda, datos)
VALUES ($1::uuid, $2, $3, $4::timestamptz, $5, $6, $7, $8, $9, $10, $11::numeric, $12, $13::jsonb)`;

export const SQL_OPERACION_DEPOSITO = `INSERT INTO remittance_operations
  (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
   source_currency, quoted_source_amount)
SELECT $1::uuid, c.account_id, $2::uuid, c.id, 'deposit_received',
       CASE WHEN $3 IN ('cuban_card','clasica','tropical','zelle','efectivo_usd')
            THEN 'remesa' ELSE $3 END,
       CASE WHEN $3 IN ('cuban_card','clasica','tropical','zelle','efectivo_usd')
            THEN $3 ELSE NULL END,
       'GYD', $4::numeric
  FROM conversations c WHERE c.id = $2::uuid`;

export const SQL_DEPOSITO = `INSERT INTO depositos_mmg
  (trans_id, monto, moneda, titular, asunto, recibido_en, operation_id, consumido_en)
VALUES ($1, $2::numeric, 'GYD', 'PRUEBA replay', 'PRUEBA replay', $3::timestamptz, $4::uuid, $3::timestamptz)`;

export const SQL_INGESTA = `SELECT cerebro_borrador_ingerir($1::uuid, $2::jsonb, $3) AS borrador`;

export const SQL_EDICION = `SELECT cerebro_borrador_editar($1::uuid, $2::jsonb, $3) AS resultado`;

export const SQL_ESTADO_FINAL = `SELECT
  cerebro_borrador_ver($1::uuid) AS render,
  (SELECT count(*)::int FROM cerebro_borrador_evento
    WHERE conversation_id = $1::uuid AND tipo = 'failure') AS fallos,
  COALESCE((
    SELECT jsonb_agg(jsonb_build_object('servicio', p.servicio, 'campo', d.campo, 'valor', d.valor))
      FROM cerebro_borrador_dato d
      JOIN cerebro_borrador_parte p ON p.id = d.parte_id
     WHERE d.borrador_id = (
             SELECT id FROM cerebro_borrador
              WHERE conversation_id = $1::uuid AND estado = 'open'
              ORDER BY creado_at DESC LIMIT 1)
       AND d.reemplazado_en IS NULL
       AND d.campo IN ('numero_recarga', 'celular')
  ), '[]'::jsonb) AS datos,
  COALESCE((
    SELECT jsonb_agg(jsonb_build_object('campo', d.campo, 'valor', d.valor, 'candidatos', d.candidatos))
      FROM cerebro_borrador_dato d
     WHERE d.borrador_id = (
             SELECT id FROM cerebro_borrador
              WHERE conversation_id = $1::uuid AND estado = 'open'
              ORDER BY creado_at DESC LIMIT 1)
       AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
  ), '[]'::jsonb) AS dudas,
  COALESCE((
    SELECT jsonb_agg(jsonb_build_object('tipo', e.tipo, 'resultado', e.resultado) ORDER BY e.id)
      FROM cerebro_borrador_evento e
     WHERE e.conversation_id = $1::uuid
       AND e.tipo IN ('failure', 'signal', 'ingest', 'edit')
  ), '[]'::jsonb) AS eventos,
  COALESCE((
    SELECT jsonb_agg(jsonb_build_object('n', p.posicion, 'servicio', p.servicio, 'monto_origen', p.monto_origen) ORDER BY p.posicion)
      FROM cerebro_borrador_parte p
      JOIN cerebro_borrador b ON b.id = p.borrador_id
     WHERE b.conversation_id = $1::uuid AND p.estado = 'active'
  ), '[]'::jsonb) AS partes_origen`;

/** Cleanup statements, always run in a `finally`. Each receives (conversation, contact). */
export const SQL_LIMPIEZA: string[] = [
  `DELETE FROM cerebro_borrador_evento WHERE conversation_id = $1::uuid`,
  `DELETE FROM cerebro_borrador WHERE conversation_id = $1::uuid`,
  `DELETE FROM remittance_beneficiaries
    WHERE operation_id IN (SELECT id FROM remittance_operations WHERE conversation_id = $1::uuid)`,
  `DELETE FROM depositos_mmg
    WHERE asunto = 'PRUEBA replay'
      AND operation_id IN (SELECT id FROM remittance_operations WHERE conversation_id = $1::uuid)`,
  `DELETE FROM remittance_operations WHERE conversation_id = $1::uuid`,
  `DELETE FROM session_events WHERE conversation_id = $1::uuid`,
  `DELETE FROM messages WHERE conversation_id = $1::uuid`,
  `DELETE FROM cerebro_servicio_resuelto WHERE conversation_id = $1::uuid`,
  `DELETE FROM cerebro_reparto_planeado WHERE conversation_id = $1::uuid`,
  `DELETE FROM cerebro_lecturas_vision WHERE conversation_id = $1::uuid`,
  `DELETE FROM conversations WHERE id = $1::uuid`,
  `DELETE FROM contacts WHERE id = $2::uuid`,
];

/** The cleanup surfaces the gate proves zero after every case. */
export const TABLAS_LIMPIEZA = [
  'cerebro_borrador',
  'cerebro_borrador_parte',
  'cerebro_borrador_dato',
  'cerebro_borrador_evento',
  'session_events',
  'messages',
  'conversations',
  'contacts',
  'remittance_operations',
  'remittance_beneficiaries',
  'depositos_mmg',
  'cerebro_lecturas_vision',
] as const;

export type TablaLimpieza = (typeof TABLAS_LIMPIEZA)[number];

/** Per-case cleanup proof; runs after the cleanup statements. */
export const SQL_LIMPIEZA_ESTADO = `SELECT 'cerebro_borrador' AS tabla, count(*)::int AS n FROM cerebro_borrador WHERE conversation_id = $1::uuid
UNION ALL SELECT 'cerebro_borrador_parte', count(*)::int FROM cerebro_borrador_parte p
  JOIN cerebro_borrador b ON b.id = p.borrador_id WHERE b.conversation_id = $1::uuid
UNION ALL SELECT 'cerebro_borrador_dato', count(*)::int FROM cerebro_borrador_dato d
  JOIN cerebro_borrador b ON b.id = d.borrador_id WHERE b.conversation_id = $1::uuid
UNION ALL SELECT 'cerebro_borrador_evento', count(*)::int FROM cerebro_borrador_evento WHERE conversation_id = $1::uuid
UNION ALL SELECT 'session_events', count(*)::int FROM session_events WHERE conversation_id = $1::uuid
UNION ALL SELECT 'messages', count(*)::int FROM messages WHERE conversation_id = $1::uuid
UNION ALL SELECT 'conversations', count(*)::int FROM conversations WHERE id = $1::uuid
UNION ALL SELECT 'contacts', count(*)::int FROM contacts WHERE id = $2::uuid
UNION ALL SELECT 'remittance_operations', count(*)::int FROM remittance_operations WHERE conversation_id = $1::uuid
UNION ALL SELECT 'remittance_beneficiaries', count(*)::int FROM remittance_beneficiaries b
  JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = $1::uuid
UNION ALL SELECT 'depositos_mmg', count(*)::int FROM depositos_mmg d
  JOIN remittance_operations o ON o.id = d.operation_id WHERE o.conversation_id = $1::uuid
UNION ALL SELECT 'cerebro_lecturas_vision', count(*)::int FROM cerebro_lecturas_vision
  WHERE conversation_id = $1::uuid`;

/** The canary row is removed by the cleanup; an empty string is the restored state. */
export const SQL_CANARIO_ESTADO = `SELECT valor FROM cerebro_config WHERE clave = 'pedido_borrador_canario'`;

export interface EjecutorSql {
  consultar<T = Record<string, unknown>>(
    sql: string,
    parametros?: unknown[]
  ): Promise<T[]>;
}

// --- staging executor (same access path as infra/db/lib-migracion.sh) -------------------------

/** Only this Supabase project may be touched by the replay. */
export const STAGING_PROJECT_REF = 'kolppplawzdsjfydwejr';
export const PRODUCTION_PROJECT_REF = 'hqztotshnlzaiziwjyzh';

/** Fail closed unless the URL is the staging project. */
export function validarUrlStaging(url: string): void {
  if (!url || url.includes(PRODUCTION_PROJECT_REF)) {
    throw new Error(
      'reproducir: la URL resuelve a produccion; la corrida se detiene'
    );
  }
  if (!url.includes(STAGING_PROJECT_REF)) {
    throw new Error(
      'reproducir: la URL no es el proyecto de staging esperado; la corrida se detiene'
    );
  }
}

export type EjecutorProceso = (
  args: string[],
  stdin: string,
  opciones: { cwd: string }
) => Promise<{ stdout: string; stderr: string; code: number }>;

export interface OpcionesEjecutorStaging {
  cwd?: string;
  envFile?: string;
  /** Test override; the CLI reads CRM_STAGING_DATABASE_URL from `.env.staging`. */
  url?: string;
  ejecutarProceso?: EjecutorProceso;
}

const RAIZ_REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');

function leerUrlStaging(cwd: string, envFile: string): string {
  let texto: string;
  try {
    texto = readFileSync(join(cwd, envFile), 'utf8');
  } catch {
    throw new Error(
      `reproducir: falta ${envFile} en la raiz del repo (CRM_STAGING_DATABASE_URL)`
    );
  }
  for (const linea of texto.split(/\r?\n/)) {
    if (linea.startsWith('CRM_STAGING_DATABASE_URL=')) {
      return linea
        .slice('CRM_STAGING_DATABASE_URL='.length)
        .trim()
        .replace(/^["']|["']$/g, '');
    }
  }
  throw new Error(`reproducir: falta CRM_STAGING_DATABASE_URL en ${envFile}`);
}

function ejecutarDocker(
  args: string[],
  stdin: string,
  opciones: { cwd: string }
): Promise<{ stdout: string; stderr: string; code: number }> {
  return new Promise((resolvePromise, rejectPromise) => {
    const hijo = spawn('docker', args, {
      cwd: opciones.cwd,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    hijo.stdout.on('data', (dato) => {
      stdout += String(dato);
    });
    hijo.stderr.on('data', (dato) => {
      stderr += String(dato);
    });
    hijo.on('error', rejectPromise);
    hijo.on('close', (code) => {
      resolvePromise({ stdout, stderr, code: code ?? 1 });
    });
    hijo.stdin.write(stdin);
    hijo.stdin.end();
  });
}

function textoParametro(valor: unknown): string {
  if (valor == null) return '';
  if (typeof valor === 'string') return valor;
  if (typeof valor === 'number' || typeof valor === 'boolean') {
    return String(valor);
  }
  return JSON.stringify(valor);
}

function esConsulta(sql: string): boolean {
  const s = sql.trimStart().toLowerCase();
  return s.startsWith('select') || s.startsWith('with');
}

/**
 * Values never enter the SQL text: `$N` becomes `NULLIF(:'pN','')`, a psql variable
 * quoted as a SQL literal, and the raw value travels as a separate `pN=...` argv element.
 */
export function construirSql(
  sql: string,
  parametros: unknown[]
): { texto: string; variables: string[] } {
  const transformado = sql
    .replace(/\$(\d+)/g, (_todo: string, n: string) => `NULLIF(:'p${n}','')`)
    .trim()
    .replace(/;+$/, '');
  const variables = parametros.map(
    (valor, indice) => `p${indice + 1}=${textoParametro(valor)}`
  );
  const texto = esConsulta(sql)
    ? `SELECT coalesce(json_agg(row_to_json(q)), '[]'::json)::text FROM (${transformado}) q;`
    : `${transformado};`;
  return { texto, variables };
}

export function construirArgs(variables: string[], envFile: string): string[] {
  const script = [
    'exec psql -X -q -A -t "$CRM_STAGING_DATABASE_URL" -v ON_ERROR_STOP=1',
    // Explicit ${N}: the shell parses a bare $10 as ${1}0, so from the tenth placeholder the
    // variable would never be defined (the vision insert with 13 parameters hit this).
    ...variables.map((_valor, indice) => `-v "\${${indice + 1}}"`),
    '-f -',
  ].join(' ');
  return [
    'run',
    '--rm',
    '--network',
    'host',
    '-i',
    '--env-file',
    envFile,
    'postgres:17',
    'sh',
    '-c',
    script,
    'sh',
    ...variables,
  ];
}

/**
 * SQL executor bound to staging: the `.env.staging` URL, the repo's own `postgres:17`
 * Docker access path, and safe psql-variable parameter binding. No live connection is
 * opened until `consultar` runs.
 */
export function crearEjecutorStaging(
  opciones: OpcionesEjecutorStaging = {}
): EjecutorSql {
  const cwd = opciones.cwd ?? RAIZ_REPO;
  const envFile = opciones.envFile ?? '.env.staging';
  const url = opciones.url ?? leerUrlStaging(cwd, envFile);
  validarUrlStaging(url);
  const ejecutar = opciones.ejecutarProceso ?? ejecutarDocker;

  return {
    async consultar<T = Record<string, unknown>>(
      sql: string,
      parametros: unknown[] = []
    ): Promise<T[]> {
      const { texto, variables } = construirSql(sql, parametros);
      const args = construirArgs(variables, envFile);
      const { stdout, stderr, code } = await ejecutar(args, texto, { cwd });
      if (code !== 0) {
        throw new Error(
          `reproducir: psql staging fallo (exit ${code}): ${stderr.trim().slice(0, 2000)}`
        );
      }
      if (!esConsulta(sql)) return [];
      const limpio = stdout.trim();
      if (limpio === '') return [];
      return JSON.parse(limpio) as T[];
    },
  };
}

export type TipoPasoReplay =
  | 'contacto'
  | 'conversacion'
  | 'canario'
  | 'evento'
  | 'vision'
  | 'deposito'
  | 'ingesta'
  | 'edicion'
  | 'limpieza';

export interface PasoReplay {
  tipo: TipoPasoReplay;
  descripcion: string;
  sql: string;
  parametros: unknown[];
}

export interface TimelineCaso {
  /** Original span of the case, in seconds. */
  max_offset_s: number;
  /** Compressed span actually placed in the past, in seconds. */
  span_s: number;
  /** 1 when the case fits; smaller when the timeline was compressed. */
  factor: number;
  /** Provenance window the plan targets (23 h, inside the 24 h rule). */
  ventana_s: number;
}

export interface PlanCaso {
  caso: CasoReplay;
  pasos: PasoReplay[];
  limpieza: PasoReplay[];
  timeline: TimelineCaso;
}

function uuidDeterminista(texto: string): string {
  const h = createHash('sha1').update(texto).digest('hex');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-8${h.slice(17, 20)}-${h.slice(20, 32)}`;
}

/**
 * Maps a synthetic event id to a deterministic negative bigint, so `session_events.id` and
 * the ingest items (`evento_id bigint`) reference the same row. Production ids are positive,
 * so there is no collision, and the cleanup removes the replay rows.
 */
export function idEventoBigint(
  syntheticId: string | null | undefined
): string | null {
  if (syntheticId == null || syntheticId === '') return null;
  const hex = createHash('sha1').update(String(syntheticId)).digest('hex');
  const valor = BigInt(`0x${hex.slice(0, 15)}`);
  return `-${valor.toString()}`;
}

function digitosDeterministas(texto: string, largo: number): string {
  const h = createHash('sha1').update(texto).digest('hex');
  let salida = '';
  let i = 0;
  while (salida.length < largo) {
    const byte = parseInt(h.slice((i * 2) % 40, ((i * 2) % 40) + 2), 16);
    salida += String(byte).padStart(3, '0');
    i += 1;
  }
  salida = salida.slice(0, largo);
  return salida[0] === '0' ? `8${salida.slice(1)}` : salida;
}

function telefonoReplay(id: string): string {
  return `5990253${digitosDeterministas(id, 4)}`;
}

function isoDe(t0: number, offsetS: number): string {
  return new Date(t0 + offsetS * 1000).toISOString();
}

function esTelefonoUS(valor: string): boolean {
  return !valor.includes('@') && valor.replace(/\D/g, '').length >= 10;
}

/** The reading row a vision-origin item needs; every value comes from the item itself. */
function lecturaDeItem(item: ItemReplay): LecturaVisionCaso {
  const email = item.valor.includes('@');
  const telefonoUs = esTelefonoUS(item.valor);
  return {
    wamid: item.wamid,
    offset_s: item.offset_s,
    tipo: item.tipo,
    numero_tarjeta: item.tipo === 'tarjeta' ? item.valor : null,
    celular:
      item.tipo === 'celular' ||
      (item.tipo === 'zelle_cuenta' && !email && !telefonoUs)
        ? item.valor
        : null,
    celular_us:
      item.tipo === 'zelle_cuenta' && telefonoUs ? item.valor : null,
    correo: item.tipo === 'zelle_cuenta' && email ? item.valor : null,
    nombre: item.tipo === 'zelle_nombre' ? item.valor : null,
    monto:
      item.tipo === 'monto'
        ? Number(item.valor.replace(/[^0-9.]/g, ''))
        : null,
    moneda: item.tipo === 'monto' ? item.moneda : null,
    datos: {
      replay: true,
      tipo: item.tipo,
      valor: item.valor,
      moneda: item.moneda,
    },
  };
}

function pasoVision(
  caso: CasoReplay,
  lectura: LecturaVisionCaso,
  t0: number,
  escalar: (offset: number) => number,
  indiceBurst: number
): PasoReplay {
  return {
    tipo: 'vision',
    descripcion: `lectura de vision del burst ${indiceBurst + 1}`,
    sql: SQL_VISION,
    parametros: [
      caso.conversacion,
      `replay:${caso.id}:vision:${indiceBurst}:${lectura.wamid ?? ''}:${lectura.tipo ?? ''}:${lectura.offset_s ?? 0}`,
      lectura.wamid ?? null,
      isoDe(t0, escalar(lectura.offset_s ?? 0)),
      lectura.tipo ?? null,
      lectura.numero_tarjeta ?? null,
      lectura.celular ?? null,
      lectura.celular_us ?? null,
      lectura.correo ?? null,
      lectura.nombre ?? null,
      lectura.monto ?? null,
      lectura.moneda ?? null,
      lectura.datos ?? {},
    ],
  };
}

export interface OpcionesPlan {
  ahora?: number;
  telefono?: string;
  nombre?: string;
}

/**
 * Builds the ordered staging plan for one case. The deposit fixture is created before the ingest of
 * its burst, because production registers the deposit before the ingestion node runs.
 */
export function construirPlanCaso(
  caso: CasoReplay,
  opciones: OpcionesPlan = {}
): PlanCaso {
  validarCaso(caso);
  const ahora = opciones.ahora ?? Date.now();
  const telefono = opciones.telefono ?? telefonoReplay(caso.id);
  const nombre = opciones.nombre ?? `PRUEBA replay ${caso.tipo}`;

  const VENTANA_S = 23 * 3600;
  const MARGEN_S = 60;
  const offsets = caso.burst.flatMap((burst) => [
    burst.offset_inicio_s,
    ...burst.eventos.map((evento) => evento.offset_s),
    ...burst.items.map((item) => item.offset_s),
  ]);
  const maxOffset = Math.max(0, ...offsets);
  // Multi-day conversations are compressed into the last 23 h (inside the 24 h provenance
  // window) while preserving order and the relative gaps. The factor is documented in the report.
  const span = Math.min(maxOffset, VENTANA_S - MARGEN_S);
  const factor = maxOffset > 0 && span < maxOffset ? span / maxOffset : 1;
  const escalar = (offset: number): number => Math.round(offset * factor);
  const t0 = ahora - (span + MARGEN_S) * 1000;
  const timeline: TimelineCaso = {
    max_offset_s: maxOffset,
    span_s: span,
    factor,
    ventana_s: VENTANA_S,
  };

  const pasos: PasoReplay[] = [
    {
      tipo: 'contacto',
      descripcion: 'contacto PRUEBA replay',
      sql: SQL_CONTACTO,
      parametros: [caso.contacto, telefono, nombre],
    },
    {
      tipo: 'conversacion',
      descripcion: 'conversacion del replay',
      sql: SQL_CONVERSACION,
      parametros: [caso.conversacion, caso.contacto],
    },
    {
      tipo: 'canario',
      descripcion: 'alta en pedido_borrador_canario',
      sql: SQL_CANARIO_ALTA,
      parametros: [caso.conversacion],
    },
  ];

  if (caso.lecturas != null && caso.lecturas.length > 0) {
    caso.lecturas.forEach((lectura, indiceLectura) => {
      pasos.push(pasoVision(caso, lectura, t0, escalar, indiceLectura));
    });
  }

  caso.burst.forEach((burst, indice) => {
    if (caso.deposito != null && caso.deposito.burst_index === indice) {
      const operacionId = uuidDeterminista(`${caso.id}:dep:${indice}`);
      const servicio = caso.esperado.partes[0]?.servicio ?? 'cuban_card';
      const cuando = isoDe(t0, escalar(burst.offset_inicio_s));
      const transId = digitosDeterministas(`${caso.id}:trans:${indice}`, 13);
      pasos.push({
        tipo: 'deposito',
        descripcion: `operacion del deposito verificado (burst ${indice + 1})`,
        sql: SQL_OPERACION_DEPOSITO,
        parametros: [
          operacionId,
          caso.conversacion,
          servicio,
          caso.deposito.monto_gyd,
        ],
      });
      pasos.push({
        tipo: 'deposito',
        descripcion: `deposito verificado (burst ${indice + 1})`,
        sql: SQL_DEPOSITO,
        parametros: [transId, caso.deposito.monto_gyd, cuando, operacionId],
      });
    }

    for (const evento of burst.eventos) {
      pasos.push({
        tipo: 'evento',
        descripcion: `session_event ${evento.id}`,
        sql: SQL_EVENTO,
        parametros: [
          idEventoBigint(evento.id),
          caso.conversacion,
          telefono,
          evento.tipo,
          evento.contenido,
          evento.wamid,
          isoDe(t0, escalar(evento.offset_s)),
        ],
      });
    }

    if (caso.lecturas == null || caso.lecturas.length === 0) {
      for (const item of burst.items) {
        if (item.origen !== 'vision') continue;
        pasos.push(pasoVision(caso, lecturaDeItem(item), t0, escalar, indice));
      }
    }

    pasos.push({
      tipo: 'ingesta',
      descripcion: `ingesta del burst ${indice + 1}`,
      sql: SQL_INGESTA,
      parametros: [
        caso.conversacion,
        burst.items.map((item) => ({
          ...item,
          // The ingest orders items by ts, evento_id, orden. Without ts every item coalesces
          // to now() and the hash-derived evento_id decides the order arbitrarily.
          ts: isoDe(t0, escalar(item.offset_s)),
          evento_id: idEventoBigint(item.evento_id),
        })),
        `replay:${caso.id}:${indice}`,
      ],
    });

    for (const edicion of caso.ediciones_guionadas) {
      if (edicion.burst_index !== indice) continue;
      pasos.push({
        tipo: 'edicion',
        descripcion: `correccion guionada del burst ${indice + 1}`,
        sql: SQL_EDICION,
        parametros: [
          caso.conversacion,
          edicion.ediciones,
          `replay:${caso.id}:edit:${indice}`,
        ],
      });
    }
  });

  const limpieza: PasoReplay[] = [
    {
      tipo: 'limpieza',
      descripcion: 'baja de pedido_borrador_canario',
      sql: SQL_CANARIO_BAJA,
      parametros: [caso.conversacion],
    },
    ...SQL_LIMPIEZA.map((sql) => ({
      tipo: 'limpieza' as const,
      descripcion: 'limpieza de filas del replay',
      sql,
      parametros: [caso.conversacion, caso.contacto],
    })),
  ];

  return { caso, pasos, limpieza, timeline };
}

export interface EstadoFinalFila {
  render?: unknown;
  datos?: unknown;
  dudas?: unknown;
  eventos?: unknown;
  fallos?: number | string | null;
  /** `cerebro_borrador_parte` rows: the render omits `monto_origen`, this read restores it. */
  partes_origen?: unknown;
}

function comoObjeto(valor: unknown): Record<string, unknown> {
  if (valor == null) return {};
  if (typeof valor === 'string') {
    try {
      const parseado = JSON.parse(valor);
      return parseado != null && typeof parseado === 'object'
        ? (parseado as Record<string, unknown>)
        : {};
    } catch {
      return {};
    }
  }
  return typeof valor === 'object' ? (valor as Record<string, unknown>) : {};
}

function comoArray(valor: unknown): unknown[] {
  if (Array.isArray(valor)) return valor;
  if (typeof valor === 'string') {
    try {
      const parseado = JSON.parse(valor);
      return Array.isArray(parseado) ? parseado : [];
    } catch {
      return [];
    }
  }
  return [];
}

function valorDe(valor: unknown): string | null {
  if (valor == null) return null;
  if (typeof valor === 'object') {
    const objeto = valor as Record<string, unknown>;
    return objeto.valor == null ? null : String(objeto.valor);
  }
  return String(valor);
}

function ult4De(valor: unknown): string | null {
  if (valor == null) return null;
  if (typeof valor === 'object') {
    const objeto = valor as Record<string, unknown>;
    return objeto.ult4 == null ? null : String(objeto.ult4);
  }
  const texto = String(valor);
  return texto.length >= 4 ? texto.slice(-4) : texto;
}

function numeroDe(valor: unknown): number | null {
  if (valor == null || valor === '') return null;
  const n = Number(valor);
  return Number.isFinite(n) ? n : null;
}

/** `posicion -> monto_origen` from the draft part rows (the render does not expose it). */
function mapaMontoOrigen(partesOrigen: unknown): Map<number, string | null> {
  const mapa = new Map<number, string | null>();
  for (const crudo of comoArray(partesOrigen)) {
    const parte = comoObjeto(crudo);
    const n = Number(parte.n);
    if (!Number.isFinite(n)) continue;
    mapa.set(n, valorDe(parte.monto_origen));
  }
  return mapa;
}

/** Parses the render's `monto_original` string ("5000 CUP") into amount + currency. */
function parseMontoOriginal(
  valor: unknown
): { monto: number; moneda: 'GYD' | 'CUP' | 'USD' } | null {
  if (typeof valor !== 'string') return null;
  const m = valor.trim().match(/^([0-9]+(?:\.[0-9]+)?)\s+(GYD|CUP|USD)$/i);
  if (!m) return null;
  return {
    monto: Number(m[1]),
    moneda: m[2].toUpperCase() as 'GYD' | 'CUP' | 'USD',
  };
}

function dedupeStrings(valores: string[]): string[] {
  const vistos = new Set<string>();
  const salida: string[] = [];
  for (const v of valores) {
    if (vistos.has(v)) continue;
    vistos.add(v);
    salida.push(v);
  }
  return salida;
}

function candidatosDe(duda: Record<string, unknown>): string[] {
  const salida: string[] = [];
  if (duda.valor != null) salida.push(String(duda.valor));
  for (const item of comoArray(duda.candidatos)) {
    if (item == null) continue;
    if (typeof item === 'string' || typeof item === 'number') {
      salida.push(String(item));
      continue;
    }
    if (typeof item === 'object') {
      const objeto = item as Record<string, unknown>;
      for (const clave of ['valor', 'parte_id', 'rol', 'lectura']) {
        if (objeto[clave] != null) salida.push(String(objeto[clave]));
      }
    }
  }
  return dedupeStrings(salida);
}

/** Maps the final render plus the draft rows to the comparison shape. */
export function mapearEstadoFinalAReal(
  fila: EstadoFinalFila
): ResultadoComparado {
  const render = comoObjeto(fila.render);
  const origen = mapaMontoOrigen(fila.partes_origen);
  const partes: ParteComparada[] = comoArray(render.partes).map(
    (crudo, indice) => {
      const parte = comoObjeto(crudo);
      const datos = comoObjeto(parte.datos);
      const original = parseMontoOriginal(parte.monto_original);
      const n = Number(parte.n ?? indice + 1);
      return {
        posicion: Number(parte.n ?? indice + 1),
        servicio: parte.servicio == null ? null : String(parte.servicio),
        monto_gyd: parte.monto_gyd == null ? null : Number(parte.monto_gyd),
        monto_original: original?.monto ?? null,
        moneda_original: original?.moneda ?? null,
        tarjeta: ult4De(datos.tarjeta),
        celular: valorDe(datos.celular),
        zelle_cuenta: valorDe(datos.zelle_cuenta),
        // The draft stores a holder name under the generic `nombre` datum; the comparator's
        // field is `zelle_nombre`, so fall back to `nombre` when the specific one is absent.
        zelle_nombre: valorDe(datos.zelle_nombre) ?? valorDe(datos.nombre),
        monto_origen: origen.has(n)
          ? origen.get(n) ?? null
          : valorDe(parte.monto_origen),
      };
    }
  );

  const numeros_recarga: string[] = [];
  const numeros_saldo: string[] = [];
  for (const crudo of comoArray(fila.datos)) {
    const dato = comoObjeto(crudo);
    const valor = dato.valor == null ? '' : String(dato.valor);
    if (!valor) continue;
    // The draft stores both top-up numbers under the generic `numero_recarga` field; the
    // owning part's service is what decides which collection the number belongs to.
    if (dato.servicio === 'saldo') {
      numeros_saldo.push(valor);
    } else if (dato.campo === 'numero_recarga' || dato.servicio === 'recarga') {
      numeros_recarga.push(valor);
    }
  }

  const dudas = comoArray(fila.dudas)
    .map((crudo) => comoObjeto(crudo))
    .map((duda) => ({
      campo: String(duda.campo ?? ''),
      candidatos: candidatosDe(duda),
    }))
    .filter((duda) => duda.campo !== '');

  const deposito = comoObjeto(render.deposito);
  const total = comoObjeto(render.total);
  return {
    partes,
    numeros_recarga: dedupeStrings(numeros_recarga),
    numeros_saldo: dedupeStrings(numeros_saldo),
    dudas,
    deposito_gyd: numeroDe(deposito.monto_gyd),
    total_gyd: numeroDe(total.total_gyd),
    suma_partes_gyd: numeroDe(total.suma_partes_gyd),
    sobrante_gyd: numeroDe(total.sobrante_gyd),
  };
}

export interface IngestaResumen {
  ok: boolean | null;
  materializacion: string | null;
  resultado: string | null;
  rechazados: string[];
  cambio: boolean | null;
  duplicados: number | null;
}

export interface ParteDraftResumen {
  n: unknown;
  servicio: unknown;
  monto_gyd: number | null;
  monto_original: unknown;
  monto_origen: unknown;
  datos: Record<string, unknown>;
}

export interface DraftResumen {
  partes: ParteDraftResumen[];
  total: Record<string, unknown>;
  deposito: Record<string, unknown>;
  faltantes: unknown[];
  dudas: unknown[];
  materializacion: Record<string, unknown>;
  rechazados: unknown[];
}

export interface ConteosCaso {
  bursts: number;
  ingestas: number;
  eventos: number;
  items: number;
  fallos: number;
}

export interface LimpiezaCaso {
  tablas: Record<TablaLimpieza, number>;
  canario: string;
  ok: boolean;
  error?: string;
}

export interface LimpiezaFinal {
  casos: number;
  tablas: Record<TablaLimpieza, number>;
  canario: string;
  ok: boolean;
  error?: string;
}

export interface ResultadoCaso {
  caso: string;
  clasificacion: Clasificacion;
  fallos: number;
  historica?: string;
  error?: string;
  /** Writer rejection / failure reason codes, verbatim from the render and events. */
  rechazos?: string[];
  /** Comparison motives, verbatim (part position and both amounts when they diverge). */
  motivos?: string[];
  esperado?: ResultadoComparado;
  real?: ResultadoComparado;
  ingestas?: IngestaResumen[];
  ediciones?: IngestaResumen[];
  draft?: DraftResumen;
  conteos?: ConteosCaso;
  /** Timeline compression actually applied to this case. */
  timeline?: TimelineCaso;
  /** Cleanup proof for this case's conversation, taken after its cleanup statements. */
  limpieza?: LimpiezaCaso;
}

function motivosDeResultado(valor: unknown): string[] {
  const objeto = comoObjeto(valor);
  const salida: string[] = [];
  for (const clave of ['reason', 'reason_code', 'motivo', 'error', 'detalle']) {
    if (objeto[clave] != null && objeto[clave] !== '') {
      salida.push(String(objeto[clave]));
    }
  }
  if (salida.length === 0 && typeof valor === 'string' && valor !== '') {
    salida.push(valor);
  }
  return salida;
}

function rechazosDeResultado(valor: unknown): string[] {
  const objeto = comoObjeto(valor);
  const salida = motivosDeResultado(objeto);
  for (const rech of comoArray(objeto.rechazados)) {
    salida.push(...motivosDeResultado(rech));
  }
  const materializacion = comoObjeto(objeto.materializacion);
  if (
    materializacion.resultado != null &&
    materializacion.resultado !== ''
  ) {
    salida.push(String(materializacion.resultado));
  }
  salida.push(...motivosDeResultado(materializacion.detalle));
  return salida;
}

/** Rejection codes from the render and every logged ingest/edit/failure result, verbatim. */
function rechazosDe(estado: Record<string, unknown>): string[] {
  const salida = rechazosDeResultado(estado.render);
  for (const item of comoArray(estado.eventos)) {
    salida.push(...rechazosDeResultado(comoObjeto(item).resultado));
  }
  return dedupeStrings(salida);
}

/** Expected side for the comparison, with the historical deposit attached. */
function esperadoConDeposito(caso: CasoReplay): ResultadoComparado {
  return caso.esperado.deposito_gyd === undefined
    ? { ...caso.esperado, deposito_gyd: caso.deposito?.monto_gyd ?? null }
    : caso.esperado;
}

/** One call result: ok, materialization status and the call's rejection codes. */
function resumenLlamada(valor: unknown): IngestaResumen {
  const resultado = comoObjeto(valor);
  const materializacion = comoObjeto(resultado.materializacion);
  const rechazados: string[] = [];
  for (const rech of comoArray(resultado.rechazados)) {
    rechazados.push(...motivosDeResultado(rech));
  }
  return {
    ok: resultado.ok == null ? null : Boolean(resultado.ok),
    materializacion:
      materializacion.resultado == null
        ? null
        : String(materializacion.resultado),
    resultado:
      resultado.resultado == null ? null : String(resultado.resultado),
    rechazados: dedupeStrings(rechazados),
    cambio: resultado.cambio == null ? null : Boolean(resultado.cambio),
    duplicados: numeroDe(resultado.duplicados),
  };
}

/** The draft state at the end of the run, limited to what a reviewer needs. */
function resumenRender(render: unknown, partesOrigen?: unknown): DraftResumen {
  const r = comoObjeto(render);
  const origen = mapaMontoOrigen(partesOrigen);
  return {
    partes: comoArray(r.partes).map((crudo, indice) => {
      const parte = comoObjeto(crudo);
      const n = Number(parte.n ?? indice + 1);
      return {
        n: parte.n ?? null,
        servicio: parte.servicio ?? null,
        monto_gyd: numeroDe(parte.monto_gyd),
        monto_original: parte.monto_original ?? null,
        monto_origen: origen.has(n)
          ? origen.get(n) ?? null
          : parte.monto_origen ?? null,
        datos: comoObjeto(parte.datos),
      };
    }),
    total: comoObjeto(r.total),
    deposito: comoObjeto(r.deposito),
    faltantes: comoArray(r.faltantes),
    dudas: comoArray(r.dudas),
    materializacion: comoObjeto(r.materializacion),
    rechazados: comoArray(r.rechazados),
  };
}

export interface InformeReplay {
  schema: typeof INFORME_SCHEMA;
  casos: ResultadoCaso[];
  resumen: {
    RIGHT: number;
    WRONG: number;
    ASKS: number;
    fallos: number;
    errores: number;
    escrituras: {
      written: number;
      unchanged: number;
      total: number;
    };
  };
  /** Re-check of every case's cleanup surfaces after the whole run. */
  limpieza_final: LimpiezaFinal;
  ok: boolean;
}

function clasificacionAceptable(resultado: ResultadoCaso): boolean {
  if (resultado.clasificacion === 'RIGHT') return true;
  // ASKS is only acceptable for a historically WRONG case the owner judges genuinely ambiguous.
  return resultado.clasificacion === 'ASKS' && resultado.historica === 'WRONG';
}

function tablasCero(): Record<TablaLimpieza, number> {
  return Object.fromEntries(
    TABLAS_LIMPIEZA.map((tabla) => [tabla, 0])
  ) as Record<TablaLimpieza, number>;
}

export function limpiezaVacia(): LimpiezaCaso {
  return { tablas: tablasCero(), canario: '', ok: true };
}

/** Runs the cleanup proof for one case: the eleven table counts plus the canary value. */
export async function estadoLimpieza(
  ejecutor: EjecutorSql,
  conversacion: string,
  contacto: string
): Promise<LimpiezaCaso> {
  const filas = await ejecutor.consultar<{ tabla: string; n: number }>(
    SQL_LIMPIEZA_ESTADO,
    [conversacion, contacto]
  );
  const tablas = tablasCero();
  for (const fila of filas) {
    const tabla = String(fila.tabla ?? '');
    if (tabla in tablas) tablas[tabla as TablaLimpieza] = Number(fila.n) || 0;
  }
  const canarioFilas = await ejecutor.consultar<{ valor: string }>(
    SQL_CANARIO_ESTADO
  );
  const canario =
    canarioFilas[0]?.valor == null ? '' : String(canarioFilas[0].valor);
  const ok = TABLAS_LIMPIEZA.every((tabla) => tablas[tabla] === 0) && canario === '';
  return { tablas, canario, ok };
}

function sumaTablas(
  casos: ResultadoCaso[]
): Record<TablaLimpieza, number> {
  const tablas = tablasCero();
  for (const caso of casos) {
    for (const tabla of TABLAS_LIMPIEZA) {
      tablas[tabla] += caso.limpieza?.tablas[tabla] ?? 0;
    }
  }
  return tablas;
}

function limpiezaFinalDeResultados(casos: ResultadoCaso[]): LimpiezaFinal {
  const tablas = sumaTablas(casos);
  const canario = casos[casos.length - 1]?.limpieza?.canario ?? '';
  return {
    casos: casos.length,
    tablas,
    canario,
    ok:
      casos.every((caso) => caso.limpieza?.ok !== false) &&
      TABLAS_LIMPIEZA.every((tabla) => tablas[tabla] === 0) &&
      canario === '',
  };
}

export function construirInforme(
  resultados: ResultadoCaso[],
  limpiezaFinal?: LimpiezaFinal
): InformeReplay {
  const casos = resultados.map((resultado) => ({
    ...resultado,
    limpieza: resultado.limpieza ?? limpiezaVacia(),
  }));
  const resumen = {
    RIGHT: 0,
    WRONG: 0,
    ASKS: 0,
    fallos: 0,
    errores: 0,
    escrituras: { written: 0, unchanged: 0, total: 0 },
  };
  for (const r of casos) {
    resumen[r.clasificacion] += 1;
    resumen.fallos += Number(r.fallos) || 0;
    if (r.error != null) resumen.errores += 1;
    for (const ingesta of r.ingestas ?? []) {
      resumen.escrituras.total += 1;
      if (ingesta.materializacion === 'written') {
        resumen.escrituras.written += 1;
      } else if (ingesta.materializacion === 'unchanged') {
        resumen.escrituras.unchanged += 1;
      }
    }
  }
  const final = limpiezaFinal ?? limpiezaFinalDeResultados(casos);
  return {
    schema: INFORME_SCHEMA,
    casos,
    resumen,
    limpieza_final: final,
    ok:
      casos.length > 0 &&
      resumen.errores === 0 &&
      resumen.fallos === 0 &&
      casos.every(clasificacionAceptable) &&
      casos.every((caso) => caso.limpieza?.ok !== false) &&
      final.ok,
  };
}

/** The report schema check. An empty case set is a failed report, never a vacuous success. */
export function validarInforme(informe: InformeReplay): void {
  if (informe.schema !== INFORME_SCHEMA) {
    throw new Error(`informe invalido: schema ${String(informe.schema)}`);
  }
  if (!Array.isArray(informe.casos) || informe.casos.length === 0) {
    throw new Error(
      'informe vacio: no hay casos; la corrida no es valida sin casos'
    );
  }
  if (informe.resumen == null) {
    throw new Error('informe invalido: falta el resumen');
  }
  if (informe.resumen.escrituras == null) {
    throw new Error('informe invalido: falta el resumen de escrituras');
  }
  if (informe.limpieza_final == null) {
    throw new Error('informe invalido: falta la limpieza final');
  }
  for (const caso of informe.casos) {
    if (caso.limpieza == null) {
      throw new Error(`informe invalido: falta la limpieza del caso ${caso.caso}`);
    }
  }
}

function mensajeDe(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

async function leerEstado(
  ejecutor: EjecutorSql,
  conversacion: string
): Promise<Record<string, unknown>> {
  const filas = await ejecutor.consultar<Record<string, unknown>>(
    SQL_ESTADO_FINAL,
    [conversacion]
  );
  return filas[0] ?? {};
}

export interface OpcionesReplay {
  ahora?: number;
}

/**
 * Runs every plan step through the injected executor, classifies the final state and always runs
 * cleanup. The executor is injected so this remains unit-testable without a staging connection.
 */
export async function ejecutarReplay(
  ejecutor: EjecutorSql,
  casos: CasoReplay[],
  opciones: OpcionesReplay = {}
): Promise<InformeReplay> {
  const resultados: ResultadoCaso[] = [];
  const ubicaciones: Array<{ conversacion: string; contacto: string }> = [];

  for (const caso of casos) {
    ubicaciones.push({
      conversacion: caso.conversacion,
      contacto: caso.contacto,
    });

    let resultado: ResultadoCaso = {
      caso: caso.id,
      clasificacion: 'WRONG',
      motivos: [],
      fallos: 0,
      historica: caso.clasificacion_historica,
      esperado: esperadoConDeposito(caso),
      conteos: {
        bursts: caso.burst.length,
        ingestas: caso.burst.length,
        eventos: caso.burst.reduce((n, b) => n + b.eventos.length, 0),
        items: caso.burst.reduce((n, b) => n + b.items.length, 0),
        fallos: 0,
      },
    };
    let plan: PlanCaso | null = null;
    try {
      plan = construirPlanCaso(caso, opciones);
    } catch (error) {
      resultado.error = mensajeDe(error);
    }

    if (plan != null) {
      const planActual = plan;
      try {
        const ingestas: IngestaResumen[] = [];
        const ediciones: IngestaResumen[] = [];
        for (const paso of planActual.pasos) {
          const filas = await ejecutor.consultar(paso.sql, paso.parametros);
          if (paso.tipo === 'ingesta') {
            ingestas.push(resumenLlamada(comoObjeto(filas[0]).borrador));
          } else if (paso.tipo === 'edicion') {
            ediciones.push(resumenLlamada(comoObjeto(filas[0]).resultado));
          }
        }
        const estado = await leerEstado(ejecutor, caso.conversacion);
        const real = mapearEstadoFinalAReal(estado);
        const esperado = esperadoConDeposito(caso);
        const comparacion = compararCaso(esperado, real);
        const fallos = Number(estado.fallos ?? 0);
        resultado = {
          caso: caso.id,
          clasificacion: comparacion.clasificacion,
          motivos: comparacion.motivos,
          fallos,
          historica: caso.clasificacion_historica,
          rechazos: rechazosDe(estado),
          esperado,
          real,
          ingestas,
          ediciones,
          draft: resumenRender(estado.render, estado.partes_origen),
          conteos: {
            bursts: caso.burst.length,
            ingestas: planActual.pasos.filter((p) => p.sql === SQL_INGESTA)
              .length,
            eventos: caso.burst.reduce((n, b) => n + b.eventos.length, 0),
            items: caso.burst.reduce((n, b) => n + b.items.length, 0),
            fallos,
          },
          timeline: planActual.timeline,
        };
      } catch (error) {
        resultado = {
          caso: caso.id,
          clasificacion: 'WRONG',
          motivos: [],
          fallos: 0,
          historica: caso.clasificacion_historica,
          error: mensajeDe(error),
          esperado: esperadoConDeposito(caso),
          conteos: {
            bursts: caso.burst.length,
            ingestas: planActual.pasos.filter((p) => p.sql === SQL_INGESTA)
              .length,
            eventos: caso.burst.reduce((n, b) => n + b.eventos.length, 0),
            items: caso.burst.reduce((n, b) => n + b.items.length, 0),
            fallos: 0,
          },
        };
      } finally {
        for (const paso of planActual.limpieza) {
          try {
            await ejecutor.consultar(paso.sql, paso.parametros);
          } catch {
            // Cleanup is best effort per statement; the report still names the case.
          }
        }
      }
    }

    try {
      resultado.limpieza = await estadoLimpieza(
        ejecutor,
        caso.conversacion,
        caso.contacto
      );
    } catch (error) {
      resultado.limpieza = {
        ...limpiezaVacia(),
        ok: false,
        error: mensajeDe(error),
      };
    }
    resultados.push(resultado);
  }

  // Final re-check: every case's surfaces must still be zero after the whole set.
  const tablasFinal = tablasCero();
  let canarioFinal = '';
  let okFinal = true;
  let errorFinal: string | undefined;
  for (const ubicacion of ubicaciones) {
    try {
      const limpieza = await estadoLimpieza(
        ejecutor,
        ubicacion.conversacion,
        ubicacion.contacto
      );
      for (const tabla of TABLAS_LIMPIEZA) {
        tablasFinal[tabla] += limpieza.tablas[tabla] ?? 0;
      }
      canarioFinal = limpieza.canario;
      okFinal = okFinal && limpieza.ok;
    } catch (error) {
      okFinal = false;
      errorFinal = mensajeDe(error);
    }
  }
  const limpiezaFinal: LimpiezaFinal = {
    casos: ubicaciones.length,
    tablas: tablasFinal,
    canario: canarioFinal,
    ok: okFinal,
    ...(errorFinal == null ? {} : { error: errorFinal }),
  };

  const informe = construirInforme(resultados, limpiezaFinal);
  validarInforme(informe);
  return informe;
}

/** Staging gate: owner go-ahead plus the orchestrator's queue slot, never production. */
export function exigirAutorizacionStaging(opciones: {
  entorno?: string;
  confirmarEjecucion?: boolean;
  aprobacionDueno?: boolean;
}): void {
  if (opciones.entorno !== 'staging') {
    throw new Error(
      'reproducir: solo corre contra staging; el entorno del replay no es staging'
    );
  }
  if (opciones.confirmarEjecucion !== true) {
    throw new Error(
      'reproducir: falta --confirmar-ejecucion para correr el replay'
    );
  }
  if (opciones.aprobacionDueno !== true) {
    throw new Error(
      'reproducir: falta el go-ahead del dueno y la aprobacion del orquestador; ' +
        'la corrida de staging queda bloqueada hasta que el orquestador los registre'
    );
  }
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

function argumento(nombre: string): string | null {
  const prefijo = `--${nombre}=`;
  for (const arg of process.argv.slice(2)) {
    if (arg === `--${nombre}`) return '';
    if (arg.startsWith(prefijo)) return arg.slice(prefijo.length);
  }
  return null;
}

/**
 * CLI entry. It validates the guards and the case files, then runs the replay through the
 * staging-only executor and writes the report.
 */
export async function main(): Promise<void> {
  const entrada = argumento('casos');
  const salida = argumento('informe');
  const entorno = argumento('entorno') ?? undefined;
  if (!entrada || !salida) {
    throw new Error(
      'uso: reproducir.ts --casos <dir> --informe <archivo.json> --entorno=staging ' +
        '--confirmar-ejecucion --aprobacion-dueno'
    );
  }

  exigirAutorizacionStaging({
    entorno,
    confirmarEjecucion: argumento('confirmar-ejecucion') !== null,
    aprobacionDueno: argumento('aprobacion-dueno') !== null,
  });

  const archivos = readdirSync(entrada)
    .filter((archivo) => archivo.endsWith('.json'))
    .sort();
  const casos = archivos.map(
    (archivo) =>
      JSON.parse(readFileSync(join(entrada, archivo), 'utf8')) as CasoReplay
  );
  casos.forEach((caso) => {
    if (caso.schema !== CASO_SCHEMA) {
      throw new Error(
        `caso invalido: schema ${String(caso.schema)} en ${caso.id}`
      );
    }
    validarCaso(caso);
  });

  if (casos.length === 0) {
    validarInforme(construirInforme([]));
  }

  const ejecutor = crearEjecutorStaging();
  const informe = await ejecutarReplay(ejecutor, casos);
  mkdirSync(dirname(salida), { recursive: true });
  writeFileSync(salida, `${JSON.stringify(informe, null, 2)}\n`, 'utf8');
  for (const caso of informe.casos) {
    const rechazos = caso.rechazos?.length
      ? ` rechazos=[${caso.rechazos.join(' | ')}]`
      : '';
    process.stdout.write(
      `replay: ${caso.caso} ${caso.clasificacion} fallos=${caso.fallos}${rechazos}\n`
    );
  }
  process.stdout.write(
    `replay: ${informe.resumen.RIGHT} RIGHT, ${informe.resumen.WRONG} WRONG, ` +
      `${informe.resumen.ASKS} ASKS, fallos=${informe.resumen.fallos}, ok=${String(informe.ok)}\n`
  );
}

if (esEjecutadoDirectamente()) {
  main().catch((error) => {
    process.stderr.write(`${mensajeDe(error)}\n`);
    process.exitCode = 1;
  });
}
