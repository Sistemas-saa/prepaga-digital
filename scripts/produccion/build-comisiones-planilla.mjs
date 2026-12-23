// Genera, a partir de supabase/migrations/20261223000001_commission_planilla.sql:
//   sql/produccion-comisiones-planilla-SIMULACRO.sql  (aplica, prueba y revierte)
//   sql/produccion-comisiones-planilla.sql            (pase real)
//   node scripts/produccion/build-comisiones-planilla.mjs
//
// UNA sentencia DO (atomica), lock_timeout 3 s, md5 del texto de la migracion, foto ctid+xmin de ventas y comisiones, y
// comparacion del calculo de TODAS las ventas antes/despues. No carga ningun parametro: eso se hace desde la pantalla.
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const url = (p) => new URL(`../../${p}`, import.meta.url);
const VERSION = '20261223000001', NOMBRE = 'commission_planilla';
const mig = readFileSync(url(`supabase/migrations/${VERSION}_${NOMBRE}.sql`), 'utf8').replace(/\r/g, '').trim();
if (mig.includes('$paso$') || mig.includes('$pase$')) throw new Error('La migracion usa un delimitador reservado');
const md5 = createHash('md5').update(mig, 'utf8').digest('hex');

const EMP = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
const ADMIN = 'a76c7352-0b1b-4db6-9b4a-f1659f4aeee5', ROSSANA = 'e7e53469-76cd-4d07-8e4c-65fc62bbd862', JORGE = '440c7b05-6579-45f2-bfe0-55bc4b8edd4f';

const filasDe = (ts) => ts.map((t) =>
  `(SELECT '${t}:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.${t})`).join(` || ' ' ||\n    `);
const NEGOCIO = filasDe(['sales', 'clients', 'beneficiaries', 'signature_links', 'plan_changes']);
const COMIS = filasDe(['commission_settings', 'commission_salespeople', 'commission_rules', 'commission_admin_fees', 'commission_plan_settings',
  'commission_periods', 'commission_items', 'commission_period_adjustments', 'commission_sale_payments', 'commission_types', 'commission_sale_types',
  'commission_salesperson_rates', 'commission_bonus_tiers']);
const CALC = `(SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c)`;
/** Falla el simulacro si la comision de la linea no es la esperada. */
const espera = (letra, id, monto) => `SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('${EMP}', '${JORGE}', '2026-12-01', '2026-12-31') l WHERE l.entry_id = ${id};
  IF v_monto IS DISTINCT FROM ${monto} THEN RAISE EXCEPTION 'FALLO ${letra}: comision % y se esperaba ${monto}', v_monto; END IF;`;
const debeFallar = (letra, sql, texto) => `v_ok := false;
  BEGIN ${sql}
  EXCEPTION WHEN OTHERS THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO ${letra}: ${texto}'; END IF;`;
const linea = (cols, vals) => `INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, ${cols}) VALUES ('${EMP}', '${JORGE}', '2026-12-01', 'SIMULACRO', ${vals}) RETURNING id INTO v_id;`;

const PRUEBA = `
  -- 5. Prueba funcional (SOLO simulacro: se revierte todo). Jorge: 20 % del neto.
  PERFORM set_config('request.jwt.claims', '{"sub":"${ADMIN}","role":"authenticated"}', true);
  PERFORM set_config('role', 'authenticated', true);
  ${linea('type_code, gross_amount, admin_fee', `'alta_adherente', 205000, 15000`)}
  ${espera('a', 'v_id', 34545)}
  UPDATE public.commission_manual_entries SET percent = 50 WHERE id = v_id;
  ${espera('b', 'v_id', 86364)}
  UPDATE public.commission_manual_entries SET percent = NULL, fixed_amount = 50000 WHERE id = v_id;
  ${espera('c', 'v_id', 50000)}
  INSERT INTO public.commission_agreements (company_id, code, name, percent, admin_fee) VALUES ('${EMP}', 'SIMULACRO', 'Simulacro', 30, 0) RETURNING id INTO v_conv;
  UPDATE public.commission_manual_entries SET fixed_amount = NULL, admin_fee = NULL, gross_amount = 165000, agreement_id = v_conv WHERE id = v_id;
  ${espera('d', 'v_id', 45000)}
  -- Cambio de plan por diferencia: tramos 0 -> 50.000, 100.000 -> 100.000, 200.000 -> la diferencia; si baja, 0.
  INSERT INTO public.commission_plan_change_tiers (company_id, min_difference, amount) VALUES ('${EMP}', 0, 50000), ('${EMP}', 100000, 100000), ('${EMP}', 200000, NULL);
  INSERT INTO public.commission_rules (company_id, salesperson_id, sale_type, calc_mode, base, valid_from, priority, is_active) VALUES ('${EMP}', '${JORGE}', 'cambio_plan', 'difference', 'sale_total_amount', '2026-11-29', 1000, true);
  ${[[565000, 365000, 200000], [565000, 294000, 271000], [500000, 350000, 100000], [500000, 499000, 50000], [500000, 600000, 0]].map(([g, p, c], i) =>
    `${linea('type_code, gross_amount, previous_amount', `'cambio_plan', ${g}, ${p}`)}\n  ${espera(`e${i + 1}`, 'v_id', c)}`).join('\n  ')}
  -- Genera, queda congelado y no se puede editar lo liquidado.
  v_per := public.commission_generate_period('${EMP}', '${JORGE}', '2026-12-01', '2026-12-31');
  IF (SELECT count(*) FROM public.commission_items WHERE period_id = v_per AND manual_entry_id IS NOT NULL) <> 6 THEN RAISE EXCEPTION 'FALLO f: faltan lineas en la liquidacion'; END IF;
  IF (SELECT count(*) FROM public.commission_export_rows(ARRAY[v_per]) x WHERE x.is_manual) <> 6 THEN RAISE EXCEPTION 'FALLO g: el Excel no trae las lineas'; END IF;
  ${debeFallar('h', 'UPDATE public.commission_manual_entries SET gross_amount = 1 WHERE id = v_id;', 'se edito una linea ya liquidada')}
  PERFORM public.commission_annul_period(v_per, 'Simulacro');
  UPDATE public.commission_manual_entries SET gross_amount = 700000 WHERE id = v_id;
  ${espera('i', 'v_id', 100000)}
  -- Una vendedora no puede cargar ni ver lineas de otra persona.
  PERFORM set_config('request.jwt.claims', '{"sub":"${ROSSANA}","role":"authenticated"}', true);
  ${debeFallar('j', linea('type_code, gross_amount', `'venta_nueva', 1`), 'una vendedora pudo cargar una linea')}
  IF EXISTS (SELECT 1 FROM public.commission_manual_entries) THEN RAISE EXCEPTION 'FALLO k: una vendedora ve lineas cargadas'; END IF;
  PERFORM set_config('role', 'none', true);
  IF v_calc IS DISTINCT FROM ${CALC} THEN RAISE EXCEPTION 'FALLO l: cambio el calculo de una venta'; END IF;
  IF v_negocio IS DISTINCT FROM ${NEGOCIO} THEN RAISE EXCEPTION 'FALLO m: el circuito toco ventas, clientes, adherentes o firmas'; END IF;
`;

const armar = (simulacro) => `-- ${simulacro ? 'SIMULACRO (NO APLICA NADA): termina en el error "SIMULACRO OK". ' : ''}BR PROD: liquidar comisiones igual que la planilla.
-- GENERADO por scripts/produccion/build-comisiones-planilla.mjs. NO EDITAR A MANO.
-- Destino: ejiycfqxgtrzaysgpzmx. Todo o nada. Evitar los minutos :00 y :30. Reversa: sql/produccion-comisiones-planilla-REVERTIR.sql
DO $pase$
DECLARE
  v_sql text; v_negocio text; v_comis text; v_calc text;
  v_id uuid; v_conv uuid; v_per uuid; v_ok boolean; v_monto numeric;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones
  IF to_regclass('public.commission_bonus_tiers') IS NULL THEN RAISE EXCEPTION 'ABORTADO: falta viatico y bonificacion (20261222000002)'; END IF;
  IF to_regclass('public.commission_manual_entries') IS NOT NULL THEN RAISE EXCEPTION 'ABORTADO: ya esta aplicado'; END IF;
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
  VALUES ('${VERSION}', '${NOMBRE}', ARRAY['-- aplicada por sql/produccion-comisiones-planilla.sql']) ON CONFLICT (version) DO NOTHING;

  -- 3. Ninguna fila existente cambio
  IF v_negocio IS DISTINCT FROM ${NEGOCIO} THEN RAISE EXCEPTION 'ABORTADO: cambio una venta, cliente, adherente o firma'; END IF;
  IF v_comis IS DISTINCT FROM ${COMIS} THEN RAISE EXCEPTION 'ABORTADO: cambio una fila de comisiones'; END IF;

  -- 4. Ninguna comision cambio
  IF v_calc IS DISTINCT FROM ${CALC} THEN RAISE EXCEPTION 'ABORTADO: cambio el calculo de alguna venta'; END IF;
${simulacro ? `${PRUEBA}
  RAISE EXCEPTION 'SIMULACRO OK: todo revertido. 17 comprobaciones en verde';` : ''}
END
$pase$;
${simulacro ? '' : `NOTIFY pgrst, 'reload schema';
SELECT control, CASE WHEN ok THEN 'OK' ELSE 'FALTA' END AS estado FROM (VALUES
  ('4 tablas nuevas con RLS', 4 = (SELECT count(*) FROM pg_class WHERE relrowsecurity AND oid IN (to_regclass('public.commission_agreements'), to_regclass('public.commission_plan_change_tiers'), to_regclass('public.commission_sale_details'), to_regclass('public.commission_manual_entries')))),
  ('anon sin acceso', NOT has_table_privilege('anon', 'public.commission_manual_entries', 'SELECT') AND NOT has_function_privilege('anon', 'public.commission_export_rows(uuid[])', 'EXECUTE')),
  ('ningun trigger nuevo en ventas', NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.sales'::regclass AND tgname LIKE 'commission%')),
  ('sin parametros cargados: nada cambia', NOT EXISTS (SELECT 1 FROM public.commission_agreements) AND NOT EXISTS (SELECT 1 FROM public.commission_settings WHERE sale_total_excludes_fee)),
  ('version registrada', EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '${VERSION}'))
) AS t(control, ok);
`}`;

for (const [f, s] of [['sql/produccion-comisiones-planilla-SIMULACRO.sql', true], ['sql/produccion-comisiones-planilla.sql', false]]) {
  writeFileSync(url(f), armar(s), 'utf8');
  console.log('OK', f, armar(s).length, 'caracteres');
}
