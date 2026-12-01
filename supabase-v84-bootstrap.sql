-- Audiochat v84: fase 1 (aditiva y compatible con v83).
-- Ejecutar primero en el proyecto principal Famiter/audiochat.
-- Mantiene las políticas anon actuales y el bucket audios público durante la transición.
-- No programa todavía la limpieza automática.

alter table public.push_tokens
  add column if not exists participant_name text,
  add column if not exists user_id uuid references auth.users(id) on delete set null;
drop index if exists public.push_tokens_room_participant_uidx;
create unique index if not exists push_tokens_room_user_uidx
  on public.push_tokens (room, user_id) where user_id is not null;

create table if not exists public.room_members (
  room text not null,
  slot smallint not null check (slot between 1 and 2),
  user_id uuid not null references auth.users(id) on delete cascade,
  device_id text not null check (length(device_id) between 1 and 200),
  participant_name text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (room, slot),
  unique (room, user_id),
  unique (room, device_id)
);
alter table public.room_members enable row level security;
revoke all on public.room_members from anon, authenticated;
grant select on public.room_members to authenticated;
grant all on public.room_members to service_role;
drop policy if exists "v84 cada participante ve su cuenta" on public.room_members;
create policy "v84 cada participante ve su cuenta" on public.room_members
  for select to authenticated using (user_id = (select auth.uid()));

create table if not exists public.room_device_slots (
  room text not null,
  slot smallint not null check (slot between 1 and 2),
  device_id text not null check (length(device_id) between 1 and 200),
  created_at timestamptz not null default now(),
  primary key (room, slot),
  unique (room, device_id)
);
alter table public.room_device_slots enable row level security;
revoke all on public.room_device_slots from anon, authenticated;
grant all on public.room_device_slots to service_role;

do $$
declare device_count integer;
begin
  select count(distinct device_id) into device_count
  from public.push_tokens where room = 'pinga';
  if device_count <> 2 then
    raise exception 'Audiochat v84: se esperaban exactamente dos dispositivos existentes en pinga; encontrados: %', device_count;
  end if;
end $$;

insert into public.room_device_slots(room, slot, device_id)
select 'pinga', ranked.slot::smallint, ranked.device_id
from (
  select device_id,
         row_number() over (order by last_seen desc, device_id)::integer as slot
  from (
    select device_id, max(updated_at) as last_seen
    from public.push_tokens
    where room = 'pinga'
    group by device_id
  ) current_devices
) ranked
on conflict (room, slot) do nothing;

do $$
declare slot_count integer;
begin
  select count(*) into slot_count from public.room_device_slots where room = 'pinga';
  if slot_count <> 2 then
    raise exception 'Audiochat v84: no se pudieron reservar los dos puestos de la sala (actuales: %)', slot_count;
  end if;
end $$;

create or replace function public.audiochat_claim_room_member(
  p_room text,
  p_user_id uuid,
  p_device_id text,
  p_participant_name text,
  p_allow_new boolean default false
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  existing_slot smallint;
  existing_device_id text;
  free_slot smallint;
begin
  if p_room <> 'pinga' or p_user_id is null or
     p_device_id is null or length(p_device_id) < 1 or length(p_device_id) > 200 or
     p_participant_name is null or length(trim(p_participant_name)) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_data');
  end if;

  perform pg_advisory_xact_lock(hashtext(p_room));
  select slot, device_id into existing_slot, existing_device_id
  from public.room_members
  where room = p_room and user_id = p_user_id
  for update;

  if existing_slot is not null then
    update public.room_members
      set device_id = p_device_id,
          participant_name = left(trim(p_participant_name), 80),
          updated_at = now()
      where room = p_room and user_id = p_user_id;
    update public.room_device_slots
      set device_id = p_device_id
      where room = p_room and slot = existing_slot;
    return jsonb_build_object(
      'ok', true, 'slot', existing_slot, 'existing', true,
      'previous_device_id', existing_device_id
    );
  end if;

  if not p_allow_new then
    return jsonb_build_object('ok', false, 'reason', 'account_not_linked');
  end if;

  select slot into free_slot
  from public.room_device_slots
  where room = p_room and device_id = p_device_id;

  if free_slot is null then
    return jsonb_build_object('ok', false, 'reason', 'device_not_pre_registered');
  end if;

  if exists (
    select 1 from public.room_members
    where room = p_room and slot = free_slot
  ) then
    return jsonb_build_object('ok', false, 'reason', 'slot_already_claimed');
  end if;

  insert into public.room_members(room, slot, user_id, device_id, participant_name)
  values (p_room, free_slot, p_user_id, p_device_id, left(trim(p_participant_name), 80));

  return jsonb_build_object('ok', true, 'slot', free_slot, 'existing', false);
exception when unique_violation then
  return jsonb_build_object('ok', false, 'reason', 'device_or_account_already_linked');
end;
$$;
revoke all on function public.audiochat_claim_room_member(text, uuid, text, text, boolean)
  from public, anon, authenticated;
grant execute on function public.audiochat_claim_room_member(text, uuid, text, text, boolean)
  to service_role;

create or replace function public.audiochat_is_member(target_room text)
returns boolean
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.room_members rm
    where rm.room = target_room and rm.user_id = (select auth.uid())
  );
$$;
revoke all on function public.audiochat_is_member(text) from public, anon;
grant execute on function public.audiochat_is_member(text) to authenticated;

create or replace function public.audiochat_is_member_device(
  target_room text,
  target_device text
) returns boolean
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.room_members rm
    where rm.room = target_room
      and rm.device_id = target_device
      and rm.user_id = (select auth.uid())
  );
$$;
revoke all on function public.audiochat_is_member_device(text, text) from public, anon;
grant execute on function public.audiochat_is_member_device(text, text) to authenticated;

create table if not exists public.message_download_acks (
  message_id uuid not null references public.messages(id) on delete cascade,
  room text not null,
  device_id text not null,
  downloaded_at timestamptz not null default now(),
  primary key (message_id, device_id)
);
create index if not exists message_download_acks_room_message_idx
  on public.message_download_acks (room, message_id);
alter table public.message_download_acks enable row level security;
drop policy if exists "message download acknowledgements" on public.message_download_acks;
drop policy if exists "descargas confirmadas por participantes" on public.message_download_acks;
drop policy if exists "v84 ack del propio dispositivo" on public.message_download_acks;
revoke all on public.message_download_acks from anon;
grant select, insert, update on public.message_download_acks to authenticated;
grant all on public.message_download_acks to service_role;
create policy "v84 ack del propio dispositivo" on public.message_download_acks
  for all to authenticated
  using (public.audiochat_is_member_device(room, device_id))
  with check (public.audiochat_is_member_device(room, device_id));

alter table public.messages
  add column if not exists remote_deleted_at timestamptz,
  add column if not exists sender_user_id uuid references auth.users(id) on delete set null default auth.uid();
alter table public.audio_requests
  add column if not exists requester_user_id uuid references auth.users(id) on delete set null default auth.uid();
create index if not exists messages_room_sender_user_idx
  on public.messages (room, sender_user_id, created_at);

-- Políticas paralelas para v84. Las políticas anon antiguas se mantienen temporalmente
-- para que el móvil que aún esté en v83 no pierda acceso durante la actualización escalonada.
alter table public.topics enable row level security;
alter table public.messages enable row level security;
alter table public.room_settings enable row level security;
alter table public.audio_requests enable row level security;

drop policy if exists "v84 authenticated members topics" on public.topics;
create policy "v84 authenticated members topics" on public.topics
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

drop policy if exists "v84 authenticated members messages" on public.messages;
create policy "v84 authenticated members messages" on public.messages
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

drop policy if exists "v84 authenticated members room settings" on public.room_settings;
create policy "v84 authenticated members room settings" on public.room_settings
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

drop policy if exists "v84 authenticated members audio requests" on public.audio_requests;
create policy "v84 authenticated members audio requests" on public.audio_requests
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

-- Durante la transición el bucket sigue público para v83, pero v84 ya puede
-- subir, leer, reemplazar y borrar audios con su sesión autenticada.
drop policy if exists "v84 authenticated upload audios" on storage.objects;
drop policy if exists "v84 authenticated read audios" on storage.objects;
drop policy if exists "v84 authenticated update audios" on storage.objects;
drop policy if exists "v84 authenticated delete audios" on storage.objects;

create policy "v84 authenticated upload audios" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );
create policy "v84 authenticated read audios" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );
create policy "v84 authenticated update audios" on storage.objects
  for update to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  )
  with check (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );
create policy "v84 authenticated delete audios" on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );

alter table public.retention_config enable row level security;
revoke all on public.retention_config from anon, authenticated;
grant all on public.retention_config to service_role;
update public.retention_config
  set minimum_keep_fraction = 0.40,
      cleanup_fraction = 0.50,
      retention_days = 20,
      updated_at = now()
  where id = true;

