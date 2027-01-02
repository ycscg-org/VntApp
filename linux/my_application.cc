#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

#include <glib-unix.h>

// 单实例控制：Linux 上整套界面以 root 运行（AppRun 里经 pkexec 提权），
// 而 root 连不上用户会话总线，GApplication 依赖 D-Bus 的单实例机制会失效，
// 每次启动都会退化成各自独立的主实例。这里改用文件锁 + 信号，不依赖 D-Bus。
static int g_single_instance_fd = -1;

// 收到第二个实例发来的 SIGUSR1 后，把已有窗口重新显示出来。
static gboolean my_application_present_window(gpointer data) {
  GApplication* application = G_APPLICATION(data);
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows != nullptr) {
    GtkWindow* window = GTK_WINDOW(windows->data);
    gtk_widget_show(GTK_WIDGET(window));
    gtk_window_present(window);
  }
  return G_SOURCE_CONTINUE;
}

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // 已经有窗口时只把它重新呈现出来（例如被唤醒时），不再新建窗口；
  // “是否已有实例”的判定改由 local_command_line 里的文件锁负责。
  GtkWindow* existing_window =
      gtk_application_get_active_window(GTK_APPLICATION(application));
  if (existing_window != nullptr) {
    gtk_window_present(existing_window);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "vnt_app");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "vnt_app");
  }

  gtk_window_set_default_size(window, 1280, 720);
  gtk_widget_show(GTK_WIDGET(window));

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  // 先接住唤醒信号，避免第二个实例在启动阶段发来时被默认动作终止进程。
  g_unix_signal_add(SIGUSR1, my_application_present_window, application);

  // 用文件锁判定是否已有实例在运行。锁文件放在固定路径，
  // 与 AppImage 每次挂载到不同目录无关。
  const char* lock_path = "/tmp/.vnt-app-single-instance.lock";
  g_single_instance_fd = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
  if (g_single_instance_fd >= 0) {
    if (flock(g_single_instance_fd, LOCK_EX | LOCK_NB) == 0) {
      // 本进程是主实例：记录自己的 pid，并一直持有该 fd 直到进程退出。
      if (ftruncate(g_single_instance_fd, 0) == 0) {
        char pid_buf[32];
        int len = g_snprintf(pid_buf, sizeof(pid_buf), "%ld", (long)getpid());
        ssize_t written = pwrite(g_single_instance_fd, pid_buf, len, 0);
        (void)written;
      }
    } else if (errno == EWOULDBLOCK) {
      // 已有实例在运行：通知它把窗口显示出来，本进程随即退出。
      char owner_buf[32] = {0};
      if (pread(g_single_instance_fd, owner_buf, sizeof(owner_buf) - 1, 0) > 0) {
        pid_t owner = (pid_t)strtol(owner_buf, nullptr, 10);
        if (owner > 0) {
          kill(owner, SIGUSR1);
        }
      }
      close(g_single_instance_fd);
      g_single_instance_fd = -1;
      *exit_status = 0;
      return TRUE;
    }
  }

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_FLAGS_NONE,
                                     nullptr));
}
