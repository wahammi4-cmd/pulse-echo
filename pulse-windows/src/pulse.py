"""Interactive, per-user Windows desktop host for Echo."""
import argparse
import asyncio
import ctypes
import ipaddress
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import threading
import tkinter as tk
from tkinter import filedialog, messagebox

from identity import Identity, PORT, atomic_write
from transport import Server

TITLE = "Pulse · Escritorio remoto"
BG, PANEL, TEXT, SOFT, ACCENT = "#0c151b", "#172830", "#ebf3f1", "#a9c2c6", "#78efe0"


def lan_address(preferred=None):
    # NLM network category: private = 1, domain = 2. IF_OPER_STATUS_UP = 1.
    cmd = ("$ErrorActionPreference='Stop'; "
           "$x=Get-NetIPConfiguration | Where-Object { "
           "([int]$_.NetProfile.NetworkCategory) -in 1,2 "
           "-and $_.NetAdapter.InterfaceOperationalStatus -eq 1 } | Sort-Object "
           "@{Expression={if ($_.IPv4DefaultGateway) {0} else {1}}}, "
           "@{Expression={$_.NetIPv4Interface.InterfaceMetric}}, InterfaceIndex; "
           "foreach($i in $x){ foreach($a in $i.IPv4Address){ $a.IPAddress } }")
    proc = subprocess.run(["powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", cmd],
                          capture_output=True, text=True, timeout=15, creationflags=subprocess.CREATE_NO_WINDOW)
    if proc.returncode:
        raise RuntimeError("Windows no pudo consultar los adaptadores de red con Get-NetIPConfiguration.")
    for line in proc.stdout.splitlines():
        try:
            ip = ipaddress.IPv4Address(line.strip())
        except ValueError:
            continue
        if not ip.is_loopback and not ip.is_link_local and (preferred is None or str(ip) == preferred):
            return str(ip)
    if preferred:
        raise RuntimeError("La IPv4 solicitada no está activa en una red privada o de dominio.")
    raise RuntimeError("No hay una IPv4 disponible en una red privada o de dominio. Revisa el perfil de red de Windows.")


def current_session():
    session = ctypes.c_ulong()
    if not ctypes.windll.kernel32.ProcessIdToSessionId(os.getpid(), ctypes.byref(session)):
        raise ctypes.WinError()
    return session.value


class Window:
    def __init__(self, root, identity, address, minimized):
        self.root, self.identity, self.address = root, identity, address
        self.events = queue.SimpleQueue()
        self.loop = asyncio.new_event_loop()
        self.server = Server(identity, address, lambda kind, text: self.events.put((kind, text)))
        self.running = False
        self.closing = False
        self.root.title(TITLE)
        root.configure(bg=BG)
        root.geometry("590x585")
        root.minsize(530, 560)
        icon = Path(getattr(sys, "_MEIPASS", Path(__file__).parent)) / "pulse.ico"
        if icon.is_file():
            root.iconbitmap(str(icon))
        layout = tk.Frame(root, bg=BG, padx=26, pady=20)
        layout.pack(expand=True, fill="both")
        top = tk.Frame(layout, bg=BG)
        top.pack(fill="x")
        tk.Label(top, text="Pulse", bg=BG, fg=TEXT, font=("Segoe UI Semibold", 30)).pack(side="left")
        tk.Label(top, text="ESCRITORIO DE WINDOWS", bg=BG, fg=SOFT, font=("Segoe UI", 9)).pack(side="right")
        self.state = tk.StringVar(value="Iniciando…")
        tk.Label(layout, textvariable=self.state, anchor="w", bg=BG, fg=ACCENT,
                 font=("Segoe UI", 12)).pack(fill="x", pady=(0, 14))
        card = tk.Frame(layout, bg=PANEL, padx=16, pady=11)
        card.pack(fill="x")
        def row(caption, value):
            line = tk.Frame(card, bg=PANEL)
            line.pack(fill="x", pady=3)
            tk.Label(line, text=caption, bg=PANEL, fg=SOFT, font=("Segoe UI", 10)).pack(side="left")
            tk.Label(line, textvariable=value, bg=PANEL, fg=TEXT, font=("Segoe UI Semibold", 10)).pack(side="right")
        self.capture = tk.StringVar(value="En espera")
        self.mic = tk.StringVar(value="Apagado")
        self.device = tk.StringVar(value="—")
        row("Dirección de Pulse", tk.StringVar(value=f"{address} · TCP {PORT}"))
        row("Pantalla", self.capture)
        row("Micrófono de Echo", self.mic)
        row("Equipos emparejados", self.device)
        controls = tk.Frame(layout, bg=BG)
        controls.pack(fill="x", pady=(15, 3))
        def button(frame, label, action, major=False):
            b = tk.Button(frame, text=label, command=action, font=("Segoe UI Semibold", 10),
                          bg=ACCENT if major else PANEL, fg=BG if major else TEXT,
                          activebackground="#97ffef", activeforeground=BG, relief="flat",
                          padx=11, pady=6, cursor="hand2")
            b.pack(side="left", padx=(0, 8), pady=3)
            return b
        self.pair_button = button(controls, "Emparejar Mac", self.pair, True)
        button(controls, "Exportar host.json", self.export)
        button(controls, "Desconectar Echo", self.drop)
        self.pin = tk.StringVar()
        self.pin_label = tk.Label(layout, textvariable=self.pin, font=("Consolas", 15),
                                  bg=BG, fg=ACCENT, anchor="w")
        self.pin_label.pack(fill="x", pady=(2, 4))
        more = tk.Frame(layout, bg=BG)
        more.pack(fill="x")
        self.console_button = button(more, "Pasar de Windows App a Retina", self.console)
        button(more, "Olvidar equipos", self.revoke)
        self.context = tk.StringVar()
        tk.Label(layout, textvariable=self.context, wraplength=485, anchor="w", justify="left",
                 bg=BG, fg=SOFT, font=("Segoe UI", 10)).pack(fill="x", pady=8)
        self.notice = tk.StringVar()
        tk.Label(layout, textvariable=self.notice, wraplength=490, anchor="w", justify="left",
                 bg=BG, fg=TEXT, font=("Segoe UI", 10)).pack(fill="x")
        self.worker = threading.Thread(target=self.network_loop, daemon=True)
        self.worker.start()
        self.root.protocol("WM_DELETE_WINDOW", self.close)
        if minimized:
            root.after(100, root.iconify)
        root.after(150, self.tick)

    def network_loop(self):
        asyncio.set_event_loop(self.loop)
        try:
            self.loop.run_until_complete(self.server.start())
            self.events.put(("started", "Listo para conectar"))
            if not self.closing:
                self.loop.run_forever()
        except Exception as exc:
            self.events.put(("failed", str(exc)))
        finally:
            self.loop.run_until_complete(self.server.stop())
            self.loop.run_until_complete(self.loop.shutdown_default_executor())
            self.loop.close()

    def pair(self):
        if self.running:
            self.identity.issue_pin()
            self.notice.set("Introduce el PIN en Echo. Caduca en tres minutos y sirve para un solo Mac.")

    def export(self):
        file = filedialog.asksaveasfilename(parent=self.root, title="Guardar identidad pública de Pulse",
                                            initialfile="host.json", defaultextension=".json",
                                            filetypes=[("Configuración de Echo", "*.json")])
        if file:
            atomic_write(Path(file), json.dumps(self.identity.public(self.address), indent=2).encode())
            self.notice.set("host.json exportado. Puedes pasárselo a tu Mac.")

    def drop(self):
        if self.running:
            asyncio.run_coroutine_threadsafe(self.server.disconnect(), self.loop)

    def revoke(self):
        if messagebox.askyesno("Pulse", "¿Quitar el acceso a todos los equipos emparejados y cerrar la conexión activa?",
                               parent=self.root):
            self.identity.revoke()
            self.drop()
            self.notice.set("Accesos retirados. Puedes generar otro PIN.")

    def console(self):
        if self.server.active is not None:
            messagebox.showinfo("Pulse", "Desconecta Echo primero. Después transfiere esta sesión y vuelve a conectar Echo.",
                                parent=self.root)
            return
        if not messagebox.askokcancel("Continuar en la consola del PC",
                                     "Windows App se desconectará. Tus programas siguen abiertos en la misma sesión. "
                                     "Ten Echo instalado y emparejado antes de continuar. Después abre Echo y conecta.",
                                     parent=self.root):
            return
        tool = str(Path(os.environ["SystemRoot"]) / "System32" / "tscon.exe")
        result = ctypes.windll.shell32.ShellExecuteW(None, "runas", tool, f"{current_session()} /dest:console", None, 0)
        if result <= 32:
            self.notice.set("Windows no inició la transferencia. Revisa el aviso de administrador.")

    def tick(self):
        while not self.events.empty():
            kind, text = self.events.get()
            if kind in ("started", "failed", "state"):
                if kind == "started":
                    self.running = True
                if kind == "failed":
                    self.running = False
                self.state.set(text)
            elif kind in ("pair", "notice"):
                self.notice.set(text)
            elif kind == "capture":
                self.capture.set(text)
            elif kind == "mic":
                self.mic.set(text)
        pin, seconds = self.identity.pin_state()
        self.pin.set(f"{pin}   ·   {seconds} s" if pin else "")
        self.device.set(str(len(self.identity.devices())))
        remote = current_session() != ctypes.windll.kernel32.WTSGetActiveConsoleSessionId()
        self.console_button.config(state="normal" if remote and self.identity.devices() else "disabled")
        self.context.set("Windows App controla esta sesión. Empareja y prueba Echo antes de pasar a Retina."
                         if remote else "Sesión local. Echo puede solicitar el monitor virtual Retina a 60 Hz.")
        self.pair_button.config(state="normal" if self.running else "disabled")
        if not self.closing:
            self.root.after(250, self.tick)

    def close(self):
        if self.closing:
            return
        if self.server.active is not None and not messagebox.askokcancel(
                "Pulse", "Echo está conectado. ¿Cerrar el anfitrión y restaurar la pantalla?", parent=self.root):
            return
        self.closing = True
        self.root.withdraw()
        if self.server.server is not None and not self.loop.is_closed():
            self.loop.call_soon_threadsafe(self.loop.stop)
        def check():
            if self.worker.is_alive():
                self.root.after(150, check)
            else:
                self.root.destroy()
        check()


def main():
    parser = argparse.ArgumentParser(prog="Pulse")
    parser.add_argument("--export-host", metavar="ARCHIVO")
    parser.add_argument("--bind-ip", metavar="IPv4", help="IPv4 local de una interfaz privada o de dominio")
    parser.add_argument("--minimized", action="store_true")
    args = parser.parse_args()
    if args.export_host:
        address = lan_address(args.bind_ip)
        atomic_write(Path(args.export_host), json.dumps(Identity().public(address), indent=2).encode())
        return
    ctypes.windll.kernel32.CreateMutexW.restype = ctypes.c_void_p
    mutex = ctypes.windll.kernel32.CreateMutexW(None, False, "Local\\Pulse.Native.Host.2")
    if ctypes.windll.kernel32.GetLastError() == 183:
        window = ctypes.windll.user32.FindWindowW(None, TITLE)
        if window:
            ctypes.windll.user32.ShowWindow(window, 9)
            ctypes.windll.user32.SetForegroundWindow(window)
        return
    try:
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
        root = tk.Tk()
        try:
            Window(root, Identity(), lan_address(args.bind_ip), args.minimized)
        except Exception as exc:
            root.withdraw()
            messagebox.showerror("Pulse", str(exc), parent=root)
            root.destroy()
            return
        root.mainloop()
    finally:
        ctypes.windll.kernel32.CloseHandle(ctypes.c_void_p(mutex))


if __name__ == "__main__":
    main()
