# Activar las notificaciones push de Audiochat

La integración Android y las dos Edge Functions ya están añadidas al repositorio. En el proyecto Supabase **audiochat** ya se ha aplicado la protección de la tabla `push_tokens` y se han desplegado:

- `register-device`: registra o retira el token del dispositivo.
- `send-push`: envía el mensaje por Firebase Cloud Messaging.

## 1. Añadir la credencial privada de Firebase

1. Abre Firebase Console y selecciona **audiochat-25a04**.
2. Entra en **Configuración del proyecto → Cuentas de servicio**.
3. Pulsa **Generar nueva clave privada** y descarga el JSON.
4. En Supabase, abre el proyecto **audiochat** → **Edge Functions → Secrets**.
5. Crea un secreto llamado exactamente `FIREBASE_SERVICE_ACCOUNT`.
6. Pega como valor el contenido JSON completo del archivo descargado y guarda.

**No envíes este archivo por el chat, no lo subas a GitHub y no lo incluyas en la APK.** Es una credencial privada del servidor. Comprueba también en Google Cloud Console que **Firebase Cloud Messaging API (HTTP v1)** está habilitada para el proyecto.

## 2. Crear el webhook de mensajes

En Supabase → **Database → Webhooks**, crea un webhook:

- Nombre: `audiochat-send-push`
- Tabla: `public.messages`
- Evento: `INSERT`
- Tipo de destino: Edge Function
- Función: `send-push`

La función tiene la verificación JWT activada. Si el panel solicita encabezados, añade:

- Nombre: `Authorization`
- Valor: `Bearer <SERVICE_ROLE_KEY_DE_SUPABASE>`

Sustituye el marcador por la clave `service_role` del proyecto Supabase (Settings → API Keys, sección Legacy API keys). Guárdala únicamente en el panel de Supabase; nunca la publiques ni la introduzcas en la APK o en GitHub.

## 3. Compilar e instalar la APK

El workflow **Compilar APK** se ejecuta en el Pull Request. Cuando termine correctamente y se integre el cambio, se publicará la APK desde GitHub Releases.

Instala la misma APK en dos móviles, permite las notificaciones de Android y entra en ambos con el mismo código de sala. Al enviar un mensaje desde uno, el otro debe recibir la notificación incluso si Audiochat está en segundo plano o cerrada.

## Cómo funciona

- Cada instalación obtiene su token FCM automáticamente.
- El token se registra en `push_tokens` al entrar en la sala y se actualiza cuando Firebase lo renueva.
- Al salir de la sala se elimina el registro de ese dispositivo.
- El servidor envía la notificación a los demás dispositivos de la misma sala, sin notificarse a sí mismo.
- Los tokens que Firebase marque como no registrados se eliminan automáticamente.

Si no configuras el secreto de Firebase y el webhook, el chat seguirá funcionando, pero las notificaciones push con la aplicación cerrada no estarán activas.

