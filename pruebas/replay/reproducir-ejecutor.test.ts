// Tests for the staging SQL executor (WU15.5).
//
// The executor is unit-tested with a fake process runner: no live connection is opened.
// The key property is that parameter values never enter the SQL text; they travel as
// psql variables (safe with quotes, backslashes and dollar signs).
import { describe, expect, it } from 'vitest';

import {
  crearEjecutorStaging,
  validarUrlStaging,
} from './reproducir';

const URL_STAGING =
  'postgresql://postgres.kolppplawzdsjfydwejr:fake@aws-0-us-east-1.pooler.supabase.com:5432/postgres';
const URL_PRODUCCION =
  'postgresql://postgres.hqztotshnlzaiziwjyzh:fake@aws-0-us-east-1.pooler.supabase.com:5432/postgres';

describe('reproducir: ejecutor staging', () => {
  it('binds a parameter with quote, backslash and dollar as data, never as SQL', async () => {
    const capturado: { args: string[]; stdin: string } = { args: [], stdin: '' };
    const ejecutor = crearEjecutorStaging({
      url: URL_STAGING,
      cwd: '/tmp',
      ejecutarProceso: async (args, stdin) => {
        capturado.args = args;
        capturado.stdin = stdin;
        return { stdout: '[{"valor":"ok"}]', stderr: '', code: 0 };
      },
    });
    const valor = "O'Brien\\$x";

    const filas = await ejecutor.consultar('SELECT $1::text AS valor', [valor]);

    expect(filas).toEqual([{ valor: 'ok' }]);
    // The SQL text only carries the psql placeholder; the value is a separate argv element.
    expect(capturado.stdin).toContain(":'p1'");
    expect(capturado.stdin).not.toContain(valor);
    expect(capturado.args).toContain(`p1=${valor}`);
    const script = capturado.args[capturado.args.indexOf('-c') + 1];
    expect(script).toContain('"${1}"');
    expect(script).not.toContain(valor);
  });

  it('wraps SELECTs as JSON rows and leaves DML unwrapped', async () => {
    const vistos: string[] = [];
    const ejecutor = crearEjecutorStaging({
      url: URL_STAGING,
      cwd: '/tmp',
      ejecutarProceso: async (_args, stdin) => {
        vistos.push(stdin);
        return { stdout: '[]', stderr: '', code: 0 };
      },
    });

    await expect(
      ejecutor.consultar('SELECT 1 AS uno')
    ).resolves.toEqual([]);
    await expect(
      ejecutor.consultar('INSERT INTO x (a) VALUES ($1)', ['v'])
    ).resolves.toEqual([]);

    expect(vistos[0]).toMatch(/json_agg\(row_to_json/);
    expect(vistos[1]).not.toMatch(/json_agg/);
    expect(vistos[1]).toContain('INSERT INTO x (a) VALUES (');
    expect(vistos[1]).toContain(":'p1'");
  });

  it('refuses a non-staging database URL', () => {
    expect(() => validarUrlStaging(URL_PRODUCCION)).toThrow(/staging|produccion/i);
    expect(() => validarUrlStaging(URL_STAGING)).not.toThrow();
  });

  it('propagates a non-zero psql exit', async () => {
    const ejecutor = crearEjecutorStaging({
      url: URL_STAGING,
      cwd: '/tmp',
      ejecutarProceso: async () => ({
        stdout: '',
        stderr: 'ERROR: boom',
        code: 1,
      }),
    });
    await expect(ejecutor.consultar('SELECT 1')).rejects.toThrow(/boom/);
  });
});
