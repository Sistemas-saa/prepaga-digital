// Ensayo de 20261222000002_commission_extras.sql (viatico y bonificacion) en PGlite
// (Postgres en WASM: no toca ninguna base remota). Los importes esperados son los de
// las planillas de junio y noviembre de 2026.
//   npm i --no-save @electric-sql/pglite@0.5.9
//   node scripts/comisiones/ensayo-extras.mjs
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
  '20260819000003_commission_sale_type_snapshot', '20261007000001_commission_report_additive', '20261221000001_commission_payment_selection', '20261221000002_commission_settled_outside', '20261222000001_commission_parametrization'];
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
const auth = async (uid, sql) => { await como(uid); await db.exec('SET ROLE authenticated'); try { return (await db.query(sql)).rows; } finally { await db.exec('RESET ROLE'); await como(ADMIN); } };
const authFalla = async (uid, sql, re, m) => { try { await auth(uid, sql); ok(false, m, 'no fallo'); } catch (e) { ok(re.test(e.message), m, e.message); } };
await como(ADMIN);

// OTRA cobra 100 % del total: el importe de la venta ES la comision.
const nov = [];
nov.push(await venta({ dni: '1', total: 5000000, vend: OTRA }));
nov.push(await venta({ dni: '2', total: 1000000, tipo: 'reingreso', vend: OTRA }));
nov.push(await venta({ dni: '3', total: 1424545, tipo: 'alta_adherente', vend: OTRA }));
nov.push(await venta({ dni: '4', total: 453000, tipo: 'cambio_plan', vend: OTRA }));
const po = await venta({ dni: '5', total: 66000, vend: OTRA }); nov.push(po);
const conv = await venta({ dni: '6', total: 3300000, vend: SARA });
const sara = [conv, await venta({ dni: '7', total: 2200000, vend: SARA })];

const pagar = (ids) => auth(ADMIN, `SELECT public.commission_set_sales_paid(ARRAY['${ids.join("','")}']::uuid[], true)`);
const generar = async (v) => (await auth(ADMIN, `SELECT public.commission_generate_period('${EMP}','${v}','2026-12-01','2026-12-31') id`))[0].id;
await auth(ADMIN, `SELECT public.commission_create_type('${EMP}','po','PO','PO','percent',100,NULL,'net_of_fee_and_tax',0,'2026-01-01')`);
await auth(ADMIN, `SELECT public.commission_create_type('${EMP}','convenio','Convenio','CONV','percent',30,NULL,'net_of_fee_and_tax',0,'2026-01-01')`);
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${po}']::uuid[],'po')`);
await auth(ADMIN, `SELECT public.commission_set_sales_type(ARRAY['${conv}']::uuid[],'convenio')`);

// ---- pase a BR prod: los mismos scripts, con las personas de este ensayo -----------
await db.exec(`CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::json->>'sub', NULLIF(current_setting('test.uid', true), ''))::uuid $$;`);
const deProd = (f) => R(f).replaceAll('a76c7352-0b1b-4db6-9b4a-f1659f4aeee5', ADMIN).replaceAll('e7e53469-76cd-4d07-8e4c-65fc62bbd862', OTRA);
const huella = async () => JSON.stringify([await q(`SELECT ctid::text c, xmin::text x, * FROM public.sales ORDER BY id`), await q(`SELECT ctid::text c, xmin::text x, * FROM public.commission_salespeople ORDER BY id`), await q(`SELECT count(*) n FROM public.commission_periods`), await q(`SELECT count(*) n FROM public.commission_sale_payments`)]);
const h0 = await huella();
await falla(deProd('sql/produccion-comisiones-extras-SIMULACRO.sql').replace(/\n/g, '\r\n'), /^SIMULACRO OK: todo revertido\. Rossana diciembre: suma 7424545, viatico 700000, bonificacion 1484909/, 'simulacro de prod (con CRLF): SIMULACRO OK y los importes de la planilla');
ok(await huella() === h0 && (await q(`SELECT to_regclass('public.commission_bonus_tiers') t`))[0].t === null, 'el simulacro no dejo nada, ni una fila de ventas tocada');
await falla(deProd('sql/produccion-comisiones-extras-SIMULACRO.sql').replace('1. Parametros', '1. Parametro'), /llego alterado/, 'un caracter cambiado: aborta');
{
  await db.exec('BEGIN');
  const c = (await db.exec(deProd('sql/produccion-comisiones-extras.sql'))).at(-1).rows;
  ok(c.length === 7 && c.slice(0, 6).every((y) => y.estado === 'OK'), 'pase real: controles OK (el 7 es el borrador que solo existe en prod)', c);
  const s = JSON.parse(await huella()), s0 = JSON.parse(h0);
  ok(JSON.stringify(s[0]) === JSON.stringify(s0[0]), 'pase real: ninguna fila de ventas reescrita');
  await falla(deProd('sql/produccion-comisiones-extras.sql').split('$pase$;')[0] + '$pase$;', /ya esta aplicado/, 'correrlo dos veces: aborta');
  await db.exec('ROLLBACK');
}
await pagar([...nov, ...sara]);
const per = await generar(OTRA), perSara = await generar(SARA);
// Un ajuste a mano anterior a la migracion: tiene que quedar igual.
await auth(ADMIN, `SELECT public.commission_add_adjustment('${per}','recupero','amount',281818)`);

const todo = async () => JSON.stringify([
  await q(`SELECT s.id, c.* FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c ORDER BY s.id`),
  await q(`SELECT * FROM public.commission_items ORDER BY id`), await q(`SELECT * FROM public.commission_periods ORDER BY id`),
  await q(`SELECT id, period_id, concept, calc_mode, amount, sign, notes FROM public.commission_period_adjustments ORDER BY id`),
  await q(`SELECT * FROM public.commission_period_payable ORDER BY period_id`), await q(`SELECT * FROM public.sales ORDER BY id`)]);
const antes = await todo();
const MIG = R('supabase/migrations/20261222000002_commission_extras.sql');
await db.exec(MIG); ok(await todo() === antes, 'la migracion no cambia ventas, calculos, items, periodos, ajustes ni totales');
await db.exec(MIG); ok(await todo() === antes, 'es idempotente (aplicada dos veces)');

const extras = async (p) => { const r = (await auth(ADMIN, `SELECT * FROM public.commission_period_extras('${p}')`))[0]; return Object.fromEntries(Object.entries(r).map(([k, v]) => [k, Number(v)])); };
const aplicar = async (p, uid = ADMIN) => (await auth(uid, `SELECT * FROM public.commission_apply_extras('${p}')`))[0];
const ajustes = (p) => q(`SELECT concept, amount::int a, percent::float pc, base_amount::int b, is_auto, notes FROM public.commission_period_adjustments WHERE period_id='${p}' ORDER BY concept, amount`);
const cobrar = async (p) => Number((await q(`SELECT total_a_cobrar t FROM public.commission_period_payable WHERE period_id='${p}'`))[0].t);

// ---- sin parametros ---------------------------------------------------------
let r = await aplicar(per);
ok(!r.applied.length && !r.skipped.length && await todo() === antes, 'sin parametros cargados no agrega nada');
let x = await extras(per);
ok(x.base_amount === 7424545 && x.excluded_amount === 110000, 'base 7.424.545; quedan afuera cambio de plan (50.000) y PO (60.000)', x);

// ---- noviembre ---------------------------------------------------------------
await auth(ADMIN, `UPDATE public.commission_salespeople SET allowance_per_million=100000 WHERE salesperson_id='${OTRA}'`);
await auth(ADMIN, `INSERT INTO public.commission_bonus_tiers (company_id, salesperson_id, min_base, percent) VALUES ('${EMP}','${OTRA}',4500000,15),('${EMP}','${OTRA}',6000000,20)`);
r = await aplicar(per);
let a = await ajustes(per);
ok(r.applied.join() === 'viatico,bonificacion', 'carga viatico y bonificacion', r);
ok(a.find((y) => y.concept === 'viatico')?.a === 700000, 'viatico de noviembre: 700.000 (planilla)', a);
ok(a.find((y) => y.concept === 'bonificacion')?.a === 1484909 && a.find((y) => y.concept === 'bonificacion').pc === 20, 'bonificacion de noviembre: 20 % = 1.484.909 (planilla)', a);
ok(a.find((y) => y.concept === 'viatico').notes === '100.000 por cada millón de 7.424.545', 'la nota explica el viatico', a);
ok(await cobrar(per) === 7534545 + 281818 + 700000 + 1484909, 'el total a cobrar los suma', await cobrar(per));
await aplicar(per); ok((await ajustes(per)).length === 3, 'recalcular no duplica');

// ---- tramos --------------------------------------------------------------------
// Mismo periodo con la base movida: se prueban los bordes sin inventar ventas.
const conBase = async (n) => {
  await db.exec(`BEGIN; SELECT set_config('app.commission_rpc_mutation','on',true); ALTER TABLE public.commission_items DISABLE TRIGGER USER;
    UPDATE public.commission_items SET commission_amount = CASE WHEN sale_type='venta_nueva' THEN ${n} ELSE 0 END WHERE period_id='${per}'`);
  try { return await extras(per); } finally { await db.exec('ROLLBACK'); }
};
x = await conBase(4515455); ok(x.bonus_percent === 15 && x.bonus_amount === 677318 && x.allowance_amount === 400000, 'junio: base 4.515.455 -> 15 % = 677.318 y viatico 400.000 (planilla)', x);
x = await conBase(4499999); ok(x.bonus_amount === 0 && x.allowance_amount === 400000, 'por debajo de 4.500.000 no hay bonificacion');
x = await conBase(4500000); ok(x.bonus_percent === 15, '4.500.000 justos: 15 %');
x = await conBase(5999999); ok(x.bonus_percent === 15 && x.allowance_amount === 500000, '5.999.999: 15 % y 5 millones completos');
x = await conBase(6000000); ok(x.bonus_percent === 20 && x.allowance_amount === 600000, '6.000.000 justos: 20 %');
x = await conBase(999999); ok(x.allowance_amount === 0, 'menos de un millon: sin viatico');
x = await conBase(0); ok(x.base_amount === 0 && x.bonus_amount === 0, 'base cero: nada');

// ---- a mano manda -----------------------------------------------------------------
await auth(ADMIN, `SELECT public.commission_add_adjustment('${per}','adicional','amount',350000)`);
a = await ajustes(per); ok(a.filter((y) => y.is_auto).length === 2, 'un adicional a mano no toca lo calculado', a);
await auth(ADMIN, `SELECT public.commission_add_adjustment('${per}','viatico','amount',123456)`);
a = await ajustes(per);
ok(a.filter((y) => y.concept === 'viatico').length === 1 && a.some((y) => y.concept === 'bonificacion' && y.is_auto), 'un viatico a mano agregado DESPUES reemplaza al calculado y deja la bonificacion', a);
ok(await cobrar(per) === 7534545 + 281818 + 350000 + 123456 + 1484909, '...y el total no lo paga dos veces', await cobrar(per));
r = await aplicar(per); a = await ajustes(per);
ok(r.skipped.join() === 'viatico' && r.applied.join() === 'bonificacion' && a.filter((y) => y.concept === 'viatico').length === 1 && a.find((y) => y.concept === 'viatico').a === 123456, 'un viatico cargado a mano no se pisa ni se paga dos veces', [r, a]);
await auth(ADMIN, `DELETE FROM public.commission_bonus_tiers`);
await aplicar(per); a = await ajustes(per);
ok(!a.some((y) => y.concept === 'bonificacion') && a.some((y) => y.concept === 'recupero' && y.a === 281818), 'sin tramos, recalcular quita la bonificacion y deja lo manual', a);

// ---- convenios ----------------------------------------------------------------------
await auth(ADMIN, `UPDATE public.commission_salespeople SET allowance_per_million=100000 WHERE salesperson_id='${SARA}'`);
x = await extras(perSara); ok(x.base_amount === 1000000 && x.excluded_amount === 900000, 'convenio sin marcar: no suma', x);
await auth(ADMIN, `UPDATE public.commission_types SET counts_for_extras=true WHERE code='convenio'`);
x = await extras(perSara); ok(x.base_amount === 1900000 && x.allowance_amount === 100000 && x.bonus_amount === 0, 'convenio marcado: suma; sin tramos no hay bonificacion', x);

// ---- permisos y estados ----------------------------------------------------------------
await authFalla(VENDEDORUSR, `SELECT * FROM public.commission_apply_extras('${per}')`, /permission denied/, 'un vendedor no puede aplicar');
await authFalla(VENDEDORUSR, `SELECT * FROM public.commission_period_extras('${per}')`, /permission denied/, 'un vendedor no puede consultar');
await authFalla(VENDEDORUSR, `INSERT INTO public.commission_bonus_tiers (company_id, salesperson_id, min_base, percent) VALUES ('${EMP}','${OTRA}',1,99)`, /row-level security/, 'un vendedor no puede crear tramos');
ok((await auth(VENDEDORUSR, `SELECT * FROM public.commission_bonus_tiers`)).length === 0, 'un vendedor no ve los tramos');
await authFalla(ADMIN, `UPDATE public.commission_period_adjustments SET is_auto=true`, /permission denied/, 'la marca is_auto solo la escribe la RPC');
await authFalla(ADMIN, `INSERT INTO public.commission_bonus_tiers (company_id, salesperson_id, min_base, percent) VALUES ('${EMP}','${VENDEDORUSR}',1,10)`, /foreign key/, 'tramo para un vendedor sin configurar: rechazado');
ok((await q(`SELECT has_function_privilege('anon','public.commission_apply_extras(uuid)','EXECUTE') a, has_function_privilege('anon','public.commission_period_extras(uuid)','EXECUTE') b, has_table_privilege('anon','public.commission_bonus_tiers','SELECT') c`)).every((y) => !y.a && !y.b && !y.c), 'anon sin acceso');
await aplicar(perSara);
await auth(ADMIN, `SELECT public.commission_close_period('${perSara}')`);
await authFalla(ADMIN, `SELECT * FROM public.commission_apply_extras('${perSara}')`, /only draft/, 'una liquidacion cerrada no se recalcula');
ok((await ajustes(perSara)).length === 1, '...y conserva su viatico');

console.log(fallas ? `\n${fallas} FALLA(S)` : '\nTODO OK'); process.exit(fallas ? 1 : 0);
