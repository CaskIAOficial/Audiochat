# Activar las notificaciones push de Audiochat

La integración Android y el backend de notificaciones ya están preparados. En el proyecto Supabase **audiochat** ya se ha hecho lo siguiente:

- Protegida la tabla existente `push_tokens`; los clientes no pueden leer ni modificar tokens.
- Desplegada `register-device` para registrar/retirar automáticamente cada móvil.
- Desplegada `send-push` para enviar mensajes por Firebase Cloud Messaging.
- Activada la extensión `pg_net`.
- Creado un trigger `AFTER INSERT` en `public.messages` que llama a `send-push`.
- Generado y guardado un secreto aleatorio en Supabase Vault para autenticar esa llamada interna. No tienes que crear manualmente el webhook en el Dashboard.

## Único paso pendiente: credencial privada de Firebase

1. Abre Firebase Console y selecciona el proyecto **audiochat-25a04**.
2. Entra en **Configuración del proyecto → Cuentas de servicio**.
3. Pulsa **Generar nueva clave privada** y descarga el JSON.
4. Abre Supabase → proyecto **audiochat** → **Edge Functions → Secrets**.
5. Crea un secreto llamado exactamente `FIREBASE_SERVICE_ACCOUNT`.
6. Pega como valor el contenido JSON completo del archivo descargado y guarda.

**No envíes este archivo por el chat, no lo subas a GitHub y no lo incluyas en la APK.** Es una credencial privada del servidor. Comprueba también en Google Cloud Console que **Firebase Cloud Messaging API (HTTP v1)** está habilitada para el proyecto.

## Después de guardar el secreto

Instala la APK nueva en dos móviles, permite las notificaciones de Android y entra en ambos con el mismo código de sala. Al enviar un mensaje desde uno, el otro debe recibir la notificación incluso si Audiochat está en segundo plano o cerrada.

Cada instalación obtiene su token FCM automáticamente. Se registra al entrar en la sala, se actualiza al renovarse y se elimina al salir. El servidor envía la notificación a los demás móviles de esa sala, sin notificarse a sí mismo.

Si no configuras `FIREBASE_SERVICE_ACCOUNT`, el chat seguirá funcionando, pero el envío push fallará hasta añadir la credencial.
