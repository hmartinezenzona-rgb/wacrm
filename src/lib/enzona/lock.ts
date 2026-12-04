// In-process serialization of EnZona work per EnZona ACCOUNT (key `account:<enzona_account>`), used by BOTH the send and
// the capture: the capture shoots the LATEST operation of the account, so no other send of that account may land between
// a send and its capture. PER-PROCESS ONLY: it avoids overlaps inside this Node process. It is NOT the
// double-payment guard; that lives in the database (one attempt per operation + beneficiary, see
// migration 450) and in the EnZona `ref` idempotency.

const tails = new Map<string, Promise<unknown>>();

export function withKeyedLock<T>(key: string, task: () => Promise<T>): Promise<T> {
  const prev = tails.get(key) ?? Promise.resolve();
  const run = prev.then(task, task);
  const tail = run.catch(() => undefined);
  tails.set(key, tail);
  void tail.then(() => {
    if (tails.get(key) === tail) tails.delete(key);
  });
  return run;
}

/** The one lock of an EnZona account, shared by sends and captures. */
export function withAccountLock<T>(account: string, task: () => Promise<T>): Promise<T> {
  return withKeyedLock(`account:${account}`, task);
}
