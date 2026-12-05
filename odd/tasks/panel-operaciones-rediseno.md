# Operations panel redesign — 2026-12

## Objective

Match the approved design canvas (`https://claude.ai/artifact/UMoD5qbse2a9Wor5Cun3MR`) in code: widen the chat operations panel, rebuild the operation card anatomy around one primary action, and change the header to show the deposit amount (GYD) with the payout underneath.

## Problem

The panel lives in a ~288 px rail and exposes up to 9 controls per card header, two unlabeled icon menus, repeated data (amount in 5 places), inconsistent confirmations and 10–11 px key text. The owner reports it is hard to follow.

## Scope

- `src/components/inbox/operations/**` (panel, card, summary rows, group blocks)
- `src/components/inbox/contact-sidebar.tsx` (rail width)
- `src/app/(dashboard)/inbox/page.tsx` only if the rail width is set there
- Panel-scoped tokens in `src/app/globals.css`

Out of scope: chat column redesign, contact list, bot behavior, database migrations.

## Constraints

- Owner-approved mocks are the source of truth: `Main.dc.html` (main panel), `Entregar-expandido.dc.html`, `Combo.dc.html` in the design canvas. Element by element: order, copy, sizes, alignment.
- Header model (owner decision 2026-12-05): big number = deposit amount in GYD; line under it = payout (`50 Zelle`); completed shows total GYD + payout; mixed shows total GYD + `Mixta · N beneficiarios`; combo shows total GYD + `Combo · N entregas`; per-beneficiary amounts appear only when expanded.
- No stepper/progress bar. No "Siguiente paso" box. Primary action sits at the bottom of the operation card.
- Warm panel palette: ground `#0b0b0a`, card `#121211`, card-2 `#171716`, hairline `#2a2926`, text `#faf9f5`, muted `#a3a197`, badge `#1f1f1d`; violet is NOT used in the panel; status keeps semantic tones.
- CTA outline by default (`1px solid #faf9f5`, transparent ground, `#faf9f5` text); filled is the alternative.
- Every interactive change keeps keyboard access, visible focus, `aria-label` on icon-only controls, and `aria-expanded`/`aria-controls` pairs.
- Do not touch unrelated dirty files in the worktree.

## Tasks

- [x] T1 — Rail width: panel column goes to 400 px on `lg+`; mobile sheet unchanged. Evidence: `w-70 lg:w-100` in `contact-sidebar.tsx` (lines 183, 195); `contact-sidebar.test.tsx` 9/9 green; commit `7af55807`.
- [x] T2 — Header model: deposit GYD as the dominant number, payout line under it, TransID moved into the deposit row, mixed/combo labels. Evidence: `card-header-model.ts` + 8 tests; card layout suite 27/27; commit `e9cba339`.
- [x] T3 — Card anatomy: three summary rows (Depósito / Entregar a / Detalles), one labeled actions menu + Editar, CTA full width at card bottom (outline), no next-step block. Evidence: commit `1bb3ba85`; 858 operations tests green; typecheck clean.
- [x] T4 — Visual system, palette: warm tokens scoped to `html[data-mode="dark"] .ops-panel` (`#0b0b0a`, `#121211`, `#171716`, `#2a2926`, `#faf9f5`, `#a3a197`, `#1f1f1d`); light mode untouched by design. Evidence: `globals.css`; 862 operations tests green; commit `f0effdb4`.
- [x] T4b — No violet inside the panel: `panel-outline.ts` gives every operations Button the outline shape; destructive stays destructive. Evidence: commit `64dae14c`; 82/82 in the touched suites.
- [x] T5 — Beneficiaries expanded: name-led rows, amount right in mono with muted unit, ONE `⋯` per beneficiary (`aria-label="Acciones de <name>"`), amounts absent while collapsed. Evidence: `remittance-operation-card.rows.test.tsx` 16/16; commit `60a85ebc`.
- [x] T6 — Grouped and combo detail: combo deliveries show their own amount+unit; mixed members show their delivery under the group header with one shared Depósito row. Evidence: `remittance-operation-card.grouped.test.tsx`; commit `a0133835`. Gap: combo recipients carry no per-delivery service method in the data, so rows show `Combo · <phone>`, not the mock's service labels.
- [x] T7 — EnZona integration (option B): the block renders in the expanded card above the CTA, visible before opening the complete form; its capture lands as the beneficiary's draft through `use-enzona-proof-drafts.ts`, merged by the container without overwriting. Hidden when the operation carries a stored third-party mark. Evidence: commits `ea0e4695` and `111504bc`; 925 operations tests green.

## Checks

- `npx vitest run src/components/inbox/operations`
- `npm run typecheck`
- `npm run lint`
- Visual comparison against the three artboards before reporting done.

## TDD

Mode: enabled (global CLAUDE.md). Runner: `npx vitest run`. RED before each behavior, GREEN, then refactor.

## Delivery

Work-unit commits on `feat/panel-operaciones-rediseno`, one per task, Conventional Commits, tests alongside behavior. Push and PR are the owner's decision.

## Progress

- 2026-12-05: branch created; T1 `7af55807`, T2 `31b28725`, T3 `44856b48`, correction `b5d40665` (862 tests green), palette `11eb8241`. T4b `64dae14c`, T5 `60a85ebc`, T6 `a0133835`. Rebased onto `feat/enzona-payouts` (no conflicts): 919 operations tests green, typecheck clean, lint 0 errors. All tasks closed. Pending: visual check and delivery decision (push/PR).
- 2026-12-05 (owner correction): money uses the panel format, blank grouping and no forced decimals (`13 000`); delivery rows are service-aware — CUP/Clásica/Tropical lead with the card, recarga/saldo lead with the phone and never show a name, and a missing phone is not an error. Commit `b947b0f2`; 926 operations tests green.
