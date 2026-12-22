// Genera sql/aplicar-comisiones-parametrizacion.sql, para pegar en el SQL Editor
// de US TEST. Una sola sentencia DO: o entra todo o no entra nada. Aplica lo que
// falte de 20261221000001, 20261221000002, 20261222000001 y 20261222000002.
//   node scripts/comisiones/build-aplicar-parametrizacion.mjs
import { readFileSync, writeFileSync } from 'node:fs';

const url = (p) => new URL(`../../${p}`, import.meta.url);
const VERSIONES = [
  ['20261221000001', 'commission_payment_selection', `to_regclass('public.commission_sale_payments') IS NULL`],
  ['20261221000002', 'commission_settled_outside', `NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='commission_sale_payments' AND column_name='outcome')`],
  ['20261222000001', 'commission_parametrization', 'true'], // idempotente
  ['20261222000002', 'commission_extras', 'true'], // idempotente
];
const pasos = VERSIONES.map(([v, nombre, falta], i) => {
  const sql = readFileSync(url(`supabase/migrations/${v}_${nombre}.sql`), 'utf8').replace(/\r/g, '');
  if (sql.includes('$paso')) throw new Error(`${v}: usa el delimitador $paso`);
  return `
  -- ${v}_${nombre}
  IF ${falta} THEN
    EXECUTE replace($paso${i}$
${sql}
$paso${i}$, chr(13), '');
  END IF;
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('${v}', '${nombre}', ARRAY['-- aplicada por sql/aplicar-comisiones-parametrizacion.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;`;
}).join('\n');

const foto = `(SELECT count(*) || ':' || COALESCE(md5(string_agg(c::text, '|' ORDER BY s.id)), '-') FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c)`;

writeFileSync(url('sql/aplicar-comisiones-parametrizacion.sql'), `-- ============================================================================
-- Comisiones parametrizables — para US TEST (ykducvvcjzdpoojxlsig).
-- GENERADO por scripts/comisiones/build-aplicar-parametrizacion.mjs: no editar.
--
-- Pegar ENTERO en el SQL Editor y ejecutar. Es atomico: si algo falla no queda
-- nada aplicado. Se puede correr dos veces. Al final devuelve una tabla de
-- controles: todos tienen que decir OK.
-- ============================================================================
DO $aplicar$
DECLARE v_antes text; v_despues text; v_vacias boolean;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);
  -- BR prod tiene su propio pase (simulacro + controles): este script no es para ahi.
  IF EXISTS (SELECT 1 FROM public.commission_settings WHERE liquidation_prefix = 'PRUEBA-' AND company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6')
     AND current_setting('app.ensayo', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'ABORTADO: esta base parece BR produccion. Este script es para US test.';
  END IF;
  IF to_regprocedure('public.commission_admin_fee_for(uuid,text,date)') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta 20261007000001 (sql/aplicar-comisiones-reporte-test.sql).';
  END IF;
  v_antes := ${foto};
${pasos}

  -- Con las tablas nuevas vacias, ningun calculo puede cambiar.
  EXECUTE 'SELECT NOT EXISTS (SELECT 1 FROM public.commission_sale_types) AND NOT EXISTS (SELECT 1 FROM public.commission_salesperson_rates)' INTO v_vacias;
  v_despues := ${foto};
  IF v_vacias AND v_antes IS DISTINCT FROM v_despues THEN
    RAISE EXCEPTION 'ABORTADO: cambio algun calculo existente (% / %). No se aplico nada.', v_antes, v_despues;
  END IF;
END
$aplicar$;

-- Que la API vea las tablas y RPCs nuevas sin esperar.
NOTIFY pgrst, 'reload schema';

SELECT control, CASE WHEN ok THEN 'OK' ELSE 'FALTA' END AS estado FROM (VALUES
  ('grilla "Pago" (20261221000001)', to_regclass('public.commission_sale_payments') IS NOT NULL),
  ('"Ya liquidada" (20261221000002)', EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'commission_sale_payments_outcome_check')),
  ('tabla commission_types con RLS', COALESCE((SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.commission_types')), false)),
  ('tabla commission_sale_types con RLS', COALESCE((SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.commission_sale_types')), false)),
  ('tabla commission_salesperson_rates con RLS', COALESCE((SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.commission_salesperson_rates')), false)),
  ('la clasificacion solo se escribe por RPC', NOT has_table_privilege('authenticated', 'public.commission_sale_types', 'INSERT,UPDATE,DELETE')),
  ('columna viatico habitual', EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='commission_salespeople' AND column_name='monthly_allowance')),
  ('columnas de avisos', 2 = (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='commission_settings' AND column_name IN ('alert_start_days','alert_duplicate_months'))),
  ('calculo con tipos y % con vigencia', pg_get_functiondef('public.commission_calculate_sale(uuid)'::regprocedure) LIKE '%type_without_rule%'),
  ('calculo no expuesto a la API', NOT has_function_privilege('authenticated', 'public.commission_calculate_sale(uuid)', 'EXECUTE')),
  ('RPC commission_create_type', has_function_privilege('authenticated', 'public.commission_create_type(uuid,text,text,text,text,numeric,numeric,text,numeric,date)', 'EXECUTE') AND NOT has_function_privilege('anon', 'public.commission_create_type(uuid,text,text,text,text,numeric,numeric,text,numeric,date)', 'EXECUTE')),
  ('RPC commission_set_sales_type', has_function_privilege('authenticated', 'public.commission_set_sales_type(uuid[],text)', 'EXECUTE') AND NOT has_function_privilege('anon', 'public.commission_set_sales_type(uuid[],text)', 'EXECUTE')),
  ('RPC commission_sale_alerts', has_function_privilege('authenticated', 'public.commission_sale_alerts(uuid,uuid,date,date)', 'EXECUTE') AND NOT has_function_privilege('anon', 'public.commission_sale_alerts(uuid,uuid,date,date)', 'EXECUTE')),
  ('tabla commission_bonus_tiers con RLS', COALESCE((SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.commission_bonus_tiers')), false)),
  ('RPC de viatico y bonificacion', 2 = (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('commission_period_extras','commission_apply_extras') AND has_function_privilege('authenticated', oid, 'EXECUTE') AND NOT has_function_privilege('anon', oid, 'EXECUTE')))
) AS t(control, ok);
`, 'utf8');
console.log('OK sql/aplicar-comisiones-parametrizacion.sql');
