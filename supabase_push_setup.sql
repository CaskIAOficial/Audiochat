-- Audiochat: registro privado de tokens FCM.
-- Ejecutar una sola vez en Supabase > SQL Editor.
-- Los tokens solo son accesibles desde Edge Functions con service_role.

create table if not exists public.device_tokens (
  id uuid primary key default gen_random_uuid(),
  room text not null,
  device_id text not null,
  fcm_token text not null,
  platform text not null default 'android',
  updated_at timestamptz not null default now(),
  unique (room, device_id)
);

create index if not exists device_tokens_room_idx
  on public.device_tokens (room);

alter table public.device_tokens enable row level security;
revoke all on table public.device_tokens from anon, authenticated;
-- No crear políticas RLS para anon/authenticated: el cliente nunca lee tokens.
-- Las Edge Functions usan la clave service_role en el servidor.

