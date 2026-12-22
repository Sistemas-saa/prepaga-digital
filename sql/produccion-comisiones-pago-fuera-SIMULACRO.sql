-- ============================================================================
-- SIMULACRO (NO APLICA NADA) — BR PRODUCCION — COMISIONES — "YA LIQUIDADA FUERA DEL SISTEMA"
-- ============================================================================
-- GENERADO por scripts/produccion/build-comisiones-pago-fuera.mjs. NO EDITAR A MANO.
-- Fuente: supabase/migrations/20261221000002_commission_settled_outside.sql
-- Requiere: sql/produccion-comisiones-pago.sql (20261221000001) ya aplicado.
--
-- Destino: ejiycfqxgtrzaysgpzmx (BR prod). Pegar ENTERO en el SQL Editor.
-- RESULTADO ESPERADO: un ERROR que dice "SIMULACRO OK". Ademas de aplicar la
-- migracion, prueba la opcion de punta a punta (marcar, preview, deshacer,
-- generar, permisos) y despues revierte TODO. Cualquier otro error = no aplicar.
--
-- Garantias: UNA sentencia DO (todo o nada); aditivo (columna con DEFAULT
-- 'pagado' en una tabla de marcas, una RPC nueva, la grilla y la preview con
-- la marca "fuera"; los modos de siempre no cambian); guarda ctid + xmin de
-- commission_settings, commission_periods, commission_items, commission_sale_payments, sales; lock_timeout 3 s; aborta si alguna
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
    WHERE table_schema = 'public' AND table_name = 'commission_sale_payments' AND column_name = 'outcome');
  IF to_regprocedure('public.commission_preview(uuid,uuid,date,date)') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta public.commission_preview(uuid,uuid,date,date) (aplicar antes sql/produccion-comisiones-pago.sql)';
  END IF;
  IF md5(pg_get_functiondef('public.commission_preview(uuid,uuid,date,date)'::regprocedure)) <> '72fa0c0f60f3b35f2b15e836f0838b08' AND NOT v_ya_aplicado THEN
    RAISE EXCEPTION 'ABORTADO: public.commission_preview(uuid,uuid,date,date) no es la version esperada (md5 %). No se toco nada.', md5(pg_get_functiondef('public.commission_preview(uuid,uuid,date,date)'::regprocedure));
  END IF;
  IF to_regprocedure('public.commission_payment_candidates(uuid,uuid,date,date)') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta public.commission_payment_candidates(uuid,uuid,date,date) (aplicar antes sql/produccion-comisiones-pago.sql)';
  END IF;
  IF md5(pg_get_functiondef('public.commission_payment_candidates(uuid,uuid,date,date)'::regprocedure)) <> '25ac9c84b754bbcf0965d95413d0feca' AND NOT v_ya_aplicado THEN
    RAISE EXCEPTION 'ABORTADO: public.commission_payment_candidates(uuid,uuid,date,date) no es la version esperada (md5 %). No se toco nada.', md5(pg_get_functiondef('public.commission_payment_candidates(uuid,uuid,date,date)'::regprocedure));
  END IF;
  IF to_regprocedure('public.commission_set_sales_paid(uuid[],boolean,text)') IS NULL THEN
    RAISE EXCEPTION 'ABORTADO: falta public.commission_set_sales_paid(uuid[],boolean,text) (aplicar antes sql/produccion-comisiones-pago.sql)';
  END IF;
  IF md5(pg_get_functiondef('public.commission_set_sales_paid(uuid[],boolean,text)'::regprocedure)) <> '9f8717931462d6b3253f9e18d5120c7a' AND NOT v_ya_aplicado THEN
    RAISE EXCEPTION 'ABORTADO: public.commission_set_sales_paid(uuid[],boolean,text) no es la version esperada (md5 %). No se toco nada.', md5(pg_get_functiondef('public.commission_set_sales_paid(uuid[],boolean,text)'::regprocedure));
  END IF;

  -- 1. Foto de las filas ----------------------------------------------------
  v_antes := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' | ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' | ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' | ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) || ' | ' ||
    (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales);

  -- 2. Migracion 20261221000002 ---------------------------------------
  EXECUTE replace($paso$
-- ============================================================================
-- Comisiones, grilla "Pago": opcion "Ya liquidada fuera del sistema".
--
-- Caso real: 2026-000371 y 2026-000344 (cambios de plan) inician el
-- 2026-12-01, despues del corte, pero ya se pagaron con la planilla de
-- noviembre. Sin esta opcion, o se pagan dos veces (si se marcan) o aparecen
-- en la grilla todos los meses (si no).
--
-- commission_sale_payments.outcome:
--   'pagado'          -> entra en la liquidacion (lo de 20261221000001);
--   'liquidada_fuera' -> NO entra nunca; la grilla la muestra aparte, para
--                        poder deshacerlo. Queda quien y cuando.
--
-- ADITIVO: la columna nueva tiene DEFAULT 'pagado', asi que toda marca que
-- exista sigue significando lo mismo. Los modos 'venta_completada' y
-- 'firma_completa' no se tocan (la rama vieja de commission_preview queda
-- byte a byte).
-- ============================================================================

-- 1. Estado de la marca ---------------------------------------------------------
ALTER TABLE public.commission_sale_payments
  ADD COLUMN IF NOT EXISTS outcome text NOT NULL DEFAULT 'pagado';

ALTER TABLE public.commission_sale_payments
  DROP CONSTRAINT IF EXISTS commission_sale_payments_outcome_check;
ALTER TABLE public.commission_sale_payments
  ADD CONSTRAINT commission_sale_payments_outcome_check
  CHECK (outcome IN ('pagado', 'liquidada_fuera'));

COMMENT ON COLUMN public.commission_sale_payments.outcome IS
  'pagado = entra en la liquidacion. liquidada_fuera = ya se pago por fuera del sistema (planilla): no se liquida nunca.';


-- 2. Marcar / desmarcar "Pago": ahora solo toca filas 'pagado' -------------------
--    Misma firma => CREATE OR REPLACE. Unico cambio de logica: desmarcar no
--    borra una 'liquidada_fuera' (eso se deshace con su propia RPC), y marcar
--    sobre una 'liquidada_fuera' no la convierte (ON CONFLICT DO NOTHING ya lo
--    garantizaba).
CREATE OR REPLACE FUNCTION public.commission_set_sales_paid(
  p_sale_ids uuid[], p_paid boolean, p_notes text DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_company_id uuid;
  v_found integer;
  v_wanted integer;
  v_blocked text;
  v_count integer;
BEGIN
  IF p_paid IS NULL THEN RAISE EXCEPTION 'p_paid is required' USING ERRCODE = '22004'; END IF;
  SELECT count(DISTINCT x) INTO v_wanted FROM unnest(COALESCE(p_sale_ids, '{}'::uuid[])) x WHERE x IS NOT NULL;
  IF v_wanted = 0 THEN RETURN 0; END IF;

  -- Permiso de escritura sobre CADA empresa involucrada (en la practica, una),
  -- antes de decir nada sobre las ventas. Y el MISMO candado que toma
  -- commission_generate_period (commission_settings FOR UPDATE): sin el, un
  -- desmarcado concurrente con una generacion podria liquidar una venta cuya
  -- marca se esta borrando.
  FOR v_company_id IN SELECT DISTINCT s.company_id FROM public.sales s WHERE s.id = ANY (p_sale_ids) ORDER BY 1 LOOP
    PERFORM public.commission_authorize_company(v_company_id, true);
    PERFORM 1 FROM public.commission_settings st WHERE st.company_id = v_company_id FOR UPDATE;
  END LOOP;

  SELECT count(*) INTO v_found FROM public.sales s WHERE s.id = ANY (p_sale_ids);
  IF v_found <> v_wanted THEN RAISE EXCEPTION 'sale not found' USING ERRCODE = 'P0002'; END IF;

  IF p_paid THEN
    INSERT INTO public.commission_sale_payments (sale_id, company_id, confirmed_by, notes)
    SELECT s.id, s.company_id, (SELECT auth.uid()), NULLIF(btrim(COALESCE(p_notes, '')), '')
    FROM public.sales s
    WHERE s.id = ANY (p_sale_ids)
    ON CONFLICT (sale_id) DO NOTHING;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
  END IF;

  -- Desmarcar una venta ya liquidada dejaria la liquidacion diciendo otra cosa.
  SELECT string_agg(DISTINCT cp.liquidation_number, ', ') INTO v_blocked
  FROM public.commission_items ci
  JOIN public.commission_periods cp ON cp.id = ci.period_id
  WHERE ci.sale_id = ANY (p_sale_ids) AND cp.status <> 'anulada';
  IF v_blocked IS NOT NULL THEN
    RAISE EXCEPTION 'la venta ya esta liquidada en %; anule esa liquidacion antes de desmarcar el pago', v_blocked
      USING ERRCODE = '55000';
  END IF;

  DELETE FROM public.commission_sale_payments p WHERE p.sale_id = ANY (p_sale_ids) AND p.outcome = 'pagado';
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

REVOKE ALL ON FUNCTION public.commission_set_sales_paid(uuid[], boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_set_sales_paid(uuid[], boolean, text) TO authenticated;


-- 3. "Ya liquidada fuera del sistema" / deshacer ---------------------------------
CREATE OR REPLACE FUNCTION public.commission_set_sales_settled_outside(
  p_sale_ids uuid[], p_outside boolean, p_notes text DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_company_id uuid;
  v_found integer;
  v_wanted integer;
  v_blocked text;
  v_count integer;
BEGIN
  IF p_outside IS NULL THEN RAISE EXCEPTION 'p_outside is required' USING ERRCODE = '22004'; END IF;
  SELECT count(DISTINCT x) INTO v_wanted FROM unnest(COALESCE(p_sale_ids, '{}'::uuid[])) x WHERE x IS NOT NULL;
  IF v_wanted = 0 THEN RETURN 0; END IF;

  -- Mismo permiso y mismo candado que commission_set_sales_paid.
  FOR v_company_id IN SELECT DISTINCT s.company_id FROM public.sales s WHERE s.id = ANY (p_sale_ids) ORDER BY 1 LOOP
    PERFORM public.commission_authorize_company(v_company_id, true);
    PERFORM 1 FROM public.commission_settings st WHERE st.company_id = v_company_id FOR UPDATE;
  END LOOP;

  SELECT count(*) INTO v_found FROM public.sales s WHERE s.id = ANY (p_sale_ids);
  IF v_found <> v_wanted THEN RAISE EXCEPTION 'sale not found' USING ERRCODE = 'P0002'; END IF;

  -- Una venta liquidada EN el sistema no puede pasar a "fuera" (ni volver):
  -- primero se anula esa liquidacion.
  SELECT string_agg(DISTINCT cp.liquidation_number, ', ') INTO v_blocked
  FROM public.commission_items ci
  JOIN public.commission_periods cp ON cp.id = ci.period_id
  WHERE ci.sale_id = ANY (p_sale_ids) AND cp.status <> 'anulada';
  IF v_blocked IS NOT NULL THEN
    RAISE EXCEPTION 'la venta ya esta liquidada en %; anule esa liquidacion primero', v_blocked
      USING ERRCODE = '55000';
  END IF;

  IF p_outside THEN
    INSERT INTO public.commission_sale_payments (sale_id, company_id, confirmed_by, notes, outcome)
    SELECT s.id, s.company_id, (SELECT auth.uid()), NULLIF(btrim(COALESCE(p_notes, '')), ''), 'liquidada_fuera'
    FROM public.sales s
    WHERE s.id = ANY (p_sale_ids)
    ON CONFLICT (sale_id) DO UPDATE
      SET outcome = 'liquidada_fuera', confirmed_by = EXCLUDED.confirmed_by,
          confirmed_at = now(), notes = EXCLUDED.notes
      WHERE public.commission_sale_payments.outcome <> 'liquidada_fuera';
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
  END IF;

  -- Deshacer: vuelve a pendiente (sin marca), no a "pagado".
  DELETE FROM public.commission_sale_payments p WHERE p.sale_id = ANY (p_sale_ids) AND p.outcome = 'liquidada_fuera';
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

REVOKE ALL ON FUNCTION public.commission_set_sales_settled_outside(uuid[], boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_set_sales_settled_outside(uuid[], boolean, text) TO authenticated;


-- 4. La grilla: devuelve tambien las "fuera" (marcadas) para poder deshacerlas --
--    Cambia el tipo de retorno (columna settled_outside) => DROP + CREATE.
--    Nadie depende de ella (solo el front).
DROP FUNCTION IF EXISTS public.commission_payment_candidates(uuid, uuid, date, date);
CREATE FUNCTION public.commission_payment_candidates(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date
)
RETURNS TABLE (
  sale_id uuid, contract_number text, contract_start_date date, sale_date date,
  client_name text, client_display_id text, plan_name text, sale_type text,
  group_type text, total_amount numeric, is_paid boolean, paid_confirmed_at timestamptz,
  rule_id uuid, calc_mode text, percent numeric, base_type text, base_amount numeric,
  commission_amount numeric, error_code text, settled_outside boolean, mark_notes text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_accrual_event text;
  v_cutoff date;
BEGIN
  PERFORM public.commission_authorize_company(p_company_id, false);
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN RAISE EXCEPTION 'invalid period dates' USING ERRCODE = '22007'; END IF;
  SELECT st.accrual_event, st.contract_start_from INTO v_accrual_event, v_cutoff
    FROM public.commission_settings st WHERE st.company_id = p_company_id AND st.is_enabled;
  IF v_accrual_event IS NULL THEN RAISE EXCEPTION 'commission module is disabled or not configured' USING ERRCODE = '55000'; END IF;
  IF v_accrual_event <> 'inicio_contrato_pagado' THEN
    RAISE EXCEPTION 'payment selection requires accrual_event = inicio_contrato_pagado' USING ERRCODE = '55000';
  END IF;
  IF v_cutoff IS NULL THEN
    RAISE EXCEPTION 'configure "Liquidar contratos con inicio desde" (contract_start_from)' USING ERRCODE = '55000';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.commission_salespeople cs WHERE cs.company_id = p_company_id AND cs.salesperson_id = p_salesperson_id AND cs.is_active) THEN
    RAISE EXCEPTION 'salesperson is not enabled for commissions' USING ERRCODE = '55000';
  END IF;
  RETURN QUERY
  SELECT s.id, s.contract_number::text, s.contract_start_date, c.sale_date,
         c.client_name, c.client_display_id, c.plan_name, c.sale_type,
         c.group_type, s.total_amount::numeric, COALESCE(pay.outcome = 'pagado', false), pay.confirmed_at,
         c.rule_id, c.calc_mode, c.percent, c.base_type, c.base_amount,
         c.commission_amount,
         -- Sin fecha de inicio no hay mes: se muestra para que la corrijan, y
         -- commission_preview la excluye (no se puede liquidar).
         CASE WHEN s.contract_start_date IS NULL THEN 'missing_contract_start' ELSE c.error_code END,
         COALESCE(pay.outcome = 'liquidada_fuera', false), pay.notes
  FROM public.sales s
  LEFT JOIN public.commission_sale_payments pay ON pay.sale_id = s.id
  CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c
  WHERE s.company_id = p_company_id AND s.salesperson_id = p_salesperson_id
    AND s.status::text = 'completado'
    AND (
      (s.contract_start_date <= p_to AND s.contract_start_date >= v_cutoff)
      OR (s.contract_start_date IS NULL AND s.sale_date >= v_cutoff AND s.sale_date <= p_to)
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.commission_items ci
      JOIN public.commission_periods cp ON cp.id = ci.period_id
      WHERE ci.sale_id = s.id AND cp.status <> 'anulada'
    )
  ORDER BY s.contract_start_date NULLS FIRST, s.contract_number, s.id;
END;
$function$;

REVOKE ALL ON FUNCTION public.commission_payment_candidates(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_payment_candidates(uuid, uuid, date, date) TO authenticated;


-- 5. commission_preview: identica a 20261221000001 salvo que la rama nueva
--    exige outcome = 'pagado'. La rama de siempre no se toca.
CREATE OR REPLACE FUNCTION public.commission_preview(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date
)
RETURNS TABLE (
  sale_id uuid, sale_date date, client_display_id text, client_sequence integer,
  client_name text, plan_name text, group_type text, rule_id uuid, calc_mode text,
  percent numeric, base_type text, base_amount numeric, commission_amount numeric,
  error_code text, sale_type text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE v_accrual_event text; v_cutoff date;
BEGIN
  PERFORM public.commission_authorize_company(p_company_id, false);
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN RAISE EXCEPTION 'invalid period dates' USING ERRCODE = '22007'; END IF;
  SELECT st.accrual_event, st.contract_start_from INTO v_accrual_event, v_cutoff FROM public.commission_settings st
    WHERE st.company_id = p_company_id AND st.is_enabled;
  IF v_accrual_event IS NULL THEN RAISE EXCEPTION 'commission module is disabled or not configured' USING ERRCODE = '55000'; END IF;
  IF v_accrual_event = 'inicio_contrato_pagado' AND v_cutoff IS NULL THEN
    RAISE EXCEPTION 'configure "Liquidar contratos con inicio desde" (contract_start_from)' USING ERRCODE = '55000';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.commission_salespeople cs WHERE cs.company_id = p_company_id AND cs.salesperson_id = p_salesperson_id AND cs.is_active) THEN
    RAISE EXCEPTION 'salesperson is not enabled for commissions' USING ERRCODE = '55000';
  END IF;
  RETURN QUERY
  SELECT c.sale_id, c.sale_date, c.client_display_id, c.client_sequence, c.client_name,
         c.plan_name, c.group_type, c.rule_id, c.calc_mode, c.percent, c.base_type,
         c.base_amount, c.commission_amount, c.error_code, c.sale_type
  FROM public.sales s
  CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c
  WHERE s.company_id = p_company_id AND s.salesperson_id = p_salesperson_id
    AND (
      -- Rama de siempre, sin cambios.
      (s.sale_date BETWEEN p_from AND p_to
        AND ((v_accrual_event = 'venta_completada' AND s.status::text = 'completado')
          OR (v_accrual_event = 'firma_completa' AND s.signature_completed_at IS NOT NULL)))
      -- Rama nueva: mismo filtro que commission_payment_candidates + la marca "pagado".
      OR (v_accrual_event = 'inicio_contrato_pagado'
        AND s.status::text = 'completado'
        AND s.contract_start_date <= p_to
        AND s.contract_start_date >= v_cutoff
        AND EXISTS (SELECT 1 FROM public.commission_sale_payments pay WHERE pay.sale_id = s.id AND pay.outcome = 'pagado'))
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.commission_items ci
      JOIN public.commission_periods cp ON cp.id = ci.period_id
      WHERE ci.sale_id = s.id AND cp.status <> 'anulada'
    )
  ORDER BY s.sale_date, s.id;
END;
$function$;

REVOKE ALL ON FUNCTION public.commission_preview(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_preview(uuid, uuid, date, date) TO authenticated;

$paso$, chr(13), '');

  -- 3. Registro de la version ----------------------------------------------
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('20261221000002', 'commission_settled_outside', ARRAY['-- aplicada por sql/produccion-comisiones-pago-fuera.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 4. Guarda de datos ------------------------------------------------------
  v_despues := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' | ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' | ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' | ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) || ' | ' ||
    (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales);
  IF v_antes IS DISTINCT FROM v_despues THEN
    RAISE EXCEPTION 'ABORTADO: cambio alguna fila existente. Antes: % / Despues: %', v_antes, v_despues;
  END IF;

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

  RAISE EXCEPTION 'SIMULACRO OK: migracion aplicada, opcion probada (a-h) y TODO revertido. Filas intactas: %', v_despues;
END
$pase_fuera$;
