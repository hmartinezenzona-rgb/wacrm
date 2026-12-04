import { describe, expect, it } from "vitest";
import { withCardLock } from "./lock";

const tick = () => new Promise((r) => setTimeout(r, 5));

describe("withCardLock", () => {
  it("serializes tasks on the same key", async () => {
    const log: string[] = [];
    const task = (name: string) => async () => {
      log.push(`start ${name}`);
      await tick();
      log.push(`end ${name}`);
      return name;
    };
    const out = await Promise.all([withCardLock("c1", task("a")), withCardLock("c1", task("b"))]);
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
    await Promise.all([withCardLock("c1", task("a")), withCardLock("c2", task("b"))]);
    expect(log.slice(0, 2)).toEqual(["start a", "start b"]);
  });
  it("keeps going after a failed task and propagates its error", async () => {
    await expect(withCardLock("c3", async () => { throw new Error("boom"); })).rejects.toThrow("boom");
    await expect(withCardLock("c3", async () => "ok")).resolves.toBe("ok");
  });
});
