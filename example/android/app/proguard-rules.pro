# ML Kit creates these classes by reflection. Without this rule R8 strips their
# constructors in release builds, and every face detection fails.
-keep class * implements com.google.firebase.components.ComponentRegistrar { <init>(); }
