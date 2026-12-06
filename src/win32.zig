//! Minimal hand-written Win32 bindings: only what rubrikator uses.

pub const BOOL = i32;
pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;
pub const HANDLE = *anyopaque;
pub const HWND = *opaque {};
pub const HINSTANCE = *opaque {};
pub const HKEY = *opaque {};
pub const HDROP = *opaque {};
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const HRESULT = i32;
pub const WSTR = [*:0]const u16;

pub const WNDPROC = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const POINT = extern struct { x: i32, y: i32 };
pub const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const MSG = extern struct {
    hwnd: ?HWND,
    message: u32,
    wParam: WPARAM,
    lParam: LPARAM,
    time: u32,
    pt: POINT,
    lPrivate: u32,
};
pub const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?HINSTANCE = null,
    hIcon: ?HANDLE = null,
    hCursor: ?HANDLE = null,
    hbrBackground: ?HANDLE = null,
    lpszMenuName: ?WSTR = null,
    lpszClassName: WSTR,
    hIconSm: ?HANDLE = null,
};
pub const FILETIME = extern struct { lo: u32, hi: u32 };
pub fn filetimeTicks(ft: FILETIME) u64 {
    return (@as(u64, ft.hi) << 32) | ft.lo;
}
pub const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};

// Window messages
pub const WM_DESTROY = 0x0002;
pub const WM_SIZE = 0x0005;
pub const WM_PAINT = 0x000F;
pub const WM_CLOSE = 0x0010;
pub const WM_QUIT = 0x0012;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_SETTINGCHANGE = 0x001A;
pub const WM_SETCURSOR = 0x0020;
pub const WM_KEYDOWN = 0x0100;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_TIMER = 0x0113;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONUP = 0x0202;
pub const WM_RBUTTONUP = 0x0205;
pub const WM_MOUSELEAVE = 0x02A3;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_XBUTTONUP = 0x020C;
pub const WM_DROPFILES = 0x0233;
pub const WM_DPICHANGED = 0x02E0;

pub const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
pub const CS_HREDRAW = 0x2;
pub const CS_VREDRAW = 0x1;
pub const SW_SHOWNORMAL = 1;
pub const HTCLIENT = 1;
pub const IDC_ARROW: usize = 32512;
pub const IDC_HAND: usize = 32649;
pub const IDC_SIZEALL: usize = 32646;
pub const IDI_APPLICATION: usize = 32512;

/// Our path buffer size (long paths beyond MAX_PATH, but not the full 32K).
pub const MAX_PATH_W = 4096;

pub const VK_BACK = 0x08;
pub const VK_ESCAPE = 0x1B;
pub const VK_SPACE = 0x20;
pub const VK_PRIOR = 0x21;
pub const VK_NEXT = 0x22;
pub const VK_END = 0x23;
pub const VK_HOME = 0x24;
pub const VK_LEFT = 0x25;
pub const VK_UP = 0x26;
pub const VK_RIGHT = 0x27;
pub const VK_DOWN = 0x28;
pub const VK_F4 = 0x73;
pub const VK_F5 = 0x74;
pub const VK_F7 = 0x76;
pub const VK_CONTROL = 0x11;
pub const VK_MENU = 0x12;
pub const VK_SHIFT = 0x10;
pub const VK_OEM_PLUS = 0xBB;
pub const VK_OEM_MINUS = 0xBD;
pub const VK_OEM_4 = 0xDB; // '['
pub const VK_OEM_6 = 0xDD; // ']'
pub const VK_NUMPAD0 = 0x60;
pub const VK_NUMPAD1 = 0x61;
pub const VK_ADD = 0x6B;
pub const VK_SUBTRACT = 0x6D;
pub const MK_CONTROL = 0x8;
pub const MK_SHIFT = 0x4;
pub const WM_MOUSEHWHEEL = 0x020E;

pub const SWP_NOZORDER = 0x4;
pub const SWP_NOACTIVATE = 0x10;
pub const PM_REMOVE = 0x1;
pub const QS_ALLINPUT = 0x04FF;
pub const WAIT_OBJECT_0 = 0;
pub const WAIT_TIMEOUT = 258;
pub const INFINITE: u32 = 0xFFFFFFFF;
pub const MB_OK = 0x0;
pub const MB_ICONINFORMATION = 0x40;
pub const MB_ICONWARNING = 0x30;
pub const MB_YESNO = 0x4;
pub const IDYES = 6;

pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
pub extern "user32" fn CreateWindowExW(ex: u32, class: WSTR, title: WSTR, style: u32, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?HANDLE, inst: ?HINSTANCE, param: ?*anyopaque) callconv(.winapi) ?HWND;
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) BOOL;
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn PeekMessageW(*MSG, ?HWND, u32, u32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn MsgWaitForMultipleObjects(count: u32, handles: ?[*]const HANDLE, wait_all: BOOL, ms: u32, wake_mask: u32) callconv(.winapi) u32;
pub extern "user32" fn PostMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) BOOL;
pub const WM_APP = 0x8000;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn LoadCursorW(?HINSTANCE, usize) callconv(.winapi) ?HANDLE;
pub extern "user32" fn LoadIconW(?HINSTANCE, usize) callconv(.winapi) ?HANDLE;
pub extern "user32" fn SetCursor(?HANDLE) callconv(.winapi) ?HANDLE;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn ValidateRect(HWND, ?*const RECT) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowTextW(HWND, WSTR) callconv(.winapi) BOOL;
pub extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
pub extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn MessageBoxW(?HWND, WSTR, WSTR, u32) callconv(.winapi) i32;
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
pub const TRACKMOUSEEVENT = extern struct {
    cbSize: u32 = @sizeOf(TRACKMOUSEEVENT),
    dwFlags: u32,
    hwndTrack: HWND,
    dwHoverTime: u32 = 0,
};
pub const TME_LEAVE = 0x2;
pub extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) BOOL;
pub extern "user32" fn SetTimer(HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(HWND, usize) callconv(.winapi) BOOL;

pub extern "kernel32" fn GetModuleHandleW(?WSTR) callconv(.winapi) ?HINSTANCE;
pub extern "kernel32" fn GetModuleFileNameW(?HINSTANCE, [*]u16, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetCommandLineW() callconv(.winapi) WSTR;
pub extern "kernel32" fn CreateFileW(WSTR, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
pub extern "kernel32" fn ReadFile(HANDLE, [*]u8, u32, ?*u32, ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileSizeEx(HANDLE, *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileTime(HANDLE, ?*FILETIME, ?*FILETIME, ?*FILETIME) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetFilePointerEx(HANDLE, i64, ?*i64, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn WriteFile(HANDLE, [*]const u8, u32, ?*u32, ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn FlushFileBuffers(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn AttachConsole(u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn WriteConsoleW(HANDLE, [*]const u16, u32, ?*u32, ?*anyopaque) callconv(.winapi) BOOL;
pub const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
pub const ATTACH_PARENT_PROCESS: u32 = @bitCast(@as(i32, -1));
pub const GENERIC_WRITE = 0x40000000;
pub extern "kernel32" fn GetFileAttributesW(WSTR) callconv(.winapi) u32;
pub extern "kernel32" fn SetFileAttributesW(WSTR, u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteFileW(WSTR) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetTempPathW(u32, [*]u16) callconv(.winapi) u32;
pub const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;
pub extern "kernel32" fn GetFileAttributesExW(WSTR, i32, *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFullPathNameW(WSTR, u32, [*]u16, ?*?[*:0]u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetProcessTimes(HANDLE, *FILETIME, *FILETIME, *FILETIME, *FILETIME) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetSystemTimePreciseAsFileTime(*FILETIME) callconv(.winapi) void;
pub extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindFirstChangeNotificationW(WSTR, BOOL, u32) callconv(.winapi) HANDLE;
pub extern "kernel32" fn FindNextChangeNotification(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindCloseChangeNotification(HANDLE) callconv(.winapi) BOOL;
pub const THREAD_PROC = *const fn (?*anyopaque) callconv(.winapi) u32;
pub extern "kernel32" fn CreateThread(?*anyopaque, usize, THREAD_PROC, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn CreateEventW(?*anyopaque, BOOL, BOOL, ?WSTR) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
pub const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
pub extern "kernel32" fn AcquireSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, src_len: i32, dst: ?[*]u16, dst_len: i32) callconv(.winapi) i32;
pub extern "kernel32" fn WideCharToMultiByte(cp: u32, flags: u32, src: [*]const u16, src_len: i32, dst: ?[*]u8, dst_len: i32, def: ?*anyopaque, used_def: ?*BOOL) callconv(.winapi) i32;

pub const GENERIC_READ: u32 = 0x80000000;
pub const FILE_SHARE_READ = 0x1;
pub const FILE_SHARE_WRITE = 0x2;
pub const FILE_SHARE_DELETE = 0x4;
pub const CREATE_ALWAYS = 2;
pub const OPEN_EXISTING = 3;
pub const FILE_BEGIN: u32 = 0;
pub const FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;
pub const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(~@as(usize, 0));
pub const FILE_NOTIFY_CHANGE_FILE_NAME = 0x1;
pub const FILE_NOTIFY_CHANGE_DIR_NAME = 0x2;
pub const FILE_ATTRIBUTE_READONLY: u32 = 0x1;
pub const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
pub const FILE_ATTRIBUTE_SYSTEM: u32 = 0x4;
pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
pub const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
pub const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
pub const ERROR_FILE_NOT_FOUND: u32 = 2;
pub const ERROR_PATH_NOT_FOUND: u32 = 3;
pub const ERROR_ACCESS_DENIED: u32 = 5;
pub const ERROR_SHARING_VIOLATION: u32 = 32;
pub const ERROR_LOCK_VIOLATION: u32 = 33;
pub const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    dwReserved0: u32,
    dwReserved1: u32,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};
pub const FindExInfoBasic = 1;
pub const FindExSearchNameMatch = 0;
pub const FIND_FIRST_EX_LARGE_FETCH = 0x2;
pub extern "kernel32" fn FindFirstFileExW(WSTR, i32, *WIN32_FIND_DATAW, i32, ?*anyopaque, u32) callconv(.winapi) HANDLE;
pub extern "kernel32" fn FindNextFileW(HANDLE, *WIN32_FIND_DATAW) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindClose(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
/// Explorer's file name order ("file2" before "file10", case-insensitive).
pub extern "shlwapi" fn StrCmpLogicalW([*:0]const u16, [*:0]const u16) callconv(.winapi) c_int;
pub const FILE_NOTIFY_CHANGE_SIZE = 0x8;
pub const FILE_NOTIFY_CHANGE_LAST_WRITE = 0x10;
pub const CP_UTF8 = 65001;

pub extern "shell32" fn CommandLineToArgvW(WSTR, *i32) callconv(.winapi) ?[*][*:0]u16;
pub extern "shell32" fn ShellExecuteW(?HWND, ?WSTR, WSTR, ?WSTR, ?WSTR, i32) callconv(.winapi) isize;
pub extern "shell32" fn DragAcceptFiles(HWND, BOOL) callconv(.winapi) void;
pub extern "shell32" fn DragQueryFileW(HDROP, u32, ?[*]u16, u32) callconv(.winapi) u32;
pub extern "shell32" fn DragFinish(HDROP) callconv(.winapi) void;
pub extern "shell32" fn SHChangeNotify(i32, u32, ?*const anyopaque, ?*const anyopaque) callconv(.winapi) void;
pub const SHCNE_ASSOCCHANGED: i32 = 0x08000000;

/// HKEY_CURRENT_USER is ((HKEY)(ULONG_PTR)((LONG)0x80000001)): sign-extended on 64-bit.
pub const HKEY_CURRENT_USER: HKEY = @ptrFromInt(@as(usize, @bitCast(@as(isize, @as(i32, @bitCast(@as(u32, 0x80000001)))))));
pub const REG_NONE = 0;
pub const REG_SZ = 1;
pub const REG_DWORD = 4;
pub const RRF_RT_REG_DWORD = 0x10;
pub const RRF_RT_REG_SZ = 0x2;
pub extern "advapi32" fn RegGetValueW(HKEY, ?WSTR, ?WSTR, u32, ?*u32, ?*anyopaque, ?*u32) callconv(.winapi) i32;
pub extern "advapi32" fn RegSetKeyValueW(HKEY, ?WSTR, ?WSTR, u32, ?*const anyopaque, u32) callconv(.winapi) i32;
pub extern "advapi32" fn RegDeleteTreeW(HKEY, ?WSTR) callconv(.winapi) i32;
pub extern "advapi32" fn RegDeleteKeyValueW(HKEY, ?WSTR, ?WSTR) callconv(.winapi) i32;

pub extern "dwmapi" fn DwmSetWindowAttribute(HWND, u32, *const anyopaque, u32) callconv(.winapi) HRESULT;
pub const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

pub extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) HRESULT;
pub extern "ole32" fn CoUninitialize() callconv(.winapi) void;
pub const COINIT_MULTITHREADED = 0x0;
pub const COINIT_APARTMENTTHREADED = 0x2;
pub const COINIT_DISABLE_OLE1DDE = 0x4;

pub inline fn loword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(x)));
}
pub inline fn hiword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(x)) >> 16);
}
pub inline fn xParam(l: LPARAM) i32 {
    return @as(i16, @bitCast(loword(l)));
}
pub inline fn yParam(l: LPARAM) i32 {
    return @as(i16, @bitCast(hiword(l)));
}

pub const L = @import("std").unicode.utf8ToUtf16LeStringLiteral;

// ---------------------------------------------------------------- selection, clipboard, find box
pub const WM_SETFONT = 0x0030;
pub const WM_CHAR = 0x0102;
pub const WM_COMMAND = 0x0111;
pub const WM_CTLCOLOREDIT = 0x0133;
pub const WM_LBUTTONDBLCLK = 0x0203;
pub const WM_CAPTURECHANGED = 0x0215;
pub const EN_SETFOCUS = 0x0100;
pub const EN_KILLFOCUS = 0x0200;
pub const EN_CHANGE = 0x0300;
pub const EM_SETSEL = 0x00B1;
pub const EM_SETMARGINS = 0x00D3;
pub const EC_LEFTMARGIN = 0x1;
pub const EC_RIGHTMARGIN = 0x2;
pub const WS_CHILD: u32 = 0x40000000;
pub const WS_VISIBLE: u32 = 0x10000000;
pub const WS_CLIPCHILDREN: u32 = 0x02000000;
pub const ES_AUTOHSCROLL: u32 = 0x80;
pub const CS_DBLCLKS = 0x0008;
pub const IDC_IBEAM: usize = 32513;
pub const GWLP_WNDPROC: i32 = -4;
pub const SW_HIDE = 0;
pub const SW_SHOW = 5;
pub const VK_RETURN = 0x0D;
pub const VK_F3 = 0x72;
pub const CF_UNICODETEXT = 13;
pub const GMEM_MOVEABLE = 0x2;

pub extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
pub extern "user32" fn GetMessageTime() callconv(.winapi) i32;
pub extern "user32" fn GetDoubleClickTime() callconv(.winapi) u32;
pub extern "user32" fn SetFocus(?HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetFocus() callconv(.winapi) ?HWND;
pub extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
pub extern "user32" fn CallWindowProcW(isize, HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn OpenClipboard(?HWND) callconv(.winapi) BOOL;
pub extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
pub extern "user32" fn SetClipboardData(u32, ?HANDLE) callconv(.winapi) ?HANDLE;
pub extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
pub extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GlobalLock(HANDLE) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalUnlock(HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GlobalFree(HANDLE) callconv(.winapi) ?HANDLE;
pub extern "gdi32" fn CreateFontW(h: i32, w: i32, esc: i32, orient: i32, weight: i32, italic: u32, underline: u32, strike: u32, charset: u32, out_prec: u32, clip_prec: u32, quality: u32, pitch: u32, face: WSTR) callconv(.winapi) ?HANDLE;
pub extern "gdi32" fn CreateSolidBrush(u32) callconv(.winapi) ?HANDLE;
pub extern "gdi32" fn SetTextColor(HANDLE, u32) callconv(.winapi) u32;
pub extern "gdi32" fn SetBkColor(HANDLE, u32) callconv(.winapi) u32;
pub extern "gdi32" fn DeleteObject(HANDLE) callconv(.winapi) BOOL;
