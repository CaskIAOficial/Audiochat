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


# 4) Tonos propios para los canales de notificación urgentes.
# Android requiere recursos sin extensión en res/raw; se generan en cada build.
raw = root / "src/main/res/raw"
raw.mkdir(parents=True, exist_ok=True)

def write_tone(filename, notes, sample_rate=44100):
    path = raw / filename
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(sample_rate)
        frames = bytearray()
        for frequency, duration in notes:
            count = int(sample_rate * duration)
            for i in range(count):
                # Ataque y caída suaves para evitar clics audibles.
                edge = min(1.0, i / 220, (count - i) / 440)
                sample = int(10500 * max(0.0, edge) * math.sin(2 * math.pi * frequency * i / sample_rate))
                frames.extend(struct.pack("<h", sample))
        wav.writeframes(frames)

write_tone("audiochat_important.wav", [(1046, 0.12), (0, 0.05), (1318, 0.16), (0, 0.05), (1760, 0.28)])
write_tone("audiochat_topic_important.wav", [(659, 0.18), (0, 0.08), (784, 0.18), (0, 0.08), (988, 0.32)])
write_tone("audiochat_buzzer.wav", [(392, 0.18), (0, 0.05), (392, 0.18), (0, 0.05), (523, 0.22), (0, 0.05), (659, 0.28)])
print("Tonos urgentes generados en", raw)


# 5) Puente nativo para abrir los ajustes de sonido de un canal Android.
# El usuario puede escoger cualquiera de los tonos del sistema para cada canal.
activity = pathlib.Path("android/app/src/main/kotlin/com/amigos/audio_chat/MainActivity.kt")
activity.parent.mkdir(parents=True, exist_ok=True)
activity.write_text('''package com.amigos.audio_chat

import android.content.Intent
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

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
    }
}
''', encoding="utf-8")
print("Ajustes nativos de tonos Android configurados:", activity)
