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

create index if not exists messages_room_idx on messages (room, created_at);
create index if not exists messages_topic_idx on messages (topic_id, created_at);

alter table topics enable row level security;
alter table messages enable row level security;

drop policy if exists "topics abiertos" on topics;
create policy "topics abiertos" on topics
  for all to anon using (true) with check (true);

drop policy if exists "messages abiertos" on messages;
create policy "messages abiertos" on messages
  for all to anon using (true) with check (true);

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
end $$;

-- Carpeta de almacenamiento para los audios
insert into storage.buckets (id, name, public)
values ('audios', 'audios', true)
on conflict (id) do nothing;

drop policy if exists "subir audios" on storage.objects;
create policy "subir audios" on storage.objects
  for insert to anon with check (bucket_id = 'audios');

drop policy if exists "borrar audios" on storage.objects;
create policy "borrar audios" on storage.objects
  for delete to anon using (bucket_id = 'audios');

drop policy if exists "leer audios" on storage.objects;
create policy "leer audios" on storage.objects
  for select to anon using (bucket_id = 'audios');
