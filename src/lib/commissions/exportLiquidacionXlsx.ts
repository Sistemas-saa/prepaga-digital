import type { Alignment, Borders, Cell, Fill, Font, Workbook, Worksheet } from 'exceljs';
import type {
  CommissionAdjustment,
  CommissionAdminFee,
  CommissionAgreement,
  CommissionBonusTier,
  CommissionExportRow,
  CommissionPeriod,
  CommissionPlanChangeTier,
  CommissionReportOptions,
} from '@/types/commissions';
import { saleTypeLabel, saleTypeReportCode } from '@/lib/saleTypes';

/**
 * Exporta una o varias liquidaciones con el diseño de la planilla original
 * "Comisiones <mes>.xlsx": una hoja por liquidación (bandas negra y gris
 * arriba, tabla, subtotal, franja negra y el pie con TOTAL A COBRAR debajo) y
 * un Resumen con las columnas de siempre.
 *
 * EL DISEÑO ES EL MISMO que genera scripts/comisiones/build_plantilla_liquidacion.py.
 * Si se cambia acá hay que cambiarlo allá y viceversa. Lo único que difiere es
 * cómo el Resumen llega a cada hoja: acá apunta DIRECTO a la celda (el generador
 * sabe dónde cayó cada total) y la plantilla, como el usuario le agrega filas y
 * vendedores, usa nombres de ámbito hoja + INDIRECT.
 *
 * El Resumen de la planilla original tenía las referencias corridas (#REF!, la
 * comisión de un vendedor leída de la franja negra). Por eso acá ninguna celda
 * del Resumen se arma a mano, y la fila "Prueba" suma los TOTAL A COBRAR de las
 * hojas para contrastarlos con la columna Total.
 *
 * Todo lo que en la planilla original era fórmula acá también lo es: Cuota,
 * Cuota - IVA, Comision, subtotales, viático, bonificación, pie y Resumen. El IVA, el %
 * de cada vendedor, el gasto administrativo, los convenios, los tramos de cambio de plan,
 * del viático y de la bonificación se leen de la hoja Parametros.
 *
 * Lo liquidado es un dato contable inmutable: una celda lleva fórmula SÓLO si da
 * exactamente lo liquidado. Si no (cambió un parámetro después, o es un monto
 * acordado), va el valor liquidado. Cada hoja cierra con "Liquidado en sistema" y
 * se pinta si alguien edita el Excel y el total deja de coincidir.
 */

const FMT_GS = '#,##0';
const FMT_DATE = 'dd/mm/yyyy';
const FMT_BASE = '"base "#,##0'; // base de la bonificación: sigue siendo un número para la fórmula del pie

const ARGB = {
  black: 'FF000000',
  gray: 'FFC0C0C0',
  green: 'FF92D050',
  orange: 'FFFFC000',
  red: 'FFFF0000',
  totalGreen: 'FF99CC00',
  white: 'FFFFFFFF',
  alert: 'FFFFB3B3',
};

const SHEET_TITLE = 'PLANILLA DE LIQUIDACION DE COMISIONES - VENTAS';
const RESUMEN_SUFFIX = ' -   R  E  S  U  M  E  N';
const PARAMS_SHEET = 'Parametros';
const MESES = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto',
  'septiembre', 'octubre', 'noviembre', 'diciembre'];

type Col = 'rec' | 'fec' | 'nombre' | 'plan' | 'm' | 'cto' | 'vidas' | 'total' | 'gadm' | 'cuota'
  | 'cuotaIva' | 'pct' | 'comision' | 'adicional' | 'obs' | 'dif' | 'suma';

const COLUMNS: Array<{ key: Col; header: string; width: number; numFmt?: string; align?: Alignment['horizontal'] }> = [
  { key: 'rec', header: 'Rec Nº', width: 9 },
  { key: 'fec', header: 'Fec', width: 10, numFmt: FMT_DATE, align: 'center' },
  { key: 'nombre', header: 'Nombre', width: 34 },
  { key: 'plan', header: 'Plan', width: 8, align: 'center' },
  { key: 'm', header: 'M', width: 7, align: 'center' },
  { key: 'cto', header: 'ID', width: 11, align: 'center' },
  { key: 'vidas', header: 'Vidas', width: 6, numFmt: '0', align: 'center' },
  { key: 'total', header: 'Total', width: 11, numFmt: FMT_GS },
  { key: 'gadm', header: 'G Adm', width: 8, numFmt: FMT_GS },
  { key: 'cuota', header: 'Cuota', width: 11, numFmt: FMT_GS },
  { key: 'cuotaIva', header: 'Cuota - IVA', width: 17, numFmt: FMT_GS },
  { key: 'pct', header: '%', width: 8 },
  { key: 'comision', header: 'Comision', width: 11, numFmt: FMT_GS },
  // Los montos adicionales (Plan Materno) van bajo OBSERVACION, como en la planilla.
  { key: 'adicional', header: 'OBSERVACION', width: 14, numFmt: FMT_GS },
  { key: 'obs', header: 'Notas', width: 32 },
  // Cambio de plan: cuota nueva − anterior. Oculta si ninguna fila la tiene.
  { key: 'dif', header: 'Dif. de cuota', width: 12, numFmt: FMT_GS },
  // 1 = la comisión suma para viático y bonificación. Oculta: sólo la leen las fórmulas del pie.
  { key: 'suma', header: 'Suma viát./bonif.', width: 15, numFmt: '0', align: 'center' },
];
const colIndex = (key: Col) => COLUMNS.findIndex((c) => c.key === key) + 1;
const letter = (index: number): string => {
  let n = index;
  let out = '';
  while (n > 0) {
    const rem = (n - 1) % 26;
    out = String.fromCharCode(65 + rem) + out;
    n = Math.floor((n - 1) / 26);
  }
  return out;
};
const L = (key: Col) => letter(colIndex(key));
/** Al imprimir: nombre de la hoja arriba y número de página abajo, como la planilla. */
const PRINT_HEADER = { oddHeader: '&C&A', oddFooter: '&CPágina &P' };
/** Las bandas negra y grises van de Rec Nº a Comision. */
const BAND_COL = colIndex('comision');

/** Columnas que suma el subtotal de cada sección (y la franja negra cuando hay dos). */
const SUM_COLS: Col[] = ['vidas', 'total', 'gadm', 'cuota', 'cuotaIva', 'comision'];
/** Fuera del recuadro de la tabla. */
const NO_BORDER = new Set<Col>(['obs', 'dif', 'suma']);
/** Celdas del pie: etiqueta, % de la bonificación, valor y base de la bonificación. */
const PIE = { label: 'cuotaIva', pct: 'pct', value: 'comision', base: 'obs' } as const;

const BASE_LABEL: Record<string, string> = {
  plan_price: 'precio del plan',
  sale_total_amount: 'total de la venta',
  per_adherent: 'por adherente',
  net_of_fee_and_tax: 'neta de gasto adm. e IVA',
};

const THIN: Partial<Borders> = {
  top: { style: 'thin' },
  left: { style: 'thin' },
  bottom: { style: 'thin' },
  right: { style: 'thin' },
};
const solid = (argb: string): Fill => ({ type: 'pattern', pattern: 'solid', fgColor: { argb } });
const arial = (size: number, extra: Partial<Font> = {}): Partial<Font> => ({ name: 'Arial', size, ...extra });
const WHITE_BOLD = (size: number) => arial(size, { bold: true, color: { argb: ARGB.white } });

const toNumber = (value: unknown): number => {
  const n = Number(value);
  return Number.isFinite(n) ? n : 0;
};
const orNull = (value: unknown): number | null => (value == null || value === '' ? null : toNumber(value));
const money = (value: number) => value.toLocaleString('es-PY');
const pctFormat = (fraction: number) => (Number.isInteger(Math.round(fraction * 1e8) / 1e6) ? '0%' : '0.00%');

/** `YYYY-MM-DD` → fecha a medianoche UTC. Nunca `new Date(str)`: en UTC-4 retrocede un día (bug conocido #1). */
const parseDateOnly = (value: string | null | undefined): Date | null => {
  if (!value) return null;
  const [y, m, d] = value.slice(0, 10).split('-').map(Number);
  if (!y || !m || !d) return null;
  return new Date(Date.UTC(y, m - 1, d));
};

const formatDateOnlyEs = (value: string) => value.slice(0, 10).split('-').reverse().join('/');

/** Si `start`–`end` es un mes calendario completo, devuelve ese mes. */
function fullMonthOf(start: string, end: string): { year: number; month: number } | null {
  const [ys, ms, ds] = start.slice(0, 10).split('-').map(Number);
  const [ye, me, de] = end.slice(0, 10).split('-').map(Number);
  if (!ys || !ms || ds !== 1 || ys !== ye || ms !== me) return null;
  const lastDay = new Date(Date.UTC(ys, ms, 0)).getUTCDate();
  return de === lastDay ? { year: ys, month: ms } : null;
}

const monthLabel = ({ year, month }: { year: number; month: number }) =>
  `${MESES[month - 1].charAt(0).toUpperCase()}${MESES[month - 1].slice(1)} ${year}`;

const monthName = (start: string): string => {
  const month = Number(start.slice(5, 7));
  return month >= 1 && month <= 12 ? MESES[month - 1] : '';
};

/**
 * Un ID numérico se escribe como número, para que Excel no lo marque como
 * "número guardado como texto". Con ceros adelante o 12+ dígitos queda texto:
 * como número perdería los ceros o se vería en notación científica.
 */
const idCell = (value: string | null): string | number | null => {
  if (!value) return null;
  return /^[1-9]\d{0,10}$/.test(value) ? Number(value) : value;
};

type Value = string | number | Date | null;
type FormulaValue = { formula: string; result: number };

/** La fórmula si da exactamente lo liquidado; si no, el valor liquidado. */
const formulaOr = (expression: string, computed: number, settled: number): FormulaValue | number =>
  (Math.abs(computed - settled) < 1e-6 ? { formula: expression, result: settled } : settled);
/** ROUND de Excel (medio hacia arriba en positivos), con margen para el error binario. */
const roundGs = (value: number) => Math.floor(value + 0.5 + 1e-7);

interface CellStyle {
  font?: Partial<Font>;
  fill?: Fill;
  numFmt?: string;
  align?: Partial<Alignment>;
  border?: boolean;
}

function put(cell: Cell, value: Value | FormulaValue | undefined, style: CellStyle = {}): Cell {
  if (value !== undefined) cell.value = value;
  if (style.font) cell.font = style.font;
  if (style.fill) cell.fill = style.fill;
  if (style.numFmt) cell.numFmt = style.numFmt;
  if (style.align) cell.alignment = style.align;
  if (style.border) cell.border = THIN;
  return cell;
}

/** Pinta la fila (Rec Nº a Comision) de un color, con borde, como las bandas de la planilla original. */
function band(ws: Worksheet, row: number, argb: string, font: Partial<Font>, lastCol = BAND_COL) {
  for (let c = 1; c <= lastCol; c += 1) put(ws.getCell(row, c), undefined, { fill: solid(argb), font, border: true });
}

const formula = (expression: string, result: number): FormulaValue => ({ formula: expression, result });

// ---------------------------------------------------------------------------
// Ajustes del período
// ---------------------------------------------------------------------------

export interface Bonificacion {
  /** % en unidades (15 = 15 %); null si es de monto fijo. */
  percent: number | null;
  base: number | null;
  amount: number;
  /** Lo calculó el sistema por tramos (no lo cargó una persona). */
  auto: boolean;
  /** base × % da exactamente el monto: el pie puede llevar la fórmula `base × %`. */
  exact: boolean;
}

export interface PeriodAdjustments {
  viatico: number;
  /** El viático lo calculó el sistema (tramo × monto): el pie puede llevar la fórmula. */
  viaticoAuto: boolean;
  viaticoNotes: string[];
  recupero: number;
  recuperos: Array<{ notes: string | null; amount: number }>;
  bonificaciones: Bonificacion[];
  /** Líneas positivas sueltas del pie (AJUSTE VALE, OTROS, adicionales del período). */
  otros: Array<{ label: string; amount: number }>;
  /** Montos en positivo: el pie los resta. */
  descuentos: Array<{ notes: string | null; amount: number }>;
  adicionalByItem: Map<string, number>;
}

/**
 * Reparte los ajustes del período entre las filas y las líneas del pie. La suma
 * `viático + recupero + Σ bonif + Σ otros + Σ adicional por fila − Σ descuentos`
 * coincide con `Σ sign × amount` de la vista `commission_period_payable`.
 *
 * Un `adicional` ligado a un ítem va a la columna Adicional de SU fila; si el
 * ítem no está en la hoja, va al pie como línea propia para que no se pierda.
 * Un ajuste ligado a un ítem de otro concepto se trata como del período.
 */
export function summarizeAdjustments(adjustments: CommissionAdjustment[], itemIds: ReadonlySet<string>): PeriodAdjustments {
  const out: PeriodAdjustments = {
    viatico: 0, viaticoAuto: false, viaticoNotes: [], recupero: 0, recuperos: [], bonificaciones: [], otros: [], descuentos: [],
    adicionalByItem: new Map(),
  };
  for (const adj of adjustments) {
    const amount = toNumber(adj.amount);
    const signed = adj.sign * amount;
    const notes = adj.notes?.trim() || null;
    switch (adj.concept) {
      case 'viatico':
        out.viaticoAuto = Boolean(adj.is_auto) && out.viatico === 0;
        out.viatico += signed;
        if (notes) out.viaticoNotes.push(`${notes}: ${money(signed)}`);
        break;
      case 'recupero':
        out.recupero += signed;
        out.recuperos.push({ notes, amount: signed });
        break;
      case 'bonificacion': {
        const percent = adj.calc_mode === 'percent' && adj.percent != null ? toNumber(adj.percent) : null;
        const base = percent != null && adj.base_amount != null ? toNumber(adj.base_amount) : null;
        const exact = adj.sign === 1 && percent != null && base != null && Math.abs(base * percent / 100 - amount) < 1e-6;
        out.bonificaciones.push({ percent, base, amount: signed, exact, auto: Boolean(adj.is_auto) });
        break;
      }
      case 'adicional':
        if (adj.item_id && itemIds.has(adj.item_id)) {
          out.adicionalByItem.set(adj.item_id, (out.adicionalByItem.get(adj.item_id) ?? 0) + signed);
        } else {
          out.otros.push({ label: notes || 'ADICIONAL EXTRA', amount: signed });
        }
        break;
      case 'descuento':
        out.descuentos.push({ notes, amount: -signed });
        break;
      default: // 'otro': el signo decide de qué lado del pie cae
        if (adj.sign === 1) out.otros.push({ label: notes || 'OTROS', amount });
        else out.descuentos.push({ notes, amount });
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Filas
// ---------------------------------------------------------------------------

type Group = 'INDIVIDUAL' | 'GRUPAL';

interface SheetRow {
  group: Group;
  values: Record<Col, Value>;
  /** Divisor de IVA con el que se liquidó la fila. */
  divisor: number | null;
  /** La comisión de la fila sale de Cuota - IVA × %. */
  percentRow: boolean;
  /** La comisión sale de los tramos de cambio de plan. */
  differenceRow: boolean;
  saleType: string;
  agreementCode: string | null;
  /** Fecha con la que rige el gasto administrativo. */
  saleDate: string;
}

/** Plan Materno y similares: el importe se muestra en Adicional, no en Comision. */
const asExtra = (r: CommissionExportRow) => Boolean(r.report_as_extra);

function buildRows(
  rows: CommissionExportRow[],
  adicionalByItem: Map<string, number>,
  typeCodes: Record<string, string>,
  options: CommissionReportOptions,
  periodStart: string,
): SheetRow[] {
  return rows.map((r) => {
    const net = r.base_type === 'net_of_fee_and_tax';
    // Sólo valores del snapshot: sales.total_amount de hoy puede haber cambiado desde que se liquidó.
    const gross = orNull(r.gross_amount) ?? (r.base_type === 'sale_total_amount' ? orNull(r.base_amount) : null);
    const fee = orNull(r.admin_fee) ?? 0;
    const divisor = orNull(r.tax_divisor);
    const cuota = gross == null ? null : gross - fee;
    const amount = toNumber(r.commission_amount);
    const adicional = (adicionalByItem.get(r.item_id) ?? 0) + (asExtra(r) ? amount : 0);
    const percentRow = r.calc_mode === 'percent' && r.percent != null;
    const fallbackId = options.id_source === 'contrato' ? r.contract_number
      : options.id_source === 'vacio' ? null : r.client_display_id;
    const obs: string[] = [];
    if (r.notes) obs.push(r.notes);
    if (r.contract_number && options.id_source !== 'contrato') obs.push(`Cto ${r.contract_number}`);
    if (!net && percentRow && r.base_type) obs.push(`Base ${BASE_LABEL[r.base_type] ?? r.base_type}: ${money(toNumber(r.base_amount))}`);
    return {
      group: r.group_type === 'GRUPAL' ? 'GRUPAL' : 'INDIVIDUAL',
      divisor,
      percentRow: percentRow && net && !asExtra(r),
      differenceRow: r.calc_mode === 'difference' && r.difference != null && !asExtra(r),
      saleType: r.sale_type || 'venta_nueva',
      agreementCode: r.agreement_code ?? null,
      saleDate: r.sale_date.slice(0, 10),
      values: {
        rec: r.payment_method ?? null,
        fec: parseDateOnly(options.date_source === 'venta' ? r.sale_date
          : options.date_source === 'inicio' ? r.start_date ?? r.sale_date : periodStart),
        nombre: r.client_name,
        plan: r.agreement_code || r.report_code || r.plan_name,
        m: r.type_code || saleTypeReportCode(r.sale_type) || typeCodes[r.sale_type ?? ''] || null,
        cto: idCell(r.client_code || fallbackId || null),
        vidas: orNull(r.lives),
        total: gross,
        gadm: fee || null, // la planilla deja en blanco el G Adm en 0
        cuota,
        cuotaIva: cuota == null || !divisor ? null : cuota / divisor,
        pct: percentRow ? toNumber(r.percent) / 100 : null,
        comision: asExtra(r) ? 0 : amount,
        adicional: adicional || null,
        obs: obs.join(' | ') || null,
        dif: orNull(r.difference),
        suma: (r.counts_for_extras ?? (r.sale_type ?? 'venta_nueva') !== 'cambio_plan') && !asExtra(r) ? 1 : 0,
      },
    };
  });
}

const sumOf = (rows: SheetRow[], key: Col) => rows.reduce((acc, r) => acc + toNumber(r.values[key]), 0);

// ---------------------------------------------------------------------------
// Hoja de cada liquidación
// ---------------------------------------------------------------------------

const stripAccents = (value: string) => value.normalize('NFD').replace(/[̀-ͯ]/g, '');
/** Excel no acepta un nombre de hoja que empiece o termine en apóstrofe: se limpia DESPUÉS de cortar a 28. */
const sheetNameOf = (raw: string) =>
  stripAccents(raw).replace(/[[\]:*?/\\]/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 28).replace(/^[\s']+|[\s']+$/g, '') || 'Liquidacion';

/**
 * Nombres de hoja únicos sin distinguir mayúsculas, sin pisar "Resumen" ni "Parametros" y sin
 * "History", que exceljs reserva y rechaza.
 */
function uniqueSheetNames(periods: CommissionPeriod[]): string[] {
  const used = new Set<string>(['resumen', 'history', PARAMS_SHEET.toLowerCase()]);
  return periods.map((period) => {
    const base = sheetNameOf(period.salesperson_name || period.liquidation_number);
    let name = base;
    for (let n = 2; used.has(name.toLowerCase()); n += 1) name = `${base.slice(0, 25)} (${n})`;
    used.add(name.toLowerCase());
    return name;
  });
}

interface Ref {
  cell: string;
  value: number;
}

type BonifKey = number | 'fijo';

interface SheetSummary {
  vidas: Ref;
  ventas: Ref;
  comision: Ref;
  viatico: Ref;
  bonif: Array<{ key: BonifKey; ref: Ref }>;
  /** RECUPERO + líneas sueltas + ADICIONAL: la columna "Otros" del Resumen. */
  otros: Ref[];
  descuentos: Ref;
  total: Ref;
}

const bonifKeyOf = (b: Bonificacion): BonifKey => (b.percent == null ? 'fijo' : Math.round(b.percent * 10000) / 10000);

function writeHeader(ws: Worksheet, row: number, options: CommissionReportOptions) {
  COLUMNS.forEach((c, j) => {
    put(ws.getCell(row, j + 1), c.key === 'cto' ? options.id_header?.trim() || c.header : c.header, {
      font: arial(8, { bold: true }),
      align: { horizontal: c.align ?? 'left', vertical: 'middle' },
      border: !NO_BORDER.has(c.key),
    });
  });
}

/** Como la planilla: G Adm, Cuota, Cuota - IVA, % y Comision son fórmulas que leen la hoja Parametros. */
function rowFormulas(row: number, data: SheetRow, params: ParamRefs, salespersonId: string): Partial<Record<Col, FormulaValue | number>> {
  const { total, cuota, cuotaIva, pct, comision, gadm, vidas, dif } = data.values;
  const out: Partial<Record<Col, FormulaValue | number>> = {};
  if (data.differenceRow && typeof dif === 'number' && params.changeTiers) {
    const { minRange, payRange, rows } = params.changeTiers;
    const cell = `${L('dif')}${row}`;
    const pay = `LOOKUP(${cell},${minRange},${payRange})`;
    const tier = [...rows].reverse().find((t) => t.min <= dif);
    // "la diferencia" es un texto en Parametros: ahí se paga la diferencia.
    out.comision = formulaOr(
      `IF(${cell}<MIN(${minRange}),0,ROUND(IF(ISNUMBER(${pay}),${pay},${cell}),0))`,
      tier ? roundGs(tier.amount ?? dif) : 0, toNumber(comision),
    );
  }
  if (typeof total !== 'number' || typeof cuota !== 'number') return out;
  out.cuota = formula(`${L('total')}${row}-${L('gadm')}${row}`, cuota);
  if (typeof gadm === 'number') {
    const fee = params.feeOf(data);
    if (fee) {
      out.gadm = formulaOr(
        fee.perPerson ? `${fee.cell}*${L('vidas')}${row}` : fee.cell,
        fee.perPerson ? fee.value * toNumber(vidas) : fee.value, gadm,
      );
    }
  }
  if (typeof cuotaIva !== 'number' || !data.divisor) return out;
  // El divisor de la hoja Parametros es el de hoy: si la fila se liquidó con otro, va el suyo.
  const divisor = params.divisor.value === data.divisor ? params.divisor.cell : String(data.divisor);
  out.cuotaIva = formula(`${L('cuota')}${row}/${divisor}`, cuotaIva);
  if (data.percentRow && typeof pct === 'number') {
    const source = params.percentOf(data, salespersonId);
    if (source) out.pct = formulaOr(source.cell, source.value, pct);
    out.comision = formulaOr(`ROUND(${L('cuotaIva')}${row}*${L('pct')}${row},0)`, roundGs(cuotaIva * pct), toNumber(comision));
  }
  return out;
}

function writeDataRow(ws: Worksheet, row: number, data: SheetRow | null, params: ParamRefs, salespersonId: string) {
  const formulas = data ? rowFormulas(row, data, params, salespersonId) : {};
  COLUMNS.forEach((c, j) => {
    const value = data ? data.values[c.key] : null;
    const numFmt = c.key === 'pct' && typeof value === 'number' ? pctFormat(value) : c.numFmt;
    put(ws.getCell(row, j + 1), formulas[c.key] ?? value, {
      font: arial(8),
      numFmt,
      // Nombre y plan largos se achican para entrar en la celda en vez de cortarse.
      align: c.key === 'obs' ? { wrapText: true, vertical: 'bottom' }
        : c.key === 'nombre' || c.key === 'plan' ? { horizontal: c.align, shrinkToFit: true }
          : c.align ? { horizontal: c.align } : undefined,
      fill: data && c.key === 'cto' ? solid(ARGB.orange) : undefined,
      border: !NO_BORDER.has(c.key),
    });
  });
}

function buildPeriodSheet(
  wb: Workbook,
  sheetName: string,
  period: CommissionPeriod,
  rows: SheetRow[],
  adj: PeriodAdjustments,
  params: ParamRefs,
  options: CommissionReportOptions,
): SheetSummary {
  const ws = wb.addWorksheet(sheetName);
  COLUMNS.forEach((c, j) => { ws.getColumn(j + 1).width = c.width; });

  ws.views = [{ zoomScale: 120 }];
  ws.getColumn(colIndex('suma')).hidden = true;
  const withDifference = rows.some((x) => x.values.dif != null);
  ws.getColumn(colIndex('dif')).hidden = !withDifference;

  // --- Bandas de arriba ----------------------------------------------------
  band(ws, 1, ARGB.black, WHITE_BOLD(8));
  ws.mergeCells(1, 1, 1, BAND_COL);
  put(ws.getCell(1, 1), options.title?.trim() || SHEET_TITLE, { align: { horizontal: 'center' } });
  band(ws, 2, ARGB.gray, arial(8));
  band(ws, 3, ARGB.gray, arial(8));
  put(ws.getCell('A2'), 'VENDEDOR', { font: arial(8, { bold: true }) });
  put(ws.getCell(2, colIndex('nombre')), period.salesperson_name, { font: arial(8, { italic: true }) });
  put(ws.getCell('A3'), 'PERIODO', { font: arial(8, { bold: true }) });
  const month = fullMonthOf(period.period_start, period.period_end);
  put(
    ws.getCell(3, colIndex('nombre')),
    month ? monthLabel(month) : `${formatDateOnlyEs(period.period_start)} – ${formatDateOnlyEs(period.period_end)}`,
    { font: arial(8, { italic: true }), align: { horizontal: 'left' } },
  );
  put(ws.getCell(3, colIndex(PIE.label)), 'Liquidación', { font: arial(8, { bold: true }) });
  put(ws.getCell(3, colIndex(PIE.value)), period.liquidation_number, { font: arial(8), align: { shrinkToFit: true } });

  // --- Secciones: individuales y empresariales -------------------------------
  const individual = rows.filter((r) => r.group === 'INDIVIDUAL');
  const grupal = rows.filter((r) => r.group === 'GRUPAL');
  const sections: Array<{ label: string; rows: SheetRow[] }> = [];
  if (individual.length || !grupal.length) sections.push({ label: 'INDIVIDUALES / FAMILIARES', rows: individual });
  if (grupal.length) sections.push({ label: 'EMPRESARIALES', rows: grupal });
  const banded = grupal.length > 0; // la hoja de sólo individuales (Antonio) no lleva la banda de sección

  let r = 4;
  const ranges: Array<[number, number]> = [];
  const subtotalRows: number[] = [];
  for (const section of sections) {
    if (banded) {
      band(ws, r, ARGB.gray, arial(8));
      put(ws.getCell(r, 1), section.label, { font: arial(8, { bold: true }) });
      r += 1;
    }
    writeHeader(ws, r, options);
    r += 1;
    const first = r;
    for (const data of section.rows.length ? section.rows : [null]) {
      writeDataRow(ws, r, data, params, period.salesperson_id);
      r += 1;
    }
    const last = r - 1;
    ranges.push([first, last]);
    for (let c = colIndex('vidas'); c <= colIndex('comision'); c += 1) {
      put(ws.getCell(r, c), undefined, { fill: solid(ARGB.gray), font: arial(8), border: true });
    }
    for (const key of SUM_COLS) {
      const def = COLUMNS[colIndex(key) - 1];
      put(ws.getCell(r, colIndex(key)), formula(`SUM(${L(key)}${first}:${L(key)}${last})`, sumOf(section.rows, key)), {
        font: arial(8, { bold: key === 'cuotaIva' || key === 'comision' }),
        numFmt: key === 'vidas' ? FMT_GS : def.numFmt,
        align: def.align ? { horizontal: def.align } : undefined,
      });
    }
    subtotalRows.push(r);
    r += 1;
  }

  const blackRow = r;
  band(ws, blackRow, ARGB.black, WHITE_BOLD(8));
  ws.getCell(blackRow, 1).value = 'TOTALES';
  for (const key of SUM_COLS) {
    const def = COLUMNS[colIndex(key) - 1];
    put(ws.getCell(blackRow, colIndex(key)), formula(
      subtotalRows.map((s) => `${L(key)}${s}`).join('+'),
      sumOf(rows, key),
    ), { numFmt: key === 'vidas' ? FMT_GS : def.numFmt, align: def.align ? { horizontal: def.align } : undefined });
  }
  const totalsRow = blackRow;

  // --- Pie: etiqueta en Cuota - IVA, valor en Comision ---------------------
  r = blackRow + 1;
  const pieLine = (label: string, value: number | FormulaValue | null, opts: { percent?: number | null; base?: number | null } = {}) => {
    const row = r;
    put(ws.getCell(row, colIndex(PIE.label)), label, { font: arial(8, { bold: true }), numFmt: FMT_GS, border: true });
    const pctCell = put(ws.getCell(row, colIndex(PIE.pct)), null, { font: arial(8), border: true });
    if (opts.percent != null) {
      pctCell.value = opts.percent / 100;
      pctCell.numFmt = pctFormat(opts.percent / 100);
    }
    put(ws.getCell(row, colIndex(PIE.value)), value, { font: arial(8), numFmt: FMT_GS, border: true });
    if (opts.base != null) {
      put(ws.getCell(row, colIndex(PIE.base)), opts.base, { font: arial(8), numFmt: FMT_BASE, align: { horizontal: 'left' } });
    }
    r += 1;
    return row;
  };
  const at = (row: number) => `${L(PIE.value)}${row}`;
  const ref = (row: number, value: number): Ref => ({ cell: at(row), value });

  // Base del viático y la bonificación: Σ comisión de las filas con 1 en la columna "Suma".
  const baseValue = rows.reduce((acc, x) => acc + toNumber(x.values.comision) * toNumber(x.values.suma), 0);
  const baseFormula = ranges
    .map(([a, b]) => `SUMPRODUCT(${L('comision')}${a}:${L('comision')}${b},${L('suma')}${a}:${L('suma')}${b})`).join('+');
  const steps = Math.floor(baseValue / params.step.value);
  const perStep = steps > 0 ? adj.viatico / steps : 0;
  const viaticoRow = r;
  if (adj.viaticoAuto && perStep > 0 && Number.isInteger(perStep)) {
    // Etiqueta | monto por tramo | total | base
    pieLine('Viatico', formula(`INT(${L(PIE.base)}${r}/${params.step.cell})*${L(PIE.pct)}${r}`, adj.viatico));
    put(ws.getCell(viaticoRow, colIndex(PIE.pct)), perStep, { numFmt: FMT_GS });
    put(ws.getCell(viaticoRow, colIndex(PIE.base)), formula(baseFormula, baseValue), { font: arial(8), numFmt: FMT_BASE, align: { horizontal: 'left' } });
  } else {
    pieLine('Viatico', adj.viatico);
  }
  if (adj.viaticoNotes.length) ws.getCell(at(viaticoRow)).note = adj.viaticoNotes.join(' · ');
  const otros: Ref[] = [];
  if (adj.recupero !== 0) otros.push(ref(pieLine('RECUPERO', adj.recupero), adj.recupero));
  const bonif: SheetSummary['bonif'] = [];
  for (const b of adj.bonificaciones) {
    const row = r;
    const value = b.exact ? formula(`${L(PIE.base)}${row}*${L(PIE.pct)}${row}`, b.amount) : b.amount;
    pieLine('Bonificacion', value, { percent: b.percent, base: b.base });
    if (b.auto && b.base != null && b.percent != null) {
      put(ws.getCell(row, colIndex(PIE.base)), formulaOr(baseFormula, baseValue, b.base));
      const tiers = params.tiers.get(period.salesperson_id);
      if (tiers) {
        const reached = [...tiers.rows].reverse().find((t) => t.min <= baseValue)?.percent ?? 0;
        put(ws.getCell(row, colIndex(PIE.pct)), formulaOr(
          `IFERROR(LOOKUP(${L(PIE.base)}${row},${tiers.minRange},${tiers.pctRange}),0)`, reached / 100, b.percent / 100,
        ));
      }
      // Con decimales, base × % no da un entero: se redondea igual que el sistema.
      put(ws.getCell(row, colIndex(PIE.value)), formulaOr(
        `ROUND(${L(PIE.base)}${row}*${L(PIE.pct)}${row},0)`, roundGs(b.base * b.percent / 100), b.amount,
      ));
    }
    bonif.push({ key: bonifKeyOf(b), ref: ref(row, b.amount) });
  }
  for (const o of adj.otros) otros.push(ref(pieLine(o.label, o.amount), o.amount));
  const adicional = sumOf(rows, 'adicional');
  const adicionalRow = pieLine('ADICIONAL', formula(
    ranges.map(([a, b]) => `SUM(${L('adicional')}${a}:${L('adicional')}${b})`).join('+'),
    adicional,
  ));
  otros.push(ref(adicionalRow, adicional));
  const descuentos = adj.descuentos.reduce((acc, d) => acc + d.amount, 0);
  const descuentosRow = pieLine('Descuentos', descuentos || null);
  ws.getCell(at(descuentosRow)).font = arial(8, { color: { argb: ARGB.red } });

  const comision = sumOf(rows, 'comision');
  const total = comision + adj.viatico
    + bonif.reduce((acc, b) => acc + b.ref.value, 0)
    + otros.reduce((acc, o) => acc + o.value, 0)
    - descuentos;
  const totalRow = r;
  const positives = [`${L('comision')}${totalsRow}`, at(viaticoRow), ...bonif.map((b) => b.ref.cell), ...otros.map((o) => o.cell)];
  pieLine('TOTAL A COBRAR', formula(`${positives.join('+')}-${at(descuentosRow)}`, total));
  for (const key of [PIE.label, PIE.pct, PIE.value] as const) {
    const cell = ws.getCell(totalRow, colIndex(key));
    cell.fill = solid(ARGB.gray);
    cell.font = arial(key === PIE.value ? 9 : 8, { bold: true });
  }

  // Control: si alguien edita el Excel y el total cambia, se pinta.
  const controlRow = totalRow + 1;
  put(ws.getCell(controlRow, colIndex(PIE.label)), 'Liquidado en sistema', { font: arial(8, { italic: true }) });
  put(ws.getCell(at(controlRow)), total, { font: arial(8, { italic: true }), numFmt: FMT_GS });
  ws.addConditionalFormatting({
    ref: `${at(totalRow)}:${at(controlRow)}`,
    rules: [{
      type: 'expression',
      priority: 1,
      formulae: [`ABS($${L(PIE.value)}$${totalRow}-$${L(PIE.value)}$${controlRow})>0.5`],
      style: { fill: { type: 'pattern', pattern: 'solid', bgColor: { argb: ARGB.alert } } },
    }],
  });

  // --- Detalle debajo del pie ----------------------------------------------
  r = totalRow + 4;
  const title = (text: string) => {
    put(ws.getCell(r, colIndex('nombre')), text, { font: arial(10, { bold: true }), fill: solid(ARGB.green) });
    r += 1;
  };
  const detail = (id: string | null, text: string) => {
    if (id) put(ws.getCell(r, colIndex('fec')), id, { font: arial(10) });
    put(ws.getCell(r, colIndex('nombre')), text, { font: arial(10) });
    r += 1;
  };
  if (adj.recuperos.length) {
    title('RECUPERO CUOTAS');
    for (const rec of adj.recuperos) detail(null, rec.notes || `Recupero: ${money(rec.amount)}`);
    r += 1;
  }
  const mes = monthName(period.period_start).toUpperCase();
  title(mes ? `DESCUENTOS ${mes}` : 'DESCUENTOS');
  if (!adj.descuentos.length) detail('ID:', 'sin descuento');
  for (const d of adj.descuentos) detail('ID:', `${d.notes || 'Descuento'}: ${money(d.amount)}`);

  // Hasta la última línea del detalle: si sobran filas, Excel imprime una hoja en blanco.
  ws.pageSetup = {
    orientation: 'landscape', paperSize: 9, fitToPage: true, fitToWidth: 1, fitToHeight: 0,
    printArea: `A1:${L(withDifference ? 'dif' : 'obs')}${r - 1}`,
  };
  ws.headerFooter = PRINT_HEADER;
  return {
    vidas: { cell: `${L('vidas')}${totalsRow}`, value: sumOf(rows, 'vidas') },
    ventas: { cell: `${L('total')}${totalsRow}`, value: sumOf(rows, 'total') },
    comision: { cell: `${L('comision')}${totalsRow}`, value: comision },
    viatico: ref(viaticoRow, adj.viatico),
    bonif,
    otros,
    descuentos: ref(descuentosRow, descuentos),
    total: ref(totalRow, total),
  };
}

// ---------------------------------------------------------------------------
// Parametros
// ---------------------------------------------------------------------------

interface ParamCell {
  cell: string;
  value: number;
}

interface ParamRefs {
  divisor: { cell: string; value: number };
  step: { cell: string; value: number };
  tiers: Map<string, { minRange: string; pctRange: string; rows: Array<{ min: number; percent: number }> }>;
  changeTiers: { minRange: string; payRange: string; rows: Array<{ min: number; amount: number | null }> } | null;
  /** Celda con el % de la fila: el del convenio o el del vendedor para ese tipo. */
  percentOf: (row: SheetRow, salespersonId: string) => ParamCell | null;
  feeOf: (row: SheetRow) => (ParamCell & { perPerson: boolean }) | null;
}

/** Parámetros vigentes al exportar. Las fórmulas de las hojas apuntan acá. */
export interface ReportParameters {
  taxDivisor: number;
  allowanceStep: number;
  bonusTiers: CommissionBonusTier[];
  agreements: CommissionAgreement[];
  changeTiers: CommissionPlanChangeTier[];
  adminFees: CommissionAdminFee[];
}
const DEFAULT_PARAMETERS: ReportParameters = { taxDivisor: 1.1, allowanceStep: 1_000_000, bonusTiers: [], agreements: [], changeTiers: [], adminFees: [] };

/** El gasto vigente para la fecha de la fila: el de `valid_from` más nuevo, como en la base. */
const adminFeeFor = (fees: CommissionAdminFee[], row: SheetRow) => fees
  .filter((f) => f.is_active && f.sale_type === row.saleType && f.valid_from.slice(0, 10) <= row.saleDate
    && (!f.valid_to || f.valid_to.slice(0, 10) >= row.saleDate))
  .sort((a, b) => b.valid_from.localeCompare(a.valid_from))[0];

/** El % que más se repite; ante empate, el primero. */
function mostCommon(values: number[]): number {
  const count = new Map<number, number>();
  for (const v of values) count.set(v, (count.get(v) ?? 0) + 1);
  return [...count].reduce((best, x) => (x[1] > best[1] ? x : best))[0];
}

function buildParamsSheet(
  wb: Workbook,
  sheets: Array<{ period: CommissionPeriod; rows: SheetRow[] }>,
  parameters: ReportParameters,
  typeCodes: Record<string, string>,
): ParamRefs {
  const periods = sheets.map((s) => s.period);
  const typeName = (code: string) => (saleTypeReportCode(code) ? saleTypeLabel(code) : typeCodes[code] ?? code);
  const ws = wb.addWorksheet(PARAMS_SHEET);
  [32, 26, 18, 14].forEach((width, i) => { ws.getColumn(i + 1).width = width; });
  let r = 1;
  const abs = (col: number, row: number) => `${PARAMS_SHEET}!$${letter(col)}$${row}`;
  const title = (text: string) => { band(ws, r, ARGB.black, WHITE_BOLD(10), 4); ws.getCell(r, 1).value = text; r += 1; };
  const head = (...cells: string[]) => { band(ws, r, ARGB.gray, arial(10, { bold: true }), 4); cells.forEach((c, i) => { ws.getCell(r, i + 1).value = c; }); r += 1; };
  const line = (cells: Value[], formats: Array<string | undefined> = []) => {
    cells.forEach((c, i) => put(ws.getCell(r, i + 1), c, { font: arial(10), numFmt: formats[i], border: true }));
    r += 1;
    return r - 1;
  };

  title('PARAMETROS DE LA LIQUIDACION');
  put(ws.getCell(r, 1), 'Las fórmulas de cada hoja leen estos valores. Cambiarlos acá no modifica el sistema.', { font: arial(9, { italic: true }) });
  r += 1;
  const divisorRow = line(['Divisor de IVA', parameters.taxDivisor], [undefined, '0.00##']);
  const stepRow = line(['Viático: tramo completo de', parameters.allowanceStep], [undefined, FMT_GS]);
  r += 1;

  // --- Convenios -----------------------------------------------------------
  const agreementCells = new Map<string, { percent: ParamCell; fee: ParamCell }>();
  const agreements = parameters.agreements.filter((a) => a.is_active);
  const agreementPercent = new Map(agreements.map((a) => [a.code, toNumber(a.percent) / 100]));

  // --- % por vendedor y tipo -------------------------------------------------
  // Se arma con lo liquidado: si una fila tiene un % propio, conserva el suyo.
  const byPersonType = new Map<string, { name: string; saleType: string; values: number[] }>();
  for (const { period, rows } of sheets) {
    for (const row of rows) {
      const pct = row.values.pct;
      if (!row.percentRow || typeof pct !== 'number') continue;
      if (row.agreementCode && agreementPercent.get(row.agreementCode) === pct) continue;
      const key = `${period.salesperson_id}|${row.saleType}`;
      const entry = byPersonType.get(key) ?? { name: period.salesperson_name, saleType: row.saleType, values: [] };
      entry.values.push(pct);
      byPersonType.set(key, entry);
    }
  }
  const percentCells = new Map<string, ParamCell>();
  if (byPersonType.size) {
    title('PORCENTAJE POR VENDEDOR');
    head('Vendedor', 'Tipo', '%');
    for (const [key, entry] of byPersonType) {
      const value = mostCommon(entry.values);
      const row = line([entry.name, typeName(entry.saleType), value], [undefined, undefined, pctFormat(value)]);
      percentCells.set(key, { cell: abs(3, row), value });
    }
    r += 1;
  }

  // --- Gasto administrativo ----------------------------------------------------
  const feeCells = new Map<string, ParamCell & { perPerson: boolean }>();
  const usedFees = parameters.adminFees.filter((fee) => toNumber(fee.amount) > 0
    && sheets.some(({ rows }) => rows.some((row) => !row.agreementCode && adminFeeFor(parameters.adminFees, row)?.id === fee.id)));
  if (usedFees.length) {
    title('GASTO ADMINISTRATIVO');
    head('Tipo', 'Se cobra', 'Monto', 'Desde');
    for (const fee of usedFees) {
      const row = line(
        [typeName(fee.sale_type), fee.per_person ? 'por persona' : 'por venta', toNumber(fee.amount), parseDateOnly(fee.valid_from)],
        [undefined, undefined, FMT_GS, FMT_DATE],
      );
      feeCells.set(fee.id, { cell: abs(3, row), value: toNumber(fee.amount), perPerson: Boolean(fee.per_person) });
    }
    r += 1;
  }

  const tiers: ParamRefs['tiers'] = new Map();
  const people = new Map(periods.map((p) => [p.salesperson_id, p.salesperson_name]));
  const withTiers = [...people].filter(([id]) => parameters.bonusTiers.some((t) => t.salesperson_id === id));
  if (withTiers.length) {
    title('BONIFICACION (rige el tramo más alto alcanzado, sobre toda la base)');
    head('Vendedor', 'Desde', '%');
    for (const [id, name] of withTiers) {
      const own = parameters.bonusTiers.filter((t) => t.salesperson_id === id)
        .map((t) => ({ min: toNumber(t.min_base), percent: toNumber(t.percent) })).sort((a, b) => a.min - b.min);
      const first = r;
      for (const t of own) line([name, t.min, t.percent / 100], [undefined, FMT_GS, pctFormat(t.percent / 100)]);
      const last = r - 1;
      tiers.set(id, {
        minRange: `${abs(2, first)}:$B$${last}`,
        pctRange: `${abs(3, first)}:$C$${last}`,
        rows: own,
      });
    }
    r += 1;
  }
  let changeTiers: ParamRefs['changeTiers'] = null;
  if (parameters.changeTiers.length) {
    title('CAMBIO DE PLAN (según la diferencia de cuota)');
    head('Diferencia desde', 'Paga');
    const own = parameters.changeTiers
      .map((t) => ({ min: toNumber(t.min_difference), amount: t.amount == null ? null : toNumber(t.amount) }))
      .sort((a, b) => a.min - b.min);
    const first = r;
    for (const t of own) line([t.min, t.amount ?? 'la diferencia'], [FMT_GS, FMT_GS]);
    changeTiers = { minRange: `${abs(1, first)}:$A$${r - 1}`, payRange: `${abs(2, first)}:$B$${r - 1}`, rows: own };
    r += 1;
  }
  if (agreements.length) {
    title('CONVENIOS');
    head('Empresa', 'Código', '%', 'G Adm');
    for (const a of agreements) {
      const percent = toNumber(a.percent) / 100;
      const row = line([a.name, a.code, percent, toNumber(a.admin_fee)], [undefined, undefined, pctFormat(percent), FMT_GS]);
      agreementCells.set(a.code, { percent: { cell: abs(3, row), value: percent }, fee: { cell: abs(4, row), value: toNumber(a.admin_fee) } });
    }
  }
  return {
    divisor: { cell: abs(2, divisorRow), value: parameters.taxDivisor },
    step: { cell: abs(2, stepRow), value: parameters.allowanceStep },
    tiers,
    changeTiers,
    percentOf: (row, salespersonId) => {
      const agreement = row.agreementCode ? agreementCells.get(row.agreementCode)?.percent : undefined;
      if (agreement && agreement.value === row.values.pct) return agreement;
      return percentCells.get(`${salespersonId}|${row.saleType}`) ?? null;
    },
    feeOf: (row) => {
      if (row.agreementCode) {
        const fee = agreementCells.get(row.agreementCode)?.fee;
        return fee ? { ...fee, perPerson: false } : null;
      }
      const fee = adminFeeFor(parameters.adminFees, row);
      return (fee && feeCells.get(fee.id)) ?? null;
    },
  };
}

// ---------------------------------------------------------------------------
// Resumen
// ---------------------------------------------------------------------------

const quoteSheet = (name: string) => `'${name.replace(/'/g, "''")}'`;

function buildResumenSheet(
  wb: Workbook,
  entries: Array<{ vendedor: string; sheet: string; summary: SheetSummary }>,
  periodLabel: string,
  title: string,
): Worksheet {
  const ws = wb.addWorksheet('Resumen');

  // Bonif 8 / 12 / 15 % como la planilla original. Un % distinto o una
  // bonificación de monto fijo agregan su columna: nunca se pierde plata.
  const found = entries.flatMap((e) => e.summary.bonif.map((b) => b.key));
  const extra = [...new Set(found.filter((k): k is number => typeof k === 'number' && ![8, 12, 15].includes(k)))]
    .sort((a, b) => a - b);
  const bonifKeys: BonifKey[] = [8, 12, 15, ...extra, ...(found.includes('fijo') ? ['fijo' as const] : [])];

  type Head = { label: string; width: number; value: (s: SheetSummary) => Ref[] | null };
  const heads: Head[] = [
    { label: 'VIDAS', width: 8, value: (s) => [s.vidas] },
    { label: 'Ventas total', width: 13, value: (s) => [s.ventas] },
    { label: 'Comision', width: 12, value: (s) => [s.comision] },
    ...bonifKeys.map((key): Head => ({
      label: key === 'fijo' ? 'Bonif' : `Bonif ${key.toLocaleString('es-PY')}%`,
      width: 11,
      value: (s) => s.bonif.filter((b) => b.key === key).map((b) => b.ref),
    })),
    { label: 'Viatico', width: 11, value: (s) => [s.viatico] },
    { label: 'Otros', width: 11, value: (s) => s.otros },
    { label: 'Descuentos', width: 13, value: (s) => [s.descuentos] },
  ];
  const totalCol = heads.length + 2; // A = Vendedor
  const descCol = totalCol - 1;
  const firstAmountCol = 4; // Comision
  const lastPositiveCol = descCol - 1; // Otros

  ws.mergeCells(1, 1, 1, totalCol);
  put(ws.getCell(1, 1), `${title}${RESUMEN_SUFFIX}`, { fill: solid(ARGB.black), font: WHITE_BOLD(11), align: { horizontal: 'left' }, border: true });
  band(ws, 2, ARGB.gray, arial(11, { bold: true }), totalCol);
  ws.getCell(2, 1).value = periodLabel;

  const headerFont = arial(11, { bold: true });
  put(ws.getCell(3, 1), 'Vendedor', { font: headerFont, border: true });
  heads.forEach((h, j) => put(ws.getCell(3, j + 2), h.label, { font: headerFont, border: true }));
  put(ws.getCell(3, totalCol), 'Total', { font: headerFont, border: true });
  // Columna oculta: el TOTAL A COBRAR de cada hoja, para la fila "Prueba".
  const checkCol = totalCol + 1;
  put(ws.getCell(3, checkCol), 'TOTAL A COBRAR (hoja)', { font: headerFont });

  const first = 4;
  entries.forEach(({ vendedor, sheet, summary }, k) => {
    const row = first + k;
    put(ws.getCell(row, 1), vendedor, { font: arial(11), border: true });
    let positives = 0;
    heads.forEach((h, j) => {
      const refs = h.value(summary) ?? [];
      const result = refs.reduce((acc, x) => acc + x.value, 0);
      const col = j + 2;
      if (col >= firstAmountCol && col <= lastPositiveCol) positives += result;
      put(ws.getCell(row, col), refs.length
        ? formula(refs.map((x) => `${quoteSheet(sheet)}!${x.cell}`).join('+'), result)
        : 0, {
        font: arial(11),
        numFmt: FMT_GS,
        align: col === 2 ? { horizontal: 'center' } : undefined,
        border: true,
      });
    });
    const plus = Array.from({ length: lastPositiveCol - firstAmountCol + 1 }, (_, i) => `${letter(firstAmountCol + i)}${row}`);
    put(ws.getCell(row, totalCol), formula(
      `${plus.join('+')}-${letter(descCol)}${row}`,
      positives - summary.descuentos.value,
    ), { font: arial(11, { bold: true }), fill: solid(ARGB.totalGreen), numFmt: FMT_GS, border: true });
    put(ws.getCell(row, checkCol), formula(`${quoteSheet(sheet)}!${summary.total.cell}`, summary.total.value), {
      font: arial(11),
      numFmt: FMT_GS,
    });
  });

  if (entries.length) {
    const last = first + entries.length - 1;
    const tr = last + 1;
    for (let col = 2; col <= totalCol; col += 1) {
      const col0 = letter(col);
      const result = entries.reduce((acc, e) => {
        if (col === totalCol) return acc + e.summary.total.value;
        return acc + (heads[col - 2].value(e.summary) ?? []).reduce((a, x) => a + x.value, 0);
      }, 0);
      const isTotal = col === totalCol;
      put(ws.getCell(tr, col), formula(`SUM(${col0}${first}:${col0}${last})`, result), {
        font: isTotal ? WHITE_BOLD(11) : arial(11, { bold: true }),
        fill: solid(isTotal ? ARGB.black : ARGB.gray),
        numFmt: FMT_GS,
        align: col === 2 ? { horizontal: 'center' } : undefined,
        border: true,
      });
    }

    // "Prueba": los TOTAL A COBRAR de las hojas tienen que sumar lo mismo que la columna Total.
    // Suma la columna oculta y no una referencia por hoja: con cientos de liquidaciones
    // esa fórmula pasaría el límite de 8.192 caracteres de Excel.
    const pr = tr + 1;
    put(ws.getCell(pr, descCol), 'Prueba', { font: arial(11, { bold: true }) });
    const check = entries.reduce((acc, e) => acc + e.summary.total.value, 0);
    const checkLetter = letter(checkCol);
    put(ws.getCell(pr, totalCol), formula(`SUM(${checkLetter}${first}:${checkLetter}${last})`, check), {
      font: arial(11, { bold: true }),
      numFmt: FMT_GS,
    });
    const totalLetter = letter(totalCol);
    ws.addConditionalFormatting({
      ref: `${totalLetter}${pr}`,
      rules: [{
        type: 'expression',
        priority: 1,
        formulae: [`ABS(${totalLetter}${pr}-${totalLetter}${tr})>0.5`],
        style: { fill: { type: 'pattern', pattern: 'solid', bgColor: { argb: ARGB.alert } } },
      }],
    });
  }

  ws.getColumn(1).width = 22;
  heads.forEach((h, j) => { ws.getColumn(j + 2).width = h.width; });
  ws.getColumn(totalCol).width = 13;
  ws.getColumn(checkCol).hidden = true;
  ws.pageSetup = { orientation: 'landscape', paperSize: 9, fitToPage: true, fitToWidth: 1, fitToHeight: 0 };
  return ws;
}

function resumenPeriodLabel(periods: CommissionPeriod[]): string {
  if (!periods.length) return 'PERIODO';
  const start = periods.map((p) => p.period_start).sort()[0];
  const end = periods.map((p) => p.period_end).sort()[periods.length - 1];
  const month = fullMonthOf(start, end);
  if (month) return `PERIODO ${monthLabel(month)}`;
  return `PERIODO ${formatDateOnlyEs(start)} – ${formatDateOnlyEs(end)}`;
}

export interface LiquidacionExportInput {
  periods: CommissionPeriod[];
  rows: CommissionExportRow[];
  adjustments: CommissionAdjustment[];
  /** Código M de los tipos propios (`commission_types.code` → código). */
  typeCodes?: Record<string, string>;
  parameters?: ReportParameters;
  options?: CommissionReportOptions;
}

export async function buildLiquidacionWorkbook({
  periods, rows, adjustments, typeCodes = {}, parameters = DEFAULT_PARAMETERS, options = {},
}: LiquidacionExportInput): Promise<ArrayBuffer> {
  const ExcelJS = (await import('exceljs')).default;
  const wb = new ExcelJS.Workbook();
  wb.creator = 'SAMAP Prepaga Digital';
  wb.created = new Date();

  // En el orden en que se generaron, como las hojas de la planilla.
  const ordered = [...periods].sort((a, b) => a.period_start.localeCompare(b.period_start)
    || (a.created_at ?? '').localeCompare(b.created_at ?? '') || a.liquidation_number.localeCompare(b.liquidation_number));
  const names = uniqueSheetNames(ordered);
  const sheets = ordered.map((period) => {
    const periodRows = rows.filter((r) => r.period_id === period.id);
    const adj = summarizeAdjustments(
      adjustments.filter((a) => a.period_id === period.id),
      new Set(periodRows.map((r) => r.item_id)),
    );
    return { period, adj, rows: buildRows(periodRows, adj.adicionalByItem, typeCodes, options, period.period_start) };
  });
  const params = buildParamsSheet(wb, sheets, parameters, typeCodes);
  const entries = sheets.map(({ period, adj, rows: sheetRows }, index) => ({
    vendedor: period.salesperson_name,
    sheet: names[index],
    summary: buildPeriodSheet(wb, names[index], period, sheetRows, adj, params, options),
  }));

  if (!options.hide_summary) buildResumenSheet(wb, entries, resumenPeriodLabel(periods), options.title?.trim() || SHEET_TITLE);
  // Parametros se arma primero (las hojas la referencian) pero se muestra última.
  const paramsSheet = wb.getWorksheet(PARAMS_SHEET);
  if (paramsSheet) (paramsSheet as Worksheet & { orderNo: number }).orderNo = wb.worksheets.length + 1;
  wb.calcProperties.fullCalcOnLoad = true;
  return (await wb.xlsx.writeBuffer()) as ArrayBuffer;
}

export function liquidacionFileName(periods: CommissionPeriod[]): string {
  if (periods.length === 1) {
    return `liquidacion-${periods[0].liquidation_number.replace(/[^A-Za-z0-9_-]+/g, '_')}.xlsx`;
  }
  const starts = periods.map((p) => p.period_start).sort();
  const ends = periods.map((p) => p.period_end).sort();
  return `liquidaciones-${starts[0]}_${ends[ends.length - 1]}.xlsx`;
}
