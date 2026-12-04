-- Reacciones persistentes para mensajes de texto/audio y multimedia.
-- Las filas multimedia viven en el servicio de medios, por eso target_id no
-- tiene FK a messages; target_type distingue los dos almacenes.
create table if not exists public.message_reactions (
  target_type text not null check (target_type in ('message', 'media')),
  target_id uuid not null,
  room text not null,
  topic_id uuid not null references public.topics(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  emoji text not null check (char_length(emoji) between 1 and 16),
  created_at timestamptz not null default now(),
  primary key (target_type, target_id, user_id)
);

alter table public.message_reactions enable row level security;
revoke all on public.message_reactions from public, anon;
grant select, insert, update, delete on public.message_reactions to authenticated;

create policy "audiochat members read message reactions"
on public.message_reactions for select to authenticated
using (
  public.audiochat_is_member(room)
  and exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);

create policy "participants add own message reactions"
on public.message_reactions for insert to authenticated
with check (
  user_id = (select auth.uid())
  and public.audiochat_is_member(room)
  and exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);

create policy "participants update own message reactions"
on public.message_reactions for update to authenticated
using (
  user_id = (select auth.uid())
  and public.audiochat_is_member(room)
  and exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
)
with check (
  user_id = (select auth.uid())
  and public.audiochat_is_member(room)
  and exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);

create policy "participants remove own message reactions"
on public.message_reactions for delete to authenticated
using (
  user_id = (select auth.uid())
  and public.audiochat_is_member(room)
);

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'message_reactions'
  ) then
    alter publication supabase_realtime add table public.message_reactions;
  end if;
end $$;
