// Genera, a partir de supabase/migrations/20261222000002_commission_extras.sql (viatico y bonificacion):
//   sql/produccion-comisiones-extras-SIMULACRO.sql  (aplica, prueba y revierte)
//   sql/produccion-comisiones-extras.sql            (pase real)
//   node scripts/produccion/build-comisiones-extras.mjs
//
// UNA sentencia DO (atomica), lock_timeout 3 s, md5 del texto de la migracion, foto ctid+xmin de ventas y comisiones, y
// comparacion del calculo de TODAS las ventas antes/despues.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const url = (p) => new URL(`../../${p}`, import.meta.url);
const VERSION = '20261222000002', NOMBRE = 'commission_extras';
const mig = readFileSync(url(`supabase/migrations/${VERSION}_${NOMBRE}.sql`), 'utf8').replace(/\r/g, '').trim();
if (mig.includes('$paso$')) throw new Error('La migracion usa el delimitador $paso$');
const md5 = createHash('md5').update(mig, 'utf8').digest('hex');

const EMP = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
const ADMIN = 'a76c7352-0b1b-4db6-9b4a-f1659f4aeee5', ROSSANA = 'e7e53469-76cd-4d07-8e4c-65fc62bbd862';

const filasDe = (ts) => ts.map((t) =>
  `(SELECT '${t}:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.${t})`).join(` || ' ' ||\n    `);
const NEGOCIO = filasDe(['sales', 'clients', 'beneficiaries', 'signature_links']);
const COMIS = filasDe(['commission_settings', 'commission_salespeople', 'commission_rules', 'commission_admin_fees', 'commission_plan_settings',
  'commission_periods', 'commission_items', 'commission_period_adjustments', 'commission_sale_payments', 'commission_types', 'commission_sale_types', 'commission_salesperson_rates']);
const CALC = `(SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c)`;

const PRUEBA = `
  -- 5. Prueba funcional con datos reales (SOLO simulacro: se revierte todo)
  PERFORM set_config('request.jwt.claims', '{"sub":"${ADMIN}","role":"authenticated"}', true);
  PERFORM set_config('role', 'authenticated', true);
  SELECT array_agg(g.sale_id) INTO v_ids FROM public.commission_payment_candidates('${EMP}', '${ROSSANA}', '2026-12-01', '2026-12-31') g WHERE g.error_code IS NULL;
  IF v_ids IS NULL THEN RAISE EXCEPTION 'FALLO a: no hay ventas de prueba'; END IF;
  PERFORM public.commission_set_sales_paid(v_ids, true);
  v_per := public.commission_generate_period('${EMP}', '${ROSSANA}', '2026-12-01', '2026-12-31');
  SELECT * INTO v_r FROM public.commission_apply_extras(v_per);
  IF cardinality(v_r.applied) <> 0 OR EXISTS (SELECT 1 FROM public.commission_period_adjustments WHERE period_id = v_per) THEN
    RAISE EXCEPTION 'FALLO b: sin parametros agrego algo'; END IF;
  UPDATE public.commission_salespeople SET allowance_per_million = 100000 WHERE company_id = '${EMP}' AND salesperson_id = '${ROSSANA}';
  INSERT INTO public.commission_bonus_tiers (company_id, salesperson_id, min_base, percent) VALUES ('${EMP}', '${ROSSANA}', 4500000, 15), ('${EMP}', '${ROSSANA}', 6000000, 20);
  PERFORM public.commission_apply_extras(v_per);
  PERFORM public.commission_apply_extras(v_per);
  SELECT sum(i.commission_amount) FILTER (WHERE i.sale_type IN ('venta_nueva', 'reingreso', 'alta_adherente')) INTO v_base FROM public.commission_items i WHERE i.period_id = v_per;
  v_pct := CASE WHEN v_base >= 6000000 THEN 20 WHEN v_base >= 4500000 THEN 15 ELSE 0 END;
  SELECT COALESCE(sum(a.amount) FILTER (WHERE a.concept = 'viatico'), 0), COALESCE(sum(a.amount) FILTER (WHERE a.concept = 'bonificacion'), 0)
    INTO v_via, v_bon FROM public.commission_period_adjustments a WHERE a.period_id = v_per;
  IF v_via <> floor(v_base / 1000000) * 100000 OR v_bon <> round(v_base * v_pct / 100, 0) THEN
    RAISE EXCEPTION 'FALLO c: base %, viatico %, bonificacion %', v_base, v_via, v_bon; END IF;
  PERFORM public.commission_add_adjustment(v_per, 'viatico', 'amount', 1);
  IF (SELECT string_agg(a.amount::bigint::text, ',') FROM public.commission_period_adjustments a WHERE a.period_id = v_per AND a.concept = 'viatico') <> '1' THEN
    RAISE EXCEPTION 'FALLO d: el viatico a mano no reemplazo al calculado'; END IF;
  PERFORM set_config('request.jwt.claims', '{"sub":"${ROSSANA}","role":"authenticated"}', true);
  v_ok := false;
  BEGIN PERFORM public.commission_apply_extras(v_per);
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO e: una vendedora pudo calcular'; END IF;
  PERFORM set_config('role', 'none', true);
  IF v_calc IS DISTINCT FROM ${CALC} THEN RAISE EXCEPTION 'FALLO f: cambio el calculo de una venta'; END IF;
  IF v_negocio IS DISTINCT FROM ${NEGOCIO} THEN RAISE EXCEPTION 'FALLO g: el circuito toco ventas, clientes, adherentes o firmas'; END IF;
`;

const armar = (simulacro) => `-- ${simulacro ? 'SIMULACRO (NO APLICA NADA): termina en el error "SIMULACRO OK". ' : ''}BR PROD: viatico y bonificacion de comisiones.
-- GENERADO por scripts/produccion/build-comisiones-extras.mjs. NO EDITAR A MANO.
-- Destino: ejiycfqxgtrzaysgpzmx. Todo o nada. Evitar los minutos :00 y :30.
DO $pase$
DECLARE
  v_sql text; v_negocio text; v_comis text; v_calc text;
  v_ids uuid[]; v_per uuid; v_ok boolean; v_r record; v_base numeric; v_pct numeric; v_via numeric; v_bon numeric;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones
  IF to_regclass('public.commission_types') IS NULL THEN RAISE EXCEPTION 'ABORTADO: falta la parametrizacion (20261222000001)'; END IF;
  IF to_regclass('public.commission_bonus_tiers') IS NOT NULL THEN RAISE EXCEPTION 'ABORTADO: ya esta aplicado'; END IF;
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
  VALUES ('${VERSION}', '${NOMBRE}', ARRAY['-- aplicada por sql/produccion-comisiones-extras.sql']) ON CONFLICT (version) DO NOTHING;

  -- 3. Ninguna fila existente cambio
  IF v_negocio IS DISTINCT FROM ${NEGOCIO} THEN RAISE EXCEPTION 'ABORTADO: cambio una venta, cliente, adherente o firma'; END IF;
  IF v_comis IS DISTINCT FROM ${COMIS} THEN RAISE EXCEPTION 'ABORTADO: cambio una fila de comisiones'; END IF;

  -- 4. Ninguna comision cambio
  IF v_calc IS DISTINCT FROM ${CALC} THEN RAISE EXCEPTION 'ABORTADO: cambio el calculo de alguna venta'; END IF;
${simulacro ? `${PRUEBA}
  RAISE EXCEPTION 'SIMULACRO OK: todo revertido. Rossana diciembre: suma %, viatico %, bonificacion %', v_base::bigint, v_via::bigint, v_bon::bigint;` : ''}
END
$pase$;
${simulacro ? '' : `NOTIFY pgrst, 'reload schema';
SELECT control, CASE WHEN ok THEN 'OK' ELSE 'FALTA' END AS estado FROM (VALUES
  ('tramos de bonificacion con RLS', COALESCE((SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.commission_bonus_tiers')), false)),
  ('2 RPC: authenticated si, anon no', 2 = (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('commission_period_extras','commission_apply_extras') AND has_function_privilege('authenticated', oid, 'EXECUTE') AND NOT has_function_privilege('anon', oid, 'EXECUTE'))),
  ('lo cargado a mano manda', EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'commission_period_adjustments_manual_wins' AND tgenabled = 'O')),
  ('ningun trigger nuevo en ventas', NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.sales'::regclass AND tgname LIKE 'commission%')),
  ('sin parametros cargados: nada cambia', NOT EXISTS (SELECT 1 FROM public.commission_bonus_tiers) AND NOT EXISTS (SELECT 1 FROM public.commission_salespeople WHERE allowance_per_million IS NOT NULL) AND NOT EXISTS (SELECT 1 FROM public.commission_types WHERE counts_for_extras)),
  ('version registrada', EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '${VERSION}')),
  ('PRUEBA-000001: borrador, 17 ventas, 3.749.183', EXISTS (SELECT 1 FROM public.commission_periods p WHERE p.liquidation_number = 'PRUEBA-000001' AND p.status::text = 'borrador' AND (SELECT count(*) || '/' || sum(i.commission_amount)::bigint FROM public.commission_items i WHERE i.period_id = p.id) = '17/3749183'))
) AS t(control, ok);
`}`;

for (const [f, s] of [['sql/produccion-comisiones-extras-SIMULACRO.sql', true], ['sql/produccion-comisiones-extras.sql', false]]) {
  writeFileSync(url(f), armar(s), 'utf8');
  console.log('OK', f, armar(s).length, 'caracteres');
}
