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
activity_open = re.search(r'<activity\\b[^>]*android:name="[^"]*MainActivity"[^>]*>', text)
if activity_open:
    tag = activity_open.group(0)
    if 'android:launchMode=' not in tag:
        text = text.replace(tag, tag[:-1] + ' android:launchMode="singleTask">', 1)
    if 'android.intent.action.SEND' not in text:
        filters = '''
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
        text = text.replace('</activity>', filters + '        </activity>', 1)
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
// receive_sharing_intent usa Kotlin JVM 17; alinear Java solo en ese plugin.
// No modificar las tareas Java de los demás módulos Android.
subprojects {
    if (name == "receive_sharing_intent") {
        // Aplicar después de evaluar el plugin: su build.gradle fija Java 11.
        afterEvaluate {
            tasks.withType<org.gradle.api.tasks.compile.JavaCompile>().configureEach {
                sourceCompatibility = "17"
                targetCompatibility = "17"
            }
        }
    }
}
allprojects {
    tasks.configureEach {
        if (name.contains("lintVital", ignoreCase = true)) {
            enabled = false
        }
    }
}
"""
lint_groovy = """
// receive_sharing_intent usa Kotlin JVM 17; alinear Java solo en ese plugin.
// No modificar las tareas Java de los demás módulos Android.
subprojects {
    if (name == 'receive_sharing_intent') {
        // Aplicar después de evaluar el plugin: su build.gradle fija Java 11.
        afterEvaluate {
            tasks.withType(org.gradle.api.tasks.compile.JavaCompile).configureEach {
                sourceCompatibility = '17'
                targetCompatibility = '17'
            }
        }
    }
}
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
