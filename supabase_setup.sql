-- Pega TODO esto en Supabase > SQL Editor > New query > Run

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

create index if not exists messages_room_idx on messages (room, created_at);
create index if not exists messages_topic_idx on messages (topic_id, created_at);

alter table topics enable row level security;
alter table messages enable row level security;

create policy "topics abiertos" on topics
  for all to anon using (true) with check (true);
create policy "messages abiertos" on messages
  for all to anon using (true) with check (true);

-- Tiempo real (para que los audios lleguen al instante)
alter publication supabase_realtime add table topics, messages;

-- Carpeta de almacenamiento para los audios
insert into storage.buckets (id, name, public)
values ('audios', 'audios', true)
on conflict (id) do nothing;

create policy "subir audios" on storage.objects
  for insert to anon with check (bucket_id = 'audios');
create policy "leer audios" on storage.objects
  for select to anon using (bucket_id = 'audios');
