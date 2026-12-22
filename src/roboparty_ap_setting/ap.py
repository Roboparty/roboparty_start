# SPDX-License-Identifier: GPL-3.0

"""WiFi AP setting for the RoboOS."""

from __future__ import annotations

import os
import shlex
import subprocess
import tempfile
from pathlib import Path


CONFIG_PATH = Path("/etc/roboparty/robopi-wifi-ap")
DEFAULT_SERVICE = "robopi-wifi-ap"

# Fixed AP layout: wlan1 is the dedicated AP interface, wlan0 carries the
# uplink traffic and NAT is always enabled on it.
AP_IFACE = "wlan1"
AP_UPLINK = "wlan0"
AP_NAT = "yes"


def _shell_value(value: object) -> str:
    return shlex.quote(str(value))


def write_ap_config(
    ssid: str,
    password: str,
    addr: str = "192.168.60.1/24",
    channel: str = "auto",
    hw_mode: str = "auto",
    country: str = "CN",
) -> Path:
    """Write the AP configuration file and return its path."""
    if not ssid:
        raise ValueError("ssid is required")
    if not password:
        raise ValueError("password is required")
    if "\n" in ssid or "\r" in ssid or "\0" in ssid:
        raise ValueError("ssid must not contain newline or NUL characters")
    if "\n" in password or "\r" in password or "\0" in password:
        raise ValueError("password must not contain newline or NUL characters")
    if not 8 <= len(password) <= 63:
        raise ValueError("password must contain 8-63 characters")

    path = CONFIG_PATH
    path.parent.mkdir(parents=True, exist_ok=True)
    content = "\n".join(
        (
            f"WIFI_AP_IFACE={_shell_value(AP_IFACE)}",
            f"WIFI_AP_UPLINK={_shell_value(AP_UPLINK)}",
            f"WIFI_AP_NAT={_shell_value(AP_NAT)}",
            f"WIFI_AP_SSID={_shell_value(ssid)}",
            f"WIFI_AP_PASSWORD={_shell_value(password)}",
            f"WIFI_AP_ADDR={_shell_value(addr)}",
            f"WIFI_AP_CHANNEL={_shell_value(channel)}",
            f"WIFI_AP_HW_MODE={_shell_value(hw_mode)}",
            f"WIFI_AP_COUNTRY={_shell_value(country)}",
            "",
        )
    )

    fd, temporary_name = tempfile.mkstemp(
        dir=path.parent, prefix=f".{path.name}.", text=True
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as temporary:
            temporary.write(content)
        os.chmod(temporary_name, 0o600)
        os.replace(temporary_name, path)
    except BaseException:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise
    return path


def configure_ap(
    ssid: str,
    password: str,
    addr: str = "192.168.60.1/24",
    channel: str = "auto",
    hw_mode: str = "auto",
    country: str = "CN",
    *,
    service: str = DEFAULT_SERVICE,
) -> Path:
    """Write the AP configuration and restart the systemd AP service."""
    path = write_ap_config(
        ssid=ssid,
        password=password,
        addr=addr,
        channel=channel,
        hw_mode=hw_mode,
        country=country,
    )
    subprocess.run(
        ["systemctl", "restart", service],
        check=True,
    )
    return path


def clear_ap_config(
    *,
    service: str = DEFAULT_SERVICE,
) -> bool:
    """Remove the AP configuration and restart the AP service.

    Returns True when the file was removed, False when it was already absent.
    """
    try:
        CONFIG_PATH.unlink()
    except FileNotFoundError:
        removed = False
    else:
        removed = True

    subprocess.run(
        ["systemctl", "restart", service],
        check=True,
    )
    return removed

