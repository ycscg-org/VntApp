import 'dart:io';
import 'dart:isolate';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';
import 'package:system_tray/system_tray.dart';
import 'package:window_manager/window_manager.dart';
import 'package:vnt_app/src/rust/frb_generated.dart';
import 'package:vnt_app/src/rust/api/vnt_api.dart';
import 'package:vnt_app/theme/app_theme.dart';
import 'package:vnt_app/theme/theme_provider.dart';
import 'package:vnt_app/pages/main_navigation_shell.dart';
import 'package:vnt_app/data_persistence.dart';
import 'package:vnt_app/vnt/vnt_manager.dart';
import 'package:vnt_app/utils/responsive_utils.dart';
import 'package:vnt_app/utils/log_utils.dart';
import 'package:vnt_app/network_config.dart';
import 'package:vnt_app/system_tray_manager.dart';
import 'package:vnt_app/config_manager.dart';

final SystemTray systemTray = SystemTray();
final AppWindow appWindow = AppWindow();

bool _startHidden = false;

bool _shouldStartHidden(List<String> args) {
  return Platform.isWindows &&
      args.any((arg) =>
          arg == '--startup-hidden' ||
          arg == '--startup-tray' ||
          arg == '--hidden' ||
          arg == '--minimized');
}

/// 检测是否是 Windows 10 或更高版本
bool isWindows10OrGreater() {
  if (!Platform.isWindows) return false;

  try {
    final version = Platform.operatingSystemVersion;
    // Windows 版本格式: "Microsoft Windows [Version 10.0.19045.5247]"
    // Windows 7: 6.1, Windows 8: 6.2, Windows 8.1: 6.3, Windows 10: 10.0
    final match = RegExp(r'(\d+)\.(\d+)').firstMatch(version);
    if (match != null) {
      final major = int.parse(match.group(1)!);
      return major >= 10;
    }
  } catch (e) {
    debugPrint('检测 Windows 版本失败: $e');
  }

  // 默认返回 true，使用自定义标题栏
  return true;
}

Future<void> main(List<String> args) async {
  _startHidden = _shouldStartHidden(args);

  // macOS 启动时先检查权限，在Flutter初始化之前
  // 避免显示窗口后再提示输入密码
  if (Platform.isMacOS) {
    final needsRestart = await MacOSPrivilegeManager.checkAndRequestPrivilegeOnStartup();
    if (needsRestart) {
      // app 正在以管理员权限重新启动，当前进程将退出
      return;
    }
  }

  // 权限检查通过后，再初始化Flutter
  WidgetsFlutterBinding.ensureInitialized();

  try {
    await copyLogConfig();
  } catch (e) {
    debugPrint('copyLogConfig catch $e');
  }

  try {
    await copyAppropriateDll();
  } catch (e) {
    debugPrint('copyAppropriateDll catch $e');
  }

  await RustLib.init();
  
  // Windows: 初始化配置管理器
  if (Platform.isWindows) {
    await ConfigManager().init();
  }

  // 初始化日志系统，所有平台统一使用log4rs
  try {
    // 使用统一的日志路径工具类获取日志目录
    final logDir = await LogUtils.getLogDirectory();
    debugPrint('日志目录: $logDir');

    // 确保日志目录存在
    final logsDirectory = Directory(logDir);
    if (!await logsDirectory.exists()) {
      await logsDirectory.create(recursive: true);
      debugPrint('创建日志目录: $logDir');
    }

    // 调用Rust层初始化日志
    final configPath = await DataPersistence().getConfigFilePath();
    initLogWithPath(logDir: logDir, configPath: configPath);
    debugPrint('日志系统初始化成功，日志目录: $logDir');
  } catch (e) {
    debugPrint('初始化日志系统失败: $e');
  }

  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    await windowManager.ensureInitialized();

    // macOS 使用系统原生标题栏（保留所有原生窗口功能）
    if (Platform.isMacOS) {
      // macOS 专用配置 - 使用系统标题栏
      WindowOptions windowOptions = const WindowOptions(
        size: Size(1000, 700),
        minimumSize: Size(800, 600),
        center: true,
        backgroundColor: Colors.transparent,
        skipTaskbar: false,
        titleBarStyle: TitleBarStyle.normal, // macOS 使用系统标题栏
      );

      await windowManager.waitUntilReadyToShow(windowOptions, () async {
        // 加载保存的窗口大小和位置
        final windowSize = await DataPersistence().loadWindowSize();
        if (windowSize != null) {
          await windowManager.setSize(windowSize);
        }
        
        final windowPosition = await DataPersistence().loadWindowPosition();
        if (windowPosition != null) {
          await windowManager.setPosition(windowPosition);
        }

        // 设置窗口标题
        await windowManager.setTitle('VNT App');

        // macOS: 由于以root权限运行，隐藏最小化和最大化按钮,只保留关闭按钮
        // 这是因为macOS安全限制导致这些按钮无法正常工作
        await windowManager.setMinimizable(false);
        await windowManager.setMaximizable(false);

        // 显示窗口
        await appWindow.show();
      });
    } else {
      // Windows 和 Linux 保持原有逻辑
      final windowSize = await DataPersistence().loadWindowSize();
      final windowPosition = await DataPersistence().loadWindowPosition();
      windowManager.setTitle('VNT App');

      // 只在 Windows 10+ 上使用自定义标题栏，Windows 7 使用系统标题栏
      if (!Platform.isWindows || isWindows10OrGreater()) {
        await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
      }

      if (windowSize != null) {
        await windowManager.setSize(windowSize);
      }
      
      if (windowPosition != null) {
        await windowManager.setPosition(windowPosition);
      }

      windowManager.waitUntilReadyToShow().then((_) async {
        if (Platform.isWindows && _startHidden) {
          await windowManager.setSkipTaskbar(true);
          await windowManager.hide();
        } else if (Platform.isLinux) {
          // Linux 上窗口的显示/隐藏统一交给 window_manager，
          // 与托盘菜单“显示主界面”里的 windowManager.show() 对称，
          // 避免用 bitsdojo_window 隐藏、却用 window_manager 恢复导致唤不回来
          await windowManager.show();
        } else {
          await appWindow.show();
        }
      });
    }
  }

  if (Platform.isAndroid) {
    VntAppCall.init();
  }

  runApp(const VntApp());
}

class VntApp extends StatefulWidget {
  const VntApp({super.key});

  @override
  State<VntApp> createState() => _VntAppState();
}

class _VntAppState extends State<VntApp> {
  ThemeMode _themeMode = ThemeMode.system;
  Color _customThemeColor = AppTheme.primaryColor; // 默认主题色

  @override
  void initState() {
    super.initState();
    _loadThemeMode();
    _loadCustomThemeColor();
  }

  Future<void> _loadThemeMode() async {
    final savedMode = await DataPersistence().loadThemeMode();
    if (savedMode != null && mounted) {
      setState(() {
        _themeMode = savedMode;
      });
    }
  }

  Future<void> _loadCustomThemeColor() async {
    final savedColor = await DataPersistence().loadCustomThemeColor();
    if (savedColor != null && mounted) {
      setState(() {
        _customThemeColor = savedColor;
      });
    }
  }

  void _setThemeMode(ThemeMode mode) {
    setState(() {
      _themeMode = mode;
    });
    DataPersistence().saveThemeMode(mode);
  }

  void _setCustomThemeColor(Color color) {
    setState(() {
      _customThemeColor = color;
    });
    DataPersistence().saveCustomThemeColor(color);
  }

  @override
  Widget build(BuildContext context) {
    return ThemeProvider(
      themeMode: _themeMode,
      setThemeMode: _setThemeMode,
      customThemeColor: _customThemeColor,
      setCustomThemeColor: _setCustomThemeColor,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'VNT App',
        // 添加本地化支持
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: const [
          Locale('zh', 'CN'), // 简体中文
          Locale('zh', 'Hans'), // 简体中文
          Locale('en', ''), // 英文
        ],
        locale: const Locale('zh', 'CN'), // 默认使用中文
        theme: AppTheme.createLightTheme(_customThemeColor),
        darkTheme: AppTheme.createDarkTheme(_customThemeColor),
        themeMode: _themeMode,
        home: PopScope(
          canPop: false,
          onPopInvoked: (didPop) {
            if (didPop) return;
            if (Platform.isAndroid) {
              VntAppCall.moveTaskToBack();
            }
          },
          child: const MainApp(),
        ),
      ),
    );
  }
}

class MainApp extends StatefulWidget {
  const MainApp({super.key});

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> with WindowListener {
  bool rememberChoice = false;

  @override
  void initState() {
    super.initState();

    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      initSystemTray();
      // 设置窗口关闭拦截
      windowManager.setPreventClose(true);
      windowManager.addListener(this);
    }

    // 设置Android启动回调
    // 当从磁贴点击启动时，自动连接指定配置或默认配置
    VntAppCall.setStartCall((String? configKey) async {
      try {
        final dataPersistence = DataPersistence();

        // 如果没有指定配置key，尝试从磁贴获取
        String? targetKey = configKey;
        if (targetKey == null || targetKey.isEmpty) {
          // 检查是否从磁贴长按选择了配置
          targetKey = await VntAppCall.getTileConfigKey();
          debugPrint('从磁贴获取配置key: $targetKey');
        }

        // 如果还是没有，使用默认配置
        if (targetKey == null || targetKey.isEmpty) {
          targetKey = await dataPersistence.loadDefaultKey();
          if (targetKey == null || targetKey.isEmpty) {
            debugPrint('磁贴启动：未设置默认配置');
            return;
          }
        }

        final configs = await dataPersistence.loadData();
        final config = configs.where((c) => c.itemKey == targetKey).firstOrNull;

        if (config == null) {
          debugPrint('磁贴启动：配置不存在 (key: $targetKey)');
          return;
        }

        // 如果当前已有连接，先断开所有连接
        if (vntManager.hasConnection()) {
          debugPrint('磁贴启动：检测到已有连接，先断开所有连接');
          await vntManager.removeAll();
          // 等待更长时间确保断开完成和VPN资源释放
          await Future.delayed(const Duration(milliseconds: 1000));
          debugPrint('磁贴启动：断开完成，准备连接新配置');
        }

        // 检查是否正在连接
        if (vntManager.isConnecting()) {
          debugPrint('磁贴启动：正在连接中，跳过');
          return;
        }

        // 开始连接
        debugPrint('磁贴启动：开始连接配置 [${config.configName}] (key: ${config.itemKey})');
        final receivePort = ReceivePort();

        receivePort.listen((msg) {
          if (msg is String) {
            if (msg == 'success') {
              debugPrint('磁贴启动：连接成功');
              // 连接成功，更新磁贴和小组件状态
              VntAppCall.updateWidgetAndTile(true);
              // 更新Windows托盘
              if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
                SystemTrayManager().updateMenu();
                SystemTrayManager().updateTooltip();
              }
            } else if (msg == 'stop') {
              vntManager.remove(config.itemKey);
              debugPrint('磁贴启动：连接失败或停止');
              // 连接停止，更新磁贴和小组件状态
              VntAppCall.updateWidgetAndTile(vntManager.hasConnection());
              // 更新Windows托盘
              if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
                SystemTrayManager().updateMenu();
                SystemTrayManager().updateTooltip();
              }
            }
          } else if (msg is RustErrorInfo) {
            // Disconnect 和 Warn 类型不销毁连接，Rust 层会自动重连
            if (msg.code == RustErrorType.disconnect || msg.code == RustErrorType.warn) {
              debugPrint('磁贴启动：连接错误（非致命） - ${msg.msg}');
              // 不销毁连接，只显示提示
              return;
            }
            
            // 其他致命错误才销毁连接
            vntManager.remove(config.itemKey);
            debugPrint('磁贴启动：连接错误 - ${msg.msg}');
            // 连接错误，更新磁贴和小组件状态
            VntAppCall.updateWidgetAndTile(vntManager.hasConnection());
            // 更新Windows托盘
            if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
              SystemTrayManager().updateMenu();
              SystemTrayManager().updateTooltip();
            }
          }
        });

        await vntManager.create(config, receivePort.sendPort);
        debugPrint('磁贴启动：VntBox��建完成，等待连接结果');
      } catch (e) {
        debugPrint('磁贴启动连接失败: $e');
        // 连接异常，更新磁贴和小组件状态
        VntAppCall.updateWidgetAndTile(vntManager.hasConnection());
      }
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowResize() async {
    final size = await windowManager.getSize();
    DataPersistence().saveWindowSize(size);
  }

  @override
  void onWindowMove() async {
    final position = await windowManager.getPosition();
    DataPersistence().saveWindowPosition(position);
  }

  @override
  void onWindowClose() async {
    
    // macOS 显示特殊的确认对话框（说明由于安全限制无法最小化）
    if (Platform.isMacOS) {
      final shouldClose = await _showMacOSCloseConfirmationDialog();
      if (shouldClose == true) {
        // 退出应用：先断开连接再关闭
        await vntManager.removeAll();
        windowManager.setPreventClose(false);
        await windowManager.destroy();
        exit(0);
      }
      // 如果用户点击取消，什么都不做（窗口保持打开）
      return;
    }

    // Windows 和 Linux 保持原有的确认逻辑
    var isClose = await DataPersistence().loadCloseApp();
    
    if (isClose == null) {
      final shouldClose = await _showCloseConfirmationDialog();
      isClose = shouldClose;
    }
    
    if (isClose != null) {
      if (isClose) {
        // 退出应用：先断开连接再关闭
        debugPrint('退出应用');
        await vntManager.removeAll();
        windowManager.setPreventClose(false);
        if (Platform.isLinux) {
          // Linux 强制退出进程，避免残留
          await windowManager.destroy();
          exit(0);
        } else {
          appWindow.close();
        }
      } else {
        // 隐藏窗口：不断开连接
        debugPrint('隐藏到托盘');
        if (Platform.isLinux) {
          // 与 showMainWindow() 里的 windowManager.show() 保持对称。
          // 之前用 bitsdojo_window 的 appWindow.hide() 隐藏，托盘菜单却用
          // window_manager.show() 恢复，两个插件各记各的窗口状态，隐藏后唤不回来。
          await windowManager.setSkipTaskbar(true);
          await windowManager.hide();
        } else {
          appWindow.hide();
        }
      }
    }
  }

  /// macOS 专用的关闭确认对话框
  Future<bool?> _showMacOSCloseConfirmationDialog() async {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final result = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          backgroundColor: isDark ? AppTheme.darkCardBackground : AppTheme.lightCardBackground,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Text(
            '确认退出',
            style: TextStyle(
              color: isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary,
            ),
          ),
          content: Text(
            '由于 macOS 安全限制，应用无法最小化。\n\n你确认要退出程序吗？',
            style: TextStyle(
              color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(
                '取消',
                style: TextStyle(
                  fontSize: context.fontXSmall,
                  color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
                ),
              ),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(context).pop(true),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.errorColor,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: Text('退出应用', style: TextStyle(fontSize: context.fontXSmall)),
            ),
          ],
        );
      },
    );

    return result;
  }

  Future<bool?> _showCloseConfirmationDialog() async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primaryColor = Theme.of(context).primaryColor;

    final result = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) {
            return AlertDialog(
              backgroundColor: isDark ? AppTheme.darkCardBackground : AppTheme.lightCardBackground,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Text(
                '确认关闭',
                style: TextStyle(
                  color: isDark ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary,
                ),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '你确定要关闭应用吗？',
                    style: TextStyle(
                      color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Checkbox(
                        value: rememberChoice,
                        onChanged: (bool? value) {
                          setState(() {
                            rememberChoice = value ?? false;
                          });
                        },
                        activeColor: primaryColor,
                      ),
                      Text(
                        '记住此操作',
                        style: TextStyle(
                          fontSize: context.fontXSmall,
                          color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: Text(
                    '隐藏到托盘',
                    style: TextStyle(
                      fontSize: context.fontXSmall,
                      color: isDark ? AppTheme.darkTextSecondary : AppTheme.lightTextSecondary,
                    ),
                  ),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.errorColor,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  child: Text('退出应用', style: TextStyle(fontSize: context.fontXSmall)),
                ),
              ],
            );
          },
        );
      },
    );

    if (rememberChoice && result != null) {
      DataPersistence().saveCloseApp(result);
    }
    return result;
  }

  void _onThemeChanged() {
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return MainNavigationShell(onThemeChanged: _onThemeChanged);
  }
}

/// 准备 Linux 托盘图标文件，返回图标路径，并把路径存进 [SystemTrayManager.linuxTrayIconPath]。
///
/// 不再把图标放进 /tmp：systemd-tmpfiles 会定时清理 /tmp，图标文件一旦消失，
/// 之后刷新托盘时 libappindicator 取不到图标，会把图标状态置为 PASSIVE，
/// 托盘图标连同菜单一起消失，用户就再也回不到界面。
Future<String> prepareLinuxTrayIcon() async {
  final byteData = await rootBundle.load('assets/app_icon.png');
  final iconBytes = byteData.buffer.asUint8List();

  Future<bool> writeIcon(File file) async {
    try {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(iconBytes);
      // 设置权限为 644（所有用户可读）
      await Process.run('chmod', ['644', file.path]);
      return true;
    } catch (e) {
      debugPrint('写入托盘图标失败(${file.path}): $e');
      return false;
    }
  }

  // 首选应用数据目录（不会被系统清理）
  try {
    final supportDir = await getApplicationSupportDirectory();
    final candidate = File('${supportDir.path}/tray_icon.png');
    if (await writeIcon(candidate)) {
      SystemTrayManager().linuxTrayIconPath = candidate.path;
      return candidate.path;
    }
  } catch (e) {
    debugPrint('获取应用数据目录失败: $e');
  }

  // 退回 /tmp
  final fallback = File('/tmp/vnt_app_icon.png');
  if (await writeIcon(fallback)) {
    SystemTrayManager().linuxTrayIconPath = fallback.path;
    return fallback.path;
  }

  // 最后退回打包进应用的资源路径
  SystemTrayManager().linuxTrayIconPath = null;
  return 'assets/app_icon.png';
}

Future<void> initSystemTray() async {
  String path;
  
  if (Platform.isLinux) {
    path = await prepareLinuxTrayIcon();
  } else {
    path = Platform.isWindows ? 'assets/app_icon.ico' : 'assets/app_icon.png';
  }

  // 初始化系统托盘
  await systemTray.initSystemTray(
    title: "VNT",
    toolTip: "VNT - Virtual Network Tool",
    iconPath: path,
  );

  // 初始化 SystemTrayManager，传入全局的 systemTray 实例
  final trayManager = SystemTrayManager();
  trayManager.initialize(systemTray);

  // 更新菜单
  await trayManager.updateMenu();

  // 注册事件处理器
  //
  // 注意：Linux 下 system_tray 走 libappindicator（StatusNotifierItem）实现，
  // 该协议不会把托盘图标的点击/右键事件回传给应用（插件在 Linux 端也没有这条上报路径），
  // 点击图标是由桌面面板直接弹出上面注册的上下文菜单。
  // 所以 Linux 上请通过托盘菜单里的“显示主界面”把窗口唤回，不要指望单击图标能直接回窗口。
  systemTray.registerSystemTrayEventHandler((eventName) {
    if (eventName == kSystemTrayEventClick) {
      if (Platform.isWindows) {
        SystemTrayManager().showMainWindow();
      } else if (Platform.isLinux) {
        // Linux 上当前不会触发；保留正确语义，待插件补齐后即可生效
        SystemTrayManager().showMainWindow();
      } else {
        systemTray.popUpContextMenu();
      }
    } else if (eventName == kSystemTrayEventRightClick) {
      if (Platform.isWindows) {
        systemTray.popUpContextMenu();
      } else {
        SystemTrayManager().showMainWindow();
      }
    }
  });
}

String getArchitecture() {
  if (Platform.isWindows) {
    return Platform.environment['PROCESSOR_ARCHITECTURE']!.toLowerCase();
  }
  return 'unknown';
}

Future<void> copyAppropriateDll() async {
  if (!Platform.isWindows) return;

  final arch = getArchitecture();
  String dllPath;

  switch (arch) {
    case 'x86_64':
    case 'amd64':
      dllPath = 'dlls/amd64/wintun.dll';
      break;
    case 'arm':
      dllPath = 'dlls/arm/wintun.dll';
      break;
    case 'aarch64':
    case 'arm64':
      dllPath = 'dlls/arm64/wintun.dll';
      break;
    case 'i386':
    case 'i686':
    case 'x86':
      dllPath = 'dlls/x86/wintun.dll';
      break;
    default:
      throw UnsupportedError('Unsupported architecture: $arch');
  }

  final dllFile = File('wintun.dll');
  final sourceFile = File(dllPath);
  await sourceFile.copy(dllFile.path);
}

Future<void> copyLogConfig() async {
  if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
    return;
  }
  final logConfigFile = File('logs/log4rs.yaml');
  if (!logConfigFile.parent.existsSync()) {
    await logConfigFile.parent.create();
  }

  if (await logConfigFile.exists()) {
    debugPrint('日志配置已存在');
    return;
  }

  final byteData = await rootBundle.load('assets/log4rs.yaml');
  await logConfigFile.writeAsBytes(byteData.buffer
      .asUint8List(byteData.offsetInBytes, byteData.lengthInBytes));
}
