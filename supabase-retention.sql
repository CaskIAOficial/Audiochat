-- Audiochat v84: retención remota segura y confirmación de descarga en ambos móviles.
create extension if not exists pg_cron;
create extension if not exists pg_net;

alter table public.push_tokens add column if not exists participant_name text;
alter table public.push_tokens add column if not exists user_id uuid references auth.users(id) on delete set null;
drop index if exists public.push_tokens_room_participant_uidx;
create unique index if not exists push_tokens_room_user_uidx
  on public.push_tokens (room, user_id) where user_id is not null;

create unique index if not exists push_tokens_room_participant_uidx
  on public.push_tokens (room, lower(participant_name))
  where participant_name is not null and length(trim(participant_name)) > 0;

create table if not exists public.message_download_acks (
  message_id uuid not null references public.messages(id) on delete cascade,
  room text not null,
  device_id text not null,
  downloaded_at timestamptz not null default now(),
  primary key (message_id, device_id)
);
create index if not exists message_download_acks_room_message_idx
  on public.message_download_acks (room, message_id);
alter table public.message_download_acks enable row level security;
drop policy if exists "message download acknowledgements" on public.message_download_acks;
create policy "message download acknowledgements" on public.message_download_acks
  for all to anon using (true) with check (true);
grant select, insert, update on public.message_download_acks to anon, authenticated;
grant all on public.message_download_acks to service_role;

create table if not exists public.retention_config (
  id boolean primary key default true check (id),
  quota_bytes bigint not null default 1073741824,
  warning_threshold numeric not null default 0.90,
  cleanup_fraction numeric not null default 0.50,
  minimum_keep_fraction numeric not null default 0.40,
  retention_days integer not null default 20,
  cron_token_hash text,
  updated_at timestamptz not null default now()
);
alter table public.messages add column if not exists remote_deleted_at timestamptz;
alter table public.retention_config alter column minimum_keep_fraction set default 0.40;
update public.retention_config set minimum_keep_fraction = 0.40 where id = true;
alter table public.retention_config enable row level security;
revoke all on public.retention_config from anon, authenticated;
grant all on public.retention_config to service_role;
insert into public.retention_config (id) values (true) on conflict (id) do nothing;

do $$
declare token text;
begin
  select decrypted_secret into token
  from vault.decrypted_secrets
  where name = 'audiochat_retention_cron_token_v84';

  if token is null then
    token := encode(gen_random_bytes(32), 'hex');
    perform vault.create_secret(token, 'audiochat_retention_cron_token_v84');
  end if;

  update public.retention_config
    set cron_token_hash = encode(digest(token, 'sha256'), 'hex'), updated_at = now()
    where id = true;
end $$;

select cron.unschedule(jobid) from cron.job where jobname = 'audiochat-retention-cleanup';
select cron.schedule(
  'audiochat-retention-cleanup',
  '*/5 * * * *',
  $job$
    select net.http_post(
      url := 'https://fsxafpuwvlsqijptslnd.supabase.co/functions/v1/retention-cleanup',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
                'x-audiochat-cron-token',
        (select decrypted_secret from vault.decrypted_secrets where name='audiochat_retention_cron_token_v84')
      ),
      body := '{}'::jsonb
    );
  $job$
);
