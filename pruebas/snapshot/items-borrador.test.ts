// Parity, ordering and signal tests for the Snapshot items extractor (WU7).
//
// The reference behaviour is the `Snapshot final` Code node as deployed on staging on 2026-12-03
// (backup `staging-U52y1kSNvhgxvWeb-6ed2f53f-...-20261203-104132.json`): 16-digit cards, 8-digit
// Cuban mobiles (5 or 63, after stripping 53/0053), US phones and e-mails for Zelle. The new
// extractor keeps that normalization but stops collapsing to the first value and emits one ordered
// item per extracted datum, plus the `monto` / `palabra` / `correccion` signals.
import { describe, expect, it } from 'vitest';

import { itemsBorrador, type Evento, type Lectura } from './correr';

function evento(over: Partial<Evento> & { id: number }): Evento {
  return {
    conversation_id: 'conv-prueba',
    contact_phone: '59900000',
    tipo: 'text',
    contenido: '',
    whatsapp_message_id: null,
    creado_at: `2026-12-03T10:00:${String(over.id).padStart(2, '0')}Z`,
    ...over,
  };
}

function texto(
  id: number,
  contenido: string,
  wamid: string | null = `w-${id}`
) {
  return evento({ id, contenido, whatsapp_message_id: wamid });
}

function imagen(id: number, wamid: string) {
  return evento({
    id,
    tipo: 'image',
    contenido: '',
    whatsapp_message_id: wamid,
  });
}

function soloData(items: ReturnType<typeof itemsBorrador>) {
  return items.filter((i) => i.tipo === 'tarjeta' || i.tipo === 'celular');
}

describe('WU7.1 - normalization parity with the live Snapshot final', () => {
  it('extracts a 16-digit card, with or without separators', () => {
    const sinEspacios = itemsBorrador([
      texto(1, 'mi tarjeta es 9200000000000001'),
    ]);
    expect(soloData(sinEspacios)).toMatchObject([
      { tipo: 'tarjeta', valor: '9200000000000001' },
    ]);

    const conEspacios = itemsBorrador([
      texto(1, 'mi tarjeta es 9200 0000 0000 0002'),
    ]);
    expect(soloData(conEspacios)).toMatchObject([
      { tipo: 'tarjeta', valor: '9200000000000002' },
    ]);
  });

  it('extracts a Cuban mobile starting with 5 or with 63', () => {
    expect(soloData(itemsBorrador([texto(1, 'el 59900001')]))).toMatchObject([
      { tipo: 'celular', valor: '59900001' },
    ]);
    expect(soloData(itemsBorrador([texto(1, 'el 63000001')]))).toMatchObject([
      { tipo: 'celular', valor: '63000001' },
    ]);
  });

  it('strips the 53 / 0053 country prefix before validating the mobile', () => {
    expect(soloData(itemsBorrador([texto(1, 'el 5359900001')]))).toMatchObject([
      { tipo: 'celular', valor: '59900001' },
    ]);
    expect(
      soloData(itemsBorrador([texto(1, 'el 005359900002')]))
    ).toMatchObject([{ tipo: 'celular', valor: '59900002' }]);
  });

  it('extracts a US phone for Zelle, with and without the +1 prefix', () => {
    expect(
      itemsBorrador([texto(1, 'mi zelle es +1 (786) 861-3281')]).filter(
        (i) => i.tipo === 'zelle_cuenta'
      )
    ).toMatchObject([{ tipo: 'zelle_cuenta', valor: '7868613281' }]);

    expect(
      itemsBorrador([texto(1, 'mi zelle es 786 861 3281')]).filter(
        (i) => i.tipo === 'zelle_cuenta'
      )
    ).toMatchObject([{ tipo: 'zelle_cuenta', valor: '7868613281' }]);
  });

  it('extracts and lowercases a Zelle e-mail', () => {
    expect(
      itemsBorrador([texto(1, 'cuenta Cliente@Example.COM')]).filter(
        (i) => i.tipo === 'zelle_cuenta'
      )
    ).toMatchObject([{ tipo: 'zelle_cuenta', valor: 'cliente@example.com' }]);
  });

  it('does not classify a run that is not exactly 16 or 8 digits', () => {
    expect(soloData(itemsBorrador([texto(1, 'numero 1234567')]))).toEqual([]);
    expect(
      soloData(itemsBorrador([texto(1, 'numero 12345678901234567')]))
    ).toEqual([]);
  });
});

describe('WU7.2 - ordering and per-message extraction', () => {
  it('lists a text phone then two photo cards in message order, with ids and kinds', () => {
    const eventos = [
      texto(1, '59900001', 'w-text'),
      imagen(2, 'w-img-1'),
      imagen(3, 'w-img-2'),
    ];
    const lecturas: Lectura[] = [
      {
        tipo: 'tarjeta_cubana',
        numero_tarjeta: '9200000000000001',
        wamid: 'w-img-1',
      },
      {
        tipo: 'tarjeta_cubana',
        numero_tarjeta: '9200000000000002',
        wamid: 'w-img-2',
      },
    ];

    const items = itemsBorrador(eventos, lecturas);

    expect(items.map((i) => [i.tipo, i.valor, i.evento_id, i.wamid])).toEqual([
      ['celular', '59900001', 1, 'w-text'],
      ['tarjeta', '9200000000000001', 2, 'w-img-1'],
      ['tarjeta', '9200000000000002', 3, 'w-img-2'],
    ]);
  });

  it('emits two phones of one message as two items in text order', () => {
    const items = itemsBorrador([
      texto(1, 'el primero 59900001 y el segundo 59900002'),
    ]);

    expect(soloData(items).map((i) => i.valor)).toEqual([
      '59900001',
      '59900002',
    ]);
  });

  it('orders events by timestamp then id, not by input order', () => {
    const tarde = evento({
      id: 9,
      contenido: '59900002',
      creado_at: '2026-12-03T10:00:09Z',
    });
    const temprano = evento({
      id: 1,
      contenido: '59900001',
      creado_at: '2026-12-03T10:00:01Z',
    });

    expect(
      soloData(itemsBorrador([tarde, temprano])).map((i) => i.valor)
    ).toEqual(['59900001', '59900002']);
  });
});

describe('WU7.3 - vision and audio', () => {
  it('carries the image event id on every vision item', () => {
    const items = itemsBorrador(
      [imagen(7, 'w-img-7')],
      [
        {
          tipo: 'tarjeta_cubana',
          numero_tarjeta: '9200 0000 0000 0001',
          celular: '5359900001',
          wamid: 'w-img-7',
        },
      ]
    );

    expect(items).toMatchObject([
      {
        tipo: 'tarjeta',
        valor: '9200000000000001',
        evento_id: 7,
        wamid: 'w-img-7',
        origen: 'vision',
      },
      {
        tipo: 'celular',
        valor: '59900001',
        evento_id: 7,
        wamid: 'w-img-7',
        origen: 'vision',
      },
    ]);
  });

  it('emits the Zelle account and holder name read by vision', () => {
    const items = itemsBorrador(
      [imagen(4, 'w-img-4')],
      [
        {
          tipo: 'cuenta_zelle',
          celular_us: '+1 786 861 3281',
          correo: 'Cliente@Example.com',
          nombre: 'YLT Wholesale Foods',
          wamid: 'w-img-4',
        },
      ]
    );

    expect(items.map((i) => [i.tipo, i.valor])).toEqual([
      ['zelle_cuenta', '7868613281'],
      ['zelle_cuenta', 'cliente@example.com'],
      ['zelle_nombre', 'YLT Wholesale Foods'],
    ]);
  });

  it('marks items extracted from an audio transcript with origen audio', () => {
    const items = itemsBorrador(
      [evento({ id: 5, tipo: 'audio', whatsapp_message_id: 'w-audio' })],
      [],
      { 'w-audio': 'mi celular es 59900001' }
    );

    expect(soloData(items)).toMatchObject([
      {
        tipo: 'celular',
        valor: '59900001',
        origen: 'audio',
        evento_id: 5,
        wamid: 'w-audio',
      },
    ]);
  });

  it('tolerates a missing wamid on an audio event', () => {
    const items = itemsBorrador(
      [evento({ id: 6, tipo: 'audio', whatsapp_message_id: null })],
      [],
      [{ texto: '59900002' }]
    );

    expect(soloData(items)).toMatchObject([
      {
        tipo: 'celular',
        valor: '59900002',
        origen: 'audio',
        evento_id: 6,
        wamid: null,
      },
    ]);
  });

  it('does not turn a receipt or carnet name into a Zelle holder', () => {
    const items = itemsBorrador(
      [imagen(8, 'w-img-8')],
      [
        {
          tipo: 'comprobante',
          referencia: '12345678901234',
          estado: 'EXITOSA',
          monto: 5000,
          moneda: 'GYD',
          nombre: 'Ana',
          numero_tarjeta: '9200000000000009',
          wamid: 'w-img-8',
        },
        { tipo: 'carnet', nombre: 'Luis', wamid: 'w-img-8' },
      ]
    );

    expect(items.filter((i) => i.tipo === 'zelle_nombre')).toEqual([]);
    // A real MMG receipt is a deposit, not a destination card.
    expect(items.filter((i) => i.tipo === 'tarjeta')).toEqual([]);
  });

  it('recovers a card from an "otro" reading that carries 16 digits', () => {
    const items = itemsBorrador(
      [imagen(9, 'w-img-9')],
      [
        {
          tipo: 'otro',
          descripcion: 'tarjeta 9200 0000 0000 0009',
          wamid: 'w-img-9',
        },
      ]
    );

    expect(items).toMatchObject([
      { tipo: 'tarjeta', valor: '9200000000000009', origen: 'vision' },
    ]);
  });

  it('tolerates a vision reading with no matching event', () => {
    const items = itemsBorrador(
      [],
      [
        {
          tipo: 'tarjeta_cubana',
          numero_tarjeta: '9200000000000003',
          wamid: 'w-huerfano',
        },
      ]
    );

    expect(items).toMatchObject([
      {
        tipo: 'tarjeta',
        valor: '9200000000000003',
        evento_id: null,
        wamid: 'w-huerfano',
        origen: 'vision',
      },
    ]);
  });
});

describe('WU7.5 - Zelle holder name from customer text', () => {
  it('emits zelle_nombre only next to an explicit Zelle cue', () => {
    for (const frase of [
      'zelle a nombre de Maria Perez',
      'cuenta zelle Maria Perez',
      'zelle: Maria Perez',
    ]) {
      const items = itemsBorrador([texto(1, frase)]);
      expect(items.filter((i) => i.tipo === 'zelle_nombre')).toMatchObject([
        { tipo: 'zelle_nombre', valor: 'Maria Perez', origen: 'text' },
      ]);
    }
  });

  it('emits the holder name immediately after a Zelle account', () => {
    const items = itemsBorrador([
      texto(1, 'mi zelle 210 325 8809 Maria Perez'),
    ]);
    expect(items.filter((i) => i.tipo === 'zelle_nombre')).toMatchObject([
      { tipo: 'zelle_nombre', valor: 'Maria Perez', origen: 'text' },
    ]);
    // A 16-digit card is not a Zelle account: the name is not captured.
    expect(
      itemsBorrador([texto(1, '9200000000000001 Maria Perez')]).filter(
        (i) => i.tipo === 'zelle_nombre'
      )
    ).toEqual([]);
  });

  it('does not emit a name without a Zelle cue', () => {
    expect(
      itemsBorrador([texto(1, 'me llamo Maria Perez')]).filter(
        (i) => i.tipo === 'zelle_nombre'
      )
    ).toEqual([]);
  });

  it('keeps the vision-sourced holder name working', () => {
    const items = itemsBorrador(
      [imagen(2, 'w-img-2')],
      [
        {
          tipo: 'cuenta_zelle',
          correo: 'titular@example.com',
          nombre: 'Maria Perez',
          wamid: 'w-img-2',
        },
      ]
    );
    expect(items.filter((i) => i.tipo === 'zelle_nombre')).toMatchObject([
      { tipo: 'zelle_nombre', valor: 'Maria Perez', origen: 'vision' },
    ]);
  });

  it('does not capture a name next to a card without a Zelle cue', () => {
    const items = itemsBorrador([
      texto(1, 'mi tarjeta 9200000000000001 es de Maria Perez'),
    ]);
    expect(items.filter((i) => i.tipo === 'zelle_nombre')).toEqual([]);
    expect(
      items.filter((i) => i.tipo === 'tarjeta').map((i) => i.valor)
    ).toEqual(['9200000000000001']);
  });
});

describe('WU7.4 - signals', () => {
  it('reads an amount with thousands separators and an optional currency word', () => {
    const items = itemsBorrador([
      texto(1, 'mando 15,000 CUP y 2.500 gyd y 100 dolares y 5000 sin moneda'),
    ]);
    const montos = items
      .filter((i) => i.tipo === 'monto')
      .map((i) => [i.valor, i.moneda]);

    expect(montos).toEqual([
      ['15000', 'CUP'],
      ['2500', 'GYD'],
      ['100', 'USD'],
      ['5000', null],
    ]);
  });

  it('emits a palabra only for the configured vocabulary', () => {
    expect(
      itemsBorrador([texto(1, 'quiero una recarga')])
        .filter((i) => i.tipo === 'palabra')
        .map((i) => i.valor)
    ).toEqual(['recarga']);

    expect(
      itemsBorrador([texto(1, 'quiero un abono')], [], undefined, {
        abono: 'saldo',
      })
    ).toMatchObject([{ tipo: 'palabra', valor: 'abono' }]);

    // A configured vocabulary replaces the default: a default word is no longer a signal.
    expect(
      itemsBorrador([texto(1, 'quiero una recarga')], [], undefined, {
        abono: 'saldo',
      }).filter((i) => i.tipo === 'palabra')
    ).toEqual([]);
  });

  it('recognises the correction hint and binds it to the datum and the last-4', () => {
    const items = itemsBorrador([
      texto(1, 'el celular 59900003 es de la que termina en 0002'),
    ]);

    expect(items.filter((i) => i.tipo === 'correccion')).toMatchObject([
      { tipo: 'correccion', valor: '59900003', ref_ultimos4: '0002' },
    ]);
    expect(soloData(items)).toMatchObject([
      { tipo: 'celular', valor: '59900003' },
    ]);
  });

  it('accepts the short "la 0002" correction form', () => {
    const items = itemsBorrador([texto(1, 'el 59900003 va para la 0002')]);
    expect(items.filter((i) => i.tipo === 'correccion')).toMatchObject([
      { valor: '59900003', ref_ultimos4: '0002' },
    ]);
  });

  it('never classifies a Cuban mobile as an amount or a recarga number', () => {
    const items = itemsBorrador([texto(1, 'recarga 59900001')]);

    expect(soloData(items)).toMatchObject([
      { tipo: 'celular', valor: '59900001' },
    ]);
    expect(
      items.some((i) => i.tipo === 'monto' && i.valor === '59900001')
    ).toBe(false);
    expect(
      items.some((i) => i.tipo === 'celular' && i.valor === '59900001')
    ).toBe(true);
  });
});

describe('WU15.6 - montos: "N mil" and address fragments', () => {
  function montos(items: ReturnType<typeof itemsBorrador>) {
    return items
      .filter((i) => i.tipo === 'monto')
      .map((i) => [i.valor, i.moneda]);
  }

  it('reads "N mil" as N x 1000', () => {
    expect(montos(itemsBorrador([texto(1, '5 mil')]))).toEqual([
      ['5000', null],
    ]);
    expect(montos(itemsBorrador([texto(1, '15 mil')]))).toEqual([
      ['15000', null],
    ]);
  });

  it('reads "N mil gyd" as N x 1000 with its currency', () => {
    expect(
      montos(itemsBorrador([texto(1, 'el equivalente a 5 mil gyd')]))
    ).toEqual([['5000', 'GYD']]);
  });

  it('reads "Nk" as N x 1000', () => {
    expect(montos(itemsBorrador([texto(1, 'mando 15k')]))).toEqual([
      ['15000', null],
    ]);
    expect(montos(itemsBorrador([texto(1, '5k para cada tarjeta')]))).toEqual([
      ['5000', null],
    ]);
  });

  it('leaves a bare number unchanged (the x1000 reading is downstream)', () => {
    expect(montos(itemsBorrador([texto(1, 'mando 15')]))).toEqual([
      ['15', null],
    ]);
  });

  it('does not read a number after an address cue as an amount', () => {
    for (const frase of [
      'Edif 30 apto 4',
      'edificio 30',
      'apartamento 4',
      'casa 30',
      'calle 30',
      'callejon 30',
      '# 30',
      'no. 30',
      'numero de casa 30',
      'Reparto Los Pinos Edif 30 apto 4',
    ]) {
      expect(montos(itemsBorrador([texto(1, frase)]))).toEqual([]);
    }
  });

  it('keeps a card next to an address cue', () => {
    const items = itemsBorrador([texto(1, 'el apto 9200 0000 0000 0001')]);

    expect(items.filter((i) => i.tipo === 'tarjeta')).toMatchObject([
      { tipo: 'tarjeta', valor: '9200000000000001' },
    ]);
    expect(montos(items)).toEqual([]);
  });

  it('keeps a Cuban mobile next to an address cue', () => {
    const items = itemsBorrador([texto(1, 'casa 59900001')]);

    expect(soloData(items)).toMatchObject([
      { tipo: 'celular', valor: '59900001' },
    ]);
    expect(montos(items)).toEqual([]);
  });
});

describe('WU15.6 - Zelle holder name before the account', () => {
  function nombres(items: ReturnType<typeof itemsBorrador>) {
    return items.filter((i) => i.tipo === 'zelle_nombre');
  }

  it('emits the holder name immediately before a Zelle e-mail', () => {
    expect(
      nombres(itemsBorrador([texto(1, 'Maria Perez cliente1@example.com')]))
    ).toMatchObject([
      { tipo: 'zelle_nombre', valor: 'Maria Perez', origen: 'text' },
    ]);
  });

  it('emits the holder name before a Zelle US phone', () => {
    expect(
      nombres(itemsBorrador([texto(1, 'Maria Perez 210 325 8809')]))
    ).toMatchObject([{ tipo: 'zelle_nombre', valor: 'Maria Perez' }]);
  });

  it('emits the name from a contacted card that carries both name and account', () => {
    const items = itemsBorrador([
      texto(1, '[Contacto] Maria Perez cliente1@example.com'),
    ]);

    expect(nombres(items)).toMatchObject([
      { tipo: 'zelle_nombre', valor: 'Maria Perez' },
    ]);
    expect(
      items
        .filter((i) => i.tipo === 'zelle_cuenta')
        .map((i) => i.valor)
    ).toEqual(['cliente1@example.com']);
  });

  it('still emits the holder name immediately after a Zelle account', () => {
    expect(
      nombres(
        itemsBorrador([texto(1, 'mi zelle 210 325 8809 Maria Perez')])
      )
    ).toMatchObject([{ tipo: 'zelle_nombre', valor: 'Maria Perez' }]);
  });

  it('does not emit a bare name with no Zelle anchor', () => {
    expect(nombres(itemsBorrador([texto(1, 'me llamo Maria Perez')]))).toEqual(
      []
    );
  });

  it('does not capture a name next to a card', () => {
    expect(
      nombres(itemsBorrador([texto(1, 'Maria Perez 9200000000000001')]))
    ).toEqual([]);
    expect(
      nombres(itemsBorrador([texto(1, '9200000000000001 Maria Perez')]))
    ).toEqual([]);
  });

  it('does not duplicate a name already captured by an explicit cue', () => {
    const items = itemsBorrador([
      texto(1, 'zelle a nombre de Maria Perez 210 325 8809'),
    ]);

    expect(nombres(items)).toMatchObject([
      { tipo: 'zelle_nombre', valor: 'Maria Perez' },
    ]);
    expect(nombres(items)).toHaveLength(1);
  });
});

describe('WU15.7 - a phone glued to an amount on the same line', () => {
  function montos(items: ReturnType<typeof itemsBorrador>) {
    return items
      .filter((i) => i.tipo === 'monto')
      .map((i) => [i.valor, i.moneda]);
  }

  it('extracts the mobile and the amount from the glued shape', () => {
    const items = itemsBorrador([texto(1, '59900001 5mil')]);

    expect(items.map((i) => [i.tipo, i.valor, i.moneda])).toEqual([
      ['celular', '59900001', null],
      ['monto', '5000', null],
    ]);
  });

  it('keeps a separate phone and amount on two lines or after a comma', () => {
    for (const frase of ['59900001\n5mil', '59900001, 5mil']) {
      const items = itemsBorrador([texto(1, frase)]);

      expect(soloData(items)).toMatchObject([
        { tipo: 'celular', valor: '59900001' },
      ]);
      expect(montos(items)).toEqual([['5000', null]]);
    }
  });

  it('keeps a separate phone and amount after a dash', () => {
    for (const frase of ['59900001 - 5mil', '59900001-5mil']) {
      const items = itemsBorrador([texto(1, frase)]);

      expect(soloData(items)).toMatchObject([
        { tipo: 'celular', valor: '59900001' },
      ]);
      expect(montos(items)).toEqual([['5000', null]]);
    }
  });

  it('does not turn a joined 13-digit run into a card, phone or amount', () => {
    expect(itemsBorrador([texto(1, '5990000150000')])).toEqual([]);
  });

  it('does not split a US Zelle phone into a false Cuban mobile', () => {
    const items = itemsBorrador([texto(1, '5612588244 5mil')]);

    expect(items.filter((i) => i.tipo === 'celular')).toEqual([]);
    expect(
      items.some((i) => i.tipo === 'celular' && i.valor === '56125882')
    ).toBe(false);
  });

  it('still scales a standalone "5mil"', () => {
    expect(montos(itemsBorrador([texto(1, '5mil')]))).toEqual([
      ['5000', null],
    ]);
  });
});

describe('WU15.8 - default vocabulary recognises card-variant services', () => {
  it('emits exactly one palabra per card-variant service word', () => {
    const casos: Array<[string, string]> = [
      ['es Clásica', 'clasica'],
      ['es tropical', 'tropical'],
      ['pago en efectivo', 'efectivo'],
      ['efectivo usd', 'efectivo usd'],
      ['efectivo en dolares', 'efectivo en dolares'],
    ];

    for (const [frase, esperado] of casos) {
      const palabras = itemsBorrador([texto(1, frase)]).filter(
        (i) => i.tipo === 'palabra'
      );
      expect({ frase, palabras: palabras.map((i) => i.valor) }).toEqual({
        frase,
        palabras: [esperado],
      });
    }
  });
});

describe('WU15.9 - Zelle holder name in its own message, held pending for the ingest', () => {
  // Production canary 2026-12-08: one WhatsApp message per datum, so the holder name never shares
  // a message with its account and the same-message rules never fire.
  const nombres = (items: ReturnType<typeof itemsBorrador>) =>
    items.filter((i) => i.tipo === 'zelle_nombre');

  it('captures the exact canary burst: two names paired with two accounts, in order', () => {
    const items = itemsBorrador([
      texto(1, 'Quiero enviar 100 usd'),
      texto(2, 'Por zelle'),
      texto(3, 'A dos cuentas'),
      texto(4, 'Juan Pérez'),
      texto(5, 'Juan@gmail.com'),
      texto(6, 'Roberto Carlos'),
      texto(7, 'Roberto@gmail.com'),
    ]);

    expect(
      items
        .filter((i) => i.tipo === 'zelle_nombre' || i.tipo === 'zelle_cuenta')
        .map((i) => [i.tipo, i.valor, i.evento_id])
    ).toEqual([
      ['zelle_nombre', 'Juan Pérez', 4],
      ['zelle_cuenta', 'juan@gmail.com', 5],
      ['zelle_nombre', 'Roberto Carlos', 6],
      ['zelle_cuenta', 'roberto@gmail.com', 7],
    ]);
    expect(items.filter((i) => i.tipo === 'monto')).toMatchObject([
      { valor: '100', moneda: 'USD' },
    ]);
  });

  it('captures the name when it comes in the message after the account', () => {
    const items = itemsBorrador([
      texto(1, 'Juan@gmail.com'),
      texto(2, 'Juan Pérez'),
      texto(3, '305 555 0123'),
      texto(4, 'Roberto Carlos'),
    ]);
    expect(nombres(items).map((i) => [i.valor, i.evento_id, i.wamid])).toEqual([
      ['Juan Pérez', 2, 'w-2'],
      ['Roberto Carlos', 4, 'w-4'],
    ]);
    expect(nombres(items).every((i) => i.origen === 'text')).toBe(true);
  });

  it('keeps each name at its own message position in the item stream', () => {
    const items = itemsBorrador([
      texto(1, 'Juan Pérez'),
      texto(2, 'Juan@gmail.com'),
    ]);
    expect(items.map((i) => [i.tipo, i.evento_id])).toEqual([
      ['zelle_nombre', 1],
      ['zelle_cuenta', 2],
    ]);
    expect(items[0]).toMatchObject({ orden: 0, ts: '2026-12-03T10:00:01Z' });
  });

  it('never captures a greeting, filler or Zelle word next to an account', () => {
    for (const frase of [
      'Hola Buenas',
      'Buenas Tardes',
      'Por Zelle',
      'Para Zelle',
      'A Dos Cuentas',
      'Muchas Gracias',
      'Ok Listo',
      'Si Dale',
      'Perfecto Gracias',
      'Zelle Cuenta',
      'Hola Roberto Carlos',
    ]) {
      const items = itemsBorrador([
        texto(1, frase),
        texto(2, 'Roberto@gmail.com'),
      ]);
      expect({ frase, n: nombres(items) }).toEqual({ frase, n: [] });
    }
  });

  it('captures a bare name with no account in its batch so the ingest can pair it later', () => {
    // Katia: the name arrives at 17:23 and the Zelle phone at 17:26, in another burst. The
    // extractor cannot see the account, so it emits the form-validated name and the ingest holds
    // it pending until the account arrives (design Revision 32 / 485).
    expect(nombres(itemsBorrador([texto(1, 'Katia Rodríguez')]))).toMatchObject([
      { tipo: 'zelle_nombre', valor: 'Katia Rodríguez', origen: 'text' },
    ]);
  });

  it('captures a bare name even when no account is in the batch', () => {
    // 485: the name is form-validated data; the ingest holds it pending and pairs it later. The
    // Zelle account may arrive in another burst (Katia), so adjacency is no longer required.
    const conTarjeta = itemsBorrador([
      texto(1, 'Roberto Carlos'),
      texto(2, '9200 0000 0000 0001'),
    ]);
    expect(nombres(conTarjeta)).toMatchObject([{ valor: 'Roberto Carlos' }]);

    const conMovil = itemsBorrador([
      texto(1, '59900001'),
      texto(2, 'Roberto Carlos'),
    ]);
    expect(nombres(conMovil)).toMatchObject([{ valor: 'Roberto Carlos' }]);

    expect(
      nombres(itemsBorrador([texto(1, 'Roberto Carlos')]))
    ).toMatchObject([{ valor: 'Roberto Carlos' }]);
  });

  it('captures a name even two messages away from the account', () => {
    const items = itemsBorrador([
      texto(1, 'Roberto Carlos'),
      texto(2, 'gracias'),
      texto(3, 'Roberto@gmail.com'),
    ]);
    expect(nombres(items)).toMatchObject([{ valor: 'Roberto Carlos' }]);
  });

  it('does not treat digits, e-mails, punctuation or a single word as a name', () => {
    for (const frase of [
      'Roberto',
      'Roberto Carlos 2',
      'Roberto, Carlos',
      'roberto carlos',
      'Roberto Carlos!',
      'Uno Dos Tres Cuatro Cinco Seis',
    ]) {
      const items = itemsBorrador([
        texto(1, frase),
        texto(2, 'Roberto@gmail.com'),
      ]);
      expect({ frase, n: nombres(items) }).toEqual({ frase, n: [] });
    }
  });

  it('accepts accents, ñ, five words and a trailing period', () => {
    const items = itemsBorrador([
      texto(1, 'Ñusta Muñoz Álvarez Del Río.'),
      texto(2, 'nusta@gmail.com'),
    ]);
    expect(nombres(items)).toMatchObject([
      { valor: 'Ñusta Muñoz Álvarez Del Río' },
    ]);
  });

  it('ignores a name message that is not a customer text (image, audio)', () => {
    const items = itemsBorrador([
      imagen(1, 'w-img'),
      texto(2, 'Roberto@gmail.com'),
    ]);
    expect(nombres(items)).toEqual([]);
  });

  it('keeps the same-message rules working', () => {
    const items = itemsBorrador([
      texto(1, 'zelle a nombre de Maria Perez 305 555 0123'),
    ]);
    expect(nombres(items)).toMatchObject([{ valor: 'Maria Perez' }]);
  });
});

describe('WU15.10 - a forwarded Zelle instructions block', () => {
  // Production conversation 90d59c41 (2026-12-08): the customer forwarded the beneficiary's
  // account instructions as one text message. Phone and holder are pseudonymised here.
  const BLOQUE = [
    'Guardar el número con el nombre de la compañía.',
    'No poner absolutamente nada en la descripción del envío.',
    'Si por algún motivo la transferencia tiene alguna palabra como: Cuba, Remesa, Envio, MLC, Recarga, Combo, Cualquier Provincia o Municipio...',
    'NO SERÁ PAGADA NI DEVUELTA.',
    '| NO CONTACTAR X ESTE #',
    '| Gracias de antemano por respetar la política de envío.',
    '| +1 (305) 555-0142',
    '| Yolanda perez',
    '| Mínimo 50',
  ].join('\n');

  const tipos = (items: ReturnType<typeof itemsBorrador>) =>
    items.map((i) => [i.tipo, i.valor]);

  it('finds the name when the block is one line separated by pipes', () => {
    const unaLinea = BLOQUE.replace(/\n/g, ' | ');
    expect(tipos(itemsBorrador([texto(1, unaLinea)]))).toEqual([
      ['zelle_cuenta', '3055550142'],
      ['zelle_nombre', 'Yolanda perez'],
    ]);
  });

  it('yields only the account and a clean holder name', () => {
    expect(tipos(itemsBorrador([texto(1, BLOQUE)]))).toEqual([
      ['zelle_cuenta', '3055550142'],
      ['zelle_nombre', 'Yolanda perez'],
    ]);
  });

  it('keeps the items of a separate order message in the same burst', () => {
    const items = itemsBorrador([
      texto(1, BLOQUE),
      texto(2, 'te mando 100 a esta cuenta'),
    ]);

    expect(tipos(items)).toEqual([
      ['zelle_cuenta', '3055550142'],
      ['zelle_nombre', 'Yolanda perez'],
      ['monto', '100'],
    ]);
    expect(items.filter((i) => i.tipo === 'palabra')).toEqual([]);
  });

  it('does not suppress a role word outside the block', () => {
    const items = itemsBorrador([texto(1, 'quiero una recarga de 50')]);
    expect(items.filter((i) => i.tipo === 'palabra')).toMatchObject([
      { valor: 'recarga' },
    ]);
  });

  it('keeps a standalone "Mínimo 50" as the customer amount (case 09)', () => {
    // Only an instructions block drops its amounts; outside it the floor the customer wrote is
    // the amount the historical case 09 paired with the operation.
    expect(
      itemsBorrador([texto(1, 'Mínimo 50')]).filter((i) => i.tipo === 'monto')
    ).toMatchObject([{ valor: '50' }]);
    expect(
      itemsBorrador([texto(1, 'minimo 50 usd')]).filter((i) => i.tipo === 'monto')
    ).toMatchObject([{ valor: '50', moneda: 'USD' }]);
  });
});

describe('WU15.10 - holder name cleanup', () => {
  const nombres = (items: ReturnType<typeof itemsBorrador>) =>
    items.filter((i) => i.tipo === 'zelle_nombre');

  function vision(nombre: string) {
    return itemsBorrador(
      [imagen(2, 'w-img-2')],
      [{ tipo: 'cuenta_zelle', celular_us: '3055550142', nombre, wamid: 'w-img-2' }]
    );
  }

  it('keeps the first line only', () => {
    expect(nombres(vision('Yolanda perez\n\n\n\nMínimo'))).toMatchObject([
      { valor: 'Yolanda perez' },
    ]);
    expect(nombres(vision('Yolanda perez\r\n305 555 0142'))).toMatchObject([
      { valor: 'Yolanda perez' },
    ]);
  });

  it('cuts trailing "Mínimo [N]" noise on the same line', () => {
    expect(nombres(vision('Yolanda perez | Mínimo 50'))).toMatchObject([
      { valor: 'Yolanda perez' },
    ]);
    expect(nombres(vision('Yolanda perez Mínimo'))).toMatchObject([
      { valor: 'Yolanda perez' },
    ]);
  });

  it('drops a name that is empty or only filler', () => {
    for (const nombre of ['', '   ', 'Mínimo 50', 'Gracias', 'Hola Buenas', '\n\n']) {
      expect({ nombre, n: nombres(vision(nombre)) }).toEqual({ nombre, n: [] });
    }
  });

  it('accepts a lowercase surname and holds a bare name pending', () => {
    expect(
      nombres(itemsBorrador([texto(1, 'mi zelle 210 325 8809 Yolanda perez')]))
    ).toMatchObject([{ valor: 'Yolanda perez' }]);
    expect(
      nombres(itemsBorrador([texto(1, 'Yolanda perez')]))
    ).toMatchObject([{ valor: 'Yolanda perez' }]);
    expect(
      nombres(
        itemsBorrador([texto(1, 'Yolanda perez'), texto(2, '3055550142')])
      )
    ).toMatchObject([{ valor: 'Yolanda perez' }]);
  });
});

describe('WU15.11 - account-adjacent names stay on the account line', () => {
  const nombres = (items: ReturnType<typeof itemsBorrador>) =>
    items.filter((i) => i.tipo === 'zelle_nombre');

  it('does not pair a name with an account from another line (case 06)', () => {
    // Historical case 06 shape: the name line of a pasted contact card followed by the account
    // line. The name-before-account anchor is same-line: across a line break they are two facts.
    expect(nombres(itemsBorrador([texto(1, 'Maria perez\ncliente1@example.com')]))).toEqual([]);
  });

  it('still pairs a name and an account written on the same line', () => {
    expect(nombres(itemsBorrador([texto(1, 'Maria perez cliente1@example.com')]))).toMatchObject([
      { valor: 'Maria perez' },
    ]);
    expect(nombres(itemsBorrador([texto(1, 'cliente1@example.com Maria perez')]))).toMatchObject([
      { valor: 'Maria perez' },
    ]);
  });

  it('rejects a name that starts with a field label', () => {
    for (const frase of [
      'cliente1@example.com Nombre Juan',
      'Nombre Juan cliente1@example.com',
      'cliente1@example.com Cuenta Juan',
      'cliente1@example.com Titular Juan',
      'cliente1@example.com Monto Juan',
    ]) {
      expect({ frase, n: nombres(itemsBorrador([texto(1, frase)])) }).toEqual({ frase, n: [] });
    }
  });

  it('does not take letters out of an e-mail local part', () => {
    expect(nombres(itemsBorrador([texto(1, 'Maria Juan.Perez@example.com')]))).toEqual([]);
    expect(nombres(itemsBorrador([texto(1, 'Juan.Perez@example.com Maria')]))).toEqual([]);
  });

  it('keeps the case 09 shape: no name, and the amount survives', () => {
    const items = itemsBorrador([
      texto(1, 'cliente1@example.com\n\nNombre 1 \n\nMínimo 50 \n\n🔴🔴🔴'),
    ]);
    expect(items.map((i) => [i.tipo, i.valor])).toEqual([
      ['zelle_cuenta', 'cliente1@example.com'],
      ['monto', '1'],
      ['monto', '50'],
    ]);
  });
});
