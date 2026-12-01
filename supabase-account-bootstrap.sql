-- Fase previa de Audiochat v84.
-- Se aplica ANTES de publicar el APK para habilitar las cuentas nuevas sin
-- cortar todavía a los móviles v83. Conserva temporalmente las políticas anon
-- antiguas; la migración supabase-retention.sql las elimina después de que
-- los dos participantes hayan creado sus cuentas.

begin;

alter table public.push_tokens add column if not exists participant_name text;
alter table public.push_tokens add column if not exists user_id uuid references auth.users(id) on delete set null;
drop index if exists public.push_tokens_room_participant_uidx;
create unique index if not exists push_tokens_room_user_uidx
  on public.push_tokens (room, user_id) where user_id is not null;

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

-- Congela los dos dispositivos que ya están registrados en la sala.
insert into public.room_device_slots(room, slot, device_id)
select 'pinga', ranked.slot::smallint, ranked.device_id
from (
  select device_id, row_number() over (order by device_id) as slot
  from (
    select distinct device_id from public.push_tokens
    where room = 'pinga' and device_id is not null
    order by device_id
    limit 2
  ) existing_devices
) ranked
on conflict (room, slot) do nothing;

alter table public.messages add column if not exists sender_user_id uuid references auth.users(id) on delete set null default auth.uid();
alter table public.audio_requests add column if not exists requester_user_id uuid references auth.users(id) on delete set null default auth.uid();
create index if not exists messages_room_sender_user_idx
  on public.messages (room, sender_user_id, created_at);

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
drop policy if exists "cada participante ve su propia cuenta" on public.room_members;
create policy "cada participante ve su propia cuenta" on public.room_members
  for select to authenticated using (user_id = auth.uid());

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
  member_count integer;
begin
  if p_room is null or p_room <> 'pinga' or p_user_id is null or
     p_device_id is null or length(p_device_id) < 1 or length(p_device_id) > 200 or
     p_participant_name is null or length(trim(p_participant_name)) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_data');
  end if;

  perform pg_advisory_xact_lock(hashtext(p_room));
  select slot, device_id into existing_slot, existing_device_id
    from public.room_members
    where room = p_room and user_id = p_user_id for update;

  if existing_slot is not null then
    update public.room_members
      set device_id = p_device_id, participant_name = left(trim(p_participant_name), 80),
          updated_at = now()
      where room = p_room and user_id = p_user_id;
    update public.room_device_slots set device_id = p_device_id
      where room = p_room and slot = existing_slot;
    return jsonb_build_object(
      'ok', true, 'slot', existing_slot, 'existing', true,
      'previous_device_id', existing_device_id
    );
  end if;

  if not p_allow_new then
    return jsonb_build_object('ok', false, 'reason', 'account_not_linked');
  end if;

  select slot into free_slot from public.room_device_slots
    where room = p_room and device_id = p_device_id;
  if free_slot is null then
    return jsonb_build_object('ok', false, 'reason', 'device_not_pre_registered');
  end if;

  select count(*) into member_count from public.room_members where room = p_room;
  if member_count >= 2 then
    return jsonb_build_object('ok', false, 'reason', 'room_full');
  end if;

  insert into public.room_members(room, slot, user_id, device_id, participant_name)
    values (p_room, free_slot, p_user_id, p_device_id, left(trim(p_participant_name), 80));
  return jsonb_build_object('ok', true, 'slot', free_slot, 'existing', false);
exception when unique_violation then
  return jsonb_build_object('ok', false, 'reason', 'device_or_account_already_linked');
end;
$$;
revoke all on function public.audiochat_claim_room_member(text, uuid, text, text, boolean) from public, anon, authenticated;
grant execute on function public.audiochat_claim_room_member(text, uuid, text, text, boolean) to service_role;

create or replace function public.audiochat_is_member(target_room text)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.room_members rm
    where rm.room = target_room and rm.user_id = auth.uid()
  );
$$;
revoke all on function public.audiochat_is_member(text) from public, anon;
grant execute on function public.audiochat_is_member(text) to authenticated;

-- Nuevas sesiones autenticadas solo ven datos de una cuenta miembro.
-- Las políticas anon antiguas se mantienen temporalmente para no desconectar v83.
drop policy if exists "topics solo dos cuentas" on public.topics;
create policy "topics solo dos cuentas" on public.topics
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

drop policy if exists "messages solo dos cuentas" on public.messages;
create policy "messages solo dos cuentas" on public.messages
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

drop policy if exists "settings solo dos cuentas" on public.room_settings;
create policy "settings solo dos cuentas" on public.room_settings
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

drop policy if exists "peticiones solo dos cuentas" on public.audio_requests;
create policy "peticiones solo dos cuentas" on public.audio_requests
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));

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
create policy "descargas confirmadas por participantes" on public.message_download_acks
  for all to authenticated
  using (public.audiochat_is_member(room))
  with check (public.audiochat_is_member(room));
grant select, insert, update on public.message_download_acks to authenticated;
grant all on public.message_download_acks to service_role;

-- Permisos de audio para usuarios autenticados. El bucket sigue público durante
-- esta fase; se convierte en privado en la migración final tras actualizar ambos móviles.
drop policy if exists "subir audios solo participantes" on storage.objects;
create policy "subir audios solo participantes" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );
drop policy if exists "listar audios solo participantes" on storage.objects;
create policy "listar audios solo participantes" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );
drop policy if exists "borrar audios solo participantes" on storage.objects;
create policy "borrar audios solo participantes" on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );

commit;
