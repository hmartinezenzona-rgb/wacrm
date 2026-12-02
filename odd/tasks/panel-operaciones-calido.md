# Operations panel redesign: warm dark, labelled actions

## Objective

Make the chat operations panel easier to understand and use: one clear next action, ambiguous and destructive actions behind a labelled menu, worded confirmations, readable sizes, and a warm dark ground scoped to the panel.

## Problem

Today the expanded card shows five icon-only toolbar buttons (Trash, ListChecks, Split, Flag, Pencil) plus three icons per beneficiary; confirmations are icon-only check/X pairs, even for delete, close and force; inputs are underline fields in about 230 px; text goes down to 10-11 px.

## Why

The owner (2026-12-01) chose this direction on the mockup canvas https://claude.ai/artifact/NW8dATjY1teZjiwAno5HqU (artboards Recorrido-calido and Estados). Decisions: Option C structure, warm dark ground for the panel only, no progress/step bar, card beneficiaries carry no name.

## Scope (authorized)

- Panel files under `src/components/inbox/operations/` and the panel column width in `src/components/inbox/contact-sidebar.tsx`.
- Warm tokens scoped to the panel, dark mode only; light mode keeps today's colours with the new structure.
- Geist and Geist Mono loaded for the panel only (amounts, TransID, card numbers, counts in mono).

## Out of scope (keep exactly as today)

- History block: "Historial (n)" toggle, "Mostrar {count} más", history card lines. Owner said it already looks right.
- Status labels and tones, the "Cotizado" line, empty/loading/error copy, all behaviour, roles, RPCs, bell defaults.
- Any shared component outside the panel (for example `ConfirmCancelButtons` users elsewhere): add a panel variant instead of changing it.
- No stepper, no "Reintentar" button (pending owner decision).

## Constraints

- Behaviour rules verified 2026-12-01 (Engram "Operations panel behaviour rules the redesign must keep"): effective vs raw status gates, role gates (admin-only close, delete, force verify, closed-op edit), service-specific add forms, bell defaults.
- Accessibility: text ≥ 12 px, icon buttons ≥ 36 px, field borders ≥ 3:1 (#6b685f on #0b0b0a), placeholder #8a877d, visible focus ring, aria-label on every icon-only button.
- Warm palette: ground #0b0b0a, card #121211, active card #171716, border #2a2926, text #faf9f5, muted #a3a197, badge #1f1f1d; violet only for the primary button and the active-card border.

## TDD

- Mode: strict, enabled. Source: owner's global configuration (`Strict TDD Mode: enabled`).
- Runner: `npx vitest run <path>` (`npm test` = `vitest run`).
- Behaviour changes (menu items per role and status, worded confirm labels) need RED then GREEN. Pure styling needs no new test but existing tests must stay green.

## Tasks

- [x] T1 Warm panel scope: panel-scoped tokens (dark only), Geist/Geist Mono for the panel, column 280 → 320 px on desktop. Commit 331adae5. Checks: vitest operations+contact-sidebar 47 files / 764 tests pass; typecheck clean; eslint 0 errors (2 pre-existing warnings in contact-sidebar.tsx).
- [x] T2 Card header: mono amounts; replace the Trash/ListChecks/Split/Flag icon toolbar with a labelled "Más acciones" menu (same visibility rules); keep the Pencil icon. Commit 4e83a9e3. RED: 25 tests failed before the implementation. Checks: vitest operations+contact-sidebar 47 files / 771 tests pass; typecheck clean; eslint 0 errors.
- [x] T3 Beneficiary rows: one labelled ⋯ menu per beneficiary (Editar, Mover, Quitar) with the same rules; copy buttons stay icon-only. Commit 28bf6d41. RED: about 40 tests failed before the implementation. Checks: vitest src/components/inbox 50 files / 808 tests pass; typecheck clean; eslint 0 errors (1 pre-existing warning).
- [x] T4 Worded confirmations in the panel: delete, close manually, group close, force verify, remove beneficiary: a sentence saying what happens, "Volver" and a labelled action button. Commit 666e9ef0. RED: 18 tests failed before the implementation. New `worded-confirm.tsx` (ConfirmCancelButtons untouched). Checks: vitest src/components/inbox 51 files / 815 tests pass; typecheck clean; eslint 0 errors.
- [x] T5 Forms and sizes: boxed inputs in panel forms, 36 px icon buttons, 12 px minimum text, deposit verification shown as a "next step" box. Commit 3fe55f5d. RED: the next-step box test failed first; three styling tests that asserted the old underline/32 px look were updated to the new look. Left at 11 px on purpose (out of scope): Cotizado line, history completed line, paid-by-third-party line, StatusChip, history MixedSendBlock title. Checks: full vitest 332 files / 4576 tests pass; typecheck clean; eslint 0 errors.
- [ ] T6 Local check on staging data (`infra/deployment/panel-local-staging.sh`, port 3100) with the owner. First look (2026-12-01): the owner said it is "practically the same panel": T1-T5 restyled but kept the old order and hierarchy. Reopened as T7-T9.
- [x] T7 Open-card hierarchy: header (mono amount, mono meta line, Pencil + Más acciones), status chip, then a "Siguiente paso" box right under the status that holds the single primary action for the effective status (relocated existing controls plus a one-line explanation; no new behaviour). Commit e844a59c. RED: 20 of 21 card tests failed before the implementation, plus 6 container/section tests for the host. New `next-step.ts` (pure step resolver, table-tested), `next-step-box.tsx`; the deposit block portals its verify box, and the chat-receipt attach action, into the box (`nextStepHost`/`hostMode`/`onData` props, same state and requests). Checks: vitest src/components/inbox 53 files / 869 tests pass; typecheck clean; eslint 0 errors.
- [x] T8 Summary rows: everything else in the open card becomes short collapsible rows ("Depósito", "Entregar a", "Detalles" for plans and combo cost) with a one-line summary; rows auto-open when they hold what the next step needs. Commit fae910f3. RED: 10 row tests failed before the implementation. Closed rows stay mounted (`hidden`), so the deposit review and open forms keep their state. "Detalles" holds only the combo cost for an open card: the CUP and USD plans live inside the complete form (they share its source-card and blocked state), and the third-party line and `CupPlanBlock` render only for completed operations, which keep the old layout. Checks: vitest src/components/inbox 54 files / 879 tests pass; typecheck clean; eslint 0 errors.
- [x] T9 Closed open-cards: collapsed card shows amount, chip and one mono "Siguiente: …" line; the expanded card is visibly lifted from the others. History cards keep today's rendering. Commit 566dc4c1. RED: 9 tests failed before the implementation. Checks: vitest src/components/inbox 55 files / 894 tests pass (operations folder 51 files / 854); typecheck clean; eslint 0 errors (1 pre-existing warning in remittance-operation-card.test.tsx).
- [x] T10 Match the approved mockup: single-line header, no next-step box, primary action at the end. Commit e71d9401. Owner overrides of the mockup: no "Siguiente paso" label/box, primary action at the end of the card. RED: 27 tests failed before the implementation (24 layout, plus next-step auto-open, deposit section title, rows). Header line 1 is one non-wrapping line with the quoted destination amount (currency alone when null); meta line; chip 12px (`StatusChip size="panel"`); chevron as 36px icon button after More actions and Pencil; deposit verify and chat-receipt attach live in the Deposit row, the add form in Deliver to; close form and the "Completar transferencia" button at the end. Removed `next-step-box.tsx`, the box strings and the deposit host props; `next-step.ts` stays for the collapsed "Siguiente: ..." line and row auto-open. Checks: vitest operations 51 files / 861 tests pass; vitest src/components/inbox 55 files / 900 tests pass; full vitest 336 files / 4660 tests pass; typecheck clean; eslint 0 errors (1 pre-existing warning in remittance-operation-card.test.tsx).

## Acceptance criteria

- Every action reachable today is still reachable by the same roles in the same statuses; nothing new is reachable.
- The history block renders exactly as before.
- `npx vitest run src/components/inbox/operations` green; `npm run typecheck` green; lint clean on changed files.

## Checks

- `npx vitest run src/components/inbox/operations`
- `npx vitest run src/components/inbox/contact-sidebar.test.tsx`
- `npm run typecheck`
- `npx eslint <changed files>`

## Delivery

- Branch `feat/panel-operaciones-calido` from `feat/pago-por-tercero` (ebe9266d). One work-unit commit per task.
- Forecast above 400 authored lines: the PR strategy is asked before any PR; nothing is pushed until the owner decides after the local check.
- RDD: off (default), so no native review runs.

## Progress

- 2026-12-01: document created; no code yet.
- 2026-12-01: T1-T5 implemented, one commit each; T6 (local check with the owner) pending.
- 2026-12-01: owner checked locally: changes too small to notice. Cause: the brief listed restyles, not the mockup's hierarchy. Owner approved rebuilding the card structure (T7-T9). Staging fixture for the check: PRUEBA panel calido, 59902530101, conversation da29ffb6-f5dc-4b38-8015-2880ae23d949 (clean up after T6).
- 2026-12-01: T7-T9 implemented, one commit each (e844a59c, fae910f3, 566dc4c1). T6 pending.
- 2026-12-01: owner compared the built card with the mockup and rejected it; T10 rebuilt the header, removed the next-step box and moved the primary action to the end. T6 pending.

## Next step

T6: look at it again locally on staging data with the owner (not verified in a browser yet; jsdom tests only).
