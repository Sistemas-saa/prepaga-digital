// Genera, a partir de
// supabase/migrations/20261221000002_commission_settled_outside.sql:
//   sql/produccion-comisiones-pago-fuera.sql            (pase real)
//   sql/produccion-comisiones-pago-fuera-SIMULACRO.sql  (lo mismo + verificacion
//                                                         funcional, y se revierte)
//
//   node scripts/produccion/build-comisiones-pago-fuera.mjs
//
// Mismo esquema que build-comisiones-pago.mjs: UNA sentencia DO (atomica),
// replace(chr(13)) por el CRLF del SQL Editor, lock_timeout 3 s, precondiciones
// con huellas md5 de lo que se reemplaza, guarda de datos (ctid + xmin).
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const VERSION = '20261221000002';
const NOMBRE = 'commission_settled_outside';
const migracion = readFileSync(resolve(root, `supabase/migrations/${VERSION}_${NOMBRE}.sql`), 'utf8').replace(/\r/g, '');
if (migracion.includes('$paso$')) throw new Error('La migracion usa el delimitador $paso$');

// Huellas en BR prod el 2026-12-21, despues de 20261221000001 y antes de este pase.
const HUELLAS = {
  'public.commission_preview(uuid,uuid,date,date)': '72fa0c0f60f3b35f2b15e836f0838b08',
  'public.commission_payment_candidates(uuid,uuid,date,date)': '25ac9c84b754bbcf0965d95413d0feca',
  'public.commission_set_sales_paid(uuid[],boolean,text)': '9f8717931462d6b3253f9e18d5120c7a',
};

const GUARDADAS = ['commission_settings', 'commission_periods', 'commission_items', 'commission_sale_payments', 'sales'];
const identidad = GUARDADAS.map((t) =>
  `(SELECT '${t}:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.${t})`,
).join(" || ' | ' ||\n    ");

const huellas = Object.entries(HUELLAS).map(([fn, md5]) => `
  IF to_regprocedure('${fn}') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta ${fn} (aplicar antes sql/produccion-comisiones-pago.sql)';
  END IF;
  IF md5(pg_get_functiondef('${fn}'::regprocedure)) <> '${md5}' AND NOT v_ya_aplicado THEN
    RAISE EXCEPTION 'ABORTADO: ${fn} no es la version esperada (md5 %). No se toco nada.', md5(pg_get_functiondef('${fn}'::regprocedure));
  END IF;`).join('');

// Verificacion funcional (solo en el simulacro): sesion simulada de super_admin,
// vendedora al 50 %, modo pago con corte 2026-12-01, grilla de Sara de diciembre.
const VERIFICACION = `
  -- 5. Verificacion funcional (SOLO simulacro; se revierte con todo lo demas)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', 'a76c7352-0b1b-4db6-9b4a-f1659f4aeee5', 'role', 'authenticated')::text, true);
  INSERT INTO public.commission_salespeople (company_id, salesperson_id, is_active, default_percent, default_base)
  VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', true, 50, 'sale_total_amount')
  ON CONFLICT DO NOTHING;
  UPDATE public.commission_settings SET accrual_event = 'inicio_contrato_pagado', contract_start_from = '2026-12-01'
   WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
  SELECT array_agg(sale_id ORDER BY contract_number) INTO v_ids FROM (
    SELECT sale_id, contract_number FROM public.commission_payment_candidates('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31')
    WHERE error_code IS NULL ORDER BY contract_number LIMIT 3) t;
  IF coalesce(array_length(v_ids, 1), 0) < 3 THEN RAISE EXCEPTION 'FALLO: hacen falta 3 ventas de prueba'; END IF;
  -- [a] 1 pagada + 1 "fuera"; la tercera queda pendiente.
  PERFORM public.commission_set_sales_paid(v_ids[1:1], true);
  IF public.commission_set_sales_settled_outside(v_ids[2:2], true, 'planilla noviembre') <> 1 THEN RAISE EXCEPTION 'FALLO a: marcar fuera'; END IF;
  IF public.commission_set_sales_settled_outside(v_ids[2:2], true) <> 0 THEN RAISE EXCEPTION 'FALLO a: re-marcar fuera no es idempotente'; END IF;
  -- [b] la preview trae SOLO la pagada.
  IF (SELECT array_agg(sale_id) FROM public.commission_preview('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31'))
     IS DISTINCT FROM v_ids[1:1] THEN RAISE EXCEPTION 'FALLO b: la preview no es solo la pagada'; END IF;
  -- [c] la grilla marca la "fuera" como tal, no como pagada, con su nota.
  IF NOT EXISTS (SELECT 1 FROM public.commission_payment_candidates('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31')
                 WHERE sale_id = v_ids[2] AND settled_outside AND NOT is_paid AND mark_notes = 'planilla noviembre') THEN
    RAISE EXCEPTION 'FALLO c: la grilla no muestra la "fuera" como tal'; END IF;
  -- [d] desmarcar "Pago" NO borra una "fuera"; marcar "Pago" sobre una "fuera" no la convierte.
  PERFORM public.commission_set_sales_paid(v_ids[2:2], false);
  PERFORM public.commission_set_sales_paid(v_ids[2:2], true);
  IF (SELECT outcome FROM public.commission_sale_payments WHERE sale_id = v_ids[2]) <> 'liquidada_fuera' THEN
    RAISE EXCEPTION 'FALLO d: la marca "fuera" cambio por la RPC de pago'; END IF;
  -- [e] una pagada pasa a "fuera" y sale de la preview.
  PERFORM public.commission_set_sales_settled_outside(v_ids[1:1], true);
  IF EXISTS (SELECT 1 FROM public.commission_preview('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31')) THEN
    RAISE EXCEPTION 'FALLO e: una "fuera" sigue en la preview'; END IF;
  -- [f] deshacer: vuelve a pendiente (sin marca).
  IF public.commission_set_sales_settled_outside(v_ids[1:2], false) <> 2 THEN RAISE EXCEPTION 'FALLO f: deshacer'; END IF;
  IF EXISTS (SELECT 1 FROM public.commission_sale_payments WHERE sale_id = ANY (v_ids)) THEN RAISE EXCEPTION 'FALLO f: quedaron marcas'; END IF;
  -- [g] una liquidada en el sistema no puede pasar a "fuera".
  PERFORM public.commission_set_sales_paid(v_ids[3:3], true);
  PERFORM public.commission_generate_period('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31', 'COMISION VENTA PRE-PAGA', 'simulacro');
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_settled_outside(v_ids[3:3], true);
  EXCEPTION WHEN OTHERS THEN v_ok := SQLERRM LIKE '%liquidada%'; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO g: una liquidada paso a "fuera"'; END IF;
  -- [h] seguridad: una vendedora no puede marcar "fuera".
  PERFORM set_config('request.jwt.claims', json_build_object('sub', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', 'role', 'authenticated')::text, true);
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_settled_outside(v_ids[1:1], true);
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO h: una vendedora marco "fuera"'; END IF;
`;

function armar({ simulacro }) {
  return `-- ============================================================================
-- ${simulacro ? 'SIMULACRO (NO APLICA NADA) — ' : ''}BR PRODUCCION — COMISIONES — "YA LIQUIDADA FUERA DEL SISTEMA"
-- ============================================================================
-- GENERADO por scripts/produccion/build-comisiones-pago-fuera.mjs. NO EDITAR A MANO.
-- Fuente: supabase/migrations/${VERSION}_${NOMBRE}.sql
-- Requiere: sql/produccion-comisiones-pago.sql (20261221000001) ya aplicado.
--
-- Destino: ejiycfqxgtrzaysgpzmx (BR prod). Pegar ENTERO en el SQL Editor.
${simulacro
    ? `-- RESULTADO ESPERADO: un ERROR que dice "SIMULACRO OK". Ademas de aplicar la
-- migracion, prueba la opcion de punta a punta (marcar, preview, deshacer,
-- generar, permisos) y despues revierte TODO. Cualquier otro error = no aplicar.`
    : `-- Al final hay un SELECT de controles: todo debe decir OK.`}
--
-- Garantias: UNA sentencia DO (todo o nada); aditivo (columna con DEFAULT
-- 'pagado' en una tabla de marcas, una RPC nueva, la grilla y la preview con
-- la marca "fuera"; los modos de siempre no cambian); guarda ctid + xmin de
-- ${GUARDADAS.join(', ')}; lock_timeout 3 s; aborta si alguna
-- funcion que reemplaza no es la esperada. Re-ejecutable.
-- Evitar los minutos :00 y :30 (crons de prod).
-- ============================================================================

DO $pase_fuera$
DECLARE
  v_ya_aplicado boolean;
  v_antes text;
  v_despues text;
  v_ids uuid[];
  v_ok boolean;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones -------------------------------------------------------
  IF to_regclass('public.commission_sale_payments') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta 20261221000001 (sql/produccion-comisiones-pago.sql)';
  END IF;
  v_ya_aplicado := EXISTS (SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'commission_sale_payments' AND column_name = 'outcome');${huellas}

  -- 1. Foto de las filas ----------------------------------------------------
  v_antes := ${identidad};

  -- 2. Migracion ${VERSION} ---------------------------------------
  EXECUTE replace($paso$
${migracion}
$paso$, chr(13), '');

  -- 3. Registro de la version ----------------------------------------------
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('${VERSION}', '${NOMBRE}', ARRAY['-- aplicada por sql/produccion-comisiones-pago-fuera.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 4. Guarda de datos ------------------------------------------------------
  v_despues := ${identidad};
  IF v_antes IS DISTINCT FROM v_despues THEN
    RAISE EXCEPTION 'ABORTADO: cambio alguna fila existente. Antes: % / Despues: %', v_antes, v_despues;
  END IF;
${simulacro ? VERIFICACION : ''}
  ${simulacro
    ? `RAISE EXCEPTION 'SIMULACRO OK: migracion aplicada, opcion probada (a-h) y TODO revertido. Filas intactas: %', v_despues;`
    : `RAISE NOTICE 'Opcion "ya liquidada fuera del sistema" aplicada. Filas existentes intactas: %', v_despues;`}
END
$pase_fuera$;
${simulacro ? '' : `

-- Controles (solo lectura) ----------------------------------------------------
SELECT control, CASE WHEN ok THEN 'OK' ELSE 'FALTA' END AS estado FROM (VALUES
  ('columna commission_sale_payments.outcome con CHECK',
    EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'commission_sale_payments_outcome_check')),
  ('RPC commission_set_sales_settled_outside (authenticated si, anon no)',
    to_regprocedure('public.commission_set_sales_settled_outside(uuid[],boolean,text)') IS NOT NULL
    AND has_function_privilege('authenticated', 'public.commission_set_sales_settled_outside(uuid[],boolean,text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.commission_set_sales_settled_outside(uuid[],boolean,text)', 'EXECUTE')),
  ('grilla devuelve settled_outside (authenticated si, anon no)',
    pg_get_function_result('public.commission_payment_candidates(uuid,uuid,date,date)'::regprocedure) LIKE '%settled_outside%'
    AND has_function_privilege('authenticated', 'public.commission_payment_candidates(uuid,uuid,date,date)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.commission_payment_candidates(uuid,uuid,date,date)', 'EXECUTE')),
  ('preview exige outcome = pagado',
    pg_get_functiondef('public.commission_preview(uuid,uuid,date,date)'::regprocedure) LIKE '%outcome = ''pagado''%'
    AND NOT has_function_privilege('anon', 'public.commission_preview(uuid,uuid,date,date)', 'EXECUTE')),
  ('desmarcar pago no borra las "fuera"',
    pg_get_functiondef('public.commission_set_sales_paid(uuid[],boolean,text)'::regprocedure) LIKE '%p.outcome = ''pagado''%'),
  ('version ${VERSION} registrada',
    to_regclass('supabase_migrations.schema_migrations') IS NULL
    OR EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '${VERSION}')),
  ('modo de devengo sin cambios',
    (SELECT accrual_event FROM public.commission_settings WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6') = 'venta_completada')
) AS t(control, ok);
`}`;
}

for (const [archivo, simulacro] of [['sql/produccion-comisiones-pago-fuera.sql', false], ['sql/produccion-comisiones-pago-fuera-SIMULACRO.sql', true]]) {
  const sql = armar({ simulacro });
  writeFileSync(resolve(root, archivo), sql, 'utf8');
  console.log(`OK ${archivo} (${sql.split('\n').length} lineas)`);
}
