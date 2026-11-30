create table if not exists public.audiochat_admin_devices (
  device_id text primary key,
  created_at timestamptz not null default now()
);

alter table public.audiochat_admin_devices enable row level security;
revoke all on table public.audiochat_admin_devices from anon, authenticated;
grant all on table public.audiochat_admin_devices to service_role;

-- The first device that successfully registered push notifications is the owner device.
insert into public.audiochat_admin_devices (device_id)
select device_id
from public.push_tokens
order by updated_at asc
limit 1
on conflict (device_id) do nothing;
