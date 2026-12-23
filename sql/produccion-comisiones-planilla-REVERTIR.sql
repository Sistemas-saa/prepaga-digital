-- REVERSA de supabase/migrations/20261223000001_commission_planilla.sql.
-- Solo comisiones: no toca ventas, clientes ni adherentes. Aborta si ya hay algo cargado con la planilla nueva.
BEGIN;
SET LOCAL lock_timeout = '3s';
DO $control$
BEGIN
  IF EXISTS (SELECT 1 FROM public.commission_items WHERE manual_entry_id IS NOT NULL)
     OR EXISTS (SELECT 1 FROM public.commission_manual_entries) OR EXISTS (SELECT 1 FROM public.commission_sale_details)
     OR EXISTS (SELECT 1 FROM public.commission_rules WHERE calc_mode = 'difference')
     OR EXISTS (SELECT 1 FROM public.commission_settings WHERE sale_total_excludes_fee)
     OR EXISTS (SELECT 1 FROM public.commission_admin_fees WHERE per_person) THEN
    RAISE EXCEPTION 'ABORTADO: ya se uso la planilla nueva; revertir perderia datos o cambiaria comisiones';
  END IF;
END
$control$;
DROP FUNCTION public.commission_export_rows(uuid[]);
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
CREATE OR REPLACE FUNCTION public.commission_generate_period(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date,
  p_concept text DEFAULT 'COMISION VENTA PRE-PAGA', p_notes text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := (SELECT auth.uid()); v_settings public.commission_settings%ROWTYPE;
  v_salesperson public.profiles%ROWTYPE;
  v_period_id uuid; v_number text; v_currency varchar(3); v_count integer; v_errors integer; v_inserted integer;
BEGIN
  PERFORM public.commission_authorize_company(p_company_id, true);
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN RAISE EXCEPTION 'invalid period dates' USING ERRCODE = '22007'; END IF;
  IF btrim(COALESCE(p_concept, '')) = '' THEN RAISE EXCEPTION 'concept is required' USING ERRCODE = '23514'; END IF;

  SELECT * INTO v_settings FROM public.commission_settings st WHERE st.company_id = p_company_id FOR UPDATE;
  IF NOT FOUND OR NOT v_settings.is_enabled THEN RAISE EXCEPTION 'commission module is disabled or not configured' USING ERRCODE = '55000'; END IF;
  SELECT p.* INTO v_salesperson FROM public.profiles p WHERE p.id = p_salesperson_id AND p.company_id = p_company_id AND p.is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'active salesperson not found in company' USING ERRCODE = '55000'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.commission_salespeople cs
    WHERE cs.company_id = p_company_id AND cs.salesperson_id = p_salesperson_id AND cs.is_active
  ) THEN RAISE EXCEPTION 'salesperson is not enabled for commissions' USING ERRCODE = '55000'; END IF;

  v_number := v_settings.liquidation_prefix || lpad(v_settings.next_liquidation_number::text, 6, '0');
  SELECT COALESCE(ccs.currency_code, 'PYG') INTO v_currency FROM public.company_currency_settings ccs WHERE ccs.company_id = p_company_id;
  v_currency := COALESCE(v_currency, 'PYG');
  PERFORM set_config('app.commission_rpc_mutation', 'on', true);
  INSERT INTO public.commission_periods (
    company_id, liquidation_number, period_start, period_end, concept, salesperson_id,
    salesperson_name, salesperson_email, currency_code, created_by, notes
  ) VALUES (
    p_company_id, v_number, p_from, p_to, p_concept, p_salesperson_id,
    btrim(concat_ws(' ', v_salesperson.first_name, v_salesperson.last_name)), v_salesperson.email,
    v_currency, v_user_id, p_notes
  ) RETURNING id INTO v_period_id;

  WITH preview AS MATERIALIZED (
    SELECT * FROM public.commission_preview(p_company_id, p_salesperson_id, p_from, p_to)
  ), inserted AS (
    INSERT INTO public.commission_items (
      period_id, company_id, salesperson_id, sale_id, item_number, group_type, sale_date,
      client_display_id, client_sequence, client_name, plan_name, percent, base_amount,
      commission_amount, concept, rule_id, rule_snapshot, sale_type
    )
    SELECT v_period_id, p_company_id, p_salesperson_id, pv.sale_id,
      row_number() OVER (ORDER BY pv.sale_date, pv.sale_id)::integer, pv.group_type, pv.sale_date,
      pv.client_display_id, pv.client_sequence, pv.client_name, pv.plan_name, pv.percent,
      pv.base_amount, pv.commission_amount, 'COMISION', pv.rule_id,
      CASE WHEN r.id IS NULL THEN
        jsonb_build_object('source', 'salesperson_default', 'calc_mode', 'percent',
          'percent', pv.percent, 'base', pv.base_type, 'sale_type', pv.sale_type)
      ELSE
        jsonb_build_object('source', 'rule', 'rule_id', r.id, 'calc_mode', r.calc_mode,
          'percent', r.percent, 'fixed_amount', r.fixed_amount, 'base', r.base,
          'priority', r.priority, 'specificity', r.specificity,
          'valid_from', r.valid_from, 'valid_to', r.valid_to, 'sale_type', pv.sale_type)
      END
      || CASE WHEN pv.base_type = 'net_of_fee_and_tax' THEN
        jsonb_build_object('admin_fee', public.commission_admin_fee_for(p_company_id, pv.sale_type, pv.sale_date),
          'tax_divisor', v_settings.tax_divisor,
          'gross_amount', (SELECT s2.total_amount FROM public.sales s2 WHERE s2.id = pv.sale_id))
      ELSE '{}'::jsonb END,
      pv.sale_type
    FROM preview pv
    LEFT JOIN public.commission_rules r ON r.id = pv.rule_id
    WHERE pv.error_code IS NULL
    RETURNING sale_id
  )
  SELECT (SELECT count(*) FROM preview),
    (SELECT count(*) FROM preview WHERE error_code IS NOT NULL),
    (SELECT count(*) FROM inserted)
  INTO v_count, v_errors, v_inserted;
  IF v_count = 0 THEN RAISE EXCEPTION 'no eligible sales for this period' USING ERRCODE = 'P0002'; END IF;
  IF v_errors > 0 THEN RAISE EXCEPTION 'preview contains % unresolved sale(s); period was not generated', v_errors USING ERRCODE = '23514'; END IF;
  IF v_inserted <> v_count THEN RAISE EXCEPTION 'period item materialization was incomplete' USING ERRCODE = '55000'; END IF;

  UPDATE public.commission_settings SET next_liquidation_number = next_liquidation_number + 1 WHERE company_id = p_company_id;
  RETURN v_period_id;
END;
$function$;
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
CREATE OR REPLACE FUNCTION public.commission_export_rows(p_period_ids uuid[])
RETURNS TABLE (
  period_id uuid, item_id uuid, sale_id uuid, item_number integer, group_type text,
  sale_date date, client_name text, client_display_id text, plan_name text,
  report_code text, sale_type text, contract_number text, lives integer,
  base_type text, calc_mode text, percent numeric, base_amount numeric,
  commission_amount numeric, gross_amount numeric, admin_fee numeric,
  tax_divisor numeric, sale_total_amount numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_company_id uuid;
BEGIN
  IF p_period_ids IS NULL OR cardinality(p_period_ids) = 0 THEN
    RETURN;
  END IF;

  FOR v_company_id IN
    SELECT DISTINCT cp.company_id FROM public.commission_periods cp WHERE cp.id = ANY(p_period_ids)
  LOOP
    PERFORM public.commission_authorize_company(v_company_id, false);
  END LOOP;

  RETURN QUERY
  SELECT ci.period_id::uuid,
         ci.id::uuid,
         ci.sale_id::uuid,
         ci.item_number::integer,
         ci.group_type::text,
         ci.sale_date::date,
         ci.client_name::text,
         ci.client_display_id::text,
         ci.plan_name::text,
         ps.report_code::text,
         COALESCE(ci.sale_type, ci.rule_snapshot->>'sale_type')::text,
         s.contract_number::text,
         (CASE
            WHEN c.client_type = 'empresa' OR COALESCE(bn.has_primary, false) THEN COALESCE(bn.n_active, 0)
            WHEN COALESCE(bn.n_active, 0) > 0 THEN bn.n_active + 1
            ELSE COALESCE(s.adherents_count, 0) + 1
          END)::integer,
         (ci.rule_snapshot->>'base')::text,
         (ci.rule_snapshot->>'calc_mode')::text,
         ci.percent::numeric,
         ci.base_amount::numeric,
         ci.commission_amount::numeric,
         (ci.rule_snapshot->>'gross_amount')::numeric,
         (ci.rule_snapshot->>'admin_fee')::numeric,
         (ci.rule_snapshot->>'tax_divisor')::numeric,
         s.total_amount::numeric
  FROM public.commission_items ci
  LEFT JOIN public.sales s ON s.id = ci.sale_id
  LEFT JOIN public.clients c ON c.id = s.client_id
  LEFT JOIN public.commission_plan_settings ps
    ON ps.company_id = ci.company_id AND ps.plan_id = s.plan_id
  LEFT JOIN LATERAL (
    SELECT count(*) FILTER (WHERE COALESCE(b.status, 'active') = 'active')::integer AS n_active,
           bool_or(COALESCE(b.is_primary, false) AND COALESCE(b.status, 'active') = 'active') AS has_primary
    FROM public.beneficiaries b
    WHERE b.sale_id = ci.sale_id
  ) bn ON true
  WHERE ci.period_id = ANY(p_period_ids)
  ORDER BY ci.period_id, ci.item_number;
END;
$$;
CREATE OR REPLACE FUNCTION public.commission_validate_accounting_company()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_company_id uuid;
  v_salesperson_id uuid;
BEGIN
  IF TG_TABLE_NAME = 'commission_periods' THEN
    SELECT company_id INTO v_company_id FROM public.profiles WHERE id = NEW.salesperson_id;
    IF v_company_id IS DISTINCT FROM NEW.company_id THEN
      RAISE EXCEPTION 'commission period salesperson must belong to the same company' USING ERRCODE = '23514';
    END IF;
  ELSE
    SELECT company_id, salesperson_id INTO v_company_id, v_salesperson_id
      FROM public.commission_periods WHERE id = NEW.period_id;
    IF v_company_id IS DISTINCT FROM NEW.company_id OR v_salesperson_id IS DISTINCT FROM NEW.salesperson_id THEN
      RAISE EXCEPTION 'commission item must match its period company and salesperson' USING ERRCODE = '23514';
    END IF;
    SELECT company_id, salesperson_id INTO v_company_id, v_salesperson_id
      FROM public.sales WHERE id = NEW.sale_id;
    IF v_company_id IS DISTINCT FROM NEW.company_id OR v_salesperson_id IS DISTINCT FROM NEW.salesperson_id THEN
      RAISE EXCEPTION 'commission item must match its sale company and salesperson' USING ERRCODE = '23514';
    END IF;
    IF NEW.rule_id IS NOT NULL THEN
      SELECT company_id INTO v_company_id FROM public.commission_rules WHERE id = NEW.rule_id;
      IF v_company_id IS DISTINCT FROM NEW.company_id THEN
        RAISE EXCEPTION 'commission item rule must belong to the same company' USING ERRCODE = '23514';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.commission_export_rows(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_export_rows(uuid[]) TO authenticated;
DROP FUNCTION public.commission_pending_entries(uuid, uuid, date, date);
DROP FUNCTION public.commission_calculate_line(uuid, uuid);
ALTER TABLE public.commission_items DROP CONSTRAINT commission_items_one_origin;
ALTER TABLE public.commission_items DROP COLUMN manual_entry_id;
ALTER TABLE public.commission_items ALTER COLUMN sale_id SET NOT NULL;
DROP TABLE public.commission_manual_entries, public.commission_sale_details, public.commission_plan_change_tiers, public.commission_agreements;
DROP FUNCTION public.commission_guard_line();
ALTER TABLE public.commission_rules DROP CONSTRAINT commission_rules_calc_mode_check, DROP CONSTRAINT commission_rules_calc_values_check;
ALTER TABLE public.commission_rules ADD CONSTRAINT commission_rules_calc_mode_check CHECK (calc_mode IN ('percent', 'fixed'));
ALTER TABLE public.commission_rules ADD CONSTRAINT commission_rules_calc_values_check
  CHECK ((calc_mode = 'percent' AND percent IS NOT NULL AND fixed_amount IS NULL) OR (calc_mode = 'fixed' AND fixed_amount IS NOT NULL AND percent IS NULL));
ALTER TABLE public.commission_types DROP COLUMN group_type, DROP COLUMN report_as_extra;
ALTER TABLE public.commission_admin_fees DROP COLUMN per_person;
ALTER TABLE public.commission_settings DROP COLUMN sale_total_excludes_fee, DROP COLUMN allowance_step, DROP COLUMN payment_methods, DROP COLUMN adjustment_presets, DROP COLUMN report_options;
DELETE FROM supabase_migrations.schema_migrations WHERE version = '20261223000001';
COMMIT;
NOTIFY pgrst, 'reload schema';
