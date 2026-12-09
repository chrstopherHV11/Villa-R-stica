-- =====================================================================
-- Villa Rústica · Migración 04 · Catálogo y precios en el servidor
-- ---------------------------------------------------------------------
-- NO SE HA EJECUTADO. Revísala y ejecútala en el SQL Editor de Supabase,
-- después de la 03. Todo va en una transacción: si algo falla, no se aplica nada.
-- Se puede volver a ejecutar: la semilla no pisa precios ya editados.
--
-- Qué hace:
--   1. Tabla productos: cafés, leches, toppings y panes, con precio, agotado y activo.
--      Cualquiera la lee (página, tablets); solo el administrador la cambia.
--   2. crear_pedido_cafe y crear_pedido_pan (misma firma que antes) ya no confían en el
--      total que manda el navegador: calculan cada importe con productos y rechazan lo
--      agotado o fuera del menú.
--   3. Tiempo real en productos, para que un cambio de precio o agotado llegue al instante.
--
-- Precios de la semilla:
--   · Panes: los de la app de pedidos de pan (catálogo de la página).
--   · Cafés, leches y toppings: SIN precio (null), porque todavía no están definidos.
--     Mientras falte alguno, los pedidos de café de la web se guardan con total null
--     (como hoy). Ponlos en la comandera → Administración → Menú y precios.
--   · "Sin leche" (leche = 'sin') no es producto: siempre cuesta $0.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Catálogo
-- ---------------------------------------------------------------------
create table if not exists public.productos (
  tipo text not null check (tipo in ('cafe', 'leche', 'topping', 'pan')),
  clave text not null,                     -- id que usan la página y la comandera (latte, avena, baguette…)
  nombre text not null,
  etiqueta text,                           -- leches: "leche de avena"
  precio numeric(10,2) check (precio is null or precio >= 0),                 -- café, leche y topping
  precio_pieza numeric(10,2) check (precio_pieza is null or precio_pieza >= 0),   -- pan
  precio_docena numeric(10,2) check (precio_docena is null or precio_docena >= 0), -- pan
  agotado boolean not null default false,
  activo boolean not null default true,    -- false = ya no está en el menú (se conserva para el historial)
  orden int not null default 0,
  actualizado_en timestamptz not null default now(),
  primary key (tipo, clave)
);
alter table public.productos enable row level security;
drop policy if exists "productos: todos leen" on public.productos;
create policy "productos: todos leen" on public.productos for select using (true);
drop policy if exists "productos: admin crea" on public.productos;
create policy "productos: admin crea" on public.productos for insert with check (public.es_admin());
drop policy if exists "productos: admin cambia" on public.productos;
create policy "productos: admin cambia" on public.productos for update using (public.es_admin()) with check (public.es_admin());
drop policy if exists "productos: admin borra" on public.productos;
create policy "productos: admin borra" on public.productos for delete using (public.es_admin());
grant select on public.productos to anon, authenticated;
drop trigger if exists productos_actualizado on public.productos;
create trigger productos_actualizado before update on public.productos
  for each row execute function public.tocar_actualizado();

-- Semilla: no pisa lo que ya exista (volver a correr la migración es seguro).
insert into public.productos (tipo, clave, nombre, etiqueta, precio, orden) values
  ('cafe', 'espresso',   'Espresso',   null, null, 1),
  ('cafe', 'americano',  'Americano',  null, null, 2),
  ('cafe', 'cappuccino', 'Cappuccino', null, null, 3),
  ('cafe', 'flat',       'Flat white', null, null, 4),
  ('cafe', 'latte',      'Latte',      null, null, 5),
  ('leche', 'entera',       'Entera',       'leche entera',       null, 1),
  ('leche', 'deslactosada', 'Deslactosada', 'leche deslactosada', null, 2),
  ('leche', 'almendra',     'Almendra',     'leche de almendra',  null, 3),
  ('leche', 'avena',        'Avena',        'leche de avena',     null, 4),
  ('topping', 'vainilla',   'Vainilla',   null, null, 1),
  ('topping', 'lavanda',    'Lavanda',    null, null, 2),
  ('topping', 'piloncillo', 'Piloncillo', null, null, 3)
on conflict (tipo, clave) do nothing;

insert into public.productos (tipo, clave, nombre, precio_pieza, precio_docena, orden) values
  ('pan', 'baguette',   'Baguette',                  60,  700,  1),
  ('pan', 'baguetteFr', 'Baguette estándar francés', 140, 1599, 2),
  ('pan', 'campesino',  'Campesino',                 150, 1759, 3),
  ('pan', 'barra',      'Barra artesana',            90,  999,  4),
  ('pan', 'centeno',    'Pan de centeno',            99,  1099, 5)
on conflict (tipo, clave) do nothing;

-- ---------------------------------------------------------------------
-- 2. Pedidos de café con precios del servidor (misma firma que la 03)
-- ---------------------------------------------------------------------
create or replace function public.crear_pedido_cafe(p_nombre text, p_telefono text, p_items jsonb, p_total numeric, p_hora timestamptz)
returns table (id uuid, hora_asignada timestamptz) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  zona constant text := 'America/Hermosillo';
  paso constant interval := interval '2 minutes';
  v_uid uuid := auth.uid(); v_hora timestamptz; v_local timestamp; v_cierre timestamptz;
  v_tel text := regexp_replace(coalesce(p_telefono, ''), '[^0-9+]', '', 'g');
  v_id uuid;
  v_items jsonb := '[]'::jsonb;
  v_total numeric := 0;
  v_sin_precio boolean := false;
  it jsonb;
  pc record; pl record; pt record;
  v_q int;
  v_unit numeric;
  v_top text;
  v_leche text;
begin
  if v_uid is null then raise exception 'Debes iniciar sesión para hacer tu pedido.'; end if;
  if coalesce(trim(p_nombre), '') = '' then raise exception 'Escribe tu nombre.'; end if;
  if length(regexp_replace(v_tel, '[^0-9]', '', 'g')) < 10 then raise exception 'Escribe un celular válido (10 dígitos).'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Tu pedido está vacío.'; end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'El pedido tiene demasiados productos.'; end if;
  -- Precios del servidor (tabla productos): se ignora p_total y se recalcula el precio de cada café.
  -- Si algún café, leche o topping no tiene precio todavía, el total queda en null (como antes).
  for it in select value from jsonb_array_elements(p_items) loop
    if coalesce(it ->> 'cantidad', '1') !~ '^[0-9]{1,2}$' or coalesce((it ->> 'cantidad')::int, 1) not between 1 and 20 then
      raise exception 'La cantidad de un café no es válida.'; end if;
    v_q := coalesce((it ->> 'cantidad')::int, 1);
    select p.nombre, p.precio, p.agotado, p.activo into pc from public.productos p where p.tipo = 'cafe' and p.clave = (it ->> 'cafe');
    if not found or not pc.activo then raise exception 'Uno de los cafés ya no está en el menú. Actualiza la página.'; end if;
    if pc.agotado then raise exception 'Por hoy no hay %.', pc.nombre; end if;
    v_unit := pc.precio;
    if pc.precio is null then v_sin_precio := true; end if;
    v_leche := coalesce(nullif(it ->> 'leche', ''), 'entera');
    if v_leche <> 'sin' then                 -- "sin leche" no es producto: cuesta $0
      select p.nombre, p.etiqueta, p.precio, p.agotado, p.activo into pl from public.productos p where p.tipo = 'leche' and p.clave = v_leche;
      if not found or not pl.activo then raise exception 'Esa leche ya no está en el menú. Actualiza la página.'; end if;
      if pl.agotado then raise exception 'Por hoy no hay %.', lower(coalesce(pl.etiqueta, pl.nombre)); end if;
      if pl.precio is null then v_sin_precio := true; else v_unit := v_unit + pl.precio; end if;
    end if;
    for v_top in select jsonb_array_elements_text(coalesce(it -> 'toppings', '[]'::jsonb)) loop
      select p.nombre, p.precio, p.agotado, p.activo into pt from public.productos p where p.tipo = 'topping' and p.clave = v_top;
      if not found or not pt.activo then raise exception 'Uno de los toppings ya no está en el menú. Actualiza la página.'; end if;
      if pt.agotado then raise exception 'Por hoy no hay topping de %.', lower(pt.nombre); end if;
      if pt.precio is null then v_sin_precio := true; else v_unit := v_unit + pt.precio; end if;
    end loop;
    if v_sin_precio then v_unit := null; end if;
    v_items := v_items || jsonb_build_array(it || jsonb_build_object('precio', v_unit));   -- solo se reescribe el precio
    v_total := v_total + coalesce(v_unit, 0) * v_q;
  end loop;
  if v_sin_precio then v_total := null; end if;
  if p_hora is null then raise exception 'Elige la hora para recoger.'; end if;
  v_hora := date_trunc('minute', p_hora);
  if v_hora < now() - interval '2 minutes' then raise exception 'Esa hora ya pasó. Elige otra.'; end if;
  if v_hora < now() then v_hora := date_trunc('minute', now()) + interval '1 minute'; end if;
  if v_hora > now() + interval '7 days' then raise exception 'Solo se aceptan pedidos con hasta 7 días de anticipación.'; end if;
  v_local := v_hora at time zone zona;
  if extract(isodow from v_local) = 7 then raise exception 'Los domingos la cafetería está cerrada.'; end if;
  if v_local::time < time '08:00' or v_local::time >= time '17:00' then raise exception 'El horario para recoger es de 8:00 a 17:00.'; end if;
  if (select count(*) from public.pedidos_cafe pc where pc.user_id = v_uid and pc.estado = 'pendiente') >= 5 then
    raise exception 'Ya tienes 5 pedidos pendientes. Espera a que los confirmen.'; end if;
  perform pg_advisory_xact_lock(hashtext('pedidos_cafe_horas'));
  while exists (select 1 from public.pedidos_cafe pc where pc.hora_asignada = v_hora and pc.estado in ('pendiente', 'aceptado', 'listo', 'espera')) loop
    v_hora := v_hora + paso; end loop;
  v_cierre := ((v_local::date + time '17:00') at time zone zona);
  if v_hora >= v_cierre then raise exception 'Ya no hay horas libres ese día. Elige otra hora u otro día.'; end if;
  insert into public.pedidos_cafe (user_id, nombre, telefono, items, total, hora_solicitada, hora_asignada)
  values (v_uid, trim(p_nombre), v_tel, v_items, v_total, date_trunc('minute', p_hora), v_hora)
  returning pedidos_cafe.id into v_id;
  return query select v_id, v_hora;
end; $$;
revoke execute on function public.crear_pedido_cafe(text, text, jsonb, numeric, timestamptz) from anon;

-- ---------------------------------------------------------------------
-- 3. Pedidos de pan con precios del servidor (misma firma que la 03)
-- ---------------------------------------------------------------------
create or replace function public.crear_pedido_pan(
  p_tipo text, p_nombre text, p_telefono text, p_items jsonb, p_entrega text,
  p_codigo_postal text, p_ciudad text, p_direccion text, p_fecha date, p_hora text, p_subtotal numeric)
returns table (id uuid, comision numeric, total numeric)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  zona constant text := 'America/Hermosillo';
  msg_canasta constant text := 'En Mexicali la Canasta se entrega en puntos de entrega (próximamente). Elige pick up.';
  v_uid uuid := auth.uid();
  v_tel text := regexp_replace(coalesce(p_telefono, ''), '[^0-9+]', '', 'g');
  v_cp text := nullif(trim(coalesce(p_codigo_postal, '')), '');
  v_hora text := nullif(trim(coalesce(p_hora, '')), '');
  v_hoy date := (now() at time zone zona)::date;
  v_email text;
  v_piezas int;
  v_dow int;
  v_ciudad text;
  v_comision numeric := 0;
  v_subtotal numeric := 0;
  v_items jsonb := '[]'::jsonb;
  it jsonb;
  pr record;
  v_q int;
  v_imp numeric;
  v_id uuid;
  r record;
begin
  if v_uid is null then raise exception 'Debes iniciar sesión para hacer tu pedido.'; end if;
  select u.email into v_email from auth.users u where u.id = v_uid;
  if p_tipo is null or p_tipo not in ('restaurante', 'canasta') then raise exception 'Tipo de pedido no válido.'; end if;
  if coalesce(trim(p_nombre), '') = '' then raise exception 'Escribe tu nombre o el de tu negocio.'; end if;
  if v_tel <> '' and length(regexp_replace(v_tel, '[^0-9]', '', 'g')) < 10 then raise exception 'Escribe un celular válido (10 dígitos) o déjalo vacío.'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Tu pedido está vacío.'; end if;
  if jsonb_array_length(p_items) > 40 then raise exception 'El pedido tiene demasiados productos.'; end if;
  if exists (select 1 from jsonb_array_elements(p_items) i
             where coalesce(i ->> 'cantidad', '') !~ '^[0-9]{1,4}$' or (i ->> 'cantidad')::int = 0) then
    raise exception 'Hay un pan con cantidad no válida.'; end if;
  select coalesce(sum((i ->> 'cantidad')::int), 0) into v_piezas from jsonb_array_elements(p_items) i;
  if p_tipo = 'restaurante' and v_piezas < 12 then raise exception 'El pedido para restaurante es de mínimo 12 piezas.'; end if;
  if p_tipo = 'canasta' and (v_piezas < 1 or v_piezas > 12) then raise exception 'La Canasta es de 1 a 12 piezas.'; end if;
  -- Precios del servidor (tabla productos): se ignora p_subtotal y se recalcula cada importe.
  for it in select value from jsonb_array_elements(p_items) loop
    select p.nombre, p.precio_pieza, p.precio_docena, p.agotado, p.activo into pr
      from public.productos p where p.tipo = 'pan' and p.clave = (it ->> 'pan');
    if not found or not pr.activo then raise exception 'Uno de los panes ya no está en el menú. Actualiza la página.'; end if;
    if pr.agotado then raise exception 'Por hoy no hay %.', pr.nombre; end if;
    if pr.precio_pieza is null or pr.precio_docena is null then raise exception '% todavía no tiene precio.', pr.nombre; end if;
    v_q := (it ->> 'cantidad')::int;
    v_imp := floor(v_q / 12) * pr.precio_docena + (v_q % 12) * pr.precio_pieza;   -- docena automática
    v_subtotal := v_subtotal + v_imp;
    v_items := v_items || jsonb_build_array(it || jsonb_build_object('importe', v_imp));   -- solo se reescribe el importe
  end loop;
  if p_entrega is null or p_entrega not in ('domicilio', 'pickup') then raise exception 'Elige entrega a domicilio o pick up.'; end if;
  if p_fecha is null or p_fecha < v_hoy + 2 then raise exception 'Los pedidos se hacen con 2 días de anticipación.'; end if;
  if p_fecha > v_hoy + 60 then raise exception 'Elige una fecha más cercana.'; end if;
  v_dow := extract(isodow from p_fecha);

  if p_entrega = 'pickup' then
    if v_dow = 7 then raise exception 'Los domingos no hay pick up.'; end if;
    if v_hora is not null then
      if v_hora !~ '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' then raise exception 'La hora de pick up no es válida.'; end if;
      if v_hora::time < time '10:00' or v_hora::time > time '17:00' then raise exception 'El pick up es de 10:00 a 17:00.'; end if;
    end if;
    v_ciudad := nullif(trim(coalesce(p_ciudad, '')), '');
  else
    if v_cp is not null then
      select * into r from public.calcular_comision(v_cp, v_subtotal);
      if r is null or not r.disponible then raise exception 'No entregamos en ese código postal. Elige pick up.'; end if;
      v_ciudad := r.ciudad;
      if p_tipo = 'canasta' then v_comision := coalesce(r.comision, 0); end if;  -- restaurante: envío gratis
    elsif coalesce(p_ciudad, '') ilike '%mexicali%' then
      if p_tipo = 'canasta' then raise exception '%', msg_canasta; end if;
      v_ciudad := 'Mexicali';                                                    -- restaurante de Mexicali sin código postal
    else
      raise exception 'Escribe tu código postal para la entrega a domicilio.';
    end if;
    if v_ciudad ilike '%mexicali%' and p_tipo = 'canasta' then raise exception '%', msg_canasta; end if;
    if v_ciudad ilike '%mexicali%' and v_dow not in (1, 4) then raise exception 'En Mexicali entregamos lunes y jueves.'; end if;
    if v_ciudad ilike '%san luis%' and v_dow not in (2, 5) then raise exception 'En San Luis entregamos martes y viernes.'; end if;
  end if;

  if (select count(*) from public.pedidos_pan pp where pp.user_id = v_uid and pp.estado = 'pendiente') >= 5 then
    raise exception 'Ya tienes 5 pedidos pendientes. Espera a que los confirmen.'; end if;

  insert into public.pedidos_pan (user_id, origen, tipo, nombre, telefono, email, items, entrega, ciudad, codigo_postal,
                                  direccion, fecha, hora, subtotal, comision, total)
  values (v_uid, 'web', p_tipo, trim(p_nombre), v_tel, v_email, v_items, p_entrega, v_ciudad, v_cp,
          coalesce(trim(p_direccion), ''), p_fecha, v_hora, v_subtotal, v_comision, v_subtotal + v_comision)
  returning pedidos_pan.id into v_id;
  return query select v_id, v_comision, v_subtotal + v_comision;
end; $$;
revoke execute on function public.crear_pedido_pan(text, text, text, jsonb, text, text, text, text, date, text, numeric) from anon;
grant execute on function public.crear_pedido_pan(text, text, text, jsonb, text, text, text, text, date, text, numeric) to authenticated;

-- ---------------------------------------------------------------------
-- 4. Tiempo real
-- ---------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'productos') then
    alter publication supabase_realtime add table public.productos;
  end if;
end $$;

commit;
