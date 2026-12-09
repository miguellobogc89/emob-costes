-- =====================================================================
--  eMob · Coste teórico (módulo aparte)
--  Reproduce y mejora el Excel «SUMMARY MONTHLY ENERGY COST»: coste estimado
--  a partir de la energía de evOS y los contratos de cada CUPS, sin facturas.
--  Todo lo de este módulo empieza por teo_ y no toca las tablas de facturas.
--
--  Fase 1: datos base (contratos, peajes, calendario, festivos, revenue share,
--  parámetros) y energía de evOS por hora.
--
--  Pegar entero en Supabase > SQL Editor > Run, después de esquema.sql.
--  Se puede volver a ejecutar sin perder datos.
-- =====================================================================
set statement_timeout = '5min';
set check_function_bodies = off;

-- ---------------------------------------------------------------- contratos por CUPS
-- Lo que en el Excel es la hoja «MASTER CUPS»: tarifa, potencias contratadas y precios.
create table if not exists public.teo_contratos (
  cups20        text primary key,
  cups          text,
  tarifa        text,
  fecha_inicio  date,
  fecha_fin     date,
  tension_v     numeric,
  pot_p1 numeric, pot_p2 numeric, pot_p3 numeric, pot_p4 numeric, pot_p5 numeric, pot_p6 numeric,   -- kW contratados
  pe_p1  numeric, pe_p2  numeric, pe_p3  numeric, pe_p4  numeric, pe_p5  numeric, pe_p6  numeric,   -- precio energía €/kWh
  tp_p1  numeric, tp_p2  numeric, tp_p3  numeric, tp_p4  numeric, tp_p5  numeric, tp_p6  numeric,   -- término potencia €/kW·año (informativo)
  comentario    text,
  fuente        text,
  cargado       timestamptz not null default now()
);

-- ---------------------------------------------------------------- peajes y cargos
-- Peajes + cargos por tarifa y periodo. concepto = 'potencia' (€/kW·año).
create table if not exists public.teo_peajes (
  tarifa   text not null,
  concepto text not null,
  periodo  int  not null check (periodo between 1 and 6),
  valor    numeric not null,
  fuente   text,
  primary key (tarifa, concepto, periodo)
);

-- ---------------------------------------------------------------- calendario de periodos
-- Periodo (1–6) de cada hora de un día laborable, por zona y mes.
-- Sábados, domingos y festivos nacionales: P6 en todas las zonas.
-- Zonas: peninsula, baleares, canarias, ceuta, melilla (por código postal).
create table if not exists public.teo_calendario (
  zona    text not null,
  mes     int  not null check (mes between 1 and 12),
  hora    int  not null check (hora between 0 and 23),
  periodo int  not null check (periodo between 1 and 6),
  primary key (zona, mes, hora)
);

-- Festivos nacionales que cuentan como P6 (Circular CNMC 3/2020: de fecha fija y no sustituibles).
create table if not exists public.teo_festivos (
  fecha  date primary key,
  nombre text
);
insert into public.teo_festivos (fecha, nombre) values
  ('2025-01-01', 'Año Nuevo'), ('2025-01-06', 'Reyes'), ('2025-05-01', 'Día del Trabajador'), ('2025-08-15', 'Asunción'),
  ('2025-10-12', 'Fiesta Nacional'), ('2025-11-01', 'Todos los Santos'), ('2025-12-06', 'Constitución'),
  ('2025-12-08', 'Inmaculada'), ('2025-12-25', 'Navidad'),
  ('2026-01-01', 'Año Nuevo'), ('2026-01-06', 'Reyes'), ('2026-05-01', 'Día del Trabajador'), ('2026-08-15', 'Asunción'),
  ('2026-10-12', 'Fiesta Nacional'), ('2026-11-01', 'Todos los Santos'), ('2026-12-06', 'Constitución'),
  ('2026-12-08', 'Inmaculada'), ('2026-12-25', 'Navidad'),
  ('2027-01-01', 'Año Nuevo'), ('2027-01-06', 'Reyes'), ('2027-05-01', 'Día del Trabajador'), ('2027-08-15', 'Asunción'),
  ('2027-10-12', 'Fiesta Nacional'), ('2027-11-01', 'Todos los Santos'), ('2027-12-06', 'Constitución'),
  ('2027-12-08', 'Inmaculada'), ('2027-12-25', 'Navidad')
on conflict (fecha) do nothing;

-- ---------------------------------------------------------------- revenue share
-- % de revenue share por nº de serie (export de Salesforce, hoja «CUPs XC v3» del Excel).
create table if not exists public.teo_rs (
  numero_serie text primary key,
  producto     text,      -- NNSS, CPO, O&M…
  rs_pct       numeric,   -- en %, p. ej. 5 = 5 %
  estado       text,
  cups         text,
  fuente       text
);

-- ---------------------------------------------------------------- parámetros
-- Supuestos del cálculo, a la vista y editables por un administrador.
create table if not exists public.teo_parametros (
  clave       text primary key,
  valor       numeric,
  descripcion text
);
insert into public.teo_parametros (clave, valor, descripcion) values
  ('pe_defecto_p1', 0.3427, 'Precio de energía por defecto P1 (€/kWh) si el CUPS no tiene contrato. Valor del Excel'),
  ('pe_defecto_p2', 0.2787, 'Precio de energía por defecto P2 (€/kWh). Valor del Excel'),
  ('pe_defecto_p3', 0.2014, 'Precio de energía por defecto P3 (€/kWh). Valor del Excel'),
  ('pe_defecto_p4', 0.1775, 'Precio de energía por defecto P4 (€/kWh). Valor del Excel'),
  ('pe_defecto_p5', 0.1607, 'Precio de energía por defecto P5 (€/kWh). Valor del Excel'),
  ('pe_defecto_p6', 0.1676, 'Precio de energía por defecto P6 (€/kWh). Valor del Excel'),
  ('autoconsumo_w', 50, 'Consumo propio supuesto de cada cargador (W, las 24 horas). Valor del Excel'),
  ('bono_social_dia', 0.006282, 'Financiación del bono social por CUPS y día (€). Valor del Excel'),
  ('alquiler_3td', 13, 'Alquiler de equipo de medida al mes por CUPS 3.0TD(VE) (€). Valor del Excel'),
  ('alquiler_6td', 45, 'Alquiler de equipo de medida al mes por CUPS 6.xTD(VE) (€). Valor del Excel')
on conflict (clave) do nothing;

-- ---------------------------------------------------------------- evOS por hora
-- kWh de cada punto de evOS por mes, tipo de día (L laborable · F sábado, domingo o festivo) y hora.
--   kwh_ini: toda la sesión en la hora de inicio (como el Excel)
--   kwh_rep: la energía repartida a partes iguales entre las horas que dura la carga
-- El mes es el de inicio de la sesión, igual que en evos_agg. Se borra con su fichero.
create table if not exists public.teo_evos_horas (
  lote_id  bigint not null references public.evos_lotes(id) on delete cascade,
  anio     int, mes int,
  punto    text,
  serial   text,
  cp       text,
  dia_tipo char(1) not null check (dia_tipo in ('L', 'F')),
  kwh_ini  float8[] not null,
  kwh_rep  float8[] not null
);
create index if not exists teo_evos_horas_mes_idx  on public.teo_evos_horas (anio, mes);
create index if not exists teo_evos_horas_lote_idx on public.teo_evos_horas (lote_id);

-- ---------------------------------------------------------------- acceso
alter table public.teo_contratos  enable row level security;
alter table public.teo_peajes     enable row level security;
alter table public.teo_calendario enable row level security;
alter table public.teo_festivos   enable row level security;
alter table public.teo_rs         enable row level security;
alter table public.teo_parametros enable row level security;
alter table public.teo_evos_horas enable row level security;
do $$
declare t text;
begin
  foreach t in array array['teo_contratos', 'teo_peajes', 'teo_calendario', 'teo_festivos', 'teo_rs', 'teo_parametros'] loop
    execute format('drop policy if exists %I on public.%I', t || '_leer', t);
    execute format('drop policy if exists %I on public.%I', t || '_admin', t);
    execute format('create policy %I on public.%I for select to authenticated using (true)', t || '_leer', t);
    execute format('create policy %I on public.%I for all to authenticated using (public.es_admin()) with check (public.es_admin())', t || '_admin', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;
drop policy if exists teo_eh_leer on public.teo_evos_horas;
drop policy if exists teo_eh_ins  on public.teo_evos_horas;
create policy teo_eh_leer on public.teo_evos_horas for select to authenticated using (true);
create policy teo_eh_ins  on public.teo_evos_horas for insert to authenticated with check (true);
revoke all on public.teo_evos_horas from anon;
grant select, insert on public.teo_evos_horas to authenticated;

-- ---------------------------------------------------------------- funciones
-- Zona tarifaria según el código postal
create or replace function public.teo_zona(p_cp text)
returns text language sql immutable as $$
  select case left(coalesce(p_cp, ''), 2)
           when '07' then 'baleares' when '35' then 'canarias' when '38' then 'canarias'
           when '51' then 'ceuta' when '52' then 'melilla' else 'peninsula' end;
$$;

-- Qué hay cargado y qué cubre (tarjeta de «Cargar datos»)
create or replace function public.teo_estado()
returns jsonb language sql stable security definer set search_path = public as $$
  with nnss as (
    select distinct public._cups20(cups) cups20 from public.puntos_recarga
    where lower(btrim(business_model)) = 'public infra' and upper(btrim(tipologia)) = 'NNSS' and public._cups20(cups) is not null),
  horas as (select anio, mes, sum(k) kwh
            from public.teo_evos_horas, lateral (select sum(v) k from unnest(kwh_rep) v) s group by 1, 2),
  agg as (select anio, mes, sum(kwh) kwh from public.evos_agg group by 1, 2)
  select jsonb_build_object(
    'contratos',   (select count(*) from public.teo_contratos),
    'con_precio',  (select count(*) from public.teo_contratos where coalesce(pe_p1, 0) > 0),
    'peajes',      (select count(*) from public.teo_peajes),
    'calendario',  (select coalesce(jsonb_agg(distinct zona), '[]') from public.teo_calendario),
    'festivos',    (select count(*) from public.teo_festivos),
    'rs',          (select count(*) from public.teo_rs),
    'nnss_cups',   (select count(*) from nnss),
    'nnss_con_contrato',        (select count(*) from nnss where cups20 in (select cups20 from public.teo_contratos)),
    'nnss_sin_contrato_con_factura', (select count(*) from nnss where cups20 not in (select cups20 from public.teo_contratos)
                                                                and cups20 in (select cups20 from public.cups)),
    'nnss_sin_nada',            (select count(*) from nnss where cups20 not in (select cups20 from public.teo_contratos)
                                                                and cups20 not in (select cups20 from public.cups)),
    'tarifa_distinta',          (select count(*) from public.teo_contratos t join public.cups c using (cups20)
                                 where c.tarifa is not null and t.tarifa is not null
                                   and replace(upper(c.tarifa), '.', '') not like replace(upper(t.tarifa), '.', '') || '%'
                                   and replace(upper(t.tarifa), '.', '') not like replace(upper(c.tarifa), '.', '') || '%'),
    'meses', (select coalesce(jsonb_agg(jsonb_build_object('anio', a.anio, 'mes', a.mes, 'kwh_evos', round(a.kwh, 1),
                                                           'kwh_horas', round(coalesce(h.kwh, 0)::numeric, 1)) order by a.anio desc, a.mes desc), '[]')
              from agg a left join horas h using (anio, mes))
  );
$$;

-- Control de un mes: energía de evOS por periodo (los dos métodos) y cobertura de contratos.
-- Sirve para comprobar la fase 1 contra el Excel antes de calcular costes.
create or replace function public.teo_control_mes(p_anio int, p_mes int)
returns jsonb language sql stable security definer set search_path = public as $$
  with
  nnss as (select distinct numero_serie from public.puntos_recarga
           where lower(btrim(business_model)) = 'public infra' and upper(btrim(tipologia)) = 'NNSS'),
  h as (select th.punto, th.dia_tipo, public.teo_zona(th.cp) zona, th.kwh_ini, th.kwh_rep
        from public.teo_evos_horas th where th.anio = p_anio and th.mes = p_mes),
  u as (select h.punto, h.zona, h.dia_tipo, (x.i - 1)::int hora, x.ini, x.rep
        from h cross join lateral unnest(h.kwh_ini, h.kwh_rep) with ordinality as x(ini, rep, i)),
  p as (select u.*, case when c.periodo is null then null when u.dia_tipo = 'F' then 6 else c.periodo end periodo
        from u left join public.teo_calendario c on c.zona = u.zona and c.mes = p_mes and c.hora = u.hora),
  pc as (select p.*, e.cups20, (n.numero_serie is not null) es_nnss, (t.cups20 is not null and coalesce(t.pe_p1, 0) > 0) con_contrato
         from p left join public.evos_cups e on e.punto = p.punto
         left join nnss n on n.numero_serie = e.serial_cruce
         left join public.teo_contratos t on t.cups20 = e.cups20)
  select jsonb_build_object(
    'anio', p_anio, 'mes', p_mes,
    'kwh_evos', (select round(coalesce(sum(kwh), 0), 1) from public.evos_agg where anio = p_anio and mes = p_mes),
    'kwh_horas', (select round(coalesce(sum(rep), 0)::numeric, 1) from pc),
    'periodos', (select coalesce(jsonb_agg(jsonb_build_object('periodo', periodo, 'kwh_inicio', round(ini::numeric, 1), 'kwh_repartido', round(rep::numeric, 1)) order by periodo nulls last), '[]')
                 from (select periodo, sum(ini) ini, sum(rep) rep from pc group by periodo) s),
    'zonas', (select coalesce(jsonb_agg(jsonb_build_object('zona', zona, 'kwh', round(rep::numeric, 1), 'con_calendario', cal) order by rep desc), '[]')
              from (select zona, sum(rep) rep, bool_or(periodo is not null) cal from pc group by zona) s),
    'nnss_kwh',              (select round(coalesce(sum(rep), 0)::numeric, 1) from pc where es_nnss),
    'nnss_kwh_con_contrato', (select round(coalesce(sum(rep), 0)::numeric, 1) from pc where es_nnss and con_contrato),
    'nnss_kwh_sin_cups',     (select round(coalesce(sum(rep), 0)::numeric, 1) from pc where es_nnss and cups20 is null),
    'no_nnss_kwh',           (select round(coalesce(sum(rep), 0)::numeric, 1) from pc where not es_nnss)
  );
$$;

grant execute on function public.teo_zona(text), public.teo_estado(), public.teo_control_mes(int, int) to authenticated;
revoke execute on function public.teo_estado(), public.teo_control_mes(int, int) from anon, public;

-- =====================================================================
--  Fase 2: réplica exacta del mensual del Excel (2026-11.xlsm, hoja SUMMARY)
--  Mismas fuentes y mismas reglas, aunque algunas sean discutibles; ver el
--  análisis del Excel. Las mejoras irán aparte, sin tocar esta réplica.
-- =====================================================================
alter table public.teo_rs add column if not exists cups20 text;           -- LEFT(CUPS, 20), como la columna W de «CUPs XC v3»
alter table public.teo_evos_horas add column if not exists kwh_ini_100 float8[];  -- kWh por hora de inicio de las sesiones con potencia nominal ≥ 100 kW

-- Viernes Santo: el Excel lo trata como festivo (la Circular 3/2020 no, por no tener fecha fija)
insert into public.teo_festivos (fecha, nombre) values
  ('2025-04-18', 'Viernes Santo (como en el Excel)'), ('2026-04-03', 'Viernes Santo (como en el Excel)'),
  ('2027-03-26', 'Viernes Santo (como en el Excel)')
on conflict (fecha) do nothing;

insert into public.teo_parametros (clave, valor, descripcion) values
  ('bono_social_filas', 2206, 'Filas a las que el Excel aplica el bono social (rango fijo E4:E2209 de la hoja de potencia, incluidas filas vacías)'),
  ('venta_dia_menor100',   0.43,  'Precio de venta por kWh de día (7–23 h) si la potencia nominal es < 100 kW. Valor del Excel'),
  ('venta_dia_100',        0.55,  'Precio de venta por kWh de día (7–23 h) si la potencia nominal es ≥ 100 kW. Valor del Excel'),
  ('venta_noche_menor100', 0.366, 'Precio de venta por kWh de noche si la potencia nominal es < 100 kW. Valor del Excel'),
  ('venta_noche_100',      0.468, 'Precio de venta por kWh de noche si la potencia nominal es ≥ 100 kW. Valor del Excel'),
  ('peaje_pot_defecto_p1', 2.56, 'Peaje + cargo de potencia P1 (€/kW·año) si la tarifa no está en la tabla. Valor del Excel'),
  ('peaje_pot_defecto_p2', 2.5,  'Peaje + cargo de potencia P2 por defecto. Valor del Excel'),
  ('peaje_pot_defecto_p3', 0.66, 'Peaje + cargo de potencia P3 por defecto. Valor del Excel'),
  ('peaje_pot_defecto_p4', 0.57, 'Peaje + cargo de potencia P4 por defecto. Valor del Excel'),
  ('peaje_pot_defecto_p5', 0.34, 'Peaje + cargo de potencia P5 por defecto. Valor del Excel'),
  ('peaje_pot_defecto_p6', 0.34, 'Peaje + cargo de potencia P6 por defecto. Valor del Excel')
on conflict (clave) do nothing;

-- Las líneas del SUMMARY mensual del Excel para un mes. Desde el 09/12/2026 los precios y potencias salen de las
-- facturas (teo_precios); el maestro de Flo solo se usa para CUPS sin facturas.
--  Energía: kWh de cada nº de serie por periodo (sesión entera en su hora de inicio; calendario de la península para todo;
--           sábados, domingos y festivos P6) × precio del contrato de su CUPS; si un periodo no tiene precio, el de por defecto.
--  CUPS de cada nº de serie: el de Salesforce («CUPs XC v3»), como el Excel.
--  Potencia: CUPS de los contratos × peajes y cargos de su tarifa / 365 × días del mes.
create or replace function public.teo_replica_mes(p_anio int, p_mes int)
returns jsonb language sql stable security definer set search_path = public as $$
  with
  par as (select
      max(valor) filter (where clave = 'pe_defecto_p1') d1, max(valor) filter (where clave = 'pe_defecto_p2') d2,
      max(valor) filter (where clave = 'pe_defecto_p3') d3, max(valor) filter (where clave = 'pe_defecto_p4') d4,
      max(valor) filter (where clave = 'pe_defecto_p5') d5, max(valor) filter (where clave = 'pe_defecto_p6') d6,
      max(valor) filter (where clave = 'peaje_pot_defecto_p1') q1, max(valor) filter (where clave = 'peaje_pot_defecto_p2') q2,
      max(valor) filter (where clave = 'peaje_pot_defecto_p3') q3, max(valor) filter (where clave = 'peaje_pot_defecto_p4') q4,
      max(valor) filter (where clave = 'peaje_pot_defecto_p5') q5, max(valor) filter (where clave = 'peaje_pot_defecto_p6') q6,
      max(valor) filter (where clave = 'autoconsumo_w') auto_w,
      max(valor) filter (where clave = 'bono_social_dia') bono_dia, max(valor) filter (where clave = 'bono_social_filas') bono_filas,
      max(valor) filter (where clave = 'alquiler_3td') alq3, max(valor) filter (where clave = 'alquiler_6td') alq6,
      max(valor) filter (where clave = 'venta_dia_menor100') vd, max(valor) filter (where clave = 'venta_dia_100') vd100,
      max(valor) filter (where clave = 'venta_noche_menor100') vn, max(valor) filter (where clave = 'venta_noche_100') vn100,
      extract(day from (make_date(p_anio, p_mes, 1) + interval '1 month' - interval '1 day'))::numeric dias
    from public.teo_parametros),
  h as (select th.serial, th.dia_tipo, (x.i - 1)::int hora, x.ini::numeric ini, coalesce(x.alta, 0)::numeric alta
        from public.teo_evos_horas th
        cross join lateral unnest(th.kwh_ini, coalesce(th.kwh_ini_100, array_fill(0::float8, array[24]))) with ordinality as x(ini, alta, i)
        where th.anio = p_anio and th.mes = p_mes),
  hp as (select h.*, case when h.dia_tipo = 'F' then 6 else c.periodo end periodo, (h.hora between 7 and 22) dia
         from h left join public.teo_calendario c on c.zona = 'peninsula' and c.mes = p_mes and c.hora = h.hora),
  ser as (select serial, sum(ini) kwh,
                 sum(ini) filter (where periodo = 1) k1, sum(ini) filter (where periodo = 2) k2, sum(ini) filter (where periodo = 3) k3,
                 sum(ini) filter (where periodo = 4) k4, sum(ini) filter (where periodo = 5) k5, sum(ini) filter (where periodo = 6) k6,
                 sum(case when dia then (ini - alta) * par.vd + alta * par.vd100 else (ini - alta) * par.vn + alta * par.vn100 end) ingresos
          from hp, par group by serial),
  -- precio de energía: el de la factura de ese CUPS y mes; si aún no hay, la última factura anterior;
  -- si el CUPS no tiene facturas, el contrato del maestro de Flo; si tampoco, el precio por defecto
  pre0 as (select s.*, coalesce(r.rs_pct, 0) / 100 rs, r.cups20, fp.anio fa, fp.mes fm,
                  coalesce(nullif(fp.pe_p1, 0), nullif(t.pe_p1, 0)) x1, coalesce(nullif(fp.pe_p2, 0), nullif(t.pe_p2, 0)) x2,
                  coalesce(nullif(fp.pe_p3, 0), nullif(t.pe_p3, 0)) x3, coalesce(nullif(fp.pe_p4, 0), nullif(t.pe_p4, 0)) x4,
                  coalesce(nullif(fp.pe_p5, 0), nullif(t.pe_p5, 0)) x5, coalesce(nullif(fp.pe_p6, 0), nullif(t.pe_p6, 0)) x6,
                  case when fp.cups20 is not null then case when fp.anio = p_anio and fp.mes = p_mes then 'factura' else 'factura_anterior' end
                       when coalesce(t.pe_p1, 0) > 0 then 'maestro' else 'defecto' end origen
           from ser s
           left join public.teo_rs r on r.numero_serie = s.serial
           left join public.teo_contratos t on t.cups20 = r.cups20
           left join lateral (select * from public.teo_precios q where q.cups20 = r.cups20 and (q.anio, q.mes) <= (p_anio, p_mes)
                              order by q.anio desc, q.mes desc limit 1) fp on true),
  pre as (select p0.*, (p0.origen <> 'defecto') con_contrato,
                 case when kwh = 0 then 0 else coalesce(x1, par.d1) end e1, case when kwh = 0 then 0 else coalesce(x2, par.d2) end e2,
                 case when kwh = 0 then 0 else coalesce(x3, par.d3) end e3, case when kwh = 0 then 0 else coalesce(x4, par.d4) end e4,
                 case when kwh = 0 then 0 else coalesce(x5, par.d5) end e5, case when kwh = 0 then 0 else coalesce(x6, par.d6) end e6
          from pre0 p0 cross join par),
  cos as (select pre.*,
                 coalesce(k1, 0) * e1 + coalesce(k2, 0) * e2 + coalesce(k3, 0) * e3 + coalesce(k4, 0) * e4 + coalesce(k5, 0) * e5 + coalesce(k6, 0) * e6 energia,
                 case when kwh = 0 then 0 else (e4 + e5 + e6) / 3 * par.auto_w / 1000 * 24 * par.dias end autoconsumo,
                 rs * ingresos revenue_share
          from pre, par),
  -- potencia: kW y precio de la factura del CUPS (mes o última anterior); sin factura, contrato del maestro × peajes de su tarifa
  pot as (select sum((coalesce(fp.kw_p1, c.pot_p1, 0) * coalesce(nullif(fp.pp_p1, 0), nullif(p1.valor, 0), par.q1)
                    + coalesce(fp.kw_p2, c.pot_p2, 0) * coalesce(nullif(fp.pp_p2, 0), nullif(p2.valor, 0), par.q2)
                    + coalesce(fp.kw_p3, c.pot_p3, 0) * coalesce(nullif(fp.pp_p3, 0), nullif(p3.valor, 0), par.q3)
                    + coalesce(fp.kw_p4, c.pot_p4, 0) * coalesce(nullif(fp.pp_p4, 0), nullif(p4.valor, 0), par.q4)
                    + coalesce(fp.kw_p5, c.pot_p5, 0) * coalesce(nullif(fp.pp_p5, 0), nullif(p5.valor, 0), par.q5)
                    + coalesce(fp.kw_p6, c.pot_p6, 0) * coalesce(nullif(fp.pp_p6, 0), nullif(p6.valor, 0), par.q6))
                    / 365 * par.dias) potencia,
                 sum(case when c.tarifa = '3.0TDVE' then par.alq3 when c.tarifa in ('6.1TDVE', '6.2TD') then par.alq6 else 0 end) alquiler
          from public.teo_contratos c cross join par
          left join lateral (select * from public.teo_precios q where q.cups20 = c.cups20 and (q.anio, q.mes) <= (p_anio, p_mes)
                             order by q.anio desc, q.mes desc limit 1) fp on true
          left join public.teo_peajes p1 on p1.tarifa = c.tarifa and p1.concepto = 'potencia' and p1.periodo = 1
          left join public.teo_peajes p2 on p2.tarifa = c.tarifa and p2.concepto = 'potencia' and p2.periodo = 2
          left join public.teo_peajes p3 on p3.tarifa = c.tarifa and p3.concepto = 'potencia' and p3.periodo = 3
          left join public.teo_peajes p4 on p4.tarifa = c.tarifa and p4.concepto = 'potencia' and p4.periodo = 4
          left join public.teo_peajes p5 on p5.tarifa = c.tarifa and p5.concepto = 'potencia' and p5.periodo = 5
          left join public.teo_peajes p6 on p6.tarifa = c.tarifa and p6.concepto = 'potencia' and p6.periodo = 6
          where c.fecha_inicio is null or c.fecha_inicio <= make_date(p_anio, p_mes, 1) + 31),
  ene as (select coalesce(sum(kwh), 0) total, coalesce(sum(kwh) filter (where upper(cpo) like 'MOE%'), 0) otros
          from public.evos_agg where anio = p_anio and mes = p_mes),
  t as (select coalesce(sum(energia), 0) energia, coalesce(sum(autoconsumo), 0) autoconsumo, coalesce(sum(revenue_share), 0) rs,
               coalesce(sum(ingresos), 0) ingresos, coalesce(sum(kwh), 0) kwh, count(*) series,
               count(*) filter (where not con_contrato) series_sin_precio, coalesce(sum(kwh) filter (where not con_contrato), 0) kwh_sin_precio,
               coalesce(sum(kwh) filter (where origen = 'factura'), 0) kwh_factura, coalesce(sum(kwh) filter (where origen = 'factura_anterior'), 0) kwh_factura_ant,
               coalesce(sum(kwh) filter (where origen = 'maestro'), 0) kwh_maestro
        from cos),
  l as (select t.*, pot.potencia, pot.alquiler, par.bono_filas * par.bono_dia * par.dias bono, ene.total, ene.otros, par.dias
        from t, pot, par, ene)
  select jsonb_build_object(
    'anio', p_anio, 'mes', p_mes, 'dias', l.dias,
    'energia_total', round(l.total, 1), 'energia_cpo', round(l.total - l.otros, 1), 'energia_otros_cpo', round(l.otros, 1),
    'kwh_calculados', round(l.kwh, 1),
    'coste_energia', round(l.energia, 2), 'bono_social', round(l.bono, 2), 'alquiler', round(l.alquiler, 2),
    'autoconsumo', round(l.autoconsumo, 2), 'revenue_share', round(l.rs, 2), 'potencia', round(l.potencia, 2), 'canon_fijo', 0,
    'total_coste_energia', round(l.energia + l.bono + l.alquiler + l.autoconsumo, 2),
    'total_coste_variable', round(l.energia + l.bono + l.alquiler + l.autoconsumo + l.rs, 2),
    'total_coste', round(l.energia + l.bono + l.alquiler + l.autoconsumo + l.rs + l.potencia, 2),
    'ingresos', round(l.ingresos, 2), 'margen', round(l.ingresos - (l.energia + l.bono + l.alquiler + l.autoconsumo + l.rs + l.potencia), 2),
    'series', l.series, 'series_sin_precio', l.series_sin_precio, 'kwh_sin_precio', round(l.kwh_sin_precio, 1),
    'kwh_precio_factura', round(l.kwh_factura, 1), 'kwh_precio_factura_anterior', round(l.kwh_factura_ant, 1), 'kwh_precio_maestro', round(l.kwh_maestro, 1),
    'sin_potencia_nominal', (select count(*) from public.teo_evos_horas where anio = p_anio and mes = p_mes and kwh_ini_100 is null)
  ) from l;
$$;
grant execute on function public.teo_replica_mes(int, int) to authenticated;
revoke execute on function public.teo_replica_mes(int, int) from anon, public;

-- =====================================================================
--  Coste teórico de un año, mes a mes, junto al coste real de las facturas
--  real: importe sin IVA de las facturas repartido por días en su mes de consumo (BT + MT)
--  teorico: teo_replica_mes de los meses con energía por hora; «completo» si cubre toda la energía de evOS del mes
-- =====================================================================
create or replace function public.teo_real_anio(p_anio int)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'mes', g.mes,
           'real_neto', r.neto, 'real_kwh', r.kwh,
           'teorico', case when exists (select 1 from public.teo_evos_horas h where h.anio = p_anio and h.mes = g.mes)
                           then public.teo_replica_mes(p_anio, g.mes) end
         ) order by g.mes), '[]')
  from generate_series(1, 12) g(mes)
  left join (select mes, sum(neto) neto, sum(kwh) kwh from public.cache_prorr where anio = p_anio group by mes) r on r.mes = g.mes;
$$;
grant execute on function public.teo_real_anio(int) to authenticated;
revoke execute on function public.teo_real_anio(int) from anon, public;

-- =====================================================================
--  Precios y potencias reales de cada CUPS y mes, sacados de las facturas
--  (decisión del 09/12/2026: el teórico usa el precio facturado, no el maestro de Flo)
--  Por CUPS y mes de consumo: la factura vigente (sin sustituidas ni excluidas) de emisión más reciente.
--  Precios de energía fuera de 0,01–1,5 €/kWh se descartan (son ceros o datos rotos de la exportación).
-- =====================================================================
create table if not exists public.teo_precios (
  cups20 text not null, anio int not null, mes int not null,
  tarifa text, id_factura text, fecha_emision date, kwh numeric,
  pe_p1 numeric, pe_p2 numeric, pe_p3 numeric, pe_p4 numeric, pe_p5 numeric, pe_p6 numeric,   -- precio energía €/kWh
  kw_p1 numeric, kw_p2 numeric, kw_p3 numeric, kw_p4 numeric, kw_p5 numeric, kw_p6 numeric,   -- potencia contratada kW
  pp_p1 numeric, pp_p2 numeric, pp_p3 numeric, pp_p4 numeric, pp_p5 numeric, pp_p6 numeric,   -- precio potencia €/kW·año
  primary key (cups20, anio, mes)
);
alter table public.teo_precios enable row level security;
drop policy if exists teo_precios_leer on public.teo_precios;
create policy teo_precios_leer on public.teo_precios for select to authenticated using (true);
revoke all on public.teo_precios from anon;
grant select on public.teo_precios to authenticated;

create or replace function public.teo_num(t text) returns numeric language sql immutable as $$
  select case when btrim(t) ~ '^-?[0-9]+([.,][0-9]+)?$' then replace(btrim(t), ',', '.')::numeric end;
$$;

create or replace function public.teo_refrescar_precios()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  delete from public.teo_precios where true;
  insert into public.teo_precios
  with pos as (
    select c.id, array_agg(array_position(c.columnas, u.n) - 1 order by u.o) p
    from public.cabeceras c
    cross join unnest(array['PRECIO ENERGÍA 1','PRECIO ENERGÍA 2','PRECIO ENERGÍA 3','PRECIO ENERGÍA 4','PRECIO ENERGÍA 5','PRECIO ENERGÍA 6',
      'CANTIDAD (KW) POTENCIA CONTRATADA 1','CANTIDAD (KW) POTENCIA CONTRATADA 2','CANTIDAD (KW) POTENCIA CONTRATADA 3',
      'CANTIDAD (KW) POTENCIA CONTRATADA 4','CANTIDAD (KW) POTENCIA CONTRATADA 5','CANTIDAD (KW) POTENCIA CONTRATADA 6',
      'PRECIO POTENCIA CONTRATADA 1','PRECIO POTENCIA CONTRATADA 2','PRECIO POTENCIA CONTRATADA 3',
      'PRECIO POTENCIA CONTRATADA 4','PRECIO POTENCIA CONTRATADA 5','PRECIO POTENCIA CONTRATADA 6']) with ordinality u(n, o)
    where 'PRECIO ENERGÍA 1' = any(c.columnas)
    group by c.id),
  f as (
    select upper(left(f.cups, 20)) cups20, f.tarifa, f.id_factura, f.fecha_emision, f.kwh, f.fecha_desde,
           coalesce(f.fecha_hasta, f.fecha_desde) fecha_hasta,
           (select array_agg(public.teo_num(f.valores ->> x) order by o) from unnest(pos.p) with ordinality v(x, o)) v
    from public.facturas_ok f join pos on pos.id = f.cabecera_id
    where f.estado in ('N', 'R') and f.cups is not null and f.fecha_desde is not null),
  fm as (
    select f.*, extract(year from m)::int anio, extract(month from m)::int mes
    from f cross join lateral generate_series(date_trunc('month', f.fecha_desde), date_trunc('month', f.fecha_hasta), interval '1 month') m
    where f.v[1] between 0.01 and 1.5),
  ult as (
    select distinct on (cups20, anio, mes) * from fm
    order by cups20, anio, mes, fecha_emision desc nulls last, kwh desc nulls last)
  select cups20, anio, mes, tarifa, id_factura, fecha_emision, kwh,
         v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9], v[10], v[11], v[12], v[13], v[14], v[15], v[16], v[17], v[18]
  from ult;
  return (select jsonb_build_object('filas', count(*), 'cups', count(distinct cups20), 'desde', min(make_date(anio, mes, 1)), 'hasta', max(make_date(anio, mes, 1)))
          from public.teo_precios);
end;
$$;
grant execute on function public.teo_refrescar_precios() to authenticated;
revoke execute on function public.teo_refrescar_precios() from anon, public;
