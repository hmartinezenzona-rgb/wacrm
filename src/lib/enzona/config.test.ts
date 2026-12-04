import { afterEach, describe, expect, it } from "vitest";
import { accountEnvKey, enzonaSendMode, resolveAccountEndpoint } from "./config";

afterEach(() => {
  delete process.env.ENZONA_MODE;
  delete process.env.ENZONA_API_OSMANY_URL;
  delete process.env.ENZONA_API_OSMANY_KEY;
  delete process.env.ENZONA_API_MY_ACC_URL;
  delete process.env.ENZONA_API_MY_ACC_KEY;
});

describe("accountEnvKey", () => {
  it("uppercases and maps dashes to underscores", () => {
    expect(accountEnvKey("osmany")).toBe("OSMANY");
    expect(accountEnvKey("my-acc")).toBe("MY_ACC");
  });
});

describe("resolveAccountEndpoint", () => {
  it("reads url and key from the environment at call time", () => {
    process.env.ENZONA_API_OSMANY_URL = "http://127.0.0.1:9001/";
    process.env.ENZONA_API_OSMANY_KEY = "k";
    expect(resolveAccountEndpoint("osmany")).toEqual({ ok: true, url: "http://127.0.0.1:9001", key: "k" });
    delete process.env.ENZONA_API_OSMANY_KEY;
    expect(resolveAccountEndpoint("osmany")).toEqual({ ok: false, error: "not_configured" });
  });
  it("is not configured when the url is missing or blank", () => {
    process.env.ENZONA_API_OSMANY_KEY = "k";
    expect(resolveAccountEndpoint("osmany")).toEqual({ ok: false, error: "not_configured" });
    process.env.ENZONA_API_OSMANY_URL = "  ";
    expect(resolveAccountEndpoint("osmany")).toEqual({ ok: false, error: "not_configured" });
  });
  it("resolves dashed account names", () => {
    process.env.ENZONA_API_MY_ACC_URL = "http://h:1";
    process.env.ENZONA_API_MY_ACC_KEY = "k2";
    expect(resolveAccountEndpoint("my-acc")).toEqual({ ok: true, url: "http://h:1", key: "k2" });
  });
});

describe("enzonaSendMode (fail-safe)", () => {
  it("only the exact value `enviar` allows real money", () => {
    process.env.ENZONA_MODE = "enviar";
    expect(enzonaSendMode()).toBe("enviar");
  });
  it.each([undefined, "", " ", "validar", "ENVIAR", "Enviar", " enviar", "enviar ", "enviar\n", "send", "true", "1", "produccion"])(
    "%j is validate-only",
    (value) => {
      if (value === undefined) delete process.env.ENZONA_MODE;
      else process.env.ENZONA_MODE = value;
      expect(enzonaSendMode()).toBe("validar");
    },
  );
  it("is read at call time", () => {
    process.env.ENZONA_MODE = "enviar";
    expect(enzonaSendMode()).toBe("enviar");
    delete process.env.ENZONA_MODE;
    expect(enzonaSendMode()).toBe("validar");
  });
});
