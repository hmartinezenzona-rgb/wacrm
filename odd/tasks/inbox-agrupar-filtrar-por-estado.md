# Inbox: agrupar y filtrar chats por estado de operación

## Objetivo
En la lista de chats del inbox, permitir **filtrar** y **agrupar** las conversaciones por el estado de su operación abierta más relevante ("Listo para transferir", "Incidencia", etc.), no por el `status` de la conversación.

## Problema
El dueño quiere ver de un vistazo qué chats tienen una operación en un estado concreto (p. ej. "listo para transferir" o "incidencia") sin abrir cada hilo. La lista ya mostraba un chip de estado por fila, pero no dejaba filtrar ni agrupar por él.

## Por qué
- El "estado" al que se refiere el dueño es el **estado efectivo de la operación** (`EffectiveStatus`), no `ConversationStatus` (`open/pending/closed`).
- Los chips ya se cargaban una sola vez por lista (`operationStatuses`, vía `openOperationStatusByConversation` + `fetchBoard`), así que filtrar/agrupar no añade consultas nuevas.

## Alcance
- Filtro de estado: dropdown de selección única (Todos / Sin operación / los 9 `EffectiveStatus`).
- Agrupado por estado: toggle que divide la lista en secciones con encabezado (punto de color + label + conteo).
- Ambos por defecto apagados (Todos / sin agrupar): **cero regresión** al comportamiento actual.

## Restricciones / decisiones
- Orden de grupos = `URGENCY` (más urgente primero); "Sin operación" al final. Reutiliza el mismo orden del chip.
- El filtro de estado se aplica en `filtered` después del filtro de propiedad y antes de tags/empresa/búsqueda.
- Texto de UI en español; identificadores/comentarios en inglés.

## Checklist

- [x] T1 — Exportar `URGENCY` desde `open-operation-status.ts` (orden de grupos).
- [x] T2 — Añadir `statusDotClass` (relleno sólido por tono) en `status-tone.ts`.
- [x] T3 — Nuevo módulo puro `conversation-status-groups.ts`: `filterByEstado` + `groupByStatus` + `EstadoFiltro`.
- [x] T4 — Tests del módulo puro (7 pruebas).
- [x] T5 — Cablear en `conversation-list.tsx`: estado `filtroEstado`/`agruparPorEstado`, filtro en `filtered`, memo `grupos`, dropdown "Estado", toggle "Agrupar por estado", render agrupado vs plano.
- [x] T6 — Claves i18n `estadoFilter`/`allStatuses`/`noOperation`/`groupByStatus` en `messages/es.json` y `en.json`.

## Aceptación
- Filtro por estado muestra solo los chats de ese grupo; "Sin operación" muestra los chats sin operación abierta.
- "Agrupar por estado" renderiza secciones con encabezados, más-urgente-primero, "Sin operación" al final.
- Sin filtro ni agrupado: comportamiento idéntico al actual.

## Verificación
- `npx vitest run src/lib/inbox/conversation-status-groups.test.ts` → 7/7.
- `npx vitest run src/components/inbox src/lib/inbox src/i18n` → 63 archivos, 881 pruebas OK.
- `npx tsc --noEmit` → limpio.
- `npx eslint <archivos>` → 0 errores (2 avisos preexistentes en `conversation-list.tsx`).
- Staging (panel local 3100 + fixtures PRUEBA): el dueño vio el filtro "Estado" y el agrupado con 3 conversaciones (ready_to_transfer, incident, collecting_information). Fixtures limpiados, 0 filas PRUEBA restantes.

## Próximo paso
- Commit work-unit en rama de feature (no en `master`).

