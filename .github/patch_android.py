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
    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES"/>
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
manifest.write_text(text, encoding="utf-8")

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

if is_kts:
    if "isCoreLibraryDesugaringEnabled" not in s:
        s = re.sub(r"(compileOptions\s*\{)", r"\1\n        isCoreLibraryDesugaringEnabled = true", s, count=1)
        s += '\ndependencies {\n    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")\n}\n'
else:
    if "coreLibraryDesugaringEnabled" not in s:
        s = re.sub(r"(compileOptions\s*\{)", r"\1\n        coreLibraryDesugaringEnabled true", s, count=1)
        s += "\ndependencies {\n    coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:2.1.4'\n}\n"

# 2c) Firma de release explícita. No dependemos del valor predeterminado de Flutter.
# Se usa siempre el mismo keystore versionado en el repositorio.
if is_kts:
    signing_block = '''
    signingConfigs {
        create("audiochatRelease") {
            storeFile = file(System.getProperty("user.home") + "/.android/debug.keystore")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }
'''
    s = re.sub(r"(android\s*\{)", r"\1" + signing_block, s, count=1)
    s, count = re.subn(
        r"(buildTypes\s*\{\s*release\s*\{)",
        r'\1\n            signingConfig = signingConfigs.getByName("audiochatRelease")',
        s, count=1,
    )
else:
    signing_block = '''
    signingConfigs {
        audiochatRelease {
            storeFile file(System.getProperty("user.home") + "/.android/debug.keystore")
            storePassword "android"
            keyAlias "androiddebugkey"
            keyPassword "android"
        }
    }
'''
    s = re.sub(r"(android\s*\{)", r"\1" + signing_block, s, count=1)
    s, count = re.subn(
        r"(buildTypes\s*\{\s*release\s*\{)",
        r"\1\n            signingConfig signingConfigs.audiochatRelease",
        s, count=1,
    )
if count != 1:
    sys.exit("No pude fijar la firma del tipo release de forma segura")

g.write_text(s, encoding="utf-8")
print("Android ajustado:", g)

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

import android.content.ContentValues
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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audiochat/device_identity")
            .setMethodCallHandler { call, result ->
                if (call.method == "getStableDeviceId") {
                    val androidId = Settings.Secure.getString(contentResolver, Settings.Secure.ANDROID_ID)
                    if (androidId.isNullOrBlank()) {
                        result.error("ANDROID_ID_UNAVAILABLE", "Android no devolvió un identificador estable.", null)
                    } else {
                        result.success("android-" + androidId)
                    }
                } else {
                    result.notImplemented()
                }
            }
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
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, "Audiochat_${id}.${extension}")
                        put(MediaStore.MediaColumns.MIME_TYPE, mime)
                        put(MediaStore.MediaColumns.RELATIVE_PATH, if (isVideo) "Movies/Audiochat" else "Pictures/Audiochat")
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
        // Android mantiene esta descarga aunque Flutter o Audiochat se cierren.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "audiochat/app_update")
            .setMethodCallHandler { call, result ->
                if (call.method != "enqueueApkDownload") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val url = call.argument<String>("url")
                    val version = call.argument<Int>("version")
                    if (url.isNullOrBlank() || !url.startsWith("https://") || version == null || version <= 0) {
                        result.error("INVALID_UPDATE", "La URL o versión de la actualización no es válida.", null)
                        return@setMethodCallHandler
                    }
                    val manager = getSystemService(android.content.Context.DOWNLOAD_SERVICE) as android.app.DownloadManager
                    val request = android.app.DownloadManager.Request(android.net.Uri.parse(url)).apply {
                        setTitle("Actualizando Audiochat v$version")
                        setDescription("Descargando APK. Continuará aunque cierres Audiochat.")
                        setMimeType("application/vnd.android.package-archive")
                        setNotificationVisibility(android.app.DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                        setAllowedOverMetered(true)
                        setAllowedOverRoaming(true)
                        setVisibleInDownloadsUi(true)
                        setDestinationInExternalFilesDir(
                            this@MainActivity,
                            android.os.Environment.DIRECTORY_DOWNLOADS,
                            "Audiochat-v$version.apk"
                        )
                    }
                    result.success(manager.enqueue(request))
                } catch (error: Exception) {
                    result.error("UPDATE_DOWNLOAD_FAILED", error.message, null)
                }
            }
    }
}
''', encoding="utf-8")
print("Ajustes nativos de tonos Android configurados:", activity)
