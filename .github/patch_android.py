"""Ajusta el proyecto Android generado por `flutter create` para esta app."""
import pathlib
import re
import sys
import wave
import math
import struct

root = pathlib.Path("android/app")

# 1) Permisos y nombre de la app
manifest = root / "src/main/AndroidManifest.xml"
text = manifest.read_text(encoding="utf-8")
perms = """    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.RECORD_AUDIO"/>
    <uses-permission android:name="android.permission.CAMERA"/>
    <uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS"/>
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>
"""
queries = """    <queries>
        <intent>
            <action android:name="android.intent.action.VIEW"/>
            <data android:scheme="https"/>
        </intent>
    </queries>
"""
if "android.permission.RECORD_AUDIO" not in text:
    text = text.replace("<application", perms + queries + "    <application", 1)
text = re.sub(r'android:label="[^"]*"', 'android:label="Audios"', text, count=1)
# Busca y modifica exclusivamente el bloque de MainActivity. Se evita depender
# del orden de atributos del manifest generado por cada versión de Flutter.
activity_start = 0
activity_block = None
while True:
    candidate = text.find("<activity", activity_start)
    if candidate < 0:
        break
    tag_end = text.find(">", candidate)
    if tag_end < 0:
        break
    opening_tag = text[candidate:tag_end + 1]
    if "MainActivity" in opening_tag:
        close_tag = text.find("</activity>", tag_end)
        if close_tag < 0:
            sys.exit("MainActivity no tiene cierre </activity> en AndroidManifest.xml")
        activity_block = (candidate, tag_end + 1, close_tag)
        break
    activity_start = tag_end + 1

if activity_block is None:
    sys.exit("No se encontró MainActivity en AndroidManifest.xml")

block_start, tag_end, close_start = activity_block
opening_tag = text[block_start:tag_end]
if re.search(r'android:launchMode="[^"]*"', opening_tag):
    opening_tag = re.sub(
        r'android:launchMode="[^"]*"',
        'android:launchMode="singleTask"',
        opening_tag,
        count=1,
    )
else:
    opening_tag = opening_tag[:-1] + ' android:launchMode="singleTask">'
block_body = text[tag_end:close_start]
if "android.intent.action.SEND" not in block_body:
    block_body += '''
            <intent-filter>
                <action android:name="android.intent.action.SEND" />
                <category android:name="android.intent.category.DEFAULT" />
                <data android:mimeType="audio/*" />
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.SEND_MULTIPLE" />
                <category android:name="android.intent.category.DEFAULT" />
                <data android:mimeType="audio/*" />
            </intent-filter>
'''
text = text[:block_start] + opening_tag + block_body + text[close_start:]

# Verificación sobre el bloque ya modificado, sin asumir el orden de atributos.
verify_start = text.find("<activity", block_start)
verify_tag_end = text.find(">", verify_start)
verify_close = text.find("</activity>", verify_tag_end)
verified_block = text[verify_start:verify_close]
if ('android:launchMode="singleTask"' not in text[verify_start:verify_tag_end] or
    'android.intent.action.SEND' not in verified_block or
    'android.intent.action.SEND_MULTIPLE' not in verified_block or
    'android:mimeType="audio/*"' not in verified_block):
    sys.exit("No se pudieron configurar los intents SEND/SEND_MULTIPLE de audio en MainActivity")
manifest.write_text(text, encoding="utf-8")

# 1b) Llamadas en segundo plano: servicio en primer plano de tipo micrófono.
text = manifest.read_text(encoding="utf-8")
fg_perms = ""
for perm in (
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_MICROPHONE",
    "android.permission.WAKE_LOCK",
    "android.permission.ACCESS_WIFI_STATE",
    "android.permission.BLUETOOTH_CONNECT",
    "android.permission.SCHEDULE_EXACT_ALARM",
    "android.permission.USE_EXACT_ALARM",
    "android.permission.RECEIVE_BOOT_COMPLETED",
    "android.permission.VIBRATE",
):
    if perm not in text:
        fg_perms += '    <uses-permission android:name="%s"/>\n' % perm
if fg_perms:
    text = text.replace("<application", fg_perms + "    <application", 1)
if "ScheduledNotificationReceiver" not in text:
    receivers = (
        '        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver" />\n'
        '        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationBootReceiver">\n'
        '            <intent-filter>\n'
        '                <action android:name="android.intent.action.BOOT_COMPLETED"/>\n'
        '                <action android:name="android.intent.action.MY_PACKAGE_REPLACED"/>\n'
        '                <action android:name="android.intent.action.QUICKBOOT_POWERON" />\n'
        '                <action android:name="com.htc.intent.action.QUICKBOOT_POWERON"/>\n'
        '            </intent-filter>\n'
        '        </receiver>\n'
        '        <receiver android:exported="false" android:name="com.dexterous.flutterlocalnotifications.ActionBroadcastReceiver" />\n'
    )
    text = text.replace("</application>", receivers + "    </application>", 1)
if "CallForegroundService" not in text:
    service = '        <service android:name=".CallForegroundService" android:exported="false" android:foregroundServiceType="microphone"/>\n'
    if "</application>" not in text:
        sys.exit("No se encontro </application> en AndroidManifest.xml")
    text = text.replace("</application>", service + "    </application>", 1)
manifest.write_text(text, encoding="utf-8")
if "CallForegroundService" not in text or "FOREGROUND_SERVICE_MICROPHONE" not in text or "ScheduledNotificationBootReceiver" not in text:
    sys.exit("No se pudo declarar el servicio de llamada en el manifest")
print("Servicio de llamada declarado en el manifest")

# 2) Gradle (Kotlin DSL o Groovy según la versión de Flutter)
kts = root / "build.gradle.kts"
groovy = root / "build.gradle"
if kts.exists():
    g, is_kts = kts, True
elif groovy.exists():
    g, is_kts = groovy, False
else:
    sys.exit("No encuentro build.gradle(.kts) en android/app")

s = g.read_text(encoding="utf-8")
s = s.replace("flutter.minSdkVersion", "23")  # el micrófono necesita API 23+

# receive_sharing_intent compila Kotlin con JVM 17. Alinear también
# Java para evitar el error Gradle: Java 11 frente a Kotlin 17.
s = s.replace("JavaVersion.VERSION_11", "JavaVersion.VERSION_17")
# whisper_ggml requiere NDK 29; fijarlo evita que Gradle mezcle versiones.
if is_kts:
    s = s.replace("ndkVersion = flutter.ndkVersion", 'ndkVersion = "29.0.13113456"')
else:
    s = s.replace("ndkVersion flutter.ndkVersion", 'ndkVersion "29.0.13113456"')
if "ndkVersion" not in s:
    s = re.sub(
        r"(android\s*\{)",
        r'\1\n    ndkVersion = "29.0.13113456"' if is_kts else r'\1\n    ndkVersion "29.0.13113456"',
        s,
        count=1,
    )

if is_kts:
    if "isCoreLibraryDesugaringEnabled" not in s:
        s = re.sub(r"(compileOptions\s*\{)", r"\1\n        isCoreLibraryDesugaringEnabled = true", s, count=1)
        s += '\ndependencies {\n    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")\n}\n'
else:
    if "coreLibraryDesugaringEnabled" not in s:
        s = re.sub(r"(compileOptions\s*\{)", r"\1\n        coreLibraryDesugaringEnabled true", s, count=1)
        s += "\ndependencies {\n    coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:2.1.4'\n}\n"

g.write_text(s, encoding="utf-8")
print("Android ajustado:", g)

# 2c) Conserva la firma genérica que Gson necesita al leer la caché de
# notificaciones programadas. R8 la estaba eliminando en el APK release,
# provocando "Missing type parameter" dentro de loadScheduledNotifications().
proguard = root / "proguard-rules.pro"
proguard.write_text("""-keepattributes Signature
-keep,allowobfuscation,allowshrinking class com.google.gson.reflect.TypeToken
-keep,allowobfuscation,allowshrinking class * extends com.google.gson.reflect.TypeToken
""", encoding="utf-8")

s = g.read_text(encoding="utf-8")
if "proguard-rules.pro" not in s:
    if is_kts:
        pattern = r"(buildTypes\s*\{\s*release\s*\{)"
        rule = r'\1\n            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")'
    else:
        pattern = r"(buildTypes\s*\{\s*release\s*\{)"
        rule = r"\1\n            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'"
    s, count = re.subn(pattern, rule, s, count=1)
    if count != 1:
        sys.exit("No se pudo asociar proguard-rules.pro al build release")
    g.write_text(s, encoding="utf-8")
print("Reglas R8/Gson instaladas:", proguard)

# 2b) Activa Google Services para que Firebase Messaging lea google-services.json.
settings_kts = pathlib.Path("android/settings.gradle.kts")
settings_groovy = pathlib.Path("android/settings.gradle")
if settings_kts.exists():
    settings = settings_kts
    settings_text = settings.read_text(encoding="utf-8")
    if "com.google.gms.google-services" not in settings_text:
        settings_text = re.sub(
            r"(plugins\s*\{)",
            r'\1\n    id("com.google.gms.google-services") version "4.4.2" apply false',
            settings_text,
            count=1,
        )
        settings.write_text(settings_text, encoding="utf-8")
    app_text = g.read_text(encoding="utf-8")
    if 'id("com.google.gms.google-services")' not in app_text:
        app_text = re.sub(r"(plugins\s*\{)", r'\1\n    id("com.google.gms.google-services")', app_text, count=1)
        g.write_text(app_text, encoding="utf-8")
elif settings_groovy.exists():
    settings = settings_groovy
    settings_text = settings.read_text(encoding="utf-8")
    if "com.google.gms.google-services" not in settings_text:
        settings_text = re.sub(
            r"(plugins\s*\{)",
            r'\1\n    id "com.google.gms.google-services" version "4.4.2" apply false',
            settings_text,
            count=1,
        )
        settings.write_text(settings_text, encoding="utf-8")
    app_text = g.read_text(encoding="utf-8")
    if "com.google.gms.google-services" not in app_text:
        app_text = re.sub(r"(plugins\s*\{)", r'\1\n    id "com.google.gms.google-services"', app_text, count=1)
        g.write_text(app_text, encoding="utf-8")
else:
    sys.exit("No encuentro android/settings.gradle(.kts)")

# 3) Desactiva las comprobaciones "lint vital" de todos los módulos: en un plugin
#    (file_selector_android) la herramienta se rompe por dentro y tumba la compilación.
top_kts = pathlib.Path("android/build.gradle.kts")
top_groovy = pathlib.Path("android/build.gradle")
lint_kts = """
allprojects {
    tasks.configureEach {
        if (name.contains("lintVital", ignoreCase = true)) {
            enabled = false
        }
    }
}
"""
lint_groovy = """
allprojects {
    tasks.configureEach { t ->
        if (t.name.toLowerCase().contains('lintvital')) {
            t.enabled = false
        }
    }
}
"""
if top_kts.exists():
    top_kts.write_text(top_kts.read_text(encoding="utf-8") + lint_kts, encoding="utf-8")
    print("Lint vital desactivado en", top_kts)
elif top_groovy.exists():
    top_groovy.write_text(top_groovy.read_text(encoding="utf-8") + lint_groovy, encoding="utf-8")
    print("Lint vital desactivado en", top_groovy)
else:
    sys.exit("No encuentro android/build.gradle(.kts)")


# 5) Puente nativo para abrir los ajustes de sonido de un canal Android.
# El usuario puede escoger cualquiera de los tonos del sistema para cada canal.
activity = pathlib.Path("android/app/src/main/kotlin/com/amigos/audio_chat/MainActivity.kt")
activity.parent.mkdir(parents=True, exist_ok=True)
activity.write_text('''package com.amigos.audio_chat

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ContentValues
import android.content.Context
import android.media.AudioAttributes
import android.net.Uri
import android.content.ContentUris
import android.content.Intent
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audiochat/notification_settings")
            .setMethodCallHandler { call, result ->
                if (call.method == "openChannelSettings") {
                    val channelId = call.argument<String>("channelId")
                    if (channelId.isNullOrBlank()) {
                        result.error("INVALID_CHANNEL", "Falta el identificador del canal", null)
                    } else {
                        try {
                            val intent = Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                putExtra(Settings.EXTRA_CHANNEL_ID, channelId)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            result.success(null)
                        } catch (error: Exception) {
                            result.error("OPEN_SETTINGS_FAILED", error.message, null)
                        }
                    }
                } else {
                    result.notImplemented()
                }
            }

        // Servicio en primer plano para que la llamada no se corte al cambiar
        // de app ni con la pantalla apagada.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audiochat/call_service")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "start" -> {
                            val intent = Intent(this, CallForegroundService::class.java)
                            intent.putExtra("title", call.argument<String>("title") ?: "Llamada de voz")
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent) else startService(intent)
                            result.success(true)
                        }
                        "stop" -> {
                            stopService(Intent(this, CallForegroundService::class.java))
                            result.success(true)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("CALL_SERVICE_FAILED", error.message, null)
                }
            }

        // Recordatorios: zona horaria, permiso de No molestar y canales que lo saltan.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audiochat/reminders_native")
            .setMethodCallHandler { call, result ->
                try {
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    when (call.method) {
                        "timezone" -> result.success(java.util.TimeZone.getDefault().id)
                        "hasDndAccess" -> result.success(
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) nm.isNotificationPolicyAccessGranted else false
                        )
                        "openDndSettings" -> {
                            val intent = Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS)
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        }
                        "createBypassChannels" -> {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                val list = call.argument<List<Map<String, Any>>>("channels") ?: emptyList()
                                for (spec in list) {
                                    val id = spec["id"] as String
                                    if (nm.getNotificationChannel(id) != null) continue
                                    val name = spec["name"] as String
                                    val sound = spec["sound"] as String
                                    val pattern = (spec["pattern"] as List<*>).map { (it as Number).toLong() }.toLongArray()
                                    val ch = NotificationChannel(id, name, NotificationManager.IMPORTANCE_HIGH)
                                    ch.description = "Avisos de tus recordatorios"
                                    ch.enableVibration(true)
                                    ch.vibrationPattern = pattern
                                    val attrs = AudioAttributes.Builder()
                                        .setUsage(AudioAttributes.USAGE_ALARM)
                                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                                        .build()
                                    ch.setSound(Uri.parse("android.resource://" + packageName + "/raw/" + sound), attrs)
                                    ch.setBypassDnd(true)
                                    nm.createNotificationChannel(ch)
                                }
                            }
                            result.success(true)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("REMINDERS_NATIVE_FAILED", error.message, null)
                }
            }

        // Publica las fotos y vídeos recibidos en MediaStore para que aparezcan
        // en Google Fotos y en las aplicaciones de Galería del dispositivo.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audiochat/media_gallery")
            .setMethodCallHandler { call, result ->
                if (call.method != "saveMedia") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                        result.error("ANDROID_VERSION", "Guardar automáticamente en galería requiere Android 10 o superior.", null)
                        return@setMethodCallHandler
                    }
                    val path = call.argument<String>("path")
                    val id = call.argument<String>("id")
                    val mime = call.argument<String>("mimeType")
                    if (path.isNullOrBlank() || id.isNullOrBlank() || mime.isNullOrBlank() ||
                        (!mime.startsWith("image/") && !mime.startsWith("video/"))) {
                        result.error("INVALID_MEDIA", "Datos de foto o vídeo no válidos.", null)
                        return@setMethodCallHandler
                    }
                    val source = File(path)
                    if (!source.exists() || source.length() <= 0L) {
                        result.error("FILE_MISSING", "El archivo multimedia no está disponible.", null)
                        return@setMethodCallHandler
                    }
                    val isVideo = mime.startsWith("video/")
                    val collection = if (isVideo) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                                     else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
                    val extension = source.extension.ifBlank { if (isVideo) "mp4" else "jpg" }
                    val displayName = "Audiochat_${id}.${extension}"
                    val relativePath = if (isVideo) "Movies/Audiochat" else "Pictures/Audiochat"
                    // La clave de galería puede haberse perdido al borrar los datos
                    // de la app. Buscar por ID evita volver a crear una copia duplicada.
                    val existingUri = contentResolver.query(
                        collection,
                        arrayOf(MediaStore.MediaColumns._ID),
                        "${MediaStore.MediaColumns.DISPLAY_NAME} = ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} = ? AND ${MediaStore.MediaColumns.IS_PENDING} = 0",
                        arrayOf(displayName, relativePath),
                        null
                    )?.use { cursor ->
                        if (cursor.moveToFirst()) {
                            val existingId = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID))
                            ContentUris.withAppendedId(collection, existingId)
                        } else null
                    }
                    if (existingUri != null) {
                        result.success(existingUri.toString())
                        return@setMethodCallHandler
                    }
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
                        put(MediaStore.MediaColumns.MIME_TYPE, mime)
                        put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
                        put(MediaStore.MediaColumns.IS_PENDING, 1)
                    }
                    val uri = contentResolver.insert(collection, values)
                        ?: throw IllegalStateException("Android no pudo crear el elemento de galería.")
                    try {
                        contentResolver.openOutputStream(uri, "w")!!.use { output ->
                            FileInputStream(source).use { input -> input.copyTo(output) }
                        }
                        val published = ContentValues().apply {
                            put(MediaStore.MediaColumns.IS_PENDING, 0)
                        }
                        contentResolver.update(uri, published, null, null)
                        result.success(uri.toString())
                    } catch (error: Exception) {
                        contentResolver.delete(uri, null, null)
                        throw error
                    }
                } catch (error: Exception) {
                    result.error("GALLERY_SAVE_FAILED", error.message, null)
                }
            }
    }
}
''', encoding="utf-8")
print("Ajustes nativos de tonos Android configurados:", activity)


# 6) Servicio en primer plano de la llamada (micrófono + CPU + Wi-Fi activos).
service_kt = pathlib.Path("android/app/src/main/kotlin/com/amigos/audio_chat/CallForegroundService.kt")
service_kt.write_text('''package com.amigos.audio_chat

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

class CallForegroundService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra("title") ?: "Llamada de voz"
        val channelId = "audiochat_call"
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(channelId, "Llamadas en curso", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        val pending = PendingIntent.getActivity(
            this, 0, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(this, channelId)
                      else Notification.Builder(this)
        val notification = builder
            .setSmallIcon(android.R.drawable.sym_action_call)
            .setContentTitle(title)
            .setContentText("Llamada en curso. Toca para volver")
            .setOngoing(true)
            .setUsesChronometer(true)
            .setWhen(System.currentTimeMillis())
            .setContentIntent(pending)
            .build()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(4711, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(4711, notification)
            }
        } catch (error: Exception) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            if (wakeLock == null) {
                val power = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "audiochat:call").apply {
                    setReferenceCounted(false)
                    acquire(4 * 60 * 60 * 1000L)
                }
            }
            if (wifiLock == null) {
                val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                wifiLock = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "audiochat:call").apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
        } catch (error: Exception) {
            // Sin bloqueos la llamada sigue, pero puede cortarse con la pantalla apagada.
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        try { wakeLock?.let { if (it.isHeld) it.release() } } catch (error: Exception) {}
        try { wifiLock?.let { if (it.isHeld) it.release() } } catch (error: Exception) {}
        wakeLock = null
        wifiLock = null
        super.onDestroy()
    }
}
''', encoding="utf-8")
print("Servicio de llamada escrito:", service_kt)


# 7) Sonidos de los recordatorios (uno distinto por nivel) y reglas para que
#    R8 no borre los recursos raw que solo se usan por nombre.
raw = pathlib.Path("android/app/src/main/res/raw")
raw.mkdir(parents=True, exist_ok=True)
RATE = 22050


def _tone(freq, dur, vol=0.6, fade=0.02):
    n = int(RATE * dur)
    out = []
    for i in range(n):
        t = i / RATE
        env = min(1.0, t / fade, (dur - t) / fade)
        v = vol * env * (math.sin(2 * math.pi * freq * t) + 0.35 * math.sin(2 * math.pi * freq * 2 * t)) / 1.35
        out.append(int(max(-1.0, min(1.0, v)) * 32767))
    return out


def _gap(dur):
    return [0] * int(RATE * dur)


def _write(name, samples):
    with wave.open(str(raw / (name + ".wav")), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", x) for x in samples))


def _wave(freq, dur, vol, kind):
    n = int(RATE * dur)
    out = []
    for i in range(n):
        t = i / RATE
        env = min(1.0, t / 0.015, (dur - t) / 0.015)
        x = math.sin(2 * math.pi * freq * t)
        if kind == "bell":
            x = (x + 0.4 * math.sin(2 * math.pi * freq * 2.01 * t)) / 1.4 * math.exp(-3.0 * t / dur)
            env = min(1.0, t / 0.005)
        elif kind == "square":
            x = 1.0 if x >= 0 else -1.0
            x *= 0.7
        out.append(int(max(-1.0, min(1.0, vol * env * x)) * 32767))
    return out


# 3 prioridades x 4 niveles. Normal: pitidos limpios. Importante: campana de
# dos notas. Urgente: sirena de onda cuadrada. Cada nivel dura mas que el anterior.
_names = []
for _p, _kind, _notes in (("n", "sine", (660, 880)), ("i", "bell", (880, 1175)), ("u", "square", (900, 1300))):
    for _t in range(4):
        _reps = (1, 2, 3, 5)[_t]
        _s = []
        for _r in range(_reps):
            for _f in _notes:
                _s += _wave(_f, 0.18 + 0.03 * _t, 0.5 if _kind != "square" else 0.4, _kind) + _gap(0.05)
            _s += _gap(0.12)
        _write("rem_%s_%d" % (_p, _t), _s)
        _names.append("@raw/rem_%s_%d" % (_p, _t))
(raw / "keep.xml").write_text(
    '<?xml version="1.0" encoding="utf-8"?>\n'
    '<resources xmlns:tools="http://schemas.android.com/tools" '
    'tools:keep="' + ",".join(_names) + '" />\n',
    encoding="utf-8",
)
print("Sonidos de recordatorio generados:", sorted(x.name for x in raw.iterdir()))
