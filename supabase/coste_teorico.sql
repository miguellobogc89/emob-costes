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
