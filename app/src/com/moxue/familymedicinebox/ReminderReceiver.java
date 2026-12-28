package com.moxue.familymedicinebox;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Build;

import org.json.JSONArray;
import org.json.JSONObject;

import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

public class ReminderReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context ctx, Intent intent) {
        ReminderScheduler.ensureChannel(ctx);
        String today = new SimpleDateFormat("yyyy-MM-dd", Locale.US).format(new Date());
        try {
            JSONArray arr = new JSONArray(ReminderScheduler.load(ctx));
            NotificationManager nm = ctx.getSystemService(NotificationManager.class);
            int id = 2000;
            for (int i = 0; i < arr.length(); i++) {
                JSONObject o = arr.optJSONObject(i);
                if (o == null || !today.equals(o.optString("date"))) continue;
                Intent open = new Intent(ctx, MainActivity.class);
                open.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
                PendingIntent pi = PendingIntent.getActivity(ctx, id, open,
                        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
                Notification.Builder b = Build.VERSION.SDK_INT >= 26
                        ? new Notification.Builder(ctx, ReminderScheduler.CHANNEL)
                        : new Notification.Builder(ctx);
                Notification n = b.setSmallIcon(android.R.drawable.ic_dialog_info)
                        .setContentTitle(o.optString("title", "家庭药箱提醒"))
                        .setContentText(o.optString("body", ""))
                        .setStyle(new Notification.BigTextStyle().bigText(o.optString("body", "")))
                        .setContentIntent(pi)
                        .setAutoCancel(true)
                        .build();
                if (nm != null) nm.notify(id, n);
                id++;
            }
        } catch (Exception ignored) {
        }
        ReminderScheduler.scheduleNext(ctx);
    }
}
