-- =====================================================================
--  ГСД — база данных для связки «приложение пациентки ↔ кабинет врача»
--  Вставьте ВЕСЬ этот файл в Supabase → SQL Editor → New query → Run.
--  Запускать можно повторно: скрипт ничего не сломает.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- Таблицы ----------
create table if not exists public.doctors (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text not null default '',
  clinic      text not null default '',
  specialty   text not null default 'Акушер-гинеколог',
  chat_hours  text not null default 'Пн–Пт, 9:00–17:00',
  created_at  timestamptz not null default now()
);

create table if not exists public.patients (
  id           uuid primary key default gen_random_uuid(),
  doctor_id    uuid not null default auth.uid() references public.doctors(id) on delete cascade,
  user_id      uuid unique references auth.users(id) on delete set null,
  invite_code  text not null unique default upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8)),
  invite_used  boolean not null default false,
  full_name    text not null,  -- только номер вида «№17»; настоящее ФИО хранится на компьютере врача
  birth_date   date,          -- не используется (личные данные на сервер не передаются)
  phone        text,          -- не используется
  clinic       text,          -- не используется
  lmp          date,          -- дата последней менструации
  pdr          date,          -- предполагаемая дата родов
  gdm_date     date,          -- дата установления диагноза ГСД
  w0           numeric(5,1),  -- вес до беременности
  delivered_at date,          -- дата родов
  targets      jsonb,         -- индивидуальные цели {"fMax":5.1,"pMax":6.7,...}
  status       text not null default 'active' check (status in ('active','postpartum','archived')),
  last_seen    timestamptz,
  created_at   timestamptz not null default now()
);
create index if not exists patients_doctor_idx on public.patients(doctor_id);

create table if not exists public.days (
  patient_id  uuid not null references public.patients(id) on delete cascade,
  date        date not null,
  slots       jsonb not null default '{}'::jsonb,  -- {"f":{"g":4.6,"s":117,"di":66,"n":"..."}, "b":{...}, ...}
  weight      numeric(5,1),
  updated_at  timestamptz not null default now(),
  primary key (patient_id, date)
);

create table if not exists public.prescriptions (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid not null references public.patients(id) on delete cascade,
  title       text not null,
  body        text not null default '',
  start_date  date not null default current_date,
  end_date    date,
  status      text not null default 'active' check (status in ('active','done','cancelled')),
  author_id   uuid default auth.uid(),
  author_name text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  ack_at      timestamptz
);
create index if not exists prescriptions_patient_idx on public.prescriptions(patient_id);

create table if not exists public.messages (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid not null references public.patients(id) on delete cascade,
  sender      text not null check (sender in ('patient','doctor')),
  body        text not null check (length(body) between 1 and 4000),
  created_at  timestamptz not null default now(),
  read_at     timestamptz
);
create index if not exists messages_patient_idx on public.messages(patient_id, created_at);

create table if not exists public.consultations (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid not null references public.patients(id) on delete cascade,
  at          timestamptz not null,
  title       text not null default 'Плановая консультация',
  note        text not null default '',
  status      text not null default 'planned' check (status in ('planned','done','cancelled')),
  created_at  timestamptz not null default now()
);
create index if not exists consultations_patient_idx on public.consultations(patient_id, at);

-- «Контур наблюдения»: журнал всех значимых событий
create table if not exists public.events (
  id          bigserial primary key,
  patient_id  uuid not null references public.patients(id) on delete cascade,
  kind        text not null check (kind in ('info','org','check','decision','view','ack')),
  title       text not null,
  details     jsonb,
  actor       text not null default 'system' check (actor in ('patient','doctor','system')),
  actor_id    uuid,
  created_at  timestamptz not null default now()
);
create index if not exists events_patient_idx on public.events(patient_id, created_at desc);

-- ---------- Вспомогательные функции (для правил доступа) ----------
create or replace function public.my_patient_id() returns uuid
language sql stable security definer set search_path = public as
$$ select id from public.patients where user_id = auth.uid() limit 1 $$;

create or replace function public.is_my_patient(pid uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.patients where id = pid and doctor_id = auth.uid()) $$;

create or replace function public.doctor_name() returns text
language sql stable security definer set search_path = public as
$$ select coalesce(nullif(full_name, ''), 'Врач') from public.doctors where id = auth.uid() $$;

-- ---------- Правила доступа (Row Level Security) ----------
alter table public.doctors       enable row level security;
alter table public.patients      enable row level security;
alter table public.days          enable row level security;
alter table public.prescriptions enable row level security;
alter table public.messages      enable row level security;
alter table public.consultations enable row level security;
alter table public.events        enable row level security;

do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public'
    and tablename in ('doctors','patients','days','prescriptions','messages','consultations','events')
  loop execute format('drop policy %I on public.%I', r.policyname, r.tablename); end loop;
end $$;

-- врачи: свой профиль; пациентка видит своего врача
create policy doc_self_select on public.doctors for select using (id = auth.uid()
  or id = (select doctor_id from public.patients where user_id = auth.uid()));
create policy doc_self_insert on public.doctors for insert with check (id = auth.uid());
create policy doc_self_update on public.doctors for update using (id = auth.uid()) with check (id = auth.uid());

-- пациентки: врач — только свои; пациентка — только себя (изменения через функцию update_my_profile)
create policy pat_doc_all on public.patients for all
  using (doctor_id = auth.uid()) with check (doctor_id = auth.uid());
create policy pat_self_select on public.patients for select using (user_id = auth.uid());

-- дневник: пациентка пишет свой, врач читает своих
create policy days_self_all on public.days for all
  using (patient_id = public.my_patient_id()) with check (patient_id = public.my_patient_id());
create policy days_doc_select on public.days for select using (public.is_my_patient(patient_id));

-- назначения: врач ведёт, пациентка только читает (ознакомление — через функцию)
create policy rx_doc_all on public.prescriptions for all
  using (public.is_my_patient(patient_id)) with check (public.is_my_patient(patient_id));
create policy rx_self_select on public.prescriptions for select using (patient_id = public.my_patient_id());

-- сообщения
create policy msg_select on public.messages for select
  using (patient_id = public.my_patient_id() or public.is_my_patient(patient_id));
create policy msg_insert_patient on public.messages for insert
  with check (sender = 'patient' and patient_id = public.my_patient_id());
create policy msg_insert_doctor on public.messages for insert
  with check (sender = 'doctor' and public.is_my_patient(patient_id));

-- консультации
create policy cons_doc_all on public.consultations for all
  using (public.is_my_patient(patient_id)) with check (public.is_my_patient(patient_id));
create policy cons_self_select on public.consultations for select using (patient_id = public.my_patient_id());

-- журнал событий: врач читает и добавляет свои записи; пациентка видит свой
create policy ev_doc_select on public.events for select using (public.is_my_patient(patient_id));
create policy ev_doc_insert on public.events for insert
  with check (public.is_my_patient(patient_id) and actor = 'doctor' and actor_id = auth.uid());
create policy ev_self_select on public.events for select using (patient_id = public.my_patient_id());

-- ---------- Функции для приложения пациентки ----------
-- Привязка к врачу по коду из ссылки/QR
create or replace function public.claim_invite(code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.patients; d public.doctors;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select * into p from public.patients
   where invite_code = upper(trim(code)) and not invite_used and status <> 'archived';
  if not found then raise exception 'Код не найден или уже использован'; end if;
  update public.patients set user_id = null where user_id = auth.uid() and id <> p.id;
  update public.patients set user_id = auth.uid(), invite_used = true, last_seen = now()
   where id = p.id returning * into p;
  select * into d from public.doctors where id = p.doctor_id;
  insert into public.events(patient_id, kind, title, actor, actor_id)
   values (p.id, 'info', 'Пациентка подключила приложение', 'patient', auth.uid());
  return jsonb_build_object('patient', to_jsonb(p) - 'invite_code',
    'doctor', jsonb_build_object('full_name', d.full_name, 'clinic', d.clinic, 'specialty', d.specialty, 'chat_hours', d.chat_hours));
end $$;

-- Пациентка обновляет свой профиль (только разрешённые поля)
create or replace function public.update_my_profile(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare pid uuid := public.my_patient_id();
begin
  if pid is null then raise exception 'Нет привязки к врачу'; end if;
  -- ФИО, дату рождения, телефон и организацию на сервер не записываем (они хранятся у врача и на телефоне)
  update public.patients set
    lmp          = nullif(p->>'lmp', '')::date,
    pdr          = nullif(p->>'pdr', '')::date,
    gdm_date     = nullif(p->>'gdm_date', '')::date,
    w0           = nullif(p->>'w0', '')::numeric,
    delivered_at = nullif(p->>'delivered_at', '')::date,
    status       = case when status = 'archived' then status
                        when nullif(p->>'delivered_at', '') is not null then 'postpartum' else 'active' end,
    last_seen    = now()
  where id = pid;
end $$;

-- Пациентка подтверждает ознакомление с назначением
create or replace function public.ack_prescription(rx uuid) returns void
language plpgsql security definer set search_path = public as $$
declare pid uuid := public.my_patient_id(); t text;
begin
  update public.prescriptions set ack_at = now()
   where id = rx and patient_id = pid and ack_at is null returning title into t;
  if t is not null then
    insert into public.events(patient_id, kind, title, details, actor, actor_id)
    values (pid, 'ack', 'Пациентка ознакомилась с назначением: ' || t, jsonb_build_object('prescription_id', rx), 'patient', auth.uid());
  end if;
end $$;

-- Отметить сообщения прочитанными (кто читает — тот и отмечает чужие сообщения)
create or replace function public.mark_read(pid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if pid = public.my_patient_id() then
    update public.messages set read_at = now() where patient_id = pid and sender = 'doctor' and read_at is null;
  elsif public.is_my_patient(pid) then
    update public.messages set read_at = now() where patient_id = pid and sender = 'patient' and read_at is null;
  end if;
end $$;

-- Врач выдаёт новый код (например, пациентка сменила телефон)
create or replace function public.new_invite(pid uuid) returns text
language plpgsql security definer set search_path = public as $$
declare c text := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
begin
  if not public.is_my_patient(pid) then raise exception 'Нет доступа'; end if;
  update public.patients set invite_code = c, invite_used = false where id = pid;
  insert into public.events(patient_id, kind, title, actor, actor_id)
   values (pid, 'org', 'Выдан новый код подключения', 'doctor', auth.uid());
  return c;
end $$;

revoke all on function public.claim_invite(text), public.update_my_profile(jsonb), public.ack_prescription(uuid),
  public.mark_read(uuid), public.new_invite(uuid) from public, anon;
grant execute on function public.claim_invite(text), public.update_my_profile(jsonb), public.ack_prescription(uuid),
  public.mark_read(uuid), public.new_invite(uuid) to authenticated;

-- ---------- Автоматические записи в «Контур наблюдения» ----------
-- Новые измерения + правило «Требует проверки»: ≥2 значений выше цели за 3 дня
create or replace function public.tg_days_event() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  t jsonb; lim numeric; fmax numeric; pmax numeric; sysmax numeric; diamax numeric;
  n_out int := 0; d record; k text; v jsonb; outs text[] := '{}';
begin
  if not exists (select 1 from public.events where patient_id = new.patient_id and kind = 'info'
                 and details->>'date' = new.date::text and created_at > now() - interval '1 hour') then
    insert into public.events(patient_id, kind, title, details, actor)
    values (new.patient_id, 'info', 'Внесены данные за ' || to_char(new.date, 'DD.MM'),
            jsonb_build_object('date', new.date, 'slots', new.slots, 'weight', new.weight), 'patient');
  end if;

  select targets into t from public.patients where id = new.patient_id;
  fmax   := coalesce((t->>'fMax')::numeric, 5.1);
  pmax   := coalesce((t->>'pMax')::numeric, 6.7);
  sysmax := coalesce((t->>'sysMax')::numeric, 130);
  diamax := coalesce((t->>'diaMax')::numeric, 85);
  for d in select date, slots from public.days where patient_id = new.patient_id and date between new.date - 2 and new.date loop
    for k, v in select * from jsonb_each(d.slots) loop
      lim := (case when k = 'f' then fmax else pmax end);
      if v ? 'g' and jsonb_typeof(v->'g') = 'number' and (v->>'g')::numeric > lim then
        n_out := n_out + 1; outs := outs || (to_char(d.date, 'DD.MM') || ' ' || (case k when 'f' then 'натощак' when 'b' then 'после завтрака' when 'l' then 'после обеда' when 'd' then 'после ужина' else k end) || ': ' || (v->>'g'));
      end if;
      if (v ? 's' and jsonb_typeof(v->'s') = 'number' and (v->>'s')::numeric >= sysmax)
         or (v ? 'di' and jsonb_typeof(v->'di') = 'number' and (v->>'di')::numeric >= diamax) then
        n_out := n_out + 1; outs := outs || (to_char(d.date, 'DD.MM') || ' АД ' || coalesce(v->>'s', '?') || '/' || coalesce(v->>'di', '?'));
      end if;
    end loop;
  end loop;
  if n_out >= 2 and not exists (select 1 from public.events where patient_id = new.patient_id and kind = 'check'
                                and created_at > now() - interval '24 hours') then
    insert into public.events(patient_id, kind, title, details, actor)
    values (new.patient_id, 'check', 'Требует проверки: ' || n_out || ' знач. вне цели за 3 дня',
            jsonb_build_object('values', to_jsonb(outs), 'rule', '≥2 значений выше индивидуальной цели за 3 дня'), 'system');
  end if;
  update public.patients set last_seen = now() where id = new.patient_id;
  return new;
end $$;
drop trigger if exists days_event on public.days;
create trigger days_event after insert or update on public.days for each row execute function public.tg_days_event();

create or replace function public.tg_rx_event() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.events(patient_id, kind, title, details, actor, actor_id)
    values (new.patient_id, 'decision', 'Назначение: ' || new.title,
            jsonb_build_object('prescription_id', new.id, 'body', new.body, 'start', new.start_date, 'end', new.end_date), 'doctor', auth.uid());
  elsif new.status is distinct from old.status or new.body is distinct from old.body or new.title is distinct from old.title
        or new.end_date is distinct from old.end_date then
    insert into public.events(patient_id, kind, title, details, actor, actor_id)
    values (new.patient_id, 'decision',
            case new.status when 'cancelled' then 'Назначение отменено: ' when 'done' then 'Назначение завершено: ' else 'Назначение изменено: ' end || new.title,
            jsonb_build_object('prescription_id', new.id, 'before', jsonb_build_object('title', old.title, 'body', old.body, 'status', old.status, 'end', old.end_date),
                               'after', jsonb_build_object('title', new.title, 'body', new.body, 'status', new.status, 'end', new.end_date)), 'doctor', auth.uid());
  end if;
  return new;
end $$;
drop trigger if exists rx_event on public.prescriptions;
create trigger rx_event after insert or update on public.prescriptions for each row execute function public.tg_rx_event();

create or replace function public.tg_rx_touch() returns trigger language plpgsql as $$
begin
  if new.title is distinct from old.title or new.body is distinct from old.body or new.end_date is distinct from old.end_date then
    new.ack_at := null;   -- изменённое назначение нужно подтвердить заново
  end if;
  new.updated_at := now(); return new;
end $$;
drop trigger if exists rx_touch on public.prescriptions;
create trigger rx_touch before update on public.prescriptions for each row execute function public.tg_rx_touch();

create or replace function public.tg_cons_event() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.events(patient_id, kind, title, details, actor, actor_id)
    values (new.patient_id, 'org', 'Назначена консультация на ' || to_char(new.at at time zone 'Europe/Moscow', 'DD.MM HH24:MI'),
            jsonb_build_object('consultation_id', new.id, 'title', new.title), 'doctor', auth.uid());
  elsif new.status is distinct from old.status then
    insert into public.events(patient_id, kind, title, details, actor, actor_id)
    values (new.patient_id, 'org', case new.status when 'done' then 'Консультация проведена' when 'cancelled' then 'Консультация отменена' else 'Консультация перенесена' end,
            jsonb_build_object('consultation_id', new.id, 'title', new.title), 'doctor', auth.uid());
  end if;
  return new;
end $$;
drop trigger if exists cons_event on public.consultations;
create trigger cons_event after insert or update on public.consultations for each row execute function public.tg_cons_event();

-- ---------- Обновления в реальном времени ----------
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.days;          exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.messages;      exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.prescriptions; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.consultations; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.events;        exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.patients;      exception when duplicate_object then null; end;
  end if;
end $$;
