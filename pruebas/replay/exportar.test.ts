// Tests for the case-wide pseudonymisation fix (WU15 follow-up).
//
// A sensitive value learned from any burst, from the final recipients, or from an explicit
// `sensiblesExtra` value must be masked in every burst, not only in the burst that produced it.
import { describe, expect, it } from 'vitest';

import {
  construirCaso,
  verificarFugasCaso,
  type DatosConversacion,
} from './exportar';

const NOMBRE = 'Maria Fernanda Lopez';
const CORREO = 'maria.lopez@example.net';
const CONV = 'a6d28009-871f-453a-a672-6b118b20234e';
const OP = 'b700ee5f-2a15-4898-b0f3-16e3843ed35c';

function uuidFalsa(): () => string {
  let n = 0;
  return () => {
    n += 1;
    return `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
  };
}

/**
 * Burst A mentions the holder name in free text. The name is only known as sensitive from the
 * final recipients (test 1) or from burst B's vision reading (test 2); the current per-burst
 * pseudonymiser never masks it in burst A.
 */
function datosConNombreSoloFueraDelBurst(opciones: {
  nombreEnDestinatario: boolean;
  nombreEnVision: boolean;
}): DatosConversacion {
  return {
    conversation_id: CONV,
    tipo: 'zelle',
    clasificacion_historica: 'RIGHT',
    lotes: [
      {
        eventos: [
          {
            id: 1,
            tipo: 'text',
            contenido: `hola, soy ${NOMBRE} y te escribo por mi envio`,
            whatsapp_message_id: 'w-a',
            creado_at: '2026-12-03T10:00:00Z',
          },
        ],
        lecturas: [],
      },
      {
        eventos: [
          {
            id: 2,
            tipo: 'text',
            contenido: 'te paso los datos',
            whatsapp_message_id: 'w-b',
            creado_at: '2026-12-03T10:05:00Z',
          },
        ],
        lecturas: opciones.nombreEnVision
          ? [
              {
                tipo: 'cuenta_zelle',
                wamid: 'w-img-b',
                nombre: NOMBRE,
                correo: CORREO,
                creado_at: '2026-12-03T10:05:00Z',
              },
            ]
          : [],
      },
    ],
    operaciones: [
      {
        id: OP,
        servicio: 'zelle',
        monto_gyd: 13000,
        destinatarios: [
          {
            operacion_id: OP,
            posicion: 1,
            zelle_account: CORREO,
            nombre: opciones.nombreEnDestinatario ? NOMBRE : null,
            status: 'vigente',
          },
        ],
      },
    ],
    deposito: null,
    ediciones_guionadas: [],
  };
}

describe('exportar: pseudonimizacion a nivel de caso', () => {
  it('masks a name mentioned in burst A when it is only known from the recipients', () => {
    const { caso, sensibles } = construirCaso(
      datosConNombreSoloFueraDelBurst({
        nombreEnDestinatario: true,
        nombreEnVision: false,
      }),
      { generarUuid: uuidFalsa() }
    );

    const casoTexto = JSON.stringify(caso);
    expect(casoTexto).not.toContain(NOMBRE);
    expect(casoTexto.toLowerCase()).not.toContain(NOMBRE.toLowerCase());
    expect(caso.burst[0].eventos[0].contenido).toContain('Nombre 1');
    // The name is only in the recipient and in free text, not in a `zelle_nombre` item of the
    // customer: the expected holder name is null (the part is compared on account and amount).
    expect(caso.esperado.partes[0].zelle_nombre).toBeNull();
    expect(() => verificarFugasCaso(caso, sensibles)).not.toThrow();
  });

  it('masks a name supplied as an extra sensitive value', () => {
    const datos = datosConNombreSoloFueraDelBurst({
      nombreEnDestinatario: false,
      nombreEnVision: false,
    });
    datos.sensiblesExtra = [{ nombre: NOMBRE }];
    const { caso, sensibles } = construirCaso(datos, { generarUuid: uuidFalsa() });

    expect(JSON.stringify(caso)).not.toContain(NOMBRE);
    expect(caso.burst[0].eventos[0].contenido).toContain('Nombre 1');
    expect(() => verificarFugasCaso(caso, sensibles)).not.toThrow();
  });

  it('masks a name mentioned in burst A when it is only known from burst B items', () => {
    const { caso, sensibles } = construirCaso(
      datosConNombreSoloFueraDelBurst({
        nombreEnDestinatario: false,
        nombreEnVision: true,
      }),
      { generarUuid: uuidFalsa() }
    );

    const casoTexto = JSON.stringify(caso);
    expect(casoTexto).not.toContain(NOMBRE);
    expect(casoTexto.toLowerCase()).not.toContain(NOMBRE.toLowerCase());
    expect(caso.burst[0].eventos[0].contenido).toContain('Nombre 1');
    expect(
      caso.burst[1].items.some(
        (i) => i.tipo === 'zelle_nombre' && i.valor === 'Nombre 1'
      )
    ).toBe(true);
    expect(() => verificarFugasCaso(caso, sensibles)).not.toThrow();
  });
});
