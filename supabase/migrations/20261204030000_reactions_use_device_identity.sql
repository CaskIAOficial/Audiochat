-- Las reacciones usan la identidad estable del dispositivo, igual que Audiochat.
-- No requieren una sesión de Supabase Auth.
drop policy if exists "audiochat members read message reactions" on public.message_reactions;
drop policy if exists "participants add own message reactions" on public.message_reactions;
drop policy if exists "participants update own message reactions" on public.message_reactions;
drop policy if exists "participants remove own message reactions" on public.message_reactions;

alter table public.message_reactions
  drop constraint if exists message_reactions_user_id_fkey;

alter table public.message_reactions
  rename column user_id to device_id;

alter table public.message_reactions
  alter column device_id type text using device_id::text;

grant select, insert, update, delete on public.message_reactions to anon, authenticated;

create policy "chat participants read message reactions"
on public.message_reactions for select to anon, authenticated
using (
  exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);

create policy "chat participants add device reactions"
on public.message_reactions for insert to anon, authenticated
with check (
  char_length(device_id) between 1 and 128
  and exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);

create policy "chat participants update device reactions"
on public.message_reactions for update to anon, authenticated
using (
  exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
)
with check (
  char_length(device_id) between 1 and 128
  and exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);

create policy "chat participants remove device reactions"
on public.message_reactions for delete to anon, authenticated
using (
  exists (
    select 1 from public.topics t
    where t.id = message_reactions.topic_id
      and t.room = message_reactions.room
  )
);
