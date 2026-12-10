#!/usr/bin/env python3
"""Reliable WSL <-> Windows COM3 UART helper for PYNQ-Z2 (command exec + gzip/base64 file transfer).

Usage:
  python3 scripts/pynq_uart_tool.py exec "uname -a" [--timeout 10]
  python3 scripts/pynq_uart_tool.py put <local_file> <remote_path>
  python3 scripts/pynq_uart_tool.py get <remote_path> <local_file>
"""

from __future__ import annotations

import base64
import gzip
import hashlib
import os
import pathlib
import subprocess
import sys
import tempfile

COM_PORT = os.environ.get("PYNQ_COM", "COM3")
BAUD = int(os.environ.get("PYNQ_BAUD", "115200"))


def run_ps(script_text: str, timeout: int = 300) -> str:
    # Write PS1 to Windows Temp to avoid command-line quoting & length limits
    tmp_dir = pathlib.Path("/mnt/c/Users/jimmy/AppData/Local/Temp")
    ps1 = tmp_dir / f"pynq_uart_{os.getpid()}.ps1"
    ps1.write_text(script_text, encoding="utf-8")
    win_ps1 = f"C:\\Users\\jimmy\\AppData\\Local\\Temp\\{ps1.name}"
    try:
        res = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", win_ps1],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
            text=True,
            errors="replace",
        )
        if res.returncode != 0:
            raise RuntimeError(f"PowerShell failed ({res.returncode}): {res.stderr}\n{res.stdout}")
        return res.stdout
    finally:
        try:
            ps1.unlink()
        except OSError:
            pass


def uart_exec(cmd: str, timeout_s: int = 30) -> str:
    marker_part1 = f"__DONE_{os.getpid()}"
    marker_part2 = "__:"
    marker = marker_part1 + marker_part2
    b64_cmd = base64.b64encode(cmd.encode("utf-8")).decode("ascii")
    ps = f"""
function Send-Paced($port, $str) {{
    for ($k = 0; $k -lt $str.Length; $k += 32) {{
        $len = [Math]::Min(32, $str.Length - $k)
        $port.Write($str.Substring($k, $len))
        Start-Sleep -Milliseconds 6
    }}
}}
$p = New-Object System.IO.Ports.SerialPort "{COM_PORT}",{BAUD},None,8,one
$p.ReadTimeout = 500
$p.WriteTimeout = 5000
$p.Open()
Start-Sleep -Milliseconds 150
$null = $p.ReadExisting()
$line = "echo {b64_cmd} | base64 -d | bash; printf '%s%s%d\\n' '{marker_part1}' '{marker_part2}' `$?"
Send-Paced $p ($line + "`n")
$buf = New-Object System.Text.StringBuilder
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt {timeout_s}) {{
    try {{
        $chunk = $p.ReadExisting()
        if ($chunk.Length -gt 0) {{
            [void]$buf.Append($chunk)
            if ($buf.ToString().Contains("{marker}")) {{
                Start-Sleep -Milliseconds 150
                [void]$buf.Append($p.ReadExisting())
                break
            }}
        }} else {{
            Start-Sleep -Milliseconds 50
        }}
    }} catch {{}}
}}
$p.Close()
Write-Output $buf.ToString()
"""
    out = run_ps(ps, timeout=timeout_s + 20)
    return out


def uart_put(local_path: pathlib.Path, remote_path: str) -> None:
    raw = local_path.read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    gz = gzip.compress(raw, compresslevel=9)
    b64 = base64.b64encode(gz).decode("ascii")
    # 256-char chunks with per-chunk 'K' ACK from on-board Python -> 100% flow-controlled, ~9-10 KB/s
    chunk_sz = 256
    lines = [b64[i : i + chunk_sz] for i in range(0, len(b64), chunk_sz)]
    print(f"Uploading {local_path.name}: raw={len(raw):,} B -> gz={len(gz):,} B -> {len(lines)} chunks (sha256={sha[:12]}...)", flush=True)

    tmp_dir = pathlib.Path("/mnt/c/Users/jimmy/AppData/Local/Temp")
    payload_file = tmp_dir / f"pynq_put_{os.getpid()}.b64"
    payload_file.write_text("\n".join(lines) + "\n", encoding="ascii")
    win_payload = f"C:\\Users\\jimmy\\AppData\\Local\\Temp\\{payload_file.name}"
    remote_dir = os.path.dirname(remote_path) or "."
    marker = f"__PUTDONE_{os.getpid()}__"
    n_chunks = len(lines)

    # On-board tiny Python receiver: disables tty echo via termios, reads n_chunks lines, acks each with 'K\n'
    recv_py = (
        f"import sys,os,termios,base64,gzip,hashlib;"
        f"fd=sys.stdin.fileno();old=termios.tcgetattr(fd);n=termios.tcgetattr(fd);n[3]&=~termios.ECHO;termios.tcsetattr(fd,termios.TCSANOW,n);"
        f"os.makedirs({remote_dir!r},exist_ok=True);out=[];sys.stdout.write('READY\\n');sys.stdout.flush();"
        f"\ntry:\n"
        f" for _ in range({n_chunks}): out.append(sys.stdin.readline().strip()); sys.stdout.write('K\\n'); sys.stdout.flush()\n"
        f"finally: termios.tcsetattr(fd,termios.TCSANOW,old)\n"
        f"data=gzip.decompress(base64.b64decode(''.join(out))); open({remote_path!r},'wb').write(data);"
        f"print('{marker}:'+hashlib.sha256(data).hexdigest())\n"
    )
    recv_b64 = base64.b64encode(recv_py.encode("utf-8")).decode("ascii")

    est_s = max(120, int(len(b64) / 2000) + 120)
    ps = f"""
function Send-Paced($port, $str) {{
    for ($k = 0; $k -lt $str.Length; $k += 32) {{
        $len = [Math]::Min(32, $str.Length - $k)
        $port.Write($str.Substring($k, $len))
        Start-Sleep -Milliseconds 6
    }}
}}
$p = New-Object System.IO.Ports.SerialPort "{COM_PORT}",{BAUD},None,8,one
$p.ReadTimeout = 5000
$p.WriteTimeout = 10000
$p.NewLine = "`n"
$p.Open()
Start-Sleep -Milliseconds 150
$p.Write([char]3)
Start-Sleep -Milliseconds 150
$p.Write("`n")
Start-Sleep -Milliseconds 150
Send-Paced $p "stty sane`n"
Start-Sleep -Milliseconds 250
$null = $p.ReadExisting()
Send-Paced $p "echo {recv_b64} | base64 -d > /tmp/_rx.py && python3 -u /tmp/_rx.py`n"
$ready = $false
$seen = ""
$sw = [System.Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt 10) {{
    try {{
        $ln = $p.ReadLine()
        $seen += $ln + "`n"
        if ($ln.Contains("READY")) {{ $ready = $true; break }}
    }} catch {{}}
}}
if (-not $ready) {{ $p.Close(); throw "Board receiver did not become READY. Seen:`n$seen" }}
$allLines = [System.IO.File]::ReadAllLines("{win_payload}")
$i = 0
foreach ($ln in $allLines) {{
    $p.Write($ln + "`n")
    $ack = $p.ReadLine().Trim()
    if (-not $ack.Contains("K")) {{ $p.Close(); throw "Unexpected ACK at chunk $i : '$ack'" }}
    $i++
}}
$final = ""
while ($sw.Elapsed.TotalSeconds -lt {est_s}) {{
    try {{
        $ln = $p.ReadLine()
        if ($ln.Contains("{marker}:")) {{ $final = $ln; break }}
    }} catch {{ break }}
}}
$p.Close()
Write-Output $final
"""
    try:
        out = run_ps(ps, timeout=est_s + 30)
    finally:
        try:
            payload_file.unlink()
        except OSError:
            pass

    if sha not in out:
        raise RuntimeError(f"SHA256 mismatch on upload of {local_path}!\nExpected: {sha}\nBoard output:\n{out}")
    print(f"Verified SHA256 OK on board: {remote_path}", flush=True)


def uart_get(remote_path: str, local_path: pathlib.Path) -> None:
    start_m = f"__B64START_{os.getpid()}__"
    end_m = f"__B64END_{os.getpid()}__"
    out = uart_exec(f"echo {start_m}; gzip -c {remote_path} | base64 -w 76; echo {end_m}", timeout_s=60)
    if start_m not in out or end_m not in out:
        raise RuntimeError(f"Failed to retrieve {remote_path}:\n{out}")
    body = out.split(start_m, 1)[1].split(end_m, 1)[0]
    b64_clean = "".join(line.strip() for line in body.splitlines() if line.strip())
    data = gzip.decompress(base64.b64decode(b64_clean))
    local_path.parent.mkdir(parents=True, exist_ok=True)
    local_path.write_bytes(data)
    print(f"Downloaded {remote_path} -> {local_path} ({len(data):,} B)")


def main() -> None:
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    op = sys.argv[1]
    if op == "exec":
        timeout_s = 30
        if "--timeout" in sys.argv:
            ti = sys.argv.index("--timeout")
            timeout_s = int(sys.argv[ti + 1])
        print(uart_exec(sys.argv[2], timeout_s=timeout_s))
    elif op == "put":
        uart_put(pathlib.Path(sys.argv[2]), sys.argv[3])
    elif op == "get":
        uart_get(sys.argv[2], pathlib.Path(sys.argv[3]))
    else:
        sys.exit(f"Unknown command: {op}")


if __name__ == "__main__":
    main()
