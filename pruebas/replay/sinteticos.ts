// Synthetic replay cases S1-S4 for the activation gate (tropical, mexico, combo, visa).
//
// The SERVICE is never inferred from a word: the role vocabulary (`437a:115`) has no tropical,
// mexico, combo or visa, and the item contract has no CLABE/bank kinds. Each case therefore splits
// the two real inputs the replay supports:
//   - ingest: only what `itemsBorrador` derives (card, phone, Zelle account/name, amounts);
//   - `ediciones_guionadas`: what the agent does in the conversation (set the service, add the
//     Mexico account data, add the combo/visa part).
//
// Expected parts follow the service contract:
//   - tropical: a card part keeps the card/phone the customer sent; the amount and its original pair;
//   - mexico: service + amount; the comparator has no CLABE/bank fields, so they travel in the edit;
//   - combo / visa: service + amount only, no operation and no deposit in F1.
import type { DatosConversacion } from './exportar';

export type ServicioSintetico = 'tropical' | 'mexico' | 'combo' | 'visa';

export interface DefinicionSintetica {
  clave: 'S1' | 'S2' | 'S3' | 'S4';
  servicio: ServicioSintetico;
  datos: DatosConversacion;
  /** Data items the extractor must derive, as [tipo, valor, moneda]. */
  itemsEsperados: Array<[string, string, string | null]>;
  montoGyd: number;
  montoOriginal: number;
  monedaOriginal: 'GYD';
  depositoGyd: number | null;
  tarjetaEsperada: string | null;
  celularEsperado: string | null;
}

function evento(
  id: number,
  contenido: string,
  wamid: string
): {
  id: number;
  tipo: 'text';
  contenido: string;
  whatsapp_message_id: string;
  creado_at: string;
} {
  return {
    id,
    tipo: 'text',
    contenido,
    whatsapp_message_id: wamid,
    creado_at: `2026-12-03T10:00:${String(id).padStart(2, '0')}Z`,
  };
}

export function generarUuidSintetico(): () => string {
  let n = 0;
  return () => {
    n += 1;
    return `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
  };
}

export const DEFINICIONES_SINTETICAS: DefinicionSintetica[] = [
  {
    clave: 'S1',
    servicio: 'tropical',
    datos: {
      conversation_id: '11111111-1111-4111-8111-111111111111',
      tipo: 'tropical',
      clasificacion_historica: 'synthetic',
      lotes: [
        { eventos: [evento(1, 'Hola, buenas tardes. Quiero enviar para una tarjeta tropical.', 'wamid.s1.1')] },
        { eventos: [evento(2, 'La tarjeta es 9200 0000 0000 0001.', 'wamid.s1.2')] },
        { eventos: [evento(3, 'El telefono de la tarjeta es 59900001.', 'wamid.s1.3')] },
        { eventos: [evento(4, 'El monto es 30,000 GYD. Ya hice el deposito.', 'wamid.s1.4')] },
      ],
      operaciones: [
        {
          id: 'a1111111-1111-4111-8111-111111111111',
          servicio: 'tropical',
          monto_gyd: 30000,
          destinatarios: [
            {
              operacion_id: 'a1111111-1111-4111-8111-111111111111',
              posicion: 1,
              status: 'vigente',
              card_number: '9200000000000001',
              phone: '59900001',
              amount: 30000,
              currency: 'GYD',
            },
          ],
        },
      ],
      deposito: { monto_gyd: 30000, lote_index: 3 },
      ediciones_guionadas: [
        {
          burst_index: 3,
          ediciones: [
            {
              op: 'cambiar_servicio',
              ref: { ultima: true },
              servicio: 'tropical',
            },
          ],
          nota: 'El cliente dijo "tropical" al inicio; el agente fija el servicio de la parte que ya tiene la tarjeta, el telefono y el monto.',
        },
      ],
      notas: 'synthetic tropical: ingest tarjeta/celular/monto; edicion fija servicio; deposito 30000 GYD',
    },
    itemsEsperados: [
      ['tarjeta', '9200000000000001', null],
      ['celular', '59900001', null],
      ['monto', '30000', 'GYD'],
    ],
    montoGyd: 30000,
    montoOriginal: 30000,
    monedaOriginal: 'GYD',
    depositoGyd: 30000,
    tarjetaEsperada: '0001',
    celularEsperado: '59900001',
  },
  {
    clave: 'S2',
    servicio: 'mexico',
    datos: {
      conversation_id: '22222222-2222-4222-8222-222222222222',
      tipo: 'mexico',
      clasificacion_historica: 'synthetic',
      lotes: [
        { eventos: [evento(1, 'Hola, quiero hacer un envio a Mexico. Es una cuenta.', 'wamid.s2.1')] },
        { eventos: [evento(2, 'El monto es 39,000 GYD. Ya deposite.', 'wamid.s2.2')] },
      ],
      operaciones: [
        {
          id: 'a2222222-2222-4222-8222-222222222222',
          servicio: 'mexico',
          monto_gyd: 39000,
          destinatarios: [
            {
              operacion_id: 'a2222222-2222-4222-8222-222222222222',
              posicion: 1,
              status: 'vigente',
              amount: 39000,
              currency: 'GYD',
            },
          ],
        },
      ],
      deposito: { monto_gyd: 39000, lote_index: 1 },
      ediciones_guionadas: [
        {
          burst_index: 1,
          ediciones: [
            { op: 'agregar_parte', servicio: 'mexico', monto: 39000, moneda: 'GYD' },
            {
              op: 'fijar_dato',
              ref: { ultima: true },
              campo: 'clabe',
              valor: '012345678901234567',
            },
            {
              op: 'fijar_dato',
              ref: { ultima: true },
              campo: 'banco',
              valor: 'BBVA',
            },
          ],
          nota: 'El agente agrega la parte mexico con la cuenta que el cliente dio; el item contract no tiene CLABE/banco y el ingest no puede derivarlos.',
        },
      ],
      notas: 'synthetic mexico: ingest monto; edicion agrega parte mexico con clabe/banco; deposito 39000 GYD',
    },
    itemsEsperados: [['monto', '39000', 'GYD']],
    montoGyd: 39000,
    montoOriginal: 39000,
    monedaOriginal: 'GYD',
    depositoGyd: 39000,
    tarjetaEsperada: null,
    celularEsperado: null,
  },
  {
    clave: 'S3',
    servicio: 'combo',
    datos: {
      conversation_id: '33333333-3333-4333-8333-333333333333',
      tipo: 'combo',
      clasificacion_historica: 'synthetic',
      lotes: [
        { eventos: [evento(1, 'Hola, quiero un combo para mi mama.', 'wamid.s3.1')] },
        { eventos: [evento(2, 'El combo es de 25,000 GYD.', 'wamid.s3.2')] },
      ],
      operaciones: [
        {
          id: 'a3333333-3333-4333-8333-333333333333',
          servicio: 'combo',
          monto_gyd: 25000,
          destinatarios: [
            {
              operacion_id: 'a3333333-3333-4333-8333-333333333333',
              posicion: 1,
              status: 'vigente',
              amount: 25000,
              currency: 'GYD',
            },
          ],
        },
      ],
      deposito: null,
      ediciones_guionadas: [
        {
          burst_index: 1,
          ediciones: [
            {
              op: 'agregar_parte',
              servicio: 'combo',
              monto: 25000,
              moneda: 'GYD',
              personas: 1,
            },
          ],
          nota: 'El agente agrega la parte combo; F1 solo trackea servicio y monto, sin operacion ni deposito.',
        },
      ],
      notas: 'synthetic combo: ingest monto; edicion agrega parte combo; sin operacion ni deposito en F1',
    },
    itemsEsperados: [['monto', '25000', 'GYD']],
    montoGyd: 25000,
    montoOriginal: 25000,
    monedaOriginal: 'GYD',
    depositoGyd: null,
    tarjetaEsperada: null,
    celularEsperado: null,
  },
  {
    clave: 'S4',
    servicio: 'visa',
    datos: {
      conversation_id: '44444444-4444-4444-8444-444444444444',
      tipo: 'visa',
      clasificacion_historica: 'synthetic',
      lotes: [
        { eventos: [evento(1, 'Hola, necesito la visa.', 'wamid.s4.1')] },
        { eventos: [evento(2, 'Somos una persona, el monto es 5,000 GYD.', 'wamid.s4.2')] },
      ],
      operaciones: [
        {
          id: 'a4444444-4444-4444-8444-444444444444',
          servicio: 'visa',
          monto_gyd: 5000,
          destinatarios: [
            {
              operacion_id: 'a4444444-4444-4444-8444-444444444444',
              posicion: 1,
              status: 'vigente',
              amount: 5000,
              currency: 'GYD',
            },
          ],
        },
      ],
      deposito: null,
      ediciones_guionadas: [
        {
          burst_index: 1,
          ediciones: [
            {
              op: 'agregar_parte',
              servicio: 'visa',
              monto: 5000,
              moneda: 'GYD',
              personas: 1,
            },
          ],
          nota: 'El agente agrega la parte visa; F1 solo trackea servicio y monto, sin operacion ni deposito.',
        },
      ],
      notas: 'synthetic visa: ingest monto; edicion agrega parte visa; sin operacion ni deposito en F1',
    },
    itemsEsperados: [['monto', '5000', 'GYD']],
    montoGyd: 5000,
    montoOriginal: 5000,
    monedaOriginal: 'GYD',
    depositoGyd: null,
    tarjetaEsperada: null,
    celularEsperado: null,
  },
];
