-- Pega TODO esto en Supabase > SQL Editor > New query > Run
-- Se puede ejecutar varias veces sin dar error.

create table if not exists topics (
  id uuid primary key default gen_random_uuid(),
  room text not null,
  name text not null,
  emoji text not null default '💬',
  created_at timestamptz not null default now()
);

create table if not exists messages (
  id uuid primary key default gen_random_uuid(),
  room text not null,
  topic_id uuid not null references topics(id) on delete cascade,
  sender_id text not null,
  sender_name text not null,
  kind text not null check (kind in ('audio', 'text')),
  body text,
  audio_url text,
  duration_ms int,
  created_at timestamptz not null default now()
);

-- Tamaño del audio en el servidor (para la barra de almacenamiento)
alter table messages add column if not exists size_bytes bigint;
alter table messages add column if not exists sender_user_id uuid references auth.users(id) on delete set null default auth.uid();

-- Ajustes compartidos entre los dos (días que un audio está en el servidor)
create table if not exists room_settings (
  room text primary key,
  retention_days int not null default 20 check (retention_days between 10 and 30),
  updated_at timestamptz not null default now()
);
alter table room_settings enable row level security;
drop policy if exists "settings abiertos" on room_settings;
-- La política autenticada se crea en supabase-retention.sql (v84).

-- Mensajes marcados como MUY IMPORTANTES
alter table messages add column if not exists important boolean not null default false;

-- Fecha en la que se volvió a subir un audio caducado
alter table messages add column if not exists reuploaded_at timestamptz;

-- Peticiones: "reenvíame estos audios"
create table if not exists audio_requests (
  id uuid primary key default gen_random_uuid(),
  room text not null,
  requester_id text not null,
  requester_name text not null,
  message_ids uuid[] not null,
  unavailable_ids uuid[] not null default '{}',
  status text not null default 'pending'
    check (status in ('pending', 'accepted', 'declined', 'done')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table audio_requests add column if not exists requester_user_id uuid references auth.users(id) on delete set null default auth.uid();
create index if not exists audio_requests_room_idx on audio_requests (room, created_at);
alter table audio_requests enable row level security;
drop policy if exists "peticiones abiertas" on audio_requests;
-- La política autenticada se crea en supabase-retention.sql (v84).

-- Tabla para mantener el proyecto despierto (la rellena GitHub cada día)
create table if not exists keepalive (
  id int primary key,
  pinged_at timestamptz not null default now()
);
alter table keepalive enable row level security;
drop policy if exists "keepalive abierto" on keepalive;
create policy "keepalive abierto" on keepalive
  for all to anon using (true) with check (true);

create index if not exists messages_room_idx on messages (room, created_at);
create index if not exists messages_topic_idx on messages (topic_id, created_at);

alter table topics enable row level security;
alter table messages enable row level security;

drop policy if exists "topics abiertos" on topics;
drop policy if exists "messages abiertos" on messages;
-- Las políticas de acceso solo para los dos usuarios se crean en supabase-retention.sql (v84).

-- Tiempo real (para que los audios lleguen al instante)
do $$
begin
  begin
    alter publication supabase_realtime add table topics;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table messages;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table room_settings;
  exception when duplicate_object then null;
  end;
  begin
    alter publication supabase_realtime add table audio_requests;
  exception when duplicate_object then null;
  end;
end $$;

-- Carpeta de almacenamiento para los audios
insert into storage.buckets (id, name, public)
values ('audios', 'audios', false)
on conflict (id) do update set public = false;

drop policy if exists "subir audios" on storage.objects;
drop policy if exists "borrar audios" on storage.objects;
drop policy if exists "leer audios" on storage.objects;
-- Las políticas privadas para miembros se crean en supabase-retention.sql (v84).

-- Responder a un mensaje concreto (deslizar) y tics de visto / escuchado
alter table messages add column if not exists reply_to uuid;
alter table messages add column if not exists seen_at timestamptz;
alter table messages add column if not exists heard_at timestamptz;
