# Mantém classes usadas via reflexão / Android components / JSON org.json
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod

# Preserva nomes de exceções de API usadas em logs/UI
-keep class com.zspeak.android.CloudApiException { *; }
-keep class com.zspeak.android.CloudApiException$* { *; }

# Evita avisos desnecessários do org.json / JDK
-dontwarn java.lang.invoke.**
-dontwarn javax.annotation.**
