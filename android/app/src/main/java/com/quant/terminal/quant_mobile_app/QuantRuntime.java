package com.quant.terminal.quant_mobile_app;

import android.content.Context;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.dart.DartExecutor;

/** One process-owned engine shared by the screen and the monitoring service. */
final class QuantRuntime {
    private static FlutterEngine engine;

    static synchronized FlutterEngine getEngine(Context context) {
        if (engine == null) {
            Context appContext = context.getApplicationContext();
            engine = new FlutterEngine(appContext);
            MainActivity.installChannel(appContext, engine);
            engine.getDartExecutor().executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault());
            try {
                engine.getLifecycleChannel().appIsResumed();
            } catch (Exception ignored) {
            }
        }
        return engine;
    }

    static synchronized void ensureEngineResumed(Context context) {
        try {
            FlutterEngine current = getEngine(context);
            if (current != null) {
                current.getLifecycleChannel().appIsResumed();
            }
        } catch (Exception ignored) {
        }
    }
}
