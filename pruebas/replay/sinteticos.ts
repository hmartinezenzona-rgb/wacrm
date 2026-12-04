// Synthetic replay cases S1-S4 for the activation gate (tropical, mexico, combo, visa).
//
// These are authored, not sampled: the customer side is a short Spanish conversation using the
// frozen synthetic shapes (cards `920000000000NNNN`, Cuban phones `599000NN`, Zelle
// `clienteN@example.com`, holder names `Nombre N`). The items are never written by hand: the
// builder runs the real `itemsBorrador` extractor over the events. The expected parts follow the
// service contract in `openspec/changes/pedido-borrador/specs/order-draft/spec.md`:
//   - tropical / mexico: track service and amount (and a verified deposit equal to the amount);
//   - combo / visa: track service and amount only; F1 writes NO operation and needs no deposit.
import type { DatosConversacion } from './exportar';

export type ServicioSintetico = 'tropical' | 'mexico' | 'combo' | 'visa';

export interface DefinicionSintetica {
  clave: 'S1' | 'S2' | 'S3' | 'S4';
  servicio: ServicioSintetico;
  datos: DatosConversacion;
  /** Data items the extractor must derive, as [tipo, valor, moneda]. */
  itemsEsperados: Array<[string, string, string | null]>;
  montoGyd: number;
  depositoGyd: number | null;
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
          destinatarios: [],
        },
      ],
      deposito: { monto_gyd: 30000, lote_index: 3 },
      ediciones_guionadas: [],
      notas: 'synthetic tropical: tarjeta 9200000000000001, celular 59900001, monto 30000 GYD, deposito verificado 30000 GYD',
    },
    itemsEsperados: [
      ['tarjeta', '9200000000000001', null],
      ['celular', '59900001', null],
      ['monto', '30000', 'GYD'],
    ],
    montoGyd: 30000,
    depositoGyd: 30000,
  },
  {
    clave: 'S2',
    servicio: 'mexico',
    datos: {
      conversation_id: '22222222-2222-4222-8222-222222222222',
      tipo: 'mexico',
      clasificacion_historica: 'synthetic',
      lotes: [
        { eventos: [evento(1, 'Hola, quiero hacer un envio a Mexico.', 'wamid.s2.1')] },
        { eventos: [evento(2, 'Es una cuenta en Mexico para mi familiar.', 'wamid.s2.2')] },
        { eventos: [evento(3, 'El telefono de mi familiar es 59900001.', 'wamid.s2.3')] },
        { eventos: [evento(4, 'El monto es 39,000 GYD. Ya deposite.', 'wamid.s2.4')] },
      ],
      operaciones: [
        {
          id: 'a2222222-2222-4222-8222-222222222222',
          servicio: 'mexico',
          monto_gyd: 39000,
          destinatarios: [],
        },
      ],
      deposito: { monto_gyd: 39000, lote_index: 3 },
      ediciones_guionadas: [],
      notas: 'synthetic mexico: cuenta mexico, celular 59900001, monto 39000 GYD, deposito verificado 39000 GYD',
    },
    itemsEsperados: [
      ['celular', '59900001', null],
      ['monto', '39000', 'GYD'],
    ],
    montoGyd: 39000,
    depositoGyd: 39000,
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
        { eventos: [evento(2, 'Ella vive en La Habana, su telefono es 59900001.', 'wamid.s3.2')] },
        { eventos: [evento(3, 'El combo es de 25,000 GYD.', 'wamid.s3.3')] },
      ],
      operaciones: [
        {
          id: 'a3333333-3333-4333-8333-333333333333',
          servicio: 'combo',
          monto_gyd: 25000,
          destinatarios: [],
        },
      ],
      deposito: null,
      ediciones_guionadas: [],
      notas: 'synthetic combo: celular 59900001, monto 25000 GYD; F1 tracks service and amount, no operation written',
    },
    itemsEsperados: [
      ['celular', '59900001', null],
      ['monto', '25000', 'GYD'],
    ],
    montoGyd: 25000,
    depositoGyd: null,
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
          destinatarios: [],
        },
      ],
      deposito: null,
      ediciones_guionadas: [],
      notas: 'synthetic visa: monto 5000 GYD; F1 tracks service and amount, no operation written',
    },
    itemsEsperados: [['monto', '5000', 'GYD']],
    montoGyd: 5000,
    depositoGyd: null,
  },
];
