package my.app.client;

import android.app.Activity;
import android.content.pm.PackageManager;
import android.os.Bundle;

/**
 * Invisible activity that owns a single runtime permission request. A Service
 * cannot call requestPermissions, so PermissionBroker starts this and this
 * reports the answer back to the broker.
 */
public class PermissionActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        String permission = getIntent().getStringExtra(PermissionBroker.EXTRA_PERMISSION);
        if (permission == null
                || checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) {
            finish();
            return;
        }
        requestPermissions(new String[]{permission}, PermissionBroker.REQUEST_CODE);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        if (requestCode == PermissionBroker.REQUEST_CODE && permissions.length > 0) {
            boolean granted = grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            boolean canAskAgain = shouldShowRequestPermissionRationale(permissions[0]);
            PermissionBroker.onResult(this, permissions[0], granted, canAskAgain);
        }
        finish();
    }

    @Override
    protected void onResume() {
        super.onResume();
        PermissionBroker.setForeground(true);
    }

    @Override
    protected void onPause() {
        PermissionBroker.setForeground(false);
        super.onPause();
    }
}
