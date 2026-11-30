# Activar las notificaciones push de Audiochat

La APK ya incluye Firebase Messaging y registra cada instalación automáticamente. Para que el servidor pueda enviar notificaciones cuando la aplicación está cerrada, hay que completar **una sola vez** la configuración de Supabase y Firebase.

## 1. Aplicar la tabla de dispositivos en Supabase

1. Abre tu proyecto de Supabase.
2. Entra en **SQL Editor → New query**.
3. Copia y ejecuta el contenido completo de `supabase_push_setup.sql`.

La tabla guarda los tokens FCM por sala y dispositivo. No se permite que los clientes anon/authenticated lean esos tokens.

## 2. Crear la clave privada de servidor de Firebase

1. Abre Firebase Console y selecciona el proyecto **audiochat-25a04**.
2. Ve a **Configuración del proyecto → Cuentas de servicio**.
3. Pulsa **Generar nueva clave privada** y descarga el JSON.
4. En Google Cloud Console, comprueba que la **Firebase Cloud Messaging API (HTTP v1)** está habilitada.

**Importante:** este JSON de cuenta de servicio es una credencial privada. No lo subas a GitHub, no lo incluyas en la APK y no lo compartas por el chat.

## 3. Desplegar las dos Edge Functions

Instala e inicia sesión en Supabase CLI en tu ordenador. Desde la carpeta del repositorio ejecuta:

```bash
supabase link --project-ref TU_PROJECT_REF
supabase functions deploy register-device
supabase functions deploy send-push
supabase secrets set FIREBASE_SERVICE_ACCOUNT="$(cat RUTA/AL/service-account.json)"
```

- `TU_PROJECT_REF` es el identificador del proyecto Supabase (no el nombre de Firebase).
- Sustituye la ruta por la ubicación del JSON privado descargado en el paso 2.
- Supabase proporciona a las funciones `SUPABASE_URL` y `SUPABASE_SERVICE_ROLE_KEY`; no pongas esas claves en la aplicación.

## 4. Conectar los mensajes con la función de envío

En el panel de Supabase:

1. Abre **Database → Webhooks** y crea un webhook.
2. Nombre: `audiochat-send-push`.
3. Tabla: `public.messages`; evento: **INSERT**.
4. Tipo/destino: **Supabase Edge Function** `send-push`.
5. Si el panel solicita autorización, añade el encabezado:
   - `Authorization`: `Bearer TU_SUPABASE_SERVICE_ROLE_KEY`

El encabezado debe contener la clave service_role del proyecto Supabase. Guárdala solo en el panel de Supabase; nunca en el repositorio ni en la APK.

## 5. Comprobarlo

1. Ejecuta el workflow **Compilar APK** en GitHub y espera a que termine correctamente.
2. Instala la nueva APK en dos móviles y permite las notificaciones cuando Android lo pregunte.
3. Entra en ambos con el mismo código de sala.
4. Envía un mensaje desde uno. El otro móvil debe recibir la notificación incluso con Audiochat en segundo plano o cerrada.

Cada instalación obtiene su propio token FCM automáticamente. El token se vuelve a registrar cuando Firebase lo renueva y al entrar en la sala. Al cambiar de sala, la instalación se desregistra de la anterior.

## Seguridad y alcance

- El token FCM no se consulta desde la aplicación; solo lo gestionan las Edge Functions con la clave de servidor.
- La notificación se envía a los dispositivos de la misma sala, excepto al dispositivo que envió el mensaje.
- Los tokens que Firebase marque como no registrados se eliminan.
- El código de sala sigue siendo la credencial compartida de acceso que ya utiliza Audiochat. Quien conozca ese código puede entrar en la sala, igual que antes.
- Si no se completa la configuración de servidor de esta guía, el chat sigue funcionando, pero las notificaciones push con la app cerrada no estarán activas.
