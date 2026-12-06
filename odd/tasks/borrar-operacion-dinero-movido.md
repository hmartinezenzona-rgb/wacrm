# Delete an operation that already moved money — 2026-12-05

## Objective

Let an owner/admin delete (soft-delete) any operation that is not closed, from the operations panel, including `ready_to_transfer` / `transferring` and operations with a verified (consumed) deposit. When money already moved, the confirmation shows an explicit warning and requires an acknowledgment before the action unlocks.

## Problem

The owner asked to delete an operation from the panel and the option was not there. `crm_eliminar_operacion` (migrations 190/191) refuses `ready_to_transfer`, `transferring`, `completed`, `cancelled`, and any operation holding a consumed deposit; the card mirrors that rule and hides "Eliminar operación". Both operations currently open in production are `ready_to_transfer` and already moved money (one verified deposit, one EnZona attempt in state `sent`), so the option was invisible on every card he could see.

## Scope

- `supabase/migrations/484_borrar-operacion-dinero-movido.sql` (+ `ROLLBACK-484-*`, staging assertion)
- `src/components/inbox/operations/remittance-operation-card.tsx` (visibility + warning input)
- `src/components/inbox/operations/operation-closing-control.tsx` (warning + acknowledgment)
- `messages/es.json`, `messages/en.json`
- `src/lib/remittance-operations/delete-refusal.ts` (the verified-deposit refusal no longer exists)
- Tests: card, closing control, delete-refusal

Out of scope: hard-deleting rows; releasing or annulling the deposit; changing the EnZona attempt; the history view; roles other than owner/admin.

## Constraints

- Soft delete only: status `cancelled` + `remittance_admin_audit` row. Deposit and EnZona records stay in the database (owner decision 2026-12-05).
- Owner decision: the option is allowed for every non-closed operation, with an extra acknowledgment when money already moved — not restricted to the owner role.
- `completed` and `cancelled` stay non-deletable (client hides, server refuses).
- Spanish copy in `es.json`, English parity in `en.json`.
- Apply the migration to staging before the app; production apply and publish need a separate explicit go-ahead.
- Do not touch unrelated dirty files in the worktree.

## Tasks

- [x] T1 — Client tests (RED): ready_to_transfer/transferring now show "Eliminar operación"; completed/cancelled still hidden; the delete form warns and keeps the confirm locked until the acknowledgment is checked; messages exist in both languages. Evidence: 5 failures after writing the tests (card visibility x2, money-moved flag, closing warning, refusal mapping).
- [x] T2 — Client (GREEN): `canDelete` allows every non-closed status; `moneyMoved` computed from status + receipts; `OperationClosingControl` renders the warning and the acknowledgment checkbox; `deleteRefusal.verifiedDeposit` removed. Evidence: 257/257 in the three touched suites; message parity 4/4.
- [x] T3 — Migration 484: `crm_eliminar_operacion` keeps the role check and the completed/cancelled refusal, drops the `ready_to_transfer`/`transferring` and consumed-deposit refusals; ROLLBACK restores the 191 body; self-reverting staging assertion proves the new behavior and the surviving guards. Evidence: staging `dry-run OK`, `apply OK`, `assertion OK`, `rollback OK (md5 igual al previo)`; function md5 `cbb973bbc954`.
- [x] T4 — Staging: apply migration + assertion, run the operations suites serially, typecheck. Evidence: 1122/1122 tests in `src/components/inbox/operations` + `src/lib/remittance-operations` (68 files, `--no-file-parallelism`), typecheck clean.
- [ ] T5 — Production: apply migration 484, then publish the panel (separate explicit go-ahead).

## Checks

- `npx vitest run src/components/inbox/operations --no-file-parallelism`
- `npm run typecheck`
- `infra/db/staging-migracion.sh aplicar ...` + assertion ending `ALL PASS (rolled back on purpose)`

## Progress

- 2026-12-05: feature document created; owner picked "permitir con advertencia" (any non-closed operation, deposit and EnZona records stay).
- 2026-12-05: client + migration 484 implemented and verified on staging (T1–T4). Pending: production apply and publish, with a separate go-ahead.
