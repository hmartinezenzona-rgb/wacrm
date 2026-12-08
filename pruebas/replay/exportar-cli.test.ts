// Tests for the replay export CLI argument forms (WU15 follow-up).
//
// Both `--clave valor` and `--clave=valor` are accepted, and bare flags keep working.
import { describe, expect, it } from 'vitest';

import { leerArgumento } from './exportar';

describe('exportar: argumentos CLI', () => {
  it('accepts both --clave valor and --clave=valor for paths', () => {
    expect(leerArgumento(['--datos', '/tmp/volcado.json'], 'datos')).toBe(
      '/tmp/volcado.json'
    );
    expect(leerArgumento(['--datos=/tmp/volcado.json'], 'datos')).toBe(
      '/tmp/volcado.json'
    );
    expect(leerArgumento(['--salida', '/tmp/casos'], 'salida')).toBe('/tmp/casos');
    expect(leerArgumento(['--salida=/tmp/casos'], 'salida')).toBe('/tmp/casos');
    expect(leerArgumento(['--llave', '/tmp/llave.json'], 'llave')).toBe(
      '/tmp/llave.json'
    );
    expect(leerArgumento(['--llave=/tmp/llave.json'], 'llave')).toBe(
      '/tmp/llave.json'
    );
  });

  it('keeps bare flags and never consumes the next flag as a value', () => {
    expect(
      leerArgumento(['--autorizado-por-dueno'], 'autorizado-por-dueno')
    ).toBe('');
    expect(leerArgumento(['--imprimir-consulta'], 'imprimir-consulta')).toBe('');
    expect(leerArgumento([], 'autorizado-por-dueno')).toBeNull();
    expect(leerArgumento(['--datos', '--salida=/tmp/x'], 'datos')).toBe('');
  });
});
