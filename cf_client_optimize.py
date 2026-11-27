#!/usr/bin/env python3
"""Small, client-side Cloudflare edge selection without changing system proxies."""

import argparse
import copy
from concurrent.futures import ThreadPoolExecutor
import ipaddress
import json
import os
from pathlib import Path
import socket
import ssl
import statistics
import subprocess
import tempfile
import time

import yaml


CANDIDATES = [
    "108.162.198.1", "108.162.198.100", "172.64.146.211",
    "104.16.0.1", "104.17.0.1", "104.18.0.1",
    "104.19.0.1", "162.159.128.1", "188.114.96.1",
    "190.93.240.1", "198.41.192.1", "141.101.64.1",
]
CREATE_FLAGS = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0
CHECK_URL = "https://www.cloudflare.com/cdn-cgi/trace"
LATENCY_URL = "https://www.gstatic.com/generate_204"
DOWNLOAD_URL = "https://speed.cloudflare.com/__down?bytes=5000000"


def run(command, timeout=20):
    return subprocess.run(
        command, capture_output=True, text=True, encoding="utf-8",
        errors="replace", timeout=timeout, creationflags=CREATE_FLAGS,
    )


def proxy_snapshot():
    if os.name != "nt":
        return None
    import winreg
    with winreg.OpenKey(
        winreg.HKEY_CURRENT_USER,
        r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
    ) as key:
        result = {}
        for name in ("ProxyEnable", "ProxyServer", "AutoConfigURL"):
            try:
                result[name] = winreg.QueryValueEx(key, name)[0]
            except FileNotFoundError:
                result[name] = None
        return result


def find_interface(requested=None):
    if os.name != "nt":
        raise RuntimeError("This client tool currently targets Windows physical adapters.")
    command = r"""
$ErrorActionPreference='Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
@(Get-NetIPConfiguration | Where-Object {
 $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' -and
 $_.InterfaceDescription -notmatch 'tun|tap|wireguard|mihomo|clash|loopback'
} | ForEach-Object {
 [pscustomobject]@{name=$_.InterfaceAlias;ip=$_.IPv4Address.IPAddress}
}) | ConvertTo-Json -Compress
"""
    response = run(["powershell.exe", "-NoProfile", "-Command", command])
    if response.returncode:
        raise RuntimeError("Cannot discover a physical default-route adapter.")
    adapters = json.loads(response.stdout.lstrip("\ufeff"))
    if isinstance(adapters, dict):
        adapters = [adapters]
    for item in adapters:
        addresses = item["ip"] if isinstance(item["ip"], list) else [item["ip"]]
        if not requested or requested == item["name"] or requested in addresses:
            return item["name"], addresses[0]
    raise RuntimeError("No matching active physical adapter with an IPv4 gateway.")


def tls_probe(address, port, sni, source):
    samples = []
    context = ssl.create_default_context()
    try:
        for _ in range(2):
            started = time.perf_counter()
            with socket.create_connection(
                (address, port), timeout=2.5, source_address=(source, 0),
            ) as raw:
                with context.wrap_socket(raw, server_hostname=sni):
                    samples.append(round((time.perf_counter() - started) * 1000, 1))
        return {"ip": address, "tls_ok": True, "tls_ms": statistics.median(samples)}
    except (OSError, ssl.SSLError) as error:
        return {"ip": address, "tls_ok": False, "error": type(error).__name__}


def curl_probe(port, url, output, max_bytes):
    result = run([
        "curl.exe", "--proxy", f"socks5h://127.0.0.1:{port}",
        "--noproxy", "localhost,127.0.0.1", "--connect-timeout", "5",
        "--max-time", "15", "--max-filesize", str(max_bytes),
        "--silent", "--show-error", "--output", str(output),
        "--write-out", "%{json}", url,
    ], timeout=20)
    try:
        metrics = json.loads(result.stdout)
    except ValueError:
        return {"exit": result.returncode, "http": 0, "bytes": 0, "error": "No curl metrics"}
    return {
        "exit": result.returncode, "http": metrics.get("http_code", 0),
        "bytes": metrics.get("size_download", 0),
        "total_ms": round(metrics.get("time_total", 0) * 1000, 1),
        "mbps": round(metrics.get("speed_download", 0) * 8 / 1e6, 2),
        "error": metrics.get("errormsg") or None,
    }


def validate_candidate(original, node, edge, core, interface, port, download):
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", port))
    config = copy.deepcopy(original)
    config.update({
        "mixed-port": port, "port": 0, "socks-port": 0, "redir-port": 0,
        "tproxy-port": 0, "allow-lan": False, "bind-address": "127.0.0.1",
        "interface-name": interface, "mode": "rule", "log-level": "warning",
        "tun": {"enable": False}, "profile": {"store-selected": False},
        "proxies": [dict(copy.deepcopy(node), server=edge, name="EDGE-TEST")],
        "proxy-groups": [{"name": "PROXY", "type": "select", "proxies": ["EDGE-TEST"]}],
        "rules": ["MATCH,PROXY"],
    })
    for name in ("external-controller", "external-controller-tls", "external-controller-unix",
                 "external-controller-pipe", "proxy-providers", "rule-providers",
                 "authentication", "listeners"):
        config.pop(name, None)
    config.setdefault("dns", {})["listen"] = "127.0.0.1:0"
    config["dns"]["enable"] = True
    process = None
    result = {"ip": edge, "valid": False}
    with tempfile.TemporaryDirectory(prefix="cf-edge-test-") as folder:
        folder = Path(folder)
        path = folder / "isolated.yaml"
        path.write_text(yaml.safe_dump(config, allow_unicode=True, sort_keys=False), encoding="utf-8")
        with (folder / "core.log").open("w", encoding="utf-8") as log:
            try:
                check = run([str(core), "-t", "-d", str(folder), "-f", str(path)])
                if check.returncode:
                    raise RuntimeError("Isolated Mihomo configuration rejected.")
                process = subprocess.Popen(
                    [str(core), "-d", str(folder), "-f", str(path)],
                    stdout=log, stderr=subprocess.STDOUT, creationflags=CREATE_FLAGS,
                )
                for _ in range(60):
                    if process.poll() is not None:
                        raise RuntimeError("Isolated core exited before startup.")
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.15):
                            break
                    except OSError:
                        time.sleep(0.1)
                else:
                    raise RuntimeError("Isolated core startup timed out.")
                body = folder / "trace.txt"
                result["trace"] = curl_probe(port, CHECK_URL, body, 1048576)
                trace = body.read_text(encoding="utf-8", errors="replace") if body.exists() else ""
                valid_trace = (
                    result["trace"]["exit"] == 0 and result["trace"]["http"] == 200
                    and any(line.startswith("ip=") for line in trace.splitlines())
                    and any(line.startswith("colo=") for line in trace.splitlines())
                )
                if not valid_trace:
                    return result
                result["exit_location"] = next(
                    (line[4:] for line in trace.splitlines() if line.startswith("loc=")), None,
                )
                result["latency"] = curl_probe(port, LATENCY_URL, folder / "204.txt", 1048576)
                valid_latency = result["latency"]["exit"] == 0 and result["latency"]["http"] == 204
                if download and valid_latency:
                    result["download"] = curl_probe(
                        port, DOWNLOAD_URL, folder / "download.bin", 5000000,
                    )
                    download_ok = (
                        result["download"]["exit"] == 0 and result["download"]["http"] == 200
                        and result["download"]["bytes"] == 5000000
                    )
                else:
                    download_ok = not download
                result["valid"] = valid_latency and download_ok
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
                result["error"] = str(error)
            finally:
                if process is not None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=5)
    return result


def make_output(original, node, valid):
    result = copy.deepcopy(original)
    original_name = node["name"]
    pool_name = original_name + "-CF-AUTO"
    candidates = []
    for item in valid:
        candidate = copy.deepcopy(node)
        candidate["name"] = original_name + "-CF-" + item["ip"]
        candidate["server"] = item["ip"]
        candidates.append(candidate)
    replaced_names = {original_name} | {entry["name"] for entry in candidates}
    result["proxies"] = [
        entry for entry in result.get("proxies", []) if entry["name"] not in replaced_names
    ] + candidates + [copy.deepcopy(node)]
    groups = [
        entry for entry in result.get("proxy-groups", [])
        if entry["name"] not in (pool_name, "PROXY")
    ]
    old_proxy = next(
        (copy.deepcopy(g) for g in original.get("proxy-groups", []) if g["name"] == "PROXY"),
        {"name": "PROXY", "type": "select", "proxies": [original_name]},
    )
    old_proxy.update({"type": "select"})
    old_proxy["proxies"] = [pool_name] + [
        name for name in old_proxy.get("proxies", [])
        if name not in (pool_name, original_name, "DIRECT")
    ] + [original_name]
    old_proxy.pop("use", None)
    result["proxy-groups"] = [old_proxy, {
        "name": pool_name, "type": "url-test",
        "proxies": [entry["name"] for entry in candidates] + [original_name],
        "url": LATENCY_URL, "expected-status": 204, "interval": 300,
        "tolerance": 50, "lazy": False,
    }] + groups
    # A saved prior manual selection must not override the initial AUTO choice.
    result.setdefault("profile", {})["store-selected"] = False
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--node")
    parser.add_argument("--mihomo", required=True, type=Path)
    parser.add_argument("--interface", help="Physical Windows adapter name or IPv4 address.")
    parser.add_argument("--candidates", nargs="+", default=CANDIDATES)
    parser.add_argument("--top", type=int, choices=range(1, 5), default=4)
    parser.add_argument("--download", action="store_true", help="At most 5 MB per shortlisted edge.")
    parser.add_argument("--base-port", type=int, default=19120)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if not 1024 <= args.base_port <= 65530:
        parser.error("--base-port must be 1024..65530")
    edges = list(dict.fromkeys(args.candidates))
    if len(edges) > 12:
        parser.error("At most 12 explicit IPv4 candidate addresses; this is not a range scanner.")
    for edge in edges:
        address = ipaddress.ip_address(edge)
        if address.version != 4 or not address.is_global:
            parser.error("Candidates must be public IPv4 literals.")
    if args.config.resolve() == args.output.resolve():
        parser.error("Output must not overwrite the original configuration.")
    core = args.mihomo.resolve(strict=True)
    original = yaml.safe_load(args.config.read_text(encoding="utf-8"))
    matches = [n for n in original.get("proxies", []) if not args.node or n["name"] == args.node]
    if len(matches) != 1:
        parser.error("Use --node to select exactly one input node.")
    node = matches[0]
    if not (node.get("type") == "vless" and node.get("network") == "ws" and node.get("tls")):
        parser.error("Expected a VLESS + WS + TLS node, not Reality or a direct VPS node.")
    if node.get("skip-cert-verify"):
        parser.error("Certificate verification must remain enabled.")
    sni = node.get("servername")
    if not sni or not node.get("ws-opts", {}).get("headers", {}).get("Host"):
        parser.error("The original node must specify servername and WS Host.")
    interface, source = find_interface(args.interface)
    state = proxy_snapshot()
    report = {
        "time_local": time.strftime("%Y-%m-%d %H:%M:%S %z"),
        "node": node["name"], "interface": interface, "source_ipv4": source,
        "download_enabled": args.download, "max_download_bytes": args.top * 5000000,
    }
    try:
        with ThreadPoolExecutor(max_workers=4) as pool:
            tls = list(pool.map(lambda ip: tls_probe(ip, node["port"], sni, source), edges))
        report["tls_screen"] = tls
        shortlist = sorted(
            (item for item in tls if item["tls_ok"]), key=lambda item: item["tls_ms"],
        )[:args.top]
        print(f"TLS verified: {len([x for x in tls if x['tls_ok']])}/{len(edges)}", flush=True)
        checks = []
        for index, edge in enumerate(shortlist):
            row = validate_candidate(
                original, node, edge["ip"], core, interface,
                args.base_port + index, args.download,
            )
            checks.append(row)
            print(json.dumps(row, ensure_ascii=False), flush=True)
        report["proxy_checks"] = checks
        valid = [item for item in checks if item["valid"]]
        valid.sort(key=lambda item: (
            -item.get("download", {}).get("mbps", 0), item["latency"]["total_ms"],
        ))
        if not valid:
            raise RuntimeError("No edge passed real node tests; no output configuration was written.")
        output = make_output(original, node, valid)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(
            yaml.safe_dump(output, allow_unicode=True, sort_keys=False), encoding="utf-8",
        )
        report["output"] = str(args.output.resolve())
        report["valid_edges"] = [item["ip"] for item in valid]
        print(f"Created: {args.output}; valid CF candidates: {len(valid)}", flush=True)
    finally:
        report["system_proxy_unchanged"] = state == proxy_snapshot()
        report_path = args.output.with_suffix(".report.json")
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        if not report["system_proxy_unchanged"]:
            raise RuntimeError("System proxy changed externally during testing; review the report.")


if __name__ == "__main__":
    main()
