-- Migración adicional de Audiochat: webhook interno de mensajes a push.
-- La versión activa ya se ha aplicado en el proyecto Supabase audiochat.
-- Crea un secreto aleatorio en Vault y un trigger protegido para send-push.

create extension if not exists pg_net;

do $$
begin
  if not exists (select 1 from vault.secrets where name = 'audiochat_push_webhook_secret') then
    perform vault.create_secret(
      encode(gen_random_bytes(32), 'hex'),
      'audiochat_push_webhook_secret',
      'Shared secret for the Audiochat messages-to-push database trigger'
    );
  end if;
end
$$;

create or replace function public.audiochat_get_push_webhook_secret()
returns text language sql security definer set search_path = ''
as $$
  select decrypted_secret from vault.decrypted_secrets
  where name = 'audiochat_push_webhook_secret' limit 1;
$$;
revoke all on function public.audiochat_get_push_webhook_secret() from public, anon, authenticated;
grant execute on function public.audiochat_get_push_webhook_secret() to service_role;

create or replace function public.audiochat_notify_push_after_message()
returns trigger language plpgsql security definer
set search_path = public, vault, net
as $$
declare hook_secret text;
begin
  select decrypted_secret into hook_secret from vault.decrypted_secrets
  where name = 'audiochat_push_webhook_secret' limit 1;
  if hook_secret is null then
    raise warning 'Audiochat push webhook secret is missing from Vault';
    return new;
  end if;
  perform net.http_post(
    url := 'https://fsxafpuwvlsqijptslnd.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object('Content-Type','application/json','x-audiochat-hook-secret',hook_secret),
    body := jsonb_build_object('type','INSERT','table','messages','schema','public','record',to_jsonb(new),'old_record',null),
    timeout_milliseconds := 10000
  );
  return new;
end;
$$;
revoke all on function public.audiochat_notify_push_after_message() from public, anon, authenticated;

drop trigger if exists audiochat_send_push_after_insert on public.messages;
create trigger audiochat_send_push_after_insert
after insert on public.messages
for each row execute function public.audiochat_notify_push_after_message();

drop policy if exists push_tokens_deny_client_access on public.push_tokens;
create policy push_tokens_deny_client_access on public.push_tokens
for all to anon, authenticated using (false) with check (false);
