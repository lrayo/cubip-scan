package com.megadeep.cubip_scan

import android.view.KeyEvent
import com.megadeep.cubip_rfid.CubipRfidPlugin
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (CubipRfidPlugin.dispatchHardwareKeyEvent(event)) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }
}
