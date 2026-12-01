-- Audiochat v84: endurecimiento posterior al bootstrap.
-- Las funciones usadas por RLS deben ejecutarse como invoker: la propia
-- política de room_members limita la consulta a auth.uid().

alter function public.audiochat_is_member(text) security invoker;
alter function public.audiochat_is_member_device(text, text) security invoker;

create index if not exists room_members_user_id_idx
  on public.room_members (user_id);
create index if not exists push_tokens_user_id_idx
  on public.push_tokens (user_id);
create index if not exists messages_sender_user_id_idx
  on public.messages (sender_user_id);
create index if not exists audio_requests_requester_user_id_idx
  on public.audio_requests (requester_user_id);
