# JNI 回调 / native 入口保护：
# Pokka Native 通过 JNI 按类名+方法名查找 PokkaNative 与 PokkaStreamCallback.onNativeChunk，
# release 构建被 R8 改名后会在运行时报 NoSuchMethodError（Java exception was thrown）。
-keep class com.meteor.kikoeruflutter.PokkaNative { *; }
-keep interface com.meteor.kikoeruflutter.PokkaStreamCallback { *; }
-keep class * implements com.meteor.kikoeruflutter.PokkaStreamCallback { *; }
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}

# Pokka TTS 通道注册入口（共享引擎 attach / MethodCallHandler）不被 R8 裁剪或改名。
-keep class com.meteor.kikoeruflutter.MainActivity { *; }
-keep class com.meteor.kikoeruflutter.PokkaTtsEngine { *; }
