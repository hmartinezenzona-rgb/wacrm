// In-process serialization of EnZona sends per source card (keyed by the EnZona card uuid).
// PER-PROCESS ONLY: it avoids overlapping sends on one card inside this Node process. It is NOT the
// double-payment guard; that lives in the database (one attempt per operation + beneficiary, see
// migration 450) and in the EnZona `ref` idempotency.

const tails = new Map<string, Promise<unknown>>();

export function withCardLock<T>(key: string, task: () => Promise<T>): Promise<T> {
  const prev = tails.get(key) ?? Promise.resolve();
  const run = prev.then(task, task);
  const tail = run.catch(() => undefined);
  tails.set(key, tail);
  void tail.then(() => {
    if (tails.get(key) === tail) tails.delete(key);
  });
  return run;
}
