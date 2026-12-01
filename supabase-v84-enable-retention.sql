-- Audiochat v84: activar limpieza SOLO después de desplegar y validar
-- supabase/functions/retention-cleanup/index.ts y confirmar que ambos móviles
-- han iniciado sesión y están registrando ACK de descarga.
select cron.unschedule(jobid)
from cron.job
where jobname = 'audiochat-retention-cleanup';

select cron.schedule(
  'audiochat-retention-cleanup',
  '*/5 * * * *',
  $job$
    select net.http_post(
      url := 'https://fsxafpuwvlsqijptslnd.supabase.co/functions/v1/retention-cleanup',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'x-audiochat-cron-token',
        (select decrypted_secret
         from vault.decrypted_secrets
         where name = 'audiochat_retention_cron_token_v84')
      ),
      body := '{}'::jsonb
    );
  $job$
);
