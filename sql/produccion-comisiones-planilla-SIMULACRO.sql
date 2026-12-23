-- SIMULACRO (NO APLICA NADA): termina en el error "SIMULACRO OK". BR PROD: liquidar comisiones igual que la planilla.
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
-- ============================================================================
-- Comisiones: liquidar igual que la planilla mensual del cliente (2026-12-23).
--
--   1. commission_agreements: empresas de convenio (TRAX, SAA...) con su % y su
--      gasto. La venta va a EMPRESARIALES y la columna Plan muestra la empresa.
--   2. commission_sale_details: datos que se completan AL LIQUIDAR una venta
--      (medio de cobro, convenio, ID, gasto, % o monto propio). `sales` NO se toca.
--   3. commission_manual_entries: lineas de la planilla que no son una venta del
--      sistema (PO, continuidad, inclusiones de contratos viejos, un segundo
--      comisionista...). Se liquidan junto con las ventas.
--   4. Cambio de plan por diferencia de cuota (commission_plan_change_tiers).
--   5. Parametros: total con o sin gasto, gasto por persona, tramo del viatico,
--      medios de cobro, ajustes frecuentes y opciones del Excel.
--
-- Aditiva: con los valores por defecto ningun calculo existente cambia
-- (sql/produccion-comisiones-planilla-SIMULACRO.sql lo comprueba).
-- ============================================================================

-- ---- 1. Parametros ----------------------------------------------------------
ALTER TABLE public.commission_settings
  ADD COLUMN IF NOT EXISTS sale_total_excludes_fee boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS allowance_step numeric(14,2) NOT NULL DEFAULT 1000000,
  ADD COLUMN IF NOT EXISTS payment_methods text[] NOT NULL DEFAULT ARRAY['TRANSF','EFECTIVO','POS','PLANILLA','CHEQUE','TD'],
  ADD COLUMN IF NOT EXISTS adjustment_presets jsonb NOT NULL DEFAULT '[]'::jsonb,
  ADD COLUMN IF NOT EXISTS report_options jsonb NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE public.commission_settings DROP CONSTRAINT IF EXISTS commission_settings_planilla_check;
ALTER TABLE public.commission_settings ADD CONSTRAINT commission_settings_planilla_check
  CHECK (allowance_step > 0 AND jsonb_typeof(adjustment_presets) = 'array' AND jsonb_typeof(report_options) = 'object');
COMMENT ON COLUMN public.commission_settings.sale_total_excludes_fee IS
  'true = sales.total_amount ya viene sin el gasto administrativo: el gasto se muestra en el reporte (Total = venta + gasto) y NO se descuenta otra vez.';
COMMENT ON COLUMN public.commission_settings.allowance_step IS
  'Tramo del viatico: se paga allowance_per_million por cada tramo COMPLETO de la base.';

ALTER TABLE public.commission_admin_fees ADD COLUMN IF NOT EXISTS per_person boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.commission_admin_fees.per_person IS 'true = el monto se multiplica por las vidas (inclusiones).';

ALTER TABLE public.commission_types
  ADD COLUMN IF NOT EXISTS group_type text,
  ADD COLUMN IF NOT EXISTS report_as_extra boolean NOT NULL DEFAULT false;
ALTER TABLE public.commission_types DROP CONSTRAINT IF EXISTS commission_types_group_type_check;
ALTER TABLE public.commission_types ADD CONSTRAINT commission_types_group_type_check
  CHECK (group_type IS NULL OR group_type IN ('INDIVIDUAL', 'GRUPAL'));
COMMENT ON COLUMN public.commission_types.report_as_extra IS
  'El Excel muestra el importe en la columna Adicional en vez de Comision (Plan Materno). No cambia el total a cobrar.';
GRANT UPDATE (group_type, report_as_extra) ON TABLE public.commission_types TO authenticated;

-- Regla "segun diferencia de cuota": sin % ni monto, paga por commission_plan_change_tiers.
ALTER TABLE public.commission_rules DROP CONSTRAINT IF EXISTS commission_rules_calc_mode_check;
ALTER TABLE public.commission_rules ADD CONSTRAINT commission_rules_calc_mode_check
  CHECK (calc_mode IN ('percent', 'fixed', 'difference'));
ALTER TABLE public.commission_rules DROP CONSTRAINT IF EXISTS commission_rules_calc_values_check;
ALTER TABLE public.commission_rules ADD CONSTRAINT commission_rules_calc_values_check CHECK (
  (calc_mode = 'percent' AND percent IS NOT NULL AND fixed_amount IS NULL)
  OR (calc_mode = 'fixed' AND fixed_amount IS NOT NULL AND percent IS NULL)
  OR (calc_mode = 'difference' AND percent IS NULL AND fixed_amount IS NULL));

-- ---- 2. Tablas nuevas -------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.commission_plan_change_tiers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  min_difference numeric(14,2) NOT NULL CHECK (min_difference >= 0),
  amount numeric(14,2) CHECK (amount IS NULL OR amount >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_plan_change_tiers_key UNIQUE (company_id, min_difference)
);
COMMENT ON TABLE public.commission_plan_change_tiers IS
  'Cambio de plan: rige el tramo de mayor min_difference <= (cuota nueva - cuota anterior). amount NULL = paga la diferencia. Si la cuota baja, paga 0.';

CREATE TABLE IF NOT EXISTS public.commission_agreements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  code text NOT NULL CHECK (btrim(code) <> '' AND length(code) <= 20),
  name text NOT NULL CHECK (btrim(name) <> '' AND length(name) <= 80),
  percent numeric(5,2) NOT NULL CHECK (percent BETWEEN 0 AND 100),
  admin_fee numeric(14,2) NOT NULL DEFAULT 0 CHECK (admin_fee >= 0),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_agreements_key UNIQUE (company_id, code)
);
COMMENT ON TABLE public.commission_agreements IS
  'Empresas de convenio. Con convenio, venta nueva, reingreso e inclusion pagan este % sobre el neto; cambio de plan y los tipos propios siguen su regla. No se borran: se desactivan.';
DROP TRIGGER IF EXISTS commission_agreements_touch_updated_at ON public.commission_agreements;
CREATE TRIGGER commission_agreements_touch_updated_at BEFORE UPDATE ON public.commission_agreements
FOR EACH ROW EXECUTE FUNCTION public.commission_touch_updated_at();

CREATE TABLE IF NOT EXISTS public.commission_sale_details (
  sale_id uuid PRIMARY KEY REFERENCES public.sales(id) ON DELETE CASCADE,
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  payment_method text CHECK (length(payment_method) <= 20),
  agreement_id uuid REFERENCES public.commission_agreements(id) ON DELETE RESTRICT,
  client_code text CHECK (length(client_code) <= 30),
  total_amount numeric(14,2) CHECK (total_amount >= 0),
  admin_fee numeric(14,2) CHECK (admin_fee >= 0),
  previous_amount numeric(14,2) CHECK (previous_amount >= 0),
  percent numeric(5,2) CHECK (percent BETWEEN 0 AND 100),
  fixed_amount numeric(14,2) CHECK (fixed_amount >= 0),
  notes text CHECK (length(notes) <= 200),
  set_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  set_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_sale_details_one_override CHECK (percent IS NULL OR fixed_amount IS NULL)
);
CREATE INDEX IF NOT EXISTS commission_sale_details_company_idx ON public.commission_sale_details (company_id);
CREATE INDEX IF NOT EXISTS commission_sale_details_agreement_idx ON public.commission_sale_details (agreement_id) WHERE agreement_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS commission_sale_details_set_by_idx ON public.commission_sale_details (set_by) WHERE set_by IS NOT NULL;
COMMENT ON TABLE public.commission_sale_details IS
  'Lo que quien liquida completa sobre una venta. percent / fixed_amount / admin_fee pisan los parametros solo para esa venta; total_amount reemplaza al total de la venta (una venta que se liquida en dos lineas). No modifica sales.';

CREATE TABLE IF NOT EXISTS public.commission_manual_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  salesperson_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  source_sale_id uuid REFERENCES public.sales(id) ON DELETE SET NULL,
  entry_date date NOT NULL,
  client_name text NOT NULL CHECK (btrim(client_name) <> '' AND length(client_name) <= 120),
  client_code text CHECK (length(client_code) <= 30),
  plan_name text CHECK (length(plan_name) <= 60),
  type_code text NOT NULL,
  report_code text CHECK (length(report_code) <= 20),
  group_type text CHECK (group_type IN ('INDIVIDUAL', 'GRUPAL')),
  agreement_id uuid REFERENCES public.commission_agreements(id) ON DELETE RESTRICT,
  lives integer NOT NULL DEFAULT 1 CHECK (lives BETWEEN 0 AND 9999),
  gross_amount numeric(14,2) NOT NULL DEFAULT 0 CHECK (gross_amount >= 0),
  admin_fee numeric(14,2) CHECK (admin_fee >= 0),
  previous_amount numeric(14,2) CHECK (previous_amount >= 0),
  percent numeric(5,2) CHECK (percent BETWEEN 0 AND 100),
  fixed_amount numeric(14,2) CHECK (fixed_amount >= 0),
  payment_method text CHECK (length(payment_method) <= 20),
  notes text CHECK (length(notes) <= 200),
  is_active boolean NOT NULL DEFAULT true,
  set_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  set_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_manual_entries_one_override CHECK (percent IS NULL OR fixed_amount IS NULL)
);
CREATE INDEX IF NOT EXISTS commission_manual_entries_pending_idx ON public.commission_manual_entries (company_id, salesperson_id, entry_date) WHERE is_active;
CREATE INDEX IF NOT EXISTS commission_manual_entries_salesperson_idx ON public.commission_manual_entries (salesperson_id);
CREATE INDEX IF NOT EXISTS commission_manual_entries_source_idx ON public.commission_manual_entries (source_sale_id) WHERE source_sale_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS commission_manual_entries_agreement_idx ON public.commission_manual_entries (agreement_id) WHERE agreement_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS commission_manual_entries_set_by_idx ON public.commission_manual_entries (set_by) WHERE set_by IS NOT NULL;
COMMENT ON TABLE public.commission_manual_entries IS
  'Lineas de la liquidacion que no son una venta del sistema. gross_amount es el Total de la planilla (CON el gasto). admin_fee NULL = segun parametros. Quitar una linea la desactiva, no la borra.';

ALTER TABLE public.commission_items ALTER COLUMN sale_id DROP NOT NULL;
ALTER TABLE public.commission_items ADD COLUMN IF NOT EXISTS manual_entry_id uuid REFERENCES public.commission_manual_entries(id) ON DELETE RESTRICT;
ALTER TABLE public.commission_items DROP CONSTRAINT IF EXISTS commission_items_one_origin;
ALTER TABLE public.commission_items ADD CONSTRAINT commission_items_one_origin CHECK (num_nonnulls(sale_id, manual_entry_id) = 1);
CREATE INDEX IF NOT EXISTS commission_items_manual_entry_idx ON public.commission_items (manual_entry_id) WHERE manual_entry_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS commission_items_one_settlement_per_entry_idx ON public.commission_items (manual_entry_id) WHERE is_settled AND manual_entry_id IS NOT NULL;

-- ---- 3. Permisos ------------------------------------------------------------
DO $permisos$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['commission_plan_change_tiers','commission_agreements','commission_sale_details','commission_manual_entries'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_read', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id))', t || '_read', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (public.commission_can_write_company(company_id))', t || '_insert', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (public.commission_can_write_company(company_id)) WITH CHECK (public.commission_can_write_company(company_id))', t || '_update', t);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE ON TABLE public.%I TO authenticated', t);
  END LOOP;
END
$permisos$;
DROP POLICY IF EXISTS commission_plan_change_tiers_delete ON public.commission_plan_change_tiers;
CREATE POLICY commission_plan_change_tiers_delete ON public.commission_plan_change_tiers
FOR DELETE TO authenticated USING (public.commission_can_write_company(company_id));
GRANT DELETE ON TABLE public.commission_plan_change_tiers TO authenticated;

-- Lo ya liquidado no se edita; y nada puede cruzar empresas.
CREATE OR REPLACE FUNCTION public.commission_guard_line()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE v_blocked text; v_manual boolean := TG_TABLE_NAME = 'commission_manual_entries'; v_id uuid;
BEGIN
  -- Borrar la venta de referencia o el usuario que cargo la linea (ON DELETE SET NULL)
  -- nunca se bloquea: comisiones no puede frenar la operativa de ventas.
  IF TG_OP = 'UPDATE'
     AND to_jsonb(NEW) - 'source_sale_id' - 'set_by' = to_jsonb(OLD) - 'source_sale_id' - 'set_by'
     AND (to_jsonb(NEW)->>'source_sale_id' IS NULL OR to_jsonb(NEW)->>'source_sale_id' = to_jsonb(OLD)->>'source_sale_id')
     AND (NEW.set_by IS NULL OR NEW.set_by = OLD.set_by) THEN
    RETURN NEW;
  END IF;
  v_id := CASE WHEN v_manual THEN (to_jsonb(NEW)->>'id')::uuid ELSE (to_jsonb(NEW)->>'sale_id')::uuid END;
  IF TG_OP = 'UPDATE' AND (NEW.company_id IS DISTINCT FROM OLD.company_id
     OR (NOT v_manual AND v_id IS DISTINCT FROM (to_jsonb(OLD)->>'sale_id')::uuid)) THEN
    RAISE EXCEPTION 'no se puede cambiar la empresa ni la venta' USING ERRCODE = '23514';
  END IF;
  -- Serializa con commission_generate_period, que toma el mismo candado.
  PERFORM 1 FROM public.commission_settings st WHERE st.company_id = NEW.company_id FOR UPDATE;
  SELECT string_agg(DISTINCT cp.liquidation_number, ', ') INTO v_blocked
  FROM public.commission_items ci JOIN public.commission_periods cp ON cp.id = ci.period_id
  WHERE cp.status <> 'anulada' AND CASE WHEN v_manual THEN ci.manual_entry_id = v_id ELSE ci.sale_id = v_id END;
  IF v_blocked IS NOT NULL THEN
    RAISE EXCEPTION 'ya esta liquidada en %; anule esa liquidacion antes de modificarla', v_blocked USING ERRCODE = '55000';
  END IF;
  IF NEW.agreement_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.commission_agreements a WHERE a.id = NEW.agreement_id AND a.company_id = NEW.company_id) THEN
    RAISE EXCEPTION 'el convenio no es de esta empresa' USING ERRCODE = '23514';
  END IF;
  IF v_manual THEN
    IF NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = NEW.salesperson_id AND p.company_id = NEW.company_id) THEN
      RAISE EXCEPTION 'el vendedor no es de esta empresa' USING ERRCODE = '23514';
    END IF;
    IF NEW.source_sale_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.sales s WHERE s.id = NEW.source_sale_id AND s.company_id = NEW.company_id) THEN
      RAISE EXCEPTION 'la venta no es de esta empresa' USING ERRCODE = '23514';
    END IF;
    IF NEW.type_code NOT IN ('venta_nueva', 'reingreso', 'alta_adherente', 'cambio_plan') AND NOT EXISTS (
      SELECT 1 FROM public.commission_types ct WHERE ct.company_id = NEW.company_id AND ct.code = NEW.type_code) THEN
      RAISE EXCEPTION 'el tipo de comision "%" no existe', NEW.type_code USING ERRCODE = '23514';
    END IF;
  ELSIF NOT EXISTS (SELECT 1 FROM public.sales s WHERE s.id = NEW.sale_id AND s.company_id = NEW.company_id) THEN
    RAISE EXCEPTION 'la venta no es de esta empresa' USING ERRCODE = '23514';
  END IF;
  NEW.set_by := (SELECT auth.uid());
  NEW.set_at := now();
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_guard_line() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS commission_sale_details_guard ON public.commission_sale_details;
CREATE TRIGGER commission_sale_details_guard BEFORE INSERT OR UPDATE ON public.commission_sale_details
FOR EACH ROW EXECUTE FUNCTION public.commission_guard_line();
DROP TRIGGER IF EXISTS commission_manual_entries_guard ON public.commission_manual_entries;
CREATE TRIGGER commission_manual_entries_guard BEFORE INSERT OR UPDATE ON public.commission_manual_entries
FOR EACH ROW EXECUTE FUNCTION public.commission_guard_line();

-- Un item viene de una venta o de una linea cargada a mano.
CREATE OR REPLACE FUNCTION public.commission_validate_accounting_company()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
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
    IF NEW.manual_entry_id IS NOT NULL THEN
      SELECT company_id, salesperson_id INTO v_company_id, v_salesperson_id
        FROM public.commission_manual_entries WHERE id = NEW.manual_entry_id;
    ELSE
      SELECT company_id, salesperson_id INTO v_company_id, v_salesperson_id
        FROM public.sales WHERE id = NEW.sale_id;
    END IF;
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
$function$;

-- ---- 4. Calculo -------------------------------------------------------------
-- Una sola formula para ventas (p_sale_id) y lineas cargadas (p_entry_id).
-- Orden: monto o % propio de la linea > convenio > regla > % del vendedor.
CREATE OR REPLACE FUNCTION public.commission_calculate_line(p_sale_id uuid, p_entry_id uuid DEFAULT NULL)
RETURNS TABLE (
  sale_id uuid, manual_entry_id uuid, sale_date date, client_display_id text, client_name text, plan_name text,
  group_type text, rule_id uuid, calc_mode text, percent numeric, base_type text, base_amount numeric,
  commission_amount numeric, error_code text, sale_type text, source text,
  gross_amount numeric, admin_fee numeric, tax_divisor numeric, lives integer, start_date date,
  payment_method text, agreement_code text, client_code text, report_code text, notes text, difference numeric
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
  v_ent public.commission_manual_entries%ROWTYPE;
  v_det public.commission_sale_details%ROWTYPE;
  v_agr public.commission_agreements%ROWTYPE;
  v_type_row public.commission_types%ROWTYPE;
  v_st public.commission_settings%ROWTYPE;
  v_company uuid; v_salesperson uuid; v_on date; v_total numeric; v_net numeric;
  v_group_type text; v_base numeric; v_decimals integer;
  v_default_percent numeric(5,2); v_default_base text;
  v_fee numeric; v_type text; v_custom boolean;
  v_own_percent numeric; v_own_fixed numeric;
BEGIN
  IF p_entry_id IS NOT NULL THEN
    SELECT * INTO v_ent FROM public.commission_manual_entries e WHERE e.id = p_entry_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'manual entry not found' USING ERRCODE = 'P0002'; END IF;
    v_company := v_ent.company_id; v_salesperson := v_ent.salesperson_id; v_on := v_ent.entry_date;
    v_total := v_ent.gross_amount; v_type := v_ent.type_code;
    v_own_percent := v_ent.percent; v_own_fixed := v_ent.fixed_amount; v_fee := v_ent.admin_fee;
    manual_entry_id := v_ent.id;
    client_display_id := COALESCE(v_ent.client_code, ''); client_name := btrim(v_ent.client_name);
    client_code := v_ent.client_code; plan_name := COALESCE(NULLIF(btrim(v_ent.plan_name), ''), '—');
    lives := v_ent.lives; start_date := v_ent.entry_date; payment_method := v_ent.payment_method;
    report_code := v_ent.report_code; notes := v_ent.notes;
    difference := v_ent.gross_amount - v_ent.previous_amount;
    SELECT * INTO v_agr FROM public.commission_agreements a WHERE a.id = v_ent.agreement_id;
  ELSE
    SELECT * INTO v_sale FROM public.sales s WHERE s.id = p_sale_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'sale not found' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_client FROM public.clients c WHERE c.id = v_sale.client_id;
    SELECT * INTO v_plan FROM public.plans p WHERE p.id = v_sale.plan_id;
    SELECT * INTO v_det FROM public.commission_sale_details d WHERE d.sale_id = v_sale.id;
    SELECT * INTO v_agr FROM public.commission_agreements a WHERE a.id = v_det.agreement_id;
    SELECT cst.type_code INTO v_type FROM public.commission_sale_types cst WHERE cst.sale_id = v_sale.id;
    v_type := COALESCE(v_type, v_sale.sale_type, 'venta_nueva');
    v_company := v_sale.company_id; v_salesperson := v_sale.salesperson_id; v_on := v_sale.sale_date;
    v_total := COALESCE(v_det.total_amount, v_sale.total_amount, 0);
    v_own_percent := v_det.percent; v_own_fixed := v_det.fixed_amount; v_fee := v_det.admin_fee;
    sale_id := v_sale.id;
    client_display_id := COALESCE(NULLIF(v_client.dni, ''), v_sale.client_id::text);
    client_name := btrim(concat_ws(' ', v_client.first_name, v_client.last_name));
    plan_name := COALESCE(v_plan.name, 'SIN PLAN');
    client_code := v_det.client_code; start_date := v_sale.contract_start_date;
    payment_method := v_det.payment_method; notes := v_det.notes;
    -- Mismas vidas que commission_export_rows.
    SELECT CASE
        WHEN v_client.client_type = 'empresa' OR COALESCE(bn.has_primary, false) THEN COALESCE(bn.n_active, 0)
        WHEN COALESCE(bn.n_active, 0) > 0 THEN bn.n_active + 1
        ELSE COALESCE(v_sale.adherents_count, 0) + 1 END::integer
      INTO lives
    FROM (SELECT count(*) FILTER (WHERE COALESCE(b.status, 'active') = 'active')::integer AS n_active,
                 bool_or(COALESCE(b.is_primary, false) AND COALESCE(b.status, 'active') = 'active') AS has_primary
          FROM public.beneficiaries b WHERE b.sale_id = v_sale.id) bn;
    IF v_type = 'cambio_plan' THEN
      SELECT pc.new_total_amount - pc.previous_total_amount INTO difference
      FROM public.plan_changes pc WHERE pc.operation_sale_id = v_sale.id ORDER BY pc.created_at DESC LIMIT 1;
      -- La cuota anterior cargada al liquidar manda sobre la del tramite.
      IF v_det.previous_amount IS NOT NULL THEN difference := v_total - v_det.previous_amount; END IF;
    END IF;
  END IF;
  agreement_code := v_agr.code;
  sale_date := v_on;
  sale_type := v_type;

  SELECT GREATEST(COALESCE(MAX(ccs.decimal_places), 0), 0) INTO v_decimals
  FROM public.company_currency_settings ccs WHERE ccs.company_id = v_company;
  SELECT * INTO v_type_row FROM public.commission_types ct WHERE ct.company_id = v_company AND ct.code = v_type;
  v_custom := v_type_row.id IS NOT NULL;

  SELECT * INTO v_st FROM public.commission_settings st WHERE st.company_id = v_company AND st.is_enabled;
  IF NOT FOUND THEN error_code := 'module_disabled'; RETURN NEXT; RETURN; END IF;

  SELECT cs.default_percent, cs.default_base INTO v_default_percent, v_default_base
  FROM public.commission_salespeople cs
  WHERE cs.company_id = v_company AND cs.salesperson_id = v_salesperson AND cs.is_active;
  IF NOT FOUND THEN error_code := 'salesperson_not_configured'; RETURN NEXT; RETURN; END IF;

  IF p_entry_id IS NOT NULL THEN
    v_group_type := COALESCE(v_ent.group_type, CASE WHEN v_agr.id IS NOT NULL THEN 'GRUPAL' END, v_type_row.group_type, 'INDIVIDUAL');
  ELSE
    SELECT ps.group_type INTO v_group_type
    FROM public.commission_plan_settings ps
    WHERE ps.company_id = v_company AND ps.plan_id = v_sale.plan_id AND ps.is_active;
    -- Empresa (cliente empresa o convenio) va a EMPRESARIALES aunque el plan sea individual.
    v_group_type := COALESCE(CASE WHEN v_agr.id IS NOT NULL THEN 'GRUPAL' END, v_type_row.group_type,
                             CASE WHEN v_client.client_type = 'empresa' THEN 'GRUPAL' END, v_group_type);
  END IF;
  group_type := v_group_type;
  IF p_entry_id IS NULL AND (v_client.id IS NULL OR v_sale.client_id IS NULL) THEN error_code := 'client_not_configured'; RETURN NEXT; RETURN; END IF;
  IF v_group_type IS NULL THEN error_code := 'plan_not_configured'; RETURN NEXT; RETURN; END IF;

  -- Gasto: el de la linea > el del convenio > el parametro del tipo.
  IF v_fee IS NULL AND v_agr.id IS NOT NULL THEN v_fee := v_agr.admin_fee; END IF;
  IF v_fee IS NULL THEN
    SELECT f.amount * CASE WHEN f.per_person THEN GREATEST(COALESCE(lives, 1), 1) ELSE 1 END INTO v_fee
    FROM public.commission_admin_fees f
    WHERE f.company_id = v_company AND f.sale_type = v_type AND f.is_active
      AND v_on IS NOT NULL AND f.valid_from <= v_on AND (f.valid_to IS NULL OR f.valid_to >= v_on)
    ORDER BY f.valid_from DESC, f.id LIMIT 1;
  END IF;
  admin_fee := v_fee; tax_divisor := v_st.tax_divisor;
  -- El Total de una linea cargada siempre incluye el gasto; el de una venta, segun el parametro.
  IF p_entry_id IS NULL AND v_st.sale_total_excludes_fee THEN
    gross_amount := v_total + COALESCE(v_fee, 0); v_net := v_total;
  ELSE
    gross_amount := v_total; v_net := v_total - v_fee;
  END IF;

  -- 1) Monto o % propio de la linea; 2) convenio.
  IF v_own_fixed IS NOT NULL THEN
    source := 'manual'; calc_mode := 'fixed'; base_type := 'sale_total_amount';
    base_amount := round(gross_amount, v_decimals); commission_amount := round(v_own_fixed, v_decimals);
    RETURN NEXT; RETURN;
  END IF;
  IF v_own_percent IS NOT NULL
     OR (v_agr.id IS NOT NULL AND v_type IN ('venta_nueva', 'reingreso', 'alta_adherente')) THEN
    source := CASE WHEN v_own_percent IS NOT NULL THEN 'manual' ELSE 'agreement' END;
    calc_mode := 'percent'; percent := COALESCE(v_own_percent, v_agr.percent); base_type := 'net_of_fee_and_tax';
    IF v_net IS NULL OR COALESCE(v_st.tax_divisor, 0) <= 0 THEN error_code := 'admin_fee_not_configured'; RETURN NEXT; RETURN; END IF;
    base_amount := round(v_net / v_st.tax_divisor, v_decimals);
    IF v_net <= 0 THEN error_code := 'invalid_base_amount'; RETURN NEXT; RETURN; END IF;
    commission_amount := round(v_net / v_st.tax_divisor * percent / 100, v_decimals);
    RETURN NEXT; RETURN;
  END IF;

  -- 3) Regla
  SELECT r.* INTO v_rule
  FROM public.commission_rules r
  WHERE r.company_id = v_company
    AND r.is_active
    AND v_on IS NOT NULL
    AND r.valid_from <= v_on
    AND (r.valid_to IS NULL OR r.valid_to >= v_on)
    AND (r.salesperson_id IS NULL OR r.salesperson_id = v_salesperson)
    AND (r.plan_id IS NULL OR r.plan_id = v_sale.plan_id)
    AND (r.sale_type IS NULL OR r.sale_type = v_type)
    AND (NOT v_custom OR r.sale_type = v_type)
    AND (r.group_type IS NULL OR r.group_type = v_group_type)
  ORDER BY r.priority DESC,
    (r.salesperson_id IS NOT NULL) DESC,
    (r.plan_id IS NOT NULL) DESC,
    (r.sale_type IS NOT NULL) DESC,
    (r.group_type IS NOT NULL) DESC,
    r.specificity DESC, r.valid_from DESC, r.id
  LIMIT 1;

  -- 4) % del vendedor
  IF v_rule.id IS NULL THEN
    IF v_custom THEN error_code := 'type_without_rule'; RETURN NEXT; RETURN; END IF;
    source := 'salesperson_default';
    SELECT sr.percent, sr.base INTO v_default_percent, v_default_base
    FROM public.commission_salesperson_rates sr
    WHERE sr.company_id = v_company AND sr.salesperson_id = v_salesperson AND sr.valid_from <= v_on
    ORDER BY sr.valid_from DESC LIMIT 1;
    IF NOT FOUND THEN
      SELECT cs.default_percent, cs.default_base INTO v_default_percent, v_default_base
      FROM public.commission_salespeople cs
      WHERE cs.company_id = v_company AND cs.salesperson_id = v_salesperson AND cs.is_active;
    END IF;
    IF v_default_percent IS NULL THEN error_code := 'no_rule'; RETURN NEXT; RETURN; END IF;
    v_default_base := COALESCE(v_default_base, 'sale_total_amount');
    calc_mode := 'percent'; percent := v_default_percent; base_type := v_default_base;
    IF v_default_base = 'net_of_fee_and_tax' AND (v_fee IS NULL OR COALESCE(v_st.tax_divisor, 0) <= 0) THEN
      error_code := 'admin_fee_not_configured'; RETURN NEXT; RETURN;
    END IF;
    v_base := CASE v_default_base
      WHEN 'plan_price' THEN COALESCE(v_plan.price, 0)
      WHEN 'net_of_fee_and_tax' THEN v_net / v_st.tax_divisor
      ELSE v_total
    END;
    base_amount := round(v_base, v_decimals);
    IF v_base <= 0 THEN error_code := 'invalid_base_amount'; RETURN NEXT; RETURN; END IF;
    commission_amount := round(v_base * v_default_percent / 100, v_decimals);
    RETURN NEXT; RETURN;
  END IF;

  source := 'rule'; rule_id := v_rule.id; calc_mode := v_rule.calc_mode; percent := v_rule.percent; base_type := v_rule.base;
  IF v_rule.calc_mode = 'difference' THEN
    base_amount := round(v_total, v_decimals);
    IF difference IS NULL THEN error_code := 'missing_difference'; RETURN NEXT; RETURN; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.commission_plan_change_tiers t WHERE t.company_id = v_company) THEN
      error_code := 'no_change_tiers'; RETURN NEXT; RETURN;
    END IF;
    SELECT round(COALESCE(t.amount, difference), v_decimals) INTO commission_amount
    FROM public.commission_plan_change_tiers t
    WHERE t.company_id = v_company AND t.min_difference <= difference
    ORDER BY t.min_difference DESC LIMIT 1;
    commission_amount := COALESCE(commission_amount, 0);
    RETURN NEXT; RETURN;
  END IF;

  IF v_rule.base = 'net_of_fee_and_tax' THEN
    IF v_fee IS NULL OR COALESCE(v_st.tax_divisor, 0) <= 0 THEN error_code := 'admin_fee_not_configured'; RETURN NEXT; RETURN; END IF;
    IF v_net <= 0 THEN
      base_amount := round(v_net / v_st.tax_divisor, v_decimals);
      error_code := 'invalid_base_amount'; RETURN NEXT; RETURN;
    END IF;
  END IF;
  CASE v_rule.base
    WHEN 'plan_price' THEN v_base := COALESCE(v_plan.price, 0);
    WHEN 'sale_total_amount' THEN v_base := v_total;
    WHEN 'net_of_fee_and_tax' THEN v_base := v_net / v_st.tax_divisor;
    WHEN 'per_adherent' THEN v_base := NULL;
  END CASE;
  IF v_rule.base = 'per_adherent' THEN error_code := 'per_adherent_not_defined'; RETURN NEXT; RETURN; END IF;
  base_amount := round(v_base, v_decimals);
  IF v_rule.calc_mode = 'percent' AND v_base <= 0 THEN error_code := 'invalid_base_amount'; RETURN NEXT; RETURN; END IF;
  commission_amount := CASE v_rule.calc_mode
    WHEN 'percent' THEN round(v_base * v_rule.percent / 100, v_decimals)
    ELSE round(v_rule.fixed_amount, v_decimals)
  END;
  RETURN NEXT;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_calculate_line(uuid, uuid) FROM PUBLIC, anon, authenticated;

-- Misma firma de siempre (la usan commission_payment_candidates y commission_resolve_rule).
CREATE OR REPLACE FUNCTION public.commission_calculate_sale(p_sale_id uuid)
RETURNS TABLE (
  sale_id uuid, sale_date date, client_display_id text, client_sequence integer,
  client_name text, plan_name text, group_type text, rule_id uuid,
  calc_mode text, percent numeric, base_type text, base_amount numeric,
  commission_amount numeric, error_code text, sale_type text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
  SELECT l.sale_id, l.sale_date, l.client_display_id, NULL::integer, l.client_name, l.plan_name, l.group_type, l.rule_id,
         l.calc_mode, l.percent, l.base_type, l.base_amount, l.commission_amount, l.error_code, l.sale_type
  FROM public.commission_calculate_line(p_sale_id) l
$function$;
REVOKE ALL ON FUNCTION public.commission_calculate_sale(uuid) FROM PUBLIC, anon, authenticated;

-- ---- 5. Que entra en un periodo ----------------------------------------------
-- Lineas cargadas que siguen sin liquidar (con su calculo).
CREATE OR REPLACE FUNCTION public.commission_pending_entries(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date
)
RETURNS TABLE (
  entry_id uuid, percent numeric, calc_mode text, commission_amount numeric, error_code text,
  admin_fee numeric, group_type text, source text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  PERFORM public.commission_authorize_company(p_company_id, false);
  RETURN QUERY
  SELECT e.id, l.percent, l.calc_mode, l.commission_amount, l.error_code, l.admin_fee, l.group_type, l.source
  FROM public.commission_manual_entries e
  JOIN public.commission_settings st ON st.company_id = e.company_id
  CROSS JOIN LATERAL public.commission_calculate_line(NULL, e.id) l
  WHERE e.company_id = p_company_id AND e.salesperson_id = p_salesperson_id AND e.is_active
    AND e.entry_date <= p_to AND (st.accrual_event = 'inicio_contrato_pagado' OR e.entry_date >= p_from)
    AND NOT EXISTS (
      SELECT 1 FROM public.commission_items ci JOIN public.commission_periods cp ON cp.id = ci.period_id
      WHERE ci.manual_entry_id = e.id AND cp.status <> 'anulada')
  ORDER BY e.entry_date, e.created_at, e.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_pending_entries(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_pending_entries(uuid, uuid, date, date) TO authenticated;

-- Igual que antes + las lineas cargadas (sale_id NULL).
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
  SELECT x.* FROM (
    SELECT c.sale_id, c.sale_date, c.client_display_id, c.client_sequence, c.client_name,
           c.plan_name, c.group_type, c.rule_id, c.calc_mode, c.percent, c.base_type,
           c.base_amount, c.commission_amount, c.error_code, c.sale_type
    FROM public.sales s
    CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c
    WHERE s.company_id = p_company_id AND s.salesperson_id = p_salesperson_id
      AND (
        (s.sale_date BETWEEN p_from AND p_to
          AND ((v_accrual_event = 'venta_completada' AND s.status::text = 'completado')
            OR (v_accrual_event = 'firma_completa' AND s.signature_completed_at IS NOT NULL)))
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
    UNION ALL
    SELECT NULL::uuid, l.sale_date, l.client_display_id, NULL::integer, l.client_name,
           l.plan_name, l.group_type, l.rule_id, l.calc_mode, l.percent, l.base_type,
           l.base_amount, l.commission_amount, l.error_code, l.sale_type
    FROM public.commission_pending_entries(p_company_id, p_salesperson_id, p_from, p_to) pe
    CROSS JOIN LATERAL public.commission_calculate_line(NULL, pe.entry_id) l
  ) x
  ORDER BY x.sale_date, x.sale_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_preview(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_preview(uuid, uuid, date, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.commission_generate_period(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date,
  p_concept text DEFAULT 'COMISION VENTA PRE-PAGA'::text, p_notes text DEFAULT NULL::text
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

  WITH lineas AS MATERIALIZED (
    SELECT l.*, NULL::timestamptz AS loaded_at
    FROM public.commission_preview(p_company_id, p_salesperson_id, p_from, p_to) pv
    CROSS JOIN LATERAL public.commission_calculate_line(pv.sale_id) l
    WHERE pv.sale_id IS NOT NULL
    UNION ALL
    SELECT l.*, e.created_at
    FROM public.commission_pending_entries(p_company_id, p_salesperson_id, p_from, p_to) pe
    JOIN public.commission_manual_entries e ON e.id = pe.entry_id
    CROSS JOIN LATERAL public.commission_calculate_line(NULL, pe.entry_id) l
  ), inserted AS (
    INSERT INTO public.commission_items (
      period_id, company_id, salesperson_id, sale_id, manual_entry_id, item_number, group_type, sale_date,
      client_display_id, client_sequence, client_name, plan_name, percent, base_amount,
      commission_amount, concept, rule_id, rule_snapshot, sale_type
    )
    SELECT v_period_id, p_company_id, p_salesperson_id, pv.sale_id, pv.manual_entry_id,
      row_number() OVER (ORDER BY pv.loaded_at NULLS FIRST, pv.sale_date, pv.sale_id, pv.manual_entry_id)::integer, pv.group_type, pv.sale_date,
      pv.client_display_id, NULL, pv.client_name, pv.plan_name, pv.percent,
      pv.base_amount, pv.commission_amount, 'COMISION', pv.rule_id,
      CASE WHEN r.id IS NULL THEN
        jsonb_build_object('source', pv.source, 'calc_mode', pv.calc_mode,
          'percent', pv.percent, 'base', pv.base_type, 'sale_type', pv.sale_type)
      ELSE
        jsonb_build_object('source', 'rule', 'rule_id', r.id, 'calc_mode', r.calc_mode,
          'percent', r.percent, 'fixed_amount', r.fixed_amount, 'base', r.base,
          'priority', r.priority, 'specificity', r.specificity,
          'valid_from', r.valid_from, 'valid_to', r.valid_to, 'sale_type', pv.sale_type)
      END
      || jsonb_build_object('admin_fee', pv.admin_fee, 'tax_divisor', pv.tax_divisor, 'gross_amount', pv.gross_amount)
      -- Lo que muestra el Excel queda congelado con la liquidacion.
      || jsonb_build_object('report', jsonb_strip_nulls(jsonb_build_object(
          'lives', pv.lives, 'start_date', pv.start_date, 'payment_method', pv.payment_method,
          'agreement_code', pv.agreement_code, 'client_code', pv.client_code, 'type_code', pv.report_code,
          'notes', pv.notes, 'difference', pv.difference))),
      pv.sale_type
    FROM lineas pv
    LEFT JOIN public.commission_rules r ON r.id = pv.rule_id
    WHERE pv.error_code IS NULL
    RETURNING id
  )
  SELECT (SELECT count(*) FROM lineas),
    (SELECT count(*) FROM lineas WHERE error_code IS NOT NULL),
    (SELECT count(*) FROM inserted)
  INTO v_count, v_errors, v_inserted;
  IF v_count = 0 THEN RAISE EXCEPTION 'no eligible sales for this period' USING ERRCODE = 'P0002'; END IF;
  IF v_errors > 0 THEN RAISE EXCEPTION 'preview contains % unresolved sale(s); period was not generated', v_errors USING ERRCODE = '23514'; END IF;
  IF v_inserted <> v_count THEN RAISE EXCEPTION 'period item materialization was incomplete' USING ERRCODE = '55000'; END IF;

  UPDATE public.commission_settings SET next_liquidation_number = next_liquidation_number + 1 WHERE company_id = p_company_id;
  RETURN v_period_id;
END;
$function$;

-- ---- 6. Viatico con tramo configurable -----------------------------------------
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
  v_step numeric;
BEGIN
  SELECT * INTO v_period FROM public.commission_periods p WHERE p.id = p_period_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'commission period not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.commission_authorize_company(v_period.company_id, false);

  SELECT GREATEST(COALESCE(MAX(ccs.decimal_places), 0), 0) INTO v_decimals
  FROM public.company_currency_settings ccs WHERE ccs.company_id = v_period.company_id;
  SELECT st.allowance_step INTO v_step FROM public.commission_settings st WHERE st.company_id = v_period.company_id;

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
  allowance_amount := round(floor(base_amount / COALESCE(v_step, 1000000)) * allowance_per_million, v_decimals);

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

-- ---- 7. Filas del Excel ----------------------------------------------------------
DROP FUNCTION IF EXISTS public.commission_export_rows(uuid[]);
CREATE FUNCTION public.commission_export_rows(p_period_ids uuid[])
RETURNS TABLE (
  period_id uuid, item_id uuid, sale_id uuid, item_number integer, group_type text,
  sale_date date, client_name text, client_display_id text, plan_name text,
  report_code text, sale_type text, contract_number text, lives integer,
  base_type text, calc_mode text, percent numeric, base_amount numeric,
  commission_amount numeric, gross_amount numeric, admin_fee numeric,
  tax_divisor numeric, sale_total_amount numeric,
  start_date date, payment_method text, agreement_code text, client_code text, type_code text,
  notes text, difference numeric, is_manual boolean, counts_for_extras boolean, report_as_extra boolean
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_company_id uuid;
BEGIN
  IF p_period_ids IS NULL OR cardinality(p_period_ids) = 0 THEN
    RETURN;
  END IF;

  -- Autoriza una vez por empresa involucrada (un usuario de otra empresa: 42501).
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
         t.tipo,
         s.contract_number::text,
         COALESCE((rep.j->>'lives')::integer, CASE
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
         s.total_amount::numeric,
         COALESCE((rep.j->>'start_date')::date, s.contract_start_date),
         (rep.j->>'payment_method')::text,
         (rep.j->>'agreement_code')::text,
         (rep.j->>'client_code')::text,
         COALESCE(rep.j->>'type_code', ct.report_code)::text,
         (rep.j->>'notes')::text,
         (rep.j->>'difference')::numeric,
         ci.manual_entry_id IS NOT NULL,
         (COALESCE(t.tipo, 'venta_nueva') IN ('venta_nueva', 'reingreso', 'alta_adherente') OR COALESCE(ct.counts_for_extras, false)),
         COALESCE(ct.report_as_extra, false)
  FROM public.commission_items ci
  CROSS JOIN LATERAL (SELECT COALESCE(ci.sale_type, ci.rule_snapshot->>'sale_type')::text AS tipo) t
  CROSS JOIN LATERAL (SELECT ci.rule_snapshot->'report' AS j) rep
  LEFT JOIN public.commission_types ct ON ct.company_id = ci.company_id AND ct.code = t.tipo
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
$function$;
REVOKE ALL ON FUNCTION public.commission_export_rows(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_export_rows(uuid[]) TO authenticated;
$paso$, chr(13), ''), chr(10));
  IF md5(v_sql) <> '6a1242014312693e8cc01975924c45bb' THEN RAISE EXCEPTION 'ABORTADO: el texto de la migracion llego alterado (md5 %)', md5(v_sql); END IF;

  -- 1. Foto
  v_negocio := (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) || ' ' ||
    (SELECT 'plan_changes:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.plan_changes);
  v_comis := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' ' ||
    (SELECT 'commission_salespeople:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salespeople) || ' ' ||
    (SELECT 'commission_rules:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_rules) || ' ' ||
    (SELECT 'commission_admin_fees:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_admin_fees) || ' ' ||
    (SELECT 'commission_plan_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_plan_settings) || ' ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' ' ||
    (SELECT 'commission_period_adjustments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_period_adjustments) || ' ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) || ' ' ||
    (SELECT 'commission_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_types) || ' ' ||
    (SELECT 'commission_sale_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_types) || ' ' ||
    (SELECT 'commission_salesperson_rates:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salesperson_rates) || ' ' ||
    (SELECT 'commission_bonus_tiers:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_bonus_tiers);
  v_calc := (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c);

  -- 2. Migracion y registro
  EXECUTE v_sql;
  INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
  VALUES ('20261223000001', 'commission_planilla', ARRAY['-- aplicada por sql/produccion-comisiones-planilla.sql']) ON CONFLICT (version) DO NOTHING;

  -- 3. Ninguna fila existente cambio
  IF v_negocio IS DISTINCT FROM (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) || ' ' ||
    (SELECT 'plan_changes:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.plan_changes) THEN RAISE EXCEPTION 'ABORTADO: cambio una venta, cliente, adherente o firma'; END IF;
  IF v_comis IS DISTINCT FROM (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' ' ||
    (SELECT 'commission_salespeople:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salespeople) || ' ' ||
    (SELECT 'commission_rules:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_rules) || ' ' ||
    (SELECT 'commission_admin_fees:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_admin_fees) || ' ' ||
    (SELECT 'commission_plan_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_plan_settings) || ' ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' ' ||
    (SELECT 'commission_period_adjustments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_period_adjustments) || ' ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) || ' ' ||
    (SELECT 'commission_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_types) || ' ' ||
    (SELECT 'commission_sale_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_types) || ' ' ||
    (SELECT 'commission_salesperson_rates:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salesperson_rates) || ' ' ||
    (SELECT 'commission_bonus_tiers:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_bonus_tiers) THEN RAISE EXCEPTION 'ABORTADO: cambio una fila de comisiones'; END IF;

  -- 4. Ninguna comision cambio
  IF v_calc IS DISTINCT FROM (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c) THEN RAISE EXCEPTION 'ABORTADO: cambio el calculo de alguna venta'; END IF;

  -- 5. Prueba funcional (SOLO simulacro: se revierte todo). Jorge: 20 % del neto.
  PERFORM set_config('request.jwt.claims', '{"sub":"a76c7352-0b1b-4db6-9b4a-f1659f4aeee5","role":"authenticated"}', true);
  PERFORM set_config('role', 'authenticated', true);
  INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount, admin_fee) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'alta_adherente', 205000, 15000) RETURNING id INTO v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 34545 THEN RAISE EXCEPTION 'FALLO a: comision % y se esperaba 34545', v_monto; END IF;
  UPDATE public.commission_manual_entries SET percent = 50 WHERE id = v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 86364 THEN RAISE EXCEPTION 'FALLO b: comision % y se esperaba 86364', v_monto; END IF;
  UPDATE public.commission_manual_entries SET percent = NULL, fixed_amount = 50000 WHERE id = v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 50000 THEN RAISE EXCEPTION 'FALLO c: comision % y se esperaba 50000', v_monto; END IF;
  INSERT INTO public.commission_agreements (company_id, code, name, percent, admin_fee) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 'SIMULACRO', 'Simulacro', 30, 0) RETURNING id INTO v_conv;
  UPDATE public.commission_manual_entries SET fixed_amount = NULL, admin_fee = NULL, gross_amount = 165000, agreement_id = v_conv WHERE id = v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 45000 THEN RAISE EXCEPTION 'FALLO d: comision % y se esperaba 45000', v_monto; END IF;
  -- Cambio de plan por diferencia: tramos 0 -> 50.000, 100.000 -> 100.000, 200.000 -> la diferencia; si baja, 0.
  INSERT INTO public.commission_plan_change_tiers (company_id, min_difference, amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 0, 50000), ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 100000, 100000), ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 200000, NULL);
  INSERT INTO public.commission_rules (company_id, salesperson_id, sale_type, calc_mode, base, valid_from, priority, is_active) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', 'cambio_plan', 'difference', 'sale_total_amount', '2026-11-29', 1000, true);
  INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount, previous_amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'cambio_plan', 565000, 365000) RETURNING id INTO v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FALLO e1: comision % y se esperaba 200000', v_monto; END IF;
  INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount, previous_amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'cambio_plan', 565000, 294000) RETURNING id INTO v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 271000 THEN RAISE EXCEPTION 'FALLO e2: comision % y se esperaba 271000', v_monto; END IF;
  INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount, previous_amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'cambio_plan', 500000, 350000) RETURNING id INTO v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 100000 THEN RAISE EXCEPTION 'FALLO e3: comision % y se esperaba 100000', v_monto; END IF;
  INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount, previous_amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'cambio_plan', 500000, 499000) RETURNING id INTO v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 50000 THEN RAISE EXCEPTION 'FALLO e4: comision % y se esperaba 50000', v_monto; END IF;
  INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount, previous_amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'cambio_plan', 500000, 600000) RETURNING id INTO v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FALLO e5: comision % y se esperaba 0', v_monto; END IF;
  -- Genera, queda congelado y no se puede editar lo liquidado.
  v_per := public.commission_generate_period('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31');
  IF (SELECT count(*) FROM public.commission_items WHERE period_id = v_per AND manual_entry_id IS NOT NULL) <> 6 THEN RAISE EXCEPTION 'FALLO f: faltan lineas en la liquidacion'; END IF;
  IF (SELECT count(*) FROM public.commission_export_rows(ARRAY[v_per]) x WHERE x.is_manual) <> 6 THEN RAISE EXCEPTION 'FALLO g: el Excel no trae las lineas'; END IF;
  v_ok := false;
  BEGIN UPDATE public.commission_manual_entries SET gross_amount = 1 WHERE id = v_id;
  EXCEPTION WHEN OTHERS THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO h: se edito una linea ya liquidada'; END IF;
  PERFORM public.commission_annul_period(v_per, 'Simulacro');
  UPDATE public.commission_manual_entries SET gross_amount = 700000 WHERE id = v_id;
  SELECT l.commission_amount INTO v_monto FROM public.commission_pending_entries('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', '2026-12-31') l WHERE l.entry_id = v_id;
  IF v_monto IS DISTINCT FROM 100000 THEN RAISE EXCEPTION 'FALLO i: comision % y se esperaba 100000', v_monto; END IF;
  -- Una vendedora no puede cargar ni ver lineas de otra persona.
  PERFORM set_config('request.jwt.claims', '{"sub":"e7e53469-76cd-4d07-8e4c-65fc62bbd862","role":"authenticated"}', true);
  v_ok := false;
  BEGIN INSERT INTO public.commission_manual_entries (company_id, salesperson_id, entry_date, client_name, type_code, gross_amount) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '2026-12-01', 'SIMULACRO', 'venta_nueva', 1) RETURNING id INTO v_id;
  EXCEPTION WHEN OTHERS THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO j: una vendedora pudo cargar una linea'; END IF;
  IF EXISTS (SELECT 1 FROM public.commission_manual_entries) THEN RAISE EXCEPTION 'FALLO k: una vendedora ve lineas cargadas'; END IF;
  PERFORM set_config('role', 'none', true);
  IF v_calc IS DISTINCT FROM (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c) THEN RAISE EXCEPTION 'FALLO l: cambio el calculo de una venta'; END IF;
  IF v_negocio IS DISTINCT FROM (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) || ' ' ||
    (SELECT 'plan_changes:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.plan_changes) THEN RAISE EXCEPTION 'FALLO m: el circuito toco ventas, clientes, adherentes o firmas'; END IF;

  RAISE EXCEPTION 'SIMULACRO OK: todo revertido. 17 comprobaciones en verde';
END
$pase$;
