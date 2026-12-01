-- Esquema exclusivo del proyecto Supabase "Audiochat Multimedia".
-- No ejecutar en el proyecto principal de Audiochat/Famiter.

create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_cron;
create extension if not exists pg_net;

create table if not exists public.media_rooms (
  room_hash text primary key check (room_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default now(),
  expected_devices smallint not null default 2 check (expected_devices between 1 and 2)
);
create table if not exists public.media_devices (
  room_hash text not null references public.media_rooms(room_hash) on delete cascade,
  device_id text not null check (length(device_id) between 1 and 200),
  auth_user_id uuid,
  participant_name text,
  last_seen_at timestamptz not null default now(),
  primary key (room_hash, device_id)
);
alter table public.media_devices add column if not exists auth_user_id uuid;
alter table public.media_devices add column if not exists participant_name text;
drop index if exists public.media_devices_room_name_uidx;
drop index if exists public.media_devices_room_participant_uidx;
create unique index if not exists media_devices_room_user_uidx
  on public.media_devices (room_hash, auth_user_id) where auth_user_id is not null;
create table if not exists public.media_items (
  id uuid primary key,
  room_hash text not null references public.media_rooms(room_hash) on delete cascade,
  topic_id uuid not null,
  sender_device_id text not null,
  sender_user_id uuid,
  sender_name text not null,
  kind text not null check (kind in ('photo','video','document')),
  object_path text not null unique,
  mime_type text not null,
  file_name text,
  size_bytes bigint not null check (size_bytes > 0),
  duration_ms integer,
  created_at timestamptz not null default now(),
  remote_deleted_at timestamptz
);
alter table public.media_items add column if not exists sender_user_id uuid;
-- Conserva el nombre original de los documentos multimedia.
alter table public.media_items add column if not exists file_name text;

-- Migración idempotente para admitir documentos además de fotos y vídeos.
alter table public.media_items drop constraint if exists media_items_kind_check;
alter table public.media_items add constraint media_items_kind_check
  check (kind in ('photo','video','document'));

create index if not exists media_items_room_topic_created_idx
  on public.media_items (room_hash, topic_id, created_at desc);
create index if not exists media_items_room_sender_user_idx
  on public.media_items (room_hash, sender_user_id, created_at);
create index if not exists media_items_storage_cleanup_idx
  on public.media_items (created_at asc) where remote_deleted_at is null;

create table if not exists public.media_download_acks (
  item_id uuid not null references public.media_items(id) on delete cascade,
  room_hash text not null,
  device_id text not null,
  downloaded_at timestamptz not null default now(),
  primary key (item_id, device_id),
  foreign key (room_hash, device_id)
    references public.media_devices(room_hash, device_id) on delete cascade
);
create index if not exists media_download_acks_room_idx
  on public.media_download_acks (room_hash, item_id);
create index if not exists media_download_acks_room_device_idx
  on public.media_download_acks (room_hash, device_id);

create table if not exists public.media_config (
  id boolean primary key default true check (id),
  quota_bytes bigint not null default 1073741824,
  warning_threshold numeric not null default 0.90,
  cleanup_threshold numeric not null default 0.90,
  cleanup_target numeric not null default 0.50,
  uploads_paused boolean not null default false,
  warning_sent_at timestamptz,
  last_cleanup_at timestamptz,
  updated_at timestamptz not null default now(),
  cron_token_hash text,
  minimum_keep_fraction numeric not null default 0.40
);
alter table public.media_config add column if not exists cron_token_hash text;
alter table public.media_config add column if not exists minimum_keep_fraction numeric not null default 0.40;
alter table public.media_config alter column warning_threshold set default 0.90;
update public.media_config set warning_threshold = 0.90 where id = true;
alter table public.media_config alter column minimum_keep_fraction set default 0.40;
update public.media_config set minimum_keep_fraction = 0.40 where id = true;
alter table public.media_devices add column if not exists participant_name text;
insert into public.media_config (id) values (true) on conflict (id) do nothing;

create table if not exists public.media_events (
  id uuid primary key default gen_random_uuid(),
  room_hash text not null references public.media_rooms(room_hash) on delete cascade,
  event_type text not null check (event_type in ('storage_warning','cleanup_completed','manual_cleanup_completed','uploads_paused')),
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
-- El borrado manual también emite su propio evento de finalización.
alter table public.media_events drop constraint if exists media_events_event_type_check;
alter table public.media_events add constraint media_events_event_type_check
  check (event_type in ('storage_warning','cleanup_completed','manual_cleanup_completed','uploads_paused'));

create index if not exists media_events_room_created_idx
  on public.media_events (room_hash, created_at desc);

alter table public.media_rooms enable row level security;
alter table public.media_devices enable row level security;
alter table public.media_items enable row level security;
alter table public.media_download_acks enable row level security;
alter table public.media_config enable row level security;
alter table public.media_events enable row level security;
revoke all on public.media_rooms, public.media_devices, public.media_items,
  public.media_download_acks, public.media_config, public.media_events
  from anon, authenticated;
grant all on public.media_rooms, public.media_devices, public.media_items,
  public.media_download_acks, public.media_config, public.media_events to service_role;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'media', 'media', false, 47185920,
  array['image/jpeg','image/png','image/webp','image/heic','image/heif',
        'video/mp4','video/quicktime','video/webm',
        'application/pdf','text/plain','text/csv','application/rtf','application/msword',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        'application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation',
        'application/zip','application/x-7z-compressed']
)
on conflict (id) do update set
  public = false,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- El token de cron se genera en el servidor y nunca se incorpora al APK ni al repositorio.
do $$
declare
  cron_token text;
begin
  select decrypted_secret into cron_token
  from vault.decrypted_secrets
  where name = 'media_cron_token_20261130';

  if cron_token is null then
    cron_token := encode(extensions.gen_random_bytes(32), 'hex');
    perform vault.create_secret(cron_token, 'media_cron_token_20261130');
  end if;

  update public.media_config
    set cron_token_hash = encode(extensions.digest(cron_token, 'sha256'), 'hex'),
        updated_at = now()
    where id = true;
end $$;

select cron.unschedule(jobid) from cron.job where jobname = 'audiochat-media-cleanup';
select cron.schedule(
  'audiochat-media-cleanup',
  '*/5 * * * *',
  $job$
    select net.http_post(
      url := 'https://snmxeeegspcuyqzgrzhf.supabase.co/functions/v1/media-api',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'apikey', 'sb_publishable_iVgblNctSXKcQOsvdL_ABQ_h9LhF09o',
        'x-audiochat-action', 'cleanup',
        'x-media-cron-token', (select decrypted_secret from vault.decrypted_secrets where name='media_cron_token_20261130')
      ),
      body := '{}'::jsonb
    );
  $job$
);
