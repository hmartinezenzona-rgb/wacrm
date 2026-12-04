import { afterEach, describe, expect, it } from "vitest";
import { accountEnvKey, resolveAccountEndpoint } from "./config";

afterEach(() => {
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
