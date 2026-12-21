# AtlaLink — public API is called by name from apps; nothing reflective. Keep the public surface for R8 consumers.
-keep class to.atla.link.AtlaLink { public *; }
-keep class to.atla.link.AtlaDeepLink { *; }
