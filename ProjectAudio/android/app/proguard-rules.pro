# Release builds shrink and rename classes (R8). youtubedl-android loads its
# own classes and Apache Commons Compress (used to unpack the bundled Python
# and ffmpeg) by name, and maps yt-dlp's JSON with Jackson. Without these
# rules the engine fails to initialise in release builds only.
# Source: youtubedl-android's library/proguard-rules.pro.
-keep class com.yausername.** { *; }
-keep class org.apache.commons.compress.archivers.zip.** { *; }

# Jackson (VideoInfo / VideoFormat mapping) needs annotations and generics.
-keepattributes *Annotation*, Signature, InnerClasses, EnclosingMethod
-keep class com.fasterxml.jackson.** { *; }
-dontwarn com.fasterxml.jackson.databind.**
-dontwarn java.beans.**

# audio_service: media session, notification and the MediaBrowserService.
-keep class com.ryanheise.audioservice.** { *; }
-keep class androidx.media.** { *; }
