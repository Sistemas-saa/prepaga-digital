// Genera, a partir de supabase/migrations/20261222000001_commission_parametrization.sql:
//   sql/produccion-comisiones-parametrizacion-SIMULACRO.sql  (aplica, prueba y revierte)
//   sql/produccion-comisiones-parametrizacion.sql            (pase real)
//   node scripts/produccion/build-comisiones-parametrizacion.mjs
//
// UNA sentencia DO (atomica), lock_timeout 3 s, md5 del texto de la migracion,
// md5 de la funcion que reemplaza, foto ctid+xmin de ventas y comisiones, y
// comparacion del calculo de TODAS las ventas antes/despues.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const url = (p) => new URL(`../../${p}`, import.meta.url);
const VERSION = '20261222000001', NOMBRE = 'commission_parametrization';
const mig = readFileSync(url(`supabase/migrations/${VERSION}_${NOMBRE}.sql`), 'utf8').replace(/\r/g, '').trim();
if (mig.includes('$paso$')) throw new Error('La migracion usa el delimitador $paso$');
const md5 = createHash('md5').update(mig, 'utf8').digest('hex');

const EMP = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
const ADMIN = 'a76c7352-0b1b-4db6-9b4a-f1659f4aeee5', SARA = '615cc9fa-b035-4b19-a00b-cec55a23fa2d';
const CALC_PROD = 'e060f5a81355360b4240a47a8ef846e4'; // md5(prosrc) en BR prod, 2026-12-22

const filasDe = (ts) => ts.map((t) =>
  `(SELECT '${t}:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.${t})`).join(` || ' ' ||\n    `);
const NEGOCIO = filasDe(['sales', 'clients', 'beneficiaries', 'signature_links']);
const COMIS = filasDe(['commission_settings', 'commission_salespeople', 'commission_rules', 'commission_admin_fees', 'commission_plan_settings',
  'commission_periods', 'commission_items', 'commission_period_adjustments', 'commission_sale_payments']);
const CALC = `(SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c)`;

const PRUEBA = `
  -- 5. Prueba funcional con datos reales (SOLO simulacro: se revierte todo)
  PERFORM set_config('request.jwt.claims', '{"sub":"${ADMIN}","role":"authenticated"}', true);
  UPDATE public.commission_settings SET accrual_event = 'inicio_contrato_pagado', contract_start_from = '2026-12-01' WHERE company_id = '${EMP}';
  PERFORM set_config('role', 'authenticated', true);
  PERFORM public.commission_create_type('${EMP}', 'sim_convenio', 'Convenio', 'CONV', 'percent', 30, NULL, 'net_of_fee_and_tax', 0, '2026-01-01');
  SELECT g.sale_id INTO v_id FROM public.commission_payment_candidates('${EMP}', '${SARA}', '2026-12-01', '2026-12-31') g
   WHERE g.error_code IS NULL ORDER BY g.contract_number LIMIT 1;
  IF v_id IS NULL THEN RAISE EXCEPTION 'FALLO a: no hay venta de prueba'; END IF;
  IF public.commission_set_sales_type(ARRAY[v_id], 'sim_convenio') <> 1 THEN RAISE EXCEPTION 'FALLO a: clasificar'; END IF;
  PERFORM public.commission_set_sales_paid(ARRAY[v_id], true);
  v_per := public.commission_generate_period('${EMP}', '${SARA}', '2026-12-01', '2026-12-31');
  SELECT string_agg(x.alert || '=' || x.n, ' ') INTO v_avisos FROM (
    SELECT al.alert, count(*) n FROM public.commission_salespeople sp
    CROSS JOIN LATERAL public.commission_sale_alerts('${EMP}', sp.salesperson_id, '2026-12-01', '2026-12-31') al GROUP BY 1 ORDER BY 1) x;
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_type(ARRAY[v_id], NULL);
  EXCEPTION WHEN OTHERS THEN v_ok := SQLERRM LIKE '%ya esta liquidada%'; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO c: dejo reclasificar una venta liquidada'; END IF;
  INSERT INTO public.commission_salesperson_rates (company_id, salesperson_id, percent, valid_from) VALUES ('${EMP}', '${SARA}', 80, '2026-12-01');
  PERFORM set_config('request.jwt.claims', '{"sub":"${SARA}","role":"authenticated"}', true);
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_type(ARRAY[v_id], 'reingreso');
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO d: una vendedora pudo clasificar'; END IF;
  PERFORM set_config('role', 'none', true);
  IF (SELECT count(*) FROM public.commission_items i JOIN public.sales s ON s.id = i.sale_id
      WHERE i.period_id = v_per AND i.sale_id = v_id AND i.sale_type = 'sim_convenio' AND i.commission_amount = round(s.total_amount / 1.1 * 0.30, 0)) <> 1
     OR (SELECT count(*) FROM public.commission_items i WHERE i.period_id = v_per) <> 1 THEN
    RAISE EXCEPTION 'FALLO b: el borrador no liquido el convenio al 30 %%'; END IF;
  IF EXISTS (SELECT 1 FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c
             WHERE s.salesperson_id = '${SARA}' AND s.id <> v_id AND c.error_code IS NULL AND c.rule_id IS NULL
               AND c.percent <> CASE WHEN s.sale_date >= '2026-12-01' THEN 80 ELSE 50 END) THEN
    RAISE EXCEPTION 'FALLO e: el porcentaje con vigencia no respeta la fecha'; END IF;
  -- Sin tipos ni % con vigencia, el calculo vuelve a ser el de siempre.
  DELETE FROM public.commission_salesperson_rates; DELETE FROM public.commission_sale_types;
  IF v_calc IS DISTINCT FROM ${CALC} THEN RAISE EXCEPTION 'FALLO f: el calculo no volvio al original'; END IF;
  IF v_negocio IS DISTINCT FROM ${NEGOCIO} THEN RAISE EXCEPTION 'FALLO g: el circuito toco ventas, clientes, adherentes o firmas'; END IF;
`;

const armar = (simulacro) => `-- ${simulacro ? 'SIMULACRO (NO APLICA NADA): termina en el error "SIMULACRO OK". ' : ''}BR PROD: parametros de comisiones.
-- GENERADO por scripts/produccion/build-comisiones-parametrizacion.mjs. NO EDITAR A MANO.
-- Destino: ejiycfqxgtrzaysgpzmx. Todo o nada. Evitar los minutos :00 y :30.
DO $pase$
DECLARE
  v_sql text; v_negocio text; v_comis text; v_calc text;
  v_id uuid; v_per uuid; v_ok boolean; v_avisos text;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones
  IF to_regclass('public.commission_types') IS NOT NULL THEN RAISE EXCEPTION 'ABORTADO: ya esta aplicado'; END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.commission_calculate_sale(uuid)'::regprocedure) <> '${CALC_PROD}' THEN
    RAISE EXCEPTION 'ABORTADO: commission_calculate_sale no es la version esperada'; END IF;
  v_sql := btrim(replace($paso$
${mig}
$paso$, chr(13), ''), chr(10));
  IF md5(v_sql) <> '${md5}' THEN RAISE EXCEPTION 'ABORTADO: el texto de la migracion llego alterado (md5 %)', md5(v_sql); END IF;

  -- 1. Foto
  v_negocio := ${NEGOCIO};
  v_comis := ${COMIS};
  v_calc := ${CALC};

  -- 2. Migracion y registro
  EXECUTE v_sql;
  INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
  VALUES ('${VERSION}', '${NOMBRE}', ARRAY['-- aplicada por sql/produccion-comisiones-parametrizacion.sql']) ON CONFLICT (version) DO NOTHING;

  -- 3. Ninguna fila existente cambio
  IF v_negocio IS DISTINCT FROM ${NEGOCIO} THEN RAISE EXCEPTION 'ABORTADO: cambio una venta, cliente, adherente o firma'; END IF;
  IF v_comis IS DISTINCT FROM ${COMIS} THEN RAISE EXCEPTION 'ABORTADO: cambio una fila de comisiones'; END IF;

  -- 4. Ninguna comision cambio
  IF v_calc IS DISTINCT FROM ${CALC} THEN RAISE EXCEPTION 'ABORTADO: cambio el calculo de alguna venta'; END IF;
${simulacro ? `${PRUEBA}
  RAISE EXCEPTION 'SIMULACRO OK: todo revertido. Calculo %; avisos de diciembre: %', v_calc, COALESCE(v_avisos, 'ninguno');` : ''}
END
$pase$;
${simulacro ? '' : `NOTIFY pgrst, 'reload schema';
SELECT control, CASE WHEN ok THEN 'OK' ELSE 'FALTA' END AS estado FROM (VALUES
  ('3 tablas nuevas con RLS', 3 = (SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relname IN ('commission_types','commission_sale_types','commission_salesperson_rates') AND relrowsecurity)),
  ('la clasificacion solo se escribe por RPC', NOT has_table_privilege('authenticated', 'public.commission_sale_types', 'INSERT,UPDATE,DELETE')),
  ('calculo nuevo y no expuesto', (SELECT prosrc LIKE '%type_without_rule%' FROM pg_proc WHERE oid = 'public.commission_calculate_sale(uuid)'::regprocedure) AND NOT has_function_privilege('authenticated', 'public.commission_calculate_sale(uuid)', 'EXECUTE')),
  ('3 RPC: authenticated si, anon no', 3 = (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('commission_create_type','commission_set_sales_type','commission_sale_alerts') AND has_function_privilege('authenticated', oid, 'EXECUTE') AND NOT has_function_privilege('anon', oid, 'EXECUTE'))),
  ('version registrada', EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '${VERSION}')),
  ('modo sin cambios (venta_completada)', (SELECT accrual_event FROM public.commission_settings WHERE company_id = '${EMP}') = 'venta_completada'),
  ('PRUEBA-000001: borrador, 17 ventas, 3.749.183', EXISTS (SELECT 1 FROM public.commission_periods p WHERE p.liquidation_number = 'PRUEBA-000001' AND p.status::text = 'borrador' AND (SELECT count(*) || '/' || sum(i.commission_amount)::bigint FROM public.commission_items i WHERE i.period_id = p.id) = '17/3749183'))
) AS t(control, ok);
`}`;

for (const [f, s] of [['sql/produccion-comisiones-parametrizacion-SIMULACRO.sql', true], ['sql/produccion-comisiones-parametrizacion.sql', false]]) {
  writeFileSync(url(f), armar(s), 'utf8');
  console.log('OK', f, armar(s).length, 'caracteres');
}
