#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "clipboard_bridge.h"
#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Fullscreen is owned by the window manager; retain the prior mode so a
// maximized window and an already-fullscreen window restore correctly.
struct FullscreenState {
  GtkWindow* window;
  FlView* view;
  gboolean leased = FALSE;
  gboolean was_fullscreen = FALSE;
  gboolean restore_fullscreen = FALSE;
};

static gboolean is_fullscreen(GtkWindow* window) {
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  return native && (gdk_window_get_state(native) & GDK_WINDOW_STATE_FULLSCREEN);
}

static void window_method_call(FlMethodChannel* channel, FlMethodCall* call, gpointer data) {
  auto* state = static_cast<FullscreenState*>(data);
  const gchar* method = fl_method_call_get_name(call);
  g_autoptr(FlValue) value = nullptr;
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "setTerminalWindowTransparency") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_INT ||
        fl_value_get_int(args) < 0 || fl_value_get_int(args) > 75) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new("bad_args", nullptr, nullptr));
    } else {
      const bool clear = fl_value_get_int(args) > 0;
      GdkRGBA background;
      gdk_rgba_parse(&background, clear ? "rgba(0,0,0,0)" : "#0B1120");
      gtk_widget_set_app_paintable(GTK_WIDGET(state->window), clear);
      fl_view_set_background_color(state->view, &background);
      gtk_widget_queue_draw(GTK_WIDGET(state->window));
    }
  } else if (g_strcmp0(method, "toggleTerminalFullscreen") == 0) {
    if (!state->leased) {
      if (is_fullscreen(state->window)) gtk_window_unfullscreen(state->window);
      else gtk_window_fullscreen(state->window);
    }
  } else if (g_strcmp0(method, "beginRdpFullscreen") == 0) {
    if (!state->leased) {
      state->was_fullscreen = is_fullscreen(state->window);
      state->leased = TRUE;
    }
    gtk_window_fullscreen(state->window);
    value = fl_value_new_bool(TRUE);
  } else if (g_strcmp0(method, "endRdpFullscreen") == 0) {
    if (state->leased) {
      state->leased = FALSE;
      state->restore_fullscreen = state->was_fullscreen && is_fullscreen(state->window);
      if (!state->was_fullscreen) gtk_window_unfullscreen(state->window);
    }
  } else if (g_strcmp0(method, "isRdpFullscreenRestored") == 0) {
    value = fl_value_new_bool(!state->leased && is_fullscreen(state->window) == state->restore_fullscreen);
  } else if (g_strcmp0(method, "isFullscreen") == 0) {
    value = fl_value_new_bool(is_fullscreen(state->window));
  } else if (g_strcmp0(method, "minimize") == 0) {
    gtk_window_iconify(state->window);
  } else if (g_strcmp0(method, "isRdpMinimized") == 0) {
    GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(state->window));
    value = fl_value_new_bool(native && (gdk_window_get_state(native) & GDK_WINDOW_STATE_ICONIFIED));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  if (response == nullptr) response = FL_METHOD_RESPONSE(fl_method_success_response_new(value));
  fl_method_call_respond(call, response, nullptr);
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  {
    GdkVisual* visual = gdk_screen_get_rgba_visual(gtk_window_get_screen(window));
    if (visual) gtk_widget_set_visual(GTK_WIDGET(window), visual);
  }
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
    gtk_header_bar_set_title(header_bar, "ConsoleCrypt");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "ConsoleCrypt");
  }

  gtk_window_set_default_size(window, 1280, 800);
  gtk_window_set_icon_name(window, g_application_get_application_id(application));

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#0B1120");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "consolecrypt/window", FL_METHOD_CODEC(codec));
  // Channel and handler state have exactly the top-level window's lifetime.
  auto* fullscreen = new FullscreenState{window, view};
  fl_method_channel_set_method_call_handler(window_channel, window_method_call,
      fullscreen, [](gpointer data) { delete static_cast<FullscreenState*>(data); });
  g_object_set_data_full(G_OBJECT(window), "consolecrypt-window-channel", window_channel, g_object_unref);
  // Protected clipboard for secrets (S9): CLIPBOARD only, password-manager
  // hint, no hand-over to a clipboard manager on exit.
  clipboard_bridge_register(fl_engine_get_binary_messenger(fl_view_get_engine(view)), G_OBJECT(window));


  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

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
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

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
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new(gboolean terminal_only) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  const gchar* id = terminal_only ? APPLICATION_ID ".terminal" : APPLICATION_ID;
  g_set_prgname(id);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", id, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
