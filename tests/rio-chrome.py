"""Run only on a disposable Windows desktop with an installed Chrome."""
import ctypes as c
from ctypes import wintypes as w
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def wait_for(check, message):
    end = time.monotonic() + 15
    while time.monotonic() < end:
        result = check()
        if result:
            return result
        time.sleep(.1)
    raise RuntimeError(message)


def windows(pid, name):
    h = None
    while True:
        h = user.FindWindowExW(None, h, name, None)
        if not h:
            return
        owner = w.DWORD()
        user.GetWindowThreadProcessId(h, c.byref(owner))
        if owner.value == pid and user.IsWindowVisible(h):
            yield h


def window(pid, name):
    return next(windows(pid, name), None)


def bounds(h):
    r = w.RECT()
    if not user.GetWindowRect(h, c.byref(r)):
        raise RuntimeError(f"GetWindowRect failed for HWND {h:#x}")
    return r.left, r.top, r.right, r.bottom


class MonitorInfo(c.Structure):
    _fields_ = [("cbSize", w.DWORD), ("rcMonitor", w.RECT),
                ("rcWork", w.RECT), ("dwFlags", w.DWORD)]


def rect(r):
    return r.left, r.top, r.right, r.bottom


def work_area(browser):
    info = MonitorInfo()
    info.cbSize = c.sizeof(info)
    monitor = user.MonitorFromWindow(browser, 2)  # MONITOR_DEFAULTTONEAREST
    if not monitor or not user.GetMonitorInfoW(monitor, c.byref(info)):
        raise c.WinError(c.get_last_error())
    return rect(info.rcWork)


def visible_bounds(browser):
    r = w.RECT()
    # DWMWA_EXTENDED_FRAME_BOUNDS excludes Chrome's invisible resizing margins.
    hr = dwm.DwmGetWindowAttribute(browser, 9, c.byref(r), c.sizeof(r))
    if hr:
        raise RuntimeError(f"DwmGetWindowAttribute failed with HRESULT {hr & 0xffffffff:#010x}")
    return rect(r)


def inset(r, n):
    l, t, right, b = r
    return l + n, t + n, right - n, b - n


def strips(r):
    l, t, right, b = r
    return sorted([(l - 4, t - 4, right + 4, t), (l - 4, b, right + 4, b + 4),
                   (l - 4, t, l, b), (right, t, right + 4, b)])


def border_pixels(r):
    # Inspect the composed screen. Correct HWND coordinates alone cannot
    # detect a strip covered by Chrome or behind the desktop.
    l, t, right, b = r
    x, y = (l + right) // 2, (t + b) // 2
    dc = user.GetDC(None)
    if not dc:
        raise c.WinError(c.get_last_error())
    try:
        samples = {}
        for side, px, py, dx, dy in (("left", l - 1, y, -1, 0), ("top", x, t - 1, 0, -1),
                                     ("right", right, y, 1, 0), ("bottom", x, b, 0, 1)):
            samples[side] = [f"{gdi.GetPixel(dc, px + i*dx, py + i*dy):06x}" for i in range(4)]
        return samples
    finally:
        user.ReleaseDC(None, dc)


def check_frame(browser, manager, stage, work, expected=None):
    # DWM can publish new bounds before the manager's next 100ms refresh.
    # Require three consecutive stable samples, including the frame paint.
    deadline = time.monotonic() + 15
    stable = 0
    previous = None
    while time.monotonic() < deadline:
        if manager.poll() is not None:
            raise RuntimeError(f"{stage}: rio exited with status {manager.returncode}")
        dwm.DwmFlush()
        raw = bounds(browser)
        visible = visible_bounds(browser)
        zoomed = bool(user.IsZoomed(browser))
        frames = sorted(bounds(h) for h in windows(manager.pid, "Plan9RioFrame"))
        wanted = strips(visible)
        pixels = border_pixels(visible)
        colors = {color for side in pixels.values() for color in side}
        # COLORREF is BGR. Both active and inactive frames are valid.
        painted = colors == {"aaaa55"} or colors == {"eeee9e"}
        if expected is None:
            # SetWindowPos takes the outer rectangle including invisible
            # borders. Require a smaller window strictly inside the work area.
            l, t, r, b = visible
            sized = work[0] + 4 < l < r < work[2] - 4 and work[1] + 4 < t < b < work[3] - 4
        else:
            sized = visible == expected
        detail = (f"{stage}: rcWork={work} expected={expected or 'smaller normal window'} "
                  f"GetWindowRect={raw} DWM={visible} zoomed={zoomed} "
                  f"expected strips={wanted} actual strips={frames} border BGR={pixels}")
        if sized and not zoomed and frames == wanted and painted:
            stable = stable + 1 if previous == visible else 1
            if stable >= 3:
                print(detail, flush=True)
                return
        else:
            stable = 0
        previous = visible
        time.sleep(.12)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        print(f"::error::Chrome frame failed to settle. {detail}", flush=True)
    raise RuntimeError(f"Chrome frame failed to settle. {detail}")


def exercise(chrome, profile, rio):
    # Keep the test away from any existing profile and never open a remote page.
    app = subprocess.Popen([chrome, f"--user-data-dir={profile}", "--no-first-run",
                            "--no-default-browser-check", "--disable-background-networking",
                            "--disable-sync", "--disable-background-mode", "--start-maximized",
                            "about:blank"])
    browser = None
    try:
        browser = wait_for(lambda: window(app.pid, "Chrome_WidgetWin_1"), "Chrome did not open")
        wait_for(lambda: user.IsZoomed(browser), "Chrome did not maximize")
        work = work_area(browser)
        initial = visible_bounds(browser)
        env = dict(os.environ, PLAN9_RIO_TEST_CLIENT_PID=str(app.pid))
        manager = subprocess.Popen([rio, "-virtuals", "2"], env=env)
        try:
            host = wait_for(lambda: window(manager.pid, "Plan9Rio"), "rio did not open")
            wait_for(lambda: window(manager.pid, "Plan9RioFrame"), "missing Chrome frame")
            wait_for(lambda: not user.IsZoomed(browser), "Chrome still maximized")
            check_frame(browser, manager, "adoption", work, inset(work, 4))
            for command, visible in [(102, False), (101, True)]:
                user.PostMessageW(host, 0x111, command, 0)
                wait_for(lambda: bool(user.IsWindowVisible(browser)) == visible,
                         "Chrome did not follow rio desktop")
            check_frame(browser, manager, "desktop return", work, inset(work, 4))
            l, t, r, b = inset(work, 60)
            if not user.SetWindowPos(browser, None, l, t, r - l, b - t, 0x14):
                raise c.WinError(c.get_last_error())
            check_frame(browser, manager, "normal move", work)
            user.ShowWindow(browser, 3)  # SW_MAXIMIZE
            check_frame(browser, manager, "remaximize", work, inset(work, 4))
            user.PostMessageW(host, 0x111, 2, 0)
            # Tile reserves one pixel around the four-pixel frame.
            check_frame(browser, manager, "tile", work, inset(work, 5))
            user.PostMessageW(host, 0x111, 7, 0)
            if manager.wait(timeout=10):
                raise RuntimeError("rio failed")
            wait_for(lambda: user.IsZoomed(browser), "Chrome maximization not restored")
            wait_for(lambda: visible_bounds(browser) == initial,
                     f"Chrome did not return to original DWM bounds {initial}")
            print("Chrome adoption, framing, desktops, move, remaximize, tile and exit restore passed")
        finally:
            if manager.poll() is None:
                manager.kill()
                manager.wait()
    finally:
        if browser and browser == window(app.pid, "Chrome_WidgetWin_1"):
            user.PostMessageW(browser, 0x10, 0, 0)
        try:
            app.wait(timeout=10)
        except subprocess.TimeoutExpired:
            app.kill()
            app.wait()


if __name__ == "__main__":
    user = c.WinDLL("user32", use_last_error=True)
    user.SetThreadDpiAwarenessContext.argtypes = (w.HANDLE,)
    user.SetThreadDpiAwarenessContext.restype = w.HANDLE
    # Match the physical pixels returned by DWM at any monitor scale.
    if not user.SetThreadDpiAwarenessContext(-4):  # PER_MONITOR_AWARE_V2
        raise c.WinError(c.get_last_error())
    user.MonitorFromWindow.argtypes = (w.HWND, w.DWORD)
    user.MonitorFromWindow.restype = w.HANDLE
    user.GetMonitorInfoW.argtypes = (w.HANDLE, c.POINTER(MonitorInfo))
    user.SetWindowPos.argtypes = (w.HWND, w.HWND, c.c_int, c.c_int, c.c_int, c.c_int, w.UINT)
    user.ShowWindow.argtypes = (w.HWND, c.c_int)
    user.GetDC.argtypes = (w.HWND,)
    user.GetDC.restype = w.HDC
    user.ReleaseDC.argtypes = (w.HWND, w.HDC)
    gdi = c.WinDLL("gdi32")
    gdi.GetPixel.argtypes = (w.HDC, c.c_int, c.c_int)
    gdi.GetPixel.restype = w.DWORD
    dwm = c.WinDLL("dwmapi")
    dwm.DwmGetWindowAttribute.argtypes = (w.HWND, w.DWORD, c.POINTER(w.RECT), w.DWORD)
    dwm.DwmGetWindowAttribute.restype = c.c_long
    user.FindWindowExW.argtypes = (w.HWND, w.HWND, w.LPCWSTR, w.LPCWSTR)
    user.FindWindowExW.restype = w.HWND
    user.GetWindowThreadProcessId.argtypes = (w.HWND, c.POINTER(w.DWORD))
    user.IsWindowVisible.argtypes = user.IsZoomed.argtypes = (w.HWND,)
    user.GetWindowRect.argtypes = (w.HWND, c.POINTER(w.RECT))
    user.PostMessageW.argtypes = (w.HWND, w.UINT, w.WPARAM, w.LPARAM)
    chrome = next(Path(os.environ[key]) / "Google/Chrome/Application/chrome.exe"
                  for key in ("ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA")
                  if key in os.environ and (Path(os.environ[key]) / "Google/Chrome/Application/chrome.exe").is_file())
    with tempfile.TemporaryDirectory(prefix="rio-chrome-") as profile:
        exercise(chrome, profile, Path(sys.argv[1]).resolve())
