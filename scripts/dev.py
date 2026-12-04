#!/usr/bin/env python3
"""Build and reload a private debug app when the package changes."""
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
RUN = ROOT / ".build" / "development"
APP = RUN / "剪见开发版.app" / "Contents"
REQUEST = RUN / "reload"


def inputs():
    files = [ROOT / "Package.swift", ROOT / "Package.resolved"]
    files.extend((ROOT / "Sources").rglob("*"))
    return {path: (path.stat().st_mtime_ns, path.stat().st_size)
            for path in files if path.is_file()}


def build():
    print("正在编译开发版…", flush=True)
    result = subprocess.run(["swift", "build", "-c", "debug", "--product", "JianJian"], cwd=ROOT)
    if result.returncode:
        print("编译失败，修改并保存后将再次编译。", flush=True)
        return None
    directory = subprocess.check_output(["swift", "build", "-c", "debug", "--show-bin-path"],
                                        cwd=ROOT, text=True).strip()
    return Path(directory) / "JianJian"


def launch(executable):
    folder = APP / "MacOS"
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / "JianJian"
    shutil.copy2(executable, target)
    with (APP / "Info.plist").open("wb") as stream:
        plistlib.dump(dict(CFBundleIdentifier="app.jianjian.editor.dev",
                           CFBundleExecutable=target.name, CFBundleName="剪见开发版",
                           CFBundlePackageType="APPL", NSHighResolutionCapable=True), stream)
    env = dict(os.environ, JIANJIAN_DEV_SESSION=str(RUN / "session.json"))
    return subprocess.Popen([str(target)], env=env, start_new_session=True)


def main():
    RUN.mkdir(parents=True, exist_ok=True)
    lock = (RUN / "watch.lock").open("a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit("本仓库已有开发监听进程。")
    process = None
    seen = None
    REQUEST.unlink(missing_ok=True)
    try:
        while True:
            current = inputs()
            if current != seen:
                time.sleep(0.3)
                if inputs() != current:
                    continue
                seen = current
                executable = build()
                if executable and inputs() == seen:
                    if process and process.poll() is None:
                        REQUEST.touch()
                        while process.poll() is None and REQUEST.exists():
                            time.sleep(0.2)
                        if process.poll() is None:
                            print("开发窗口仍在运行，已跳过刷新。", flush=True)
                            continue
                    REQUEST.unlink(missing_ok=True)
                    process = launch(executable)
                    print("开发窗口已启动，正在监听源码。", flush=True)
            time.sleep(0.4)
    except KeyboardInterrupt:
        pass
    finally:
        if process and process.poll() is None:
            REQUEST.touch()
            process.wait()


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    main()
