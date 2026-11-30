# Audios por temas 🎤

Chat privado para dos personas: cada tema (Política, Gaming, Música…) es una sala de audios y mensajes. Notificaciones, contador de no escuchados por tema y velocidad 1x / 1.5x / 2x.

Tienes que hacer 3 cosas, una sola vez.

## 1. Crear el servidor gratis (Supabase), 5 minutos

1. Entra en https://supabase.com, crea cuenta y pulsa **New project** (ponle cualquier nombre y contraseña; región: Europa).
2. Cuando termine de crearse, abre **SQL Editor → New query**, pega todo el contenido de `supabase_setup.sql` y pulsa **Run**.
3. Ve a **Project Settings → API** y copia dos cosas:
   - **Project URL**
   - **anon / publishable key**

## 2. Subir el proyecto a GitHub

1. Crea un repositorio nuevo en GitHub (puede ser privado).
2. Sube **todo el contenido de esta carpeta** (incluida la carpeta oculta `.github`). Rama `main`.
3. En el repo: **Settings → Secrets and variables → Actions → New repository secret**. Crea dos:
   - `SUPABASE_URL` → la Project URL
   - `SUPABASE_ANON_KEY` → la key

## 3. Compilar e instalar

1. Pestaña **Actions** → **Compilar APK** → **Run workflow** (también se ejecuta solo al subir cambios). Tarda unos 5–8 minutos.
2. Cuando salga en verde, entra en **Releases** (columna derecha del repo) y descarga `app-release.apk` desde el móvil.
3. Ábrelo e instala (Android te pedirá permitir "instalar apps desconocidas").
4. Al abrir la app: pon tu nombre y un **código secreto largo** (ej. `pepe-y-yo-2026`). Tu amigo instala el mismo APK y pone **el mismo código**. Ya estáis en la misma sala.

## Cómo se usa

- **Nuevo tema** → creas "Gaming", "Política"… (hay sugerencias).
- Dentro de un tema: 🎤 para grabar (🗑️ cancela, ➤ envía) o escribe texto.
- En cada audio, el botón **1x** cambia la velocidad.
- El globo en la lista de temas indica cuántos mensajes no has visto.

## Límites a tener en cuenta

- **Notificaciones**: con Firebase y el webhook de Supabase configurados siguiendo [`PUSH_SETUP.md`](PUSH_SETUP.md), los mensajes también llegan mediante push cuando la app está en segundo plano o cerrada. Cada móvil se registra automáticamente.
- **Privacidad**: quien conozca tu código secreto puede entrar a la sala, así que usa uno largo y no lo compartas. Los audios están en un almacenamiento con enlaces públicos pero impredecibles.
- El plan gratuito de Supabase da 1 GB de audios; si se llena, se pueden borrar los antiguos desde el panel.


## Notificaciones push

Consulta [`PUSH_SETUP.md`](PUSH_SETUP.md) para completar una sola vez la configuración de Firebase y Supabase necesaria para enviar notificaciones push a los dispositivos de la sala.
