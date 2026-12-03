package my.app.Library;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.ObjectOutputStream;
import java.util.Hashtable;

import android.Manifest;
import android.content.Context;
import android.content.pm.PackageManager;
import android.telephony.TelephonyManager;

public class SystemInfo {

	Context ctx;
	TelephonyManager tm;
	
	public SystemInfo(Context c) {
		ctx = c;
		tm = (TelephonyManager) ctx.getSystemService(Context.TELEPHONY_SERVICE);
	}
	
		private boolean canReadPhoneState() {
		return ctx.checkSelfPermission(Manifest.permission.READ_PHONE_STATE)
				== PackageManager.PERMISSION_GRANTED;
	}

	public String getPhoneNumber() {
		if (!canReadPhoneState()) return null;
		try { return tm.getLine1Number(); } catch (SecurityException e) { return null; }
	}
	
	public String getIMEI() {
		if (!canReadPhoneState()) return null;
		try { return tm.getDeviceId(); } catch (SecurityException e) { return null; }
	}
	
	public String getCountryCode() {
		return tm.getNetworkCountryIso();
	}
	
	public String getOperatorName() {
		return tm.getNetworkOperatorName();
	}
	
	public String getSimCountryCode() {
		return tm.getSimCountryIso();
	}
	
	public String getSimOperatorName() {
		return tm.getSimOperatorName();
	}
	
	public String getSimSerial() {
		if (!canReadPhoneState()) return null;
		try { return tm.getSimSerialNumber(); } catch (SecurityException e) { return null; }
	}
	
	public byte[] getBasicInfos() {
		Hashtable<String, String> h = new Hashtable<String, String>();
		String res;
		res = getIMEI();
		if(res != null)
			h.put("IMEI", res);
		res = getPhoneNumber();
		if(res != null)
			h.put("PhoneNumber", res);
		res = getCountryCode();
		if(res != null)
			h.put("Country", res);
		res = getOperatorName();
		if(res != null)
			h.put("Operator",res);
		res = getSimCountryCode();
		if(res != null)
			h.put("SimCountry", res);
		res = getSimOperatorName();
		if(res != null)
			h.put("SimOperator", res);
		res= getSimSerial();
		if(res != null)
			h.put("SimSerial", res);
		
		try {
			ByteArrayOutputStream bos = new ByteArrayOutputStream();
			ObjectOutputStream out = new ObjectOutputStream(bos);
			out.writeObject(h);
			return bos.toByteArray();
		} catch (IOException e) {
			return null;
		}
	}
	

	
}
