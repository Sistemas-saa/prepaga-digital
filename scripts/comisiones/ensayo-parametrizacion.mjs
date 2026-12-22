// Ensayo de 20261222000001_commission_parametrization.sql en PGlite (Postgres en
// WASM: no toca ninguna base remota).
//   npm i --no-save @electric-sql/pglite@0.5.9
//   node scripts/comisiones/ensayo-parametrizacion.mjs
import { PGlite } from '@electric-sql/pglite';
import { readFileSync } from 'node:fs';

const R = (p) => readFileSync(new URL(`../../${p}`, import.meta.url), 'utf8').replace(/\r/g, '');
const db = new PGlite();
let fallas = 0;
const ok = (c, m, extra) => { console.log(`${c ? 'OK  ' : 'FAIL'} ${m}${c || extra === undefined ? '' : ' -> ' + JSON.stringify(extra)}`); if (!c) fallas++; };
const q = async (sql, p) => (await db.query(sql, p)).rows;
const falla = async (sql, re, m) => {
  try { await db.query(sql); ok(false, m, 'no fallo'); } catch (e) { ok(re.test(e.message), m, e.message); }
};

const EMP = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
const U = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const ADMIN = U(1), SARA = U(2), OTRA = U(3), VENDEDORUSR = U(4);
const como = (uid) => db.exec(`SELECT set_config('test.uid', '${uid ?? ''}', false)`);

await db.exec(R('scripts/produccion/ensayo/mock-prod.sql'));
await db.exec(`
  CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULLIF(current_setting('test.uid', true), '')::uuid $$;
  ALTER TABLE public.sales ADD COLUMN IF NOT EXISTS maternity_bonus boolean DEFAULT false;
  ALTER TABLE public.clients ADD COLUMN IF NOT EXISTS client_type text DEFAULT 'persona';
  ALTER TABLE public.beneficiaries ADD COLUMN IF NOT EXISTS status text DEFAULT 'active';
  CREATE TABLE IF NOT EXISTS public.company_currency_settings (company_id uuid PRIMARY KEY, currency_code varchar(3) DEFAULT 'PYG', decimal_places integer DEFAULT 0);
  GRANT USAGE ON SCHEMA auth, public TO authenticated; GRANT SELECT ON public.sales TO authenticated;
`);
const MIGR = ['202608040001_commission_01_schema', '202608040002_commission_02_integrity', '202608040003_commission_03_rpcs', '202608040004_commission_04_rls_grants',
  '20260804175027_commission_security_hardening', '20260804175810_commission_rls_policy_consolidation', '20260804190000_commission_fix_list_salespeople_email_cast',
  '20260804200000_commission_currency_rounding', '20260804210000_commission_remove_promoter_types', '20260804220000_commission_salesperson_default_percent',
  '20260819000003_commission_sale_type_snapshot', '20261007000001_commission_report_additive', '20261221000001_commission_payment_selection', '20261221000002_commission_settled_outside'];
for (const m of MIGR) { try { await db.exec(R(`supabase/migrations/${m}.sql`)); } catch (e) { console.log('ERROR en', m, e.message, e.where ?? ''); process.exit(1); } }

// ---- datos ----------------------------------------------------------------
await db.exec(`ALTER TABLE public.sales DISABLE TRIGGER USER; ALTER TABLE public.sales DROP CONSTRAINT IF EXISTS sales_titular_amount_positive_when_active; ALTER TABLE public.clients DISABLE TRIGGER USER;`);
await db.exec(`
  INSERT INTO public.companies (id, name) VALUES ('${EMP}', 'SAMAP') ON CONFLICT DO NOTHING;
  INSERT INTO auth.users VALUES ('${ADMIN}'), ('${SARA}'), ('${OTRA}'), ('${VENDEDORUSR}');
  INSERT INTO public.profiles (id, company_id, first_name, email) VALUES ('${ADMIN}','${EMP}','Admin','a@x'),('${SARA}','${EMP}','Sara','s@x'),('${OTRA}','${EMP}','Otra','o@x'),('${VENDEDORUSR}','${EMP}','V','v@x');
  INSERT INTO public.user_roles (user_id, role) VALUES ('${ADMIN}','admin'),('${SARA}','vendedor'),('${OTRA}','vendedor'),('${VENDEDORUSR}','vendedor');
  INSERT INTO public.plans (id, company_id, name, price) VALUES ('${U(50)}','${EMP}','Beta',310000);
  INSERT INTO public.commission_settings (company_id, is_enabled, accrual_event, contract_start_from, liquidation_prefix) VALUES ('${EMP}', true, 'inicio_contrato_pagado', '2026-12-01', 'PRUEBA-');
  INSERT INTO public.commission_plan_settings (company_id, plan_id, group_type) VALUES ('${EMP}','${U(50)}','INDIVIDUAL');
  INSERT INTO public.commission_salespeople (company_id, salesperson_id, default_percent, default_base) VALUES ('${EMP}','${SARA}',50,'net_of_fee_and_tax'),('${EMP}','${OTRA}',100,'sale_total_amount');
  INSERT INTO public.commission_admin_fees (company_id, sale_type, amount, valid_from) SELECT '${EMP}', t, 0, '2026-01-01' FROM unnest(ARRAY['venta_nueva','reingreso','alta_adherente','cambio_plan']) t;
  INSERT INTO public.commission_rules (company_id, sale_type, calc_mode, fixed_amount, base, valid_from) VALUES ('${EMP}','cambio_plan','fixed',50000,'sale_total_amount','2026-01-01');
`);
let n = 100;
const venta = async ({ dni, total, tipo = 'venta_nueva', venta = '2026-12-05', inicio = '2026-12-01', notas = null, vend = SARA, estado = 'completado' }) => {
  const c = U(n++), s = U(n++);
  await db.query(`INSERT INTO public.clients (id, company_id, first_name, last_name, dni) VALUES ($1,$2,'C',$3,$4)`, [c, EMP, String(n), dni]);
  await db.query(`INSERT INTO public.sales (id, company_id, client_id, plan_id, salesperson_id, status, total_amount, sale_type, sale_date, contract_start_date, notes, contract_number) VALUES ($1,$2,$3,$4,$5,$6::text::public.sale_status,$7,$8,$9,$10,$11,$12)`,
    [s, EMP, c, U(50), vend, estado, total, tipo, venta, inicio, notas, `N-${n}`]);
  return s;
};
const comun = await venta({ dni: '1', total: 390000 });
const conv = await venta({ dni: '2', total: 190000 });
const cp = await venta({ dni: '3', total: 1550000, notas: 'Cambio de Plan ' });
const rei = await venta({ dni: '4', total: 640000, tipo: 'reingreso' });
const inc = await venta({ dni: '5', total: 220000, tipo: 'alta_adherente' });
const cpReal = await venta({ dni: '6', total: 600000, tipo: 'cambio_plan' });
const anio2000 = await venta({ dni: '7', total: 495000, inicio: '2000-12-10' });
const anio2027 = await venta({ dni: '8', total: 900000, inicio: '2027-12-01' });
const antes = await venta({ dni: '9', total: 300000, venta: '2026-12-02', inicio: '2026-11-01' });
const dup1 = await venta({ dni: '4196554', total: 340000, venta: '2026-11-18', inicio: '2026-11-01' });
const dup2 = await venta({ dni: '4.196.554 ', total: 340000, venta: '2026-12-02' });
const sinTipo = await venta({ dni: '10', total: 100000, tipo: null });
const otraV = await venta({ dni: '11', total: 500000, vend: OTRA });

const foto = () => q(`SELECT s.id, c.* FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c ORDER BY s.id`);
const filas = () => q(`SELECT (SELECT md5(string_agg(t::text,'|' ORDER BY t::text)) FROM public.sales t) s, (SELECT md5(string_agg(t::text,'|' ORDER BY t::text)) FROM public.clients t) c, (SELECT md5(string_agg(t::text,'|' ORDER BY t::text)) FROM public.commission_rules t) r`);
await como(ADMIN);
const f0 = await foto(), v0 = await filas();
const prev = (s = SARA, a = '2026-12-01', b = '2026-12-31') => q(`SELECT * FROM public.commission_payment_candidates('${EMP}','${s}','${a}','${b}')`);
const g0 = await prev();

ok((await q(`SELECT md5(prosrc) h FROM pg_proc WHERE proname='commission_calculate_sale'`))[0].h === 'e060f5a81355360b4240a47a8ef846e4', 'el punto de partida es la funcion que corre en BR prod (md5 del 2026-12-22)');

// ---- pase a BR prod ------------------------------------------------------------
// Mismos scripts que se corren en prod, con las personas de este ensayo.
await db.exec(`CREATE SCHEMA IF NOT EXISTS supabase_migrations; CREATE TABLE IF NOT EXISTS supabase_migrations.schema_migrations (version text PRIMARY KEY, name text, statements text[]);
  CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::json->>'sub', NULLIF(current_setting('test.uid', true), ''))::uuid $$;`);
const deProd = (f) => R(f).replaceAll('a76c7352-0b1b-4db6-9b4a-f1659f4aeee5', ADMIN).replaceAll('615cc9fa-b035-4b19-a00b-cec55a23fa2d', SARA);
await falla(deProd('sql/produccion-comisiones-parametrizacion-SIMULACRO.sql'), /^SIMULACRO OK/, 'simulacro de prod: termina en SIMULACRO OK');
ok((await q(`SELECT to_regclass('public.commission_types') t`))[0].t === null && JSON.stringify(await foto()) === JSON.stringify(f0), 'el simulacro no dejo nada');
await falla(deProd('sql/produccion-comisiones-parametrizacion-SIMULACRO.sql').replace('Catalogo de tipos', 'Catalogo de tipo'), /llego alterado/, 'un caracter cambiado en la migracion: aborta');
const cProd = (await db.exec(deProd('sql/produccion-comisiones-parametrizacion.sql'))).at(-1).rows;
ok(cProd.length === 7 && cProd.slice(0, 5).every((x) => x.estado === 'OK'), 'pase real de prod: controles de estructura OK', cProd);
ok(JSON.stringify(await foto()) === JSON.stringify(f0), 'pase real de prod: calculo identico');

// ---- migracion ------------------------------------------------------------
const MIG = R('supabase/migrations/20261222000001_commission_parametrization.sql');
await db.exec(MIG);
ok(JSON.stringify(await foto()) === JSON.stringify(f0), `calculo identico antes/despues (${f0.length} ventas)`);
ok(JSON.stringify(await prev()) === JSON.stringify(g0), 'grilla identica antes/despues');
await db.exec(MIG);
ok(JSON.stringify(await foto()) === JSON.stringify(f0), 'es idempotente (aplicada dos veces)');

const calc = async (s) => (await q(`SELECT * FROM public.commission_calculate_sale('${s}')`))[0];
const auth = async (uid, sql) => { await como(uid); await db.exec('SET ROLE authenticated'); try { return (await db.query(sql)).rows; } finally { await db.exec('RESET ROLE'); await como(ADMIN); } };
const authFalla = async (uid, sql, re, m) => { try { await auth(uid, sql); ok(false, m, 'no fallo'); } catch (e) { ok(re.test(e.message), m, e.message); } };

// ---- tipos ------------------------------------------------------------------
await auth(ADMIN, `SELECT public.commission_create_type('${EMP}','convenio','Convenio','CONV','percent',30,NULL,'net_of_fee_and_tax',0,'2026-01-01')`);
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],'convenio')`);
let r = await calc(conv);
ok(Number(r.commission_amount) === 51818 && r.sale_type === 'convenio' && !r.error_code, 'convenio: 190.000 / 1,1 x 30 % = 51.818 (igual a la planilla)', r);
ok(Number((await calc(comun)).commission_amount) === 177273, 'la venta comun sigue en 177.273');
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${cp}']::uuid[],'cambio_plan')`);
ok(Number((await calc(cp)).commission_amount) === 50000, 'venta nueva reclasificada a cambio de plan: 50.000');
ok((await q(`SELECT sale_type FROM public.sales WHERE id='${cp}'`))[0].sale_type === 'venta_nueva', 'sales.sale_type no se toco');
await db.exec(`INSERT INTO public.commission_types (company_id, code, name) VALUES ('${EMP}','po','PO')`);
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${comun}']::uuid[],'po')`);
ok((await calc(comun)).error_code === 'type_without_rule', 'tipo sin regla: error, no cae en el 50 %');
await db.exec(`INSERT INTO public.commission_rules (company_id, salesperson_id, calc_mode, percent, base, valid_from, priority) VALUES ('${EMP}','${SARA}','percent',77,'sale_total_amount','2026-01-01',99)`);
ok((await calc(comun)).error_code === 'type_without_rule', 'una regla generica prioritaria no se aplica a un tipo propio');
ok(Number((await calc(conv)).commission_amount) === 51818, 'el convenio no lo pisa una regla generica del vendedor');
await db.exec(`DELETE FROM public.commission_rules WHERE percent=77`);
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${comun}']::uuid[],NULL)`);
ok(Number((await calc(comun)).commission_amount) === 177273, 'quitar la clasificacion vuelve al calculo original');
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${conv}','${comun}']::uuid[],'reingreso')`);
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${comun}']::uuid[],'venta_nueva')`);
ok((await q(`SELECT 1 FROM public.commission_sale_types WHERE sale_id='${comun}'`)).length === 0, 'elegir el tipo original borra la clasificacion');
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],'convenio')`);

await falla(`SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],'inventado')`, /no existe o esta inactivo/, 'tipo inexistente rechazado');
await db.exec(`UPDATE public.commission_types SET is_active=false WHERE code='po'`);
await falla(`SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],'po')`, /no existe o esta inactivo/, 'tipo inactivo rechazado');
await falla(`INSERT INTO public.commission_types (company_id, code, name) VALUES ('${EMP}','venta_nueva','x')`, /reserved/, 'no se puede pisar un tipo del sistema');
await falla(`SELECT public.commission_create_type('${EMP}','malo','Malo',NULL,'percent',30,NULL,'net_of_fee_and_tax',NULL,'2026-01-01')`, /null value/, 'crear tipo sin gasto falla...');
ok((await q(`SELECT 1 FROM public.commission_types WHERE code='malo'`)).length === 0, '...y no deja nada a medias');

// ---- permisos ---------------------------------------------------------------
await authFalla(VENDEDORUSR, `SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],'reingreso')`, /./, 'un vendedor no puede clasificar');
await authFalla(VENDEDORUSR, `SELECT public.commission_create_type('${EMP}','v','V',NULL,'percent',1,NULL,'sale_total_amount',NULL,'2026-01-01')`, /row-level security|policy/, 'un vendedor no puede crear tipos');
await authFalla(VENDEDORUSR, `SELECT * FROM public.commission_sale_alerts('${EMP}','${SARA}','2026-12-01','2026-12-31')`, /./, 'un vendedor no ve los avisos');
await authFalla(ADMIN, `INSERT INTO public.commission_sale_types (sale_id, company_id, type_code) VALUES ('${rei}','${EMP}','x')`, /permission denied/, 'la clasificacion solo se escribe por RPC');
await authFalla(ADMIN, `UPDATE public.commission_types SET code='otro' WHERE code='convenio'`, /permission denied/, 'el codigo de un tipo no se cambia');
ok((await q(`SELECT has_function_privilege('anon','public.commission_set_sales_type(uuid[],text)','EXECUTE') a, has_function_privilege('anon','public.commission_sale_alerts(uuid,uuid,date,date)','EXECUTE') b, has_table_privilege('anon','public.commission_types','SELECT') c`)).every((x) => !x.a && !x.b && !x.c), 'anon sin acceso');

// ---- % con vigencia ---------------------------------------------------------------
await auth(ADMIN, `INSERT INTO public.commission_salesperson_rates (company_id, salesperson_id, percent, base, valid_from) VALUES ('${EMP}','${SARA}',80,'net_of_fee_and_tax','2026-12-01')`);
ok(Number((await calc(comun)).commission_amount) === 283636, '% nuevo (80) para ventas desde el 01/12');
ok(Number((await calc(dup1)).commission_amount) === 154545, 'una venta de noviembre conserva el 50 %');
ok(Number((await calc(otraV)).commission_amount) === 500000, 'otra vendedora no cambia');
await authFalla(ADMIN, `INSERT INTO public.commission_salesperson_rates (company_id, salesperson_id, percent, valid_from) VALUES ('${EMP}','${VENDEDORUSR}',80,'2026-12-01')`, /foreign key/, '% para un vendedor sin configurar: rechazado');
await auth(ADMIN, `DELETE FROM public.commission_salesperson_rates`);

// ---- avisos ---------------------------------------------------------------------
const avisos = async () => auth(ADMIN, `SELECT * FROM public.commission_sale_alerts('${EMP}','${SARA}','2026-12-01','2026-12-31')`);
let av = await avisos(); const de = (s, a) => av.find((x) => x.sale_id === s && x.alert === a);
ok(de(anio2000, 'fecha_inicio_dudosa')?.in_grid === false, 'avisa inicio en el anio 2000 aunque no este en la grilla');
ok(de(anio2027, 'fecha_inicio_dudosa')?.in_grid === false, 'avisa inicio en 2027');
ok(de(antes, 'inicio_antes_del_corte')?.in_grid === false, 'avisa venta de diciembre con inicio en noviembre');
ok(/mismo importe/.test(de(dup2, 'posible_duplicada')?.detail ?? ''), 'avisa duplicada aunque la cedula tenga puntos y espacios', av);
ok(!de(dup1, 'posible_duplicada'), 'no avisa sobre la de noviembre (fuera de alcance)');
ok(!av.some((x) => [comun, rei, inc, cpReal, conv].includes(x.sale_id)), 'ventas normales sin avisos', av);
ok(!de(cp, 'posible_cambio_plan'), 'cambio de plan ya clasificado: sin aviso');
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${cp}']::uuid[],NULL)`);
av = await avisos(); ok(!!de(cp, 'posible_cambio_plan'), 'cambio de plan sin clasificar: avisa por la nota');
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${cp}']::uuid[],'cambio_plan')`);
await auth(ADMIN, `UPDATE public.commission_settings SET alert_duplicate_months=0`);
av = await avisos(); ok(!av.some((x) => x.alert === 'posible_duplicada'), 'con 0 meses no avisa duplicadas');

// ---- circuito completo ----------------------------------------------------------------
await auth(ADMIN, `SELECT public.commission_set_sales_paid(ARRAY['${comun}','${conv}','${cp}']::uuid[], true)`);
const per = (await auth(ADMIN, `SELECT public.commission_generate_period('${EMP}','${SARA}','2026-12-01','2026-12-31') id`))[0].id;
const items = await q(`SELECT sale_type, commission_amount::int c, rule_snapshot->>'admin_fee' fee, rule_snapshot->>'sale_type' st FROM public.commission_items WHERE period_id='${per}' ORDER BY 2`);
ok(JSON.stringify(items.map((i) => [i.sale_type, i.c])) === JSON.stringify([['cambio_plan', 50000], ['convenio', 51818], ['venta_nueva', 177273]]), 'el borrador liquida cada tipo con su regla', items);
ok(Number(items.find((i) => i.sale_type === 'convenio').fee) === 0, 'el snapshot del convenio guarda su gasto');
await falla(`SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],NULL)`, /ya esta liquidada en PRUEBA-000001/, 'no se puede reclasificar una venta liquidada');
const v1 = await filas();
ok(v1[0].s === v0[0].s && v1[0].c === v0[0].c, 'sales y clients sin un solo cambio en todo el circuito');

// ---- el script para pegar, con CRLF como lo deja el SQL Editor ---------------
const script = readFileSync(new URL('../../sql/aplicar-comisiones-parametrizacion.sql', import.meta.url), 'utf8').replace(/\r?\n/g, '\r\n');
await falla(script.slice(0, script.indexOf('$aplicar$;') + 10), /parece BR produccion/, 'el script se niega a correr en BR produccion');
await db.exec(`SELECT set_config('app.ensayo','on',false)`);
const controles = async (m) => { const c = (await db.exec(script)).at(-1).rows; ok(c.length === 15 && c.every((x) => x.estado === 'OK'), m, c); };
await controles('script re-ejecutado sobre la base ya migrada: 15 controles OK');
// Y desde el estado real de US test: sin ninguna de las tres.
await db.exec(`DELETE FROM public.commission_sale_types; DROP TABLE public.commission_sale_types, public.commission_salesperson_rates, public.commission_types;
  DROP FUNCTION public.commission_payment_candidates(uuid,uuid,date,date); UPDATE public.commission_settings SET accrual_event='venta_completada';
  DROP TABLE public.commission_sale_payments;`);
await db.exec(R('supabase/migrations/20261007000001_commission_report_additive.sql').match(/CREATE OR REPLACE FUNCTION public\.commission_calculate_sale[\s\S]*?\nEND;\n\$\w*\$;/)[0]);
await controles('script desde cero (faltan las 3 migraciones): 15 controles OK');

console.log(fallas ? `\n${fallas} FALLA(S)` : '\nTODO OK'); process.exit(fallas ? 1 : 0);
