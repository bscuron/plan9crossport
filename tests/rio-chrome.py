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


def window(pid, name):
    h = None
    while True:
        h = user.FindWindowExW(None, h, name, None)
        if not h:
            return None
        owner = w.DWORD()
        user.GetWindowThreadProcessId(h, c.byref(owner))
        if owner.value == pid and user.IsWindowVisible(h):
            return h


def bounds(h):
    r = w.RECT()
    if not user.GetWindowRect(h, c.byref(r)):
        raise RuntimeError("lost Chrome window")
    return r.left, r.top, r.right, r.bottom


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
        env = dict(os.environ, PLAN9_RIO_TEST_CLIENT_PID=str(app.pid))
        manager = subprocess.Popen([rio, "-virtuals", "2"], env=env)
        try:
            host = wait_for(lambda: window(manager.pid, "Plan9Rio"), "rio did not open")
            wait_for(lambda: window(manager.pid, "Plan9RioFrame"), "missing Chrome frame")
            wait_for(lambda: not user.IsZoomed(browser), "Chrome still maximized")
            before = bounds(browser)
            for command, visible in [(102, False), (101, True)]:
                user.PostMessageW(host, 0x111, command, 0)
                wait_for(lambda: bool(user.IsWindowVisible(browser)) == visible,
                         "Chrome did not follow rio desktop")
            user.PostMessageW(host, 0x111, 2, 0)
            wait_for(lambda: bounds(browser) != before, "Chrome ignored rio tiling")
            user.PostMessageW(host, 0x111, 7, 0)
            if manager.wait(timeout=10):
                raise RuntimeError("rio failed")
            wait_for(lambda: user.IsZoomed(browser), "Chrome maximization not restored")
            print("Chrome adoption, framing, virtual desktops, tiling and exit restore passed")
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
    user = c.WinDLL("user32")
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
