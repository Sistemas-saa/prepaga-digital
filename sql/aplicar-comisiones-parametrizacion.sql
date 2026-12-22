-- ============================================================================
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
  v_antes := (SELECT count(*) || ':' || COALESCE(md5(string_agg(c::text, '|' ORDER BY s.id)), '-') FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c);

  -- 20261221000001_commission_payment_selection
  IF to_regclass('public.commission_sale_payments') IS NULL THEN
    EXECUTE replace($paso0$
-- ============================================================================
-- Comisiones: liquidar SOLO lo que el cliente pago, en el mes de inicio de
-- contrato (pedido del cliente, 2026-12-21).
--
--   "solo se validan las ventas que se pagaron, si no pago no habilitamos,
--    la fecha que nosotros queremos [...] es la fecha de inicio de su contrato"
--
-- El sistema no guarda cobros. Por eso quien genera la liquidacion marca en
-- una grilla que ventas pagaron, y esa marca queda registrada (quien y cuando).
--
-- Modo nuevo de devengo: accrual_event = 'inicio_contrato_pagado'. Una venta
-- entra en la liquidacion del vendedor para el rango [p_from, p_to] si:
--   * status = 'completado' (contrato firmado por todas las partes),
--   * contract_start_date <= p_to  (nunca antes de su mes de inicio),
--   * contract_start_date >= contract_start_from (OBLIGATORIO en este modo):
--     asi los que no pagaron vuelven a aparecer los meses siguientes, pero
--     nunca los anteriores al corte, que se liquidaron con la planilla manual,
--   * tiene marca en commission_sale_payments,
--   * no esta ya en una liquidacion no anulada (una sola vez).
--
-- 100 % ADITIVO:
--   * los modos 'venta_completada' y 'firma_completa' dan EXACTAMENTE las
--     mismas filas que antes (misma condicion, ahora dentro de un parentesis);
--   * ninguna fila existente se escribe: ADD COLUMN nullable sin default,
--     el CHECK se reemplaza por uno que admite un valor mas;
--   * commission_generate_period NO se toca: lee commission_preview.
-- ============================================================================

-- 1. Configuracion ------------------------------------------------------------
ALTER TABLE public.commission_settings
  ADD COLUMN IF NOT EXISTS contract_start_from date;

COMMENT ON COLUMN public.commission_settings.contract_start_from IS
  'Modo inicio_contrato_pagado (obligatorio ahi): los contratos con inicio anterior no se liquidan en el sistema (se pagaron con la planilla manual). Los posteriores no pagados siguen apareciendo mes a mes hasta que se marquen.';

ALTER TABLE public.commission_settings
  DROP CONSTRAINT IF EXISTS commission_settings_accrual_event_check;
ALTER TABLE public.commission_settings
  ADD CONSTRAINT commission_settings_accrual_event_check
  CHECK (accrual_event IN ('firma_completa', 'venta_completada', 'inicio_contrato_pagado'));

-- Sin corte, una venta no pagada en su mes no volveria a aparecer nunca.
ALTER TABLE public.commission_settings
  DROP CONSTRAINT IF EXISTS commission_settings_payment_mode_cutoff_check;
ALTER TABLE public.commission_settings
  ADD CONSTRAINT commission_settings_payment_mode_cutoff_check
  CHECK (accrual_event <> 'inicio_contrato_pagado' OR contract_start_from IS NOT NULL);


-- 2. Marcas de pago -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.commission_sale_payments (
  sale_id uuid PRIMARY KEY REFERENCES public.sales(id) ON DELETE CASCADE,
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  confirmed_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  confirmed_at timestamptz NOT NULL DEFAULT now(),
  notes text
);

CREATE INDEX IF NOT EXISTS commission_sale_payments_company_idx
  ON public.commission_sale_payments (company_id);
CREATE INDEX IF NOT EXISTS commission_sale_payments_confirmed_by_idx
  ON public.commission_sale_payments (confirmed_by) WHERE confirmed_by IS NOT NULL;

COMMENT ON TABLE public.commission_sale_payments IS
  'Ventas que el liquidador confirmo como pagadas (modo inicio_contrato_pagado). Solo se escribe por commission_set_sales_paid. Desmarcar se rechaza si la venta ya esta en una liquidacion no anulada.';

ALTER TABLE public.commission_sale_payments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS commission_sale_payments_read ON public.commission_sale_payments;
CREATE POLICY commission_sale_payments_read ON public.commission_sale_payments
FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id));

-- Sin politicas ni GRANT de escritura: solo la RPC (SECURITY DEFINER) escribe.
REVOKE ALL ON TABLE public.commission_sale_payments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.commission_sale_payments TO authenticated;


-- 3. Marcar / desmarcar ---------------------------------------------------------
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

  DELETE FROM public.commission_sale_payments p WHERE p.sale_id = ANY (p_sale_ids);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

REVOKE ALL ON FUNCTION public.commission_set_sales_paid(uuid[], boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_set_sales_paid(uuid[], boolean, text) TO authenticated;


-- 4. La grilla: candidatas (pagadas o no) con su calculo -------------------------
-- Mismo filtro que la rama nueva de commission_preview, SIN exigir la marca:
-- commission_preview = esta grilla filtrada por is_paid y sin las filas
-- 'missing_contract_start'. Si se cambia uno, cambiar el otro.
CREATE OR REPLACE FUNCTION public.commission_payment_candidates(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date
)
RETURNS TABLE (
  sale_id uuid, contract_number text, contract_start_date date, sale_date date,
  client_name text, client_display_id text, plan_name text, sale_type text,
  group_type text, total_amount numeric, is_paid boolean, paid_confirmed_at timestamptz,
  rule_id uuid, calc_mode text, percent numeric, base_type text, base_amount numeric,
  commission_amount numeric, error_code text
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
         c.group_type, s.total_amount::numeric, (pay.sale_id IS NOT NULL), pay.confirmed_at,
         c.rule_id, c.calc_mode, c.percent, c.base_type, c.base_amount,
         c.commission_amount,
         -- Sin fecha de inicio no hay mes: se muestra para que la corrijan, y
         -- commission_preview la excluye (no se puede liquidar).
         CASE WHEN s.contract_start_date IS NULL THEN 'missing_contract_start' ELSE c.error_code END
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


-- 5. commission_preview: copia TEXTUAL de 20260819000003 (L191-232, identica a
--    la desplegada en BR prod) con UNA sola modificacion: la condicion de
--    elegibilidad pasa a ser un OR entre la rama de siempre (intacta, entre
--    parentesis) y la rama nueva. Misma firma y mismo retorno => CREATE OR
--    REPLACE conserva los GRANT; igual se repiten.
-- ============================================================================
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
      -- Rama nueva: mismo filtro que commission_payment_candidates + la marca.
      OR (v_accrual_event = 'inicio_contrato_pagado'
        AND s.status::text = 'completado'
        AND s.contract_start_date <= p_to
        AND s.contract_start_date >= v_cutoff
        AND EXISTS (SELECT 1 FROM public.commission_sale_payments pay WHERE pay.sale_id = s.id))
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

$paso0$, chr(13), '');
  END IF;
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('20261221000001', 'commission_payment_selection', ARRAY['-- aplicada por sql/aplicar-comisiones-parametrizacion.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 20261221000002_commission_settled_outside
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='commission_sale_payments' AND column_name='outcome') THEN
    EXECUTE replace($paso1$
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

$paso1$, chr(13), '');
  END IF;
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('20261221000002', 'commission_settled_outside', ARRAY['-- aplicada por sql/aplicar-comisiones-parametrizacion.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 20261222000001_commission_parametrization
  IF true THEN
    EXECUTE replace($paso2$
-- ============================================================================
-- Comisiones parametrizables (pedido del cliente, 2026-12-22: "lo mas
-- parametrico posible, sin afectar el funcionamiento actual de una venta").
--
--   1. commission_types: catalogo de tipos de comision propios (convenio, PO,
--      CONT...). Los porcentajes NO van aca: van en commission_rules, como
--      siempre, con vendedor / plan / vigencia.
--   2. commission_sale_types: clasificacion de una venta hecha al liquidar.
--      sales.sale_type NO se toca (es el dato con el que se firmo).
--   3. commission_salesperson_rates: % del vendedor con "vigente desde".
--   4. commission_salespeople.monthly_allowance: viatico habitual (la pantalla
--      lo sugiere; se sigue agregando como ajuste a mano).
--   5. commission_settings: tolerancias de los avisos.
--   6. commission_calculate_sale: usa 2 y 3. Con esas tablas vacias da
--      EXACTAMENTE lo mismo que antes.
--   7. RPCs: commission_create_type, commission_set_sales_type,
--      commission_sale_alerts (avisos, solo lectura).
--
-- ADITIVO: ninguna fila existente se escribe y ninguna tabla de ventas cambia.
-- commission_preview, _payment_candidates y _generate_period no se tocan:
-- leen todo a traves de commission_calculate_sale.
-- ============================================================================

-- 1. Catalogo de tipos ----------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.commission_types (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  code text NOT NULL,
  name text NOT NULL,
  report_code text,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_types_company_code_key UNIQUE (company_id, code),
  CONSTRAINT commission_types_code_format_check CHECK (code ~ '^[a-z0-9_]{1,40}$'),
  -- Los 4 de sales.sale_type son del sistema: no se pueden pisar.
  CONSTRAINT commission_types_code_reserved_check
    CHECK (code NOT IN ('venta_nueva', 'reingreso', 'alta_adherente', 'cambio_plan')),
  CONSTRAINT commission_types_name_check CHECK (btrim(name) <> '' AND length(name) <= 60),
  CONSTRAINT commission_types_report_code_check
    CHECK (report_code IS NULL OR (btrim(report_code) <> '' AND length(report_code) <= 20))
);
COMMENT ON TABLE public.commission_types IS
  'Tipos de comision propios de la empresa, ademas de los 4 sale_type del sistema. Un tipo de esta tabla exige una regla propia en commission_rules (si no: type_without_rule). No se borran: se desactivan.';

DROP TRIGGER IF EXISTS commission_types_touch_updated_at ON public.commission_types;
CREATE TRIGGER commission_types_touch_updated_at BEFORE UPDATE ON public.commission_types
FOR EACH ROW EXECUTE FUNCTION public.commission_touch_updated_at();

ALTER TABLE public.commission_types ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS commission_types_read ON public.commission_types;
CREATE POLICY commission_types_read ON public.commission_types
FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id));
DROP POLICY IF EXISTS commission_types_insert ON public.commission_types;
CREATE POLICY commission_types_insert ON public.commission_types
FOR INSERT TO authenticated WITH CHECK (public.commission_can_write_company(company_id));
DROP POLICY IF EXISTS commission_types_update ON public.commission_types;
CREATE POLICY commission_types_update ON public.commission_types
FOR UPDATE TO authenticated
USING (public.commission_can_write_company(company_id))
WITH CHECK (public.commission_can_write_company(company_id));

-- UPDATE por columna: el codigo no se cambia (lo referencian reglas e items).
REVOKE ALL ON TABLE public.commission_types FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.commission_types TO authenticated;
GRANT UPDATE (name, report_code, is_active) ON TABLE public.commission_types TO authenticated;


-- 2. Clasificacion de una venta -------------------------------------------------
CREATE TABLE IF NOT EXISTS public.commission_sale_types (
  sale_id uuid PRIMARY KEY REFERENCES public.sales(id) ON DELETE CASCADE,
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  type_code text NOT NULL,
  set_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  set_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS commission_sale_types_company_idx ON public.commission_sale_types (company_id);
CREATE INDEX IF NOT EXISTS commission_sale_types_set_by_idx ON public.commission_sale_types (set_by) WHERE set_by IS NOT NULL;
COMMENT ON TABLE public.commission_sale_types IS
  'Tipo con el que comisiona una venta cuando difiere de sales.sale_type. Solo se escribe por commission_set_sales_type; se rechaza si la venta ya esta en una liquidacion no anulada.';

ALTER TABLE public.commission_sale_types ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS commission_sale_types_read ON public.commission_sale_types;
CREATE POLICY commission_sale_types_read ON public.commission_sale_types
FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id));
REVOKE ALL ON TABLE public.commission_sale_types FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.commission_sale_types TO authenticated;


-- 3. % del vendedor con vigencia ------------------------------------------------
CREATE TABLE IF NOT EXISTS public.commission_salesperson_rates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL,
  salesperson_id uuid NOT NULL,
  percent numeric(5,2) NOT NULL,
  base text NOT NULL DEFAULT 'net_of_fee_and_tax',
  valid_from date NOT NULL,
  created_by uuid DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_salesperson_rates_percent_check CHECK (percent >= 0 AND percent <= 100),
  CONSTRAINT commission_salesperson_rates_base_check
    CHECK (base IN ('plan_price', 'sale_total_amount', 'net_of_fee_and_tax')),
  CONSTRAINT commission_salesperson_rates_key UNIQUE (company_id, salesperson_id, valid_from),
  -- Compuesta: ademas de existir, el vendedor esta configurado en ESA empresa.
  CONSTRAINT commission_salesperson_rates_salesperson_fkey
    FOREIGN KEY (company_id, salesperson_id)
    REFERENCES public.commission_salespeople (company_id, salesperson_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS commission_salesperson_rates_created_by_idx
  ON public.commission_salesperson_rates (created_by) WHERE created_by IS NOT NULL;
COMMENT ON TABLE public.commission_salesperson_rates IS
  '% del vendedor desde una fecha de venta. Rige la fila mas nueva con valid_from <= sale_date; sin ninguna, commission_salespeople.default_percent.';

ALTER TABLE public.commission_salesperson_rates ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS commission_salesperson_rates_read ON public.commission_salesperson_rates;
CREATE POLICY commission_salesperson_rates_read ON public.commission_salesperson_rates
FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id));
DROP POLICY IF EXISTS commission_salesperson_rates_insert ON public.commission_salesperson_rates;
CREATE POLICY commission_salesperson_rates_insert ON public.commission_salesperson_rates
FOR INSERT TO authenticated WITH CHECK (public.commission_can_write_company(company_id));
DROP POLICY IF EXISTS commission_salesperson_rates_delete ON public.commission_salesperson_rates;
CREATE POLICY commission_salesperson_rates_delete ON public.commission_salesperson_rates
FOR DELETE TO authenticated USING (public.commission_can_write_company(company_id));
REVOKE ALL ON TABLE public.commission_salesperson_rates FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.commission_salesperson_rates TO authenticated;


-- 4 y 5. Viatico habitual y tolerancias de los avisos ---------------------------
ALTER TABLE public.commission_salespeople ADD COLUMN IF NOT EXISTS monthly_allowance numeric(14,2);
ALTER TABLE public.commission_salespeople DROP CONSTRAINT IF EXISTS commission_salespeople_allowance_check;
ALTER TABLE public.commission_salespeople ADD CONSTRAINT commission_salespeople_allowance_check
  CHECK (monthly_allowance IS NULL OR monthly_allowance >= 0);
COMMENT ON COLUMN public.commission_salespeople.monthly_allowance IS
  'Viatico habitual: la pantalla lo propone al agregar el ajuste. No se liquida solo.';

ALTER TABLE public.commission_settings ADD COLUMN IF NOT EXISTS alert_start_days integer NOT NULL DEFAULT 60;
ALTER TABLE public.commission_settings ADD COLUMN IF NOT EXISTS alert_duplicate_months integer NOT NULL DEFAULT 12;
ALTER TABLE public.commission_settings DROP CONSTRAINT IF EXISTS commission_settings_alerts_check;
ALTER TABLE public.commission_settings ADD CONSTRAINT commission_settings_alerts_check
  CHECK (alert_start_days BETWEEN 1 AND 3650 AND alert_duplicate_months BETWEEN 0 AND 120);
COMMENT ON COLUMN public.commission_settings.alert_start_days IS
  'Aviso "fecha de inicio dudosa": diferencia maxima en dias entre la venta y el inicio del contrato.';
COMMENT ON COLUMN public.commission_settings.alert_duplicate_months IS
  'Aviso "posible duplicada": cuantos meses mirar alrededor de la venta. 0 = no avisar.';


-- 6. Calculo --------------------------------------------------------------------
--    Copia textual de 20261007000001; lo nuevo esta marcado con [param].
CREATE OR REPLACE FUNCTION public.commission_calculate_sale(p_sale_id uuid)
RETURNS TABLE (
  sale_id uuid, sale_date date, client_display_id text, client_sequence integer,
  client_name text, plan_name text, group_type text, rule_id uuid,
  calc_mode text, percent numeric, base_type text, base_amount numeric,
  commission_amount numeric, error_code text, sale_type text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_sale public.sales%ROWTYPE;
  v_client public.clients%ROWTYPE;
  v_plan public.plans%ROWTYPE;
  v_rule public.commission_rules%ROWTYPE;
  v_group_type text;
  v_base numeric;
  v_decimals integer;
  v_default_percent numeric(5,2);
  v_default_base text;
  v_admin_fee numeric;
  v_tax_divisor numeric;
  v_type text;              -- [param] tipo efectivo: clasificacion de comisiones o, si no hay, sales.sale_type
  v_custom boolean := false; -- [param] el tipo es del catalogo commission_types
BEGIN
  SELECT * INTO v_sale FROM public.sales s WHERE s.id = p_sale_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'sale not found' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO v_client FROM public.clients c WHERE c.id = v_sale.client_id;
  SELECT * INTO v_plan FROM public.plans p WHERE p.id = v_sale.plan_id;

  SELECT COALESCE(MAX(ccs.decimal_places), 0) INTO v_decimals
  FROM public.company_currency_settings ccs
  WHERE ccs.company_id = v_sale.company_id;
  v_decimals := GREATEST(COALESCE(v_decimals, 0), 0);

  sale_id := v_sale.id;
  sale_date := v_sale.sale_date;
  client_display_id := COALESCE(NULLIF(v_client.dni, ''), v_sale.client_id::text);
  client_sequence := NULL;
  client_name := btrim(concat_ws(' ', v_client.first_name, v_client.last_name));
  plan_name := COALESCE(v_plan.name, 'SIN PLAN');
  -- Mismo COALESCE que usa el resolvedor de reglas, para que lo que se muestra
  -- y lo que se liquida sea exactamente el valor contra el que se matcheó.
  -- [param] La clasificacion hecha al liquidar manda sobre sales.sale_type, que no se toca.
  SELECT cst.type_code INTO v_type FROM public.commission_sale_types cst WHERE cst.sale_id = v_sale.id;
  v_type := COALESCE(v_type, v_sale.sale_type, 'venta_nueva');
  v_custom := EXISTS (
    SELECT 1 FROM public.commission_types ct WHERE ct.company_id = v_sale.company_id AND ct.code = v_type
  );
  sale_type := v_type;

  IF NOT EXISTS (
    SELECT 1 FROM public.commission_settings st
    WHERE st.company_id = v_sale.company_id AND st.is_enabled
  ) THEN error_code := 'module_disabled'; RETURN NEXT; RETURN; END IF;

  SELECT cs.default_percent, cs.default_base
    INTO v_default_percent, v_default_base
  FROM public.commission_salespeople cs
  WHERE cs.company_id = v_sale.company_id
    AND cs.salesperson_id = v_sale.salesperson_id
    AND cs.is_active;
  IF NOT FOUND THEN error_code := 'salesperson_not_configured'; RETURN NEXT; RETURN; END IF;

  SELECT ps.group_type INTO v_group_type
  FROM public.commission_plan_settings ps
  WHERE ps.company_id = v_sale.company_id AND ps.plan_id = v_sale.plan_id AND ps.is_active;
  group_type := v_group_type;
  IF v_client.id IS NULL OR v_sale.client_id IS NULL THEN error_code := 'client_not_configured'; RETURN NEXT; RETURN; END IF;
  IF v_group_type IS NULL THEN error_code := 'plan_not_configured'; RETURN NEXT; RETURN; END IF;

  SELECT r.* INTO v_rule
  FROM public.commission_rules r
  WHERE r.company_id = v_sale.company_id
    AND r.is_active
    AND v_sale.sale_date IS NOT NULL
    AND r.valid_from <= v_sale.sale_date
    AND (r.valid_to IS NULL OR r.valid_to >= v_sale.sale_date)
    AND (r.salesperson_id IS NULL OR r.salesperson_id = v_sale.salesperson_id)
    AND (r.plan_id IS NULL OR r.plan_id = v_sale.plan_id)
    AND (r.sale_type IS NULL OR r.sale_type = v_type)
    -- [param] Un tipo del catalogo solo acepta reglas hechas para el.
    AND (NOT v_custom OR r.sale_type = v_type)
    AND (r.group_type IS NULL OR r.group_type = v_group_type)
  ORDER BY r.priority DESC,
    (r.salesperson_id IS NOT NULL) DESC,
    (r.plan_id IS NOT NULL) DESC,
    (r.sale_type IS NOT NULL) DESC,
    (r.group_type IS NOT NULL) DESC,
    r.specificity DESC, r.valid_from DESC, r.id
  LIMIT 1;

  -- Sin regla aplicable: respaldo con el porcentaje por defecto del vendedor.
  IF v_rule.id IS NULL THEN
    -- [param] Un tipo del catalogo (convenio, PO...) sin regla propia NO cae en el
    -- % del vendedor: pagaria de mas en silencio. Queda con error y bloquea.
    IF v_custom THEN error_code := 'type_without_rule'; RETURN NEXT; RETURN; END IF;
    -- [param] % del vendedor con vigencia; sin filas, el default de siempre.
    SELECT sr.percent, sr.base INTO v_default_percent, v_default_base
    FROM public.commission_salesperson_rates sr
    WHERE sr.company_id = v_sale.company_id AND sr.salesperson_id = v_sale.salesperson_id
      AND sr.valid_from <= v_sale.sale_date
    ORDER BY sr.valid_from DESC LIMIT 1;
    IF NOT FOUND THEN
      SELECT cs.default_percent, cs.default_base INTO v_default_percent, v_default_base
      FROM public.commission_salespeople cs
      WHERE cs.company_id = v_sale.company_id AND cs.salesperson_id = v_sale.salesperson_id AND cs.is_active;
    END IF;
    IF v_default_percent IS NULL THEN
      error_code := 'no_rule'; RETURN NEXT; RETURN;
    END IF;
    v_default_base := COALESCE(v_default_base, 'sale_total_amount');
    -- [reporte] Base neta: (total - gasto administrativo) / divisor de IVA.
    -- Sin gasto vigente NO se asume 0: la venta queda con error y bloquea.
    IF v_default_base = 'net_of_fee_and_tax' THEN
      v_admin_fee := public.commission_admin_fee_for(v_sale.company_id, v_type, v_sale.sale_date);
      SELECT st.tax_divisor INTO v_tax_divisor FROM public.commission_settings st WHERE st.company_id = v_sale.company_id;
      IF v_admin_fee IS NULL OR COALESCE(v_tax_divisor, 0) <= 0 THEN
        calc_mode := 'percent'; percent := v_default_percent; base_type := v_default_base;
        error_code := 'admin_fee_not_configured'; RETURN NEXT; RETURN;
      END IF;
    END IF;
    v_base := CASE v_default_base
      WHEN 'plan_price' THEN COALESCE(v_plan.price, 0)
      WHEN 'net_of_fee_and_tax' THEN (COALESCE(v_sale.total_amount, 0) - v_admin_fee) / v_tax_divisor
      ELSE COALESCE(v_sale.total_amount, 0)
    END;
    rule_id := NULL;
    calc_mode := 'percent';
    percent := v_default_percent;
    base_type := v_default_base;
    base_amount := round(v_base, v_decimals);
    IF v_base <= 0 THEN error_code := 'invalid_base_amount'; RETURN NEXT; RETURN; END IF;
    commission_amount := round(v_base * v_default_percent / 100, v_decimals);
    error_code := NULL;
    RETURN NEXT; RETURN;
  END IF;

  -- [reporte] Misma base neta para las reglas, con el mismo criterio.
  IF v_rule.base = 'net_of_fee_and_tax' THEN
    v_admin_fee := public.commission_admin_fee_for(v_sale.company_id, v_type, v_sale.sale_date);
    SELECT st.tax_divisor INTO v_tax_divisor FROM public.commission_settings st WHERE st.company_id = v_sale.company_id;
    rule_id := v_rule.id; calc_mode := v_rule.calc_mode; percent := v_rule.percent; base_type := v_rule.base;
    IF v_admin_fee IS NULL OR COALESCE(v_tax_divisor, 0) <= 0 THEN
      error_code := 'admin_fee_not_configured'; RETURN NEXT; RETURN;
    END IF;
    -- Tambien en modo 'fixed': una base neta <= 0 no puede llegar a commission_items.
    IF COALESCE(v_sale.total_amount, 0) - v_admin_fee <= 0 THEN
      base_amount := round((COALESCE(v_sale.total_amount, 0) - v_admin_fee) / v_tax_divisor, v_decimals);
      error_code := 'invalid_base_amount'; RETURN NEXT; RETURN;
    END IF;
  END IF;

  CASE v_rule.base
    WHEN 'plan_price' THEN v_base := COALESCE(v_plan.price, 0);
    WHEN 'sale_total_amount' THEN v_base := COALESCE(v_sale.total_amount, 0);
    WHEN 'net_of_fee_and_tax' THEN v_base := (COALESCE(v_sale.total_amount, 0) - v_admin_fee) / v_tax_divisor;
    WHEN 'per_adherent' THEN v_base := NULL;
  END CASE;

  rule_id := v_rule.id;
  calc_mode := v_rule.calc_mode;
  percent := v_rule.percent;
  base_type := v_rule.base;
  IF v_rule.base = 'per_adherent' THEN
    error_code := 'per_adherent_not_defined'; RETURN NEXT; RETURN;
  END IF;
  base_amount := round(v_base, v_decimals);
  IF v_rule.calc_mode = 'percent' AND v_base <= 0 THEN
    error_code := 'invalid_base_amount'; RETURN NEXT; RETURN;
  END IF;
  commission_amount := CASE v_rule.calc_mode
    WHEN 'percent' THEN round(v_base * v_rule.percent / 100, v_decimals)
    ELSE round(v_rule.fixed_amount, v_decimals)
  END;
  error_code := NULL;
  RETURN NEXT;
END;
$function$;


-- 7a. Crear un tipo con su regla y su gasto, todo o nada --------------------------
--     SECURITY INVOKER: la RLS de cada tabla decide si puede.
CREATE OR REPLACE FUNCTION public.commission_create_type(
  p_company_id uuid, p_code text, p_name text, p_report_code text,
  p_calc_mode text, p_percent numeric, p_fixed_amount numeric, p_base text,
  p_admin_fee numeric, p_valid_from date
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $function$
DECLARE v_id uuid;
BEGIN
  INSERT INTO public.commission_types (company_id, code, name, report_code)
  VALUES (p_company_id, p_code, btrim(p_name), NULLIF(btrim(COALESCE(p_report_code, '')), ''))
  RETURNING id INTO v_id;

  INSERT INTO public.commission_rules (
    company_id, sale_type, calc_mode, percent, fixed_amount, base, valid_from, created_by
  ) VALUES (
    p_company_id, p_code, p_calc_mode,
    CASE WHEN p_calc_mode = 'percent' THEN p_percent END,
    CASE WHEN p_calc_mode = 'fixed' THEN p_fixed_amount END,
    p_base, p_valid_from, (SELECT auth.uid())
  );

  -- Sin fila de gasto, la base neta da admin_fee_not_configured (nunca se asume 0).
  IF p_base = 'net_of_fee_and_tax' THEN
    INSERT INTO public.commission_admin_fees (company_id, sale_type, amount, valid_from)
    VALUES (p_company_id, p_code, p_admin_fee, p_valid_from);
  END IF;
  RETURN v_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_create_type(uuid, text, text, text, text, numeric, numeric, text, numeric, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_create_type(uuid, text, text, text, text, numeric, numeric, text, numeric, date) TO authenticated;


-- 7b. Clasificar ventas (NULL = volver al tipo original) ---------------------------
CREATE OR REPLACE FUNCTION public.commission_set_sales_type(p_sale_ids uuid[], p_type_code text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_company_id uuid;
  v_wanted integer;
  v_found integer;
  v_blocked text;
  v_count integer;
  v_type text := NULLIF(btrim(COALESCE(p_type_code, '')), '');
BEGIN
  SELECT count(DISTINCT x) INTO v_wanted FROM unnest(COALESCE(p_sale_ids, '{}'::uuid[])) x WHERE x IS NOT NULL;
  IF v_wanted = 0 THEN RETURN 0; END IF;

  -- Mismo permiso y mismo candado que commission_set_sales_paid / _generate_period.
  FOR v_company_id IN SELECT DISTINCT s.company_id FROM public.sales s WHERE s.id = ANY (p_sale_ids) ORDER BY 1 LOOP
    PERFORM public.commission_authorize_company(v_company_id, true);
    PERFORM 1 FROM public.commission_settings st WHERE st.company_id = v_company_id FOR UPDATE;
    IF v_type IS NOT NULL
       AND v_type NOT IN ('venta_nueva', 'reingreso', 'alta_adherente', 'cambio_plan')
       AND NOT EXISTS (
         SELECT 1 FROM public.commission_types ct
         WHERE ct.company_id = v_company_id AND ct.code = v_type AND ct.is_active
       ) THEN
      RAISE EXCEPTION 'el tipo de comision "%" no existe o esta inactivo', v_type USING ERRCODE = '23514';
    END IF;
  END LOOP;

  SELECT count(*) INTO v_found FROM public.sales s WHERE s.id = ANY (p_sale_ids);
  IF v_found <> v_wanted THEN RAISE EXCEPTION 'sale not found' USING ERRCODE = 'P0002'; END IF;

  SELECT string_agg(DISTINCT cp.liquidation_number, ', ') INTO v_blocked
  FROM public.commission_items ci
  JOIN public.commission_periods cp ON cp.id = ci.period_id
  WHERE ci.sale_id = ANY (p_sale_ids) AND cp.status <> 'anulada';
  IF v_blocked IS NOT NULL THEN
    RAISE EXCEPTION 'la venta ya esta liquidada en %; anule esa liquidacion antes de cambiar el tipo', v_blocked
      USING ERRCODE = '55000';
  END IF;

  IF v_type IS NULL THEN
    DELETE FROM public.commission_sale_types cst WHERE cst.sale_id = ANY (p_sale_ids);
  ELSE
    -- Elegir el tipo original es lo mismo que no clasificar.
    DELETE FROM public.commission_sale_types cst USING public.sales s
    WHERE cst.sale_id = s.id AND s.id = ANY (p_sale_ids) AND COALESCE(s.sale_type, 'venta_nueva') = v_type;
    INSERT INTO public.commission_sale_types (sale_id, company_id, type_code, set_by)
    SELECT s.id, s.company_id, v_type, (SELECT auth.uid())
    FROM public.sales s
    WHERE s.id = ANY (p_sale_ids) AND COALESCE(s.sale_type, 'venta_nueva') <> v_type
    ON CONFLICT (sale_id) DO UPDATE
      SET type_code = EXCLUDED.type_code, set_by = EXCLUDED.set_by, set_at = now();
  END IF;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_set_sales_type(uuid[], text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_set_sales_type(uuid[], text) TO authenticated;


-- 7c. Avisos (solo lectura, no bloquean nada) ----------------------------------------
--     Incluye ventas que la grilla NO muestra: con el inicio mal cargado (anio
--     2000, 2027...) una venta nunca apareceria y nadie se enteraria.
CREATE OR REPLACE FUNCTION public.commission_sale_alerts(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date
)
RETURNS TABLE (
  sale_id uuid, contract_number text, client_name text, sale_date date,
  contract_start_date date, in_grid boolean, alert text, detail text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE v_st public.commission_settings%ROWTYPE;
BEGIN
  PERFORM public.commission_authorize_company(p_company_id, false);
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN RAISE EXCEPTION 'invalid period dates' USING ERRCODE = '22007'; END IF;
  SELECT * INTO v_st FROM public.commission_settings st WHERE st.company_id = p_company_id AND st.is_enabled;
  IF NOT FOUND THEN RAISE EXCEPTION 'commission module is disabled or not configured' USING ERRCODE = '55000'; END IF;

  RETURN QUERY
  WITH base AS (
    SELECT s.id, s.contract_number::text AS num, s.sale_date AS vd, s.contract_start_date AS ini,
           s.notes AS obs, s.total_amount AS total,
           btrim(concat_ws(' ', c.first_name, c.last_name)) AS cliente,
           upper(regexp_replace(COALESCE(c.dni, ''), '[^A-Za-z0-9]', '', 'g')) AS doc,
           COALESCE(cst.type_code, s.sale_type, 'venta_nueva') AS tipo,
           abs(s.contract_start_date - s.sale_date) > v_st.alert_start_days AS lejos,
           CASE WHEN v_st.accrual_event = 'inicio_contrato_pagado'
             THEN COALESCE(s.contract_start_date BETWEEN v_st.contract_start_from AND p_to, false)
             ELSE COALESCE(s.sale_date BETWEEN p_from AND p_to, false) END AS visible
    FROM public.sales s
    LEFT JOIN public.clients c ON c.id = s.client_id
    LEFT JOIN public.commission_sale_types cst ON cst.sale_id = s.id
    WHERE s.company_id = p_company_id AND s.salesperson_id = p_salesperson_id
      AND s.status::text = 'completado'
      AND NOT EXISTS (
        SELECT 1 FROM public.commission_items ci JOIN public.commission_periods cp ON cp.id = ci.period_id
        WHERE ci.sale_id = s.id AND cp.status <> 'anulada')
      AND NOT EXISTS (
        SELECT 1 FROM public.commission_sale_payments pay WHERE pay.sale_id = s.id AND pay.outcome = 'liquidada_fuera')
  ), alcance AS (
    -- Lo que se ve, mas lo vendido desde el corte que la grilla dejaria afuera.
    SELECT b.* FROM base b
    WHERE b.visible
       OR (v_st.accrual_event = 'inicio_contrato_pagado'
           AND b.vd BETWEEN v_st.contract_start_from AND p_to
           AND b.ini IS NOT NULL AND (b.lejos OR b.ini < v_st.contract_start_from))
  )
  SELECT a.id, a.num, a.cliente, a.vd, a.ini, a.visible, x.alert, x.detail
  FROM alcance a
  CROSS JOIN LATERAL (
    SELECT 'fecha_inicio_dudosa'::text AS alert,
           format('vendida el %s, inicia el %s', to_char(a.vd, 'DD/MM/YYYY'), to_char(a.ini, 'DD/MM/YYYY')) AS detail
    WHERE a.lejos
    UNION ALL
    SELECT 'inicio_antes_del_corte',
           format('inicia el %s, antes del corte %s', to_char(a.ini, 'DD/MM/YYYY'), to_char(v_st.contract_start_from, 'DD/MM/YYYY'))
    WHERE NOT a.visible AND NOT a.lejos
    UNION ALL
    SELECT 'posible_duplicada', 'mismo documento que ' || dup.lista
    FROM (
      SELECT string_agg(COALESCE(s2.contract_number, 'sin numero')
             || CASE WHEN s2.total_amount = a.total THEN ' (mismo importe)' ELSE '' END, ', ' ORDER BY s2.sale_date, s2.id) AS lista
      FROM public.clients c2 JOIN public.sales s2 ON s2.client_id = c2.id
      WHERE c2.company_id = p_company_id AND s2.company_id = p_company_id AND s2.id <> a.id
        AND a.doc <> '' AND upper(regexp_replace(COALESCE(c2.dni, ''), '[^A-Za-z0-9]', '', 'g')) = a.doc
        AND s2.status::text = 'completado'
        AND COALESCE(s2.sale_type, 'venta_nueva') NOT IN ('alta_adherente', 'cambio_plan')
        AND s2.sale_date BETWEEN a.vd - make_interval(months => v_st.alert_duplicate_months)
                             AND a.vd + make_interval(months => v_st.alert_duplicate_months)
    ) dup
    WHERE v_st.alert_duplicate_months > 0 AND dup.lista IS NOT NULL
      AND a.tipo NOT IN ('alta_adherente', 'cambio_plan')
    UNION ALL
    SELECT 'posible_cambio_plan', 'la nota de la venta dice "' || left(btrim(a.obs), 80) || '"'
    WHERE a.tipo IN ('venta_nueva', 'reingreso') AND a.obs ~* 'cambio\s+de\s+plan'
  ) x
  ORDER BY a.visible, a.vd, a.id, x.alert;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_sale_alerts(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_sale_alerts(uuid, uuid, date, date) TO authenticated;

$paso2$, chr(13), '');
  END IF;
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('20261222000001', 'commission_parametrization', ARRAY['-- aplicada por sql/aplicar-comisiones-parametrizacion.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 20261222000002_commission_extras
  IF true THEN
    EXECUTE replace($paso3$
-- ============================================================================
-- Comisiones: bonificacion y viatico calculados (reglas del cliente, 2026-12-22).
--
--   Base   = comisiones de venta nueva + reingreso + inclusion, mas los tipos
--            propios marcados con counts_for_extras (p. ej. Convenio). NO suman
--            cambio de plan, PO ni CONT.
--   Viatico      = commission_salespeople.allowance_per_million por cada millon
--                  COMPLETO de la base.
--   Bonificacion = % del tramo mas alto alcanzado, sobre TODA la base
--                  (commission_bonus_tiers, por vendedor).
--
-- Comprobado con las planillas: base 7.424.545 -> viatico 700.000 y 20 % =
-- 1.484.909 (noviembre); base 4.515.455 -> 400.000 y 15 % = 677.318 (junio).
--
-- Los dos se cargan como ajustes del borrador (is_auto = true): se ven, se
-- pueden borrar y se recalculan. Los cargados a mano nunca se tocan.
--
-- ADITIVO e idempotente. Sin parametros cargados no cambia nada: ninguna
-- funcion existente se reemplaza y ningun calculo de venta se modifica.
-- ============================================================================

-- 1. Parametros -----------------------------------------------------------------
ALTER TABLE public.commission_types ADD COLUMN IF NOT EXISTS counts_for_extras boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.commission_types.counts_for_extras IS
  'Las comisiones de este tipo suman a la base del viatico y la bonificacion. Los del sistema ya estan definidos: suman venta_nueva, reingreso y alta_adherente; cambio_plan no.';
GRANT UPDATE (counts_for_extras) ON TABLE public.commission_types TO authenticated;

ALTER TABLE public.commission_salespeople ADD COLUMN IF NOT EXISTS allowance_per_million numeric(14,2);
ALTER TABLE public.commission_salespeople DROP CONSTRAINT IF EXISTS commission_salespeople_allowance_per_million_check;
ALTER TABLE public.commission_salespeople ADD CONSTRAINT commission_salespeople_allowance_per_million_check
  CHECK (allowance_per_million IS NULL OR allowance_per_million >= 0);
COMMENT ON COLUMN public.commission_salespeople.allowance_per_million IS
  'Viatico por cada millon completo de la base. NULL o 0 = no cobra viatico calculado.';

CREATE TABLE IF NOT EXISTS public.commission_bonus_tiers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL,
  salesperson_id uuid NOT NULL,
  min_base numeric(14,2) NOT NULL,
  percent numeric(5,2) NOT NULL,
  created_by uuid DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_bonus_tiers_min_base_check CHECK (min_base >= 0),
  CONSTRAINT commission_bonus_tiers_percent_check CHECK (percent >= 0 AND percent <= 100),
  CONSTRAINT commission_bonus_tiers_key UNIQUE (company_id, salesperson_id, min_base),
  CONSTRAINT commission_bonus_tiers_salesperson_fkey
    FOREIGN KEY (company_id, salesperson_id)
    REFERENCES public.commission_salespeople (company_id, salesperson_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS commission_bonus_tiers_created_by_idx
  ON public.commission_bonus_tiers (created_by) WHERE created_by IS NOT NULL;
COMMENT ON TABLE public.commission_bonus_tiers IS
  'Tramos de bonificacion por vendedor. Rige el de mayor min_base <= base, sobre toda la base. Sin filas, no hay bonificacion.';

ALTER TABLE public.commission_bonus_tiers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS commission_bonus_tiers_read ON public.commission_bonus_tiers;
CREATE POLICY commission_bonus_tiers_read ON public.commission_bonus_tiers
FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id));
DROP POLICY IF EXISTS commission_bonus_tiers_insert ON public.commission_bonus_tiers;
CREATE POLICY commission_bonus_tiers_insert ON public.commission_bonus_tiers
FOR INSERT TO authenticated WITH CHECK (public.commission_can_write_company(company_id));
DROP POLICY IF EXISTS commission_bonus_tiers_delete ON public.commission_bonus_tiers;
CREATE POLICY commission_bonus_tiers_delete ON public.commission_bonus_tiers
FOR DELETE TO authenticated USING (public.commission_can_write_company(company_id));
REVOKE ALL ON TABLE public.commission_bonus_tiers FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.commission_bonus_tiers TO authenticated;


-- 2. Marca de ajuste calculado ----------------------------------------------------
ALTER TABLE public.commission_period_adjustments ADD COLUMN IF NOT EXISTS is_auto boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.commission_period_adjustments.is_auto IS
  'true = lo cargo commission_apply_extras y se reemplaza al recalcular. false = cargado a mano (o sugerido): nunca se pisa.';
CREATE UNIQUE INDEX IF NOT EXISTS commission_period_adjustments_auto_key
  ON public.commission_period_adjustments (period_id, concept) WHERE is_auto;


-- Lo cargado a mano manda tambien si llega DESPUES del calculado: sin esto
-- quedarian los dos y se pagaria dos veces.
CREATE OR REPLACE FUNCTION public.commission_manual_replaces_auto()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  DELETE FROM public.commission_period_adjustments a
  WHERE a.period_id = NEW.period_id AND a.concept = NEW.concept AND a.is_auto;
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_manual_replaces_auto() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS commission_period_adjustments_manual_wins ON public.commission_period_adjustments;
CREATE TRIGGER commission_period_adjustments_manual_wins
AFTER INSERT ON public.commission_period_adjustments
FOR EACH ROW WHEN (NOT NEW.is_auto AND NEW.item_id IS NULL AND NEW.concept IN ('viatico', 'bonificacion'))
EXECUTE FUNCTION public.commission_manual_replaces_auto();


-- 3. Calculo (solo lectura) ---------------------------------------------------------
CREATE OR REPLACE FUNCTION public.commission_period_extras(p_period_id uuid)
RETURNS TABLE (
  base_amount numeric, excluded_amount numeric,
  allowance_per_million numeric, allowance_amount numeric,
  bonus_percent numeric, bonus_amount numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_period public.commission_periods%ROWTYPE;
  v_decimals integer;
BEGIN
  SELECT * INTO v_period FROM public.commission_periods p WHERE p.id = p_period_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'commission period not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.commission_authorize_company(v_period.company_id, false);

  SELECT GREATEST(COALESCE(MAX(ccs.decimal_places), 0), 0) INTO v_decimals
  FROM public.company_currency_settings ccs WHERE ccs.company_id = v_period.company_id;

  -- El tipo sale del item (con el que se liquido), no de la venta.
  SELECT COALESCE(sum(i.commission_amount) FILTER (WHERE i.cuenta), 0),
         COALESCE(sum(i.commission_amount) FILTER (WHERE NOT i.cuenta), 0)
    INTO base_amount, excluded_amount
  FROM (
    SELECT ci.commission_amount,
           (t.tipo IN ('venta_nueva', 'reingreso', 'alta_adherente') OR COALESCE(ct.counts_for_extras, false)) AS cuenta
    FROM public.commission_items ci
    CROSS JOIN LATERAL (SELECT COALESCE(ci.sale_type, ci.rule_snapshot->>'sale_type', 'venta_nueva') AS tipo) t
    LEFT JOIN public.commission_types ct ON ct.company_id = ci.company_id AND ct.code = t.tipo
    WHERE ci.period_id = p_period_id
  ) i;

  SELECT COALESCE(cs.allowance_per_million, 0) INTO allowance_per_million
  FROM public.commission_salespeople cs
  WHERE cs.company_id = v_period.company_id AND cs.salesperson_id = v_period.salesperson_id;
  allowance_per_million := COALESCE(allowance_per_million, 0);
  allowance_amount := round(floor(base_amount / 1000000) * allowance_per_million, v_decimals);

  SELECT bt.percent INTO bonus_percent
  FROM public.commission_bonus_tiers bt
  WHERE bt.company_id = v_period.company_id AND bt.salesperson_id = v_period.salesperson_id
    AND bt.min_base <= base_amount
  ORDER BY bt.min_base DESC LIMIT 1;
  bonus_percent := COALESCE(bonus_percent, 0);
  bonus_amount := round(base_amount * bonus_percent / 100, v_decimals);
  RETURN NEXT;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_period_extras(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_period_extras(uuid) TO authenticated;


-- 4. Cargar o recalcular en el borrador -----------------------------------------------
--    Devuelve los conceptos cargados y los que se saltearon porque ya habia uno
--    a mano: pagar los dos seria pagar dos veces.
CREATE OR REPLACE FUNCTION public.commission_apply_extras(p_period_id uuid)
RETURNS TABLE (applied text[], skipped text[])
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_period public.commission_periods%ROWTYPE;
  v_x record;
  v_manual text[];
  v_user_id uuid := (SELECT auth.uid());
BEGIN
  SELECT * INTO v_period FROM public.commission_periods p WHERE p.id = p_period_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'commission period not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.commission_authorize_company(v_period.company_id, true);
  IF v_period.status <> 'borrador' THEN RAISE EXCEPTION 'only draft periods accept adjustments' USING ERRCODE = '55000'; END IF;

  SELECT * INTO v_x FROM public.commission_period_extras(p_period_id);
  SELECT COALESCE(array_agg(DISTINCT a.concept), '{}') INTO v_manual
  FROM public.commission_period_adjustments a
  WHERE a.period_id = p_period_id AND NOT a.is_auto AND a.item_id IS NULL AND a.concept IN ('viatico', 'bonificacion');

  applied := '{}'; skipped := '{}';
  PERFORM set_config('app.commission_rpc_mutation', 'on', true);
  DELETE FROM public.commission_period_adjustments a WHERE a.period_id = p_period_id AND a.is_auto;

  IF v_x.allowance_amount > 0 THEN
    IF 'viatico' = ANY (v_manual) THEN skipped := skipped || 'viatico'::text;
    ELSE
      INSERT INTO public.commission_period_adjustments (period_id, company_id, concept, calc_mode, amount, sign, notes, created_by, is_auto)
      VALUES (p_period_id, v_period.company_id, 'viatico', 'amount', v_x.allowance_amount, 1,
        format('%s por cada millón de %s',
          replace(to_char(v_x.allowance_per_million, 'FM999,999,999,990'), ',', '.'),
          replace(to_char(v_x.base_amount, 'FM999,999,999,990'), ',', '.')),
        v_user_id, true);
      applied := applied || 'viatico'::text;
    END IF;
  END IF;

  IF v_x.bonus_amount > 0 THEN
    IF 'bonificacion' = ANY (v_manual) THEN skipped := skipped || 'bonificacion'::text;
    ELSE
      INSERT INTO public.commission_period_adjustments (period_id, company_id, concept, calc_mode, base_amount, percent, amount, sign, notes, created_by, is_auto)
      VALUES (p_period_id, v_period.company_id, 'bonificacion', 'percent', v_x.base_amount, v_x.bonus_percent, v_x.bonus_amount, 1,
        'Por tramo alcanzado', v_user_id, true);
      applied := applied || 'bonificacion'::text;
    END IF;
  END IF;
  RETURN NEXT;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_apply_extras(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_apply_extras(uuid) TO authenticated;

$paso3$, chr(13), '');
  END IF;
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('20261222000002', 'commission_extras', ARRAY['-- aplicada por sql/aplicar-comisiones-parametrizacion.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- Con las tablas nuevas vacias, ningun calculo puede cambiar.
  EXECUTE 'SELECT NOT EXISTS (SELECT 1 FROM public.commission_sale_types) AND NOT EXISTS (SELECT 1 FROM public.commission_salesperson_rates)' INTO v_vacias;
  v_despues := (SELECT count(*) || ':' || COALESCE(md5(string_agg(c::text, '|' ORDER BY s.id)), '-') FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c);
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
