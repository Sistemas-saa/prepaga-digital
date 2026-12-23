# Comisiones igual que la planilla mensual

Migración: `supabase/migrations/20261223000001_commission_planilla.sql`. Solo agrega; sin parámetros cargados,
ninguna comisión cambia. No crea triggers ni modifica filas en ventas, clientes o adherentes.

## Pase a producción (`ejiycfqxgtrzaysgpzmx`)

1. `node scripts/produccion/build-comisiones-planilla.mjs` (regenera los dos SQL; no editarlos a mano).
2. Correr `sql/produccion-comisiones-planilla-SIMULACRO.sql`. Debe terminar en el **error** `SIMULACRO OK`: no deja nada aplicado.
3. Correr `sql/produccion-comisiones-planilla.sql`. Las 5 filas del final deben decir `OK`. Evitar los minutos :00 y :30.
4. Desplegar la función `generate-commission-pdf` (suma viático, bonificación y descuentos al total del PDF).
5. Publicar el front. Funciona también contra la base sin la migración: oculta lo nuevo.
6. Cargar los parámetros en Comisiones → Configuración y Reglas (abajo).

Vuelta atrás: `sql/produccion-comisiones-planilla-REVERTIR.sql`. Se niega si ya se cargó algo con lo nuevo.

## Parámetros usados para reproducir noviembre 2026

| Dónde | Valor |
|---|---|
| Configuración → el total de la venta ya viene sin gasto administrativo | Sí. **Sin esto se paga de menos**: el sistema resta el gasto dos veces |
| Gasto administrativo | Venta y reingreso 30.000; inclusión 15.000 por persona |
| Convenios | 30 %, gasto 0 |
| Cambio de plan por diferencia | Desde 0: 50.000; desde 100.000: 100.000; desde 200.000: la diferencia; si baja, 0 |
| Tipos | PO 100 %; Continuidad 20 %; Plan materno 350.000 en Adicional |
| Reglas | Cambio de plan «Según la diferencia de cuota»; Jorge 20 % |
| Ajustes frecuentes | Descuento Carnet 15.000 |

## Uso mensual

1. Nueva liquidación → vendedor y mes. Marcar **Pagó**, elegir el medio de cobro y, si hace falta, **Detalle** (convenio, ID, cuota anterior).
2. **Agregar línea** para lo que no existe como venta: PO, continuidad, inclusiones y cambios de contratos viejos, ventas compartidas.
3. Generar borrador, revisar ajustes, exportar el Excel. Si alguien edita el Excel y el total cambia, «Liquidado en sistema» se pinta.
4. Cerrar y marcar pagada. Pagada es definitiva; cerrada se puede anular y las ventas vuelven a quedar pendientes.

## Excel: qué es fórmula y qué no

- Todo lo calculado es fórmula y lee la hoja `Parametros`: IVA, % por vendedor y tipo, gasto administrativo, convenios,
  tramos de cambio de plan, del viático y de la bonificación.
- **Una celda lleva fórmula solo si da exactamente lo liquidado.** Un gasto, % o monto acordado a mano sale como valor.
  Por eso cambiar un parámetro en el sistema nunca altera el Excel de una liquidación vieja.
- Cambio de plan: la fórmula necesita la cuota anterior (**Detalle**). La diferencia se ve en la columna `Dif. de cuota`.
- Hojas en el orden en que se generaron las liquidaciones. `Fec` = primer día del período, salvo que se elija otra cosa en
  Configuración → Diseño del Excel.
