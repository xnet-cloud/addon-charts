"""Run on each VM at boot. Only the master serves join information."""
import ipaddress
import json
import subprocess
import os
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import yaml

env = os.environ
admin = Path("/etc/kubernetes/admin.conf")


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def address(dev):
    return ipaddress.IPv4Interface(run("ip", "-o", "-4", "addr", "show", "dev", dev).split()[3])


def configure_network():
    # Only packets sourced from the OVN address use table 200. Keep CNI routes in main.
    run("ip", "route", "replace", str(private.network), "dev", "ovn0", "table", "200")
    run("ip", "route", "replace", "default", "via", env["GATEWAY"], "dev", "ovn0", "table", "200")
    for cidr in (env["POD_CIDR"], env["SERVICE_CIDR"]):
        run("ip", "route", "replace", "throw", cidr, "table", "200")
    if f"from {node_ip} lookup 200" not in run("ip", "-4", "rule"):
        run("ip", "rule", "add", "priority", "200", "from", node_ip, "table", "200")
    run("sysctl", "-w", "net.ipv4.ip_forward=1", "net.ipv4.conf.all.rp_filter=0",
        "net.ipv4.conf.ovn0.rp_filter=2")
    Path("/etc/default/kubelet").write_text(f"KUBELET_EXTRA_ARGS=--node-ip={node_ip}\n")
    run("systemctl", "enable", "--now", "containerd", "kubelet")


def install_calico():
    manifest = Path("/opt/k8s-assets") / ("calico-" + env["CALICO_VERSION"]) / "calico.yaml"
    docs = list(yaml.safe_load_all(manifest.read_text()))
    mtu = int(Path("/sys/class/net/ovn0/mtu").read_text()) - 50
    for doc in docs:
        if not doc:
            continue
        if doc["kind"] == "ConfigMap" and doc["metadata"]["name"] == "calico-config":
            doc["data"]["veth_mtu"] = str(mtu)
        if doc["kind"] == "DaemonSet" and doc["metadata"]["name"] == "calico-node":
            containers = doc["spec"]["template"]["spec"]["containers"]
            node = next(c for c in containers if c["name"] == "calico-node")
            options = dict(IP_AUTODETECTION_METHOD="interface=ovn0", CALICO_IPV4POOL_IPIP="Never",
                           CALICO_IPV4POOL_VXLAN="Always", CALICO_IPV4POOL_CIDR=env["POD_CIDR"])
            node["env"] = [e for e in node["env"] if e["name"] not in options]
            node["env"].extend(dict(name=k, value=v) for k, v in options.items())
    subprocess.run(["kubectl", "apply", "--server-side", "-f", "-"],
                   input=yaml.safe_dump_all(docs), text=True, check=True)


class JoinHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/worker-join.json":
            return self.send_error(404)
        if time.monotonic() >= self.server.refresh:
            cmd = run("kubeadm", "token", "create", "--ttl=2h", "--print-join-command").split()
            self.server.body = json.dumps(dict(apiServer=cmd[2], token=cmd[cmd.index("--token") + 1],
                caCertHash=cmd[cmd.index("--discovery-token-ca-cert-hash") + 1])).encode()
            self.server.refresh = time.monotonic() + 3600
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(self.server.body)


def master():
    if not admin.exists():
        print("Initializing control plane on", node_ip)
        subprocess.run(["kubeadm", "init", "--skip-token-print",
                        "--kubernetes-version", run("kubeadm", "version", "-o", "short"),
                        "--apiserver-advertise-address", node_ip,
                        "--pod-network-cidr", env["POD_CIDR"], "--service-cidr", env["SERVICE_CIDR"]],
                       check=True)
    ready = Path("/var/lib/vm-cluster-ready")
    if not ready.exists():
        run("kubectl", "get", "--raw=/readyz")
        run("install", "-Dm600", str(admin), "/root/.kube/config")
        install_calico()
        ready.touch()
    server = HTTPServer((str(address("uplink").ip), 8080), JoinHandler)
    server.refresh = 0
    print("Serving worker-join.json on uplink")
    server.serve_forever()


def worker():
    if Path("/etc/kubernetes/kubelet.conf").exists():
        return
    print("Waiting for", env["JOIN_URL"])
    while True:
        try:
            with urllib.request.urlopen(env["JOIN_URL"], timeout=10) as response:
                data = json.load(response)
            break
        except OSError:
            time.sleep(5)
    host, port = data["apiServer"].split(":")
    if ipaddress.IPv4Address(host) not in private.network or port != "6443":
        raise ValueError("Master endpoint is outside the OVN node subnet")
    print("Joining", data["apiServer"])
    result = subprocess.run(["kubeadm", "join", data["apiServer"], "--token", data["token"],
                             "--discovery-token-ca-cert-hash", data["caCertHash"]])
    raise SystemExit(result.returncode)


private = address("ovn0")
node_ip = str(private.ip)
configure_network()
if env["ROLE"] == "master":
    master()
elif env["ROLE"] == "worker":
    worker()
else:
    raise ValueError("Expected master or worker")
