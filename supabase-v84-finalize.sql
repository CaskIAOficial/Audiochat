-- Audiochat v84: fase final de seguridad.
-- EJECUTAR SOLO DESPUÉS de que los dos móviles estén actualizados y hayan iniciado sesión.
-- Bloquea el acceso anon a datos del chat y convierte audios en bucket privado.

begin;

do $$
declare members integer;
begin
  select count(*) into members from public.room_members where room = 'pinga';
  if members <> 2 then
    raise exception 'No se puede cerrar el acceso anon: deben estar vinculadas las dos cuentas (actuales: %)', members;
  end if;
end $$;

drop policy if exists "topics abiertos" on public.topics;
drop policy if exists "messages abiertos" on public.messages;
drop policy if exists "settings abiertos" on public.room_settings;
drop policy if exists "peticiones abiertas" on public.audio_requests;

update storage.buckets set public = false where id = 'audios';

drop policy if exists "subir audios" on storage.objects;
drop policy if exists "leer audios" on storage.objects;
drop policy if exists "borrar audios" on storage.objects;
drop policy if exists "v84 authenticated upload audios" on storage.objects;
drop policy if exists "v84 authenticated read audios" on storage.objects;
drop policy if exists "v84 authenticated update audios" on storage.objects;
drop policy if exists "v84 authenticated delete audios" on storage.objects;

create policy "v84 authenticated upload audios" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );

create policy "v84 authenticated read audios" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );

create policy "v84 authenticated update audios" on storage.objects
  for update to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  )
  with check (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );

create policy "v84 authenticated delete audios" on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'audios' and exists (
      select 1 from public.topics t
      where t.id::text = split_part(name, '/', 1)
        and public.audiochat_is_member(t.room)
    )
  );

commit;
