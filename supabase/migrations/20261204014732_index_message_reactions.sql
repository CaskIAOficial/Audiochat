create index if not exists message_reactions_topic_id_idx
  on public.message_reactions (topic_id);
create index if not exists message_reactions_user_id_idx
  on public.message_reactions (user_id);