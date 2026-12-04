import { describe, expect, it } from "vitest";
import { withAccountLock, withKeyedLock } from "./lock";

const tick = () => new Promise((r) => setTimeout(r, 5));

describe("withKeyedLock", () => {
  it("serializes tasks on the same key", async () => {
    const log: string[] = [];
    const task = (name: string) => async () => {
      log.push(`start ${name}`);
      await tick();
      log.push(`end ${name}`);
      return name;
    };
    const out = await Promise.all([withKeyedLock("c1", task("a")), withKeyedLock("c1", task("b"))]);
    expect(out).toEqual(["a", "b"]);
    expect(log).toEqual(["start a", "end a", "start b", "end b"]);
  });
  it("does not block other keys", async () => {
    const log: string[] = [];
    const task = (name: string) => async () => {
      log.push(`start ${name}`);
      await tick();
      log.push(`end ${name}`);
    };
    await Promise.all([withKeyedLock("c1", task("a")), withKeyedLock("c2", task("b"))]);
    expect(log.slice(0, 2)).toEqual(["start a", "start b"]);
  });
  it("keeps going after a failed task and propagates its error", async () => {
    await expect(withKeyedLock("c3", async () => { throw new Error("boom"); })).rejects.toThrow("boom");
    await expect(withKeyedLock("c3", async () => "ok")).resolves.toBe("ok");
  });
});

describe("withAccountLock", () => {
  it("serializes work on the same EnZona account whatever it is (send or capture) and not across accounts", async () => {
    const log: string[] = [];
    const task = (name: string) => async () => {
      log.push(`start ${name}`);
      await tick();
      log.push(`end ${name}`);
    };
    await Promise.all([withAccountLock("osmany", task("send")), withAccountLock("osmany", task("capture")), withAccountLock("eliaba", task("other"))]);
    expect(log.indexOf("end send")).toBeLessThan(log.indexOf("start capture"));
    expect(log.indexOf("start other")).toBeLessThan(log.indexOf("end send"));
  });
});
