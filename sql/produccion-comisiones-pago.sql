-- ============================================================================
-- BR PRODUCCION — COMISIONES — GRILLA "PAGO" (liquidar solo lo pagado,
-- por fecha de inicio de contrato)
-- ============================================================================
-- GENERADO por scripts/produccion/build-comisiones-pago.mjs. NO EDITAR A MANO.
-- Fuente: supabase/migrations/20261221000001_commission_payment_selection.sql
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
--     commission_settings, commission_periods, commission_items, sales, antes y despues. Si UNA cambio, ABORTA.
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
  IF md5(v_preview_def) <> '27fe2e2d92a274c897bf209fa4120d87'
     AND v_preview_def NOT LIKE '%commission_sale_payments%' THEN
    RAISE EXCEPTION 'ABORTADO: commission_preview no es la version esperada (md5 %). No se toco nada.', md5(v_preview_def);
  END IF;

  -- 1. Foto de las filas ----------------------------------------------------
  v_antes := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' | ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' | ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' | ' ||
    (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales);

  -- 2. Migracion 20261221000001 ---------------------------------------
  EXECUTE replace($paso$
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

$paso$, chr(13), '');

  -- 3. Registro de la version ----------------------------------------------
  IF to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
    VALUES ('20261221000001', 'commission_payment_selection', ARRAY['-- aplicada por sql/produccion-comisiones-pago.sql'])
    ON CONFLICT (version) DO NOTHING;
  END IF;

  -- 4. Guarda de datos ------------------------------------------------------
  v_despues := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' | ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' | ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' | ' ||
    (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales);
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
  ('version 20261221000001 registrada',
    to_regclass('supabase_migrations.schema_migrations') IS NULL
    OR EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = '20261221000001'))
) AS t(control, ok);
