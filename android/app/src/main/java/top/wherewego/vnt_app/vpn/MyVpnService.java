package top.wherewego.vnt_app.vpn;

import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.VpnService;
import android.os.Build;
import android.os.ParcelFileDescriptor;
import android.system.OsConstants;
import android.util.Log;

import java.io.IOException;

import io.flutter.plugin.common.MethodChannel;
import top.wherewego.vnt_app.FlutterMethodChannel;
import top.wherewego.vnt_app.MainActivity;
import top.wherewego.vnt_app.MyTileService;
import top.wherewego.vnt_app.VntWidget;

public class MyVpnService extends VpnService {
    private static final String TAG = "MyVpnService";
    private static ParcelFileDescriptor vpnInterface;
    private volatile static MyVpnService vpnService;

    public static DeviceConfig pendingConfig;


    @Override
    public synchronized int onStartCommand(Intent intent, int flags, int startId) {
        vpnService = this;
        new Thread(() -> {
            try {
                int fd = startVpn(pendingConfig);
                FlutterMethodChannel.callSuccess(fd);
            } catch (SecurityException e) {
                Log.e(TAG, "VPN conflict - another VPN is active", e);
                FlutterMethodChannel.callError("检测到其他 VPN 正在运行，请先断开其他 VPN 后重试", e);
                stopSelf();
            } catch (Exception e) {
                Log.e(TAG, "Failed to start VPN: " + pendingConfig.toString(), e);
                FlutterMethodChannel.callError("启动 VPN 失败: " + e.getMessage(), e);
                stopSelf();
            }
        }).start();
        return START_STICKY;
    }

    @Override
    public void onCreate() {
        // Listen for connectivity updates
        IntentFilter ifConnectivity = new IntentFilter();
        ifConnectivity.addAction(ConnectivityManager.CONNECTIVITY_ACTION);
        super.onCreate();
    }

    public static void stopVpn() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            MyTileService.setState(false);
        }
        // 更新小组件状态为未连接
        if (vpnService != null) {
            VntWidget.updateAllWidgets(vpnService);
            // 更新通知栏状态
            top.wherewego.vnt_app.VntNotificationService.updateNotification(vpnService);
        }
        FlutterMethodChannel.stopVnt();
        if (vpnService != null) {
            vpnService.stopSelf();
        }
        if (vpnInterface != null) {
            try {
                vpnInterface.close();
            } catch (IOException e) {
                Log.e(TAG, "Error closing existing VPN interface", e);
            }
        }
    }

    private int startVpn(DeviceConfig config) throws PackageManager.NameNotFoundException {
        // 先关闭可能存在的旧 VPN 接口
        if (vpnInterface != null) {
            try {
                vpnInterface.close();
                vpnInterface = null;
            } catch (IOException e) {
                Log.e(TAG, "Error closing old VPN interface", e);
            }
        }
        
        Builder builder = new Builder();
        String ip = IpUtils.intToIpAddress(config.virtualIp);
        int prefixLength = IpUtils.subnetMaskToPrefixLength(config.virtualNetmask);
        String ipRoute = IpUtils.intToIpAddress(config.virtualGateway & config.virtualNetmask);
        builder
                .allowFamily(OsConstants.AF_INET)
                .allowFamily(OsConstants.AF_INET6)
                // 必须是阻塞模式：内核的 tun 读循环先 poll 等可读再 recv，
                // 非阻塞 fd 在 poll 报可读后仍可能偶发 EAGAIN，阻塞模式最稳。
                .setBlocking(true)
                .setMtu(config.mtu)
                .addAddress(ip, prefixLength)
                // 自己的流量不走网卡
                .addDisallowedApplication("top.wherewego.vnt_app")
                .addRoute(ipRoute, prefixLength);
        if (config.externalRoute != null) {
            for (DeviceConfig.Route routeItem : config.externalRoute) {
                int routePrefixLength = IpUtils.subnetMaskToPrefixLength(routeItem.netmask);
                String routeDest = IpUtils.intToIpAddress(routeItem.destination);
                builder.addRoute(routeDest, routePrefixLength);
            }
        }
        try {
            vpnInterface = builder.setSession("VNT")
                    .establish();
            if (vpnInterface == null) {
                // establish() 返回 null 说明有其他 VPN 正在运行
                Log.e(TAG, "VPN establish failed - another VPN may be active");
                throw new SecurityException("无法建立 VPN 连接。请先断开其他 VPN 应用，然后重试。");
            }
        } catch (SecurityException e) {
            Log.e(TAG, "Security exception - another VPN is active", e);
            throw e;
        } catch (Exception e) {
            Log.e(TAG, "Error establishing VPN interface", e);
            throw e;
        }
        // 交给内核的是这个 fd 的副本（不是 vpnInterface 自己的 fd）：
        // 副本归内核所有，由内核在读循环结束/重建时关闭；App 仍按原逻辑用
        // vpnInterface 关闭旧接口。两侧各关各的 fd 号，避免重复 close 同一个号码
        // ——内核关掉旧 fd 后，Android 很容易把同一号码复用到新建的 VPN 接口上，
        // 此时再关一次就会把关好的新接口一起关掉。
        //
        // android.system.Os.dup 只有 dup(FileDescriptor) 一个重载，没有 dup(int)，
        // 所以走 ParcelFileDescriptor.dup(FileDescriptor)：它内部就是 Os.dup，
        // 复制出一个全新的 fd 号；再用 detachFd() 把新 fd 从临时 PFD 上摘下来，
        // 避免这个临时对象被回收时顺手把新 fd 关掉。
        try {
            return ParcelFileDescriptor.dup(vpnInterface.getFileDescriptor())
                    .detachFd();
        } catch (IOException e) {
            Log.e(TAG, "Failed to dup tun fd", e);
            throw new RuntimeException("复制 VPN 文件描述符失败: " + e.getMessage(), e);
        }
    }

    @Override
    public void onDestroy() {
        super.onDestroy();
        stopVpn();
    }
}
