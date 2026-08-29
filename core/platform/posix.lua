--[[
  Linux (and, incidentally, macOS via the same GTK-less no-ops) implementation of the
  core.platform contract. Added for the native-Linux port, 2026-08-29.

  webview's own build already resolves whichever GTK/WebKitGTK pair is installed (GTK4+webkitgtk-6.0,
  or the GTK3+webkit2gtk-4.1 fallback — see cmake/webview.cmake upstream); this file only needs GTK's
  window functions, which have the same names and signatures across both.

  Two of Windows' four window-chrome operations are real gaps here, not oversights:

  * Window **position** save/restore has no portable GTK4 replacement. GTK4 removed
    gtk_window_get_position/move outright — deliberately, because Wayland compositors (not the
    application) own window placement, and there is no cross-compositor way for an app to ask "where
    am I" or "put me there". Size and maximised state are still real and saved below; position is not
    attempted rather than faked with an X11-only escape hatch that would silently do nothing under
    Wayland.
  * Per-window **icon** and **background colour** have no GTK4 API either — GTK4 dropped
    gtk_window_set_icon* in favour of desktop-file/icon-theme icons, and a solid background needs a
    CSS provider wired to the window's style context, not a one-line call. Both are cosmetic, not
    load-bearing, so they're no-ops here rather than half-implemented. Tracked in PARITY.md, not
    silently dropped.
]]

local ffi = require("ffi")

ffi.cdef [[
void gtk_window_set_default_size(void *window, int width, int height);
void gtk_window_maximize(void *window);
void gtk_window_unmaximize(void *window);
int  gtk_window_is_maximized(void *window);
void gtk_widget_set_visible(void *widget, int visible);

/*
  GtkFileDialog (GTK >= 4.10), not the older GtkFileChooserNative: that one is deprecated in this
  GTK version and slated for removal, and GtkFileDialog is what replaces it. Both are asynchronous
  only — GTK4 removed the old synchronous gtk_native_dialog_run() outright — so pick_folder() below
  bridges it back to the synchronous shape ffi/folderpick.lua's callers expect with a nested
  GMainLoop. That is not a hack: GLib explicitly documents recursive main-loop iteration as the
  supported way to implement a modal dialog, and it is how GTK3's own gtk_dialog_run() worked
  internally.
*/
typedef void (*wxl_gasync_cb_t)(void *source, void *res, void *user_data);

void *gtk_file_dialog_new(void);
void  gtk_file_dialog_set_title(void *self, const char *title);
void  gtk_file_dialog_set_initial_folder(void *self, void *folder);
void  gtk_file_dialog_select_folder(void *self, void *parent, void *cancellable,
                                     wxl_gasync_cb_t callback, void *user_data);
void *gtk_file_dialog_select_folder_finish(void *self, void *result, void **error);

void *g_file_new_for_path(const char *path);
char *g_file_get_path(void *file);
void  g_object_unref(void *object);
void  g_free(void *mem);
void  g_error_free(void *error);

void *g_main_loop_new(void *context, int is_running);
void  g_main_loop_run(void *loop);
void  g_main_loop_quit(void *loop);
void  g_main_loop_unref(void *loop);
]]

-- Explicit SONAMEs, not the bare "gio-2.0"-style names: LuaJIT's ffi.load only appends "lib"/".so"
-- around a name with no dot in it, and silently skips the ".so" the moment a version number puts a
-- dot in the name — "gio-2.0" resolves to "libgio-2.0" with no extension at all and fails to load.
local gtk  = ffi.load("gtk-4")
local gio  = ffi.load("libgio-2.0.so.0")
local gobj = ffi.load("libgobject-2.0.so.0")
local glib = ffi.load("libglib-2.0.so.0")

local M = {}

--- No DLL-search-path dance needed: the .so resolves its own dependencies (GTK, WebKitGTK, ...)
--- through the normal system linker, not a side-by-side loader file the way WebView2Loader.dll is.
function M.webview_library(dir)
  return dir .. "/libwebview.so"
end

local window = {}
M.window = window

function window.show(hwnd, maximised)
  if hwnd == nil then return end
  gtk.gtk_widget_set_visible(hwnd, 1)
  if maximised then gtk.gtk_window_maximize(hwnd) end
end

function window.hide(hwnd)
  if hwnd ~= nil then gtk.gtk_widget_set_visible(hwnd, 0) end
end

--- Size and maximised state only — see the file header for why position isn't here.
function window.placement(hwnd)
  if hwnd == nil then return nil end
  return { maximised = gtk.gtk_window_is_maximized(hwnd) ~= 0 }
end

function window.place(hwnd, g)
  if hwnd == nil or not g then return end
  if g.w and g.h then gtk.gtk_window_set_default_size(hwnd, g.w, g.h) end
  if g.maximised then gtk.gtk_window_maximize(hwnd) else gtk.gtk_window_unmaximize(hwnd) end
end

--- No-op: see the file header. Not a load-bearing feature.
function window.background(_hwnd, _r, _g, _b) end

--- No-op: see the file header. Not a load-bearing feature.
function window.icon(_hwnd, _path) end

local dialog_ns = {}
M.dialog = dialog_ns

--- Ask the user for a folder. Same signature and same "nil means cancelled or failed, don't tell
--- them apart" contract as the Windows implementation in core/platform/windows.lua.
--
-- @param owner  the native GtkWindow* the dialog is transient for (from Window:hwnd() upstream,
--               which is really "native handle", not literally an HWND on this platform).
-- @param start  folder to open at, or nil. A path that no longer exists is passed through anyway;
--               GTK falls back to its own default rather than refusing the dialog.
-- @param title  dialog caption.
function dialog_ns.pick_folder(owner, start, title)
  local dialog = gtk.gtk_file_dialog_new()
  if title then gtk.gtk_file_dialog_set_title(dialog, title) end

  if start and start ~= "" then
    local folder = gio.g_file_new_for_path(start)
    if folder ~= nil then
      gtk.gtk_file_dialog_set_initial_folder(dialog, folder)
      gobj.g_object_unref(folder)
    end
  end

  local loop = glib.g_main_loop_new(nil, 0)
  local chosen

  -- Anchored in a local so the FFI callback isn't collected out from under GTK while the nested
  -- loop is running; freed once quit() has actually returned below.
  local on_response = ffi.cast("wxl_gasync_cb_t", function(_source, res, _data)
    local err = ffi.new("void*[1]")
    local file = gtk.gtk_file_dialog_select_folder_finish(dialog, res, err)
    if file ~= nil then
      local p = gio.g_file_get_path(file)
      if p ~= nil then
        chosen = ffi.string(p)
        glib.g_free(p)
      end
      gobj.g_object_unref(file)
    end
    -- Cancelling surfaces as a GError (domain GTK_DIALOG_ERROR, code DISMISSED); not distinguished
    -- from any other failure here, matching the Windows side's "anything but a real path is nil".
    if err[0] ~= nil then glib.g_error_free(err[0]) end
    glib.g_main_loop_quit(loop)
  end)

  gtk.gtk_file_dialog_select_folder(dialog, owner, nil, on_response, nil)
  glib.g_main_loop_run(loop)

  on_response:free()
  glib.g_main_loop_unref(loop)
  gobj.g_object_unref(dialog)

  return chosen
end

return M
