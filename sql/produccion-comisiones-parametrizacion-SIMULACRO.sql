-- SIMULACRO (NO APLICA NADA): termina en el error "SIMULACRO OK". BR PROD: parametros de comisiones.
-- GENERADO por scripts/produccion/build-comisiones-parametrizacion.mjs. NO EDITAR A MANO.
-- Destino: ejiycfqxgtrzaysgpzmx. Todo o nada. Evitar los minutos :00 y :30.
DO $pase$
DECLARE
  v_sql text; v_negocio text; v_comis text; v_calc text;
  v_id uuid; v_per uuid; v_ok boolean; v_avisos text;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones
  IF to_regclass('public.commission_types') IS NOT NULL THEN RAISE EXCEPTION 'ABORTADO: ya esta aplicado'; END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.commission_calculate_sale(uuid)'::regprocedure) <> 'e060f5a81355360b4240a47a8ef846e4' THEN
    RAISE EXCEPTION 'ABORTADO: commission_calculate_sale no es la version esperada'; END IF;
  v_sql := btrim(replace($paso$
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
$paso$, chr(13), ''), chr(10));
  IF md5(v_sql) <> '297dd16046e7b467a184fbfb889d88de' THEN RAISE EXCEPTION 'ABORTADO: el texto de la migracion llego alterado (md5 %)', md5(v_sql); END IF;

  -- 1. Foto
  v_negocio := (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links);
  v_comis := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' ' ||
    (SELECT 'commission_salespeople:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salespeople) || ' ' ||
    (SELECT 'commission_rules:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_rules) || ' ' ||
    (SELECT 'commission_admin_fees:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_admin_fees) || ' ' ||
    (SELECT 'commission_plan_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_plan_settings) || ' ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' ' ||
    (SELECT 'commission_period_adjustments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_period_adjustments) || ' ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments);
  v_calc := (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c);

  -- 2. Migracion y registro
  EXECUTE v_sql;
  INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
  VALUES ('20261222000001', 'commission_parametrization', ARRAY['-- aplicada por sql/produccion-comisiones-parametrizacion.sql']) ON CONFLICT (version) DO NOTHING;

  -- 3. Ninguna fila existente cambio
  IF v_negocio IS DISTINCT FROM (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) THEN RAISE EXCEPTION 'ABORTADO: cambio una venta, cliente, adherente o firma'; END IF;
  IF v_comis IS DISTINCT FROM (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' ' ||
    (SELECT 'commission_salespeople:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salespeople) || ' ' ||
    (SELECT 'commission_rules:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_rules) || ' ' ||
    (SELECT 'commission_admin_fees:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_admin_fees) || ' ' ||
    (SELECT 'commission_plan_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_plan_settings) || ' ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' ' ||
    (SELECT 'commission_period_adjustments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_period_adjustments) || ' ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) THEN RAISE EXCEPTION 'ABORTADO: cambio una fila de comisiones'; END IF;

  -- 4. Ninguna comision cambio
  IF v_calc IS DISTINCT FROM (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c) THEN RAISE EXCEPTION 'ABORTADO: cambio el calculo de alguna venta'; END IF;

  -- 5. Prueba funcional con datos reales (SOLO simulacro: se revierte todo)
  PERFORM set_config('request.jwt.claims', '{"sub":"a76c7352-0b1b-4db6-9b4a-f1659f4aeee5","role":"authenticated"}', true);
  UPDATE public.commission_settings SET accrual_event = 'inicio_contrato_pagado', contract_start_from = '2026-12-01' WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
  PERFORM set_config('role', 'authenticated', true);
  PERFORM public.commission_create_type('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 'sim_convenio', 'Convenio', 'CONV', 'percent', 30, NULL, 'net_of_fee_and_tax', 0, '2026-01-01');
  SELECT g.sale_id INTO v_id FROM public.commission_payment_candidates('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31') g
   WHERE g.error_code IS NULL ORDER BY g.contract_number LIMIT 1;
  IF v_id IS NULL THEN RAISE EXCEPTION 'FALLO a: no hay venta de prueba'; END IF;
  IF public.commission_set_sales_type(ARRAY[v_id], 'sim_convenio') <> 1 THEN RAISE EXCEPTION 'FALLO a: clasificar'; END IF;
  PERFORM public.commission_set_sales_paid(ARRAY[v_id], true);
  v_per := public.commission_generate_period('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', '2026-12-01', '2026-12-31');
  SELECT string_agg(x.alert || '=' || x.n, ' ') INTO v_avisos FROM (
    SELECT al.alert, count(*) n FROM public.commission_salespeople sp
    CROSS JOIN LATERAL public.commission_sale_alerts('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', sp.salesperson_id, '2026-12-01', '2026-12-31') al GROUP BY 1 ORDER BY 1) x;
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_type(ARRAY[v_id], NULL);
  EXCEPTION WHEN OTHERS THEN v_ok := SQLERRM LIKE '%ya esta liquidada%'; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO c: dejo reclasificar una venta liquidada'; END IF;
  INSERT INTO public.commission_salesperson_rates (company_id, salesperson_id, percent, valid_from) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '615cc9fa-b035-4b19-a00b-cec55a23fa2d', 80, '2026-12-01');
  PERFORM set_config('request.jwt.claims', '{"sub":"615cc9fa-b035-4b19-a00b-cec55a23fa2d","role":"authenticated"}', true);
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_type(ARRAY[v_id], 'reingreso');
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO d: una vendedora pudo clasificar'; END IF;
  PERFORM set_config('role', 'none', true);
  IF (SELECT count(*) FROM public.commission_items i JOIN public.sales s ON s.id = i.sale_id
      WHERE i.period_id = v_per AND i.sale_id = v_id AND i.sale_type = 'sim_convenio' AND i.commission_amount = round(s.total_amount / 1.1 * 0.30, 0)) <> 1
     OR (SELECT count(*) FROM public.commission_items i WHERE i.period_id = v_per) <> 1 THEN
    RAISE EXCEPTION 'FALLO b: el borrador no liquido el convenio al 30 %%'; END IF;
  IF EXISTS (SELECT 1 FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c
             WHERE s.salesperson_id = '615cc9fa-b035-4b19-a00b-cec55a23fa2d' AND s.id <> v_id AND c.error_code IS NULL AND c.rule_id IS NULL
               AND c.percent <> CASE WHEN s.sale_date >= '2026-12-01' THEN 80 ELSE 50 END) THEN
    RAISE EXCEPTION 'FALLO e: el porcentaje con vigencia no respeta la fecha'; END IF;
  -- Sin tipos ni % con vigencia, el calculo vuelve a ser el de siempre.
  DELETE FROM public.commission_salesperson_rates; DELETE FROM public.commission_sale_types;
  IF v_calc IS DISTINCT FROM (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c) THEN RAISE EXCEPTION 'FALLO f: el calculo no volvio al original'; END IF;
  IF v_negocio IS DISTINCT FROM (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) THEN RAISE EXCEPTION 'FALLO g: el circuito toco ventas, clientes, adherentes o firmas'; END IF;

  RAISE EXCEPTION 'SIMULACRO OK: todo revertido. Calculo %; avisos de diciembre: %', v_calc, COALESCE(v_avisos, 'ninguno');
END
$pase$;
