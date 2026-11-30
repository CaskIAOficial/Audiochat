-- Audiochat: proteger la tabla push_tokens existente.
-- No se crea una tabla paralela: la instalación actual ya tiene public.push_tokens.

alter table public.push_tokens enable row level security;

drop policy if exists push_tokens_anon_all on public.push_tokens;

revoke all on table public.push_tokens from anon, authenticated;
grant all on table public.push_tokens to service_role;

create index if not exists push_tokens_room_idx
  on public.push_tokens (room);
