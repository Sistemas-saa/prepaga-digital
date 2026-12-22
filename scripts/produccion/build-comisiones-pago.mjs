// Genera sql/produccion-comisiones-pago.sql a partir de la migracion
// supabase/migrations/20261221000001_commission_payment_selection.sql.
//
//   node scripts/produccion/build-comisiones-pago.mjs
//
// Mismo esquema que build-comisiones.mjs (pase de noviembre): UNA sola sentencia
// DO (atomica en el SQL Editor), replace(chr(13)) por el CRLF del pegado,
// lock_timeout 3 s, precondiciones y guarda de datos (ctid + xmin).
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const VERSION = '20261221000001';
const NOMBRE = 'commission_payment_selection';
const migracion = readFileSync(resolve(root, `supabase/migrations/${VERSION}_${NOMBRE}.sql`), 'utf8').replace(/\r/g, '');

// md5(pg_get_functiondef(commission_preview)) en BR prod el 2026-12-21, antes del pase.
// Es la definicion de 20260819000003, que es la que la migracion copia.
const PREVIEW_MD5_ANTES = '27fe2e2d92a274c897bf209fa4120d87';

if (migracion.includes('$paso$')) throw new Error('La migracion usa el delimitador $paso$');

// Tablas que el pase toca (ALTER) o lee, y cuyas filas NO pueden cambiar.
const GUARDADAS = ['commission_settings', 'commission_periods', 'commission_items', 'sales'];
const identidad = GUARDADAS.map((t) =>
  `(SELECT '${t}:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.${t})`,
).join(" || ' | ' ||\n    ");

const sql = `-- ============================================================================
-- BR PRODUCCION — COMISIONES — GRILLA "PAGO" (liquidar solo lo pagado,
-- por fecha de inicio de contrato)
-- ============================================================================
-- GENERADO por scripts/produccion/build-comisiones-pago.mjs. NO EDITAR A MANO.
-- Fuente: supabase/migrations/${VERSION}_${NOMBRE}.sql
--
-- Destino: ejiycfqxgtrzaysgpzmx (BR prod).
-- Como correrlo: pegar el archivo ENTERO en el SQL Editor y ejecutar.
--
-- Garantias:
--   * UNA sola sentencia DO: o se aplica todo o nada.
--   * 100 % aditivo: una columna nullable, un CHECK que admite un valor mas,
--     un CHECK nuevo (que las filas actuales cumplen), una tabla nueva vacia,
--     dos RPC nuevas y commission_preview con una rama nueva. Los modos
--     actuales devuelven exactamente las mismas filas.
--   * NO cambia el modo de devengo: prod sigue en 'venta_completada' hasta que
--     alguien elija "Inicio de contrato + pago confirmado" en Configuracion.
--   * Guarda de datos: identidad fisica (ctid + xmin) de cada fila de
--     ${GUARDADAS.join(', ')}, antes y despues. Si UNA cambio, ABORTA.
--   * lock_timeout 3 s: si una tabla esta en uso, cancela en vez de encolar.
--   * Aborta si commission_preview no es la version esperada (alguien la
--     cambio desde el 2026-12-21). Re-ejecutable: si ya esta aplicado, no
--     cambia nada.
-- Evitar los minutos :00 y :30 (crons de prod).
-- Despues de la sentencia DO hay un SELECT de controles: todo debe decir OK.
-- ============================================================================

DO $pase_pago$
DECLARE
  v_preview_def text;
  v_antes text;
  v_despues text;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones -------------------------------------------------------
  IF to_regclass('public.commission_settings') IS NULL
     OR to_regprocedure('public.commission_preview(uuid,uuid,date,date)') IS NULL
     OR to_regprocedure('public.commission_calculate_sale(uuid)') IS NULL
     OR to_regprocedure('public.commission_authorize_company(uuid,boolean)') IS NULL
     OR to_regprocedure('public.commission_can_read_company(uuid)') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta el modulo de comisiones (sql/produccion-comisiones.sql)';
  END IF;

  v_preview_def := pg_get_functiondef('public.commission_preview(uuid,uuid,date,date)'::regprocedure);
  IF md5(v_preview_def) <> '${PREVIEW_MD5_ANTES}'
     AND v_preview_def NOT LIKE '%commission_sale_payments%' THEN
    RAISE EXCEPTION 'ABORTADO: commission_preview no es la version esperada (md5 %). No se toco nada.', md5(v_preview_def);
  END IF;

  -- 1. Foto de las filas ----------------------------------------------------
  v_antes := ${identidad};

  -- 2. Migracion ${VERSION} ---------------------------------------
  EXECUTE replace($paso$
${migracion}
$paso$, chr(13), '');

  -- 3. Registro de la version ----------------------------------------------
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('${VERSION}', '${NOMBRE}', ARRAY['-- aplicada por sql/produccion-comisiones-pago.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 4. Guarda de datos ------------------------------------------------------
  v_despues := ${identidad};
  IF v_antes IS DISTINCT FROM v_despues THEN
    RAISE EXCEPTION 'ABORTADO: cambio alguna fila existente. Antes: % / Despues: %', v_antes, v_despues;
  END IF;

  RAISE NOTICE 'Grilla "Pago" aplicada. Filas existentes intactas: %', v_despues;
END
$pase_pago$;


-- Controles (solo lectura) ----------------------------------------------------
SELECT control, CASE WHEN ok THEN 'OK' ELSE 'FALTA' END AS estado FROM (VALUES
  ('columna commission_settings.contract_start_from',
    EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='commission_settings' AND column_name='contract_start_from')),
  ('CHECK admite inicio_contrato_pagado',
    EXISTS (SELECT 1 FROM pg_constraint WHERE conname='commission_settings_accrual_event_check' AND pg_get_constraintdef(oid) LIKE '%inicio_contrato_pagado%')),
  ('CHECK exige fecha de corte en modo pago',
    EXISTS (SELECT 1 FROM pg_constraint WHERE conname='commission_settings_payment_mode_cutoff_check')),
  ('tabla commission_sale_payments con RLS',
    COALESCE((SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.commission_sale_payments')), false)),
  ('authenticated NO puede escribir commission_sale_payments',
    to_regclass('public.commission_sale_payments') IS NOT NULL
    AND NOT has_table_privilege('authenticated', 'public.commission_sale_payments', 'INSERT,UPDATE,DELETE')),
  ('RPC commission_set_sales_paid (authenticated si, anon no)',
    to_regprocedure('public.commission_set_sales_paid(uuid[],boolean,text)') IS NOT NULL
    AND has_function_privilege('authenticated', 'public.commission_set_sales_paid(uuid[],boolean,text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.commission_set_sales_paid(uuid[],boolean,text)', 'EXECUTE')),
  ('RPC commission_payment_candidates (authenticated si, anon no)',
    to_regprocedure('public.commission_payment_candidates(uuid,uuid,date,date)') IS NOT NULL
    AND has_function_privilege('authenticated', 'public.commission_payment_candidates(uuid,uuid,date,date)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.commission_payment_candidates(uuid,uuid,date,date)', 'EXECUTE')),
  ('commission_preview con la rama nueva',
    pg_get_functiondef('public.commission_preview(uuid,uuid,date,date)'::regprocedure) LIKE '%commission_sale_payments%'
    AND has_function_privilege('authenticated', 'public.commission_preview(uuid,uuid,date,date)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.commission_preview(uuid,uuid,date,date)', 'EXECUTE')),
  ('version ${VERSION} registrada',
    to_regclass('supabase_migrations.schema_migrations') IS NULL
    OR EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '${VERSION}'))
) AS t(control, ok);
`;

const destino = resolve(root, 'sql/produccion-comisiones-pago.sql');
writeFileSync(destino, sql, 'utf8');
console.log(`OK ${destino} (${sql.split('\n').length} lineas)`);

// SIMULACRO: el mismo DO, que al final aborta a proposito. Corre TODO contra la
// base real (precondiciones, DDL, guarda de datos) y no deja nada: el RAISE
// revierte la transaccion entera. Sin el SELECT de controles (darian FALTA).
const finalReal = "  RAISE NOTICE 'Grilla \"Pago\" aplicada. Filas existentes intactas: %', v_despues;";
if (!sql.includes(finalReal)) throw new Error('No encuentro el cierre del DO para armar el simulacro');
const simulacro = sql
  .slice(0, sql.indexOf('\n\n-- Controles (solo lectura)'))
  .replace('-- BR PRODUCCION — COMISIONES — GRILLA "PAGO"', '-- SIMULACRO (NO APLICA NADA) — BR PRODUCCION — COMISIONES — GRILLA "PAGO"')
  .replace('-- Como correrlo: pegar el archivo ENTERO en el SQL Editor y ejecutar.',
    '-- Como correrlo: pegar el archivo ENTERO en el SQL Editor y ejecutar.\n' +
    '-- RESULTADO ESPERADO: un ERROR que dice "SIMULACRO OK". Eso significa que todo\n' +
    '-- funciono y se revirtio. Cualquier otro error = no aplicar el pase real.')
  .replace(finalReal,
    "  RAISE EXCEPTION 'SIMULACRO OK: el pase funciona y se revirtio entero (no quedo nada). Filas intactas: %', v_despues;")
  + '\n';
const destinoSim = resolve(root, 'sql/produccion-comisiones-pago-SIMULACRO.sql');
writeFileSync(destinoSim, simulacro, 'utf8');
console.log(`OK ${destinoSim} (${simulacro.split('\n').length} lineas)`);
