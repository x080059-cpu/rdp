#!/usr/bin/env python3
"""MCP server for the Windows workstation.

Exposes the PC to any MCP client (OpenCode on your phone, Claude Desktop, etc.)
over streamable HTTP, so a remote agent can run commands and touch files on the
16 GB box instead of a phone's 8 GB.

Auth: bearer token from MCP_TOKEN (falls back to SB_KEY, which is already in the
repo secrets and readable in your Supabase dashboard).

    MCP_TOKEN=secret python pc_mcp.py --port 8090
    # endpoint: http://<tailnet-host>:8090/mcp
"""
import argparse
import os
import subprocess
import sys

from mcp.server.fastmcp import FastMCP

TOKEN = os.environ.get("MCP_TOKEN") or os.environ.get("SB_KEY") or "changeme"
WORK = os.environ.get("MCP_WORKDIR", r"C:\work")

mcp = FastMCP("windows-workstation", host="0.0.0.0", port=int(os.environ.get("MCP_PORT", "8090")))


@mcp.tool()
def run_powershell(command: str, timeout: int = 120) -> str:
    """Run a PowerShell command on the Windows PC and return its output."""
    try:
        p = subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", command],
            capture_output=True, text=True, timeout=timeout, cwd=WORK,
        )
        out = (p.stdout or "").strip()
        err = (p.stderr or "").strip()
        if len(out) > 12000:
            out = out[:12000] + "\n...[truncated]"
        return f"rc={p.returncode}\n{out}" + (f"\n--- stderr ---\n{err[:2000]}" if err else "")
    except subprocess.TimeoutExpired:
        return f"timed out after {timeout}s"
    except Exception as e:
        return f"error: {e}"


@mcp.tool()
def list_files(path: str = ".") -> str:
    """List files in a directory on the PC (relative to C:\\work by default)."""
    import glob
    import time as _t
    base = path if os.path.isabs(path) else os.path.join(WORK, path)
    try:
        rows = []
        for name in sorted(os.listdir(base))[:300]:
            full = os.path.join(base, name)
            st = os.stat(full)
            kind = "dir " if os.path.isdir(full) else "file"
            rows.append(f"{kind} {st.st_size:>10}  {_t.strftime('%Y-%m-%d %H:%M', _t.localtime(st.st_mtime))}  {name}")
        return "\n".join(rows) or "(empty)"
    except Exception as e:
        return f"error: {e}"


@mcp.tool()
def read_file(path: str, max_bytes: int = 200000) -> str:
    """Read a text file from the PC."""
    full = path if os.path.isabs(path) else os.path.join(WORK, path)
    try:
        with open(full, "r", encoding="utf-8", errors="replace") as f:
            data = f.read(max_bytes)
        return data
    except Exception as e:
        return f"error: {e}"


@mcp.tool()
def write_file(path: str, content: str) -> str:
    """Create or overwrite a text file on the PC."""
    full = path if os.path.isabs(path) else os.path.join(WORK, path)
    try:
        os.makedirs(os.path.dirname(full) or ".", exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(content)
        return f"wrote {len(content)} chars to {full}"
    except Exception as e:
        return f"error: {e}"


@mcp.tool()
def render_on_gpu(blend_object: str, start: int = 1, end: int = 1, samples: int = 128) -> str:
    """Send a .blend already in Supabase (`gpu-in/...`) to the T4 and render it."""
    py = os.path.join(WORK, "tools", "gpu.ps1")
    if not os.path.exists(py):
        return "gpu.ps1 not deployed yet"
    cmd = (f'powershell -NoProfile -ExecutionPolicy Bypass -File "{py}" -Render {blend_object} '
           f"-Start {start} -End {end} -Samples {samples}")
    p = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=3000)
    return (p.stdout or "")[-4000:] + (("\n" + p.stderr[-1000:]) if p.stderr else "")


def main():
    global mcp
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=int(os.environ.get("MCP_PORT", "8090")))
    a = ap.parse_args()

    import uvicorn
    from starlette.middleware.base import BaseHTTPMiddleware
    from starlette.responses import JSONResponse

    app = mcp.streamable_http_app()

    class Bearer(BaseHTTPMiddleware):
        async def dispatch(self, request, call_next):
            if request.url.path.rstrip("/").endswith("/mcp"):
                got = request.headers.get("authorization", "")
                if got != f"Bearer {TOKEN}":
                    return JSONResponse({"error": "unauthorized"}, status_code=401)
            return await call_next(request)

    app.add_middleware(Bearer)
    print(f"MCP workstation server on 0.0.0.0:{a.port} (workdir {WORK})", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=a.port, log_level="warning")


if __name__ == "__main__":
    sys.exit(main())
